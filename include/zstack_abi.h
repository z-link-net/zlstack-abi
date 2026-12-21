/*
 * zstack_abi.h - zlstack v1 ABI Contract
 *
 * 这是 zlstack 用户态网络栈的 v1 稳定 ABI 契约。
 * 任何 .zig 实现必须与本头文件的类型布局严格一致。
 *
 * 规则（ABI Contract Rules）：
 *   1. 字段顺序、padding、size 不可变
 *   2. 任何扩展必须 append 字段（用 reserved 区域）
 *   3. 枚举值永不复用
 *   4. 函数签名一旦发布，不允许 break
 *
 * 严禁出现在 ABI 中的类型（见底部 Forbidden 章节）：
 *   Worker / Scheduler / Ring / PacketBuf / UMEM
 *   TxBatcher / SharedNetView / SharedSessionView
 *   任何 shard 内部 struct
 *   任何 vtable / function pointer
 *   任何 Zig 特定类型
 */

#ifndef ZLSTACK_ABI_H
#define ZLSTACK_ABI_H

#include <stdint.h>
#include <stddef.h>

/* Single-source contract constants: versions, paths, magic, message ids,
 * capability bits, error codes, frozen layout sizes, and defaults. */
#include "zstack_abi_contract.h"

#ifdef __cplusplus
extern "C" {
#endif

/* ============================================================================
 * ABI Metadata (P3, v1)
 *
 * v1 ABI 协商接口（预留）：
 *   - zl_abi_version:    输出语义化 semver 版本号 (major/minor/patch)
 *   - zl_capabilities:   返回 64 位能力位掩码
 *
 * v1 实现状态：
 *   - version: 由 contract/zlstack-contract.json 生成
 *   - capabilities: 返回 FROZEN(ZL_ABI_CAP_ZERO_COPY) | zl_capabilities_set_override()
 * ============================================================================ */

/* v1 ABI version and ZL_ABI_CAP_* constants are generated from
 * zlstack-abi/contract/zlstack-contract.json into zstack_abi_contract.h.
 * Bit positions are append-only and never reused. */

/* === 函数声明 === */

/* 输出 ABI 版本号到 out_* 指针（任一可为 NULL） */
void zl_abi_version(uint32_t* out_major, uint32_t* out_minor, uint32_t* out_patch);

/* 返回冻结的 ABI 能力及 provider 覆盖位。
 * ZL_ABI_CAP_ZERO_COPY 保证零拷贝类型契约。查询当前 AF_XDP 模式使用 daemon
 * 诊断记录的 af_xdp_socket_mode 字段（来自实际 XSK 的内核选项）。 */
uint64_t zl_capabilities(void);

/* 运行时能力位覆盖（zlstack 在 init 后调用，0 表示清空）
 * v1 协议：单写者（init 阶段），多读无锁。
 * 调用后 zl_capabilities() 返回 (override | ZL_ABI_CAP_ZERO_COPY) */
void zl_capabilities_set_override(uint64_t override_bits);

/* ============================================================================
 * Error Codes
 *
 * - 0 是 SUCCESS
 * - 负数是错误码
 * - 错误码值**永不复用**：deprecated 错误保留值
 * ============================================================================ */

typedef int zlstack_error_t;

/* ZLSTACK_SUCCESS and ZLSTACK_ERROR_* are generated from the manifest. */

/* ============================================================================
 * Handle Encoding (v1)
 *
 * 通用句柄是 uint64_t，编码规则：
 *   bit  0-46 : local index (per-shard 句柄表下标)
 *   bit 47    : type tag (0=conn, 1=listener)
 *   bit 48-63 : shard index
 *
 * 0 是 INVALID 哨兵。所有有效句柄都是非 0。
 *
 * 对应 Zig 类型：zlstack_abi.Handle
 * ============================================================================ */

typedef uint64_t zlstack_handle_t;     /* 通用句柄，type-agnostic */
typedef uint64_t zlstack_listener_t;   /* 监听器句柄（type=1） */
typedef uint64_t zlstack_conn_t;       /* 连接句柄（type=0） */
typedef uint64_t zlstack_udp_t;        /* UDP 句柄 */

#define ZLSTACK_HANDLE_INVALID         ((zlstack_handle_t)0)

/* ============================================================================
 * Event Type & Structure
 *
 * 事件结构布局（sizeof = 64）：
 *   uint32_t event_type         @ offset 0
 *   uint32_t listener_id_lo32   @ offset 4  (交付新连接的 ACCEPT_READY 携带
 *                                             listener_id 低 32 位；其余事件为 0)
 *   uint64_t conn_id            @ offset 8
 *   uint64_t data_len           @ offset 16
 *   uint8_t* data               @ offset 24 (pointer, 8 bytes)
 *   uint32_t reserved[8]        @ offset 32 (32 bytes，未来 append)
 * ============================================================================ */

typedef enum {
    ZLSTACK_EVENT_ACCEPT_READY  = 1,
    ZLSTACK_EVENT_RECV_READY    = 2,
    ZLSTACK_EVENT_SEND_READY    = 3,
    ZLSTACK_EVENT_CLOSED        = 4,
    ZLSTACK_EVENT_ERROR         = 5,
    ZLSTACK_EVENT_CONNECTED     = 6,
    ZLSTACK_EVENT_UDP_RECV_READY = 7,
    ZLSTACK_EVENT_RESET         = 8,
} zlstack_event_type_t;

typedef struct {
    zlstack_event_type_t event_type;   /* 事件类型 */
    uint32_t listener_id_lo32;        /* listener 路由：交付新连接的 ACCEPT_READY 事件为
                                         listener_id 低 32 位；空 accept 通知与其余事件为 0 */
    zlstack_conn_t conn_id;            /* 关联的连接 ID 或监听器 ID */
    uint64_t data_len;                /* 数据长度（部分事件携带数据） */
    const uint8_t* data;              /* 数据指针（可能为 NULL） */
    uint32_t reserved[8];             /* 保留区（32 bytes，未来 append） */
} zlstack_event_t;

/* 编译期布局断言：sizeof(zlstack_event_t) 必须 == 64 */
typedef char zlstack_event_size_check[sizeof(zlstack_event_t) == 64 ? 1 : -1];

/* ============================================================================
 * IPC Control Records
 *
 * A record is exactly sizeof(zstack_ipc_header_t) + len bytes and must fit
 * ZSTACK_MAX_IPC_RECORD_BYTES. reserved must be zero.
 * ============================================================================ */

#define ZSTACK_MAX_IPC_RECORD_BYTES 4096

typedef struct {
    uint32_t magic;      /* "ZLST" */
    uint8_t msg_type;
    uint8_t reserved;    /* Must be zero. */
    uint16_t len;        /* Payload length following this header. */
} zstack_ipc_header_t;

typedef char zstack_ipc_header_size_check[sizeof(zstack_ipc_header_t) == 8 ? 1 : -1];

/* ----------------------------------------------------------------------------
 * IPC Message Types
 *
 * 枚举值永不复用。close_conn_batch (13) 是批量断连接口；旧版/非批处理客户端
 * 继续使用 close_conn = 5（向后兼容 fallback）。
 * -------------------------------------------------------------------------- */
#define ZSTACK_IPC_MSG_REGISTER_APP      1
#define ZSTACK_IPC_MSG_BIND_PORT         2
#define ZSTACK_IPC_MSG_CONNECT_REQ       3
#define ZSTACK_IPC_MSG_ACCEPT_CONN       4
#define ZSTACK_IPC_MSG_CLOSE_CONN        5
#define ZSTACK_IPC_MSG_ASYNC_EVENT       6
#define ZSTACK_IPC_MSG_REGISTER_ASYNC    7
#define ZSTACK_IPC_MSG_BIND_PORT_ALL     8
#define ZSTACK_IPC_MSG_REGISTER_WORKER   9
#define ZSTACK_IPC_MSG_BIND_UDP_PORT     10
#define ZSTACK_IPC_MSG_HANDOFF_TAKEOVER  11
#define ZSTACK_IPC_MSG_ACCEPT_CONN_BATCH 12
#define ZSTACK_IPC_MSG_CLOSE_CONN_BATCH  13
#define ZSTACK_IPC_MSG_SHARE_UMEM        14
#define ZSTACK_IPC_MSG_SET_TLS_CRYPTO    15

/* 单次批量 close 的最大连接数（与 zlstack_abi ipc.zig CLOSE_BATCH_MAX 同步） */
#define ZSTACK_IPC_CLOSE_BATCH_MAX 32

typedef struct {
    uint32_t count;                  /* 批内有效 conn_id 数 (<= CLOSE_BATCH_MAX) */
    uint32_t reserved;
    uint64_t conn_ids[ZSTACK_IPC_CLOSE_BATCH_MAX];
} zstack_ipc_close_batch_req_t;

typedef struct {
    int32_t status;                  /* 聚合处理状态 */
    uint32_t closed_count;           /* 成功关闭的连接数 */
} zstack_ipc_close_batch_resp_t;

/* Accept 响应（v2 追加对端地址/代际；旧布局为前缀） */
typedef struct {
    int32_t status;
    uint64_t conn_id;
} zstack_ipc_accept_conn_resp_legacy_t;

typedef struct {
    int32_t status;
    uint64_t conn_id;
    uint32_t peer_ip4;
    uint16_t peer_port;
    uint16_t peer_family;
    uint64_t generation;
    uint8_t peer_ip6[16];
} zstack_ipc_accept_conn_resp_t;

typedef struct {
    int32_t status;
    uint32_t count;
    uint64_t conn_ids[64];
    uint8_t queue_ids[64];
    uint32_t peer_ip4[64];
    uint16_t peer_port[64];
    uint64_t generation[64];
    uint8_t peer_ip6[64][16];
} zstack_ipc_accept_batch_resp_t;

typedef char zstack_ipc_accept_conn_resp_size_check[sizeof(zstack_ipc_accept_conn_resp_t) == 48 ? 1 : -1];
typedef char zstack_ipc_accept_batch_resp_size_check[sizeof(zstack_ipc_accept_batch_resp_t) == 2504 ? 1 : -1];

/* ============================================================================
 * Shared Memory Descriptor (SHM Descriptor)
 *
 * 环上投递的零拷贝数据包描述符（sizeof = 24，8 字节对齐）
 * 对应 Zig 类型：zlstack_abi.ipc.ShmDescriptor
 * ============================================================================ */

#define ZLSTACK_SHM_DESC_FLAG_FIN         1U
#define ZLSTACK_SHM_DESC_FLAG_RST         2U
#define ZLSTACK_SHM_DESC_FLAG_ERR         4U
#define ZLSTACK_SHM_DESC_FLAG_CONNECTED   8U
#define ZLSTACK_SHM_DESC_FLAG_SEND_READY 16U
#define ZLSTACK_SHM_DESC_FLAG_LENT       32U
#define ZLSTACK_SHM_DESC_FLAG_UDP        64U

typedef struct {
    uint64_t conn_id;   /* 连接 ID */
    uint32_t buf_index; /* 共享内存 Buffer 的数组索引 */
    uint32_t offset;    /* 载荷数据在 Buffer 内的偏移量 */
    uint32_t len;       /* 载荷数据长度 */
    uint32_t flags;     /* 连接事件/状态标志 (ZLSTACK_SHM_DESC_FLAG_*) */
} zlstack_shm_desc_t;

typedef char zlstack_shm_desc_size_check[sizeof(zlstack_shm_desc_t) == 24 ? 1 : -1];

/* ============================================================================
 * SHM 池几何常量（跨进程共享内存布局的真相源，Zig<->C 双端校验）
 *
 * 对应 zlstack_abi.shm_pool / shm_control / lease 常量。由 c_layout_oracle
 * 与 tests/abi_layout_probe.c 逐项交叉锁定：任一侧数值漂移即门禁红，
 * 从源头消灭 daemon/app 二进制对几何常量的静默不一致。
 * 修改任一值都需双端同步，并按 shm_pool.POOL_LAYOUT_VERSION 规则 bump。
 * ============================================================================ */
#define ZLSTACK_MAX_SHM_SHARDS                ZLSTACK_DEFAULT_MAX_SHM_SHARDS
#define ZLSTACK_MAX_AF_XDP_QUEUES             ZLSTACK_DEFAULT_MAX_AF_XDP_QUEUES
#define ZLSTACK_MAX_LEND_STACK_PER_QUEUE      ZLSTACK_DEFAULT_MAX_LEND_STACK_PER_QUEUE
#define ZLSTACK_LIFECYCLE_RING_CAPACITY       ZLSTACK_DEFAULT_LIFECYCLE_RING_CAPACITY
#define ZLSTACK_INVALID_CHUNK_U32             4294967295U
#define ZLSTACK_ACCEPT_PAD_HEADER_SIZE        576U
#define ZLSTACK_INVALID_LEASE_ID              0ULL


/* ============================================================================
 * Runtime Config
 *
 * 运行时配置结构（sizeof = 56）：
 *   uint16_t workers           @ offset 0
 *   uint16_t port              @ offset 2
 *   uint32_t max_connections   @ offset 4
 *   uint32_t buffer_size       @ offset 8
 *   uint32_t rx_batch_size     @ offset 12
 *   uint32_t tx_batch_size     @ offset 16
 *   uint32_t close_timeout_ms  @ offset 20
 *   uint64_t reserved[4]       @ offset 24 (32 bytes，未来 append)
 * ============================================================================ */

typedef struct {
    uint16_t workers;            /* 工作线程数 */
    uint16_t port;               /* 监听端口号 */
    uint32_t max_connections;    /* 最大连接数 */
    uint32_t buffer_size;        /* 缓冲区大小（字节） */
    uint32_t rx_batch_size;      /* RX 批处理大小 */
    uint32_t tx_batch_size;      /* TX 批处理大小 */
    uint32_t close_timeout_ms;   /* 连接关闭超时（毫秒） */
    uint64_t reserved[4];        /* 保留区（32 bytes，未来 append） */
} zlstack_config_t;

/* 编译期布局断言 */
typedef char zlstack_config_size_check[sizeof(zlstack_config_t) == 56 ? 1 : -1];

/* 默认配置 */
#define ZLSTACK_CONFIG_DEFAULT { \
    .workers = 1, \
    .port = 0, \
    .max_connections = 65536, \
    .buffer_size = 2048, \
    .rx_batch_size = 64, \
    .tx_batch_size = 64, \
    .close_timeout_ms = 10000, \
    .reserved = {0, 0, 0, 0} \
}

