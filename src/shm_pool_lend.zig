// shm_pool_lend.zig — Task 7.2: 从 shm_pool.zig 拆分
// UMEM chunk 借出/归还/初始化/重置逻辑（P0-TASK15/16, Phase 8 Task 12.3）。
// 通过 re-export pattern 挂回 ShmPool struct。

const std = @import("std");
const parent = @import("shm_pool.zig");
const ShmPool = parent.ShmPool;
const ShmPoolHeader = parent.ShmPoolHeader;
const MAX_AF_XDP_QUEUES = parent.MAX_AF_XDP_QUEUES;
const MAX_LEND_STACK_PER_QUEUE = parent.MAX_LEND_STACK_PER_QUEUE;
const INVALID_LENT_CHUNK = parent.INVALID_LENT_CHUNK;
const INVALID_CHUNK_U32 = parent.INVALID_CHUNK_U32;
const packHead = parent.packHead;
const unpackHead = parent.unpackHead;
const LendTxMode = parent.LendTxMode;
// A free node stores its u32 successor in bits 0..31 and its generation in bits 32..55.
// High bits distinguish a borrowed node (bit 63) and a return in progress (bit 62).
pub const NODE_BORROWED: u64 = 1 << 63;
pub const NODE_RETURNING: u64 = 1 << 62;
pub const NODE_IN_FLIGHT: u64 = NODE_BORROWED | NODE_RETURNING;
pub const NODE_GEN_SHIFT: u6 = 32;
pub const NODE_GEN_MASK: u64 = 0x00FF_FFFF;

pub const LendToken = struct {
    chunk_idx: u32,
    generation: u32,

    pub inline fn pack(self: LendToken) u64 {
        return (@as(u64, self.generation) << 32) | @as(u64, self.chunk_idx);
    }
    pub inline fn unpack(val: u64) LendToken {
        return .{
            .chunk_idx = @as(u32, @truncate(val)),
            .generation = @as(u32, @truncate(val >> 32)),
        };
    }
};

pub fn lendAcquireChunk(self: *ShmPool) ?u64 {
    return self.lendAcquireChunkForQueue(0);
}

/// app 侧：根据队列编号借出空闲 UMEM chunk，携带借出代次凭据。
pub fn lendAcquireTokenForQueue(self: *ShmPool, queue_id: u32) ?LendToken {
    return lendAcquireTokenFromQueue(self.header, self.lend_stack, queue_id);
}

/// app 侧：根据队列编号借出空闲 UMEM chunk。
/// B10 防护：使用 (version: u32, chunk_id: u32) 打包 Treiber 栈，免疫 ABA。
pub fn lendAcquireChunkForQueue(self: *ShmPool, queue_id: u32) ?u64 {
    return lendAcquireFromQueue(self.header, self.lend_stack, queue_id);
}

pub fn lendAcquireTokenFromQueue(header: *ShmPoolHeader, stack: []u64, queue_id: u32) ?LendToken {
    if (queue_id >= header.lend_queue_count or queue_id >= MAX_AF_XDP_QUEUES) return null;
    const q_geom = &header.lend_queues[queue_id];
    const base = q_geom.chunk_base;
    const count = q_geom.chunk_count;
    if (!validLendGeometry(base, count)) return null;
    while (true) {
        const head = q_geom.free_head.load(.acquire);
        const unpacked = unpackHead(head);
        if (unpacked.chunk == INVALID_CHUNK_U32) return null;
        if (unpacked.chunk < base or unpacked.chunk - base >= count) return null;
        const slot = @as(usize, queue_id) * MAX_LEND_STACK_PER_QUEUE + @as(usize, @intCast(unpacked.chunk - base));
        if (slot >= stack.len) return null;
        const node = @atomicLoad(u64, &stack[slot], .acquire);
        if ((node & (NODE_BORROWED | NODE_RETURNING)) != 0) {
            if (q_geom.free_head.load(.acquire) == head) return null;
            continue;
        }
        const next_chunk = @as(u32, @truncate(node));
        const old_gen = @as(u32, @truncate(node >> NODE_GEN_SHIFT)) & @as(u32, @truncate(NODE_GEN_MASK));
        // Never make an old token valid again. Exhaustion stops this stack
        // until its owner establishes a new, quiescent pool incarnation.
        if (old_gen == NODE_GEN_MASK) return null;
        const new_head = packHead(unpacked.tag +% 1, next_chunk);
        if (q_geom.free_head.cmpxchgWeak(head, new_head, .acq_rel, .monotonic)) |_| {
            continue;
        }
        const next_gen = old_gen + 1;
        @atomicStore(u64, &stack[slot], NODE_BORROWED | (@as(u64, next_gen) << NODE_GEN_SHIFT), .release);
        // Phase 8 / Task 12.3: 空闲计数（Lend Arbiter 水位采样源）
        _ = q_geom.free_count.fetchSub(1, .monotonic);
        return LendToken{ .chunk_idx = unpacked.chunk, .generation = next_gen };
    }
}

