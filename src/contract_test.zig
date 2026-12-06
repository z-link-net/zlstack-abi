// Contract witness: generated manifest values must equal the published ABI.
// This file deliberately imports the individual modules instead of lib.zig to
// avoid an import cycle through lib.zig's test aggregator.
const std = @import("std");
const testing = std.testing;
const contract = @import("contract_generated.zig");

const backend_desc = @import("backend_desc.zig");
const config = @import("config.zig");
const error_mod = @import("error.zig");
const event = @import("event.zig");
const ipc = @import("ipc.zig");
const lease = @import("lease.zig");
const metadata = @import("metadata.zig");
const mgmt_proto = @import("mgmt_proto.zig");
const net_addr = @import("net_addr.zig");
const shm_control = @import("shm_control.zig");
const shm_pool = @import("shm_pool.zig");
const tls_offload = @import("tls_offload.zig");

test "contract: versions match manifest" {
    try testing.expectEqual(contract.abi_version.major, metadata.version.major);
    try testing.expectEqual(contract.abi_version.minor, metadata.version.minor);
    try testing.expectEqual(contract.abi_version.patch, metadata.version.patch);
    try testing.expectEqual(contract.pool_layout_version, shm_pool.POOL_LAYOUT_VERSION);
    try testing.expectEqual(contract.shm_pool_header_version, shm_pool.HEADER_VERSION);
    try testing.expectEqual(contract.mgmt_version, mgmt_proto.MGMT_VERSION);
    try testing.expectEqual(contract.shm_control_version, shm_control.SHM_ABI_VERSION_1);
    try testing.expectEqual(contract.shm_control_dynamic_version, shm_control.SHM_ABI_VERSION_2);
}

test "contract: magic values match manifest" {
    try testing.expectEqual(contract.magic.ipc, ipc.HEADER_MAGIC);
    try testing.expectEqual(contract.magic.shm_control, shm_control.SHM_MAGIC);
    try testing.expectEqual(contract.magic.mgmt, mgmt_proto.MGMT_MAGIC);
    try testing.expectEqual(contract.magic.shm_pool, shm_pool.POOL_MAGIC);
    try testing.expectEqualStrings(contract.magic.ipc_text, "ZLST");
    try testing.expectEqualStrings(contract.magic.shm_control_text, "ZLSC");
    try testing.expectEqualStrings(contract.magic.mgmt_text, "ZLMG");
    try testing.expectEqualStrings(contract.magic.shm_pool_text, "ZLSP");
}

test "contract: IPC message ids and limits match manifest" {
    try testing.expectEqual(contract.ipc.register_app, @intFromEnum(ipc.IpcMsgType.register_app));
    try testing.expectEqual(contract.ipc.get_dns_config, @intFromEnum(ipc.IpcMsgType.get_dns_config));
    try testing.expectEqual(contract.ipc.activate_udp_ownership, @intFromEnum(ipc.IpcMsgType.activate_udp_ownership));
    try testing.expectEqual(contract.ipc.accept_batch_max, ipc.ACCEPT_BATCH_MAX);
    try testing.expectEqual(contract.ipc.close_batch_max, ipc.CLOSE_BATCH_MAX);
    try testing.expectEqual(contract.ipc.max_record_bytes, ipc.MAX_IPC_RECORD_BYTES);
    try testing.expectEqual(contract.defaults.umem_headroom, ipc.UMEM_HEADROOM);
}

test "contract: event values match manifest" {
    try testing.expectEqual(contract.events.accept_ready, @intFromEnum(event.EventType.accept_ready));
    try testing.expectEqual(contract.events.recv_ready, @intFromEnum(event.EventType.recv_ready));
    try testing.expectEqual(contract.events.send_ready, @intFromEnum(event.EventType.send_ready));
    try testing.expectEqual(contract.events.closed, @intFromEnum(event.EventType.closed));
    try testing.expectEqual(contract.events.err, @intFromEnum(event.EventType.err));
    try testing.expectEqual(contract.events.connected, @intFromEnum(event.EventType.connected));
    try testing.expectEqual(contract.events.udp_recv_ready, @intFromEnum(event.EventType.udp_recv_ready));
    try testing.expectEqual(contract.events.reset, @intFromEnum(event.EventType.reset));
}

test "contract: all error values match manifest" {
    inline for (@typeInfo(error_mod.Error).@"enum".fields) |field| {
        try testing.expectEqual(
            @field(contract.errors, field.name),
            @as(c_int, @intCast(field.value)),
        );
    }
}

