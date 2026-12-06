//! zlstack-abi: 管理协议二进制报头、元数据与跨模块 ABI 契约
//!
//! 供 zlstackd 服务端与 zlstack-cli 客户端共享，保证 100% 二进制兼容。
//!
//! F9 契约边界：本模块是 **Zig↔Zig 纯内部协议**（zlstackd 与 zlstack-cli 均为 Zig）。
//! 这些 extern struct 尺寸/对齐断言只约束两个 Zig 编译单元之间的一致，**不在
//! include/zstack_abi.h 中声明**，故不纳入 C↔Zig layout oracle（c_layout_oracle 只
//! 覆盖对 C 应用暴露的类型）。新字段需 append-only，两侧同版本重编。
//!
//! F7 魔数命名空间（避免跨协议误判同一值）：
//!   - "ZLST"：IPC UDS 报文头根魔数（ipc.IpcHeader，消费方引用 contract）
//!   - "ZLSC"：AppControlShm 控制环魔数（shm_control.SHM_MAGIC）
//!   - "ZLMG"：管理/遥测协议魔数（本模块 MGMT_MAGIC）
//! 三个值都由 contract/zlstack-contract.json 生成。

const std = @import("std");
const contract = @import("contract_generated.zig");

/// 管理/遥测协议魔数 "ZLMG"（F7：与 IPC "ZLST" / 控制环 "ZLSC" 区分，
/// 使跨协议误映射/脏数据能立即被 isValid 拒绝而非静默误解析）。
pub const MGMT_MAGIC: u32 = contract.magic.mgmt;
/// 协议版本
pub const MGMT_VERSION: u16 = contract.mgmt_version;

/// 管理协议请求/响应消息类型
pub const MsgType = enum(u16) {
    // 文本命令（向前兼容）
    raw_text_cmd = 0x0001,
    raw_text_resp = 0x0002,

    // 套接字快照 (ss)
    req_sockets = 0x0101,
    resp_sockets_hdr = 0x0102,
    resp_sockets_chunk = 0x0103,
    resp_sockets_end = 0x0104,

    // 线程与性能看板 (top)
    req_workers_top = 0x0201,
    resp_workers_top = 0x0202,

    // 连接统计与热点 (conntrack)
    req_conntrack = 0x0301,
    resp_conntrack = 0x0302,

    // 数据抓包控制 (mirror)
    req_mirror_control = 0x0401,
    resp_mirror_ack = 0x0402,

    // 崩溃黑匣子控制
    req_trigger_dump = 0x0501,
    resp_trigger_dump_ack = 0x0502,

    _,
};

/// 统一管理报头（16 字节定长对齐）
pub const MgmtHeader = extern struct {
    magic: u32 = MGMT_MAGIC,
    version: u16 = MGMT_VERSION,
    msg_type: MsgType,
    body_len: u32,
    status: u16, // 0=OK, 非 0=错误码
    reserved: u16 = 0,

    pub inline fn isValid(self: MgmtHeader) bool {
        return self.magic == MGMT_MAGIC and self.version == MGMT_VERSION;
    }
};

comptime {
    if (@sizeOf(MgmtHeader) != 16) @compileError("MgmtHeader must be exactly 16 bytes");
    if (@alignOf(MgmtHeader) != 4) @compileError("MgmtHeader alignment must be 4 bytes");
}

/// 套接字快照元数据条目（64 字节定长紧凑对齐）
pub const SocketSnapshotItem = extern struct {
    local_ip: u32, // 本地 IPv4（网络序）
    remote_ip: u32, // 远端 IPv4（网络序）
    local_port: u16, // 本地端口（主机序）
    remote_port: u16, // 远端端口（主机序）
    netid: u8, // 6=TCP, 17=UDP
    state: u8, // 0=CLOSED, 1=LISTEN, 2=SYN_SENT, 3=SYN_RECV, 4=ESTABLISHED, 5=CLOSE_WAIT, 6=FIN_WAIT_1, 7=CLOSING, 8=LAST_ACK, 9=FIN_WAIT_2, 10=TIME_WAIT
    shard_id: u8, // 所属 Worker Shard ID
    pad0: u8 = 0,

    // 队列积压（字节）
    recv_q: u32, // 协议栈接收缓冲区积压字节
    send_q: u32, // 待发重传/发送队列积压字节

    // 传输层流控与拥塞控制指标（微秒/字节）
    srtt_us: u32, // 平滑往返时延（Smooth RTT, 微秒）
    rttvar_us: u32, // RTT 方差（微秒）
    cwnd: u32, // 当前拥塞窗口（字节）
    ssthresh: u32, // 慢启动阈值（字节）
    retrans_count: u32, // 该连接累计重传报文数
    ooo_bytes: u32, // 乱序队列积压字节数

    // 归属应用信息
    app_pid: u32, // 绑定客户端进程 PID
    app_tag: [16]u8, // 业务标识名（以 0 填充结尾）
    pad1: [4]u8 = [_]u8{0} ** 4, // 8 字节对齐填充
};

