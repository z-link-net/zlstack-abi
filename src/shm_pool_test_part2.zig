//! 共享内存池借出状态机、多队列与 RX 子环单元测试。
const support = @import("shm_pool_test_support.zig");
const std = support.std;
const parent = support.parent;
const shm_control = support.shm_control;
const ShmPool = support.ShmPool;
const ShmDescriptor = support.ShmDescriptor;
const SlabClass = support.SlabClass;
const testPool = support.testPool;
const deinitTestPool = support.deinitTestPool;
const poolMapping = support.poolMapping;
const testMapping = support.testMapping;
const testDescriptor = support.testDescriptor;
const ProcResources = support.ProcResources;
const countProcFds = support.countProcFds;
const countProcMappingsFor = support.countProcMappingsFor;
const procResources = support.procResources;
const mismatchCleanupChild = support.mismatchCleanupChild;
const versionMismatchCleanupChild = support.versionMismatchCleanupChild;
const zeroHashMismatchChild = support.zeroHashMismatchChild;
const nonzeroHashMismatchChild = support.nonzeroHashMismatchChild;
const runQuietChild = support.runQuietChild;

test "shm_pool: generation exhaustion and epoch reset restores capacity while invalidating stale tokens across multi-queue" {
    var pool = try testPool(8);
    defer deinitTestPool(&pool);
    pool.header.lend_queue_count = 4;
    for (0..4) |q| {
        const queue = &pool.header.lend_queues[q];
        queue.chunk_base = @as(u32, @intCast(100 + q * 100));
        queue.chunk_count = 4;
    }
    pool.lendInitStack();

    const token_q2 = pool.lendAcquireTokenForQueue(2) orelse return error.ShouldAcquire;
    try std.testing.expect(pool.lendReturnChunkForQueueWithGen(2, token_q2.chunk_idx, token_q2.generation));

    const q3 = &pool.header.lend_queues[3];
    const q3_slot = 3 * parent.MAX_LEND_STACK_PER_QUEUE;
    @atomicStore(u64, &pool.lend_stack[q3_slot], (@as(u64, 0x00ff_fffe) << 32) | parent.INVALID_CHUNK_U32, .release);
    q3.free_head.store(parent.packHead(1, @as(u32, @intCast(q3.chunk_base))), .release);
    q3.free_count.store(1, .release);

    const last_token = pool.lendAcquireTokenForQueue(3) orelse return error.ShouldAcquire;
    try std.testing.expectEqual(@as(u32, 0x00ff_ffff), last_token.generation);

    try std.testing.expect(pool.lendReturnChunkForQueueWithGen(3, last_token.chunk_idx, last_token.generation));

    try std.testing.expectEqual(@as(?parent.LendToken, null), pool.lendAcquireTokenForQueue(3));

    try std.testing.expect(!pool.lendClaimForTx(3, last_token.chunk_idx, 0x00ff_fffe));
    try std.testing.expect(!pool.lendReturnChunkForQueueWithGen(3, last_token.chunk_idx, 0x00ff_fffe));

    const total_reclaimed = pool.resetLendPool();
    try std.testing.expectEqual(@as(u32, 16), total_reclaimed);
    try std.testing.expectEqual(@as(u64, 2), q3.epoch.load(.acquire));
    try std.testing.expectEqual(@as(u32, 4), q3.free_count.load(.acquire));

    const fresh_token = pool.lendAcquireTokenForQueue(3) orelse return error.ShouldAcquire;
    try std.testing.expectEqual(@as(u32, 2), fresh_token.generation);

    try std.testing.expect(!pool.lendClaimForTx(3, fresh_token.chunk_idx, 0x00ff_ffff));
    try std.testing.expect(!pool.lendReturnChunkForQueueWithGen(3, fresh_token.chunk_idx, 0x00ff_ffff));

    try std.testing.expect(pool.lendClaimForTx(3, fresh_token.chunk_idx, fresh_token.generation));
    try std.testing.expect(pool.lendReturnInFlightWithGen(3, fresh_token.chunk_idx, fresh_token.generation));
    try std.testing.expectEqual(@as(u32, 4), q3.free_count.load(.acquire));
}

test "shm_pool: disabled lend queue clears stale free count" {
    var pool = try testPool(8);
    defer deinitTestPool(&pool);
    pool.header.lend_queue_count = 1;
    const queue = &pool.header.lend_queues[0];
    queue.chunk_count = 0;
    queue.free_count.store(3, .release);
    pool.lendInitStackForQueue(0);
    try std.testing.expectEqual(@as(u32, 0), queue.free_count.load(.acquire));
    try std.testing.expectEqual(parent.INVALID_LENT_CHUNK, queue.free_head.load(.acquire));
}

test "shm_pool: invalid lend geometry cannot cross queue or sentinel bounds" {
    var pool = try testPool(8);
    defer deinitTestPool(&pool);
    pool.header.lend_queue_count = 1;
    const queue = &pool.header.lend_queues[0];
    queue.chunk_base = 100;
    queue.chunk_count = parent.MAX_LEND_STACK_PER_QUEUE + 1;
    pool.lendInitStackForQueue(0);
    try std.testing.expectEqual(@as(u32, 0), queue.free_count.load(.acquire));
    try std.testing.expectEqual(@as(?u64, null), pool.lendAcquireChunkForQueue(0));
    try std.testing.expectEqual(@as(u32, 0), pool.resetLendPool());
    queue.chunk_base = parent.INVALID_CHUNK_U32 - 1;
    queue.chunk_count = 2;
    pool.lendInitStackForQueue(0);
    pool.lendReturnChunkForQueue(0, parent.INVALID_CHUNK_U32 - 1);
    try std.testing.expectEqual(@as(u32, 0), queue.free_count.load(.acquire));
    try std.testing.expectEqual(@as(?u64, null), pool.lendAcquireChunkForQueue(0));
}

