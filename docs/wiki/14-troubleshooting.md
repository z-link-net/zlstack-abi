# 14 · 故障排查与运维手册

> CURRENT · 基于源码与 CI 门禁实践整理。
> 本页汇总开发、集成、部署中常见故障的诊断方法与修复步骤，
> 与 [08 FAQ](08-glossary-faq.md)（概念性问答）互补：08 讲「是什么」，
> 本页讲「出了什么问题、怎么查、怎么修」。

## 1. 构建与编译故障

### 1.1 `zig build` 失败：comptime 断言

**症状**：`@compileError("... must be exactly N bytes")` 或 `expectEqual` 失败。

**根因**：某结构体字段被修改导致 size/align/offset 不满足 comptime 断言。

**排查步骤**：
1. 查看报错文件与行号，定位是哪个结构的 comptime 断言失败；
2. 检查最近改动是否修改了该结构的字段（增删/改类型/改顺序）；
3. 对照 [02 核心类型](02-core-types.md) 中的预期 size/offset 表；
4. 若是有意修改：同步更新 C 头声明、oracle 常量表、comptime 断言；
5. 若是无意修改：回退改动，确认断言恢复绿后再重新设计。

### 1.2 `zig build test` 失败：drift check

**症状**：`test "drift: ..."` 失败，提示 offset 或 bit pattern 不匹配。

**根因**：Zig 端结构布局与 C 头声明不一致。

**排查步骤**：
1. 运行 `zig build test-abi-c` 获取详细的 C↔Zig 比对报告；
2. 查看报告中 `name: C=<值> Zig=<值>` 行，定位不匹配的条目；
3. 对照源码与 C 头，确认哪一侧被改动而未同步；
4. 同步两侧后重跑 `zig build test`（自动包含 test-abi-c）。

### 1.3 `zig build test` 中 `abi_layout_negative` 退出码 1

**症状**：日志中出现 `failed command: .../abi_layout_negative ...`。

**诊断**：这是**正常行为**——负向夹具故意以退出码 1 结束，
`expectExitCode(1)` 断言成立即 PASS。看最终 `EXIT` 而非中间命令。

### 1.4 C 消费方编译报 `zlstack_..._size_check` 负数组错误

**症状**：
```c
error: 'zlstack_event_size_check' declared as an array with a negative size
```

**根因**：消费方本地结构定义与头文件版本不匹配。

**修复**：
1. 确认 `#include "zstack_abi.h"` 路径正确（`-I zig-out/include`）；
2. 清理旧构建缓存（`rm -rf zig-out/ .zig-cache/`）后重新 `zig build`；
3. 确认没有在消费方代码中重新定义已有类型（违反单一真相源纪律）。

## 2. 链接故障

### 2.1 `undefined reference to zstack_engine_create` / `zstack_poll*` 等

**根因**：运行时 `zstack_*` 符号不由本仓实现，需链接 provider。

**排查步骤**：
1. 确认选择了一个 provider（不可都不选或都选）：
   - embedded：`libzlstack`（`../zlstack/src/abi/zstack_exports.zig`）
   - client：`libzlstack_sdk`（`../zlstack-sdk/src/client.zig`）
2. 确认 provider 库已构建且链接路径正确；
3. 运行 `python3 tests/check_provider_matrix.py` 验证头文件声明与 provider 导出对齐。

### 2.2 `undefined reference to zl_abi_version` / `zl_capabilities`

**根因**：元数据入口由本仓 `libzlstack_abi.a` 导出，需链接。

**修复**：
```bash
zig build
cc ... -Lzig-out/lib -l:libzlstack_abi.a -o app
```

> 仅取类型契约（struct/enum/宏）时可完全不链接。

### 2.3 `zl_abi_missing_symbol` 找不到

**诊断**：这是**负向测试夹具专用**的虚构符号
（`check_missing_provider.py` 故意引用它验证链接会失败）。
正常构建不应出现；出现说明误用了测试探针源码。

### 2.4 零拷贝 5 件套找不到

