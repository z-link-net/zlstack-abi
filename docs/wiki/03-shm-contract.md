# 03 · 共享内存契约

> 真相源：[src/shm_pool.zig](../../src/shm_pool.zig)、
> [src/shm_pool_types.zig](../../src/shm_pool_types.zig)、
> [src/shm_pool_lend.zig](../../src/shm_pool_lend.zig)、
> [src/shm_control.zig](../../src/shm_control.zig)、[src/lease.zig](../../src/lease.zig)、
> [src/shard_direct_shm.zig](../../src/shard_direct_shm.zig)。
> 跨进程几何常量在 C 头中有对应 `ZLSTACK_*` 宏，由布局探针双端锁定（见
> [06 防漂移](06-drift-protection.md)；当前 `ABI_C_PROBE_PASS checks=258`）。

本页描述 daemon（zlstackd）与 app（zlcore/应用运行时）之间基于**共享大页内存**
（HugePage memfd）的数据面与生命周期面契约。

## 1. 池总体布局

`ShmPool` 是 Zig 侧管理结构（打开/映射/读写），**线上契约**是以下区域序列的
偏移与对齐规则。单一权威源为
[shm_pool.zig](../../src/shm_pool.zig) 的 `poolRegionOffsets()`（F3 修复：此前布局
推算被手工复刻三处以保一致，现收敛为唯一函数，creator/consumer 均调用它）：

```text
偏移 0 ┌──────────────────────────┐
       │ ShmPoolHeader            │  magic "ZLSP"，append-only 扩展
       ├──────────────────────────┤  以下每个 region 起始 64 字节对齐
       │ rx_sub_rings [ShmSubRing × shard_count]    │ Per-Shard RX 子环控制块
       │ udp_rx_sub_rings [ShmSubRing × shard_count]│ Per-Shard UDP 子环控制块
       │ rx_ring   [ShmSlot × ring_capacity]        │ Daemon → App（数据 RX）
       │ tx_ring   [ShmSlot × ring_capacity]        │ App → Daemon（数据 TX）
       │ ref_counts [atomic u32 × buffer_count]     │ Buffer 引用计数
       │ free_stack [u32 × buffer_count]            │ 空闲 Buffer 栈
       │ lend_stack [u64 × max_lend_entries]        │ UMEM 借出 Treiber 栈 next 链
       │ close_ring  [ShmCloseSlot  × 65536]        │ 生命周期：关闭请求
       │ udp_rx_ring [ShmUdpDesc × 65536×shard_count]│ UDP 专属 RX 描述符
       │ buffers     [buffer_count × buffer_size]   │ 定长数据槽位区
       │ control_shm [AppControlShm]                │ 无锁生命周期控制环（§5）
       └──────────────────────────┘ 总大小向上取 2 MB 大页对齐
```

关键几何常量（Zig ↔ C 宏逐项双端锁定）：

| 常量 | 值 | C 宏 |
|------|-----|------|
| `MAX_SHM_SHARDS` | 16 | `ZLSTACK_MAX_SHM_SHARDS`（硬上限；实际池数量由 `header.shard_count` 决定，2 的幂） |
| `MAX_AF_XDP_QUEUES` | 4 | `ZLSTACK_MAX_AF_XDP_QUEUES` |
| `MAX_LEND_STACK_PER_QUEUE` | 16384 | `ZLSTACK_MAX_LEND_STACK_PER_QUEUE` |
| `LIFECYCLE_RING_CAPACITY` | 65536 | `ZLSTACK_LIFECYCLE_RING_CAPACITY` |
| `DEFAULT_UDP_SUB_RING_CAPACITY` | 65536 | `ZLSTACK_DEFAULT_UDP_SUB_RING_CAPACITY` |
| `INVALID_CHUNK_U32` | 0xFFFFFFFF | `ZLSTACK_INVALID_CHUNK_U32` |
| `ACCEPT_PAD_HEADER_SIZE` | 576 | `ZLSTACK_ACCEPT_PAD_HEADER_SIZE` |
| `INVALID_LEASE_ID` | 0 | `ZLSTACK_INVALID_LEASE_ID` |

旧 `LEGACY_HEADER_SIZE = 3712` 与池内 accept ring 已删除；accept 统一走 `AppControlShm`，ABI `ShmPool` opener 只接受当前 `layout_hash`。

