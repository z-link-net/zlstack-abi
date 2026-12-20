//! 跨进程无锁生命周期控制环单元测试。
// 覆盖 AppAcceptEntry/AppCloseEntry 尺寸与控制环游标行为。

const std = @import("std");
const testing = std.testing;
const shm_control = @import("shm_control.zig");
const AppAcceptEntry = shm_control.AppAcceptEntry;
const AppCloseEntry = shm_control.AppCloseEntry;
const AppControlShm = shm_control.AppControlShm;
const net_addr = @import("net_addr.zig");
const SocketAddr = net_addr.SocketAddr;

test "shm_control: AppAcceptEntry and AppCloseEntry sizes and alignments" {
    // 验证严格尺寸
    try testing.expectEqual(@as(usize, 128), @sizeOf(AppAcceptEntry));
    try testing.expectEqual(@as(usize, 32), @sizeOf(AppCloseEntry));

    // 验证缓存行对齐 (128 字节 = 2 条 64B Cacheline, 32 字节 = 1/2 Cacheline)
    try testing.expectEqual(@as(usize, 0), @sizeOf(AppAcceptEntry) % 64);
    try testing.expectEqual(@as(usize, 0), 64 % @sizeOf(AppCloseEntry));
}

test "shm_control: AppControlShm initialization and cursor alignment" {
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

test "shm_control: AppControlShm wrap-around mask arithmetic" {
    const mask = AppControlShm.RING_MASK;
    const cap = AppControlShm.RING_CAPACITY;

    try testing.expectEqual(@as(u32, 32768), cap);
    try testing.expectEqual(@as(u32, 32767), mask);

    // 验证环绕掩码正确
    const index_overflow: u64 = @as(u64, cap) * 5 + 42;
    try testing.expectEqual(@as(u64, 42), index_overflow & mask);
}

test "shm_control: AppControlShm listener pop preserves FIFO and leaves the next listener at head" {
    var ctrl: AppControlShm = undefined;
    ctrl.init();
    var entries: [4]AppAcceptEntry = undefined;
    for (&entries, 0..) |*entry, i| {
        entry.* = std.mem.zeroes(AppAcceptEntry);
        entry.conn_id = i + 1;
        entry.listener_id = if (i < 2 or i == 3) 10 else 20;
    }
    try testing.expectEqual(@as(usize, 4), ctrl.pushAcceptBatch(&entries));

    var out: [4]AppAcceptEntry = undefined;
    try testing.expectEqual(@as(usize, 0), ctrl.popAcceptBatchForListener(20, &out));
    try testing.expectEqual(@as(u64, 4), ctrl.getAcceptDepth());
    try testing.expectEqual(@as(usize, 2), ctrl.popAcceptBatchForListener(10, &out));
    try testing.expectEqual(@as(u64, 1), out[0].conn_id);
    try testing.expectEqual(@as(u64, 2), out[1].conn_id);
    try testing.expectEqual(@as(u64, 20), ctrl.peekAcceptListenerId().?);
    try testing.expectEqual(@as(usize, 1), ctrl.popAcceptBatchForListener(20, &out));
    try testing.expectEqual(@as(u64, 3), out[0].conn_id);
    try testing.expectEqual(@as(u64, 10), ctrl.peekAcceptListenerId().?);
    try testing.expectEqual(@as(usize, 1), ctrl.popAcceptBatchForListener(10, &out));
    try testing.expectEqual(@as(u64, 4), out[0].conn_id);
    try testing.expectEqual(@as(u64, 0), ctrl.getAcceptDepth());
}

test "shm_control: AppControlShm ABI layout stability and zero drift" {
    // 验证既有字段偏移严格不变 (零漂移)
    try testing.expectEqual(@as(usize, 0), @offsetOf(AppControlShm, "accept_write_index"));
    try testing.expectEqual(@as(usize, 64), @offsetOf(AppControlShm, "accept_read_index"));
    try testing.expectEqual(@as(usize, 128), @offsetOf(AppControlShm, "accept_drop_count"));
    try testing.expectEqual(@as(usize, 192), @offsetOf(AppControlShm, "close_write_index"));
    try testing.expectEqual(@as(usize, 256), @offsetOf(AppControlShm, "close_read_index"));
    try testing.expectEqual(@as(usize, 320), @offsetOf(AppControlShm, "close_drop_count"));
    try testing.expectEqual(@as(usize, 384), @offsetOf(AppControlShm, "app_sleeping_count"));
    try testing.expectEqual(@as(usize, 448), @offsetOf(AppControlShm, "daemon_sleeping_flags"));

    // 验证在原 reserved[56] 空间内安全扩展的元数据字段偏移
    try testing.expectEqual(@as(usize, 512), @offsetOf(AppControlShm, "magic"));
    try testing.expectEqual(@as(usize, 516), @offsetOf(AppControlShm, "abi_version"));
    try testing.expectEqual(@as(usize, 520), @offsetOf(AppControlShm, "capabilities"));
    try testing.expectEqual(@as(usize, 528), @offsetOf(AppControlShm, "ring_capacity"));
    try testing.expectEqual(@as(usize, 532), @offsetOf(AppControlShm, "ring_mask"));

    // 验证核心槽位连续数组首地址偏移完全未动（与硬编码头部长度常量交叉锁定：
    // 若两者漂移，此处与 shm_control.zig 的 comptime 断言双重拦截）
    try testing.expectEqual(@as(usize, 576), @offsetOf(AppControlShm, "accept_entries"));
    try testing.expectEqual(AppControlShm.ACCEPT_PAD_HEADER_SIZE, @offsetOf(AppControlShm, "accept_entries"));
    try testing.expectEqual(@as(usize, 576 + 32768 * 128), @offsetOf(AppControlShm, "close_entries"));

    // 验证 v1 容量推导总大小与 @sizeOf 完全一致
    try testing.expectEqual(@sizeOf(AppControlShm), AppControlShm.calculateTotalSize(32768));
}

test "shm_control: AppControlShm version negotiation and dynamic capacity fallback" {
    var ctrl: AppControlShm = undefined;

    // 1. 默认 init() 走 v1 传统模式
    ctrl.init();
    try testing.expectEqual(shm_control.SHM_MAGIC, ctrl.magic);
    try testing.expectEqual(shm_control.SHM_ABI_VERSION_1, ctrl.abi_version);
    try testing.expectEqual(@as(u32, 32768), ctrl.getRingCapacity());
    try testing.expectEqual(@as(u32, 32767), ctrl.getRingMask());

    // 2. 模拟旧版客户端/未识别魔法数 (全零段)，安全降级为 v1 默认容量
    ctrl.magic = 0;
    ctrl.ring_capacity = 0;
    try testing.expectEqual(@as(u32, 32768), ctrl.getRingCapacity());
    try testing.expectEqual(@as(u32, 32767), ctrl.getRingMask());

    // 3. v2 模式协商扩展容量 65536
    ctrl.initWithCapacity(65536, shm_control.SHM_ABI_VERSION_2);
    try testing.expectEqual(shm_control.SHM_MAGIC, ctrl.magic);
    try testing.expectEqual(shm_control.SHM_ABI_VERSION_2, ctrl.abi_version);
    try testing.expectEqual(@as(u32, 65536), ctrl.getRingCapacity());
    try testing.expectEqual(@as(u32, 65535), ctrl.getRingMask());
    try testing.expectEqual(shm_control.SHM_CAP_DYNAMIC_RING, ctrl.capabilities);

    // 4. v2 模式协商扩展容量 131072 (100k+ 并发目标档位)
    ctrl.initWithCapacity(131072, shm_control.SHM_ABI_VERSION_2);
    try testing.expectEqual(@as(u32, 131072), ctrl.getRingCapacity());
    try testing.expectEqual(@as(u32, 131071), ctrl.getRingMask());

    // 5. 水位检测功能验证 (85% 水位线)
    try testing.expectEqual(@as(u64, 0), ctrl.getAcceptDepth());
    try testing.expect(!ctrl.isAcceptWatermarkHigh(85));
    // 模拟积压写入游标推进至 85%
    const threshold_85 = (131072 * 85) / 100;
    ctrl.accept_write_index.store(threshold_85 - 1, .release);
    try testing.expect(!ctrl.isAcceptWatermarkHigh(85));
    ctrl.accept_write_index.store(threshold_85, .release);
    try testing.expect(ctrl.isAcceptWatermarkHigh(85));
}

test "shm_control: AppControlShm v2 getCloseEntries dynamic offset addressing" {
    // Task 5.1: 验证 v2 模式下 getCloseEntries() 的动态偏移寻址正确性。
    // 当 ring_capacity != RING_CAPACITY (32768) 时，close_entries 的起始偏移
    // 必须按实际 capacity 动态计算，而非依赖编译期固定偏移。
    var ctrl: AppControlShm = undefined;

    // 1. v1 模式：getCloseEntries 返回编译期固定偏移的 close_entries 地址
    ctrl.init();
    const v1_close = ctrl.getCloseEntries();
    const v1_expected = @intFromPtr(&ctrl.close_entries);
    try testing.expectEqual(v1_expected, @intFromPtr(v1_close));

    // 2. v2 模式 capacity=65536：close_entries 偏移 = HEADER + 65536*128（与 calculateTotalSize 同源）
    ctrl.initWithCapacity(65536, shm_control.SHM_ABI_VERSION_2);
    const v2_close = ctrl.getCloseEntries();
    const v2_base: [*]u8 = @ptrCast(&ctrl);
    const v2_expected_offset: usize = AppControlShm.ACCEPT_PAD_HEADER_SIZE + 65536 * @sizeOf(AppAcceptEntry);
    try testing.expectEqual(@intFromPtr(v2_base) + v2_expected_offset, @intFromPtr(v2_close));

    // 3. v2 模式 capacity=131072：close_entries 偏移 = HEADER + 131072*128
    ctrl.initWithCapacity(131072, shm_control.SHM_ABI_VERSION_2);
    const v2_131k_close = ctrl.getCloseEntries();
    const v2_131k_expected_offset: usize = AppControlShm.ACCEPT_PAD_HEADER_SIZE + 131072 * @sizeOf(AppAcceptEntry);
    try testing.expectEqual(@intFromPtr(v2_base) + v2_131k_expected_offset, @intFromPtr(v2_131k_close));

    // 4. v1 降级保护：magic 不匹配时 getCloseEntries 回退到编译期固定偏移
    ctrl.magic = 0;
    const fallback_close = ctrl.getCloseEntries();
    try testing.expectEqual(v1_expected, @intFromPtr(fallback_close));
}

test "shm_control: checked operations reject corrupted shared geometry" {
    var ctrl: AppControlShm = undefined;
    ctrl.init();
    var entries: [1]AppAcceptEntry = undefined;
    entries[0] = std.mem.zeroes(AppAcceptEntry);
    entries[0].conn_id = 1;
    try testing.expectEqual(@as(usize, 1), ctrl.pushAcceptBatchChecked(AppControlShm.RING_CAPACITY, &entries));
    var out: [1]AppCloseEntry = undefined;
    try testing.expectEqual(@as(usize, 0), ctrl.popCloseBatchChecked(AppControlShm.RING_CAPACITY, shm_control.SHM_ABI_VERSION_1, &out));

    const saved_mask = ctrl.ring_mask;
    ctrl.ring_mask = 0x0000FFFF;
    try testing.expectEqual(@as(usize, 0), ctrl.pushAcceptBatchChecked(AppControlShm.RING_CAPACITY, &entries));
    try testing.expectEqual(@as(usize, 0), ctrl.popCloseBatchChecked(AppControlShm.RING_CAPACITY, shm_control.SHM_ABI_VERSION_1, &out));
    ctrl.ring_mask = saved_mask;

    ctrl.ring_capacity = 65536;
    try testing.expectEqual(@as(usize, 0), ctrl.pushAcceptBatchChecked(AppControlShm.RING_CAPACITY, &entries));
    ctrl.ring_capacity = AppControlShm.RING_CAPACITY;
    try testing.expect(ctrl.geometryMatches(AppControlShm.RING_CAPACITY, shm_control.SHM_ABI_VERSION_1));
}
