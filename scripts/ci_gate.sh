#!/usr/bin/env bash
# zlstack-abi 本地 CI 门禁脚本 (Fail-Closed)
# 适用：本地快速验证、改动提交前阻断、全量 ABI 契约回归

set -Eeuo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

RED='\033[0;31m'; GREEN='\033[0;32m'; CYAN='\033[0;36m'; YELLOW='\033[1;33m'; NC='\033[0m'
pass() { echo -e "${GREEN}[✓]${NC} $*"; }
fail() { echo -e "${RED}[✗]${NC} $*" >&2; }
step() { echo -e "\n${CYAN}=== $* ===${NC}"; }

LOG_ROOT="${CI_GATE_LOG_ROOT:-/tmp/zlstack_abi_ci_gate_runs}"
mkdir -p "$LOG_ROOT"
RUN_DIR="$(mktemp -d "$LOG_ROOT/run-$(date -u +%Y%m%dT%H%M%SZ)-XXXXXX")"
STARTED_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
FINISHED=false

finish() {
    local rc=$?
    local status=FAIL
    [[ "$FINISHED" == true && "$rc" -eq 0 ]] && status=PASS
    {
        printf 'TEST_GATE_RESULT=%s\n' "$status"
        printf 'status=%s\n' "$status"
        printf 'process_exit_code=%s\n' "$rc"
        printf 'started_at=%s\n' "$STARTED_AT"
        printf 'finished_at=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    } > "$RUN_DIR/ci_gate_metadata.txt"

    echo ""
    if [[ "$status" == "PASS" ]]; then
        echo -e "${GREEN}======================================================${NC}"
        echo -e "${GREEN}  zlstack-abi CI Gate PASSED (All Checks Passed)      ${NC}"
        echo -e "${GREEN}======================================================${NC}"
    else
        echo -e "${RED}======================================================${NC}"
        echo -e "${RED}  zlstack-abi CI Gate FAILED (Exit Code: $rc)        ${NC}"
        echo -e "${RED}  Logs available at: $RUN_DIR                       ${NC}"
        echo -e "${RED}======================================================${NC}"
    fi
    printf 'TEST_GATE_RESULT=%s process_exit_code=%s run_dir=%s\n' "$status" "$rc" "$RUN_DIR"
    exit "$rc"
}
trap finish EXIT
printf '%s\n' "$RUN_DIR" > "$LOG_ROOT/latest-run-path"

run_stage() {
    local name="$1"; shift
    local rc
    set +e
    "$@" > "$RUN_DIR/$name.log" 2>&1
    rc=$?
    set -e
    if [[ "$rc" -ne 0 ]]; then
        fail "$name failed (rc=$rc)"
        echo -e "${YELLOW}--- Tail $name.log ---${NC}" >&2
        tail -n 40 "$RUN_DIR/$name.log" >&2
        return "$rc"
    fi
    pass "$name"
    return 0
}

# 0. 契约清单生成物一致性
step "0. 契约清单生成物一致性"
run_stage "contract_artifacts" python3 tools/contract/generate.py --check

# 1. 静态差异检查
step "1. 静态代码差异检查 (git diff --check)"
if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    run_stage "diff_check" git diff --check
else
    echo -e "${YELLOW}[!]${NC} not a git worktree; skipping git diff --check"
fi

# 2. 全量单元测试与 ABI 探针回归
step "2. 全量单元测试与 ABI 探针回归"
run_stage "build_and_test" zig build test --summary all

# 3. 独立 C ABI 探针步骤验证
step "3. 独立 C ABI 探针步骤验证 (test-abi-c)"
run_stage "c_abi_probes" zig build test-abi-c

# 4. 依赖边界审计（禁止反向依赖 zlstack/zlcore/zlink）
step "4. 依赖边界静态审计"
audit_boundary() {
    local violations
    violations=$(grep -rnE '@import\("(zlstack|zlcore|zlink|zlquic|zlwebserver)"\)' src/ | grep -vE ':[0-9]+:[[:space:]]*//' || true)
    if [[ -n "$violations" ]]; then
        echo "Error: Forbidden reverse dependency found in zlstack-abi/src/:" >&2
        echo "$violations" >&2
        return 1
    fi
    return 0
}
run_stage "boundary_audit" audit_boundary

# 5. C 头文件自洽与编译期断言验证
step "5. C 头文件自洽性独立编译验证"
audit_header_standalone() {
    # -o /dev/null：输入用 "-"（stdin）时 zig cc 默认会在 cwd 生成字面量名 "-.o" 残渣
    zig cc -std=c11 -Wall -Wextra -Werror -Iinclude -o /dev/null -x c -c - << 'EOF'
#include "zstack_abi.h"
int main(void) { return 0; }
EOF
}
run_stage "header_standalone" audit_header_standalone

# 6. Provider 符号矩阵一致性（P1/F07 防回归：头文件运行时声明必须与
#    ../zlstack 与 ../zlstack-sdk 实际 export fn 对齐；sibling 缺失时 SKIP）
step "6. Provider 符号矩阵一致性检查"
run_stage "provider_matrix" python3 tests/check_provider_matrix.py

# 7. 跨仓契约字面量审计（禁止在生成物/测试/文档之外硬编码契约值）
step "7. 跨仓契约字面量审计"
run_stage "contract_literals" python3 tools/contract/lint_literals.py

FINISHED=true