### 布局指纹（fail-closed 的跨进程版本守卫）

`ShmPoolHeader.layout_hash`（append-only 字段）由 `computeLayoutHashForShards(shard_count)` 计算
（`computeLayoutHash()` 保留为默认 4 shard 的兼容入口）：
FNV-1a 64 位，折叠 `POOL_LAYOUT_VERSION`、`MAX_SHM_SHARDS`、实际 `shard_count`、全部几何常量、
11 个关键类型的 size/align **及每个字段的 offset**（F4：全量折叠而非抽样）。规则：

- creator 初始化时写入指纹；ABI `ShmPool` opener 对任何不匹配值（包括零）**拒绝映射**；
  zlcore 的 `mapRegisteredPool` 已调用 `validateMappedPool`，与 ABI opener 同一校验路径；
- 任何影响共享内存布局的改动必须同步 bump `POOL_LAYOUT_VERSION`；
- 当前基线（`POOL_LAYOUT_VERSION = 7`、Header 3328B、默认 4 shard 的
  `layout_hash = 10807942269617648500`、各字段 offset）由
  [src/shm_layout_test.zig](../../src/shm_layout_test.zig) 冻结；有意变更需同 PR 更新基线与迁移说明。
- v7 追加 `app_sleep_slots[17]`（每项 64B cacheline，offset 2240..3328），既有字段 offset 不变。

## 2. ShmPoolHeader 字段分组

Header 为 `extern struct`，全部跨进程同步字段是 `std.atomic.Value` 且逐 64 B
缓存行隔离；新字段一律追加在末尾（`_hdr_pad` 保证 header 恒为 64 的倍数）。

| 分组 | 字段 | 说明 |
|------|------|------|
| 身份 | `magic`("ZLSP") `version` `pool_size` `buffer_count` `buffer_size` | 池元信息 |
| 主环游标 | `rx_write/read_index`、`tx_write/read_index`、`ring_capacity/mask` | 聚合 RX/TX 环 |
| 分配器 | `alloc_lock`、`free_stack_top`、`alloc_lock_holder` | Buffer 分配自旋锁 + 持锁者身份（§6 崩溃救援） |
| 唤醒优化 | `flags`（`DAEMON_SLEEPING`/`APP_TX_PENDING`/`DAEMON_WAKE_AWARE`）、legacy `app_sleeping_count`、`app_sleep_slots[17]`（v7） | need_wakeup：v7 起 app 睡眠状态用每 worker 独占 cacheline 槽位，写侧无 flags/count RMW；旧 flags 睡眠位与计数保留 offset 但 deprecated |
| UMEM 借出 | `lend_free_head`、`lend_chunk_base/count`、`umem_chunk_size`、`umem_size`、`lend_queues[4]`、`lend_queue_count` | 见 §3 |
| 生命周期环 | `close_write/read_index`、`lifecycle_ring_capacity/mask` | 池内 close ring；accept 在 `AppControlShm`（§4） |
| 分片子环 | `shard_count`、`sub_ring_capacity/mask`、`udp_sub_ring_capacity/mask`；子环控制块为紧随头部的动态 region `rx_sub_rings[]` / `udp_rx_sub_rings[]` | Per-Shard SPSC 子环（v6 起消除固定 4 数组，支持 1..=16） |
| TX 模式 | `lend_tx_mode` | Lend Arbiter 水位仲裁：`copy`（保守默认）/ `zero_copy`（§3.3） |
| 统计暴露 | `session_lookup_hits/misses`、`session_inserts/evictions` | daemon 每秒快照，app 只读 |
| 崩溃修复 | `layout_hash`、`tx_batch_claimant`、`close_batch_claimant` | 批量预留者 pid（§6） |

## 3. UMEM 直接借出（Direct UMEM Chunk Lending）

P0-TASK15/16：daemon 把一小批 UMEM chunk（4 KB/块，载荷起点前有
`UMEM_HEADROOM = 256` B 头部空间）借给 app。app 直写共享 UMEM 映射，
TX 环上仅回 `FLAG_LENT` 描述符（`buf_index` = chunk 序号），daemon 零拷贝
直接提交网卡。

### 3.1 Treiber 栈与 ABA 免疫

