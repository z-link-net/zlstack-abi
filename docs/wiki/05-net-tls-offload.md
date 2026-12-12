# 05 · 网络地址与硬件卸载

> 真相源：[src/net_addr.zig](../../src/net_addr.zig)、
> [src/backend_desc.zig](../../src/backend_desc.zig)、
> [src/tls_offload.zig](../../src/tls_offload.zig)。
> 三个模块的布局均纳入 C↔Zig 布局探针（见 [06 防漂移](06-drift-protection.md)）。

## 1. 双栈网络地址（net_addr）

高性能打包的 IPv4/IPv6 统一地址表示，零内存分配转换；对齐
RFC 4291 / RFC 3493 / POSIX sockaddr。

### 1.1 AddressFamily

与 POSIX 数值对齐：`unspec = 0`、`inet = 2`（AF_INET）、`inet6 = 10`（AF_INET6，
Linux 约定）；C 宏 `ZLSTACK_AF_*`。

### 1.2 IpAddr — 16 字节联合体

`extern union { v4: u32（网络序）, v6: [16]u8 }`，comptime 锁定 `@sizeOf == 16`。
预置常量：`ANY_V4`（0.0.0.0）、`ANY_V6`（::）、`LOOPBACK_V4`（127.0.0.1，
按端序选择表示）、`LOOPBACK_V6`（::1）。

### 1.3 SocketAddr — 32 字节紧凑套接字地址

C 侧 `zlstack_socket_addr_t`。**全部字段 offset 由 comptime 锁定**：

```text
偏移  字段         类型             说明
0     family       AddressFamily    地址族 (u16)
2     port         u16              网络字节序端口
4     flowinfo     u32              IPv6 流标签/优先级
8     addr         IpAddr           IP 主体（16 B 联合体）
24    scope_id     u32              IPv6 scope（接口索引）
28    pad          u32              对齐填充（保证总长 32 B / align 4）
```

API 摘要：

| 函数 | 语义 |
|------|------|
| `fromIpv4(ip_net, port_host)` / `fromIpv6(bytes, port_host)` | 构造（端口主机序进、网络序存） |
| `fromIpv4Mapped(ip_net, port_host)` | 构造 `::ffff:a.b.c.d`（RFC 4291 §2.5.5.2） |
| `anyV4(port)` / `anyV6(port)` | 通配监听地址 |
| `getPort` / `setPort` | 主机序端口读写 |
| `isIpv4Mapped` | 前 80 位 0 + 16 位全 1 判定 |
| `toIpv4` | IPv4 直取；IPv4-Mapped 提取末 4 字节；其余 `null` |
| `toIpv6` | IPv4 统一转为 IPv4-Mapped 表示，其余原样 |
| `equals` | **跨协议等价**：IPv4 与对应 IPv4-Mapped IPv6 视为相同 |
| `toString(buf)` | `"1.2.3.4:80"` / `[hex:hex:...]:port`（无分配，写入调用方缓冲） |

## 2. 统一报文描述符（backend_desc）

数据面网卡驱动（AF_XDP / DPDK 双后端，P2 契约）与协议栈之间传递的
8 字节统一描述符，装入单个 64 位寄存器，无切片、无报文拷贝。

`PacketDesc`（`zlstack_packet_desc_t`，sizeof 8 / align 4，comptime 锁定）：

```text
slot_id: u32   物理大页槽位 ID（UMEM Chunk 或 rte_mbuf 索引）
len:     u16   报文有效载荷长度
flags:   u16   PacketFlags 位域
```

`PacketFlags = packed struct(u16)`（bit 0-7 逐个定义，bit 8-15 保留；
C 宏 `ZLSTACK_PKT_FLAG_*`）：

| bit | 名称 | 语义 |
|-----|------|------|
| 0 | `csum_calculated` | 网卡已完成 L4 校验和 |
| 1 | `csum_valid` | 校验和验证通过（=0 且上一位置位 → 报文损坏可直接丢弃） |
| 2-3 | `is_ipv4` / `is_ipv6` | 网络层判定 |
| 4-5 | `is_tcp` / `is_udp` | 传输层判定 |
| 6 | `is_vlan` | 携带 802.1Q 标签 |
| 7 | `has_hw_timestamp` | 网卡捕获精确硬件时间戳 |

辅助：`PacketDesc.INVALID_SLOT = maxInt(u32)`、`empty()`、`isValid()`
（`len > 0` 且 slot 非哨兵）。

## 3. Inline TLS 硬件卸载（tls_offload）

阶段三：硬件 Inline TLS 卸载与控制面 ABI 契约（对齐 Linux kTLS 语义）。

### 3.1 套接字选项常量

| 常量 | 值 | 说明 |
|------|----|------|
| `SOL_TLS` | 282 | 选项层级（与 Linux kTLS 同号） |
| `TLS_TX` / `TLS_RX` / `TLS_INFO` | 1 / 2 / 3 | 下发发送密钥 / 接收密钥 / 查询卸载状态 |

