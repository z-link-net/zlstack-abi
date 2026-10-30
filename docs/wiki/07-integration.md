# 07 · 消费方集成指南

> 真相源：[build.zig](../../build.zig)、[build.zig.zon](../../build.zig.zon)、
> [include/zstack_abi.h](../../include/zstack_abi.h)。
> 集成方式核验自消费方仓库现行用法（`../zlcore/build.zig`、`../zlstack/build.zig`）。

## 1. 发布产物

`zig build` 产出两类工件（安装到 `zig-out/`）：

| 产物 | 说明 |
|------|------|
| `lib/libzlstack_abi.a` | 静态库，root 为 [metadata.zig](../../src/metadata.zig)——保证即使无 Zig 调用方引用 lib.zig 别名，元数据导出函数（`zl_abi_version` 等）也会被发射 |
| `include/zstack_abi.h` | 唯一对外 C 头（`b.installFile` 原样安装） |

同时向 Zig 生态暴露一个 **公开模块** `zlstack_abi`（root 为
[lib.zig](../../src/lib.zig)），供 dependency 导入——Zig 用户不需要链接静态库。

环境要求：Zig `0.16.0`（`build.zig.zon` 的 `minimum_zig_version`）。

## 2. Zig 消费方（zlstack / zlcore / zlstack-sdk 模式）

`build.zig.zon`：

```zig
.{
    .dependencies = .{
        .zlstack_abi = .{ .path = "../zlstack-abi" },
    },
}
```

`build.zig`：

```zig
const zabi_dep = b.dependency("zlstack_abi", .{
    .target = target,
    .optimize = optimize,
});
your_module.addImport("zlstack_abi", zabi_dep.module("zlstack_abi"));
```

源码内：

```zig
const zabi = @import("zlstack_abi");
const h = zabi.Handle.encode(.conn, 0x12345, 0xABCD);
if (zabi.Error.fromZigError(err) == .WOULD_BLOCK) { /* ... */ }
const pool = try zabi.shm_pool.ShmPool.createOrOpen(path, 8192, 2048, 32768, true);
```