空闲 chunk 栈栈顶用 `packHead(tag, chunk)` 打包为 u64：高 32 位 `tag` 是版本号，
每次 pop/push 使 tag `+1`，CAS 失败即重试 —— `(version, chunk_id)` 组合免疫 ABA。
队列 `queue_id` 越界时自动回退到 queue 0 的遗留单队列几何（`lend_free_head`）。

### 3.2 双重归还防护（P2-ABI-2026-10 t11）

不变式：`free_count ≤ chunk_count`。归还路径 O(1) 拒绝两类重复归还：
1. `free_count` 已满仍归还 → 拒绝并告警；
2. 栈顶即待归还块 → 幂等丢弃（再入栈会形成自环节点，pop 后无限循环）。

### 3.3 Lend Arbiter 与 resetLendPool

- 每队列 `LendQueueGeometry.free_count` 是水位采样源；daemon 依据池耗尽风险
  发布 `lend_tx_mode`（`copy`/`zero_copy`），app 侧 acquire 读——旧版 app 不感知
  该字段，行为等同 `copy`（版本守卫）。
- App 崩溃（kill -9/SIGSEGV）后其持有的借出 chunk 无法走正常 completion 归还：
  Cascade Reaper 调用 `resetLendPool()` 整池重建空闲栈、复位 `free_count`
  并把模式打回 `copy`。**必须在 app 停止访问池之后调用**。

## 4. 环结构与同步模式

### 4.1 数据环（RX/TX）

- 槽位 `ShmSlot { sequence: atomic u64 align(64), desc: ShmDescriptor }`
  —— sequence 序列号防 ABA/覆盖冲突（Disruptor 模式）。
- 载荷描述符 `ShmDescriptor`（24 B，定义在
  [ipc.zig](../../src/ipc.zig)，C 侧 `zlstack_shm_desc_t`）：
  `conn_id / buf_index / offset / len / flags`，
  flags：`FIN=1, RST=2, ERR=4, CONNECTED=8, SEND_READY=16, LENT=32, UDP=64`。
- Per-Shard 子环 `ShmSubRing`（rx/tx read/write index + drain/push 锁）支持
  Daemon Shard i → App 的 SPSC 直推；`drainRxRingForWorker` 带 worker 归属校验。
- UDP 专属描述符 `ShmUdpDesc`（32 B）：`slot_id / data_offset / data_len /
  src_ip / src_port / dst_port / flags / gso_size`；
  flags 见 `UdpDescFlags`（`CHECKSUM_OK / GSO_SEGMENT / GRO_AGGREGATED / IPV6`）。

### 4.2 批量生产的 claim 协议

`txPushBatch` / `closePushBatch` 采用「生产者 CAS 预留 N 槽 → 写
`tx_batch_claimant`/`close_batch_claimant` = pid → 逐槽发布 → 清零」。
生产者中途崩溃会留下「已 claim 未发布」死槽令消费端永久冻结，由 §6 修复。

### 4.3 生命周期槽位

池内 close ring 使用 sequence 模式槽位：
`ShmCloseSlot`（sequence + conn_id）。API：`closePushBatch` / `closePopBatch`。

### 4.4 Buffer 引用计数与水位

- `allocBuffer` / `retainBuffer` / `releaseBuffer`（refcount 语义；对零 refcount
  的重复/游离 release 幂等忽略并告警）；批量版 `allocBufferBatch` / `releaseBufferBatch`。
- 水位仲裁：`WatermarkLevel { normal, warning, critical }`，
  `allocBufferWithWatermark(allow_critical)` 在 critical 水位默认拒绝分配（背压）；
  `getStats()` 返回 total/free/used/usage_ratio/watermark。
- Slab 分级分配：`SlabClass` 512B / 2KB / 8KB / 64KB 四档
  （`allocSlabWithWatermark` / `getSlabSlice` / `releaseSlab`）。
- RX 预留两段式：`rxReserve()` 返回 `RxReservation`，`commit(desc)` 发布或
  `cancel()` 撤销，避免占槽不发布。

## 5. AppControlShm — 跨进程无锁控制环

真相源：[shm_control.zig](../../src/shm_control.zig)。目标：Accept/Close 不再依赖
UDS 串行 IPC，Daemon Shard（单生产者）直推、App（单消费者）批量无锁消费。

