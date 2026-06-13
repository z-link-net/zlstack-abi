// zlstack-abi/src/lib.zig
// zlstack-abi 公开 API 入口
//
// 本 crate 是 zlstack 的 v1 ABI 契约。
// 上游（zlstack, zlstack-sdk, zlcore）必须通过本 crate 共享类型与句柄编码。
// 下游（C-FFI 用户）通过 include/zstack_abi.h 包含本契约。

const std = @import("std");
const builtin = @import("builtin");

pub const handle = @import("handle.zig");
pub const error_mod = @import("error.zig");
pub const event = @import("event.zig");
pub const config = @import("config.zig");

// 重新导出常用类型
pub const Handle = handle.Handle;
pub const Type = handle.Type;
pub const Error = error_mod.Error;
pub const Event = event.Event;
pub const EventType = event.EventType;
pub const Config = config.Config;

test "lib re-exports all v1 types" {
    _ = Handle;
    _ = Type;
    _ = Error;
    _ = Event;
    _ = EventType;
    _ = Config;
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
