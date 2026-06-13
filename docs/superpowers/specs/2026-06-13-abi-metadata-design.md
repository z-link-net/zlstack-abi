# P3: ABI Metadata 设计规格

**状态**：已批准 / 待实现
**创建**：2026-06-13
**目标模块**：`zlstack-abi`

---

## 1. 背景与目标

`zlstack-abi` 是 v1 稳定 ABI 契约，但目前**没有任何运行时协商机制**：

- C 头没有 ABI 版本宏
- 没有 `zl_abi_version()` 函数
- 没有 `zl_capabilities()` 函数
- 调用方（C 端、Zig 端、其他语言绑定）无法在运行时判断：
  - 编译时版本与运行时版本是否匹配
  - 当前 runtime 支持哪些能力（AF_XDP / DPDK / TLS / HTTP3 / 零拷贝…）

**P3 目标**：在 v1 ABI 中**预留**两个运行时入口点：
- `zl_abi_version()` — 返回 ABI 版本号
- `zl_capabilities()` — 返回能力位掩码

**明确不做的**（v1.1+ 再做）：
- 完整协商协议（如 `zl_abi_negotiate(required, optional)`）
- 动态能力发现（如运行时切换后端后的能力变更）
- struct-based capability（含版本号）

---

## 2. 架构

### 2.1 组件图

```
zlstack-abi/
├── src/
│   ├── metadata.zig          ← 新文件：version 常量 + 能力位编码
│   └── lib.zig               ← 新增 pub const metadata = @import("metadata.zig")
└── include/
    └── zstack_abi.h          ← 新增 ZLSTACK_ABI_VERSION_* 宏 + 2 个函数声明
```

**关键约束**：
- `metadata.zig` **不**调用任何 runtime（`@import("zlstack")`）—— 保持 ABI 层的"无依赖"特性
- `zl_abi_version()` 输出硬编码常量（来自 `build.zig.zon`）
- `zl_capabilities()` stub 实现：v1 永远返回 0

### 2.2 单一真相源

| 概念 | 唯一真相源位置 |
|------|----------------|
| ABI 版本号 | `zlstack-abi/build.zig.zon` 的 `.version` 字段 |
| 能力位定义 | `zlstack-abi/include/zstack_abi.h` 的 `ZL_ABI_CAP_*` 宏 |
| 版本号 C 宏 | `zlstack-abi/include/zstack_abi.h` 的 `ZLSTACK_ABI_VERSION_*` 宏 |
| Zig 端版本常量 | `zlstack-abi/src/metadata.zig` 的 `pub const version` |

**所有 4 个位置在每次发布前必须人工对齐**（P3 测试会验证）。

---

## 3. C ABI 表面

### 3.1 版本号宏

```c
/* zstack_abi.h 新增 */
#define ZLSTACK_ABI_VERSION_MAJOR 0
#define ZLSTACK_ABI_VERSION_MINOR 1
#define ZLSTACK_ABI_VERSION_PATCH 0
```

### 3.2 能力位宏

按语义域分组（4 个域、每域预留若干位）：

```c
/* === 后端能力（bit 0-7） === */
#define ZL_ABI_CAP_ZERO_COPY          (1ULL <<  0)  /* 零拷贝缓冲区 */
#define ZL_ABI_CAP_AF_XDP             (1ULL <<  1)  /* AF_XDP 后端 */
#define ZL_ABI_CAP_DPDK               (1ULL <<  2)  /* DPDK 后端 */
#define ZL_ABI_CAP_TLS                (1ULL <<  3)  /* TLS/SSL */
#define ZL_ABI_CAP_HTTP3_QUIC         (1ULL <<  4)  /* HTTP/3 / QUIC */
/* bit 5-7: 保留（其他后端） */

/* === 协议能力（bit 8-15） === */
#define ZL_ABI_CAP_TCP_FAST_OPEN      (1ULL <<  8)  /* TCP 快速打开 */
#define ZL_ABI_CAP_TCP_SACK           (1ULL <<  9)  /* TCP SACK */
#define ZL_ABI_CAP_BATCH_SEND         (1ULL << 10)  /* 批量发送 */
/* bit 11-15: 保留（其他协议选项） */

/* === 高级优化（bit 16-23） === */
/* bit 16-23: 保留（高级优化能力） */

/* === ABI 内部（bit 24-31） === */
/* bit 24-31: ABI 内部使用 */

/* === 用户/扩展自定义（bit 32-63） === */
/* bit 32-63: 用户/扩展自定义 */
```

**约束**：
- v1 ABI 一旦发布，**已定义的位不允许重定义**
- 保留位（未使用的位）默认 0，表示"能力未知/未实现"
- 任何扩展只能 append 新的位定义

### 3.3 函数签名

```c
/* 输出 ABI 版本号到 out_* 指针（任一可为 NULL） */
void zl_abi_version(uint32_t* out_major, uint32_t* out_minor, uint32_t* out_patch);

/* 返回能力位掩码（v1 stub 全部返回 0） */
uint64_t zl_capabilities(void);
```