### 5.1 条目布局（C 头已声明，纳入布局探针）

| 结构 | 大小 | 字段要点 |
|------|------|----------|
| `AppAcceptEntry` | **128 B**（跨 2 条缓存行） | conn_id、listener_id、local/remote `SocketAddr`（各 32 B）、rx/tx_ring_offset、shard_id、queue_id、flags、24 B pad |
| `AppCloseEntry` | **32 B**（一行容 2 条） | conn_id、shard_id、flags（`FLAG_FIN=0` / `FLAG_RST=1`）、20 B pad |

### 5.2 环头部与协商元数据

头部游标全部 `align(64)` 且 offset 由 comptime 逐字段锁定：

```text
0    accept_write_index   64   accept_read_index   128  accept_drop_count
192  close_write_index    256  close_read_index    320  close_drop_count
384  app_sleeping_count   448  daemon_sleeping_flags
512  magic("ZLSC")  516 abi_version  520 capabilities  528 ring_capacity  532 ring_mask  536 reserved[36]
576  ← ACCEPT_PAD_HEADER_SIZE：accept_entries 数据区入口
```

- 魔数 `SHM_MAGIC = "ZLSC"`（与 IPC 根魔数 "ZLST"、管理协议 "ZLMG" 区分，F7）。
- **ABI v1**：固定容量 32768；**ABI v2**：动态容量 65536/131072（2 的幂），
  置 `SHM_CAP_DYNAMIC_RING`（bit 0）能力位。v2 下 `getCloseEntries()` 按运行时
  `ring_capacity` 重算 close 区偏移（与 `calculateTotalSize` 同源）。
- 协商位段与 `ipc.NEG_CAP_DYNAMIC_RING` 同一数值来源，经 RegisterAppResp 交换。

### 5.3 SPSC 语义

`pushAcceptBatch` / `popAcceptBatch` / `pushCloseBatch` / `popCloseBatch`：
- 单生产者写 `.release`，单消费者读 `.acquire`，游标单调无回绕（u64 减法求深度）；
- Accept 环满时截断部分推入并累计 `accept_drop_count`（丢弃可观测）；
- 水位监控：`getAcceptDepth` / `isAcceptWatermarkHigh(pct)` / `peekAcceptListenerId`。

## 6. 崩溃一致性机制汇总

| 故障 | 现象 | 修复机制（ shm_pool.zig / lease.zig） |
|------|------|----------------------------------------|
| 持 `alloc_lock` 进程死亡 | 全池分配冻结 | `alloc_lock_holder` 编码 pid（`encodeLockHolder`）；`processIsAlive`（kill(pid,0)）探测后 `breakStuckPoolLocks()` 强制破锁 |
| 持 shard 锁进程死亡 | 分片环冻结 | `breakStuckShardLocks()` 无条件清零（supervisor 兜底） |
| TX/close 批量 claimant 中途死亡 | 已 claim 未发布的死槽令消费端冻结 | 任意观察者检测到 claimant 已死 → `repairTxBatchClaimant()` / `repairCloseBatchClaimant()` 裁剪 write_index 定稿 |
| App 崩溃遗留借出 chunk | UMEM 池泄漏 | `resetLendPool()`（Reaper，见 §3.3） |
| 租约晚到/重复归还 | 槽位复用后误消费新租约（ABA） | LeaseId 内嵌 generation，归还校验（§7） |
| 生产者持锁崩溃 | push 路径无限热旋烧核 | `tryLockBounded(max_spins)`：有界自旋后返回 false → 转化为背压 |

## 7. 租约 (Lease)

真相源：[lease.zig](../../src/lease.zig)。零拷贝 RX 切片的生命周期契约。

### 7.1 LeaseId — 64 位全局租约 ID

```text
bits 48-62 : generation —— 槽位每次借出自增；归还时校验一致，消灭槽位复用 ABA
bit  63    : 保护位（保证 encode 结果非 0；0 = INVALID_LEASE_ID 哨兵）
bits 32-47 : worker_id  —— 16 位；SDK 端 0xFFFF 复用为「未跟踪」哨兵
bits  0-31 : slot_index —— 32 位槽位下标
```

