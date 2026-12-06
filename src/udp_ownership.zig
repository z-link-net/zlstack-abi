//! UDP ownership-table sidecar infrastructure. The control plane already
//! negotiates prepare/activate capabilities and can map the sidecar; the main
//! UDP packet path still does not consume it. Any future use must bind the
//! mapping to a pool incarnation and define recovery.
const std = @import("std");

const State = enum(u2) { idle = 0, preparing = 1, queued = 2, borrowed = 3 };
const max_generation = std.math.maxInt(u62);
pub const Cell = extern struct {
    word: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),

    fn bits(generation: u62, state: State) u64 {
        return (@as(u64, generation) << 2) | @intFromEnum(state);
    }

    /// Requires exclusive ownership of the corresponding physical pool slot.
    pub fn begin(self: *Cell) !u62 {
        var previous = self.word.load(.acquire);
        while (true) {
            if (previous & 3 != 0) return error.Busy;
            const generation: u62 = @intCast(previous >> 2);
            if (generation == max_generation) return error.GenerationExhausted;
            const next = bits(generation + 1, .preparing);
            if (self.word.cmpxchgWeak(previous, next, .acq_rel, .acquire)) |actual| {
                previous = actual;
            } else return generation + 1;
        }
    }

    fn move(self: *Cell, generation: u62, from: State, to: State) !void {
        if (generation == 0) return error.InvalidTransition;
        if (self.word.cmpxchgStrong(bits(generation, from), bits(generation, to), .acq_rel, .acquire) != null) return error.InvalidTransition;
    }

    /// Mark a prepared generation queued before making its descriptor visible.
    pub fn publish(self: *Cell, generation: u62) !void {
        try self.move(generation, .preparing, .queued);
    }

    pub fn cancelPreparing(self: *Cell, generation: u62) !void {
        try self.move(generation, .preparing, .idle);
    }

    pub fn claim(self: *Cell, generation: u62) !void {
        try self.move(generation, .queued, .borrowed);
    }

    /// Roll back a claim only while the caller exclusively holds the ring
    /// drain lock and has not removed the descriptor from that ring.
    pub fn unclaim(self: *Cell, generation: u62) !void {
        try self.move(generation, .borrowed, .queued);
    }

    /// Ends the borrow before returning the slot to the physical allocator.
    /// A crash between these steps requires quiescent recovery of the slot.
    pub fn release(self: *Cell, generation: u62) !void {
        try self.move(generation, .borrowed, .idle);
    }

    // The caller must prove the descriptor was never published in the ring.
    pub fn cancelUnpublished(self: *Cell, generation: u62) !void {
        try self.move(generation, .queued, .idle);
    }

    /// Reset sidecar state only after an authorized supervisor proves that no
    /// peer can access the cell. This does not reclaim its physical pool slot.
    pub fn recoverQuiescent(self: *Cell) bool {
        const previous = self.word.load(.acquire);
        const state: State = @enumFromInt(@as(u2, @truncate(previous)));
        if (state == .idle) return false;
        const generation: u62 = @intCast(previous >> 2);
        switch (state) {
            .preparing => self.cancelPreparing(generation) catch |err| {
                std.log.warn("recoverQuiescent cancelPreparing error: {any}", .{err});
                return false;
            },
            .queued => self.cancelUnpublished(generation) catch |err| {
                std.log.warn("recoverQuiescent cancelUnpublished error: {any}", .{err});
                return false;
            },
            .borrowed => self.release(generation) catch |err| {
                std.log.warn("recoverQuiescent release error: {any}", .{err});
                return false;
            },
            .idle => return false,
        }
        return true;
    }
};

/// Encodes a nonzero generation in the existing reserved UDP descriptor
/// bytes. Only a future explicitly negotiated ownership mode may use it.
pub fn setDescriptorGeneration(desc: *@import("shm_pool.zig").ShmUdpDesc, generation: u62) !void {
    if (generation == 0) return error.InvalidGeneration;
    desc.rsvd = @truncate(generation);
    std.mem.writeInt(u32, desc._pad[0..4], @truncate(@as(u64, generation) >> 32), .little);
    @memset(desc._pad[4..8], 0);
}

pub fn descriptorGeneration(desc: *const @import("shm_pool.zig").ShmUdpDesc) !u62 {
    if (!std.mem.allEqual(u8, desc._pad[4..8], 0)) return error.InvalidGeneration;
    const value = @as(u64, desc.rsvd) | (@as(u64, std.mem.readInt(u32, desc._pad[0..4], .little)) << 32);
    if (value == 0 or value > max_generation) return error.InvalidGeneration;
    return @intCast(value);
}

/// Per-record disposition after a transactional publication attempt.
/// Only caller_owned entries may be returned to the physical allocator.
pub const BatchItemState = enum { caller_owned, published, quarantined, pending };
pub const BatchPublishResult = struct {
    pushed: usize = 0,
    ring_status: ?@import("shm_pool.zig").ShmPool.PushResult = null,
    preparation_failed: bool = false,
};

