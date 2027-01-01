# 01 · 架构与设计原则

> 真相源：[src/lib.zig](../../src/lib.zig)（顶层入口与 P1 架构决策注释）、
> [include/zstack_abi.h](../../include/zstack_abi.h)（C 契约与 Forbidden 章节）

## 1. 定位

zlstack-abi 是 Z-Link-Net 生态的 **v1 ABI 契约层**，处于「守护进程 ↔ 应用运行时 ↔ 多语言 SDK」
三者的公共边界上：

```text
        zlstack (daemon/embedded)      zlstack-sdk (client provider)
              │ 导出 zstack_* 符号            │ 导出 zstack_* 符号
              ▼                              ▼
        ┌───────────────────────────────────────────┐
        │              zlstack-abi（本仓）           │
        │  Zig 模块 (src/lib.zig) + C 头 (include/)  │
        └───────────────────────────────────────────┘
              │                    │              │
              ▼                    ▼              ▼
        zlwebserver（经 zlcore）  zlcore        C/C++/Go/Rust/Envoy
```

- **上游**（zlstack、zlstack-sdk、zlcore）必须通过本仓共享类型与句柄编码；
- **下游**（C-FFI 用户）通过 [include/zstack_abi.h](../../include/zstack_abi.h) 包含契约；
- 本仓 **零依赖**：不 `@import` 任何运行时模块，保持 ABI 层可独立编译裁决
  （由 `scripts/ci_gate.sh` stage 4 依赖边界审计强制，见 [06 布局防漂移与 CI 门禁](06-drift-protection.md)）。

## 2. 模块地图（src/）