/* ============================================================================
 * Dual-Stack Network Address (IPv4 / IPv6)
 *
 * 统一双栈套接字地址结构（sizeof = 32, align = 4）
 * 对应 Zig 类型：zlstack_abi.net_addr.SocketAddr
 * ============================================================================ */

typedef uint16_t zlstack_address_family_t;
#define ZLSTACK_AF_UNSPEC 0
#define ZLSTACK_AF_INET   2
#define ZLSTACK_AF_INET6  10

typedef union {
    uint32_t v4;        /* 大端网络序 IPv4 地址 */
    uint8_t  v6[16];    /* 128 位 IPv6 原生字节数组 */
} zlstack_ip_addr_t;

typedef char zlstack_ip_addr_size_check[sizeof(zlstack_ip_addr_t) == 16 ? 1 : -1];

typedef struct {
    zlstack_address_family_t family;   /* 地址族 (AF_INET 或 AF_INET6) */
    uint16_t                 port;     /* 网络字节序端口 */
    uint32_t                 flowinfo; /* IPv6 流量流标签与优先级 */
    zlstack_ip_addr_t        addr;     /* IP 地址主体 (16 字节) */
    uint32_t                 scope_id; /* IPv6 Scope ID (接口索引) */
    uint32_t                 pad;      /* 保留对齐填充 (32 字节边界) */
} zlstack_socket_addr_t;

