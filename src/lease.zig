//! zlstack-abi/src/lease.zig
//! 跨模块租约 (Lease ID) 规范、零拷贝缓冲区切片与租约生命周期跟踪表

const std = @import("std");
const swallowed = @import("swallowed.zig");

/// 无效租约哨兵值
pub const INVALID_LEASE_ID: u64 = 0;

/// 租约标志位定义
pub const BufFlags = struct {
    pub const FIN: u32 = 1 << 0;
    pub const RST: u32 = 1 << 1;
    pub const LENT_UMEM: u32 = 1 << 2; // 直写硬件 UMEM 借出块
    pub const PUSH_NOW: u32 = 1 << 3; // 立即刷新发包 (NODELAY)
};

/// 64 位全局租约 ID (Lease ID) 编码与解码
///   bits 48-63: generation (15 bits + 高位保护) — 槽位每次借出自增，归还时
///               校验一致，消灭“晚到的重复归还在槽位复用后误消费新租约”的 ABA
///   bits 32-47: worker_id  (16 bits；SDK 端复用为 0xFFFF 未跟踪哨兵)
///   bits  0-31: slot_index (32 bits)
pub const LeaseId = struct {
    pub const GEN_SHIFT: u6 = 48;
    pub const WORKER_SHIFT: u6 = 32;
    pub const SLOT_MASK: u64 = 0xFFFFFFFF;

    pub inline fn encode(generation: u16, worker_id: u16, slot_index: u32) u64 {
        const s = @as(u64, generation) << GEN_SHIFT;
        const w = @as(u64, worker_id) << WORKER_SHIFT;
        const idx = @as(u64, slot_index) & SLOT_MASK;
        const id = s | w | idx;
        // 保证非 0（若是 slot 0 且 worker/generation 均为 0，置保留最高位保护）
        return if (id == 0) (@as(u64, 1) << 63) else id;
    }

    pub inline fn getGeneration(id: u64) u16 {
        return @intCast((id >> GEN_SHIFT) & 0x7FFF); // 掩去最高位保护 bit
    }

    pub inline fn getWorkerId(id: u64) u16 {
        return @intCast((id >> WORKER_SHIFT) & 0xFFFF);
    }

    pub inline fn getSlotIndex(id: u64) u32 {
        return @intCast(id & SLOT_MASK);
    }

    pub inline fn isValid(id: u64) bool {
        return id != INVALID_LEASE_ID;
    }
};

/// 零拷贝缓冲区切片描述符（严格 32 字节对齐，C-ABI 兼容）
pub const ZlstackBuf = extern struct {
    ptr: ?*anyopaque, // 指向有效载荷物理/虚拟内存首地址
    len: u32, // 载荷实际有效字节数
    capacity: u32, // 槽位最大物理容量 (通常 2048 或 4096)
    lease_id: u64, // 协议栈全局唯一租约 ID
    flags: u32, // 控制与事件标志位 (BufFlags)
    reserved: u32 = 0, // 64 位对齐填充

    pub fn initEmpty() ZlstackBuf {
        return .{
            .ptr = null,
            .len = 0,
            .capacity = 0,
            .lease_id = INVALID_LEASE_ID,
            .flags = 0,
            .reserved = 0,
        };
    }
};

comptime {
    if (@sizeOf(ZlstackBuf) != 32) @compileError("ZlstackBuf must be exactly 32 bytes");
}

/// 租约状态机
pub const LeaseState = enum(u8) {
    free = 0,
    lent_rx = 1,
    lent_tx = 2,
};

/// 单条租约生命周期元数据（严格 32 字节对齐）
pub const LeaseEntry = extern struct {
    conn_id: u64,
    borrowed_pid: i32,
    state: u8,
    pad0: [3]u8 = [_]u8{0} ** 3,
    borrowed_timestamp_ns: i64,
    /// 兼作 generation 存储：本槽位历史借出代数（u16 截断），归还路径不清零，
    /// 下次借出 +1；lease_id 内嵌该值供归还时校验，消灭槽位复用 ABA。
    reserved: u64 = 0,
};

comptime {
    if (@sizeOf(LeaseEntry) != 32) @compileError("LeaseEntry must be exactly 32 bytes");
}

