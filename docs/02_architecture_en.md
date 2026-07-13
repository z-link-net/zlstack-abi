# zlstack-abi Architecture

> Documentation Status: stable  
> ABI Version: v1  
> Last Updated: 2026-07-13

## 1. Overview

zlstack-abi is the v1 ABI contract layer for the z-link-net project, serving as the foundational type definition layer. All data structures crossing module boundaries are defined here.

### Core Design Principles

- **Single Source of Truth**: all public type definitions centralized here
- **Zero dependencies**: independently compilable
- **Dual-language**: published as Zig module + C header
- **Drift detection**: bidirectional compile-time layout consistency checks
- **Forward compatibility**: reserved fields for ABI extension
- **Error values never reused**: once published, error codes are permanent

## 2. Type System

### 2.1 Handle (8 bytes)

64-bit handle encoding for O(1) lookup:

- 0 = INVALID sentinel
- Type tag (bit 47): 0=conn, 1=listener
- Shard index (bits 48-63): up to 65536 shards
- Local index (bits 0-46): up to 2^47 entries

### 2.2 Error (4 bytes)

c_int enum with permanently assigned values:

| Code | Value | Description |
|------|:-----:|-------------|
| SUCCESS | 0 | Success |
| WOULD_BLOCK | -1 | Would block |
| BAD_FD | -2 | Invalid handle |
| NO_MEMORY | -3 | Out of memory |
| INVALID | -4 | Invalid argument |
| NOT_SUPPORTED | -5 | Not supported |
| BACKEND_UNAVAILABLE | -6 | Backend unavailable |
| UNKNOWN | -99 | Catch-all |

### 2.3 Event (64 bytes)

Fields: event_type(c_int, offset 0), conn_id(u64, offset 8), data_len(u64, offset 16), data(?*const u8, offset 24), reserved[8](u32, offset 32).

### 2.4 Config (56 bytes)

Fields: workers(u16), port(u16), max_connections(u32), buffer_size(u32), rx_batch_size(u32), tx_batch_size(u32), close_timeout_ms(u32), reserved[4](u64).

### 2.5 Capability (64-bit mask)

Runtime capability negotiation:
- Bits 0-7: Backend capabilities (ZERO_COPY, AF_XDP, DPDK, TLS, HTTP3_QUIC)
- Bits 8-15: Protocol capabilities (TCP_FAST_OPEN, TCP_SACK, BATCH_SEND)
- Bit 0 is frozen (always present)

## 3. ABI Metadata Module

- Version: 0.1.0
- C exports: zl_abi_version(), zl_capabilities(), zl_capabilities_set_override()

## 4. IPC Protocol

9 message types over UDS (SOCK_SEQPACKET):
register_app, bind_port, connect_req, accept_conn, close_conn, async_event, register_async, bind_port_all, register_worker.

Header: 8 bytes — magic 0x5A4C5354 ("ZLST") + msg_type + reserved + len.

## 5. Shared Memory Pool

Hugepage-backed shared memory with SPMC RX ring and MPSC TX ring, using Disruptor-style sequence numbers for ABA prevention.

### ShmDescriptor

Fields: conn_id(u64), buf_index(u32), offset(u32), len(u32), flags(u32: FIN=1, RST=2, ERR=4, CONNECTED=8, SEND_READY=16).

## 6. C Header API Categories

| Category | Functions |
|----------|-----------|
| Lifecycle | engine_create/destroy, is_initialized, is_running, get_state |
| Shutdown | signal_shutdown, wait_for_shutdown, on_shutdown |
| Poll | poll_one, poll, poll_on, poll_batch, drive_once, drive_until_event |
| Buffer | buf_release, buf_release_batch, buf_pool_size, buf_pool_available, buf_capacity |
| Config | set_log_level, set_logger, set_cpu_affinity, set_numa_node, set_max_connections, set_close_timeout, set_poll_timeout |

## 7. Drift Detection

Bidirectional compile-time checks verify Zig struct layout matches C struct layout:

- Zig: @sizeOf / @offsetOf assertions in lib.zig tests
- C: static_assert + __builtin_offsetof in drift_check.c