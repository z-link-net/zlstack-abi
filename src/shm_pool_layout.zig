//! 进程存活探测与池布局指纹（纯布局辅助）。
// 自 shm_pool.zig 原样迁出；
// 布局哈希的折叠项与顺序完全不变。

const std = @import("std");
const ipc = @import("ipc.zig");
const shm_control = @import("shm_control.zig");
const types = @import("shm_pool_types.zig");

const ShmDescriptor = ipc.ShmDescriptor;
const ShmPoolHeader = types.ShmPoolHeader;
const ShmSlot = types.ShmSlot;
const ShmSubRing = types.ShmSubRing;
const ShmUdpDesc = types.ShmUdpDesc;
const ShmCloseSlot = types.ShmCloseSlot;
const LendQueueGeometry = types.LendQueueGeometry;
const POOL_LAYOUT_VERSION = types.POOL_LAYOUT_VERSION;
const MAX_SHM_SHARDS = types.MAX_SHM_SHARDS;
const DEFAULT_SHM_SHARDS = types.DEFAULT_SHM_SHARDS;
const MAX_AF_XDP_QUEUES = types.MAX_AF_XDP_QUEUES;
const MAX_LEND_STACK_PER_QUEUE = types.MAX_LEND_STACK_PER_QUEUE;
const LIFECYCLE_RING_CAPACITY = types.LIFECYCLE_RING_CAPACITY;
const DEFAULT_UDP_SUB_RING_CAPACITY = types.DEFAULT_UDP_SUB_RING_CAPACITY;
const POOL_MAGIC = types.POOL_MAGIC;

/// 进程存活探测（kill(pid,0)）：ESRCH=已死；EPERM 及其它=存活（保守）。
/// pid<=0 视为无主。注意 PID 复用窗口内会保守判存活（不损坏数据，
/// 极端场景需 supervisor 人工 breakStuck* 兜底）。
pub fn processIsAlive(pid: i32) bool {
    if (pid <= 0) return false;
    // 绕过 SIG 枚举（signal 0 无对应成员）：直发 SYS_kill，等价 kill(pid, 0)。
    const rc = std.os.linux.syscall2(.kill, @as(usize, @bitCast(@as(isize, pid))), 0);
    const errno = std.os.linux.errno(rc);
    return switch (errno) {
        .SUCCESS, .PERM => true,
        .SRCH => false,
        else => true,
    };
}
pub fn hashFold(acc: *u64, val: u64) void {
    acc.* ^= val;
    acc.* *%= 0x100000001b3;
}

/// 池布局指纹。`shard_count` 参与折叠：动态子环表的长度与区域偏移
/// 由池创建时的实际 shard 数决定，任何不匹配都必须在映射阶段 fail-closed。
pub fn computeLayoutHashForShards(shard_count: usize) u64 {
    var h: u64 = 0xcbf29ce484222325;
    hashFold(&h, POOL_LAYOUT_VERSION);
    hashFold(&h, @as(u64, @intCast(MAX_SHM_SHARDS)));
    hashFold(&h, @as(u64, @intCast(shard_count)));
    hashFold(&h, @as(u64, @intCast(MAX_AF_XDP_QUEUES)));
    hashFold(&h, @as(u64, @intCast(MAX_LEND_STACK_PER_QUEUE)));
    hashFold(&h, @as(u64, LIFECYCLE_RING_CAPACITY));
    hashFold(&h, @as(u64, DEFAULT_UDP_SUB_RING_CAPACITY));
    hashFold(&h, @as(u64, @intCast(@sizeOf(ShmPoolHeader))));
    hashFold(&h, @as(u64, @intCast(@alignOf(ShmPoolHeader))));
    const layout_types = comptime [_]type{
        ShmPoolHeader,
        ShmSlot,
        ShmSubRing,
        ShmUdpDesc,
        ShmDescriptor,
        ShmCloseSlot,
        LendQueueGeometry,
        shm_control.AppControlShm,
        shm_control.AppAcceptEntry,
        shm_control.AppCloseEntry,
    };
    inline for (layout_types) |T| {
        hashFold(&h, @as(u64, @intCast(@sizeOf(T))));
        hashFold(&h, @as(u64, @intCast(@alignOf(T))));
        // F4: 折叠全部字段偏移（而非抽样），任何字段增删/重排/对齐变化都会改变指纹；
        // ShmDescriptor 即 ipc.ShmDescriptor（见文件顶 alias），不再重复列入。
        inline for (std.meta.fields(T)) |field| {
            hashFold(&h, @as(u64, @intCast(@offsetOf(T, field.name))));
        }
    }
    return h;
}

