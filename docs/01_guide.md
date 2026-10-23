# zlstack-abi 使用指南

> 文档状态：stable  
> 适用版本：v1 ABI  
> 最近更新时间：2026-07-13

## 概述

zlstack-abi 是 z-link-net 项目的 v1 ABI 契约层，定义跨语言、跨项目的共享类型契约。它是整个项目的**单一真相源**（Single Source of Truth），所有涉及网络栈公共边界的类型均在此定义。

### 定位

- **零依赖**：不依赖任何运行时库或其他模块
- **跨语言**：Zig 模块 + C 头文件双重发布
- **契约层**：定义 Handle、Error、Event、Config 等公共类型
- **版本锚**：通过 ABI 元数据（版本号 + 能力位）实现运行时兼容性检测

### 核心类型

| 类型 | 大小 | 说明 |
|------|------|------|
| `Handle` | 8 字节 | 64 位句柄（连接/监听器） |
| `Error` | 4 字节 | `c_int` 枚举错误码 |
| `Event` | 64 字节 | 事件结构体 |
| `Config` | 56 字节 | 运行时配置结构体 |
| `Capability` | 8 字节 | 64 位能力位掩码 |

## 快速开始

### 构建

```bash
cd zlstack-abi
zig build          # 编译 Zig 模块 + 静态库
zig build test     # 运行 Zig 端测试 + drift check
```

### Zig 项目集成

```zig
// build.zig.zon
.{
    .dependencies = .{
        .zlstack_abi = .{ .path = "../zlstack-abi" },
    },
}

// build.zig
const zabi_dep = b.dependency("zlstack_abi", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("zlstack_abi", zabi_dep.module("zlstack_abi"));
```

### C 项目集成

```c
#include "zstack_abi.h"

// 链接 libzlstack_abi.a
// zig build 后在 zig-out/lib/ 和 zig-out/include/ 中获取
```

## 版本策略

### 语义版本

zlstack-abi 使用语义化版本 `MAJOR.MINOR.PATCH`：

- **MAJOR**：不兼容的 ABI 变更（字段重排/删除/新错误码）
- **MINOR**：向后兼容的新增（append 到 reserved 区域）
- **PATCH**：文档/测试/构建变更

### 稳定性分类

| 分类 | 说明 | 策略 |
|------|------|------|
| `FROZEN` | 冻结接口 | 永不变更，5 年承诺 |
| `STABLE` | 稳定公共 API | 向后兼容演进 |
| `EXPERIMENTAL` | 实验性 | 可能变更 |
| `DEPRECATED` | 废弃 | 至少保留一个主版本 |

### 能力位（Capability Bits）

64 位位掩码，用于运行时能力协商：

| 位 | 能力 | 域 | 冻结 |
|:--:|------|:----:|:----:|
| 0 | `ZERO_COPY` | 后端 | ✅ |
| 1 | `AF_XDP` | 后端 | |
| 2 | `DPDK` | 后端 | |
| 3 | `TLS` | 后端 | |
| 4 | `HTTP3_QUIC` | 后端 | |
| 8 | `TCP_FAST_OPEN` | 协议 | |
| 9 | `TCP_SACK` | 协议 | |
| 10 | `BATCH_SEND` | 协议 | |

## 句柄编码

64 位 Handle 编码方案：

```
 0 ─────────────── 46 │ 47 │ 48 ──────────── 63
┌─────────────────────┬────┬─────────────────────┐
│   local index (47)  │ T  │   shard index (16)  │
└─────────────────────┴────┴─────────────────────┘
```

- **位 0-46**：本地索引（47 位），`0` 为 INVALID 哨兵
- **位 47**：类型标记（0=连接，1=监听器）
- **位 48-63**：分片索引（16 位，0-65535）

## 错误码

