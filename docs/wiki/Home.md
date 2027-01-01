# zlstack-abi Wiki 首页

> 状态：CURRENT（2026-12-30 源码核查）。`src/` 32 个 `.zig`、8,854 行；顶层测试 169 项命名
> + 1 项匿名（静态声明数；另有 `tests/drift_check.zig` 1 项）；本 Wiki 15 页。
> 本次核查运行 `zig build test-abi-c`，实测 `ABI_C_PROBE_PASS checks=258 pointer_bits=64`。

**zlstack-abi** 是 Z-Link-Net 用户态网络栈的 **v1 ABI 契约层**，
为 `zlstackd` 守护进程、门面层 `zlcore`（`zlwebserver` 经它间接使用）
与多语言 SDK（C/C++、Go、Rust、Envoy Filter）定义与语言无关的交互契约。`zlquic` 不依赖本仓。

关键事实（2026-12）：

- **合约常量单一真相源**：`contract/zlstack-contract.json` 是权威清单，
  `tools/contract/generate.py` 生成 7 个产物：`src/contract_generated.zig`、
  `include/zstack_abi_contract.h`、`contract/generated/contract-tables.md`，以及
  zlstack-sdk 下 Python / Node.js / Rust / Go 四个绑定的常量文件；
  `generate.py --check` 在 CI 首阶段校验生成物是否落后于清单。
- **SHM 池布局版本**：`POOL_LAYOUT_VERSION = 7`（取自合约 `versions.pool_layout`）。
- **Shard-Direct 独立 region**：`src/shard_direct_shm.zig` 定义 `ZLSD` region（布局版本 `1`）；
  IPC 消息 `shard_direct_attach = 18`、能力位 `bit35`、注册请求 `requested_abi_version = 5`；
  与 App 池布局 v7 相互独立（不改池 `layout_hash`）。C 头目前仅生成相关常量宏，结构布局由
  `abi_layout_probe.c` 的独立 C11 视图与 Zig 双端校验。
- **accept 环已统一**：旧池内 accept ring 删除，accept 全部经 `AppControlShm` 控制环
  （`accept_from_shm_ring` 观测字段保留为 0）。
- 多语言绑定常量由清单生成，避免各语言手抄。

---

## 📖 核心能力一览

