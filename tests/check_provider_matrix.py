#!/usr/bin/env python3
"""Provider 符号矩阵一致性检查（P1 修复的防回归门禁）。

背景：历史上 zstack_abi.h 声明的运行时 API 使用 zlstack_* 前缀，但没有任何
provider 导出对应符号（契约/实现断层，整改台账 F07）。本脚本静态校验：

  1. 头文件中声明的每个运行时 API（zstack_* 前缀函数）必须至少被一个真实
     provider 导出：
       - embedded provider: ../zlstack/src/abi/zstack_exports.zig
       - client  provider:  ../zlstack-sdk/src/client.zig
  2. 头文件不得残留任何 zlstack_<verb>( 形式的运行时 API 声明
     （zlstack_error_t 等类型名不在检查范围）。
  3. client-only 符号组（零拷贝借用 5 件套）必须由 client provider 提供。

sibling 仓库不存在时输出 SKIP 并返回 0（本仓独立 CI 不因外部缺失失败）。
"""

import argparse
import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path

ABI_ROOT = Path(__file__).resolve().parent.parent
HEADER = ABI_ROOT / "include" / "zstack_abi.h"
EMBEDDED_PROVIDER = ABI_ROOT.parent / "zlstack" / \
    "src" / "abi" / "zstack_exports.zig"
CLIENT_PROVIDER = ABI_ROOT.parent / "zlstack-sdk" / "src" / "client.zig"

# client provider 独有的零拷贝借用符号组
CLIENT_ONLY = {
    "zstack_recv_zerocopy",
    "zstack_buf_release_slice",
    "zstack_buf_release_slice_batch",
    "zstack_alloc_tx_buf",
    "zstack_send_commit",
}

# 类型名白名单：以这些后缀结尾的 zlstack_* 是合法 typedef，不是运行时 API
TYPE_SUFFIXES = re.compile(
    r"^zlstack_(error_t|handle_t|listener_t|conn_t|udp_t|event_type_t|"
    r"event_t|config_t|buf_t|shm_desc_t|ip_addr_t|address_family_t|"
    r"socket_addr_t|packet_flags_t|.*_t)$"
)


def header_declared_functions(text: str) -> set[str]:
    """提取 C 声明形式 `ret zstack_name(args);` 的函数名。"""
    names = set()
    for m in re.finditer(r"^\s*[A-Za-z_][A-Za-z0-9_ *\t]*\b(zstack_[a-z0-9_]+)\s*\(", text, re.M):
        names.add(m.group(1))
    # typedef 回调名不是函数
    names.discard("zstack_shutdown_cb_t")
    names.discard("zstack_log_cb_t")
    return names


def header_stale_zlstack_api(text: str) -> set[str]:
    """检测残留的 zlstack_<verb>( 运行时声明（排除类型名与注释行）。"""
    stale = set()
    for m in re.finditer(r"\bzlstack_([a-z][a-z0-9_]*)\s*\(", text):
        full = "zlstack_" + m.group(1)
        if TYPE_SUFFIXES.match(full):
            continue
        stale.add(full)
    return stale


def zig_exported_functions(path: Path) -> set[str]:
    text = path.read_text(encoding="utf-8")
    return set(re.findall(r"export\s+fn\s+(zstack_[A-Za-z0-9_]+)", text))


def zig_exported_functions_tree(source_dir: Path) -> set[str]:
    """收集 provider 源码树（排除测试文件）导出的 zstack_* 符号。"""
    names: set[str] = set()
    for path in sorted(source_dir.rglob("*.zig")):
        if path.name.endswith("_test.zig"):
            continue
        names |= zig_exported_functions(path)
    return names


EMBEDDED_LIB = ABI_ROOT.parent / "zlstack" / "zig-out" / "lib" / "libzlstack.so"
CLIENT_LIB = ABI_ROOT.parent / "zlstack-sdk" / "zig-out" / "lib" / "libzlstack_sdk.so"
ARTIFACT_PROBE_C = ABI_ROOT / "tests" / "provider_artifact_probe.c"


