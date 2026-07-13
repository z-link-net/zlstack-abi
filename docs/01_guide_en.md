# zlstack-abi Usage Guide

> Documentation Status: stable  
> ABI Version: v1  
> Last Updated: 2026-07-13

## Overview

zlstack-abi is the v1 ABI contract layer for the z-link-net project, defining cross-language, cross-project shared type contracts. It is the **Single Source of Truth** for all types at the public boundary of the networking stack.

### Positioning

- **Zero dependencies**: no runtime or module dependencies
- **Cross-language**: published as both a Zig module and a C header
- **Contract layer**: defines Handle, Error, Event, Config, and other public types
- **Version anchor**: ABI metadata (version + capability bits) enables runtime compatibility detection

### Core Types

| Type | Size | Description |
|------|------|-------------|
| Handle | 8 bytes | 64-bit handle (connection/listener) |
| Error | 4 bytes | c_int enum error code |
| Event | 64 bytes | Event structure |
| Config | 56 bytes | Runtime configuration structure |
| Capability | 8 bytes | 64-bit capability bitmask |

## Quick Start

### Build

```bash
cd zlstack-abi
zig build             # Build Zig module + static library
zig build test        # Run tests + drift check
```

### Zig Integration

```zig
// build.zig.zon
.{
    .dependencies = .{
        .zlstack_abi = .{ .path = "../zlstack-abi" },
    },
}

// build.zig
const zabi_dep = b.dependency("zlstack_abi", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("zlstack_abi", zabi_dep.module("zlstack_abi"));
```

### C Integration

```c
#include "zstack_abi.h"
// Link with libzlstack_abi.a
// Build artifacts in zig-out/lib/ and zig-out/include/
```

## Version Strategy

### Semantic Versioning

zlstack-abi uses MAJOR.MINOR.PATCH:

- **MAJOR**: Incompatible ABI changes (field reorder/delete, new error codes)
- **MINOR**: Backward-compatible additions (append to reserved fields)
- **PATCH**: Documentation, tests, build changes

### Stability Classes

| Class | Description | Policy |
|-------|-------------|--------|
| FROZEN | Frozen interface | Never changes, 5-year commitment |
| STABLE | Stable public API | Backward-compatible evolution |
| EXPERIMENTAL | Experimental | May change |
| DEPRECATED | Deprecated | Retained for at least one major version |

## Handle Encoding

64-bit Handle bitfield:

```
 0 --------------- 46 | 47 | 48 ------------ 63
+---------------------+----+---------------------+
|   local index (47)  | T  |   shard index (16)  |
+---------------------+----+---------------------+
```

- **Bits 0-46**: Local index (47 bits), 0 = INVALID sentinel
- **Bit 47**: Type tag (0=conn, 1=listener)
- **Bits 48-63**: Shard index (16 bits, 0-65535)

## Error Codes

| Name | Value | Description |
|------|:-----:|-------------|
| SUCCESS | 0 | Operation succeeded |
| WOULD_BLOCK | -1 | Operation would block, retry |
| BAD_FD | -2 | Invalid handle/fd |
| NO_MEMORY | -3 | Out of memory |
| INVALID | -4 | Invalid argument |
| NOT_SUPPORTED | -5 | Operation not supported |
| BACKEND_UNAVAILABLE | -6 | Backend unavailable |
| UNKNOWN | -99 | Catch-all error |

**Error values are never reused.**

## Event Types

| Name | Value | Description |
|------|:-----:|-------------|
| accept_ready | 1 | New connection ready to accept |
| recv_ready | 2 | Data received |
| send_ready | 3 | Send window available |
| closed | 4 | Connection closed |
| err | 5 | Error occurred |
| connected | 6 | Connection established |
| udp_recv_ready | 7 | UDP data received |
| reset | 8 | Connection reset |

## Drift Check

zlstack-abi provides bidirectional drift detection:

- **Zig side**: compile-time @sizeOf / @offsetOf assertions
- **C side**: compile-time static_assert + __builtin_offsetof
- **Cross-language**: version/capability constant consistency checks

## IPC Protocol

zlstack-abi defines the communication protocol between application processes and the zlstack daemon:

- **Message types**: 9 commands (register_app, bind_port, connect_req, accept_conn, close_conn, async_event, register_async, bind_port_all, register_worker)
- **Header**: 8 bytes — magic 0x5A4C5354 ("ZLST") + msg_type + reserved + len
- **Max record**: 256 bytes

## Related Projects

- [zlstack](../zlstack/) — User-space netstack runtime
- [zlcore](../zlcore/) — Universal runtime base
- [zlink](../zlink/) — L2-L4 protocol engine