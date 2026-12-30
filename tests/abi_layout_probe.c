#include "zstack_abi.h"
#include <inttypes.h>
#include <stdio.h>

extern uint32_t zl_abi_probe_count(void);
extern int64_t zl_abi_probe_value(uint32_t index);

#define TYPE(T) {#T ".sizeof", sizeof(T)}, {#T ".align", _Alignof(T)}
#define FIELD(T, F) {#T "." #F, offsetof(T, F)}
#define VALUE(V) {#V, (V)}

/* Independent C11 views of the attach wire records and v1 region. */
typedef struct {
    uint32_t requested_layout_version, ring_capacity, flags, reserved;
} shard_attach_req_t;

typedef struct {
    int32_t status;
    uint16_t worker_count, shard_count;
    uint32_t lane_count, ring_capacity, slot_stride, reserved0;
    uint64_t region_size, layout_hash, lanes_offset, slots_offset, reserved1;
} shard_attach_resp_t;

typedef struct {
    uint64_t conn_id;
    uint32_t submit_seq, generation, buf_index, buf_offset, len;
    uint16_t worker_index, shard_index, flags;
    uint8_t kind, _reserved0, _reserved1[28];
} shard_submit_t;

typedef struct {
    _Alignas(64) _Atomic(uint64_t) write_index;
    _Alignas(64) _Atomic(uint64_t) read_index;
    _Alignas(64) uint32_t capacity;
    uint32_t mask;
    uint16_t worker_index, shard_index;
    uint8_t kind, flags, _pad0[2];
    uint64_t epoch;
    uint8_t reserved[104];
} shard_lane_t;

typedef struct {
    _Alignas(64) uint32_t magic;
    uint32_t layout_version, lane_count, slot_stride;
    uint16_t worker_count, shard_count;
    uint32_t ring_capacity, ring_mask;
    uint16_t app_id, _reserved0;
    uint64_t app_generation, lanes_offset, slots_offset, region_size, layout_hash;
    uint8_t reserved[56];
} shard_header_t;

