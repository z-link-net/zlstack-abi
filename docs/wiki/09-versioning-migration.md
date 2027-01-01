# 09 · 版本演进与迁移指南

> 真相源：[include/zstack_abi.h](../../include/zstack_abi.h)（ABI Versioning Policy 章节、
> 契约规则头部）、[src/shm_pool.zig](../../src/shm_pool.zig)（`POOL_LAYOUT_VERSION`、
> `computeLayoutHash()`）、
> [src/shm_control.zig](../../src/shm_control.zig)（`SHM_ABI_VERSION_1/2`）、
> [src/metadata.zig](../../src/metadata.zig)（semver 入口）。
> 稳定性分级流程见 [lifecycle/abi-lifecycle.md](../lifecycle/abi-lifecycle.md)。

本页给出「改了契约之后，谁会受影响、要不要同步重建、如何兼容旧二进制」的操作性指引，
与 [06 布局防漂移](06-drift-protection.md)（机制层）互补：06 讲**怎么被机器拦住**，
本页讲**版本号该不该动、动了怎么迁移**。

## 1. 彼此独立的版本轴

契约里同时存在多条**互不等价**的版本轴，改任何一条前必须先确认动的是哪一轴：

| 版本轴 | 当前位置 | 语义 | 何时 bump |
|--------|----------|------|-----------|
| **ABI semver** | `0.1.0`（三处同步：`metadata.zig`、`build.zig.zon`、C 头 `ZLSTACK_ABI_VERSION_*`） | 面向 C/SDK 用户的**符号契约**稳定性 | 见 §2 规则表 |
| **SHM 池布局版本** | `POOL_LAYOUT_VERSION = 7`（`shm_pool_types.zig`，取自合约 `versions.pool_layout`） | daemon↔app **共享内存二进制布局**兼容性 | 任何影响池布局的字段/常量/对齐改动 |
| **Shard-Direct region 布局版本** | `shard_direct_layout_version = 1`（`shard_direct_shm.LAYOUT_VERSION`，取自合约 `defaults`） | 独立 `ZLSD` region 的 header/lane/desc 布局与 `layout_hash` | 任何影响 `ShardDirectRegionHeader`/`LaneControl`/`SubmitDesc`/几何的改动 |
| **控制环 ABI 版本** | `SHM_ABI_VERSION_1`（固定 32768）/ `SHM_ABI_VERSION_2`（动态 65536/131072）（`shm_control.zig`） | `AppControlShm` accept/close 环的**容量寻址模式** | 需要动态环容量时按能力位协商，非破坏式 |
| **IPC 注册请求版本** | `requested_abi_version = 5`（`ABI_VERSION_REQUEST_SHARD_DIRECT`） | `register_app` 能力门控轴（`3`=PeerAddr v2、`4`=per-worker RX efd、`5`=Shard-Direct） | 新注册期能力协商；只增不改 |

> 关键区分：**ABI semver 不变不代表 SHM 布局可随意改**。两个进程即使链接同一
> `zstack_abi.h`，只要 `ShmPoolHeader` 布局不同就会静默错位——这正是
> `POOL_LAYOUT_VERSION` + `layout_hash` 独立管辖的原因（见 §3）。

## 2. ABI semver 判定表（C 头 ABI Versioning Policy）

| 变更类型 | 版本段 | 是否破坏二进制兼容 |
|----------|--------|--------------------|
| 字段添加 / 重排 / 删除（非 reserved 区） | **MAJOR** | 是 |
| 错误码重定义（改已有值） | **MAJOR** | 是 |
| 函数签名修改（参数/返回类型） | **MAJOR** | 是 |
| 新增不影响旧符号的 API | **MINOR**（v1.1） | 否 |
| 文档 / 内部重构 | **PATCH**（v1.0.1） | 否 |

