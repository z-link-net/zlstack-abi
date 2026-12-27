//! zlstackd 进程间通信 (IPC) 协议定义与控制面消息结构。
//! 供 daemon 与客户端共享，保证控制面消息的二进制兼容。

const std = @import("std");
const metadata = @import("metadata.zig");
const shm_control = @import("shm_control.zig");
const contract = @import("contract_generated.zig");
const shm_pool_types = @import("shm_pool_types.zig");

/// IPC 注册掩码与 zl_capabilities() 属于不同协议。bit 0 在这里表示
/// 动态控制环，在 C ABI 能力掩码中表示零拷贝类型契约。
/// 对端忽略本协议中尚未识别的位。
/// 控制环动态容量能力位（镜像 shm_control.SHM_CAP_DYNAMIC_RING，同一数值）
pub const NEG_CAP_DYNAMIC_RING: u64 = contract.capabilities.ipc.dynamic_ring;
/// 注册响应中的能力位，与 SHM 能力位相互独立。
pub const NEG_CAP_DNS_CONFIG: u64 = contract.capabilities.ipc.dns_config;
pub const NEG_CAP_UDP_AUTO: u64 = contract.capabilities.ipc.udp_auto;
/// PeerAddr v2：AcceptConn/AcceptBatch 响应与控制环 accept 条目携带对端地址/代际。
/// 客户端在 RegisterAppReq.requested_abi_version 中传 3 请求；旧版 daemon 忽略并回 v2 无该位。
pub const NEG_CAP_PEER_PASSTHROUGH_V2: u64 = contract.capabilities.ipc.peer_passthrough_v2;
pub const ABI_VERSION_REQUEST_PEER_PASSTHROUGH_V2: u32 = 3;
/// Stage3-① per-worker RX 唤醒 eventfd：客户端在 RegisterAppReq.requested_abi_version
/// 中传 4 请求；daemon 为每个 worker 创建 eventfd，随 register_app 响应
/// （SCM_RIGHTS，fd 顺序 rx/tx/worker0..workerN-1）下发并回置该位。
/// 旧 daemon 忽略版本 4 并保持 2 fd/无该位；未知位必须忽略。
pub const NEG_CAP_WORKER_RX_EFD: u64 = contract.capabilities.ipc.worker_rx_efd;
pub const ABI_VERSION_REQUEST_WORKER_RX_EFD: u32 = 4;
/// Shard-Direct 独立数据面 region：客户端在 RegisterAppReq.requested_abi_version 中传 5
/// 请求能力；在能力位回置后再发 shard_direct_attach 获取 region。未实现前 daemon 不宣告该位。
pub const NEG_CAP_SHARD_DIRECT: u64 = contract.capabilities.ipc.shard_direct;
pub const ABI_VERSION_REQUEST_SHARD_DIRECT: u32 = 5;
/// register_app 响应可携带的 worker RX eventfd 上限（= 睡眠位图 worker 上限）。
pub const MAX_WORKER_RX_EFDS: usize = shm_pool_types.MAX_SHM_SHARDS;

/// 返回 C ABI 能力位数值。用于 zl_capabilities()，不可混入 IPC 注册掩码。
pub inline fn semanticCapMask(cap: metadata.Capability) u64 {
    return @bitCast(@intFromEnum(cap));
}

