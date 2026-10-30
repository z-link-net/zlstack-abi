# zlstack-abi

[![Zig](https://img.shields.io/badge/Zig-0.16.0--dev-orange)](https://ziglang.org/)
[![License](https://img.shields.io/badge/License-Apache%202.0-blue.svg)](LICENSE)

📚 完整文档索引见 [docs/INDEX.md](docs/INDEX.md)（Repo Wiki）

**zlstack-abi** 是 Z-Link-Net 高性能用户态网络栈的核心应用二进制接口（Application Binary Interface）与共享内存契约库。它为 `zlstackd` 守护进程、上层应用运行时（`zlwebserver`、`zlquic`）、以及多语言 SDK（C/C++、Go、Rust、Envoy Filter）定义稳定、高效且语言无关的交互契约。

---

## 🎯 核心能力

- **零拷贝共享内存契约 (SHM Layout & Ring Buffers)**：定义定长槽位 UMEM 缓冲池、SPSC（单生产者单消费者）无锁环形队列与租约生命周期。
- **紧凑事件与句柄系统 (Handles & Events)**：64 位编码套接字句柄（区分监听端、连接流、Shard ID 与年代代次），以及高效紧凑的事件收割数据结构。
- **跨语言 C ABI 支持 (`zstack_abi.h`)**：提供标准 C 头文件，开箱即用支持 C、C++、Rust、Go、Python ctypes 以及各类网络代理扩展。
- **控制面 UDS 协议 (Management & IPC Proto)**：规范应用向 `zlstackd` 注册、协商 SHM 参数、分配 Shard 与建立连接的 IPC 消息报文格式。
- **双栈网络元数据 (Dual-Stack Network Address)**：高性能打包的 IPv4 / IPv6 统一地址表示，支持零内存分配网络地址转换。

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

---

## 📄 许可证

本项目采用 [Apache 2.0 许可证](LICENSE)。
