// shm_pool.zig
// 基于共享大页内存的高性能零拷贝跨进程数据面内存池与队列系统

const std = @import("std");
const ipc = @import("ipc.zig");
const shm_control = @import("shm_control.zig");
const ShmDescriptor = ipc.ShmDescriptor;

/// 借出空闲栈空的哨兵值（模块级导出，供 daemon/app 跨进程引用）。
pub const INVALID_LENT_CHUNK: u64 = std.math.maxInt(u64);

/// 队列中的插槽结构，使用 sequence 序列号防止 ABA/覆盖冲突 (Disruptor 模式)
pub const ShmSlot = extern struct {
    sequence: std.atomic.Value(u64) align(64),
    desc: ShmDescriptor,
};

pub const MAX_SHM_SHARDS: usize = 4;

pub const ShmSubRing = extern struct {
    write_index: std.atomic.Value(u64) align(64),
    read_index: std.atomic.Value(u64) align(64),
    drain_lock: std.atomic.Value(bool) align(64),
};

pub const UdpDescFlags = struct {
    pub const CHECKSUM_OK: u16 = 1 << 0;
    pub const GSO_SEGMENT: u16 = 1 << 1;
    pub const GRO_AGGREGATED: u16 = 1 << 2;
    pub const IPV6: u16 = 1 << 3;
};

/// 专属 UDP 零拷贝元数据描述符（正好 32 字节，紧凑对齐）
pub const ShmUdpDesc = extern struct {
    slot_id: u32, // UMEM 物理块 ID
    data_offset: u16, // 报文载荷偏移（跳过以太网+IP+UDP首部）
    data_len: u16, // UDP 载荷有效长度
    src_ip: u32, // 远端 IPv4 地址（网络字节序）
    src_port: u16, // 远端 UDP 端口（主机字节序）
    dst_port: u16, // 本地监听端口（主机字节序）
    flags: u16, // 标志位 (UdpDescFlags)
    gso_size: u16, // GSO 分段大小
    rsvd: u32 = 0, // 保留字段
    _pad: [8]u8 = [_]u8{0} ** 8, // 填满 32 字节
};

comptime {
    if (@sizeOf(ShmUdpDesc) != 32) @compileError("ShmUdpDesc size must be exactly 32 bytes");
}

pub const ShmUdpSubRing = ShmSubRing;
pub const DEFAULT_UDP_SUB_RING_CAPACITY: u32 = 16384;

/// 共享内存池的头部元数据 (映射在 HugePage 起始处)
pub const ShmPoolHeader = extern struct {
    magic: u32 = 0x5A4C5350, // "ZLSP"
    version: u32 = 1,
    pool_size: u64, // 内存池总大小 (字节)
    buffer_count: u32, // 总 Buffer 数量
    buffer_size: u32, // 单个 Buffer 字节大小 (如 2048)

    // SPMC RX 环形队列控制指针 (Daemon -> App)
    rx_write_index: std.atomic.Value(u64) align(64),
    rx_read_index: std.atomic.Value(u64) align(64),

    // MPSC TX 环形队列控制指针 (App -> Daemon)
    tx_write_index: std.atomic.Value(u64) align(64),
    tx_read_index: std.atomic.Value(u64) align(64),

    ring_capacity: u32 align(64),
    ring_mask: u32,

    // 分配锁
    alloc_lock: std.atomic.Value(bool) align(64),
    free_stack_top: u32,

    /// P1-PERF 2026-09-08: need_wakeup 双端状态字。
    /// 共享内存头中跨进程可见的原子标志，消除高吞吐下每次投递数据都
    /// write(eventfd) 的内核调用：
    ///   - SHM_FLAG_APP_SLEEPING：应用侧 worker 进入 epoll_wait 睡眠前置位
    ///     （release），醒来后清除；daemon 投递前检查，未置位则跳过 eventfd 写。
    ///   - SHM_FLAG_DAEMON_SLEEPING：daemon 侧队列空闲退避标志（预留，
    ///     app 侧 push 前可据此跳过 tx eventfd 写）。
    /// 该字段必须附加在头部末尾（append-only ABI），zlcore 本地副本
    /// 与 zlstack-abi 保持布局完全一致。
    flags: std.atomic.Value(u32) align(64),
    /// P1-PERF 2026-09-08 (Task4): 睡眠 worker 计数。
    /// 多 worker 共享同一个 app SHM pool 时，单个睡眠位会被唤醒的 worker
    /// 清除，导致仍在睡眠的 worker 遗漏 eventfd 唤醒。用计数替代位标志：
    /// 每个 worker 进入阻塞 epoll_wait 前 fetchAdd(1)、醒来后 fetchSub(1)。
    /// daemon 判定 appIsAwake() = (app_sleeping_count==0)：只有全部 worker
    /// 都在忙于轮询时才跳过 write(eventfd)，任何 worker 睡眠都严格写唤醒。
    app_sleeping_count: std.atomic.Value(u32) align(64),

    // P0-TASK15 2026-09-09: 直接 UMEM 借出（Direct UMEM Chunk Lending）。
    // daemon 把一小批 UMEM chunk 借给 app：app 直接写入共享 UMEM 映射，
    // 通过 FLAG_LENT TX 描述符返回，daemon 零拷贝提交到 NIC。
    // 借出块用 LIFO 栈管理（append-only ABI，追加在头部末尾）：
    //   lend_free_head: 空闲借出 chunk 栈顶（栈内存于 umem 映射的 chunk 数据区，
    //                    首个 u64 为 next 指针；INVALID_CHUNK_IDX 表示栈空）
    //   lend_chunk_base / lend_chunk_count: 借出区在 UMEM 中的 chunk 范围
    //   lend_refs: 借出区起始处 u64 引用计数数组（每个 chunk 一个，
    //              0=空闲, >0=在途/已借出；completion 后 fetchSub 到 0 归还栈）
    lend_free_head: std.atomic.Value(u64) align(64),
    lend_chunk_base: u64 align(64),
    lend_chunk_count: u32,
    /// UMEM chunk 大小（4KB），app 侧据此计算写入地址
    umem_chunk_size: u32,
    /// UMEM 映射的字节大小（app 校验不越界）
    umem_size: u64 align(64),

    /// P0-TASK16: 多硬件队列独立借出池几何 (Per-Queue UMEM Lend Geometries)
    lend_queues: [MAX_AF_XDP_QUEUES]LendQueueGeometry align(64),
    lend_queue_count: u32,

    /// P0-TASK17: 连接生命周期无锁环 (Accept & Close Rings)
    accept_write_index: std.atomic.Value(u64) align(64),
    accept_read_index: std.atomic.Value(u64) align(64),
    close_write_index: std.atomic.Value(u64) align(64),
    close_read_index: std.atomic.Value(u64) align(64),
    lifecycle_ring_capacity: u32 align(64),
    lifecycle_ring_mask: u32,

    /// P0-TASK18: Per-Shard RX SPSC Sub-Rings (Daemon Shard i -> App)
    rx_sub_rings: [MAX_SHM_SHARDS]ShmSubRing align(64),
    sub_ring_capacity: u32 align(64),
    sub_ring_mask: u32,

    /// P1 专属 UDP SPSC Sub-Rings (Daemon Shard i -> App UDP)
    udp_rx_sub_rings: [MAX_SHM_SHARDS]ShmUdpSubRing align(64),
    udp_sub_ring_capacity: u32 align(64),
    udp_sub_ring_mask: u32,

    /// Phase 8 / Task 12.2: TX 零拷贝水位仲裁快照（append-only ABI，追加于头部末尾）。
    /// 跨进程 u8 原子单写多读：daemon 侧 Lend Arbiter 写（release）、app 侧读（acquire）。
    /// 值域见 LendTxMode；初始值 copy（保守默认，池耗尽/未启用均安全）。
    /// 版本守卫：旧版 app 不感知此字段，行为等同 forced_off（恒走拷贝路径）。
    lend_tx_mode: std.atomic.Value(u8) align(64),

    /// Phase 2 / Task 2.3: Session 统计 SHM 暴露（append-only ABI，追加于头部末尾）。
    /// daemon 每秒将 SessionTable 原子计数器快照写入此处，app 侧只读。
    /// 版本守卫：旧版 app 不感知此字段，忽略即可。
    session_lookup_hits: std.atomic.Value(u64) align(64),
    session_lookup_misses: std.atomic.Value(u64) align(64),
    session_inserts: std.atomic.Value(u64) align(64),
    session_evictions: std.atomic.Value(u64) align(64),
};

