//! Native C-consumer test oracle. Not installed or exported by the ABI library.
const std = @import("std");
const ipc = @import("ipc.zig");
const event = @import("event.zig");
const errors = @import("error.zig");
const lease = @import("lease.zig");
const capability = @import("metadata.zig").Capability;

const structs = .{
    event.Event,
    ipc.IpcHeader,
    ipc.CloseBatchReq,
    ipc.CloseBatchResp,
    @import("config.zig").Config,
    lease.ZlstackBuf,
};
const primitives = .{
    c_int,                                     u64,                                                           u64, u64, u64, event.EventType,
    *const fn (?*anyopaque) callconv(.c) void, *const fn (u32, [*:0]const u8, ?*anyopaque) callconv(.c) void,
};
const constants = .{
    @intFromEnum(errors.Error.SUCCESS),
    @intFromEnum(errors.Error.WOULD_BLOCK),
    @intFromEnum(errors.Error.BAD_FD),
    @intFromEnum(errors.Error.NO_MEMORY),
    @intFromEnum(errors.Error.INVALID),
    @intFromEnum(errors.Error.NOT_SUPPORTED),
    @intFromEnum(errors.Error.BACKEND_UNAVAILABLE),
    @intFromEnum(errors.Error.UNKNOWN),
    @intFromEnum(event.EventType.accept_ready),
    @intFromEnum(event.EventType.recv_ready),
    @intFromEnum(event.EventType.send_ready),
    @intFromEnum(event.EventType.closed),
    @intFromEnum(event.EventType.err),
    @intFromEnum(event.EventType.connected),
    @intFromEnum(event.EventType.udp_recv_ready),
    @intFromEnum(event.EventType.reset),
    @intFromEnum(ipc.IpcMsgType.register_app),
    @intFromEnum(ipc.IpcMsgType.bind_port),
    @intFromEnum(ipc.IpcMsgType.connect_req),
    @intFromEnum(ipc.IpcMsgType.accept_conn),
    @intFromEnum(ipc.IpcMsgType.close_conn),
    @intFromEnum(ipc.IpcMsgType.async_event),
    @intFromEnum(ipc.IpcMsgType.register_async),
    @intFromEnum(ipc.IpcMsgType.bind_port_all),
    @intFromEnum(ipc.IpcMsgType.register_worker),
    @intFromEnum(ipc.IpcMsgType.bind_udp_port),
    @intFromEnum(ipc.IpcMsgType.handoff_takeover),
    @intFromEnum(ipc.IpcMsgType.accept_conn_batch),
    @intFromEnum(ipc.IpcMsgType.close_conn_batch),
    ipc.CLOSE_BATCH_MAX,
    ipc.MAX_IPC_RECORD_BYTES,
    @import("handle.zig").Handle.INVALID,
    lease.BufFlags.FIN,
    lease.BufFlags.RST,
    lease.BufFlags.LENT_UMEM,
    lease.BufFlags.PUSH_NOW,
    @intFromEnum(capability.ZERO_COPY),
    @intFromEnum(capability.AF_XDP),
    @intFromEnum(capability.DPDK),
    @intFromEnum(capability.TLS),
    @intFromEnum(capability.HTTP3_QUIC),
    @intFromEnum(capability.TCP_FAST_OPEN),
    @intFromEnum(capability.TCP_SACK),
    @intFromEnum(capability.BATCH_SEND),
};
const count = blk: {
    var n: usize = constants.len + 2 * primitives.len;
    for (structs) |T| n += 2 + std.meta.fields(T).len;
    break :blk n;
};
const values = blk: {
    var out: [count]i64 = undefined;
    var n: usize = 0;
    for (structs) |T| {
        out[n] = @sizeOf(T);
        out[n + 1] = @alignOf(T);
        n += 2;
        for (std.meta.fields(T)) |field| {
            out[n] = @offsetOf(T, field.name);
            n += 1;
        }
    }
    for (primitives) |T| {
        out[n] = @sizeOf(T);
        out[n + 1] = @alignOf(T);
        n += 2;
    }
    for (constants) |value| {
        out[n] = value;
        n += 1;
    }
    break :blk out;
};

export fn zl_abi_probe_count() u32 {
    return values.len;
}

export fn zl_abi_probe_value(index: u32) i64 {
    return if (index < values.len) values[index] else std.math.minInt(i64);
}