/// IPC 消息类型
pub const IpcMsgType = enum(u8) {
    register_app = contract.ipc.register_app,
    bind_port = contract.ipc.bind_port,
    connect_req = contract.ipc.connect_req,
    accept_conn = contract.ipc.accept_conn,
    close_conn = contract.ipc.close_conn,
    async_event = contract.ipc.async_event,
    register_async = contract.ipc.register_async, // 客户端在 register_app 之后再次 connect，用于纯 async_event 通道
    bind_port_all = contract.ipc.bind_port_all, // 广播到所有 processing shards 的监听端口绑定
    register_worker = contract.ipc.register_worker, // 注册 worker 并分配 AF_XDP 队列
    bind_udp_port = contract.ipc.bind_udp_port,
    handoff_takeover = contract.ipc.handoff_takeover, // 零停机连接迁移与热接管
    accept_conn_batch = contract.ipc.accept_conn_batch, // 批量 accept：一次 IPC 往返接受多个连接
    close_conn_batch = contract.ipc.close_conn_batch, // 批量 close：单条 IPC 携带至多 CLOSE_BATCH_MAX 个连接，根除 FIN 洪峰下的 UDS 拥塞
    share_umem = contract.ipc.share_umem, // 历史任务15：daemon 共享 UMEM memfd 给 app（直接 UMEM 借出零拷贝 TX）
    set_tls_crypto = contract.ipc.set_tls_crypto, // 阶段三：下发对称密钥开启网卡硬件 Inline TLS 卸载
    get_dns_config = contract.ipc.get_dns_config,
    bind_udp_auto = contract.ipc.bind_udp_auto,
    shard_direct_attach = contract.ipc.shard_direct_attach,
};

/// IPC 消息头部魔数。单一真相源：contract manifest。
pub const HEADER_MAGIC: u32 = contract.magic.ipc;

/// IPC 消息头部 (extern struct, C ABI 兼容)
pub const IpcHeader = extern struct {
    // F7 魔数命名空间："ZLST" 为 IPC UDS 报文头的根魔数，被 zlstack io.zig /
    // zlcore ipc.zig 以硬编码字面量校验（跨仓契约），不得单方改值。
    // 控制环("ZLSC")/管理协议("ZLMG") 各自使用独立魔数，见 shm_control / mgmt_proto。
    magic: u32 = HEADER_MAGIC, // "ZLST"
    msg_type: IpcMsgType,
    reserved: u8 = 0,
    len: u16, // 后续载荷的长度
};

/// 单条 IPC 控制记录的最大总字节数，包含 IpcHeader。
/// 已放大以支持批量 accept 响应承载更多 conn_ids（ACCEPT_BATCH_MAX 64 × u64 = 512B）。
pub const MAX_IPC_RECORD_BYTES: usize = contract.ipc.max_record_bytes;

/// 环上投递的零拷贝数据包描述符
pub const ShmDescriptor = extern struct {
    conn_id: u64, // 连接 ID
    buf_index: u32, // 共享内存 Buffer 的数组索引
    offset: u32, // 载荷数据在 Buffer 内的偏移量
    len: u32, // 载荷数据长度
    flags: u32, // 连接事件/状态标志 (如 FIN=1, RST=2, ERR=4)

    pub const FLAG_FIN: u32 = 1;
    pub const FLAG_RST: u32 = 2;
    pub const FLAG_ERR: u32 = 4;
    /// 连接已建立（TCP 握手完成）控制通知，通过 SHM RX ring 投递
    pub const FLAG_CONNECTED: u32 = 8;
    /// 发送窗口可用控制通知，通过 SHM RX ring 投递
    pub const FLAG_SEND_READY: u32 = 16;
    /// 直接 UMEM 借出（Direct UMEM Chunk Lending）（历史任务 15）。
    /// 置位时本描述符不携带 SHM buffer 数据，而是指向 app 直写的 UMEM 借出块：
    ///   buf_index = 借出 chunk 在 UMEM 内的 chunk 序号（addr = chunk<<12 + headroom）
    ///   offset    = 载荷在 chunk 内的偏移（通常 0）
    ///   len       = 载荷长度
    /// 数据已由 app 直接写入 daemon 共享的 UMEM 映射，daemon 侧零拷贝直接提交。
    pub const FLAG_LENT: u32 = 32;
    /// UDP 数据报标志位：指示 conn_id 携带 encoded 目标 IP 与端口
    pub const FLAG_UDP: u32 = 64;

    pub const FLAG_LENT_GEN_MASK: u32 = 0xFFFF_FF00;
    pub const FLAG_LENT_GEN_SHIFT: u5 = 8;

    pub inline fn packLendFlags(gen: u32) u32 {
        return FLAG_LENT | ((gen & 0x00FF_FFFF) << FLAG_LENT_GEN_SHIFT);
    }

    pub inline fn unpackLendGeneration(flags: u32) u32 {
        return (flags >> FLAG_LENT_GEN_SHIFT) & 0x00FF_FFFF;
    }
};

