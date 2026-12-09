//! 共享内存池测试共享的导入与辅助函数。
pub const std = @import("std");
pub const parent = @import("shm_pool.zig");
pub const shm_control = @import("shm_control.zig");
pub const ShmPool = parent.ShmPool;
pub const ShmDescriptor = parent.ShmDescriptor;
pub const SlabClass = parent.SlabClass;

pub fn testPool(ring_capacity: u32) !ShmPool {
    const path = "/dev/shm/zlstack_abi_shm_pool_test";
    _ = std.os.linux.unlink(path);
    return ShmPool.createOrOpen(path, ring_capacity, 64, ring_capacity, true);
}

pub fn deinitTestPool(pool: *ShmPool) void {
    pool.unlink();
    pool.close();
}

pub fn poolMapping(pool: *const ShmPool) []u8 {
    return @as([*]u8, @ptrCast(pool.header))[0..pool.mapped_size];
}

pub fn testMapping(size: usize) ![]align(std.heap.page_size_min) u8 {
    return std.posix.mmap(null, size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
}

pub fn testDescriptor(conn_id: u64) ShmDescriptor {
    return .{
        .conn_id = conn_id,
        .buf_index = 0,
        .offset = 0,
        .len = 0,
        .flags = ShmDescriptor.FLAG_CONNECTED,
    };
}

pub const ProcResources = struct { fd_count: usize, mapping_count: usize };

pub fn countProcFds() usize {
    const dir = std.c.opendir("/proc/self/fd") orelse return std.math.maxInt(usize);
    defer _ = std.c.closedir(dir);
    var count: usize = 0;
    while (std.c.readdir(dir)) |entry| {
        const name = std.mem.sliceTo(&entry.name, 0);
        if (!std.mem.eql(u8, name, ".") and !std.mem.eql(u8, name, "..")) count += 1;
    }
    return count;
}

pub fn countProcMappingsFor(path: []const u8) usize {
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

pub fn procResources(path: []const u8) ProcResources {
    return .{ .fd_count = countProcFds(), .mapping_count = countProcMappingsFor(path) };
}

pub fn mismatchCleanupChild(path: []const u8) noreturn {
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

pub fn versionMismatchCleanupChild(path: []const u8) noreturn {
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

pub fn zeroHashMismatchChild(path: []const u8) noreturn {
    const result = ShmPool.createOrOpen(path, 8, 64, 8, false);
    if (result) |pool| {
        var opened = pool;
        opened.close();
        std.os.linux.exit_group(31);
    } else |err| {
        std.os.linux.exit_group(if (err == error.LayoutMismatch) 0 else 32);
    }
}

pub fn nonzeroHashMismatchChild(path: []const u8) noreturn {
    const result = ShmPool.createOrOpen(path, 8, 64, 8, false);
    if (result) |pool| {
        var opened = pool;
        opened.close();
        std.os.linux.exit_group(41);
    } else |err| {
        std.os.linux.exit_group(if (err == error.LayoutMismatch) 0 else 42);
    }
}

pub fn runQuietChild(comptime Child: anytype, path: []const u8) !void {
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

