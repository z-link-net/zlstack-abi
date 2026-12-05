#!/usr/bin/env python3
"""跨仓 Zig 编写风格 ratchet 检查。

只检查可静态判定、误报低的规则；权威基线位于本脚本同目录。
独立 checkout 以 ABI 的父目录作为工作区，也可显式传 --workspace-root。
规则自 2026-11-09 起冻结为 0：任一仓出现 1 次即失败。
`--update-baseline` 在存在非零计数时会拒绝写入，防止把违规写进基线。
行内标记 `allow-debug-print` / `unreachable-proof` / `allow-code-comment`
允许出现在违规行的同一行或紧邻上一行。
用法：
    python3 scripts/check_style.py                 # 全仓校验
    python3 scripts/check_style.py --project zlcore  # 单仓校验（build.zig 使用）
    python3 scripts/check_style.py --update-baseline # 仅全仓、且要求全零
    python3 scripts/check_style.py --verbose       # 打印违规位置
    python3 scripts/check_style.py --force --update-baseline  # 仅限结构变更
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from dataclasses import dataclass, field
from datetime import datetime, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
BASELINE = Path(__file__).resolve().with_name("style_baseline.json")

PROJECTS = [
    "zlink",
    "zlstack",
    "zlcore",
    "zlquic",
    "zlwebserver",
    "zlbench",
    "zlstack-abi",
    "zlstack-sdk",
    "zlstack-cli",
    "zldns",
]

SKIP_DIRS = {".git", ".zig-cache", "zig-out", "zig-pkg", "vendor", "node_modules", "docs", ".workdata"}

# Legacy files whose existing snake_case helpers are grandfathered by
# docs/coding-conventions.md §6/§7. New snake_case functions elsewhere fail the
# ratchet.
SNAKE_ALLOWLIST = (
    "zlwebserver/src/core/worker.zig",
    "zlwebserver/src/handler/static.zig",
    "zlcore/src/impl/posix/socket.zig",
    "zlquic/src/transport_provider.zig",
    "zlquic/src/engine/ngtcp2/crypto.zig",
    "zlstack/src/runtime/app/app_io_lane.zig",
    "zlstack/src/runtime/datapath/lane_rx_handoff.zig",
    "zlstack/src/abi/perf_api.zig",
    "zlstack/src/backend/af_xdp/main.zig",
)

CATEGORIES = [
    "bare_catch",
    "catch_unreachable",
    "debug_print",
    "snake_function",
    "test_without_colon",
    "todo_without_owner",
    "commented_code",
]


@dataclass
class Finding:
    project: str
    category: str
    path: Path
    line: int
    text: str


@dataclass
class Result:
    counts: dict[str, dict[str, int]] = field(default_factory=dict)
    findings: list[Finding] = field(default_factory=list)

    def add(self, project: str, category: str, path: Path, line: int, text: str) -> None:
        self.counts.setdefault(project, {}).setdefault(category, 0)
        self.counts[project][category] += 1
        self.findings.append(Finding(project, category, path, line, text))


def is_test_file(path: Path) -> bool:
    name = path.name
    if name.endswith("_test.zig"):
        return True
    if "tests" in path.parts:
        return True
    if name.startswith("test_") and name.endswith(".zig"):
        return True
    return False


def iter_zig_files(project: str, project_dir: Path | None = None):
    base = project_dir.resolve() if project_dir is not None else (ROOT / project)
    if not base.is_dir():
        raise ValueError(f"project not found: {base}")
    files = [
        path for path in base.rglob("*.zig")
        if not any(part in SKIP_DIRS for part in path.relative_to(base).parts)
    ]
    if not any(path.relative_to(base).parts[0] == "src" for path in files):
        raise ValueError(f"project has no Zig source under src/: {base}")
    yield from files


def scan_source(text: str, keep_comments: bool) -> str:
    """单遍扫描：正确处理注释、字符串、字符与 Zig 多行字符串。

    keep_comments=False 返回纯代码；True 保留注释但移除字符串/字符。
    """
    out: list[str] = []
    i = 0
    n = len(text)
    line_start = True
    while i < n:
        c = text[i]
        if c == "/" and i + 1 < n and text[i + 1] == "/":
            j = text.find("\n", i)
            if j == -1:
                if keep_comments:
                    out.append(text[i:])
                break
            if keep_comments:
                out.append(text[i:j])
            out.append("\n")
            i = j + 1
            line_start = True
            continue
        if line_start and c == "\\" and i + 1 < n and text[i + 1] == "\\":
            j = text.find("\n", i)
            if j == -1:
                break
            out.append("\n")
            i = j + 1
            line_start = True
            continue
        if c == '"':
            i += 1
            while i < n:
                if text[i] == "\\":
                    i += 2
                    continue
                if text[i] == '"':
                    i += 1
                    break
                i += 1
            line_start = False
            continue
        if c == "'":
            i += 1
            while i < n:
                if text[i] == "\\":
                    i += 2
                    continue
                if text[i] == "'":
                    i += 1
                    break
                i += 1
            line_start = False
            continue
        out.append(c)
        line_start = c == "\n" or (line_start and c in " \t")
        i += 1
    return "".join(out)


def code_only(text: str) -> str:
    return scan_source(text, keep_comments=False)


def line_of(text: str, index: int) -> int:
    return text.count("\n", 0, index) + 1


def has_line_marker(lines: list[str], line_no: int, marker: str) -> bool:
    """Return true when marker is on the same line or the immediately previous line."""
    if 1 <= line_no <= len(lines) and marker in lines[line_no - 1]:
        return True
    if line_no >= 2 and marker in lines[line_no - 2]:
        return True
    return False


CJK = re.compile(r"[\u4e00-\u9fff]")

# std.debug.print is allowed in entrypoints, tools, benchmarks, tests, loggers,
# and CLI output modules. Library hot paths must use std.log.
DEBUG_PRINT_SKIP_DIRS = {"tools", "tool", "benchmark", "benchmarks", "test", "tests", "scratch", "examples"}
DEBUG_PRINT_SKIP_NAMES = {
    "build.zig",
    "main.zig",
    "log.zig",
    "logging.zig",
    "default_logger.zig",
    "output.zig",
}


def debug_print_allowed(path: Path) -> bool:
    if any(part in DEBUG_PRINT_SKIP_DIRS for part in path.parts[:-1]):
        return True
    name = path.name
    if name in DEBUG_PRINT_SKIP_NAMES or name.endswith("_main.zig"):
        return True
    if re.search(r"(_bench|_check|_reader|_probe)", name):
        return True
    rel = path.as_posix()
    if "/zlstack-cli/src/views/" in "/" + rel:
        return True
    return False


def is_commented_out_code(line: str) -> bool:
    s = line.strip()
    if not s.startswith("//") or s.startswith("///") or s.startswith("//!"):
        return False
    body = s[2:]
    if body.startswith("   "):
        return False  # usage example with indentation
    body = body.strip()
    if not body or CJK.search(body):
        return False
    if not re.match(
        r"(const|var|pub |fn |if |for |while |return|try |std\.|self\.|@import|break;|continue;|switch |defer |errdefer )",
        body,
    ):
        return False
    return body.endswith((";", "{", "}"))


def scan_project(project: str, result: Result, project_dir: Path | None = None) -> None:
    base = project_dir.resolve() if project_dir is not None else (ROOT / project)
    for path in iter_zig_files(project, base):
        raw = path.read_text(encoding="utf-8")
        no_strings = scan_source(raw, keep_comments=True)
        code = scan_source(raw, keep_comments=False)
        test_file = is_test_file(path)
        rel = Path(project) / path.relative_to(base)
        no_strings_lines = no_strings.splitlines()

        if not test_file:
            for m in re.finditer(r"catch\s*\{\s*\}", code):
                result.add(project, "bare_catch", rel, line_of(code, m.start()), "catch {}")
            for m in re.finditer(r"catch\s+unreachable", code):
                line_no = line_of(code, m.start())
                if has_line_marker(no_strings_lines, line_no, "unreachable-proof"):
                    continue
                result.add(project, "catch_unreachable", rel, line_no, "catch unreachable")
            # zlbench's human-readable summary intentionally writes to stderr.
            if project != "zlbench" and not debug_print_allowed(path):
                for m in re.finditer(r"std\.debug\.print", code):
                    line_no = line_of(code, m.start())
                    if "allow-debug-print" in no_strings_lines[line_no - 1]:
                        continue
                    result.add(project, "debug_print", rel, line_no, "std.debug.print")
            rel_posix = rel.as_posix()
            snake_allowed = any(rel_posix.startswith(prefix) for prefix in SNAKE_ALLOWLIST)
            if not snake_allowed:
                for m in re.finditer(
                    r"^[ \t]*(?:pub[ \t]+)?(?:inline[ \t]+)?fn[ \t]+([a-z0-9]+_[a-z0-9_]+)[ \t]*\(",
                    code,
                    re.MULTILINE,
                ):
                    name = m.group(1)
                    if name.startswith("sys_"):
                        continue
                    line_no = line_of(code, m.start())
                    line_text = code.splitlines()[line_no - 1]
                    if "callconv(.c)" in line_text or "export fn" in line_text or "extern fn" in line_text:
                        continue
                    result.add(project, "snake_function", rel, line_no, name)

        for m in re.finditer(r'^[ \t]*test[ \t]+"([^"]*)"', raw, re.MULTILINE):
            name = m.group(1)
            if ":" not in name:
                result.add(project, "test_without_colon", rel, line_of(raw, m.start()), name)

        for line_no, line in enumerate(no_strings.splitlines(), start=1):
            if re.search(r"//+[ \t]*(?:TODO|FIXME)\b(?!\s*\()", line):
                result.add(project, "todo_without_owner", rel, line_no, line.strip())
            if is_commented_out_code(line) and not has_line_marker(no_strings_lines, line_no, "allow-code-comment"):
                result.add(project, "commented_code", rel, line_no, line.strip())


def load_baseline(path: Path) -> dict:
    baseline = json.loads(path.read_text(encoding="utf-8"))
    projects = baseline.get("projects", {})
    if not isinstance(projects, dict) or set(projects) != set(PROJECTS):
        raise ValueError("baseline must contain every project")
    for project in PROJECTS:
        counts = projects[project]
        if not isinstance(counts, dict) or set(counts) != set(CATEGORIES):
            raise ValueError(f"baseline must contain all seven rules: {project}")
        if any(type(count) is not int or count != 0 for count in counts.values()):
            raise ValueError(f"baseline must remain frozen at zero: {project}")
    return baseline


def write_baseline(result: Result, path: Path) -> None:
    payload = {
        "version": 1,
        "generated_at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "note": "Frozen at zero since 2026-11-09; fix violations instead of baselining them.",
        "projects": {
            p: {c: result.counts.get(p, {}).get(c, 0) for c in CATEGORIES}
            for p in PROJECTS
        },
    }
    path.write_text(json.dumps(payload, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    print(f"baseline written: {path}")


def main() -> int:
    global ROOT
    parser = argparse.ArgumentParser(description="Cross-repo Zig style ratchet")
    parser.add_argument("--workspace-root", type=Path, default=ROOT, help="parent of the project checkouts")
    parser.add_argument("--update-baseline", action="store_true", help="record current counts as baseline")
    parser.add_argument("--baseline", type=Path, default=BASELINE, help="baseline JSON path")
    parser.add_argument("--project", action="append", choices=PROJECTS, help="limit scan to one project (repeatable)")
    parser.add_argument("--project-dir", type=Path, help="explicit directory for a single --project (standalone release support)")
    parser.add_argument("--verbose", action="store_true", help="print every finding")
    parser.add_argument("--force", action="store_true", help="compatibility flag for structural changes; never permits violations")
    args = parser.parse_args()
    ROOT = args.workspace_root.resolve()
    projects = args.project or PROJECTS

    if args.project_dir is not None and len(projects) != 1:
        print("--project-dir requires exactly one --project", file=sys.stderr)
        return 2

    def resolve_project_dir(project: str) -> Path | None:
        if args.project_dir is not None:
            return args.project_dir
        if not (ROOT / project).is_dir() and project == "zlstack-abi":
            self_root = Path(__file__).resolve().parents[2]
            if (self_root / "src").is_dir():
                return self_root
        return None

    result = Result()
    try:
        baseline = load_baseline(args.baseline)
        for project in projects:
            scan_project(project, result, resolve_project_dir(project))
    except (OSError, ValueError, AttributeError) as exc:
        print(f"RESULT FAIL: {exc}", file=sys.stderr)
        return 2

    if args.update_baseline:
        if args.project:
            print("--update-baseline must run on the full workspace, not a single project", file=sys.stderr)
            return 2
        nonzero = []
        for project in PROJECTS:
            for category in CATEGORIES:
                count = result.counts.get(project, {}).get(category, 0)
                if count:
                    nonzero.append((project, category, count))
        if nonzero:
            print("refusing to update frozen baseline: violations exist", file=sys.stderr)
            for project, category, count in nonzero:
                print(f"  {project}/{category}: {count}", file=sys.stderr)
            print("fix the violations; --force cannot bypass the freeze", file=sys.stderr)
            return 1
        write_baseline(result, args.baseline)
        return 0

    regressions: list[tuple[str, str, int, int]] = []
    improvements: list[tuple[str, str, int, int]] = []
    for project in projects:
        for category in CATEGORIES:
            current = result.counts.get(project, {}).get(category, 0)
            base = baseline.get("projects", {}).get(project, {}).get(category, 0)
            if current > base:
                regressions.append((project, category, base, current))
            elif current < base:
                improvements.append((project, category, base, current))

    header = f"{'project':14}" + "".join(f"{c:>20}" for c in CATEGORIES)
    print(header)
    for project in projects:
        row = f"{project:14}"
        for category in CATEGORIES:
            row += f"{result.counts.get(project, {}).get(category, 0):>20}"
        print(row)

    if improvements:
        print("\nimproved (baseline is higher; ok):")
        for project, category, base, current in improvements:
            print(f"  {project}/{category}: {base} -> {current}")

    if args.verbose:
        print("\nfindings:")
        for f in result.findings:
            print(f"  {f.project}/{f.category}: {f.path}:{f.line}: {f.text}")

    if regressions:
        print("\nregressions:", file=sys.stderr)
        for project, category, base, current in regressions:
            print(f"  {project}/{category}: {base} -> {current}", file=sys.stderr)
            for f in result.findings:
                if f.project == project and f.category == category:
                    print(f"    {f.path}:{f.line}: {f.text}", file=sys.stderr)
        print("\nRESULT FAIL", file=sys.stderr)
        return 1

    print("\nRESULT PASS")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
