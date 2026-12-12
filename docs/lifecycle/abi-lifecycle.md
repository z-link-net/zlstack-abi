# zlstack-abi 生命周期策略

**版本**: v1.0
**生效日期**: 2026-06-13
**适用范围**: zlstack-abi 全部公开类型与函数

---

## 1. 稳定性等级

zlstack-abi 中每个公开符号（类型/函数/常量）必须显式标注所属等级：

| 等级 | 标识 | 承诺 | 升级路径 |
|------|------|------|----------|
| **frozen** | `pub const stability = .frozen;` | 字段顺序、大小、padding、值永不变。枚举值永不重用。函数签名不可 break。 | 必须新增 v2 字段或新函数；旧符号保留并标记 deprecated |
| **stable** | `pub const stability = .stable;` | 12 个月内不破坏 ABI。允许 append 字段、append 枚举值。 | 12 个月内可演进为 frozen |
| **experimental** | `pub const stability = .experimental;` | 任何提交都可能修改。带 `__experimental_` 前缀。 | 6 个月内决定晋升 stable 或移除 |
| **deprecated** | `pub const stability = .deprecated;` | 已停止维护，可能在下一个 major 版本移除 | 调用方必须迁移到替代 API |

## 2. 版本号约定

采用 [Semantic Versioning](https://semver.org/) 三段式 `MAJOR.MINOR.PATCH`：

| 段 | 触发条件 | 影响范围 |
|----|----------|----------|
| MAJOR | 移除 frozen 符号、修改 frozen 类型布局、修改 frozen 函数签名 | 必须新建 v2 模块路径（如 `v2/handle.zig`） |
| MINOR | 升级 stable → frozen、新增 frozen/stable 符号 | 现有用户代码 0 修改 |
| PATCH | bug fix、注释更新、内部实现重构 | 现有用户代码 0 修改 |

**当前版本**: `0.1.0`（v1 实验期）

进入 v1.0.0 的条件：
- [ ] 至少 6 个月生产环境使用
- [ ] Handle/Error/Event/Config 全部标记为 frozen
- [ ] Capability bits 完成首轮协商协议
- [ ] C ABI 头文件 (zstack_abi.h) 公开仓库并加 semver tag

## 3. Capability 位分配规则

`zl_capabilities()` 返回 64 位，每位/位组对应一类能力：

| 位范围 | 域 | 当前状态 |
|--------|-----|----------|
| 0-7 | 网络后端（ZEROCOPY/AF_XDP/DPDK/TLS/HTTP3/...） | experimental |
| 8-15 | TCP 特性（FAST_OPEN/SACK/BATCH_SEND/...） | experimental |
| 16-23 | 多租户/多进程 | reserved |
| 24-31 | 可观测性（METRICS/TRACING/...） | reserved |
| 32-39 | 安全（SIGNED_BPF/UMEM_PROTECTION/...） | reserved |
| 40-63 | 自定义扩展 | vendor-specific |

**承诺**：bit 编号一旦进入 frozen 状态永不重用。

## 4. C ABI 头文件规则

`include/zstack_abi.h` 是 C 用户的唯一契约面：

1. **所有公开类型必须用 `static_assert` 锁定大小**：
   ```c
   static_assert(sizeof(zl_handle_t) == 8, "handle size frozen");
   static_assert(offsetof(zl_event_t, type) == 0, "event layout frozen");
   ```

2. **所有公开宏必须用 `static_assert` 锁定值**：
   ```c
   static_assert(ZL_ABI_VERSION_MAJOR == 0, "MAJOR frozen");
   static_assert(ZL_ABI_CAP_AF_XDP == (1ULL << 1), "AF_XDP bit frozen");
   ```

3. **新增字段必须追加到结构体末尾**，禁止插入中间。

4. **新增枚举值必须追加**，禁止重用已废弃的值。

5. **函数签名一旦发布不允许 break**（参数顺序、类型、返回类型、调用约定）。

## 5. 升级流程

任何 ABI 变更必须经过以下流程：

1. **提案**：在 `docs/superpowers/specs/` 下创建 `YYYY-MM-DD-abi-<change>.md`
2. **讨论**：列出影响范围、迁移成本、回滚方案
3. **冻结审查**：当前 frozen 符号不允许修改；stable/experimental 可调整
4. **实现**：在 `src/<module>.zig` 中实现，并在头文件中同步
5. **验证**：必须通过 `zig build test` 全部用例 + 1 个集成场景
6. **文档**：在 CHANGELOG.md 中记录此次变更
7. **公告**：在 README.md 的 Breaking Changes 章节列出

## 6. 弃用流程

弃用一个稳定符号需要 3 个 minor 版本（≥9 个月）：

| 版本 | 状态 |
|------|------|
| v1.0 | 标记 `__deprecated`，在头文件中加 `@deprecated` 注释 |
| v1.1 | 编译时产生 `warning: 'foo' is deprecated` |
| v1.2 | 编译时产生 `error: 'foo' is removed, use 'bar'`（需用户改代码） |
| v2.0 | 物理删除符号 |

## 7. 长期承诺

zlstack-abi 团队承诺：

- 公开的 frozen 符号 5 年内不会破坏
- stable 符号 12 个月内不会破坏
- 任何破坏性变更将提前 6 个月公告
- 安全相关的修复可以走 fast-track 流程（24h 公告期）