**设计决策**：
- **为什么用输出参数而非返回值做 version**：
  - C 没法用结构体作为返回值（很多 FFI 习惯问题）
  - 调用方可以传 `NULL` 表示"我只关心某一段"（例如只读 major）
  - 与 Linux syscall（如 `uname()` 风格）保持一致
- **为什么 capabilities 用 uint64_t 返回**：
  - 64 位足够覆盖所有预定义能力 + 扩展
  - 单返回值原子比较（`if (caps & ZL_ABI_CAP_AF_XDP) ...`）
  - 与主流 ABI（如 `perf_event_open` 的 capability bitmask）风格一致

---

## 4. Zig 端实现

### 4.1 `src/metadata.zig`

```zig
// ============================================================================
// zlstack-abi/src/metadata.zig
// ============================================================================
// P3: ABI Metadata 模块
//
// 单一职责：
//   - 定义 v1 ABI 版本号（与 build.zig.zon 同步）
//   - 定义能力位（与 C 头 ZL_ABI_CAP_* 一一对应）
//   - 提供 2 个运行时入口点（zl_abi_version / zl_capabilities）
//
// 约束：
//   - 不 @import("zlstack")（保持 ABI 层无依赖）
//   - 不调用任何 runtime
//   - capabilities 永远返回 0（v1 stub）
// ============================================================================

const std = @import("std");

/// v1 ABI 版本号（单一真相源：build.zig.zon）
/// **重要**：修改时必须同步更新 build.zig.zon 和 include/zstack_abi.h
pub const version: std.SemanticVersion = .{
    .major = 0,
    .minor = 1,
    .patch = 0,
};

/// 能力位（与 C 头 ZL_ABI_CAP_* 一一对应）
/// v1 仅声明，不实现实际能力查询
pub const Capability = enum(c_ulonglong) {
    _,

    // === 后端能力（bit 0-7） ===
    pub const ZERO_COPY:      @This() = @enumFromInt(@as(c_ulonglong, 1) << 0);
    pub const AF_XDP:         @This() = @enumFromInt(@as(c_ulonglong, 1) << 1);
    pub const DPDK:           @This() = @enumFromInt(@as(c_ulonglong, 1) << 2);
    pub const TLS:            @This() = @enumFromInt(@as(c_ulonglong, 1) << 3);
    pub const HTTP3_QUIC:     @This() = @enumFromInt(@as(c_ulonglong, 1) << 4);

    // === 协议能力（bit 8-15） ===
    pub const TCP_FAST_OPEN:  @This() = @enumFromInt(@as(c_ulonglong, 1) << 8);
    pub const TCP_SACK:       @This() = @enumFromInt(@as(c_ulonglong, 1) << 9);
    pub const BATCH_SEND:     @This() = @enumFromInt(@as(c_ulonglong, 1) << 10);

    /// 返回所有已定义能力位的位掩码
    pub fn toBits(self: @This()) c_ulonglong {
        return @intFromEnum(self);
    }
};

/// 输出 ABI 版本号到 out_* 指针（任一可为 null）
/// 调用方语义：
///   - 传 NULL 表示不关心该段
///   - 传非 NULL 指针必须可写
/// v1 实现：硬编码常量
pub export fn zl_abi_version(
    out_major: ?*u32,
    out_minor: ?*u32,
    out_patch: ?*u32,
) callconv(.c) void {
    if (out_major) |p| p.* = version.major;
    if (out_minor) |p| p.* = version.minor;
    if (out_patch) |p| p.* = version.patch;
}

/// 返回能力位掩码
/// v1: stub — 永远返回 0
/// v1.1: runtime 启动后填实（需要 runtime 介入，超出 ABI 层职责）
pub export fn zl_capabilities() callconv(.c) u64 {
    return 0;
}
```

### 4.2 `src/lib.zig` 新增 re-export

```zig
// 在 src/lib.zig 顶部添加
pub const metadata = @import("metadata.zig");

// 重新导出常用 metadata 类型
pub const Capability = metadata.Capability;
```

### 4.3 `include/zstack_abi.h` 新增

