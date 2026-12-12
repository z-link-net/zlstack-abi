#include "zstack_abi.h"
#include <stdio.h>

_Static_assert(sizeof(zlstack_event_t) == 64, "zlstack_event_t size");
_Static_assert(sizeof(zlstack_config_t) == 56, "zlstack_config_t size");
_Static_assert(sizeof(zlstack_buf_t) == 32, "zlstack_buf_t size");
_Static_assert(sizeof(zlstack_shm_desc_t) == 24, "zlstack_shm_desc_t size");
_Static_assert(sizeof(zlstack_socket_addr_t) == 32, "zlstack_socket_addr_t size");

int main(void) {
#if defined(EMBEDDED_PROVIDER)
    uint32_t major = 0, minor = 0, patch = 0;
    zl_abi_version(&major, &minor, &patch);
    if (major != ZLSTACK_ABI_VERSION_MAJOR ||
        minor != ZLSTACK_ABI_VERSION_MINOR ||
        patch != ZLSTACK_ABI_VERSION_PATCH) {
        return 10;
    }
    if ((zl_capabilities() & ZL_ABI_CAP_ZERO_COPY) == 0) return 11;
    if (zstack_buf_capacity() == 0) return 12;
    if (zstack_engine_create(NULL) != ZLSTACK_SUCCESS) return 13;
    if (zstack_is_initialized() == 0) return 14;
    if (zstack_set_max_connections(1024) == 0) return 15;
    if (zstack_set_close_timeout(500) == 0) return 16;
    if (zstack_set_poll_timeout(10) == 0) return 17;
    (void)zstack_poll_one(0);
    zstack_engine_destroy();
    if ((zl_capabilities() & ZL_ABI_CAP_ZERO_COPY) == 0) return 18;
    puts("PROVIDER_ARTIFACT_PASS provider=embedded");
    return 0;
#elif defined(CLIENT_PROVIDER)
    if (zstack_is_initialized() != 0) return 20;
    if (zstack_get_state() != 0) return 21;
    if (zstack_buf_capacity() != 0) return 22;

    void *dns_query = (void *)1;
    size_t dns_count = 0;
    uint32_t dns_status = 0;
    if (zstack_dns_resolve_start(NULL, 0, 1000, &dns_query) != ZLSTACK_ERROR_INVALID) return 23;
    if (zstack_dns_resolve_poll(NULL, NULL, 0, &dns_count, &dns_status) != ZLSTACK_ERROR_BAD_FD) return 24;
    if (zstack_dns_resolve_cancel(NULL) != ZLSTACK_ERROR_BAD_FD) return 25;
    if (zstack_dns_resolve_close(NULL) != ZLSTACK_ERROR_BAD_FD) return 26;

    if (zstack_recv_zerocopy(0, NULL) != ZLSTACK_ERROR_INVALID) return 27;
    if (zstack_buf_release_slice(NULL) != ZLSTACK_ERROR_INVALID) return 28;
    if (zstack_buf_release_slice_batch(NULL, 0) != ZLSTACK_ERROR_INVALID) return 29;
    if (zstack_alloc_tx_buf(0, 0, NULL) != ZLSTACK_ERROR_INVALID) return 30;
    zlstack_buf_t tx_buf = {0};
    if (zstack_alloc_tx_buf(0, 64, &tx_buf) != ZLSTACK_ERROR_BAD_FD) return 31;
    if (zstack_send_commit(0, NULL) != ZLSTACK_ERROR_INVALID) return 32;

    zstack_engine_destroy();
    if (zstack_is_initialized() != 0) return 33;
    puts("PROVIDER_ARTIFACT_PASS provider=client");
    return 0;
#else
#error "Define EMBEDDED_PROVIDER or CLIENT_PROVIDER"
#endif
}