/// Prepares and publishes at most 16 exclusively owned slots. Already-published
/// entries remain ring-owned; each uncommitted entry is independently canceled
/// or quarantined. The caller must handle every returned disposition. Matching
/// slot counts do not authenticate the mapping; the caller must bind its
/// incarnation to this exact pool before using this function.
pub fn publishOwnedBatch(pool: *@import("shm_pool.zig").ShmPool, table: Table, shard: usize, descs: []@import("shm_pool.zig").ShmUdpDesc, states: []BatchItemState) !BatchPublishResult {
    if (descs.len > 16 or states.len < descs.len) return error.InvalidBatchSize;
    if (table.cells.len != pool.header.buffer_count) return error.InvalidPoolGeometry;
    @memset(states[0..descs.len], .caller_owned);
    for (descs, 0..) |desc, i| {
        for (descs[0..i]) |previous| {
            if (desc.slot_id == previous.slot_id) {
                @memset(states[0..descs.len], .quarantined);
                return .{ .preparation_failed = true };
            }
        }
    }
    var prepared: usize = 0;
    for (descs, 0..) |*desc, i| {
        const entry = table.cell(desc.slot_id) catch {
            states[i] = .quarantined;
            rollbackPending(table, descs, states, prepared);
            return .{ .preparation_failed = true };
        };
        const generation = entry.begin() catch {
            states[i] = .quarantined;
            rollbackPending(table, descs, states, prepared);
            return .{ .preparation_failed = true };
        };
        setDescriptorGeneration(desc, generation) catch {
            entry.cancelPreparing(generation) catch {
                states[i] = .quarantined;
            };
            rollbackPending(table, descs, states, prepared);
            return .{ .preparation_failed = true };
        };
        entry.publish(generation) catch {
            entry.cancelPreparing(generation) catch {
                states[i] = .quarantined;
            };
            rollbackPending(table, descs, states, prepared);
            return .{ .preparation_failed = true };
        };
        states[i] = .pending;
        prepared += 1;
    }
    const result = pool.udpPushShardBatch(shard, descs);
    @memset(states[0..result.pushed], .published);
    for (result.pushed..prepared) |i| cancelPending(table, &descs[i], &states[i]);
    return .{ .pushed = result.pushed, .ring_status = result.status };
}

fn rollbackPending(table: Table, descs: []@import("shm_pool.zig").ShmUdpDesc, states: []BatchItemState, count: usize) void {
    for (0..count) |i| cancelPending(table, &descs[i], &states[i]);
}

fn cancelPending(table: Table, desc: *const @import("shm_pool.zig").ShmUdpDesc, state: *BatchItemState) void {
    const entry = table.cell(desc.slot_id) catch {
        state.* = .quarantined;
        return;
    };
    const generation = descriptorGeneration(desc) catch {
        state.* = .quarantined;
        return;
    };
    entry.cancelUnpublished(generation) catch {
        state.* = .quarantined;
        return;
    };
    state.* = .caller_owned;
}

pub const MAGIC: u32 = 0x5A554F31; // ZUO1
pub const VERSION: u32 = 1;
pub const MAX_ENTRIES: u32 = 65536;

/// Immutable after the magic is published. Each slot has one corresponding
/// Cell; slot zero is reserved by the existing shared-pool allocator.
pub const Header = extern struct {
    magic: std.atomic.Value(u32),
    version: u32,
    entry_count: u32,
    cell_size: u32,
    pool_incarnation: [16]u8,
    mapped_bytes: u64,
    reserved: [24]u8,
};

comptime {
    if (@sizeOf(Header) != 64 or @alignOf(Header) != 8) @compileError("UDP ownership header layout changed");
    if (@offsetOf(Header, "pool_incarnation") != 16 or @offsetOf(Header, "mapped_bytes") != 32) @compileError("UDP ownership header offsets changed");
    if (@sizeOf(Cell) != 8 or @alignOf(Cell) != 8) @compileError("UDP ownership cell layout changed");
}

