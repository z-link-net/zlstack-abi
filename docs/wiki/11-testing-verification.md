# 11 · 测试与验证指南

> 真相源：[build.zig](../../build.zig)（测试目标与负向夹具）、[tests/](../../tests/)
> （C 探针与 Python 门禁脚本）、[scripts/ci_gate.sh](../../scripts/ci_gate.sh)（八 stage 门禁）、
> [.github/workflows/abi-ci.yml](../../.github/workflows/abi-ci.yml)。
> 本页把「怎么跑、跑出什么、结果怎么判读」讲清楚，与
> [06 布局防漂移](06-drift-protection.md)（机制原理）互补。

## 1. 测试分层与对应命令

| 层 | 目标/文件 | 触发命令 | 成功特征 |
|----|-----------|----------|----------|
| L2 Zig 单测 | `src/lib.zig`（及同目录 `*_test.zig`） | `zig build test` | 全部 test 通过 |
| L2 漂移单测（Zig 侧） | `tests/drift_check.zig`（import `zlstack_abi`） | `zig build test` | 断言 reset=8 / 记录上限 4096 / ShmDescriptor flags |
| L3 C↔Zig 布局探针 | `tests/abi_layout_probe.c` + `src/c_layout_oracle.zig` | `zig build test-abi-c` | `ABI_C_PROBE_PASS checks=258 pointer_bits=64`（2026-12-30 实测；含 Shard-Direct attach/region 结构） |
| L3 元数据探针 | `tests/c_abi_metadata.c` | `zig build test-abi-c` | `P3 C ABI Metadata test passed` |
| L3 漂移报告（C 侧） | `tests/drift_check.c` | `zig build test-abi-c` | 打印 size/offset 与 expected 对照 |
| 负向夹具 ① | `abi_layout_negative`（`-DEXPECT_BAD_LAYOUT`） | `zig build test-abi-c` | **必须**退出码 1（`expectExitCode(1)`） |
| 负向夹具 ② | `tests/check_missing_provider.py` | `zig build test-abi-c`（仅 native） | `ABI_MISSING_PROVIDER_REJECTED ...` |
| 注册兼容性夹具 | `tests/registration_compat.py` | 见脚本 usage / CI | 校验注册能力协商与 Shard-Direct attach + mmap 校验路径 |
| L4 八 stage 门禁 | `scripts/ci_gate.sh` | `./scripts/ci_gate.sh` | 八 stage 全 PASS（0..7） |

> `zig build test` **依赖** `test-abi-c`（[build.zig](../../build.zig) 末尾
> `test_step.dependOn(c_probe_step)`），所以跑 `test` 就等价于「Zig 单测 + 全部 C 探针」。

## 2. 构建目标与产物

| 命令 | 作用 | 产物 / 副作用 |
|------|------|---------------|
| `zig build` | 安装静态库与头 | `zig-out/lib/libzlstack_abi.a`（root=`metadata.zig`）、`zig-out/include/zstack_abi.h` |
| `zig build test` | Zig 单测 + 依赖 `test-abi-c` | 退出码 0 = 全绿 |
| `zig build test-abi-c` | 单独重跑 C 探针与负向夹具 | 探针打印 + 夹具退出码断言 |

`abi_layout_oracle` 静态库（root=`c_layout_oracle.zig`）**仅测试用、不安装**——
它把 Zig 类型定义编译成 i64 值表供 C 探针逐值比对。

## 3. 两条负向夹具（保证门禁「会红」）

防「恒真门禁」的核心：除正向比对外，必须证明**错误输入会被拒绝**。

1. **错布局必须失败**：`build.zig` 用 `-DEXPECT_BAD_LAYOUT` 编译探针副本，
   人为篡改第一项（Event sizeof）后运行，断言 `run.expectExitCode(1)`；
   探针在被篡改项处向 stderr 打印 `name: C=<值> Zig=<值>` 并 `return 1`。
2. **缺 provider 符号必须链接失败**：`check_missing_provider.py` 用构建同一 `zig cc`，
   带 `-DEXPECT_MISSING_PROVIDER` 编译/链接一个引用 `zl_abi_missing_symbol` 的程序，
   要求编译器非 0 退出、输出含该符号名、且**未生成可执行文件**；
   成功时打印 `ABI_MISSING_PROVIDER_REJECTED compiler_exit_code=<N>`。

> 夹具 ② 只在本机（native）执行；显式交叉编译目标时跳过（见 §7）。

## 4. check_provider_matrix.py 的判定规则

`tests/check_provider_matrix.py` 静态校验「头文件声明 ↔ provider 导出」对齐
（P1 修复的防回归门禁，对应 F07 契约/实现断层）：