/// UMEM chunk 载荷起始偏移（4KB chunk 内保留的头部空间）。
/// 与 daemon af_xdp_umem_headroom 默认值一致，供 app 侧计算直写地址。
pub const UMEM_HEADROOM: u32 = contract.defaults.umem_headroom;

/// 异步事件通知 (Daemon -> App)
pub const AsyncEventType = enum(u8) {
    accept_ready = 1,
    connected = 2,
    closed = 3,
    err = 4,
    /// 发送窗口可用，可以继续发送数据
    /// 由 zlstackd 在 engine 生成 send_ready 事件时转发给 app
    send_ready = 5,
};

pub const AsyncEvent = extern struct {
    event_type: AsyncEventType,
    reserved: [7]u8 = [_]u8{0} ** 7,
    handle: u64, // listener_id 或 conn_id
};

// ============================================================================
// 请求与响应 Payload 定义
// ============================================================================

pub const RegisterAppReqV1 = extern struct {
    pid: i32,
    worker_count: u32,
};

pub const RegisterAppReq = extern struct {
    pid: i32,
    worker_count: u32,
    min_ring_capacity: u32 = 0, // 期望的最小控制环容量 (如 65536 或 131072)
    requested_abi_version: u32 = 0, // 期望的 ABI 版本号 (如 2)
};

pub const RegisterAppResp = extern struct {
    status: i32,
    hugepage_path: [128]u8, // 共享大页文件的绝对路径
    pool_size: u64, // 共享内存池总字节大小
    rx_ring_offset: u64, // RX Ring 在 HugePage 映射区内的偏移量
    tx_ring_offset: u64, // TX Ring 在 HugePage 映射区内的偏移量
    control_shm_offset: u64 = 0, // 方案 01: AppControlShm 在 HugePage 映射区内的偏移量
    control_shm_size: u64 = 0, // 方案 01: AppControlShm 的总字节大小
    negotiated_abi_version: u32 = 1, // 协商生效的 ABI 版本
    negotiated_ring_capacity: u32 = 32768, // 协商生效的控制环容量
    /// IPC 注册能力位掩码。未知位必须忽略。
    negotiated_capabilities: u64 = 0,
};

/// 共享 UMEM 借出请求（指定 queue_id，默认 0）（历史任务 15）。
pub const ShareUmemReq = extern struct {
    queue_id: u32 = 0,
    reserved: u32 = 0,
};

/// 共享 UMEM 借出响应。daemon 通过 SCM_RIGHTS 附带指定队列（历史任务 15）
/// UMEM 的 memfd；App mmap 后得到与 daemon 一致的 UMEM 映射，配合 SHM
/// 头部中的 lend_queues 直写借出 chunk。
pub const ShareUmemResp = extern struct {
    status: i32,
    umem_size: u64, // UMEM 字节数
    umem_chunk_size: u32, // 单 chunk 字节数（4KB）
    queue_id: u32 = 0,
};

pub const GetDnsConfigReq = extern struct { version: u32 = 1 };
pub const DnsServerV1 = extern struct {
    ipv4: [4]u8 = .{ 0, 0, 0, 0 },
    port: u16 = 0,
    reserved: u16 = 0,
};
pub const GetDnsConfigResp = extern struct {
    status: i32 = 0,
    version: u32 = 1,
    servers: [2]DnsServerV1 = .{ .{}, .{} },
    server_count: u32 = 0,
    timeout_ms: u32 = 0,
    attempts: u32 = 0,
};

