//! 共享内存池 ABI 类型、常量与枚举定义。
// 自 shm_pool.zig 原样迁出；字段名/顺序/类型/对齐/默认值、
// 常量取值与布局哈希折叠顺序均保持不变。

const std = @import("std");
const contract = @import("contract_generated.zig");
const ipc = @import("ipc.zig");
const ShmDescriptor = ipc.ShmDescriptor;

/// 借出空闲栈空的哨兵值（模块级导出，供 daemon/app 跨进程引用）。
pub const INVALID_CHUNK_U32: u32 = std.math.maxInt(u32);
pub const INVALID_LENT_CHUNK: u64 = std.math.maxInt(u64);
/// 队列中的插槽结构，使用 sequence 序列号防止 ABA/覆盖冲突 (Disruptor 模式)
pub const ShmSlot = extern struct {
    sequence: std.atomic.Value(u64) align(64),
    desc: ShmDescriptor,
};

/// 子环数量的硬上限（ABI 契约上限）。实际池使用数量由
/// `ShmPoolHeader.shard_count` 决定，必须是 2 的幂且位于 1..=MAX_SHM_SHARDS。
pub const MAX_SHM_SHARDS: usize = contract.defaults.max_shm_shards;
/// 未显式指定 shard_count 的旧 createOrOpen 调用使用的兼容默认值。
pub const DEFAULT_SHM_SHARDS: usize = 4;

