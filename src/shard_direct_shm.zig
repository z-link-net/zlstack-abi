//! D1.5 候选独立 Shard-Direct 数据面 region 布局（不改现有 App 池布局 7）。
//! 定义头部、lane 控制块、提交描述符与确定性布局哈希；尚未接入注册/数据路径。

const std = @import("std");
const contract = @import("contract_generated.zig");

pub const SHARD_DIRECT_MAGIC: u32 = contract.magic.shard_direct;
pub const LAYOUT_VERSION: u32 = contract.defaults.shard_direct_layout_version;
pub const MAX_LANES: usize = contract.defaults.shard_direct_max_lanes;
pub const DEFAULT_RING_CAPACITY: u32 = contract.defaults.shard_direct_ring_capacity;
pub const SLOT_BYTES: u32 = contract.defaults.shard_direct_slot_bytes;
pub const MAX_RING_CAPACITY: u32 = 65536;

pub const SubmitKind = enum(u8) {
    copy_tx = 0,
    lent_tx = 1,
    _,
};

pub const LaneKind = enum(u8) {
    app_tx_submit = 0,
    app_result_release = 1,
    _,
};

pub const ShardDirectSubmitDesc = extern struct {
    conn_id: u64 = 0,
    submit_seq: u32 = 0,
    generation: u32 = 0,
    buf_index: u32 = 0,
    buf_offset: u32 = 0,
    len: u32 = 0,
    worker_index: u16 = 0,
    shard_index: u16 = 0,
    flags: u16 = 0,
    kind: u8 = 0,
    _reserved0: u8 = 0,
    _reserved1: [28]u8 = [_]u8{0} ** 28,

    /// D3.7 观测：在保留区中携带入队单调时钟（0 表示未采样）。
    /// 不改变 64B 布局或 layout hash；生产端采样写入，消费端计算排队年龄。
    pub fn setEnqueueNs(self: *@This(), now_ns: u64) void {
        std.mem.writeInt(u64, self._reserved1[0..8], now_ns, .little);
    }

    pub fn enqueueNs(self: *const @This()) u64 {
        return std.mem.readInt(u64, self._reserved1[0..8], .little);
    }
};

comptime {
    if (@sizeOf(ShardDirectSubmitDesc) != 64) @compileError("ShardDirectSubmitDesc must be 64 bytes");
}

pub const ShardDirectLaneControl = extern struct {
    write_index: std.atomic.Value(u64) align(64) = .init(0),
    read_index: std.atomic.Value(u64) align(64) = .init(0),
    capacity: u32 align(64) = 0,
    mask: u32 = 0,
    worker_index: u16 = 0,
    shard_index: u16 = 0,
    kind: u8 = 0,
    flags: u8 = 0,
    _pad0: [2]u8 = [_]u8{0} ** 2,
    epoch: u64 = 0,
    reserved: [104]u8 = [_]u8{0} ** 104,
};

comptime {
    if (@sizeOf(ShardDirectLaneControl) != 256) @compileError("ShardDirectLaneControl must be 256 bytes");
    if (@offsetOf(ShardDirectLaneControl, "write_index") != 0) @compileError("lane write_index offset");
    if (@offsetOf(ShardDirectLaneControl, "read_index") != 64) @compileError("lane read_index offset");
    if (@offsetOf(ShardDirectLaneControl, "capacity") != 128) @compileError("lane capacity offset");
    if (@offsetOf(ShardDirectLaneControl, "epoch") != 144) @compileError("lane epoch offset");
}

pub const ShardDirectRegionHeader = extern struct {
    magic: u32 align(64) = SHARD_DIRECT_MAGIC,
    layout_version: u32 = LAYOUT_VERSION,
    lane_count: u32 = 0,
    slot_stride: u32 = 0,
    worker_count: u16 = 0,
    shard_count: u16 = 0,
    ring_capacity: u32 = 0,
    ring_mask: u32 = 0,
    app_id: u16 = 0,
    _reserved0: u16 = 0,
    app_generation: u64 = 0,
    lanes_offset: u64 = 0,
    slots_offset: u64 = 0,
    region_size: u64 = 0,
    layout_hash: u64 = 0,
    reserved: [56]u8 = [_]u8{0} ** 56,
};

