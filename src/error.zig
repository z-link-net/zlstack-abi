// zlstack-abi/src/error.zig
// zlstack 错误码（v1 ABI 契约）
//
// v1 规则：
//   - 0 是 SUCCESS
//   - 负数是错误码
//   - 错误码值**永不复用**：deprecated 错误保留值，不重新分配
//   - 任何扩展必须 append，绝不修改已有值

const std = @import("std");
const testing = std.testing;
const contract = @import("contract_generated.zig");

pub const Error = enum(c_int) {
    /// 操作成功
    SUCCESS = contract.errors.SUCCESS,
    /// 操作会阻塞，需重试
    WOULD_BLOCK = contract.errors.WOULD_BLOCK,
    /// 非法 fd/handle
    BAD_FD = contract.errors.BAD_FD,
    /// 内存不足
    NO_MEMORY = contract.errors.NO_MEMORY,
    /// 参数无效
    INVALID = contract.errors.INVALID,
    /// 操作不支持
    NOT_SUPPORTED = contract.errors.NOT_SUPPORTED,
    /// 后端不可用
    BACKEND_UNAVAILABLE = contract.errors.BACKEND_UNAVAILABLE,
    /// 对端重置连接 (ECONNRESET)
    CONN_RESET = contract.errors.CONN_RESET,
    /// 操作或连接超时 (ETIMEDOUT)
    TIMED_OUT = contract.errors.TIMED_OUT,
    /// 连接被拒绝 (ECONNREFUSED)
    CONN_REFUSED = contract.errors.CONN_REFUSED,
    /// 地址或端口已被占用 (EADDRINUSE)
    ADDR_IN_USE = contract.errors.ADDR_IN_USE,
    /// 连接已关闭或管道破裂 (EPIPE/CLOSED)
    CLOSED = contract.errors.CLOSED,
    /// 缓冲区空间不足 (ENOBUFS/EMSGSIZE)
    BUFFER_TOO_SMALL = contract.errors.BUFFER_TOO_SMALL,
    /// DNS servers have not been configured by the daemon.
    DNS_NOT_CONFIGURED = contract.errors.DNS_NOT_CONFIGURED,
    /// 未知错误（兜底）
    UNKNOWN = contract.errors.UNKNOWN,

    /// 将 Zig `anyerror` 映射到 v1 ABI 错误码
    ///
    /// 映射规则：
    /// - 命中已知变体 → 返回对应 v1 错误码
    /// - 命中 OutOfMemory → NO_MEMORY
    /// - 其他错误 → UNKNOWN（兜底，不重新分配值）
    ///
    /// 这确保 v1 ABI 错误码单一真相源，不再有镜像枚举（如 ZlResult）。
    pub fn fromZigError(err: anyerror) Error {
        if (err == error.WouldBlock) return .WOULD_BLOCK;
        if (err == error.BadFd) return .BAD_FD;
        if (err == error.OutOfMemory) return .NO_MEMORY;
        if (err == error.InvalidArgument) return .INVALID;
        if (err == error.NotSupported) return .NOT_SUPPORTED;
        if (err == error.BackendUnavailable) return .BACKEND_UNAVAILABLE;
        if (err == error.ConnectionResetByPeer) return .CONN_RESET;
        if (err == error.Timeout or err == error.ConnectionTimedOut) return .TIMED_OUT;
        if (err == error.ConnectionRefused) return .CONN_REFUSED;
        if (err == error.AddressInUse) return .ADDR_IN_USE;
        if (err == error.ConnectionClosed or err == error.BrokenPipe) return .CLOSED;
        if (err == error.NoSpaceLeft or err == error.BufferTooSmall) return .BUFFER_TOO_SMALL;
        return .UNKNOWN;
    }
};

/// C 兼容类型别名
pub const code_t = c_int;

test "error: SUCCESS is 0 (matches ZLSTACK_SUCCESS macro)" {
    try testing.expectEqual(@as(c_int, 0), @intFromEnum(Error.SUCCESS));
}

test "error: WOULD_BLOCK is -1 (matches ZLSTACK_ERROR_WOULD_BLOCK)" {
    try testing.expectEqual(@as(c_int, -1), @intFromEnum(Error.WOULD_BLOCK));
}

test "error: BAD_FD is -2 (matches ZLSTACK_ERROR_BAD_FD)" {
    try testing.expectEqual(@as(c_int, -2), @intFromEnum(Error.BAD_FD));
}

test "error: all v1 error codes match C ABI values" {
    const cases = .{
        .{ Error.SUCCESS, @as(c_int, 0) },
        .{ Error.WOULD_BLOCK, @as(c_int, -1) },
        .{ Error.BAD_FD, @as(c_int, -2) },
        .{ Error.NO_MEMORY, @as(c_int, -3) },
        .{ Error.INVALID, @as(c_int, -4) },
        .{ Error.NOT_SUPPORTED, @as(c_int, -5) },
        .{ Error.BACKEND_UNAVAILABLE, @as(c_int, -6) },
        .{ Error.CONN_RESET, @as(c_int, -7) },
        .{ Error.TIMED_OUT, @as(c_int, -8) },
        .{ Error.CONN_REFUSED, @as(c_int, -9) },
        .{ Error.ADDR_IN_USE, @as(c_int, -10) },
        .{ Error.CLOSED, @as(c_int, -11) },
        .{ Error.BUFFER_TOO_SMALL, @as(c_int, -12) },
        .{ Error.DNS_NOT_CONFIGURED, @as(c_int, -13) },
        .{ Error.UNKNOWN, @as(c_int, -99) },
    };
    inline for (cases) |c| {
        try testing.expectEqual(c[1], @intFromEnum(c[0]));
    }
}

test "error: Error is c_int sized (matches C enum)" {
    try testing.expectEqual(@as(usize, @sizeOf(c_int)), @sizeOf(Error));
}
