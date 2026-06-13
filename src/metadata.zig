// ============================================================================
// zlstack-abi/src/metadata.zig
// ============================================================================
// P3: ABI Metadata 模块
//
// 单一职责：
//   - 定义 v1 ABI 版本号（与 build.zig.zon 同步）
//   - 定义能力位（与 C 头 ZL_ABI_CAP_* 一一对应）
//   - 提供 2 个运行时入口点（zl_abi_version / zl_capabilities）
//
// 约束：
//   - 不 @import("zlstack")（保持 ABI 层无依赖）
//   - 不调用任何 runtime
//   - capabilities 永远返回 0（v1 stub）
// ============================================================================

const std = @import("std");
const testing = std.testing;

/// 能力位（与 C 头 ZL_ABI_CAP_* 一一对应）
/// v1 仅声明，不实现实际能力查询
pub const Capability = enum(c_ulonglong) {
    _,

    // === 后端能力（bit 0-7） ===
    pub const ZERO_COPY:      @This() = @enumFromInt(@as(c_ulonglong, 1) << 0);
    pub const AF_XDP:         @This() = @enumFromInt(@as(c_ulonglong, 1) << 1);
    pub const DPDK:           @This() = @enumFromInt(@as(c_ulonglong, 1) << 2);
    pub const TLS:            @This() = @enumFromInt(@as(c_ulonglong, 1) << 3);
    pub const HTTP3_QUIC:     @This() = @enumFromInt(@as(c_ulonglong, 1) << 4);

    // === 协议能力（bit 8-15） ===
    pub const TCP_FAST_OPEN:  @This() = @enumFromInt(@as(c_ulonglong, 1) << 8);
    pub const TCP_SACK:       @This() = @enumFromInt(@as(c_ulonglong, 1) << 9);
    pub const BATCH_SEND:     @This() = @enumFromInt(@as(c_ulonglong, 1) << 10);
};

// ============================================================================
// P3 测试：Capability 位与 C 头 ZL_ABI_CAP_* 一一对应
// ============================================================================

test "P3 capability: ZERO_COPY bit = 0" {
    try testing.expectEqual(@as(c_ulonglong, 1) << 0, @intFromEnum(Capability.ZERO_COPY));
}

test "P3 capability: AF_XDP bit = 1" {
    try testing.expectEqual(@as(c_ulonglong, 1) << 1, @intFromEnum(Capability.AF_XDP));
}

test "P3 capability: DPDK bit = 2" {
    try testing.expectEqual(@as(c_ulonglong, 1) << 2, @intFromEnum(Capability.DPDK));
}

test "P3 capability: TLS bit = 3" {
    try testing.expectEqual(@as(c_ulonglong, 1) << 3, @intFromEnum(Capability.TLS));
}

test "P3 capability: HTTP3_QUIC bit = 4" {
    try testing.expectEqual(@as(c_ulonglong, 1) << 4, @intFromEnum(Capability.HTTP3_QUIC));
}

test "P3 capability: TCP_FAST_OPEN bit = 8" {
    try testing.expectEqual(@as(c_ulonglong, 1) << 8, @intFromEnum(Capability.TCP_FAST_OPEN));
}

test "P3 capability: TCP_SACK bit = 9" {
    try testing.expectEqual(@as(c_ulonglong, 1) << 9, @intFromEnum(Capability.TCP_SACK));
}

test "P3 capability: BATCH_SEND bit = 10" {
    try testing.expectEqual(@as(c_ulonglong, 1) << 10, @intFromEnum(Capability.BATCH_SEND));
}

test "P3 capability: enum is c_ulonglong-sized" {
    try testing.expectEqual(@sizeOf(c_ulonglong), @sizeOf(Capability));
    try testing.expectEqual(@as(usize, 8), @sizeOf(Capability));
}