test "shm_pool: auditLendQueue accounts for every chunk across transitions and anomalies" {
    var pool = try testPool(8);
    defer deinitTestPool(&pool);
    pool.header.lend_queue_count = 1;
    const queue = &pool.header.lend_queues[0];
    queue.chunk_base = 50;
    queue.chunk_count = 4;
    pool.lendInitStackForQueue(0);

    var audit = pool.auditQueue(0) orelse return error.ShouldAudit;
    try std.testing.expectEqual(@as(u32, 4), audit.free);
    try std.testing.expectEqual(@as(u32, 4), audit.total_accounted);
    try std.testing.expectEqual(@as(u32, 4), audit.chunk_count);

    // 借出一个 chunk：状态变为 app_borrowed
    const t0 = pool.lendAcquireTokenForQueue(0) orelse return error.ShouldAcquire;
    audit = pool.auditQueue(0) orelse return error.ShouldAudit;
    try std.testing.expectEqual(@as(u32, 3), audit.free);
    try std.testing.expectEqual(@as(u32, 1), audit.app_borrowed);
    try std.testing.expectEqual(@as(u32, 4), audit.total_accounted);

    // 迁移 app_borrowed -> protocol_owned
    try std.testing.expect(pool.transitionChunkState(0, t0.chunk_idx, t0.generation, .app_borrowed, .protocol_owned, 42, 1));
    audit = pool.auditQueue(0) orelse return error.ShouldAudit;
    try std.testing.expectEqual(@as(u32, 1), audit.protocol_owned);
    try std.testing.expectEqual(@as(u32, 0), audit.app_borrowed);
    try std.testing.expectEqual(@as(u32, 4), audit.total_accounted);

    // 非法迁移：从 .app_borrowed 应当失败（当前处于 protocol_owned）
    try std.testing.expect(!pool.transitionChunkState(0, t0.chunk_idx, t0.generation, .app_borrowed, .tx_submitted, 42, 1));

    // 迁移 protocol_owned -> tx_submitted -> cq_completed
    try std.testing.expect(pool.transitionChunkState(0, t0.chunk_idx, t0.generation, .protocol_owned, .tx_submitted, 42, 1));
    try std.testing.expect(pool.transitionChunkState(0, t0.chunk_idx, t0.generation, .tx_submitted, .cq_completed, 42, 1));

    // 从在途状态归还：完成并回到 free
    try std.testing.expect(pool.lendReturnInFlightWithGen(0, t0.chunk_idx, t0.generation));
    audit = pool.auditQueue(0) orelse return error.ShouldAudit;
    try std.testing.expectEqual(@as(u32, 4), audit.free);
    try std.testing.expectEqual(@as(u32, 4), audit.total_accounted);

    // 异常测试：跨 generation 归还被拒绝
    try std.testing.expect(!pool.lendReturnChunkForQueueWithGen(0, t0.chunk_idx, t0.generation + 99));
    audit = pool.auditQueue(0) orelse return error.ShouldAudit;
    try std.testing.expect(audit.cross_gen_returns >= 1);

    // 越界归还被拒绝
    try std.testing.expect(!pool.lendReturnChunkForQueueWithGen(0, 99999, 1));
    audit = pool.auditQueue(0) orelse return error.ShouldAudit;
    try std.testing.expect(audit.out_of_bounds_chunks >= 1);

    // 未知队列归还被拒绝
    try std.testing.expect(!pool.lendReturnChunkForQueueWithGen(99, t0.chunk_idx, 1));
    audit = pool.auditQueue(0) orelse return error.ShouldAudit;
    try std.testing.expect(audit.unknown_queue_returns >= 1);
    try std.testing.expectEqual(@as(u32, 4), audit.unique_identities);

    // 空闲链计数不一致的异常检测
    const saved_head = queue.free_head.load(.acquire);
    queue.free_head.store(parent.packHead(parent.INVALID_CHUNK_U32, 0), .release);
    audit = pool.auditQueue(0) orelse return error.ShouldAudit;
    try std.testing.expect(audit.cycles_detected >= 1);
    queue.free_head.store(saved_head, .release);
}

test "shm_pool: rx reservation does not publish before commit" {
    var pool = try testPool(4);
    defer deinitTestPool(&pool);

    var reservation = pool.rxReserve() orelse return error.TestUnexpectedResult;
    var out: ShmDescriptor = undefined;

    try std.testing.expect(!pool.rxPop(&out));

    try std.testing.expect(reservation.commit(testDescriptor(7)));
    try std.testing.expect(pool.rxPop(&out));
    try std.testing.expectEqual(@as(u64, 7), out.conn_id);
}