/// 进程内短临界区自旋锁（Zig 0.16 的 std.Io.Mutex 需要 Io 上下文，对
/// 纳秒级临界区过重；std.Thread.Mutex 已不存在）。
const SlotMutex = struct {
    // state 强制 align(64)：使每个分片锁独占一条缓存行，消除相邻分片锁的
    // false sharing（不同 worker 命中相邻片时不再互相抖动同一 line）。
    state: std.atomic.Value(bool) align(64) = std.atomic.Value(bool).init(false),
    _cache_pad: [63]u8 = [_]u8{0} ** 63,

    fn lock(self: *SlotMutex) void {
        var spins: usize = 0;
        while (true) {
            if (!self.state.load(.monotonic)) {
                if (self.state.cmpxchgWeak(false, true, .acquire, .monotonic) == null) return;
            }
            if (spins < 1024) {
                spins += 1;
                std.atomic.spinLoopHint();
            } else {
                std.Thread.yield() catch {
                    swallowed.note(.thread_yield);
                };
                spins = 0;
            }
        }
    }

    fn unlock(self: *SlotMutex) void {
        self.state.store(false, .release);
    }
};

comptime {
    // 分片锁必须独占一条缓存行（64B），否则 [SHARDS]guards 相邻片仍共享 line，
    // t7 的 false-sharing 修复失效。
    if (@sizeOf(SlotMutex) != 64) @compileError("SlotMutex must occupy exactly one 64B cache line");
}

