# 06 · 布局防漂移与 CI 门禁

> 真相源：[build.zig](../../build.zig)、[src/c_layout_oracle.zig](../../src/c_layout_oracle.zig)、
> [tests/](../../tests/)、[scripts/ci_gate.sh](../../scripts/ci_gate.sh)、
> [.github/workflows/abi-ci.yml](../../.github/workflows/abi-ci.yml)。
> 本页描述的事实核验于本机 Zig 0.16.0 全量 `zig build test`（通过，
> 探针输出 `ABI_C_PROBE_PASS checks=258 pointer_bits=64`，2026-12-30 实测）。

zlstack-abi 被 zlstack / zlcore / zlstack-sdk 三方以**二进制**方式消费，
daemon 与 app 可能是不同时间、不同源码版本编译的两个进程。防漂移体系的目标：
把「布局/常量/符号不一致」从运行时的静默数据损坏，变为**编译期或 CI 红**。

## 1. 四层防线总览

| 层 | 机制 | 拦截时机 | 位置 |
|----|------|----------|------|
| L1 编译期断言 | comptime `@sizeOf/@offsetOf/@alignOf` 断言集；C 头 `typedef char ..._size_check` | 编译本仓时 | 各 `src/*.zig` 尾部、`include/zstack_abi.h` |
| L2 Zig 单测 | drift check 测试（布局、Handle bit pattern、错误码值） | `zig build test` | [lib.zig](../../src/lib.zig)、[tests/drift_check.zig](../../tests/drift_check.zig) |
| L3 C↔Zig 探针 | oracle 与真实 C 消费程序逐值交叉比对（258 项，含 Shard-Direct 结构布局与常量） | `zig build test-abi-c` | [c_layout_oracle.zig](../../src/c_layout_oracle.zig) + [tests/abi_layout_probe.c](../../tests/abi_layout_probe.c) |
| L4 跨仓门禁 | 依赖边界审计、头文件自洽、provider 符号矩阵、布局指纹 | ci_gate.sh / GitHub CI / **进程启动时** | `scripts/`、`.github/workflows/`、`shm_pool.computeLayoutHash` |

## 2. L1/L2：编译期与 Zig 端断言

- 每个跨语言模块尾部都有 comptime 断言集（如 `AppControlShm` 锁定 14 个字段
  offset + entries 区锚点等式 + 64 B 倍数不变式，任何前导字段增删/重排直接编译失败）。
- [lib.zig](../../src/lib.zig) 的 drift 测试段验证 `Event`=64 / `Config`=56、
  字段 offset 序列、Handle 编码 bit pattern、全部错误码数值与 `c_int` 尺寸。
- C 头对每个公开结构放置 `sizeof` 检查 typedef（负数组技巧），错误布局在**消费方编译期**即失败。

## 3. L3：C↔Zig 布局探针（test-abi-c）

机制（[build.zig](../../build.zig) 注释与 [tests/README.md](../../tests/README.md)）：

1. `c_layout_oracle.zig` 从 **Zig 类型定义**编译出一张 i64 值表
   （每个 struct 的 size/align/逐字段 offset + 原函数指针 size/align + 全部
   错误码/事件/IPC/flag/能力位/SHM 几何常量），经
   `zl_abi_probe_count()/zl_abi_probe_value()` 导出。oracle 仅测试用，不安装。
2. `abi_layout_probe.c` 是**真实 C 消费程序**：include 发布头文件，用自己的
   `offsetof/sizeof` 计算同一张表，与 oracle 逐值比对，任一不等即返回 1；
   同时链接生产库 `libzlstack_abi.a` 并调用 `zl_abi_version/zl_capabilities`
   （验证 provider 真的存在且行为正确）。
3. 两个**负向夹具**保证门禁本身可信（防「恒真门禁」）：
   - `-DEXPECT_BAD_LAYOUT` 编译探针副本，人为篡改第一项（Event sizeof），
     探针必须以退出码 1 失败（`run.expectExitCode(1)`）；
   - `check_missing_provider.py` 构造引用未导出 provider 符号的链接，
     必须以编译器退出码 1 被拒绝（需 Python3；仅 native target 执行）。
