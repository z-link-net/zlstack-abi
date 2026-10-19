#!/usr/bin/env python3
"""A deliberately missing provider symbol must cause a real C link failure."""
import pathlib, subprocess, sys, tempfile

zig, source, include, provider, oracle = sys.argv[1:]
with tempfile.TemporaryDirectory(prefix="zlabi-link-negative-") as directory:
    output = pathlib.Path(directory) / "missing-provider"
    result = subprocess.run([zig, "cc", "-std=c11", "-Werror", "-DEXPECT_MISSING_PROVIDER",
                             "-I", include, source, provider, oracle, "-o", str(output)],
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    if result.returncode == 0 or "zl_abi_missing_symbol" not in result.stdout or output.exists():
        print(result.stdout)
        raise SystemExit("missing-provider fixture failed for an unexpected reason")
    print(f"ABI_MISSING_PROVIDER_REJECTED compiler_exit_code={result.returncode}")