comptime {
    if (@sizeOf(ShardDirectRegionHeader) != 128) @compileError("ShardDirectRegionHeader must be 128 bytes");
    if (@offsetOf(ShardDirectRegionHeader, "magic") != 0) @compileError("header magic offset");
    if (@offsetOf(ShardDirectRegionHeader, "lane_count") != 8) @compileError("header lane_count offset");
    if (@offsetOf(ShardDirectRegionHeader, "worker_count") != 16) @compileError("header worker_count offset");
    if (@offsetOf(ShardDirectRegionHeader, "ring_capacity") != 20) @compileError("header ring_capacity offset");
    if (@offsetOf(ShardDirectRegionHeader, "app_generation") != 32) @compileError("header app_generation offset");
    if (@offsetOf(ShardDirectRegionHeader, "lanes_offset") != 40) @compileError("header lanes_offset offset");
    if (@offsetOf(ShardDirectRegionHeader, "layout_hash") != 64) @compileError("header layout_hash offset");
}

pub const LayoutError = error{
    InvalidWorkerCount,
    InvalidShardCount,
    InvalidRingCapacity,
    TooManyLanes,
    InvalidSlotBytes,
    MagicMismatch,
    VersionMismatch,
    LayoutMismatch,
    RegionSizeMismatch,
};

pub const Layout = struct {
    worker_count: u16,
    shard_count: u16,
    ring_capacity: u32,
    ring_mask: u32,
    lane_count: usize,
    slot_stride: u32,
    lanes_offset: usize,
    lanes_bytes: usize,
    slots_offset: usize,
    slots_bytes: usize,
    total_size: usize,
    layout_hash: u64,
};

fn hashU8(hash: u64, byte: u8) u64 {
    return (hash ^ byte) *% 0x100000001b3;
}

fn hashU16(hash: u64, value: u16) u64 {
    var bytes: [2]u8 = undefined;
    std.mem.writeInt(u16, &bytes, value, .little);
    var h = hash;
    for (bytes) |byte| h = hashU8(h, byte);
    return h;
}

fn hashU32(hash: u64, value: u32) u64 {
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, value, .little);
    var h = hash;
    for (bytes) |byte| h = hashU8(h, byte);
    return h;
}

fn hashU64(hash: u64, value: u64) u64 {
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &bytes, value, .little);
    var h = hash;
    for (bytes) |byte| h = hashU8(h, byte);
    return h;
}

fn computeLayoutHash(
    worker_count: u16,
    shard_count: u16,
    ring_capacity: u32,
    slot_stride: u32,
    lane_count: usize,
    lanes_offset: usize,
    lanes_bytes: usize,
    slots_offset: usize,
    slots_bytes: usize,
    total_size: usize,
) u64 {
    var h: u64 = 0xcbf29ce484222325;
    h = hashU32(h, SHARD_DIRECT_MAGIC);
    h = hashU32(h, LAYOUT_VERSION);
    h = hashU16(h, worker_count);
    h = hashU16(h, shard_count);
    h = hashU32(h, ring_capacity);
    h = hashU32(h, slot_stride);
    h = hashU32(h, @intCast(lane_count));
    h = hashU64(h, @intCast(lanes_offset));
    h = hashU64(h, @intCast(lanes_bytes));
    h = hashU64(h, @intCast(slots_offset));
    h = hashU64(h, @intCast(slots_bytes));
    h = hashU64(h, @intCast(total_size));
    return h;
}

pub fn computeLayout(worker_count: u16, shard_count: u16, ring_capacity: u32) LayoutError!Layout {
    const max_workers: u32 = contract.defaults.max_shm_shards;
    if (worker_count == 0 or worker_count > max_workers) return error.InvalidWorkerCount;
    if (shard_count == 0 or shard_count > max_workers) return error.InvalidShardCount;
    if (ring_capacity == 0 or ring_capacity > MAX_RING_CAPACITY or (ring_capacity & (ring_capacity - 1)) != 0)
        return error.InvalidRingCapacity;
    if (SLOT_BYTES == 0) return error.InvalidSlotBytes;

    const lane_count = @as(usize, worker_count) * @as(usize, shard_count) * 2;
    if (lane_count == 0 or lane_count > MAX_LANES) return error.TooManyLanes;
    const lanes_offset = @sizeOf(ShardDirectRegionHeader);
    const lanes_bytes = lane_count * @sizeOf(ShardDirectLaneControl);
    const slots_offset = std.mem.alignForward(usize, lanes_offset + lanes_bytes, 64);
    const slots_bytes = lane_count * @as(usize, ring_capacity) * @as(usize, SLOT_BYTES);
    const total_size = slots_offset + slots_bytes;
    return .{
        .worker_count = worker_count,
        .shard_count = shard_count,
        .ring_capacity = ring_capacity,
        .ring_mask = ring_capacity - 1,
        .lane_count = lane_count,
        .slot_stride = SLOT_BYTES,
        .lanes_offset = lanes_offset,
        .lanes_bytes = lanes_bytes,
        .slots_offset = slots_offset,
        .slots_bytes = slots_bytes,
        .total_size = total_size,
        .layout_hash = computeLayoutHash(
            worker_count,
            shard_count,
            ring_capacity,
            SLOT_BYTES,
            lane_count,
            lanes_offset,
            lanes_bytes,
            slots_offset,
            slots_bytes,
            total_size,
        ),
    };
}