4. 覆盖范围纪律：oracle 只覆盖**对 C 应用暴露**的类型；`mgmt_proto` 为 Zig↔Zig
   内部协议不纳入（F9，见 [04 §2](04-control-plane.md#2-管理遥测协议mgmt_proto)）。

`tests/drift_check.c`（独立 C 探针）与 `drift_check.zig` 输出人类可读的
size/offset 报告供双侧 diff；`c_abi_metadata.c` 单独验证元数据入口点。

### 3.1 探针真实输出（本机 Zig 0.16.0）

```
ABI_C_PROBE_PASS checks=258 pointer_bits=64
P3 C ABI Metadata test passed
```

- `checks=258`：oracle 与真实 C 消费程序逐项交叉比对的项目数（每个跨语言结构的
  size/align/逐字段 offset + 错误码/事件/IPC/flag/能力位/SHM 几何常量）；
- `pointer_bits=64`：指针宽度（影响含指针字段的 `Event`/`zlstack_buf_t` 等布局）；
- **两项负向夹具**在 `zig build test` 中以 `expectExitCode(1)` 验证「门禁自身会红」：
  篡改副本必须失败、缺 provider 链接必须被拒——防止「恒真门禁」。

> 若改动共享布局而忘记同步 oracle/探针，这一项数字会变、或比对不等 → `test-abi-c`
> 直接非 0，`zig build test`（stage 2 依赖 test-abi-c）随之红。

### 3.2 走查：改一个字段大小会连锁触发哪些红

以「把 `Event.data_len` 从 `u64` 改为 `u32`」为例（一个会破坏布局的错误改动），
防线按编译/运行时间轴逐层收紧：

| 层 | 现象 | 结果 |
|----|------|------|
| L1 C 头 | `zlstack_event_size_check` 负数组技巧（`sizeof==64`） | 消费方 C 编译期失败 |
| L2 Zig test / drift | `event.zig` `expectEqual(64, @sizeOf(Event))` + `offsetOf("data_len")==16`；lib.zig drift 断言 offset 序列 | `zig build test` 失败 |
| L3 探针 | oracle(Event offsets) ≠ C `offsetof` | `test-abi-c` 退出码 1 |
| L4 运行时 | `computeLayoutHash` 变（折叠了 offset），daemon/app 二进制不同批 | ABI `ShmPool` opener 拒绝不匹配；`zlcore` 独立 IPC 映射未实施该检查 |

结论：同一处漂移会在**编译 → CI → 生产启动**三个时点各被拦一次，绝无「静默错位」漏网。

## 4. L4a：本地 fail-closed 门禁（scripts/ci_gate.sh）

六个 stage，任一失败即整体 FAIL（日志落 `/tmp/zlstack_abi_ci_gate_runs/`）：

| Stage | 内容 | 说明 |
|-------|------|------|
| 1 | `git diff --check` | 静态差异（空白/冲突标记） |
| 2 | `zig build test --summary all` | 全量单测 + L3 探针（test 依赖 test-abi-c） |
| 3 | `zig build test-abi-c` | 独立重复裁决探针步骤 |
| 4 | 依赖边界审计 | `src/` 禁止 `@import("zlstack"\|"zlcore"\|"zlink"\|"zlquic"\|"zlwebserver")`（非注释行）——ABI 层零反向依赖 |
| 5 | 头文件自洽编译 | `zig cc -std=c11 -Wall -Wextra -Werror` 单独 include `zstack_abi.h`，保证头文件无隐藏依赖、自身断言全部成立 |
| 6 | Provider 符号矩阵 | `tests/check_provider_matrix.py`：头文件声明的每个 `zstack_*` 运行时 API 必须至少被一个 provider（`../zlstack/src/abi/zstack_exports.zig` 或 `../zlstack-sdk/src/client.zig`）导出；禁止残留 `zlstack_<verb>(` 声明；client-only 零拷贝 5 件套必须由 client provider 提供。sibling 缺失时 SKIP |

## 5. L4b：GitHub CI（`.github/workflows/abi-ci.yml`）

| Job | 内容 | sibling 依赖 |
|-----|------|--------------|
| `standalone-gate` | checkout 本仓 + Zig 0.16.0 → `zig build test` → `zig build test-abi-c` → `./scripts/ci_gate.sh` | 无（矩阵检查降级 SKIP，本仓可独立裁决） |
| `provider-matrix` | 三方（zlstack-abi / zlstack / zlstack-sdk）检出到**同一父目录**，`check_provider_matrix.py --strict` | 必需（启用严格模式） |

触发：push（dev/main）、PR、workflow_dispatch；concurrency 取消旧运行。

## 6. L4c：运行时防线（进程启动即失败）

CI 只能裁决「同一次构建」；daemon/app **二进制错配**运行时的最后一道防线在
共享内存层（见 [03 §1 布局指纹](03-shm-contract.md#2-shmpoolheader-字段分组)）：

- `ShmPoolHeader.layout_hash`：opener 校验 FNV-1a 指纹（折叠版本、几何常量、
  11 个类型全部字段 offset），ABI `ShmPool` opener 对不匹配（含零）拒绝映射；
  `zlcore` 独立 IPC 映射路径尚未实施该检查（见 09 §3）；
- `AppControlShm.magic` / `MgmtHeader.isValid()` / `IpcHeader` 魔数：跨介质、
  跨版本脏数据在解析前被拒绝；
- ABI 版本与能力协商（`RegisterAppResp.negotiated_*`）：旧版对未知位必须忽略。

## 7. 修改契约时的检查清单

1. 只 append：新字段进 reserved 或尾部；枚举值只增不改不复用。
2. 同步四处：Zig 类型 ↔ C 头声明/宏 ↔ oracle 常量表 ↔ 探针（探针自动覆盖
   oracle 表内条目，遗漏新常量即无校验）。
3. 若改动影响**共享内存布局**：bump `POOL_LAYOUT_VERSION`，并确保 daemon/app
   同批发布（不能依赖所有映射路径通过指纹拒绝混配）。
4. 若增删运行时 API 符号：更新 provider（zlstack/zlstack-sdk）后跑 stage 7 矩阵。
5. 本地全绿标准：`./scripts/ci_gate.sh` 八 stage 全 PASS。
6. 稳定性等级与版本段判定：见 [lifecycle/abi-lifecycle.md](../lifecycle/abi-lifecycle.md)。

## 8. 相关页面

- [07 消费方集成指南](07-integration.md) · [03 共享内存契约](03-shm-contract.md)
- 怎么跑、怎么判读： [11 测试与验证指南](11-testing-verification.md)
