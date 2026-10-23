// shm_pool_test.zig — Task 7.2: 从 shm_pool.zig 拆分
// ShmPool 单元测试（借出生命周期、RX 预留、Slab 分配、批量操作、TX 环、生命周期环）。

const std = @import("std");
const parent = @import("shm_pool.zig");
const shm_control = @import("shm_control.zig");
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

const ProcResources = struct { fd_count: usize, mapping_count: usize };

fn countProcFds() usize {
    const dir = std.c.opendir("/proc/self/fd") orelse return std.math.maxInt(usize);
    defer _ = std.c.closedir(dir);
    var count: usize = 0;
    while (std.c.readdir(dir)) |entry| {
        const name = std.mem.sliceTo(&entry.name, 0);
        if (!std.mem.eql(u8, name, ".") and !std.mem.eql(u8, name, "..")) count += 1;
    }
    return count;
}

fn countProcMappingsFor(path: []const u8) usize {
    const maps_path = "/proc/self/maps\x00";
    const fd_raw = std.os.linux.open(maps_path, .{ .ACCMODE = .RDONLY }, 0);
    if (std.os.linux.errno(fd_raw) != .SUCCESS) return std.math.maxInt(usize);
    const fd: i32 = @intCast(fd_raw);
    defer _ = std.os.linux.close(fd);

    var contents: [65536]u8 = undefined;
    var used: usize = 0;
    while (used < contents.len) {
        const read_count = std.os.linux.read(fd, contents[used..].ptr, contents.len - used);
        if (std.os.linux.errno(read_count) != .SUCCESS) return std.math.maxInt(usize);
        if (read_count == 0) break;
        used += read_count;
    }
    var mappings: usize = 0;
    var lines = std.mem.splitScalar(u8, contents[0..used], '\n');
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, path) != null) mappings += 1;
    }
    return mappings;
}

fn procResources(path: []const u8) ProcResources {
    return .{ .fd_count = countProcFds(), .mapping_count = countProcMappingsFor(path) };
}

fn mismatchCleanupChild(path: []const u8) noreturn {
    const before = procResources(path);
    const result = ShmPool.createOrOpen(path, 4, 64, 4, false);
    if (result) |pool| {
        var opened = pool;
        opened.close();
        std.os.linux.exit_group(11);
    } else |err| {
        if (err != error.InvalidMagic) std.os.linux.exit_group(12);
    }
    const after = procResources(path);
    std.os.linux.exit_group(if (std.meta.eql(before, after)) 0 else 13);
}

fn versionMismatchCleanupChild(path: []const u8) noreturn {
    const before = procResources(path);
    const result = ShmPool.createOrOpen(path, 4, 64, 4, false);
    if (result) |pool| {
        var opened = pool;
        opened.close();
        std.os.linux.exit_group(21);
    } else |err| {
        if (err != error.InvalidVersion) std.os.linux.exit_group(22);
    }
    const after = procResources(path);
    std.os.linux.exit_group(if (std.meta.eql(before, after)) 0 else 23);
}

fn runQuietChild(comptime Child: anytype, path: []const u8) !void {
    const child_pid = std.os.linux.fork();
    if (std.os.linux.errno(child_pid) != .SUCCESS) return error.TestForkFailed;
    if (child_pid == 0) {
        const null_path = "/dev/null\x00";
        const null_fd = std.os.linux.open(null_path, .{ .ACCMODE = .WRONLY }, 0);
        if (std.os.linux.errno(null_fd) != .SUCCESS) std.os.linux.exit_group(10);
        _ = std.os.linux.dup2(@intCast(null_fd), 2);
        _ = std.os.linux.close(@intCast(null_fd));
        Child(path);
    }

    var status: u32 = 0;
    const wait_result = std.os.linux.waitpid(@intCast(child_pid), &status, 0);
    if (std.os.linux.errno(wait_result) != .SUCCESS) return error.TestWaitFailed;
    try std.testing.expect(std.os.linux.W.IFEXITED(status));
    try std.testing.expectEqual(@as(u8, 0), std.os.linux.W.EXITSTATUS(status));
}

test "open rejects a short backing file before mmap" {
    const path = "/dev/shm/zlstack_abi_short_pool_test";
    const path_z = path ++ "\x00";
    _ = std.os.linux.unlink(path_z);
    defer _ = std.os.linux.unlink(path_z);

    const fd_raw = std.os.linux.open(path_z, .{ .ACCMODE = .RDWR, .CREAT = true, .TRUNC = true }, 0o600);
    if (std.os.linux.errno(fd_raw) != .SUCCESS) return error.TestOpenFailed;
    const fd: i32 = @intCast(fd_raw);
    defer _ = std.os.linux.close(fd);
    const required = ShmPool.calculateRequiredSize(4, 64, 4);
    const before = procResources(path);
    for ([_]usize{ 128, required - 1 }) |short_size| {
        const truncate_rc = std.os.linux.syscall2(std.os.linux.SYS.ftruncate, @intCast(fd), short_size);
        if (std.os.linux.errno(truncate_rc) != .SUCCESS) return error.TestTruncateFailed;
        for (0..8) |_| {
            try std.testing.expectError(error.ShmTooSmall, ShmPool.createOrOpen(path, 4, 64, 4, false));
        }
    }
    try std.testing.expectEqual(before, procResources(path));
}