test "shm_pool: rx reservation cancel leaves slot available" {
    var pool = try testPool(4);
    defer deinitTestPool(&pool);

    var cancelled = pool.rxReserve() orelse return error.TestUnexpectedResult;
    cancelled.cancel();

    var reservation = pool.rxReserve() orelse return error.TestUnexpectedResult;
    try std.testing.expect(reservation.commit(testDescriptor(11)));

    var out: ShmDescriptor = undefined;
    try std.testing.expect(pool.rxPop(&out));
    try std.testing.expectEqual(@as(u64, 11), out.conn_id);
}

test "shm_pool: rx reservation returns null when ring is full" {
    var pool = try testPool(4);
    defer deinitTestPool(&pool);

    for (0..4) |index| {
        var reservation = pool.rxReserve() orelse return error.TestUnexpectedResult;
        try std.testing.expect(reservation.commit(testDescriptor(@intCast(index))));
    }

    try std.testing.expect(pool.rxReserve() == null);
}

test "shm_pool: commit reports false when target sub-ring is full and can be retried" {
    // P2 回归：rxReserve 只保证聚合环未满；目标 shard 满时 commit 必须
    // 返回 false（描述符未入环），调用方据此归还缓冲区引用。
    var pool = try testPool(4); // sub_ring_capacity = 4/4 = 1
    defer deinitTestPool(&pool);

    var first = pool.rxReserve() orelse return error.TestUnexpectedResult;
    try std.testing.expect(first.commit(testDescriptor(1))); // shard 1

    var second = pool.rxReserve() orelse return error.TestUnexpectedResult;
    // 聚合占用 1/4 未满，但 shard 1（sub_cap=1）已满 → false，可重试
    try std.testing.expect(!second.commit(testDescriptor(5))); // 5%4=1 同 shard
    // 改投空闲 shard → 成功
    try std.testing.expect(second.commit(testDescriptor(2))); // 2%4=2

    var out: ShmDescriptor = undefined;
    try std.testing.expect(pool.rxPop(&out));
    try std.testing.expectEqual(@as(u64, 1), out.conn_id);
    try std.testing.expect(pool.rxPop(&out));
    try std.testing.expectEqual(@as(u64, 2), out.conn_id);
}

test "shm_pool: observed shared locks include allocator and each ring direction" {
    var pool = try testPool(4);
    defer deinitTestPool(&pool);

    try std.testing.expect(!pool.hasObservedSharedLock());
    const locks = [_]*std.atomic.Value(bool){
        &pool.header.alloc_lock,
        &pool.rx_sub_rings[0].push_lock,
        &pool.rx_sub_rings[0].drain_lock,
        &pool.udp_rx_sub_rings[0].push_lock,
        &pool.udp_rx_sub_rings[0].drain_lock,
    };
    for (locks) |lock| {
        lock.store(true, .release);
        try std.testing.expect(pool.hasObservedSharedLock());
        try std.testing.expect(lock.load(.acquire));
        lock.store(false, .release);
    }
    try std.testing.expect(!pool.hasObservedSharedLock());
}

test "shm_pool: breakStuck lock helpers clear cross-process lock words" {
    // P2 崩溃恢复逃生门：仅限 supervisor + quiescence（见函数文档），
    // 本测试只验证锁位清零语义。
    var pool = try testPool(4);
    defer deinitTestPool(&pool);

    pool.header.alloc_lock.store(true, .release);
    pool.rx_sub_rings[0].push_lock.store(true, .release);
    pool.rx_sub_rings[0].drain_lock.store(true, .release);
    pool.udp_rx_sub_rings[0].push_lock.store(true, .release);

    // 无主持锁（holder=0）：breakStuckPoolLocks 应判定为可救援并清零，返回 true。
    try std.testing.expect(pool.breakStuckPoolLocks());
    pool.breakStuckShardLocks();

    try std.testing.expect(!pool.header.alloc_lock.load(.acquire));
    try std.testing.expect(!pool.rx_sub_rings[0].push_lock.load(.acquire));
    try std.testing.expect(!pool.rx_sub_rings[0].drain_lock.load(.acquire));
    try std.testing.expect(!pool.udp_rx_sub_rings[0].push_lock.load(.acquire));
}

test "shm_pool: rxPushShardDetailed distinguishes ok/ring_full/lock_contended (B0)" {
    // B0 计数契约基础：lock_contended（push_lock 争用）须与 ring_full（背压）可区分，
    // 上层 recordDeliveryPushFailure 据此分离计数。持锁判定先于环满判定。
    var pool = try testPool(64);
    defer deinitTestPool(&pool);
    const cap = pool.header.sub_ring_capacity;
    try std.testing.expect(cap > 0);
    // ok：空环首写
    try std.testing.expectEqual(ShmPool.PushResult.ok, pool.rxPushShardDetailed(0, testDescriptor(1)));
    // 填满 shard 0 sub-ring（已写 1，再写 cap-1 个）
    var i: usize = 1;
    while (i < cap) : (i += 1) {
        try std.testing.expectEqual(ShmPool.PushResult.ok, pool.rxPushShardDetailed(0, testDescriptor(100 + i)));
    }
    // ring_full：环满后再写
    try std.testing.expectEqual(ShmPool.PushResult.ring_full, pool.rxPushShardDetailed(0, testDescriptor(999)));
    // lock_contended：持锁时 tryLockBounded 失败（即使环满也先判锁）
    pool.rx_sub_rings[0].push_lock.store(true, .release);
    try std.testing.expectEqual(ShmPool.PushResult.lock_contended, pool.rxPushShardDetailed(0, testDescriptor(1000)));
    pool.rx_sub_rings[0].push_lock.store(false, .release);
}

