const support = @import("shm_pool_test_support.zig");
const std = support.std;
const parent = support.parent;
const shm_control = support.shm_control;
const ShmPool = support.ShmPool;
const ShmDescriptor = support.ShmDescriptor;
const SlabClass = support.SlabClass;
const testPool = support.testPool;
const deinitTestPool = support.deinitTestPool;
const poolMapping = support.poolMapping;
const testMapping = support.testMapping;
const testDescriptor = support.testDescriptor;
const ProcResources = support.ProcResources;
const countProcFds = support.countProcFds;
const countProcMappingsFor = support.countProcMappingsFor;
const procResources = support.procResources;
const mismatchCleanupChild = support.mismatchCleanupChild;
const versionMismatchCleanupChild = support.versionMismatchCleanupChild;
const zeroHashMismatchChild = support.zeroHashMismatchChild;
const nonzeroHashMismatchChild = support.nonzeroHashMismatchChild;
const runQuietChild = support.runQuietChild;

test "shm_pool: checked geometry rejects invalid parameters and overflow" {
    const control_capacity = shm_control.AppControlShm.RING_CAPACITY;
    for ([_]u32{ 0, 1 }) |count| {
        try std.testing.expectError(error.InvalidBufferParams, ShmPool.checkedPoolRegionOffsets(count, 64, 4, control_capacity));
        try std.testing.expectError(error.InvalidBufferParams, ShmPool.createOrOpen("/dev/null", count, 64, 4, true));
    }
    try std.testing.expectError(error.InvalidBufferParams, ShmPool.checkedPoolRegionOffsets(4, 0, 4, control_capacity));
    try std.testing.expectError(error.InvalidBufferParams, ShmPool.createOrOpen("/dev/null", 4, 0, 4, true));
    for ([_]u32{ 0, 1, 2, 3, 6, std.math.maxInt(u32) }) |capacity| {
        try std.testing.expectError(error.InvalidRingCapacity, ShmPool.checkedPoolRegionOffsets(4, 64, capacity, control_capacity));
    }
    for ([_]u32{ 0, 3, std.math.maxInt(u32) }) |capacity| {
        try std.testing.expectError(error.InvalidRingCapacity, ShmPool.checkedPoolRegionOffsets(4, 64, 4, capacity));
    }
    try std.testing.expectError(error.Overflow, ShmPool.checkedPoolRegionOffsets(std.math.maxInt(u32), std.math.maxInt(u32), 4, control_capacity));
    try std.testing.expectError(error.Overflow, ShmPool.createOrOpen("/dev/null", std.math.maxInt(u32), std.math.maxInt(u32), 4, true));

    // 不分配巨型映射，只验证动态控制区尺寸与既有 ABI 算法及兼容 wrapper 一致。
    for ([_]u32{ 1, 4, control_capacity, 65536, 131072, 1 << 31 }) |capacity| {
        const reg = try ShmPool.checkedPoolRegionOffsets(4, 65, 4, capacity);
        try std.testing.expectEqual(ShmPool.poolRegionOffsets(4, 65, 4, capacity), reg);
        const control_end = reg.control_shm + shm_control.AppControlShm.calculateTotalSize(capacity);
        try std.testing.expectEqual(std.mem.alignForward(usize, control_end, 2 * 1024 * 1024), reg.total_size);
    }
}

test "shm_pool: mapped validation accepts current v1 without modifying metadata" {
    var pool = try testPool(8);
    defer deinitTestPool(&pool);
    const header_before = std.mem.asBytes(pool.header).*;
    const control_before = std.mem.asBytes(pool.control_shm)[0..shm_control.AppControlShm.ACCEPT_PAD_HEADER_SIZE].*;
    const reg = try ShmPool.validateMappedPool(poolMapping(&pool), shm_control.AppControlShm.RING_CAPACITY, shm_control.SHM_ABI_VERSION_1);
    try std.testing.expectEqual(ShmPool.poolRegionOffsets(8, 64, 8, shm_control.AppControlShm.RING_CAPACITY), reg);
    try std.testing.expectEqualSlices(u8, std.mem.asBytes(&header_before), std.mem.asBytes(pool.header));
    try std.testing.expectEqualSlices(u8, &control_before, std.mem.asBytes(pool.control_shm)[0..control_before.len]);
}