static const struct { const char *name; int64_t value; } checks[] = {
    TYPE(zlstack_event_t),
    FIELD(zlstack_event_t, event_type), FIELD(zlstack_event_t, listener_id_lo32),
    FIELD(zlstack_event_t, conn_id), FIELD(zlstack_event_t, data_len),
    FIELD(zlstack_event_t, data), FIELD(zlstack_event_t, reserved),
    TYPE(zstack_ipc_header_t),
    FIELD(zstack_ipc_header_t, magic), FIELD(zstack_ipc_header_t, msg_type),
    FIELD(zstack_ipc_header_t, reserved), FIELD(zstack_ipc_header_t, len),
    TYPE(zstack_ipc_close_batch_req_t),
    FIELD(zstack_ipc_close_batch_req_t, count), FIELD(zstack_ipc_close_batch_req_t, reserved),
    FIELD(zstack_ipc_close_batch_req_t, conn_ids),
    TYPE(zstack_ipc_close_batch_resp_t),
    FIELD(zstack_ipc_close_batch_resp_t, status), FIELD(zstack_ipc_close_batch_resp_t, closed_count),
    TYPE(zstack_ipc_accept_conn_resp_t),
    FIELD(zstack_ipc_accept_conn_resp_t, status), FIELD(zstack_ipc_accept_conn_resp_t, conn_id),
    FIELD(zstack_ipc_accept_conn_resp_t, peer_ip4), FIELD(zstack_ipc_accept_conn_resp_t, peer_port),
    FIELD(zstack_ipc_accept_conn_resp_t, peer_family), FIELD(zstack_ipc_accept_conn_resp_t, generation),
    FIELD(zstack_ipc_accept_conn_resp_t, peer_ip6),
    TYPE(zstack_ipc_accept_batch_resp_t),
    FIELD(zstack_ipc_accept_batch_resp_t, status), FIELD(zstack_ipc_accept_batch_resp_t, count),
    FIELD(zstack_ipc_accept_batch_resp_t, conn_ids), FIELD(zstack_ipc_accept_batch_resp_t, queue_ids),
    FIELD(zstack_ipc_accept_batch_resp_t, peer_ip4), FIELD(zstack_ipc_accept_batch_resp_t, peer_port),
    FIELD(zstack_ipc_accept_batch_resp_t, generation), FIELD(zstack_ipc_accept_batch_resp_t, peer_ip6),
    TYPE(zlstack_config_t),
    FIELD(zlstack_config_t, workers), FIELD(zlstack_config_t, port),
    FIELD(zlstack_config_t, max_connections), FIELD(zlstack_config_t, buffer_size),
    FIELD(zlstack_config_t, rx_batch_size), FIELD(zlstack_config_t, tx_batch_size),
    FIELD(zlstack_config_t, close_timeout_ms), FIELD(zlstack_config_t, reserved),
    TYPE(zlstack_buf_t),
    FIELD(zlstack_buf_t, ptr), FIELD(zlstack_buf_t, len), FIELD(zlstack_buf_t, capacity),
    FIELD(zlstack_buf_t, lease_id), FIELD(zlstack_buf_t, flags), FIELD(zlstack_buf_t, reserved),
    TYPE(zlstack_shm_desc_t),
    FIELD(zlstack_shm_desc_t, conn_id), FIELD(zlstack_shm_desc_t, buf_index),
    FIELD(zlstack_shm_desc_t, offset), FIELD(zlstack_shm_desc_t, len),
    FIELD(zlstack_shm_desc_t, flags),
    TYPE(zlstack_socket_addr_t),
    FIELD(zlstack_socket_addr_t, family), FIELD(zlstack_socket_addr_t, port),
    FIELD(zlstack_socket_addr_t, flowinfo), FIELD(zlstack_socket_addr_t, addr),
    FIELD(zlstack_socket_addr_t, scope_id), FIELD(zlstack_socket_addr_t, pad),
    TYPE(zlstack_packet_desc_t),
    FIELD(zlstack_packet_desc_t, slot_id), FIELD(zlstack_packet_desc_t, len),
    FIELD(zlstack_packet_desc_t, flags),
    TYPE(zlstack_tls_crypto_info_t),
    FIELD(zlstack_tls_crypto_info_t, cipher_type), FIELD(zlstack_tls_crypto_info_t, direction),
    FIELD(zlstack_tls_crypto_info_t, key_len), FIELD(zlstack_tls_crypto_info_t, iv_len),
    FIELD(zlstack_tls_crypto_info_t, salt_len), FIELD(zlstack_tls_crypto_info_t, pad0),
    FIELD(zlstack_tls_crypto_info_t, seq_num), FIELD(zlstack_tls_crypto_info_t, key),
    FIELD(zlstack_tls_crypto_info_t, iv), FIELD(zlstack_tls_crypto_info_t, salt),
    FIELD(zlstack_tls_crypto_info_t, reserved),
    TYPE(zlstack_app_accept_entry_t),
    FIELD(zlstack_app_accept_entry_t, conn_id), FIELD(zlstack_app_accept_entry_t, listener_id),
    FIELD(zlstack_app_accept_entry_t, local_addr), FIELD(zlstack_app_accept_entry_t, remote_addr),
    FIELD(zlstack_app_accept_entry_t, rx_ring_offset), FIELD(zlstack_app_accept_entry_t, tx_ring_offset),
    FIELD(zlstack_app_accept_entry_t, shard_id), FIELD(zlstack_app_accept_entry_t, queue_id),
    FIELD(zlstack_app_accept_entry_t, flags), FIELD(zlstack_app_accept_entry_t, pad),
    TYPE(zlstack_app_close_entry_t),
    FIELD(zlstack_app_close_entry_t, conn_id), FIELD(zlstack_app_close_entry_t, shard_id),
    FIELD(zlstack_app_close_entry_t, flags), FIELD(zlstack_app_close_entry_t, pad),
    TYPE(shard_attach_req_t),
    FIELD(shard_attach_req_t, requested_layout_version), FIELD(shard_attach_req_t, ring_capacity),
    FIELD(shard_attach_req_t, flags), FIELD(shard_attach_req_t, reserved),
    TYPE(shard_attach_resp_t),
    FIELD(shard_attach_resp_t, status), FIELD(shard_attach_resp_t, worker_count),
    FIELD(shard_attach_resp_t, shard_count), FIELD(shard_attach_resp_t, lane_count),
    FIELD(shard_attach_resp_t, ring_capacity), FIELD(shard_attach_resp_t, slot_stride),
    FIELD(shard_attach_resp_t, reserved0), FIELD(shard_attach_resp_t, region_size),
    FIELD(shard_attach_resp_t, layout_hash), FIELD(shard_attach_resp_t, lanes_offset),
    FIELD(shard_attach_resp_t, slots_offset), FIELD(shard_attach_resp_t, reserved1),
    TYPE(shard_submit_t),
    FIELD(shard_submit_t, conn_id), FIELD(shard_submit_t, submit_seq), FIELD(shard_submit_t, generation),
    FIELD(shard_submit_t, buf_index), FIELD(shard_submit_t, buf_offset), FIELD(shard_submit_t, len),
    FIELD(shard_submit_t, worker_index), FIELD(shard_submit_t, shard_index), FIELD(shard_submit_t, flags),
    FIELD(shard_submit_t, kind), FIELD(shard_submit_t, _reserved0), FIELD(shard_submit_t, _reserved1),
    TYPE(shard_lane_t),
    FIELD(shard_lane_t, write_index), FIELD(shard_lane_t, read_index), FIELD(shard_lane_t, capacity),
    FIELD(shard_lane_t, mask), FIELD(shard_lane_t, worker_index), FIELD(shard_lane_t, shard_index),
    FIELD(shard_lane_t, kind), FIELD(shard_lane_t, flags), FIELD(shard_lane_t, _pad0),
    FIELD(shard_lane_t, epoch), FIELD(shard_lane_t, reserved),
    TYPE(shard_header_t),
    FIELD(shard_header_t, magic), FIELD(shard_header_t, layout_version), FIELD(shard_header_t, lane_count),
    FIELD(shard_header_t, slot_stride), FIELD(shard_header_t, worker_count), FIELD(shard_header_t, shard_count),
    FIELD(shard_header_t, ring_capacity), FIELD(shard_header_t, ring_mask), FIELD(shard_header_t, app_id),
    FIELD(shard_header_t, _reserved0), FIELD(shard_header_t, app_generation), FIELD(shard_header_t, lanes_offset),
    FIELD(shard_header_t, slots_offset), FIELD(shard_header_t, region_size), FIELD(shard_header_t, layout_hash),
    FIELD(shard_header_t, reserved),
    TYPE(zlstack_error_t), TYPE(zlstack_handle_t), TYPE(zlstack_listener_t),
    TYPE(zlstack_conn_t), TYPE(zlstack_udp_t), TYPE(zlstack_event_type_t),
    TYPE(zstack_shutdown_cb_t), TYPE(zstack_log_cb_t),
    VALUE(ZLSTACK_SUCCESS), VALUE(ZLSTACK_ERROR_WOULD_BLOCK), VALUE(ZLSTACK_ERROR_BAD_FD),
    VALUE(ZLSTACK_ERROR_NO_MEMORY), VALUE(ZLSTACK_ERROR_INVALID), VALUE(ZLSTACK_ERROR_NOT_SUPPORTED),
    VALUE(ZLSTACK_ERROR_BACKEND_UNAVAILABLE),
    VALUE(ZLSTACK_ERROR_CONN_RESET), VALUE(ZLSTACK_ERROR_TIMED_OUT), VALUE(ZLSTACK_ERROR_CONN_REFUSED),
    VALUE(ZLSTACK_ERROR_ADDR_IN_USE), VALUE(ZLSTACK_ERROR_CLOSED), VALUE(ZLSTACK_ERROR_BUFFER_TOO_SMALL),
    VALUE(ZLSTACK_ERROR_UNKNOWN),
    VALUE(ZLSTACK_EVENT_ACCEPT_READY), VALUE(ZLSTACK_EVENT_RECV_READY), VALUE(ZLSTACK_EVENT_SEND_READY),
    VALUE(ZLSTACK_EVENT_CLOSED), VALUE(ZLSTACK_EVENT_ERROR), VALUE(ZLSTACK_EVENT_CONNECTED),
    VALUE(ZLSTACK_EVENT_UDP_RECV_READY), VALUE(ZLSTACK_EVENT_RESET),
    VALUE(ZSTACK_IPC_MSG_REGISTER_APP), VALUE(ZSTACK_IPC_MSG_BIND_PORT), VALUE(ZSTACK_IPC_MSG_CONNECT_REQ),
    VALUE(ZSTACK_IPC_MSG_ACCEPT_CONN), VALUE(ZSTACK_IPC_MSG_CLOSE_CONN), VALUE(ZSTACK_IPC_MSG_ASYNC_EVENT),
    VALUE(ZSTACK_IPC_MSG_REGISTER_ASYNC), VALUE(ZSTACK_IPC_MSG_BIND_PORT_ALL), VALUE(ZSTACK_IPC_MSG_REGISTER_WORKER),
    VALUE(ZSTACK_IPC_MSG_BIND_UDP_PORT), VALUE(ZSTACK_IPC_MSG_HANDOFF_TAKEOVER),
    VALUE(ZSTACK_IPC_MSG_ACCEPT_CONN_BATCH), VALUE(ZSTACK_IPC_MSG_CLOSE_CONN_BATCH),
    VALUE(ZSTACK_IPC_MSG_SHARE_UMEM), VALUE(ZSTACK_IPC_MSG_SET_TLS_CRYPTO),
    VALUE(ZSTACK_IPC_CLOSE_BATCH_MAX), VALUE(ZSTACK_MAX_IPC_RECORD_BYTES),
    VALUE(ZLSTACK_HANDLE_INVALID),
    VALUE(ZLSTACK_BUF_FLAG_FIN), VALUE(ZLSTACK_BUF_FLAG_RST),
    VALUE(ZLSTACK_BUF_FLAG_LENT_UMEM), VALUE(ZLSTACK_BUF_FLAG_PUSH_NOW),
    VALUE(ZL_ABI_CAP_ZERO_COPY), VALUE(ZL_ABI_CAP_AF_XDP), VALUE(ZL_ABI_CAP_DPDK),
    VALUE(ZL_ABI_CAP_TLS), VALUE(ZL_ABI_CAP_HTTP3_QUIC),
    VALUE(ZL_ABI_CAP_TCP_FAST_OPEN), VALUE(ZL_ABI_CAP_TCP_SACK), VALUE(ZL_ABI_CAP_BATCH_SEND),
    /* P3-ABI-2026-10 t13: SHM 池几何常量双端锁定（顺序必须与 c_layout_oracle.zig 严格一致）*/
    VALUE(ZLSTACK_MAX_SHM_SHARDS), VALUE(ZLSTACK_MAX_AF_XDP_QUEUES),
    VALUE(ZLSTACK_MAX_LEND_STACK_PER_QUEUE), VALUE(ZLSTACK_LIFECYCLE_RING_CAPACITY),
    VALUE(ZLSTACK_DEFAULT_UDP_SUB_RING_CAPACITY), VALUE(ZLSTACK_INVALID_CHUNK_U32),
    VALUE(ZLSTACK_ACCEPT_PAD_HEADER_SIZE), VALUE(ZLSTACK_INVALID_LEASE_ID),
    VALUE(ZLSTACK_IPC_MSG_SHARD_DIRECT_ATTACH), VALUE(ZLSTACK_NEG_CAP_SHARD_DIRECT),
    VALUE(ZLSTACK_DEFAULT_SHARD_DIRECT_LAYOUT_VERSION), VALUE(ZLSTACK_DEFAULT_SHARD_DIRECT_MAX_LANES),
    VALUE(ZLSTACK_DEFAULT_SHARD_DIRECT_RING_CAPACITY), VALUE(ZLSTACK_DEFAULT_SHARD_DIRECT_SLOT_BYTES),
};