test "shm_pool: rxPushShardBatch empty batch is a no-op (B1)" {
    // B1 批量发布契约：空批不持锁、不推进写游标，返回 ok。
    var pool = try testPool(64);
    defer deinitTestPool(&pool);
    const empty: []const ShmDescriptor = &.{};
    const res = pool.rxPushShardBatch(0, empty);
    try std.testing.expectEqual(@as(usize, 0), res.pushed);
    try std.testing.expectEqual(ShmPool.PushResult.ok, res.status);
    try std.testing.expectEqual(@as(u64, 0), pool.rx_sub_rings[0].write_index.load(.monotonic));
}

test "shm_pool: rxPushShardBatch full push preserves order and advances write_index (B1)" {
    // 全推：空环一次持锁写整批，描述符按数组序入环，消费端顺序不变。
    var pool = try testPool(64);
    defer deinitTestPool(&pool);
    var descs: [8]ShmDescriptor = undefined;
    for (&descs, 0..) |*d, i| d.* = testDescriptor(1000 + i);
    const res = pool.rxPushShardBatch(0, &descs);
    try std.testing.expectEqual(@as(usize, 8), res.pushed);
    try std.testing.expectEqual(ShmPool.PushResult.ok, res.status);
    try std.testing.expectEqual(@as(u64, 8), pool.rx_sub_rings[0].write_index.load(.monotonic));
    var out: [8]ShmDescriptor = undefined;
    const n = pool.drainRxRingForWorker(null, &out);
    try std.testing.expectEqual(@as(usize, 8), n);
    for (out[0..n], 0..) |d, i| try std.testing.expectEqual(@as(u64, 1000 + i), d.conn_id);
}

test "shm_pool: rxPushShardBatch partial push reports ring_full with committed prefix (B1)" {
    // 部分成功：avail=2 时推 5 个→pushed=2/status=ring_full，仅前缀入环（顺序）。
    // 上层据此只对已发布前缀 committed/通知/记账，其余回退。
    var pool = try testPool(64);
    defer deinitTestPool(&pool);
    const cap = pool.header.sub_ring_capacity;
    try std.testing.expect(cap >= 4);
    var i: usize = 0;
    while (i < cap - 2) : (i += 1) {
        try std.testing.expectEqual(ShmPool.PushResult.ok, pool.rxPushShardDetailed(0, testDescriptor(i)));
    }
    var descs: [5]ShmDescriptor = undefined;
    for (&descs, 0..) |*d, k| d.* = testDescriptor(2000 + k);
    const res = pool.rxPushShardBatch(0, &descs);
    try std.testing.expectEqual(@as(usize, 2), res.pushed);
    try std.testing.expectEqual(ShmPool.PushResult.ring_full, res.status);
    try std.testing.expectEqual(@as(u64, cap), pool.rx_sub_rings[0].write_index.load(.monotonic));
    var out: [32]ShmDescriptor = undefined;
    const n = pool.drainRxRingForWorker(null, &out);
    try std.testing.expectEqual(@as(usize, cap), n);
    try std.testing.expectEqual(@as(u64, 2000), out[cap - 2].conn_id);
    try std.testing.expectEqual(@as(u64, 2001), out[cap - 1].conn_id);
}

test "shm_pool: rxPushShardBatch on full ring pushes nothing (B1)" {
    // 满环：avail=0→pushed=0/status=ring_full，写游标不动。
    var pool = try testPool(64);
    defer deinitTestPool(&pool);
    const cap = pool.header.sub_ring_capacity;
    var i: usize = 0;
    while (i < cap) : (i += 1) {
        try std.testing.expectEqual(ShmPool.PushResult.ok, pool.rxPushShardDetailed(0, testDescriptor(i)));
    }
    var descs: [3]ShmDescriptor = undefined;
    for (&descs, 0..) |*d, k| d.* = testDescriptor(3000 + k);
    const res = pool.rxPushShardBatch(0, &descs);
    try std.testing.expectEqual(@as(usize, 0), res.pushed);
    try std.testing.expectEqual(ShmPool.PushResult.ring_full, res.status);
    try std.testing.expectEqual(@as(u64, cap), pool.rx_sub_rings[0].write_index.load(.monotonic));
}

test "shm_pool: rxPushShardBatch lock_contended precedes ring_full (B1)" {
    // 锁争用优先：持锁时即使空环也返回 lock_contended（与 rxPushShardDetailed 同序）。
    var pool = try testPool(64);
    defer deinitTestPool(&pool);
    var descs: [3]ShmDescriptor = undefined;
    for (&descs, 0..) |*d, k| d.* = testDescriptor(4000 + k);
    pool.rx_sub_rings[0].push_lock.store(true, .release);
    const res = pool.rxPushShardBatch(0, &descs);
    try std.testing.expectEqual(@as(usize, 0), res.pushed);
    try std.testing.expectEqual(ShmPool.PushResult.lock_contended, res.status);
    pool.rx_sub_rings[0].push_lock.store(false, .release);
    const res2 = pool.rxPushShardBatch(0, &descs);
    try std.testing.expectEqual(@as(usize, 3), res2.pushed);
    try std.testing.expectEqual(ShmPool.PushResult.ok, res2.status);
}