/// 兼容调用：默认 shard 数（4）的布局指纹。
pub fn computeLayoutHash() u64 {
    return computeLayoutHashForShards(DEFAULT_SHM_SHARDS);
}

/// F3: 共享大页池各区（region）绝对偏移的单一权威源（自 ShmPool 原样迁出）。
/// 此前该布局推算被手工复刻三处（ABI size 公式、ABI createOrOpen 偏移走位、
/// zlcore ipc_client），任一 region 增删/重排都可能与另两处静默漂移。
/// 现由本函数唯一确定：creator/consumer 均调用它，字段顺序与对齐规则集中一处。
/// 区域顺序（均 64 字节对齐）：header, rx_sub_rings, udp_rx_sub_rings,
///   rx, tx, ref_counts, free_stack, lend_stack, close_ring, udp_rx_ring,
///   buffers, control_shm。
pub const PoolRegionOffsets = struct {
    rx_sub_rings: usize,
    udp_rx_sub_rings: usize,
    rx_ring: usize,
    tx_ring: usize,
    ref_counts: usize,
    free_stack: usize,
    lend_stack: usize,
    close_ring: usize,
    udp_rx_ring: usize,
    buffers: usize,
    control_shm: usize,
    max_lend_entries: u32,
    /// 2MB 大页对齐后的最终映射字节数（等于 calculateRequiredSizeWithControlCapacity）。
    total_size: usize,
};

pub const PoolValidationError = error{
    InvalidMagic,
    InvalidVersion,
    LayoutMismatch,
    SizeMismatch,
    ParamMismatch,
    RingParamMismatch,
    InvalidRingCapacity,
    InvalidShardCount,
    InvalidBufferParams,
    ShmTooSmall,
    InvalidAlignment,
    InvalidControlHeader,
    Overflow,
};

/// 兼容旧的无错误返回接口：仅供已知合法的几何使用，不接受未校验的映射字段。
/// 新建/打开池及外部映射校验必须使用 checked 接口，错误不能转为 panic。
pub fn poolRegionOffsets(buffer_count: u32, buffer_size: u32, ring_capacity: u32, control_capacity: u32) PoolRegionOffsets {
    return checkedPoolRegionOffsets(buffer_count, buffer_size, ring_capacity, control_capacity) catch @panic("invalid shared pool geometry");
}

/// 校验几何参数并计算区域偏移；非法容量或算术溢出返回明确错误。
pub fn checkedPoolRegionOffsets(buffer_count: u32, buffer_size: u32, ring_capacity: u32, control_capacity: u32) PoolValidationError!PoolRegionOffsets {
    return checkedPoolRegionOffsetsWithShards(buffer_count, buffer_size, ring_capacity, control_capacity, DEFAULT_SHM_SHARDS);
}

/// 按显式 shard_count 校验几何并计算区域偏移。
pub fn checkedPoolRegionOffsetsWithShards(buffer_count: u32, buffer_size: u32, ring_capacity: u32, control_capacity: u32, shard_count: usize) PoolValidationError!PoolRegionOffsets {
    if (shard_count == 0 or shard_count > MAX_SHM_SHARDS or (shard_count & (shard_count - 1)) != 0) return error.InvalidShardCount;
    return checkedPoolRegionOffsetsWithHeaderSize(buffer_count, buffer_size, ring_capacity, control_capacity, shard_count, @sizeOf(ShmPoolHeader));
}

fn checkedAlignForward(value: usize, alignment: usize) PoolValidationError!usize {
    return (try std.math.add(usize, value, alignment - 1)) & ~(alignment - 1);
}

/// 所有区域从已对齐偏移开始；乘法、累加及尾部对齐均检查溢出。
fn appendPoolRegion(off: *usize, entry_size: usize, count: usize) PoolValidationError!usize {
    const start = off.*;
    const size = try std.math.mul(usize, entry_size, count);
    off.* = try checkedAlignForward(try std.math.add(usize, start, size), 64);
    return start;
}