test "contract: C ABI capability bits match manifest" {
    try testing.expectEqual(contract.capabilities.abi.zero_copy, @intFromEnum(metadata.Capability.ZERO_COPY));
    try testing.expectEqual(contract.capabilities.abi.af_xdp, @intFromEnum(metadata.Capability.AF_XDP));
    try testing.expectEqual(contract.capabilities.abi.dpdk, @intFromEnum(metadata.Capability.DPDK));
    try testing.expectEqual(contract.capabilities.abi.tls, @intFromEnum(metadata.Capability.TLS));
    try testing.expectEqual(contract.capabilities.abi.http3_quic, @intFromEnum(metadata.Capability.HTTP3_QUIC));
    try testing.expectEqual(contract.capabilities.abi.tcp_fast_open, @intFromEnum(metadata.Capability.TCP_FAST_OPEN));
    try testing.expectEqual(contract.capabilities.abi.tcp_sack, @intFromEnum(metadata.Capability.TCP_SACK));
    try testing.expectEqual(contract.capabilities.abi.batch_send, @intFromEnum(metadata.Capability.BATCH_SEND));
    try testing.expectEqual(contract.capabilities.frozen_abi_mask, metadata.FROZEN_CAPABILITIES);
}

test "contract: IPC capability bits match manifest" {
    try testing.expectEqual(contract.capabilities.ipc.dynamic_ring, shm_control.SHM_CAP_DYNAMIC_RING);
    try testing.expectEqual(contract.capabilities.ipc.dynamic_ring, ipc.NEG_CAP_DYNAMIC_RING);
    try testing.expectEqual(contract.capabilities.ipc.dns_config, ipc.NEG_CAP_DNS_CONFIG);
    try testing.expectEqual(contract.capabilities.ipc.udp_auto, ipc.NEG_CAP_UDP_AUTO);
    try testing.expectEqual(contract.capabilities.ipc.udp_ownership_prepare, ipc.NEG_CAP_UDP_OWNERSHIP_PREPARE);
    try testing.expectEqual(contract.capabilities.ipc.udp_ownership_activate, ipc.NEG_CAP_UDP_OWNERSHIP_ACTIVATE);
}

test "contract: layout sizes match manifest" {
    try testing.expectEqual(contract.layouts.Handle, @sizeOf(u64));
    try testing.expectEqual(contract.layouts.Event, @sizeOf(event.Event));
    try testing.expectEqual(contract.layouts.Config, @sizeOf(config.Config));
    try testing.expectEqual(contract.layouts.IpcHeader, @sizeOf(ipc.IpcHeader));
    try testing.expectEqual(contract.layouts.ShmDescriptor, @sizeOf(ipc.ShmDescriptor));
    try testing.expectEqual(contract.layouts.SocketAddr, @sizeOf(net_addr.SocketAddr));
    try testing.expectEqual(contract.layouts.PacketDesc, @sizeOf(backend_desc.PacketDesc));
    try testing.expectEqual(contract.layouts.TlsCryptoInfo, @sizeOf(tls_offload.TlsCryptoInfo));
    try testing.expectEqual(contract.layouts.AppAcceptEntry, @sizeOf(shm_control.AppAcceptEntry));
    try testing.expectEqual(contract.layouts.AppCloseEntry, @sizeOf(shm_control.AppCloseEntry));
    try testing.expectEqual(contract.layouts.ZlstackBuf, @sizeOf(lease.ZlstackBuf));
}

test "contract: pool geometry defaults match manifest" {
    try testing.expectEqual(contract.defaults.max_shm_shards, shm_pool.MAX_SHM_SHARDS);
    try testing.expectEqual(contract.defaults.max_af_xdp_queues, shm_pool.MAX_AF_XDP_QUEUES);
    try testing.expectEqual(contract.defaults.max_lend_stack_per_queue, shm_pool.MAX_LEND_STACK_PER_QUEUE);
    try testing.expectEqual(contract.defaults.lifecycle_ring_capacity, shm_pool.LIFECYCLE_RING_CAPACITY);
    try testing.expectEqual(contract.defaults.udp_sub_ring_capacity, shm_pool.DEFAULT_UDP_SUB_RING_CAPACITY);
    try testing.expectEqual(contract.defaults.control_ring_capacity_v1, shm_control.AppControlShm.RING_CAPACITY);
}