test "shm_pool: rxPushShardBatch maps shard_idx modulo pool shard_count (B1)" {
    // 兼容默认 shard_count=4：shard 0/4 同落 sub-ring 0，shard 1 落 sub-ring 1；
    // 动态池则按各自 header.shard_count 取模。
    var pool = try testPool(64);
    defer deinitTestPool(&pool);
    var d0: [2]ShmDescriptor = .{ testDescriptor(5000), testDescriptor(5001) };
    var d4: [2]ShmDescriptor = .{ testDescriptor(5002), testDescriptor(5003) };
    const r0 = pool.rxPushShardBatch(0, &d0);
    const r4 = pool.rxPushShardBatch(4, &d4);
    try std.testing.expectEqual(@as(usize, 2), r0.pushed);
    try std.testing.expectEqual(@as(usize, 2), r4.pushed);
    try std.testing.expectEqual(@as(u64, 4), pool.rx_sub_rings[0].write_index.load(.monotonic));
    try std.testing.expectEqual(@as(u64, 0), pool.rx_sub_rings[1].write_index.load(.monotonic));
    var d1: [1]ShmDescriptor = .{testDescriptor(5004)};
    const r1 = pool.rxPushShardBatch(1, &d1);
    try std.testing.expectEqual(@as(usize, 1), r1.pushed);
    try std.testing.expectEqual(@as(u64, 1), pool.rx_sub_rings[1].write_index.load(.monotonic));
}

test "shm_pool: repairTxBatchClaimant trims dead claimant's unpublished tail" {
    // P1-ABI-2026-10 崩溃冻结窗口：生产者 CAS 预留 2 槽后崩溃，
    // 仅发布第 0 槽，写游标停在 +2。消费端应先拿到就绪前缀，
    // 再在下一次消费时惰性定稿死槽（回退写游标至读游标、清零 claimant）。
    var pool = try testPool(8);
    defer deinitTestPool(&pool);

    // 确认已死的 claimant：processIsAlive 对 pid<=0 恒返 false（与 ESRCH 同一门控
    // 分支），用 -1 作为确定性“已死”信号，避免 fork 重复 --listen=- 协议 fd。
    const dead_pid: i32 = -1;
    try std.testing.expect(!parent.processIsAlive(dead_pid));

    const mask = pool.header.ring_mask;
    const w0 = pool.header.tx_write_index.load(.monotonic); // 0
    // 发布 slot0（pos=w0），slot1（pos=w0+1）保持未发布。
    const slot0 = &pool.tx_ring[w0 & mask];
    slot0.desc = testDescriptor(111);
    slot0.sequence.store(w0 + 1, .release);
    // 模拟已 CAS 预留 2 槽：写游标 +2，claimant = 死 pid。
    pool.header.tx_write_index.store(w0 + 2, .release);
    pool.header.tx_batch_claimant.store(parent.encodeLockHolder(dead_pid), .release);

    // 第一次：应消费就绪前缀 slot0（不触发定稿）。
    var out: [4]ShmDescriptor = undefined;
    const got = pool.txPopBatch(out[0..]);
    try std.testing.expectEqual(@as(usize, 1), got);
    try std.testing.expectEqual(@as(u64, 111), out[0].conn_id);

    // 第二次：队首未就绪且 claimant 已死 → 惰性定稿，回退写游标至读游标。
    const got2 = pool.txPopBatch(out[0..]);
    try std.testing.expectEqual(@as(usize, 0), got2);
    try std.testing.expectEqual(
        pool.header.tx_read_index.load(.monotonic),
        pool.header.tx_write_index.load(.monotonic),
    );
    try std.testing.expectEqual(@as(u64, 0), pool.header.tx_batch_claimant.load(.monotonic));
}

test "shm_pool: repairTxBatchClaimant is no-op when claimant still alive" {
    // claimant = 当前存活进程 → 不可回退（正常在途发布）。
    var pool = try testPool(8);
    defer deinitTestPool(&pool);

    const mask = pool.header.ring_mask;
    const w0 = pool.header.tx_write_index.load(.monotonic);
    // 预留 2 槽、均不发布，claimant = 本进程（存活）。
    pool.header.tx_write_index.store(w0 + 2, .release);
    pool.header.tx_batch_claimant.store(parent.encodeLockHolder(std.c.getpid()), .release);

    try std.testing.expect(!pool.repairTxBatchClaimant());
    // 写游标与 claimant 均不变。
    try std.testing.expectEqual(w0 + 2, pool.header.tx_write_index.load(.monotonic));
    try std.testing.expect(pool.header.tx_batch_claimant.load(.monotonic) != 0);
    _ = mask;
}