/// 带版本的请求；daemon 会选择一个独占的临时 UDP 端口。
pub const BindUdpAutoReq = extern struct { version: u32 = 1 };
pub const BindUdpAutoResp = extern struct {
    status: i32 = 0,
    port: u16 = 0,
    reserved: u16 = 0,
    listener_id: u64 = 0,
};

pub const BindPortReq = extern struct {
    port: u16,
};

pub const BindPortResp = extern struct {
    status: i32,
    listener_id: u64,
};

pub const BindUdpPortResp = extern struct {
    status: i32,
    listener_id: u64,
    udp_sub_ring_offset: u64 = 0,
};

pub const ConnectReq = extern struct {
    remote_ip: u32,
    remote_port: u16,
};

pub const ConnectResp = extern struct {
    status: i32,
    conn_id: u64,
};

pub const AcceptConnReq = extern struct {
    listener_id: u64,
};

pub const AcceptConnResp = extern struct {
    status: i32,
    conn_id: u64,
    /// 对端 IPv4（网络序字节，与 sockaddr_in.addr 同字节序）；peer_family=2 时有效。
    peer_ip4: u32 = 0,
    /// 对端端口（网络序字节，与 PeerAddr.port 一致）。
    peer_port: u16 = 0,
    /// 地址族：0=未知（IPv6/旧 daemon），2=AF_INET。
    peer_family: u16 = 0,
    /// 连接代际（daemon 单调递增，防 conn_id 复用 ABA）。
    generation: u64 = 0,
    /// 对端 IPv6（16 字节网络序）；peer_family=10 时有效。
    peer_ip6: [16]u8 = [_]u8{0} ** 16,
};

/// 早期 AcceptConnResp 布局（旧版 daemon 响应长度）。
pub const AcceptConnRespV1 = extern struct {
    status: i32,
    conn_id: u64,
};
pub const ACCEPT_CONN_RESP_LEGACY_SIZE: usize = @sizeOf(AcceptConnRespV1);

/// 单次批量 accept 的最大连接数。响应载荷为固定大小数组，
/// 每个连接附带一对 rx/tx eventfd（经 SCM_RIGHTS 传递，共 2*N 个 fd）。
/// 64 连接 = 128 fd < SCM_RIGHTS 单条 cmsg 上限(~253)，安全。
/// 16→64，单批 IPC 往返取更多连接，减少 accept_ready（P0-3 2026-09-02）
/// re-notify ping-pong 次数（高并发建连吞吐受每往返连接数限制）。
pub const ACCEPT_BATCH_MAX: usize = contract.ipc.accept_batch_max;

pub const AcceptBatchReq = extern struct {
    listener_id: u64,
    max_count: u32,
    reserved: u32 = 0,
};

pub const AcceptBatchResp = extern struct {
    status: i32,
    count: u32,
    conn_ids: [ACCEPT_BATCH_MAX]u64 = [_]u64{0} ** ACCEPT_BATCH_MAX,
    queue_ids: [ACCEPT_BATCH_MAX]u8 = [_]u8{0} ** ACCEPT_BATCH_MAX,
    /// v2 对端地址/代际（与 conn_ids 索引对齐）；旧 daemon 响应不含这些字段。
    peer_ip4: [ACCEPT_BATCH_MAX]u32 = [_]u32{0} ** ACCEPT_BATCH_MAX,
    peer_port: [ACCEPT_BATCH_MAX]u16 = [_]u16{0} ** ACCEPT_BATCH_MAX,
    generation: [ACCEPT_BATCH_MAX]u64 = [_]u64{0} ** ACCEPT_BATCH_MAX,
    peer_ip6: [ACCEPT_BATCH_MAX][16]u8 = [_][16]u8{[_]u8{0} ** 16} ** ACCEPT_BATCH_MAX,
};
/// v2 之前 AcceptBatchResp 的前缀长度（用于兼容旧版 daemon 响应）。
pub const ACCEPT_BATCH_RESP_LEGACY_SIZE: usize = @offsetOf(AcceptBatchResp, "peer_ip4");

