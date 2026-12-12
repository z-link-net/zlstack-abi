// zlstack-abi/tests/drift_check.c
// 编译期 drift check：zstack_abi.h 的布局必须与 Zig 端一致
// 本文件本身包含 static_assert，如果 header 布局与预期不一致则编译失败。

#include "zstack_abi.h"

// 编译期大小断言（与 src/handle.zig 等保持一致）
typedef char zabi_check_handle_size[sizeof(zlstack_handle_t) == 8 ? 1 : -1];
typedef char zabi_check_event_size[sizeof(zlstack_event_t) == 64 ? 1 : -1];
typedef char zabi_check_config_size[sizeof(zlstack_config_t) == 56 ? 1 : -1];

_Static_assert(ZLSTACK_EVENT_RESET == 8, "reset event value drift");
_Static_assert(ZSTACK_MAX_IPC_RECORD_BYTES == 1024, "IPC max record drift");
_Static_assert(sizeof(zstack_ipc_header_t) == 8, "IPC header layout drift");

// 编译期偏移断言
typedef char zabi_check_event_conn_offset
    [__builtin_offsetof(zlstack_event_t, conn_id) == 8 ? 1 : -1];
typedef char zabi_check_event_data_offset
    [__builtin_offsetof(zlstack_event_t, data) == 24 ? 1 : -1];
typedef char zabi_check_config_workers_offset
    [__builtin_offsetof(zlstack_config_t, workers) == 0 ? 1 : -1];
typedef char zabi_check_config_close_timeout_offset
    [__builtin_offsetof(zlstack_config_t, close_timeout_ms) == 20 ? 1 : -1];

// 运行时 drift check：实际打印 sizeof/offsetof
// 与 Zig 端 @sizeOf/@offsetOf 输出做对比
#include <stdio.h>

int main(void) {
    printf("=== zlstack-abi drift check (C side) ===\n");
    printf("sizeof(zlstack_handle_t)    = %zu (expected 8)\n", sizeof(zlstack_handle_t));
    printf("sizeof(zlstack_event_t)     = %zu (expected 64)\n", sizeof(zlstack_event_t));
    printf("sizeof(zlstack_config_t)    = %zu (expected 56)\n", sizeof(zlstack_config_t));

    printf("offset(event, conn_id)     = %zu (expected 8)\n",
           __builtin_offsetof(zlstack_event_t, conn_id));
    printf("offset(event, data_len)    = %zu (expected 16)\n",
           __builtin_offsetof(zlstack_event_t, data_len));
    printf("offset(event, data)        = %zu (expected 24)\n",
           __builtin_offsetof(zlstack_event_t, data));
    printf("offset(event, reserved)    = %zu (expected 32)\n",
           __builtin_offsetof(zlstack_event_t, reserved));

    printf("offset(config, workers)    = %zu (expected 0)\n",
           __builtin_offsetof(zlstack_config_t, workers));
    printf("offset(config, port)       = %zu (expected 2)\n",
           __builtin_offsetof(zlstack_config_t, port));
    printf("offset(config, max_conn)   = %zu (expected 4)\n",
           __builtin_offsetof(zlstack_config_t, max_connections));
    printf("offset(config, buffer_size)= %zu (expected 8)\n",
           __builtin_offsetof(zlstack_config_t, buffer_size));
    printf("offset(config, close_to)   = %zu (expected 20)\n",
           __builtin_offsetof(zlstack_config_t, close_timeout_ms));
    printf("offset(config, reserved)   = %zu (expected 24)\n",
           __builtin_offsetof(zlstack_config_t, reserved));
    return 0;
}