test "shm_pool: repairCloseBatchClaimant trims dead claimant's unpublished tail" {
    // F1（与 tx 环同构）：Close 生产者 CAS 预留 2 槽后崩溃，仅发布第 0 槽，
    // 写游标停在 +2。消费端先取就绪前缀，下一次消费时惰性定稿死槽。
    var pool = try testPool(8);
    defer deinitTestPool(&pool);

    const dead_pid: i32 = -1;
    try std.testing.expect(!parent.processIsAlive(dead_pid));

    const mask = pool.header.lifecycle_ring_mask;
    const w0 = pool.header.close_write_index.load(.monotonic); // 0
    const slot0 = &pool.close_ring[w0 & mask];
    slot0.conn_id = 999;
    slot0.sequence.store(w0 + 1, .release);
    pool.header.close_write_index.store(w0 + 2, .release);
    pool.header.close_batch_claimant.store(parent.encodeLockHolder(dead_pid), .release);

    var out: [4]u64 = undefined;
    const got = pool.closePopBatch(out[0..]);
    try std.testing.expectEqual(@as(usize, 1), got);
    try std.testing.expectEqual(@as(u64, 999), out[0]);

    // 第二次：队首未就绪且 claimant 已死 → 惰性定稿，回退写游标至读游标。
    const got2 = pool.closePopBatch(out[0..]);
    try std.testing.expectEqual(@as(usize, 0), got2);
    try std.testing.expectEqual(
        pool.header.close_read_index.load(.monotonic),
        pool.header.close_write_index.load(.monotonic),
    );
    try std.testing.expectEqual(@as(u64, 0), pool.header.close_batch_claimant.load(.monotonic));
}

test "shm_pool: repairCloseBatchClaimant is no-op when claimant still alive" {
    // F1: claimant = 当前存活进程 → 不可回退（正常在途发布）。
    var pool = try testPool(8);
    defer deinitTestPool(&pool);

    const w0 = pool.header.close_write_index.load(.monotonic);
    pool.header.close_write_index.store(w0 + 2, .release);
    pool.header.close_batch_claimant.store(parent.encodeLockHolder(std.c.getpid()), .release);

    try std.testing.expect(!pool.repairCloseBatchClaimant());
    try std.testing.expectEqual(w0 + 2, pool.header.close_write_index.load(.monotonic));
    try std.testing.expect(pool.header.close_batch_claimant.load(.monotonic) != 0);
}

test "shm_pool: releaseBuffer guards against refcount underflow on double release" {
    // F2: 重复归还不得把 refcount 从 0 fetchSub 回绕为 0xFFFFFFFF，
    // 也不得重复入 free 栈（否则 buffer 双重回收→数据破坏）。
    var pool = try testPool(16);
    defer deinitTestPool(&pool);

    const buf = pool.allocBuffer().?; // refcount=1
    pool.releaseBuffer(buf); // →0，回收
    try std.testing.expectEqual(@as(u32, 0), pool.ref_counts[buf].load(.acquire));
    const top_after = pool.header.free_stack_top;

    // 二次归还：refcount 已为 0 → 拒绝递减，不回绕、不重复入栈。
    pool.releaseBuffer(buf);
    try std.testing.expectEqual(@as(u32, 0), pool.ref_counts[buf].load(.acquire));
    try std.testing.expectEqual(top_after, pool.header.free_stack_top);

    // 批量路径同防护：对同一 buf 二次批量归还也不得回绕。
    const ids = [_]u32{buf};
    pool.releaseBufferBatch(&ids);
    try std.testing.expectEqual(@as(u32, 0), pool.ref_counts[buf].load(.acquire));
}

test "shm_pool: poolRegionOffsets is the single source of truth for mapped layout" {
    // F3: poolRegionOffsets 必须与 createOrOpen 实际映射、calculateRequiredSize
    // 权威输出完全同源；区域偏移单调递增且 64 对齐。
    const buffer_count: u32 = 64;
    const buffer_size: u32 = 2048;
    const ring_capacity: u32 = 16;
    const ctrl_cap = shm_control.AppControlShm.RING_CAPACITY;
    const reg = parent.ShmPool.poolRegionOffsets(buffer_count, buffer_size, ring_capacity, ctrl_cap);

    // 与 size 公式同源（同一函数派生，必须相等）。
    try std.testing.expectEqual(
        parent.ShmPool.calculateRequiredSizeWithControlCapacity(buffer_count, buffer_size, ring_capacity, ctrl_cap),
        reg.total_size,
    );

    // 偏移单调递增 + 64 对齐（header 之后起）。
    const seq = [_]usize{ reg.rx_sub_rings, reg.udp_rx_sub_rings, reg.rx_ring, reg.tx_ring, reg.ref_counts, reg.free_stack, reg.lend_stack, reg.close_ring, reg.udp_rx_ring, reg.buffers, reg.control_shm };
    var prev_hdr = std.mem.alignForward(usize, @sizeOf(parent.ShmPoolHeader), 64);
    try std.testing.expectEqual(prev_hdr, reg.rx_sub_rings);
    for (seq) |off| {
        try std.testing.expectEqual(@as(usize, 0), off % 64);
        try std.testing.expect(off >= prev_hdr);
        prev_hdr = off;
    }
    try std.testing.expect(reg.control_shm + 1 <= reg.total_size);

    // 与实际 createOrOpen 映射交叉校验：header→rx_ring 基址差、control_shm 偏移一致。
    var pool = try ShmPool.createOrOpenWithControlCapacityUsingAllocator(
        "/dev/shm/zlstack_abi_region_offsets_test",
        buffer_count,
        buffer_size,
        ring_capacity,
        ctrl_cap,
        shm_control.SHM_ABI_VERSION_1,
        true,
        std.testing.allocator,
    );
    defer {
        pool.unlink();
        pool.close();
    }
    const base = @intFromPtr(pool.header);
    try std.testing.expectEqual(reg.rx_ring, @intFromPtr(pool.rx_ring.ptr) - base);
    try std.testing.expectEqual(reg.buffers, @intFromPtr(pool.buffers.ptr) - base);
    try std.testing.expectEqual(reg.control_shm, pool.control_shm_offset);
    try std.testing.expectEqual(reg.total_size, pool.mapped_size);
}