| 模块 | 职责 | Wiki 页面 |
|------|------|-----------|
| [lib.zig](../../src/lib.zig) | 顶层 re-export 入口 + 全部 drift check 测试 | 本页 |
| [handle.zig](../../src/handle.zig) | 64 位句柄编码（唯一真相源） | [02 核心类型](02-core-types.md#1-handle--64-位句柄) |
| [error.zig](../../src/error.zig) | 统一错误码 `enum(c_int)` + `fromZigError` | [02 核心类型](02-core-types.md#2-error--统一错误码) |
| [event.zig](../../src/event.zig) | 64 B 事件结构与事件类型 1-8 | [02 核心类型](02-core-types.md#3-event--64-字节事件结构) |
| [config.zig](../../src/config.zig) | 56 B 运行时配置 | [02 核心类型](02-core-types.md#4-config--56-字节运行时配置) |
| [metadata.zig](../../src/metadata.zig) | ABI 版本 + 能力位 + 3 个 C 入口点 | [02 核心类型](02-core-types.md#5-capability--能力位与元数据) |
| [shm_pool.zig](../../src/shm_pool.zig) / [shm_pool_types.zig](../../src/shm_pool_types.zig) / [shm_pool_layout.zig](../../src/shm_pool_layout.zig) / [shm_pool_lend.zig](../../src/shm_pool_lend.zig) / [shm_pool_drain.zig](../../src/shm_pool_drain.zig) / [shm_pool_repair.zig](../../src/shm_pool_repair.zig) | 共享大页池布局（v7）、环、UMEM 借出、drain 与崩溃修复 | [03 共享内存契约](03-shm-contract.md) |
| [shard_direct_shm.zig](../../src/shard_direct_shm.zig) | Shard-Direct 独立数据面 region（`ZLSD`，布局版本 1）：header / lane / 提交描述符与唤醒字指针 | [03 §10](03-shm-contract.md#10-shard-direct-独立数据面-region布局版本-1) · [04 §1.5](04-control-plane.md) |
| [shm_control.zig](../../src/shm_control.zig) | 跨进程无锁生命周期控制环 | [03 共享内存契约](03-shm-contract.md#5-appcontrolshm--跨进程无锁控制环) |
| [lease.zig](../../src/lease.zig) | 租约 ID 编码、ZlstackBuf、LeaseTracker | [03 共享内存契约](03-shm-contract.md#7-租约-lease) |
| [ipc.zig](../../src/ipc.zig) | zlstackd UDS 控制面协议（消息 1..18、能力位、ShardDirectAttachReq/Resp） | [04 控制面协议](04-control-plane.md#1-ipcuds-控制面协议) |
| [mgmt_proto.zig](../../src/mgmt_proto.zig) | 管理/遥测协议（Zig↔Zig） | [04 控制面协议](04-control-plane.md#2-管理遥测协议mgmt_proto) |
| [net_addr.zig](../../src/net_addr.zig) | IPv4/IPv6 双栈地址 | [05 网络与卸载](05-net-tls-offload.md#1-双栈网络地址net_addr) |
| [backend_desc.zig](../../src/backend_desc.zig) | 8 B 统一报文描述符 | [05 网络与卸载](05-net-tls-offload.md#2-统一报文描述符backend_desc) |
| [tls_offload.zig](../../src/tls_offload.zig) | Inline TLS 硬件卸载契约 | [05 网络与卸载](05-net-tls-offload.md#3-inline-tls-硬件卸载tls_offload) |
| [c_layout_oracle.zig](../../src/c_layout_oracle.zig) | C 消费方测试 oracle（不安装，含 Shard-Direct 结构布局与常量） | [06 防漂移](06-drift-protection.md) |

测试文件（`*_test.zig`）与源码同目录放置，由 `lib.zig` 的 comptime 块统一挂入测试构建。

## 3. 单一真相源纪律（P1 架构决策）

[lib.zig](../../src/lib.zig) 头部注释定义了三大类型的「唯一真相源」规则，
这是防止生态内出现平行镜像类型（曾导致 daemon/app 布局静默漂移）的核心纪律：

| 领域 | 唯一真相源 | 下游允许的用法 | 禁止 |
|------|-----------|----------------|------|
| Handle | `zabi.Handle`（64-bit 编码 + `encode/decode` 函数） | type alias（如 `ConnHandle = u64`） | 再定义新的 Handle 结构体 |
| Error | `zabi.Error`（`enum(c_int)`） | type alias 或 `Error.fromZigError` 映射 | 再定义平行的 Error 枚举（如历史 `ZlResult`） |
| Config | `zabi.Config`（56 B extern，runtime 配置） | 不同抽象层的配置用领域名（`ZlstackConfig`/`AppConfig`/`ServerConfig`） | 把 TOML/KV 配置结构伪装成 `Config` 镜像 |

## 4. 符号命名规范（zstack_* vs zlstack_*）

> 通用 Zig 标识符命名（类型/函数/常量/error）见跨仓基线 [docs/coding-conventions.md](../../../docs/coding-conventions.md)；本节只约束 C ABI 符号，ABI 的 snake_case 与宏大小写属于基线 §6 例外。

历史上 C 头曾声明 `zlstack_*` 前缀的运行时 API，但**没有任何 provider 导出这些符号**
（契约/实现断层，整改台账 F07）。P1 修复后的现行规范：

- **运行时 API 唯一真相源**是 provider 实际导出的 `zstack_*` 符号：
  - embedded provider：`../zlstack/src/abi/zstack_exports.zig`（libzlstack）
  - client provider：`../zlstack-sdk/src/client.zig`（libzlstack_sdk）
  - 两个 provider **二选一链接，不要同时链接**。
- 本仓头文件**只声明 `zstack_*` 前缀**的运行时入口；
  `zlstack_*` 门面别名属于 `zlstack-sdk/include/zlstack.h` 层，不属于本仓契约。
- `zlstack_*` 仅保留为 daemon↔zlcore 内部 hooks 契约符号，不是用户 API。
- ABI 元数据入口（`zl_abi_version` / `zl_capabilities` / `zl_capabilities_set_override`）
  是例外：由本仓静态库 `libzlstack_abi.a` 自身导出（root 为
  [metadata.zig](../../src/metadata.zig)，见 [build.zig](../../build.zig)）。
- 防回归门禁：`scripts/ci_gate.sh` stage 7 的 provider 符号矩阵检查
  （[tests/check_provider_matrix.py](../../tests/check_provider_matrix.py)）。

## 5. ABI 演进规则

四条不可违反的契约规则（[zstack_abi.h](../../include/zstack_abi.h) 头部）：

1. **字段顺序、padding、size 不可变** —— 所有跨语言结构为 `extern struct`，
   布局由 comptime `@sizeOf`/`@offsetOf` 断言与 C 端 `typedef char ..._size_check` 双端锁定。
2. **任何扩展必须 append** —— 新字段只能追加到末尾（或使用 reserved 区），
   绝不中间插入；SHM header 的新字段一律「append-only ABI」。
3. **枚举值永不复用** —— 错误码 `SUCCESS=0` 至 `DNS_NOT_CONFIGURED=-13`，`UNKNOWN=-99`
   为兜底且永久保留；deprecated 值继续占位（历史例：UDP ownership 消息 18/19 退役后，
   消息值 18 已被重新分配给 `shard_direct_attach`，19 保持空缺）。
4. **函数签名一旦发布不允许 break** —— 签名变化 = major bump（详见
   [lifecycle/abi-lifecycle.md](../lifecycle/abi-lifecycle.md)）。

版本策略（semver）：字段增删/重排/错误码重定义/签名修改 = MAJOR；
新增不影响旧符号的 API = MINOR；文档与内部重构 = PATCH。当前版本 `0.1.0`
（`src/metadata.zig`、`build.zig.zon`、C 头 `ZLSTACK_ABI_VERSION_*` 三处同步）。

## 6. Forbidden Types（禁止进入 ABI 的类型）

以下实现细节**严禁**出现在本契约（哪怕是 typedef），否则会导致 ABI 锁死
（清单见 [zstack_abi.h](../../include/zstack_abi.h) 底部 Forbidden 章节）：

- 引擎内部结构：`Worker` / `Scheduler` / `Dispatcher` / 各类 `Ring` /
  `PacketBuf` / `UMEM` / `TxBatcher` / `Shared*View` / 任何 shard 内部 struct；
- 任何 vtable / function pointer（`zstack_*` 函数指针 typedef 本身除外）；
- 任何 Zig 特定类型（comptime、error union、slice、optional）；
- 任何 `std.*` 类型别名、C++ 容器、`FILE*` / `pthread_t` / `sem_t` 等系统类型。

> 注：`shm_pool.zig` 中的 `ShmPool` 管理结构是 **Zig 侧实现辅助**（打开/映射/读写池），
> 其线上契约仅是各 `extern` 布局结构与几何常量；`LeaseTracker` 亦明确为
> 「进程内表，非 SHM 线格式」。

## 7. 线程与生命周期契约摘要

C 头中的 [Threading Model / Pointer Lifetime / Buffer Ownership / Error Handling]
四大政策章节（[zstack_abi.h](../../include/zstack_abi.h)）关键点：

- `zstack_engine_create/destroy`、poll 类：单线程调用；进程内仅 1 个 engine。
- `zstack_buf_release`：任何线程可调，但 per-handle **必须精确 1 次**，多次调用 = 内存损坏。
- 事件 `data` 指针生命周期到下次 poll 为止；长期保存须自行 memcpy。
- `WOULD_BLOCK` 不是真错误，调用方自行决定 spin/yield/retry；错误码永不自动重试。

完整逐函数说明见 [12 运行时 API 参考](12-runtime-api-reference.md)。

## 8. 相关页面

- 布局如何被双端机器验证：[06 布局防漂移与 CI 门禁](06-drift-protection.md)
- 如何被上游/下游消费：[07 消费方集成指南](07-integration.md)
- 稳定性分级与发布流程：[lifecycle/abi-lifecycle.md](../lifecycle/abi-lifecycle.md)
