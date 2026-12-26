//! SHM 批量环崩溃冻结窗口惰性定稿（TX 环 / Close 环）。
// 自 shm_pool.zig 拆出（P1-ABI-2026-10 功能，原样迁移），以守源文件行数棘轮上限。
// 通过 ShmPool 方法 delegate 保持既有调用点 pool.repair*() 不变。

const std = @import("std");
const parent = @import("shm_pool.zig");
const ShmPool = parent.ShmPool;

/// 崩溃冻结窗口惰性定稿（P1-ABI-2026-10）。
/// 消费端观察到「队列非空但队首槽位未就绪」时调用：若 tx_batch_claimant
/// 记录的生产者进程已确认死亡，则把 tx_write_index 回退到最后一个连续就绪
/// 位置（截断未发布的死槽尾），使队列恢复可消费；崩溃者已分配但未发布的
/// buffer 由 Cascade Reaper 单独回收，本函数只消除冻结窗口、不动数据。
/// claimant 存活（正常在途发布）或无在途预留时为 no-op。多线程同进程生产者
/// 共享同一 pid，故写端发布成功后不清零 claimant（清零会误伤并发在途批次），
/// 仅在此处定稿后清零。返回 true = 已执行回退定稿。
pub fn repairTxBatchClaimant(self: *ShmPool) bool {
    const mask = self.ring_mask;
    const cap = self.ring_capacity;
    while (true) {
        const claimant = self.header.tx_batch_claimant.load(.acquire);
        const pid = parent.decodeLockHolderPid(claimant) orelse return false; // 无在途预留
        if (parent.processIsAlive(pid)) return false; // claimant 存活：正常在途，不可动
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
pub fn repairCloseBatchClaimant(self: *ShmPool) bool {
    const mask = self.lifecycle_ring_mask;
    const cap = self.lifecycle_ring_capacity;
    if (cap == 0) return false;
    while (true) {
        const claimant = self.header.close_batch_claimant.load(.acquire);
        const pid = parent.decodeLockHolderPid(claimant) orelse return false; // 无在途预留
        if (parent.processIsAlive(pid)) return false; // claimant 存活：正常在途，不可动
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