def verify_provider_artifacts(embedded_lib: Path, client_lib: Path, zig_exe: str) -> list[str]:
    """Compile, link, and run representative C ABI calls against built shared libraries."""
    failures: list[str] = []
    targets = (
        ("embedded", embedded_lib, "-DEMBEDDED_PROVIDER", "zlstack"),
        ("client", client_lib, "-DCLIENT_PROVIDER", "zlstack_sdk"),
    )
    with tempfile.TemporaryDirectory(prefix="abi-provider-probe-", dir="/tmp") as scratch:
        for role, lib_path, macro, link_name in targets:
            if not lib_path.is_file():
                failures.append(f"{role} artifact missing: {lib_path}")
                continue
            exe = Path(scratch) / f"probe_{role}"
            cmd = [
                zig_exe, "cc", "-std=c11", "-Wall", "-Wextra", "-Werror",
                macro, f"-I{ABI_ROOT / 'include'}",
                str(ARTIFACT_PROBE_C),
                f"-L{lib_path.parent}", f"-Wl,-rpath,{lib_path.parent}",
                f"-l{link_name}", "-o", str(exe),
            ]
            comp = subprocess.run(cmd, capture_output=True, text=True)
            if comp.returncode != 0:
                failures.append(f"{role} link failed: {comp.stderr.strip()}")
                continue
            env = {**os.environ, "ZLSTACK_BACKEND": "tap", "ZLSTACK_ENABLE_AF_XDP": "0"}
            run = subprocess.run([str(exe)], env=env, capture_output=True, text=True)
            if run.returncode != 0:
                failures.append(f"{role} probe exited {run.returncode}: {run.stdout.strip()} {run.stderr.strip()}")
                continue
            print(run.stdout.strip())
    return failures


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--strict", action="store_true", help="require both sibling providers")
    parser.add_argument("--verify-artifacts", action="store_true", help="compile, link, and run C probes against built provider .so artifacts")
    parser.add_argument("--embedded-lib", type=Path, default=EMBEDDED_LIB)
    parser.add_argument("--client-lib", type=Path, default=CLIENT_LIB)
    parser.add_argument("--zig", default="zig")
    args = parser.parse_args()
    strict = args.strict
    header_text = HEADER.read_text(encoding="utf-8")
    declared = header_declared_functions(header_text)
    if not declared:
        print("FAIL: 头文件未解析出任何 zstack_* 运行时声明（检查解析逻辑）")
        return 1

    stale = header_stale_zlstack_api(header_text)
    if stale:
        print("FAIL: 头文件残留无提供者的 zlstack_* 运行时声明:")
        for name in sorted(stale):
            print(f"  - {name}")
        return 1

    have_embedded = EMBEDDED_PROVIDER.is_file()
    have_client = CLIENT_PROVIDER.is_file()
    if not (have_embedded or have_client):
        if strict:
            print("FAIL(--strict): sibling provider 仓库均不存在，严格模式要求 provider 在场")
            return 1
        print("SKIP: sibling provider 仓库均不存在，跳过矩阵校验")
        return 0
    if strict:
        # 严格模式（独立 CI）：两个 provider 必须均在，否则契约无法完整验证。
        missing = []
        if not have_embedded:
            missing.append(f"embedded({EMBEDDED_PROVIDER})")
        if not have_client:
            missing.append(f"client({CLIENT_PROVIDER})")
        if missing:
            print("FAIL(--strict): 缺少 provider: " + ", ".join(missing))
            return 1

    embedded = zig_exported_functions(
        EMBEDDED_PROVIDER) if have_embedded else set()
    client = zig_exported_functions_tree(CLIENT_PROVIDER.parent) if have_client else set()

    failures = []
    for name in sorted(declared):
        if name in CLIENT_ONLY:
            if have_client and name not in client:
                failures.append(
                    f"{name}: 声明为 client-only，但 client provider 未导出")
            continue
        providers = set()
        if have_embedded and name in embedded:
            providers.add("embedded")
        if have_client and name in client:
            providers.add("client")
        if not providers:
            # 非严格模式仅在两个 provider 均在时才判定断层（单侧在场时宁不误报）；
            # 严格模式下任何未对齐声明都是断层。
            if strict or (have_embedded and have_client):
                failures.append(f"{name}: 头文件声明但 provider 均未导出")

    if failures:
        print("FAIL: provider 符号矩阵断层:")
        for f in failures:
            print(f"  - {f}")
        return 1

    scope = []
    if have_embedded:
        scope.append(f"embedded={len(embedded)}")
    if have_client:
        scope.append(f"client={len(client)}")
    print(
        f"PASS: 头文件 {len(declared)} 个运行时声明均与 provider 导出对齐"
        f"（{', '.join(scope)}）"
    )
    if args.verify_artifacts:
        art_failures = verify_provider_artifacts(args.embedded_lib, args.client_lib, args.zig)
        if art_failures:
            print("FAIL: provider 产物级 C 调用验证失败:")
            for f in art_failures:
                print(f"  - {f}")
            return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
