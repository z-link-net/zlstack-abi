# P3: ABI Metadata 实现计划

> **面向 AI 代理的工作者：** 必需子技能：使用 superpowers:subagent-driven-development（推荐）或 superpowers:executing-plans 逐任务实现此计划。步骤使用复选框（`- [ ]`）语法来跟踪进度。

**目标：** 在 `zlstack-abi` 中添加 2 个 C ABI 入口点（`zl_abi_version` / `zl_capabilities`）及其完整测试，为未来的 ABI 协商预留接口。

**架构：** v1 stub 实现——version 硬编码、capabilities 永远返回 0。能力位按 4 语义域分组（后端/协议/优化/内部），append-only。C 宏与 Zig Capability 枚举 bit-for-bit 对齐，测试在 CI 强制校验。

**技术栈：** Zig 0.16.0、C11、`std.SemanticVersion`、enum(c_ulonglong)。

**前置文档：** [2026-06-13-abi-metadata-design.md](file:///root/work1/z-link-net/zlstack-abi/docs/superpowers/specs/2026-06-13-abi-metadata-design.md)

---

## 文件结构

| 文件 | 职责 |
|------|------|
| `zlstack-abi/src/metadata.zig` | version 常量 + `Capability` 枚举 + 2 export fn |
| `zlstack-abi/src/lib.zig` | re-export `metadata` 模块 |
| `zlstack-abi/include/zstack_abi.h` | 版本宏 + 能力位宏 + 2 函数声明 |
| `zlstack-abi/tests/c_abi_metadata.c` | C 端 static_assert + 运行时测试 |
| `zlstack-abi/build.zig` | 添加 `test-c` 步骤 |

---

## 任务 1：创建 `src/metadata.zig`（先 TDD 写测试）

**文件：**
- 创建：`zlstack-abi/src/metadata.zig`
- 修改：`zlstack-abi/src/lib.zig:8`（在 `pub const error_mod` 之前添加 `pub const metadata`）

- [ ] **步骤 1：在 `src/metadata.zig` 顶部写测试块（TDD 红色）**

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
const testing = std.testing;

// ===== 占位：TDD 红灯阶段，此处故意留空 =====
```

注意：占位文件只含 import，编译能过（没有未定义符号），但无 test 块。

- [ ] **步骤 2：在 `src/lib.zig` 添加 re-export**

打开 `src/lib.zig`，在 `pub const handle = @import("handle.zig");` 之后插入：

```zig
pub const metadata = @import("metadata.zig");
```

并在测试块添加：

```zig
test "lib re-exports metadata module" {
    _ = metadata;
}
```

- [ ] **步骤 3：运行 `zig build test` 验证编译通过（绿灯）**

```bash
cd /root/work1/z-link-net/zlstack-abi && zig build test --summary all
```

预期：编译通过，1 个新测试 `lib re-exports metadata module` 通过。

- [ ] **步骤 4：Commit**

```bash
git add src/metadata.zig src/lib.zig
git commit -m "feat(abi): add metadata.zig skeleton + lib re-export

P3 任务 1：创建 src/metadata.zig 骨架（含 import 占位），
在 src/lib.zig 添加 pub const metadata re-export。
TDD 红灯→绿灯：编译通过、re-export 测试通过。"
```

---

## 任务 2：在 `src/metadata.zig` 添加 Capability 枚举

**文件：**
- 修改：`zlstack-abi/src/metadata.zig`（在 import 之后、export fn 之前）

- [ ] **步骤 1：添加 Capability 枚举（先写测试）**

在 `src/metadata.zig` 顶部 import 之后，添加测试块：

```zig
// ============================================================================
// P3 测试：Capability 位与 C 头 ZL_ABI_CAP_* 一一对应
// ============================================================================

test "P3 capability: ZERO_COPY bit = 0" {
    try testing.expectEqual(@as(c_ulonglong, 1) << 0, @intFromEnum(metadata.Capability.ZERO_COPY));
}

test "P3 capability: AF_XDP bit = 1" {
    try testing.expectEqual(@as(c_ulonglong, 1) << 1, @intFromEnum(metadata.Capability.AF_XDP));
}

test "P3 capability: DPDK bit = 2" {
    try testing.expectEqual(@as(c_ulonglong, 1) << 2, @intFromEnum(metadata.Capability.DPDK));
}

test "P3 capability: TLS bit = 3" {
    try testing.expectEqual(@as(c_ulonglong, 1) << 3, @intFromEnum(metadata.Capability.TLS));
}

test "P3 capability: HTTP3_QUIC bit = 4" {
    try testing.expectEqual(@as(c_ulonglong, 1) << 4, @intFromEnum(metadata.Capability.HTTP3_QUIC));
}

test "P3 capability: TCP_FAST_OPEN bit = 8" {
    try testing.expectEqual(@as(c_ulonglong, 1) << 8, @intFromEnum(metadata.Capability.TCP_FAST_OPEN));
}

test "P3 capability: TCP_SACK bit = 9" {
    try testing.expectEqual(@as(c_ulonglong, 1) << 9, @intFromEnum(metadata.Capability.TCP_SACK));
}

test "P3 capability: BATCH_SEND bit = 10" {
    try testing.expectEqual(@as(c_ulonglong, 1) << 10, @intFromEnum(metadata.Capability.BATCH_SEND));
}

test "P3 capability: enum is c_ulonglong-sized" {
    try testing.expectEqual(@sizeOf(c_ulonglong), @sizeOf(metadata.Capability));
    try testing.expectEqual(@as(usize, 8), @sizeOf(metadata.Capability));
}
```

- [ ] **步骤 2：运行测试，验证失败**

```bash
cd /root/work1/z-link-net/zlstack-abi && zig build test --summary all
```

预期：编译失败，错误 `no member named 'ZERO_COPY' in 'struct @"'metadata.zig"'`。

- [ ] **步骤 3：实现 Capability 枚举**

在测试块**之前**添加实现：

```zig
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
};
```

- [ ] **步骤 4：运行测试验证通过**

```bash
cd /root/work1/z-link-net/zlstack-abi && zig build test --summary all
```

预期：9 个新 P3 capability 测试全部通过。

- [ ] **步骤 5：Commit**

```bash
git add src/metadata.zig
git commit -m "feat(abi): P3 Capability enum with bit positions

新增 9 个能力位（后端 5 个 + 协议 3 个 + 枚举大小 1 个）。
每个位与 C 头 ZL_ABI_CAP_* bit-for-bit 对齐，9 个 test 强制校验。
enum(c_ulonglong) 大小 8 字节，与 C ABI u64 一致。"
```

---

## 任务 3：在 `src/metadata.zig` 添加 version 常量

**文件：**
- 修改：`zlstack-abi/src/metadata.zig`

- [ ] **步骤 1：添加 version 常量测试**

在 Capability 测试块之后添加：

```zig
// ============================================================================
// P3 测试：version 常量与 C 头 ZLSTACK_ABI_VERSION_* 同步
// ============================================================================

test "P3 version: major = 0" {
    try testing.expectEqual(@as(u32, 0), metadata.version.major);
}

test "P3 version: minor = 1" {
    try testing.expectEqual(@as(u32, 1), metadata.version.minor);
}

test "P3 version: patch = 0" {
    try testing.expectEqual(@as(u32, 0), metadata.version.patch);
}
```

- [ ] **步骤 2：运行测试，验证失败**

```bash
cd /root/work1/z-link-net/zlstack-abi && zig build test --summary all
```

预期：编译失败，错误 `no member named 'version' in 'struct @"'metadata.zig"'`。

- [ ] **步骤 3：实现 version 常量**

在 Capability 枚举之前、测试块之前添加：

```zig
/// v1 ABI 版本号（单一真相源：build.zig.zon）
/// **重要**：修改时必须同步更新 build.zig.zon 和 include/zstack_abi.h
pub const version: std.SemanticVersion = .{
    .major = 0,
    .minor = 1,
    .patch = 0,
};
```

- [ ] **步骤 4：运行测试验证通过**

```bash
cd /root/work1/z-link-net/zlstack-abi && zig build test --summary all
```

预期：3 个新 P3 version 测试通过。

- [ ] **步骤 5：Commit**

```bash
git add src/metadata.zig
git commit -m "feat(abi): P3 version constant (0.1.0)

与 build.zig.zon: version = \"0.1.0\" 同步。
3 个 test 强制 major/minor/patch 验证。"
```

---

## 任务 4：实现 `zl_abi_version` 函数

**文件：**
- 修改：`zlstack-abi/src/metadata.zig`

- [ ] **步骤 1：添加 zl_abi_version 测试**

在 version 测试块之后添加：

```zig
// ============================================================================
// P3 测试：zl_abi_version 输出参数行为
// ============================================================================

test "P3 zl_abi_version: writes to all 3 out args" {
    var major: u32 = 99;
    var minor: u32 = 99;
    var patch: u32 = 99;
    zl_abi_version(&major, &minor, &patch);
    try testing.expectEqual(metadata.version.major, major);
    try testing.expectEqual(metadata.version.minor, minor);
    try testing.expectEqual(metadata.version.patch, patch);
}

test "P3 zl_abi_version: tolerates null out args" {
    // 全部传 null 不应 panic
    zl_abi_version(null, null, null);
    // 部分 null 也不应 panic
    var major: u32 = 0;
    zl_abi_version(&major, null, null);
    try testing.expectEqual(metadata.version.major, major);
}
```

- [ ] **步骤 2：运行测试，验证失败**

```bash
cd /root/work1/z-link-net/zlstack-abi && zig build test --summary all
```

预期：编译失败，错误 `undeclared identifier 'zl_abi_version'`。

- [ ] **步骤 3：实现 zl_abi_version**

在 Capability 枚举和 version 常量之后添加：

```zig
/// 输出 ABI 版本号到 out_* 指针（任一可为 null）
/// 调用方语义：
///   - 传 null 表示不关心该段
///   - 传非 null 指针必须可写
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
```

- [ ] **步骤 4：运行测试验证通过**

```bash
cd /root/work1/z-link-net/zlstack-abi && zig build test --summary all
```

预期：2 个新 P3 zl_abi_version 测试通过。

- [ ] **步骤 5：Commit**

```bash
git add src/metadata.zig
git commit -m "feat(abi): P3 zl_abi_version() C export

输出参数语义（与 Linux uname() 风格一致）：
- 任一 out_* 可传 null（表示不关心该段）
- 传非 null 指针必须可写

v1 实现：硬编码 version 字段值。2 个 test 验证 3 输出参数 + null 容忍。"
```

---

## 任务 5：实现 `zl_capabilities` 函数（v1 stub）

**文件：**
- 修改：`zlstack-abi/src/metadata.zig`

- [ ] **步骤 1：添加 zl_capabilities 测试**

在 zl_abi_version 测试块之后添加：

```zig
// ============================================================================
// P3 测试：zl_capabilities v1 stub 行为
// ============================================================================

test "P3 zl_capabilities: v1 stub returns 0" {
    try testing.expectEqual(@as(u64, 0), zl_capabilities());
}
```

- [ ] **步骤 2：运行测试，验证失败**

```bash
cd /root/work1/z-link-net/zlstack-abi && zig build test --summary all
```

预期：编译失败，错误 `undeclared identifier 'zl_capabilities'`。

- [ ] **步骤 3：实现 zl_capabilities（stub）**

在 zl_abi_version 之后添加：

```zig
/// 返回能力位掩码
/// v1: stub — 永远返回 0
/// v1.1: runtime 启动后填实（需要 runtime 介入，超出 ABI 层职责）
pub export fn zl_capabilities() callconv(.c) u64 {
    return 0;
}
```

- [ ] **步骤 4：运行测试验证通过**

```bash
cd /root/work1/z-link-net/zlstack-abi && zig build test --summary all
```

预期：1 个新 P3 zl_capabilities 测试通过。

- [ ] **步骤 5：Commit**

```bash
git add src/metadata.zig
git commit -m "feat(abi): P3 zl_capabilities() C export (v1 stub)

v1 实现：永远返回 0。
v1.1 待办：runtime 启动后填实（需 runtime 介入，超出 ABI 层职责）。
1 个 test 验证 v1 stub 行为。"
```

---

## 任务 6：在 C 头 `include/zstack_abi.h` 添加宏和函数声明

**文件：**
- 修改：`zlstack-abi/include/zstack_abi.h`（在 Forbidden 章节之前，找 `#endif` 之前）

- [ ] **步骤 1：在 C 头文件顶部之后、Error Codes 之前添加版本宏**

打开 `include/zstack_abi.h`，在 `#ifdef __cplusplus extern "C" {` 之后、`Error Codes` 章节之前，插入：

```c
/* ============================================================================
 * ABI Metadata
 *
 * v1 ABI 协商接口（预留）：
 *   - zl_abi_version:    输出语义化 semver 版本号（major/minor/patch）
 *   - zl_capabilities:   返回 64 位能力位掩码
 *
 * v1 实现状态：
 *   - version: 硬编码 (0, 1, 0)，与 build.zig.zon 同步
 *   - capabilities: stub — 永远返回 0（runtime 启动后填实，v1.1 待办）
 * ============================================================================ */

/* v1 ABI 版本号（与 build.zig.zon 同步） */
#define ZLSTACK_ABI_VERSION_MAJOR 0
#define ZLSTACK_ABI_VERSION_MINOR 1
#define ZLSTACK_ABI_VERSION_PATCH 0

/* 能力位（按语义域分组，bit 位置一旦发布永不复用） */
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

- [ ] **步骤 2：验证 C 头文件能被编译（无语法错误）**

```bash
cd /root/work1/z-link-net/zlstack-abi && echo '#include "include/zstack_abi.h"' | cc -E -x c - | tail -3
```

预期：无错误，stdout 显示包含 ABI Metadata 章节。

- [ ] **步骤 3：Commit**

```bash
git add include/zstack_abi.h
git commit -m "feat(abi): C header metadata macros + function decls

新增 3 个 ZLSTACK_ABI_VERSION_* 宏（major/minor/patch）。
新增 8 个 ZL_ABI_CAP_* 能力位宏（后端 5 + 协议 3）。
新增 2 个函数声明（zl_abi_version / zl_capabilities）。
bit 位置与 Zig 端 Capability 枚举一一对应，append-only。"
```

---

## 任务 7：创建 C 端测试 `tests/c_abi_metadata.c`

**文件：**
- 创建：`zlstack-abi/tests/c_abi_metadata.c`

- [ ] **步骤 1：创建 C 测试文件**

```c
// zlstack-abi/tests/c_abi_metadata.c
// C 端 ABI Metadata smoke test：
//   - static_assert 验证版本宏和能力位宏的值
//   - 运行时调用 zl_abi_version 验证输出参数
//   - 运行时调用 zl_capabilities 验证 v1 stub 返回 0

#include <assert.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>

// 链接 zig 编译产物（在 build.zig 中配置）
extern void zl_abi_version(uint32_t* out_major, uint32_t* out_minor, uint32_t* out_patch);
extern uint64_t zl_capabilities(void);

// ===== 编译期断言：版本宏值 =====
static_assert(ZLSTACK_ABI_VERSION_MAJOR == 0, "ABI MAJOR mismatch");
static_assert(ZLSTACK_ABI_VERSION_MINOR == 1, "ABI MINOR mismatch");
static_assert(ZLSTACK_ABI_VERSION_PATCH == 0, "ABI PATCH mismatch");

// ===== 编译期断言：能力位宏值（与 Zig 端 Capability 枚举 bit-for-bit） =====
static_assert(ZL_ABI_CAP_ZERO_COPY     == (1ULL <<  0), "ZERO_COPY bit");
static_assert(ZL_ABI_CAP_AF_XDP        == (1ULL <<  1), "AF_XDP bit");
static_assert(ZL_ABI_CAP_DPDK          == (1ULL <<  2), "DPDK bit");
static_assert(ZL_ABI_CAP_TLS           == (1ULL <<  3), "TLS bit");
static_assert(ZL_ABI_CAP_HTTP3_QUIC    == (1ULL <<  4), "HTTP3_QUIC bit");
static_assert(ZL_ABI_CAP_TCP_FAST_OPEN == (1ULL <<  8), "TCP_FAST_OPEN bit");
static_assert(ZL_ABI_CAP_TCP_SACK      == (1ULL <<  9), "TCP_SACK bit");
static_assert(ZL_ABI_CAP_BATCH_SEND    == (1ULL << 10), "BATCH_SEND bit");

// 保留位默认 0
static_assert((ZL_ABI_CAP_ZERO_COPY & ZL_ABI_CAP_AF_XDP) == 0, "ZERO_COPY and AF_XDP must not overlap");
static_assert((ZL_ABI_CAP_AF_XDP & ZL_ABI_CAP_DPDK) == 0, "AF_XDP and DPDK must not overlap");
static_assert((ZL_ABI_CAP_TCP_FAST_OPEN & ZL_ABI_CAP_TLS) == 0, "protocol and backend bits must not overlap");

int main(void) {
    // ===== 运行时：zl_abi_version 行为 =====
    uint32_t major = 99, minor = 99, patch = 99;
    zl_abi_version(&major, &minor, &patch);
    assert(major == ZLSTACK_ABI_VERSION_MAJOR);
    assert(minor == ZLSTACK_ABI_VERSION_MINOR);
    assert(patch == ZLSTACK_ABI_VERSION_PATCH);

    // null 容忍
    zl_abi_version(NULL, NULL, NULL);  // 不应 crash
    zl_abi_version(&major, NULL, NULL);
    assert(major == ZLSTACK_ABI_VERSION_MAJOR);

    // ===== 运行时：zl_capabilities v1 stub 行为 =====
    uint64_t caps = zl_capabilities();
    assert(caps == 0);

    printf("P3 C ABI Metadata test passed\n");
    printf("  ABI version: %u.%u.%u\n", ZLSTACK_ABI_VERSION_MAJOR, ZLSTACK_ABI_VERSION_MINOR, ZLSTACK_ABI_VERSION_PATCH);
    printf("  capabilities: 0x%016llx (v1 stub)\n", (unsigned long long)caps);
    return 0;
}
```

- [ ] **步骤 2：Commit**

```bash
git add tests/c_abi_metadata.c
git commit -m "test(abi): P3 C ABI Metadata smoke test

static_assert 验证 3 个版本宏 + 8 个能力位宏 + 位不重叠。
运行时验证 zl_abi_version 输出参数 + null 容忍。
运行时验证 zl_capabilities v1 stub 永远返回 0。"
```

---

## 任务 8：在 `build.zig` 添加 `test-c` 步骤

**文件：**
- 修改：`zlstack-abi/build.zig`

- [ ] **步骤 1：读取当前 build.zig**

```bash
cd /root/work1/z-link-net/zlstack-abi && cat build.zig
```

- [ ] **步骤 2：在 build.zig 添加 test-c 步骤**

打开 `build.zig`，在 `b.installArtifact(lib);` 之后添加：

```zig
    // C 端 ABI Metadata smoke test
    const c_metadata_test = b.addTest(.{
        .root_source_file = b.path("tests/c_abi_metadata.c"),
        .target = target,
        .optimize = optimize,
    });
    // 链接 ABI library（获取 zl_abi_version / zl_capabilities 符号）
    c_metadata_test.linkLibrary(lib);
    c_metadata_test.linkLibC();
    const run_c_metadata = b.addRunArtifact(c_metadata_test);
    const c_metadata_step = b.step("test-c", "Run C ABI Metadata smoke test");
    c_metadata_step.dependOn(&run_c_metadata.step);
    test_step.dependOn(&run_c_metadata.step);
```

- [ ] **步骤 3：运行 test-c 验证**

```bash
cd /root/work1/z-link-net/zlstack-abi && zig build test-c --summary all
```

预期：编译 + 运行通过，输出 `P3 C ABI Metadata test passed` 和版本号/能力位。

- [ ] **步骤 4：运行完整 test 验证**

```bash
cd /root/work1/z-link-net/zlstack-abi && zig build test --summary all
```

预期：Zig 测试 + C 测试全部通过。

- [ ] **步骤 5：Commit**

```bash
git add build.zig
git commit -m "build(abi): add test-c step for ABI Metadata

链接 zlstack-abi library 以获取 zl_abi_version / zl_capabilities 符号。
test step 依赖 test-c，使 zig build test 一次性跑完 Zig + C 测试。"
```

---

## 任务 9：跨模块集成验证

**文件：** 无文件修改

- [ ] **步骤 1：验证 zlstack-sdk 不受影响（zabi 间接 re-export metadata）**

```bash
cd /root/work1/z-link-net/zlstack-sdk && zig build test --summary all
```

预期：36/36 测试通过，0 错误。

- [ ] **步骤 2：验证 zlstack 不受影响**

```bash
cd /root/work1/z-link-net/zlstack && zig build test --summary all
```

预期：160/160 测试通过，0 错误。

- [ ] **步骤 3：验证 zlcore 不受影响**

```bash
cd /root/work1/z-link-net/zlcore && zig build test --summary all
```

预期：0 错误（即使无 test 也要编译通过）。

- [ ] **步骤 4：验证 zlwebserver 不受影响**

```bash
cd /root/work1/z-link-net/zlwebserver && zig build --summary all
```

预期：编译通过。

- [ ] **步骤 5：如发现破坏，在 zlstack-abi 中修复并重新 commit**

不修改下游模块（zabi 是 source of truth，下游必须适配）。如 zabi 编译失败，仅修复 zabi。

---

## 任务 10：README 文档更新（如有 ABI 章节）

**文件：**
- 修改：`zlstack-abi/README.md`（如存在 ABI 章节）

- [ ] **步骤 1：检查 README 是否存在**

```bash
ls -la /root/work1/z-link-net/zlstack-abi/README.md 2>/dev/null && echo "exists" || echo "no README"
```

- [ ] **步骤 2（如存在 README）：在 ABI 章节添加 metadata 说明**

打开 README，找到 ABI / Version / Metadata 相关章节，添加：

```markdown
## ABI Metadata (P3, v1.0+)

zlstack-abi 提供 2 个运行时入口点用于 ABI 协商：

### zl_abi_version
```c
void zl_abi_version(uint32_t* out_major, uint32_t* out_minor, uint32_t* out_patch);
```
输出 ABI 版本号（语义化 semver）。任一 out_* 可为 NULL（表示不关心该段）。

### zl_capabilities
```c
uint64_t zl_capabilities(void);
```
返回 64 位能力位掩码。v1 stub 永远返回 0。bit 位置一旦发布永不复用。

能力位定义见 `include/zstack_abi.h` 中的 `ZL_ABI_CAP_*` 宏。
```

- [ ] **步骤 3：Commit**

```bash
git add README.md
git commit -m "docs(abi): README P3 metadata section

新增 zl_abi_version / zl_capabilities 函数说明，
能力位定义引导用户查阅 zstack_abi.h。"
```

（如 README 不存在，跳过此任务）

---

## 自检

- [x] **规格覆盖度**：浏览设计规格的 8 个章节
  - §1 背景 → 任务 1 创建骨架
  - §2 架构 → 任务 1-2 文件结构
  - §3 C ABI 表面 → 任务 6（C 头宏+函数声明）
  - §4 Zig 实现 → 任务 2-5（Capability、version、2 个函数）
  - §5 测试 → 任务 2-5（Zig 测试内嵌）+ 任务 7（C 测试）+ 任务 8（test-c step）
  - §6 迁移 → 已在设计规格中说明（v1 stub）
  - §7 范围边界 → 任务 9 验证下游无影响
  - §8 风险 → 任务 9-10 缓解
- [x] **占位符扫描**：无 TODO/待定/FIXME/TBD
- [x] **类型一致性**：
  - `Capability.ZERO_COPY` 全部任务一致
  - `version.major/minor/patch` 全部任务一致
  - `zl_abi_version(major, minor, patch)` 参数顺序 Zig + C 一致
  - `zl_capabilities() -> u64` Zig + C 一致
- [x] **TDD 顺序**：每个 Zig 任务都是"先测试→验证失败→实现→验证通过"

---

## 执行交接

**计划已完成并保存到** `docs/superpowers/plans/2026-06-13-abi-metadata.md`。

**两种执行方式：**

1. **子代理驱动（推荐）** - 每个任务调度一个新的子代理，任务间进行审查，快速迭代
2. **内联执行** - 在当前会话中使用 executing-plans 执行任务，批量执行并设有检查点

选哪种方式？
