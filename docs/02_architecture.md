# zlstack-abi 架构文档

> 文档状态：stable  
> 适用版本：v1 ABI  
> 最近更新时间：2026-07-13

## 1. 概述

zlstack-abi 是 z-link-net 项目的 v1 ABI 契约层，作为整个项目的基础类型定义层。所有跨模块边界的数据结构都以此处的定义为准。

### 核心设计原则

- **单一真相源**：所有公共类型定义集中在此，其他项目通过 import 或 include 使用
- **零依赖**：不依赖任何其他模块，可独立编译
- **双语言发布**：Zig 模块 + C 头文件同步发布
- **漂移检测**：双向编译期检查确保 Zig 和 C 类型布局一致
- **向前兼容**：通过 reserved 字段预留扩展空间，新字段 append 不破坏 ABI
- **错误码永不复用**：已发布的错误码值永久保留，新错误只能用未分配值

## 2. 类型系统

### 2.1 Handle（8 字节）

64 位句柄编码，O(1) 查找的关键：

- `0` 表示 INVALID 句柄（哨兵值）
- 类型标记（T=0 连接，T=1 监听器）在解码时用于验证
- 分片索引（16 位）支持最多 65536 个分片
- 本地索引（47 位）支持最多 2^47 个本地条目

C 语言别名：`zlstack_handle_t` = `uint64_t`，`zlstack_conn_t`/`zlstack_listener_t`/`zlstack_udp_t` 均为同一底层类型。

### 2.2 Error（4 字节）

`enum(c_int)` 枚举，值永不复用：

- `SUCCESS` (0)：成功
- `WOULD_BLOCK` (-1)：操作会阻塞
- `BAD_FD` (-2)：无效句柄
- `NO_MEMORY` (-3)：内存不足
- `INVALID` (-4)：无效参数
- `NOT_SUPPORTED` (-5)：不支持
- `BACKEND_UNAVAILABLE` (-6)：后端不可用
- `UNKNOWN` (-99)：兜底错误

`fromZigError()` 函数将 Zig `anyerror` 映射到 ABI 错误码。

### 2.3 Event（64 字节）

精确 64 字节的事件结构体，包含：

- 事件类型（4 字节）：8 种事件类型
- 连接 ID（8 字节）：关联的连接句柄
- 数据长度（8 字节）：数据负载长度
- 数据指针（8 字节）：可选的数据引用
- 预留字段（32 字节）：未来扩展

### 2.4 Config（56 字节）

精确 56 字节的运行时配置：

- 基础参数：`workers`（u16）、`port`（u16）
- 容量参数：`max_connections`（u32）、`buffer_size`（u32）
- 批处理参数：`rx_batch_size`（u32）、`tx_batch_size`（u32）
- 超时参数：`close_timeout_ms`（u32）
- 预留空间：32 字节（4 × u64）

### 2.5 Capability（64 位位掩码）

运行时能力协商机制：

- 位 0-7：后端能力（ZERO_COPY、AF_XDP、DPDK、TLS、HTTP3_QUIC）
- 位 8-15：协议能力（TCP_FAST_OPEN、TCP_SACK、BATCH_SEND）
- 位 16-63：预留

`FROZEN_CAPABILITIES` 常量标记已冻结的能力位（位 0 = ZERO_COPY 始终存在）。

## 3. ABI 元数据模块

`src/metadata.zig` 实现 ABI 版本管理和能力协商：

### 3.1 版本号

- `ZLSTACK_ABI_VERSION_MAJOR` = 0
- `ZLSTACK_ABI_VERSION_MINOR` = 1
- `ZLSTACK_ABI_VERSION_PATCH` = 0

### 3.2 C 导出函数

```c
// 获取 ABI 版本号（容 null 输出参数）
void zl_abi_version(int *major, int *minor, int *patch);

// 获取能力位掩码（override | FROZEN_CAPABILITIES）
uint64_t zl_capabilities(void);

// 设置能力位覆写（仅初始化阶段单写入者使用）
void zl_capabilities_set_override(uint64_t bits);
```

## 4. IPC 协议

### 4.1 消息格式

```
┌──────────────────────────────────────────────────────┐
│ IpcHeader (8 bytes)                                  │
│   magic: u32 = 0x5A4C5354 ("ZLST")                  │
│   msg_type: u8                                       │
│   reserved: u8                                       │
│   len: u16 (max 256)                                 │
├──────────────────────────────────────────────────────┤
│ Request Payload (消息相关)                            │
│   RegisterAppReq | BindPortReq | ConnectReq | ...    │
├──────────────────────────────────────────────────────┤
│ Response Payload                                     │
│   status: i32 + 消息相关字段                          │
└──────────────────────────────────────────────────────┘
```

