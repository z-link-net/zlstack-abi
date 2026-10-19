#include "zstack_abi.h"
#include <inttypes.h>
#include <stdio.h>

extern uint32_t zl_abi_probe_count(void);
extern int64_t zl_abi_probe_value(uint32_t index);

#define TYPE(T) {#T ".sizeof", sizeof(T)}, {#T ".align", _Alignof(T)}
#define FIELD(T, F) {#T "." #F, offsetof(T, F)}
#define VALUE(V) {#V, (V)}

static const struct { const char *name; int64_t value; } checks[] = {
    TYPE(zlstack_event_t),
    FIELD(zlstack_event_t, event_type), FIELD(zlstack_event_t, reserved_0),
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
    TYPE(zlstack_config_t),
    FIELD(zlstack_config_t, workers), FIELD(zlstack_config_t, port),
    FIELD(zlstack_config_t, max_connections), FIELD(zlstack_config_t, buffer_size),
    FIELD(zlstack_config_t, rx_batch_size), FIELD(zlstack_config_t, tx_batch_size),
    FIELD(zlstack_config_t, close_timeout_ms), FIELD(zlstack_config_t, reserved),
    TYPE(zlstack_buf_t),
    FIELD(zlstack_buf_t, ptr), FIELD(zlstack_buf_t, len), FIELD(zlstack_buf_t, capacity),
    FIELD(zlstack_buf_t, lease_id), FIELD(zlstack_buf_t, flags), FIELD(zlstack_buf_t, reserved),
    TYPE(zlstack_error_t), TYPE(zlstack_handle_t), TYPE(zlstack_listener_t),
    TYPE(zlstack_conn_t), TYPE(zlstack_udp_t), TYPE(zlstack_event_type_t),
    TYPE(zlstack_shutdown_cb_t), TYPE(zlstack_log_cb_t),
    VALUE(ZLSTACK_SUCCESS), VALUE(ZLSTACK_ERROR_WOULD_BLOCK), VALUE(ZLSTACK_ERROR_BAD_FD),
    VALUE(ZLSTACK_ERROR_NO_MEMORY), VALUE(ZLSTACK_ERROR_INVALID), VALUE(ZLSTACK_ERROR_NOT_SUPPORTED),
    VALUE(ZLSTACK_ERROR_BACKEND_UNAVAILABLE), VALUE(ZLSTACK_ERROR_UNKNOWN),
    VALUE(ZLSTACK_EVENT_ACCEPT_READY), VALUE(ZLSTACK_EVENT_RECV_READY), VALUE(ZLSTACK_EVENT_SEND_READY),
    VALUE(ZLSTACK_EVENT_CLOSED), VALUE(ZLSTACK_EVENT_ERROR), VALUE(ZLSTACK_EVENT_CONNECTED),
    VALUE(ZLSTACK_EVENT_UDP_RECV_READY), VALUE(ZLSTACK_EVENT_RESET),
    VALUE(ZSTACK_IPC_MSG_REGISTER_APP), VALUE(ZSTACK_IPC_MSG_BIND_PORT), VALUE(ZSTACK_IPC_MSG_CONNECT_REQ),
    VALUE(ZSTACK_IPC_MSG_ACCEPT_CONN), VALUE(ZSTACK_IPC_MSG_CLOSE_CONN), VALUE(ZSTACK_IPC_MSG_ASYNC_EVENT),
    VALUE(ZSTACK_IPC_MSG_REGISTER_ASYNC), VALUE(ZSTACK_IPC_MSG_BIND_PORT_ALL), VALUE(ZSTACK_IPC_MSG_REGISTER_WORKER),
    VALUE(ZSTACK_IPC_MSG_BIND_UDP_PORT), VALUE(ZSTACK_IPC_MSG_HANDOFF_TAKEOVER),
    VALUE(ZSTACK_IPC_MSG_ACCEPT_CONN_BATCH), VALUE(ZSTACK_IPC_MSG_CLOSE_CONN_BATCH),
    VALUE(ZSTACK_IPC_CLOSE_BATCH_MAX), VALUE(ZSTACK_MAX_IPC_RECORD_BYTES),
    VALUE(ZLSTACK_HANDLE_INVALID),
    VALUE(ZLSTACK_BUF_FLAG_FIN), VALUE(ZLSTACK_BUF_FLAG_RST),
    VALUE(ZLSTACK_BUF_FLAG_LENT_UMEM), VALUE(ZLSTACK_BUF_FLAG_PUSH_NOW),
    VALUE(ZL_ABI_CAP_ZERO_COPY), VALUE(ZL_ABI_CAP_AF_XDP), VALUE(ZL_ABI_CAP_DPDK),
    VALUE(ZL_ABI_CAP_TLS), VALUE(ZL_ABI_CAP_HTTP3_QUIC),
    VALUE(ZL_ABI_CAP_TCP_FAST_OPEN), VALUE(ZL_ABI_CAP_TCP_SACK), VALUE(ZL_ABI_CAP_BATCH_SEND),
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