comptime {
    if (@sizeOf(SocketSnapshotItem) != 72) @compileError("SocketSnapshotItem must be exactly 72 bytes");
    if (@alignOf(SocketSnapshotItem) != 4) @compileError("SocketSnapshotItem alignment must be 4 bytes");
}

/// Shard 实时看板元数据条目（112 字节定长对齐）
pub const ShardTopItem = extern struct {
    worker_id: u16,
    queue_id: u16,
    cpu_core: u16,
    pad0: u16 = 0,

    // 吞吐与调度轮询（Delta 统计）
    rx_pps: u64,
    tx_pps: u64,
    rx_bps: u64,
    tx_bps: u64,
    loops_per_sec: u64,

    // 队列水线指标
    spsc_rx_depth: u32,
    spsc_rx_capacity: u32,
    spsc_tx_depth: u32,
    spsc_tx_capacity: u32,
    umem_used_slots: u32,
    umem_total_slots: u32,

    // 丢包精确归因计数器（累计）
    drop_checksum_err: u64,
    drop_ring_full: u64,
    drop_pool_exhausted: u64,
    drop_retrans_exhausted: u64,
    drop_invalid_transition: u64,
};

comptime {
    if (@sizeOf(ShardTopItem) != 112) @compileError("ShardTopItem must be exactly 112 bytes");
    if (@alignOf(ShardTopItem) != 8) @compileError("ShardTopItem alignment must be 8 bytes");
}

/// 连接统计汇总快照
pub const ConntrackSummary = extern struct {
    active_tcp_conns: u32,
    active_udp_conns: u32,
    active_listeners: u32,
    cps_1s: u32, // 最近 1 秒新建连接速率
    total_retrans_pkts: u64,
    total_rx_pkts: u64,
    total_tx_pkts: u64,
};

comptime {
    if (@sizeOf(ConntrackSummary) != 40) @compileError("ConntrackSummary must be exactly 40 bytes");
}

/// 镜像抓包控制请求体
pub const MirrorControlReq = extern struct {
    enable: u8, // 1=启用, 0=关闭
    target: u8, // 0=None, 1=TAP网卡, 2=PCAP文件, 3=同时
    sample_ratio: u16, // 采样比率（1 表示 100%）
    snaplen: u32, // 抓包截断长度（默认 128）
    filter_port: u16, // 端口过滤（0 表示不过滤）
    pad0: [6]u8 = [_]u8{0} ** 6,
};

comptime {
    if (@sizeOf(MirrorControlReq) != 16) @compileError("MirrorControlReq must be exactly 16 bytes");
}

/// 飞行记录仪关键事件编码类型
pub const FlightEventType = enum(u16) {
    rx_packet_in = 1,
    tcp_syn_received = 2,
    tcp_established = 3,
    tcp_retrans_timeout = 4,
    tcp_fast_retx = 5,
    tcp_rst_sent = 6,
    tcp_fin_received = 7,
    spsc_ring_full = 8,
    umem_exhausted = 9,
    watchdog_softirq_starved = 10,
    assertion_failed = 11,
    _,
};

/// 飞行记录仪单条事件日志（32 字节定长紧凑对齐）
pub const FlightLogEntry = extern struct {
    timestamp_ns: u64, // 纳秒级单调时间戳
    conn_handle: u32, // 关联连接句柄
    remote_ip: u32, // 关联对端 IPv4
    remote_port: u16, // 对端端口
    event_type: FlightEventType, // 事件分类
    shard_id: u8, // 触发 Shard
    old_state: u8, // 前置 TCP 状态
    new_state: u8, // 后置 TCP 状态
    flags: u8, // 标志位
    seq_num: u32, // 当前报文 SEQ
    ack_num: u32, // 当前报文 ACK
};

comptime {
    if (@sizeOf(FlightLogEntry) != 32) @compileError("FlightLogEntry must be exactly 32 bytes");
}

test "mgmt_proto: size and alignment assertions" {
    const testing = std.testing;
    try testing.expectEqual(@as(usize, 16), @sizeOf(MgmtHeader));
    try testing.expectEqual(@as(usize, 72), @sizeOf(SocketSnapshotItem));
    try testing.expectEqual(@as(usize, 112), @sizeOf(ShardTopItem));
    try testing.expectEqual(@as(usize, 40), @sizeOf(ConntrackSummary));
    try testing.expectEqual(@as(usize, 16), @sizeOf(MirrorControlReq));
    try testing.expectEqual(@as(usize, 32), @sizeOf(FlightLogEntry));

    const hdr = MgmtHeader{
        .msg_type = .req_sockets,
        .body_len = 0,
        .status = 0,
    };
    try testing.expect(hdr.isValid());
}