### 4.2 9 种消息类型

| 消息 | 请求载荷 | 响应载荷 |
|------|----------|----------|
| register_app | pid, worker_count | status, hugepage_path, pool_size, ring offsets |
| bind_port | port | status, listener_id |
| connect_req | remote_ip, remote_port | status, conn_id |
| accept_conn | listener_id | status, conn_id |
| close_conn | conn_id | status |
| async_event | — | event_type, handle |
| register_async | — | — |
| bind_port_all | port | status, listener_id |
| register_worker | worker_id, numa_node, cpu_id | status, queue_id |

### 4.3 异步事件

```
AsyncEventType:
  accept_ready=1, connected=2, closed=3, err=4, send_ready=5
```

## 5. 共享内存池

### 5.1 布局

```
┌─────────────────────┐
│ ShmPoolHeader       │   ← 大页起始位置
├─────────────────────┤
│ RX Ring (SPMC)      │   ← ShmSlot 数组
├─────────────────────┤
│ TX Ring (MPSC)      │   ← ShmSlot 数组
├─────────────────────┤
│ Reference Counts    │   ← 缓冲引用计数
├─────────────────────┤
│ Free Stack          │   ← 空闲缓冲索引栈
├─────────────────────┤
│ Buffer Data         │   ← 实际数据缓冲区
└─────────────────────┘
```

### 5.2 ShmDescriptor

```c
typedef struct {
    uint64_t conn_id;    // 连接 ID
    uint32_t buf_index;  // 缓冲区索引
    uint32_t offset;     // 数据偏移
    uint32_t len;        // 数据长度
    uint32_t flags;      // FIN=1, RST=2, ERR=4, CONNECTED=8, SEND_READY=16
} zlstack_shm_descriptor_t;
```

### 5.3 无锁 Ring

- **SPMC RX**：单生产者（zlstack 守护进程），多消费者（应用 Worker）
  - 写入：daemon 独占 `rxReserve` → `commit` / `cancel`
  - 读取：多消费者 CAS `rxPop` → 消费后 `releaseBuffer`
- **MPSC TX**：多生产者（应用 Worker），单消费者（zlstack 守护进程）
  - 写入：多生产者 CAS `txPush` → 成功后通知 daemon
  - 读取：daemon 独占 `txPop`
- **Disruptor 序列号**：防止 ABA / 覆写冲突

## 6. C 头文件 API

### 6.1 函数分类

| 类别 | 函数 | 说明 |
|------|------|------|
| Lifecycle | `zlstack_engine_create/destroy` | 引擎生命周期 |
| Lifecycle | `zlstack_is_initialized/running` | 状态查询 |
| Lifecycle | `zlstack_get_state` | 获取引擎状态 |
| Shutdown | `zlstack_signal_shutdown` | 触发关闭 |
| Shutdown | `zlstack_wait_for_shutdown` | 等待关闭完成 |
| Shutdown | `zlstack_on_shutdown` | 注册关闭回调 |
| Poll | `zlstack_poll_one/poll/poll_on` | 事件轮询 |
| Poll | `zlstack_poll_batch` | 批量轮询 |
| Poll | `zlstack_drive_once/drive_until_event` | 驱动引擎 |
| Buffer | `zlstack_buf_release/release_batch` | 释放缓冲区 |
| Buffer | `zlstack_buf_pool_size/available/capacity` | 缓冲池查询 |
| Config | `zlstack_set_log_level/logger` | 日志配置 |
| Config | `zlstack_set_cpu_affinity/numa_node` | 资源绑定 |
| Config | `zlstack_set_max_connections/close_timeout/poll_timeout` | 运行时参数 |

### 6.2 禁止类型

C 头文件明确声明以下类型**不允许**在 ABI 边界暴露：
Worker、Scheduler、Ring、PacketBuf、UMEM、Buffer、ArpCache、RouteTable、Timer、Session、Connection、Stream、Tcb

## 7. 漂移检测机制

双向验证确保 Zig 和 C 类型布局一致：

### Zig 端

```zig
// src/lib.zig 内联测试
try testing.expectEqual(@sizeOf(Event), 64);
try testing.expectEqual(@sizeOf(Config), 56);
try testing.expectEqual(@offsetOf(Event, "event_type"), 0);
try testing.expectEqual(@offsetOf(Event, "data_len"), 16);
```

### C 端

```c
// tests/drift_check.c
_Static_assert(sizeof(zlstack_event_t) == 64, "Event must be 64 bytes");
_Static_assert(sizeof(zlstack_config_t) == 56, "Config must be 56 bytes");
_Static_assert(__builtin_offsetof(zlstack_event_t, conn_id) == 8, "...");
```