typedef char zlstack_socket_addr_size_check[sizeof(zlstack_socket_addr_t) == 32 ? 1 : -1];

/* ============================================================================
 * Hardware Packet Descriptor
 *
 * 统一网络数据包描述符（sizeof = 8, align = 4）
 * 对应 Zig 类型：zlstack_abi.backend_desc.PacketDesc
 * ============================================================================ */

#define ZLSTACK_PKT_FLAG_CSUM_CALCULATED  (1U << 0)
#define ZLSTACK_PKT_FLAG_CSUM_VALID       (1U << 1)
#define ZLSTACK_PKT_FLAG_IS_IPV4          (1U << 2)
#define ZLSTACK_PKT_FLAG_IS_IPV6          (1U << 3)
#define ZLSTACK_PKT_FLAG_IS_TCP           (1U << 4)
#define ZLSTACK_PKT_FLAG_IS_UDP           (1U << 5)
#define ZLSTACK_PKT_FLAG_IS_VLAN          (1U << 6)
#define ZLSTACK_PKT_FLAG_HAS_HW_TIMESTAMP (1U << 7)

typedef uint16_t zlstack_packet_flags_t;

typedef struct {
    uint32_t               slot_id; /* 物理大页槽位 ID (UMEM Chunk 索引) */
    uint16_t               len;     /* 报文有效载荷长度 (字节) */
    zlstack_packet_flags_t flags;   /* 硬件标记位域 (ZLSTACK_PKT_FLAG_*) */
} zlstack_packet_desc_t;

