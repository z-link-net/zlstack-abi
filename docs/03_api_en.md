# zlstack-abi API Reference

> Documentation Status: stable
> ABI Version: v1
> Last Updated: 2026-10-23 (P1 fix: runtime API declarations unified to the
> `zstack_*` symbols actually exported by providers; the legacy `zlstack_*`
> prefixed declarations were never implemented by any provider — see the
> boundary note in include/zstack_abi.h and the stage-6 matrix gate in
> scripts/ci_gate.sh)

## 1. Type Definitions

### 1.1 Handle (64-bit)

```zig
pub const Handle = u64;
pub const INVALID: Handle = 0;
```

Encoding: encode(T, local_id, shard_id), decodeIndex(handle), decodeShard(handle), decodeType(handle).
Type: conn=0, listener=1.

### 1.2 Error (c_int enum)

SUCCESS(0), WOULD_BLOCK(-1), BAD_FD(-2), NO_MEMORY(-3), INVALID(-4), NOT_SUPPORTED(-5), BACKEND_UNAVAILABLE(-6), UNKNOWN(-99).

Error.fromZigError(err) maps Zig anyerror to ABI codes.

### 1.3 EventType

accept_ready=1, recv_ready=2, send_ready=3, closed=4, err=5, connected=6, udp_recv_ready=7, reset=8.

### 1.4 Event (64 bytes)

Fields (offset): event_type(c_int,0), listener_id_lo32(u32,4), conn_id(u64,8), data_len(u64,16), data(?*const u8,24), reserved[8](u32,32).

### 1.5 Config (56 bytes)

Fields: workers(u16, default 1), port(u16, 0), max_connections(u32, 65536), buffer_size(u32, 2048), rx_batch_size(u32, 64), tx_batch_size(u32, 64), close_timeout_ms(u32, 10000), reserved[4](u64, {0}).

### 1.6 Capability

ZERO_COPY(0), AF_XDP(1), DPDK(2), TLS(3), HTTP3_QUIC(4), TCP_FAST_OPEN(8), TCP_SACK(9), BATCH_SEND(10).

## 2. ABI Metadata C Exports

```c
void zl_abi_version(int *major, int *minor, int *patch);
uint64_t zl_capabilities(void);
void zl_capabilities_set_override(uint64_t bits);
```

## 3. C Lifecycle API

```c
zlstack_error_t zstack_engine_create(zlstack_config_t config);
void zstack_engine_destroy(void);
bool zstack_is_initialized(void);
bool zstack_is_running(void);
int zstack_get_state(void);
void zstack_signal_shutdown(void);
zlstack_error_t zstack_wait_for_shutdown(int timeout_ms);
void zstack_on_shutdown(void (*cb)(void*), void *user_data);
```

## 4. C Poll API

```c
zlstack_error_t zstack_poll_one(int timeout_ms);
zlstack_error_t zstack_poll(int timeout_ms);
zlstack_error_t zstack_poll_on(int worker_id);
zlstack_error_t zstack_poll_batch(int max_iters);
zlstack_error_t zstack_drive_once(void);
zlstack_error_t zstack_drive_until_event(int timeout_ms);
```

## 5. C Buffer API

```c
void zstack_buf_release(void *handle);
void zstack_buf_release_batch(void **handles, int count);
uint64_t zstack_buf_pool_size(void);
uint64_t zstack_buf_pool_available(void);
uint32_t zstack_buf_capacity(void);
```

## 6. C Config API

```c
void zstack_set_log_level(int level);
void zstack_set_logger(void (*cb)(int, const char*, int, void*), void *user_data);
zlstack_error_t zstack_set_cpu_affinity(int cpu_id);
zlstack_error_t zstack_set_numa_node(int node_id);
zlstack_error_t zstack_set_max_connections(uint64_t max_conns);
zlstack_error_t zstack_set_close_timeout(uint32_t timeout_ms);
zlstack_error_t zstack_set_poll_timeout(uint32_t timeout_ms);
```

## 7. IPC Protocol

9 message types: register_app(1), bind_port(2), connect_req(3), accept_conn(4), close_conn(5), async_event(6), register_async(7), bind_port_all(8), register_worker(9).

Header (8 bytes): magic=0x5A4C5354, msg_type(u8), reserved(u8), len(u16). Max record: 256 bytes.

### ShmDescriptor

```c
typedef struct {
    uint64_t conn_id;
    uint32_t buf_index;
    uint32_t offset;
    uint32_t len;
    uint32_t flags;  // FIN=1, RST=2, ERR=4, CONNECTED=8, SEND_READY=16
} zlstack_shm_descriptor_t;
```

## 8. Shared Memory

ShmPoolHeader: magic=0x5A4C5350, version=1, pool_size, buffer_count, buffer_size, atomic ring pointers, ring_capacity, ring_mask, alloc_lock, free_stack_top.

ShmSlot: sequence(atomic u64) + ShmDescriptor, cache-line aligned.