test "header mismatch releases fd and mapping resources" {
    const path = "/dev/shm/zlstack_abi_cleanup_mismatch_test";
    const path_z = path ++ "\x00";
    _ = std.os.linux.unlink(path_z);
    defer _ = std.os.linux.unlink(path_z);

    var creator = try ShmPool.createOrOpen(path, 4, 64, 4, true);
    creator.header.magic = 0;
    creator.close();

    const child_pid = std.os.linux.fork();
    if (std.os.linux.errno(child_pid) != .SUCCESS) return error.TestForkFailed;
    if (child_pid == 0) {
        const null_path = "/dev/null\x00";
        const null_fd = std.os.linux.open(null_path, .{ .ACCMODE = .WRONLY }, 0);
        if (std.os.linux.errno(null_fd) != .SUCCESS) std.os.linux.exit_group(10);
        _ = std.os.linux.dup2(@intCast(null_fd), 2);
        _ = std.os.linux.close(@intCast(null_fd));
        mismatchCleanupChild(path);
    }

    var status: u32 = 0;
    const wait_result = std.os.linux.waitpid(@intCast(child_pid), &status, 0);
    if (std.os.linux.errno(wait_result) != .SUCCESS) return error.TestWaitFailed;
    try std.testing.expect(std.os.linux.W.IFEXITED(status));
    try std.testing.expectEqual(@as(u8, 0), std.os.linux.W.EXITSTATUS(status));
}

test "version mismatch releases fd and mapping resources" {
    const path = "/dev/shm/zlstack_abi_version_mismatch_test";
    const path_z = path ++ "\x00";
    _ = std.os.linux.unlink(path_z);
    defer _ = std.os.linux.unlink(path_z);

    var creator = try ShmPool.createOrOpen(path, 4, 64, 4, true);
    creator.header.version = 2;
    creator.close();

    try runQuietChild(versionMismatchCleanupChild, path);
}

test "path allocation failure after mmap releases fd and mapping" {
    const path = "/dev/shm/zlstack_abi_alloc_failure_test";
    const path_z = path ++ "\x00";
    _ = std.os.linux.unlink(path_z);
    defer _ = std.os.linux.unlink(path_z);

    var creator = try ShmPool.createOrOpen(path, 4, 64, 4, true);
    creator.close();

    const before = procResources(path);
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(
        error.OutOfMemory,
        ShmPool.createOrOpenWithControlCapacityUsingAllocator(
            path,
            4,
            64,
            4,
            shm_control.AppControlShm.RING_CAPACITY,
            shm_control.SHM_ABI_VERSION_1,
            false,
            failing.allocator(),
        ),
    );
    try std.testing.expectEqual(before, procResources(path));
}

test "open accepts oversized backing file but maps declared pool length" {
    const path = "/dev/shm/zlstack_abi_oversized_pool_test";
    const path_z = path ++ "\x00";
    _ = std.os.linux.unlink(path_z);
    defer _ = std.os.linux.unlink(path_z);

    var creator = try ShmPool.createOrOpen(path, 4, 64, 4, true);
    const required = creator.mapped_size;
    creator.close();
    const fd_raw = std.os.linux.open(path_z, .{ .ACCMODE = .RDWR }, 0);
    if (std.os.linux.errno(fd_raw) != .SUCCESS) return error.TestOpenFailed;
    const fd: i32 = @intCast(fd_raw);
    defer _ = std.os.linux.close(fd);
    const truncate_rc = std.os.linux.syscall2(std.os.linux.SYS.ftruncate, @intCast(fd), required + 4096);
    if (std.os.linux.errno(truncate_rc) != .SUCCESS) return error.TestTruncateFailed;

    var opened = try ShmPool.createOrOpen(path, 4, 64, 4, false);
    defer opened.close();
    try std.testing.expectEqual(required, opened.mapped_size);
}

