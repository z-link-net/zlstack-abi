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
// Bits 56..61 encode LendChunkState.
pub const NODE_BORROWED: u64 = 1 << 63;
pub const NODE_RETURNING: u64 = 1 << 62;
pub const NODE_IN_FLIGHT: u64 = NODE_BORROWED | NODE_RETURNING;
pub const NODE_GEN_SHIFT: u6 = 32;
pub const NODE_GEN_MASK: u64 = 0x00FF_FFFF;
pub const NODE_STATE_SHIFT: u6 = 56;
pub const NODE_STATE_MASK: u64 = 0x3F;

pub const LendChunkState = enum(u8) {
    free = 0,
    app_borrowed = 1,
    retry_queued = 2,
    protocol_owned = 3,
    tx_submitted = 4,
    cq_completed = 5,
    quarantined = 6,
};

pub const LendChunkIdentity = struct {
    queue_id: u32,
    chunk_idx: u32,
    generation: u32,
    app_id: u16,
    app_generation: u32,
};

pub const LendQueueAuditSnapshot = extern struct {
    queue_id: u32,
    epoch: u64,
    chunk_base: u64,
    chunk_count: u32,
    free: u32,
    app_borrowed: u32,
    retry_queued: u32,
    protocol_owned: u32,
    tx_submitted: u32,
    cq_completed: u32,
    quarantined: u32,
    total_accounted: u32,
    unique_identities: u32,
    duplicate_returns: u64,
    cross_gen_returns: u64,
    unknown_queue_returns: u64,
    out_of_bounds_chunks: u64,
    late_cq_completions: u64,
    cycles_detected: u64,
};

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

pub inline fn packFreeNode(next_chunk: u32, generation: u32) u64 {
    return (@as(u64, generation & @as(u32, @truncate(NODE_GEN_MASK))) << NODE_GEN_SHIFT) | @as(u64, next_chunk);
}

pub inline fn packActiveNode(state: LendChunkState, generation: u32, app_id: u16, app_gen: u16) u64 {
    const s = @as(u64, @intFromEnum(state)) << NODE_STATE_SHIFT;
    const g = @as(u64, generation & @as(u32, @truncate(NODE_GEN_MASK))) << NODE_GEN_SHIFT;
    const ag = @as(u64, app_gen) << 16;
    const aid = @as(u64, app_id);
    return NODE_BORROWED | s | g | ag | aid;
}

pub inline fn unpackNodeState(node: u64) LendChunkState {
    if ((node & NODE_BORROWED) == 0) return .free;
    const s = @as(u8, @truncate((node >> NODE_STATE_SHIFT) & NODE_STATE_MASK));
    return switch (s) {
        0 => .free,
        1 => .app_borrowed,
        2 => .retry_queued,
        3 => .protocol_owned,
        4 => .tx_submitted,
        5 => .cq_completed,
        6 => .quarantined,
        else => .app_borrowed,
    };
}

pub inline fn unpackNodeGen(node: u64) u32 {
    return @as(u32, @truncate(node >> NODE_GEN_SHIFT)) & @as(u32, @truncate(NODE_GEN_MASK));
}

pub inline fn unpackNodeAppId(node: u64) u16 {
    return @as(u16, @truncate(node));
}

pub inline fn unpackNodeAppGen(node: u64) u16 {
    return @as(u16, @truncate(node >> 16));
}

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
    return lendAcquireTokenFromQueueWithApp(header, stack, queue_id, 0, 0);
}

pub fn lendAcquireTokenFromQueueWithApp(header: *ShmPoolHeader, stack: []u64, queue_id: u32, app_id: u16, app_gen: u16) ?LendToken {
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
        const old_gen = unpackNodeGen(node);
        // Never make an old token valid again. Exhaustion stops this stack
        // until its owner establishes a new, quiescent pool incarnation.
        if (old_gen == NODE_GEN_MASK) return null;
        const new_head = packHead(unpacked.tag +% 1, next_chunk);
        if (q_geom.free_head.cmpxchgWeak(head, new_head, .acq_rel, .monotonic)) |_| {
            continue;
        }
        const next_gen = old_gen + 1;
        const active_val = packActiveNode(.app_borrowed, next_gen, app_id, app_gen);
        @atomicStore(u64, &stack[slot], active_val, .release);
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
    return lendReturnFromState(header, stack, queue_id, chunk_idx, generation, .app_borrowed);
}