| 名称 | 值 | 说明 |
|------|:--:|------|
| `SUCCESS` | 0 | 操作成功 |
| `WOULD_BLOCK` | -1 | 操作会阻塞，需要重试 |
| `BAD_FD` | -2 | 无效句柄/文件描述符 |
| `NO_MEMORY` | -3 | 内存不足 |
| `INVALID` | -4 | 无效参数 |
| `NOT_SUPPORTED` | -5 | 不支持的操作 |
| `BACKEND_UNAVAILABLE` | -6 | 后端不可用 |
| `UNKNOWN` | -99 | 未知错误（兜底） |

**错误码永不复用**：已发布的值即使废弃也不再分配给新错误。

## 事件类型

| 名称 | 值 | 说明 |
|------|:--:|------|
| `accept_ready` | 1 | 新连接可接受 |
| `recv_ready` | 2 | 数据已到达 |
| `send_ready` | 3 | 发送窗口可用 |
| `closed` | 4 | 连接关闭 |
| `err` | 5 | 错误发生 |
| `connected` | 6 | 连接已建立 |
| `udp_recv_ready` | 7 | UDP 数据已到达 |
| `reset` | 8 | 连接重置 |

## 事件结构体（64 字节）

| 字段 | 类型 | 偏移 | 大小 |
|------|------|:---:|:---:|
| `event_type` | `c_int` | 0 | 4 |
| `listener_id_lo32` | `u32` | 4 | 4 |
| `conn_id` | `u64` | 8 | 8 |
| `data_len` | `u64` | 16 | 8 |
| `data` | `?*const u8` | 24 | 8 |
| `reserved[8]` | `[8]u32` | 32 | 32 |

## 配置结构体（56 字节）

| 字段 | 类型 | 偏移 | 默认值 |
|------|------|:---:|:------:|
| `workers` | `u16` | 0 | 1 |
| `port` | `u16` | 2 | 0 |
| `max_connections` | `u32` | 4 | 65536 |
| `buffer_size` | `u32` | 8 | 2048 |
| `rx_batch_size` | `u32` | 12 | 64 |
| `tx_batch_size` | `u32` | 16 | 64 |
| `close_timeout_ms` | `u32` | 20 | 10000 |
| `reserved[4]` | `[4]u64` | 24 | {0} |

## 漂移检测（Drift Check）

zlstack-abi 提供双向漂移检测机制，确保 Zig 和 C 的类型布局一致：

- **Zig 端**：`@sizeOf` / `@offsetOf` 编译期断言
- **C 端**：`static_assert` + `__builtin_offsetof` 编译期断言
- **跨语言元数据**：版本号常量 + 能力位常量一致性验证

## IPC 协议

zlstack-abi 定义了应用进程与 zlstack 守护进程之间的通信协议：

### 消息类型

| 消息 | 值 | 方向 | 说明 |
|------|:--:|:----:|------|
| `register_app` | 1 | 应用→守护 | 注册应用进程 |
| `bind_port` | 2 | 应用→守护 | 绑定端口 |
| `connect_req` | 3 | 应用→守护 | 发起连接 |
| `accept_conn` | 4 | 应用→守护 | 接受连接 |
| `close_conn` | 5 | 应用→守护 | 关闭连接 |
| `async_event` | 6 | 守护→应用 | 异步事件通知 |
| `register_async` | 7 | 应用→守护 | 注册异步接收 |
| `bind_port_all` | 8 | 应用→守护 | 全分片绑定端口 |
| `register_worker` | 9 | 应用→守护 | 注册 Worker |

### IPC 头部

固定 8 字节：magic `0x5A4C5354` ("ZLST") + `msg_type` + `reserved` + `len`。

### 共享内存描述符

```c
typedef struct {
    uint64_t conn_id;
    uint32_t buf_index;
    uint32_t offset;
    uint32_t len;
    uint32_t flags;  // FIN=1, RST=2, ERR=4, CONNECTED=8, SEND_READY=16
} zlstack_shm_descriptor_t;
```

## 关联项目

- [zlstack-abi 生命周期文档](lifecycle/abi-lifecycle.md) — 版本管理、废弃策略、兼容性保证
- [zlstack](../zlstack/) — 用户态网络栈运行时
- [zlcore](../zlcore/) — 通用运行时基座
- [zlink](../zlink/) — L2-L4 协议引擎