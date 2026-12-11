# zlstack-abi

[![Zig](https://img.shields.io/badge/Zig-0.16.0--dev-orange)](https://ziglang.org/)
[![License](https://img.shields.io/badge/License-Apache%202.0-blue.svg)](LICENSE)

> 状态：CURRENT（2026-12-11 源码核查）。`src/` 30 个 `.zig`、8,694 行；顶层测试 170 项命名
> + 1 项匿名（静态声明数）；Wiki 15 页；`POOL_LAYOUT_VERSION = 5`。

📚 完整文档索引见 [docs/INDEX.md](docs/INDEX.md)（Repo Wiki）

**zlstack-abi** 是 Z-Link-Net 用户态网络栈的应用二进制接口（Application Binary Interface）与共享内存契约库。它为 `zlstackd` 守护进程、上层应用运行时（`zlwebserver` 经 `zlcore` 间接使用，`zlcore` 直接依赖）、以及多语言 SDK（C/C++、Go、Rust、Envoy Filter）定义与语言无关的交互契约。`zlquic` 不依赖本仓。

---

## 🎯 核心能力

- **零拷贝共享内存契约 (SHM Layout & Ring Buffers)**：定义定长槽位 UMEM 缓冲池、SPSC（单生产者单消费者）无锁环形队列与租约生命周期。
- **紧凑事件与句柄系统 (Handles & Events)**：64 位编码套接字句柄（区分监听端、连接流、Shard ID 与年代代次），以及高效紧凑的事件收割数据结构。
- **跨语言 C ABI 支持 (`zstack_abi.h`)**：提供标准 C 头文件，开箱即用支持 C、C++、Rust、Go、Python ctypes 以及各类网络代理扩展。
- **控制面 UDS 协议 (Management & IPC Proto)**：规范应用向 `zlstackd` 注册、协商 SHM 参数、分配 Shard 与建立连接的 IPC 消息报文格式。
- **双栈网络元数据 (Dual-Stack Network Address)**：打包的 IPv4 / IPv6 统一地址表示，支持零内存分配网络地址转换。
- **合约常量单一真相源**：`contract/zlstack-contract.json` 为权威清单，
  `tools/contract/generate.py` 生成 `src/contract_generated.zig`、`include/zstack_abi_contract.h`、
  `contract/generated/contract-tables.md` 以及 zlstack-sdk 下 Python/Node.js/Rust/Go 四个绑定的常量文件；
  `generate.py --check` 作为 CI 首阶段门禁。

### 当前契约版本

| 版本轴 | 当前值 |
|--------|--------|
| ABI semver | `0.1.0` |
| SHM 池布局 `POOL_LAYOUT_VERSION` | `5`（合约 `versions.pool_layout`） |
| 管理面协议 `mgmt` | `1` |
| `AppControlShm` 控制环 | `1`（固定 32768） / `2`（动态 65536、131072） |

accept 已统一迁入 `AppControlShm` 控制环；旧池内 accept ring 与 `LEGACY_HEADER_SIZE = 3712`
旧头部常量已删除，观测结构中的 `accept_from_shm_ring` 字段保留为 0 以兼容既有读取方。

---

## 📁 目录结构

- `include/`：C/C++ 标准外部头文件
  - `zstack_abi.h`：核心 C ABI 符号、结构体与枚举定义
- `src/`：Zig 原生 ABI 实现与单元测试
  - `lib.zig`：顶层导出入口
  - `shm_pool.zig` & `shm_control.zig`：共享内存池布局与控制环
  - `lease.zig`：零拷贝 UMEM 缓冲区块租约（Lease）控制
  - `handle.zig`：统一连接句柄编解码
  - `event.zig`：事件类型与分发结构
  - `mgmt_proto.zig`：UDS 管理面通信协议
  - `net_addr.zig`：IPv4/IPv6 双栈地址抽象
  - `error.zig`：统一错误码映射

---

## 🛠️ 构建与测试

### 环境要求
- [Zig](https://ziglang.org/) `0.16.0-dev`

### 构建
```bash
zig build
```

### 运行单元测试
```bash
zig build test
```

### CI 门禁
```bash
./scripts/ci_gate.sh   # 八 stage：合约生成物校验 → diff → 单测 → C 探针 → 边界审计 → 头文件自洽 → provider 矩阵 → 字面量 lint
```

---

## 📄 许可证

本项目采用 [Apache 2.0 许可证](LICENSE)。