typedef char zlstack_packet_desc_size_check[sizeof(zlstack_packet_desc_t) == 8 ? 1 : -1];

/* ============================================================================
 * Inline TLS Hardware Offload
 *
 * 80 字节定长、8 字节对齐的 TLS 密钥材料注入结构体
 * 对应 Zig 类型：zlstack_abi.tls_offload.TlsCryptoInfo
 * ============================================================================ */

#define ZLSTACK_SOL_TLS  282
#define ZLSTACK_TLS_TX   1
#define ZLSTACK_TLS_RX   2
#define ZLSTACK_TLS_INFO 3

typedef enum {
    ZLSTACK_TLS_CIPHER_AES_GCM_128       = 1,
    ZLSTACK_TLS_CIPHER_AES_GCM_256       = 2,
    ZLSTACK_TLS_CIPHER_CHACHA20_POLY1305 = 3,
    ZLSTACK_TLS_CIPHER_SM4_GCM           = 4,
    ZLSTACK_TLS_CIPHER_MLKEM768_X25519   = 5,
} zlstack_tls_cipher_type_t;

typedef enum {
    ZLSTACK_TLS_OFFLOAD_NONE              = 0,
    ZLSTACK_TLS_OFFLOAD_SOFTWARE          = 1,
    ZLSTACK_TLS_OFFLOAD_HARDWARE_INLINE   = 2,
    ZLSTACK_TLS_OFFLOAD_FALLBACK_SOFTWARE = 3,
} zlstack_tls_offload_state_t;

typedef struct {
    uint16_t cipher_type; /* 密码套件 (zlstack_tls_cipher_type_t) */
    uint16_t direction;   /* 1=TX, 2=RX */
    uint16_t key_len;     /* 密钥长度 (16 或 32 字节) */
    uint16_t iv_len;      /* IV 长度 (通常 12 字节) */
    uint16_t salt_len;    /* Salt 长度 (通常 4 字节) */
    uint8_t  pad0[6];     /* 对齐填充 */
    uint64_t seq_num;     /* 初始 TCP/TLS 记录序列号 */
    uint8_t  key[32];     /* 对称密钥实体 */
    uint8_t  iv[16];      /* 初始向量 */
    uint8_t  salt[4];     /* 盐值 */
    uint8_t  reserved[4]; /* 保留对齐填充 */
} zlstack_tls_crypto_info_t;

typedef char zlstack_tls_crypto_info_size_check[sizeof(zlstack_tls_crypto_info_t) == 80 ? 1 : -1];

/* ============================================================================
 * Lock-Free Lifecycle Control Ring Entries
 *
 * 跨进程生命周期控制条目（SPSC 环直推）
 * 对应 Zig 类型：zlstack_abi.shm_control.AppAcceptEntry / AppCloseEntry
 * ============================================================================ */

typedef struct {
    uint64_t              conn_id;        /* 协议栈分配的全局/分片唯一连接句柄 */
    uint64_t              listener_id;    /* 属主监听器句柄 */
    zlstack_socket_addr_t local_addr;     /* 本端网络地址 (32 字节) */
    zlstack_socket_addr_t remote_addr;    /* 远端网络地址 (32 字节) */
    uint64_t              rx_ring_offset; /* RX SHM 队列在内存池内的偏移量 */
    uint64_t              tx_ring_offset; /* TX SHM 队列在内存池内的偏移量 */
    uint16_t              shard_id;       /* 属主 Worker Shard 索引 */
    uint16_t              queue_id;       /* 关联的物理网卡硬件队列索引 */
    uint32_t              flags;          /* 扩展控制标志 */
    uint8_t               pad[24];        /* 填充至 128 字节 (跨 2 条 64B 缓存行) */
} zlstack_app_accept_entry_t;

typedef char zlstack_app_accept_entry_size_check[sizeof(zlstack_app_accept_entry_t) == 128 ? 1 : -1];