test "shm_pool: mapped validation rejects control zero-mask fallback" {
    const path = "/dev/shm/zlstack_abi_control_mask_validation_test";
    var pool = try ShmPool.createOrOpenWithControlCapacity(path, 4, 64, 4, 2, shm_control.SHM_ABI_VERSION_2, true);
    defer deinitTestPool(&pool);
    pool.control_shm.ring_capacity = 1;
    pool.control_shm.ring_mask = 0;
    // mask=0 会触发旧读取器的默认大环掩码，不能把单槽控制环判为可用。
    try std.testing.expectEqual(shm_control.AppControlShm.RING_MASK, pool.control_shm.getRingMask());
    try std.testing.expectError(error.InvalidControlHeader, ShmPool.validateMappedPool(poolMapping(&pool), 1, shm_control.SHM_ABI_VERSION_2));
    try std.testing.expectError(error.InvalidControlHeader, ShmPool.createOrOpenWithControlCapacity("/dev/null", 4, 64, 4, 1, shm_control.SHM_ABI_VERSION_2, true));
}

test "shm_pool: mapped validation and opener accept current v2 dynamic capacities" {
    const path = "/dev/shm/zlstack_abi_v2_validation_test";
    for ([_]u32{ 2, 65536 }) |capacity| {
        var pool = try ShmPool.createOrOpenWithControlCapacity(path, 4, 64, 4, capacity, shm_control.SHM_ABI_VERSION_2, true);
        defer deinitTestPool(&pool);
        const reg = try ShmPool.validateMappedPool(poolMapping(&pool), capacity, shm_control.SHM_ABI_VERSION_2);
        try std.testing.expectEqual(pool.mapped_size, reg.total_size);
        try std.testing.expectEqual(pool.control_shm_offset, reg.control_shm);
        var opened = try ShmPool.createOrOpenWithControlCapacity(path, 4, 64, 4, capacity, shm_control.SHM_ABI_VERSION_2, false);
        defer opened.close();
        try std.testing.expectEqual(@intFromPtr(opened.control_shm) + shm_control.AppControlShm.ACCEPT_PAD_HEADER_SIZE + @as(usize, capacity) * @sizeOf(shm_control.AppAcceptEntry), @intFromPtr(opened.control_shm.getCloseEntries()));

        pool.control_shm.capabilities = 0;
        try std.testing.expectError(error.InvalidControlHeader, ShmPool.validateMappedPool(poolMapping(&pool), capacity, shm_control.SHM_ABI_VERSION_2));
        pool.control_shm.capabilities = shm_control.SHM_CAP_DYNAMIC_RING | (@as(u64, 1) << 63);
        _ = try ShmPool.validateMappedPool(poolMapping(&pool), capacity, shm_control.SHM_ABI_VERSION_2);
        if (capacity == 1) {
            // 即使头部自称 v1，非默认容量也不能使用静态 close_entries 偏移。
            pool.control_shm.abi_version = shm_control.SHM_ABI_VERSION_1;
            try std.testing.expectError(error.InvalidControlHeader, ShmPool.validateMappedPool(poolMapping(&pool), capacity, shm_control.SHM_ABI_VERSION_1));
        }
    }
}

test "shm_pool: mapped validation rejects short and misaligned mappings before header reads" {
    const mapping = try testMapping(@sizeOf(parent.ShmPoolHeader) + 64);
    defer std.posix.munmap(mapping);
    const capacity = shm_control.AppControlShm.RING_CAPACITY;
    for ([_]usize{ 0, 1, @sizeOf(parent.ShmPoolHeader) - 1 }) |size| {
        try std.testing.expectError(error.ShmTooSmall, ShmPool.validateMappedPool(mapping[0..size], capacity, 1));
    }
    try std.testing.expectError(error.InvalidAlignment, ShmPool.validateMappedPool(mapping[1..], capacity, 1));
    try std.testing.expectError(error.InvalidMagic, ShmPool.validateMappedPool(mapping, capacity, 1));
}

