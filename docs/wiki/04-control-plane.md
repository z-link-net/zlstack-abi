# 04 · 控制面协议

> 真相源：[src/ipc.zig](../../src/ipc.zig)（zlstackd UDS 控制面）、
> [src/mgmt_proto.zig](../../src/mgmt_proto.zig)（管理/遥测协议）。
> 两侧均为「契约定义」仓：本仓只定义报文布局，收发实现位于
> `../zlstack`（daemon 侧）与 `../zlcore` / `../zlstack-cli`（客户端侧）。

## 0. 魔数命名空间（F7）

四类介质各用独立魔数，跨协议误投递/脏数据会被 `isValid` 立即拒绝而非静默误解析：

| 魔数 | ASCII | 所在结构 | 定义处 |
|------|-------|----------|--------|
| `0x5A4C5354` | "ZLST" | `IpcHeader`（UDS 报文头根魔数） | [ipc.zig](../../src/ipc.zig)；zlstack io.zig / zlcore ipc.zig 以**硬编码字面量**校验（跨仓契约，不得单方改值） |
| `0x5A4C5343` | "ZLSC" | `AppControlShm.magic`（SHM 控制环） | [shm_control.zig](../../src/shm_control.zig)；消费端均引用符号，改值安全 |
| `0x5A4C4D47` | "ZLMG" | `MgmtHeader.magic`（管理/遥测协议） | [mgmt_proto.zig](../../src/mgmt_proto.zig) |
| `0x5A4C5344` | "ZLSD" | `ShardDirectRegionHeader.magic`（Shard-Direct 独立 region） | [shard_direct_shm.zig](../../src/shard_direct_shm.zig)，layout 见 [03 §10](03-shm-contract.md#10-shard-direct-独立数据面-region布局版本-1) |

（另有池头魔数 "ZLSP" `0x5A4C5350` 用于 `ShmPoolHeader`，见
[03 共享内存契约](03-shm-contract.md#2-shmpoolheader-字段分组)。）

## 1. IPC/UDS 控制面协议

App 通过 Unix Domain Socket 向 `zlstackd` 注册、协商 SHM 参数、绑定端口、
建立/接受/关闭连接。

### 1.1 报文框架

```c
typedef struct {                 /* sizeof = 8（C 端有编译期断言） */
    uint32_t magic;              /* "ZLST" */
    uint8_t  msg_type;
    uint8_t  reserved;           /* 必须为 0 */
    uint16_t len;                /* 后续载荷长度 */
} zstack_ipc_header_t;
```

- 单条控制记录 = `sizeof(IpcHeader) + len`，总长上限
  `MAX_IPC_RECORD_BYTES = 4096`（C 宏 `ZSTACK_MAX_IPC_RECORD_BYTES`；
  为承载 `AcceptBatchResp` v2 的 2504 B 载荷由 1024 扩容）。
- 部分响应经 `SCM_RIGHTS` 附带 fd（eventfd / UMEM memfd / Shard-Direct region memfd），
  fd 不在字节载荷内计数。
- `expectedRequestLen(msg_type)` / `expectedResponseLen(msg_type)` 提供每种命令
  请求/响应载荷的精确长度，daemon 侧据此做 fail-closed 校验。

### 1.2 消息类型表（`IpcMsgType`，1..18，19 空缺）

| 值 | 类型 | 方向 | 语义 |
|----|------|------|------|
| 1 | `register_app` | App→Daemon | 注册进程，协商 SHM/能力（§1.3） |
| 2 | `bind_port` | App→Daemon | 绑定监听端口 |
| 3 | `connect_req` | App→Daemon | 主动外连（IPv4 + 端口） |
| 4 | `accept_conn` | App→Daemon | 接受单个新连接 |
| 5 | `close_conn` | App→Daemon | 关闭单个连接（非批处理回退路径） |
| 6 | `async_event` | Daemon→App | 异步事件通知通道 |
| 7 | `register_async` | App→Daemon | 二次 connect，建立纯 async_event 通道 |
| 8 | `bind_port_all` | App→Daemon | 监听端口广播绑定到所有 processing shards |
| 9 | `register_worker` | App→Daemon | 注册 worker 并分配 AF_XDP 队列 |
| 10 | `bind_udp_port` | App→Daemon | 绑定 UDP 端口（返回 UDP 子环偏移） |
| 11 | `handoff_takeover` | App→Daemon | 零停机连接迁移 / 热接管（old_pid→new_pid） |
| 12 | `accept_conn_batch` | App→Daemon | 批量 accept，一次往返最多 64 个连接（v2 带对端地址/代际） |
| 13 | `close_conn_batch` | App→Daemon | 批量 close（≤32），根除 FIN 洪峰下 UDS 拥塞 |
| 14 | `share_umem` | App→Daemon | 请求共享 UMEM memfd（直接 UMEM 借出，P0-TASK15） |
| 15 | `set_tls_crypto` | App→Daemon | 下发对称密钥，开启网卡 Inline TLS 卸载 |
| 16 | `get_dns_config` | App→Daemon | 返回 daemon `[dns]` 上游配置（需 `NEG_CAP_DNS_CONFIG`） |
| 17 | `bind_udp_auto` | App→Daemon | daemon 选择独占临时 UDP 端口并返回 listener（需 `NEG_CAP_UDP_AUTO`） |
| 18 | `shard_direct_attach` | App→Daemon | 分配并下发 Shard-Direct 独立 region memfd（§1.5，需 `NEG_CAP_SHARD_DIRECT`） |

> 历史兼容：原 `prepare_udp_ownership=18` / `activate_udp_ownership=19` 与
> `udp_ownership` 模块已在 2026-12-21 退役删除；消息值 18 现由 `shard_direct_attach`
> 使用，值 19 保持空缺。旧能力位 bit34 复用为 `NEG_CAP_WORKER_RX_EFD`。

### 1.3 注册与能力协商（RegisterAppReq / Resp）

`RegisterAppReq`：`pid`、`worker_count`、`min_ring_capacity`（期望控制环最小容量，
如 65536/131072）、`requested_abi_version`。

`RegisterAppResp` 关键字段：

| 字段 | 说明 |
|------|------|
| `hugepage_path[128]` | 共享大页文件绝对路径（app 随后 open+mmap） |
| `pool_size` / `rx_ring_offset` / `tx_ring_offset` | 池映射区内的数据环位置 |
| `control_shm_offset` / `control_shm_size` | AppControlShm 在池内的偏移与大小（方案 01） |
| `negotiated_abi_version` / `negotiated_ring_capacity` | 协商生效的控制环 ABI 版本（1/2）与容量 |
| `negotiated_capabilities` | 协商能力位掩码（见下） |

能力位段（唯一真相源规则）：
- bit 0..63 的**语义能力** = `metadata.Capability`（与 C 头 `ZL_ABI_CAP_*` 同序，
  由布局探针双端验证），daemon 只回自己支持的子集；
- **控制环动态容量**是独立位段：`NEG_CAP_DYNAMIC_RING` 直接镜像
  `shm_control.SHM_CAP_DYNAMIC_RING`（同一数值来源）；
- IPC 注册能力位（与 C ABI 语义位域相互独立）：

| 位 | 常量 | 含义 |
|----|------|------|
| 0 | `NEG_CAP_DYNAMIC_RING` | 控制环动态容量 |
| 32 | `NEG_CAP_DNS_CONFIG` | `get_dns_config` 可用 |
| 33 | `NEG_CAP_UDP_AUTO` | `bind_udp_auto` 可用 |
| 34 | `NEG_CAP_WORKER_RX_EFD` | per-worker RX eventfd 已下发 |
| 35 | `NEG_CAP_SHARD_DIRECT` | Shard-Direct region 可 attach |
| 36 | `NEG_CAP_PEER_PASSTHROUGH_V2` | AcceptConn/AcceptBatch v2 对端地址/代际 |

`requested_abi_version` 能力门控（`RegisterAppResp` 结构零改动）：
- `3 = ABI_VERSION_REQUEST_PEER_PASSTHROUGH_V2`：`>=3` 启用 v2 对端透传；
- `4 = ABI_VERSION_REQUEST_WORKER_RX_EFD`：协商 per-worker RX eventfd；响应 SCM_RIGHTS
  为 `[rx_efd, tx_efd, worker0..workerN-1]`（共 `2+worker_count`，上限
  `MAX_WORKER_RX_EFDS=16`），创建失败整组回退共享 `rx_efd`；
- `5 = ABI_VERSION_REQUEST_SHARD_DIRECT`：协商 Shard-Direct；**当前 `zlstack` 注册强制
  要求 `requested_abi_version >= 5`**，低于 5 直接返回 `NOT_SUPPORTED`（旧数据面已移除）。
- 旧版 daemon/app 对未知位**必须忽略**（append-only 协商纪律）。

### 1.4 批量与 fd 传递要点

- `ACCEPT_BATCH_MAX = 64`：响应固定数组 `conn_ids[64] + queue_ids[64]`；
  v2 追加 `peer_ip4[64] / peer_port[64] / generation[64] / peer_ip6[64][16]`，
  总大小 2504 B（legacy 584 B 兼容），是 `MAX_IPC_RECORD_BYTES` 扩到 4096 的原因；
  每连接附带一对 rx/tx eventfd 经 SCM_RIGHTS 传递（2×64=128 fd，
  低于单条 cmsg ~253 fd 上限）。P0-3 由 16 提升至 64：高并发建连吞吐受
  每往返连接数限制，增大批次减少 accept_ready re-notify ping-pong。
- `CLOSE_BATCH_MAX = 32`（C 宏 `ZSTACK_IPC_CLOSE_BATCH_MAX`）：载荷
  `4(count)+4(reserved)+32×8(conn_ids) = 264 B`，单条 IPC 替代 32 次
  逐连接 close（每次一个 sendmsg 内核往返）。旧客户端继续用 `close_conn=5`
  向后兼容。
- `ShareUmemResp`：daemon 经 SCM_RIGHTS 附带指定 queue 的 UMEM memfd；
  app mmap 后结合 SHM 头部 `lend_queues` 几何直写借出 chunk（见
  [03 §3](03-shm-contract.md#3-umem-直接借出direct-umem-chunk-lending)）。
  载荷中 `umem_chunk_size`（4 KB）与 `ipc.UMEM_HEADROOM`（256 B）供 app
  计算直写地址：`addr = chunk << 12 + headroom`。

### 1.5 Shard-Direct attach（IPC 18，注册后独立 region）

前置：`register_app` 响应已回置 `NEG_CAP_SHARD_DIRECT`（能力位 35）。客户端发送
`shard_direct_attach`（请求载荷精确 16 B），daemon 通过 memfd 创建并初始化 region
（布局见 [03 §10](03-shm-contract.md#10-shard-direct-独立数据面-region布局版本-1)），
响应 `ShardDirectAttachResp`（64 B）并经 `SCM_RIGHTS` 附带 1 个 region memfd。

`ShardDirectAttachReq`（extern，16 B）：

| 偏移 | 字段 | 说明 |
|------|------|------|
| 0 | `requested_layout_version: u32` | 布局版本；0 或 1 接受（默认 1），其他返回 `NOT_SUPPORTED` |
| 4 | `ring_capacity: u32` | 请求环容量；0 使用默认 256；否则须为 2 的幂且 `<= 65536` |
| 8 | `flags: u32` | 保留（客户端应置 0；当前 daemon handler 未校验） |
| 12 | `reserved: u32` | 保留 |

`ShardDirectAttachResp`（extern，64 B）：

| 偏移 | 字段 | 说明 |
|------|------|------|
| 0 | `status: i32` | 0=成功，负值=ABI 错误码 |
| 4 / 6 | `worker_count: u16` / `shard_count: u16` | 实际几何 |
| 8 | `lane_count: u32` | `worker_count * shard_count * 2` |
| 12 | `ring_capacity: u32` / 16 `slot_stride: u32` / 20 `reserved0: u32` | 环容量 / 槽步长 128 / 保留 |
| 24 | `region_size: u64` | 需 mmap 的总字节数 |
| 32 | `layout_hash: u64` | 与 region header 一致的布局指纹 |
| 40 | `lanes_offset: u64` / 48 `slots_offset: u64` | 区域偏移 |
| 56 | `reserved1: u64` | 保留 |

客户端必须校验响应 1 个 fd（成功时）、`region_size != 0`（daemon 侧 `create` 限制
`total_size <= 64 MiB`），mmap 后调用 `shard_direct_shm.validateHeader` 并逐项比对响应中的
几何/偏移/`layout_hash`；任一不匹配即 munmap + close 并失败（fail-closed）。**重复 attach**：
daemon 在 app 已持有 region 时返回 `status=INVALID`（不替换旧 region）；客户端成功 attach 后
调用 `releaseShardDirect()` 替换本地旧映射并关闭旧 fd。

### 1.6 异步事件（Daemon → App）

`AsyncEvent`（`event_type` + 7 B reserved + `handle: u64`）经 async 通道投递；
`AsyncEventType`：`accept_ready=1, connected=2, closed=3, err=4, send_ready=5`。
数据面事件（含 listener 路由）走 SHM 环上的 64 B `Event`（两套面各司其职：
UDS 只做低频控制通知，高频事件收割在 SHM）。

### 1.7 SHM 描述符 flags（环上投递，与控制面共用定义）

`ShmDescriptor`（24 B，见 [03 §4.1](03-shm-contract.md#41-数据环rxtx)）的
`FLAG_FIN=1 / FLAG_RST=2 / FLAG_ERR=4 / FLAG_CONNECTED=8 / FLAG_SEND_READY=16 /
FLAG_LENT=32 / FLAG_UDP=64`。`FLAG_LENT` 置位时 `buf_index` 语义变为
借出 chunk 序号；flags 的高 24 位（bit 8..31，`FLAG_LENT_GEN_MASK=0xFFFFFF00`）
可经 `packLendFlags`/`unpackLendGeneration` 携带借出 generation；
`FLAG_UDP` 表示 conn_id 携带 encoded 目标 IP/端口。

## 2. 管理/遥测协议（mgmt_proto）

供 `zlstackd`（服务端）与 `zlstack-cli`（客户端）共享，保证二进制兼容（由契约生成与布局探针校验）。

> **F9 契约边界**：这是 **Zig↔Zig 纯内部协议**，结构不在
> [zstack_abi.h](../../include/zstack_abi.h) 中声明，因此**不纳入 C↔Zig 布局
> oracle**；尺寸/对齐断言只约束两个 Zig 编译单元。新字段 append-only，两侧同版本重编。

### 2.1 报头与消息类型

`MgmtHeader`（16 B）：`magic("ZLMG") / version(=1) / msg_type / body_len / status /
reserved`；`isValid()` 同时校验魔数与版本。

`MsgType`（u16，按域分段编码）：

| 段 | 请求 | 响应 | 功能 |
|----|------|------|------|
| 0x00xx | `raw_text_cmd` | `raw_text_resp` | 文本命令（向前兼容） |
| 0x01xx | `req_sockets` | `resp_sockets_hdr/chunk/end` | 套接字快照（`ss`） |
| 0x02xx | `req_workers_top` | `resp_workers_top` | 线程/性能看板（`top`） |
| 0x03xx | `req_conntrack` | `resp_conntrack` | 连接统计与热点 |
| 0x04xx | `req_mirror_control` | `resp_mirror_ack` | 抓包镜像控制 |
| 0x05xx | `req_trigger_dump` | `resp_trigger_dump_ack` | 崩溃黑匣子触发 |

### 2.2 定长记录结构

| 结构 | 大小 | 用途与关键字段 |
|------|------|----------------|
| `SocketSnapshotItem` | 72 B | `ss` 条目：local/remote ip+port、netid(6=TCP/17=UDP)、state（0-10 TCP 状态枚举）、shard_id、recv_q/send_q、srtt/rttvar/cwnd/ssthresh/retrans_count/ooo_bytes、app_pid、app_tag[16] |
| `ShardTopItem` | 112 B | `top` 条目：worker/queue/cpu_core；rx/tx pps/bps、loops_per_sec；SPSC 深度与容量、UMEM 用量；**丢包精确归因**五类计数器（checksum_err/ring_full/pool_exhausted/retrans_exhausted/invalid_transition） |
| `ConntrackSummary` | 40 B | 活跃 TCP/UDP/监听数、cps_1s、累计 rx/tx/重传包数 |
| `MirrorControlReq` | 16 B | enable、target（0=None/1=TAP/2=PCAP/3=同时）、sample_ratio、snaplen、filter_port |
| `FlightLogEntry` | 32 B | 飞行记录仪：纳秒时间戳、conn_handle、remote ip/port、`FlightEventType`（1-11：rx_packet_in…assertion_failed）、shard、前后 TCP 状态、seq/ack |

> 注：`SocketSnapshotItem` 源码 docstring 写「64 字节」为历史遗留，实际 comptime
> 断言与测试锁定为 **72 B**（本 Wiki 以断言为准）。

## 3. 注册握手与数据面建立时序（端到端）

以 client 模式（app ↔ zlstackd）为例，控制面（UDS/IPC）与数据面（SHM）的
完整建立过程（消息类型值见 §1.2）：

```text
 App                                   zlstackd (daemon)
  |  connect(UDS)                        |
  |--- register_app(1) {pid, worker_count, min_ring_capacity, requested_abi_version=5}
  |<-- RegisterAppResp {hugepage_path[128], pool_size, rx/tx_ring_offset,
  |                     control_shm_offset/size,
  |                     negotiated_abi_version/ring_capacity/capabilities}
  |                                      |   ← capabilities 含 NEG_CAP_SHARD_DIRECT
  |  open + mmap(hugepage_path)          |   ← 数据面附着（opener 校验 layout_hash，见 03 §8.3）
  |--- shard_direct_attach(18)          |   ← 分配独立 region，SCM_RIGHTS 回 1 个 memfd
  |<-- ShardDirectAttachResp + region fd |   → mmap + validateHeader，失败即拒绝
  |  [可选] share_umem(14)               |   ← SCM_RIGHTS 附带 UMEM memfd（直写借出）
  |--- register_worker(9)               |   ← 分配 AF_XDP 队列
  |                                      |
  |--- bind_port(2)/bind_port_all(8)     |   ← 得 listener Handle
  |     (UDP: bind_udp_port(10))         |   ← 得 UDP 子环偏移
  |                                      |
  |  [accept 路] Daemon → App: accept_ready 事件（SHM 环 64B Event，高频）
  |             或 async_event(6)（UDS，低频通知）
  |--- accept_conn(4) / accept_conn_batch(12) → conn_ids[64]+queue_ids[64]
  |     （每连接附 rx/tx eventfd 经 SCM_RIGHTS，≤128 fd）
  |                                      |
  |  数据收发：Shard-Direct lanes（先 app_tx_submit）  |   ← 不在 UDS 上走，高频面在共享内存
  |                                      |
  |--- set_tls_crypto(15)                |   ← 下发密钥，开启网卡 Inline TLS（见 05 §3）
  |--- close_conn(5) / close_conn_batch(13) |  ← 批量根除 FIN 洪峰拥塞
  |     （或控制环 AppCloseEntry，无锁）    |
  |--- handoff_takeover(11)              |   ← 零停机热接管 old_pid→new_pid
```

分工要点：
- UDS 只做**低频控制/协商**（注册、绑定、能力交换、fd 传递、少量事件通知）；
- **高频数据面与生命周期收割走 SHM 环**（`Event` / `AppAcceptEntry` / `AppCloseEntry`），
  避免每连接一次 `sendmsg` 内核往返（[03 §5](03-shm-contract.md#5-appcontrolshm--跨进程无锁控制环)）。
- 每个请求载荷长度由 `expectedRequestLen(msg_type)` 给出，daemon 侧 fail-closed 校验。

## 4. 相关页面

- 控制环（SHM 面）与 UDS 的分工：[03 §5 AppControlShm](03-shm-contract.md#5-appcontrolshm--跨进程无锁控制环)
- `set_tls_crypto` 载荷结构：[05 §3 Inline TLS](05-net-tls-offload.md#3-inline-tls-硬件卸载tls_offload)
- 管理协议的 CLI 消费侧文档：`../zlstack-cli/docs/`