pub const Table = struct {
    header: *Header,
    cells: []Cell,

    pub fn requiredBytes(count: u32) !usize {
        if (count < 2 or count > MAX_ENTRIES) return error.InvalidEntryCount;
        return std.math.add(usize, @sizeOf(Header), try std.math.mul(usize, count, @sizeOf(Cell)));
    }

    pub fn cell(self: Table, slot: u32) !*Cell {
        if (slot == 0 or slot >= self.cells.len) return error.InvalidSlot;
        return &self.cells[slot];
    }

    /// Only the creator may call this, before exposing the mapping to readers.
    pub fn initialize(mapping: []u8, count: u32, incarnation: [16]u8) !Table {
        const size = try requiredBytes(count);
        if (mapping.len != size) return error.SizeMismatch;
        if (@intFromPtr(mapping.ptr) % @alignOf(Header) != 0) return error.InvalidAlignment;
        if (std.mem.allEqual(u8, &incarnation, 0)) return error.InvalidIncarnation;
        const header: *Header = @ptrCast(@alignCast(mapping.ptr));
        const cells_ptr: [*]Cell = @ptrCast(@alignCast(mapping.ptr + @sizeOf(Header)));
        const cells = cells_ptr[0..count];
        header.* = .{
            .magic = std.atomic.Value(u32).init(0),
            .version = VERSION,
            .entry_count = count,
            .cell_size = @sizeOf(Cell),
            .pool_incarnation = incarnation,
            .mapped_bytes = size,
            .reserved = [_]u8{0} ** 24,
        };
        for (cells) |*entry| entry.* = .{};
        header.magic.store(MAGIC, .release);
        return .{ .header = header, .cells = cells };
    }

    /// Validates immutable metadata before publishing any pointers. The
    /// caller must keep the mapping and its backing pool alive and immutable.
    pub fn open(mapping: []u8, count: u32, incarnation: [16]u8) !Table {
        if (mapping.len < @sizeOf(Header)) return error.SizeMismatch;
        if (@intFromPtr(mapping.ptr) % @alignOf(Header) != 0) return error.InvalidAlignment;
        if (std.mem.allEqual(u8, &incarnation, 0)) return error.InvalidIncarnation;
        const header: *Header = @ptrCast(@alignCast(mapping.ptr));
        if (header.magic.load(.acquire) != MAGIC) return error.InvalidMagic;
        if (header.version != VERSION or header.cell_size != @sizeOf(Cell)) return error.InvalidVersion;
        if (header.entry_count != count) return error.InvalidEntryCount;
        const size = try requiredBytes(count);
        if (mapping.len != size or header.mapped_bytes != size) return error.SizeMismatch;
        if (!std.mem.eql(u8, &header.pool_incarnation, &incarnation)) return error.InvalidIncarnation;
        if (!std.mem.allEqual(u8, &header.reserved, 0)) return error.InvalidHeader;
        const cells_ptr: [*]Cell = @ptrCast(@alignCast(mapping.ptr + @sizeOf(Header)));
        return .{ .header = header, .cells = cells_ptr[0..count] };
    }

    /// Resets sidecar states only after all mapping users are quiescent.
    /// The return value counts state transitions; physical pool slots are not
    /// reclaimed by this operation and require a separate ownership proof.
    pub fn recoverQuiescentTable(self: Table) usize {
        var count: usize = 0;
        for (self.cells) |*entry| {
            if (entry.recoverQuiescent()) count += 1;
        }
        return count;
    }
};

test "udp ownership: table validates geometry and pool incarnation before use" {
    const size = try Table.requiredBytes(4);
    const mapping = try std.posix.mmap(null, std.heap.page_size_min, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED, .ANONYMOUS = true }, -1, 0);
    defer std.posix.munmap(mapping);
    const region = mapping[0..size];
    const incarnation = [_]u8{1} ** 16;
    try std.testing.expectError(error.InvalidAlignment, Table.open(mapping[1 .. size + 1], 4, incarnation));
    try std.testing.expectError(error.InvalidAlignment, Table.initialize(mapping[1 .. size + 1], 4, incarnation));
    try std.testing.expectError(error.InvalidMagic, Table.open(region, 4, incarnation));
    try std.testing.expectError(error.InvalidIncarnation, Table.initialize(region, 4, [_]u8{0} ** 16));
    try std.testing.expectError(error.InvalidEntryCount, Table.requiredBytes(1));
    try std.testing.expectError(error.InvalidEntryCount, Table.requiredBytes(MAX_ENTRIES + 1));
    const table = try Table.initialize(region, 4, incarnation);
    try std.testing.expectEqual(@as(usize, 4), (try Table.open(region, 4, incarnation)).cells.len);
    try std.testing.expectError(error.InvalidSlot, table.cell(0));
    try std.testing.expectError(error.InvalidSlot, table.cell(4));
    _ = try table.cell(3);
    try std.testing.expectError(error.InvalidIncarnation, Table.open(region, 4, [_]u8{2} ** 16));
    try std.testing.expectError(error.InvalidEntryCount, Table.open(region, 3, incarnation));
    try std.testing.expectError(error.SizeMismatch, Table.open(region[0 .. size - 1], 4, incarnation));
    table.header.reserved[0] = 1;
    try std.testing.expectError(error.InvalidHeader, Table.open(region, 4, incarnation));
    table.header.reserved[0] = 0;
    table.header.version += 1;
    try std.testing.expectError(error.InvalidVersion, Table.open(region, 4, incarnation));
}

test "udp ownership model: stale and duplicate descriptors cannot claim a reused slot" {
    var cell = Cell{};
    const first = try cell.begin();
    try cell.publish(first);
    try cell.claim(first);
    try std.testing.expectError(error.InvalidTransition, cell.claim(first));
    try cell.release(first);
    const next = try cell.begin();
    try cell.publish(next);
    try std.testing.expectError(error.InvalidTransition, cell.claim(first));
    try cell.claim(next);
    try std.testing.expectError(error.InvalidTransition, cell.release(first));
    try cell.release(next);
    try std.testing.expectError(error.InvalidTransition, cell.release(next));
}

test "udp ownership model: unpublished cancellation and exhaustion fail closed" {
    var cell = Cell{};
    const generation = try cell.begin();
    try std.testing.expectError(error.Busy, cell.begin());
    try cell.cancelPreparing(generation);
    try std.testing.expectError(error.InvalidTransition, cell.publish(generation));
    const next = try cell.begin();
    try cell.publish(next);
    try cell.cancelUnpublished(next);
    try std.testing.expectError(error.InvalidTransition, cell.claim(next));
    cell.word.store(Cell.bits(max_generation, .idle), .release);
    try std.testing.expectError(error.GenerationExhausted, cell.begin());
}