| 能力 | 说明 | Wiki 页面 |
|------|------|-----------|
| 零拷贝共享内存契约 | 定长槽位 UMEM 缓冲池、SPSC 无锁环形队列与租约生命周期；Shard-Direct 独立 region | [03 共享内存契约](03-shm-contract.md) |
| 紧凑事件与句柄系统 | 64 位编码套接字句柄、高效紧凑事件收割结构 | [02 核心类型](02-core-types.md) |
| 跨语言 C ABI 支持 | 标准 C 头文件；提供 C/C++/Rust/Go/Python 绑定 | [07 集成指南](07-integration.md) |
| 控制面 UDS 协议 | 注册/协商/绑定/连接 IPC 消息报文格式 | [04 控制面协议](04-control-plane.md) |
| 双栈网络元数据 | IPv4/IPv6 统一地址表示，零内存分配转换 | [05 网络与卸载](05-net-tls-offload.md) |
| Inline TLS 卸载 | 硬件线速 TLS 加解密契约（含国密 SM4-GCM、后量子 ML-KEM） | [05 §3](05-net-tls-offload.md#3-inline-tls-硬件卸载tls_offload) |
| 布局防漂移体系 | 四层防线 + 八 stage CI 门禁，编译期到运行时逐层校验锁定 | [06 防漂移](06-drift-protection.md) |
| 合约单一真相源 | `contract/zlstack-contract.json` 生成 Zig/C/4 语言绑定常量，`--check` 防漂移 | [06 §4](06-drift-protection.md) |
| 崩溃一致性 | 持锁死亡/批量 claim 崩溃/借出泄漏的自动回收机制 | [03 §6](03-shm-contract.md#6-崩溃一致性机制汇总) |

---

## 🗺️ Wiki 页面索引

| # | 页面 | 内容 | 主要源码 |
|---|------|------|----------|
| 01 | [架构与设计原则](01-architecture.md) | 契约分层、单一真相源纪律、符号命名规范、禁止类型 | `src/lib.zig` |
| 02 | [核心类型契约](02-core-types.md) | Handle / Error / Event / Config / Capability 布局与编码 | `src/handle.zig` 等 |
| 03 | [共享内存契约](03-shm-contract.md) | SHM 池布局（v7）、环、UMEM 借出、生命周期控制环、租约、Shard-Direct region | `src/shm_pool.zig`、`src/shard_direct_shm.zig` 等 |
| 04 | [控制面协议](04-control-plane.md) | IPC/UDS 消息协议（1..18）、能力协商、管理/遥测协议、魔数命名空间 | `src/ipc.zig`、`src/mgmt_proto.zig` |
| 05 | [网络地址与硬件卸载](05-net-tls-offload.md) | 双栈 SocketAddr、PacketDesc、Inline TLS 卸载契约 | `src/net_addr.zig` 等 |
| 06 | [布局防漂移与 CI 门禁](06-drift-protection.md) | layout oracle、drift check、ci_gate.sh 八层门禁 | `src/c_layout_oracle.zig`、`tests/` |
| 07 | [消费方集成指南](07-integration.md) | Zig 模块导入、C 静态库链接、provider 符号供给、Go/Rust FFI | `build.zig`、`include/` |
| 08 | [术语表与 FAQ](08-glossary-faq.md) | 术语定义、常见维护问题 | 全部 |
| 09 | [版本演进与迁移指南](09-versioning-migration.md) | 三套版本轴、semver 判定、layout_hash/控制环 v1→v2 迁移 | `shm_pool.zig`、C 头 |
| 10 | [性能与并发约束参考](10-performance-concurrency.md) | 缓存行隔离、环容量/2 的幂、无锁语义、批量上限 | `shm_pool.zig`、`lease.zig` |
| 11 | [测试与验证指南](11-testing-verification.md) | 构建目标、C↔Zig 探针、负向夹具、provider 矩阵、八 stage 门禁 | `build.zig`、`tests/`、`scripts/ci_gate.sh` |
| 12 | [运行时 API 参考](12-runtime-api-reference.md) | 42 个 `zstack_*` 运行时 + 3 个 `zl_*` 元数据逐函数签名/provider/线程模型 | `include/zstack_abi.h` |
| 13 | [安全加固与密钥保护](13-security-hardening.md) | F10 密钥清零、崩溃恢复安全、密钥生命周期、敏感数据防护 | `src/tls_offload.zig`、`src/lease.zig` |
| 14 | [故障排查与运维手册](14-troubleshooting.md) | 常见故障诊断、链接错误排查、SHM 启动失败、性能退化定位 | 全部 |

---

## 🧭 按角色的阅读路径

| 你是…… | 建议顺序 |
|---------|-----------|
| **新人 / 初次接触** | [01 架构](01-architecture.md) → [02 核心类型](02-core-types.md) → [03 共享内存](03-shm-contract.md) → [08 术语与 FAQ](08-glossary-faq.md) |
| **C/SDK 集成方** | [02 核心类型](02-core-types.md) → [12 运行时 API 参考](12-runtime-api-reference.md) → [07 集成指南](07-integration.md) → [05 网络卸载](05-net-tls-offload.md) → [11 测试与验证](11-testing-verification.md) |
| **daemon/app 数据面开发** | [03 共享内存](03-shm-contract.md) → [04 控制面](04-control-plane.md) → [10 性能与并发](10-performance-concurrency.md) |
| **应用开发者（收发调用）** | [12 运行时 API 参考](12-runtime-api-reference.md) → [03 §9 报文生命周期](03-shm-contract.md) → [02 核心类型](02-core-types.md) |
| **契约维护 / 修改 ABI** | [01 架构·演进规则](01-architecture.md) → [06 防漂移](06-drift-protection.md) → [09 版本迁移](09-versioning-migration.md) → [11 测试与验证](11-testing-verification.md) |
| **安全审计** | [13 安全加固](13-security-hardening.md) → [05 §3 TLS 卸载](05-net-tls-offload.md) → [03 §6 崩溃一致性](03-shm-contract.md#6-崩溃一致性机制汇总) |
| **运维/SRE** | [14 故障排查](14-troubleshooting.md) → [11 测试与验证](11-testing-verification.md) → [06 CI 门禁](06-drift-protection.md) |

---

## 📐 契约速查（布局摘要）

| 类型 | 大小 | 源码 | C 符号 |
|------|------|------|--------|
| `Handle` | 8 B (u64) | [handle.zig](../../src/handle.zig) | `zlstack_handle_t` |
| `Error` | 4 B (`enum(c_int)`) | [error.zig](../../src/error.zig) | `zlstack_error_t` + `ZLSTACK_*` 宏 |
| `Event` | 64 B | [event.zig](../../src/event.zig) | `zlstack_event_t` |
| `Config` | 56 B | [config.zig](../../src/config.zig) | `zlstack_config_t` |
| `ShmDescriptor` | 24 B | [ipc.zig](../../src/ipc.zig) | `zlstack_shm_desc_t` |
| `ZlstackBuf` | 32 B | [lease.zig](../../src/lease.zig) | `zlstack_buf_t` |
| `SocketAddr` | 32 B | [net_addr.zig](../../src/net_addr.zig) | `zlstack_socket_addr_t` |
| `PacketDesc` | 8 B | [backend_desc.zig](../../src/backend_desc.zig) | `zlstack_packet_desc_t` |
| `TlsCryptoInfo` | 80 B | [tls_offload.zig](../../src/tls_offload.zig) | `zlstack_tls_crypto_info_t` |
| `AppAcceptEntry` | 128 B | [shm_control.zig](../../src/shm_control.zig) | `zlstack_app_accept_entry_t` |
| `AppCloseEntry` | 32 B | [shm_control.zig](../../src/shm_control.zig) | `zlstack_app_close_entry_t` |
| `IpcHeader` | 8 B | [ipc.zig](../../src/ipc.zig) | `zstack_ipc_header_t` |
| `ShardDirectAttachReq` | 16 B | [ipc.zig](../../src/ipc.zig) | 无 C typedef（probe 独立 C11 视图锁定） |
| `ShardDirectAttachResp` | 64 B | [ipc.zig](../../src/ipc.zig) | 无 C typedef（probe 独立 C11 视图锁定） |
| `ShardDirectSubmitDesc` | 64 B | [shard_direct_shm.zig](../../src/shard_direct_shm.zig) | 无 C typedef（probe 独立 C11 视图锁定） |
| `ShardDirectLaneControl` | 256 B | [shard_direct_shm.zig](../../src/shard_direct_shm.zig) | 无 C typedef（probe 独立 C11 视图锁定） |
| `ShardDirectRegionHeader` | 128 B | [shard_direct_shm.zig](../../src/shard_direct_shm.zig) | 无 C typedef（probe 独立 C11 视图锁定） |

---

## 🔗 快速入口

- **完整文档索引**：[INDEX.md](../INDEX.md)
- **仓库 README**：[README.md](../../README.md)
- **C 头文件**：[zstack_abi.h](../../include/zstack_abi.h)
- **构建脚本**：[build.zig](../../build.zig)
- **CI 门禁**：[ci_gate.sh](../../scripts/ci_gate.sh)
- **生命周期文档**：[abi-lifecycle.md](../lifecycle/abi-lifecycle.md)、[build-matrix.md](../lifecycle/build-matrix.md)