test "aggregate RX ring capacity covers every shard" {
    for ([_]u32{ 0, 1, 2, 3, 6 }) |capacity| {
        try std.testing.expectError(error.InvalidRingCapacity, ShmPool.createOrOpen("/dev/null", 4, 64, capacity, false));
    }

    // Existing per-shard ring coverage exercises push/drain on every shard at
    // the minimum valid aggregate capacity of four slots.
    var pool = try testPool(4);
    defer deinitTestPool(&pool);
    for (0..parent.MAX_SHM_SHARDS) |shard| {
        try std.testing.expect(pool.rxPushShard(shard, testDescriptor(300 + shard)));
    }
    var out: [4]ShmDescriptor = undefined;
    try std.testing.expectEqual(@as(usize, 4), pool.drainRxRingForWorker(null, &out));
    for (0..parent.MAX_SHM_SHARDS) |shard| {
        try std.testing.expectEqual(@as(u64, 300 + shard), out[shard].conn_id);
    }
    for (0..parent.MAX_SHM_SHARDS) |shard| {
        try std.testing.expect(pool.rxPushShard(shard, testDescriptor(400 + shard)));
    }
    try std.testing.expectEqual(@as(usize, 4), pool.drainRxRingForWorker(null, &out));
    for (0..parent.MAX_SHM_SHARDS) |shard| {
        try std.testing.expectEqual(@as(u64, 400 + shard), out[shard].conn_id);
    }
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

    try std.testing.expect(reservation.commit(testDescriptor(7)));
    try std.testing.expect(pool.rxPop(&out));
    try std.testing.expectEqual(@as(u64, 7), out.conn_id);
}

test "rx reservation cancel leaves slot available" {
    var pool = try testPool(4);
    defer deinitTestPool(&pool);

    var cancelled = pool.rxReserve() orelse return error.TestUnexpectedResult;
    cancelled.cancel();

    var reservation = pool.rxReserve() orelse return error.TestUnexpectedResult;
    try std.testing.expect(reservation.commit(testDescriptor(11)));

    var out: ShmDescriptor = undefined;
    try std.testing.expect(pool.rxPop(&out));
    try std.testing.expectEqual(@as(u64, 11), out.conn_id);
}

test "rx reservation returns null when ring is full" {
    var pool = try testPool(4);
    defer deinitTestPool(&pool);

    for (0..4) |index| {
        var reservation = pool.rxReserve() orelse return error.TestUnexpectedResult;
        try std.testing.expect(reservation.commit(testDescriptor(@intCast(index))));
    }

    try std.testing.expect(pool.rxReserve() == null);
}

test "commit reports false when target sub-ring is full and can be retried" {
    // P2 回归：rxReserve 只保证聚合环未满；目标 shard 满时 commit 必须
    // 返回 false（描述符未入环），调用方据此归还缓冲区引用。
    var pool = try testPool(4); // sub_ring_capacity = 4/4 = 1
    defer deinitTestPool(&pool);

    var first = pool.rxReserve() orelse return error.TestUnexpectedResult;
    try std.testing.expect(first.commit(testDescriptor(1))); // shard 1

    var second = pool.rxReserve() orelse return error.TestUnexpectedResult;
    // 聚合占用 1/4 未满，但 shard 1（sub_cap=1）已满 → false，可重试
    try std.testing.expect(!second.commit(testDescriptor(5))); // 5%4=1 同 shard
    // 改投空闲 shard → 成功
    try std.testing.expect(second.commit(testDescriptor(2))); // 2%4=2

    var out: ShmDescriptor = undefined;
    try std.testing.expect(pool.rxPop(&out));
    try std.testing.expectEqual(@as(u64, 1), out.conn_id);
    try std.testing.expect(pool.rxPop(&out));
    try std.testing.expectEqual(@as(u64, 2), out.conn_id);
}

test "breakStuck lock helpers clear cross-process lock words" {
    // P2 崩溃恢复逃生门：仅限 supervisor + quiescence（见函数文档），
    // 本测试只验证锁位清零语义。
    var pool = try testPool(4);
    defer deinitTestPool(&pool);

    pool.header.alloc_lock.store(true, .release);
    pool.header.rx_sub_rings[0].push_lock.store(true, .release);
    pool.header.rx_sub_rings[0].drain_lock.store(true, .release);
    pool.header.udp_rx_sub_rings[0].push_lock.store(true, .release);

    pool.breakStuckPoolLocks();
    pool.breakStuckShardLocks();

    try std.testing.expect(!pool.header.alloc_lock.load(.acquire));
    try std.testing.expect(!pool.header.rx_sub_rings[0].push_lock.load(.acquire));
    try std.testing.expect(!pool.header.rx_sub_rings[0].drain_lock.load(.acquire));
    try std.testing.expect(!pool.header.udp_rx_sub_rings[0].push_lock.load(.acquire));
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

test "custom path allocator is used consistently on successful close" {
    const path = "/dev/shm/zlstack_abi_path_allocator_test";
    var pool = try ShmPool.createOrOpenWithControlCapacityUsingAllocator(path, 4, 64, 4, shm_control.AppControlShm.RING_CAPACITY, shm_control.SHM_ABI_VERSION_1, true, std.testing.allocator);
    defer {
        pool.unlink();
        pool.close();
    }
    try std.testing.expectEqualStrings(path, pool.hugepage_path);
}
