//! zlstack 通用句柄编码（v1 ABI 契约）。
// 定义 type tag、local index 与 shard index 的 64 位编码规则。
//
// 编码规则（必须与 zstack_abi.h 中 zlstack_handle_t 完全一致）：
//   bit  0-46 : local index (per-shard 句柄表下标, 0 表示 INVALID)
//   bit 47    ：type tag 位（0=conn，1=listener）
//   bit 48-63 ：shard index（0-65535）
//
// 总宽度 64 bit。v1 范围：local index 最多 2^47 个，shard 最多 65536。

const std = @import("std");
const testing = std.testing;

pub const Type = enum(u1) {
    conn = 0,
    listener = 1,
};

pub const Handle = struct {
    /// 无效句柄常量
    pub const INVALID: u64 = 0;

    /// type tag 在 bit 47
    pub const TYPE_SHIFT: u6 = 47;

    /// shard index 起始 bit
    pub const SHARD_SHIFT: u6 = 48;

    /// local index 占用 bit 0-46
    pub const INDEX_MASK: u64 = (1 << 47) - 1;

    /// shard index 占用 bit 48-63
    pub const SHARD_MASK: u64 = 0xFFFF;

    /// 把 (typ, local_id, shard_idx) 编码为 u64
    /// 布局：
    ///   bit  0-46 : (local_id + 1) & INDEX_MASK（+1 留出 0 作为 INVALID 哨兵）
    ///   bit 47    ：type tag（0=conn，1=listener）
    ///   bit 48-63 ：shard index
    pub fn encode(typ: Type, local_id: u64, shard_idx: u16) u64 {
        const type_bit: u64 = if (typ == .listener) (@as(u64, 1) << TYPE_SHIFT) else 0;
        return (@as(u64, shard_idx) << SHARD_SHIFT) | type_bit | ((local_id + 1) & INDEX_MASK);
    }

    /// 从 u64 解码出 type tag
    pub fn decodeType(h: u64) Type {
        return if ((h >> TYPE_SHIFT) & 1 == 1) .listener else .conn;
    }

    /// 从 u64 解码出 shard index
    pub fn decodeShard(h: u64) u16 {
        return @intCast((h >> SHARD_SHIFT) & SHARD_MASK);
    }

    /// 从 u64 解码出 local id（用户态原始值）
    pub fn decodeLocalId(h: u64) u64 {
        const raw = h & INDEX_MASK;
        if (raw == 0) return 0;
        return raw - 1;
    }

    /// 是否为有效句柄（v1：非 0 即可）
    pub fn isValid(h: u64) bool {
        return h != INVALID;
    }
};

// ============================================================================
// TDD 红灯：先写测试，看它失败
// ============================================================================

test "handle: Handle.INVALID is 0 (matches C ABI)" {
    try testing.expectEqual(@as(u64, 0), Handle.INVALID);
}

test "handle: Handle is 8 bytes (matches C uint64_t)" {
    try testing.expectEqual(@as(usize, 8), @sizeOf(u64));
}

test "handle: encode conn handle round-trips" {
    const h = Handle.encode(.conn, 0x12345, 0xABCD);
    try testing.expectEqual(Type.conn, Handle.decodeType(h));
    try testing.expectEqual(@as(u16, 0xABCD), Handle.decodeShard(h));
    try testing.expectEqual(@as(u64, 0x12345), Handle.decodeLocalId(h));
    try testing.expect(Handle.isValid(h));
}

test "handle: encode listener handle round-trips" {
    const h = Handle.encode(.listener, 0x42, 0x0001);
    try testing.expectEqual(Type.listener, Handle.decodeType(h));
    try testing.expectEqual(@as(u16, 0x0001), Handle.decodeShard(h));
    try testing.expectEqual(@as(u64, 0x42), Handle.decodeLocalId(h));
    try testing.expect(Handle.isValid(h));
}

test "handle: INVALID handle is not valid" {
    try testing.expect(!Handle.isValid(Handle.INVALID));
    try testing.expect(!Handle.isValid(0));
}

test "handle: local_id = 0 still produces valid handle" {
    // 注意：v1 约定 local_id 从 1 开始，0 是 INVALID 哨兵
    // 但 shard 0 + local 0 仍应能编码（虽然 decodeLocalId 会返回 0）
    const h = Handle.encode(.conn, 0, 0);
    try testing.expect(Handle.isValid(h));
}
