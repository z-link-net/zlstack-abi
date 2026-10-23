# zlstack-abi API 参考

> 文档状态：stable  
> 适用版本：v1 ABI  
> 最近更新：2026-10-23（P1 修正：运行时 API 声明统一为 provider 实际导出的
> `zstack_*` 符号名；旧 `zlstack_*` 前缀声明从未有任何 provider 实现，见
> include/zstack_abi.h “架构边界提示”与 scripts/ci_gate.sh stage 6 矩阵门禁）

## 1. 类型定义

### 1.1 Handle — 64 位句柄

```zig
// Zig
pub const Handle = u64;
pub const INVALID: Handle = 0;
pub const TYPE_SHIFT: u6 = 47;
pub const SHARD_SHIFT: u6 = 48;
pub const INDEX_MASK: u64 = (1 << 47) - 1;
pub const SHARD_MASK: u64 = 0xFFFF;
```

```c
// C
typedef uint64_t zlstack_handle_t;
typedef uint64_t zlstack_conn_t;
typedef uint64_t zlstack_listener_t;
typedef uint64_t zlstack_udp_t;
```

**编码函数：**
```zig
pub fn encode(comptime T: type, local_id: u32, shard_id: u16) Handle;
pub fn decodeIndex(handle: Handle) u32;
pub fn decodeShard(handle: Handle) u16;
pub fn decodeType(handle: Handle) HandleType;

pub const HandleType = enum(u1) { conn = 0, listener = 1 };
```

### 1.2 Error — 错误码

```zig
pub const Error = enum(c_int) {
    SUCCESS = 0,
    WOULD_BLOCK = -1,
    BAD_FD = -2,
    NO_MEMORY = -3,
    INVALID = -4,
    NOT_SUPPORTED = -5,
    BACKEND_UNAVAILABLE = -6,
    UNKNOWN = -99,

    pub fn fromZigError(err: anyerror) Error;
};
```

```c
typedef int zlstack_error_t;
#define ZLSTACK_SUCCESS 0
#define ZLSTACK_ERROR_WOULD_BLOCK (-1)
#define ZLSTACK_ERROR_BAD_FD (-2)
#define ZLSTACK_ERROR_NO_MEMORY (-3)
#define ZLSTACK_ERROR_INVALID (-4)
#define ZLSTACK_ERROR_NOT_SUPPORTED (-5)
#define ZLSTACK_ERROR_BACKEND_UNAVAILABLE (-6)
#define ZLSTACK_ERROR_UNKNOWN (-99)
```

### 1.3 EventType — 事件类型

```zig
pub const EventType = enum(c_int) {
    accept_ready = 1,
    recv_ready = 2,
    send_ready = 3,
    closed = 4,
    err = 5,
    connected = 6,
    udp_recv_ready = 7,
    reset = 8,
};
```

### 1.4 Event — 事件结构体（64 字节）

```zig
pub const Event = extern struct {
    event_type: EventType,
    listener_id_lo32: u32,
    conn_id: Handle,
    data_len: u64,
    data: ?*const u8,
    reserved: [8]u32,
};
```

```c
typedef struct {
    zlstack_event_type_t event_type;
    uint32_t listener_id_lo32;
    zlstack_conn_t conn_id;
    uint64_t data_len;
    const uint8_t *data;
    uint32_t reserved[8];
} zlstack_event_t;
```

### 1.5 Config — 配置结构体（56 字节）

```zig
pub const Config = extern struct {
    workers: u16 = 1,
    port: u16 = 0,
    max_connections: u32 = 65536,
    buffer_size: u32 = 2048,
    rx_batch_size: u32 = 64,
    tx_batch_size: u32 = 64,
    close_timeout_ms: u32 = 10000,
    reserved: [4]u64 = .{0} ** 4,
};
```

```c
typedef struct {
    uint16_t workers;
    uint16_t port;
    uint32_t max_connections;
    uint32_t buffer_size;
    uint32_t rx_batch_size;
    uint32_t tx_batch_size;
    uint32_t close_timeout_ms;
    uint64_t reserved[4];
} zlstack_config_t;

#define ZLSTACK_CONFIG_DEFAULT (zlstack_config_t){ 1, 0, 65536, 2048, 64, 64, 10000, {0} }
```

### 1.6 Capability — 能力位