test "udp ownership model: cross-process claim consumes a generation once" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const mapping = try std.posix.mmap(null, std.heap.page_size_min, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED, .ANONYMOUS = true }, -1, 0);
    defer std.posix.munmap(mapping);
    const size = try Table.requiredBytes(4);
    const region = mapping[0..size];
    const incarnation = [_]u8{7} ** 16;
    const table = try Table.initialize(region, 4, incarnation);
    const cell = try table.cell(1);
    const generation = try cell.begin();
    try cell.publish(generation);
    const child_pid = std.os.linux.fork();
    if (std.os.linux.errno(child_pid) != .SUCCESS) return error.TestForkFailed;
    if (child_pid == 0) {
        const opened = Table.open(region, 4, incarnation) catch std.os.linux.exit_group(11);
        const opened_cell = opened.cell(1) catch std.os.linux.exit_group(12);
        opened_cell.claim(generation) catch std.os.linux.exit_group(10);
        std.os.linux.exit_group(0);
    }
    var status: u32 = 0;
    if (std.os.linux.errno(std.os.linux.waitpid(@intCast(child_pid), &status, 0)) != .SUCCESS) return error.TestWaitFailed;
    try std.testing.expect(std.os.linux.W.IFEXITED(status));
    try std.testing.expectEqual(@as(u8, 0), std.os.linux.W.EXITSTATUS(status));
    try std.testing.expectError(error.InvalidTransition, cell.claim(generation));
    // The dead child's claim remains borrowed; no blind crash recovery occurs.
    try std.testing.expectError(error.Busy, cell.begin());
    try cell.release(generation); // fixture-only simulation of an authorized supervisor
}

test "udp ownership model: killed borrower remains unavailable without recovery proof" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const mapping = try std.posix.mmap(null, std.heap.page_size_min, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED, .ANONYMOUS = true }, -1, 0);
    defer std.posix.munmap(mapping);
    const cell: *Cell = @ptrCast(@alignCast(mapping.ptr));
    cell.* = .{};
    const generation = try cell.begin();
    try cell.publish(generation);
    var sockets: [2]i32 = undefined;
    if (std.os.linux.errno(std.os.linux.socketpair(std.os.linux.AF.UNIX, std.os.linux.SOCK.SEQPACKET, 0, &sockets)) != .SUCCESS) return error.TestSocketPairFailed;
    defer _ = std.os.linux.close(sockets[0]);
    const child = std.os.linux.fork();
    if (std.os.linux.errno(child) != .SUCCESS) {
        _ = std.os.linux.close(sockets[1]);
        return error.TestForkFailed;
    }
    if (child == 0) {
        _ = std.os.linux.close(sockets[0]);
        cell.claim(generation) catch std.os.linux.exit_group(10);
        const ready = [_]u8{1};
        if (std.os.linux.write(sockets[1], &ready, 1) != 1) std.os.linux.exit_group(11);
        while (true) _ = std.os.linux.pause();
    }
    _ = std.os.linux.close(sockets[1]);
    const pid: i32 = @intCast(child);
    var reaped = false;
    defer if (!reaped) {
        _ = std.os.linux.kill(pid, .KILL);
        var ignored: u32 = 0;
        _ = std.os.linux.waitpid(pid, &ignored, 0);
    };
    var ready = [_]u8{0};
    try std.testing.expectEqual(@as(usize, 1), std.os.linux.read(sockets[0], &ready, 1));
    try std.testing.expectEqual(@as(u8, 1), ready[0]);
    try std.testing.expectEqual(std.os.linux.E.SUCCESS, std.os.linux.errno(std.os.linux.kill(pid, .KILL)));
    var status: u32 = 0;
    try std.testing.expectEqual(std.os.linux.E.SUCCESS, std.os.linux.errno(std.os.linux.waitpid(pid, &status, 0)));
    reaped = true;
    try std.testing.expect(std.os.linux.W.IFSIGNALED(status));
    try std.testing.expectError(error.Busy, cell.begin());
    try std.testing.expectError(error.InvalidTransition, cell.claim(generation));
}

test "udp ownership model: concurrent processes cannot both claim one descriptor" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const mapping = try std.posix.mmap(null, std.heap.page_size_min, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED, .ANONYMOUS = true }, -1, 0);
    defer std.posix.munmap(mapping);
    const cell: *Cell = @ptrCast(@alignCast(mapping.ptr));
    cell.* = .{};
    const generation = try cell.begin();
    try cell.publish(generation);
    var children: [2]usize = undefined;
    var spawned: usize = 0;
    while (spawned < children.len) : (spawned += 1) {
        const child_pid = std.os.linux.fork();
        if (std.os.linux.errno(child_pid) != .SUCCESS) {
            for (children[0..spawned]) |pid| {
                var ignored: u32 = 0;
                _ = std.os.linux.waitpid(@intCast(pid), &ignored, 0);
            }
            return error.TestForkFailed;
        }
        if (child_pid == 0) {
            cell.claim(generation) catch std.os.linux.exit_group(10);
            std.os.linux.exit_group(0);
        }
        children[spawned] = child_pid;
    }
    var wins: usize = 0;
    var rejections: usize = 0;
    for (children) |pid| {
        var status: u32 = 0;
        if (std.os.linux.errno(std.os.linux.waitpid(@intCast(pid), &status, 0)) != .SUCCESS) return error.TestWaitFailed;
        try std.testing.expect(std.os.linux.W.IFEXITED(status));
        switch (std.os.linux.W.EXITSTATUS(status)) {
            0 => wins += 1,
            10 => rejections += 1,
            else => return error.TestUnexpectedResult,
        }
    }
    try std.testing.expectEqual(@as(usize, 1), wins);
    try std.testing.expectEqual(@as(usize, 1), rejections);
    try cell.release(generation); // fixture-only; production needs a recovery protocol
}

