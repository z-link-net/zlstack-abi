// zlstack-abi/tests/drift_check.zig
// Zig 端 drift check 报告：打印 @sizeOf / @offsetOf
// 与 tests/drift_check.c 的输出做对比

const std = @import("std");
const zabi = @import("zlstack_abi");

test "drift_check: v1.1 reset and IPC record constants are stable" {
    try std.testing.expectEqual(@as(c_int, 8), @intFromEnum(zabi.EventType.reset));
    try std.testing.expectEqual(@as(usize, 1024), zabi.ipc.MAX_IPC_RECORD_BYTES);
    try std.testing.expectEqual(@as(u32, 1), zabi.ipc.ShmDescriptor.FLAG_FIN);
    try std.testing.expectEqual(@as(u32, 2), zabi.ipc.ShmDescriptor.FLAG_RST);
    try std.testing.expectEqual(@as(u32, 4), zabi.ipc.ShmDescriptor.FLAG_ERR);
    try std.testing.expectEqual(@as(u32, 8), zabi.ipc.ShmDescriptor.FLAG_CONNECTED);
    try std.testing.expectEqual(@as(u32, 16), zabi.ipc.ShmDescriptor.FLAG_SEND_READY);
}

pub fn main() !void {
    const stdout = std.io.getStdOut().writer();
    try stdout.print("=== zlstack-abi drift check (Zig side) ===\n", .{});

    try stdout.print("sizeof(u64) = {d} (expected 8)\n", .{@sizeOf(u64)});
    try stdout.print("sizeof(zabi.Event) = {d} (expected 64)\n", .{@sizeOf(zabi.Event)});
    try stdout.print("sizeof(zabi.Config) = {d} (expected 56)\n", .{@sizeOf(zabi.Config)});
    try stdout.print("sizeof(zabi.Error) = {d} (expected sizeof(c_int))\n", .{@sizeOf(zabi.Error)});

    try stdout.print("offset(Event, event_type) = {d} (expected 0)\n", .{@offsetOf(zabi.Event, "event_type")});
    try stdout.print("offset(Event, conn_id)    = {d} (expected 8)\n", .{@offsetOf(zabi.Event, "conn_id")});
    try stdout.print("offset(Event, data_len)   = {d} (expected 16)\n", .{@offsetOf(zabi.Event, "data_len")});
    try stdout.print("offset(Event, data)       = {d} (expected 24)\n", .{@offsetOf(zabi.Event, "data")});
    try stdout.print("offset(Event, reserved)   = {d} (expected 32)\n", .{@offsetOf(zabi.Event, "reserved")});

    try stdout.print("offset(Config, workers)   = {d} (expected 0)\n", .{@offsetOf(zabi.Config, "workers")});
    try stdout.print("offset(Config, port)      = {d} (expected 2)\n", .{@offsetOf(zabi.Config, "port")});
    try stdout.print("offset(Config, max_connections) = {d} (expected 4)\n", .{@offsetOf(zabi.Config, "max_connections")});
    try stdout.print("offset(Config, buffer_size)      = {d} (expected 8)\n", .{@offsetOf(zabi.Config, "buffer_size")});
    try stdout.print("offset(Config, close_timeout_ms) = {d} (expected 20)\n", .{@offsetOf(zabi.Config, "close_timeout_ms")});
    try stdout.print("offset(Config, reserved)  = {d} (expected 24)\n", .{@offsetOf(zabi.Config, "reserved")});

    // Handle encoding smoke test
    const h1 = zabi.Handle.encode(.conn, 0x12345, 0xABCD);
    try stdout.print("Handle.encode(conn, 0x12345, 0xABCD) = 0x{x}\n", .{h1});
    try stdout.print("  decodeType:   {s}\n", .{@tagName(zabi.Handle.decodeType(h1))});
    try stdout.print("  decodeShard:  {d}\n", .{zabi.Handle.decodeShard(h1)});
    try stdout.print("  decodeLocalId: 0x{x}\n", .{zabi.Handle.decodeLocalId(h1)});
}
