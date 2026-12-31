//! 冻结的 SHM 布局基线，用于拦截无意的布局漂移。
// 任何刻意的变更都必须提升 POOL_LAYOUT_VERSION / 控制 ABI 版本，
// 同步更新 contract manifest 并附上迁移说明。
// 这些断言让布局漂移在 Debug 与 ReleaseSafe 下直接失败。
const std = @import("std");
const testing = std.testing;

const shm_control = @import("shm_control.zig");
const shm_pool = @import("shm_pool.zig");

test "shm layout: ShmPoolHeader size and key offsets are frozen" {
    const H = shm_pool.ShmPoolHeader;
    try testing.expectEqual(@as(usize, 3328), @sizeOf(H));
    try testing.expectEqual(@as(usize, 64), @alignOf(H));

    try testing.expectEqual(@as(usize, 0), @offsetOf(H, "magic"));
    try testing.expectEqual(@as(usize, 4), @offsetOf(H, "version"));
    try testing.expectEqual(@as(usize, 8), @offsetOf(H, "pool_size"));
    try testing.expectEqual(@as(usize, 16), @offsetOf(H, "buffer_count"));
    try testing.expectEqual(@as(usize, 20), @offsetOf(H, "buffer_size"));
    try testing.expectEqual(@as(usize, 64), @offsetOf(H, "rx_write_index"));
    try testing.expectEqual(@as(usize, 128), @offsetOf(H, "rx_read_index"));
    try testing.expectEqual(@as(usize, 192), @offsetOf(H, "tx_write_index"));
    try testing.expectEqual(@as(usize, 256), @offsetOf(H, "tx_read_index"));
    try testing.expectEqual(@as(usize, 320), @offsetOf(H, "ring_capacity"));
    try testing.expectEqual(@as(usize, 324), @offsetOf(H, "ring_mask"));
    try testing.expectEqual(@as(usize, 384), @offsetOf(H, "alloc_lock"));
    try testing.expectEqual(@as(usize, 388), @offsetOf(H, "free_stack_top"));
    try testing.expectEqual(@as(usize, 448), @offsetOf(H, "flags"));
    try testing.expectEqual(@as(usize, 512), @offsetOf(H, "app_sleeping_count"));
    try testing.expectEqual(@as(usize, 576), @offsetOf(H, "lend_free_head"));
    try testing.expectEqual(@as(usize, 640), @offsetOf(H, "lend_chunk_base"));
    try testing.expectEqual(@as(usize, 648), @offsetOf(H, "lend_chunk_count"));
    try testing.expectEqual(@as(usize, 652), @offsetOf(H, "umem_chunk_size"));
    try testing.expectEqual(@as(usize, 704), @offsetOf(H, "umem_size"));
    try testing.expectEqual(@as(usize, 768), @offsetOf(H, "lend_queues"));
    try testing.expectEqual(@as(usize, 1088), @offsetOf(H, "lend_queue_count"));
    try testing.expectEqual(@as(usize, 1152), @offsetOf(H, "accept_write_index"));
    try testing.expectEqual(@as(usize, 1216), @offsetOf(H, "accept_read_index"));
    try testing.expectEqual(@as(usize, 1280), @offsetOf(H, "close_write_index"));
    try testing.expectEqual(@as(usize, 1344), @offsetOf(H, "close_read_index"));
    try testing.expectEqual(@as(usize, 1408), @offsetOf(H, "lifecycle_ring_capacity"));
    try testing.expectEqual(@as(usize, 1412), @offsetOf(H, "lifecycle_ring_mask"));
    try testing.expectEqual(@as(usize, 1472), @offsetOf(H, "shard_count"));
    try testing.expectEqual(@as(usize, 1536), @offsetOf(H, "sub_ring_capacity"));
    try testing.expectEqual(@as(usize, 1540), @offsetOf(H, "sub_ring_mask"));
    try testing.expectEqual(@as(usize, 1600), @offsetOf(H, "udp_sub_ring_capacity"));
    try testing.expectEqual(@as(usize, 1604), @offsetOf(H, "udp_sub_ring_mask"));
    try testing.expectEqual(@as(usize, 1664), @offsetOf(H, "lend_tx_mode"));
    try testing.expectEqual(@as(usize, 1728), @offsetOf(H, "session_lookup_hits"));
    try testing.expectEqual(@as(usize, 1792), @offsetOf(H, "session_lookup_misses"));
    try testing.expectEqual(@as(usize, 1856), @offsetOf(H, "session_inserts"));
    try testing.expectEqual(@as(usize, 1920), @offsetOf(H, "session_evictions"));
    try testing.expectEqual(@as(usize, 1984), @offsetOf(H, "layout_hash"));
    try testing.expectEqual(@as(usize, 2048), @offsetOf(H, "alloc_lock_holder"));
    try testing.expectEqual(@as(usize, 2112), @offsetOf(H, "tx_batch_claimant"));
    try testing.expectEqual(@as(usize, 2176), @offsetOf(H, "close_batch_claimant"));
    try testing.expectEqual(@as(usize, 2184), @offsetOf(H, "_hdr_pad"));
    try testing.expectEqual(@as(usize, 2240), @offsetOf(H, "_hdr_pad") + 56);
    try testing.expectEqual(@as(usize, 2240), @offsetOf(H, "app_sleep_slots"));
    try testing.expectEqual(@as(usize, 2240) + shm_pool.SHM_SLEEP_SLOT_COUNT * 64, @sizeOf(H));
}