### 7.2 ZlstackBuf — 32 B 零拷贝切片描述符

`ptr / len / capacity / lease_id / flags / reserved`，C 侧 `zlstack_buf_t`。
`BufFlags`：`FIN=1<<0`、`RST=1<<1`、`LENT_UMEM=1<<2`（直写 UMEM 借出块）、
`PUSH_NOW=1<<3`（立即刷新发包 NODELAY）。

### 7.3 LeaseTracker — 进程内租约跟踪表

**非 SHM 线格式**（进程内表；跨进程唯一终结者协议由台账 F08 裁决）。
容量 `MAX_LEASES = 65536`，`LeaseEntry` 严格 32 B（conn_id、borrowed_pid、state、
borrowed_timestamp_ns、reserved 兼作 generation 存储）。

- **线程安全（P2，TOCTOU 修复）**：状态检查与 entry 写入在同一把分片锁内完成；
  `active_count` 保留原子读供无锁监控。
- **分片自旋锁**：256 片 × 每片 256 槽，`SlotMutex` 强制独占一整条 64 B 缓存行
  （comptime 断言 `@sizeOf == 64`，防相邻分片锁 false sharing）；
  短临界区自旋 + 超阈值让出 CPU。
- API：`markBorrowed` / `markReturned` / `markReturnedG`（带 generation 校验）/
  `markReturnedFor`（conn_id + generation 双校验）/
  `reclaimOrphansByPid`（进程死亡回收）/ `findTimedOutLeases`（超时熔断枚举）。

## 8. ShmPool Zig API 速查与创建/附着时序

> 以下签名逐条摘自 [shm_pool.zig](../../src/shm_pool.zig)（`pub fn`），
> 供消费方查表；实际实现位于 `../zlstack`（daemon）与 `../zlcore`/app。

### 8.1 生命周期与布局