fn checkedPoolRegionOffsetsWithHeaderSize(buffer_count: u32, buffer_size: u32, ring_capacity: u32, control_capacity: u32, shard_count: usize, header_size: usize) PoolValidationError!PoolRegionOffsets {
    if (buffer_count < 2 or buffer_size == 0) return error.InvalidBufferParams;
    if (shard_count == 0 or shard_count > MAX_SHM_SHARDS or (shard_count & (shard_count - 1)) != 0) return error.InvalidShardCount;
    if (ring_capacity < shard_count or (ring_capacity & (ring_capacity - 1)) != 0) return error.InvalidRingCapacity;
    if (control_capacity == 0 or (control_capacity & (control_capacity - 1)) != 0) return error.InvalidRingCapacity;

    const max_lend_entries = @max(buffer_count, try std.math.mul(u32, MAX_AF_XDP_QUEUES, MAX_LEND_STACK_PER_QUEUE));
    var off = try checkedAlignForward(header_size, 64);
    const rx_sub_rings = try appendPoolRegion(&off, @sizeOf(ShmSubRing), shard_count);
    const udp_rx_sub_rings = try appendPoolRegion(&off, @sizeOf(ShmSubRing), shard_count);
    const rx_ring = try appendPoolRegion(&off, @sizeOf(ShmSlot), ring_capacity);
    const tx_ring = try appendPoolRegion(&off, @sizeOf(ShmSlot), ring_capacity);
    const ref_counts = try appendPoolRegion(&off, @sizeOf(std.atomic.Value(u32)), buffer_count);
    const free_stack = try appendPoolRegion(&off, @sizeOf(u32), buffer_count);
    const lend_stack = try appendPoolRegion(&off, @sizeOf(u64), max_lend_entries);
    const close_ring = try appendPoolRegion(&off, @sizeOf(ShmCloseSlot), LIFECYCLE_RING_CAPACITY);
    const udp_count = try std.math.mul(usize, DEFAULT_UDP_SUB_RING_CAPACITY, shard_count);
    const udp_rx_ring = try appendPoolRegion(&off, @sizeOf(ShmUdpDesc), udp_count);
    const buffers = try appendPoolRegion(&off, buffer_size, buffer_count);
    const control_shm = off;
    // 控制区沿用 AppControlShm 的固定头与 entry 布局，但不能调用未检查溢出的 size 接口。
    const control_accept_size = try std.math.mul(usize, control_capacity, @sizeOf(shm_control.AppAcceptEntry));
    const control_close_size = try std.math.mul(usize, control_capacity, @sizeOf(shm_control.AppCloseEntry));
    const control_accept_end = try std.math.add(usize, shm_control.AppControlShm.ACCEPT_PAD_HEADER_SIZE, control_accept_size);
    const control_size = try checkedAlignForward(try std.math.add(usize, control_accept_end, control_close_size), 64);
    off = try std.math.add(usize, off, control_size);
    return .{
        .rx_sub_rings = rx_sub_rings,
        .udp_rx_sub_rings = udp_rx_sub_rings,
        .rx_ring = rx_ring,
        .tx_ring = tx_ring,
        .ref_counts = ref_counts,
        .free_stack = free_stack,
        .lend_stack = lend_stack,
        .close_ring = close_ring,
        .udp_rx_ring = udp_rx_ring,
        .buffers = buffers,
        .control_shm = control_shm,
        .max_lend_entries = max_lend_entries,
        .total_size = try checkedAlignForward(off, 2 * 1024 * 1024), // 2MB 大页对齐
    };
}

pub fn validateControlParams(control_capacity: u32, control_version: u32) PoolValidationError!void {
    if (control_version != shm_control.SHM_ABI_VERSION_1 and control_version != shm_control.SHM_ABI_VERSION_2) return error.InvalidControlHeader;
    // 零掩码会触发旧版默认掩码回退，因此
    // 单条目的控制环无法安全创建或打开。
    if (control_capacity == 1) return error.InvalidControlHeader;
    // v1 的 getCloseEntries 使用静态偏移，容量必须保持默认值。
    if (control_version == shm_control.SHM_ABI_VERSION_1 and control_capacity != shm_control.AppControlShm.RING_CAPACITY) return error.InvalidControlHeader;
}