pub fn lendReturnInFlightWithGen(self: *ShmPool, queue_id: u32, chunk_idx: u64, generation: u32) bool {
    return lendReturnFromState(self.header, self.lend_stack, queue_id, chunk_idx, generation, .cq_completed);
}

pub fn transitionLendState(
    header: *ShmPoolHeader,
    stack: []u64,
    queue_id: u32,
    chunk_idx: u32,
    expected_gen: u32,
    from: LendChunkState,
    to: LendChunkState,
    app_id: u16,
    app_gen: u16,
) bool {
    if (queue_id >= header.lend_queue_count or queue_id >= MAX_AF_XDP_QUEUES) {
        if (header.lend_queue_count > 0) {
            _ = header.lend_queues[0].unknown_queue_returns.fetchAdd(1, .monotonic);
        }
        return false;
    }
    const q_geom = &header.lend_queues[queue_id];
    if (!validLendGeometry(q_geom.chunk_base, q_geom.chunk_count)) return false;
    if (chunk_idx < q_geom.chunk_base or chunk_idx - q_geom.chunk_base >= q_geom.chunk_count) {
        _ = q_geom.out_of_bounds_chunks.fetchAdd(1, .monotonic);
        return false;
    }
    const slot = @as(usize, queue_id) * MAX_LEND_STACK_PER_QUEUE + @as(usize, @intCast(chunk_idx - q_geom.chunk_base));
    if (slot >= stack.len) return false;

    while (true) {
        const cur_val = @atomicLoad(u64, &stack[slot], .acquire);
        const cur_state = unpackNodeState(cur_val);
        const cur_gen = unpackNodeGen(cur_val);

        if (expected_gen != 0 and cur_gen != expected_gen) {
            _ = q_geom.cross_gen_returns.fetchAdd(1, .monotonic);
            return false;
        }

        if (cur_state != from) {
            if (from == .tx_submitted and cur_state != .tx_submitted) {
                _ = q_geom.late_cq_completions.fetchAdd(1, .monotonic);
            } else if (from != .free and cur_state == .free) {
                _ = q_geom.duplicate_returns.fetchAdd(1, .monotonic);
            }
            return false;
        }

        const target_aid = if (app_id != 0) app_id else unpackNodeAppId(cur_val);
        const target_agen = if (app_gen != 0) app_gen else unpackNodeAppGen(cur_val);
        const new_val = packActiveNode(to, cur_gen, target_aid, target_agen);
        if (@cmpxchgWeak(u64, &stack[slot], cur_val, new_val, .acq_rel, .acquire) == null) {
            return true;
        }
    }
}

