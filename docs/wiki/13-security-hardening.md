# 13 · 安全加固与密钥保护

> 真相源：[src/tls_offload.zig](../../src/tls_offload.zig)（F10 密钥清零约定）、
> [src/lease.zig](../../src/lease.zig)（租约回收与 TOCTOU 修复）、
> [src/shm_pool.zig](../../src/shm_pool.zig)（崩溃一致性机制）、
> [src/ipc.zig](../../src/ipc.zig)（魔数校验与载荷长度校验）、
> [src/shm_control.zig](../../src/shm_control.zig)（控制环隔离魔数）。
> 本页汇总契约中与**安全正确性**相关的设计约束，供安全审计与代码审查时查表。

## 1. F10：TLS 密钥材料安全清零

### 1.1 威胁模型

`TlsCryptoInfo`（80 B，[05 §3.3](05-net-tls-offload.md#33-tlscryptoinfo--80-字节密钥注入结构)）
含**明文对称密钥材料**（`key[32]`、`iv[16]`、`salt[4]`）。威胁：

- **栈/堆残留**：结构体超出作用域后，内存中的密钥明文仍可被 core dump / 内存转储读取；
- **编译器优化**：编译器可能将「看似无后续读」的清零操作优化掉（dead store elimination）；
- **高寿命缓冲**：若密钥被复制到日志或高寿命缓冲，泄露窗口延长。

### 1.2 强制约定

| 约束 | 实现 | 违反后果 |
|------|------|----------|
| 密钥生命周期结束**必须**调用 `secureZero()` | `tls_offload.zig` `secureZero()` 使用 `volatile` 写 | 密钥残留可被内存转储读取 |
| `secureZero()` 只抹 `key`/`iv`/`salt`，不动元数据 | volatile 指针逐字段清零 | 元数据（cipher_type 等）被破坏影响后续逻辑 |
| 该结构**不得**写日志、持久化或复制到高寿命缓冲 | 代码审查 + F10 标注 | 密钥泄露窗口扩大 |
| 编译器不可优化掉清零 | `volatile [N]u8` 指针赋值 | dead store elimination 导致清零被移除 |

### 1.3 调用时机

`secureZero()` 必须在以下场景调用：

```text
连接关闭          ──→ secureZero()
TLS 重协商        ──→ secureZero()（旧密钥）
硬件卸载降级回软件  ──→ secureZero()（硬件密钥）
进程退出/异常终止  ──→ secureZero()（最佳努力，不保证到达）
```

> 注：进程被 `kill -9` 或段错误终止时无法保证 `secureZero()` 被调用。
> 此场景的密钥残留风险由操作系统 core dump 策略（`ulimit -c 0`）兜底，
> 不在 ABI 契约管辖范围内。

### 1.4 密码套件安全特性

| 套件 | 值 | 安全特性 | 参考标准 |
|------|----|----------|----------|
| AES-GCM-128 | 1 | AEAD 认证加密 | RFC 5116 |
| AES-GCM-256 | 2 | 强密钥 AEAD | RFC 5116 |
| ChaCha20-Poly1305 | 3 | 软件友好 AEAD | RFC 8439 |
| SM4-GCM | 4 | 国密对称 AEAD | GB/T 38636-2020 |
| ML-KEM768+X25519 | 5 | 后量子混合 KEM，记录层仍用 AES-128-GCM | NIST FIPS 203 |

## 2. 魔数校验与跨协议隔离（F7）

### 2.1 四类魔数命名空间

跨协议误投递/脏数据会被 `isValid()` 立即拒绝而非静默误解析
（[04 §0](04-control-plane.md#0-魔数命名空间f7)）：

| 魔数 | ASCII | 所在结构 | 校验方式 |
|------|-------|----------|----------|
| `0x5A4C5350` | "ZLSP" | `ShmPoolHeader` | opener 附着时校验 |
| `0x5A4C5354` | "ZLST" | `IpcHeader`（UDS 根魔数） | zlstack/zlcore **硬编码字面量**跨仓校验 |
| `0x5A4C5343` | "ZLSC" | `AppControlShm.magic` | 控制环初始化/附着校验 |
| `0x5A4C4D47` | "ZLMG" | `MgmtHeader`（管理/遥测协议） | `isValid()` 校验魔数 + 版本 |

### 2.2 安全保证

- **跨仓魔数不可单方改动**："ZLST" 被 `zlstack/io.zig` 与 `zlcore/ipc.zig` 以
  硬编码字面量校验，单方改值即断链。改动需跨仓同步
  （[09 §6](09-versioning-migration.md#6-迁移操作清单)）。
- **脏数据免疫**：旧版未写魔数/损坏的 SHM 区域在解析前被拒绝，不会误解析为有效报文。
- **版本隔离**：`MgmtHeader.isValid()` 同时校验魔数与 `version`，跨版本脏数据被双重拦截。

## 3. IPC 载荷长度校验（fail-closed）

### 3.1 expectedRequestLen 协议

daemon 侧对每种 IPC 消息类型做 fail-closed 长度校验：

```text
App ──→ Daemon: IpcHeader{magic, msg_type, reserved, len} + payload[len]
Daemon: expectedRequestLen(msg_type) == len ? accept : reject
```

- 每种 `IpcMsgType`（1-15）有**精确的期望载荷长度**；
- 长度不匹配 → 拒绝处理（fail-closed），不降级为「尽力解析」；
- `MAX_IPC_RECORD_BYTES = 4096`：单条控制记录上限（含 `AcceptBatchResp` v2 2504 B），超长报文直接拒绝。

### 3.2 fd 传递安全

- `SCM_RIGHTS` 传递的 fd（eventfd / UMEM memfd）**不在字节载荷内计数**，
  无法通过伪造 `len` 字段越界读取 fd；
- `ACCEPT_BATCH_MAX = 64`：单次 accept 最多 64 连接 × 2 eventfd = 128 fd，
  低于单条 cmsg ~253 fd 上限，不会溢出内核 `SCM_RIGHTS` 缓冲。

## 4. 租约安全与 TOCTOU 修复

### 4.1 LeaseId 内嵌 generation（ABA 免疫）

[03 §7.1](03-shm-contract.md#71-leaseid--64-位全局租约-id)：`LeaseId` 高 16 位
为 generation，槽位每次借出自增。归还时校验 generation 一致，消灭槽位复用后
误消费新租约的 ABA 攻击。

### 4.2 分片锁内完成 TOCTOU 修复（P2）

- **修复前**：状态检查（`markBorrowed`）与 entry 写入分两步，存在
  Time-Of-Check-To-Time-Of-Use 竞争窗口；
- **修复后**：状态检查与 entry 写入在**同一把分片锁**内完成（`SlotMutex`）；
- `SlotMutex` 强制独占一整条 64 B 缓存行（comptime 断言 `@sizeOf == 64`），
  防相邻分片锁 false sharing。

### 4.3 进程死亡租约回收

- `reclaimOrphansByPid(pid)`：进程崩溃后回收其持有的所有未归还租约；
- `findTimedOutLeases(timeout_ns)`：超时租约枚举，用于熔断长时间未归还的借用；
- 回收后的槽位重新进入可用池，不会永久泄漏。

## 5. 崩溃恢复安全

### 5.1 持锁死亡检测与破锁

| 机制 | 源码 | 安全保证 |
|------|------|----------|
| `alloc_lock_holder` 编码 pid | `shm_pool.zig` `encodeLockHolder()` | 分配锁卡死时可定位持锁者 |
| `processIsAlive(pid)` | `kill(pid, 0)` 探测 | 确认持锁进程已死后才破锁 |
| `breakStuckPoolLocks()` | `shm_pool.zig` | 仅当持锁者已死才强制破锁，防误破活进程锁 |
| `breakStuckShardLocks()` | `shm_pool.zig` | 无条件清零（supervisor 兜底场景） |

### 5.2 批量 claim 崩溃定稿

- `tx_batch_claimant` / `close_batch_claimant`：批量推环前登记 pid；
- 持有者中途崩溃 → 任意观察者检测到 claimant 已死 →
  `repairTxBatchClaimant()` / `repairCloseBatchClaimant()` 裁剪 write_index 定稿；
- 定稿后消费端可安全消费已发布的槽，不会冻结。

### 5.3 App 崩溃借出块回收

- App 被 `kill -9` / SIGSEGV → 持有的 UMEM 借出 chunk 无法走正常 completion 归还；
- Cascade Reaper 调用 `resetLendPool()` 整池重建空闲栈、复位 `free_count`；
- **必须在 app 停止访问池之后调用**（由 daemon 确认 app fd 已关闭或进程已死）。

### 5.4 双重归还防护

[03 §3.2](03-shm-contract.md#32-双重归还防护p2-abi-2026-10-t11)：借出路径 O(1) 拒绝
两类重复归还：
1. `free_count` 已满仍归还 → 拒绝并告警；
2. 栈顶即待归还块 → 幂等丢弃（再入栈会形成自环节点，pop 后无限循环）。

## 6. SHM 布局指纹与版本守卫

### 6.1 layout_hash 防护链

```text
daemon (creator)                           app (opener)
  computeLayoutHash() → layout_hash          |
  写入 ShmPoolHeader                        |
  ── hugepage_path 经 IPC 下发 ──→           open + mmap
                                             校验 magic == "ZLSP"
                                             检查 layout_hash
                                               ├─ 匹配 → 正常映射
                                               └─ 不匹配（含 0） → 拒绝映射
```

- 指纹折叠 `POOL_LAYOUT_VERSION`、全部几何常量、11 个关键类型的
  size/align 及每个字段 offset（F4 全量折叠）；
- 上述判断适用于 ABI `ShmPool` opener；`zlcore` 的 IPC 注册映射路径已改为调用
  `ShmPool.validateMappedPool`，与 opener 使用同一 fail-closed 校验。部署时仍须
  同批升级并重建池（见 09 §3）。
- Shard-Direct region 使用独立布局版本与 `layout_hash`：daemon 在 `shard_direct_attach`
  响应中返回几何/偏移/hash，客户端 mmap 后调用 `validateHeader` 并逐项比对响应，
  不匹配即卸载关闭（fail-closed）；region 创建受 `MAX_LANES=64` 与 region 尺寸上限
  （daemon 侧 64 MiB）约束。

### 6.2 能力位协商安全

- 旧版 daemon/app 对未知能力位**必须忽略**（append-only 协商纪律）；
- `NEG_CAP_DYNAMIC_RING` 与 `SHM_CAP_DYNAMIC_RING` 同一数值来源，
  经 `RegisterAppResp.negotiated_capabilities` 交换；
- `NEG_CAP_SHARD_DIRECT`（bit35）必须由 `requested_abi_version >= 5` 请求；
  未回置该位时新客户端不得发送 `shard_direct_attach`，当前 zlcore/zlstack 则直接
  拒绝注册/初始化（旧数据面已移除）；
- 未知位被忽略保证旧应用对新 daemon 安全（前向兼容）。

## 7. 依赖边界审计

ABI 层**零反向依赖**是安全基石：

| 审计规则 | 实现 | 违反后果 |
|----------|------|----------|
| `src/` 禁止 `@import("zlstack"\|"zlcore"\|"zlink"\|"zlquic"\|"zlwebserver")` | ci_gate.sh stage 4 | ABI 层无法独立编译裁决 |
| 头文件自洽编译 | ci_gate.sh stage 6（`-Wall -Wextra -Werror`） | 消费方 C 编译期失败 |
| provider 符号矩阵 | ci_gate.sh stage 7（`check_provider_matrix.py`） | 运行时符号缺失/冲突 |

## 8. 安全审查检查清单

修改契约时的安全审查要点（与 [06 §7](06-drift-protection.md#7-修改契约时的检查清单)配合使用）：

- [ ] 新增结构含敏感数据（密钥/令牌）→ 标注 F10 约定，实现 `secureZero()`；
- [ ] 新增 IPC 消息类型 → 更新 `expectedRequestLen` + 载荷长度 fail-closed 校验；
- [ ] 新增 SHM 区域/字段 → 评估对 `layout_hash` 影响，bump `POOL_LAYOUT_VERSION`；
- [ ] 新增魔数/常量 → 更新 oracle 常量表 + 探针 + C 头宏；
- [ ] 新增无锁数据结构 → 评估 ABA / TOCTOU / false sharing 风险；
- [ ] 新增崩溃恢复路径 → 确保只在进程已死后操作，防误破活进程锁；
- [ ] 新增跨仓魔数改动 → 同步 `../zlstack`、`../zlcore` 硬编码字面量校验；
- [ ] 新增能力位 → 确保 append-only（旧版忽略未知位）。

## 9. 相关页面

- TLS 卸载契约详情：[05 §3](05-net-tls-offload.md#3-inline-tls-硬件卸载tls_offload)
- 崩溃一致性机制汇总：[03 §6](03-shm-contract.md#6-崩溃一致性机制汇总)
- 租约系统详情：[03 §7](03-shm-contract.md#7-租约-lease)
- 布局指纹与版本守卫：[09 §3](09-versioning-migration.md#3-shm-池布局版本与-layout_hash-迁移)
- CI 门禁与依赖审计：[06 §4](06-drift-protection.md#4-l4a本地-fail-closed-门禁scriptsci_gatesh)