typedef struct {
    uint64_t conn_id;  /* 待关闭的连接句柄 */
    uint16_t shard_id; /* 属主 Worker Shard 索引 */
    uint16_t flags;    /* 关闭标志 (0=FIN, 1=RST) */
    uint8_t  pad[20];  /* 填充至 32 字节 */
} zlstack_app_close_entry_t;

typedef char zlstack_app_close_entry_size_check[sizeof(zlstack_app_close_entry_t) == 32 ? 1 : -1];

/// Runtime socket/accept observation snapshot. struct_size is set by the callee
/// and allows append-only extension; version starts at 1.
typedef struct zstack_socket_stats {
    uint32_t struct_size;
    uint32_t version;
    uint64_t tx_partial_writes;
    uint64_t accept_from_control_ring;
    uint64_t accept_from_shm_ring;
    uint64_t accept_from_uds;
} zstack_socket_stats_t;

typedef char zstack_socket_stats_size_check[sizeof(zstack_socket_stats_t) == 40 ? 1 : -1];

/* ============================================================================
 * v1 ABI API Surface (Phase 5)
 *
 * 【架构边界提示】
 *   - 元数据 / 能力协商入口点 (zl_abi_version, zl_capabilities, zl_capabilities_set_override)
 *     由本静态库 (libzlstack_abi.a) 导出。
 *   - 下列引擎生命周期、轮询调度与缓冲区驱动 API 的规范符号名为 zstack_* 前缀，
 *     与运行时提供者实际导出的符号一致：
 *       embedded provider: libzlstack (zlstack/src/abi/zstack_exports.zig)
 *       client  provider: libzlstack_sdk (zlstack-sdk/src/client.zig)
 *     两个 provider 二选一链接，不要同时链接。
 *     历史版本本头文件曾声明 zlstack_* 前缀的运行时入口，但无任何提供者导出
 *     对应符号（契约/实现断层）。P1 修复：统一为真实 zstack_* 符号面。
 *     全生态公开运行时 API 唯一前缀即 zstack_*（未发布版本，无兼容义务）；
 *     zlstack_* 仅保留为 daemon↔zlcore 内部 hooks 契约符号，不属于用户 API。
 *
 * 4 类 API 完整补齐：
 *   1. Lifecycle:  引擎创建/销毁/状态查询/关闭信号
 *   2. Poll:       事件循环驱动/单次驱动/批量驱动
 *   3. Buffer:     缓冲区释放/池统计/零拷贝租约
 *   4. Set_*:      运行时配置/日志/亲和性/限制设置
 *
 * 函数命名规则：zstack_<category>_<verb>
 *   全部函数使用 C ABI，参数和返回值类型见下文。
 *
 * Threading 模型（与下方 Threading Model 章节对齐）：
 *   - lifecycle: 单线程调用（init/teardown）
 *   - poll:      单线程调用（事件循环主线程）
 *   - buffer:    任何线程可调用
 *   - set_*:     单线程调用（除 set_log_level 外）
 * ============================================================================ */

/* ---------- 1. Lifecycle ---------- [embedded + client provider] */

/* SDK native IPC provider: explicit A and AAAA queries.
 * start copies name[0..name_len], may perform control-plane I/O, and requires
 * an initialized engine. timeout_ms is the overall deadline (1..60000).
 * A daemon without automatic UDP port capability returns NOT_SUPPORTED.
 * An absent DNS configuration returns DNS_NOT_CONFIGURED.
 * Each query is owned by one caller: serialize all operations, close it once
 * before destroying the engine, and never use its pointer after close succeeds.
 * If close fails, the query remains owned by the caller and can be retried.
 * poll advances at most one network step and returns a status below. out_count
 * is the number of addresses required; BUFFER_TOO_SMALL copies no addresses.
 * Addresses are four (A) or sixteen (AAAA) bytes in network order.
 * Using a poll function for a different record type returns INVALID.
 * Terminal results remain readable.
 * cancel is idempotent and does not overwrite a terminal result.
 */
#define ZSTACK_DNS_PENDING        0u
#define ZSTACK_DNS_SUCCEEDED      1u
#define ZSTACK_DNS_NAME_NOT_FOUND 2u
#define ZSTACK_DNS_NO_DATA        3u
#define ZSTACK_DNS_TIMED_OUT      4u
#define ZSTACK_DNS_TRUNCATED      5u
#define ZSTACK_DNS_SERVER_FAILURE 6u
#define ZSTACK_DNS_FAILED         7u
#define ZSTACK_DNS_CANCELLED      8u
zlstack_error_t zstack_dns_resolve_start(const uint8_t* name, size_t name_len,
                                        uint32_t timeout_ms, void** out_query);
zlstack_error_t zstack_dns_resolve_poll(void* query, uint8_t (*addresses)[4],
                                       size_t capacity, size_t* out_count, uint32_t* out_status);
zlstack_error_t zstack_dns_resolve_aaaa_start(const uint8_t* name, size_t name_len,
                                             uint32_t timeout_ms, void** out_query);
zlstack_error_t zstack_dns_resolve_aaaa_poll(void* query, uint8_t (*addresses)[16],
                                            size_t capacity, size_t* out_count, uint32_t* out_status);
zlstack_error_t zstack_dns_resolve_cancel(void* query);
zlstack_error_t zstack_dns_resolve_close(void* query);

int32_t zstack_udp_sendto6(zlstack_udp_t handle, const uint8_t dst_ip6[16], uint16_t dst_port, const void* data, size_t len);
int32_t zstack_udp_recvfrom6(zlstack_udp_t handle, void* buf, size_t max_len, size_t* out_len, uint8_t out_src_ip6[16], uint16_t* out_src_port);

