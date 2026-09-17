//! zlstack-abi: 统一物理报文描述符单元测试

const std = @import("std");
const backend_desc = @import("backend_desc.zig");
const PacketDesc = backend_desc.PacketDesc;
const PacketFlags = backend_desc.PacketFlags;

test "PacketDesc: layout and size assertions" {
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(PacketDesc));
    try std.testing.expectEqual(@as(usize, 2), @sizeOf(PacketFlags));
    try std.testing.expectEqual(@as(usize, 4), @alignOf(PacketDesc));
}

test "PacketDesc: field assignment and flags" {
    var desc = PacketDesc.empty();
    try std.testing.expect(!desc.isValid());

    desc.slot_id = 42;
    desc.len = 1500;
    desc.flags = .{
        .csum_calculated = true,
        .csum_valid = true,
        .is_ipv4 = true,
        .is_tcp = true,
    };

    try std.testing.expect(desc.isValid());
    try std.testing.expectEqual(@as(u32, 42), desc.slot_id);
    try std.testing.expectEqual(@as(u16, 1500), desc.len);
    try std.testing.expect(desc.flags.csum_calculated);
    try std.testing.expect(desc.flags.csum_valid);
    try std.testing.expect(desc.flags.is_ipv4);
    try std.testing.expect(desc.flags.is_tcp);
    try std.testing.expect(!desc.flags.is_udp);
}

test "PacketDesc: byte representation reinterpretation" {
    const desc = PacketDesc{
        .slot_id = 0x12345678,
        .len = 0x05DC, // 1500
        .flags = .{
            .csum_calculated = true,
            .csum_valid = true,
        },
    };

    const raw_bytes: [8]u8 = @bitCast(desc);
    const reconstructed: PacketDesc = @bitCast(raw_bytes);

    try std.testing.expectEqual(desc.slot_id, reconstructed.slot_id);
    try std.testing.expectEqual(desc.len, reconstructed.len);
    try std.testing.expectEqual(desc.flags.csum_calculated, reconstructed.flags.csum_calculated);
    try std.testing.expectEqual(desc.flags.csum_valid, reconstructed.flags.csum_valid);
}
