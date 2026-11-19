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

pub fn lendAcquireChunk(self: *ShmPool) ?u64 {
    return self.lendAcquireChunkForQueue(0);
}

/// app 侧：根据队列编号借出空闲 UMEM chunk。
/// B10 防护：使用 (version: u32, chunk_id: u32) 打包 Treiber 栈，免疫 ABA。
pub fn lendAcquireChunkForQueue(self: *ShmPool, queue_id: u32) ?u64 {
    if (queue_id >= self.header.lend_queue_count or queue_id >= MAX_AF_XDP_QUEUES) {
        if (queue_id != 0 or self.header.lend_queue_count != 0) return null;
        // 回退到 queue 0 遗留几何
        const base = self.header.lend_chunk_base;
        const count = self.header.lend_chunk_count;
        if (count == 0) return null;
        while (true) {
            const head = self.header.lend_free_head.load(.acquire);
            const unpacked = unpackHead(head);
            if (unpacked.chunk == INVALID_CHUNK_U32) return null;
            if (unpacked.chunk < base or unpacked.chunk >= base + count) return null;
            const slot = @as(usize, @intCast(unpacked.chunk - base));
            if (slot >= self.lend_stack.len) return null;
            const next_chunk = @as(u32, @truncate(self.lend_stack[slot]));
            const new_head = packHead(unpacked.tag +% 1, next_chunk);
            if (self.header.lend_free_head.cmpxchgWeak(head, new_head, .acq_rel, .monotonic)) |_| {
                continue; // 竞争：重试
            }
            return unpacked.chunk;
        }
    }
    const q_geom = &self.header.lend_queues[queue_id];
    const base = q_geom.chunk_base;
    const count = q_geom.chunk_count;
    if (count == 0) return null;
    while (true) {
        const head = q_geom.free_head.load(.acquire);
        const unpacked = unpackHead(head);
        if (unpacked.chunk == INVALID_CHUNK_U32) return null;
        if (unpacked.chunk < base or unpacked.chunk >= base + count) return null;
        const slot = @as(usize, queue_id) * MAX_LEND_STACK_PER_QUEUE + @as(usize, @intCast(unpacked.chunk - base));
        if (slot >= self.lend_stack.len) return null;
        const next_chunk = @as(u32, @truncate(self.lend_stack[slot]));
        const new_head = packHead(unpacked.tag +% 1, next_chunk);
        if (q_geom.free_head.cmpxchgWeak(head, new_head, .acq_rel, .monotonic)) |_| {
            continue;
        }
        // Phase 8 / Task 12.3: 空闲计数（Lend Arbiter 水位采样源）
        _ = q_geom.free_count.fetchSub(1, .monotonic);
        return unpacked.chunk;
    }
}

/// daemon 侧（或 app 归还）：把借出 chunk 归还到指定队列空闲栈。
pub fn lendReturnChunkForQueue(self: *ShmPool, queue_id: u32, chunk_idx: u64) void {
    if (queue_id >= self.header.lend_queue_count or queue_id >= MAX_AF_XDP_QUEUES) {
        if (queue_id == 0 and self.header.lend_queue_count == 0) self.lendReturnChunk(chunk_idx);
        return;
    }
    const q_geom = &self.header.lend_queues[queue_id];
    if (chunk_idx >= q_geom.chunk_base + q_geom.chunk_count) return;
    if (chunk_idx < q_geom.chunk_base) return;
    // P2-ABI-2026-10 t11：双重归还防护（O(1)，不扫栈）。
    // 不变式：free_count 不可能超过物理块总数。若已满仍归还，必为重复归还：
    // 强行入栈会使 lend_stack[slot] 回指链上已有节点形成自环（pop 后无限循环）。
    if (q_geom.free_count.load(.acquire) >= q_geom.chunk_count) {
        std.log.warn("ShmPool: double-return chunk {} on queue {} rejected (free_count already at capacity {})", .{ chunk_idx, queue_id, q_geom.chunk_count });
        return;
    }
    while (true) {
        const head = q_geom.free_head.load(.acquire);
        const unpacked = unpackHead(head);
        // 栈顶即待归还块：重复归还，再入栈将令 slot 自引用（2 节点自环）。幂等丢弃。
        if (unpacked.chunk == @as(u32, @intCast(chunk_idx))) {
            std.log.warn("ShmPool: double-return of top chunk {} on queue {} ignored (idempotent)", .{ chunk_idx, queue_id });
            return;
        }
        const slot = @as(usize, queue_id) * MAX_LEND_STACK_PER_QUEUE + @as(usize, @intCast(chunk_idx - q_geom.chunk_base));
        if (slot >= self.lend_stack.len) {
            std.log.warn("ShmPool: lendReturnChunkForQueue slot out of bounds: slot={} len={}", .{ slot, self.lend_stack.len });
            return;
        }
        self.lend_stack[slot] = unpacked.chunk;
        const new_head = packHead(unpacked.tag +% 1, @as(u32, @intCast(chunk_idx)));
        if (q_geom.free_head.cmpxchgWeak(head, new_head, .acq_rel, .monotonic) == null) {
            // Phase 8 / Task 12.3: 空闲计数回收
            _ = q_geom.free_count.fetchAdd(1, .monotonic);
            return;
        }
    }
}

