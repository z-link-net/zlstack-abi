# zlstack-abi

Z-Link-Net 用户态网络栈的 ABI 与共享内存契约库。定义 C ABI、SHM 布局、句柄 / 事件 / 网络地址类型、UDS IPC 与管理协议报文。

使用方：

- `zlstack` / `zlstackd`
- `zlcore`（直接依赖）
- `zlwebserver`（经 `zlcore` 间接使用）
- `zlstack-sdk` 的 C/C++、Go、Rust、Python、Node.js 绑定与 Envoy filter

`zlquic` 不依赖本仓。

## 状态

截至 2026-12-30：

- `src/` 下 32 个 `.zig` 文件，共 8,854 行。
- 顶层测试静态声明：`src/` 169 个命名 + 1 个匿名，`tests/drift_check.zig` 1 个命名；`zig build test` 依赖 `test-abi-c`。C↔Zig 布局探针实测 `ABI_C_PROBE_PASS checks=258 pointer_bits=64`（本次核查运行 `zig build test-abi-c`）。
- 文档：`docs/index.md`；`docs/wiki/` 15 页；架构图：[docs/archify/zlstack-abi-architecture.html](docs/archify/zlstack-abi-architecture.html)。

## 契约版本

| 版本轴 | 当前值 |
|--------|--------|
| ABI semver | `0.1.0` |
| SHM 池布局 `POOL_LAYOUT_VERSION` | `7`（动态子环表 + per-worker 睡眠槽） |
| Shard-Direct region 布局 `shard_direct_layout_version` | `1`（独立 region，与池布局 v7 无关） |
| IPC 注册能力协商 `requested_abi_version` | `5`（Shard-Direct；`3`=PeerAddr v2、`4`=per-worker RX eventfd） |
| 管理面协议 `mgmt` | `1` |
| `AppControlShm` 控制环 | `1`（固定 32768）/ `2`（动态；默认 65536，最大 131072） |
| SHM 池头 | `1` |
| stats 文件 | `1` |

## 契约内容

| 范围 | 实现 |
|------|------|
| SHM 池与环 | HugePage 共享池；合约默认值为 65536 个 2048 字节 buffer、ring 容量 65536。RX 按 SPMC 使用，TX 按 MPSC 使用，缓冲区分配由 `alloc_lock` 自旋锁保护；v7 头部含 per-worker 睡眠槽 `app_sleep_slots[17]` |
| Shard-Direct region | 独立于 App 池的 `ZLSD` region（布局版本 1）：per-(worker, shard) 的 `app_tx_submit` / `app_result_release` SPSC lane（lane 控制块 256 B、提交描述符 64 B、槽步长 128 B），由 `shard_direct_attach` 下发 memfd；跨进程唤醒字位于 lane 保留区独立 cache line |
| 控制环 | `AppControlShm` 的 Accept / Close 环为 SPSC 无锁环，使用原子读写游标 |
| 零拷贝 | 数据通过 `ShmDescriptor` 引用共享 buffer；默认 `LendTxMode.copy`。`LendTxMode.zero_copy` 下使用 4096 字节 UMEM chunk 直写，描述符带 `FLAG_LENT`（高位携带 generation）时由 daemon 零拷贝提交 |
| 句柄 | 64 位：bit 0-46 为 local index（0 无效），bit 47 为 conn/listener，bit 48-63 为 shard index |
| 租约 | 64 位 `LeaseId`：slot index / worker id / generation，generation 用于归还时的 ABA 校验 |
| 事件 | `Event` 固定 64 字节（8 种事件，含 `reset`）；`ZlstackBuf` 32 字节 |
| 网络地址 | `IpAddr` 16 字节、`SocketAddr` 32 字节；构造与转换函数不分配内存 |
| IPC | UDS 二进制报文（1..18，单条记录上限 4096 B）：注册应用 / worker、bind / connect / accept / close（含批量）、SHM 与 UMEM 协商、TLS 密钥下发、DNS 配置、UDP auto、Shard-Direct attach；协商能力位含 bit32 DNS、bit33 UDP auto、bit34 per-worker RX efd、bit35 Shard-Direct、bit36 PeerAddr v2 |
| 管理协议 | `MgmtHeader` 16 字节；消息类型覆盖套接字快照、worker top、conntrack、mirror、dump 等（Zig↔Zig 私有，不进 C 头） |
| C ABI | `include/zstack_abi.h` 与生成的 `include/zstack_abi_contract.h`（42 个 `zstack_*` 运行时原型 + 3 个 `zl_*` 元数据入口）；`zig build test-abi-c` 编译 C 探针并链接静态库 |
| 合约生成 | `contract/zlstack-contract.json` 生成 `src/contract_generated.zig`、`include/zstack_abi_contract.h`、`contract/generated/contract-tables.md`，以及 `zlstack-sdk` 下 Python / Node.js / Rust / Go 的常量文件；`generate.py --check` 校验生成物一致 |

## 目录

```
include/
├── zstack_abi.h                 # C ABI 头文件
└── zstack_abi_contract.h        # generate.py 生成

src/
├── lib.zig                      # 导出入口
├── contract_generated.zig       # generate.py 生成
├── handle.zig / event.zig / error.zig / config.zig / metadata.zig
├── ipc.zig / mgmt_proto.zig
├── shard_direct_shm.zig         # Shard-Direct 独立 region 布局与唤醒字指针
├── shm_pool.zig / shm_pool_types.zig / shm_pool_layout.zig
├── shm_pool_lend.zig / shm_pool_drain.zig / shm_pool_repair.zig
├── shm_control.zig / lease.zig
├── net_addr.zig / tls_offload.zig / backend_desc.zig
├── swallowed.zig / c_layout_oracle.zig
└── *_test.zig

tests/                           # C 探针、drift_check、provider 矩阵与注册兼容检查
contract/zlstack-contract.json   # 契约清单
contract/generated/              # 生成的表格文档
tools/contract/generate.py       # 契约生成器
tools/contract/lint_literals.py  # 契约字面量审计
```

## 构建与测试

要求 Zig `>= 0.16.0`（见 `build.zig.zon` 的 `minimum_zig_version`）。

```bash
# 构建静态库与头文件
zig build

# Zig 单测、drift check、C ABI 探针、style check
zig build test

# 只运行 C/Zig 布局探针
zig build test-abi-c
```

`scripts/ci_gate.sh` 共 8 个阶段：

0. `generate.py --check` 校验合约生成物
1. `git diff --check`
2. `zig build test`
3. `zig build test-abi-c`
4. 依赖边界审计：禁止 `src/` 导入 `zlstack`、`zlcore`、`zlink`、`zlquic`、`zlwebserver`
5. C 头文件独立编译检查
6. provider 符号矩阵：对照 `zstack_abi.h` 声明与 `../zlstack`、`../zlstack-sdk` 的导出；sibling 仓库缺失时跳过
7. 跨仓契约字面量审计

## 文档与许可

- 文档索引：[docs/index.md](docs/index.md)
- Wiki 首页：[docs/wiki/Home.md](docs/wiki/Home.md)
- 许可证：[Apache 2.0](LICENSE)