/// 租约跟踪表（用于在协议栈或 SDK 端跟踪活跃租约，支持超时熔断与孤儿回收）
///
/// 线程安全（P2 修复，台账 F08 最小落地）：此前 markBorrowed 的
/// “读 state → 写 entry”非原子，多线程并发借出同一 slot 存在 TOCTOU 双借出。
/// 现所有变更路径（borrow/return/reclaim）在同一把进程内互斥锁下完成状态
/// 检查与 entry 写入；active_count 保留原子读（供无锁监控）。
/// 注意：本结构是进程内表（非 SHM 线格式），跨进程唯一终结者协议仍由
/// 台账 F08 的 daemon/app 所有权设计裁决。
pub const LeaseTracker = struct {
    const MAX_LEASES: usize = 65536;
    /// 分片锁：单锁会把每收发的 borrow/return 全部串行化，是高并发伸缩性硬伤。
    /// 按槽位连续分块切 256 片（每片 256 槽），不同 worker/slot 落在不同片可并行；
    /// 同一槽的所有操作恒落同一片，保持 TOCTOU 互斥。仅进程内，不影响 ABI 布局。
    const SHARDS: usize = 256;
    const SLOTS_PER_SHARD: usize = MAX_LEASES / SHARDS;
    guards: [SHARDS]SlotMutex = [_]SlotMutex{.{}} ** SHARDS,
    /// 每片在用租约计数（在对应片锁内维护）：reclaim/timeout 扫描前先查此值，
    /// 空片直接跳过整段 256 槽线性扫描——租约稀疏时把 O(MAX_LEASES) 降为
    /// O(非空片数)；读取仅在持锁后进行，无锁下不访问，故无需原子。
    shard_live: [SHARDS]u32 = [_]u32{0} ** SHARDS,
    entries: [MAX_LEASES]LeaseEntry = [_]LeaseEntry{.{
        .conn_id = 0,
        .borrowed_pid = 0,
        .state = @intFromEnum(LeaseState.free),
        .pad0 = [_]u8{0} ** 3,
        .borrowed_timestamp_ns = 0,
        .reserved = 0,
    }} ** MAX_LEASES,
    active_count: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),

    pub fn init() LeaseTracker {
        return .{};
    }

    /// 借出注册（并发安全：同一 slot 恰好一个借出者成功）。
    /// 成功返回本代 generation（1 起，每次复用槽位 +1），供调用方编入
    /// lease_id；失败返回 null。
    pub fn markBorrowed(
        self: *LeaseTracker,
        slot_index: u32,
        conn_id: u64,
        pid: i32,
        state: LeaseState,
        now_ns: i64,
    ) ?u16 {
        if (slot_index >= MAX_LEASES) return null;
        const s = slot_index / SLOTS_PER_SHARD;
        const g = &self.guards[s];
        g.lock();
        defer g.unlock();
        const entry = &self.entries[slot_index];
        if (entry.state != @intFromEnum(LeaseState.free)) return null;

        // generation 限制在 15 位（bit63 为 lease_id==0 保护位，getGeneration 会掩掉）
        const gen: u16 = (@as(u16, @truncate(entry.reserved +% 1))) & 0x7FFF;
        entry.conn_id = conn_id;
        entry.borrowed_pid = pid;
        entry.borrowed_timestamp_ns = now_ns;
        entry.state = @intFromEnum(state);
        entry.reserved = gen;
        self.shard_live[s] += 1;
        _ = self.active_count.fetchAdd(1, .monotonic);
        return gen;
    }

    /// 归还注销（与 reclaim 并发时恰好一个成功，count 不会双减）
    /// 注意：保留 entry.reserved（generation 历史）供下次借出自增。
    ///
    /// P2-ABI-2026-10 语义收口：本函数为**强制释放**——不校验 generation 与
    /// conn 归属，会释放槽位上“当前存在的任意租约”。仅适用于调用方确定独占
    /// 槽位的拆除/回收路径（进程退出、reaper 清理自有 PID）。数据面收发提交路径
    /// 必须使用 generation/ownership 安全的 markReturnedG / markReturnedFor，以消灭
    /// 槽位复用后旧 lease 迟到归还误消费新租约的 ABA。经跨仓审查，除单测拆除外
    /// 无生产调用点使用本弱语义，故保留以维持 SDK API 稳定。
    pub fn markReturned(self: *LeaseTracker, slot_index: u32) bool {
        if (slot_index >= MAX_LEASES) return false;
        const s = slot_index / SLOTS_PER_SHARD;
        const g = &self.guards[s];
        g.lock();
        defer g.unlock();
        const entry = &self.entries[slot_index];
        if (entry.state == @intFromEnum(LeaseState.free)) return false;

        entry.state = @intFromEnum(LeaseState.free);
        entry.conn_id = 0;
        entry.borrowed_pid = 0;
        entry.borrowed_timestamp_ns = 0;
        self.shard_live[s] -= 1;
        _ = self.active_count.fetchSub(1, .monotonic);
        return true;
    }

    /// 代次校验归还：仅当槽位借出中且 generation 与归还者持有的 lease_id 一致
    /// 才注销。消灭 ABA：旧 lease_id 的迟到双归还会误消费槽位复用后的新租约。
    pub fn markReturnedG(self: *LeaseTracker, slot_index: u32, generation: u16) bool {
        if (slot_index >= MAX_LEASES) return false;
        const s = slot_index / SLOTS_PER_SHARD;
        const g = &self.guards[s];
        g.lock();
        defer g.unlock();
        const entry = &self.entries[slot_index];
        if (entry.state == @intFromEnum(LeaseState.free)) return false;
        if (@as(u16, @truncate(entry.reserved)) != generation) return false;

        entry.state = @intFromEnum(LeaseState.free);
        entry.conn_id = 0;
        entry.borrowed_pid = 0;
        entry.borrowed_timestamp_ns = 0;
        self.shard_live[s] -= 1;
        _ = self.active_count.fetchSub(1, .monotonic);
        return true;
    }

    /// 条件归还：仅当槽位处于借出状态、generation 匹配且归属指定 conn_id 时才
    /// 注销。conn_id == 0 表示跳过归属检查。
    /// 用于 SDK 发送提交路径：原子消费租约，防止同一 lease 双提交、
    /// 伪造 lease_id、跨连接冒用或槽位复用后的旧代消费（P0 数据面收口）。
    pub fn markReturnedFor(self: *LeaseTracker, slot_index: u32, conn_id: u64, generation: u16) bool {
        if (slot_index >= MAX_LEASES) return false;
        const s = slot_index / SLOTS_PER_SHARD;
        const g = &self.guards[s];
        g.lock();
        defer g.unlock();
        const entry = &self.entries[slot_index];
        if (entry.state == @intFromEnum(LeaseState.free)) return false;
        if (@as(u16, @truncate(entry.reserved)) != generation) return false;
        if (conn_id != 0 and entry.conn_id != conn_id) return false;

        entry.state = @intFromEnum(LeaseState.free);
        entry.conn_id = 0;
        entry.borrowed_pid = 0;
        entry.borrowed_timestamp_ns = 0;
        self.shard_live[s] -= 1;
        _ = self.active_count.fetchSub(1, .monotonic);
        return true;
    }

    /// Publish an owned TX slot before consuming the lease. A failed publish
    /// leaves the original generation live for retry or release.
    pub fn commitTxFor(self: *LeaseTracker, slot_index: u32, conn_id: u64, generation: u16, context: anytype, comptime publish: anytype) !bool {
        if (slot_index >= MAX_LEASES or conn_id == 0) return false;
        const shard = slot_index / SLOTS_PER_SHARD;
        const guard = &self.guards[shard];
        guard.lock();
        defer guard.unlock();
        const entry = &self.entries[slot_index];
        if (entry.state != @intFromEnum(LeaseState.lent_tx) or entry.conn_id != conn_id or
            @as(u16, @truncate(entry.reserved)) != generation) return false;

        try publish(context);
        entry.state = @intFromEnum(LeaseState.free);
        entry.conn_id = 0;
        entry.borrowed_pid = 0;
        entry.borrowed_timestamp_ns = 0;
        self.shard_live[shard] -= 1;
        _ = self.active_count.fetchSub(1, .monotonic);
        return true;
    }

    /// 孤儿槽位回收器：根据 PID 回收所有未归还槽位（逐片加锁扫描，片间释放以提高并行度）
    pub fn reclaimOrphansByPid(self: *LeaseTracker, pid: i32, out_reclaimed_slots: []u32) usize {
        var count: usize = 0;
        for (0..SHARDS) |s| {
            if (count >= out_reclaimed_slots.len) break;
            const g = &self.guards[s];
            g.lock();
            if (self.shard_live[s] == 0) { // 空片快路径：跳过整段 256 槽线性扫描
                g.unlock();
                continue;
            }
            const start = s * SLOTS_PER_SHARD;
            const end = start + SLOTS_PER_SHARD;
            for (self.entries[start..end], start..) |*entry, idx| {
                if (count >= out_reclaimed_slots.len) break;
                if (entry.state != @intFromEnum(LeaseState.free) and entry.borrowed_pid == pid) {
                    out_reclaimed_slots[count] = @intCast(idx);
                    count += 1;
                    entry.state = @intFromEnum(LeaseState.free);
                    entry.conn_id = 0;
                    entry.borrowed_pid = 0;
                    entry.borrowed_timestamp_ns = 0;
                    self.shard_live[s] -= 1;
                    _ = self.active_count.fetchSub(1, .monotonic);
                }
            }
            g.unlock();
        }
        return count;
    }

    /// 检查超时租约（超过 timeout_ns 未归还）。
    /// 逐片加锁扫描，避免与并发 borrow/return 交错时读到半更新 entry。
    pub fn findTimedOutLeases(self: *LeaseTracker, now_ns: i64, timeout_ns: i64, out_slots: []u32) usize {
        var count: usize = 0;
        for (0..SHARDS) |s| {
            const g = &self.guards[s];
            g.lock();
            if (self.shard_live[s] == 0) { // 空片快路径：跳过整段 256 槽线性扫描
                g.unlock();
                continue;
            }
            const start = s * SLOTS_PER_SHARD;
            const end = start + SLOTS_PER_SHARD;
            for (self.entries[start..end], start..) |*entry, idx| {
                if (entry.state != @intFromEnum(LeaseState.free)) {
                    if (now_ns - entry.borrowed_timestamp_ns > timeout_ns) {
                        if (count < out_slots.len) {
                            out_slots[count] = @intCast(idx);
                            count += 1;
                        }
                    }
                }
            }
            g.unlock();
        }
        return count;
    }
};

