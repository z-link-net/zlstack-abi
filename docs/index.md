# zlstack-abi Repo Wiki

> 架构图：[archify/zlstack-abi-architecture.html](archify/zlstack-abi-architecture.html)

> 本 Wiki 基于当前源码逐文件调研生成（Zig 0.16.0，`zig build test` 全量通过，
> C↔Zig 布局探针 `ABI_C_PROBE_PASS checks=258` 核对；2026-12-30）。
> 所有布局/常量事实均可在文中链接的源码位置与测试中得到验证。

zlstack-abi 是 Z-Link-Net 用户态网络栈的 **v1 ABI 契约层**：为 `zlstackd` 守护进程、
门面层 `zlcore`（`zlwebserver` 经它间接使用）与多语言 SDK（C/C++、Go、Rust、Envoy）
定义稳定、语言无关的类型布局、共享内存结构与控制面协议。`zlquic` 不依赖本仓。

> 🏠 **Wiki 首页**：[Home.md](wiki/Home.md)

## Wiki 页面

| # | 页面 | 内容 | 主要源码 |
|---|------|------|----------|
| 01 | [架构与设计原则](wiki/01-architecture.md) | 契约分层、单一真相源纪律、符号命名规范、禁止类型 | `src/lib.zig` |
| 02 | [核心类型契约](wiki/02-core-types.md) | Handle / Error / Event / Config / Capability 布局与编码 | `src/handle.zig` 等 |
| 03 | [共享内存契约](wiki/03-shm-contract.md) | SHM 池布局（v7）、环、UMEM 借出、生命周期控制环、租约、Shard-Direct 独立 region | `src/shm_pool.zig`、`src/shard_direct_shm.zig` 等 |
| 04 | [控制面协议](wiki/04-control-plane.md) | IPC/UDS 消息协议（1..18 含 Shard-Direct attach）、能力协商、管理/遥测协议、魔数命名空间 | `src/ipc.zig`、`src/mgmt_proto.zig` |
| 05 | [网络地址与硬件卸载](wiki/05-net-tls-offload.md) | 双栈 SocketAddr、PacketDesc、Inline TLS 卸载契约 | `src/net_addr.zig` 等 |
| 06 | [布局防漂移与 CI 门禁](wiki/06-drift-protection.md) | layout oracle、drift check、ci_gate.sh 八层门禁 | `src/c_layout_oracle.zig`、`tests/` |
| 07 | [消费方集成指南](wiki/07-integration.md) | Zig 模块导入、C 静态库链接、provider 符号供给、Go/Rust FFI | `build.zig`、`include/` |
| 08 | [术语表与 FAQ](wiki/08-glossary-faq.md) | 术语定义、常见维护问题 | 全部 |
| 09 | [版本演进与迁移指南](wiki/09-versioning-migration.md) | 三套版本轴、semver 判定、layout_hash/控制环 v1→v2 迁移 | `shm_pool.zig`、C 头 |
| 10 | [性能与并发约束参考](wiki/10-performance-concurrency.md) | 缓存行隔离、环容量/2 的幂、无锁语义、批量上限 | `shm_pool.zig`、`lease.zig` |
| 11 | [测试与验证指南](wiki/11-testing-verification.md) | 构建目标、C↔Zig 探针、负向夹具、provider 矩阵、八 stage 门禁、结果判读 | `build.zig`、`tests/`、`scripts/ci_gate.sh` |
| 12 | [运行时 API 参考](wiki/12-runtime-api-reference.md) | 31 个 `zstack_*` 运行时 + 3 个 `zl_*` 元数据逐函数签名/provider/线程模型 | `include/zstack_abi.h` |
| 13 | [安全加固与密钥保护](wiki/13-security-hardening.md) | F10 密钥清零、崩溃恢复安全、租约 TOCTOU 修复、魔数隔离、依赖边界审计 | `src/tls_offload.zig`、`src/lease.zig` |
| 14 | [故障排查与运维手册](wiki/14-troubleshooting.md) | 构建编译故障、链接错误排查、SHM 启动失败、运行时故障、崩溃恢复、CI 门禁故障 | 全部 |

## 按角色的阅读路径