test "udp ownership: independent mappings share cell transitions" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const raw_fd = std.os.linux.memfd_create("udp-ownership-test", 0);
    if (std.os.linux.errno(raw_fd) != .SUCCESS) return error.TestMemfdFailed;
    const fd: i32 = @intCast(raw_fd);
    defer _ = std.os.linux.close(fd);
    const size = try Table.requiredBytes(4);
    if (std.os.linux.errno(std.os.linux.ftruncate(fd, @intCast(size))) != .SUCCESS) return error.TestTruncateFailed;
    const first = try std.posix.mmap(null, size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, fd, 0);
    defer std.posix.munmap(first);
    const second = try std.posix.mmap(null, size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, fd, 0);
    defer std.posix.munmap(second);
    try std.testing.expect(@intFromPtr(first.ptr) != @intFromPtr(second.ptr));
    const incarnation = [_]u8{9} ** 16;
    const producer = try Table.initialize(first, 4, incarnation);
    const consumer = try Table.open(second, 4, incarnation);
    const generation = try (try producer.cell(1)).begin();
    try (try producer.cell(1)).publish(generation);
    try (try consumer.cell(1)).claim(generation);
    try std.testing.expectError(error.InvalidTransition, (try producer.cell(1)).claim(generation));
    try (try consumer.cell(1)).release(generation);
}

test "udp ownership: quiescent recovery restores borrowed, queued, and preparing cells to idle" {
    var cell1 = Cell{};
    var cell2 = Cell{};
    var cell3 = Cell{};
    var cell4 = Cell{};

    // cell1: preparing
    _ = try cell1.begin();

    // cell2: queued
    const gen2 = try cell2.begin();
    try cell2.publish(gen2);

    // cell3: borrowed
    const gen3 = try cell3.begin();
    try cell3.publish(gen3);
    try cell3.claim(gen3);

    // cell4: idle

    try std.testing.expect(cell1.recoverQuiescent());
    try std.testing.expect(cell2.recoverQuiescent());
    try std.testing.expect(cell3.recoverQuiescent());
    try std.testing.expect(!cell4.recoverQuiescent());

    // All cells can now begin new generations
    _ = try cell1.begin();
    _ = try cell2.begin();
    _ = try cell3.begin();
    _ = try cell4.begin();
}

/// Owns one sealed shared mapping and its private duplicated descriptor.
/// This is transport infrastructure only; it is not negotiated by zlstack yet.
pub const Mapping = struct {
    fd: i32,
    memory: []align(std.heap.page_size_min) u8,
    table: Table,

    const required_seals = std.os.linux.F.SEAL_SHRINK | std.os.linux.F.SEAL_GROW | std.os.linux.F.SEAL_SEAL;

    /// Creates a new sidecar. The random incarnation must also be conveyed
    /// over an authenticated control channel before a peer can attach.
    pub fn create(count: u32) !Mapping {
        const size = try Table.requiredBytes(count);
        var incarnation: [16]u8 = undefined;
        var offset: usize = 0;
        while (offset < incarnation.len) {
            const rc = std.os.linux.getrandom(incarnation[offset..].ptr, incarnation.len - offset, 1);
            switch (std.os.linux.errno(rc)) {
                .SUCCESS => {
                    if (rc == 0) return error.RandomUnavailable;
                    offset += rc;
                },
                .INTR => continue,
                else => return error.RandomUnavailable,
            }
        }
        if (std.mem.allEqual(u8, &incarnation, 0)) return error.RandomUnavailable;
        const raw_fd = std.os.linux.memfd_create("zlstack-udp-ownership", std.os.linux.MFD.CLOEXEC | std.os.linux.MFD.ALLOW_SEALING);
        if (std.os.linux.errno(raw_fd) != .SUCCESS) return error.CreateFailed;
        const fd: i32 = @intCast(raw_fd);
        errdefer _ = std.os.linux.close(fd);
        if (std.os.linux.errno(std.os.linux.ftruncate(fd, @intCast(size))) != .SUCCESS) return error.TruncateFailed;
        if (std.os.linux.errno(std.os.linux.fcntl(fd, std.os.linux.F.ADD_SEALS, required_seals)) != .SUCCESS) return error.SealFailed;
        const memory = try std.posix.mmap(null, size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, fd, 0);
        errdefer std.posix.munmap(memory);
        const table = try Table.initialize(memory, count, incarnation);
        return .{ .fd = fd, .memory = memory, .table = table };
    }

    /// Duplicates fd; on either success or failure the caller retains its fd.
    /// Validating immutable size seals before mmap prevents truncation races.
    pub fn attach(source_fd: i32, count: u32, incarnation: [16]u8) !Mapping {
        const size = try Table.requiredBytes(count);
        const raw_fd = std.os.linux.fcntl(source_fd, std.os.linux.F.DUPFD_CLOEXEC, 0);
        if (std.os.linux.errno(raw_fd) != .SUCCESS) return error.DuplicateFailed;
        const fd: i32 = @intCast(raw_fd);
        errdefer _ = std.os.linux.close(fd);
        const seals = std.os.linux.fcntl(fd, std.os.linux.F.GET_SEALS, 0);
        if (std.os.linux.errno(seals) != .SUCCESS or seals & required_seals != required_seals) return error.InvalidSeals;
        var stat: std.os.linux.Statx = undefined;
        const stat_rc = std.os.linux.statx(fd, "", std.os.linux.AT.EMPTY_PATH, .{ .SIZE = true }, &stat);
        if (std.os.linux.errno(stat_rc) != .SUCCESS) return error.StatFailed;
        if (stat.size != size) return error.SizeMismatch;
        const memory = try std.posix.mmap(null, size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, fd, 0);
        errdefer std.posix.munmap(memory);
        const table = try Table.open(memory, count, incarnation);
        return .{ .fd = fd, .memory = memory, .table = table };
    }

    pub fn deinit(self: *Mapping) void {
        std.posix.munmap(self.memory);
        _ = std.os.linux.close(self.fd);
        self.* = undefined;
    }
};

