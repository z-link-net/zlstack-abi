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

fn poolMapping(pool: *const ShmPool) []u8 {
    return @as([*]u8, @ptrCast(pool.header))[0..pool.mapped_size];
}

fn testMapping(size: usize) ![]align(std.heap.page_size_min) u8 {
    return std.posix.mmap(null, size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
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

fn zeroHashMismatchChild(path: []const u8) noreturn {
    const result = ShmPool.createOrOpen(path, 8, 64, 8, false);
    if (result) |pool| {
        var opened = pool;
        opened.close();
        std.os.linux.exit_group(31);
    } else |err| {
        std.os.linux.exit_group(if (err == error.LayoutMismatch) 0 else 32);
    }
}

fn nonzeroHashMismatchChild(path: []const u8) noreturn {
    const result = ShmPool.createOrOpen(path, 8, 64, 8, false);
    if (result) |pool| {
        var opened = pool;
        opened.close();
        std.os.linux.exit_group(41);
    } else |err| {
        std.os.linux.exit_group(if (err == error.LayoutMismatch) 0 else 42);
    }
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
        try std.testing.expectEqual(ShmPool.poolRegionOffsetsWithHeaderSize(4, 65, 4, capacity, @sizeOf(parent.ShmPoolHeader)), reg);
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

test "shm_pool: generation exhaustion and epoch reset restores capacity while invalidating stale tokens across multi-queue" {
    var pool = try testPool(8);
    defer deinitTestPool(&pool);
    pool.header.lend_queue_count = 4;
    for (0..4) |q| {
        const queue = &pool.header.lend_queues[q];
        queue.chunk_base = @as(u32, @intCast(100 + q * 100));
        queue.chunk_count = 4;
    }
    pool.lendInitStack();

    const token_q2 = pool.lendAcquireTokenForQueue(2) orelse return error.ShouldAcquire;
    try std.testing.expect(pool.lendReturnChunkForQueueWithGen(2, token_q2.chunk_idx, token_q2.generation));

    const q3 = &pool.header.lend_queues[3];
    const q3_slot = 3 * parent.MAX_LEND_STACK_PER_QUEUE;
    @atomicStore(u64, &pool.lend_stack[q3_slot], (@as(u64, 0x00ff_fffe) << 32) | parent.INVALID_CHUNK_U32, .release);
    q3.free_head.store(parent.packHead(1, @as(u32, @intCast(q3.chunk_base))), .release);
    q3.free_count.store(1, .release);

    const last_token = pool.lendAcquireTokenForQueue(3) orelse return error.ShouldAcquire;
    try std.testing.expectEqual(@as(u32, 0x00ff_ffff), last_token.generation);

    try std.testing.expect(pool.lendReturnChunkForQueueWithGen(3, last_token.chunk_idx, last_token.generation));

    try std.testing.expectEqual(@as(?parent.LendToken, null), pool.lendAcquireTokenForQueue(3));

    try std.testing.expect(!pool.lendClaimForTx(3, last_token.chunk_idx, 0x00ff_fffe));
    try std.testing.expect(!pool.lendReturnChunkForQueueWithGen(3, last_token.chunk_idx, 0x00ff_fffe));

    const total_reclaimed = pool.resetLendPool();
    try std.testing.expectEqual(@as(u32, 16), total_reclaimed);
    try std.testing.expectEqual(@as(u64, 2), q3.epoch.load(.acquire));
    try std.testing.expectEqual(@as(u32, 4), q3.free_count.load(.acquire));

    const fresh_token = pool.lendAcquireTokenForQueue(3) orelse return error.ShouldAcquire;
    try std.testing.expectEqual(@as(u32, 2), fresh_token.generation);

    try std.testing.expect(!pool.lendClaimForTx(3, fresh_token.chunk_idx, 0x00ff_ffff));
    try std.testing.expect(!pool.lendReturnChunkForQueueWithGen(3, fresh_token.chunk_idx, 0x00ff_ffff));

    try std.testing.expect(pool.lendClaimForTx(3, fresh_token.chunk_idx, fresh_token.generation));
    try std.testing.expect(pool.lendReturnInFlightWithGen(3, fresh_token.chunk_idx, fresh_token.generation));
    try std.testing.expectEqual(@as(u32, 4), q3.free_count.load(.acquire));
}

test "shm_pool: disabled lend queue clears stale free count" {
    var pool = try testPool(8);
    defer deinitTestPool(&pool);
    pool.header.lend_queue_count = 1;
    const queue = &pool.header.lend_queues[0];
    queue.chunk_count = 0;
    queue.free_count.store(3, .release);
    pool.lendInitStackForQueue(0);
    try std.testing.expectEqual(@as(u32, 0), queue.free_count.load(.acquire));
    try std.testing.expectEqual(parent.INVALID_LENT_CHUNK, queue.free_head.load(.acquire));
}

test "shm_pool: invalid lend geometry cannot cross queue or sentinel bounds" {
    var pool = try testPool(8);
    defer deinitTestPool(&pool);
    pool.header.lend_queue_count = 1;
    const queue = &pool.header.lend_queues[0];
    queue.chunk_base = 100;
    queue.chunk_count = parent.MAX_LEND_STACK_PER_QUEUE + 1;
    pool.lendInitStackForQueue(0);
    try std.testing.expectEqual(@as(u32, 0), queue.free_count.load(.acquire));
    try std.testing.expectEqual(@as(?u64, null), pool.lendAcquireChunkForQueue(0));
    try std.testing.expectEqual(@as(u32, 0), pool.resetLendPool());
    queue.chunk_base = parent.INVALID_CHUNK_U32 - 1;
    queue.chunk_count = 2;
    pool.lendInitStackForQueue(0);
    pool.lendReturnChunkForQueue(0, parent.INVALID_CHUNK_U32 - 1);
    try std.testing.expectEqual(@as(u32, 0), queue.free_count.load(.acquire));
    try std.testing.expectEqual(@as(?u64, null), pool.lendAcquireChunkForQueue(0));
}

test "shm_pool: auditLendQueue accounts for every chunk across transitions and anomalies" {
    var pool = try testPool(8);
    defer deinitTestPool(&pool);
    pool.header.lend_queue_count = 1;
    const queue = &pool.header.lend_queues[0];
    queue.chunk_base = 50;
    queue.chunk_count = 4;
    pool.lendInitStackForQueue(0);

    var audit = pool.auditQueue(0) orelse return error.ShouldAudit;
    try std.testing.expectEqual(@as(u32, 4), audit.free);
    try std.testing.expectEqual(@as(u32, 4), audit.total_accounted);
    try std.testing.expectEqual(@as(u32, 4), audit.chunk_count);

    // Acquire one chunk: becomes app_borrowed
    const t0 = pool.lendAcquireTokenForQueue(0) orelse return error.ShouldAcquire;
    audit = pool.auditQueue(0) orelse return error.ShouldAudit;
    try std.testing.expectEqual(@as(u32, 3), audit.free);
    try std.testing.expectEqual(@as(u32, 1), audit.app_borrowed);
    try std.testing.expectEqual(@as(u32, 4), audit.total_accounted);

    // Transition app_borrowed -> protocol_owned
    try std.testing.expect(pool.transitionChunkState(0, t0.chunk_idx, t0.generation, .app_borrowed, .protocol_owned, 42, 1));
    audit = pool.auditQueue(0) orelse return error.ShouldAudit;
    try std.testing.expectEqual(@as(u32, 1), audit.protocol_owned);
    try std.testing.expectEqual(@as(u32, 0), audit.app_borrowed);
    try std.testing.expectEqual(@as(u32, 4), audit.total_accounted);

    // Invalid transition: from .app_borrowed should fail (it's in protocol_owned)
    try std.testing.expect(!pool.transitionChunkState(0, t0.chunk_idx, t0.generation, .app_borrowed, .tx_submitted, 42, 1));

    // Transition protocol_owned -> tx_submitted -> cq_completed
    try std.testing.expect(pool.transitionChunkState(0, t0.chunk_idx, t0.generation, .protocol_owned, .tx_submitted, 42, 1));
    try std.testing.expect(pool.transitionChunkState(0, t0.chunk_idx, t0.generation, .tx_submitted, .cq_completed, 42, 1));

    // Return from in-flight: completes to free
    try std.testing.expect(pool.lendReturnInFlightWithGen(0, t0.chunk_idx, t0.generation));
    audit = pool.auditQueue(0) orelse return error.ShouldAudit;
    try std.testing.expectEqual(@as(u32, 4), audit.free);
    try std.testing.expectEqual(@as(u32, 4), audit.total_accounted);

    // Anomaly testing: cross-generation return rejection
    try std.testing.expect(!pool.lendReturnChunkForQueueWithGen(0, t0.chunk_idx, t0.generation + 99));
    audit = pool.auditQueue(0) orelse return error.ShouldAudit;
    try std.testing.expect(audit.cross_gen_returns >= 1);

    // Out-of-bounds return rejection
    try std.testing.expect(!pool.lendReturnChunkForQueueWithGen(0, 99999, 1));
    audit = pool.auditQueue(0) orelse return error.ShouldAudit;
    try std.testing.expect(audit.out_of_bounds_chunks >= 1);

    // Unknown queue return rejection
    try std.testing.expect(!pool.lendReturnChunkForQueueWithGen(99, t0.chunk_idx, 1));
    audit = pool.auditQueue(0) orelse return error.ShouldAudit;
    try std.testing.expect(audit.unknown_queue_returns >= 1);
    try std.testing.expectEqual(@as(u32, 4), audit.unique_identities);

    // Free chain count mismatch anomaly detection
    const saved_head = queue.free_head.load(.acquire);
    queue.free_head.store(parent.packHead(parent.INVALID_CHUNK_U32, 0), .release);
    audit = pool.auditQueue(0) orelse return error.ShouldAudit;
    try std.testing.expect(audit.cycles_detected >= 1);
    queue.free_head.store(saved_head, .release);
}

test "shm_pool: rx reservation does not publish before commit" {
    var pool = try testPool(4);
    defer deinitTestPool(&pool);

    var reservation = pool.rxReserve() orelse return error.TestUnexpectedResult;
    var out: ShmDescriptor = undefined;

    try std.testing.expect(!pool.rxPop(&out));

    try std.testing.expect(reservation.commit(testDescriptor(7)));
    try std.testing.expect(pool.rxPop(&out));
    try std.testing.expectEqual(@as(u64, 7), out.conn_id);
}

test "shm_pool: rx reservation cancel leaves slot available" {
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

test "shm_pool: rx reservation returns null when ring is full" {
    var pool = try testPool(4);
    defer deinitTestPool(&pool);

    for (0..4) |index| {
        var reservation = pool.rxReserve() orelse return error.TestUnexpectedResult;
        try std.testing.expect(reservation.commit(testDescriptor(@intCast(index))));
    }

    try std.testing.expect(pool.rxReserve() == null);
}

test "shm_pool: commit reports false when target sub-ring is full and can be retried" {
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

test "shm_pool: observed shared locks include allocator and each ring direction" {
    var pool = try testPool(4);
    defer deinitTestPool(&pool);

    try std.testing.expect(!pool.hasObservedSharedLock());
    const locks = [_]*std.atomic.Value(bool){
        &pool.header.alloc_lock,
        &pool.header.rx_sub_rings[0].push_lock,
        &pool.header.rx_sub_rings[0].drain_lock,
        &pool.header.udp_rx_sub_rings[0].push_lock,
        &pool.header.udp_rx_sub_rings[0].drain_lock,
    };
    for (locks) |lock| {
        lock.store(true, .release);
        try std.testing.expect(pool.hasObservedSharedLock());
        try std.testing.expect(lock.load(.acquire));
        lock.store(false, .release);
    }
    try std.testing.expect(!pool.hasObservedSharedLock());
}

test "shm_pool: breakStuck lock helpers clear cross-process lock words" {
    // P2 崩溃恢复逃生门：仅限 supervisor + quiescence（见函数文档），
    // 本测试只验证锁位清零语义。
    var pool = try testPool(4);
    defer deinitTestPool(&pool);

    pool.header.alloc_lock.store(true, .release);
    pool.header.rx_sub_rings[0].push_lock.store(true, .release);
    pool.header.rx_sub_rings[0].drain_lock.store(true, .release);
    pool.header.udp_rx_sub_rings[0].push_lock.store(true, .release);

    // 无主持锁（holder=0）：breakStuckPoolLocks 应判定为可救援并清零，返回 true。
    try std.testing.expect(pool.breakStuckPoolLocks());
    pool.breakStuckShardLocks();

    try std.testing.expect(!pool.header.alloc_lock.load(.acquire));
    try std.testing.expect(!pool.header.rx_sub_rings[0].push_lock.load(.acquire));
    try std.testing.expect(!pool.header.rx_sub_rings[0].drain_lock.load(.acquire));
    try std.testing.expect(!pool.header.udp_rx_sub_rings[0].push_lock.load(.acquire));
}

test "shm_pool: rxPushShardDetailed distinguishes ok/ring_full/lock_contended (B0)" {
    // B0 计数契约基础：lock_contended（push_lock 争用）须与 ring_full（背压）可区分，
    // 上层 recordDeliveryPushFailure 据此分离计数。持锁判定先于环满判定。
    var pool = try testPool(64);
    defer deinitTestPool(&pool);
    const cap = pool.header.sub_ring_capacity;
    try std.testing.expect(cap > 0);
    // ok：空环首写
    try std.testing.expectEqual(ShmPool.PushResult.ok, pool.rxPushShardDetailed(0, testDescriptor(1)));
    // 填满 shard 0 sub-ring（已写 1，再写 cap-1 个）
    var i: usize = 1;
    while (i < cap) : (i += 1) {
        try std.testing.expectEqual(ShmPool.PushResult.ok, pool.rxPushShardDetailed(0, testDescriptor(100 + i)));
    }
    // ring_full：环满后再写
    try std.testing.expectEqual(ShmPool.PushResult.ring_full, pool.rxPushShardDetailed(0, testDescriptor(999)));
    // lock_contended：持锁时 tryLockBounded 失败（即使环满也先判锁）
    pool.header.rx_sub_rings[0].push_lock.store(true, .release);
    try std.testing.expectEqual(ShmPool.PushResult.lock_contended, pool.rxPushShardDetailed(0, testDescriptor(1000)));
    pool.header.rx_sub_rings[0].push_lock.store(false, .release);
}

test "shm_pool: rxPushShardBatch empty batch is a no-op (B1)" {
    // B1 批量发布契约：空批不持锁、不推进写游标，返回 ok。
    var pool = try testPool(64);
    defer deinitTestPool(&pool);
    const empty: []const ShmDescriptor = &.{};
    const res = pool.rxPushShardBatch(0, empty);
    try std.testing.expectEqual(@as(usize, 0), res.pushed);
    try std.testing.expectEqual(ShmPool.PushResult.ok, res.status);
    try std.testing.expectEqual(@as(u64, 0), pool.header.rx_sub_rings[0].write_index.load(.monotonic));
}

test "shm_pool: rxPushShardBatch full push preserves order and advances write_index (B1)" {
    // 全推：空环一次持锁写整批，描述符按数组序入环，消费端顺序不变。
    var pool = try testPool(64);
    defer deinitTestPool(&pool);
    var descs: [8]ShmDescriptor = undefined;
    for (&descs, 0..) |*d, i| d.* = testDescriptor(1000 + i);
    const res = pool.rxPushShardBatch(0, &descs);
    try std.testing.expectEqual(@as(usize, 8), res.pushed);
    try std.testing.expectEqual(ShmPool.PushResult.ok, res.status);
    try std.testing.expectEqual(@as(u64, 8), pool.header.rx_sub_rings[0].write_index.load(.monotonic));
    var out: [8]ShmDescriptor = undefined;
    const n = pool.drainRxRingForWorker(null, &out);
    try std.testing.expectEqual(@as(usize, 8), n);
    for (out[0..n], 0..) |d, i| try std.testing.expectEqual(@as(u64, 1000 + i), d.conn_id);
}

test "shm_pool: rxPushShardBatch partial push reports ring_full with committed prefix (B1)" {
    // 部分成功：avail=2 时推 5 个→pushed=2/status=ring_full，仅前缀入环（顺序）。
    // 上层据此只对已发布前缀 committed/通知/记账，其余回退。
    var pool = try testPool(64);
    defer deinitTestPool(&pool);
    const cap = pool.header.sub_ring_capacity;
    try std.testing.expect(cap >= 4);
    var i: usize = 0;
    while (i < cap - 2) : (i += 1) {
        try std.testing.expectEqual(ShmPool.PushResult.ok, pool.rxPushShardDetailed(0, testDescriptor(i)));
    }
    var descs: [5]ShmDescriptor = undefined;
    for (&descs, 0..) |*d, k| d.* = testDescriptor(2000 + k);
    const res = pool.rxPushShardBatch(0, &descs);
    try std.testing.expectEqual(@as(usize, 2), res.pushed);
    try std.testing.expectEqual(ShmPool.PushResult.ring_full, res.status);
    try std.testing.expectEqual(@as(u64, cap), pool.header.rx_sub_rings[0].write_index.load(.monotonic));
    var out: [32]ShmDescriptor = undefined;
    const n = pool.drainRxRingForWorker(null, &out);
    try std.testing.expectEqual(@as(usize, cap), n);
    try std.testing.expectEqual(@as(u64, 2000), out[cap - 2].conn_id);
    try std.testing.expectEqual(@as(u64, 2001), out[cap - 1].conn_id);
}

test "shm_pool: rxPushShardBatch on full ring pushes nothing (B1)" {
    // 满环：avail=0→pushed=0/status=ring_full，写游标不动。
    var pool = try testPool(64);
    defer deinitTestPool(&pool);
    const cap = pool.header.sub_ring_capacity;
    var i: usize = 0;
    while (i < cap) : (i += 1) {
        try std.testing.expectEqual(ShmPool.PushResult.ok, pool.rxPushShardDetailed(0, testDescriptor(i)));
    }
    var descs: [3]ShmDescriptor = undefined;
    for (&descs, 0..) |*d, k| d.* = testDescriptor(3000 + k);
    const res = pool.rxPushShardBatch(0, &descs);
    try std.testing.expectEqual(@as(usize, 0), res.pushed);
    try std.testing.expectEqual(ShmPool.PushResult.ring_full, res.status);
    try std.testing.expectEqual(@as(u64, cap), pool.header.rx_sub_rings[0].write_index.load(.monotonic));
}

test "shm_pool: rxPushShardBatch lock_contended precedes ring_full (B1)" {
    // 锁争用优先：持锁时即使空环也返回 lock_contended（与 rxPushShardDetailed 同序）。
    var pool = try testPool(64);
    defer deinitTestPool(&pool);
    var descs: [3]ShmDescriptor = undefined;
    for (&descs, 0..) |*d, k| d.* = testDescriptor(4000 + k);
    pool.header.rx_sub_rings[0].push_lock.store(true, .release);
    const res = pool.rxPushShardBatch(0, &descs);
    try std.testing.expectEqual(@as(usize, 0), res.pushed);
    try std.testing.expectEqual(ShmPool.PushResult.lock_contended, res.status);
    pool.header.rx_sub_rings[0].push_lock.store(false, .release);
    const res2 = pool.rxPushShardBatch(0, &descs);
    try std.testing.expectEqual(@as(usize, 3), res2.pushed);
    try std.testing.expectEqual(ShmPool.PushResult.ok, res2.status);
}

test "shm_pool: rxPushShardBatch maps shard_idx modulo MAX_SHM_SHARDS (B1)" {
    // 分片映射：shard_idx % MAX_SHM_SHARDS(=4)，shard 0/4 同落 sub-ring 0，shard 1 落 sub-ring 1。
    // 证实 flushAppDelivery 批量分组键须为 projectedShard % MAX_SHM_SHARDS。
    var pool = try testPool(64);
    defer deinitTestPool(&pool);
    var d0: [2]ShmDescriptor = .{ testDescriptor(5000), testDescriptor(5001) };
    var d4: [2]ShmDescriptor = .{ testDescriptor(5002), testDescriptor(5003) };
    const r0 = pool.rxPushShardBatch(0, &d0);
    const r4 = pool.rxPushShardBatch(4, &d4);
    try std.testing.expectEqual(@as(usize, 2), r0.pushed);
    try std.testing.expectEqual(@as(usize, 2), r4.pushed);
    try std.testing.expectEqual(@as(u64, 4), pool.header.rx_sub_rings[0].write_index.load(.monotonic));
    try std.testing.expectEqual(@as(u64, 0), pool.header.rx_sub_rings[1].write_index.load(.monotonic));
    var d1: [1]ShmDescriptor = .{testDescriptor(5004)};
    const r1 = pool.rxPushShardBatch(1, &d1);
    try std.testing.expectEqual(@as(usize, 1), r1.pushed);
    try std.testing.expectEqual(@as(u64, 1), pool.header.rx_sub_rings[1].write_index.load(.monotonic));
}

test "shm_pool: repairTxBatchClaimant trims dead claimant's unpublished tail" {
    // P1-ABI-2026-10 崩溃冻结窗口：生产者 CAS 预留 2 槽后崩溃，
    // 仅发布第 0 槽，写游标停在 +2。消费端应先拿到就绪前缀，
    // 再在下一次消费时惰性定稿死槽（回退写游标至读游标、清零 claimant）。
    var pool = try testPool(8);
    defer deinitTestPool(&pool);

    // 确认已死的 claimant：processIsAlive 对 pid<=0 恒返 false（与 ESRCH 同一门控
    // 分支），用 -1 作为确定性“已死”信号，避免 fork 重复 --listen=- 协议 fd。
    const dead_pid: i32 = -1;
    try std.testing.expect(!parent.processIsAlive(dead_pid));

    const mask = pool.header.ring_mask;
    const w0 = pool.header.tx_write_index.load(.monotonic); // 0
    // 发布 slot0（pos=w0），slot1（pos=w0+1）保持未发布。
    const slot0 = &pool.tx_ring[w0 & mask];
    slot0.desc = testDescriptor(111);
    slot0.sequence.store(w0 + 1, .release);
    // 模拟已 CAS 预留 2 槽：写游标 +2，claimant = 死 pid。
    pool.header.tx_write_index.store(w0 + 2, .release);
    pool.header.tx_batch_claimant.store(parent.encodeLockHolder(dead_pid), .release);

    // 第一次：应消费就绪前缀 slot0（不触发定稿）。
    var out: [4]ShmDescriptor = undefined;
    const got = pool.txPopBatch(out[0..]);
    try std.testing.expectEqual(@as(usize, 1), got);
    try std.testing.expectEqual(@as(u64, 111), out[0].conn_id);

    // 第二次：队首未就绪且 claimant 已死 → 惰性定稿，回退写游标至读游标。
    const got2 = pool.txPopBatch(out[0..]);
    try std.testing.expectEqual(@as(usize, 0), got2);
    try std.testing.expectEqual(
        pool.header.tx_read_index.load(.monotonic),
        pool.header.tx_write_index.load(.monotonic),
    );
    try std.testing.expectEqual(@as(u64, 0), pool.header.tx_batch_claimant.load(.monotonic));
}

test "shm_pool: repairTxBatchClaimant is no-op when claimant still alive" {
    // claimant = 当前存活进程 → 不可回退（正常在途发布）。
    var pool = try testPool(8);
    defer deinitTestPool(&pool);

    const mask = pool.header.ring_mask;
    const w0 = pool.header.tx_write_index.load(.monotonic);
    // 预留 2 槽、均不发布，claimant = 本进程（存活）。
    pool.header.tx_write_index.store(w0 + 2, .release);
    pool.header.tx_batch_claimant.store(parent.encodeLockHolder(std.c.getpid()), .release);

    try std.testing.expect(!pool.repairTxBatchClaimant());
    // 写游标与 claimant 均不变。
    try std.testing.expectEqual(w0 + 2, pool.header.tx_write_index.load(.monotonic));
    try std.testing.expect(pool.header.tx_batch_claimant.load(.monotonic) != 0);
    _ = mask;
}

test "shm_pool: repairCloseBatchClaimant trims dead claimant's unpublished tail" {
    // F1（与 tx 环同构）：Close 生产者 CAS 预留 2 槽后崩溃，仅发布第 0 槽，
    // 写游标停在 +2。消费端先取就绪前缀，下一次消费时惰性定稿死槽。
    var pool = try testPool(8);
    defer deinitTestPool(&pool);

    const dead_pid: i32 = -1;
    try std.testing.expect(!parent.processIsAlive(dead_pid));

    const mask = pool.header.lifecycle_ring_mask;
    const w0 = pool.header.close_write_index.load(.monotonic); // 0
    const slot0 = &pool.close_ring[w0 & mask];
    slot0.conn_id = 999;
    slot0.sequence.store(w0 + 1, .release);
    pool.header.close_write_index.store(w0 + 2, .release);
    pool.header.close_batch_claimant.store(parent.encodeLockHolder(dead_pid), .release);

    var out: [4]u64 = undefined;
    const got = pool.closePopBatch(out[0..]);
    try std.testing.expectEqual(@as(usize, 1), got);
    try std.testing.expectEqual(@as(u64, 999), out[0]);

    // 第二次：队首未就绪且 claimant 已死 → 惰性定稿，回退写游标至读游标。
    const got2 = pool.closePopBatch(out[0..]);
    try std.testing.expectEqual(@as(usize, 0), got2);
    try std.testing.expectEqual(
        pool.header.close_read_index.load(.monotonic),
        pool.header.close_write_index.load(.monotonic),
    );
    try std.testing.expectEqual(@as(u64, 0), pool.header.close_batch_claimant.load(.monotonic));
}

test "shm_pool: repairCloseBatchClaimant is no-op when claimant still alive" {
    // F1: claimant = 当前存活进程 → 不可回退（正常在途发布）。
    var pool = try testPool(8);
    defer deinitTestPool(&pool);

    const w0 = pool.header.close_write_index.load(.monotonic);
    pool.header.close_write_index.store(w0 + 2, .release);
    pool.header.close_batch_claimant.store(parent.encodeLockHolder(std.c.getpid()), .release);

    try std.testing.expect(!pool.repairCloseBatchClaimant());
    try std.testing.expectEqual(w0 + 2, pool.header.close_write_index.load(.monotonic));
    try std.testing.expect(pool.header.close_batch_claimant.load(.monotonic) != 0);
}

test "shm_pool: releaseBuffer guards against refcount underflow on double release" {
    // F2: 重复归还不得把 refcount 从 0 fetchSub 回绕为 0xFFFFFFFF，
    // 也不得重复入 free 栈（否则 buffer 双重回收→数据破坏）。
    var pool = try testPool(16);
    defer deinitTestPool(&pool);

    const buf = pool.allocBuffer().?; // refcount=1
    pool.releaseBuffer(buf); // →0，回收
    try std.testing.expectEqual(@as(u32, 0), pool.ref_counts[buf].load(.acquire));
    const top_after = pool.header.free_stack_top;

    // 二次归还：refcount 已为 0 → 拒绝递减，不回绕、不重复入栈。
    pool.releaseBuffer(buf);
    try std.testing.expectEqual(@as(u32, 0), pool.ref_counts[buf].load(.acquire));
    try std.testing.expectEqual(top_after, pool.header.free_stack_top);

    // 批量路径同防护：对同一 buf 二次批量归还也不得回绕。
    const ids = [_]u32{buf};
    pool.releaseBufferBatch(&ids);
    try std.testing.expectEqual(@as(u32, 0), pool.ref_counts[buf].load(.acquire));
}

test "shm_pool: poolRegionOffsets is the single source of truth for mapped layout" {
    // F3: poolRegionOffsets 必须与 createOrOpen 实际映射、calculateRequiredSize
    // 权威输出完全同源；区域偏移单调递增且 64 对齐。
    const buffer_count: u32 = 64;
    const buffer_size: u32 = 2048;
    const ring_capacity: u32 = 16;
    const ctrl_cap = shm_control.AppControlShm.RING_CAPACITY;
    const reg = parent.ShmPool.poolRegionOffsets(buffer_count, buffer_size, ring_capacity, ctrl_cap);

    // 与 size 公式同源（同一函数派生，必须相等）。
    try std.testing.expectEqual(
        parent.ShmPool.calculateRequiredSizeWithControlCapacity(buffer_count, buffer_size, ring_capacity, ctrl_cap),
        reg.total_size,
    );

    // 偏移单调递增 + 64 对齐（header 之后起）。
    const seq = [_]usize{ reg.rx_ring, reg.tx_ring, reg.ref_counts, reg.free_stack, reg.lend_stack, reg.accept_ring, reg.close_ring, reg.udp_rx_ring, reg.buffers, reg.control_shm };
    var prev_hdr = std.mem.alignForward(usize, @sizeOf(parent.ShmPoolHeader), 64);
    try std.testing.expectEqual(prev_hdr, reg.rx_ring);
    for (seq) |off| {
        try std.testing.expectEqual(@as(usize, 0), off % 64);
        try std.testing.expect(off >= prev_hdr);
        prev_hdr = off;
    }
    try std.testing.expect(reg.control_shm + 1 <= reg.total_size);

    // 与实际 createOrOpen 映射交叉校验：header→rx_ring 基址差、control_shm 偏移一致。
    var pool = try ShmPool.createOrOpenWithControlCapacityUsingAllocator(
        "/dev/shm/zlstack_abi_region_offsets_test",
        buffer_count,
        buffer_size,
        ring_capacity,
        ctrl_cap,
        shm_control.SHM_ABI_VERSION_1,
        true,
        std.testing.allocator,
    );
    defer {
        pool.unlink();
        pool.close();
    }
    const base = @intFromPtr(pool.header);
    try std.testing.expectEqual(reg.rx_ring, @intFromPtr(pool.rx_ring.ptr) - base);
    try std.testing.expectEqual(reg.buffers, @intFromPtr(pool.buffers.ptr) - base);
    try std.testing.expectEqual(reg.control_shm, pool.control_shm_offset);
    try std.testing.expectEqual(reg.total_size, pool.mapped_size);
}

test "shm_pool: drain index anomaly recovery releases pending buffers (no leak)" {
    // P1-ABI-2026-10 t3：sub-ring 写游标异常（diff>cap）时，丢弃待处理描述符前
    // 归还其 SHM buffer，杜绝泄漏；跳过 refcount==0 陈槽防重复归还。
    var pool = try testPool(8);
    defer deinitTestPool(&pool);

    const buf = pool.allocBuffer().?; // refcount=1
    try std.testing.expect(pool.rxPushShard(0, .{
        .conn_id = 0,
        .buf_index = buf,
        .offset = 0,
        .len = 0,
        .flags = ShmDescriptor.FLAG_CONNECTED,
    }));

    const free_before = pool.header.free_stack_top;
    // 注入异常：shard 0 写游标跳到 read + sub_cap + 2（diff > sub_cap=2）。
    const sub = &pool.header.rx_sub_rings[0];
    const r = sub.read_index.load(.monotonic);
    sub.write_index.store(r + pool.header.sub_ring_capacity + 2, .release);

    var out: [4]ShmDescriptor = undefined;
    const got = pool.drainRxRingForWorker(null, out[0..]);
    try std.testing.expectEqual(@as(usize, 0), got); // 异常分片被重置，不产出
    // 泄漏的 buffer 已被归还：free 栈 +1，refcount 归零。
    try std.testing.expectEqual(free_before + 1, pool.header.free_stack_top);
    try std.testing.expectEqual(@as(u32, 0), pool.ref_counts[buf].load(.acquire));
    // 重置后队列恢复空（read==write）。
    try std.testing.expectEqual(sub.write_index.load(.monotonic), sub.read_index.load(.monotonic));
}

test "shm_pool: SlabClass sizing and alloc / slice / release lifecycle" {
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

test "shm_pool: ShmPool allocBufferBatch and releaseBufferBatch" {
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

test "shm_pool: ShmPool txPushBatch and txPopBatch" {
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

test "shm_pool: P0-TASK17 lifecycle accept and close rings" {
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

test "shm_pool: ShmPool rxPushShard and drainRxRingForWorker SPSC sub-rings" {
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

test "shm_pool: ShmPool AppControlShm mapping and initialization" {
    var pool = try testPool(8);
    defer deinitTestPool(&pool);

    try std.testing.expect(pool.control_shm_offset > 0);
    try std.testing.expectEqual(@as(u64, 0), pool.control_shm.accept_write_index.load(.monotonic));
    try std.testing.expectEqual(@as(u64, 0), pool.control_shm.accept_read_index.load(.monotonic));
    try std.testing.expectEqual(@as(u64, 0), pool.control_shm.close_write_index.load(.monotonic));
    try std.testing.expectEqual(@as(u64, 0), pool.control_shm.close_read_index.load(.monotonic));
}

test "shm_pool: custom path allocator is used consistently on successful close" {
    const path = "/dev/shm/zlstack_abi_path_allocator_test";
    var pool = try ShmPool.createOrOpenWithControlCapacityUsingAllocator(path, 4, 64, 4, shm_control.AppControlShm.RING_CAPACITY, shm_control.SHM_ABI_VERSION_1, true, std.testing.allocator);
    defer {
        pool.unlink();
        pool.close();
    }
    try std.testing.expectEqualStrings(path, pool.hugepage_path);
}

test "shm_pool: exclusive creator refuses to replace a live pool" {
    var path_buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "/dev/shm/zlstack_abi_exclusive_{d}", .{std.os.linux.getpid()});
    var first = try ShmPool.createExclusiveWithControlCapacity(path, 4, 64, 4, shm_control.AppControlShm.RING_CAPACITY, shm_control.SHM_ABI_VERSION_1);
    defer deinitTestPool(&first);
    first.header.free_stack_top = 2;
    try std.testing.expectError(error.AlreadyExists, ShmPool.createExclusiveWithControlCapacity(path, 4, 64, 4, shm_control.AppControlShm.RING_CAPACITY, shm_control.SHM_ABI_VERSION_1));
    try std.testing.expectEqual(@as(u32, 2), first.header.free_stack_top);
}