// ============================================================================
// 单元测试
// ============================================================================

test "lease: LeaseId encode and decode roundtrip" {
    const gen: u16 = 3;
    const worker: u16 = 7;
    const slot: u32 = 12345;

    const id = LeaseId.encode(gen, worker, slot);
    try std.testing.expect(LeaseId.isValid(id));
    try std.testing.expectEqual(gen, LeaseId.getGeneration(id));
    try std.testing.expectEqual(worker, LeaseId.getWorkerId(id));
    try std.testing.expectEqual(slot, LeaseId.getSlotIndex(id));
}

test "lease: LeaseId zero protection" {
    const id = LeaseId.encode(0, 0, 0);
    try std.testing.expect(LeaseId.isValid(id));
    try std.testing.expectEqual(@as(u16, 0), LeaseId.getGeneration(id));
    try std.testing.expectEqual(@as(u16, 0), LeaseId.getWorkerId(id));
    try std.testing.expectEqual(@as(u32, 0), LeaseId.getSlotIndex(id));
}

test "lease: LeaseTracker borrow, return and reclaim flow" {
    var tracker = LeaseTracker.init();
    try std.testing.expectEqual(@as(usize, 0), tracker.active_count.load(.monotonic));

    // Borrow 2 slots for PID 1001
    try std.testing.expectEqual(@as(u16, 1), tracker.markBorrowed(10, 0x1234, 1001, .lent_rx, 1_000_000).?);
    try std.testing.expectEqual(@as(u16, 1), tracker.markBorrowed(20, 0x1234, 1001, .lent_tx, 1_000_000).?);
    try std.testing.expectEqual(@as(usize, 2), tracker.active_count.load(.monotonic));

    // Cannot double borrow
    try std.testing.expect(tracker.markBorrowed(10, 0x5678, 1002, .lent_rx, 2_000_000) == null);

    // Return slot 10 normally
    try std.testing.expect(tracker.markReturned(10));
    try std.testing.expectEqual(@as(usize, 1), tracker.active_count.load(.monotonic));

    // Crash simulation: PID 1001 dies, reclaim remaining slots
    var reclaimed: [16]u32 = undefined;
    const count = tracker.reclaimOrphansByPid(1001, &reclaimed);
    try std.testing.expectEqual(@as(usize, 1), count);
    try std.testing.expectEqual(@as(u32, 20), reclaimed[0]);
    try std.testing.expectEqual(@as(usize, 0), tracker.active_count.load(.monotonic));
}