pub const CloseConnReq = extern struct {
    conn_id: u64,
};

pub const CloseConnResp = extern struct {
    status: i32,
};

/// 单次批量 close 的最大连接数。raw 载荷大小：
/// 4(count) + 4(padding) + 32*8(conn_ids) = 264B，远小于
/// MAX_IPC_RECORD_BYTES(2048) - IpcHeader。单条 IPC 携带 32 个连接
/// 替代 32 次逐连接 close_conn（每次一个 sendmsg 内核往返），
/// 在 FIN 洪峰（批量断连）下根除 UDS 发送队列拥塞。
/// 旧版/非批处理客户端继续使用 close_conn = 5（向后兼容 fallback）。
pub const CLOSE_BATCH_MAX: usize = contract.ipc.close_batch_max;

pub const CloseBatchReq = extern struct {
    count: u32,
    reserved: u32 = 0,
    conn_ids: [CLOSE_BATCH_MAX]u64 = [_]u64{0} ** CLOSE_BATCH_MAX,
};

pub const CloseBatchResp = extern struct {
    status: i32,
    closed_count: u32,
};

pub const RegisterWorkerReq = extern struct {
    worker_id: u16,
    numa_node: u32,
    cpu_id: u32,
};

pub const RegisterWorkerResp = extern struct {
    status: i32,
    queue_id: u32,
};

pub const HandoffTakeoverReq = extern struct {
    old_pid: i32,
    new_pid: i32,
    port: u16,
    reserved: u16 = 0,
};

pub const HandoffTakeoverResp = extern struct {
    status: i32,
    active_conn_count: u32,
};

pub const tls_offload = @import("tls_offload.zig");
pub const SetTlsCryptoReq = extern struct {
    conn_id: u64,
    crypto_info: tls_offload.TlsCryptoInfo,
};

pub const SetTlsCryptoResp = extern struct {
    status: i32,
};

/// Shard-Direct 独立 region attach 请求（在 register_app 协商能力位后发送）。
pub const ShardDirectAttachReq = extern struct {
    requested_layout_version: u32 = contract.defaults.shard_direct_layout_version,
    ring_capacity: u32 = 0, // 0 = 使用布局默认
    flags: u32 = 0,
    reserved: u32 = 0,
};

/// Shard-Direct attach 响应；成功时附带 region memfd。
pub const ShardDirectAttachResp = extern struct {
    status: i32 = 0,
    worker_count: u16 = 0,
    shard_count: u16 = 0,
    lane_count: u32 = 0,
    ring_capacity: u32 = 0,
    slot_stride: u32 = 0,
    reserved0: u32 = 0,
    region_size: u64 = 0,
    layout_hash: u64 = 0,
    lanes_offset: u64 = 0,
    slots_offset: u64 = 0,
    reserved1: u64 = 0,
};

comptime {
    if (@sizeOf(ShardDirectAttachReq) != 16) @compileError("ShardDirectAttachReq must be 16 bytes");
    if (@sizeOf(ShardDirectAttachResp) != 64) @compileError("ShardDirectAttachResp must be 64 bytes");
}

