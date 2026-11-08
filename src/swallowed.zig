// swallowed.zig — zlstack-abi 低层等待路径的吞错计数点。
//
// 规范：禁止裸 `catch {}`。线程让出失败没有返回通道时必须留痕。

const std = @import("std");

pub const Site = enum(u8) {
    thread_yield,
};

const SLOT_COUNT = 4;

var counters = [_]std.atomic.Value(u64){std.atomic.Value(u64).init(0)} ** SLOT_COUNT;

comptime {
    if (@typeInfo(Site).@"enum".fields.len > SLOT_COUNT) @compileError("Site 分类超过 SLOT_COUNT");
}

pub inline fn note(site: Site) void {
    _ = counters[@intFromEnum(site)].fetchAdd(1, .monotonic);
}

pub inline fn count(site: Site) u64 {
    return counters[@intFromEnum(site)].load(.monotonic);
}

test "swallowed: thread_yield counter accumulates" {
    const before = count(.thread_yield);
    note(.thread_yield);
    try std.testing.expectEqual(before + 1, count(.thread_yield));
}
