#!/usr/bin/env python3
"""Fail closed when contract literals escape the generated contract module.

The manifest is authoritative. Source code must consume
`zlstack_abi.contract` (Zig) or `zstack_abi_contract.h` (C). Tests, docs and
the generated/manifest files are exempt.
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from dataclasses import dataclass
from pathlib import Path

MAGIC_PATTERNS = [
    ("ipc_magic", re.compile(r"0x5A4C5354", re.IGNORECASE)),
    ("shm_control_magic", re.compile(r"0x5A4C5343", re.IGNORECASE)),
    ("mgmt_magic", re.compile(r"0x5A4C4D47", re.IGNORECASE)),
    ("shm_pool_magic", re.compile(r"0x5A4C5350", re.IGNORECASE)),
]
PATH_PATTERNS = [
    ("app_ipc_path", re.compile(r'"/var/run/zlstack\.sock"')),
    ("mgmt_path", re.compile(r'"/var/run/zlstack-mgmt\.sock"')),
    ("proc_path", re.compile(r'"/var/run/zlstack/"')),
]
PATTERNS = MAGIC_PATTERNS + PATH_PATTERNS
SOURCE_SUFFIXES = {".zig", ".h", ".c", ".cc", ".cpp", ".py", ".js", ".rs", ".go"}
SKIP_DIRS = {
    ".git",
    ".zig-cache",
    "zig-out",
    ".workdata",
    "target",
    "node_modules",
    "__pycache__",
    "results",
    "vendor",
}
EXEMPT_PARTS = {
    "contract",
    "tests",
    "test",
    "docs",
    "zldoc",
    "examples",
}


@dataclass(frozen=True)
class Violation:
    file: str
    pattern: str
    line: int
    text: str


def workspace_root() -> Path:
    return Path(__file__).resolve().parents[3]


def is_exempt(path: Path, root: Path) -> bool:
    relative = path.relative_to(root)
    parts = set(relative.parts)
    if parts & EXEMPT_PARTS:
        return True
    name = path.name
    if name.endswith("_test.zig") or name.startswith("test_"):
        return True
    if name in {"README.md", "AGENTS.md"}:
        return True
    if relative.as_posix().startswith("zlstack-abi/contract/"):
        return True
    if relative.as_posix() in {
        "zlstack-abi/src/contract_generated.zig",
        "zlstack-abi/include/zstack_abi_contract.h",
        "zlstack-sdk/bindings/python/zlstack_contract.py",
        "zlstack-sdk/bindings/nodejs/zlstack_contract.js",
        "zlstack-sdk/bindings/rust/src/contract.rs",
        "zlstack-sdk/bindings/go/contract.go",
    }:
        return True
    return False


def iter_sources(root: Path):
    for path in root.rglob("*"):
        if not path.is_file():
            continue
        if path.suffix not in SOURCE_SUFFIXES:
            continue
        if any(part in SKIP_DIRS for part in path.parts):
            continue
        if is_exempt(path, root):
            continue
        yield path


def scan(root: Path) -> list[Violation]:
    violations: list[Violation] = []
    for path in iter_sources(root):
        try:
            text = path.read_text(encoding="utf-8")
        except UnicodeDecodeError:
            continue
        for line_no, line in enumerate(text.splitlines(), start=1):
            stripped = line.lstrip()
            if stripped.startswith("//") or stripped.startswith("#"):
                continue
            for name, pattern in PATTERNS:
                if pattern.search(line):
                    violations.append(
                        Violation(
                            file=path.relative_to(root).as_posix(),
                            pattern=name,
                            line=line_no,
                            text=line.strip(),
                        )
                    )
    return violations


def load_baseline(path: Path) -> dict[tuple[str, str], int]:
    if not path.exists():
        return {}
    data = json.loads(path.read_text(encoding="utf-8"))
    entries = data.get("entries", [])
    baseline: dict[tuple[str, str], int] = {}
    for entry in entries:
        key = (entry["file"], entry["pattern"])
        baseline[key] = max(baseline.get(key, 0), int(entry.get("count", 1)))
    return baseline


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=None, help="workspace root")
    parser.add_argument(
        "--baseline",
        type=Path,
        default=None,
        help="baseline JSON (default: zlstack-abi/contract/lint_baseline.json)",
    )
    args = parser.parse_args()

    root = (args.root or workspace_root()).resolve()
    baseline_path = args.baseline or root / "zlstack-abi/contract/lint_baseline.json"
    baseline = load_baseline(baseline_path)

    violations = scan(root)
    counts: dict[tuple[str, str], int] = {}
    for violation in violations:
        key = (violation.file, violation.pattern)
        counts[key] = counts.get(key, 0) + 1

    unexpected = {
        key: count
        for key, count in counts.items()
        if count > baseline.get(key, 0)
    }
    if unexpected:
        print("contract literal violations (consume the generated contract instead):", file=sys.stderr)
        for violation in violations:
            key = (violation.file, violation.pattern)
            if key in unexpected:
                print(
                    f"  {violation.file}:{violation.line}: {violation.pattern}: {violation.text}",
                    file=sys.stderr,
                )
        print(
            "allowed locations: zlstack-abi/contract/, generated files, tests, docs, examples",
            file=sys.stderr,
        )
        return 1

    print(f"contract literal lint passed ({len(violations)} baselined, 0 new)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