| 你是…… | 建议顺序 |
|---------|-----------|
| **新人 / 初次接触** | [Wiki 首页](wiki/Home.md) → [01 架构](wiki/01-architecture.md) → [02 核心类型](wiki/02-core-types.md) → [03 共享内存](wiki/03-shm-contract.md) → [08 术语与 FAQ](wiki/08-glossary-faq.md) |
| **C/SDK 集成方** | [02 核心类型](wiki/02-core-types.md) → [12 运行时 API 参考](wiki/12-runtime-api-reference.md) → [07 集成指南](wiki/07-integration.md) → [05 网络卸载](wiki/05-net-tls-offload.md) → [11 测试与验证](wiki/11-testing-verification.md) |
| **daemon/app 数据面开发** | [03 共享内存](wiki/03-shm-contract.md) → [04 控制面](wiki/04-control-plane.md) → [10 性能与并发](wiki/10-performance-concurrency.md) |
| **应用开发者（收发调用）** | [12 运行时 API 参考](wiki/12-runtime-api-reference.md) → [03 §9 报文生命周期](wiki/03-shm-contract.md) → [02 核心类型](wiki/02-core-types.md) |
| **契约维护 / 修改 ABI** | [01 架构·演进规则](wiki/01-architecture.md) → [06 防漂移](wiki/06-drift-protection.md) → [09 版本迁移](wiki/09-versioning-migration.md) → [11 测试与验证](wiki/11-testing-verification.md) |
| **安全审计** | [13 安全加固](wiki/13-security-hardening.md) → [05 §3 TLS 卸载](wiki/05-net-tls-offload.md) → [03 §6 崩溃一致性](wiki/03-shm-contract.md) |
| **运维 / SRE** | [14 故障排查](wiki/14-troubleshooting.md) → [11 测试与验证](wiki/11-testing-verification.md) → [06 CI 门禁](wiki/06-drift-protection.md) |

## 仓库既有文档（保留）

- [lifecycle/abi-lifecycle.md](lifecycle/abi-lifecycle.md)：稳定性等级与版本策略
- [lifecycle/build-matrix.md](lifecycle/build-matrix.md)：CI 构建矩阵

> 旧编号文档（`01_guide` / `02_architecture` / `03_api` 中英 6 篇）已移除：其内容与 Wiki 主题重合且部分事实已漂移，统一以本 Wiki 为唯一事实来源。

## 契约速查（布局摘要）

| 类型 | 大小 | 源码 | C 符号 |
|------|------|------|--------|
| `Handle` | 8 B (u64) | [handle.zig](../src/handle.zig) | `zlstack_handle_t` |
| `Error` | 4 B (`enum(c_int)`) | [error.zig](../src/error.zig) | `zlstack_error_t` + `ZLSTACK_*` 宏 |
| `Event` | 64 B | [event.zig](../src/event.zig) | `zlstack_event_t` |
| `Config` | 56 B | [config.zig](../src/config.zig) | `zlstack_config_t` |
| `ShmDescriptor` | 24 B | [ipc.zig](../src/ipc.zig) | `zlstack_shm_desc_t` |
| `ZlstackBuf` | 32 B | [lease.zig](../src/lease.zig) | `zlstack_buf_t` |
| `SocketAddr` | 32 B | [net_addr.zig](../src/net_addr.zig) | `zlstack_socket_addr_t` |
| `PacketDesc` | 8 B | [backend_desc.zig](../src/backend_desc.zig) | `zlstack_packet_desc_t` |
| `TlsCryptoInfo` | 80 B | [tls_offload.zig](../src/tls_offload.zig) | `zlstack_tls_crypto_info_t` |
| `AppAcceptEntry` | 128 B | [shm_control.zig](../src/shm_control.zig) | `zlstack_app_accept_entry_t` |
| `AppCloseEntry` | 32 B | [shm_control.zig](../src/shm_control.zig) | `zlstack_app_close_entry_t` |
| `IpcHeader` | 8 B | [ipc.zig](../src/ipc.zig) | `zstack_ipc_header_t` |
| `ShardDirectAttachReq` | 16 B | [ipc.zig](../src/ipc.zig) | 无 C typedef（probe 独立 C11 视图锁定） |
| `ShardDirectAttachResp` | 64 B | [ipc.zig](../src/ipc.zig) | 无 C typedef（probe 独立 C11 视图锁定） |
| `ShardDirectSubmitDesc` | 64 B | [shard_direct_shm.zig](../src/shard_direct_shm.zig) | 无 C typedef（probe 独立 C11 视图锁定） |
| `ShardDirectLaneControl` | 256 B | [shard_direct_shm.zig](../src/shard_direct_shm.zig) | 无 C typedef（probe 独立 C11 视图锁定） |
| `ShardDirectRegionHeader` | 128 B | [shard_direct_shm.zig](../src/shard_direct_shm.zig) | 无 C typedef（probe 独立 C11 视图锁定） |

管理/遥测协议结构（`mgmt_proto.zig`）为 **Zig↔Zig 内部契约**，不在 C 头中声明，
不参与 C↔Zig 布局 oracle（详见 [04 控制面协议](wiki/04-control-plane.md)）。