test "udp ownership: sealed sidecar validates fd identity and supports independent attachment" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var producer = try Mapping.create(4);
    var producer_alive = true;
    defer if (producer_alive) producer.deinit();
    const incarnation = producer.table.header.pool_incarnation;
    try std.testing.expect(!std.mem.allEqual(u8, &incarnation, 0));
    try std.testing.expectEqual(std.os.linux.E.PERM, std.os.linux.errno(std.os.linux.ftruncate(producer.fd, 0)));
    var wrong_incarnation = incarnation;
    wrong_incarnation[0] ^= 1;
    try std.testing.expectError(error.InvalidIncarnation, Mapping.attach(producer.fd, 4, wrong_incarnation));
    try std.testing.expectError(error.SizeMismatch, Mapping.attach(producer.fd, 3, incarnation));
    try std.testing.expectError(error.DuplicateFailed, Mapping.attach(-1, 4, incarnation));
    var consumer = try Mapping.attach(producer.fd, 4, incarnation);
    defer consumer.deinit();
    try std.testing.expect(producer.fd != consumer.fd);
    const generation = try (try producer.table.cell(1)).begin();
    try (try producer.table.cell(1)).publish(generation);
    producer.deinit();
    producer_alive = false;
    try (try consumer.table.cell(1)).claim(generation);
    try std.testing.expectError(error.InvalidTransition, (try consumer.table.cell(1)).claim(generation));
    try (try consumer.table.cell(1)).release(generation);
}

test "udp ownership: attachment rejects an unsealed sidecar" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const raw_fd = std.os.linux.memfd_create("unsealed-udp-ownership", std.os.linux.MFD.CLOEXEC | std.os.linux.MFD.ALLOW_SEALING);
    if (std.os.linux.errno(raw_fd) != .SUCCESS) return error.TestMemfdFailed;
    const fd: i32 = @intCast(raw_fd);
    defer _ = std.os.linux.close(fd);
    const size = try Table.requiredBytes(4);
    if (std.os.linux.errno(std.os.linux.ftruncate(fd, @intCast(size))) != .SUCCESS) return error.TestTruncateFailed;
    try std.testing.expectError(error.InvalidSeals, Mapping.attach(fd, 4, [_]u8{1} ** 16));
}

test "udp ownership: child independently attaches and claims the sealed sidecar" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var producer = try Mapping.create(4);
    defer producer.deinit();
    const incarnation = producer.table.header.pool_incarnation;
    const generation = try (try producer.table.cell(1)).begin();
    try (try producer.table.cell(1)).publish(generation);
    const child_pid = std.os.linux.fork();
    if (std.os.linux.errno(child_pid) != .SUCCESS) return error.TestForkFailed;
    if (child_pid == 0) {
        var consumer = Mapping.attach(producer.fd, 4, incarnation) catch std.os.linux.exit_group(10);
        producer.deinit(); // drop the inherited view; the duplicate remains valid
        const entry = consumer.table.cell(1) catch std.os.linux.exit_group(11);
        entry.claim(generation) catch std.os.linux.exit_group(12);
        consumer.deinit();
        std.os.linux.exit_group(0);
    }
    var status: u32 = 0;
    if (std.os.linux.errno(std.os.linux.waitpid(@intCast(child_pid), &status, 0)) != .SUCCESS) return error.TestWaitFailed;
    try std.testing.expect(std.os.linux.W.IFEXITED(status));
    try std.testing.expectEqual(@as(u8, 0), std.os.linux.W.EXITSTATUS(status));
    try std.testing.expectError(error.InvalidTransition, (try producer.table.cell(1)).claim(generation));
    // Test-only recovery after waitpid; production needs a full quiescence proof.
    try (try producer.table.cell(1)).release(generation);
}