IPC 入口：`set_tls_crypto = 15`（[04 §1.2](04-control-plane.md#12-消息类型表ipcmsgtype值永不复用)），
载荷 `SetTlsCryptoReq { conn_id, crypto_info }`。

### 3.2 密码套件与卸载状态

`TlsCipherType`（u16）：

| 值 | 套件 | 备注 |
|----|------|------|
| 1 / 2 | AES-GCM-128 / 256 | 基础套件 |
| 3 | ChaCha20-Poly1305 | — |
| 4 | SM4-GCM | 国密（GB/T 38636-2020） |
| 5 | ML-KEM768+X25519 | 后量子混合（记录层仍用 AES-128-GCM） |

`TlsOffloadState`（u32）：`none=0` / `software=1`（纯软件零拷贝）/
`hardware_inline=2`（网卡线速卸载）/ `fallback_software=3`（硬件失败降级）。

### 3.3 TlsCryptoInfo — 80 字节密钥注入结构

`zlstack_tls_crypto_info_t`，sizeof 80 / align 8 双端锁定：

```text
cipher_type, direction(1=TX/2=RX), key_len, iv_len, salt_len  —— 各 u16
pad0[6] | seq_num: u64（握手完成时协商的初始记录序列号）
key[32] | iv[16] | salt[4] | reserved[4]
```

> **F10 安全约定（强约束）**：本结构含**明文对称密钥材料**。
> 消费方（zlstack/zlcore）在密钥生命周期结束（连接关闭、重协商、卸载回退软件路径）后
> **必须**调用 `secureZero()` 显式清零——不得仅依赖作用域结束（栈/堆残留可被
> core dump / 内存转储读取）。`secureZero()` 用 volatile 写防编译器把「看似无后续读」
> 的清零优化掉；只抹除 key/iv/salt，不动元数据。
> 该结构不得写日志、持久化或复制到高寿命缓冲。

## 4. 使用示例

### 4.1 IPv4 / IPv4-Mapped 跨协议等价（`net_addr`）

```zig
const na = @import("zlstack_abi").net_addr;

// 1.2.3.4:80（端口主机序进、内部网络序存）
const v4 = na.SocketAddr.fromIpv4(0x01020304, 80);
// 同一地址的 IPv4-Mapped IPv6 表示 ::ffff:1.2.3.4:80
const mapped = na.SocketAddr.fromIpv4Mapped(0x01020304, 80);

std.debug.assert(mapped.isIpv4Mapped());     // 前 80 位 0 + 接 16 位全 1
std.debug.assert(mapped.equals(v4));         // 跨协议等价：视为同一地址
std.debug.assert(mapped.toIpv4().? == 0x01020304); // 提取末 4 字节

var buf: [64]u8 = undefined;
const s = try v4.toString(&buf);             // "1.2.3.4:80"（无分配）
_ = s;
```

> 转换零内存分配，全部在 32 B 结构内完成；`toIpv6()` 对 IPv4 统一回写为
> IPv4-Mapped 表示，其余原样返回。

### 4.2 Inline TLS 密钥下发（`set_tls_crypto` = 15）

```zig
// 构造 80 B TlsCryptoInfo，随 SetTlsCryptoReq { conn_id, crypto_info } 经 UDS 下发
crypto.cipher_type = .aes_gcm_128;          // TlsCipherType（=1）
crypto.direction   = 1;                      // u16：1=TX / 2=RX
crypto.key_len     = 16; crypto.iv_len = 12; crypto.salt_len = 4;
@memcpy(&crypto.key, key16);
@memcpy(&crypto.iv, iv12);
// ... 发送后由 daemon 透传给网卡 Inline TLS 引擎（SOL_TLS=282）

// 生命周期结束（连接关闭 / 重协商 / 降级回软件）后必须显式清零：
crypto.secureZero();  // volatile 写，只抹 key/iv/salt；不可仅依赖作用域结束
```

流程：应用完成 TLS 握手 → 取出协商好的记录层密钥与初始 `seq_num` →
填 `TlsCryptoInfo` → `set_tls_crypto(15)`（载荷长度 = `@sizeOf(SetTlsCryptoReq)`）
→ daemon 编程网卡卸载引擎；后续该连接 TX/RX 由网卡线速加解密，主机不再可见明文。

> 安全：结构含**明文对称密钥**（F10），不得写日志/持久化/复制到高寿命缓冲（见 §3.3）。

## 5. 相关页面

- `SocketAddr` 作为 `AppAcceptEntry` 字段嵌入（生命周期环交付新连接时携带双端地址）：
  [03 §5.1](03-shm-contract.md#51-条目布局c-头已声明纳入布局探针)
- `PacketDesc` 的 z-link-net 全局契约背景：`../docs/p0-zlcore-dual-backend-contract.md`
- TLS 卸载的父项目集成契约：`../docs/p1-udp-path-and-quic-integration.md`、
  `../docs/p2-afxdp-dpdk-unified-driver.md`