test "lease: LeaseTracker reclaimOrphansByPid halts at buffer capacity without dropping slots" {
    var tracker = LeaseTracker.init();
    _ = tracker.markBorrowed(1, 0x1, 2000, .lent_rx, 1_000);
    _ = tracker.markBorrowed(2, 0x2, 2000, .lent_rx, 1_000);
    _ = tracker.markBorrowed(3, 0x3, 2000, .lent_rx, 1_000);
    try std.testing.expectEqual(@as(usize, 3), tracker.active_count.load(.monotonic));

    // Reclaim with buffer of size 2 (smaller than total orphaned slots = 3)
    var buf: [2]u32 = undefined;
    const batch1 = tracker.reclaimOrphansByPid(2000, &buf);
    try std.testing.expectEqual(@as(usize, 2), batch1);
    try std.testing.expectEqual(@as(usize, 1), tracker.active_count.load(.monotonic));

    // Second batch reclaims the remaining 1 slot
    const batch2 = tracker.reclaimOrphansByPid(2000, &buf);
    try std.testing.expectEqual(@as(usize, 1), batch2);
    try std.testing.expectEqual(@as(usize, 0), tracker.active_count.load(.monotonic));

    // Third batch finds no more orphans
    const batch3 = tracker.reclaimOrphansByPid(2000, &buf);
    try std.testing.expectEqual(@as(usize, 0), batch3);
}