test "udp ownership: sidecar survives SCM_RIGHTS transfer to a separate process" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var producer = try Mapping.create(4);
    defer producer.deinit();
    const incarnation = producer.table.header.pool_incarnation;
    const generation = try (try producer.table.cell(1)).begin();
    try (try producer.table.cell(1)).publish(generation);
    var sockets: [2]i32 = undefined;
    if (std.os.linux.errno(std.os.linux.socketpair(std.os.linux.AF.UNIX, std.os.linux.SOCK.SEQPACKET, 0, &sockets)) != .SUCCESS) return error.TestSocketPairFailed;
    const child_pid = std.os.linux.fork();
    if (std.os.linux.errno(child_pid) != .SUCCESS) {
        _ = std.os.linux.close(sockets[0]);
        _ = std.os.linux.close(sockets[1]);
        return error.TestForkFailed;
    }
    if (child_pid == 0) {
        _ = std.os.linux.close(sockets[0]);
        producer.deinit(); // force the child to use the transferred fd
        var payload: [24]u8 = undefined;
        var iov = [_]std.posix.iovec{.{ .base = &payload, .len = payload.len }};
        var control: [std.mem.alignForward(usize, @sizeOf(std.os.linux.cmsghdr) + @sizeOf(i32), @alignOf(std.os.linux.cmsghdr))]u8 align(@alignOf(std.os.linux.cmsghdr)) = undefined;
        var msg = std.os.linux.msghdr{ .name = null, .namelen = 0, .iov = &iov, .iovlen = 1, .control = &control, .controllen = control.len, .flags = 0 };
        const received = std.os.linux.recvmsg(sockets[1], &msg, std.os.linux.MSG.CMSG_CLOEXEC);
        if (std.os.linux.errno(received) != .SUCCESS or received != payload.len or msg.flags & (std.os.linux.MSG.CTRUNC | std.os.linux.MSG.TRUNC) != 0) std.os.linux.exit_group(10);
        if (msg.controllen < @sizeOf(std.os.linux.cmsghdr) + @sizeOf(i32)) std.os.linux.exit_group(11);
        const cmsg: *const std.os.linux.cmsghdr = @ptrCast(@alignCast(&control));
        if (cmsg.level != std.os.linux.SOL.SOCKET or cmsg.type != std.os.linux.SCM.RIGHTS or cmsg.len != @sizeOf(std.os.linux.cmsghdr) + @sizeOf(i32)) std.os.linux.exit_group(12);
        const received_fd: *const i32 = @ptrCast(@alignCast(&control[@sizeOf(std.os.linux.cmsghdr)]));
        const expected: [16]u8 = payload[0..16].*;
        const token: u62 = std.math.cast(u62, std.mem.readInt(u64, payload[16..24], .little)) orelse std.os.linux.exit_group(13);
        var consumer = Mapping.attach(received_fd.*, 4, expected) catch std.os.linux.exit_group(14);
        _ = std.os.linux.close(received_fd.*);
        (consumer.table.cell(1) catch std.os.linux.exit_group(15)).claim(token) catch std.os.linux.exit_group(16);
        consumer.deinit();
        _ = std.os.linux.close(sockets[1]);
        std.os.linux.exit_group(0);
    }
    _ = std.os.linux.close(sockets[1]);
    var payload: [24]u8 = undefined;
    @memcpy(payload[0..16], &incarnation);
    std.mem.writeInt(u64, payload[16..24], generation, .little);
    var iov = [_]std.posix.iovec{.{ .base = &payload, .len = payload.len }};
    var control: [std.mem.alignForward(usize, @sizeOf(std.os.linux.cmsghdr) + @sizeOf(i32), @alignOf(std.os.linux.cmsghdr))]u8 align(@alignOf(std.os.linux.cmsghdr)) = [_]u8{0} ** std.mem.alignForward(usize, @sizeOf(std.os.linux.cmsghdr) + @sizeOf(i32), @alignOf(std.os.linux.cmsghdr));
    const cmsg: *std.os.linux.cmsghdr = @ptrCast(@alignCast(&control));
    cmsg.* = .{ .len = @sizeOf(std.os.linux.cmsghdr) + @sizeOf(i32), .level = std.os.linux.SOL.SOCKET, .type = std.os.linux.SCM.RIGHTS };
    const send_fd: *i32 = @ptrCast(@alignCast(&control[@sizeOf(std.os.linux.cmsghdr)]));
    send_fd.* = producer.fd;
    var msg = std.os.linux.msghdr{ .name = null, .namelen = 0, .iov = &iov, .iovlen = 1, .control = &control, .controllen = control.len, .flags = 0 };
    const sent = std.os.linux.syscall3(std.os.linux.SYS.sendmsg, @intCast(sockets[0]), @intFromPtr(&msg), std.os.linux.MSG.NOSIGNAL);
    _ = std.os.linux.close(sockets[0]);
    var status: u32 = 0;
    const waited = std.os.linux.waitpid(@intCast(child_pid), &status, 0);
    if (std.os.linux.errno(sent) != .SUCCESS or sent != payload.len) return error.TestSendFailed;
    if (std.os.linux.errno(waited) != .SUCCESS) return error.TestWaitFailed;
    try std.testing.expect(std.os.linux.W.IFEXITED(status));
    try std.testing.expectEqual(@as(u8, 0), std.os.linux.W.EXITSTATUS(status));
    try std.testing.expectError(error.InvalidTransition, (try producer.table.cell(1)).claim(generation));
    try (try producer.table.cell(1)).release(generation); // test-only recovery after child exit
}