/// 创建并初始化 zlstack 引擎（v1：进程内只能创建 1 个）
/// 内部会分配运行时数据结构，但不会启动事件循环
zlstack_error_t zstack_engine_create(const zlstack_config_t* config);

/// 销毁 zlstack 引擎并释放所有资源
/// 必须在所有连接/监听器已关闭后调用
void zstack_engine_destroy(void);

/// 查询引擎是否已初始化
/// 返回 1 表示已初始化，0 表示未初始化
uint8_t zstack_is_initialized(void);

/// 查询引擎事件循环是否在运行
/// 返回 1 表示正在运行，0 表示已停止
uint8_t zstack_is_running(void);

/// 查询引擎当前生命周期状态
/// 返回 0=uninitialized, 1=initializing, 2=ready, 3=failed, 4=shutting_down
uint32_t zstack_get_state(void);

/// 读取 SDK/socket 运行时观测快照。out 必须非空；成功返回 SUCCESS。
zlstack_error_t zstack_get_socket_stats(zstack_socket_stats_t* out);

/// 异步发送关闭信号，事件循环在下一次 poll 后会优雅退出
/// 调用后 zstack_is_running() 在事件循环真正退出前仍返回 1
void zstack_signal_shutdown(void);

/// 阻塞等待关闭信号（最多 timeout_ms 毫秒）
/// 返回 0=已收到信号, 1=超时未收到, 负数=错误码
int32_t zstack_wait_for_shutdown(int32_t timeout_ms);

/// 注册关闭回调（v1: 只支持 1 个全局回调）
/// 回调签名: void (*zstack_shutdown_cb)(void* user_data)
typedef void (*zstack_shutdown_cb_t)(void* user_data);
zlstack_error_t zstack_on_shutdown(zstack_shutdown_cb_t cb, void* user_data);

/* ---------- 2. Poll ---------- [embedded + client provider] */

/// 驱动一次事件循环迭代（单线程版，遍历所有 shard）
/// 返回本轮产出并发布到 completion 的事件数
size_t zstack_poll_one(int32_t timeout_ms);

/// 阻塞驱动事件循环直到 signal_shutdown 被调用
/// timeout_ms < 0 表示无限等待
zlstack_error_t zstack_poll(int32_t timeout_ms);

/// 在指定 worker 上单次驱动（用于精细调度）
/// worker_id 超出范围时立即返回 0
size_t zstack_poll_on(uint16_t worker_id);

/// 批量驱动：连续 N 次 zstack_poll_one，发布到 completion
/// 返回累计事件数；max_iters 限定最大迭代次数（防饥饿）
size_t zstack_poll_batch(uint32_t max_iters);

/// 触发一次非阻塞的"驱动+发布"周期（不等事件）
/// 用于把后台 batch 的事件主动 flush 到 completion
size_t zstack_drive_once(void);

/// 驱动事件循环直到至少产出一个事件或超时
/// 返回产出事件数，0 表示超时未产出
size_t zstack_drive_until_event(int32_t timeout_ms);

/* ---------- 3. Buffer ---------- [embedded + client provider] */

/// 释放一个由 RX 事件产出的缓冲区 handle
/// 任何线程可调用；每个 handle 必须精确调用 1 次
/// 与 zstack_recv_zerocopy / RX 事件产出的 handle 配对使用
zlstack_error_t zstack_buf_release(void* handle);

/// 查询缓冲区池总大小（字节）
uint64_t zstack_buf_pool_size(void);

/// 查询缓冲区池当前可用条目数
uint64_t zstack_buf_pool_available(void);

/// 查询单个缓冲区容量（字节，固定值）
uint32_t zstack_buf_capacity(void);

/// 批量释放多个 ZC 缓冲区（per-handle 仍需精确 1 次）
/// count=0 时立即返回 SUCCESS
zlstack_error_t zstack_buf_release_batch(void** handles, size_t count);

/* ============================================================================
 * Zero-Copy Buffer Descriptor & Borrow API (Phase 2)
 * [client provider only: libzlstack_sdk；embedded libzlstack 不导出本组符号]
 * ============================================================================ */

#define ZLSTACK_BUF_FLAG_FIN        (1U << 0)
#define ZLSTACK_BUF_FLAG_RST        (1U << 1)
#define ZLSTACK_BUF_FLAG_LENT_UMEM  (1U << 2)
#define ZLSTACK_BUF_FLAG_PUSH_NOW   (1U << 3)

typedef struct {
    void*    ptr;          /* 指向有效载荷首地址 (虚拟地址) */
    uint32_t len;          /* 载荷有效字节数 */
    uint32_t capacity;     /* 槽位最大物理容量 */
    uint64_t lease_id;     /* 协议栈分配的全局唯一租约 ID */
    uint32_t flags;        /* 标志位 (ZLSTACK_BUF_FLAG_*) */
    uint32_t reserved;     /* 64 位对齐填充 */
} zlstack_buf_t;

typedef char zlstack_buf_size_check[sizeof(zlstack_buf_t) == 32 ? 1 : -1];

/// 零拷贝接收：应用借用底层 PacketBuf/UMEM 槽位切片
zlstack_error_t zstack_recv_zerocopy(zlstack_conn_t conn, zlstack_buf_t* out_buf);