pub const ShmSubRing = extern struct {
    write_index: std.atomic.Value(u64) align(64),
    read_index: std.atomic.Value(u64) align(64),
    drain_lock: std.atomic.Value(bool) align(64),
    push_lock: std.atomic.Value(bool) align(64),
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
pub const DEFAULT_UDP_SUB_RING_CAPACITY: u32 = contract.defaults.udp_sub_ring_capacity;

/// 共享内存池魔数与头部版本。单一真相源：contract manifest。
pub const POOL_MAGIC: u32 = contract.magic.shm_pool;
pub const HEADER_VERSION: u32 = contract.shm_pool_header_version;

/// v7 睡眠提示槽：每个 app worker 独占一条 cacheline 的 0/1 占位。
/// 写侧（app worker）在睡眠/唤醒边沿对自身槽位 store(.seq_cst)，
/// 不触碰共享 flags 行、也不做 app_sleeping_count 的 locked RMW；
/// 读侧（daemon 投递路径）按 worker 读取对应槽位判定是否需要 eventfd。
pub const ShmSleepSlot = extern struct {
    sleeping: std.atomic.Value(u32) align(64),
    _pad: [60]u8 = [_]u8{0} ** 60,
};
comptime {
    if (@sizeOf(ShmSleepSlot) != 64) @compileError("ShmSleepSlot size must be exactly 64 bytes");
    if (@alignOf(ShmSleepSlot) != 64) @compileError("ShmSleepSlot alignment must be 64 bytes");
}
/// 0..MAX_SLEEP_WORK_SLOTS-1 为 per-worker 槽位；末尾为 legacy 无 worker_id
/// API 的全局兼容槽位。
pub const MAX_SLEEP_WORK_SLOTS: usize = MAX_SHM_SHARDS;
pub const SHM_SLEEP_GLOBAL_SLOT: usize = MAX_SLEEP_WORK_SLOTS;
pub const SHM_SLEEP_SLOT_COUNT: usize = MAX_SLEEP_WORK_SLOTS + 1;

/// 共享内存池的头部元数据 (映射在 HugePage 起始处)
pub const ShmPoolHeader = extern struct {
    magic: u32 = POOL_MAGIC, // "ZLSP"
    version: u32 = HEADER_VERSION,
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

    /// need_wakeup 双端状态字（P1-PERF 2026-09-08）。
    /// 共享内存头中跨进程可见的原子标志，消除高吞吐下每次投递数据都
    /// write(eventfd) 的内核调用。v7 起 app 睡眠状态迁至头部末尾独立
    /// cacheline 的 app_sleep_slots；本字段保留 TX pending / daemon 睡眠 /
    /// 能力协商兼容位，热路径不再承担 per-worker 睡眠 RMW。
    /// zlcore 并不维护本地副本，而是直接 import 本类型
    /// （zlcore `pub const ShmPoolHeader = zabi.shm_pool.ShmPoolHeader;`），
    /// 故布局唯一真相源即此处，跨仓天然一致，无需手工同步。
    flags: std.atomic.Value(u32) align(64),
    /// v6 睡眠 worker 计数（append-only 兼容字段，v7 起 deprecated）。
    /// 保持既有偏移不变；v7 后 app 睡眠边沿不再 fetchAdd/fetchSub 本计数，
    /// 改由 app_sleep_slots 的 per-worker 独立槽位判定。
    app_sleeping_count: std.atomic.Value(u32) align(64),

    // 历史任务15 2026-09-09: 直接 UMEM 借出（Direct UMEM Chunk Lending）。
    // daemon 把一小批 UMEM chunk 借给 app：app 直接写入共享 UMEM 映射，
    // 通过 FLAG_LENT TX 描述符返回，daemon 零拷贝提交到 NIC。
    // 借出块用 Treiber 栈管理（append-only ABI，追加在头部末尾）：
    //   lend_free_head: 空闲借出 chunk 栈顶，(tag:u32, chunk:u32) 打包；
    //                    chunk = INVALID_CHUNK_U32 表示栈空，tag 为防 ABA 版本号
    //   lend_chunk_base / lend_chunk_count: 借出区在 UMEM 中的 chunk 范围
    //   栈 next 链接存于 SHM 内 lend_stack 区（每 chunk 一个 u32 槽位）
    lend_free_head: std.atomic.Value(u64) align(64),
    lend_chunk_base: u64 align(64),
    lend_chunk_count: u32,
    /// UMEM chunk 大小（4KB），app 侧据此计算写入地址
    umem_chunk_size: u32,
    /// UMEM 映射的字节大小（app 校验不越界）
    umem_size: u64 align(64),

    /// 多硬件队列独立借出池几何 (Per-Queue UMEM Lend Geometries)（历史任务 16）
    lend_queues: [MAX_AF_XDP_QUEUES]LendQueueGeometry align(64),
    lend_queue_count: u32,

    /// 连接关闭无锁环；accept 已统一走 AppControlShm（历史任务 17）。
    /// 已移除的旧 SHM accept 环保留的存储。始终为 0；
    /// 新连接仅通过 AppControlShm 投递。
    accept_write_index: std.atomic.Value(u64) align(64),
    accept_read_index: std.atomic.Value(u64) align(64),
    close_write_index: std.atomic.Value(u64) align(64),
    close_read_index: std.atomic.Value(u64) align(64),
    lifecycle_ring_capacity: u32 align(64),
    lifecycle_ring_mask: u32,

    /// v6 动态子环表几何：子环控制块不再内嵌固定长度数组，
    /// 而是按本字段指定的数量（2 的幂，1..=MAX_SHM_SHARDS）紧随头部
    /// 在独立 registry/region 中分配，支持 8/16 个 App worker 独立队列。
    /// 每个 App shard i 拥有专属 RX 与 UDP sub-ring i。
    shard_count: u32 align(64),
    sub_ring_capacity: u32 align(64),
    sub_ring_mask: u32,

    /// P1 专属 UDP SPSC Sub-Rings 容量 (Daemon Shard i -> App UDP)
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

    /// 池布局指纹（append-only ABI）。creator 初始化时写入，（P0-ABI-2026-10）
    /// opener 不匹配即拒绝映射——旧版/新版二进制对关键几何常量
    /// （分片数/环容量/entry 布局）的漂移在此 fail-closed，消灭静默错位。
    /// 计算见 computeLayoutHash；开源 1.0 正式废弃零 hash 旧池兼容分支，
    /// opener 必须匹配有效 layout_hash 杜绝跨版本静默错位。
    layout_hash: u64 align(64),
    /// alloc_lock 持锁者身份（encodeLockHolder(pid, seq)；（P1-ABI-2026-10）
    /// 锁空闲时为 0）。supervisor 可据此判别持锁进程是否存活，定向救援。
    alloc_lock_holder: std.atomic.Value(u64) align(64),
    /// TX 批量预留者 pid（0=无在途批量预留）。生产者 CAS 预留（P1-ABI-2026-10）
    /// N 槽前置本进程 pid，逐槽发布后清零；崩溃留下的“已 claim 未发布”死槽
    /// 由任意观察到停滞且确认 claimant 已死的进程惰性定稿（见 repairTxBatchClaimant）。
    tx_batch_claimant: std.atomic.Value(u64) align(64),
    /// P1-ABI-2026-10 F1: Close 批量预留者 pid（与 tx_batch_claimant 同构）。
    /// Close 环同为 App 生产 / Daemon 消费，closePushBatch 用与 txPushBatch
    /// 完全相同的“CAS 批量预留 → 逐槽发布”模式；若生产者进程在预留中途死亡，
    /// Daemon 消费端会永久冻结（见 repairCloseBatchClaimant）。独立 cache line
    /// 避免与 TX claimant 伪共享（FIN 洪峰下 close 批量预留较频繁）。
    close_batch_claimant: std.atomic.Value(u64) align(64),
    /// 显式尾部对齐垫：头部固定 64 字节倍数，后续 append-only 字段从整行开始
    _hdr_pad: [56]u8 = [_]u8{0} ** 56,

    /// v7 睡眠提示槽（append-only ABI，追加于头部末尾）。
    /// 每项独占 64B cacheline：索引 0..MAX_SLEEP_WORK_SLOTS-1 对应 app worker i，
    /// 末尾 SHM_SLEEP_GLOBAL_SLOT 为无 worker_id 的兼容全局槽。写侧只写自身槽，
    /// 无 fetchOr/fetchAnd locked RMW，也不再写 legacy flags 睡眠位与
    /// app_sleeping_count。
    app_sleep_slots: [SHM_SLEEP_SLOT_COUNT]ShmSleepSlot,
};

/// 取睡眠提示槽：有合法 worker_id 时取对应 per-worker 槽，否则取全局槽。
pub fn appSleepSlot(header: *ShmPoolHeader, worker_id: ?u16) *ShmSleepSlot {
    if (worker_id) |wid| {
        const idx: usize = wid;
        if (idx < MAX_SLEEP_WORK_SLOTS) return &header.app_sleep_slots[idx];
    }
    return &header.app_sleep_slots[SHM_SLEEP_GLOBAL_SLOT];
}

/// 任一 app worker（或无 worker_id 的全局槽）是否处于睡眠。
/// worker_count 为 0 或越界时按全部槽位扫描（保守判定：睡眠即唤醒）。
pub fn appSleepingAny(header: *const ShmPoolHeader, worker_count: usize) bool {
    if (header.app_sleep_slots[SHM_SLEEP_GLOBAL_SLOT].sleeping.load(.seq_cst) != 0) return true;
    var count = worker_count;
    if (count == 0 or count > MAX_SLEEP_WORK_SLOTS) count = MAX_SLEEP_WORK_SLOTS;
    var i: usize = 0;
    while (i < count) : (i += 1) {
        if (header.app_sleep_slots[i].sleeping.load(.seq_cst) != 0) return true;
    }
    return false;
}

/// 指定 worker（或全局槽）是否处于睡眠。
pub fn appSleepingFor(header: *const ShmPoolHeader, worker_index: usize) bool {
    if (header.app_sleep_slots[SHM_SLEEP_GLOBAL_SLOT].sleeping.load(.seq_cst) != 0) return true;
    if (worker_index >= MAX_SLEEP_WORK_SLOTS) return appSleepingAny(header, 0);
    return header.app_sleep_slots[worker_index].sleeping.load(.seq_cst) != 0;
}

pub const LIFECYCLE_RING_CAPACITY: u32 = contract.defaults.lifecycle_ring_capacity;

pub const ShmCloseSlot = extern struct {
    sequence: std.atomic.Value(u64) align(64),
    conn_id: u64,
    _pad: [56]u8 = [_]u8{0} ** 56,
};

pub const MAX_AF_XDP_QUEUES: usize = contract.defaults.max_af_xdp_queues;
pub const MAX_LEND_STACK_PER_QUEUE: usize = contract.defaults.max_lend_stack_per_queue;

pub const LendQueueGeometry = extern struct {
    chunk_base: u64,
    chunk_count: u32,
    /// Phase 8 / Task 12.3: 借出池空闲块计数（原 _pad 复用，extern 布局不变）。
    /// acquire 成功 fetchSub、return 成功 fetchAdd——app/daemon 双端通过同一
    /// 共享 header 字段原子操作，天然无漂移。Lend Arbiter 采样此值做水位判定。
    free_count: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    free_head: std.atomic.Value(u64),
    epoch: std.atomic.Value(u64) = std.atomic.Value(u64).init(1),
    duplicate_returns: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    cross_gen_returns: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    unknown_queue_returns: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    out_of_bounds_chunks: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    late_cq_completions: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    cycles_detected: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
};

/// 双端 need_wakeup 标志位（P1-PERF 2026-09-08）。
pub const SHM_FLAG_APP_SLEEPING: u32 = 1 << 0;
pub const SHM_FLAG_DAEMON_SLEEPING: u32 = 1 << 1;
pub const ShmWakeFlags = struct {
    pub const APP_SLEEPING: u32 = SHM_FLAG_APP_SLEEPING;
    pub const DAEMON_SLEEPING: u32 = SHM_FLAG_DAEMON_SLEEPING;
    pub const APP_WORKER_SLEEPING_SHIFT: u5 = 2;
    pub const MAX_SLEEP_WORKERS: usize = MAX_SHM_SHARDS;
    pub const APP_WORKER_SLEEPING_MASK: u32 =
        ((@as(u32, 1) << @intCast(MAX_SLEEP_WORKERS)) - 1) << APP_WORKER_SLEEPING_SHIFT;
    pub const APP_TX_PENDING: u32 = 1 << 18;
    pub const DAEMON_WAKE_AWARE: u32 = 1 << 19;

    pub fn appWorkerSleepingBit(worker_index: usize) ?u32 {
        if (worker_index >= MAX_SLEEP_WORKERS) return null;
        const shift: u5 = @intCast(@as(usize, APP_WORKER_SLEEPING_SHIFT) + worker_index);
        return @as(u32, 1) << shift;
    }
};
/// 池布局指纹（FNV-1a 64）（P0-ABI-2026-10）。
/// 折叠所有跨进程几何常量与关键类型布局；任何影响共享内存布局的
/// 改动（含刻意 bump）必须同步 bump POOL_LAYOUT_VERSION。
/// creator 写入 header.layout_hash；opener 拒绝任何不匹配值（含已废弃的零 hash）。
// 版本 3 增加按借用生成的保护，防止陈旧描述符归还。
pub const POOL_LAYOUT_VERSION: u64 = contract.pool_layout_version;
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

/// §12.70: 锁持有者/claimant 仅记录本进程 pid，首次读取后缓存——glibc
/// 2.25+ getpid() 已取消用户态缓存，每次调用都是一次 syscall（c200 实测
/// 每次 shm 分配加锁的 holder 写入触发 ~9.3k/s getpid syscall）。
/// 运行期服务在启动后不 fork；fork 仅出现在测试辅助路径，子进程若
/// 首次使用前已由父进程缓存则会继承父 pid（仅影响崩溃诊断身份）。
/// 进程 pid 缓存容器（容器级单例；本文件顶层 var 棘轮上限为 0）。
const LockHolderPidCache = struct {
    var value: std.atomic.Value(i32) = std.atomic.Value(i32).init(0);
};

pub inline fn lockHolderPid() i32 {
    const cached = LockHolderPidCache.value.load(.monotonic);
    if (cached != 0) return cached;
    const pid: i32 = @intCast(std.os.linux.getpid());
    LockHolderPidCache.value.store(pid, .monotonic);
    return pid;
}