pub fn lendAcquireFromQueue(header: *ShmPoolHeader, stack: []u64, queue_id: u32) ?u64 {
    const token = lendAcquireTokenFromQueue(header, stack, queue_id) orelse return null;
    return token.pack();
}

/// daemon 侧（或 app 归还）：把借出 chunk 归还到指定队列空闲栈。
pub fn lendReturnChunkForQueue(self: *ShmPool, queue_id: u32, chunk_idx: u64) void {
    lendReturnToQueue(self.header, self.lend_stack, queue_id, chunk_idx);
}

pub fn lendReturnChunkForQueueWithGen(self: *ShmPool, queue_id: u32, chunk_idx: u64, generation: u32) bool {
    return lendReturnToQueueWithGen(self.header, self.lend_stack, queue_id, chunk_idx, generation);
}

pub fn lendReturnToQueue(header: *ShmPoolHeader, stack: []u64, queue_id: u32, chunk_idx: u64) void {
    const token = LendToken.unpack(chunk_idx);
    _ = lendReturnToQueueWithGen(header, stack, queue_id, token.chunk_idx, token.generation);
}

pub fn lendReturnToQueueWithGen(header: *ShmPoolHeader, stack: []u64, queue_id: u32, chunk_idx: u64, generation: u32) bool {
    return lendReturnFromState(header, stack, queue_id, chunk_idx, generation, NODE_BORROWED);
}

pub fn lendReturnInFlightWithGen(self: *ShmPool, queue_id: u32, chunk_idx: u64, generation: u32) bool {
    return lendReturnFromState(self.header, self.lend_stack, queue_id, chunk_idx, generation, NODE_IN_FLIGHT);
}

fn lendReturnFromState(header: *ShmPoolHeader, stack: []u64, queue_id: u32, chunk_idx: u64, generation: u32, state: u64) bool {
    if (queue_id >= header.lend_queue_count or queue_id >= MAX_AF_XDP_QUEUES) return false;
    const q_geom = &header.lend_queues[queue_id];
    if (!validLendGeometry(q_geom.chunk_base, q_geom.chunk_count)) return false;
    if (chunk_idx > std.math.maxInt(u32) or generation == 0 or generation > NODE_GEN_MASK) return false;
    const actual_chunk = @as(u32, @intCast(chunk_idx));
    if (actual_chunk < q_geom.chunk_base or actual_chunk - q_geom.chunk_base >= q_geom.chunk_count) return false;
    const slot = @as(usize, queue_id) * MAX_LEND_STACK_PER_QUEUE + @as(usize, @intCast(actual_chunk - q_geom.chunk_base));
    if (slot >= stack.len) return false;

    const gen = generation;

    const expected = state | (@as(u64, gen) << NODE_GEN_SHIFT);
    const returning = NODE_RETURNING | (@as(u64, gen) << NODE_GEN_SHIFT);
    if (@cmpxchgStrong(u64, &stack[slot], expected, returning, .acq_rel, .acquire) != null) return false;

    while (true) {
        const head = q_geom.free_head.load(.acquire);
        const unpacked = unpackHead(head);
        @atomicStore(u64, &stack[slot], (@as(u64, gen) << NODE_GEN_SHIFT) | @as(u64, unpacked.chunk), .release);
        const new_head = packHead(unpacked.tag +% 1, actual_chunk);
        if (q_geom.free_head.cmpxchgWeak(head, new_head, .acq_rel, .monotonic) == null) {
            // Phase 8 / Task 12.3: 空闲计数回收
            _ = q_geom.free_count.fetchAdd(1, .monotonic);
            return true;
        }
    }
}

