//! zlstack-abi: 统一物理报文描述符与硬件标记规范 (P2)
//!
//! 在数据面网卡驱动与协议栈之间传递 8 字节统一描述符，避免任何切片或报文拷贝。
//! 严格保证 C ABI 兼容性与 8 字节尺寸。

const std = @import("std");

/// 报文硬件卸载与元数据标记（正好 16 位）
pub const PacketFlags = packed struct(u16) {
    /// 网卡硬件已完成 L4 (TCP/UDP) 校验和计算
    csum_calculated: bool = false,
    /// 校验和验证通过（若为 false 且 calculated 为 true，表示报文损坏，可直接丢弃）
    csum_valid: bool = false,
    /// 报文包含 IPv4 首部
    is_ipv4: bool = false,
    /// 报文包含 IPv6 首部
    is_ipv6: bool = false,
    /// 报文为 TCP 协议
    is_tcp: bool = false,
    /// 报文为 UDP 协议
    is_udp: bool = false,
    /// 报文携带 802.1Q VLAN 标签
    is_vlan: bool = false,
    /// 网卡已捕获精确硬件时间戳
    has_hw_timestamp: bool = false,
    /// 保留对齐位
    reserved: u8 = 0,
};

/// 统一网络数据包描述符（正好 8 字节，完美装入单个 64 位寄存器）
pub const PacketDesc = extern struct {
    /// 物理大页槽位 ID（映射 UMEM Chunk 或 rte_mbuf 索引）
    slot_id: u32,
    /// 报文有效载荷长度（字节）
    len: u16,
    /// 硬件标记位域
    flags: PacketFlags,

    pub const INVALID_SLOT: u32 = std.math.maxInt(u32);

    pub inline fn empty() PacketDesc {
        return .{
            .slot_id = INVALID_SLOT,
            .len = 0,
            .flags = .{},
        };
    }

    pub inline fn isValid(self: PacketDesc) bool {
        return self.len > 0 and self.slot_id != INVALID_SLOT;
    }
};

comptime {
    if (@sizeOf(PacketFlags) != 2) @compileError("PacketFlags must be exactly 2 bytes");
    if (@sizeOf(PacketDesc) != 8) @compileError("PacketDesc must be exactly 8 bytes");
    if (@alignOf(PacketDesc) != 4) @compileError("PacketDesc alignment must be 4 bytes");
}
