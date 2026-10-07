// shm_pool_test.zig — Task 7.2: 从 shm_pool.zig 拆分
// ShmPool 单元测试（借出生命周期、RX 预留、Slab 分配、批量操作、TX 环、生命周期环）。

const std = @import("std");
const parent = @import("shm_pool.zig");
const ShmPool = parent.ShmPool;
const ShmDescriptor = parent.ShmDescriptor;
const ShmAcceptSlot = parent.ShmAcceptSlot;
const SlabClass = parent.SlabClass;

fn testPool(ring_capacity: u32) !ShmPool {
    const path = "/dev/shm/zlstack_abi_shm_pool_test";
    _ = std.os.linux.unlink(path);
    return ShmPool.createOrOpen(path, ring_capacity, 64, ring_capacity, true);
}

fn deinitTestPool(pool: *ShmPool) void {
    pool.unlink();
    pool.close();
}

fn testDescriptor(conn_id: u64) ShmDescriptor {
    return .{
        .conn_id = conn_id,
        .buf_index = 0,
        .offset = 0,
        .len = 0,
        .flags = ShmDescriptor.FLAG_CONNECTED,
    };
}

test "P0-TASK15 lent chunk ring acquire and return lifecycle" {
    var pool = try testPool(8);
    defer deinitTestPool(&pool);

    // 配置借出区几何（base=0, count=4）并初始化空闲栈
    pool.header.lend_chunk_base = 0;
    pool.header.lend_chunk_count = 4;
    pool.lendInitStack();

    // app 借出全部 4 个 chunk（LIFO：先借出高序号）
    var acquired: [4]u64 = undefined;
    for (0..4) |i| {
        acquired[i] = pool.lendAcquireChunk() orelse {
            return error.ShouldAcquire;
        };
        try std.testing.expect(acquired[i] < 4);
    }
    // 池空
    try std.testing.expect(pool.lendAcquireChunk() == null);

    // app 归还 2 个，daemon 可再借出
    pool.lendReturnChunk(acquired[0]);
    pool.lendReturnChunk(acquired[1]);
    const again = pool.lendAcquireChunk() orelse return error.ShouldAcquire;
    try std.testing.expect(again < 4);
    // 归还剩余的，确保栈回到可用状态
    pool.lendReturnChunk(again);
    pool.lendReturnChunk(acquired[2]);
    pool.lendReturnChunk(acquired[3]);
    var reclaimed: usize = 0;
    while (pool.lendAcquireChunk()) |_| reclaimed += 1;
    try std.testing.expectEqual(@as(usize, 4), reclaimed);
}

test "rx reservation does not publish before commit" {
    var pool = try testPool(4);
    defer deinitTestPool(&pool);

    var reservation = pool.rxReserve() orelse return error.TestUnexpectedResult;
    var out: ShmDescriptor = undefined;

    try std.testing.expect(!pool.rxPop(&out));

    reservation.commit(testDescriptor(7));
    try std.testing.expect(pool.rxPop(&out));
    try std.testing.expectEqual(@as(u64, 7), out.conn_id);
}

test "rx reservation cancel leaves slot available" {
    var pool = try testPool(4);
    defer deinitTestPool(&pool);

    var cancelled = pool.rxReserve() orelse return error.TestUnexpectedResult;
    cancelled.cancel();

    var reservation = pool.rxReserve() orelse return error.TestUnexpectedResult;
    reservation.commit(testDescriptor(11));

    var out: ShmDescriptor = undefined;
    try std.testing.expect(pool.rxPop(&out));
    try std.testing.expectEqual(@as(u64, 11), out.conn_id);
}

test "rx reservation returns null when ring is full" {
    var pool = try testPool(4);
    defer deinitTestPool(&pool);

    for (0..4) |index| {
        var reservation = pool.rxReserve() orelse return error.TestUnexpectedResult;
        reservation.commit(testDescriptor(@intCast(index)));
    }

    try std.testing.expect(pool.rxReserve() == null);
}

test "SlabClass sizing and alloc / slice / release lifecycle" {
    var pool = try testPool(8);
    defer deinitTestPool(&pool);

    try std.testing.expectEqual(@as(u32, 512), SlabClass.slab_512b.bufferSize());
    try std.testing.expectEqual(@as(u32, 2048), SlabClass.slab_2kb.bufferSize());
    try std.testing.expectEqual(@as(u32, 8192), SlabClass.slab_8kb.bufferSize());
    try std.testing.expectEqual(@as(u32, 65536), SlabClass.slab_64kb.bufferSize());

    try std.testing.expectEqual(SlabClass.slab_512b, SlabClass.fromSize(256));
    try std.testing.expectEqual(SlabClass.slab_2kb, SlabClass.fromSize(1024));
    try std.testing.expectEqual(SlabClass.slab_8kb, SlabClass.fromSize(4096));
    try std.testing.expectEqual(SlabClass.slab_64kb, SlabClass.fromSize(32768));

    const buf_idx = pool.allocSlabWithWatermark(.slab_512b, false) orelse return error.TestUnexpectedResult;
    try std.testing.expect(buf_idx > 0);

    const slice = pool.getSlabSlice(.slab_512b, buf_idx) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 64), slice.len); // pool buffer_size is 64

    pool.releaseSlab(.slab_512b, buf_idx);
}