- **声明集合**：从头文件提取所有 `zstack_<name>(` 形式的运行时函数声明；
- **禁止残留**：头文件中不得再有 `zlstack_<verb>(` 运行时声明（类型名
  `zlstack_*_t` 白名单排除）；
- **client-only 5 件套**必须由 client provider 导出：
  `zstack_recv_zerocopy`、`zstack_buf_release_slice(_batch)`、
  `zstack_alloc_tx_buf`、`zstack_send_commit`；
- **provider 来源**：embedded `../zlstack/src/abi/zstack_exports.zig`、
  client `../zlstack-sdk/src/client.zig`；
- **模式**：
  - 默认（非 strict）：sibling 均不存在 → `SKIP` 返回 0；仅单侧在场时宁不误报；
  - `--strict`：要求两个 provider 都在场，任何未对齐声明都判 `FAIL`。
- 输出样例：`PASS: 头文件 N 个运行时声明均与 provider 导出对齐（embedded=X, client=Y）`。

## 5. ci_gate.sh 八 stage（与命令一一对应）

```bash
1. python3 tools/contract/generate.py --check          # 合约生成物是否与清单一致
2. git diff --check                                   # 空白/冲突标记
3. zig build test --summary all                       # 单测 + 全部探针
4. zig build test-abi-c                               # 独立重复裁决 C 探针
5. 依赖边界审计（src/ 禁 @import("zlstack"|"zlcore"|...)）
6. zig cc -std=c11 -Wall -Wextra -Werror -Iinclude -x c -  # 头文件自洽编译
7. python3 tests/check_provider_matrix.py             # provider 符号矩阵
8. python3 tools/contract/lint_literals.py            # 禁止在源码里手写合约字面量（须消费 contract_generated / zstack_abi_contract.h）
```

任一 stage 失败即整体 FAIL，日志落 `/tmp/zlstack_abi_ci_gate_runs/`。

## 6. 本地运行矩阵（按目的选择）

| 目的 | 命令 | 说明 |
|------|------|------|
| 提交前快速自检 | `zig build test` | 含全部 C 探针与负向夹具 |
| 只看布局漂移 | `zig build test-abi-c` | 更快，跳过 Zig 业务单测 |
| 完整门禁（推荐发布前） | `./scripts/ci_gate.sh` | 含头文件自洽 + provider 矩阵 |
| 仅核 provider 对齐 | `python3 tests/check_provider_matrix.py --strict` | sibling 需在父目录 |

## 7. 平台与交叉编译边界

- `abi_layout_probe.c` 的 native 执行结果在 **x86_64-linux-gnu / 64-bit 指针**上验证；
- **交叉编译**目标不建立等价的运行时结论（`pointer_bits` 变化会改含指针结构布局）；
- 缺 provider 的负向夹具 `check_missing_provider.py` **仅 native**，交叉目标 `target.query.isNative()` 为假时跳过；
- 探针不证明 SDK/daemon provider 的 C/Rust/Go 运行时支持，只证明本仓头与本仓静态库一致。

## 8. 结果判读常见问题

**Q: `zig build test` 打印了 `failed command: .../test ...`，是不是失败了？**
A: 不一定，**以整体退出码为准**（`echo $?`）。负向夹具 `abi_layout_negative`
故意以退出码 1 结束（`expectExitCode(1)`），构建系统在日志里会留下该「失败命令」
痕迹，但整体 `test` 步骤因断言成立而 PASS。判读规则：看最终 `EXIT`，而非中间某行。

**Q: `check_provider_matrix.py` 输出 `SKIP` 正常吗？**
A: 正常。独立 checkout 本仓（无 sibling）时矩阵校验降级 SKIP 并返回 0；
只有 `--strict`（三方同父目录 CI job）才强制 provider 在场。

**Q: 探针 `checks` 数字变了说明什么？**
A: oracle 覆盖项变化（当前 2026-12-30 实测 `checks=258`）。若你有意增删了受检常量/结构，
需要同步更新 oracle 常量表（含 Shard-Direct 的 attach/region 结构与常量）；
若无意，说明布局被改动而遗漏同步——应视为漂移警报。

**Q: 头文件自洽编译（stage 6）为何单独跑？**
A: 保证 `zstack_abi.h` 无隐藏依赖、可被纯 C 消费方独立 `#include` 并编译通过
（`-Wall -Wextra -Werror` 零告警），其内部 `typedef char ..._size_check` 全部成立。

## 9. 相关页面

- 机制原理与四层防线：[06 布局防漂移与 CI 门禁](06-drift-protection.md)
- 产物如何被消费：[07 消费方集成指南](07-integration.md)
- 改契约的检查清单：[06 §7](06-drift-protection.md#7-修改契约时的检查清单) ·
  [09 迁移清单](09-versioning-migration.md#6-迁移操作清单)