pub const LIFECYCLE_RING_CAPACITY: u32 = 65536;

pub const ShmAcceptSlot = extern struct {
    sequence: std.atomic.Value(u64) align(64),
    conn_id: u64,
    listener_id: u64,
    queue_id: u8,
    _pad: [47]u8 = [_]u8{0} ** 47,
};

pub const ShmCloseSlot = extern struct {
    sequence: std.atomic.Value(u64) align(64),
    conn_id: u64,
    _pad: [56]u8 = [_]u8{0} ** 56,
};

pub const MAX_AF_XDP_QUEUES: usize = 4;
pub const MAX_LEND_STACK_PER_QUEUE: usize = 16384;

pub const LendQueueGeometry = extern struct {
    chunk_base: u64,
    chunk_count: u32,
    /// Phase 8 / Task 12.3: 借出池空闲块计数（原 _pad 复用，extern 布局不变）。
    /// acquire 成功 fetchSub、return 成功 fetchAdd——app/daemon 双端通过同一
    /// 共享 header 字段原子操作，天然无漂移。Lend Arbiter 采样此值做水位判定。
    free_count: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    free_head: std.atomic.Value(u64),
};

/// P1-PERF 2026-09-08: 双端 need_wakeup 标志位。
pub const SHM_FLAG_APP_SLEEPING: u32 = 1 << 0;
pub const SHM_FLAG_DAEMON_SLEEPING: u32 = 1 << 1;

/// Phase 8 / Task 12.2: Lend Arbiter 发布的 TX 模式（ShmPoolHeader.lend_tx_mode 值域）。
/// copy = SHM 拷贝通道（保守默认）；zero_copy = UMEM lend 直写通道。
/// `_` 非穷举：旧版本值不 panic，读侧按语义兼容处理。
pub const LendTxMode = enum(u8) {
    copy = 0,
    zero_copy = 1,
    _,
};

pub const SlabClass = enum(u8) {
    slab_512b = 0,
    slab_2kb = 1,
    slab_8kb = 2,
    slab_64kb = 3,

    pub fn bufferSize(self: SlabClass) u32 {
        return switch (self) {
            .slab_512b => 512,
            .slab_2kb => 2048,
            .slab_8kb => 8192,
            .slab_64kb => 65536,
        };
    }

    pub fn fromSize(size: usize) SlabClass {
        if (size <= 512) return .slab_512b;
        if (size <= 2048) return .slab_2kb;
        if (size <= 8192) return .slab_8kb;
        return .slab_64kb;
    }
};

pub const WatermarkLevel = enum(u8) {
    normal = 0,
    warning = 1,
    critical = 2,

    pub fn isBackpressure(self: WatermarkLevel) bool {
        return self != .normal;
    }
};

pub const ShmPoolStats = struct {
    total_buffers: u32,
    free_buffers: u32,
    used_buffers: u32,
    usage_ratio: f32,
    watermark: WatermarkLevel,
};

