// zlstack-abi/src/lib.zig
// zlstack-abi 公开 API 入口
//
// 本 crate 是 zlstack 的 v1 ABI 契约。
// 上游（zlstack, zlstack-sdk, zlcore）必须通过本 crate 共享类型与句柄编码。
// 下游（C-FFI 用户）通过 include/zstack_abi.h 包含本契约。
//
// =========================================================================
// P1 架构决策 / Architecture Decisions
//
// Handle: 唯一真相源是 zabi.Handle（64-bit 编码），下游通过 zabi.Handle 共享。
//         允许的"领域别名"是 type alias（如 ConnHandle = u64），不允许再定义
//         新的 Handle 结构体。
//
// Error:  唯一真相源是 zabi.Error（C ABI 兼容 enum(c_int)）。
//         下游模块若需要"领域错误名"应通过 type alias（pub const X = zabi.Error）
//         或 v1 ABI 函数（fromZigError）映射，不允许再定义平行的 Error 枚举。
//
// Config: zabi.Config 是 C ABI 兼容的 extern struct（runtime 配置）。
//         不同的 Config 结构体（TOML 加载、KV 抽象、HTTP server 配置等）属于
//         不同抽象层，**不是** zabi.Config 的镜像。它们应使用领域名
//         （如 ZlstackConfig / AppConfig / ServerConfig）以避免歧义。
//
// 符号命名: 运行时 API 的唯一真相源是 provider 实际导出的 `zstack_*` 符号
//         （embedded: zlstack/src/abi/zstack_exports.zig；client:
//         zlstack-sdk/src/client.zig）。本仓头文件只声明 zstack_* 前缀；
//         zlstack_* 门面别名属于 zlstack-sdk/include/zlstack.h 层。
//         防回归：scripts/ci_gate.sh stage 6（tests/check_provider_matrix.py）。
// =========================================================================

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;

pub const handle = @import("handle.zig");
pub const error_mod = @import("error.zig");
pub const event = @import("event.zig");
pub const config = @import("config.zig");
pub const metadata = @import("metadata.zig");
pub const ipc = @import("ipc.zig");
pub const shm_pool = @import("shm_pool.zig");
pub const backend_desc = @import("backend_desc.zig");
pub const mgmt_proto = @import("mgmt_proto.zig");
pub const lease = @import("lease.zig");
/// Ownership-table infrastructure; no daemon currently negotiates it.
pub const udp_ownership = @import("udp_ownership.zig");
pub const tls_offload = @import("tls_offload.zig");
pub const net_addr = @import("net_addr.zig");
pub const shm_control = @import("shm_control.zig");
pub const contract = @import("contract_generated.zig");

// 阶段三新增：统一 IPv4/IPv6 双栈网络地址抽象
pub const AddressFamily = net_addr.AddressFamily;
pub const IpAddr = net_addr.IpAddr;
pub const SocketAddr = net_addr.SocketAddr;

// 方案 01：跨进程无锁生命周期控制环类型
pub const AppAcceptEntry = shm_control.AppAcceptEntry;
pub const AppCloseEntry = shm_control.AppCloseEntry;
pub const AppControlShm = shm_control.AppControlShm;

// 阶段三新增：TLS 硬件卸载类型
pub const SOL_TLS = tls_offload.SOL_TLS;
pub const TLS_TX = tls_offload.TLS_TX;
pub const TLS_RX = tls_offload.TLS_RX;
pub const TLS_INFO = tls_offload.TLS_INFO;
pub const TlsCipherType = tls_offload.TlsCipherType;
pub const TlsCryptoInfo = tls_offload.TlsCryptoInfo;
pub const TlsOffloadState = tls_offload.TlsOffloadState;

// 重新导出常用类型
pub const Handle = handle.Handle;
pub const Type = handle.Type;
pub const Error = error_mod.Error;
pub const Event = event.Event;
pub const EventType = event.EventType;
pub const Config = config.Config;
pub const Capability = metadata.Capability;
pub const PacketDesc = backend_desc.PacketDesc;
pub const PacketFlags = backend_desc.PacketFlags;
pub const zl_abi_version = metadata.zl_abi_version;
pub const zl_capabilities = metadata.zl_capabilities;
pub const zl_capabilities_set_override = metadata.zl_capabilities_set_override;