演进四规则（append-only 纪律，[01 §5](01-architecture.md#5-abi-演进规则)）在版本判定中的落地：

- **只用 reserved 区或尾部追加字段** → 可保持 MINOR/PATCH（旧字段 offset 不变，
  布局探针与 `layout_hash` 需同步更新常量表，但 semver 不必跳 MAJOR）；
- **枚举值只增不改不复用** → 错误码/事件类型/IPC 消息类型/MgmtHeader 的 `MsgType`
  皆如此（`-99`、`reset=8`、`set_tls_crypto=15`、`0x05xx` 段追加均不触发 MAJOR）；
- 一旦动了既有字段的顺序/大小或删除 → 必须 MAJOR，且需 daemon、app、SDK 全链路同批发布。

## 3. SHM 池布局版本与 layout_hash 迁移

当前 `POOL_LAYOUT_VERSION = 7`（合约 `contract/zlstack-contract.json` 的 `versions.pool_layout`，
`shm_pool_types.zig` 直接取该值）。v1 → v5 期间的布局断点包括：删除池内 accept ring
（accept 统一迁入 `AppControlShm`）、移除 `LEGACY_HEADER_SIZE = 3712` 旧头部常量。
因此「pool layout = 1」的旧描述与当前源码不符。

v5 → v6 断点（动态子环表，消除固定 4 sub-ring 共享数组）：`ShmPoolHeader` 中
`rx_sub_rings[4]` / `udp_rx_sub_rings[4]` 两个固定数组被删除，替换为 `shard_count`
及独立 SHM region 中的动态表；`ShmPoolHeader` 大小由 4224B 收缩到 2240B，
`udp_rx_ring` 按 `shard_count × DEFAULT_UDP_SUB_RING_CAPACITY` 分配；布局指纹改为
`computeLayoutHashForShards(shard_count)`（默认 4 shard 兼容入口仍为 `computeLayoutHash()`）。
daemon 按 `nextPowerOfTwo(max(app_shard_count, min(worker_count, MAX_SHM_SHARDS)))`
创建池，zlcore/zlwebserver 从映射头读取实际 `shard_count` 并建立每 worker 专属消费映射。
旧 v5 池必须在停机排空后删除并由新版本重建。

v6 → v7 断点（wake_hint 拆行，append-only）：`ShmPoolHeader` 既有字段 offset 全部不变，
末尾 `_hdr_pad`（offset 2184..2240）之后追加 `app_sleep_slots[17]`（每项 64B 独占 cacheline：
0..15 对应 app worker，16 为 legacy 无 worker_id 的全局槽），`ShmPoolHeader` 大小由
2240B 增至 3328B。`markAppSleeping/clearAppSleeping` 改为只对自身槽位
`store(.seq_cst)`，不再对共享 `flags` 做 per-worker 位 fetchOr/fetchAnd，也不再做
`app_sleeping_count` 的 fetchAdd/fetchSub；daemon `appIsAwake/appIsAwakeForShard` 改读
睡眠槽。旧 `flags` 睡眠位与 `app_sleeping_count` 字段保留 offset 但 deprecated。
旧 v6 池必须在停机排空后删除并由 v7 同批构建重建。

Shard-Direct region 与 App 池布局版本相互独立：它由 `shard_direct_attach` 以独立
memfd 下发（见 [03 §10](03-shm-contract.md#10-shard-direct-独立数据面-region布局版本-1)），
`shard_direct_layout_version = 1` 与自身 `layout_hash` 门控，不改变 App 池的
`POOL_LAYOUT_VERSION` 或 `layout_hash`。切换 Shard-Direct 布局版本时需同批更新
daemon 与 app/SDK，并让 app 重新 attach（旧 region 随旧进程退出回收）。

`ShmPoolHeader.layout_hash` 是 FNV-1a 64 位指纹（offset basis `0xcbf29ce484222325`、
prime `0x100000001b3`），由 `computeLayoutHash()` 折叠：`POOL_LAYOUT_VERSION`、
全部跨进程几何常量、以及 **11 个关键类型的 size/align 及每个字段的 offset**（F4 全量折叠）：

```text
ShmPoolHeader  ShmSlot  ShmSubRing  ShmUdpDesc  ShmDescriptor
ShmCloseSlot  LendQueueGeometry
AppControlShm  AppAcceptEntry  AppCloseEntry
```

迁移规则：

1. **改了上述任一类型的字段** → 指纹自动变化，opener 会拒绝映射（fail-closed），
   同时应把 `POOL_LAYOUT_VERSION` 显式 +1，作为「刻意破坏布局兼容」的人类可读信号。
2. **ABI `ShmPool` opener** 对所有不匹配指纹（包括零）返回 `LayoutMismatch`。
   零指纹旧池不再受此 opener 支持；这是破坏兼容的变更。
3. **迁移顺序**：先停止写入并排空连接、租约和在途数据，确认所有进程已解绑旧池；
   按部署的所有权规则备份并移除旧池，再以同批构建启动 daemon 创建新池，随后启动
   同批 app/SDK。确认握手、流量和资源回收后再恢复负载。回滚也需停止并排空，再由
   对应版本重建池；不要把不同版本进程接到同一池，也不要覆盖仍被使用的池。
4. **路径一致性**：`zlcore` 的注册映射路径 `mapRegisteredPool` 已调用
   `ShmPool.validateMappedPool` 校验 magic/version/`layout_hash`/pool_size/ring 参数
   与控制环头（见 [13 §6.1](13-security-hardening.md#61-layout_hash-防护链)），
   与 ABI opener 同一 fail-closed 语义。

> 指纹与探针的分工：探针（`test-abi-c`）在**编译/CI 时**裁决「本次构建内 Zig↔C 一致」；
> `layout_hash` 由 ABI `ShmPool.validateMappedPool` 在运行时检查，`zlcore` 注册映射路径同样调用该入口。

## 4. 控制环 ABI v1 → v2 的兼容演进（非破坏范例）

`AppControlShm` 从 v1（固定容量 32768）演进到 v2（动态 65536/131072）是一次
教科书式的**非破坏式** append-only 变更：

- 未新增/重排字段，仅在 `abi_version` 上区分，并置能力位
  `SHM_CAP_DYNAMIC_RING`（bit 0，与 `ipc.NEG_CAP_DYNAMIC_RING` 同一数值来源）；
- v2 下 `getCloseEntries()` 依据运行时 `ring_capacity` 重算 close 区偏移
  （与 `calculateTotalSize` 同源），v1 读取路径不受影响；
- 协商发生在 `register_app`：app 上报 `min_ring_capacity` / `requested_abi_version`，
  daemon 回 `negotiated_abi_version` / `negotiated_ring_capacity` / `negotiated_capabilities`；
- **旧 app 遇到未知能力位必须忽略**，退化为 v1 行为——这正是 append-only 协商纪律的价值。

对照 [03 §5.2](03-shm-contract.md#52-环头部与协商元数据) 与
[04 §1.3](04-control-plane.md#13-注册与能力协商registerappreq--resp)。

## 5. 符号面迁移（`zlstack_*` → `zstack_*` 历史断层）

早期 C 头曾声明 `zlstack_*` 前缀的运行时入口，但无任何 provider 导出对应符号
（契约/实现断层，台账 F07）。P1 修复后的现行事实：

- 运行时 API **唯一前缀是 `zstack_*`**，由 provider 实际导出
  （embedded `libzlstack` 或 client `libzlstack_sdk`，二选一）；
- `zlstack_*` 仅保留为 daemon↔zlcore **内部 hooks** 契约符号，不再是用户 API；
  面向用户的门面别名（`zlstack_send` 等）位于 `../zlstack-sdk/include/zlstack.h` 层；
- 迁移到本版本的 C 用户：把运行时调用改到 `zstack_*`，链接期由
  `tests/check_provider_matrix.py`（[06 §4 stage 7](06-drift-protection.md#4-l4a本地-fail-closed-门禁scriptsci_gatesh)）
  保证声明与 provider 导出对齐。

## 6. 迁移操作清单

改动契约后按下表逐项确认（与 [06 §7 检查清单](06-drift-protection.md#7-修改契约时的检查清单)配合使用）：

- [ ] 判定动的是哪一版本轴（ABI semver / `POOL_LAYOUT_VERSION` / `shard_direct_layout_version` / 控制环 ABI 版本 / IPC 请求版本）；
- [ ] 字段是否只落在 reserved 区或尾部追加（否则 MAJOR + 全链路同批发布）；
- [ ] 枚举/错误码/消息类型是否有改值或复用（禁止；只增不改不复用）；
- [ ] 同步更新：C 头声明与宏 ↔ `c_layout_oracle.zig` 常量表 ↔ comptime 断言 ↔ docstring；
- [ ] 影响池布局 → `POOL_LAYOUT_VERSION` +1，`./scripts/ci_gate.sh` 八 stage 全绿；
- [ ] 增删运行时符号 → 更新 provider 后跑 stage 7 provider 矩阵（sibling 需检出到同一父目录）；
- [ ] 改动任何契约常量 → 先改 `contract/zlstack-contract.json`，再跑
  `python3 tools/contract/generate.py` 刷新 7 个生成产物（含 4 个语言绑定常量文件）；
- [ ] 跨仓魔数（"ZLST"）若必须改动，需在 `../zlstack`、`../zlcore` 同步（硬编码字面量校验，见
  [04 §0](04-control-plane.md#0-魔数命名空间f7)）；
- [ ] 发布说明标注 daemon / app / SDK 的版本配对与重建要求；混配由池/region 的
  `layout_hash` 与能力位 fail-closed 拒绝。
- [ ] 改动 Shard-Direct 布局 → bump `shard_direct_layout_version` 并刷新
  `contract.defaults.shard_direct_*`，同步 `shard_direct_shm` 常量与探针锁定项。

## 7. 相关页面

- [01 架构与设计原则](01-architecture.md)（演进规则、符号命名）
- [03 共享内存契约](03-shm-contract.md)（布局与指纹的完整定义）
- [06 布局防漂移与 CI 门禁](06-drift-protection.md)（机器校验机制）
- [lifecycle/abi-lifecycle.md](../lifecycle/abi-lifecycle.md)（稳定性分级与发布流程）