/// 归还零拷贝切片租约
zlstack_error_t zstack_buf_release_slice(zlstack_buf_t* buf);

/// 批量归还零拷贝切片租约
zlstack_error_t zstack_buf_release_slice_batch(zlstack_buf_t* bufs, size_t count);

/// 预分配网卡硬件 UMEM 借出切片（直写发送）
zlstack_error_t zstack_alloc_tx_buf(zlstack_conn_t conn, uint32_t max_len, zlstack_buf_t* out_buf);

/// 直接从指定队列的 UMEM 硬件借出池借出 chunk
zlstack_error_t zstack_lend_acquire(uint32_t queue_id, zlstack_buf_t* out_buf);

/// 归还通过 zstack_lend_acquire 借出的 UMEM chunk
zlstack_error_t zstack_lend_return(const zlstack_buf_t* buf);

/// SDK client provider: success transfers the lease. A failed commit leaves
/// it with the caller for retry or release. External buffers must fit one
/// SHM slot. Use zstack_send for writes that may span multiple slots.
zlstack_error_t zstack_send_commit(zlstack_conn_t conn, const zlstack_buf_t* buf);

/* ---------- 4. Set_* ---------- [embedded + client provider] */

/// 设置 SDK 日志级别：0=err, 1=warn, 2=info, 3=debug
/// SDK-local 过滤；多线程安全。
zlstack_error_t zstack_set_log_level(uint32_t level);

/// 设置自定义日志回调（SDK-local，所有 SDK 日志经此回调）
/// 回调签名: void (*zstack_log_cb)(uint32_t level, const char* msg, void* user_data)
typedef void (*zstack_log_cb_t)(uint32_t level, const char* msg, void* user_data);
zlstack_error_t zstack_set_logger(zstack_log_cb_t cb, void* user_data);

/// 把当前工作线程绑定到指定 CPU 核心（sched_setaffinity）
/// 成功返回 SUCCESS；非法 CPU 返回 INVALID；权限/环境不支持返回 NOT_SUPPORTED。
zlstack_error_t zstack_set_cpu_affinity(uint32_t cpu_id);

/// v1 不支持：恒返回 NOT_SUPPORTED。请在 daemon/部署层配置 NUMA。
zlstack_error_t zstack_set_numa_node(uint32_t node_id);

/// 最大连接数由 daemon 拥有。v1 恒返回 ZLSTACK_CONFIG_NOT_SUPPORTED
/// (0xFFFFFFFF)；请在 zlstack.toml 配置。不要把它当作旧值。
uint32_t zstack_set_max_connections(uint32_t max_conns);

/// 关闭超时由 daemon 拥有。v1 恒返回 ZLSTACK_CONFIG_NOT_SUPPORTED
/// (0xFFFFFFFF)；请在 zlstack.toml 配置。
uint32_t zstack_set_close_timeout(uint32_t timeout_ms);

/// 设置 zstack_poll_events(timeout_us < 0) 的 SDK-local 默认轮询超时。
/// 返回旧值（旧值为负时返回 0）。默认 -1 表示无限等待。
uint32_t zstack_set_poll_timeout(int32_t timeout_ms);

/* ============================================================================
 * Threading Model (v1 Contract)
 *
 * 1. zstack_engine_create / zstack_engine_destroy:
 *    - 单线程调用，进程内只能创建 1 个 engine
 *    - create 必须在任何其他 API 之前调用
 *    - destroy 必须在所有连接/监听器关闭后调用
 *
 * 2. zstack_poll / zstack_poll_one / zstack_poll_on:
 *    - 单线程调用（事件循环主线程）
 *    - 同一时刻只能有一个线程在调用 poll 类函数
 *    - 返回的事件结构（zlstack_event_t）生命周期到下次 poll 调用为止
 *      若需长期保存事件 data 指针，必须在事件有效期内 zstack_buf_release
 *      之外，**自行 memcpy**
 *
 * 3. 同步 send/recv/close 入口:
 *    - v1 provider 不导出 zlstack_send/zlstack_recv/zlstack_close 符号
 *    - embedded provider 的发送路径是 SHM TX ring（ipc.zig），接收路径是
 *      RX sub-ring；client provider 提供 zstack_send_commit / zstack_recv_zerocopy
 *      与 zlstack_* 门面别名（见 zlstack-sdk/include/zlstack.h）
 *
 * 4. zstack_buf_release:
 *    - 任何线程可调用
 *    - 必须精确调用 1 次（per-handle），多调用 = 内存损坏
 *    - 调用后 handle 立即失效，再使用 = 未定义行为
 *
 * 5. zlstack_set_*:
 *    - zstack_set_log_level / zstack_set_logger: 多线程安全
 *    - 其他 set_*: 单线程调用
 *
 * 6. 句柄（handle）跨线程传递：
 *    - 一旦 handle 通过 zstack_* API 返回给用户，用户可任意线程使用
 *    - 但 release/close 必须由拥有该 handle 的线程或显式同步后调用
 *
 * 7. 回调重入（Callback reentrancy）：
 *    - 用户注册的回调（zstack_shutdown_cb_t / zstack_log_cb_t）内**禁止**
 *      调用会调用回调本身的 API（避免重入死锁）
 *    - 回调内可调用非回调 API（如 zstack_buf_release / zstack_set_*）
 *
 * 违反以上契约 = 未定义行为。
 * ============================================================================ */