test "lease: LeaseTracker shard_live skip keeps sparse reclaim/timeout correct" {
    // t9：跨分片稀疏租约下，空片跳过不得漏扫。两个不同分片的租约，
    // 回收其中一个 PID 后另一 PID 仍能被超时扫描完整发现。
    var tracker = LeaseTracker.init();
    // slot 10 -> shard 0；slot 300 -> shard 1（SLOTS_PER_SHARD=256）。
    _ = tracker.markBorrowed(10, 0x1, 111, .lent_rx, 1_000).?;
    _ = tracker.markBorrowed(300, 0x2, 222, .lent_rx, 2_000).?;
    try std.testing.expectEqual(@as(usize, 2), tracker.active_count.load(.monotonic));

    var reclaimed: [8]u32 = undefined;
    const rc = tracker.reclaimOrphansByPid(111, &reclaimed);
    try std.testing.expectEqual(@as(usize, 1), rc);
    try std.testing.expectEqual(@as(u32, 10), reclaimed[0]);
    // shard 0 已空（shard_live 回 0），shard 1 仍有一个；后续扫描必须仍能命中 shard 1。
    try std.testing.expectEqual(@as(usize, 1), tracker.active_count.load(.monotonic));

    var timedout: [8]u32 = undefined;
    const tc = tracker.findTimedOutLeases(10_000, 1_000, &timedout);
    try std.testing.expectEqual(@as(usize, 1), tc);
    try std.testing.expectEqual(@as(u32, 300), timedout[0]);
}

const BorrowCtx = struct {
    tracker: *LeaseTracker,
    slot: u32,
    pid: i32,
    successes: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    fn run(self: *BorrowCtx) void {
        if (self.tracker.markBorrowed(self.slot, 0xAA00, self.pid, .lent_rx, 1_000_000) != null) {
            _ = self.successes.fetchAdd(1, .monotonic);
        }
    }
};

test "lease: LeaseTracker markReturnedFor enforces conn ownership and generation" {
    var tracker = LeaseTracker.init();
    const gen1 = tracker.markBorrowed(31, 0x1111, 300, .lent_tx, 1_000_000).?;

    // 跨连接冒用：conn 不匹配必须拒绝，且租约仍在
    try std.testing.expect(!tracker.markReturnedFor(31, 0x2222, gen1));
    try std.testing.expectEqual(@as(usize, 1), tracker.active_count.load(.monotonic));

    // 旧代 generation 必须拒绝（槽位复用 ABA 防护）
    try std.testing.expect(!tracker.markReturnedFor(31, 0x1111, gen1 +% 1));

    // 归属者成功消费；重复消费必须失败（双提交防护）
    try std.testing.expect(tracker.markReturnedFor(31, 0x1111, gen1));
    try std.testing.expect(!tracker.markReturnedFor(31, 0x1111, gen1));
    try std.testing.expectEqual(@as(usize, 0), tracker.active_count.load(.monotonic));

    // 未注册的 slot（伪造租约）直接拒绝
    try std.testing.expect(!tracker.markReturnedFor(32, 0x1111, 1));
}

test "lease: LeaseTracker generation rejects stale release after slot reuse" {
    var tracker = LeaseTracker.init();
    const gen1 = tracker.markBorrowed(41, 0xAAAA, 400, .lent_rx, 1_000_000).?;
    try std.testing.expect(tracker.markReturnedG(41, gen1));

    // 槽位复用：新借出 generation 递增
    const gen2 = tracker.markBorrowed(41, 0xBBBB, 401, .lent_rx, 2_000_000).?;
    try std.testing.expectEqual(@as(u16, gen1 + 1), gen2);

    // 旧 lease_id 的迟到重复归还不能误消费新租约
    try std.testing.expect(!tracker.markReturnedG(41, gen1));
    try std.testing.expectEqual(@as(usize, 1), tracker.active_count.load(.monotonic));

    // 当代归还成功
    try std.testing.expect(tracker.markReturnedG(41, gen2));
    try std.testing.expectEqual(@as(usize, 0), tracker.active_count.load(.monotonic));
    // 对空闲槽的任意代归还均拒绝
    try std.testing.expect(!tracker.markReturnedG(41, gen2));
}

test "lease: LeaseTracker concurrent borrow on one slot is exclusive" {
    var tracker = LeaseTracker.init();
    var ctx = BorrowCtx{ .tracker = &tracker, .slot = 7, .pid = 100 };

    var threads: [8]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, BorrowCtx.run, .{&ctx});
    for (&threads) |*t| t.join();

    // P2 回归：恰好一个借出者成功，无 TOCTOU 双借出
    try std.testing.expectEqual(@as(u32, 1), ctx.successes.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 1), tracker.active_count.load(.monotonic));

    try std.testing.expect(tracker.markReturned(7));
    try std.testing.expectEqual(@as(usize, 0), tracker.active_count.load(.monotonic));
}