/// 只读校验映射的不可变几何快照，先验证范围再读取控制元数据。
/// 要求对端遵守发布后几何不变的约定，不防御恶意对端并发改写；失败不写头、不记录 log.err。
pub fn validateMappedPool(mapping: []u8, control_capacity: u32, control_version: u32) PoolValidationError!PoolRegionOffsets {
    if (mapping.len < @sizeOf(ShmPoolHeader)) return error.ShmTooSmall;
    if (@intFromPtr(mapping.ptr) % @alignOf(ShmPoolHeader) != 0) return error.InvalidAlignment;
    const header: *const ShmPoolHeader = @ptrCast(@alignCast(mapping.ptr));
    if (header.magic != POOL_MAGIC) return error.InvalidMagic;
    if (header.version != 1) return error.InvalidVersion;
    const shard_count: usize = header.shard_count;
    if (shard_count == 0 or shard_count > MAX_SHM_SHARDS or (shard_count & (shard_count - 1)) != 0) return error.InvalidShardCount;
    if (header.layout_hash == 0 or header.layout_hash != computeLayoutHashForShards(shard_count)) return error.LayoutMismatch;
    if (header.pool_size != mapping.len) return error.SizeMismatch;

    const buffer_count = header.buffer_count;
    const buffer_size = header.buffer_size;
    const ring_capacity = header.ring_capacity;
    const reg = try checkedPoolRegionOffsetsWithShards(buffer_count, buffer_size, ring_capacity, control_capacity, shard_count);
    if (reg.total_size != mapping.len) return error.SizeMismatch;
    if (ring_capacity < shard_count) return error.InvalidRingCapacity;
    const sub_capacity = ring_capacity / @as(u32, @intCast(shard_count));
    if (header.ring_mask != ring_capacity - 1 or
        header.sub_ring_capacity != sub_capacity or header.sub_ring_mask != sub_capacity - 1 or
        header.lifecycle_ring_capacity != LIFECYCLE_RING_CAPACITY or header.lifecycle_ring_mask != LIFECYCLE_RING_CAPACITY - 1 or
        header.udp_sub_ring_capacity != DEFAULT_UDP_SUB_RING_CAPACITY or header.udp_sub_ring_mask != DEFAULT_UDP_SUB_RING_CAPACITY - 1)
    {
        return error.RingParamMismatch;
    }

    try validateControlParams(control_capacity, control_version);
    // checked 布局已确认完整控制区位于 mapping 内，且偏移保持 64 字节对齐。
    const control: *const shm_control.AppControlShm = @ptrCast(@alignCast(mapping[reg.control_shm..].ptr));
    if (control.magic != shm_control.SHM_MAGIC or control.abi_version != control_version or
        control.ring_capacity != control_capacity or control.ring_mask != control_capacity - 1)
    {
        return error.InvalidControlHeader;
    }
    if (control_version == shm_control.SHM_ABI_VERSION_2 and
        (control.capabilities & shm_control.SHM_CAP_DYNAMIC_RING) == 0)
    {
        return error.InvalidControlHeader;
    }
    return reg;
}

/// 计算大页池所需总大小
/// 计算大页池所需总大小 (默认 v1 控制环容量 32768)
pub fn calculateRequiredSize(buffer_count: u32, buffer_size: u32, ring_capacity: u32) usize {
    return calculateRequiredSizeWithControlCapacity(buffer_count, buffer_size, ring_capacity, shm_control.AppControlShm.RING_CAPACITY);
}

/// 计算大页池所需总大小 (支持指定控制环动态容量，如 65536 或 131072)
/// F3: 委派至 poolRegionOffsets（单一权威布局源），不再重复手拼各 region 尺寸。
pub fn calculateRequiredSizeWithControlCapacity(buffer_count: u32, buffer_size: u32, ring_capacity: u32, control_capacity: u32) usize {
    return poolRegionOffsets(buffer_count, buffer_size, ring_capacity, control_capacity).total_size;
}