纪律（违反将被依赖边界审计/评审拒绝）：
- Handle/Error/Config 一律用 `zabi.*` 类型或其 type alias，**禁止平行镜像定义**
  （见 [01 §3](01-architecture.md#3-单一真相源纪律p1-架构决策)）；
- 共享内存消费方必须调用 `poolRegionOffsets()` 计算区域偏移，禁止手工复刻布局（F3）；
- 数据面统一描述符用 `zabi.PacketDesc`（AF_XDP/DPDK 双后端契约，
  父项目文档 `../docs/p0-zlcore-dual-backend-contract.md`）。

## 3. C / C++ 消费方

```bash
zig build
cc -std=c11 -Izig-out/include app.c -Lzig-out/lib -l:libzlstack_abi.a -o app
```

- 只用类型契约（struct/enum/宏）时，`#include "zstack_abi.h"` 即可，**无需链接本库**；
- 调用 `zl_abi_version/zl_capabilities` 元数据入口时链接 `libzlstack_abi.a`；
- 头文件自洽（stage 5 保证）：不依赖任何内部头，可独立编译。

Rust / Go / Python ctypes：按头文件中的定长布局生成绑定即可，
所有跨语言结构均有 `sizeof` 编译期断言兜底（布局一览见
[INDEX 契约速查](../INDEX.md#契约速查布局摘要)）。

## 4. 运行时符号由谁提供（关键边界）

`zstack_abi.h` 声明的**运行时 API**（`zstack_engine_create`、`zstack_poll*`、
`zstack_buf_*`、`zstack_set_*` 等）**不由本仓实现**。链接时二选一：

| Provider | 库 | 导出实现 | 适用 |
|----------|-----|----------|------|
| embedded | libzlstack | `../zlstack/src/abi/zstack_exports.zig` | 应用内嵌协议栈（daemon 同进程） |
| client | libzlstack_sdk | `../zlstack-sdk/src/client.zig` | 应用经 zlstackd 守护进程（SHM+UDS） |

> 逐函数签名/返回/线程模型/provider 可用性速查见 [12 运行时 API 参考](12-runtime-api-reference.md)。

- **不要同时链接两个 provider**（符号冲突）；
- client-only 符号组：零拷贝借用 5 件套（`zstack_recv_zerocopy`、
  `zstack_buf_release_slice(_batch)`、`zstack_alloc_tx_buf`、`zstack_send_commit`）
  仅 client provider 导出；embedded 的收发路径是 SHM 环本身；
- `zlstack_*` 门面别名在 `../zlstack-sdk/include/zlstack.h` 层，不在本头；
- 该矩阵由 `tests/check_provider_matrix.py` 机器校验（[06 §4 stage 6](06-drift-protection.md#4-l4a本地-fail-closed-门禁scriptsci_gatesh)）。

最小调用骨架（embedded 视角，语义同 client）：

```c
#include "zstack_abi.h"

zlstack_config_t cfg = ZLSTACK_CONFIG_DEFAULT;
cfg.port = 8080;
if (zstack_engine_create(&cfg) != ZLSTACK_SUCCESS) return 1;
while (zstack_is_running()) {
    size_t n = zstack_poll_one(100);   /* 事件经 completion 环交付 */
    (void)n;
}
zstack_engine_destroy();
```

线程/所有权约束（必须遵守，全文见头文件政策章节）：
[01 §7](01-architecture.md#7-线程与生命周期契约摘要)。

## 5. App↔Daemon 集成路径（client 模式全景）

```text
1. connect UDS            → register_app（协商 ABI 版本/环容量/能力位，得 hugepage_path）
2. open+mmap 大页池        → 按 poolRegionOffsets 定位 header/rings/buffers/control_shm
   （opener 校验 layout_hash，错配即拒绝）
3. bind_port / connect_req → 得 listener/conn Handle
4. 数据面                 → RX/TX 环 ShmDescriptor + Event；可选 share_umem 走借出零拷贝
5. 生命周期               → AppControlShm accept/close 环（无锁），或 IPC 兼容路径
6. close                  → close_conn_batch 或控制环 AppCloseEntry
```

各步报文与结构定义：[04 控制面协议](04-control-plane.md)、
[03 共享内存契约](03-shm-contract.md)。

## 6. 多语言 FFI 绑定示例

本仓只交付定长布局的 C 头，任何语言只要按字节布局声明对应结构即可安个绑定
（所有跨语言结构均有 `sizeof` 编译期断言兜底，一览见
[INDEX 契约速查](../INDEX.md#契约速查布局摘要)）。实际语言门面已存于
`../zlstack-sdk/bindings/{c,go,rust,python,nodejs}`，下面仅示意如何直接贴本仓头。

### 6.1 Go（cgo）

```go
package zlabi

/*
#cgo CFLAGS: -I${SRCDIR}/../../zig-out/include
#cgo LDFLAGS: -L${SRCDIR}/../../zig-out/lib -l:libzlstack_abi.a
#include "zstack_abi.h"
*/
import "C"

// 与 zlstack_config_t（56 B）逐字段对齐；cgo 自动校验布局
func DefaultConfig() C.zlstack_config_t {
    cfg := C.zlstack_config_t{}
    cfg.workers = 1
    cfg.max_connections = 65536
    cfg.buffer_size = 2048
    return cfg
}

func ABIVersion() (uint32, uint32, uint32) {
    var maj, min, pat C.uint32_t
    C.zl_abi_version(&maj, &min, &pat)
    return uint32(maj), uint32(min), uint32(pat)
}
```

### 6.2 Rust（`extern "C"` + 布局断言）

```rust
#[repr(C)]
#[derive(Clone, Copy)]
pub struct SocketAddr {
    pub family: u16,
    pub port: u16,
    pub flowinfo: u32,
    pub addr: IpAddr,      // #[repr(C)] union, 16 B
    pub scope_id: u32,
    pub pad: u32,
}
const _: () = assert!(core::mem::size_of::<SocketAddr>() == 32);
const _: () = assert!(core::mem::align_of::<SocketAddr>() == 4);

extern "C" {
    pub fn zl_abi_version(maj: *mut u32, min: *mut u32, pat: *mut u32);
    pub fn zl_capabilities() -> u64;
    // 运行时 zstack_* 由选定的 provider（libzlstack 或 libzlstack_sdk）提供
}
```

推荐用 `bindgen`/`cgo` 从 `zstack_abi.h` 自生声明，上述 size/align 断言与
头里的 `typedef char ..._size_check` 形成跨语言三方交叉。

### 6.3 provider 选型决策树

```text
应用如何拿到 zstack_* 运行时符号？
├─ 协议栈嵌入进程（无独立 daemon） ──→ 链接 libzlstack（embedded）
│     收发路径：直接操作 SHM 环
└─ 经由 zlstackd 守护进程（SHM+UDS）
      └→ 链接 libzlstack_sdk（client）
            额外可用 client-only 零拷贝 5 件套
            （zstack_recv_zerocopy / buf_release_slice(_batch) /
              zstack_alloc_tx_buf / zstack_send_commit）
→ 两者互斥，不可同时链接（同名符号冲突）
→ 多语言门面（Go/Rust/...）本质是 client provider 的薄封装，见 ../zlstack-sdk
```

## 7. 本地验证

```bash
zig build test        # 全量单测 + drift + C 探针（推荐提交前）
./scripts/ci_gate.sh  # 六 stage fail-closed 门禁
```

## 8. 相关页面

- [06 布局防漂移与 CI 门禁](06-drift-protection.md)
- 本地验证怎么跑、怎么判读：[11 测试与验证指南](11-testing-verification.md)
- 运行时 `zstack_*` 逐函数参考：[12 运行时 API 参考](12-runtime-api-reference.md)
- 上游 SDK 集成细节：`../zlstack-sdk/README.md`、`../zlcore/README.md`
- 跨项目契约对照：`../docs/cross-project-alignment.md`（工作区级）
