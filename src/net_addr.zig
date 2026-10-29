// zlstack-abi/src/net_addr.zig
// 统一 IPv4/IPv6 双栈网络地址抽象 (C-ABI 兼容)
//
// 规范：RFC 4291 / RFC 3493 / POSIX sockaddr 对齐
// 提供统一的 SocketAddr、IPv4-Mapped IPv6 判断与端口/地址转换

const std = @import("std");
const builtin = @import("builtin");

/// 地址族枚举 (与 POSIX AF_INET / AF_INET6 数值完全对齐)
pub const AddressFamily = enum(u16) {
    unspec = 0,
    inet = 2, // AF_INET (IPv4)
    inet6 = 10, // AF_INET6 (IPv6)
    _,
};

/// 统一 IP 地址联合体 (C-ABI 兼容，16 字节对齐)
pub const IpAddr = extern union {
    v4: u32, // 网络序 (大端) IPv4 地址
    v6: [16]u8, // 128 位 IPv6 原生字节数组

    /// IPv4 全零通配地址 0.0.0.0
    pub const ANY_V4: IpAddr = .{ .v4 = 0 };

    /// IPv6 全零通配地址 ::
    pub const ANY_V6: IpAddr = .{ .v6 = [_]u8{0} ** 16 };

    /// IPv6 回环地址 ::1
    pub const LOOPBACK_V6: IpAddr = .{
        .v6 = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 },
    };

    /// IPv4 回环地址 127.0.0.1 (大端网络序: 0x7F000001)
    pub const LOOPBACK_V4: IpAddr = .{
        .v4 = if (builtin.cpu.arch.endian() == .little)
            0x0100007f
        else
            0x7f000001,
    };
};

comptime {
    if (@sizeOf(IpAddr) != 16) @compileError("IpAddr must be exactly 16 bytes");
}

