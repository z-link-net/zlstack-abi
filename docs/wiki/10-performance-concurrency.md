# 10 · 性能与并发约束参考

> 真相源：[src/shm_pool.zig](../../src/shm_pool.zig)、
> [src/shm_control.zig](../../src/shm_control.zig)、[src/lease.zig](../../src/lease.zig)、
> [src/ipc.zig](../../src/ipc.zig)。
> 本页汇总契约里与**并发正确性 / 缓存行为 / 容量上限**相关的常量与不变式，
> 供消费方做容量规划与热路径优化时查表。所有数值均可在对应源码与
> comptime 断言 / 单测中核对（`zig build test` 全绿）。

## 1. 缓存行隔离（false sharing 防护）

跨进程同步的每一个原子游标都强制独占一整条 64 B 缓存行，避免生产者/消费者游标
落在同一行导致互相 invalidate：

| 位置 | align(64) 字段 |
|------|----------------|
| `ShmPoolHeader` | `rx_write/read_index`、`tx_write/read_index`、`accept_*`、`close_*`、`alloc_lock`、`flags`、`app_sleeping_count`（legacy）、`app_sleep_slots[17]`（v7，每槽一行）、`lend_free_head`、`umem_size` 等 |
| `AppControlShm` | `accept_write_index` / `accept_read_index` / `accept_drop_count` / `close_write_index` / `close_read_index` / `close_drop_count` / `app_sleeping_count` / `daemon_sleeping_flags`（每个各占一行，offset 见 [03 §5.2](03-shm-contract.md#52-环头部与协商元数据)） |
| `ShmSlot` | `sequence: atomic(u64) align(64)`（Disruptor 序列号） |
| `lease.SlotMutex` | comptime 断言 `@sizeOf(SlotMutex) == 64`——每把分片锁独占一行 |
| `ShardDirectLaneControl` | 256 B（4 行）：`write_index` offset 0、`read_index` offset 64、`capacity..epoch` offset 128、唤醒字（`wake_seq`/claimed）位于 reserved 第 4 行 offset 192 |
| Shard-Direct slots | 描述符 64 B 置于 `SLOT_BYTES = 128` 槽位，相邻槽位相隔 2 行，降低批量提交/消费时的伪共享 |

条目大小也按缓存行对齐：`AppAcceptEntry` = **128 B**（跨 2 行，批量 accept 顺序读友好），
`AppCloseEntry` = **32 B**（一行容 2 条）。

## 2. 环容量与寻址（2 的幂不变式）

| 容量常量 | 值 | 约束与用途 |
|----------|-----|-----------|
| `AppControlShm.RING_CAPACITY`（v1） | 32768 | accept/close 环固定容量，`RING_MASK = 容量-1` |
| 控制环 v2 动态容量 | 65536 / 131072 | 2 的幂；`initWithCapacity` 校验；置 `SHM_CAP_DYNAMIC_RING` |
| `LIFECYCLE_RING_CAPACITY` | 65536 | 池内 close 环（`ShmCloseSlot`）；accept 在 `AppControlShm` |
| `DEFAULT_UDP_SUB_RING_CAPACITY` | 65536 | UDP 专属 RX 子环 |
| `MAX_AF_XDP_QUEUES` / `MAX_SHM_SHARDS` | 4 / 16（实际 `shard_count` 由池创建参数决定，2 的幂） | `MAX_AF_XDP_QUEUES` 是硬件队列数组维度；SHM 子环表按 `shard_count` 动态分配，`DEFAULT_SHM_SHARDS=4` 仅作旧 API 兼容默认 |
| `MAX_LEND_STACK_PER_QUEUE` | 16384 | 每队列 UMEM 借出 Treiber 栈深度 |
| `shard_direct.max_lanes` | 64 | Shard-Direct lane 总数上限（`worker_count * shard_count * 2`） |
| `shard_direct.ring_capacity` | 256（最大 65536） | Shard-Direct 每 lane 环容量；2 的幂，slot 步长固定 128 B |

- **容量必须为 2 的幂**：`createOrOpenWithControlCapacity` 对非法容量返回
  `error.InvalidRingCapacity`；掩码 `capacity-1` 取代取模做环形回绕。
- 池总大小按 **2 MB 大页**向上对齐（`alignForward(off, 2*1024*1024)`），
  `calculateRequiredSize*` 与 creator/opener 映射指针严格同源，避免边界外映射。

## 3. 无锁同步语义

| 结构 | 模式 | 内存序 | 关键不变式 |
|------|------|--------|------------|
| `AppControlShm` accept/close | SPSC（Daemon 单生产者 Shard 直推 / App 单消费者） | 写 `.release`、读 `.acquire` | u64 游标单调不回绕，深度 = `write - read` |
| UMEM 空闲栈 | Treiber 栈（CAS pop/push） | CAS 失败重试 | `packHead(tag,chunk)`：高 32 位 tag 每操作 +1 → `(version,id)` 免疫 ABA |
| `ShmSlot` 数据环 | Disruptor sequence | 序列号比对判定槽是否已发布 | 防覆盖 / 防误读未发布槽 |
| TX/close 批量推环 | claim 协议（CAS 预留 N 槽 → 登记 `*_claimant = pid` → 逐槽发布 → 清零） | release/acquire | 中途崩溃遗留死槽由 `repair*Claimant` 裁剪定稿（[03 §6](03-shm-contract.md#6-崩溃一致性机制汇总)） |
| `lease.SlotMutex` | 分片自旋锁 | 短临界区自旋 + 超阈值让出 CPU | 256 片 × 每片 256 槽；状态检查与写入同锁内完成（TOCTOU 修复） |
| Shard-Direct `app_tx_submit` / `app_result_release` | SPSC（按 `(worker, shard)` 坐标归属，无 CAS 抢占） | 写/读游标 `.release` / `.acquire` | 游标单调，槽位 `index & mask`；跨进程唤醒用 lane reserved 第 4 行 `wake_seq` + futex |

双重归还防护（借出路径 O(1)）：`free_count ≤ chunk_count` 不变式 +
「栈顶即待归还块 → 幂等丢弃」，避免自环节点导致的 pop 无限循环。

## 4. 唤醒与自旋开销控制

- **need_wakeup**：v7 起 app 睡眠状态由 header 末尾 `app_sleep_slots[17]` 承载（每 worker
  独立 cacheline，写侧仅 `store(.seq_cst)`，无 `flags`/`app_sleeping_count` locked RMW）；
  与 `DAEMON_SLEEPING`/`APP_TX_PENDING` 兼容位共同构成双端唤醒状态，**仅当对端可能睡眠时**
  才写 eventfd，高吞吐常态下消除每轮唤醒 syscall。
- **有界自旋**：push 路径用 `tryLockBounded(max_spins)`，超阈值返回 false
  转化为**背压**，避免生产者持锁崩溃时消费端热旋烧核。
- **Shard-Direct futex 唤醒**：`shardWakeSeqPtr` 返回 lane reserved 第 4 cache line
  （offset 192）的 `atomic(u32)`，作为 futex `WAIT`/`WAKE` 比较字；`shardWakeClaimedPtr`
  （offset 196）仅为历史兼容位，**生产者不得依据 claimed 位跳过通知**（迟到认领会抑制
  新周期唤醒）。唤醒字与 App 池 v7 睡眠槽/事件通知是两套独立机制。
- **布局指纹零运行时成本**：`computeLayoutHash()` 是 `comptime` 求值，
  校验只是启动时一次整数比较，不进热路径。

## 5. 批量大小上限（吞吐 / fd 预算权衡）

| 上限 | 值 | 约束来源 |
|------|-----|----------|
| `ACCEPT_BATCH_MAX` | 64 | 每连接附带 rx/tx 一对 eventfd，经 `SCM_RIGHTS`：64×2 = 128 fd < 单条 cmsg ~253 fd 上限（P0-3 由 16 提升） |
| `CLOSE_BATCH_MAX` | 32 | 载荷 `4+4+32×8 = 264 B`，远小于 `MAX_IPC_RECORD_BYTES = 4096` 预算 |
| `MAX_IPC_RECORD_BYTES` | 4096 | 单条控制记录（`sizeof(IpcHeader)+len`）上限；为 `AcceptBatchResp` v2 的 2504 B 载荷扩容；fd 经带外传递不计入 |
| `lease.MAX_LEASES` | 65536 | 进程内零拷贝租约表容量，`LeaseEntry` 严格 32 B |
| UMEM chunk | 4 KB（载荷前 256 B headroom） | `addr = chunk << 12 + headroom`（[04 §1.4](04-control-plane.md#14-批量与-fd-传递要点)） |

> 高频事件收割走 SHM 环，UDS 仅承担低频控制通知——把每系统调用往返摊薄到批量，
> 是这些上限存在的核心理由（详见 [04 §1.6](04-control-plane.md#16-异步事件daemon--app)）。

## 6. 容量速查（规划用）

```text
单 shard 本地句柄上限   : 2^47            （Handle bit 0-46）
全局 shard 上限         : 65536           （Handle bit 48-63, u16）
数据/生命周期环容量      : 65536（v1 控制环 32768，v2 可到 131072）
并发硬件队列 / 分片      : 4
每队列借出栈深度         : 16384
零拷贝租约表容量         : 65536（256 分片 × 256 槽）
accept / close 单批      : 64 / 32
Shard-Direct lane 上限   : 64（lane 控制块 256 B，槽步长 128 B，默认环 256）
```

## 7. 相关页面

- [02 核心类型契约](02-core-types.md)（Handle 位布局、容量上限）
- [03 共享内存契约](03-shm-contract.md)（区域布局、崩溃一致性）
- [04 控制面协议](04-control-plane.md)（批量与 fd 传递）
- [06 布局防漂移与 CI 门禁](06-drift-protection.md)（几何常量双端锁定）