fn transitionLendToken(header: *const ShmPoolHeader, stack: []u64, queue_id: u32, chunk_idx: u32, generation: u32, from: u64, to: u64) bool {
    if (queue_id >= header.lend_queue_count or queue_id >= MAX_AF_XDP_QUEUES or generation == 0 or generation > NODE_GEN_MASK) return false;
    const geom = &header.lend_queues[queue_id];
    if (!validLendGeometry(geom.chunk_base, geom.chunk_count)) return false;
    if (chunk_idx < geom.chunk_base or chunk_idx - geom.chunk_base >= geom.chunk_count) return false;
    const slot = @as(usize, queue_id) * MAX_LEND_STACK_PER_QUEUE + @as(usize, @intCast(chunk_idx - geom.chunk_base));
    if (slot >= stack.len) return false;
    const gen = @as(u64, generation) << NODE_GEN_SHIFT;
    return @cmpxchgStrong(u64, &stack[slot], from | gen, to | gen, .acq_rel, .acquire) == null;
}

pub fn lendClaimForTx(self: *ShmPool, queue_id: u32, chunk_idx: u32, generation: u32) bool {
    return transitionLendToken(self.header, self.lend_stack, queue_id, chunk_idx, generation, NODE_BORROWED, NODE_IN_FLIGHT);
}

pub fn lendCancelTxClaim(self: *ShmPool, queue_id: u32, chunk_idx: u32, generation: u32) bool {
    return transitionLendToken(self.header, self.lend_stack, queue_id, chunk_idx, generation, NODE_IN_FLIGHT, NODE_BORROWED);
}

/// A matching snapshot rejects stale tokens; it is not a transfer barrier.
pub fn lendTokenMatches(header: *const ShmPoolHeader, stack: []const u64, queue_id: u32, chunk_idx: u32, generation: u32) bool {
    if (queue_id >= header.lend_queue_count or queue_id >= MAX_AF_XDP_QUEUES or generation == 0 or generation > NODE_GEN_MASK) return false;
    const geom = &header.lend_queues[queue_id];
    if (!validLendGeometry(geom.chunk_base, geom.chunk_count)) return false;
    if (chunk_idx < geom.chunk_base or chunk_idx - geom.chunk_base >= geom.chunk_count) return false;
    const slot = @as(usize, queue_id) * MAX_LEND_STACK_PER_QUEUE + @as(usize, @intCast(chunk_idx - geom.chunk_base));
    if (slot >= stack.len) return false;
    return @atomicLoad(u64, &stack[slot], .acquire) == (NODE_BORROWED | (@as(u64, generation) << NODE_GEN_SHIFT));
}

/// The stack reserves one u32 value as its empty sentinel and one fixed-size
/// region per queue; malformed geometry must not cross either boundary.
pub fn validLendGeometry(base: u64, count: u32) bool {
    return count != 0 and count <= MAX_LEND_STACK_PER_QUEUE and
        base < INVALID_CHUNK_U32 and count <= INVALID_CHUNK_U32 - base;
}