test "shm_pool: mapped validation rejects invalid header geometry without writes" {
    var pool = try testPool(8);
    defer deinitTestPool(&pool);
    const capacity = shm_control.AppControlShm.RING_CAPACITY;
    const Case = struct { field: []const u8, value: u64, expected: ShmPool.PoolValidationError };
    inline for (comptime [_]Case{
        .{ .field = "magic", .value = 0, .expected = error.InvalidMagic },
        .{ .field = "version", .value = 0, .expected = error.InvalidVersion },
        .{ .field = "version", .value = 2, .expected = error.InvalidVersion },
        .{ .field = "layout_hash", .value = 0, .expected = error.LayoutMismatch },
        .{ .field = "layout_hash", .value = parent.computeLayoutHash() ^ 1, .expected = error.LayoutMismatch },
        .{ .field = "buffer_count", .value = 0, .expected = error.InvalidBufferParams },
        .{ .field = "buffer_count", .value = 1, .expected = error.InvalidBufferParams },
        .{ .field = "buffer_size", .value = 0, .expected = error.InvalidBufferParams },
        .{ .field = "buffer_count", .value = std.math.maxInt(u32), .expected = error.SizeMismatch },
        .{ .field = "buffer_size", .value = std.math.maxInt(u32), .expected = error.SizeMismatch },
        .{ .field = "ring_capacity", .value = 0, .expected = error.InvalidRingCapacity },
        .{ .field = "ring_capacity", .value = 2, .expected = error.InvalidRingCapacity },
        .{ .field = "ring_capacity", .value = 6, .expected = error.InvalidRingCapacity },
        .{ .field = "ring_mask", .value = 0, .expected = error.RingParamMismatch },
        .{ .field = "sub_ring_capacity", .value = 0, .expected = error.RingParamMismatch },
        .{ .field = "sub_ring_mask", .value = 0, .expected = error.RingParamMismatch },
        .{ .field = "lifecycle_ring_capacity", .value = 0, .expected = error.RingParamMismatch },
        .{ .field = "lifecycle_ring_mask", .value = 0, .expected = error.RingParamMismatch },
        .{ .field = "udp_sub_ring_capacity", .value = 0, .expected = error.RingParamMismatch },
        .{ .field = "udp_sub_ring_mask", .value = 0, .expected = error.RingParamMismatch },
    }) |case| {
        const original = @field(pool.header, case.field);
        @field(pool.header, case.field) = @intCast(case.value);
        defer @field(pool.header, case.field) = original;
        const before = std.mem.asBytes(pool.header).*;
        try std.testing.expectError(case.expected, ShmPool.validateMappedPool(poolMapping(&pool), capacity, 1));
        try std.testing.expectEqualSlices(u8, &before, std.mem.asBytes(pool.header));
    }
    pool.header.buffer_count = std.math.maxInt(u32);
    pool.header.buffer_size = std.math.maxInt(u32);
    try std.testing.expectError(error.Overflow, ShmPool.validateMappedPool(poolMapping(&pool), capacity, 1));
}

test "shm_pool: mapped validation checks declared and computed sizes before control access" {
    var pool = try testPool(8);
    defer deinitTestPool(&pool);
    const capacity = shm_control.AppControlShm.RING_CAPACITY;
    pool.header.pool_size -= 64;
    try std.testing.expectError(error.SizeMismatch, ShmPool.validateMappedPool(poolMapping(&pool), capacity, 1));
    // 声明长度虽等于切片，checked 布局的完整大小仍不匹配。
    try std.testing.expectError(error.SizeMismatch, ShmPool.validateMappedPool(poolMapping(&pool)[0 .. pool.mapped_size - 64], capacity, 1));
    const mapping = try testMapping(@sizeOf(parent.ShmPoolHeader));
    defer std.posix.munmap(mapping);
    @memcpy(mapping, std.mem.asBytes(pool.header));
    const header: *parent.ShmPoolHeader = @ptrCast(@alignCast(mapping.ptr));
    header.pool_size = mapping.len;
    try std.testing.expectError(error.SizeMismatch, ShmPool.validateMappedPool(mapping, capacity, 1));
}

test "shm_pool: mapped validation rejects malformed control metadata and negotiation" {
    var pool = try testPool(8);
    defer deinitTestPool(&pool);
    const capacity = shm_control.AppControlShm.RING_CAPACITY;
    const Case = struct { field: []const u8, value: u32 };
    inline for (comptime [_]Case{
        .{ .field = "magic", .value = 0 },
        .{ .field = "abi_version", .value = 0 },
        .{ .field = "abi_version", .value = 2 },
        .{ .field = "abi_version", .value = 3 },
        .{ .field = "ring_capacity", .value = 0 },
        .{ .field = "ring_capacity", .value = 3 },
        .{ .field = "ring_capacity", .value = capacity / 2 },
        .{ .field = "ring_mask", .value = 0 },
    }) |case| {
        const original = @field(pool.control_shm, case.field);
        @field(pool.control_shm, case.field) = case.value;
        defer @field(pool.control_shm, case.field) = original;
        const before = std.mem.asBytes(pool.control_shm)[0..shm_control.AppControlShm.ACCEPT_PAD_HEADER_SIZE].*;
        try std.testing.expectError(error.InvalidControlHeader, ShmPool.validateMappedPool(poolMapping(&pool), capacity, 1));
        try std.testing.expectEqualSlices(u8, &before, std.mem.asBytes(pool.control_shm)[0..before.len]);
    }
    for ([_]u32{ 0, 3, std.math.maxInt(u32) }) |version| {
        pool.control_shm.abi_version = version;
        try std.testing.expectError(error.InvalidControlHeader, ShmPool.validateMappedPool(poolMapping(&pool), capacity, version));
        try std.testing.expectError(error.InvalidControlHeader, ShmPool.createOrOpenWithControlCapacity("/dev/null", 4, 64, 4, capacity, version, true));
    }
    pool.control_shm.init();
    for ([_]u32{ 0, 3 }) |invalid_capacity| {
        try std.testing.expectError(error.InvalidRingCapacity, ShmPool.validateMappedPool(poolMapping(&pool), invalid_capacity, 1));
    }
    try std.testing.expectError(error.SizeMismatch, ShmPool.validateMappedPool(poolMapping(&pool), 65536, 2));
    try std.testing.expectError(error.InvalidControlHeader, ShmPool.createOrOpenWithControlCapacity("/dev/null", 4, 64, 4, 4, 1, true));
}