/// 返回受支持 v1 命令的精确请求载荷字节数。
pub fn expectedRequestLen(msg_type: IpcMsgType) ?usize {
    return switch (msg_type) {
        .register_app => @sizeOf(RegisterAppReq),
        .get_dns_config => @sizeOf(GetDnsConfigReq),
        .bind_udp_auto => @sizeOf(BindUdpAutoReq),
        .bind_port, .bind_port_all, .bind_udp_port => @sizeOf(BindPortReq),
        .connect_req => @sizeOf(ConnectReq),
        .accept_conn => @sizeOf(AcceptConnReq),
        .accept_conn_batch => @sizeOf(AcceptBatchReq),
        .close_conn => @sizeOf(CloseConnReq),
        .close_conn_batch => @sizeOf(CloseBatchReq),
        .register_worker => @sizeOf(RegisterWorkerReq),
        .handoff_takeover => @sizeOf(HandoffTakeoverReq),
        .share_umem => @sizeOf(ShareUmemReq),
        .set_tls_crypto => @sizeOf(SetTlsCryptoReq),
        .shard_direct_attach => @sizeOf(ShardDirectAttachReq),
        .async_event, .register_async => null,
    };
}

/// 返回消息的响应载荷字节数；register_async 无响应，返回 null。
pub fn expectedResponseLen(msg_type: IpcMsgType) ?usize {
    return switch (msg_type) {
        .register_app => @sizeOf(RegisterAppResp),
        .get_dns_config => @sizeOf(GetDnsConfigResp),
        .bind_udp_auto => @sizeOf(BindUdpAutoResp),
        .bind_port, .bind_port_all, .bind_udp_port => @sizeOf(BindPortResp),
        .connect_req => @sizeOf(ConnectResp),
        .accept_conn => @sizeOf(AcceptConnResp),
        .accept_conn_batch => @sizeOf(AcceptBatchResp),
        .close_conn => @sizeOf(CloseConnResp),
        .close_conn_batch => @sizeOf(CloseBatchResp),
        .register_worker => @sizeOf(RegisterWorkerResp),
        .handoff_takeover => @sizeOf(HandoffTakeoverResp),
        .share_umem => @sizeOf(ShareUmemResp),
        .set_tls_crypto => @sizeOf(SetTlsCryptoResp),
        .shard_direct_attach => @sizeOf(ShardDirectAttachResp),
        .async_event => @sizeOf(AsyncEvent),
        .register_async => null,
    };
}

test "ipc: every message has the expected response payload size" {
    inline for (std.meta.tags(IpcMsgType)) |msg_type| {
        const expected_len: ?usize = switch (msg_type) {
            .register_app => @sizeOf(RegisterAppResp),
            .bind_port => @sizeOf(BindPortResp),
            .connect_req => @sizeOf(ConnectResp),
            .accept_conn => @sizeOf(AcceptConnResp),
            .close_conn => @sizeOf(CloseConnResp),
            .async_event => @sizeOf(AsyncEvent),
            .register_async => null,
            .bind_port_all => @sizeOf(BindPortResp),
            .register_worker => @sizeOf(RegisterWorkerResp),
            .bind_udp_port => @sizeOf(BindPortResp), // UDP 端口绑定沿用 BindPortResp。
            .handoff_takeover => @sizeOf(HandoffTakeoverResp),
            .accept_conn_batch => @sizeOf(AcceptBatchResp),
            .close_conn_batch => @sizeOf(CloseBatchResp),
            .share_umem => @sizeOf(ShareUmemResp),
            .set_tls_crypto => @sizeOf(SetTlsCryptoResp),
            .get_dns_config => @sizeOf(GetDnsConfigResp),
            .bind_udp_auto => @sizeOf(BindUdpAutoResp),
            .shard_direct_attach => @sizeOf(ShardDirectAttachResp),
        };
        try std.testing.expectEqual(expected_len, expectedResponseLen(msg_type));
    }
}

test "ipc: shard direct attach layout and capability constants" {
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(ShardDirectAttachReq));
    try std.testing.expectEqual(@as(usize, 64), @sizeOf(ShardDirectAttachResp));
    try std.testing.expectEqual(@as(u8, 18), contract.ipc.shard_direct_attach);
    try std.testing.expectEqual(@as(u6, 35), contract.capabilities.ipc.shard_direct_bit);
    try std.testing.expectEqual(@as(u64, 1) << 35, NEG_CAP_SHARD_DIRECT);
    try std.testing.expectEqual(@as(u32, 5), ABI_VERSION_REQUEST_SHARD_DIRECT);
}

