//! SHM 收包环收割（RX / UDP sub-ring），从 shm_pool.zig 拆出以守行数上限。
//! 以 anytype 接收 ShmPool，避免与 shm_pool.zig 形成 import 环。
const std = @import("std");
const ipc = @import("ipc.zig");
const __shm_pool_types = @import("shm_pool_types.zig");

const ShmDescriptor = ipc.ShmDescriptor;
const ShmUdpDesc = __shm_pool_types.ShmUdpDesc;

pub fn drainRxRingForWorker(self: anytype, caller_worker_id: ?u16, out_descs: []ShmDescriptor) usize {
    if (out_descs.len == 0) return 0;
    const shard_count = self.rx_sub_rings.len;
    if (shard_count == 0) return 0;
    const sub_cap = self.sub_ring_capacity;
    const sub_mask = self.sub_ring_mask;
    const start_shard = if (caller_worker_id) |wid| (wid % shard_count) else 0;

    var total_popped: usize = 0;
    var step: usize = 0;
    while (step < shard_count and total_popped < out_descs.len) : (step += 1) {
        const s = (start_shard + step) % shard_count;
        const sub_ring = &self.rx_sub_rings[s];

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

pub fn drainUdpSubRingForWorker(self: anytype, caller_worker_id: ?u16, out_descs: []ShmUdpDesc) usize {
    if (out_descs.len == 0) return 0;
    const shard_count = self.udp_rx_sub_rings.len;
    if (shard_count == 0) return 0;
    const sub_cap = self.udp_sub_ring_capacity;
    const sub_mask = self.udp_sub_ring_mask;
    const start_shard = if (caller_worker_id) |wid| (wid % shard_count) else 0;

    var total_popped: usize = 0;
    var step: usize = 0;
    while (step < shard_count and total_popped < out_descs.len) : (step += 1) {
        const s = (start_shard + step) % shard_count;
        const sub_ring = &self.udp_rx_sub_rings[s];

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