// 阶段二新增：零拷贝租约与缓冲区类型（32 字节遗留 ZlstackEvent 已删除：
// 事件契约唯一真相源为 src/event.zig 的 64 字节 Event，事件空间 1-8）
pub const LeaseId = lease.LeaseId;
pub const ZlstackBuf = lease.ZlstackBuf;
pub const LeaseTracker = lease.LeaseTracker;

test "lib: lib re-exports all v1 types" {
    _ = Handle;
    _ = Type;
    _ = Error;
    _ = Event;
    _ = EventType;
    _ = Config;
    _ = metadata;
    _ = Capability;
    _ = PacketDesc;
    _ = PacketFlags;
    _ = ZlstackBuf;
    _ = LeaseTracker;
    _ = @import("shm_pool.zig");
    _ = @import("ipc.zig");
    _ = @import("shm_udp_test.zig");
    _ = udp_ownership;
    _ = @import("mgmt_proto.zig");
    _ = @import("backend_desc_test.zig");
    _ = @import("lease.zig");
    _ = @import("shm_control_test.zig");
    _ = shm_control;
}

// ============================================================================
// Drift Check: C 头与 Zig 实现的布局一致性
//
// C 头（include/zstack_abi.h）通过 static_assert 保证 sizeof == 期望值。
// Zig 端通过本 test 保证 @sizeOf/@offsetOf 与 C 端一致。
// 两边都通过 = 一致。
// ============================================================================

test "drift: sizeof matches C ABI contract" {
    // Event: 64 bytes
    try std.testing.expectEqual(@as(usize, 64), @sizeOf(Event));
    // Config: 56 bytes
    try std.testing.expectEqual(@as(usize, 56), @sizeOf(Config));
    // Handle: 8 bytes (uint64_t)
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(u64));
}