fn lendReturnFromState(header: *ShmPoolHeader, stack: []u64, queue_id: u32, chunk_idx: u64, generation: u32, from_state: LendChunkState) bool {
    if (queue_id >= header.lend_queue_count or queue_id >= MAX_AF_XDP_QUEUES) {
        if (header.lend_queue_count > 0) {
            _ = header.lend_queues[0].unknown_queue_returns.fetchAdd(1, .monotonic);
        }
        return false;
    }
    const q_geom = &header.lend_queues[queue_id];
    if (!validLendGeometry(q_geom.chunk_base, q_geom.chunk_count)) return false;
    if (chunk_idx > std.math.maxInt(u32) or generation == 0 or generation > NODE_GEN_MASK) return false;
    const actual_chunk = @as(u32, @intCast(chunk_idx));
    if (actual_chunk < q_geom.chunk_base or actual_chunk - q_geom.chunk_base >= q_geom.chunk_count) {
        _ = q_geom.out_of_bounds_chunks.fetchAdd(1, .monotonic);
        return false;
    }
    const slot = @as(usize, queue_id) * MAX_LEND_STACK_PER_QUEUE + @as(usize, @intCast(actual_chunk - q_geom.chunk_base));
    if (slot >= stack.len) return false;

    while (true) {
        const cur_val = @atomicLoad(u64, &stack[slot], .acquire);
        const cur_state = unpackNodeState(cur_val);
        const cur_gen = unpackNodeGen(cur_val);

        if (generation != 0 and cur_gen != generation) {
            _ = q_geom.cross_gen_returns.fetchAdd(1, .monotonic);
            return false;
        }
        if (cur_state == .free) {
            _ = q_geom.duplicate_returns.fetchAdd(1, .monotonic);
            return false;
        }
        if (from_state == .app_borrowed) {
            if (cur_state != .app_borrowed) return false;
        } else if (from_state == .cq_completed) {
            if (cur_state != .cq_completed and cur_state != .tx_submitted and cur_state != .protocol_owned) return false;
        } else {
            if (cur_state != from_state) return false;
        }

        const returning_val = NODE_RETURNING | (@as(u64, cur_gen) << NODE_GEN_SHIFT);
        if (@cmpxchgWeak(u64, &stack[slot], cur_val, returning_val, .acq_rel, .acquire)) |_| {
            continue;
        }

        while (true) {
            const head = q_geom.free_head.load(.acquire);
            const unpacked = unpackHead(head);
            @atomicStore(u64, &stack[slot], packFreeNode(unpacked.chunk, cur_gen), .release);
            const new_head = packHead(unpacked.tag +% 1, actual_chunk);
            if (q_geom.free_head.cmpxchgWeak(head, new_head, .acq_rel, .monotonic) == null) {
                // Phase 8 / Task 12.3: 空闲计数回收
                _ = q_geom.free_count.fetchAdd(1, .monotonic);
                return true;
            }
        }
    }
}

pub fn lendClaimForTx(self: *ShmPool, queue_id: u32, chunk_idx: u32, generation: u32) bool {
    return transitionLendState(self.header, self.lend_stack, queue_id, chunk_idx, generation, .app_borrowed, .protocol_owned, 0, 0);
}

pub fn lendCancelTxClaim(self: *ShmPool, queue_id: u32, chunk_idx: u32, generation: u32) bool {
    return transitionLendState(self.header, self.lend_stack, queue_id, chunk_idx, generation, .protocol_owned, .app_borrowed, 0, 0);
}