pub fn laneControlPtr(region: []u8, layout: Layout, lane_index: usize) *ShardDirectLaneControl {
    const offset = layout.lanes_offset + lane_index * @sizeOf(ShardDirectLaneControl);
    return @ptrCast(@alignCast(region.ptr + offset));
}

/// 每个 Shard 的跨进程唤醒字：复用一个 app_tx_submit lane 控制块的
/// reserved 区域第 4 个 cacheline（offset 192），不改变 256B lane 布局
/// 与 layout hash，也不与 write/read/capacity 热字段共享 cacheline。
/// 仅用于 futex WAIT/WAKE（共享映射，非 private）。
pub fn shardWakeSeqPtr(region: []u8, layout: Layout, shard: u16) ?*std.atomic.Value(u32) {
    if (shard >= layout.shard_count) return null;
    const lane_index = @as(usize, shard) * 2 + @intFromEnum(LaneKind.app_tx_submit);
    if (lane_index >= layout.lane_count) return null;
    const lane = laneControlPtr(region, layout, lane_index);
    return @ptrCast(@alignCast(&lane.reserved[40]));
}

/// 历史唤醒认领位的保留地址（不改变布局/哈希）。独立布尔位无法区分睡眠周期，
/// 迟到认领会抑制新周期的必要 WAKE；当前生产者不得据此跳过通知。
pub fn shardWakeClaimedPtr(region: []u8, layout: Layout, shard: u16) ?*std.atomic.Value(u32) {
    if (shard >= layout.shard_count) return null;
    const lane_index = @as(usize, shard) * 2 + @intFromEnum(LaneKind.app_tx_submit);
    if (lane_index >= layout.lane_count) return null;
    const lane = laneControlPtr(region, layout, lane_index);
    return @ptrCast(@alignCast(&lane.reserved[44]));
}

pub fn slotDescPtr(region: []u8, layout: Layout, lane_index: usize, position: u64) *ShardDirectSubmitDesc {
    const slot_index = lane_index * @as(usize, layout.ring_capacity) + @as(usize, @intCast(position & layout.ring_mask));
    const offset = layout.slots_offset + slot_index * @as(usize, layout.slot_stride);
    return @ptrCast(@alignCast(region.ptr + offset));
}

pub fn initHeader(
    header: *ShardDirectRegionHeader,
    app_id: u16,
    app_generation: u64,
    layout: Layout,
) void {
    header.* = .{
        .magic = SHARD_DIRECT_MAGIC,
        .layout_version = LAYOUT_VERSION,
        .lane_count = @intCast(layout.lane_count),
        .slot_stride = layout.slot_stride,
        .worker_count = layout.worker_count,
        .shard_count = layout.shard_count,
        .ring_capacity = layout.ring_capacity,
        .ring_mask = layout.ring_mask,
        .app_id = app_id,
        .app_generation = app_generation,
        .lanes_offset = @intCast(layout.lanes_offset),
        .slots_offset = @intCast(layout.slots_offset),
        .region_size = @intCast(layout.total_size),
        .layout_hash = layout.layout_hash,
    };
}