/// An inconsistent snapshot is evidence of outstanding or damaged ownership.
/// A consistent snapshot does not prove another mapping is quiescent.
pub fn lendFreeStackSnapshotComplete(header: *const ShmPoolHeader, stack: []const u64, queue_id: u32) bool {
    if (queue_id >= header.lend_queue_count or queue_id >= MAX_AF_XDP_QUEUES) return false;
    const queue = &header.lend_queues[queue_id];
    const count = queue.chunk_count;
    const head = queue.free_head.load(.acquire);
    if (queue.free_count.load(.acquire) != count) return false;
    if (count == 0) return unpackHead(head).chunk == INVALID_CHUNK_U32 and queue.free_head.load(.acquire) == head;
    if (!validLendGeometry(queue.chunk_base, count)) return false;
    var visited = std.bit_set.StaticBitSet(MAX_LEND_STACK_PER_QUEUE).initEmpty();
    var current = unpackHead(head).chunk;
    var found: u32 = 0;
    while (current != INVALID_CHUNK_U32) {
        if (current < queue.chunk_base or current - queue.chunk_base >= count or found >= count) return false;
        const index: usize = @intCast(current - queue.chunk_base);
        if (visited.isSet(index)) return false;
        visited.set(index);
        const slot = @as(usize, queue_id) * MAX_LEND_STACK_PER_QUEUE + index;
        if (slot >= stack.len) return false;
        const node = @atomicLoad(u64, &stack[slot], .acquire);
        if ((node & (NODE_BORROWED | NODE_RETURNING)) != 0) return false;
        current = @truncate(node);
        found += 1;
    }
    return found == count and queue.free_count.load(.acquire) == count and queue.free_head.load(.acquire) == head;
}

/// Return a chunk to queue zero.
pub fn lendReturnChunk(self: *ShmPool, chunk_idx: u64) void {
    self.lendReturnChunkForQueue(0, chunk_idx);
}

/// daemon 侧：初始化指定队列借出栈
pub fn lendInitStackForQueue(self: *ShmPool, queue_id: u32) void {
    if (queue_id >= MAX_AF_XDP_QUEUES or queue_id >= self.header.lend_queue_count) return;
    const q_geom = &self.header.lend_queues[queue_id];
    const count = q_geom.chunk_count;
    if (!validLendGeometry(q_geom.chunk_base, count)) {
        q_geom.free_head.store(INVALID_LENT_CHUNK, .release);
        q_geom.free_count.store(0, .release);
        return;
    }
    q_geom.free_head.store(INVALID_LENT_CHUNK, .release);
    // 重建前清零空闲计数：否则 lendReturnChunkForQueue 的“已满→拒绝双重归还”
    // 预检会把整池重建误判为重复归还而全部丢弃（reaper 二次 reset 场景）。
    q_geom.free_count.store(0, .release);
    var i: u32 = count;
    while (i > 0) {
        i -= 1;
        const slot = @as(usize, queue_id) * MAX_LEND_STACK_PER_QUEUE + i;
        if (slot >= self.lend_stack.len) return;
        @atomicStore(u64, &self.lend_stack[slot], NODE_BORROWED | (@as(u64, 1) << NODE_GEN_SHIFT), .release);
        _ = lendReturnToQueueWithGen(self.header, self.lend_stack, queue_id, q_geom.chunk_base + i, 1);
    }
}

/// daemon 侧：初始化借出区空闲栈（启动时一次性调用，把所有 chunk 入栈）。
pub fn lendInitStack(self: *ShmPool) void {
    self.header.lend_free_head.store(INVALID_LENT_CHUNK, .release);
    if (self.header.lend_queue_count > MAX_AF_XDP_QUEUES) return;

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
pub fn resetLendPool(self: *ShmPool) u32 {
    var total: u32 = 0;
    if (self.header.lend_queue_count > MAX_AF_XDP_QUEUES) return 0;
    for (self.header.lend_queues[0..self.header.lend_queue_count]) |*q| {
        if (!validLendGeometry(q.chunk_base, q.chunk_count)) return 0;
    }
    if (self.header.lend_queue_count > 0) {
        for (0..self.header.lend_queue_count) |q| {
            const q_geom = &self.header.lend_queues[@intCast(q)];
            self.lendInitStackForQueue(@intCast(q));
            q_geom.free_count.store(q_geom.chunk_count, .release);
            total +|= q_geom.chunk_count;
        }
    }
    self.header.lend_tx_mode.store(@intFromEnum(LendTxMode.copy), .release);
    return total;
}