test "udp ownership: descriptor generation encoding rejects invalid reserved bits" {
    var desc = std.mem.zeroes(@import("shm_pool.zig").ShmUdpDesc);
    try std.testing.expectError(error.InvalidGeneration, descriptorGeneration(&desc));
    try std.testing.expectError(error.InvalidGeneration, setDescriptorGeneration(&desc, 0));
    const generation: u62 = 0x12345678abcdef01;
    try setDescriptorGeneration(&desc, generation);
    try std.testing.expectEqual(generation, try descriptorGeneration(&desc));
    desc._pad[7] = 1;
    try std.testing.expectError(error.InvalidGeneration, descriptorGeneration(&desc));
    desc._pad[7] = 0;
    desc._pad[3] |= 0xc0;
    try std.testing.expectError(error.InvalidGeneration, descriptorGeneration(&desc));
}

test "udp ownership: real ring partial publication preserves the published prefix" {
    const shm_pool = @import("shm_pool.zig");
    const header = try std.testing.allocator.create(shm_pool.ShmPoolHeader);
    defer std.testing.allocator.destroy(header);
    header.* = std.mem.zeroes(shm_pool.ShmPoolHeader);
    header.udp_sub_ring_capacity = 2;
    header.udp_sub_ring_mask = 1;
    header.buffer_count = 4;
    var ring: [2 * shm_pool.MAX_SHM_SHARDS]shm_pool.ShmUdpDesc = undefined;
    var pool: shm_pool.ShmPool = undefined;
    pool.header = header;
    pool.udp_rx_ring = &ring;
    var cells = [_]Cell{.{}} ** 4;
    var descs = [_]shm_pool.ShmUdpDesc{std.mem.zeroes(shm_pool.ShmUdpDesc)} ** 3;
    var dummy_header: Header = undefined;
    const table = Table{ .header = &dummy_header, .cells = &cells };
    var states: [3]BatchItemState = undefined;
    for (&descs, 0..) |*desc, i| {
        desc.slot_id = @intCast(i + 1);
        desc.dst_port = 53080;
    }
    // The ownership mapping must describe the same number of physical slots.
    header.buffer_count = 3;
    try std.testing.expectError(error.InvalidPoolGeometry, publishOwnedBatch(&pool, table, 0, &descs, &states));
    try std.testing.expectEqual(@as(u64, 0), cells[1].word.load(.acquire));
    try std.testing.expectEqual(@as(u64, 0), header.udp_rx_sub_rings[0].write_index.load(.acquire));
    header.buffer_count = 4;
    const result = try publishOwnedBatch(&pool, table, 0, &descs, &states);
    try std.testing.expectEqual(@as(usize, 2), result.pushed);
    try std.testing.expectEqual(@as(?shm_pool.ShmPool.PushResult, .ring_full), result.ring_status);
    try std.testing.expectEqualSlices(BatchItemState, &.{ .published, .published, .caller_owned }, &states);
    const generations = [3]u62{ try descriptorGeneration(&descs[0]), try descriptorGeneration(&descs[1]), try descriptorGeneration(&descs[2]) };
    try std.testing.expectError(error.InvalidTransition, cells[3].claim(generations[2]));
    var popped: shm_pool.ShmUdpDesc = undefined;
    try std.testing.expect(pool.udpPop(&popped));
    const stale = popped;
    try cells[1].claim(try descriptorGeneration(&popped));
    try cells[1].release(generations[0]);
    const next = try cells[1].begin();
    try cells[1].publish(next);
    try std.testing.expectError(error.InvalidTransition, cells[1].claim(try descriptorGeneration(&stale)));
    try cells[1].claim(next);
    try cells[1].release(next);
    try std.testing.expect(pool.udpPop(&popped));
    try cells[2].claim(try descriptorGeneration(&popped));
    try cells[2].release(generations[1]);
    try std.testing.expect(!pool.udpPop(&popped));

    // Failed preparation rolls back only the records already prepared.
    const held = try cells[2].begin();
    const failed = try publishOwnedBatch(&pool, table, 0, &descs, &states);
    try std.testing.expect(failed.preparation_failed);
    try std.testing.expectEqualSlices(BatchItemState, &.{ .caller_owned, .quarantined, .caller_owned }, &states);
    try cells[2].cancelPreparing(held);
    const after_rollback = try cells[1].begin();
    try cells[1].cancelPreparing(after_rollback);

    // Contention publishes nothing and returns all successfully canceled slots.
    header.udp_rx_sub_rings[0].push_lock.store(true, .release);
    const contended = try publishOwnedBatch(&pool, table, 0, &descs, &states);
    header.udp_rx_sub_rings[0].push_lock.store(false, .release);
    try std.testing.expectEqual(@as(usize, 0), contended.pushed);
    try std.testing.expectEqual(@as(?shm_pool.ShmPool.PushResult, .lock_contended), contended.ring_status);
    try std.testing.expectEqualSlices(BatchItemState, &.{ .caller_owned, .caller_owned, .caller_owned }, &states);

    // Duplicate slots must never be returned twice to the physical allocator.
    descs[1].slot_id = descs[0].slot_id;
    const duplicate = try publishOwnedBatch(&pool, table, 0, &descs, &states);
    try std.testing.expect(duplicate.preparation_failed);
    try std.testing.expectEqualSlices(BatchItemState, &.{ .quarantined, .quarantined, .quarantined }, &states);
}