pub fn validateHeader(header: *const ShardDirectRegionHeader, mapped_bytes: usize) LayoutError!Layout {
    if (header.magic != SHARD_DIRECT_MAGIC) return error.MagicMismatch;
    if (header.layout_version != LAYOUT_VERSION) return error.VersionMismatch;
    const layout = try computeLayout(header.worker_count, header.shard_count, header.ring_capacity);
    if (header.lane_count != @as(u32, @intCast(layout.lane_count)) or
        header.slot_stride != layout.slot_stride or
        header.ring_mask != layout.ring_mask or
        header.lanes_offset != @as(u64, @intCast(layout.lanes_offset)) or
        header.slots_offset != @as(u64, @intCast(layout.slots_offset)) or
        header.region_size != @as(u64, @intCast(layout.total_size)) or
        header.layout_hash != layout.layout_hash)
    {
        return error.LayoutMismatch;
    }
    if (mapped_bytes < layout.total_size) return error.RegionSizeMismatch;
    return layout;
}

test "shard_direct_shm: frozen header lane and descriptor layout" {
    try std.testing.expectEqual(@as(usize, 64), @sizeOf(ShardDirectSubmitDesc));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(ShardDirectSubmitDesc, "conn_id"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(ShardDirectSubmitDesc, "submit_seq"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(ShardDirectSubmitDesc, "buf_index"));
    try std.testing.expectEqual(@as(usize, 28), @offsetOf(ShardDirectSubmitDesc, "worker_index"));
    try std.testing.expectEqual(@as(usize, 30), @offsetOf(ShardDirectSubmitDesc, "shard_index"));
    try std.testing.expectEqual(@as(usize, 34), @offsetOf(ShardDirectSubmitDesc, "kind"));

    try std.testing.expectEqual(@as(usize, 256), @sizeOf(ShardDirectLaneControl));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(ShardDirectLaneControl, "write_index"));
    try std.testing.expectEqual(@as(usize, 64), @offsetOf(ShardDirectLaneControl, "read_index"));
    try std.testing.expectEqual(@as(usize, 128), @offsetOf(ShardDirectLaneControl, "capacity"));
    try std.testing.expectEqual(@as(usize, 136), @offsetOf(ShardDirectLaneControl, "worker_index"));
    try std.testing.expectEqual(@as(usize, 144), @offsetOf(ShardDirectLaneControl, "epoch"));

    try std.testing.expectEqual(@as(usize, 128), @sizeOf(ShardDirectRegionHeader));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(ShardDirectRegionHeader, "magic"));
    try std.testing.expectEqual(@as(usize, 4), @offsetOf(ShardDirectRegionHeader, "layout_version"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(ShardDirectRegionHeader, "lane_count"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(ShardDirectRegionHeader, "worker_count"));
    try std.testing.expectEqual(@as(usize, 20), @offsetOf(ShardDirectRegionHeader, "ring_capacity"));
    try std.testing.expectEqual(@as(usize, 32), @offsetOf(ShardDirectRegionHeader, "app_generation"));
    try std.testing.expectEqual(@as(usize, 40), @offsetOf(ShardDirectRegionHeader, "lanes_offset"));
    try std.testing.expectEqual(@as(usize, 64), @offsetOf(ShardDirectRegionHeader, "layout_hash"));
}

test "shard_direct_shm: shard wake seq lives in dedicated lane cache line" {
    const layout = try computeLayout(2, 3, 64);
    const region = try std.testing.allocator.alignedAlloc(u8, std.mem.Alignment.fromByteUnits(64), layout.total_size);
    defer std.testing.allocator.free(region);
    @memset(region, 0);
    const wake0 = shardWakeSeqPtr(region, layout, 0) orelse return error.TestUnexpectedResult;
    const wake1 = shardWakeSeqPtr(region, layout, 1) orelse return error.TestUnexpectedResult;
    const claimed0 = shardWakeClaimedPtr(region, layout, 0) orelse return error.TestUnexpectedResult;
    try std.testing.expect(wake0 != wake1);
    try std.testing.expect(claimed0 != wake0);
    try std.testing.expectEqual(@as(usize, 0), @intFromPtr(wake0) % 64);
    try std.testing.expectEqual(@as(usize, 0), @intFromPtr(wake1) % 64);
    try std.testing.expectEqual(@as(usize, 0), @intFromPtr(claimed0) % 4);
    try std.testing.expect(shardWakeSeqPtr(region, layout, 3) == null);
    try std.testing.expect(shardWakeClaimedPtr(region, layout, 3) == null);
    try std.testing.expectEqual(@as(u32, 0), wake0.load(.acquire));
    _ = wake0.fetchAdd(1, .release);
    try std.testing.expectEqual(@as(u32, 1), wake0.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), wake1.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), claimed0.swap(1, .acq_rel));
    try std.testing.expectEqual(@as(u32, 1), claimed0.swap(1, .acq_rel));
}

