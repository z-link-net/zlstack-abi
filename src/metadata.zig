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

/// v1 ABI 版本号（单一真相源：build.zig.zon）
/// **重要**：修改时必须同步更新 build.zig.zon 和 include/zstack_abi.h
pub const version: std.SemanticVersion = .{
    .major = 0,
    .minor = 1,
    .patch = 0,
};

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
// P3 测试：zl_abi_version 输出参数行为
// ============================================================================

test "P3 zl_abi_version: writes to all 3 out args" {
    var major: u32 = 99;
    var minor: u32 = 99;
    var patch: u32 = 99;
    zl_abi_version(&major, &minor, &patch);
    try testing.expectEqual(version.major, major);
    try testing.expectEqual(version.minor, minor);
    try testing.expectEqual(version.patch, patch);
}

test "P3 zl_abi_version: tolerates null out args" {
    // 全部传 null 不应 panic
    zl_abi_version(null, null, null);
    // 部分 null 也不应 panic
    var major: u32 = 0;
    zl_abi_version(&major, null, null);
    try testing.expectEqual(version.major, major);
}

// ============================================================================
// P3 测试：zl_capabilities v1 stub 行为
// ============================================================================

test "P3 zl_capabilities: v1 stub returns 0" {
    try testing.expectEqual(@as(u64, 0), zl_capabilities());
}

// ============================================================================
// P3 实现：2 个 C 入口点
// ============================================================================

/// 输出 ABI 版本号到 out_* 指针（任一可为 null）
/// 调用方语义：
///   - 传 null 表示不关心该段
///   - 传非 null 指针必须可写
/// v1 实现：硬编码常量
pub export fn zl_abi_version(
    out_major: ?*u32,
    out_minor: ?*u32,
    out_patch: ?*u32,
) callconv(.c) void {
    if (out_major) |p| p.* = version.major;
    if (out_minor) |p| p.* = version.minor;
    if (out_patch) |p| p.* = version.patch;
}

/// 返回能力位掩码
/// v1: stub — 永远返回 0
/// v1.1: runtime 启动后填实（需要 runtime 介入，超出 ABI 层职责）
pub export fn zl_capabilities() callconv(.c) u64 {
    return 0;
}

// ============================================================================
// P3 测试：version 常量与 C 头 ZLSTACK_ABI_VERSION_* 同步
// ============================================================================

test "P3 version: major = 0" {
    try testing.expectEqual(@as(u32, 0), version.major);
}

test "P3 version: minor = 1" {
    try testing.expectEqual(@as(u32, 1), version.minor);
}

test "P3 version: patch = 0" {
    try testing.expectEqual(@as(u32, 0), version.patch);
}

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