**症状**：`undefined reference to zstack_recv_zerocopy` /
`zstack_send_commit` / `zstack_alloc_tx_buf` /
`zstack_buf_release_slice(_batch)`

**根因**：这组符号仅由 **client provider**（`libzlstack_sdk`）导出。
embedded 的收发路径是 SHM 环本身。

**修复**：切换到 client provider 链接，或改用 embedded 的 SHM 环直收发路径。

## 3. SHM 启动失败

### 3.1 `layout_hash` 不匹配 → 拒绝映射

**症状**：app 侧报 `layout_hash mismatch` 并拒绝 mmap。

**根因**：daemon 与 app 的二进制使用了不同的 SHM 布局版本。

**排查步骤**：
1. 确认 daemon 和 app 是否同一批编译（同一 `POOL_LAYOUT_VERSION`）；
2. 运行 `zig build test-abi-c` 确认本机构建一致；
3. 若 daemon 已升级而 app 未升级（或反之），需同批重建发布。

### 3.2 `magic` 校验失败

**症状**：`invalid magic: expected "ZLSP", got ...`

**排查**：
| 收到的魔数 | 含义 | 修复 |
|-----------|------|------|
| 全零/随机 | SHM 区未初始化/损坏 | daemon 侧确认初始化成功 |
| "ZLSC" | 误将控制环当池头 | 检查 `poolRegionOffsets` 偏移计算 |
| "ZLST" | 误将 IPC 报文当池头 | 检查 hugepage_path 是否正确传递 |
| "ZLMG" | 误将管理协议当池头 | 确认 UDS 通道与 SHM 通道分离 |

### 3.3 控制环容量协商失败

**症状**：app 请求 65536 容量，daemon 只支持 v1 固定 32768。

**诊断**：
1. 检查 `RegisterAppResp.negotiated_abi_version` 和 `negotiated_ring_capacity`；
2. v1 固定 32768，v2 动态 65536/131072；
3. 旧 daemon 不支持 v2 → 降级为 v1 行为（app 需兼容 32768）；
4. 确认 `SHM_CAP_DYNAMIC_RING` 能力位是否在 `negotiated_capabilities` 中置位。

## 4. 运行时故障

### 4.1 `WOULD_BLOCK` 不断返回

