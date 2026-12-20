//! 基于共享大页内存的高性能零拷贝跨进程数据面内存池与队列系统。
//! 负责 Buffer 分配、RX/TX 环、UDP 环与生命周期控制环的共享布局。

const std = @import("std");
const contract = @import("contract_generated.zig");
const ipc = @import("ipc.zig");
const shm_control = @import("shm_control.zig");
pub const ShmDescriptor = ipc.ShmDescriptor;

// Task 7.2: 子模块 re-export
const __shm_pool_lend = @import("shm_pool_lend.zig");
pub const LendToken = __shm_pool_lend.LendToken;
pub const validLendGeometry = __shm_pool_lend.validLendGeometry;
pub const lendAcquireFromQueue = __shm_pool_lend.lendAcquireFromQueue;
pub const lendAcquireTokenFromQueue = __shm_pool_lend.lendAcquireTokenFromQueue;
pub const lendReturnToQueue = __shm_pool_lend.lendReturnToQueue;
pub const lendReturnToQueueWithGen = __shm_pool_lend.lendReturnToQueueWithGen;
pub const lendTokenMatches = __shm_pool_lend.lendTokenMatches;
pub const lendFreeStackSnapshotComplete = __shm_pool_lend.lendFreeStackSnapshotComplete;
pub const LendChunkState = __shm_pool_lend.LendChunkState;
pub const LendChunkIdentity = __shm_pool_lend.LendChunkIdentity;
pub const LendQueueAuditSnapshot = __shm_pool_lend.LendQueueAuditSnapshot;
pub const transitionLendState = __shm_pool_lend.transitionLendState;
pub const auditLendQueue = __shm_pool_lend.auditLendQueue;
pub const packActiveNode = __shm_pool_lend.packActiveNode;
pub const unpackNodeState = __shm_pool_lend.unpackNodeState;
pub const unpackNodeGen = __shm_pool_lend.unpackNodeGen;
pub const NODE_BORROWED = __shm_pool_lend.NODE_BORROWED;
pub const NODE_RETURNING = __shm_pool_lend.NODE_RETURNING;
pub const NODE_GEN_SHIFT = __shm_pool_lend.NODE_GEN_SHIFT;
pub const NODE_GEN_MASK = __shm_pool_lend.NODE_GEN_MASK;
const swallowed = @import("swallowed.zig");
comptime {
    _ = @import("shm_pool_test.zig");
    _ = @import("shm_pool_test_part2.zig");
}

// ABI 类型/常量/枚举与布局辅助已拆分至子模块（原样迁移，布局与取值不变），
// 此处统一 re-export，保持本模块的公开名字与可见性不变。
const __shm_pool_types = @import("shm_pool_types.zig");
const __shm_pool_layout = @import("shm_pool_layout.zig");

pub const INVALID_CHUNK_U32 = __shm_pool_types.INVALID_CHUNK_U32;
pub const INVALID_LENT_CHUNK = __shm_pool_types.INVALID_LENT_CHUNK;

pub inline fn packHead(tag: u32, chunk: u32) u64 {
    return (@as(u64, tag) << 32) | @as(u64, chunk);
}

pub inline fn unpackHead(head: u64) struct { tag: u32, chunk: u32 } {
    return .{
        .tag = @as(u32, @truncate(head >> 32)),
        .chunk = @as(u32, @truncate(head)),
    };
}

pub const ShmSlot = __shm_pool_types.ShmSlot;
pub const MAX_SHM_SHARDS = __shm_pool_types.MAX_SHM_SHARDS;
pub const ShmSubRing = __shm_pool_types.ShmSubRing;
pub const UdpDescFlags = __shm_pool_types.UdpDescFlags;
pub const ShmUdpDesc = __shm_pool_types.ShmUdpDesc;
pub const ShmUdpSubRing = __shm_pool_types.ShmUdpSubRing;
pub const DEFAULT_UDP_SUB_RING_CAPACITY = __shm_pool_types.DEFAULT_UDP_SUB_RING_CAPACITY;
pub const POOL_MAGIC = __shm_pool_types.POOL_MAGIC;
pub const HEADER_VERSION = __shm_pool_types.HEADER_VERSION;
pub const ShmPoolHeader = __shm_pool_types.ShmPoolHeader;
pub const LIFECYCLE_RING_CAPACITY = __shm_pool_types.LIFECYCLE_RING_CAPACITY;
pub const ShmCloseSlot = __shm_pool_types.ShmCloseSlot;
pub const MAX_AF_XDP_QUEUES = __shm_pool_types.MAX_AF_XDP_QUEUES;
pub const MAX_LEND_STACK_PER_QUEUE = __shm_pool_types.MAX_LEND_STACK_PER_QUEUE;
pub const LendQueueGeometry = __shm_pool_types.LendQueueGeometry;
pub const SHM_FLAG_APP_SLEEPING = __shm_pool_types.SHM_FLAG_APP_SLEEPING;
pub const SHM_FLAG_DAEMON_SLEEPING = __shm_pool_types.SHM_FLAG_DAEMON_SLEEPING;

/// alloc_lock 持锁者身份编码：高 32 位 pid（bitcast），低 32 位（P1-ABI-2026-10）
/// 为 creator 启动魔数（当前恒 0；保留供后续救援协议扩展）。0 = 无主/空闲。
pub inline fn encodeLockHolder(pid: i32) u64 {
    return @as(u64, @bitCast(@as(i64, pid))) << 32;
}
pub inline fn decodeLockHolderPid(holder: u64) ?i32 {
    if (holder == 0) return null;
    const hi: u32 = @truncate(holder >> 32);
    return @bitCast(hi);
}

pub const POOL_LAYOUT_VERSION = __shm_pool_types.POOL_LAYOUT_VERSION;
const hashFold = __shm_pool_layout.hashFold;
pub const computeLayoutHash = __shm_pool_layout.computeLayoutHash;
pub const processIsAlive = __shm_pool_layout.processIsAlive;

pub const LendTxMode = __shm_pool_types.LendTxMode;
pub const SlabClass = __shm_pool_types.SlabClass;
pub const WatermarkLevel = __shm_pool_types.WatermarkLevel;
pub const ShmPoolStats = __shm_pool_types.ShmPoolStats;