test "shm_pool: drain index anomaly recovery releases pending buffers (no leak)" {
    // P1-ABI-2026-10 t3：sub-ring 写游标异常（diff>cap）时，丢弃待处理描述符前
    // 归还其 SHM buffer，杜绝泄漏；跳过 refcount==0 陈槽防重复归还。
    var pool = try testPool(8);
    defer deinitTestPool(&pool);

    const buf = pool.allocBuffer().?; // refcount=1
    try std.testing.expect(pool.rxPushShard(0, .{
        .conn_id = 0,
        .buf_index = buf,
        .offset = 0,
        .len = 0,
        .flags = ShmDescriptor.FLAG_CONNECTED,
    }));

    const free_before = pool.header.free_stack_top;
    // 注入异常：shard 0 写游标跳到 read + sub_cap + 2（diff > sub_cap=2）。
    const sub = &pool.rx_sub_rings[0];
    const r = sub.read_index.load(.monotonic);
    sub.write_index.store(r + pool.header.sub_ring_capacity + 2, .release);

    var out: [4]ShmDescriptor = undefined;
    const got = pool.drainRxRingForWorker(null, out[0..]);
    try std.testing.expectEqual(@as(usize, 0), got); // 异常分片被重置，不产出
    // 泄漏的 buffer 已被归还：free 栈 +1，refcount 归零。
    try std.testing.expectEqual(free_before + 1, pool.header.free_stack_top);
    try std.testing.expectEqual(@as(u32, 0), pool.ref_counts[buf].load(.acquire));
    // 重置后队列恢复空（read==write）。
    try std.testing.expectEqual(sub.write_index.load(.monotonic), sub.read_index.load(.monotonic));
}

