//! ABI 元数据模块（P3）：版本号、能力位与运行时入口点。
// 版本号与能力位由 contract manifest 生成。
// ============================================================================
// ============================================================================
// P3：ABI 元数据模块
//
// 单一职责：
//   - 定义 v1 ABI 版本号（与 build.zig.zon 同步）
//   - 定义能力位（与 C 头 ZL_ABI_CAP_* 一一对应）
//   - 提供 2 个运行时入口点（zl_abi_version / zl_capabilities）
//
// 约束：
//   - 不 @import("zlstack")（保持 ABI 层无依赖）
//   - 不调用任何 runtime
//   - capabilities 返回冻结能力与 provider 覆盖位
// ============================================================================

const std = @import("std");
const testing = std.testing;
const contract = @import("contract_generated.zig");

/// v1 ABI 版本号（单一真相源：contract/zlstack-contract.json）
/// **重要**：修改清单后运行 tools/contract/generate.py；不要手改生成物。
pub const version: std.SemanticVersion = .{
    .major = contract.abi_version.major,
    .minor = contract.abi_version.minor,
    .patch = contract.abi_version.patch,
};

/// 能力位（与 C 头 ZL_ABI_CAP_* 一一对应）
/// v1 仅声明，不实现实际能力查询
pub const Capability = enum(c_ulonglong) {
    _,

    // ============================================================================
    // 后端能力（bit 0-7）
    // ============================================================================
    pub const ZERO_COPY: @This() = @enumFromInt(contract.capabilities.abi.zero_copy);
    pub const AF_XDP: @This() = @enumFromInt(contract.capabilities.abi.af_xdp);
    pub const DPDK: @This() = @enumFromInt(contract.capabilities.abi.dpdk);
    pub const TLS: @This() = @enumFromInt(contract.capabilities.abi.tls);
    pub const HTTP3_QUIC: @This() = @enumFromInt(contract.capabilities.abi.http3_quic);

    // ============================================================================
    // 协议能力（bit 8-15）
    // ============================================================================
    pub const TCP_FAST_OPEN: @This() = @enumFromInt(contract.capabilities.abi.tcp_fast_open);
    pub const TCP_SACK: @This() = @enumFromInt(contract.capabilities.abi.tcp_sack);
    pub const BATCH_SEND: @This() = @enumFromInt(contract.capabilities.abi.batch_send);
};

/// v1 frozen 能力位掩码（在所有 zlstack 编译时永远存在）
/// 这些是 ABI 契约保证的能力，运行时不可变。
///
/// 当前 frozen 能力：
///   - ZERO_COPY (bit 0): zl_zc_buffer_t 类型在 ABI 中 frozen
///
/// 其他 bit 是 "build-time hint"，由 zlstack 运行时通过 zl_capabilities_set_override() 覆盖。
pub const FROZEN_CAPABILITIES: u64 = contract.capabilities.frozen_abi_mask;

/// 运行时能力位覆盖（zlstack 启动时通过此函数设置）
/// v1 协议：调用方在 init 之后调用 zl_capabilities_set_override()，
/// zl_capabilities() 会返回 override | FROZEN_CAPABILITIES。
/// 这允许 ABI 层不依赖 zlstack 内部状态。
/// F5: 用 std.atomic.Value(u64) 消除单写多读的形式数据竞争（即使主流平台
/// 对齐 u64 写不会 tear，原子存取也使跨平台/编译器优化下语义确定）。
var g_cap_override: std.atomic.Value(u64) = std.atomic.Value(u64).init(0);

/// 设置运行时能力位覆盖
/// v1 contract: 在 zlstack 初始化完成后调用一次，再次调用将覆盖
/// 线程安全：单写者场景（init 期），多读无锁
pub export fn zl_capabilities_set_override(override_bits: u64) callconv(.c) void {
    g_cap_override.store(override_bits, .release);
}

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
// P3 测试：zl_capabilities v1 行为
// ============================================================================

test "P3 zl_capabilities: default returns FROZEN_CAPABILITIES" {
    try testing.expectEqual(FROZEN_CAPABILITIES, zl_capabilities());
}

test "P3 zl_capabilities: override merges with frozen" {
    zl_capabilities_set_override(@intFromEnum(Capability.AF_XDP));
    const result = zl_capabilities();
    try testing.expect(result & @intFromEnum(Capability.ZERO_COPY) != 0);
    try testing.expect(result & @intFromEnum(Capability.AF_XDP) != 0);
    // 清理：还原 override
    zl_capabilities_set_override(0);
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
/// v1 协议：返回 g_cap_override | FROZEN_CAPABILITIES
///   - FROZEN_CAPABILITIES 是 ABI 契约保证的部分（任何实现都必须有）
///   - override 由 zlstack 运行时在 init 阶段设置
///   - 默认为 FROZEN_CAPABILITIES。ZERO_COPY 表示类型契约，实际 AF_XDP 模式由运行时诊断报告。
///
/// 线程安全：F5 后 g_cap_override 为 std.atomic.Value(u64)，读侧 .acquire 与写侧
/// .release 配对，跨平台语义确定（不依赖“对齐 u64 写天然原子”的隐含假设）。
pub export fn zl_capabilities() callconv(.c) u64 {
    return g_cap_override.load(.acquire) | FROZEN_CAPABILITIES;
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