/// 共享内存池管理器实例
pub const ShmPool = struct {
    fd: i32,
    hugepage_path: []const u8,
    path_allocator: std.mem.Allocator = std.heap.c_allocator,
    mapped_size: usize,
    header: *ShmPoolHeader,

    // 内存区域指针
    rx_ring: []ShmSlot,
    tx_ring: []ShmSlot,
    ref_counts: []std.atomic.Value(u32),
    free_stack: []u32,
    buffers: []u8,
    /// 借出 chunk 空闲栈链（lend_free_head 栈顶，INVALID 表空）（历史任务 15）。
    /// 容量 = lend_chunk_count，位于 SHM 头部之后、rx_ring 之前。
    lend_stack: []u64,
    /// 连接关闭无锁环（accept 已统一走 AppControlShm）（历史任务 17）
    close_ring: []ShmCloseSlot,
    /// 专属 UDP RX 描述符数组（4 Shards * 16384 槽位）（P1）
    udp_rx_ring: []ShmUdpDesc,
    /// 方案 01: 跨进程无锁生命周期控制环 (AppControlShm)
    control_shm: *shm_control.AppControlShm,
    control_shm_offset: u64,
    control_capacity: u32 = 0,
    control_version: u32 = 0,
    ring_capacity: u32 = 0,
    ring_mask: u32 = 0,
    sub_ring_capacity: u32 = 0,
    sub_ring_mask: u32 = 0,
    udp_sub_ring_capacity: u32 = 0,
    udp_sub_ring_mask: u32 = 0,
    lifecycle_ring_capacity: u32 = 0,
    lifecycle_ring_mask: u32 = 0,

    const Self = @This();

    /// 自旋锁实现，用于保护极其高效的 Buffer 分配器
    const SpinLock = struct {
        state: *std.atomic.Value(bool),

        pub fn lock(self: SpinLock) void {
            var spins: usize = 0;
            while (true) {
                // TTAS: 优先在本地缓存行上只读自旋，避免无谓触发跨核总线独占风暴
                if (!self.state.load(.monotonic)) {
                    if (self.state.cmpxchgWeak(false, true, .acquire, .monotonic) == null) return;
                }
                spins += 1;
                // F8: 合并冗余退避分支（原 <128 / <1024 两段行为相同）：短旋 pause 提示，
                // 超过阈值让出 CPU，避免持锁者被调度走时长时间烧核。
                if (spins < 1024) {
                    std.atomic.spinLoopHint();
                } else {
                    std.Thread.yield() catch {
                        swallowed.note(.thread_yield);
                    };
                    spins = 0;
                }
            }
        }

        pub fn tryLock(self: SpinLock) bool {
            if (self.state.load(.monotonic)) return false;
            return self.state.cmpxchgWeak(false, true, .acquire, .monotonic) == null;
        }

        /// 有界 tryLock：自旋+退避至多 max_spins 次，拿不到则返回 false。
        /// 用于生产者投递路径：持锁者崩溃时不再无限热旋烧核，而是转化为背压
        /// （调用方收到 false 自行 releaseBuffer 归还），与消费端 drain 的非阻塞
        /// tryLock 对称。崩溃恢复的无条件清零仍由 supervisor 的 breakStuckShardLocks 兑底。
        pub fn tryLockBounded(self: SpinLock, max_spins: usize) bool {
            var spins: usize = 0;
            while (spins < max_spins) : (spins += 1) {
                // TTAS: 优先读本地缓存行
                if (!self.state.load(.monotonic)) {
                    if (self.state.cmpxchgWeak(false, true, .acquire, .monotonic) == null) return true;
                }
                if (spins < 1024) {
                    std.atomic.spinLoopHint();
                } else {
                    std.Thread.yield() catch {
                        swallowed.note(.thread_yield);
                    };
                }
            }
            if (!self.state.load(.monotonic)) {
                return self.state.cmpxchgWeak(false, true, .acquire, .monotonic) == null;
            }
            return false;
        }

        pub fn unlock(self: SpinLock) void {
            self.state.store(false, .release);
        }
    };

    // 区域几何与映射校验为纯布局计算（无实例状态），已拆分至 shm_pool_layout.zig，
    // 此处按原有 ShmPool.* 名字与可见性 re-export。
    pub const PoolRegionOffsets = __shm_pool_layout.PoolRegionOffsets;
    pub const PoolValidationError = __shm_pool_layout.PoolValidationError;
    pub const poolRegionOffsets = __shm_pool_layout.poolRegionOffsets;
    pub const checkedPoolRegionOffsets = __shm_pool_layout.checkedPoolRegionOffsets;
    pub const validateMappedPool = __shm_pool_layout.validateMappedPool;
    pub const calculateRequiredSize = __shm_pool_layout.calculateRequiredSize;
    pub const calculateRequiredSizeWithControlCapacity = __shm_pool_layout.calculateRequiredSizeWithControlCapacity;
    const validateControlParams = __shm_pool_layout.validateControlParams;

    /// 创建或打开共享大页池 (默认 v1 传统容量 32768)
    pub fn createOrOpen(path: []const u8, buffer_count: u32, buffer_size: u32, ring_capacity: u32, is_creator: bool) !Self {
        return createOrOpenWithControlCapacity(path, buffer_count, buffer_size, ring_capacity, shm_control.AppControlShm.RING_CAPACITY, shm_control.SHM_ABI_VERSION_1, is_creator);
    }

    /// 创建或打开共享大页池 (支持指定控制环动态容量及 ABI 版本)
    pub fn createOrOpenWithControlCapacity(
        path: []const u8,
        buffer_count: u32,
        buffer_size: u32,
        ring_capacity: u32,
        control_capacity: u32,
        control_version: u32,
        is_creator: bool,
    ) !Self {
        return createOrOpenWithControlCapacityUsingAllocator(
            path,
            buffer_count,
            buffer_size,
            ring_capacity,
            control_capacity,
            control_version,
            is_creator,
            std.heap.c_allocator,
        );
    }

    pub fn createOrOpenWithControlCapacityUsingAllocator(
        path: []const u8,
        buffer_count: u32,
        buffer_size: u32,
        ring_capacity: u32,
        control_capacity: u32,
        control_version: u32,
        is_creator: bool,
        allocator: std.mem.Allocator,
    ) !Self {
        return openWithOptions(path, buffer_count, buffer_size, ring_capacity, control_capacity, control_version, is_creator, false, allocator);
    }

    /// 创建一个新池，不打开也不截断已存在的路径。
    pub fn createExclusiveWithControlCapacity(
        path: []const u8,
        buffer_count: u32,
        buffer_size: u32,
        ring_capacity: u32,
        control_capacity: u32,
        control_version: u32,
    ) !Self {
        return openWithOptions(path, buffer_count, buffer_size, ring_capacity, control_capacity, control_version, true, true, std.heap.c_allocator);
    }

    fn openWithOptions(
        path: []const u8,
        buffer_count: u32,
        buffer_size: u32,
        ring_capacity: u32,
        control_capacity: u32,
        control_version: u32,
        is_creator: bool,
        exclusive: bool,
        allocator: std.mem.Allocator,
    ) !Self {
        // 创建参数与外部映射使用同一 checked 布局源，异常几何必须返回错误。
        var reg = try checkedPoolRegionOffsets(buffer_count, buffer_size, ring_capacity, control_capacity);
        try validateControlParams(control_capacity, control_version);
        const mapped_size = reg.total_size;
        const max_lend_entries = reg.max_lend_entries;

        var path_buf: [256:0]u8 = undefined;
        const path_z = try std.fmt.bufPrintZ(&path_buf, "{s}", .{path});

        const O_RDWR: u32 = 2;
        const O_CREAT: u32 = 64;
        const O_EXCL: u32 = 128;
        var flags: u32 = O_RDWR;
        if (is_creator) {
            flags |= O_CREAT;
            if (exclusive) flags |= O_EXCL;
        }

        const mode: u16 = 0o600;
        const fd_raw = std.os.linux.open(path_z.ptr, @bitCast(flags), mode);
        const errno = std.os.linux.errno(fd_raw);
        if (errno != .SUCCESS) {
            if (exclusive and errno == .EXIST) return error.AlreadyExists;
            std.log.err("HugePage pool open failed for {s}, errno: {any}", .{ path, errno });
            return error.OpenFailed;
        }
        const fd: i32 = @intCast(fd_raw);
        var fd_open = true;
        errdefer {
            if (fd_open) _ = std.os.linux.close(fd);
        }

        if (is_creator) {
            // S.3-1: 大页文件权限收紧为 0600，杜绝同机非特权进程直接映射篡改
            _ = std.os.linux.fchmod(fd, 0o600);
            // 设置大页文件大小
            const rc = std.os.linux.syscall2(std.os.linux.SYS.ftruncate, @intCast(fd), mapped_size);
            if (std.os.linux.errno(rc) != .SUCCESS) {
                return error.TruncateFailed;
            }
        }

        // 在 mmap 与访问头部之前检查后备对象。短文件在触碰
        // 映射头部或池布局时会触发 SIGBUS。
        if (!is_creator) {
            var statx: std.os.linux.Statx = undefined;
            const statx_rc = std.os.linux.statx(fd, "", std.os.linux.AT.EMPTY_PATH, .{ .SIZE = true }, &statx);
            if (std.os.linux.errno(statx_rc) != .SUCCESS) return error.StatFailed;
            if (statx.size < mapped_size) return error.ShmTooSmall;
        }

        // 内存映射
        const mmap_ptr = std.posix.mmap(
            null,
            mapped_size,
            .{ .READ = true, .WRITE = true },
            .{ .TYPE = .SHARED },
            fd,
            0,
        ) catch |err| {
            return err;
        };
        var mapping_open = true;
        errdefer {
            if (mapping_open) std.posix.munmap(mmap_ptr);
        }
        const hugepage_path = try allocator.dupe(u8, path);
        errdefer allocator.free(hugepage_path);

        // 非创建者先校验整个映射，再构造区域指针或访问控制区。
        if (!is_creator) reg = try validateMappedPool(mmap_ptr, control_capacity, control_version);
        const header: *ShmPoolHeader = @ptrCast(@alignCast(mmap_ptr.ptr));
        if (!is_creator) {
            if (header.buffer_count != buffer_count or header.buffer_size != buffer_size) return error.ParamMismatch;
            if (header.ring_capacity != ring_capacity) return error.RingParamMismatch;
        }
        const base_addr = @intFromPtr(mmap_ptr.ptr);

        // 计算偏移量：开源 1.0 正式废弃零 hash 旧池回退兼容，
        // 所有 region 偏移统一以 ShmPoolHeader 官方结构对齐计算。
        const rx_ring_ptr = base_addr + reg.rx_ring;
        const tx_ring_ptr = base_addr + reg.tx_ring;
        const ref_counts_ptr = base_addr + reg.ref_counts;
        const free_stack_ptr = base_addr + reg.free_stack;
        const lend_stack_ptr = base_addr + reg.lend_stack;
        const close_ring_ptr = base_addr + reg.close_ring;
        const udp_rx_ring_ptr = base_addr + reg.udp_rx_ring;
        const buffers_ptr = base_addr + reg.buffers;
        const buffers_size = @as(usize, buffer_count) * @as(usize, buffer_size);
        const control_shm_offset = reg.control_shm;
        const control_shm_ptr = base_addr + reg.control_shm;

        const control_shm_inst: *shm_control.AppControlShm = @ptrCast(@alignCast(@as([*]u8, @ptrFromInt(control_shm_ptr))));
        if (is_creator) {
            control_shm_inst.initWithCapacity(control_capacity, control_version);
        }

        const sub_cap_trusted: u32 = @intCast(@max(1, ring_capacity / @as(u32, @intCast(MAX_SHM_SHARDS))));
        const self = Self{
            .fd = fd,
            .hugepage_path = hugepage_path,
            .path_allocator = allocator,
            .mapped_size = mapped_size,
            .header = header,
            .rx_ring = @as([*]ShmSlot, @ptrCast(@alignCast(@as([*]u8, @ptrFromInt(rx_ring_ptr)))))[0..ring_capacity],
            .tx_ring = @as([*]ShmSlot, @ptrCast(@alignCast(@as([*]u8, @ptrFromInt(tx_ring_ptr)))))[0..ring_capacity],
            .ref_counts = @as([*]std.atomic.Value(u32), @ptrCast(@alignCast(@as([*]u8, @ptrFromInt(ref_counts_ptr)))))[0..buffer_count],
            .free_stack = @as([*]u32, @ptrCast(@alignCast(@as([*]u8, @ptrFromInt(free_stack_ptr)))))[0..buffer_count],
            .lend_stack = @as([*]u64, @ptrCast(@alignCast(@as([*]u8, @ptrFromInt(lend_stack_ptr)))))[0..max_lend_entries],
            .close_ring = @as([*]ShmCloseSlot, @ptrCast(@alignCast(@as([*]u8, @ptrFromInt(close_ring_ptr)))))[0..LIFECYCLE_RING_CAPACITY],
            .udp_rx_ring = @as([*]ShmUdpDesc, @ptrCast(@alignCast(@as([*]u8, @ptrFromInt(udp_rx_ring_ptr)))))[0 .. DEFAULT_UDP_SUB_RING_CAPACITY * MAX_SHM_SHARDS],
            .buffers = @as([*]u8, @ptrFromInt(buffers_ptr))[0..buffers_size],
            .control_shm = control_shm_inst,
            .control_shm_offset = @intCast(control_shm_offset),
            .control_capacity = control_capacity,
            .control_version = control_version,
            .ring_capacity = ring_capacity,
            .ring_mask = ring_capacity - 1,
            .sub_ring_capacity = sub_cap_trusted,
            .sub_ring_mask = sub_cap_trusted - 1,
            .udp_sub_ring_capacity = DEFAULT_UDP_SUB_RING_CAPACITY,
            .udp_sub_ring_mask = DEFAULT_UDP_SUB_RING_CAPACITY - 1,
            .lifecycle_ring_capacity = LIFECYCLE_RING_CAPACITY,
            .lifecycle_ring_mask = LIFECYCLE_RING_CAPACITY - 1,
        };

        if (is_creator) {
            header.magic = POOL_MAGIC;
            header.version = 1;
            header.pool_size = mapped_size;
            header.layout_hash = computeLayoutHash();
            header.alloc_lock_holder = std.atomic.Value(u64).init(0);
            header.tx_batch_claimant = std.atomic.Value(u64).init(0);
            header.close_batch_claimant = std.atomic.Value(u64).init(0);
            header.buffer_count = buffer_count;
            header.buffer_size = buffer_size;
            header.rx_write_index = std.atomic.Value(u64).init(0);
            header.rx_read_index = std.atomic.Value(u64).init(0);
            header.tx_write_index = std.atomic.Value(u64).init(0);
            header.tx_read_index = std.atomic.Value(u64).init(0);
            header.ring_capacity = ring_capacity;
            header.ring_mask = ring_capacity - 1;
            header.alloc_lock = std.atomic.Value(bool).init(false);
            header.flags = std.atomic.Value(u32).init(0);
            header.app_sleeping_count = std.atomic.Value(u32).init(0);
            header.lend_free_head = std.atomic.Value(u64).init(INVALID_LENT_CHUNK);
            header.lend_chunk_base = 0;
            header.lend_chunk_count = 0;
            header.umem_chunk_size = 0;
            header.umem_size = 0;
            header.lend_queue_count = 0;
            header.lend_tx_mode = std.atomic.Value(u8).init(@intFromEnum(LendTxMode.copy));
            for (&header.lend_queues) |*q| {
                q.* = .{
                    .chunk_base = 0,
                    .chunk_count = 0,
                    .free_count = std.atomic.Value(u32).init(0),
                    .free_head = std.atomic.Value(u64).init(INVALID_LENT_CHUNK),
                };
            }
            header.accept_write_index = std.atomic.Value(u64).init(0);
            header.accept_read_index = std.atomic.Value(u64).init(0);
            header.close_write_index = std.atomic.Value(u64).init(0);
            header.close_read_index = std.atomic.Value(u64).init(0);
            header.lifecycle_ring_capacity = LIFECYCLE_RING_CAPACITY;
            header.lifecycle_ring_mask = LIFECYCLE_RING_CAPACITY - 1;

            header.sub_ring_capacity = sub_cap_trusted;
            header.sub_ring_mask = sub_cap_trusted - 1;
            for (&header.rx_sub_rings) |*sr| {
                sr.write_index = std.atomic.Value(u64).init(0);
                sr.read_index = std.atomic.Value(u64).init(0);
                sr.drain_lock = std.atomic.Value(bool).init(false);
                sr.push_lock = std.atomic.Value(bool).init(false);
            }

            header.udp_sub_ring_capacity = DEFAULT_UDP_SUB_RING_CAPACITY;
            header.udp_sub_ring_mask = DEFAULT_UDP_SUB_RING_CAPACITY - 1;
            for (&header.udp_rx_sub_rings) |*sr| {
                sr.write_index = std.atomic.Value(u64).init(0);
                sr.read_index = std.atomic.Value(u64).init(0);
                sr.drain_lock = std.atomic.Value(bool).init(false);
                sr.push_lock = std.atomic.Value(bool).init(false);
            }

            // 描述符索引零预留给控制帧，因此绝不能
            // 作为数据缓冲区分配。
            header.free_stack_top = buffer_count - 1;

            // 初始化 free stack & refcounts
            for (self.free_stack[0 .. buffer_count - 1], 1..) |*item, idx| {
                item.* = @intCast(idx);
            }
            for (self.ref_counts) |*rc_val| {
                rc_val.* = std.atomic.Value(u32).init(0);
            }

            // 初始化队列槽 sequence 序列号
            for (self.rx_ring, 0..) |*slot, idx| {
                slot.sequence = std.atomic.Value(u64).init(idx);
            }
            for (self.tx_ring, 0..) |*slot, idx| {
                slot.sequence = std.atomic.Value(u64).init(idx);
            }
            for (self.close_ring, 0..) |*slot, idx| {
                slot.sequence = std.atomic.Value(u64).init(idx);
            }
        }

        fd_open = false;
        mapping_open = false;
        return self;
    }

    /// 断开共享大页映射
    pub fn close(self: *Self) void {
        const mmap_slice = @as([*]align(std.heap.page_size_min) u8, @ptrCast(@alignCast(self.header)))[0..self.mapped_size];
        std.posix.munmap(mmap_slice);
        _ = std.os.linux.close(self.fd);
        self.path_allocator.free(self.hugepage_path);
    }

    /// 清理大页文件
    pub fn unlink(self: *Self) void {
        var path_buf: [256:0]u8 = undefined;
        const path_z = std.fmt.bufPrintZ(&path_buf, "{s}", .{self.hugepage_path}) catch return;
        _ = std.os.linux.unlink(path_z.ptr);
    }

    // ============================================================================
    // 零拷贝 Buffer 分配器 (跨进程互斥自旋锁保护)
    // ============================================================================

    fn getLock(self: *Self) SpinLock {
        return SpinLock{ .state = &self.header.alloc_lock };
    }

    /// alloc_lock 临界区进出记录/清除持锁者身份（pid）（P1-ABI-2026-10）。
    /// 身份仅作救援判别参考：unlock 先释锁后清身份，窗口内存量值可能是
    /// 上一任持有者，supervisor 仅在 lock 位为 true 时消费它。
    fn allocLockAcquire(self: *Self) void {
        self.getLock().lock();
        self.header.alloc_lock_holder.store(encodeLockHolder(std.c.getpid()), .release);
    }

    fn allocLockRelease(self: *Self) void {
        self.getLock().unlock();
        self.header.alloc_lock_holder.store(0, .monotonic);
    }

    pub fn pushAcceptBatchTrusted(self: *Self, entries: []const shm_control.AppAcceptEntry) usize {
        if (self.control_capacity == 0) return 0;
        return self.control_shm.pushAcceptBatchChecked(self.control_capacity, entries);
    }

    pub fn popCloseBatchTrusted(self: *Self, out: []shm_control.AppCloseEntry) usize {
        if (self.control_capacity == 0) return 0;
        return self.control_shm.popCloseBatchChecked(self.control_capacity, self.control_version, out);
    }

    pub fn isAcceptWatermarkHighTrusted(self: *const Self, threshold_pct: u8) bool {
        if (self.control_capacity == 0) return false;
        return self.control_shm.isAcceptWatermarkHighChecked(self.control_capacity, threshold_pct);
    }

    /// 获取内存池实时用量与水位线统计
    pub fn getStats(self: *const Self) ShmPoolStats {
        const total = self.ref_counts.len -| 1;
        // free_stack_top 在 alloc_lock 临界区内被并发修改：saturating 减法
        // 保证无符号瞬时不一致只低估不回绕（监控读侧不另加锁）。
        const free = self.header.free_stack_top;
        const used = total -| free;
        const ratio = if (total > 0) @as(f32, @floatFromInt(used)) / @as(f32, @floatFromInt(total)) else 0.0;
        const wm: WatermarkLevel = if (ratio >= 0.85)
            .critical
        else if (ratio >= 0.70)
            .warning
        else
            .normal;
        return .{
            .total_buffers = total,
            .free_buffers = free,
            .used_buffers = used,
            .usage_ratio = ratio,
            .watermark = wm,
        };
    }

    /// 获取当前水位线级别 (Normal / Warning / Critical)
    pub fn getWatermark(self: *const Self) WatermarkLevel {
        return self.getStats().watermark;
    }

    /// 支持三级水位线反压管制的 Buffer 分配
    pub fn allocBufferWithWatermark(self: *Self, allow_critical: bool) ?u32 {
        self.allocLockAcquire();
        defer self.allocLockRelease();

        if (self.ref_counts.len == 0 or self.free_stack.len != self.ref_counts.len) return null;
        const top = self.header.free_stack_top;
        if (top == 0 or top > self.free_stack.len) return null;

        // 非紧急分配（如普通数据包）在 Critical 水位线（>85%）时预留 15% buffer 供控制帧使用，防止死锁
        if (!allow_critical) {
            const total = self.ref_counts.len -| 1;
            const critical_reserve = total * 15 / 100;
            if (top <= critical_reserve) {
                return null;
            }
        }

        self.header.free_stack_top = top - 1;
        const buf_idx = self.free_stack[top - 1];
        if (buf_idx == 0 or buf_idx >= self.ref_counts.len) {
            self.header.free_stack_top = top;
            return null;
        }

        // 初始引用计数设为 1
        self.ref_counts[buf_idx].store(1, .release);
        return buf_idx;
    }

    /// 申请空闲 Buffer（默认允许使用全部缓冲区）
    pub fn allocBuffer(self: *Self) ?u32 {
        return self.allocBufferWithWatermark(true);
    }

    /// 增加 Buffer 引用计数
    pub fn retainBuffer(self: *Self, buf_idx: u32) void {
        if (buf_idx == 0 or buf_idx >= self.ref_counts.len) return;
        _ = self.ref_counts[buf_idx].fetchAdd(1, .acq_rel);
    }

    /// 减少 Buffer 引用计数，归零时回收到 free stack。
    /// F2: 防下溢 CAS 环——重复归还（当前计数已为 0）时拒绝递减并记 warn，
    /// 避免 fetchSub 将 refcount 回绕为 0xFFFFFFFF 造成 buffer 永久泄漏/计数错乱。
    /// 返回 true = 本次调用将引用计数从 1 降到 0（应回收）。
    fn releaseRefGuarded(self: *Self, buf_idx: u32) bool {
        while (true) {
            const cur = self.ref_counts[buf_idx].load(.acquire);
            if (cur == 0) {
                std.log.warn("ShmPool: releaseBuffer on zero refcount buf={} (double/stray release ignored)", .{buf_idx});
                return false;
            }
            if (self.ref_counts[buf_idx].cmpxchgStrong(cur, cur - 1, .acq_rel, .acquire) == null) {
                return cur == 1;
            }
        }
    }

    /// 减少 Buffer 引用计数，归零时回收到 free stack
    pub fn releaseBuffer(self: *Self, buf_idx: u32) void {
        if (buf_idx == 0 or buf_idx >= self.ref_counts.len) return;
        if (self.releaseRefGuarded(buf_idx)) {
            // 引用计数归零，回收 Buffer
            self.allocLockAcquire();
            defer self.allocLockRelease();

            if (self.free_stack.len > 0 and self.header.free_stack_top < self.free_stack.len - 1) {
                self.free_stack[self.header.free_stack_top] = buf_idx;
                self.header.free_stack_top += 1;
            }
        }
    }

    /// 获取对应索引 Buffer 的切片
    pub fn getBufferSlice(self: *const Self, buf_idx: u32) ?[]u8 {
        if (self.ref_counts.len == 0 or buf_idx >= self.ref_counts.len) {
            std.log.err("ShmPool: getBufferSlice out-of-bounds idx={} count={}", .{ buf_idx, self.ref_counts.len });
            return null;
        }
        const per_buffer = self.buffers.len / self.ref_counts.len;
        if (per_buffer == 0) return null;
        const start = @as(usize, buf_idx) * per_buffer;
        const end = start + per_buffer;
        if (end > self.buffers.len) {
            std.log.err("ShmPool: getBufferSlice buffer overflow idx={} start={} end={} buf_len={}", .{ buf_idx, start, end, self.buffers.len });
            return null;
        }
        return self.buffers[start..end];
    }

    // ============================================================================
    // 历史任务15：UMEM Chunk Lending 已移至 shm_pool_lend.zig（Task 7.2）
    // ============================================================================
    pub const lendAcquireChunk = __shm_pool_lend.lendAcquireChunk;
    pub const lendAcquireChunkForQueue = __shm_pool_lend.lendAcquireChunkForQueue;
    pub const lendAcquireTokenForQueue = __shm_pool_lend.lendAcquireTokenForQueue;
    pub const lendReturnChunkForQueue = __shm_pool_lend.lendReturnChunkForQueue;
    pub const lendReturnChunkForQueueWithGen = __shm_pool_lend.lendReturnChunkForQueueWithGen;
    pub const lendReturnInFlightWithGen = __shm_pool_lend.lendReturnInFlightWithGen;
    pub const lendClaimForTx = __shm_pool_lend.lendClaimForTx;
    pub const lendCancelTxClaim = __shm_pool_lend.lendCancelTxClaim;
    pub const lendReturnChunk = __shm_pool_lend.lendReturnChunk;
    pub const lendInitStackForQueue = __shm_pool_lend.lendInitStackForQueue;
    pub const lendInitStack = __shm_pool_lend.lendInitStack;
    pub const resetLendPool = __shm_pool_lend.resetLendPool;
    pub const auditLendQueue = __shm_pool_lend.auditLendQueue;
    pub fn auditQueue(self: *const Self, queue_id: u32) ?LendQueueAuditSnapshot {
        return __shm_pool_lend.auditLendQueue(self.header, self.lend_stack, queue_id);
    }
    pub fn transitionChunkState(
        self: *Self,
        queue_id: u32,
        chunk_idx: u32,
        expected_gen: u32,
        from: LendChunkState,
        to: LendChunkState,
        app_id: u16,
        app_gen: u16,
    ) bool {
        return __shm_pool_lend.transitionLendState(self.header, self.lend_stack, queue_id, chunk_idx, expected_gen, from, to, app_id, app_gen);
    }

    /// 仅是一次快照：本函数返回后客户端可能已获取锁。
    /// 它只能检测观察到的竞争，不能建立静默状态。
    pub fn hasObservedSharedLock(self: *const Self) bool {
        if (self.header.alloc_lock.load(.acquire)) return true;
        for (&self.header.rx_sub_rings) |*sr| {
            if (sr.push_lock.load(.acquire) or sr.drain_lock.load(.acquire)) return true;
        }
        for (&self.header.udp_rx_sub_rings) |*sr| {
            if (sr.push_lock.load(.acquire) or sr.drain_lock.load(.acquire)) return true;
        }
        return false;
    }

    /// P2 崩溃恢复：强制释放 buffer 分配锁。
    ///
    /// P1-ABI-2026-10 升级：alloc_lock_holder 现在记录持锁者 pid，本函数
    /// 仅在「锁被持有且持锁者已确认死亡（或无主）」时清零；持锁者存活时
    /// 为 no-op（返回 false），杜绝在存活临界区上盲踩。quiescence 约束
    /// 不变：仅限 daemon 清收路径（Cascade Reaper）确认 App 已死后调用。
    /// 返回 true = 已清零（或锁本就空闲）。
    pub fn breakStuckPoolLocks(self: *Self) bool {
        if (!self.header.alloc_lock.load(.acquire)) return true;
        const holder = self.header.alloc_lock_holder.load(.acquire);
        if (decodeLockHolderPid(holder)) |pid| {
            if (processIsAlive(pid)) {
                std.log.err("ShmPool: breakStuckPoolLocks refused — holder pid {} alive", .{pid});
                return false;
            }
        }
        self.header.alloc_lock_holder.store(0, .release);
        self.header.alloc_lock.store(false, .release);
        return true;
    }

    /// 持锁者存活状态查询：锁空闲返回 null；被持有返回 pid（可能为 0=无主旧池）。
    pub fn poolLockHolderPid(self: *Self) ?i32 {
        if (!self.header.alloc_lock.load(.acquire)) return null;
        return decodeLockHolderPid(self.header.alloc_lock_holder.load(.acquire));
    }

    /// P2 崩溃恢复：强制释放所有 RX/UDP Sub-Ring 的 push_lock/drain_lock。
    /// 调用约束与 breakStuckPoolLocks 相同（仅限 supervisor + quiescence）。
    /// 注：ShmSubRing 为既有跨进程布局，锁字无持锁者身份位（扩展需布局
    /// bump，由 layout_hash 管辖），故仍保留无条件清零语义；已持锁但宿主
    /// 已死的写入最多留下一个未发布的 slot（sequence 模式下单消费者只读到
    /// 最后发布位，不会读到半成品）。
    pub fn breakStuckShardLocks(self: *Self) void {
        for (&self.header.rx_sub_rings) |*sr| {
            sr.push_lock.store(false, .release);
            sr.drain_lock.store(false, .release);
        }
        for (&self.header.udp_rx_sub_rings) |*sr| {
            sr.push_lock.store(false, .release);
            sr.drain_lock.store(false, .release);
        }
    }

    /// 支持 SlabClass 多规格的 Buffer 分配
    pub fn allocSlabWithWatermark(self: *Self, class: SlabClass, allow_critical: bool) ?u32 {
        _ = class;
        return self.allocBufferWithWatermark(allow_critical);
    }

    /// 获取对应 SlabClass 的切片
    pub fn getSlabSlice(self: *const Self, class: SlabClass, buf_idx: u32) ?[]u8 {
        const full_slice = self.getBufferSlice(buf_idx) orelse return null;
        const required_len = @min(full_slice.len, class.bufferSize());
        return full_slice[0..required_len];
    }

    /// 释放对应 SlabClass 的 Buffer
    pub fn releaseSlab(self: *Self, class: SlabClass, buf_idx: u32) void {
        _ = class;
        self.releaseBuffer(buf_idx);
    }

    // ============================================================================
    // SPMC RX 环操作 (单生产者 Daemon -> 多消费者 App Workers)
    // ============================================================================

    /// 仅供 daemon 使用的单生产者 RX 环预留。
    ///
    /// 在 commit 发布其槽位之前，预留对消费者不可见。
    /// 由于只有 daemon 生产 RX 描述符，预留无需
    /// 推进写索引或用 compare-and-swap 抢占槽位。
    pub const RxReservation = struct {
        pool: *Self,
        committed: bool = false,

        /// 发布描述符到目标 Shard 的 RX Sub-Ring。
        /// 返回 true = 已发布（缓冲区引用随之转移给 App 侧）；
        /// 返回 false = Sub-Ring 满，描述符**未**入环，调用方必须自行
        /// releaseBuffer 归还引用，否则缓冲区泄漏（P2 修复：此前丢弃
        /// rxPush 返回值导致满环时静默丢描述符）。失败后 committed 仍为
        /// false，可重试 commit 或 cancel。
        pub fn commit(self: *RxReservation, desc: ShmDescriptor) bool {
            std.debug.assert(!self.committed);
            if (!self.pool.rxPush(desc)) return false;
            self.committed = true;
            return true;
        }

        pub fn cancel(self: *RxReservation) void {
            std.debug.assert(!self.committed);
        }
    };

    pub fn rxReserve(self: *Self) ?RxReservation {
        if (self.rxRingOccupancy() >= self.ring_capacity) return null;
        return .{ .pool = self };
    }

    pub const PushResult = enum(u8) {
        ok = 0,
        ring_full = 1,
        lock_contended = 2,
    };

    /// 按 Shard 写入专属 RX Sub-Ring (MPSC: 多生产者原子锁互斥，单消费者无锁)
    /// 返回三态结果：ok / ring_full / lock_contended (Z-4)
    pub fn rxPushShardDetailed(self: *Self, shard_idx: usize, desc: ShmDescriptor) PushResult {
        const s = shard_idx % MAX_SHM_SHARDS;
        const ring = &self.header.rx_sub_rings[s];

        // 修复 B2: 多个写者（IO worker、UDS 冲刷、App 转发）并发写入时加锁，防止丢描述符与覆写
        // P2: 复用 SpinLock 的有界自旋 + yield 退避，持锁者崩溃时不再 100% 热旋
        const push_guard = SpinLock{ .state = &ring.push_lock };
        if (!push_guard.tryLockBounded(4096)) return .lock_contended;
        defer push_guard.unlock();

        const w = ring.write_index.load(.monotonic);
        const r = ring.read_index.load(.acquire);
        const cap = self.sub_ring_capacity;
        if (w -% r >= cap) return .ring_full; // Sub-Ring 满

        const slot_idx = s * cap + (w & self.sub_ring_mask);
        self.rx_ring[slot_idx].desc = desc;
        ring.write_index.store(w + 1, .release);
        return .ok;
    }

    /// 兼容现有布尔接口：按 Shard 写入专属 RX Sub-Ring
    pub fn rxPushShard(self: *Self, shard_idx: usize, desc: ShmDescriptor) bool {
        return self.rxPushShardDetailed(shard_idx, desc) == .ok;
    }

    /// 批量写入专属 RX Sub-Ring (Z-1 / O1): 单次持锁写入整批，摊销自旋锁开销
    pub fn rxPushShardBatch(self: *Self, shard_idx: usize, descs: []const ShmDescriptor) struct { pushed: usize, status: PushResult } {
        if (descs.len == 0) return .{ .pushed = 0, .status = .ok };
        const s = shard_idx % MAX_SHM_SHARDS;
        const ring = &self.header.rx_sub_rings[s];

        const push_guard = SpinLock{ .state = &ring.push_lock };
        if (!push_guard.tryLockBounded(4096)) return .{ .pushed = 0, .status = .lock_contended };
        defer push_guard.unlock();

        const w = ring.write_index.load(.monotonic);
        const r = ring.read_index.load(.acquire);
        const cap = self.sub_ring_capacity;
        const used = w -% r;
        if (used >= cap) return .{ .pushed = 0, .status = .ring_full };

        const avail = cap - used;
        const to_push = @min(descs.len, avail);
        const mask = self.sub_ring_mask;
        const base_slot = s * cap;

        var k: usize = 0;
        while (k < to_push) : (k += 1) {
            const slot_idx = base_slot + ((w +% k) & mask);
            self.rx_ring[slot_idx].desc = descs[k];
        }
        ring.write_index.store(w +% to_push, .release);
        return .{
            .pushed = to_push,
            .status = if (to_push < descs.len) .ring_full else .ok,
        };
    }

    /// 兼容全局 rxPush：按 conn_id 自动投影到专属 Shard Sub-Ring
    pub fn rxPush(self: *Self, desc: ShmDescriptor) bool {
        return self.rxPushShard(@as(usize, @intCast(desc.conn_id % MAX_SHM_SHARDS)), desc);
    }

    /// RX 环批量读取（按 Sub-Ring 分片非阻塞 TryLock 批处理收割，彻底消除队头阻塞）
    pub fn drainRxRingForWorker(self: *Self, caller_worker_id: ?u16, out_descs: []ShmDescriptor) usize {
        if (out_descs.len == 0) return 0;
        const sub_cap = self.sub_ring_capacity;
        const sub_mask = self.sub_ring_mask;
        const start_shard = if (caller_worker_id) |wid| (wid % MAX_SHM_SHARDS) else 0;

        var total_popped: usize = 0;
        var step: usize = 0;
        while (step < MAX_SHM_SHARDS and total_popped < out_descs.len) : (step += 1) {
            const s = (start_shard + step) % MAX_SHM_SHARDS;
            const sub_ring = &self.header.rx_sub_rings[s];

            // 非阻塞 tryLock: 保证同一时刻只有一个 worker 收割该 sub-ring
            if (sub_ring.drain_lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
                continue; // 正在被其他 worker 收割，立即切换下一个环
            }
            defer sub_ring.drain_lock.store(false, .release);

            const r = sub_ring.read_index.load(.monotonic);
            const w = sub_ring.write_index.load(.acquire);
            if (r == w) {
                continue; // 队列空
            }

            const diff = w -% r;
            if (diff > sub_cap) {
                // 环指针异常（溢出或下溢），重置消除 2^64 假死。
                // 丢弃 [r,w) 待处理描述符前先归还其 SHM buffer，否则永久泄漏：
                // 物理环仅 sub_cap 槽位，至多回收 sub_cap 个；跳过 refcount==0
                // 的陈旧/已释放槽，避免重复归还破坏 free stack。
                const to_recover: usize = @intCast(@min(diff, @as(u64, sub_cap)));
                var ri: usize = 0;
                while (ri < to_recover) : (ri += 1) {
                    const sidx = s * sub_cap + ((r + ri) & sub_mask);
                    const buf_idx = self.rx_ring[sidx].desc.buf_index;
                    if (buf_idx != 0 and buf_idx < self.ref_counts.len and
                        self.ref_counts[buf_idx].load(.acquire) > 0)
                    {
                        self.releaseBuffer(buf_idx);
                    }
                }
                std.log.warn("ShmPool: drain shard {} index anomaly diff={} — released up to {} leaked buffers", .{ s, diff, to_recover });
                sub_ring.read_index.store(w, .release);
                continue;
            }

            const available = @as(usize, @intCast(diff));
            const to_pop = @min(out_descs.len - total_popped, available);

            var i: usize = 0;
            while (i < to_pop) : (i += 1) {
                const slot_idx = s * sub_cap + ((r + i) & sub_mask);
                out_descs[total_popped + i] = self.rx_ring[slot_idx].desc;
            }
            sub_ring.read_index.store(r + to_pop, .release);
            total_popped += to_pop;
        }
        return total_popped;
    }

    pub fn rxPopBatch(self: *Self, out_descs: []ShmDescriptor) usize {
        return self.drainRxRingForWorker(null, out_descs);
    }

    pub fn drainRxRing(self: *Self, out_descs: []ShmDescriptor) usize {
        return self.drainRxRingForWorker(null, out_descs);
    }

    pub fn rxPop(self: *Self, out_desc: *ShmDescriptor) bool {
        var buf: [1]ShmDescriptor = undefined;
        if (self.drainRxRingForWorker(null, &buf) > 0) {
            out_desc.* = buf[0];
            return true;
        }
        return false;
    }

    /// RX 环占用（所有 sub-ring 占用求和），供 daemon 诊断 app 消费停滞。
    pub fn rxRingOccupancy(self: *const Self) u64 {
        var total: u64 = 0;
        const cap = @as(u64, self.sub_ring_capacity);
        for (&self.header.rx_sub_rings) |*sr| {
            const w = sr.write_index.load(.monotonic);
            const r = sr.read_index.load(.monotonic);
            const diff = w -% r;
            total += @min(diff, cap);
        }
        return total;
    }

    /// 强制回收最旧未消费的 RX 槽位（防死锁）。
    pub fn forceReclaimRxSlot(self: *Self) ?ShmDescriptor {
        for (0..MAX_SHM_SHARDS) |s| {
            const sr = &self.header.rx_sub_rings[s];
            if (sr.drain_lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) continue;
            defer sr.drain_lock.store(false, .release);

            const r = sr.read_index.load(.monotonic);
            const w = sr.write_index.load(.monotonic);
            if (r == w) continue;
            const slot_idx = s * self.sub_ring_capacity + (r & self.sub_ring_mask);
            const desc = self.rx_ring[slot_idx].desc;
            sr.read_index.store(r + 1, .release);
            return desc;
        }
        return null;
    }

    // ============================================================================
    // P1: 专属 UDP RX SPSC 环操作 (Daemon -> App Workers)
    // ============================================================================

    /// 批量写入专属 UDP RX Sub-Ring: 单次持锁写入整批，摊销自旋锁开销
    pub fn udpPushShardBatch(self: *Self, shard_idx: usize, descs: []const ShmUdpDesc) struct { pushed: usize, status: PushResult } {
        if (descs.len == 0) return .{ .pushed = 0, .status = .ok };
        const s = shard_idx % MAX_SHM_SHARDS;
        const ring = &self.header.udp_rx_sub_rings[s];

        const push_guard = SpinLock{ .state = &ring.push_lock };
        if (!push_guard.tryLockBounded(4096)) return .{ .pushed = 0, .status = .lock_contended };
        defer push_guard.unlock();

        const w = ring.write_index.load(.monotonic);
        const r = ring.read_index.load(.acquire);
        const cap = self.udp_sub_ring_capacity;
        const used = w -% r;
        if (used >= cap) return .{ .pushed = 0, .status = .ring_full };

        const avail = cap - used;
        const to_push = @min(descs.len, avail);
        const mask = self.udp_sub_ring_mask;
        const base_slot = s * cap;

        var k: usize = 0;
        while (k < to_push) : (k += 1) {
            const slot_idx = base_slot + ((w +% k) & mask);
            self.udp_rx_ring[slot_idx] = descs[k];
        }
        ring.write_index.store(w +% to_push, .release);
        return .{
            .pushed = to_push,
            .status = if (to_push < descs.len) .ring_full else .ok,
        };
    }

    /// 按 Shard 写入专属 UDP RX Sub-Ring (MPSC: 多生产者原子锁互斥，单消费者无锁)
    pub fn udpPushShard(self: *Self, shard_idx: usize, desc: ShmUdpDesc) bool {
        const s = shard_idx % MAX_SHM_SHARDS;
        const ring = &self.header.udp_rx_sub_rings[s];

        // P2: 复用 SpinLock 退避语义（同 rxPushShard），崩溃恢复见 breakStuckShardLocks
        const push_guard = SpinLock{ .state = &ring.push_lock };
        // P2-ABI-2026-10 t10：同 rxPushShard——有界 tryLock，崩溃时转背压返回 false。
        if (!push_guard.tryLockBounded(4096)) return false;
        defer push_guard.unlock();

        const w = ring.write_index.load(.monotonic);
        const r = ring.read_index.load(.acquire);
        const cap = self.udp_sub_ring_capacity;
        if (w -% r >= cap) return false; // Sub-Ring 满

        const slot_idx = s * cap + (w & self.udp_sub_ring_mask);
        self.udp_rx_ring[slot_idx] = desc;
        ring.write_index.store(w + 1, .release);
        return true;
    }

    /// UDP 专属环批量读取（按 Sub-Ring 分片非阻塞 TryLock 批处理收割，彻底消除队头阻塞）
    pub fn drainUdpSubRingForWorker(self: *Self, caller_worker_id: ?u16, out_descs: []ShmUdpDesc) usize {
        if (out_descs.len == 0) return 0;
        const sub_cap = self.udp_sub_ring_capacity;
        const sub_mask = self.udp_sub_ring_mask;
        const start_shard = if (caller_worker_id) |wid| (wid % MAX_SHM_SHARDS) else 0;

        var total_popped: usize = 0;
        var step: usize = 0;
        while (step < MAX_SHM_SHARDS and total_popped < out_descs.len) : (step += 1) {
            const s = (start_shard + step) % MAX_SHM_SHARDS;
            const sub_ring = &self.header.udp_rx_sub_rings[s];

            // 非阻塞 tryLock: 保证同一时刻只有一个 worker 收割该 sub-ring
            if (sub_ring.drain_lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
                continue;
            }
            defer sub_ring.drain_lock.store(false, .release);

            const r = sub_ring.read_index.load(.monotonic);
            const w = sub_ring.write_index.load(.acquire);
            if (r == w) continue;

            const diff = w -% r;
            if (diff > sub_cap) {
                sub_ring.read_index.store(w, .release);
                continue;
            }

            const available = @as(usize, @intCast(diff));
            const to_pop = @min(out_descs.len - total_popped, available);

            var i: usize = 0;
            while (i < to_pop) : (i += 1) {
                const slot_idx = s * sub_cap + ((r + i) & sub_mask);
                out_descs[total_popped + i] = self.udp_rx_ring[slot_idx];
            }
            sub_ring.read_index.store(r + to_pop, .release);
            total_popped += to_pop;
        }
        return total_popped;
    }

    pub fn udpPopBatch(self: *Self, out_descs: []ShmUdpDesc) usize {
        return self.drainUdpSubRingForWorker(null, out_descs);
    }

    pub fn udpPop(self: *Self, out_desc: *ShmUdpDesc) bool {
        var buf: [1]ShmUdpDesc = undefined;
        if (self.drainUdpSubRingForWorker(null, &buf) > 0) {
            out_desc.* = buf[0];
            return true;
        }
        return false;
    }

    /// UDP 环占用（所有 sub-ring 占用求和）
    pub fn udpRingOccupancy(self: *const Self) u64 {
        var total: u64 = 0;
        const cap = @as(u64, self.udp_sub_ring_capacity);
        for (&self.header.udp_rx_sub_rings) |*sr| {
            const w = sr.write_index.load(.monotonic);
            const r = sr.read_index.load(.monotonic);
            const diff = w -% r;
            total += @min(diff, cap);
        }
        return total;
    }

    /// 批量申请空闲 Buffer（单次获取自旋锁，批量出栈）
    pub fn allocBufferBatch(self: *Self, out_indices: []u32, allow_critical: bool) usize {
        if (out_indices.len == 0) return 0;
        self.allocLockAcquire();
        defer self.allocLockRelease();

        if (self.ref_counts.len == 0 or self.free_stack.len != self.ref_counts.len) return 0;
        const top0 = self.header.free_stack_top;
        if (top0 == 0 or top0 > self.free_stack.len) return 0;

        var available: usize = top0;
        if (!allow_critical) {
            const total = self.ref_counts.len -| 1;
            const critical_reserve = total * 15 / 100;
            if (available <= critical_reserve) return 0;
            available -= critical_reserve;
        }

        const count = @min(out_indices.len, available);
        var pushed: usize = 0;
        while (pushed < count) {
            const top = self.header.free_stack_top;
            if (top == 0 or top > self.free_stack.len) break;
            const buf_idx = self.free_stack[top - 1];
            if (buf_idx == 0 or buf_idx >= self.ref_counts.len) break;
            self.header.free_stack_top = top - 1;
            out_indices[pushed] = buf_idx;
            self.ref_counts[buf_idx].store(1, .release);
            pushed += 1;
        }
        return pushed;
    }

    /// 批量归还 Buffer（单次获取自旋锁，批量入栈）
    pub fn releaseBufferBatch(self: *Self, in_indices: []const u32) void {
        if (in_indices.len == 0) return;
        var to_free: [128]u32 = undefined;
        var free_count: usize = 0;

        for (in_indices) |buf_idx| {
            if (buf_idx == 0 or buf_idx >= self.ref_counts.len) continue;
            if (self.releaseRefGuarded(buf_idx)) {
                to_free[free_count] = buf_idx;
                free_count += 1;
                if (free_count == to_free.len) {
                    self.allocLockAcquire();
                    for (to_free[0..free_count]) |idx| {
                        if (self.free_stack.len > 0 and self.header.free_stack_top < self.free_stack.len - 1) {
                            self.free_stack[self.header.free_stack_top] = idx;
                            self.header.free_stack_top += 1;
                        }
                    }
                    self.allocLockRelease();
                    free_count = 0;
                }
            }
        }

        if (free_count > 0) {
            self.allocLockAcquire();
            for (to_free[0..free_count]) |idx| {
                if (self.free_stack.len > 0 and self.header.free_stack_top < self.free_stack.len - 1) {
                    self.free_stack[self.header.free_stack_top] = idx;
                    self.header.free_stack_top += 1;
                }
            }
            self.allocLockRelease();
        }
    }

    // ============================================================================
    // MPSC TX 环操作 (多生产者 App Workers -> 单消费者 Daemon)
    // ============================================================================

    /// TX 环写入（多线程 App Workers 并发写入）
    pub fn txPush(self: *Self, desc: ShmDescriptor) bool {
        const mask = self.ring_mask;
        while (true) {
            const w = self.header.tx_write_index.load(.monotonic);
            const slot = &self.tx_ring[w & mask];
            const seq = slot.sequence.load(.acquire);

            // 当 seq 等于 w 时，说明此槽已被消费完毕且可写入
            if (seq == w) {
                // F11: 与 txPushBatch 对称——CAS 预留前置本进程 pid，单槽 claim→publish
                // 之间崩溃同样留下死槽；消费端 repairTxBatchClaimant 观察到 claimant 已死即可定稿。
                self.header.tx_batch_claimant.store(encodeLockHolder(std.c.getpid()), .release);
                // 尝试 CAS 抢占该写位置
                if (self.header.tx_write_index.cmpxchgWeak(w, w + 1, .acq_rel, .acquire) == null) {
                    slot.desc = desc;
                    // 写入完成，seq 设置为 w + 1 表示就绪
                    slot.sequence.store(w + 1, .release);
                    return true;
                }
                continue; // 抢占失败，重试
            }

            const r = self.header.tx_read_index.load(.monotonic);
            if (w -% r >= self.ring_capacity) return false; // 队列满

            // P2: 槽位未就绪且队列未满 → 存在已预留未填充的生产者；
            // 短自旋避免热旋，若该生产者已永久消失（崩溃）会在此退避等待，
            // 由 daemon 侧存活检测/重拉恢复（台账 F08/R10）。
            {
                var spins: usize = 0;
                while (spins < 1024) : (spins += 1) std.atomic.spinLoopHint();
                std.Thread.yield() catch {
                    swallowed.note(.thread_yield);
                };
            }
        }
    }

    /// TX 环批量写入（单次 CAS 预留 N 个槽位，SIMD 批量写入，大幅降低总线锁争用）
    pub fn txPushBatch(self: *Self, descs: []const ShmDescriptor) usize {
        if (descs.len == 0) return 0;
        const mask = self.ring_mask;
        const cap = self.ring_capacity;

        while (true) {
            const w = self.header.tx_write_index.load(.monotonic);
            const r = self.header.tx_read_index.load(.monotonic);
            const used = w -% r;
            if (used >= cap) return 0; // 队列满

            const available = cap - used;
            const to_push: u32 = @intCast(@min(descs.len, available));

            // 检查起始槽位是否就绪
            const slot0 = &self.tx_ring[w & mask];
            if (slot0.sequence.load(.acquire) != w) {
                std.atomic.spinLoopHint();
                continue;
            }

            // 单次原子 CAS 预留 to_push 个连续槽位。
            // P1-ABI-2026-10：CAS 前记录本进程 pid 为批量预留者。TX 环为 MPSC
            // （多生产者线程同属一个 App 进程），单 pid 字段即可归属预留区间。
            // 若发布过程中进程崩溃，消费端在停滞点观察到 claimant 已死即可
            // 惰性定稿死槽（见 repairTxBatchClaimant），消除永久冻结窗口。
            self.header.tx_batch_claimant.store(encodeLockHolder(std.c.getpid()), .release);
            if (self.header.tx_write_index.cmpxchgWeak(w, w + to_push, .acq_rel, .acquire) == null) {
                var i: u32 = 0;
                while (i < to_push) : (i += 1) {
                    const pos = w + i;
                    const slot = &self.tx_ring[pos & mask];
                    // P2: 预留后槽位应已就绪（几何检查保证不与未消费区间重叠）；
                    // 若长期不就绪说明存在已死的生产者，有界退避避免烧核，
                    // 崩溃冻结窗口的完整清理协议见台账 F08/R10。
                    var spins: usize = 0;
                    while (slot.sequence.load(.acquire) != pos) {
                        if (spins < 1024) {
                            spins += 1;
                            std.atomic.spinLoopHint();
                        } else {
                            std.Thread.yield() catch {
                                swallowed.note(.thread_yield);
                            };
                        }
                    }
                    slot.desc = descs[i];
                    slot.sequence.store(pos + 1, .release);
                }
                return to_push;
            }
            // 抢占失败重试
        }
    }

    /// 崩溃冻结窗口惰性定稿（P1-ABI-2026-10）。
    /// 消费端观察到「队列非空但队首槽位未就绪」时调用：若 tx_batch_claimant
    /// 记录的生产者进程已确认死亡，则把 tx_write_index 回退到最后一个连续就绪
    /// 位置（截断未发布的死槽尾），使队列恢复可消费；崩溃者已分配但未发布的
    /// buffer 由 Cascade Reaper 单独回收，本函数只消除冻结窗口、不动数据。
    /// claimant 存活（正常在途发布）或无在途预留时为 no-op。多线程同进程生产者
    /// 共享同一 pid，故写端发布成功后不清零 claimant（清零会误伤并发在途批次），
    /// 仅在此处定稿后清零。返回 true = 已执行回退定稿。
    pub fn repairTxBatchClaimant(self: *Self) bool {
        const mask = self.ring_mask;
        const cap = self.ring_capacity;
        while (true) {
            const claimant = self.header.tx_batch_claimant.load(.acquire);
            const pid = decodeLockHolderPid(claimant) orelse return false; // 无在途预留
            if (processIsAlive(pid)) return false; // claimant 存活：正常在途，不可动
            const r = self.header.tx_read_index.load(.acquire);
            const w = self.header.tx_write_index.load(.monotonic);
            if (r == w) { // 已被消费/本就空：仅清 claimant
                _ = self.header.tx_batch_claimant.cmpxchgWeak(claimant, 0, .release, .acquire);
                return false;
            }
            // 统计从读游标起的连续就绪前缀
            const avail = w -% r;
            const to_check: u32 = @intCast(@min(avail, @as(u64, cap)));
            var ready: u32 = 0;
            while (ready < to_check) : (ready += 1) {
                const pos = r + ready;
                const slot = &self.tx_ring[pos & mask];
                if (slot.sequence.load(.acquire) != pos + 1) break;
            }
            const new_w = r +% ready;
            if (new_w == w) return false; // 全部就绪（可能刚发布完），无需回退
            // CAS 回退：若失败说明有并发推进写游标（claimant 实际存活或在发布），重试。
            if (self.header.tx_write_index.cmpxchgWeak(w, new_w, .acq_rel, .acquire) != null) {
                continue;
            }
            _ = self.header.tx_batch_claimant.cmpxchgWeak(claimant, 0, .release, .acquire);
            std.log.warn("ShmPool: repaired tx freeze window — trimmed write_index {} -> {} (dead claimant pid {})", .{ w, new_w, pid });
            return true;
        }
    }

    /// P1-ABI-2026-10 F1：Close 批量环崩溃冻结窗口惰性定稿。
    /// 与 repairTxBatchClaimant 完全同构，作用域为 Close 环（App 生产 / Daemon 消费）：
    /// 消费端观察到「队列非空但队首槽位未就绪」时调用；若 close_batch_claimant
    /// 记录的生产者进程已确认死亡，则把 close_write_index 回退到最后一个连续就绪
    /// 位置（截断未发布的死槽尾），使队列恢复可消费；崩溃者遗留的连接由
    /// Cascade Reaper 单独回收，本函数只消除冻结窗口、不动数据。
    /// claimant 存活（正常在途发布）或无在途预留时为 no-op。返回 true = 已执行回退定稿。
    pub fn repairCloseBatchClaimant(self: *Self) bool {
        const mask = self.lifecycle_ring_mask;
        const cap = self.lifecycle_ring_capacity;
        if (cap == 0) return false;
        while (true) {
            const claimant = self.header.close_batch_claimant.load(.acquire);
            const pid = decodeLockHolderPid(claimant) orelse return false; // 无在途预留
            if (processIsAlive(pid)) return false; // claimant 存活：正常在途，不可动
            const r = self.header.close_read_index.load(.acquire);
            const w = self.header.close_write_index.load(.monotonic);
            if (r == w) { // 已被消费/本就空：仅清 claimant
                _ = self.header.close_batch_claimant.cmpxchgWeak(claimant, 0, .release, .acquire);
                return false;
            }
            // 统计从读游标起的连续就绪前缀
            const avail = w -% r;
            const to_check: u32 = @intCast(@min(avail, @as(u64, cap)));
            var ready: u32 = 0;
            while (ready < to_check) : (ready += 1) {
                const pos = r + ready;
                const slot = &self.close_ring[pos & mask];
                if (slot.sequence.load(.acquire) != pos + 1) break;
            }
            const new_w = r +% ready;
            if (new_w == w) return false; // 全部就绪（可能刚发布完），无需回退
            // CAS 回退：若失败说明有并发推进写游标（claimant 实际存活或在发布），重试。
            if (self.header.close_write_index.cmpxchgWeak(w, new_w, .acq_rel, .acquire) != null) {
                continue;
            }
            _ = self.header.close_batch_claimant.cmpxchgWeak(claimant, 0, .release, .acquire);
            std.log.warn("ShmPool: repaired close freeze window — trimmed write_index {} -> {} (dead claimant pid {})", .{ w, new_w, pid });
            return true;
        }
    }

    /// TX 环读取（支持多线程并发读取，MPMC 兼容）
    pub fn txPop(self: *Self, out_desc: *ShmDescriptor) bool {
        const mask = self.ring_mask;
        while (true) {
            const r = self.header.tx_read_index.load(.monotonic);
            const slot = &self.tx_ring[r & mask];
            const seq = slot.sequence.load(.acquire);

            // 如果 seq 等于 r + 1，说明该槽已被写入就绪
            if (seq == r + 1) {
                if (self.header.tx_read_index.cmpxchgWeak(r, r + 1, .acq_rel, .acquire) == null) {
                    out_desc.* = slot.desc;
                    // 更新 seq 为下一个回绕周期的写位置 (r + capacity)
                    slot.sequence.store(r + self.ring_capacity, .release);
                    return true;
                }
                continue;
            }

            const w = self.header.tx_write_index.load(.monotonic);
            if (r == w) return false; // 队列空

            std.atomic.spinLoopHint();
        }
    }

    /// TX 环批量读取（单次 CAS 获取连续就绪项，大幅提升消费吞吐）
    pub fn txPopBatch(self: *Self, out_descs: []ShmDescriptor) usize {
        if (out_descs.len == 0) return 0;
        const mask = self.ring_mask;
        const cap = self.ring_capacity;
        var repair_attempted = false;

        while (true) {
            const r = self.header.tx_read_index.load(.monotonic);
            const w = self.header.tx_write_index.load(.monotonic);
            if (r == w) return 0; // 队列空

            const available = w -% r;
            const to_pop_max = @min(out_descs.len, available);

            // 计算实际连续就绪的项数
            var ready_count: u32 = 0;
            while (ready_count < to_pop_max) : (ready_count += 1) {
                const pos = r + ready_count;
                const slot = &self.tx_ring[pos & mask];
                if (slot.sequence.load(.acquire) != pos + 1) break;
            }

            if (ready_count == 0) {
                // 停滞症状：available>0 但队首未就绪。惰性尝试定稿崩溃遗留的
                // 死槽尾（仅一次，避免本调用内循环）；定稿成功则重试消费就绪前缀。
                if (!repair_attempted) {
                    repair_attempted = true;
                    if (self.repairTxBatchClaimant()) continue;
                }
                return 0;
            }

            // 单次 CAS 推进读指针
            if (self.header.tx_read_index.cmpxchgWeak(r, r + ready_count, .acq_rel, .acquire) == null) {
                var i: u32 = 0;
                while (i < ready_count) : (i += 1) {
                    const pos = r + i;
                    const slot = &self.tx_ring[pos & mask];
                    out_descs[i] = slot.desc;
                    slot.sequence.store(pos + cap, .release);
                }
                return ready_count;
            }
            // 抢占失败重试
        }
    }

    // ============================================================================
    // 历史任务17: 连接关闭无锁环操作
    // ============================================================================

    /// Close 环批量推入（App 侧发起批量关闭）
    pub fn closePushBatch(self: *Self, conn_ids: []const u64) usize {
        if (conn_ids.len == 0) return 0;
        const mask = self.lifecycle_ring_mask;
        const cap = self.lifecycle_ring_capacity;
        if (cap == 0) return 0;

        while (true) {
            const w = self.header.close_write_index.load(.monotonic);
            const r = self.header.close_read_index.load(.monotonic);
            const used = w -% r;
            if (used >= cap) return 0;

            const available = cap - used;
            const to_push: u32 = @intCast(@min(conn_ids.len, available));

            const slot0 = &self.close_ring[w & mask];
            if (slot0.sequence.load(.acquire) != w) {
                std.atomic.spinLoopHint();
                continue;
            }

            // F1: CAS 预留前记录本进程为批量预留者，崩溃后由消费端惰性定稿（见 repairCloseBatchClaimant）。
            self.header.close_batch_claimant.store(encodeLockHolder(std.c.getpid()), .release);
            if (self.header.close_write_index.cmpxchgWeak(w, w + to_push, .acq_rel, .acquire) == null) {
                var i: u32 = 0;
                while (i < to_push) : (i += 1) {
                    const pos = w + i;
                    const slot = &self.close_ring[pos & mask];
                    // P2: 同 txPushBatch，有界退避防烧核（F08/R10）
                    var spins: usize = 0;
                    while (slot.sequence.load(.acquire) != pos) {
                        if (spins < 1024) {
                            spins += 1;
                            std.atomic.spinLoopHint();
                        } else {
                            std.Thread.yield() catch {
                                swallowed.note(.thread_yield);
                            };
                        }
                    }
                    slot.conn_id = conn_ids[i];
                    slot.sequence.store(pos + 1, .release);
                }
                return to_push;
            }
        }
    }

    /// Close 环批量弹出（Daemon 侧提取待关闭的连接）
    pub fn closePopBatch(self: *Self, out_conn_ids: []u64) usize {
        if (out_conn_ids.len == 0) return 0;
        const mask = self.lifecycle_ring_mask;
        const cap = self.lifecycle_ring_capacity;
        if (cap == 0) return 0;
        var repair_attempted = false;

        while (true) {
            const r = self.header.close_read_index.load(.monotonic);
            const w = self.header.close_write_index.load(.monotonic);
            if (r == w) return 0;

            const available = w -% r;
            const to_pop_max = @min(out_conn_ids.len, available);

            var ready_count: u32 = 0;
            while (ready_count < to_pop_max) : (ready_count += 1) {
                const pos = r + ready_count;
                const slot = &self.close_ring[pos & mask];
                if (slot.sequence.load(.acquire) != pos + 1) break;
            }

            if (ready_count == 0) {
                // F1: 停滞症状—available>0 但队首未就绪。惰性尝试定稿崩溃遗留的
                // 死槽尾（仅一次，避免本调用内循环）；定稿成功则重试消费就绪前缀。
                if (!repair_attempted) {
                    repair_attempted = true;
                    if (self.repairCloseBatchClaimant()) continue;
                }
                return 0;
            }

            if (self.header.close_read_index.cmpxchgWeak(r, r + ready_count, .acq_rel, .acquire) == null) {
                var i: u32 = 0;
                while (i < ready_count) : (i += 1) {
                    const pos = r + i;
                    const slot = &self.close_ring[pos & mask];
                    out_conn_ids[i] = slot.conn_id;
                    slot.sequence.store(pos + cap, .release);
                }
                return ready_count;
            }
        }
    }
};
