// zlstack-abi/src/net_addr_test.zig
// 测试双栈 SocketAddr、IPv4-Mapped IPv6 映射与格式化

const std = @import("std");
const testing = std.testing;
const net_addr = @import("net_addr.zig");
const SocketAddr = net_addr.SocketAddr;
const AddressFamily = net_addr.AddressFamily;
const IpAddr = net_addr.IpAddr;

test "SocketAddr: ABI 布局与内存尺寸校验" {
    try testing.expectEqual(@as(usize, 32), @sizeOf(SocketAddr));
    try testing.expectEqual(@as(usize, 4), @alignOf(SocketAddr));
    try testing.expectEqual(@as(usize, 16), @sizeOf(IpAddr));
}

test "SocketAddr: IPv4 构造与提取" {
    // 192.168.1.100 -> 0x6401A8C0 (小端表示)
    const ip_v4: u32 = 0x6401a8c0;
    const addr = SocketAddr.fromIpv4(ip_v4, 8080);

    try testing.expectEqual(AddressFamily.inet, addr.family);
    try testing.expectEqual(@as(u16, 8080), addr.getPort());
    try testing.expectEqual(ip_v4, addr.toIpv4().?);
    try testing.expect(!addr.isIpv4Mapped());
}

test "SocketAddr: IPv4-Mapped IPv6 映射构造与提取" {
    const ip_bytes = [_]u8{ 192, 168, 1, 100 };
    const ip_v4: u32 = std.mem.bytesToValue(u32, &ip_bytes);
    const mapped = SocketAddr.fromIpv4Mapped(ip_v4, 443);

    try testing.expectEqual(AddressFamily.inet6, mapped.family);
    try testing.expectEqual(@as(u16, 443), mapped.getPort());
    try testing.expect(mapped.isIpv4Mapped());
    try testing.expectEqual(ip_v4, mapped.toIpv4().?);

    // 关键断言：v6 尾部 4 字节严格保留 IPv4 网络字节序 (RFC 4291 §2.5.5.2)
    try testing.expectEqualSlices(u8, &ip_bytes, mapped.addr.v6[12..16]);

    // 交叉等价性比较
    const v4_direct = SocketAddr.fromIpv4(ip_v4, 443);
    try testing.expect(mapped.equals(v4_direct));
    try testing.expect(v4_direct.equals(mapped));

    var buf: [128]u8 = undefined;
    const str = try mapped.toString(&buf);
    try testing.expectEqualStrings("[0:0:0:0:0:ffff:c0a8:164]:443", str);
}

test "SocketAddr: 纯 IPv6 构造与不可转 IPv4 判定" {
    var v6_bytes = [_]u8{0} ** 16;
    v6_bytes[0] = 0x20;
    v6_bytes[1] = 0x01;
    v6_bytes[15] = 0x01;

    const v6_addr = SocketAddr.fromIpv6(v6_bytes, 9000);
    try testing.expectEqual(AddressFamily.inet6, v6_addr.family);
    try testing.expectEqual(@as(u16, 9000), v6_addr.getPort());
    try testing.expect(!v6_addr.isIpv4Mapped());
    try testing.expect(v6_addr.toIpv4() == null);
}

test "SocketAddr: toIpv6 on unspec preserves family" {
    const unspec_addr = SocketAddr{
        .family = .unspec,
        .port = 0,
        .addr = .{ .v4 = 0 },
    };
    const converted = unspec_addr.toIpv6();
    try testing.expectEqual(AddressFamily.unspec, converted.family);
}

test "SocketAddr: 字符串格式化打印" {
    var buf: [128]u8 = undefined;

    // IPv4: 127.0.0.1:80
    const ip_127 = std.mem.bytesToValue(u32, &[_]u8{ 127, 0, 0, 1 });
    const v4 = SocketAddr.fromIpv4(ip_127, 80);
    const v4_str = try v4.toString(&buf);
    try testing.expectEqualStrings("127.0.0.1:80", v4_str);

    // IPv6: [0:0:0:0:0:0:0:0]:8443
    const v6 = SocketAddr.anyV6(8443);
    const v6_str = try v6.toString(&buf);
    try testing.expectEqualStrings("[0:0:0:0:0:0:0:0]:8443", v6_str);
}
