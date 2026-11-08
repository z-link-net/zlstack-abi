// zlstack-abi/src/config.zig
// zlstack 运行时配置（v1 ABI 契约）
//
// 关键约束：
//   - extern struct，固定布局
//   - 任何扩展必须 append 字段
//   - reserved 区域未来 append 用

const std = @import("std");
const testing = std.testing;

/// 运行时配置（C ABI 兼容）
/// 布局（必须与 zstack_abi.h 中 zlstack_config_t 完全一致）：
///   u16 workers
///   u16 port
///   u32 max_connections
///   u32 buffer_size
///   u32 rx_batch_size
///   u32 tx_batch_size
///   u32 close_timeout_ms
///   u64 reserved[4]  (32 bytes 保留)
/// 总计 8 + 8 + 8 + 32 = 56 bytes
pub const Config = extern struct {
    /// 工作线程数
    workers: u16 = 1,
    /// 监听端口号
    port: u16 = 0,
    /// 最大连接数
    max_connections: u32 = 65536,
    /// 缓冲区大小（字节）
    buffer_size: u32 = 2048,
    /// RX 批处理大小
    rx_batch_size: u32 = 64,
    /// TX 批处理大小
    tx_batch_size: u32 = 64,
    /// 连接关闭超时（毫秒）
    close_timeout_ms: u32 = 10_000,
    /// 保留区（未来 append 用）
    reserved: [4]u64 = .{ 0, 0, 0, 0 },
};

test "config: Config total size is 56 bytes" {
    // 2+2+4+4+4+4+4 = 24, then 32 bytes reserved = 56
    // 实际 Zig extern struct 会按 max align 对齐
    // 让我们直接用 @sizeOf 验证（必须 == 56）
    try testing.expectEqual(@as(usize, 56), @sizeOf(Config));
}

test "config: Config default values match v1 spec" {
    const c: Config = .{};
    try testing.expectEqual(@as(u16, 1), c.workers);
    try testing.expectEqual(@as(u16, 0), c.port);
    try testing.expectEqual(@as(u32, 65536), c.max_connections);
    try testing.expectEqual(@as(u32, 2048), c.buffer_size);
    try testing.expectEqual(@as(u32, 64), c.rx_batch_size);
    try testing.expectEqual(@as(u32, 64), c.tx_batch_size);
    try testing.expectEqual(@as(u32, 10_000), c.close_timeout_ms);
}

test "config: Config field offsets match C ABI order" {
    // 验证字段顺序（与 C 头一致）
    try testing.expectEqual(@as(usize, 0), @offsetOf(Config, "workers"));
    try testing.expectEqual(@as(usize, 2), @offsetOf(Config, "port"));
    try testing.expectEqual(@as(usize, 4), @offsetOf(Config, "max_connections"));
    try testing.expectEqual(@as(usize, 8), @offsetOf(Config, "buffer_size"));
    try testing.expectEqual(@as(usize, 12), @offsetOf(Config, "rx_batch_size"));
    try testing.expectEqual(@as(usize, 16), @offsetOf(Config, "tx_batch_size"));
    try testing.expectEqual(@as(usize, 20), @offsetOf(Config, "close_timeout_ms"));
    // reserved 应该是 8 字节对齐后开始
    try testing.expectEqual(@as(usize, 24), @offsetOf(Config, "reserved"));
}