/// 统一 SocketAddr 双栈套接字地址结构 (32 字节紧凑对齐，C-ABI 兼容)
pub const SocketAddr = extern struct {
    /// 地址族 (AF_INET 或 AF_INET6)
    family: AddressFamily,
    /// 网络字节序端口
    port: u16,
    /// IPv6 流量流标签与优先级
    flowinfo: u32 = 0,
    /// IP 地址主体 (16 字节)
    addr: IpAddr,
    /// IPv6 Scope ID (接口索引)
    scope_id: u32 = 0,
    /// 保留对齐填充 (保障 8 字节边界对齐与总长 32 字节)
    pad: u32 = 0,

    /// 从 IPv4 地址和主机序端口构造
    pub fn fromIpv4(ip_net: u32, port_host: u16) SocketAddr {
        return SocketAddr{
            .family = .inet,
            .port = std.mem.nativeToBig(u16, port_host),
            .flowinfo = 0,
            .addr = .{ .v4 = ip_net },
            .scope_id = 0,
            .pad = 0,
        };
    }

    /// 从 IPv6 字节数组和主机序端口构造
    pub fn fromIpv6(ip: [16]u8, port_host: u16) SocketAddr {
        return SocketAddr{
            .family = .inet6,
            .port = std.mem.nativeToBig(u16, port_host),
            .flowinfo = 0,
            .addr = .{ .v6 = ip },
            .scope_id = 0,
            .pad = 0,
        };
    }

    /// 构造 IPv4-Mapped IPv6 套接字地址 (::ffff:a.b.c.d)
    pub fn fromIpv4Mapped(ip_net: u32, port_host: u16) SocketAddr {
        var v6 = [_]u8{0} ** 16;
        v6[10] = 0xff;
        v6[11] = 0xff;
        @memcpy(v6[12..16], std.mem.asBytes(&ip_net));
        return SocketAddr{
            .family = .inet6,
            .port = std.mem.nativeToBig(u16, port_host),
            .flowinfo = 0,
            .addr = .{ .v6 = v6 },
            .scope_id = 0,
            .pad = 0,
        };
    }

    /// 构造 IPv4 全零通配监听地址 (0.0.0.0:port)
    pub fn anyV4(port_host: u16) SocketAddr {
        return fromIpv4(0, port_host);
    }

    /// 构造 IPv6 全零通配监听地址 ([::]:port)
    pub fn anyV6(port_host: u16) SocketAddr {
        return fromIpv6([_]u8{0} ** 16, port_host);
    }

    /// 获取主机序端口
    pub inline fn getPort(self: SocketAddr) u16 {
        return std.mem.bigToNative(u16, self.port);
    }

    /// 设置主机序端口
    pub inline fn setPort(self: *SocketAddr, port_host: u16) void {
        self.port = std.mem.nativeToBig(u16, port_host);
    }

    /// 判断是否为 IPv4-Mapped IPv6 地址 (RFC 4291 §2.5.5.2)
    /// 前 80 位为 0，接着 16 位为全 1 (::ffff:0:0/96)
    pub fn isIpv4Mapped(self: SocketAddr) bool {
        if (self.family != .inet6) return false;
        const v6 = self.addr.v6;
        const prefix = [_]u8{0} ** 10 ++ [_]u8{ 0xff, 0xff };
        return std.mem.eql(u8, v6[0..12], &prefix);
    }

    /// 提取 IPv4 地址 (网络字节序 u32)
    /// 若本身为 IPv4 直接返回；若为 IPv4-Mapped IPv6 则提取末 4 字节；其余返回 null
    pub fn toIpv4(self: SocketAddr) ?u32 {
        if (self.family == .inet) {
            return self.addr.v4;
        }
        if (self.isIpv4Mapped()) {
            return std.mem.bytesToValue(u32, self.addr.v6[12..16]);
        }
        return null;
    }

    /// 统一转为规范 IPv4-Mapped IPv6 表示（仅 IPv4 地址转为 IPv4-Mapped IPv6，其余保持原样）
    pub fn toIpv6(self: SocketAddr) SocketAddr {
        if (self.family == .inet6) return self;
        if (self.family == .inet) return fromIpv4Mapped(self.addr.v4, self.getPort());
        return self;
    }

    /// 比较两个 SocketAddr 是否等价（支持 IPv4 与对应 IPv4-Mapped IPv6 的跨协议等价性匹配）
    pub fn equals(self: SocketAddr, other: SocketAddr) bool {
        if (self.getPort() != other.getPort()) return false;
        const v4_a = self.toIpv4();
        const v4_b = other.toIpv4();
        if (v4_a != null and v4_b != null) {
            return v4_a.? == v4_b.?;
        }
        if (self.family != other.family) return false;
        return std.mem.eql(u8, &self.addr.v6, &other.addr.v6);
    }

    /// 格式化为网络端点字符串写入缓冲区 (如 "192.168.1.1:8080" 或 "[2001:db8::1]:443")
    pub fn toString(self: SocketAddr, out_buf: []u8) ![]const u8 {
        const p = self.getPort();
        if (self.family == .inet) {
            const bytes: *const [4]u8 = @ptrCast(&self.addr.v4);
            return std.fmt.bufPrint(out_buf, "{d}.{d}.{d}.{d}:{d}", .{ bytes[0], bytes[1], bytes[2], bytes[3], p });
        } else {
            const v6 = self.addr.v6;
            var pos: usize = 0;
            if (out_buf.len < 1) return error.NoSpaceLeft;
            out_buf[pos] = '[';
            pos += 1;
            var i: usize = 0;
            while (i < 16) : (i += 2) {
                const seg = std.mem.readInt(u16, v6[i..][0..2], .big);
                const written = try std.fmt.bufPrint(out_buf[pos..], "{x}", .{seg});
                pos += written.len;
                if (i < 14) {
                    if (pos >= out_buf.len) return error.NoSpaceLeft;
                    out_buf[pos] = ':';
                    pos += 1;
                }
            }
            const suffix = try std.fmt.bufPrint(out_buf[pos..], "]:{d}", .{p});
            pos += suffix.len;
            return out_buf[0..pos];
        }
    }
};

comptime {
    if (@sizeOf(SocketAddr) != 32) @compileError("SocketAddr must be exactly 32 bytes");
    if (@alignOf(SocketAddr) != 4) @compileError("SocketAddr alignment must be 4 bytes");
    if (@offsetOf(SocketAddr, "family") != 0) @compileError("SocketAddr.family offset mismatch");
    if (@offsetOf(SocketAddr, "port") != 2) @compileError("SocketAddr.port offset mismatch");
    if (@offsetOf(SocketAddr, "flowinfo") != 4) @compileError("SocketAddr.flowinfo offset mismatch");
    if (@offsetOf(SocketAddr, "addr") != 8) @compileError("SocketAddr.addr offset mismatch");
    if (@offsetOf(SocketAddr, "scope_id") != 24) @compileError("SocketAddr.scope_id offset mismatch");
    if (@offsetOf(SocketAddr, "pad") != 28) @compileError("SocketAddr.pad offset mismatch");
}