const TerminatorCtx = struct {
    tracker: *LeaseTracker,
    slot: u32,
    pid: i32,
    won: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    use_reclaim: bool = false,

    fn run(self: *TerminatorCtx) void {
        if (self.use_reclaim) {
            var out: [MAX_SLOTS]u32 = undefined;
            if (self.tracker.reclaimOrphansByPid(self.pid, &out) > 0) {
                _ = self.won.fetchAdd(1, .monotonic);
            }
        } else if (self.tracker.markReturned(self.slot)) {
            _ = self.won.fetchAdd(1, .monotonic);
        }
    }

    const MAX_SLOTS: usize = 16;
};

const AbaDriver = struct {
    tracker: *LeaseTracker,
    history: []std.atomic.Value(u16),
    rounds: usize,
    stale_replays_accepted: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    /// 合法借用者：每轮 borrow 后公布代次，随即当代归还（槽位快速复用）
    fn runBorrower(self: *AbaDriver) void {
        for (0..self.rounds) |i| {
            const conn: u64 = 0xC000 + @as(u64, i);
            const pid: i32 = 500 + @as(i32, @intCast(i));
            const gen = self.tracker.markBorrowed(51, conn, pid, .lent_rx, @as(i64, @intCast(i))) orelse return;
            self.history[i].store(gen, .release);
            _ = self.tracker.markReturnedG(51, gen);
        }
    }

    /// 迟到归还者：仅重放“确认已被更新一代覆盖”的旧 lease（观察 i+2 轮
    /// 已借出才重放第 i 代），此时旧代消费必须全部被拒。
    fn runStaleReplayer(self: *AbaDriver) void {
        var i: usize = 0;
        while (i + 2 < self.rounds) : (i += 1) {
            while (self.history[i + 2].load(.acquire) == 0) std.atomic.spinLoopHint();
            const stale_gen = self.history[i].load(.acquire);
            if (self.tracker.markReturnedG(51, stale_gen)) {
                _ = self.stale_replays_accepted.fetchAdd(1, .monotonic);
            }
        }
    }
};

test "lease: LeaseTracker threaded stale-generation replay never consumes live leases" {
    var tracker = LeaseTracker.init();
    const rounds: usize = 512;
    var raw_history: [rounds]std.atomic.Value(u16) =
        [_]std.atomic.Value(u16){std.atomic.Value(u16).init(0)} ** rounds;

    var driver = AbaDriver{ .tracker = &tracker, .history = &raw_history, .rounds = rounds };
    const ta = try std.Thread.spawn(.{}, AbaDriver.runBorrower, .{&driver});
    const tb = try std.Thread.spawn(.{}, AbaDriver.runStaleReplayer, .{&driver});
    ta.join();
    tb.join();

    // E3 回归：真并发下旧代重放必须被 generation 校验全部拒绝，
    // 不得误消费借用者的当代租约或把 active_count 减到负偏。
    try std.testing.expectEqual(@as(u32, 0), driver.stale_replays_accepted.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 0), tracker.active_count.load(.monotonic));
    // 任何历史代次对空闲槽均无效
    try std.testing.expect(!tracker.markReturnedG(51, 1));
}

test "lease: LeaseTracker return vs reclaim race terminates exactly once" {
    var tracker = LeaseTracker.init();
    try std.testing.expect(tracker.markBorrowed(9, 0xBB00, 200, .lent_tx, 1_000_000) != null);

    var a = TerminatorCtx{ .tracker = &tracker, .slot = 9, .pid = 200, .use_reclaim = false };
    var b = TerminatorCtx{ .tracker = &tracker, .slot = 9, .pid = 200, .use_reclaim = true };

    const ta = try std.Thread.spawn(.{}, TerminatorCtx.run, .{&a});
    const tb = try std.Thread.spawn(.{}, TerminatorCtx.run, .{&b});
    ta.join();
    tb.join();

    // markReturned 与 reclaimOrphansByPid 竞争同一租约：终结恰好一次，
    // active_count 不会被双减。
    try std.testing.expectEqual(@as(u32, 1), a.won.load(.monotonic) + b.won.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 0), tracker.active_count.load(.monotonic));
}
