// zlstack-abi/src/shm_control_test.zig
// 跨进程无锁生命周期控制环单元测试

const std = @import("std");
const testing = std.testing;
const shm_control = @import("shm_control.zig");
const AppAcceptEntry = shm_control.AppAcceptEntry;
const AppCloseEntry = shm_control.AppCloseEntry;
const AppControlShm = shm_control.AppControlShm;
const net_addr = @import("net_addr.zig");
const SocketAddr = net_addr.SocketAddr;

test "AppAcceptEntry and AppCloseEntry sizes and alignments" {
    // 验证严格尺寸
    try testing.expectEqual(@as(usize, 128), @sizeOf(AppAcceptEntry));
    try testing.expectEqual(@as(usize, 32), @sizeOf(AppCloseEntry));

    // 验证缓存行对齐 (128 字节 = 2 条 64B Cacheline, 32 字节 = 1/2 Cacheline)
    try testing.expectEqual(@as(usize, 0), @sizeOf(AppAcceptEntry) % 64);
    try testing.expectEqual(@as(usize, 0), 64 % @sizeOf(AppCloseEntry));
}

test "AppControlShm initialization and cursor alignment" {
    var ctrl: AppControlShm = undefined;
    ctrl.init();

    try testing.expectEqual(@as(u64, 0), ctrl.accept_write_index.load(.monotonic));
    try testing.expectEqual(@as(u64, 0), ctrl.accept_read_index.load(.monotonic));
    try testing.expectEqual(@as(u64, 0), ctrl.accept_drop_count.load(.monotonic));

    try testing.expectEqual(@as(u64, 0), ctrl.close_write_index.load(.monotonic));
    try testing.expectEqual(@as(u64, 0), ctrl.close_read_index.load(.monotonic));
    try testing.expectEqual(@as(u64, 0), ctrl.close_drop_count.load(.monotonic));

    try testing.expectEqual(@as(u32, 0), ctrl.app_sleeping_count.load(.monotonic));
    try testing.expectEqual(@as(u32, 0), ctrl.daemon_sleeping_flags.load(.monotonic));

    // 验证关键游标指针在结构体内的 64 字节对齐
    const w_offset = @offsetOf(AppControlShm, "accept_write_index");
    const r_offset = @offsetOf(AppControlShm, "accept_read_index");
    const cw_offset = @offsetOf(AppControlShm, "close_write_index");
    const cr_offset = @offsetOf(AppControlShm, "close_read_index");

    try testing.expectEqual(@as(usize, 0), w_offset % 64);
    try testing.expectEqual(@as(usize, 0), r_offset % 64);
    try testing.expectEqual(@as(usize, 0), cw_offset % 64);
    try testing.expectEqual(@as(usize, 0), cr_offset % 64);

    // 读写游标不在同一条缓存行（彻底避免 False Sharing）
    try testing.expect(r_offset >= w_offset + 64);
    try testing.expect(cr_offset >= cw_offset + 64);
}

test "AppControlShm wrap-around mask arithmetic" {
    const mask = AppControlShm.RING_MASK;
    const cap = AppControlShm.RING_CAPACITY;

    try testing.expectEqual(@as(u32, 32768), cap);
    try testing.expectEqual(@as(u32, 32767), mask);

    // 验证环绕掩码正确
    const index_overflow: u64 = @as(u64, cap) * 5 + 42;
    try testing.expectEqual(@as(u64, 42), index_overflow & mask);
}