test "shm_pool: opener preserves caller parameter matching and control failure cleanup" {
    var pool = try testPool(8);
    defer deinitTestPool(&pool);
    const before = procResources(pool.hugepage_path);
    try std.testing.expectError(error.ParamMismatch, ShmPool.createOrOpen(pool.hugepage_path, 4, 64, 8, false));
    try std.testing.expectError(error.ParamMismatch, ShmPool.createOrOpen(pool.hugepage_path, 8, 32, 8, false));
    try std.testing.expectError(error.RingParamMismatch, ShmPool.createOrOpen(pool.hugepage_path, 8, 64, 4, false));
    pool.control_shm.magic = 0;
    try std.testing.expectError(error.InvalidControlHeader, ShmPool.createOrOpen(pool.hugepage_path, 8, 64, 8, false));
    try std.testing.expectEqual(before, procResources(pool.hugepage_path));
}

test "shm_pool: open rejects a short backing file before mmap" {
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

test "shm_pool: header mismatch releases fd and mapping resources" {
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

test "shm_pool: version mismatch releases fd and mapping resources" {
    const path = "/dev/shm/zlstack_abi_version_mismatch_test";
    const path_z = path ++ "\x00";
    _ = std.os.linux.unlink(path_z);
    defer _ = std.os.linux.unlink(path_z);

    var creator = try ShmPool.createOrOpen(path, 4, 64, 4, true);
    creator.header.version = 2;
    creator.close();

    try runQuietChild(versionMismatchCleanupChild, path);
}

test "shm_pool: path allocation failure after mmap releases fd and mapping" {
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

test "shm_pool: open accepts oversized backing file but maps declared pool length" {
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

test "shm_pool: opener distinguishes current and rejects zero-hash or mismatched layout headers" {
    const path = "/dev/shm/zlstack_abi_hash_matrix_test";
    _ = std.os.linux.unlink(path ++ "\x00");
    var creator = try ShmPool.createOrOpen(path, 8, 64, 8, true);
    defer deinitTestPool(&creator);
    const current = ShmPool.poolRegionOffsets(8, 64, 8, shm_control.AppControlShm.RING_CAPACITY);
    try std.testing.expectEqual(parent.computeLayoutHash(), creator.header.layout_hash);

    var opened = try ShmPool.createOrOpen(path, 8, 64, 8, false);
    try std.testing.expectEqual(current.rx_ring, @intFromPtr(opened.rx_ring.ptr) - @intFromPtr(opened.header));
    opened.close();

    // 开源 1.0 正式废弃零 hash 回退，opener 必须拒绝零 hash 头部并返回 LayoutMismatch
    creator.header.layout_hash = 0;
    try runQuietChild(zeroHashMismatchChild, path);

    // 非零但指纹不匹配时同样拒绝
    creator.header.layout_hash = parent.computeLayoutHash() ^ 1;
    try runQuietChild(nonzeroHashMismatchChild, path);
}

test "shm_pool: aggregate RX ring capacity covers every shard" {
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

test "shm_pool: P0-TASK15 lent chunk ring acquire and return lifecycle" {
    var pool = try testPool(8);
    defer deinitTestPool(&pool);

    // 配置借出区几何（base=0, count=4）并初始化空闲栈
    pool.header.lend_chunk_base = 0;
    pool.header.lend_chunk_count = 4;
    pool.header.lend_queue_count = 1;
    pool.header.lend_queues[0].chunk_base = 0;
    pool.header.lend_queues[0].chunk_count = 4;
    pool.lendInitStack();

    // app 借出全部 4 个 chunk（LIFO：先借出高序号）
    var acquired: [4]u64 = undefined;
    for (0..4) |i| {
        acquired[i] = pool.lendAcquireChunk() orelse {
            return error.ShouldAcquire;
        };
        try std.testing.expect(parent.LendToken.unpack(acquired[i]).chunk_idx < 4);
    }
    // 池空
    try std.testing.expect(pool.lendAcquireChunk() == null);

    // app 归还 2 个，daemon 可再借出
    pool.lendReturnChunk(acquired[0]);
    pool.lendReturnChunk(acquired[1]);
    const again = pool.lendAcquireChunk() orelse return error.ShouldAcquire;
    try std.testing.expect(parent.LendToken.unpack(again).chunk_idx < 4);
    // 归还剩余的，确保栈回到可用状态
    pool.lendReturnChunk(again);
    pool.lendReturnChunk(acquired[2]);
    pool.lendReturnChunk(acquired[3]);
    var reclaimed: usize = 0;
    while (pool.lendAcquireChunk()) |_| reclaimed += 1;
    try std.testing.expectEqual(@as(usize, 4), reclaimed);
}

test "shm_pool: lend stack rejects double-return instead of self-looping" {
    // P2-ABI-2026-10 t11：重复归还不得使 Treiber 栈自环（否则 acquire 无限
    // 重复弹出同一块）；防护后栈仍恰好回满可用。
    var pool = try testPool(8);
    defer deinitTestPool(&pool);

    // queue 0：base=0 count=4
    pool.header.lend_chunk_base = 0;
    pool.header.lend_chunk_count = 4;
    pool.header.lend_queue_count = 1;
    pool.header.lend_queues[0].chunk_base = 0;
    pool.header.lend_queues[0].chunk_count = 4;
    pool.lendInitStack();

    const c = pool.lendAcquireChunk().?;
    pool.lendReturnChunk(c); // head = c
    pool.lendReturnChunk(c); // 双重归还：栈顶即 c → 幂等丢弃
    var got: usize = 0;
    while (pool.lendAcquireChunk()) |_| got += 1;
    try std.testing.expectEqual(@as(usize, 4), got); // 未膨胀/未成环

    // per-queue：queue0 base=0 count=4
    pool.header.lend_queue_count = 1;
    const q = &pool.header.lend_queues[0];
    q.chunk_base = 0;
    q.chunk_count = 4;
    q.free_count.store(0, .release);
    pool.lendInitStackForQueue(0);
    try std.testing.expectEqual(@as(u32, 4), q.free_count.load(.acquire));

    const c2 = pool.lendAcquireChunkForQueue(0).?;
    try std.testing.expectEqual(@as(u32, 3), q.free_count.load(.acquire));
    pool.lendReturnChunkForQueue(0, c2); // 归还，head=c2
    pool.lendReturnChunkForQueue(0, c2); // 双重归还：free_count 已满=4 → 拒绝
    try std.testing.expectEqual(@as(u32, 4), q.free_count.load(.acquire));

    var got2: usize = 0;
    while (pool.lendAcquireChunkForQueue(0)) |_| got2 += 1;
    try std.testing.expectEqual(@as(usize, 4), got2);
    try std.testing.expectEqual(@as(u32, 0), q.free_count.load(.acquire));
}

test "shm_pool: queue-zero lend aliases share one free stack" {
    var pool = try testPool(8);
    defer deinitTestPool(&pool);
    pool.header.lend_chunk_base = 100;
    pool.header.lend_chunk_count = 2;
    pool.header.lend_queue_count = 1;
    const queue = &pool.header.lend_queues[0];
    queue.chunk_base = 100;
    queue.chunk_count = 2;
    pool.lendInitStack();

    const first = pool.lendAcquireChunkForQueue(0) orelse return error.ShouldAcquire;
    const second = pool.lendAcquireChunk() orelse return error.ShouldAcquire;
    try std.testing.expect(parent.LendToken.unpack(first).chunk_idx != parent.LendToken.unpack(second).chunk_idx);
    try std.testing.expect(pool.lendAcquireChunk() == null);
    pool.lendReturnChunk(first);
    try std.testing.expectEqual(@as(u32, 1), queue.free_count.load(.acquire));
    const reacquired = pool.lendAcquireChunkForQueue(0) orelse return error.ShouldAcquire;
    try std.testing.expectEqual(parent.LendToken.unpack(first).chunk_idx, parent.LendToken.unpack(reacquired).chunk_idx);
    try std.testing.expect(parent.LendToken.unpack(first).generation != parent.LendToken.unpack(reacquired).generation);
    try std.testing.expect(pool.lendAcquireChunk() == null);
}

test "shm_pool: duplicate return below stack head cannot duplicate a chunk" {
    var pool = try testPool(8);
    defer deinitTestPool(&pool);
    pool.header.lend_queue_count = 1;
    const queue = &pool.header.lend_queues[0];
    queue.chunk_base = 100;
    queue.chunk_count = 4;
    pool.lendInitStack();
    const first = pool.lendAcquireChunkForQueue(0) orelse return error.ShouldAcquire;
    const second = pool.lendAcquireChunkForQueue(0) orelse return error.ShouldAcquire;
    const held = pool.lendAcquireChunkForQueue(0) orelse return error.ShouldAcquire;
    pool.lendReturnChunkForQueue(0, first);
    pool.lendReturnChunkForQueue(0, second);
    pool.lendReturnChunkForQueue(0, first);
    try std.testing.expectEqual(@as(u32, 3), queue.free_count.load(.acquire));
    var seen: [4]bool = @splat(false);
    for (0..3) |_| {
        const chunk = pool.lendAcquireChunkForQueue(0) orelse return error.ShouldAcquire;
        try std.testing.expect(parent.LendToken.unpack(chunk).chunk_idx != parent.LendToken.unpack(held).chunk_idx);
        const index: usize = @intCast(parent.LendToken.unpack(chunk).chunk_idx - 100);
        try std.testing.expect(!seen[index]);
        seen[index] = true;
    }
    try std.testing.expectEqual(@as(?u64, null), pool.lendAcquireChunkForQueue(0));
}

test "shm_pool: concurrent lend borrowers never share a chunk" {
    var pool = try testPool(8);
    defer deinitTestPool(&pool);
    pool.header.lend_queue_count = 1;
    const queue = &pool.header.lend_queues[0];
    queue.chunk_base = 100;
    queue.chunk_count = 4;
    pool.lendInitStack();
    const Context = struct {
        pool: *ShmPool,
        held: std.atomic.Value(u32) = .init(0),
        conflict: std.atomic.Value(bool) = .init(false),
        fn run(self: *@This()) void {
            for (0..4000) |_| {
                var chunk: ?u64 = null;
                var spins: usize = 0;
                while (chunk == null) {
                    chunk = self.pool.lendAcquireChunkForQueue(0);
                    if (chunk == null) {
                        spins += 1;
                        if (spins == 10_000_000) {
                            self.conflict.store(true, .release);
                            return;
                        }
                        std.atomic.spinLoopHint();
                    }
                }
                const index: u5 = @intCast(parent.LendToken.unpack(chunk.?).chunk_idx - 100);
                const mask = @as(u32, 1) << index;
                if (self.held.fetchOr(mask, .acq_rel) & mask != 0) self.conflict.store(true, .release);
                _ = self.held.fetchAnd(~mask, .acq_rel);
                self.pool.lendReturnChunkForQueue(0, chunk.?);
            }
        }
    };
    var context = Context{ .pool = &pool };
    var threads: [4]std.Thread = undefined;
    var started: usize = 0;
    defer for (threads[0..started]) |thread| thread.join();
    for (&threads) |*thread| {
        thread.* = try std.Thread.spawn(.{}, Context.run, .{&context});
        started += 1;
    }
    for (threads[0..started]) |thread| thread.join();
    started = 0;
    try std.testing.expect(!context.conflict.load(.acquire));
    try std.testing.expectEqual(@as(u32, 4), queue.free_count.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), context.held.load(.acquire));
}

test "shm_pool: cross process duplicate returns keep one free node" {
    var pool = try testPool(8);
    defer deinitTestPool(&pool);
    pool.header.lend_queue_count = 1;
    const queue = &pool.header.lend_queues[0];
    queue.chunk_base = 100;
    queue.chunk_count = 4;
    pool.lendInitStack();
    const first = pool.lendAcquireChunkForQueue(0) orelse return error.ShouldAcquire;
    const second = pool.lendAcquireChunkForQueue(0) orelse return error.ShouldAcquire;
    const held = pool.lendAcquireChunkForQueue(0) orelse return error.ShouldAcquire;
    const child = std.os.linux.fork();
    if (std.os.linux.errno(child) != .SUCCESS) return error.ForkFailed;
    if (child == 0) {
        pool.lendReturnChunkForQueue(0, first);
        std.os.linux.exit_group(0);
    }
    pool.lendReturnChunkForQueue(0, first);
    var status: u32 = 0;
    const result = std.os.linux.waitpid(@intCast(child), &status, 0);
    try std.testing.expectEqual(std.os.linux.E.SUCCESS, std.os.linux.errno(result));
    try std.testing.expect(std.os.linux.W.IFEXITED(status));
    try std.testing.expectEqual(@as(u8, 0), std.os.linux.W.EXITSTATUS(status));
    pool.lendReturnChunkForQueue(0, second);
    pool.lendReturnChunkForQueue(0, first);
    try std.testing.expectEqual(@as(u32, 3), queue.free_count.load(.acquire));
    var seen: [4]bool = @splat(false);
    for (0..3) |_| {
        const chunk = pool.lendAcquireChunkForQueue(0) orelse return error.ShouldAcquire;
        try std.testing.expect(parent.LendToken.unpack(chunk).chunk_idx != parent.LendToken.unpack(held).chunk_idx);
        const index: usize = @intCast(parent.LendToken.unpack(chunk).chunk_idx - 100);
        try std.testing.expect(!seen[index]);
        seen[index] = true;
    }
    try std.testing.expectEqual(@as(?u64, null), pool.lendAcquireChunkForQueue(0));
}

test "shm_pool: invalid lend queue cannot borrow or return queue zero chunks" {
    var pool = try testPool(8);
    defer deinitTestPool(&pool);
    pool.header.lend_chunk_base = 100;
    pool.header.lend_chunk_count = 2;
    pool.header.lend_queue_count = 1;
    const queue = &pool.header.lend_queues[0];
    queue.chunk_base = 100;
    queue.chunk_count = 2;
    pool.lendInitStack();
    const chunk = pool.lendAcquireChunkForQueue(0) orelse return error.ShouldAcquire;
    const head = queue.free_head.load(.acquire);
    pool.lendReturnChunkForQueue(1, chunk);
    pool.lendReturnChunkForQueue(std.math.maxInt(u32), chunk);
    try std.testing.expectEqual(@as(u32, 1), queue.free_count.load(.acquire));
    try std.testing.expectEqual(head, queue.free_head.load(.acquire));
    try std.testing.expectEqual(@as(?u64, null), pool.lendAcquireChunkForQueue(1));
    try std.testing.expectEqual(@as(?u64, null), pool.lendAcquireChunkForQueue(std.math.maxInt(u32)));
    pool.lendReturnChunkForQueue(0, chunk);
    try std.testing.expectEqual(@as(u32, 2), queue.free_count.load(.acquire));

    pool.header.lend_queue_count = 0;
    pool.lendInitStack();
    try std.testing.expectEqual(@as(?u64, null), pool.lendAcquireChunkForQueue(0));
    pool.lendReturnChunkForQueue(0, 100);
    try std.testing.expectEqual(parent.INVALID_LENT_CHUNK, pool.header.lend_free_head.load(.acquire));
}

test "shm_pool: complete lend snapshot rejects missing and cyclic nodes" {
    var pool = try testPool(8);
    defer deinitTestPool(&pool);
    pool.header.lend_queue_count = 1;
    const queue = &pool.header.lend_queues[0];
    queue.chunk_base = 100;
    queue.chunk_count = 4;
    pool.lendInitStack();
    try std.testing.expect(parent.lendFreeStackSnapshotComplete(pool.header, pool.lend_stack, 0));
    const old_head = queue.free_head.load(.acquire);
    queue.free_head.store(parent.packHead(1, 101), .release);
    try std.testing.expect(!parent.lendFreeStackSnapshotComplete(pool.header, pool.lend_stack, 0));
    queue.free_head.store(old_head, .release);
    @atomicStore(u64, &pool.lend_stack[3], 100, .release);
    try std.testing.expect(!parent.lendFreeStackSnapshotComplete(pool.header, pool.lend_stack, 0));
    @atomicStore(u64, &pool.lend_stack[3], parent.INVALID_CHUNK_U32, .release);
    @atomicStore(u64, &pool.lend_stack[1], parent.NODE_BORROWED, .release);
    try std.testing.expect(!parent.lendFreeStackSnapshotComplete(pool.header, pool.lend_stack, 0));
}

test "shm_pool: borrow generation increments and protects against stale returns" {
    var pool = try testPool(8);
    defer deinitTestPool(&pool);
    pool.header.lend_queue_count = 1;
    const queue = &pool.header.lend_queues[0];
    queue.chunk_base = 100;
    queue.chunk_count = 2;
    pool.lendInitStack();

    const token1 = pool.lendAcquireTokenForQueue(0) orelse return error.ShouldAcquire;
    const chunk1 = token1.chunk_idx;
    const gen1 = token1.generation;
    try std.testing.expect(parent.lendTokenMatches(pool.header, pool.lend_stack, 0, chunk1, gen1));
    try std.testing.expect(gen1 >= 1);
    try std.testing.expectEqual(@as(u32, 100), chunk1);

    try std.testing.expect(pool.lendReturnChunkForQueueWithGen(0, chunk1, gen1));

    const token2 = pool.lendAcquireTokenForQueue(0) orelse return error.ShouldAcquire;
    const chunk2 = token2.chunk_idx;
    const gen2 = token2.generation;
    try std.testing.expectEqual(chunk1, chunk2);
    try std.testing.expect(gen2 > gen1);
    try std.testing.expect(!parent.lendTokenMatches(pool.header, pool.lend_stack, 0, chunk2, gen1));
    try std.testing.expect(!parent.lendTokenMatches(pool.header, pool.lend_stack, 0, chunk2, 0));
    try std.testing.expect(parent.lendTokenMatches(pool.header, pool.lend_stack, 0, chunk2, gen2));

    try std.testing.expect(!pool.lendReturnChunkForQueueWithGen(0, chunk2, 0));
    try std.testing.expect(!pool.lendReturnChunkForQueueWithGen(0, chunk2, gen2 | (1 << 24)));
    try std.testing.expect(!pool.lendReturnChunkForQueueWithGen(0, chunk2, gen1));
    try std.testing.expectEqual(@as(u32, 1), queue.free_count.load(.acquire));

    try std.testing.expect(pool.lendReturnChunkForQueueWithGen(0, chunk2, gen2));
    try std.testing.expect(!parent.lendTokenMatches(pool.header, pool.lend_stack, 0, chunk2, gen2));
    try std.testing.expectEqual(@as(u32, 2), queue.free_count.load(.acquire));
}

test "shm_pool: TX claim excludes borrower return until cancel or completion" {
    var pool = try testPool(8);
    defer deinitTestPool(&pool);
    pool.header.lend_queue_count = 1;
    const queue = &pool.header.lend_queues[0];
    queue.chunk_base = 100;
    queue.chunk_count = 1;
    pool.lendInitStack();
    const first = pool.lendAcquireTokenForQueue(0) orelse return error.ShouldAcquire;
    try std.testing.expect(pool.lendClaimForTx(0, first.chunk_idx, first.generation));
    try std.testing.expect(!pool.lendClaimForTx(0, first.chunk_idx, first.generation));
    try std.testing.expect(!pool.lendReturnChunkForQueueWithGen(0, first.chunk_idx, first.generation));
    try std.testing.expectEqual(@as(u32, 0), queue.free_count.load(.acquire));
    try std.testing.expect(!pool.lendCancelTxClaim(0, first.chunk_idx, first.generation + 1));
    try std.testing.expect(pool.lendCancelTxClaim(0, first.chunk_idx, first.generation));
    try std.testing.expect(pool.lendReturnChunkForQueueWithGen(0, first.chunk_idx, first.generation));
    const second = pool.lendAcquireTokenForQueue(0) orelse return error.ShouldAcquire;
    try std.testing.expect(!pool.lendClaimForTx(0, first.chunk_idx, first.generation));
    try std.testing.expect(pool.lendClaimForTx(0, second.chunk_idx, second.generation));
    try std.testing.expect(!pool.lendReturnInFlightWithGen(0, first.chunk_idx, first.generation));
    try std.testing.expect(pool.lendReturnInFlightWithGen(0, second.chunk_idx, second.generation));
    try std.testing.expectEqual(@as(u32, 1), queue.free_count.load(.acquire));
}

test "shm_pool: exhausted lend generation does not wrap to an old token" {
    var pool = try testPool(8);
    defer deinitTestPool(&pool);
    pool.header.lend_queue_count = 1;
    const queue = &pool.header.lend_queues[0];
    queue.chunk_base = 100;
    queue.chunk_count = 1;
    pool.lendInitStack();
    @atomicStore(u64, &pool.lend_stack[0], (@as(u64, 0x00ff_ffff) << 32) | parent.INVALID_CHUNK_U32, .release);
    const head = queue.free_head.load(.acquire);
    try std.testing.expectEqual(@as(?parent.LendToken, null), pool.lendAcquireTokenForQueue(0));
    try std.testing.expectEqual(head, queue.free_head.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), queue.free_count.load(.acquire));
}

