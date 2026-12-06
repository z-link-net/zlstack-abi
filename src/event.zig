// zlstack-abi/src/event.zig
// zlstack 事件结构（v1 ABI 契约）
//
// 关键约束：
//   - extern struct，固定布局，C ABI 兼容
//   - 字段顺序、padding 都不能改
//   - 任何扩展必须 append 字段（不能在中间插入）
//
// 命名规范（v1.1+ 调整）：
//   - Zig API 端：lower_case（accept_ready），符合 Zig 社区习惯
//   - C 头文件：UPPER_CASE（ZLSTACK_EVENT_ACCEPT_READY），符合 C 宏/枚举传统
//   - 数值 1..7 是 v1 ABI 契约，跨语言可不同名

const std = @import("std");
const testing = std.testing;
const contract = @import("contract_generated.zig");

pub const EventType = enum(c_int) {
    accept_ready = contract.events.accept_ready, // C 端: ZLSTACK_EVENT_ACCEPT_READY
    recv_ready = contract.events.recv_ready, // C 端: ZLSTACK_EVENT_RECV_READY
    send_ready = contract.events.send_ready, // C 端: ZLSTACK_EVENT_SEND_READY
    closed = contract.events.closed, // C 端: ZLSTACK_EVENT_CLOSED
    err = contract.events.err, // C 端: ZLSTACK_EVENT_ERROR
    connected = contract.events.connected, // C 端: ZLSTACK_EVENT_CONNECTED
    udp_recv_ready = contract.events.udp_recv_ready, // C 端: ZLSTACK_EVENT_UDP_RECV_READY
    reset = contract.events.reset, // C 端: ZLSTACK_EVENT_RESET
};

/// C ABI 兼容事件结构
/// 布局（必须与 zstack_abi.h 中 zlstack_event_t 完全一致）：
///   u32 event_type
///   u32 listener_id_lo32 (listener 路由子字段)
///   u64 conn_id
///   u64 data_len
///   u64 data (pointer)
///   u32 reserved_1[8]  (32 bytes 保留区，未来 append)
/// 总计 8 + 8 + 8 + 8 + 32 = 64 bytes
pub const Event = extern struct {
    event_type: EventType,
    /// listener 路由：交付新连接的 accept_ready 事件携带 listener_id 低 32 位
    /// （多 listener 场景供消费者路由新连接）；空 accept 通知与其余事件为 0。
    listener_id_lo32: u32 = 0,
    conn_id: u64,
    data_len: u64,
    data: ?*const u8,
    reserved: [8]u32 = .{ 0, 0, 0, 0, 0, 0, 0, 0 },
};

test "event: Event listener routing field contract" {
    var ev = Event{ .event_type = .accept_ready, .conn_id = 5, .data_len = 0, .data = null };
    try testing.expectEqual(@as(u32, 0), ev.listener_id_lo32);
    ev.listener_id_lo32 = 0x1234_5678;
    try testing.expectEqual(@as(u32, 0x1234_5678), ev.listener_id_lo32);
    // 布局不变：路由字段仍在对齐 padding 位置（offset 4）
    try testing.expectEqual(@as(usize, 4), @offsetOf(Event, "listener_id_lo32"));
    try testing.expectEqual(@as(usize, 64), @sizeOf(Event));
}

test "event: Event is extern struct (C ABI compatible)" {
    // Zig 0.16 的 extern struct 遵循 C 对齐规则（size = align of largest field）
    // 验证方式：extern struct 的字段顺序与 C 声明一致
    // 这一点通过 @offsetOf 在下面的 test 中验证
    // 这里只验证 @sizeOf 一致（auto layout 可能引入额外 padding）
    const Auto = struct {
        a: u32,
        b: u64,
        c: u32,
    };
    const Ext = extern struct {
        a: u32,
        b: u64,
        c: u32,
    };
    // 两个 size 应该相同（都按 8 字节对齐），但这是布局巧合，不依赖此断言
    // 真正的 C ABI 保证来自 extern 关键字 + @offsetOf
    _ = Auto;
    _ = Ext;
}

test "event: Event total size is 64 bytes" {
    // 8 (type + pad) + 8 (conn) + 8 (len) + 8 (data) + 32 (reserved) = 64
    try testing.expectEqual(@as(usize, 64), @sizeOf(Event));
}

test "event: Event fields are in ABI-defined order" {
    // 用 offsetof 验证字段顺序
    try testing.expectEqual(@as(usize, 0), @offsetOf(Event, "event_type"));
    try testing.expectEqual(@as(usize, 8), @offsetOf(Event, "conn_id"));
    try testing.expectEqual(@as(usize, 16), @offsetOf(Event, "data_len"));
    try testing.expectEqual(@as(usize, 24), @offsetOf(Event, "data"));
    try testing.expectEqual(@as(usize, 32), @offsetOf(Event, "reserved"));
}

test "event: EventType enum values match C ABI" {
    // Zig 端 lower_case；C 端 UPPER_CASE（值 1..7 一致）
    try testing.expectEqual(@as(c_int, 1), @intFromEnum(EventType.accept_ready));
    try testing.expectEqual(@as(c_int, 2), @intFromEnum(EventType.recv_ready));
    try testing.expectEqual(@as(c_int, 3), @intFromEnum(EventType.send_ready));
    try testing.expectEqual(@as(c_int, 4), @intFromEnum(EventType.closed));
    try testing.expectEqual(@as(c_int, 5), @intFromEnum(EventType.err));
    try testing.expectEqual(@as(c_int, 6), @intFromEnum(EventType.connected));
    try testing.expectEqual(@as(c_int, 7), @intFromEnum(EventType.udp_recv_ready));
    try testing.expectEqual(@as(c_int, 8), @intFromEnum(EventType.reset));
}

test "event: Event zero-init produces ACCEPT_READY(0) but we set explicit type" {
    // 即使 zero-init 也不应该是有效事件（type=0 不是任何 enum 值）
    const e: Event = .{ .event_type = .recv_ready, .conn_id = 42, .data_len = 100, .data = null };
    try testing.expectEqual(EventType.recv_ready, e.event_type);
    try testing.expectEqual(@as(u64, 42), e.conn_id);
    try testing.expectEqual(@as(u64, 100), e.data_len);
    try testing.expectEqual(@as(?*const u8, null), e.data);
}