test "ShmPool allocBufferBatch and releaseBufferBatch" {
    var pool = try testPool(16);
    defer deinitTestPool(&pool);

    var indices: [8]u32 = undefined;
    const allocated = pool.allocBufferBatch(&indices, true);
    try std.testing.expectEqual(@as(usize, 8), allocated);

    for (indices[0..allocated]) |idx| {
        try std.testing.expect(idx > 0);
    }

    pool.releaseBufferBatch(indices[0..allocated]);
    try std.testing.expectEqual(@as(u32, 15), pool.header.free_stack_top);
}

test "ShmPool txPushBatch and txPopBatch" {
    var pool = try testPool(8);
    defer deinitTestPool(&pool);

    const descs = [_]ShmDescriptor{
        testDescriptor(101),
        testDescriptor(102),
        testDescriptor(103),
        testDescriptor(104),
    };

    const pushed = pool.txPushBatch(&descs);
    try std.testing.expectEqual(@as(usize, 4), pushed);

    var out_descs: [8]ShmDescriptor = undefined;
    const popped = pool.txPopBatch(&out_descs);
    try std.testing.expectEqual(@as(usize, 4), popped);

    try std.testing.expectEqual(@as(u64, 101), out_descs[0].conn_id);
    try std.testing.expectEqual(@as(u64, 102), out_descs[1].conn_id);
    try std.testing.expectEqual(@as(u64, 103), out_descs[2].conn_id);
    try std.testing.expectEqual(@as(u64, 104), out_descs[3].conn_id);
}

test "P0-TASK17 lifecycle accept and close rings" {
    var pool = try testPool(8);
    defer deinitTestPool(&pool);

    // 1. Accept ring test: push 3 items, pop batch
    try std.testing.expect(pool.acceptPush(1001, 80, 0));
    try std.testing.expect(pool.acceptPush(1002, 80, 1));
    try std.testing.expect(pool.acceptPush(1003, 80, 2));

    var accepted: [4]ShmAcceptSlot = undefined;
    const accept_cnt = pool.acceptPopBatch(&accepted);
    try std.testing.expectEqual(@as(usize, 3), accept_cnt);
    try std.testing.expectEqual(@as(u64, 1001), accepted[0].conn_id);
    try std.testing.expectEqual(@as(u8, 0), accepted[0].queue_id);
    try std.testing.expectEqual(@as(u64, 1002), accepted[1].conn_id);
    try std.testing.expectEqual(@as(u8, 1), accepted[1].queue_id);
    try std.testing.expectEqual(@as(u64, 1003), accepted[2].conn_id);
    try std.testing.expectEqual(@as(u8, 2), accepted[2].queue_id);

    // 2. Close ring test: push batch of 3 items, pop batch
    const close_ids = [_]u64{ 1001, 1002, 1003 };
    const pushed_close = pool.closePushBatch(&close_ids);
    try std.testing.expectEqual(@as(usize, 3), pushed_close);

    var popped_close: [4]u64 = undefined;
    const close_cnt = pool.closePopBatch(&popped_close);
    try std.testing.expectEqual(@as(usize, 3), close_cnt);
    try std.testing.expectEqual(@as(u64, 1001), popped_close[0]);
    try std.testing.expectEqual(@as(u64, 1002), popped_close[1]);
    try std.testing.expectEqual(@as(u64, 1003), popped_close[2]);
}

test "ShmPool rxPushShard and drainRxRingForWorker SPSC sub-rings" {
    var pool = try testPool(16); // 16 capacity -> sub_cap = 4 per shard
    defer deinitTestPool(&pool);

    // Shard 0 pushes 2 items
    try std.testing.expect(pool.rxPushShard(0, testDescriptor(200)));
    try std.testing.expect(pool.rxPushShard(0, testDescriptor(201)));

    // Shard 1 pushes 1 item
    try std.testing.expect(pool.rxPushShard(1, testDescriptor(202)));

    // Shard 3 pushes 1 item
    try std.testing.expect(pool.rxPushShard(3, testDescriptor(203)));

    try std.testing.expectEqual(@as(u64, 4), pool.rxRingOccupancy());

    // Worker 0 drains (should prioritize Sub-Ring 0)
    var out_descs: [8]ShmDescriptor = undefined;
    const popped = pool.drainRxRingForWorker(0, &out_descs);
    try std.testing.expectEqual(@as(usize, 4), popped);
    try std.testing.expectEqual(@as(u64, 200), out_descs[0].conn_id);
    try std.testing.expectEqual(@as(u64, 201), out_descs[1].conn_id);
    try std.testing.expectEqual(@as(u64, 202), out_descs[2].conn_id);
    try std.testing.expectEqual(@as(u64, 203), out_descs[3].conn_id);

    try std.testing.expectEqual(@as(u64, 0), pool.rxRingOccupancy());
}

test "ShmPool AppControlShm mapping and initialization" {
    var pool = try testPool(8);
    defer deinitTestPool(&pool);

    try std.testing.expect(pool.control_shm_offset > 0);
    try std.testing.expectEqual(@as(u64, 0), pool.control_shm.accept_write_index.load(.monotonic));
    try std.testing.expectEqual(@as(u64, 0), pool.control_shm.accept_read_index.load(.monotonic));
    try std.testing.expectEqual(@as(u64, 0), pool.control_shm.close_write_index.load(.monotonic));
    try std.testing.expectEqual(@as(u64, 0), pool.control_shm.close_read_index.load(.monotonic));
}