/// daemon 侧（或 app 归还）：把借出 chunk 归还到空闲栈（兼容遗留单队列）。
pub fn lendReturnChunk(self: *ShmPool, chunk_idx: u64) void {
    if (self.header.lend_queue_count > 0) {
        self.lendReturnChunkForQueue(0, chunk_idx);
        return;
    }
    if (chunk_idx >= self.header.lend_chunk_base + self.header.lend_chunk_count) return;
    if (chunk_idx < self.header.lend_chunk_base) return;
    while (true) {
        const head = self.header.lend_free_head.load(.acquire);
        const unpacked = unpackHead(head);
        // P2-ABI-2026-10 t11：栈顶即待归还块→重复归还，再入栈会自引用成环。幂等丢弃。
        if (unpacked.chunk == @as(u32, @intCast(chunk_idx))) {
            std.log.warn("ShmPool: double-return of top chunk {} ignored (idempotent)", .{chunk_idx});
            return;
        }
        const slot = @as(usize, @intCast(chunk_idx - self.header.lend_chunk_base));
        if (slot >= self.lend_stack.len) {
            std.log.warn("ShmPool: lendReturnChunk slot out of bounds: slot={} len={}", .{ slot, self.lend_stack.len });
            return;
        }
        self.lend_stack[slot] = unpacked.chunk;
        const new_head = packHead(unpacked.tag +% 1, @as(u32, @intCast(chunk_idx)));
        // cmpxchgWeak 成功返回 null → 完成；失败返回实际值 → 重试。
        if (self.header.lend_free_head.cmpxchgWeak(head, new_head, .acq_rel, .monotonic) == null) {
            return;
        }
    }
}

/// daemon 侧：初始化指定队列借出栈
pub fn lendInitStackForQueue(self: *ShmPool, queue_id: u32) void {
    if (queue_id >= MAX_AF_XDP_QUEUES or queue_id >= self.header.lend_queue_count) return;
    const q_geom = &self.header.lend_queues[queue_id];
    const count = q_geom.chunk_count;
    if (count == 0) {
        q_geom.free_head.store(INVALID_LENT_CHUNK, .release);
        return;
    }
    q_geom.free_head.store(INVALID_LENT_CHUNK, .release);
    // 重建前清零空闲计数：否则 lendReturnChunkForQueue 的“已满→拒绝双重归还”
    // 预检会把整池重建误判为重复归还而全部丢弃（reaper 二次 reset 场景）。
    q_geom.free_count.store(0, .release);
    var i: u32 = count;
    while (i > 0) {
        i -= 1;
        self.lendReturnChunkForQueue(queue_id, q_geom.chunk_base + i);
    }
}

/// daemon 侧：初始化借出区空闲栈（启动时一次性调用，把所有 chunk 入栈）。
pub fn lendInitStack(self: *ShmPool) void {
    const count = self.header.lend_chunk_count;
    if (count == 0 or self.header.lend_queue_count > 0) {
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
pub fn resetLendPool(self: *ShmPool) u32 {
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