test "drift: Event layout matches C ABI" {
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(Event, "event_type"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(Event, "conn_id"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(Event, "data_len"));
    try std.testing.expectEqual(@as(usize, 24), @offsetOf(Event, "data"));
    try std.testing.expectEqual(@as(usize, 32), @offsetOf(Event, "reserved"));
}

test "drift: Config layout matches C ABI" {
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(Config, "workers"));
    try std.testing.expectEqual(@as(usize, 2), @offsetOf(Config, "port"));
    try std.testing.expectEqual(@as(usize, 4), @offsetOf(Config, "max_connections"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(Config, "buffer_size"));
    try std.testing.expectEqual(@as(usize, 12), @offsetOf(Config, "rx_batch_size"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(Config, "tx_batch_size"));
    try std.testing.expectEqual(@as(usize, 20), @offsetOf(Config, "close_timeout_ms"));
    try std.testing.expectEqual(@as(usize, 24), @offsetOf(Config, "reserved"));
}

test "drift: Handle encoding is wire-stable" {
    // 同一份 .zig 和 C 应该 encode 出来 bit pattern 完全一致
    const h = Handle.encode(.conn, 0x12345, 0xABCD);
    // 期望位模式：
    //   bit  0-46: (0x12345 + 1) & ((1<<47)-1) = 0x12346
    //   bit 47:    0 (conn)
    //   bit 48-63: 0xABCD
    const expected: u64 = (@as(u64, 0xABCD) << 48) | 0x12346;
    try std.testing.expectEqual(expected, h);
}

// ============================================================================
// P1 验证：Handle/Error/Config 三大类型契约
// 防止未来再有"镜像类型"破坏单一真相源
// ============================================================================

test "P1 Handle: encode/decode 双向往返" {
    // 各种边界：listener/conn, shard=0, shard=0xFFFF, local_id=0
    const cases = [_]struct { typ: Type, local: u64, shard: u16 }{
        .{ .typ = .conn, .local = 0, .shard = 0 },
        .{ .typ = .conn, .local = 0xFFFFFFFFFF, .shard = 0xFFFF },
        .{ .typ = .listener, .local = 42, .shard = 7 },
    };
    for (cases) |c| {
        const h = Handle.encode(c.typ, c.local, c.shard);
        try testing.expectEqual(c.typ, Handle.decodeType(h));
        try testing.expectEqual(c.shard, Handle.decodeShard(h));
        try testing.expectEqual(c.local, Handle.decodeLocalId(h));
        try testing.expect(Handle.isValid(h));
    }
}

test "P1 Error: 全部错误码为 c_int 且值永不复用" {
    // v1 契约：所有错误码 = c_int，且值必须稳定
    try testing.expectEqual(@as(c_int, 0), @intFromEnum(Error.SUCCESS));
    try testing.expectEqual(@as(c_int, -1), @intFromEnum(Error.WOULD_BLOCK));
    try testing.expectEqual(@as(c_int, -2), @intFromEnum(Error.BAD_FD));
    try testing.expectEqual(@as(c_int, -3), @intFromEnum(Error.NO_MEMORY));
    try testing.expectEqual(@as(c_int, -4), @intFromEnum(Error.INVALID));
    try testing.expectEqual(@as(c_int, -5), @intFromEnum(Error.NOT_SUPPORTED));
    try testing.expectEqual(@as(c_int, -6), @intFromEnum(Error.BACKEND_UNAVAILABLE));
    try testing.expectEqual(@as(c_int, -7), @intFromEnum(Error.CONN_RESET));
    try testing.expectEqual(@as(c_int, -8), @intFromEnum(Error.TIMED_OUT));
    try testing.expectEqual(@as(c_int, -9), @intFromEnum(Error.CONN_REFUSED));
    try testing.expectEqual(@as(c_int, -10), @intFromEnum(Error.ADDR_IN_USE));
    try testing.expectEqual(@as(c_int, -11), @intFromEnum(Error.CLOSED));
    try testing.expectEqual(@as(c_int, -12), @intFromEnum(Error.BUFFER_TOO_SMALL));
    try testing.expectEqual(@as(c_int, -13), @intFromEnum(Error.DNS_NOT_CONFIGURED));
    try testing.expectEqual(@as(c_int, -99), @intFromEnum(Error.UNKNOWN));
    // sizeof 与 c_int 一致
    try testing.expectEqual(@sizeOf(c_int), @sizeOf(Error));
}

test "P1 Error: fromZigError 覆盖已知 + 兜底" {
    try testing.expectEqual(Error.WOULD_BLOCK, Error.fromZigError(error.WouldBlock));
    try testing.expectEqual(Error.BAD_FD, Error.fromZigError(error.BadFd));
    try testing.expectEqual(Error.NO_MEMORY, Error.fromZigError(error.OutOfMemory));
    try testing.expectEqual(Error.INVALID, Error.fromZigError(error.InvalidArgument));
    try testing.expectEqual(Error.NOT_SUPPORTED, Error.fromZigError(error.NotSupported));
    try testing.expectEqual(Error.BACKEND_UNAVAILABLE, Error.fromZigError(error.BackendUnavailable));
    try testing.expectEqual(Error.CONN_RESET, Error.fromZigError(error.ConnectionResetByPeer));
    try testing.expectEqual(Error.TIMED_OUT, Error.fromZigError(error.Timeout));
    try testing.expectEqual(Error.CONN_REFUSED, Error.fromZigError(error.ConnectionRefused));
    try testing.expectEqual(Error.ADDR_IN_USE, Error.fromZigError(error.AddressInUse));
    try testing.expectEqual(Error.CLOSED, Error.fromZigError(error.BrokenPipe));
    try testing.expectEqual(Error.BUFFER_TOO_SMALL, Error.fromZigError(error.BufferTooSmall));
    // 未知错误 → UNKNOWN 兜底（值 -99，永不复用）
    try testing.expectEqual(Error.UNKNOWN, Error.fromZigError(error.UnexpectedHost));
}

test "P1 Config: 56 字节 C ABI 布局，append-only" {
    // 总大小 56 字节（2+2+4+4+4+4+4=24, + 32 保留 = 56）
    try testing.expectEqual(@as(usize, 56), @sizeOf(Config));
    // 字段顺序（与 C 头一致）
    try testing.expectEqual(@as(usize, 0), @offsetOf(Config, "workers"));
    try testing.expectEqual(@as(usize, 2), @offsetOf(Config, "port"));
    try testing.expectEqual(@as(usize, 4), @offsetOf(Config, "max_connections"));
    try testing.expectEqual(@as(usize, 8), @offsetOf(Config, "buffer_size"));
    try testing.expectEqual(@as(usize, 12), @offsetOf(Config, "rx_batch_size"));
    try testing.expectEqual(@as(usize, 16), @offsetOf(Config, "tx_batch_size"));
    try testing.expectEqual(@as(usize, 20), @offsetOf(Config, "close_timeout_ms"));
    // reserved 区域（32 字节 = 4×u64）必须以 8 字节对齐
    try testing.expectEqual(@as(usize, 24), @offsetOf(Config, "reserved"));
}

test {
    _ = @import("net_addr_test.zig");
    _ = @import("contract_test.zig");
    _ = @import("shm_layout_test.zig");
}