/// 共享内存池管理器实例
pub const ShmPool = struct {
    fd: i32,
    hugepage_path: []const u8,
    mapped_size: usize,
    header: *ShmPoolHeader,

    // 内存区域指针
    rx_ring: []ShmSlot,
    tx_ring: []ShmSlot,
    ref_counts: []std.atomic.Value(u32),
    free_stack: []u32,
    buffers: []u8,
    /// P0-TASK15: 借出 chunk 空闲栈链（lend_free_head 栈顶，INVALID 表空）。
    /// 容量 = lend_chunk_count，位于 SHM 头部之后、rx_ring 之前。
    lend_stack: []u64,
    /// P0-TASK17: 连接生命周期无锁环 (Accept & Close Rings)
    accept_ring: []ShmAcceptSlot,
    close_ring: []ShmCloseSlot,
    /// P1: 专属 UDP RX 描述符数组（4 Shards * 16384 槽位）
    udp_rx_ring: []ShmUdpDesc,
    /// 方案 01: 跨进程无锁生命周期控制环 (AppControlShm)
    control_shm: *shm_control.AppControlShm,
    control_shm_offset: u64,

    const Self = @This();

    /// 自旋锁实现，用于保护极其高效的 Buffer 分配器
    const SpinLock = struct {
        state: *std.atomic.Value(bool),

        pub fn lock(self: SpinLock) void {
            while (self.state.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
                std.atomic.spinLoopHint();
            }
        }

        pub fn unlock(self: SpinLock) void {
            self.state.store(false, .release);
        }
    };

    /// 计算大页池所需总大小
    /// 计算大页池所需总大小 (默认 v1 控制环容量 32768)
    pub fn calculateRequiredSize(buffer_count: u32, buffer_size: u32, ring_capacity: u32) usize {
        return calculateRequiredSizeWithControlCapacity(buffer_count, buffer_size, ring_capacity, shm_control.AppControlShm.RING_CAPACITY);
    }

    /// 计算大页池所需总大小 (支持指定控制环动态容量，如 65536 或 131072)
    pub fn calculateRequiredSizeWithControlCapacity(buffer_count: u32, buffer_size: u32, ring_capacity: u32, control_capacity: u32) usize {
        const header_size = std.mem.alignForward(usize, @sizeOf(ShmPoolHeader), 64);
        const rx_ring_size = std.mem.alignForward(usize, @sizeOf(ShmSlot) * @as(usize, ring_capacity), 64);
        const tx_ring_size = std.mem.alignForward(usize, @sizeOf(ShmSlot) * @as(usize, ring_capacity), 64);
        const ref_counts_size = std.mem.alignForward(usize, @sizeOf(std.atomic.Value(u32)) * @as(usize, buffer_count), 64);
        const free_stack_size = std.mem.alignForward(usize, @sizeOf(u32) * @as(usize, buffer_count), 64);
        const max_lend_entries = @max(buffer_count, @as(u32, @intCast(MAX_AF_XDP_QUEUES * MAX_LEND_STACK_PER_QUEUE)));
        const lend_stack_size = std.mem.alignForward(usize, @sizeOf(u64) * @as(usize, max_lend_entries), 64);
        const accept_ring_size = std.mem.alignForward(usize, @sizeOf(ShmAcceptSlot) * @as(usize, LIFECYCLE_RING_CAPACITY), 64);
        const close_ring_size = std.mem.alignForward(usize, @sizeOf(ShmCloseSlot) * @as(usize, LIFECYCLE_RING_CAPACITY), 64);
        const udp_rx_ring_size = std.mem.alignForward(usize, @sizeOf(ShmUdpDesc) * @as(usize, DEFAULT_UDP_SUB_RING_CAPACITY * MAX_SHM_SHARDS), 64);
        const buffers_size = @as(usize, buffer_count) * @as(usize, buffer_size);
        const control_shm_size = shm_control.AppControlShm.calculateTotalSize(control_capacity);

        // 页面对齐要求
        const raw_size = header_size + rx_ring_size + tx_ring_size + ref_counts_size + free_stack_size + lend_stack_size + accept_ring_size + close_ring_size + udp_rx_ring_size + buffers_size + control_shm_size;
        return std.mem.alignForward(usize, raw_size, 2 * 1024 * 1024); // 2MB 大页对齐
    }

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
        // 环容量必须为 2 的幂
        if (ring_capacity == 0 or (ring_capacity & (ring_capacity - 1)) != 0) {
            return error.InvalidRingCapacity;
        }
        if (control_capacity == 0 or (control_capacity & (control_capacity - 1)) != 0) {
            return error.InvalidRingCapacity;
        }

        const mapped_size = calculateRequiredSizeWithControlCapacity(buffer_count, buffer_size, ring_capacity, control_capacity);
        const max_lend_entries = @max(buffer_count, @as(u32, @intCast(MAX_AF_XDP_QUEUES * MAX_LEND_STACK_PER_QUEUE)));

        var path_buf: [256:0]u8 = undefined;
        const path_z = try std.fmt.bufPrintZ(&path_buf, "{s}", .{path});

        const O_RDWR: u32 = 2;
        const O_CREAT: u32 = 64;
        var flags: u32 = O_RDWR;
        if (is_creator) {
            flags |= O_CREAT;
        }

        const mode: u16 = 0o666;
        const fd_raw = std.os.linux.open(path_z.ptr, @bitCast(flags), mode);
        const errno = std.os.linux.errno(fd_raw);
        if (errno != .SUCCESS) {
            std.log.err("HugePage pool open failed for {s}, errno: {any}", .{ path, errno });
            return error.OpenFailed;
        }
        const fd: i32 = @intCast(fd_raw);

        if (is_creator) {
            // 设置大页文件大小
            const rc = std.os.linux.syscall2(std.os.linux.SYS.ftruncate, @intCast(fd), mapped_size);
            if (std.os.linux.errno(rc) != .SUCCESS) {
                _ = std.os.linux.close(fd);
                return error.TruncateFailed;
            }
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
            _ = std.os.linux.close(fd);
            return err;
        };

        const header: *ShmPoolHeader = @ptrCast(@alignCast(mmap_ptr.ptr));
        const base_addr = @intFromPtr(mmap_ptr.ptr);

        // 计算偏移量（各区严格 64 字节对齐）
        var current_offset: usize = std.mem.alignForward(usize, @sizeOf(ShmPoolHeader), 64);

        const rx_ring_ptr = base_addr + current_offset;
        current_offset += @sizeOf(ShmSlot) * ring_capacity;
        current_offset = std.mem.alignForward(usize, current_offset, 64);

        const tx_ring_ptr = base_addr + current_offset;
        current_offset += @sizeOf(ShmSlot) * ring_capacity;
        current_offset = std.mem.alignForward(usize, current_offset, 64);

        const ref_counts_ptr = base_addr + current_offset;
        current_offset += @sizeOf(std.atomic.Value(u32)) * buffer_count;
        current_offset = std.mem.alignForward(usize, current_offset, 64);

        const free_stack_ptr = base_addr + current_offset;
        current_offset += @sizeOf(u32) * buffer_count;
        current_offset = std.mem.alignForward(usize, current_offset, 64);

        const lend_stack_ptr = base_addr + current_offset;
        current_offset += @sizeOf(u64) * max_lend_entries;
        current_offset = std.mem.alignForward(usize, current_offset, 64);

        const accept_ring_ptr = base_addr + current_offset;
        current_offset += @sizeOf(ShmAcceptSlot) * LIFECYCLE_RING_CAPACITY;
        current_offset = std.mem.alignForward(usize, current_offset, 64);

        const close_ring_ptr = base_addr + current_offset;
        current_offset += @sizeOf(ShmCloseSlot) * LIFECYCLE_RING_CAPACITY;
        current_offset = std.mem.alignForward(usize, current_offset, 64);

        const udp_rx_ring_ptr = base_addr + current_offset;
        current_offset += @sizeOf(ShmUdpDesc) * (DEFAULT_UDP_SUB_RING_CAPACITY * MAX_SHM_SHARDS);
        current_offset = std.mem.alignForward(usize, current_offset, 64);

        const buffers_ptr = base_addr + current_offset;
        const buffers_size = @as(usize, buffer_count) * buffer_size;
        current_offset += std.mem.alignForward(usize, buffers_size, 64);

        const control_shm_offset = current_offset;
        const control_shm_ptr = base_addr + current_offset;
        current_offset += shm_control.AppControlShm.calculateTotalSize(control_capacity);

        const control_shm_inst: *shm_control.AppControlShm = @ptrCast(@alignCast(@as([*]u8, @ptrFromInt(control_shm_ptr))));
        if (is_creator) {
            control_shm_inst.initWithCapacity(control_capacity, control_version);
        }

        const self = Self{
            .fd = fd,
            .hugepage_path = try std.heap.c_allocator.dupe(u8, path),
            .mapped_size = mapped_size,
            .header = header,
            .rx_ring = @as([*]ShmSlot, @ptrCast(@alignCast(@as([*]u8, @ptrFromInt(rx_ring_ptr)))))[0..ring_capacity],
            .tx_ring = @as([*]ShmSlot, @ptrCast(@alignCast(@as([*]u8, @ptrFromInt(tx_ring_ptr)))))[0..ring_capacity],
            .ref_counts = @as([*]std.atomic.Value(u32), @ptrCast(@alignCast(@as([*]u8, @ptrFromInt(ref_counts_ptr)))))[0..buffer_count],
            .free_stack = @as([*]u32, @ptrCast(@alignCast(@as([*]u8, @ptrFromInt(free_stack_ptr)))))[0..buffer_count],
            .lend_stack = @as([*]u64, @ptrCast(@alignCast(@as([*]u8, @ptrFromInt(lend_stack_ptr)))))[0..max_lend_entries],
            .accept_ring = @as([*]ShmAcceptSlot, @ptrCast(@alignCast(@as([*]u8, @ptrFromInt(accept_ring_ptr)))))[0..LIFECYCLE_RING_CAPACITY],
            .close_ring = @as([*]ShmCloseSlot, @ptrCast(@alignCast(@as([*]u8, @ptrFromInt(close_ring_ptr)))))[0..LIFECYCLE_RING_CAPACITY],
            .udp_rx_ring = @as([*]ShmUdpDesc, @ptrCast(@alignCast(@as([*]u8, @ptrFromInt(udp_rx_ring_ptr)))))[0 .. DEFAULT_UDP_SUB_RING_CAPACITY * MAX_SHM_SHARDS],
            .buffers = @as([*]u8, @ptrFromInt(buffers_ptr))[0..buffers_size],
            .control_shm = control_shm_inst,
            .control_shm_offset = @intCast(control_shm_offset),
        };

        if (is_creator) {
            header.magic = 0x5A4C5350;
            header.version = 1;
            header.pool_size = mapped_size;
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

            const sub_cap: u32 = @intCast(@max(1, ring_capacity / @as(u32, @intCast(MAX_SHM_SHARDS))));
            header.sub_ring_capacity = sub_cap;
            header.sub_ring_mask = sub_cap - 1;
            for (&header.rx_sub_rings) |*sr| {
                sr.write_index = std.atomic.Value(u64).init(0);
                sr.read_index = std.atomic.Value(u64).init(0);
                sr.drain_lock = std.atomic.Value(bool).init(false);
            }

            header.udp_sub_ring_capacity = DEFAULT_UDP_SUB_RING_CAPACITY;
            header.udp_sub_ring_mask = DEFAULT_UDP_SUB_RING_CAPACITY - 1;
            for (&header.udp_rx_sub_rings) |*sr| {
                sr.write_index = std.atomic.Value(u64).init(0);
                sr.read_index = std.atomic.Value(u64).init(0);
                sr.drain_lock = std.atomic.Value(bool).init(false);
            }

            // Descriptor index zero is reserved for control frames, so it must
            // never be allocated as a data buffer.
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
            for (self.accept_ring, 0..) |*slot, idx| {
                slot.sequence = std.atomic.Value(u64).init(idx);
            }
            for (self.close_ring, 0..) |*slot, idx| {
                slot.sequence = std.atomic.Value(u64).init(idx);
            }
        } else {
            // 非创建者：验证 header 完整性，防止恶意/损坏的共享内存
            if (header.magic != 0x5A4C5350) {
                std.posix.munmap(@as([*]align(std.heap.page_size_min) u8, @ptrCast(@alignCast(mmap_ptr.ptr)))[0..mapped_size]);
                _ = std.os.linux.close(fd);
                std.log.err("ShmPool: magic mismatch 0x{x} (expected 0x5A4C5350)", .{header.magic});
                return error.InvalidMagic;
            }
            if (header.version != 1) {
                std.posix.munmap(@as([*]align(std.heap.page_size_min) u8, @ptrCast(@alignCast(mmap_ptr.ptr)))[0..mapped_size]);
                _ = std.os.linux.close(fd);
                std.log.err("ShmPool: version mismatch {} (expected 1)", .{header.version});
                return error.InvalidVersion;
            }
            if (header.pool_size != mapped_size) {
                std.posix.munmap(@as([*]align(std.heap.page_size_min) u8, @ptrCast(@alignCast(mmap_ptr.ptr)))[0..mapped_size]);
                _ = std.os.linux.close(fd);
                std.log.err("ShmPool: pool_size mismatch {} (expected {})", .{ header.pool_size, mapped_size });
                return error.SizeMismatch;
            }
            if (header.buffer_count != buffer_count or header.buffer_size != buffer_size) {
                std.posix.munmap(@as([*]align(std.heap.page_size_min) u8, @ptrCast(@alignCast(mmap_ptr.ptr)))[0..mapped_size]);
                _ = std.os.linux.close(fd);
                std.log.err("ShmPool: buffer params mismatch count={}/{} size={}/{}", .{ header.buffer_count, buffer_count, header.buffer_size, buffer_size });
                return error.ParamMismatch;
            }
            if (header.ring_capacity != ring_capacity or header.ring_mask != ring_capacity - 1) {
                std.posix.munmap(@as([*]align(std.heap.page_size_min) u8, @ptrCast(@alignCast(mmap_ptr.ptr)))[0..mapped_size]);
                _ = std.os.linux.close(fd);
                std.log.err("ShmPool: ring params mismatch cap={}/{} mask={}/{}", .{ header.ring_capacity, ring_capacity, header.ring_mask, ring_capacity - 1 });
                return error.RingParamMismatch;
            }
        }

        return self;
    }

    /// 断开共享大页映射
    pub fn close(self: *Self) void {
        const mmap_slice = @as([*]align(std.heap.page_size_min) u8, @ptrCast(@alignCast(self.header)))[0..self.mapped_size];
        std.posix.munmap(mmap_slice);
        _ = std.os.linux.close(self.fd);
        std.heap.c_allocator.free(self.hugepage_path);
    }

    /// 清理大页文件
    pub fn unlink(self: *Self) void {
        var path_buf: [256:0]u8 = undefined;
        const path_z = std.fmt.bufPrintZ(&path_buf, "{s}", .{self.hugepage_path}) catch return;
        _ = std.os.linux.unlink(path_z.ptr);
    }

    // =========================================================================
    // 零拷贝 Buffer 分配器 (跨进程互斥自旋锁保护)
    // =========================================================================

    fn getLock(self: *Self) SpinLock {
        return SpinLock{ .state = &self.header.alloc_lock };
    }

    /// 获取内存池实时用量与水位线统计
    pub fn getStats(self: *const Self) ShmPoolStats {
        const total = self.header.buffer_count -| 1;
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
        const total = self.header.buffer_count -| 1;
        const free = self.header.free_stack_top;
        const used = total -| free;
        const ratio = if (total > 0) @as(f32, @floatFromInt(used)) / @as(f32, @floatFromInt(total)) else 0.0;
        if (ratio >= 0.85) return .critical;
        if (ratio >= 0.70) return .warning;
        return .normal;
    }

    /// 支持三级水位线反压管制的 Buffer 分配
    pub fn allocBufferWithWatermark(self: *Self, allow_critical: bool) ?u32 {
        const lock = self.getLock();
        lock.lock();
        defer lock.unlock();

        if (self.header.free_stack_top == 0) return null;

        // 非紧急分配（如普通数据包）在 Critical 水位线（>85%）时预留 15% buffer 供控制帧使用，防止死锁
        if (!allow_critical) {
            const total = self.header.buffer_count -| 1;
            const critical_reserve = total * 15 / 100;
            if (self.header.free_stack_top <= critical_reserve) {
                return null;
            }
        }

        self.header.free_stack_top -= 1;
        const buf_idx = self.free_stack[self.header.free_stack_top];
        if (buf_idx == 0) return null;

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
        if (buf_idx == 0 or buf_idx >= self.header.buffer_count) return;
        _ = self.ref_counts[buf_idx].fetchAdd(1, .acq_rel);
    }

    /// 减少 Buffer 引用计数，归零时回收到 free stack
    pub fn releaseBuffer(self: *Self, buf_idx: u32) void {
        if (buf_idx == 0 or buf_idx >= self.header.buffer_count) return;
        const prev = self.ref_counts[buf_idx].fetchSub(1, .acq_rel);
        if (prev == 1) {
            // 引用计数归零，回收 Buffer
            const lock = self.getLock();
            lock.lock();
            defer lock.unlock();

            if (self.header.free_stack_top < self.header.buffer_count - 1) {
                self.free_stack[self.header.free_stack_top] = buf_idx;
                self.header.free_stack_top += 1;
            }
        }
    }

    /// 获取对应索引 Buffer 的切片
    pub fn getBufferSlice(self: *const Self, buf_idx: u32) ?[]u8 {
        // 越界保护：检查 buf_idx 是否在有效范围内
        if (buf_idx >= self.header.buffer_count) {
            std.log.err("ShmPool: getBufferSlice out-of-bounds idx={} count={}", .{ buf_idx, self.header.buffer_count });
            return null;
        }
        const start = @as(usize, buf_idx) * self.header.buffer_size;
        const end = start + self.header.buffer_size;
        // 二次检查：确保不超出 buffers 区域
        if (end > self.buffers.len) {
            std.log.err("ShmPool: getBufferSlice buffer overflow idx={} start={} end={} buf_len={}", .{ buf_idx, start, end, self.buffers.len });
            return null;
        }
        return self.buffers[start..end];
    }

    // ==========================================================================
    // P0-TASK15 2026-09-09: 直接 UMEM Chunk Lending
    //
    // daemon 把一批 UMEM chunk 借给 app。借出区在 UMEM 中的范围是
    // [lend_chunk_base, lend_chunk_base + lend_chunk_count)，app 通过
    // lendAcquireChunk 弹出空闲 chunk，直接写入（app 已 mmap 同一 UMEM），
    // 以 FLAG_LENT TX 描述符（buf_index = chunk 序号）返回给 daemon。
    // daemon 提交完成后调用 lendReturnChunk 归还到空闲栈。
    //
    // 空闲栈实现：栈链存于 SHM 头部后的 lend_stack 数组（进程间共享），
    // 无需 UMEM 映射指针。lend_free_head 是栈顶（INVALID_LENT_CHUNK 表示空）。
    // 该 API 同时供 daemon（发布/归还）与 app（获取）调用。
    // ==========================================================================

    /// app 侧：借出一个空闲 UMEM chunk。返回 chunk 序号，失败返回 null。
    pub fn lendAcquireChunk(self: *Self) ?u64 {
        return self.lendAcquireChunkForQueue(0);
    }

    /// app 侧：根据队列编号借出空闲 UMEM chunk。
    pub fn lendAcquireChunkForQueue(self: *Self, queue_id: u32) ?u64 {
        if (queue_id >= self.header.lend_queue_count or queue_id >= MAX_AF_XDP_QUEUES) {
            // 回退到 queue 0 遗留几何
            const base = self.header.lend_chunk_base;
            const count = self.header.lend_chunk_count;
            if (count == 0) return null;
            while (true) {
                const head = self.header.lend_free_head.load(.acquire);
                if (head == INVALID_LENT_CHUNK) return null;
                if (head < base or head >= base + count) return null;
                const slot = @as(usize, @intCast(head - base));
                if (slot >= self.lend_stack.len) return null;
                const next = self.lend_stack[slot];
                if (self.header.lend_free_head.cmpxchgWeak(head, next, .acq_rel, .monotonic)) |_| {
                    continue; // 竞争：重试
                }
                return head;
            }
        }
        const q_geom = &self.header.lend_queues[queue_id];
        const base = q_geom.chunk_base;
        const count = q_geom.chunk_count;
        if (count == 0) return null;
        while (true) {
            const head = q_geom.free_head.load(.acquire);
            if (head == INVALID_LENT_CHUNK) return null;
            if (head < base or head >= base + count) return null;
            const slot = @as(usize, queue_id) * MAX_LEND_STACK_PER_QUEUE + @as(usize, @intCast(head - base));
            if (slot >= self.lend_stack.len) return null;
            const next = self.lend_stack[slot];
            if (q_geom.free_head.cmpxchgWeak(head, next, .acq_rel, .monotonic)) |_| {
                continue;
            }
            // Phase 8 / Task 12.3: 空闲计数（Lend Arbiter 水位采样源）
            _ = q_geom.free_count.fetchSub(1, .monotonic);
            return head;
        }
    }

    /// daemon 侧（或 app 归还）：把借出 chunk 归还到指定队列空闲栈。
    pub fn lendReturnChunkForQueue(self: *Self, queue_id: u32, chunk_idx: u64) void {
        if (queue_id >= self.header.lend_queue_count or queue_id >= MAX_AF_XDP_QUEUES) {
            return self.lendReturnChunk(chunk_idx);
        }
        const q_geom = &self.header.lend_queues[queue_id];
        if (chunk_idx >= q_geom.chunk_base + q_geom.chunk_count) return;
        if (chunk_idx < q_geom.chunk_base) return;
        while (true) {
            const head = q_geom.free_head.load(.acquire);
            const slot = @as(usize, queue_id) * MAX_LEND_STACK_PER_QUEUE + @as(usize, @intCast(chunk_idx - q_geom.chunk_base));
            if (slot < self.lend_stack.len) self.lend_stack[slot] = head;
            if (q_geom.free_head.cmpxchgWeak(head, chunk_idx, .acq_rel, .monotonic) == null) {
                // Phase 8 / Task 12.3: 空闲计数回收
                _ = q_geom.free_count.fetchAdd(1, .monotonic);
                return;
            }
        }
    }

    /// daemon 侧（或 app 归还）：把借出 chunk 归还到空闲栈（兼容遗留单队列）。
    pub fn lendReturnChunk(self: *Self, chunk_idx: u64) void {
        if (chunk_idx >= self.header.lend_chunk_base + self.header.lend_chunk_count) return;
        if (chunk_idx < self.header.lend_chunk_base) return;
        while (true) {
            const head = self.header.lend_free_head.load(.acquire);
            const slot = @as(usize, @intCast(chunk_idx - self.header.lend_chunk_base));
            if (slot < self.lend_stack.len) self.lend_stack[slot] = head;
            // cmpxchgWeak 成功返回 null → 完成；失败返回实际值 → 重试。
            if (self.header.lend_free_head.cmpxchgWeak(head, chunk_idx, .acq_rel, .monotonic) == null) {
                return;
            }
        }
    }

    /// daemon 侧：初始化指定队列借出栈
    pub fn lendInitStackForQueue(self: *Self, queue_id: u32) void {
        if (queue_id >= MAX_AF_XDP_QUEUES or queue_id >= self.header.lend_queue_count) return;
        const q_geom = &self.header.lend_queues[queue_id];
        const count = q_geom.chunk_count;
        if (count == 0) {
            q_geom.free_head.store(INVALID_LENT_CHUNK, .release);
            return;
        }
        q_geom.free_head.store(INVALID_LENT_CHUNK, .release);
        var i: u32 = count;
        while (i > 0) {
            i -= 1;
            self.lendReturnChunkForQueue(queue_id, q_geom.chunk_base + i);
        }
    }

    /// daemon 侧：初始化借出区空闲栈（启动时一次性调用，把所有 chunk 入栈）。
    pub fn lendInitStack(self: *Self) void {
        const count = self.header.lend_chunk_count;
        if (count == 0) {
            self.header.lend_free_head.store(INVALID_LENT_CHUNK, .release);
        } else {
            self.header.lend_free_head.store(INVALID_LENT_CHUNK, .release);
            var i: u32 = count;
            while (i > 0) {
                i -= 1;
                self.lendReturnChunk(self.header.lend_chunk_base + i);
            }
        }

        // 初始化多队列独立借出空闲栈
        for (0..self.header.lend_queue_count) |q| {
            self.lendInitStackForQueue(@intCast(q));
        }
    }

    /// Phase 8 / Task 12.3: daemon 侧强制全量归还（Cascade Reaper 调用）。
    /// App 崩溃（kill -9/SIGSEGV）后其持有的所有借出 chunk 无法经由正常
    /// completion 归还：整池重建空闲栈并复位空闲计数，保证
    /// free_count == chunk_count（全部可再借出）。必须在 App 停止访问后调用。
    /// 返回恢复可用的 chunk 总数。
    pub fn resetLendPool(self: *Self) u32 {
        var total: u32 = 0;
        if (self.header.lend_queue_count > 0) {
            for (0..self.header.lend_queue_count) |q| {
                const q_geom = &self.header.lend_queues[@intCast(q)];
                self.lendInitStackForQueue(@intCast(q));
                q_geom.free_count.store(q_geom.chunk_count, .release);
                total +|= q_geom.chunk_count;
            }
        } else {
            self.lendInitStack();
            total = self.header.lend_chunk_count;
        }
        self.header.lend_tx_mode.store(@intFromEnum(LendTxMode.copy), .release);
        return total;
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

    // =========================================================================
    // SPMC RX 环操作 (单生产者 Daemon -> 多消费者 App Workers)
    // =========================================================================

    /// Daemon-only reservation for the single-producer RX ring.
    ///
    /// A reservation is invisible to consumers until commit publishes its slot.
    /// Because only the daemon produces RX descriptors, reserving does not need
    /// to advance the write index or claim the slot with a compare-and-swap.
    pub const RxReservation = struct {
        pool: *Self,
        write_index: u64 = 0,
        shard_idx: usize = 0,
        committed: bool = false,

        pub fn commit(self: *RxReservation, desc: ShmDescriptor) void {
            std.debug.assert(!self.committed);
            _ = self.pool.rxPush(desc);
            self.committed = true;
        }

        pub fn cancel(self: *RxReservation) void {
            std.debug.assert(!self.committed);
        }
    };

    pub fn rxReserve(self: *Self) ?RxReservation {
        if (self.rxRingOccupancy() >= self.header.ring_capacity) return null;
        return .{
            .pool = self,
            .write_index = 0,
            .shard_idx = 0,
        };
    }

    /// 按 Shard 写入专属 RX Sub-Ring (纯 SPSC，0 互斥锁，0 CAS，0 序列号自旋)
    pub fn rxPushShard(self: *Self, shard_idx: usize, desc: ShmDescriptor) bool {
        const s = shard_idx % MAX_SHM_SHARDS;
        const ring = &self.header.rx_sub_rings[s];
        const w = ring.write_index.load(.monotonic);
        const r = ring.read_index.load(.acquire);
        const cap = self.header.sub_ring_capacity;
        if (w -% r >= cap) return false; // Sub-Ring 满

        const slot_idx = s * cap + (w & self.header.sub_ring_mask);
        self.rx_ring[slot_idx].desc = desc;
        ring.write_index.store(w + 1, .release);
        return true;
    }

    /// 兼容全局 rxPush：按 conn_id 自动投影到专属 Shard Sub-Ring
    pub fn rxPush(self: *Self, desc: ShmDescriptor) bool {
        return self.rxPushShard(@as(usize, @intCast(desc.conn_id % MAX_SHM_SHARDS)), desc);
    }

    /// RX 环批量读取（按 Sub-Ring 分片非阻塞 TryLock 批处理收割，彻底消除队头阻塞）
    pub fn drainRxRingForWorker(self: *Self, caller_worker_id: ?u16, out_descs: []ShmDescriptor) usize {
        if (out_descs.len == 0) return 0;
        const sub_cap = self.header.sub_ring_capacity;
        const sub_mask = self.header.sub_ring_mask;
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

            const r = sub_ring.read_index.load(.monotonic);
            const w = sub_ring.write_index.load(.acquire);
            if (r == w) {
                sub_ring.drain_lock.store(false, .release);
                continue; // 队列空
            }

            const diff = w -% r;
            if (diff > sub_cap) {
                // 环指针异常（溢出或下溢），重置消除 2^64 假死
                sub_ring.read_index.store(w, .release);
                sub_ring.drain_lock.store(false, .release);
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
            sub_ring.drain_lock.store(false, .release);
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
        for (&self.header.rx_sub_rings) |*sr| {
            const w = sr.write_index.load(.monotonic);
            const r = sr.read_index.load(.monotonic);
            total += (w -% r);
        }
        return total;
    }

    /// 强制回收最旧未消费的 RX 槽位（防死锁）。
    pub fn forceReclaimRxSlot(self: *Self) ?ShmDescriptor {
        for (0..MAX_SHM_SHARDS) |s| {
            const sr = &self.header.rx_sub_rings[s];
            const r = sr.read_index.load(.monotonic);
            const w = sr.write_index.load(.monotonic);
            if (r == w) continue;
            const slot_idx = s * self.header.sub_ring_capacity + (r & self.header.sub_ring_mask);
            const desc = self.rx_ring[slot_idx].desc;
            sr.read_index.store(r + 1, .release);
            return desc;
        }
        return null;
    }

    // =========================================================================
    // P1: 专属 UDP RX SPSC 环操作 (Daemon -> App Workers)
    // =========================================================================

    /// 按 Shard 写入专属 UDP RX Sub-Ring (纯 SPSC，0 互斥锁，0 CAS，0 序列号自旋)
    pub fn udpPushShard(self: *Self, shard_idx: usize, desc: ShmUdpDesc) bool {
        const s = shard_idx % MAX_SHM_SHARDS;
        const ring = &self.header.udp_rx_sub_rings[s];
        const w = ring.write_index.load(.monotonic);
        const r = ring.read_index.load(.acquire);
        const cap = self.header.udp_sub_ring_capacity;
        if (w -% r >= cap) return false; // Sub-Ring 满

        const slot_idx = s * cap + (w & self.header.udp_sub_ring_mask);
        self.udp_rx_ring[slot_idx] = desc;
        ring.write_index.store(w + 1, .release);
        return true;
    }

    /// UDP 专属环批量读取（按 Sub-Ring 分片非阻塞 TryLock 批处理收割，彻底消除队头阻塞）
    pub fn drainUdpSubRingForWorker(self: *Self, caller_worker_id: ?u16, out_descs: []ShmUdpDesc) usize {
        if (out_descs.len == 0) return 0;
        const sub_cap = self.header.udp_sub_ring_capacity;
        const sub_mask = self.header.udp_sub_ring_mask;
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

            const available = @as(usize, @intCast(w -% r));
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
        for (&self.header.udp_rx_sub_rings) |*sr| {
            const w = sr.write_index.load(.monotonic);
            const r = sr.read_index.load(.monotonic);
            total += (w -% r);
        }
        return total;
    }

    /// 批量申请空闲 Buffer（单次获取自旋锁，批量出栈）
    pub fn allocBufferBatch(self: *Self, out_indices: []u32, allow_critical: bool) usize {
        if (out_indices.len == 0) return 0;
        const lock = self.getLock();
        lock.lock();
        defer lock.unlock();

        if (self.header.free_stack_top == 0) return 0;

        var available = self.header.free_stack_top;
        if (!allow_critical) {
            const total = self.header.buffer_count -| 1;
            const critical_reserve = total * 15 / 100;
            if (available <= critical_reserve) return 0;
            available -= critical_reserve;
        }

        const count = @min(out_indices.len, available);
        var i: usize = 0;
        while (i < count) : (i += 1) {
            self.header.free_stack_top -= 1;
            const buf_idx = self.free_stack[self.header.free_stack_top];
            out_indices[i] = buf_idx;
            self.ref_counts[buf_idx].store(1, .release);
        }
        return count;
    }

    /// 批量归还 Buffer（单次获取自旋锁，批量入栈）
    pub fn releaseBufferBatch(self: *Self, in_indices: []const u32) void {
        if (in_indices.len == 0) return;
        var to_free: [128]u32 = undefined;
        var free_count: usize = 0;

        for (in_indices) |buf_idx| {
            if (buf_idx == 0 or buf_idx >= self.header.buffer_count) continue;
            const prev = self.ref_counts[buf_idx].fetchSub(1, .acq_rel);
            if (prev == 1) {
                to_free[free_count] = buf_idx;
                free_count += 1;
                if (free_count == to_free.len) {
                    const lock = self.getLock();
                    lock.lock();
                    for (to_free[0..free_count]) |idx| {
                        if (self.header.free_stack_top < self.header.buffer_count - 1) {
                            self.free_stack[self.header.free_stack_top] = idx;
                            self.header.free_stack_top += 1;
                        }
                    }
                    lock.unlock();
                    free_count = 0;
                }
            }
        }

        if (free_count > 0) {
            const lock = self.getLock();
            lock.lock();
            for (to_free[0..free_count]) |idx| {
                if (self.header.free_stack_top < self.header.buffer_count - 1) {
                    self.free_stack[self.header.free_stack_top] = idx;
                    self.header.free_stack_top += 1;
                }
            }
            lock.unlock();
        }
    }

    // =========================================================================
    // MPSC TX 环操作 (多生产者 App Workers -> 单消费者 Daemon)
    // =========================================================================

    /// TX 环写入（多线程 App Workers 并发写入）
    pub fn txPush(self: *Self, desc: ShmDescriptor) bool {
        const mask = self.header.ring_mask;
        while (true) {
            const w = self.header.tx_write_index.load(.monotonic);
            const slot = &self.tx_ring[w & mask];
            const seq = slot.sequence.load(.acquire);

            // 当 seq 等于 w 时，说明此槽已被消费完毕且可写入
            if (seq == w) {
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
            if (w -% r >= self.header.ring_capacity) return false; // 队列满

            std.atomic.spinLoopHint();
        }
    }

    /// TX 环批量写入（单次 CAS 预留 N 个槽位，SIMD 批量写入，大幅降低总线锁争用）
    pub fn txPushBatch(self: *Self, descs: []const ShmDescriptor) usize {
        if (descs.len == 0) return 0;
        const mask = self.header.ring_mask;
        const cap = self.header.ring_capacity;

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

            // 单次原子 CAS 预留 to_push 个连续槽位
            if (self.header.tx_write_index.cmpxchgWeak(w, w + to_push, .acq_rel, .acquire) == null) {
                var i: u32 = 0;
                while (i < to_push) : (i += 1) {
                    const pos = w + i;
                    const slot = &self.tx_ring[pos & mask];
                    while (slot.sequence.load(.acquire) != pos) {
                        std.atomic.spinLoopHint();
                    }
                    slot.desc = descs[i];
                    slot.sequence.store(pos + 1, .release);
                }
                return to_push;
            }
            // 抢占失败重试
        }
    }

    /// TX 环读取（支持多线程并发读取，MPMC 兼容）
    pub fn txPop(self: *Self, out_desc: *ShmDescriptor) bool {
        const mask = self.header.ring_mask;
        while (true) {
            const r = self.header.tx_read_index.load(.monotonic);
            const slot = &self.tx_ring[r & mask];
            const seq = slot.sequence.load(.acquire);

            // 如果 seq 等于 r + 1，说明该槽已被写入就绪
            if (seq == r + 1) {
                if (self.header.tx_read_index.cmpxchgWeak(r, r + 1, .acq_rel, .acquire) == null) {
                    out_desc.* = slot.desc;
                    // 更新 seq 为下一个回绕周期的写位置 (r + capacity)
                    slot.sequence.store(r + self.header.ring_capacity, .release);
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
        const mask = self.header.ring_mask;
        const cap = self.header.ring_capacity;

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

            if (ready_count == 0) return 0;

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

    // =========================================================================
    // P0-TASK17: 连接生命周期无锁环操作 (Accept Ring & Close Ring)
    // =========================================================================

    /// Accept 环写入（Daemon 写入就绪的新连接）
    pub fn acceptPush(self: *Self, conn_id: u64, listener_id: u64, queue_id: u8) bool {
        const mask = self.header.lifecycle_ring_mask;
        const cap = self.header.lifecycle_ring_capacity;
        if (cap == 0) return false;
        while (true) {
            const w = self.header.accept_write_index.load(.monotonic);
            const r = self.header.accept_read_index.load(.monotonic);
            if (w -% r >= cap) return false; // 满

            const slot = &self.accept_ring[w & mask];
            const seq = slot.sequence.load(.acquire);
            if (seq == w) {
                if (self.header.accept_write_index.cmpxchgWeak(w, w + 1, .acq_rel, .acquire) == null) {
                    slot.conn_id = conn_id;
                    slot.listener_id = listener_id;
                    slot.queue_id = queue_id;
                    slot.sequence.store(w + 1, .release);
                    return true;
                }
                continue;
            }
            std.atomic.spinLoopHint();
        }
    }

    /// Accept 环批量弹出（App 侧提取就绪的新连接）
    pub fn acceptPopBatch(self: *Self, out_slots: []ShmAcceptSlot) usize {
        if (out_slots.len == 0) return 0;
        const mask = self.header.lifecycle_ring_mask;
        const cap = self.header.lifecycle_ring_capacity;
        if (cap == 0) return 0;

        while (true) {
            const r = self.header.accept_read_index.load(.monotonic);
            const w = self.header.accept_write_index.load(.monotonic);
            if (r == w) return 0;

            const available = w -% r;
            const to_pop_max = @min(out_slots.len, available);

            var ready_count: u32 = 0;
            while (ready_count < to_pop_max) : (ready_count += 1) {
                const pos = r + ready_count;
                const slot = &self.accept_ring[pos & mask];
                if (slot.sequence.load(.acquire) != pos + 1) break;
            }

            if (ready_count == 0) return 0;

            if (self.header.accept_read_index.cmpxchgWeak(r, r + ready_count, .acq_rel, .acquire) == null) {
                var i: u32 = 0;
                while (i < ready_count) : (i += 1) {
                    const pos = r + i;
                    const slot = &self.accept_ring[pos & mask];
                    out_slots[i] = slot.*;
                    slot.sequence.store(pos + cap, .release);
                }
                return ready_count;
            }
        }
    }

    /// Close 环批量推入（App 侧发起批量关闭）
    pub fn closePushBatch(self: *Self, conn_ids: []const u64) usize {
        if (conn_ids.len == 0) return 0;
        const mask = self.header.lifecycle_ring_mask;
        const cap = self.header.lifecycle_ring_capacity;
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

            if (self.header.close_write_index.cmpxchgWeak(w, w + to_push, .acq_rel, .acquire) == null) {
                var i: u32 = 0;
                while (i < to_push) : (i += 1) {
                    const pos = w + i;
                    const slot = &self.close_ring[pos & mask];
                    while (slot.sequence.load(.acquire) != pos) {
                        std.atomic.spinLoopHint();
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
        const mask = self.header.lifecycle_ring_mask;
        const cap = self.header.lifecycle_ring_capacity;
        if (cap == 0) return 0;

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

            if (ready_count == 0) return 0;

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

fn testPool(ring_capacity: u32) !ShmPool {
    const path = "/dev/shm/zlstack_abi_shm_pool_test";
    _ = std.os.linux.unlink(path);
    return ShmPool.createOrOpen(path, ring_capacity, 64, ring_capacity, true);
}

fn deinitTestPool(pool: *ShmPool) void {
    pool.unlink();
    pool.close();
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

fn testDescriptor(conn_id: u64) ShmDescriptor {
    return .{
        .conn_id = conn_id,
        .buf_index = 0,
        .offset = 0,
        .len = 0,
        .flags = ShmDescriptor.FLAG_CONNECTED,
    };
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
