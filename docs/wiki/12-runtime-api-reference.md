# 12 · 运行时 API 参考（C 符号面）

> 真相源：[include/zstack_abi.h](../../include/zstack_abi.h)（v1 ABI API Surface 章节，
> 逐函数注释）、[src/metadata.zig](../../src/metadata.zig)（`zl_*` 元数据入口实现）。
> **本仓不实现运行时 `zstack_*`**：符号由 provider 导出（embedded `libzlstack`
> 或 client `libzlstack_sdk`，二选一，见 [07 §4](07-integration.md#4-运行时符号由谁提供关键边界)）。
> Provider 对齐由 `tests/check_provider_matrix.py` 机器校验（[11 §4](11-testing-verification.md#4-check_provider_matrixpy-的判定规则)）。

本页把 45 个导出入口（42 个 `zstack_*` 运行时 + 3 个 `zl_*` 元数据）汇成一张查得到、
抄得对的参考表。返回值除特别说明外，`zlstack_error_t` 即错误码（`0` 成功，
负数见 [02 §2](02-core-types.md#2-error--统一错误码)）。

> 计数口径：以 `include/zstack_abi.h` 中按行首返回类型声明的原型为准（源码实测）。
> `zstack_tcp_*`、`zstack_recv`、`zstack_send`、`zstack_poller_*`、`zstack_poll_events`
> 等 Socket 门面声明位于 zlstack-sdk 的 `include/zlstack.h`，不在本仓头文件内。

## 0. 前缀语义（先辨符号属于谁）

| 前缀 | 归属 | 谁实现 | 是否本仓导出 |
|------|------|--------|--------------|
| `zl_abi_*` | ABI 元数据/能力协商 | 本仓 `libzlstack_abi.a`（root=`metadata.zig`） | **是** |
| `zstack_*` | 引擎生命周期 / 轮询 / 缓冲 / 设置 | provider（libzlstack 或 libzlstack_sdk） | 否（仅声明） |
| `zlstack_*` | 类型名（`_t` 后缀）与 daemon↔zlcore 内部 hooks | — | 否；非用户 API |

## 1. ABI 元数据（`zl_abi_*`，本仓导出）

```c
void     zl_abi_version(uint32_t* out_major, uint32_t* out_minor, uint32_t* out_patch); // 任一 out 可为 NULL -> 0.1.0
uint64_t zl_capabilities(void);                                                          // FROZEN(ZERO_COPY) | override
void     zl_capabilities_set_override(uint64_t override_bits);                           // init 阶段单写；zlstack 调用
```

## 2. Lifecycle（8 个 · embedded + client · 单线程调用）

| 签名 | 返回 / 语义 |
|------|-------------|
| `zlstack_error_t zstack_engine_create(const zlstack_config_t* config)` | 创建并初始化引擎（进程内仅 1 个，不启动事件循环）；须在其它 API 前调用 |
| `void zstack_engine_destroy(void)` | 销毁并释放资源；须在所有连接/监听器关闭后 |
| `uint8_t zstack_is_initialized(void)` | 1=已初始化 |
| `uint8_t zstack_is_running(void)` | 1=事件循环运行中 |
| `uint32_t zstack_get_state(void)` | `0`uninitialized `1`initializing `2`ready `3`failed `4`shutting_down |
| `void zstack_signal_shutdown(void)` | 异步发关闭信号；真正退出前 `is_running` 仍为 1 |
| `int32_t zstack_wait_for_shutdown(int32_t timeout_ms)` | `0`=收到信号 `1`=超时 负=错误 |
| `zlstack_error_t zstack_on_shutdown(zstack_shutdown_cb_t cb, void* user_data)` | 注册关闭回调（v1 仅 1 个全局回调） |

## 3. Poll（6 个 · embedded + client · 单线程调用）

| 签名 | 返回 / 语义 |
|------|-------------|
| `size_t zstack_poll_one(int32_t timeout_ms)` | 驱动一轮迭代（遍历所有 shard），返回本轮发布事件数 |
| `zlstack_error_t zstack_poll(int32_t timeout_ms)` | 阻塞驱动至 `signal_shutdown`；`timeout_ms<0` 无限等待 |
| `size_t zstack_poll_on(uint16_t worker_id)` | 指定 worker 单次驱动；越界立即返回 0 |
| `size_t zstack_poll_batch(uint32_t max_iters)` | 连续 N 次 `poll_one`，返回累计事件数（`max_iters` 防饥饿） |
| `size_t zstack_drive_once(void)` | 非阻塞「驱动+发布」一次，把后台 batch flush 到 completion |
| `size_t zstack_drive_until_event(int32_t timeout_ms)` | 驱动至至少产出一个事件或超时；0=超时 |

## 4. Buffer（5 个 · embedded + client · 任何线程可调用）

| 签名 | 返回 / 语义 |
|------|-------------|
| `zlstack_error_t zstack_buf_release(void* handle)` | 释放 RX 事件产出的 buffer handle；**per-handle 精确 1 次**，多调=内存损坏 |
| `uint64_t zstack_buf_pool_size(void)` | 缓冲池总字节数 |
| `uint64_t zstack_buf_pool_available(void)` | 池当前可用条目数 |
| `uint32_t zstack_buf_capacity(void)` | 单 buffer 固定容量（字节） |
| `zlstack_error_t zstack_buf_release_batch(void** handles, size_t count)` | 批量释放（每 handle 仍精确 1 次）；`count=0` 返回 SUCCESS |

## 5. Zero-Copy 借用切片（5 个 · **仅 client provider**）

`zlstack_buf_t` 32 B 借用切片描述符（[03 §7.2](03-shm-contract.md#72-zlstackbuf--32-b-零拷贝切片描述符)）。
embedded 的收发路径是 SHM 环本身，不导出本组符号。

| 签名 | 返回 / 语义 |
|------|-------------|
| `zlstack_error_t zstack_recv_zerocopy(zlstack_conn_t conn, zlstack_buf_t* out_buf)` | 零拷贝接收，借用 UMEM/PacketBuf 切片 |
| `zlstack_error_t zstack_buf_release_slice(zlstack_buf_t* buf)` | 归还借用的接收切片 |
| `zlstack_error_t zstack_buf_release_slice_batch(zlstack_buf_t* bufs, size_t count)` | 批量归还 |
| `zlstack_error_t zstack_alloc_tx_buf(zlstack_conn_t conn, uint32_t max_len, zlstack_buf_t* out_buf)` | 预分配网卡 UMEM 借出切片（直写发送） |
| `zlstack_error_t zstack_send_commit(zlstack_conn_t conn, const zlstack_buf_t* buf)` | 提交预分配切片，驱动硬件发送 |

## 6. Set_*（7 个 · embedded + client）

| 签名 | 线程 | 返回 / 语义 |
|------|------|-------------|
| `zlstack_error_t zstack_set_log_level(uint32_t level)` | 多线程安全 | `0`err `1`warn `2`info `3`debug |
| `zlstack_error_t zstack_set_logger(zstack_log_cb_t cb, void* user_data)` | 多线程安全 | 自定义日志回调 |
| `zlstack_error_t zstack_set_cpu_affinity(uint32_t cpu_id)` | 单线程 | 当前工作线程绑核；多次覆盖前次 |
| `zlstack_error_t zstack_set_numa_node(uint32_t node_id)` | 单线程 | 当前工作线程绑 NUMA |
| `uint32_t zstack_set_max_connections(uint32_t max_conns)` | 单线程 | 返回调整后实际值（v1 只能缩不能放） |
| `uint32_t zstack_set_close_timeout(uint32_t timeout_ms)` | 单线程 | 运行时调整关闭超时 |
| `uint32_t zstack_set_poll_timeout(int32_t timeout_ms)` | 单线程 | 运行时调整轮询默认超时 |

## 7. 其余运行时入口（11 个 · 2026-12 补齐）

| 分组 | 签名 | 说明 |
|------|------|------|
| DNS | `zstack_dns_resolve_start / poll / cancel / close` | 异步解析（启动/取结果/取消/释放） |
| DNS | `zstack_dns_resolve_aaaa_start / aaaa_poll` | AAAA 版本 |
| UDP v6 | `zstack_udp_sendto6(handle, dst_ip6, dst_port, data, len)` | 目的地址为 16 字节 IPv6 |
| UDP v6 | `zstack_udp_recvfrom6(handle, buf, max_len, out_len, out_src_ip6, out_src_port)` | 源地址 16 字节输出 |
| Lend | `zstack_lend_acquire / zstack_lend_return` | 直接借用/归还 daemon UMEM chunk 直写 TX |
| 观测 | `zstack_get_socket_stats(zstack_socket_stats_t* out)` | 40 字节快照：`struct_size`/`version`/`tx_partial_writes`/accept 命中层计数；`out=NULL` 返回 `INVALID` |

## 8. 调用骨架（client 模式典型序）

```c
#include "zstack_abi.h"

zlstack_config_t cfg = ZLSTACK_CONFIG_DEFAULT;
cfg.workers = 4; cfg.port = 8080;
if (zstack_engine_create(&cfg) != ZLSTACK_SUCCESS) return 1;   // [Lifecycle]
zstack_set_log_level(2);                                       // [Set_*]
while (zstack_is_running()) {
    size_t n = zstack_poll_one(100);                           // [Poll] 事件经 completion 环交付
    for (size_t i = 0; i < n; ++i) {
        zlstack_event_t ev = next_event();                     // 由 SDK/门面提供
        if (ev.event_type == ZLSTACK_EVENT_RECV_READY) {
            process(ev.data, (size_t)ev.data_len);
            zstack_buf_release((void*)ev.data);                // [Buffer] 精确 1 次
        }
    }
}
zstack_signal_shutdown();                                      // [Lifecycle]
zstack_engine_destroy();
```

> `next_event()` 为示意：真实取事件由 provider 的 completion 环 / SDK 门面完成，
> 不在本头声明。线程/所有权硬约束见 [01 §7](01-architecture.md#7-线程与生命周期契约摘要)。

## 9. 相关页面

- 符号由谁提供、如何链接：[07 消费方集成指南](07-integration.md)
- provider 对齐门禁：[11 测试与验证指南](11-testing-verification.md)
- 错误码 / 事件 / 配置类型定义：[02 核心类型契约](02-core-types.md)
- 零拷贝切片与租约布局：[03 共享内存契约](03-shm-contract.md)