| API | 签名要点 | 用途 |
|-----|----------|------|
| `createOrOpen` | `(path, buffer_count, buffer_size, ring_capacity, is_creator) !Self` | 建池（creator=true）或附着既有池（false） |
| `createOrOpenWithControlCapacity` | 额外传入 `control_capacity`、`shm_abi_version` | 指定控制环容量/ABI 版本 |
| `poolRegionOffsets` | `(buffer_count, buffer_size, ring_capacity, control_capacity) PoolRegionOffsets` | **唯一权威布局源**（F3）；creator/consumer 均调用 |
| `calculateRequiredSize` | `(...) usize` | 映射字节数，向上 2 MB 大页对齐（见 [10 §2](10-performance-concurrency.md#2-环容量与寻址2-的幂不变式)） |
| `computeLayoutHash` | `comptime`求值 | 指纹生成/校验（§1） |
| `close` | `(*Self) void` | 解除映射并释放路径副本 |

### 8.2 数据面 / Buffer / 生命周期

| 分类 | API |
|------|-----|
| Buffer 分配 | `allocBuffer` / `allocBufferWithWatermark(allow_critical)` / `retainBuffer` / `releaseBuffer`；批量 `allocBufferBatch` / `releaseBufferBatch` |
| Slab 分级 | `allocSlabWithWatermark(class, …)` / `getSlabSlice(class, buf_idx)` / `releaseSlab`（`SlabClass` 512B/2KB/8KB/64KB） |
| RX 消费 | `rxReserve() ?RxReservation`（两段式 commit/cancel）/ `rxPopBatch` / `drainRxRing` / `drainRxRingForWorker(caller_worker_id, …)`（归属校验） |
| TX 生产 | `txPushBatch(descs)`（claim 协议 §4.2）/ `txPopBatch` |
| UDP | `udpPopBatch` / `drainUdpSubRingForWorker` |
| 生命周期环 | `closePushBatch` / `closePopBatch`（accept 在 `AppControlShm`） |
| 观测 | `getStats() ShmPoolStats`（total/free/used/usage_ratio/watermark） |
| 崩溃救援 | `breakStuckPoolLocks` / `breakStuckShardLocks` / `repairTxBatchClaimant` / `repairCloseBatchClaimant` / `resetLendPool`（§6） |

### 8.3 creator 与 opener 初始化时序

```text
creator (daemon)                          opener (app)
  |  poolRegionOffsets(...)  -> 各区域偏移     |
  |  memfd/open + 对齐 2MB mmap               |
  |  header.magic="ZLSP" version=...          |
  |  header.layout_hash = computeLayoutHash() |
  |  init rings / AppControlShm               |
  |  ---- hugepage_path 经 IPC 下发 ---->      |
  |                                           |  open + mmap 同一 path
  |                                           |  校验 magic=="ZLSP"
  |                                           |  校验 layout_hash
  |                                           |     ├─ 匹配 -> poolRegionOffsets 定位区域
  |                                           |     └─ 不匹配（含 0） -> 拒绝映射
```

关键约束：ABI `ShmPool` opener 使用 `poolRegionOffsets()` 并拒绝零指纹；
`zlcore` 的注册映射路径已改为调用 `ShmPool.validateMappedPool`，同样 fail-closed，
迁移限制见 [09 §3](09-versioning-migration.md)。

## 9. 数据面报文生命周期走查（端到端）

把本页各结构串成一次真实收发（client 模式，高频面走 SHM，低频面走 UDS）：

### 9.1 RX（网卡 → 应用）

```text
网卡收包 → daemon 落 UMEM/buffers → 组 ShmDescriptor{conn_id,buf_index,offset,len,flags}
  └─ 推入 per-shard rx_sub_ring（ShmSlot{sequence,desc}，§4.1）
        ↓  App 侧批量收割
App: drainRxRingForWorker(worker_id) / rxPopBatch → 取回 N 条 desc
        ↓  转成 64B Event（[02 §3](02-core-types.md#3-event--64-字节事件结构)）
Event{recv_ready, data=载荷只读指针, data_len} 经 completion 交付
        ↓  应用只读处理后归还
App: zstack_buf_release(handle)（拷贝通道） 或 借出零拷贝走 §9.3
buffer ref_count 归零→回 free_stack 复用（§4.4）
```

- `sequence` 保证只读到**已发布**的槽（Disruptor）；worker 归属校验防错取。
- `data` 指针生命周期到下次 poll/显式 release 为止（[01 §7](01-architecture.md#7-线程与生命周期契约摘要)）。

### 9.2 TX（应用 → 网卡，拷贝通道）

```text
App: allocBuffer/allocBufferWithWatermark 取槽位→写载荷（水位 critical 默认拒分=背压）
App: txPushBatch([ShmDescriptor…]) → claim 协议（CAS 预留 N 槽 + 登记 claimant=pid，§4.2）
Daemon: txPopBatch 取 desc → 拷贝到网卡发送描述符→提交
```

### 9.3 TX（零拷贝直写，UMEM 借出，§3）

```text
前置：App 经 share_umem(14) mmap UMEM（结合 header.lend_queues 几何）
App: zstack_alloc_tx_buf(conn,max_len,&buf) 借得一个 UMEM chunk（LeaseId 内嵌 generation，§7.1）
App: 直写 buf.ptr（载荷前 UMEM_HEADROOM=256B）→ zstack_send_commit
App: tx_ring 回一条 FLAG_LENT=32 的 desc，buf_index = chunk 序号
Daemon: 零拷贝直接提交网卡（不 memcpy）
网卡 completion → 归还 chunk 入 Treiber 栈（§3.1）；App 崩溃遗留由 resetLendPool 回收（§6）
```

> 拷贝 vs 直写由 daemon 依据水位发布 `lend_tx_mode`（`copy`/`zero_copy`，§3.3）；
> 旧版 App 不感知该字段，行为等同 `copy`（版本守卫）。

## 10. Shard-Direct 独立数据面 region（布局版本 1）

> 真相源：[src/shard_direct_shm.zig](../../src/shard_direct_shm.zig)、
> [src/ipc.zig](../../src/ipc.zig)（`ShardDirectAttachReq/Resp`）。
> 该 region 由 daemon 通过 `shard_direct_attach`（IPC 18，见 [04 §1.5](04-control-plane.md)）
> 以 memfd 下发，**独立于 App SHM 池**：不占池内区域、不改变 `POOL_LAYOUT_VERSION = 7`
> 与池 `layout_hash`，也不参与 `ShmPool.validateMappedPool` 校验。

### 10.1 布局几何

```text
ShardDirectRegion
├─ header            ShardDirectRegionHeader   128 B（offset 0）
├─ lanes[lane_count] ShardDirectLaneControl    256 B each（offset = lanes_offset = 128）
└─ slots[lane_count][ring_capacity]            SLOT_BYTES = 128 B each（offset = slots_offset）

lane_index(worker, shard, kind) = (worker * shard_count + shard) * 2 + kind
lane_count = worker_count * shard_count * 2     // 每对 (worker, shard) 两条 lane
lanes_offset  = @sizeOf(ShardDirectRegionHeader) = 128
lanes_bytes   = lane_count * 256
slots_offset  = alignForward(lanes_offset + lanes_bytes, 64)
slots_bytes   = lane_count * ring_capacity * 128
region_size   = slots_offset + slots_bytes
```

| 常量 | 值 |
|------|-----|
| `SHARD_DIRECT_MAGIC` | `"ZLSD"`（`0x5A4C5344`，见 `contract.magic.shard_direct`） |
| `LAYOUT_VERSION` | `1` |
| `MAX_LANES` | `64`（`worker_count * shard_count * 2` 上限） |
| `DEFAULT_RING_CAPACITY` | `256`（非 0 时必须为 2 的幂且 `<= 65536`） |
| `SLOT_BYTES` | `128`（描述符 64 B + 64 B 槽位间隔） |
| `MAX_RING_CAPACITY` | `65536`（`ring_capacity` 上限） |
| 工作方/分片上限 | `worker_count`、`shard_count` 均在 `1..max_shm_shards`（默认 16，`contract.defaults`）且 `worker_count * shard_count * 2 <= MAX_LANES=64` |

默认几何（`worker_count=4`、`shard_count=4`、`ring_capacity=256`，测试冻结）：

| 字段 | 值 |
|------|-----|
| `lane_count` | 32 |
| `lanes_offset` / `lanes_bytes` | 128 / 8192 |
| `slots_offset` / `slots_bytes` | 8320 / 1048576 |
| `region_size` | 1056896 |
| `layout_hash` | `0x381c1698385bf6a0` |

`layout_hash` 为 FNV-1a 64（offset basis `0xcbf29ce484222325`），按序折叠 `magic`、
`LAYOUT_VERSION`、`worker_count`、`shard_count`、`ring_capacity`、`slot_stride`、`lane_count`、
`lanes_offset`、`lanes_bytes`、`slots_offset`、`slots_bytes`、`total_size`（共 12 个字段；
`ring_mask` 由容量推导，不单独参与）。`validateHeader` 逐项 fail-closed 校验并重算 hash。

### 10.2 `ShardDirectRegionHeader`（128 B）

| 偏移 | 字段 | 说明 |
|------|------|------|
| 0 | `magic: u32` | `"ZLSD"` |
| 4 | `layout_version: u32` | `1` |
| 8 | `lane_count: u32` | `worker_count * shard_count * 2` |
| 12 | `slot_stride: u32` | `128` |
| 16 / 18 | `worker_count: u16` / `shard_count: u16` | 几何 |
| 20 / 24 | `ring_capacity: u32` / `ring_mask: u32` | 每 lane 环容量与掩码 |
| 28 / 30 | `app_id: u16` / `reserved0: u16` | 归属 App |
| 32 | `app_generation: u64` | 与 app 实例代际绑定 |
| 40 / 48 | `lanes_offset: u64` / `slots_offset: u64` | 区域偏移 |
| 56 | `region_size: u64` | 总字节数 |
| 64 | `layout_hash: u64` | 布局指纹 |
| 72 | `reserved[56]u8` | 保留（append-only） |

### 10.3 `ShardDirectLaneControl`（256 B，每条 lane 4 条 cache line）

| 偏移 | 字段 | 说明 |
|------|------|------|
| 0 | `write_index: atomic(u64)` align 64 | 生产者游标 |
| 64 | `read_index: atomic(u64)` align 64 | 消费者游标 |
| 128 / 132 | `capacity: u32` / `mask: u32` | 容量 / 掩码（2 的幂） |
| 136 / 138 | `worker_index: u16` / `shard_index: u16` | lane 归属 |
| 140 / 141 / 142 | `kind: u8`（`LaneKind`）/ `flags: u8` / `_pad[2]` | `app_tx_submit = 0`、`app_result_release = 1` |
| 144 | `epoch: u64` | 写入 `app_generation` |
| 152 | `reserved[104]u8` | 保留；第 4 条 cache line 起点 192 存放跨进程唤醒字（§10.5） |

初始化时 `write_index`、`read_index` 均为 0，`epoch` 置 `app_generation`；游标单调递增，
槽位为 `index & ring_mask`。

### 10.4 `ShardDirectSubmitDesc`（64 B）与提交语义

| 偏移 | 字段 | 说明 |
|------|------|------|
| 0 | `conn_id: u64` | 连接 ID |
| 8 / 12 | `submit_seq: u32` / `generation: u32` | 提交序号 / 连接代际（防 ABA） |
| 16 / 20 / 24 | `buf_index: u32` / `buf_offset: u32` / `len: u32` | 载荷引用 |
| 28 / 30 | `worker_index: u16` / `shard_index: u16` | 提交方 |
| 32 / 34 | `flags: u16` / `kind: u8`（`SubmitKind`） | `copy_tx = 0`、`lent_tx = 1` |
| 35 | `reserved0: u8` | 保留 |
| 36 | `reserved1[28]u8` | 保留；其中 `[0..8]` 约定为 LE u64 `enqueueNs`（0=未采样，观测用，不改布局/hash） |

提交路径约定：生产者写 `slots[slot]` → release 发布 `write_index` → 在 lane 唤醒字执行
futex `WAKE`；消费者 acquire 读取 `write_index` 后消费并推进 `read_index`。禁止 CAS 抢占槽位
（SPSC 唯一生产/消费归属由 lane 坐标确定）。

### 10.5 跨进程唤醒字与认领位

`shardWakeSeqPtr(region, layout, shard_index)` 返回该 shard 对应 **worker-0** 的
`app_tx_submit` lane（`lane_index = shard * 2 + app_tx_submit`）偏移 192 的 `atomic(u32)`
（独占第 4 条 cache line，futex `WAIT`/`WAKE` 非 private 共享映射）；
`shardWakeClaimedPtr` 返回同一 lane 偏移 196 的保留认领位（历史语义；当前生产路径不读写，
仅测试覆盖）。`shard_index` 越界时两个指针函数返回 `null`。

纪律：**生产者不得依据 claimed 位跳过通知**——独立布尔位无法区分睡眠周期，迟到的上一周期
认领会抑制当前已阻塞 waiter 的唯一 `WAKE`；当前实现保留该布局字段但不再用它做通知准入。
唤醒字 `wake_seq` 由每轮 `WAKE` 递增，消费者在 `WAIT` 前以 `wake_seq` 为比较值。

> 该唤醒约定与 App 池 v7 的 `app_sleep_slots[17]` / per-worker RX eventfd 是两套独立机制：
> Shard-Direct region 服务 app→daemon 的 TX 提交唤醒；池睡眠槽服务 daemon→app 的 RX 唤醒。

### 10.6 消费方接线现状（核查于 2026-12-31）

- 本仓只定义布局、常量与校验函数；region 的创建、fd 下发与映射在 `zlstack`/`zlcore`。
- 当前 `zlstack` 注册流程强制要求 `requested_abi_version >= 5` 并回置 `NEG_CAP_SHARD_DIRECT`，
  `shard_direct_attach` 已接入 daemon handler 与 zlcore `attachShardDirectIn`；
  zlcore 在 `initRuntime` 中校验能力位并 attach/映射/`validateHeader`。
- `zlstack/src/io/shard_direct_route.zig`（路由快照预实现）尚未接入生产数据路径；
  app TX 消费与 RX pull-only 路径见 zldoc 04/05 与 zlstack Wiki。

## 11. 相关页面

- 控制环如何与 UDS 注册流程协同（能力协商、offset 交付）：
  [04 控制面协议](04-control-plane.md)
- `SocketAddr` 布局：[05 网络地址与硬件卸载](05-net-tls-offload.md)
- 几何常量的双端机器校验：[06 布局防漂移与 CI 门禁](06-drift-protection.md)
- 池 API 的单元测试行为样例：[src/shm_pool_test.zig](../../src/shm_pool_test.zig)、
  [src/shm_control_test.zig](../../src/shm_control_test.zig)
