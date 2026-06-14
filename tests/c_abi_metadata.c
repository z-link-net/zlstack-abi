// zlstack-abi/tests/c_abi_metadata.c
// C 端 ABI Metadata smoke test：
//   - static_assert 验证版本宏和能力位宏的值
//   - 运行时调用 zl_abi_version 验证输出参数
//   - 运行时调用 zl_capabilities 验证 v1 stub 返回 0

#include <assert.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>

// 链接 zlstack-abi 静态库（在 build.zig 中通过 linkLibrary 配置）
extern void zl_abi_version(uint32_t* out_major, uint32_t* out_minor, uint32_t* out_patch);
extern uint64_t zl_capabilities(void);
extern void zl_capabilities_set_override(uint64_t override_bits);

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

// 保留位默认 0，定义的能力位互不重叠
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

    // ===== 运行时：zl_capabilities v1 行为（默认 FROZEN = ZERO_COPY） =====
    uint64_t caps = zl_capabilities();
    assert(caps == ZL_ABI_CAP_ZERO_COPY);

    // override 测试
    zl_capabilities_set_override(ZL_ABI_CAP_AF_XDP);
    caps = zl_capabilities();
    assert((caps & ZL_ABI_CAP_ZERO_COPY) != 0);  // FROZEN 永远在
    assert((caps & ZL_ABI_CAP_AF_XDP)    != 0);  // override 加入
    zl_capabilities_set_override(0);
    caps = zl_capabilities();
    assert(caps == ZL_ABI_CAP_ZERO_COPY);  // override 清空

    printf("P3 C ABI Metadata test passed\n");
    printf("  ABI version: %u.%u.%u\n",
        ZLSTACK_ABI_VERSION_MAJOR,
        ZLSTACK_ABI_VERSION_MINOR,
        ZLSTACK_ABI_VERSION_PATCH);
    printf("  frozen capabilities: 0x%016llx (ZERO_COPY)\n", (unsigned long long)ZL_ABI_CAP_ZERO_COPY);
    return 0;
}
