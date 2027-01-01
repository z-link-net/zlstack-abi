CURRENT — Native C ABI contract probes (verified 2026-12-30: `ABI_C_PROBE_PASS checks=258 pointer_bits=64`)

`zig build test` includes `test-abi-c`. The C consumer includes the installed
public header, compares every public struct field offset plus type size and
alignment with a Zig oracle, and checks public error/event/IPC/flag values.
It also mirrors the Shard-Direct attach request/response and v1 region records
(header, lane control, submit descriptor) with independent C11 views so their
wire layout and contract constants stay locked to `src/shard_direct_shm.zig`.
It links the production `libzlstack_abi.a` metadata provider and calls its
version and capability entry points. The oracle is test-only and is not installed.

Two negative fixtures must fail: a deliberately wrong layout returns 1, and an
unresolved provider symbol produces a compiler/linker failure. The latter uses
Python 3 and the same Zig executable used for the build.

Native execution is verified on x86_64-linux-gnu with 64-bit pointers. Cross-target
compilation or execution is not established by this host result. The missing-link
fixture is native-only and is skipped for an explicit cross target. SDK and daemon
provider exports have separate contracts; this probe does not establish their
runtime C/Rust/Go support.
