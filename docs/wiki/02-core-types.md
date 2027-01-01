# 02 · 核心类型契约

> 本页覆盖 v1 ABI 的五大基础类型。所有断言均由双层机器校验锁定：
> Zig 端 comptime/测试（[src/lib.zig](../../src/lib.zig) 的 drift 测试段）与
> C 端探针（[tests/abi_layout_probe.c](../../tests/abi_layout_probe.c) vs
> [src/c_layout_oracle.zig](../../src/c_layout_oracle.zig)）。

## 1. Handle — 64 位句柄

真相源：[src/handle.zig](../../src/handle.zig)；C 侧 `zlstack_handle_t`（`uint64_t`）。

位布局（wire-stable，必须与 C 完全一致）：

```text
bit  0-46 : local index —— per-shard 句柄表下标，编码时 +1（0 留给 INVALID 哨兵）
bit 47    : type tag    —— 0 = conn，1 = listener
bit 48-63 : shard index —— 0-65535
```

- `Handle.INVALID = 0`；v1 有效性判定即「非 0」。
- 编码 `Handle.encode(typ, local_id: u64, shard_idx: u16) u64`，
  解码 `decodeType` / `decodeShard` / `decodeLocalId`（`+1` 在解码时还原）。
- v1 容量上限：单 shard 最多 2^47 个本地条目，全程最多 65536 个 shard。
- C 侧别名 `zlstack_listener_t` / `zlstack_conn_t` / `zlstack_udp_t` 均为同一底层 `uint64_t`。
- 生态纪律：下游只允许 type alias，禁止再定义新的 Handle 结构体（见
  [01 架构 §3](01-architecture.md#3-单一真相源纪律p1-架构决策)）。

验证：`handle.zig` 内的往返测试 + [lib.zig](../../src/lib.zig)
`"drift: Handle encoding is wire-stable"`（bit pattern 逐位比对）。

## 2. Error — 统一错误码

真相源：[src/error.zig](../../src/error.zig)；C 侧 `zlstack_error_t`（`int`）+ `ZLSTACK_*` 宏。

`enum(c_int)`，值永不复用、只增不改：

| 值 | Zig | C 宏 | 语义 |
|----|-----|------|------|
| 0 | `SUCCESS` | `ZLSTACK_SUCCESS` | 成功 |
| -1 | `WOULD_BLOCK` | `ZLSTACK_ERROR_WOULD_BLOCK` | 会阻塞，需重试（非真错误） |
| -2 | `BAD_FD` | `ZLSTACK_ERROR_BAD_FD` | 非法 fd/handle |
| -3 | `NO_MEMORY` | `ZLSTACK_ERROR_NO_MEMORY` | 内存不足 |
| -4 | `INVALID` | `ZLSTACK_ERROR_INVALID` | 参数无效 |
| -5 | `NOT_SUPPORTED` | `ZLSTACK_ERROR_NOT_SUPPORTED` | 不支持 |
| -6 | `BACKEND_UNAVAILABLE` | `ZLSTACK_ERROR_BACKEND_UNAVAILABLE` | 后端不可用 |
| -7 | `CONN_RESET` | `ZLSTACK_ERROR_CONN_RESET` | ECONNRESET |
| -8 | `TIMED_OUT` | `ZLSTACK_ERROR_TIMED_OUT` | ETIMEDOUT |
| -9 | `CONN_REFUSED` | `ZLSTACK_ERROR_CONN_REFUSED` | ECONNREFUSED |
| -10 | `ADDR_IN_USE` | `ZLSTACK_ERROR_ADDR_IN_USE` | EADDRINUSE |
| -11 | `CLOSED` | `ZLSTACK_ERROR_CLOSED` | EPIPE/已关闭 |
| -12 | `BUFFER_TOO_SMALL` | `ZLSTACK_ERROR_BUFFER_TOO_SMALL` | ENOBUFS/EMSGSIZE |
| -13 | `DNS_NOT_CONFIGURED` | `ZLSTACK_ERROR_DNS_NOT_CONFIGURED` | daemon 尚未配置 DNS 服务器 |
| -99 | `UNKNOWN` | `ZLSTACK_ERROR_UNKNOWN` | 兜底，永不复用 |

`Error.fromZigError(anyerror) Error` 是 Zig `anyerror` → ABI 错误码的**唯一映射入口**
（未命中已知变体一律落到 `UNKNOWN`），杜绝平行错误枚举。

## 3. Event — 64 字节事件结构

真相源：[src/event.zig](../../src/event.zig)；C 侧 `zlstack_event_t`（含编译期
`sizeof == 64` 断言）。

```text
偏移  字段                  说明
0     event_type (u32)      EventType，1-8
4     listener_id_lo32     listener 路由：accept_ready 携带 listener_id 低 32 位；
                           其余事件为 0（占据历史对齐 padding 位，布局不变）
8     conn_id (u64)         关联连接/监听器句柄
16    data_len (u64)        数据长度
24    data (ptr, 8B)        数据指针，可为 NULL
32    reserved[8] (u32)     32 B 保留区，未来 append 用
```

`EventType`（Zig 端 lower_case，C 端 `ZLSTACK_EVENT_*` UPPER_CASE，数值同契约；C typedef 为 `zlstack_event_type_t`，见 `include/zstack_abi.h`）：

| 值 | 名称 | 语义 |
|----|------|------|
| 1 | `accept_ready` | 有新连接可接受 |
| 2 | `recv_ready` | 可读数据就绪 |
| 3 | `send_ready` | 发送窗口可用 |
| 4 | `closed` | 连接已关闭 |
| 5 | `err` | 错误 |
| 6 | `connected` | 连接建立完成 |
| 7 | `udp_recv_ready` | UDP 数据报就绪 |
| 8 | `reset` | 连接被重置（v1.1 追加） |

> 历史注：32 字节遗留 `ZlstackEvent` 已删除，事件契约唯一真相源即本 64 字节 `Event`
> （见 [lib.zig](../../src/lib.zig) 「阶段二新增」注释）。

## 4. Config — 56 字节运行时配置

真相源：[src/config.zig](../../src/config.zig)；C 侧 `zlstack_config_t`
（含 `sizeof == 56` 断言与 `ZLSTACK_CONFIG_DEFAULT` 初始化宏）。

```text
偏移  字段               类型      默认值
0     workers            u16       1
2     port               u16       0
4     max_connections    u32       65536
8     buffer_size        u32       2048
12    rx_batch_size      u32       64
16    tx_batch_size      u32       64
20    close_timeout_ms   u32       10000
24    reserved[4]        u64       0（32 B，未来 append）
```

抽象层纪律：TOML 加载配置、KV 抽象、HTTP server 配置等**不是** `zabi.Config` 的镜像，
必须使用领域名（`ZlstackConfig` / `AppConfig` / `ServerConfig`）避免歧义。

## 5. Capability — 能力位与元数据

真相源：[src/metadata.zig](../../src/metadata.zig)；C 侧 `ZL_ABI_CAP_*` 宏，
bit 位置一经发布永不复用。

| bit | 能力 | 分组 |
|-----|------|------|
| 0 | `ZERO_COPY` | 后端（bit 0-7）—— **frozen**：所有编译都保证 |
| 1 | `AF_XDP` | 后端 |
| 2 | `DPDK` | 后端 |
| 3 | `TLS` | 后端 |
| 4 | `HTTP3_QUIC` | 后端 |
| 8 | `TCP_FAST_OPEN` | 协议（bit 8-15） |
| 9 | `TCP_SACK` | 协议 |
| 10 | `BATCH_SEND` | 协议 |
| 16-23 | 保留（高级优化） | — |
| 24-31 | 保留（ABI 内部） | — |
| 32-63 | 保留（用户/扩展自定义） | — |

三个 C 入口点（由本仓 `libzlstack_abi.a` 导出，`callconv(.c)`）：

```c
void     zl_abi_version(uint32_t* out_major, uint32_t* out_minor, uint32_t* out_patch);
uint64_t zl_capabilities(void);
void     zl_capabilities_set_override(uint64_t override_bits);
```

协议：
- `zl_abi_version` 输出 `0.1.0`（与 `build.zig.zon`、C 头 `ZLSTACK_ABI_VERSION_*` 同步）；
  任一 out 参数可为 NULL（表示不关心该段）。
- `zl_capabilities()` 返回 `g_cap_override | FROZEN_CAPABILITIES`；
  `FROZEN_CAPABILITIES = ZERO_COPY`（bit 0）。
- 运行时（zlstack）在 init 完成后调用 `zl_capabilities_set_override()` 上报
  build-time hint 位；覆盖状态存储在 `std.atomic.Value(u64)`（写 `.release` /
  读 `.acquire`），单写多读语义跨平台确定。
- 未知位必须忽略（append-only 协商纪律），保证旧应用对新 daemon 安全。

## 6. 使用示例

### 6.1 Zig（消费方 `@import("zlstack_abi")`）

```zig
const zabi = @import("zlstack_abi");

// Handle：编码 listener 句柄，再逐字段解回（往返稳定，见 lib.zig drift 测试）
const h = zabi.Handle.encode(.listener, 0x12345, 0xABCD);
std.debug.assert(zabi.Handle.decodeType(h) == .listener);
std.debug.assert(zabi.Handle.decodeShard(h) == 0xABCD);
std.debug.assert(zabi.Handle.decodeLocalId(h) == 0x12345);
std.debug.assert(h != zabi.Handle.INVALID); // 非 0 即有效

// Error：Zig anyerror → ABI 错误码的唯一映射入口
switch (zabi.Error.fromZigError(err)) {
    .WOULD_BLOCK => { /* 非真错误：spin / yield / 重试 */ },
    .BAD_FD      => { /* 句柄已失效：丢弃 */ },
    else         => { /* ... */ },
}

// Config：取默认值再覆盖（56 B extern，与 C 逐字节一致）
var cfg = zabi.Config.default();
cfg.port = 8080;
cfg.workers = 4;
```

> `Handle.encode` 的 `local_id` 形参是 `u64`（源码为准；旧编号文档曾误写 `u32`，该文档已移除）。

### 6.2 C（消费方 `#include "zstack_abi.h"`，仅取类型契约时不必链接本库）

```c
#include "zstack_abi.h"

// 默认配置初始化宏（与 Zig Config.default 同源）
zlstack_config_t cfg = ZLSTACK_CONFIG_DEFAULT; // workers=1,max_conn=65536,buffer=2048,...
cfg.port = 8080;

// 元数据协商（由 libzlstack_abi.a 导出）
uint32_t maj, min, pat;
zl_abi_version(&maj, &min, &pat);            // -> 0.1.0
uint64_t caps = zl_capabilities();           // ZERO_COPY(bit0) 恒置位 | override
if (caps & ZL_ABI_CAP_AF_XDP) { /* 支持 AF_XDP 后端 */ }
// 未知位必须忽略（append-only 协商纪律）

// 事件消费（64 B Event；data 指针只读，生命周期到下次 poll）
if (ev.event_type == ZLSTACK_EVENT_RECV_READY) {
    process(ev.data, (size_t)ev.data_len);   // 只读处理
    zstack_buf_release((void*)ev.data);       // 归还 handle，per-handle 精确 1 次
}
```

## 7. 相关页面

- 这些类型如何进入 SHM 环与 IPC 报文：[03 共享内存契约](03-shm-contract.md)、
  [04 控制面协议](04-control-plane.md)
- 双端布局校验机制：[06 布局防漂移与 CI 门禁](06-drift-protection.md)
- 容量/并发相关的常量：[10 性能与并发约束参考](10-performance-concurrency.md)