**诊断**：`WOULD_BLOCK`（-1）不是真错误，表示会阻塞、需重试
（[02 §2](02-core-types.md#2-error--统一错误码)）。

**排查**：
- 确认是否有数据可读（RX 环是否有已发布槽）；
- 确认 poll 超时设置是否合理（`zstack_poll_one(timeout_ms)`）；
- 若持续无事件，检查 eventfd 是否正确传递（`SCM_RIGHTS`）；
- 检查 `SHM_FLAG_APP_SLEEPING` / `DAEMON_SLEEPING` 唤醒状态字是否正确设置。

### 4.2 `BAD_FD` 错误

**诊断**：句柄已失效（连接已关闭/重置），对应 fd/handle 不可用。

**排查**：
- 确认连接是否已被 `close_conn` / `close_conn_batch` 关闭；
- 检查是否收到了 `ZLSTACK_EVENT_CLOSED` 或 `ZLSTACK_EVENT_RESET` 事件；
- 若是 `kill -9` 后的场景，确认 Cascade Reaper 是否已清理 stale 连接。

### 4.3 Buffer 分配失败（`NO_MEMORY`）

**诊断**：SHM 池耗尽。

**排查步骤**：
1. 调用 `zstack_buf_pool_available()` 查看可用条目数；
2. 检查是否存在 buffer 泄漏（`zstack_buf_release` 未调用或调用不足）；
3. 检查水位状态：`getStats().watermark` 是否为 `critical`；
4. 若正常负载下持续耗尽，评估增大 `buffer_count` 或 `buffer_size`；
5. 检查 Slab 分级分配是否存在碎片化（`SlabClass` 512B/2KB/8KB/64KB）。

### 4.4 `BUFFER_TOO_SMALL` 错误

**诊断**：报文长度超过 buffer 容量，或 `EMSGSIZE`。

**排查**：
- 检查 `Config.buffer_size`（默认 2048）是否匹配实际报文大小；
- 若使用零拷贝借出路径，检查 UMEM chunk 大小（4 KB）是否足够；
- UDP 场景检查 GSO 分段设置（`UdpDescFlags.GSO_SEGMENT`）。

## 4.5 性能退化

**症状**：QPS 突然下降、延迟升高。

**排查步骤**：
1. **检查 worker 配置**：`worker_idle_spin_count`（默认 16）和
   `worker_idle_sleep_min_us`（默认 100）是否被修改
   （已知这两个值的修改会导致严重性能回退，不应修改）；
2. **检查 accept 水位/批量**：accept 水位 85%、批量 64 是推荐配置（需按负载复测，并非全局最优），
   修改可能导致性能下降（历史实测 92% 水位 + 128 批量导致 29K→459 QPS）；
3. **检查 P0-FASTPATH 回收路径**：`shardReclaimSingleConn` 应保持同步回收，
   移除会导致 live 连接积压；
4. **检查 close_conn 双重调用**：`close_conn.zig` 中 `!is_runtime_handle` 守卫
   不可移除，移除会导致双重 `removeConn` 引入锁竞争（4-5 倍回退）；
5. 使用 `getStats()` 检查 SHM 池水位与 `WatermarkLevel`；
6. 使用 `getAcceptDepth()` / `isAcceptWatermarkHigh(pct)` 检查控制环积压。

## 5. 崩溃恢复故障

### 5.1 App 被 kill -9 后 SHM 池泄漏

**症状**：app 崩溃后 daemon 侧 buffer 可用数持续下降，最终耗尽。

**诊断**：Cascade Reaper 未正确触发 `resetLendPool()`。

**排查**：
1. 确认 daemon 检测到 app 进程已死（`processIsAlive(pid)` 返回 false）；
2. 确认 `resetLendPool()` 在 **app 停止访问池之后** 被调用；
3. 检查 `lend_free_head` / `lend_queues[*].free_count` 是否已复位；
4. 确认 `lend_tx_mode` 已打回 `copy`（保守模式）。

### 5.2 分配锁卡死

**症状**：所有 buffer 分配请求永久阻塞。

**诊断**：持 `alloc_lock` 的进程已死，但锁未被破。

**排查**：
1. 检查 `alloc_lock_holder`（编码了持锁 pid）；
2. 运行 `kill -0 <pid>` 确认持锁进程状态；
3. 确认 `breakStuckPoolLocks()` 是否被调用（需持锁者已死）；
4. 若 supervisor 路径，确认 `breakStuckShardLocks()` 无条件清零是否执行。

### 5.3 TX/close 批量 claim 冻结

**症状**：消费端永远看不到新数据，`write_index` 卡在某个值。

**诊断**：批量 claimant 中途崩溃，死槽未被定稿。

**排查**：
1. 检查 `tx_batch_claimant` / `close_batch_claimant` 中的 pid；
2. 确认 claimant 进程是否已死；
3. 若已死，确认 `repairTxBatchClaimant()` / `repairCloseBatchClaimant()` 是否触发；
4. 修复后 `write_index` 应被裁剪定稿，消费端恢复。

## 6. CI 门禁故障

### 6.1 ci_gate.sh stage 4 失败（依赖边界）

**症状**：`Dependency boundary violation` 报错。

**根因**：`src/` 中非注释行出现了 `@import("zlstack"/"zlcore"/"zlink"/"zlquic"/"zlwebserver")`。

**修复**：ABI 层必须零反向依赖。移除违规 import，改用本仓定义的类型。

### 6.2 ci_gate.sh stage 6 失败（头文件自洽）

**症状**：`zig cc -std=c11 -Wall -Wextra -Werror` 编译头文件失败。

**排查**：
1. 检查 `zstack_abi.h` 是否有隐藏依赖（不应 include 任何内部头）；
2. 检查是否有未使用的 `#include`；
3. 检查 `typedef char ..._size_check` 负数组是否因布局变化而触发；
4. 确认头文件中的所有 `sizeof` 断言与 Zig 端一致。

### 6.3 ci_gate.sh stage 7 失败（provider 矩阵）

**症状**：`check_provider_matrix.py` 报 `FAIL`。

**排查**：
1. 检查是否 sibling 仓库（`zlstack` / `zlstack-sdk`）在父目录中；
2. 若独立运行（无 sibling），矩阵校验降级 `SKIP` 返回 0；
3. 若 `--strict` 模式，确认两个 provider 均已检出到同一父目录；
4. 检查是否有新增的 `zstack_*` 声明未在 provider 中导出；
5. 检查是否残留了 `zlstack_<verb>(` 运行时声明。

### 6.4 GitHub CI `provider-matrix` job 失败

**症状**：GitHub Actions `provider-matrix` job 红色。

**排查**：
1. 确认 `abi-ci.yml` 的 `provider-matrix` job 检出了三个仓库到同一父目录；
2. 检查 `check_provider_matrix.py --strict` 输出；
3. 确认最近改动是否增删了 `zstack_*` 符号但未更新 provider。

## 7. 探针与测试故障

### 7.1 探针 `checks` 数字变化

**症状**：`ABI_C_PROBE_PASS checks=258` 中的 258 变成其他数字。

**诊断**：
- 若有意增删了受检常量/结构 → 需同步更新 `c_layout_oracle.zig` 常量表；
- 若无意变化 → 说明布局被改动而遗漏同步，视为漂移警报；
- 运行 `zig build test-abi-c` 查看详细比对报告定位差异项。

### 7.2 交叉编译目标下 `check_missing_provider.py` 被跳过

**诊断**：正常行为。负向夹具 ② 仅在 native target 执行
（`target.query.isNative()` 为真时）。
交叉编译时不执行此夹具，不影响整体门禁。

### 7.3 `check_provider_matrix.py` 输出 `SKIP`

**诊断**：正常行为。独立 checkout 本仓（无 sibling）时矩阵校验降级 SKIP 并返回 0。
只有 `--strict`（三方同父目录 CI job）才强制 provider 在场。

## 8. 运维速查表

| 现象 | 首查 | 修复 |
|------|------|------|
| QPS 突降 | `worker_idle_spin_count`/`accept 水位`/`P0-FASTPATH` 是否被改 | 回退到基线配置（spin=16, 水位=85%, 批量=64） |
| Buffer 耗尽 | `zstack_buf_pool_available()` | 检查 release 是否调用、增大 pool |
| SHM 映射失败 | `layout_hash` / `magic` | daemon/app 同批重建 |
| 锁卡死 | `alloc_lock_holder` + `processIsAlive` | `breakStuckPoolLocks` |
| TX 冻结 | `tx_batch_claimant` | `repairTxBatchClaimant` |
| App 崩溃后泄漏 | `resetLendPool` 是否触发 | 确认 app 已死后 Reaper 回收 |
| `WOULD_BLOCK` 持续 | eventfd / sleeping flags | 检查唤醒状态字 |
| `BAD_FD` | 连接是否已关闭 | 处理 closed/reset 事件 |
| CI stage 4 红 | `@import` 违规 | 移除反向依赖 |
| CI stage 7 红 | provider 符号缺失 | 更新 provider + 矩阵 |

## 9. 相关页面

- 概念性 FAQ：[08 术语表与 FAQ](08-glossary-faq.md)
- 崩溃恢复机制：[03 §6](03-shm-contract.md#6-崩溃一致性机制汇总)
- 安全加固：[13 安全加固与密钥保护](13-security-hardening.md)
- CI 门禁详情：[06 布局防漂移与 CI 门禁](06-drift-protection.md)
- 测试判读：[11 测试与验证指南](11-testing-verification.md)
- 版本迁移：[09 版本演进与迁移指南](09-versioning-migration.md)