```zig
pub const Capability = enum(c_ulonglong) {
    ZERO_COPY = 1 << 0,
    AF_XDP = 1 << 1,
    DPDK = 1 << 2,
    TLS = 1 << 3,
    HTTP3_QUIC = 1 << 4,
    TCP_FAST_OPEN = 1 << 8,
    TCP_SACK = 1 << 9,
    BATCH_SEND = 1 << 10,
};
```

## 2. ABI 元数据导出函数

```c
// 获取 ABI 版本号
void zl_abi_version(int *major, int *minor, int *patch);

// 获取能力位掩码
uint64_t zl_capabilities(void);

// 设置能力位覆写（初始化阶段调用）
void zl_capabilities_set_override(uint64_t bits);
```

## 3. C 语言 Lifecycle API

```c
// 引擎生命周期
zlstack_error_t zstack_engine_create(zlstack_config_t config);
void zstack_engine_destroy(void);

// 状态查询
bool zstack_is_initialized(void);
bool zstack_is_running(void);
int zstack_get_state(void);

// 关闭
void zstack_signal_shutdown(void);
zlstack_error_t zstack_wait_for_shutdown(int timeout_ms);
void zstack_on_shutdown(void (*cb)(void*), void *user_data);
```

## 4. C 语言 Poll API

```c
// 单次轮询
zlstack_error_t zstack_poll_one(int timeout_ms);

// 持续轮询直到关闭
zlstack_error_t zstack_poll(int timeout_ms);

// 指定 Worker 轮询
zlstack_error_t zstack_poll_on(int worker_id);

// 批量轮询
zlstack_error_t zstack_poll_batch(int max_iters);

// 驱动引擎
zlstack_error_t zstack_drive_once(void);
zlstack_error_t zstack_drive_until_event(int timeout_ms);
```

## 5. C 语言 Buffer API

```c
// 释放缓冲区
void zstack_buf_release(void *handle);
void zstack_buf_release_batch(void **handles, int count);

// 缓冲池查询
uint64_t zstack_buf_pool_size(void);
uint64_t zstack_buf_pool_available(void);
uint32_t zstack_buf_capacity(void);
```

## 6. C 语言 Config API

```c
// 日志
void zstack_set_log_level(int level);
void zstack_set_logger(void (*cb)(int, const char*, int, void*), void *user_data);

// 资源绑定
zlstack_error_t zstack_set_cpu_affinity(int cpu_id);
zlstack_error_t zstack_set_numa_node(int node_id);

// 运行时参数
zlstack_error_t zstack_set_max_connections(uint64_t max_conns);
zlstack_error_t zstack_set_close_timeout(uint32_t timeout_ms);
zlstack_error_t zstack_set_poll_timeout(uint32_t timeout_ms);
```

## 7. IPC 协议类型

```zig
pub const IpcHeader = extern struct {
    magic: u32 = 0x5A4C5354,  // "ZLST"
    msg_type: u8,
    reserved: u8,
    len: u16,
};

pub const MsgType = enum(u8) {
    register_app = 1,
    bind_port = 2,
    connect_req = 3,
    accept_conn = 4,
    close_conn = 5,
    async_event = 6,
    register_async = 7,
    bind_port_all = 8,
    register_worker = 9,
};
```

```c
typedef struct {
    uint64_t conn_id;
    uint32_t buf_index;
    uint32_t offset;
    uint32_t len;
    uint32_t flags;  // FIN=1, RST=2, ERR=4, CONNECTED=8, SEND_READY=16
} zlstack_shm_descriptor_t;
```

## 8. 共享内存池类型

```zig
pub const ShmPoolHeader = extern struct {
    magic: u32 = 0x5A4C5350,  // "ZLSP"
    version: u32 = 1,
    pool_size: u64,
    buffer_count: u32,
    buffer_size: u32,
    rx_write_index: std.atomic.Value(u64),
    rx_read_index: std.atomic.Value(u64),
    tx_write_index: std.atomic.Value(u64),
    tx_read_index: std.atomic.Value(u64),
    ring_capacity: u32,
    ring_mask: u32,
    alloc_lock: std.atomic.Value(u32),
    free_stack_top: std.atomic.Value(u32),
};

pub const ShmSlot = extern struct {
    sequence: std.atomic.Value(u64),
    desc: ShmDescriptor,
};
```