int main(void) {
    const uint32_t count = sizeof(checks) / sizeof(checks[0]);
    if (zl_abi_probe_count() != count) return 2;
    for (uint32_t i = 0; i < count; ++i) {
        int64_t value = checks[i].value;
#ifdef EXPECT_BAD_LAYOUT
        if (i == 0) ++value;
#endif
        const int64_t zig_value = zl_abi_probe_value(i);
        if (value != zig_value) {
            fprintf(stderr, "%s: C=%" PRId64 " Zig=%" PRId64 "\n", checks[i].name, value, zig_value);
            return 1;
        }
    }
    uint32_t major = UINT32_MAX, minor = UINT32_MAX, patch = UINT32_MAX;
    zl_abi_version(&major, &minor, &patch);
    if (major != ZLSTACK_ABI_VERSION_MAJOR || minor != ZLSTACK_ABI_VERSION_MINOR || patch != ZLSTACK_ABI_VERSION_PATCH) return 3;
    zl_abi_version(NULL, NULL, NULL);
    zl_capabilities_set_override(0);
    if (zl_capabilities() != ZL_ABI_CAP_ZERO_COPY) return 4;
    zl_capabilities_set_override(ZL_ABI_CAP_AF_XDP);
    if (zl_capabilities() != (ZL_ABI_CAP_ZERO_COPY | ZL_ABI_CAP_AF_XDP)) return 5;
    zl_capabilities_set_override(0);
#ifdef EXPECT_MISSING_PROVIDER
    extern void zl_abi_missing_symbol(void);
    zl_abi_missing_symbol();
#endif
    printf("ABI_C_PROBE_PASS checks=%" PRIu32 " pointer_bits=%zu\n", count, sizeof(void *) * 8);
    return 0;
}