```c
/* ============================================================================
 * ABI Metadata
 * ============================================================================ */

/* v1 ABI 版本号（与 build.zig.zon 同步） */
#define ZLSTACK_ABI_VERSION_MAJOR 0
#define ZLSTACK_ABI_VERSION_MINOR 1
#define ZLSTACK_ABI_VERSION_PATCH 0

/* 能力位（按语义域分组，bit 位置一旦发布永不复用） */
/* === 后端能力（bit 0-7） === */
#define ZL_ABI_CAP_ZERO_COPY          (1ULL <<  0)
#define ZL_ABI_CAP_AF_XDP             (1ULL <<  1)
#define ZL_ABI_CAP_DPDK               (1ULL <<  2)
#define ZL_ABI_CAP_TLS                (1ULL <<  3)
#define ZL_ABI_CAP_HTTP3_QUIC         (1ULL <<  4)
/* bit 5-7: 保留 */

/* === 协议能力（bit 8-15） === */
#define ZL_ABI_CAP_TCP_FAST_OPEN      (1ULL <<  8)
#define ZL_ABI_CAP_TCP_SACK           (1ULL <<  9)
#define ZL_ABI_CAP_BATCH_SEND         (1ULL << 10)
/* bit 11-15: 保留 */

/* === 高级优化（bit 16-23） === */
/* bit 16-23: 保留 */

/* === ABI 内部（bit 24-31） === */
/* bit 24-31: ABI 内部使用 */

/* === 用户/扩展自定义（bit 32-63） === */
/* bit 32-63: 用户/扩展自定义 */

/* === 函数声明 === */

/* 输出 ABI 版本号到 out_* 指针（任一可为 NULL） */
void zl_abi_version(uint32_t* out_major, uint32_t* out_minor, uint32_t* out_patch);

/* 返回能力位掩码（v1 stub 全部返回 0） */
uint64_t zl_capabilities(void);
```

---

## 5. 测试与验证

### 5.1 Zig 端测试（`src/metadata.zig` 文件内）

| 测试 | 目的 |
|------|------|
| `test "P3 version: constants match C header values"` | `version.major/minor/patch` 与 `ZLSTACK_ABI_VERSION_*` 宏值一致 |
| `test "P3 capability: bit positions match C header"` | Zig `Capability` 的位值与 C 宏 `ZL_ABI_CAP_*` bit-for-bit 一致 |
| `test "P3 capability: enum is c_ulonglong-sized"` | `Capability` 的大小 = `c_ulonglong`（= u64），与 C ABI 一致 |
| `test "P3 zl_abi_version: writes to all 3 out args"` | 调用函数，检查 3 个输出参数都被填 |
| `test "P3 zl_abi_version: tolerates null out args"` | 传 null，不 panic |
| `test "P3 zl_capabilities: v1 stub returns 0"` | v1 stub 行为验证 |

### 5.2 C 端测试（`zlstack-abi/tests/c_abi_metadata.c` 新文件）

| 测试 | 目的 |
|------|------|
| `static_assert ZLSTACK_ABI_VERSION_MAJOR == 0` | 编译期版本号验证 |
| `static_assert ZL_ABI_CAP_ZERO_COPY == 0x1` | 编译期能力位验证 |
| `static_assert ZL_ABI_CAP_AF_XDP == 0x2` | 编译期能力位验证 |
| ... 全部能力位 ... | |
| 运行时调用 `zl_abi_version` 检查返回值 | 运行时验证 |
| 运行时调用 `zl_capabilities` 验证 == 0 | v1 stub 验证 |

### 5.3 build.zig 新增 `test-c` 步骤

参考 `zlstack-sdk/build.zig` 已有的 `test-c` 模式。

---

## 6. 迁移与未来

### 6.1 v1.0（本任务）

- `zl_abi_version()` 返回硬编码 `(0, 1, 0)`
- `zl_capabilities()` 永远返回 0
- 调用方可以：
  - 编译期通过 `ZLSTACK_ABI_VERSION_MAJOR` 宏检查
  - 运行时通过 `zl_abi_version()` 检查 ABI 版本
  - 运行时通过 `zl_capabilities()` 查询能力（v1 永远 0）

### 6.2 v1.1（未来）

- `zl_capabilities()` 在 runtime 启动后填实（需要 runtime 介入）
- 可能添加 `zl_abi_negotiate(required_mask, optional_mask)` 实现真协商
- struct-based capability（含版本号）作为位字段的超集

### 6.3 v2.0（未来）

- struct-based capability 完整实现
- 移除 v1 兼容代码（一次性 break 兼容）

---

## 7. 范围边界

**做**：
- 在 zlstack-abi 中添加 2 个 C 入口点（version + capabilities）
- 在 C 头添加版本宏 + 能力位宏
- 添加完整测试（Zig + C）
- 添加 `metadata.zig` 模块

**不做**：
- runtime 实现（zlstack 模块**不**改）
- 任何协商协议
- 任何能力发现机制（v1 stub 永远返回 0）
- 修改现有的 Handle/Error/Event/Config 类型

---

## 8. 风险与缓解

| 风险 | 缓解 |
|------|------|
| build.zig.zon 改 version 而 metadata.zig 漏改 | P3 测试 1（constants match）会在 CI 失败 |
| C 头宏与 Zig 端 Capability 位不一致 | P3 测试 2（bit positions match）会在 CI 失败 |
| 调用方误解 capabilities==0 为"功能不可用" | C 头加注释明确"v1 stub，runtime 启动后填实" |
| v1.1 升级时破坏 ABI | 严格 append-only 规则，函数签名一旦发布不变 |