test "shm layout: v7 sleep slot layout is frozen" {
    const Slot = shm_pool.ShmSleepSlot;
    try testing.expectEqual(@as(usize, 64), @sizeOf(Slot));
    try testing.expectEqual(@as(usize, 64), @alignOf(Slot));
    try testing.expectEqual(@as(usize, 0), @offsetOf(Slot, "sleeping"));
    try testing.expectEqual(@as(usize, 4), @offsetOf(Slot, "_pad"));
    try testing.expectEqual(@as(usize, 16), shm_pool.MAX_SLEEP_WORK_SLOTS);
    try testing.expectEqual(@as(usize, 16), shm_pool.SHM_SLEEP_GLOBAL_SLOT);
    try testing.expectEqual(@as(usize, 17), shm_pool.SHM_SLEEP_SLOT_COUNT);
}

test "shm layout: ring and slot layouts are frozen" {
    const R = shm_pool.ShmSubRing;
    try testing.expectEqual(@as(usize, 256), @sizeOf(R));
    try testing.expectEqual(@as(usize, 64), @alignOf(R));
    try testing.expectEqual(@as(usize, 0), @offsetOf(R, "write_index"));
    try testing.expectEqual(@as(usize, 64), @offsetOf(R, "read_index"));
    try testing.expectEqual(@as(usize, 128), @offsetOf(R, "drain_lock"));
    try testing.expectEqual(@as(usize, 192), @offsetOf(R, "push_lock"));

    const S = shm_pool.ShmSlot;
    try testing.expectEqual(@as(usize, 64), @sizeOf(S));
    try testing.expectEqual(@as(usize, 64), @alignOf(S));
    try testing.expectEqual(@as(usize, 0), @offsetOf(S, "sequence"));
    try testing.expectEqual(@as(usize, 8), @offsetOf(S, "desc"));

    const C = shm_pool.ShmCloseSlot;
    try testing.expectEqual(@as(usize, 128), @sizeOf(C));
    try testing.expectEqual(@as(usize, 0), @offsetOf(C, "sequence"));
    try testing.expectEqual(@as(usize, 8), @offsetOf(C, "conn_id"));
    try testing.expectEqual(@as(usize, 16), @offsetOf(C, "_pad"));
}