/* ============================================================================
 * Pointer / Lifetime Rules (v1 Contract)
 *
 * 1. 事件中的 data 指针：
 *    - 来源：ZLSTACK_EVENT_RECV_READY / ZLSTACK_EVENT_UDP_RECV_READY
 *    - 指向 zlstack 内部 buffer（UMEM/PacketBuf），用户**只读**
 *    - 生命周期：到下次 zstack_poll 调用为止
 *    - 延长生命周期：必须在事件有效期内 memcpy 出去，或调用 zstack_buf_release
 *      之外的"快照"机制（v1 不提供）
 *
 * 2. 用户提供的 send 缓冲区：
 *    - 通过 zstack_send_commit 提交后，用户**不能**立即 free/mutate 非借租切片
 *    - v1 实现是 memcpy，所以同步返回后即可释放
 *    - v2 计划支持 zero-copy send，届时此规则会变化
 *
 * 3. out 参数：
 *    - 所有 out_* 参数必须是调用方提供的有效指针（非 NULL）
 *    - 调用方负责在调用前分配好 out 结构的空间
 *
 * 4. 字符串参数：
 *    - 所有 const char* / [*]const u8 参数**不保留引用**
 *    - 调用返回后实现可释放内部副本
 *
 * 5. 句柄复用：
 *    - 关闭的 handle 可能在未来被实现复用
 *    - 关闭后用户必须丢弃句柄值，不可再使用
 * ============================================================================ */

/* ============================================================================
 * Buffer Ownership (v1 Contract)
 *
 * 1. 零拷贝接收（zstack_recv_zerocopy）产出的 buffer 由协议栈内部拥有
 * 2. 用户**不能** free 它，不能在 data 指针之外写入
 * 3. 用户**必须**调用 zstack_buf_release 归还（per-buffer 精确 1 次）
 * 4. v1 不支持 zero-copy send（调用方提供的 buffer 总是被 memcpy）
 * 5. recv 返回的 data 指针生命周期到 zstack_buf_release 为止
 * 6. zstack_buf_release 之后 handle 立即失效
 * 7. 多线程访问同一 buffer 必须 zstack_buf_release 之后才可释放所有权
 *
 * 推荐用法（典型，事件经 SHM completion ring 交付）：
 *   zstack_poll_one(100);                         // 驱动一轮事件循环
 *   // 从 completion ring 取出 zlstack_event_t（嵌入式 provider 经 ipc 环，
 *   // client provider 经 zstack_poller/门面接口，见 zlstack.h）
 *   if (ev.event_type == ZLSTACK_EVENT_RECV_READY) {
 *       process(ev.data, ev.data_len);            // 只读处理
 *       zstack_buf_release((void*)ev.data);       // 归还 handle
 *   }
 * ============================================================================ */

/* ============================================================================
 * Error Handling Policy (v1 Contract)
 *
 * 1. 错误码**永不**自动重试：调用方需自行决定是否重试
 * 2. ZLSTACK_ERROR_WOULD_BLOCK 不是"真错误"：调用方应 spin/yield/select
 * 3. ZLSTACK_ERROR_BAD_FD 通常意味着句柄已关闭：调用方应丢弃句柄
 * 4. ZLSTACK_ERROR_BACKEND_UNAVAILABLE：尝试备用 backend 或退化为 fallback
 * 5. 实现**不**在错误时修改任何 out_* 参数（除被显式定义为"已写入"的情况）
 * 6. 错误描述：v1 provider 未导出 strerror 符号；调用方应基于本头文件的
 *    ZLSTACK_ERROR_* 枚举自行映射描述文本
 * ============================================================================ */

/* ============================================================================
 * ABI Versioning Policy
 *
 * 1. v1 ABI 在 v1.x 阶段保持**完全二进制兼容**
 * 2. 任何字段添加/重排/删除 = major version bump（v2）
 * 3. 任何错误码重定义 = major version bump
 * 4. 任何函数签名修改（参数/返回类型）= major version bump
 * 5. 添加新 API（不影响旧符号）= minor version bump（v1.1）
 * 6. 文档/注释修改 = patch version bump（v1.0.1）
 *
 * 当前版本：0.1.0（与 build.zig.zon 同步；zl_abi_version() 返回同一值）
 * ============================================================================ */

/* ============================================================================
 * Forbidden Types in ABI
 *
 * 严禁出现在 ABI 中的类型（即使是 typedef）：
 *   - Worker / Scheduler / Dispatcher
 *   - Ring / TxRing / RxRing / CompletionRing / MirrorRing
 *   - PacketBuf / UMEM / TxBatcher
 *   - SharedNetView / SharedFlowView / SharedSessionView
 *   - SharedFlowCache / SharedNetCache
 *   - 任何 shard 内部 struct
 *   - 任何 vtable / function pointer（除 zlstack_* 函数指针本身）
 *   - 任何 Zig 特定类型（comptime、error union、slice、optional 等）
 *   - 任何 std.* 类型的别名（std.atomic、std.Thread.Mutex 等）
 *   - 任何 C++ 特定类型（std::string、std::vector 等）
 *   - FILE* / pthread_t / sem_t 等系统类型
 *
 * 原因：这些是实现细节，频繁变化。出现会导致 ABI 锁死。
 *
 * 检测：可通过 abi_drift_test.zig 中的 "ABI surface" 段做编译期扫描
 * ============================================================================ */

#ifdef __cplusplus
}
#endif

#endif /* ZLSTACK_ABI_H */
