//! 共享内存 UDP 描述符与子环单元测试。
const std = @import("std");
const testing = std.testing;
const shm_pool = @import("shm_pool.zig");
const ShmUdpDesc = shm_pool.ShmUdpDesc;
const ShmUdpSubRing = shm_pool.ShmUdpSubRing;
const ShmPool = shm_pool.ShmPool;
const UdpDescFlags = shm_pool.UdpDescFlags;

test "P1 ShmUdpDesc: 严格 32 字节紧凑对齐契约" {
    try testing.expectEqual(@as(usize, 32), @sizeOf(ShmUdpDesc));
    try testing.expectEqual(@as(usize, 0), @offsetOf(ShmUdpDesc, "slot_id"));
    try testing.expectEqual(@as(usize, 4), @offsetOf(ShmUdpDesc, "data_offset"));
    try testing.expectEqual(@as(usize, 6), @offsetOf(ShmUdpDesc, "data_len"));
    try testing.expectEqual(@as(usize, 8), @offsetOf(ShmUdpDesc, "src_ip"));
    try testing.expectEqual(@as(usize, 12), @offsetOf(ShmUdpDesc, "src_port"));
    try testing.expectEqual(@as(usize, 14), @offsetOf(ShmUdpDesc, "dst_port"));
    try testing.expectEqual(@as(usize, 16), @offsetOf(ShmUdpDesc, "flags"));
    try testing.expectEqual(@as(usize, 18), @offsetOf(ShmUdpDesc, "gso_size"));
    try testing.expectEqual(@as(usize, 20), @offsetOf(ShmUdpDesc, "rsvd"));
}

test "P1 ShmUdpSubRing: 字段 64 字节 Cache-Line 隔离" {
    try testing.expectEqual(@as(usize, 0), @offsetOf(ShmUdpSubRing, "write_index"));
    try testing.expectEqual(@as(usize, 64), @offsetOf(ShmUdpSubRing, "read_index"));
    try testing.expectEqual(@as(usize, 128), @offsetOf(ShmUdpSubRing, "drain_lock"));
}

test "P1 ShmPool: 专属 UDP SPSC Sub-Ring 批量读写" {
    const test_path = "/tmp/test_shm_udp_pool.bin";
    _ = std.os.linux.unlink(test_path);

    var pool = try ShmPool.createOrOpen(test_path, 128, 2048, 1024, true);
    defer {
        pool.close();
        pool.unlink();
    }

    const test_desc = ShmUdpDesc{
        .slot_id = 42,
        .data_offset = 64,
        .data_len = 1200,
        .src_ip = 0x0A000001,
        .src_port = 54321,
        .dst_port = 8080,
        .flags = UdpDescFlags.CHECKSUM_OK,
        .gso_size = 0,
    };

    // 测试向 shard 0 推入
    const pushed = pool.udpPushShard(0, test_desc);
    try testing.expect(pushed);
    try testing.expectEqual(@as(u64, 1), pool.udpRingOccupancy());

    // 测试单步收割
    var popped_desc: ShmUdpDesc = undefined;
    const popped = pool.udpPop(&popped_desc);
    try testing.expect(popped);
    try testing.expectEqual(@as(u32, 42), popped_desc.slot_id);
    try testing.expectEqual(@as(u16, 1200), popped_desc.data_len);
    try testing.expectEqual(@as(u32, 0x0A000001), popped_desc.src_ip);
    try testing.expectEqual(@as(u16, 54321), popped_desc.src_port);
    try testing.expectEqual(@as(u16, 8080), popped_desc.dst_port);
    try testing.expectEqual(@as(u64, 0), pool.udpRingOccupancy());

    // 测试批量推入与批量收割
    const batch_count: usize = 16;
    for (0..batch_count) |i| {
        var d = test_desc;
        d.slot_id = @intCast(i + 100);
        _ = pool.udpPushShard(i % shm_pool.DEFAULT_SHM_SHARDS, d);
    }
    try testing.expectEqual(@as(u64, batch_count), pool.udpRingOccupancy());

    var out_batch: [32]ShmUdpDesc = undefined;
    const drain_count = pool.drainUdpSubRingForWorker(null, &out_batch);
    try testing.expectEqual(batch_count, drain_count);
    try testing.expectEqual(@as(u64, 0), pool.udpRingOccupancy());

    // 测试 udpPushShardBatch 单次批量写入
    var batch_in: [8]ShmUdpDesc = undefined;
    for (0..8) |i| {
        var d = test_desc;
        d.slot_id = @intCast(i + 200);
        batch_in[i] = d;
    }
    const batch_res = pool.udpPushShardBatch(0, &batch_in);
    try testing.expectEqual(@as(usize, 8), batch_res.pushed);
    try testing.expectEqual(shm_pool.ShmPool.PushResult.ok, batch_res.status);
    try testing.expectEqual(@as(u64, 8), pool.udpRingOccupancy());

    const drain_count2 = pool.drainUdpSubRingForWorker(0, &out_batch);
    try testing.expectEqual(@as(usize, 8), drain_count2);
    try testing.expectEqual(@as(u64, 0), pool.udpRingOccupancy());
}
