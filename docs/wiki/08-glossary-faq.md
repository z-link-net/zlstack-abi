# 08 · 术语表与 FAQ

## 1. 术语表

| 术语 | 定义 |
|------|------|
| **ABI 契约层** | 只定义跨进程/跨语言二进制布局与常量，不含运行时行为的库（本仓） |
| **单一真相源 (SSOT)** | 每个公共类型只允许一处定义，下游仅可 type alias 或函数映射 |
| **Handle** | 64 位编码句柄：`local(+1) \| type bit \| shard`，0 为 INVALID 哨兵 |
| **Lease / 租约** | 零拷贝缓冲区块的借用凭证，`LeaseId` 内嵌 generation 防槽位复用 ABA |
| **UMEM chunk** | AF_XDP 用户内存池中的 4 KB 定长块；载荷前有 256 B headroom |
| **借出 (Lending)** | daemon 把 UMEM chunk 直接借给 app 直写，TX 环只回 `FLAG_LENT` 描述符，实现零拷贝发包 |
| **Treiber 栈** | 无锁栈：CAS pop/push；本仓用 `(tag,chunk)` 打包版本号免疫 ABA |
| **SPSC / SPMC / MPSC** | 单生产者单消费者 / 单生产者多消费者 / 多生产者单消费者环模式 |
| **Disruptor sequence** | 槽位携带 `sequence` 号，消费者据此判定槽是否已发布，防覆盖/误读 |
| **need_wakeup** | 双端睡眠状态字：仅当对端可能睡眠时才写 eventfd，消除高吞吐下的唤醒 syscall |
| **claim / claimant** | 批量推环前 CAS 预留槽位并登记 pid；崩溃遗留由 `repair*Claimant` 定稿 |
| **布局指纹 (layout_hash)** | FNV-1a 折叠全部几何常量与字段 offset；opener 不匹配即拒绝映射 |
| **大页池 (HugePage pool)** | daemon 创建的共享内存池，含 header/环/buffers/控制环等区域，2 MB 对齐 |
| **控制环 (AppControlShm)** | SHM 上的 accept/close SPSC 无锁环，替代 UDS 串行控制 |
| **Provider** | 提供 `zstack_*` 运行时符号实现的库：embedded（libzlstack）或 client（libzlstack_sdk） |
| **kTLS / Inline TLS** | 内核 TLS 语义（SOL_TLS=282）/ 网卡芯片线速加解密卸载 |
| **fail-closed** | 检测到不一致（指纹、魔数、provider 符号）时直接拒绝运行而非降级容忍 |
| **漂移 (drift)** | Zig 实现与 C 头（或 daemon/app 二进制）之间的布局/常量/符号不一致 |
| **F编号 / P0-Px / 台账** | 整改台账与阶段计划的问题编号（如 F7 魔数命名空间、F10 密钥清零），散见于源码注释 |

## 2. FAQ

### 布局与演进