test "ipc: negotiated capability registry is consistent" {
    // 动态环位与 shm_control 契约同源
    try std.testing.expectEqual(@as(u64, 1), NEG_CAP_DYNAMIC_RING);
    try std.testing.expectEqual(shm_control.SHM_CAP_DYNAMIC_RING, NEG_CAP_DYNAMIC_RING);
    // 语义能力位段：ZERO_COPY 占 bit0，与 NEG_CAP_DYNAMIC_RING 同位（域重叠由
    // 协商双方各自按字段解读，不在此合并）；BATCH_SEND 与动态环位必须可分。
    try std.testing.expectEqual(@as(u64, 1) << 10, semanticCapMask(metadata.Capability.BATCH_SEND));
    try std.testing.expectEqual(@as(u64, 1) << 0, semanticCapMask(metadata.Capability.ZERO_COPY));
    // RegisterAppResp 默认值 = 空能力集（旧版对新版安全：未知位忽略）
    const resp: RegisterAppResp = .{ .status = 0, .hugepage_path = .{0} ** 128, .pool_size = 0, .rx_ring_offset = 0, .tx_ring_offset = 0 };
    try std.testing.expectEqual(@as(u64, 0), resp.negotiated_capabilities);
}

test "ipc: DNS configuration message has stable layout and distinct capability" {
    try std.testing.expectEqual(@as(usize, 4), @sizeOf(GetDnsConfigReq));
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(DnsServerV1));
    try std.testing.expectEqual(@as(usize, 36), @sizeOf(GetDnsConfigResp));
    try std.testing.expectEqual(@as(usize, 24), @offsetOf(GetDnsConfigResp, "server_count"));
    try std.testing.expectEqual(@as(u64, 0), NEG_CAP_DNS_CONFIG & NEG_CAP_DYNAMIC_RING);
    try std.testing.expectEqual(@as(?usize, 4), expectedRequestLen(.get_dns_config));
}

test "ipc: automatic UDP bind layout and capability" {
    try std.testing.expectEqual(@as(usize, 4), @sizeOf(BindUdpAutoReq));
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(BindUdpAutoResp));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(BindUdpAutoResp, "listener_id"));
    try std.testing.expectEqual(@as(u64, 0), NEG_CAP_UDP_AUTO & (NEG_CAP_DNS_CONFIG | NEG_CAP_DYNAMIC_RING));
    try std.testing.expectEqual(@as(?usize, 4), expectedRequestLen(.bind_udp_auto));
}

test "ipc: peer passthrough v2 capability and accept response layout" {
    try std.testing.expectEqual(@as(u6, 36), contract.capabilities.ipc.peer_passthrough_v2_bit);
    try std.testing.expectEqual(@as(u64, 1 << 36), NEG_CAP_PEER_PASSTHROUGH_V2);
    try std.testing.expectEqual(@as(usize, 48), @sizeOf(AcceptConnResp));
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(AcceptConnRespV1));
    try std.testing.expectEqual(@as(usize, ACCEPT_CONN_RESP_LEGACY_SIZE), @sizeOf(AcceptConnRespV1));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(AcceptConnResp, "peer_ip4"));
    try std.testing.expectEqual(@as(usize, 24), @offsetOf(AcceptConnResp, "generation"));
    try std.testing.expectEqual(@as(usize, 32), @offsetOf(AcceptConnResp, "peer_ip6"));
    try std.testing.expectEqual(@as(usize, 584), ACCEPT_BATCH_RESP_LEGACY_SIZE);
    try std.testing.expect(@sizeOf(AcceptBatchResp) <= MAX_IPC_RECORD_BYTES - @sizeOf(IpcHeader));
    try std.testing.expectEqual(@as(usize, 2504), @sizeOf(AcceptBatchResp));
}