test "shard_direct_shm: submit descriptor carries optional enqueue timestamp in reserved bytes" {
    var desc = ShardDirectSubmitDesc{};
    try std.testing.expectEqual(@as(u64, 0), desc.enqueueNs());
    desc.setEnqueueNs(0x1234_5678_9abc);
    try std.testing.expectEqual(@as(u64, 0x1234_5678_9abc), desc.enqueueNs());
    try std.testing.expectEqual(@as(usize, 64), @sizeOf(ShardDirectSubmitDesc));
}

test "shard_direct_shm: lane and slot pointer offsets follow frozen geometry" {
    const layout = try computeLayout(2, 2, 256);
    const region = try std.testing.allocator.alignedAlloc(u8, std.mem.Alignment.fromByteUnits(64), layout.total_size);
    defer std.testing.allocator.free(region);
    @memset(region, 0);
    const lane0 = laneControlPtr(region, layout, 0);
    const lane1 = laneControlPtr(region, layout, 1);
    try std.testing.expectEqual(layout.lanes_offset, @intFromPtr(lane0) - @intFromPtr(region.ptr));
    try std.testing.expectEqual(layout.lanes_offset + 256, @intFromPtr(lane1) - @intFromPtr(region.ptr));
    const slot0 = slotDescPtr(region, layout, 0, 0);
    const slot1 = slotDescPtr(region, layout, 0, 1);
    const slot_lane1 = slotDescPtr(region, layout, 1, 0);
    try std.testing.expectEqual(layout.slots_offset, @intFromPtr(slot0) - @intFromPtr(region.ptr));
    try std.testing.expectEqual(layout.slots_offset + 128, @intFromPtr(slot1) - @intFromPtr(region.ptr));
    try std.testing.expectEqual(layout.slots_offset + 256 * 128, @intFromPtr(slot_lane1) - @intFromPtr(region.ptr));
}

test "shard_direct_shm: default geometry golden layout and hash" {
    const layout = try computeLayout(4, 4, DEFAULT_RING_CAPACITY);
    try std.testing.expectEqual(@as(usize, 32), layout.lane_count);
    try std.testing.expectEqual(@as(u32, 128), layout.slot_stride);
    try std.testing.expectEqual(@as(usize, 128), layout.lanes_offset);
    try std.testing.expectEqual(@as(usize, 8192), layout.lanes_bytes);
    try std.testing.expectEqual(@as(usize, 8320), layout.slots_offset);
    try std.testing.expectEqual(@as(usize, 1_048_576), layout.slots_bytes);
    try std.testing.expectEqual(@as(usize, 1_056_896), layout.total_size);
    try std.testing.expectEqual(@as(u64, 0x381c1698385bf6a0), layout.layout_hash);
}

test "shard_direct_shm: invalid geometry is rejected" {
    try std.testing.expectError(error.InvalidWorkerCount, computeLayout(0, 4, 256));
    try std.testing.expectError(error.InvalidShardCount, computeLayout(4, 0, 256));
    try std.testing.expectError(error.InvalidRingCapacity, computeLayout(4, 4, 0));
    try std.testing.expectError(error.InvalidRingCapacity, computeLayout(4, 4, 300));
    try std.testing.expectError(error.TooManyLanes, computeLayout(16, 16, 256));
}

test "shard_direct_shm: header roundtrip and corruption detection" {
    const layout = try computeLayout(4, 4, DEFAULT_RING_CAPACITY);
    var header: ShardDirectRegionHeader = undefined;
    initHeader(&header, 7, 42, layout);
    const validated = try validateHeader(&header, layout.total_size);
    try std.testing.expectEqual(layout, validated);

    var bad_magic = header;
    bad_magic.magic = 0;
    try std.testing.expectError(error.MagicMismatch, validateHeader(&bad_magic, layout.total_size));

    var bad_version = header;
    bad_version.layout_version += 1;
    try std.testing.expectError(error.VersionMismatch, validateHeader(&bad_version, layout.total_size));

    var bad_hash = header;
    bad_hash.layout_hash ^= 1;
    try std.testing.expectError(error.LayoutMismatch, validateHeader(&bad_hash, layout.total_size));

    try std.testing.expectError(error.RegionSizeMismatch, validateHeader(&header, layout.total_size - 1));
}