**Q: 我想给 `Event`/`Config`/SHM header 加字段，正确姿势？**
A: 只用 reserved 区或 append 到最末尾（append-only）；同步更新 C 头、
`c_layout_oracle.zig` 常量表与 comptime 断言；若影响共享内存布局，bump
`POOL_LAYOUT_VERSION` 并 daemon/app 同批发布（指纹拒绝混配）。
检查清单见 [06 §7](06-drift-protection.md#7-修改契约时的检查清单)。

**Q: 能改一个已有错误码/事件值/魔数吗？**
A: 不能。枚举值永不复用；"ZLST" 被 zlstack/zlcore 以硬编码字面量跨仓校验，
单方改值即断链。废弃 = 保留值并标注，新需求用未分配值。

**Q: 为什么 `mgmt_proto` 不出现在 C 头里？**
A: 它是 Zig↔Zig 内部协议（F9 契约边界：zlstackd ↔ zlstack-cli 两侧都是 Zig），
不面向 C 应用，因此不纳入 C↔Zig 布局 oracle；两侧同版本重编即可。

**Q: `SocketSnapshotItem` 注释说 64 字节，表格说 72 字节，以哪个为准？**
A: 以 comptime 断言与测试为准（72 B）；docstring 是历史遗留，
见 [04 §2.2](04-control-plane.md#22-定长记录结构)。

### 使用与集成

**Q: Zig 项目需要链接 `libzlstack_abi.a` 吗？**
A: 不需要。Zig 消费方用 dependency 模块导入（`zabi_dep.module("zlstack_abi")`）；
静态库只服务 C 消费方与元数据入口点。见 [07 §2](07-integration.md#2-zig-消费方zlstack--zlcore--zlstack-sdk-模式)。

**Q: 能同时链接 libzlstack 和 libzlstack_sdk 吗？**
A: 不能，二者导出同名的 `zstack_*` 运行时符号，二选一。
embedded 走进程内协议栈，client 走 zlstackd + SHM/UDS。

**Q: `zstack_abi.h` 声明的函数在哪个 .so/.a 里？**
A: 元数据三函数在 `libzlstack_abi.a`（本仓）；其余运行时 API 由 provider 提供
（`../zlstack` 或 `../zlstack-sdk` 构建产物）。链接报缺符号先确认 provider。

**Q: 头文件里的 `zlstack_buf_t` 和环上的 `zlstack_shm_desc_t` 什么时候用哪个？**
A: `zlstack_shm_desc_t` 是 SHM 环上的**线上描述符**（24 B，索引式引用）；
`zlstack_buf_t` 是交付给应用 API 的**借用切片**（32 B，含虚拟地址 ptr 与
lease_id，进程内使用，用完必须 `zstack_buf_release*` 归还）。

### 链接与符号排查（Providers）

**Q: 链接报 `undefined reference to zstack_engine_create` / `zstack_poll*` 等？**
A: 本仓只交付头与 `libzlstack_abi.a`（仅含 `zl_*` 元数据入口）。运行时 `zstack_*`
由 provider 提供，需二选一链接：embedded `libzlstack` 或 client `libzlstack_sdk`，
不要同时链接（同名符号冲突）。详见 [07 §4](07-integration.md#4-运行时符号由谁提供关键边界)。

**Q: 链接 `zl_abi_version` / `zl_capabilities` 报 undefined？**
A: 这是本仓静态库导出的元数据入口，需链接 `libzlstack_abi.a`（`zig build` 产物位于
`zig-out/lib/`）。仅取类型契约时可完全不链接。[07 §3](07-integration.md#3-c--c-消费方)。

**Q: 报 `zl_abi_missing_symbol` 找不到？**
A: 这是**负向测试夹具专用**的虚构符号（`check_missing_provider.py` 故意引用它验证
链接会失败），正常构建不应出现；出现说明误用了测试探针源码。

**Q: `zstack_recv_zerocopy` / `zstack_send_commit` 等零拷贝 5 件套找不到？**
A: 它们仅由 **client provider**（`libzlstack_sdk`）导出；embedded `libzlstack`
的收发路径是 SHM 环本身。矩阵由 `check_provider_matrix.py` 机器校验
（[11 §4](11-testing-verification.md#4-check_provider_matrixpy-的判定规则)）。

**Q: `#include "zstack_abi.h"` 编译报错 / 缺少类型？**
A: 头文件是**自洽**的（stage 6 用 `-Wall -Wextra -Werror` 独立编译验证），
只需正确 `-I <zig-out/include>`，不依赖任何内部头；若报 `zlstack_..._size_check`
负数组错误，说明你本地结构定义与头版本错配。

### 可靠性

**Q: app 被 kill -9 后池会永久泄漏吗？**
A: 不会，契约内建回收：借出 chunk 由 Reaper `resetLendPool()` 整池重建；
批量 claim 死槽由 `repair*Claimant` 裁剪定稿；`alloc_lock` 卡死由
`breakStuckPoolLocks`（基于 `alloc_lock_holder` + `processIsAlive`）救援；
租约由 `reclaimOrphansByPid` 回收。汇总见 [03 §6](03-shm-contract.md#6-崩溃一致性机制汇总)。

**Q: daemon 和 app 版本不一致会怎样？**
A: 三层拦截：IPC 注册协商 `negotiated_abi_version`；SHM opener 校验
`layout_hash` 不匹配即拒绝；控制环按 `abi_version`（v1 固定 32768 /
v2 动态容量）分支寻址。设计目标是「启动即失败」而非静默错乱。

**Q: 为什么 close 批量上限是 32、accept 是 64？**
A: close 受 `MAX_IPC_RECORD_BYTES=4096` 载荷预算约束（264 B 远低于上限）；
accept 受 SCM_RIGHTS 单条 cmsg fd 上限约束（64 连接 × 2 eventfd = 128 fd < ~253）。
权衡记录见 [ipc.zig](../../src/ipc.zig) 注释与
[04 §1.4](04-control-plane.md#14-批量与-fd-传递要点)。

## 3. 页面索引

返回 [Wiki 总索引](../INDEX.md)。