/// A matching snapshot rejects stale tokens; it is not a transfer barrier.
pub fn lendTokenMatches(header: *const ShmPoolHeader, stack: []const u64, queue_id: u32, chunk_idx: u32, generation: u32) bool {
    if (queue_id >= header.lend_queue_count or queue_id >= MAX_AF_XDP_QUEUES or generation == 0 or generation > NODE_GEN_MASK) return false;
    const geom = &header.lend_queues[queue_id];
    if (!validLendGeometry(geom.chunk_base, geom.chunk_count)) return false;
    if (chunk_idx < geom.chunk_base or chunk_idx - geom.chunk_base >= geom.chunk_count) return false;
    const slot = @as(usize, queue_id) * MAX_LEND_STACK_PER_QUEUE + @as(usize, @intCast(chunk_idx - geom.chunk_base));
    if (slot >= stack.len) return false;
    const val = @atomicLoad(u64, &stack[slot], .acquire);
    return unpackNodeState(val) != .free and unpackNodeGen(val) == generation;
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
        current = @as(u32, @truncate(node));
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
    q_geom.free_count.store(0, .release);
    var i: u32 = count;
    while (i > 0) {
        i -= 1;
        const slot = @as(usize, queue_id) * MAX_LEND_STACK_PER_QUEUE + i;
        if (slot >= self.lend_stack.len) return;
        @atomicStore(u64, &self.lend_stack[slot], packActiveNode(.app_borrowed, 1, 0, 0), .release);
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
pub fn resetLendPool(self: *ShmPool) u32 {
    var total: u32 = 0;
    if (self.header.lend_queue_count > MAX_AF_XDP_QUEUES) return 0;
    for (self.header.lend_queues[0..self.header.lend_queue_count]) |*q| {
        if (!validLendGeometry(q.chunk_base, q.chunk_count)) return 0;
    }
    if (self.header.lend_queue_count > 0) {
        for (0..self.header.lend_queue_count) |q| {
            const q_geom = &self.header.lend_queues[@intCast(q)];
            _ = q_geom.epoch.fetchAdd(1, .monotonic);
            self.lendInitStackForQueue(@intCast(q));
            q_geom.free_count.store(q_geom.chunk_count, .release);
            total +|= q_geom.chunk_count;
        }
    }
    self.header.lend_tx_mode.store(@intFromEnum(LendTxMode.copy), .release);
    return total;
}

pub fn auditLendQueue(header: *const ShmPoolHeader, stack: []const u64, queue_id: u32) ?LendQueueAuditSnapshot {
    if (queue_id >= header.lend_queue_count or queue_id >= MAX_AF_XDP_QUEUES) return null;
    const geom = &header.lend_queues[queue_id];
    const count = geom.chunk_count;
    if (!validLendGeometry(geom.chunk_base, count)) return null;

    var snap = LendQueueAuditSnapshot{
        .queue_id = queue_id,
        .epoch = geom.epoch.load(.acquire),
        .chunk_base = geom.chunk_base,
        .chunk_count = count,
        .free = 0,
        .app_borrowed = 0,
        .retry_queued = 0,
        .protocol_owned = 0,
        .tx_submitted = 0,
        .cq_completed = 0,
        .quarantined = 0,
        .total_accounted = 0,
        .unique_identities = 0,
        .duplicate_returns = geom.duplicate_returns.load(.acquire),
        .cross_gen_returns = geom.cross_gen_returns.load(.acquire),
        .unknown_queue_returns = geom.unknown_queue_returns.load(.acquire),
        .out_of_bounds_chunks = geom.out_of_bounds_chunks.load(.acquire),
        .late_cq_completions = geom.late_cq_completions.load(.acquire),
        .cycles_detected = geom.cycles_detected.load(.acquire),
    };

    var unique_count: u32 = 0;
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        const slot = @as(usize, queue_id) * MAX_LEND_STACK_PER_QUEUE + i;
        if (slot >= stack.len) break;
        const node = @atomicLoad(u64, &stack[slot], .acquire);
        const state = unpackNodeState(node);
        switch (state) {
            .free => snap.free += 1,
            .app_borrowed => snap.app_borrowed += 1,
            .retry_queued => snap.retry_queued += 1,
            .protocol_owned => snap.protocol_owned += 1,
            .tx_submitted => snap.tx_submitted += 1,
            .cq_completed => snap.cq_completed += 1,
            .quarantined => snap.quarantined += 1,
        }
        unique_count += 1;
    }

    var visited = std.bit_set.StaticBitSet(MAX_LEND_STACK_PER_QUEUE).initEmpty();
    const head = geom.free_head.load(.acquire);
    var cur = unpackHead(head).chunk;
    var chain_free_count: u32 = 0;
    while (cur != INVALID_CHUNK_U32) {
        if (cur < geom.chunk_base or cur - geom.chunk_base >= count) {
            snap.out_of_bounds_chunks += 1;
            break;
        }
        const idx: usize = @intCast(cur - geom.chunk_base);
        if (visited.isSet(idx)) {
            snap.cycles_detected += 1;
            break;
        }
        visited.set(idx);
        chain_free_count += 1;
        const slot = @as(usize, queue_id) * MAX_LEND_STACK_PER_QUEUE + idx;
        if (slot >= stack.len) break;
        const node = @atomicLoad(u64, &stack[slot], .acquire);
        if (unpackNodeState(node) != .free) {
            snap.cycles_detected += 1;
        }
        cur = @as(u32, @truncate(node));
    }

    if (chain_free_count != snap.free) {
        snap.cycles_detected += 1;
    }

    snap.unique_identities = unique_count;
    snap.total_accounted = snap.free + snap.app_borrowed + snap.retry_queued + snap.protocol_owned + snap.tx_submitted + snap.cq_completed + snap.quarantined;
    return snap;
}