test "shm layout: UDP descriptor layout is frozen" {
    const U = shm_pool.ShmUdpDesc;
    try testing.expectEqual(@as(usize, 32), @sizeOf(U));
    try testing.expectEqual(@as(usize, 4), @alignOf(U));
    try testing.expectEqual(@as(usize, 0), @offsetOf(U, "slot_id"));
    try testing.expectEqual(@as(usize, 4), @offsetOf(U, "data_offset"));
    try testing.expectEqual(@as(usize, 6), @offsetOf(U, "data_len"));
    try testing.expectEqual(@as(usize, 8), @offsetOf(U, "src_ip"));
    try testing.expectEqual(@as(usize, 12), @offsetOf(U, "src_port"));
    try testing.expectEqual(@as(usize, 14), @offsetOf(U, "dst_port"));
    try testing.expectEqual(@as(usize, 16), @offsetOf(U, "flags"));
    try testing.expectEqual(@as(usize, 18), @offsetOf(U, "gso_size"));
    try testing.expectEqual(@as(usize, 20), @offsetOf(U, "rsvd"));
    try testing.expectEqual(@as(usize, 24), @offsetOf(U, "_pad"));
}

test "shm layout: AppControlShm layout is frozen" {
    const S = shm_control.AppControlShm;
    try testing.expectEqual(@as(usize, 5243456), @sizeOf(S));
    try testing.expectEqual(@as(usize, 64), @alignOf(S));
    try testing.expectEqual(@as(usize, 0), @offsetOf(S, "accept_write_index"));
    try testing.expectEqual(@as(usize, 64), @offsetOf(S, "accept_read_index"));
    try testing.expectEqual(@as(usize, 128), @offsetOf(S, "accept_drop_count"));
    try testing.expectEqual(@as(usize, 192), @offsetOf(S, "close_write_index"));
    try testing.expectEqual(@as(usize, 256), @offsetOf(S, "close_read_index"));
    try testing.expectEqual(@as(usize, 320), @offsetOf(S, "close_drop_count"));
    try testing.expectEqual(@as(usize, 384), @offsetOf(S, "app_sleeping_count"));
    try testing.expectEqual(@as(usize, 448), @offsetOf(S, "daemon_sleeping_flags"));
    try testing.expectEqual(@as(usize, 512), @offsetOf(S, "magic"));
    try testing.expectEqual(@as(usize, 516), @offsetOf(S, "abi_version"));
    try testing.expectEqual(@as(usize, 520), @offsetOf(S, "capabilities"));
    try testing.expectEqual(@as(usize, 528), @offsetOf(S, "ring_capacity"));
    try testing.expectEqual(@as(usize, 532), @offsetOf(S, "ring_mask"));
    try testing.expectEqual(@as(usize, 536), @offsetOf(S, "reserved"));
    try testing.expectEqual(@as(usize, 576), @offsetOf(S, "accept_entries"));
    try testing.expectEqual(@as(usize, 4194880), @offsetOf(S, "close_entries"));

    try testing.expectEqual(@as(usize, 128), @sizeOf(shm_control.AppAcceptEntry));
    try testing.expectEqual(@as(usize, 32), @sizeOf(shm_control.AppCloseEntry));
    try testing.expectEqual(@as(usize, 0), @offsetOf(shm_control.AppAcceptEntry, "conn_id"));
    try testing.expectEqual(@as(usize, 8), @offsetOf(shm_control.AppAcceptEntry, "listener_id"));
    try testing.expectEqual(@as(usize, 16), @offsetOf(shm_control.AppAcceptEntry, "local_addr"));
    try testing.expectEqual(@as(usize, 48), @offsetOf(shm_control.AppAcceptEntry, "remote_addr"));
    try testing.expectEqual(@as(usize, 80), @offsetOf(shm_control.AppAcceptEntry, "rx_ring_offset"));
    try testing.expectEqual(@as(usize, 88), @offsetOf(shm_control.AppAcceptEntry, "tx_ring_offset"));
    try testing.expectEqual(@as(usize, 0), @offsetOf(shm_control.AppCloseEntry, "conn_id"));
    try testing.expectEqual(@as(usize, 8), @offsetOf(shm_control.AppCloseEntry, "shard_id"));
}

test "shm layout: layout hash baseline is frozen" {
    try testing.expectEqual(@as(u64, 7), shm_pool.POOL_LAYOUT_VERSION);
    try testing.expectEqual(@as(u64, 10807942269617648500), shm_pool.computeLayoutHash());
}