test "shm_pool: SlabClass sizing and alloc / slice / release lifecycle" {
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

test "shm_pool: ShmPool allocBufferBatch and releaseBufferBatch" {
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

test "shm_pool: ShmPool txPushBatch and txPopBatch" {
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

test "shm_pool: P0-TASK17 lifecycle close ring" {
    var pool = try testPool(8);
    defer deinitTestPool(&pool);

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

test "shm_pool: ShmPool rxPushShard and drainRxRingForWorker SPSC sub-rings" {
    var pool = try testPool(16); // 16 capacity -> sub_cap = 4 per shard
    defer deinitTestPool(&pool);

    // Shard 0 推入 2 个条目
    try std.testing.expect(pool.rxPushShard(0, testDescriptor(200)));
    try std.testing.expect(pool.rxPushShard(0, testDescriptor(201)));

    // Shard 1 推入 1 个条目
    try std.testing.expect(pool.rxPushShard(1, testDescriptor(202)));

    // Shard 3 推入 1 个条目
    try std.testing.expect(pool.rxPushShard(3, testDescriptor(203)));

    try std.testing.expectEqual(@as(u64, 4), pool.rxRingOccupancy());

    // Worker 0 排空（应优先 Sub-Ring 0）
    var out_descs: [8]ShmDescriptor = undefined;
    const popped = pool.drainRxRingForWorker(0, &out_descs);
    try std.testing.expectEqual(@as(usize, 4), popped);
    try std.testing.expectEqual(@as(u64, 200), out_descs[0].conn_id);
    try std.testing.expectEqual(@as(u64, 201), out_descs[1].conn_id);
    try std.testing.expectEqual(@as(u64, 202), out_descs[2].conn_id);
    try std.testing.expectEqual(@as(u64, 203), out_descs[3].conn_id);

    try std.testing.expectEqual(@as(u64, 0), pool.rxRingOccupancy());
}

test "shm_pool: ShmPool AppControlShm mapping and initialization" {
    var pool = try testPool(8);
    defer deinitTestPool(&pool);

    try std.testing.expect(pool.control_shm_offset > 0);
    try std.testing.expectEqual(@as(u64, 0), pool.control_shm.accept_write_index.load(.monotonic));
    try std.testing.expectEqual(@as(u64, 0), pool.control_shm.accept_read_index.load(.monotonic));
    try std.testing.expectEqual(@as(u64, 0), pool.control_shm.close_write_index.load(.monotonic));
    try std.testing.expectEqual(@as(u64, 0), pool.control_shm.close_read_index.load(.monotonic));
}

test "shm_pool: custom path allocator is used consistently on successful close" {
    const path = "/dev/shm/zlstack_abi_path_allocator_test";
    var pool = try ShmPool.createOrOpenWithControlCapacityUsingAllocator(path, 4, 64, 4, shm_control.AppControlShm.RING_CAPACITY, shm_control.SHM_ABI_VERSION_1, true, std.testing.allocator);
    defer {
        pool.unlink();
        pool.close();
    }
    try std.testing.expectEqualStrings(path, pool.hugepage_path);
}

test "shm_pool: exclusive creator refuses to replace a live pool" {
    var path_buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "/dev/shm/zlstack_abi_exclusive_{d}", .{std.os.linux.getpid()});
    var first = try ShmPool.createExclusiveWithControlCapacity(path, 4, 64, 4, shm_control.AppControlShm.RING_CAPACITY, shm_control.SHM_ABI_VERSION_1);
    defer deinitTestPool(&first);
    first.header.free_stack_top = 2;
    try std.testing.expectError(error.AlreadyExists, ShmPool.createExclusiveWithControlCapacity(path, 4, 64, 4, shm_control.AppControlShm.RING_CAPACITY, shm_control.SHM_ABI_VERSION_1));
    try std.testing.expectEqual(@as(u32, 2), first.header.free_stack_top);
}

test "shm_pool: allocator rejects corrupted shared free stack metadata" {
    const testing = std.testing;
    var pool = try testPool(8);
    defer deinitTestPool(&pool);

    pool.header.free_stack_top = 0xFFFF;
    try testing.expect(pool.allocBufferWithWatermark(false) == null);
    try testing.expect(pool.allocBufferWithWatermark(true) == null);
    var bufs: [4]u32 = undefined;
    try testing.expectEqual(@as(usize, 0), pool.allocBufferBatch(&bufs, true));

    pool.header.free_stack_top = 1;
    pool.free_stack[0] = 0xFFFF;
    try testing.expect(pool.allocBufferWithWatermark(true) == null);
    try testing.expectEqual(@as(usize, 0), pool.allocBufferBatch(&bufs, true));
}

test "shm_pool: ring operations use trusted geometry when shared header is mutated" {
    const testing = std.testing;
    var pool = try testPool(64);
    defer deinitTestPool(&pool);

    pool.header.ring_capacity = 1;
    pool.header.ring_mask = 0xFFFF;
    pool.header.sub_ring_capacity = 1;
    pool.header.sub_ring_mask = 0xFFFF;
    pool.header.udp_sub_ring_capacity = 1;
    pool.header.udp_sub_ring_mask = 0xFFFF;
    pool.header.lifecycle_ring_capacity = 1;
    pool.header.lifecycle_ring_mask = 0xFFFF;

    try testing.expectEqual(ShmPool.PushResult.ok, pool.rxPushShardDetailed(0, testDescriptor(7)));
    var out: [4]ShmDescriptor = undefined;
    const n = pool.drainRxRingForWorker(null, &out);
    try testing.expectEqual(@as(usize, 1), n);
    try testing.expectEqual(@as(u64, 7), out[0].conn_id);

    try testing.expect(pool.txPush(testDescriptor(8)));
    var got: ShmDescriptor = undefined;
    try testing.expect(pool.txPop(&got));
    try testing.expectEqual(@as(u64, 8), got.conn_id);
}

test "shm_pool: dynamic shard table supports 8 dedicated RX/UDP sub-rings without 4-shard aliasing" {
    const path = "/dev/shm/zlstack_abi_dynamic_shards8_test";
    _ = std.os.linux.unlink(path);
    var pool = try ShmPool.createOrOpenWithShards(path, 64, 64, 64, 8, true);
    defer {
        pool.unlink();
        pool.close();
    }
    try std.testing.expectEqual(@as(usize, 8), pool.rx_sub_rings.len);
    try std.testing.expectEqual(@as(usize, 8), pool.udp_rx_sub_rings.len);
    try std.testing.expectEqual(@as(u32, 8), pool.header.shard_count);
    try std.testing.expectEqual(@as(u32, 8), pool.sub_ring_capacity);
    try std.testing.expectEqual(@as(usize, 8 * parent.DEFAULT_UDP_SUB_RING_CAPACITY), pool.udp_rx_ring.len);

    try std.testing.expect(pool.rxPushShard(7, testDescriptor(700)));
    try std.testing.expectEqual(@as(u64, 1), pool.rx_sub_rings[7].write_index.load(.monotonic));
    try std.testing.expectEqual(@as(u64, 0), pool.rx_sub_rings[3].write_index.load(.monotonic));
    var out: [2]ShmDescriptor = undefined;
    try std.testing.expectEqual(@as(usize, 1), pool.drainRxRingForWorker(7, &out));
    try std.testing.expectEqual(@as(u64, 700), out[0].conn_id);

    var udp_desc = std.mem.zeroes(parent.ShmUdpDesc);
    udp_desc.slot_id = 9;
    udp_desc.dst_port = 9443;
    try std.testing.expect(pool.udpPushShard(7, udp_desc));
    var udp_out: [1]parent.ShmUdpDesc = undefined;
    try std.testing.expectEqual(@as(usize, 1), pool.drainUdpSubRingForWorker(7, &udp_out));
    try std.testing.expectEqual(@as(u16, 9443), udp_out[0].dst_port);
    try std.testing.expectEqual(@as(u64, 0), pool.udp_rx_sub_rings[3].write_index.load(.monotonic));

    // 布局哈希按实际 shard 数区分。
    try std.testing.expect(pool.header.layout_hash == parent.computeLayoutHashForShards(8));
    try std.testing.expect(pool.header.layout_hash != parent.computeLayoutHash());
}

test "shm_pool: checked geometry rejects invalid shard counts" {
    const control_capacity = shm_control.AppControlShm.RING_CAPACITY;
    for ([_]usize{ 0, 3, 5, parent.MAX_SHM_SHARDS + 1 }) |shards| {
        try std.testing.expectError(error.InvalidShardCount, ShmPool.checkedPoolRegionOffsetsWithShards(4, 64, 64, control_capacity, shards));
    }
    try std.testing.expectError(error.InvalidRingCapacity, ShmPool.checkedPoolRegionOffsetsWithShards(4, 64, 4, control_capacity, 8));
}
