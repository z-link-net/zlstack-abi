//! 跨进程无锁生命周期控制环（AppControlShm）ABI 契约定义。
// Accept/Close 控制事件通过共享大页 SPSC 无锁环传递，不依赖 UDS 串行 IPC。
//
// 目标：彻底消除 Accept / Close 控制事件对 UDS 串行 IPC 的依赖，
// 通过共享大页内存 SPSC 无锁环实现数据面直推与应用端批量无锁消费。

const std = @import("std");
const contract = @import("contract_generated.zig");
const net_addr = @import("net_addr.zig");
const SocketAddr = net_addr.SocketAddr;

/// 跨进程 Accept 控制条目：由 Worker Shard 产生，业务 App 消费
pub const AppAcceptEntry = extern struct {
    conn_id: u64, // 协议栈分配的全局/分片唯一连接句柄
    listener_id: u64, // 属主监听器句柄
    local_addr: SocketAddr, // 本端网络地址 (32 字节紧凑对齐)
    remote_addr: SocketAddr, // 远端网络地址 (32 字节紧凑对齐)
    rx_ring_offset: u64, // 该连接私有/分片 RX SHM 队列在内存池内的偏移量
    tx_ring_offset: u64, // 该连接私有/分片 TX SHM 队列在内存池内的偏移量
    shard_id: u16, // 属主 Worker Shard 索引
    queue_id: u16, // 关联的物理网卡硬件队列索引
    flags: u32 = 0, // 扩展控制标志
    pad: [24]u8 = [_]u8{0} ** 24, // 严格填充至 128 字节 (精确跨 2 条 64B 缓存行)

    /// v2 peer passthrough：复用 padding 前 8 字节承载连接代际（不改变布局哈希）。
    pub fn setPeerGeneration(self: *AppAcceptEntry, generation: u64) void {
        std.mem.writeInt(u64, self.pad[0..8], generation, .little);
    }

    pub fn peerGeneration(self: AppAcceptEntry) u64 {
        return std.mem.readInt(u64, self.pad[0..8], .little);
    }
};

comptime {
    if (@sizeOf(AppAcceptEntry) != 128) {
        @compileError("AppAcceptEntry 必须严格固定为 128 字节");
    }
}

/// 跨进程 Close 控制条目：由业务 App 产生，Worker Shard 消费
pub const AppCloseEntry = extern struct {
    conn_id: u64, // 待关闭的连接句柄
    shard_id: u16, // 属主 Worker Shard 索引
    flags: u16 = 0, // 关闭标志 (0x01: 强制 RST, 0x00: 优雅 FIN)
    pad: [20]u8 = [_]u8{0} ** 20, // 严格填充至 32 字节 (64B 缓存行容纳 2 个条目)

    pub const FLAG_RST: u16 = 0x0001;
    pub const FLAG_FIN: u16 = 0x0000;
};

comptime {
    if (@sizeOf(AppCloseEntry) != 32) {
        @compileError("AppCloseEntry 必须严格固定为 32 字节");
    }
}

// F7: 控制环专用魔数 "ZLSC"，与 IPC 根魔数 "ZLST"（ipc.IpcHeader）区分，避免跨介质
// 误映射时同一魔数静默通过校验。消费端均引用本符号（无硬编码字面量），改值安全。
pub const SHM_MAGIC: u32 = contract.magic.shm_control; // "ZLSC"
pub const SHM_ABI_VERSION_1: u32 = contract.shm_control_version; // 传统固定容量 32768
pub const SHM_ABI_VERSION_2: u32 = contract.shm_control_dynamic_version; // 扩展动态容量 65536 / 131072

pub const SHM_CAP_DYNAMIC_RING: u64 = contract.capabilities.ipc.dynamic_ring;

/// 共享大页内存生命周期控制环总控区 (在 HugePage 独立映射或追加)
pub const AppControlShm = extern struct {
    pub const RING_CAPACITY: u32 = contract.defaults.control_ring_capacity_v1;
    pub const RING_MASK: u32 = RING_CAPACITY - 1;

    /// 历史固定的 Accept 区头部长度：游标/状态字/协商元数据区之后、
    /// accept_entries 之前保留 256 字节对齐垫（既有池映射布局，永不改）。
    /// 字段增删改变化会破坏该值，由下方 comptime 断言集拦截。
    pub const ACCEPT_PAD_HEADER_SIZE: usize = 576;

    // ============================================================================
    // Accept SPSC 环控制游标：Worker Shard (单生产者) -> App (单消费者)
    // ============================================================================
    accept_write_index: std.atomic.Value(u64) align(64),
    accept_read_index: std.atomic.Value(u64) align(64),
    accept_drop_count: std.atomic.Value(u64) align(64),

    // ============================================================================
    // Close SPSC 环控制游标：App (单生产者) -> Worker Shard (单消费者)
    // ============================================================================
    close_write_index: std.atomic.Value(u64) align(64),
    close_read_index: std.atomic.Value(u64) align(64),
    close_drop_count: std.atomic.Value(u64) align(64),

    // ============================================================================
    // 双端状态字与滞后合并通知控制
    // ============================================================================
    app_sleeping_count: std.atomic.Value(u32) align(64),
    daemon_sleeping_flags: std.atomic.Value(u32) align(64),

    // ============================================================================
    // ABI 协商与动态容量元数据区 (位于原 reserved 空间，精确保持后续 576B 偏移)
    // ============================================================================
    magic: u32 align(64) = SHM_MAGIC,
    abi_version: u32 = SHM_ABI_VERSION_1,
    capabilities: u64 = 0,
    ring_capacity: u32 = RING_CAPACITY,
    ring_mask: u32 = RING_MASK,
    reserved: [36]u8 = [_]u8{0} ** 36,

    // ============================================================================
    // 实体数据槽位连续存储区
    // ============================================================================
    accept_entries: [RING_CAPACITY]AppAcceptEntry align(64),
    close_entries: [RING_CAPACITY]AppCloseEntry align(64),

    /// 计算给定容量下 AppControlShm 所需的完整内存字节数
    pub fn calculateTotalSize(capacity: u32) usize {
        const header_size: usize = ACCEPT_PAD_HEADER_SIZE;
        const accept_size = @as(usize, capacity) * @sizeOf(AppAcceptEntry);
        const close_size = @as(usize, capacity) * @sizeOf(AppCloseEntry);
        return std.mem.alignForward(usize, header_size + accept_size + close_size, 64);
    }

    /// 初始化控制环结构 (默认 v1 32768 槽位)
    pub fn init(self: *AppControlShm) void {
        self.initWithCapacity(RING_CAPACITY, SHM_ABI_VERSION_1);
    }

    /// 指定容量与 ABI 版本初始化控制环
    pub fn initWithCapacity(self: *AppControlShm, capacity: u32, version: u32) void {
        self.accept_write_index = std.atomic.Value(u64).init(0);
        self.accept_read_index = std.atomic.Value(u64).init(0);
        self.accept_drop_count = std.atomic.Value(u64).init(0);

        self.close_write_index = std.atomic.Value(u64).init(0);
        self.close_read_index = std.atomic.Value(u64).init(0);
        self.close_drop_count = std.atomic.Value(u64).init(0);

        self.app_sleeping_count = std.atomic.Value(u32).init(0);
        self.daemon_sleeping_flags = std.atomic.Value(u32).init(0);

        self.magic = SHM_MAGIC;
        self.abi_version = version;
        self.capabilities = if (version >= SHM_ABI_VERSION_2) SHM_CAP_DYNAMIC_RING else 0;
        self.ring_capacity = capacity;
        self.ring_mask = capacity - 1;
        @memset(&self.reserved, 0);
    }

    fn headerGeometryValid(self: *const AppControlShm) bool {
        if (self.magic != SHM_MAGIC) return false;
        if (self.abi_version != SHM_ABI_VERSION_1 and self.abi_version != SHM_ABI_VERSION_2) return false;
        const cap = self.ring_capacity;
        if (cap < 2 or cap > 131072 or (cap & (cap - 1)) != 0) return false;
        if (self.ring_mask != cap - 1) return false;
        if (self.abi_version == SHM_ABI_VERSION_1 and cap != RING_CAPACITY) return false;
        return true;
    }

    pub fn geometryMatches(self: *const AppControlShm, expected_capacity: u32, expected_version: u32) bool {
        if (!self.headerGeometryValid()) return false;
        return self.ring_capacity == expected_capacity and self.abi_version == expected_version;
    }

    /// 获取运行时实际生效的环容量
    pub inline fn getRingCapacity(self: *const AppControlShm) u32 {
        if (self.headerGeometryValid()) return self.ring_capacity;
        return RING_CAPACITY;
    }

    /// 获取运行时实际生效的环绕掩码
    pub inline fn getRingMask(self: *const AppControlShm) u32 {
        if (self.headerGeometryValid()) return self.ring_mask;
        return RING_MASK;
    }

    /// 获取 Accept 槽位首地址指针
    pub inline fn getAcceptEntries(self: *AppControlShm) [*]AppAcceptEntry {
        return @ptrCast(&self.accept_entries);
    }

    /// 获取 Close 槽位首地址指针 (支持 v2 动态偏移寻址)
    /// v1 静态布局下 close_entries 紧跟 accept_entries；v2 动态容量时按运行时
    /// ring_capacity 重算偏移（两者必须与 calculateTotalSize 同源，否则几何静默错位）。
    pub inline fn getCloseEntries(self: *AppControlShm) [*]AppCloseEntry {
        if (self.headerGeometryValid() and self.abi_version >= SHM_ABI_VERSION_2) {
            // 动态容量必须是 2 的幂（调用方创建时已校验）：保证 accept 区长度与
            // 头部 576 都是 64 的倍数，重算偏移后对齐不变。
            const offset = ACCEPT_PAD_HEADER_SIZE + @as(usize, self.ring_capacity) * @sizeOf(AppAcceptEntry);
            const base: [*]u8 = @ptrCast(@alignCast(self));
            return @ptrCast(@alignCast(base + offset));
        }
        return @ptrCast(&self.close_entries);
    }

    /// 获取当前 Accept 控制环积压深度 (used)
    pub inline fn getAcceptDepth(self: *const AppControlShm) u64 {
        const w = self.accept_write_index.load(.monotonic);
        const r = self.accept_read_index.load(.acquire);
        return w -% r;
    }

    pub inline fn peekAcceptListenerId(self: *const AppControlShm) ?u64 {
        const w = self.accept_write_index.load(.monotonic);
        const r = self.accept_read_index.load(.acquire);
        if (w -% r == 0) return null;
        const mask = self.getRingMask();
        return self.accept_entries[@as(usize, @intCast(r & mask))].listener_id;
    }

    /// 检查 Accept 控制环水位是否达到或超过指定百分比阈值 (如 85 代表 85%)
    pub inline fn isAcceptWatermarkHigh(self: *const AppControlShm, threshold_pct: u8) bool {
        const cap = self.getRingCapacity();
        const used = self.getAcceptDepth();
        const threshold = (@as(u64, cap) * threshold_pct) / 100;
        return used >= threshold;
    }

    /// 获取当前 Close 控制环积压深度 (used)
    pub inline fn getCloseDepth(self: *const AppControlShm) u64 {
        const w = self.close_write_index.load(.monotonic);
        const r = self.close_read_index.load(.acquire);
        return w -% r;
    }

    fn closeEntriesFor(self: *AppControlShm, expected_capacity: u32, expected_version: u32) [*]AppCloseEntry {
        if (expected_version >= SHM_ABI_VERSION_2) {
            const offset = ACCEPT_PAD_HEADER_SIZE + @as(usize, expected_capacity) * @sizeOf(AppAcceptEntry);
            const base: [*]u8 = @ptrCast(@alignCast(self));
            return @ptrCast(@alignCast(base + offset));
        }
        return @ptrCast(&self.close_entries);
    }

    pub fn isAcceptWatermarkHighChecked(self: *const AppControlShm, expected_capacity: u32, threshold_pct: u8) bool {
        if (!self.headerGeometryValid() or self.ring_capacity != expected_capacity) return false;
        const used = self.getAcceptDepth();
        const threshold = (@as(u64, expected_capacity) * threshold_pct) / 100;
        return used >= threshold;
    }

    pub fn pushAcceptBatchChecked(self: *AppControlShm, expected_capacity: u32, entries: []const AppAcceptEntry) usize {
        if (entries.len == 0) return 0;
        if (!self.geometryMatches(expected_capacity, self.abi_version)) return 0;
        const cap = expected_capacity;
        const mask = cap - 1;
        const accept_slice = self.getAcceptEntries();
        const w = self.accept_write_index.load(.monotonic);
        const r = self.accept_read_index.load(.acquire);
        const used = w -% r;
        if (used >= cap) {
            _ = self.accept_drop_count.fetchAdd(entries.len, .monotonic);
            return 0;
        }
        const available = cap - used;
        const to_push: usize = @min(entries.len, available);
        var i: usize = 0;
        while (i < to_push) : (i += 1) {
            accept_slice[(w + i) & mask] = entries[i];
        }
        self.accept_write_index.store(w + to_push, .release);
        if (to_push < entries.len) {
            _ = self.accept_drop_count.fetchAdd(entries.len - to_push, .monotonic);
        }
        return to_push;
    }

    pub fn popCloseBatchChecked(self: *AppControlShm, expected_capacity: u32, expected_version: u32, out: []AppCloseEntry) usize {
        if (out.len == 0) return 0;
        if (!self.geometryMatches(expected_capacity, expected_version)) return 0;
        const mask = expected_capacity - 1;
        const close_slice = self.closeEntriesFor(expected_capacity, expected_version);
        const r = self.close_read_index.load(.monotonic);
        const w = self.close_write_index.load(.acquire);
        if (r == w) return 0;
        const available = w -% r;
        const to_pop: usize = @min(out.len, available);
        var i: usize = 0;
        while (i < to_pop) : (i += 1) {
            out[i] = close_slice[@as(usize, @intCast((r + i) & mask))];
        }
        self.close_read_index.store(r + to_pop, .release);
        return to_pop;
    }

    /// Accept 环批量推入 (Worker Shard 独占单生产者)
    pub fn pushAcceptBatch(self: *AppControlShm, entries: []const AppAcceptEntry) usize {
        if (entries.len == 0) return 0;
        const cap = self.getRingCapacity();
        const mask = self.getRingMask();
        const accept_slice = self.getAcceptEntries();

        const w = self.accept_write_index.load(.monotonic);
        const r = self.accept_read_index.load(.acquire);
        const used = w -% r;
        if (used >= cap) {
            _ = self.accept_drop_count.fetchAdd(entries.len, .monotonic);
            return 0;
        }

        const available = cap - used;
        const to_push: usize = @min(entries.len, available);

        var i: usize = 0;
        while (i < to_push) : (i += 1) {
            accept_slice[(w + i) & mask] = entries[i];
        }

        self.accept_write_index.store(w + to_push, .release);

        if (to_push < entries.len) {
            _ = self.accept_drop_count.fetchAdd(entries.len - to_push, .monotonic);
        }
        return to_push;
    }

    /// Accept 环批量弹出 (App 侧独占单消费者)
    pub fn popAcceptBatch(self: *AppControlShm, out: []AppAcceptEntry) usize {
        if (out.len == 0) return 0;
        const mask = self.getRingMask();
        const accept_slice = self.getAcceptEntries();

        const r = self.accept_read_index.load(.monotonic);
        const w = self.accept_write_index.load(.acquire);
        if (r == w) return 0;

        const available = w -% r;
        const to_pop: usize = @min(out.len, available);

        var i: usize = 0;
        while (i < to_pop) : (i += 1) {
            out[i] = accept_slice[(r + i) & mask];
        }

        self.accept_read_index.store(r + to_pop, .release);
        return to_pop;
    }

    /// 只弹出属于 `listener_id` 的 FIFO 前缀。另一个监听器的条目会
    /// 留在队首，等待其被路由的 accept 通知。
    pub fn popAcceptBatchForListener(self: *AppControlShm, listener_id: u64, out: []AppAcceptEntry) usize {
        if (out.len == 0) return 0;
        const mask = self.getRingMask();
        const accept_slice = self.getAcceptEntries();
        const r = self.accept_read_index.load(.monotonic);
        const w = self.accept_write_index.load(.acquire);
        if (r == w) return 0;

        const available = w -% r;
        const limit = @min(out.len, available);
        var count: usize = 0;
        while (count < limit) : (count += 1) {
            const entry = accept_slice[@as(usize, @intCast((r + count) & mask))];
            if (entry.listener_id != listener_id) break;
            out[count] = entry;
        }
        if (count > 0) self.accept_read_index.store(r + count, .release);
        return count;
    }

    /// Close 环批量推入 (App 侧独占单生产者)
    pub fn pushCloseBatch(self: *AppControlShm, entries: []const AppCloseEntry) usize {
        if (entries.len == 0) return 0;
        const cap = self.getRingCapacity();
        const mask = self.getRingMask();
        const close_slice = self.getCloseEntries();

        const w = self.close_write_index.load(.monotonic);
        const r = self.close_read_index.load(.acquire);
        const used = w -% r;
        if (used >= cap) {
            _ = self.close_drop_count.fetchAdd(entries.len, .monotonic);
            return 0;
        }

        const available = cap - used;
        const to_push: usize = @min(entries.len, available);

        var i: usize = 0;
        while (i < to_push) : (i += 1) {
            close_slice[(w + i) & mask] = entries[i];
        }

        self.close_write_index.store(w + to_push, .release);

        if (to_push < entries.len) {
            _ = self.close_drop_count.fetchAdd(entries.len - to_push, .monotonic);
        }
        return to_push;
    }

    /// Close 环批量弹出 (Worker Shard 独占单消费者)
    pub fn popCloseBatch(self: *AppControlShm, out: []AppCloseEntry) usize {
        if (out.len == 0) return 0;
        const mask = self.getRingMask();
        const close_slice = self.getCloseEntries();

        const r = self.close_read_index.load(.monotonic);
        const w = self.close_write_index.load(.acquire);
        if (r == w) return 0;

        const available = w -% r;
        const to_pop: usize = @min(out.len, available);

        var i: usize = 0;
        while (i < to_pop) : (i += 1) {
            out[i] = close_slice[(r + i) & mask];
        }

        self.close_read_index.store(r + to_pop, .release);
        return to_pop;
    }
};

// 布局防漂移：硬编码的 ACCEPT_PAD_HEADER_SIZE 必须与实际字段布局一致。
// 前导字段任何增删/重排都会改变游标区绝对偏移或 accept_entries 落点，
// 这里编译期锁定已命名字段偏移，并用派生等式锚定 entries 区入口；
// 运行时另见 shm_control_test.zig 的 entries 绝对偏移断言。
comptime {
    if (@offsetOf(AppControlShm, "accept_write_index") != 0) @compileError("AppControlShm.accept_write_index offset drifted");
    if (@offsetOf(AppControlShm, "accept_read_index") != 64) @compileError("AppControlShm.accept_read_index offset drifted");
    if (@offsetOf(AppControlShm, "accept_drop_count") != 128) @compileError("AppControlShm.accept_drop_count offset drifted");
    if (@offsetOf(AppControlShm, "close_write_index") != 192) @compileError("AppControlShm.close_write_index offset drifted");
    if (@offsetOf(AppControlShm, "close_read_index") != 256) @compileError("AppControlShm.close_read_index offset drifted");
    if (@offsetOf(AppControlShm, "close_drop_count") != 320) @compileError("AppControlShm.close_drop_count offset drifted");
    if (@offsetOf(AppControlShm, "app_sleeping_count") != 384) @compileError("AppControlShm.app_sleeping_count offset drifted");
    if (@offsetOf(AppControlShm, "daemon_sleeping_flags") != 448) @compileError("AppControlShm.daemon_sleeping_flags offset drifted");
    if (@offsetOf(AppControlShm, "magic") != 512) @compileError("AppControlShm.magic offset drifted");
    if (@offsetOf(AppControlShm, "abi_version") != 516) @compileError("AppControlShm.abi_version offset drifted");
    if (@offsetOf(AppControlShm, "capabilities") != 520) @compileError("AppControlShm.capabilities offset drifted");
    if (@offsetOf(AppControlShm, "ring_capacity") != 528) @compileError("AppControlShm.ring_capacity offset drifted");
    if (@offsetOf(AppControlShm, "ring_mask") != 532) @compileError("AppControlShm.ring_mask offset drifted");
    if (@offsetOf(AppControlShm, "reserved") != 536) @compileError("AppControlShm.reserved offset drifted");

    // entries 区锚点（extern 布局下剩余字节全部属于两个数组，按声明顺序排列）：
    //   size = header(576) + accept(RING_CAPACITY*128) + close(RING_CAPACITY*32)
    // 任一前导字段/entry 类型变化都会使该等式失败。
    if (@sizeOf(AppControlShm) != AppControlShm.ACCEPT_PAD_HEADER_SIZE +
        @as(usize, AppControlShm.RING_CAPACITY) * (@sizeOf(AppAcceptEntry) + @sizeOf(AppCloseEntry)))
    {
        @compileError("AppControlShm entries anchor drifted from ACCEPT_PAD_HEADER_SIZE");
    }
    // ACCEPT_PAD_HEADER_SIZE 必须为 64 的倍数（v2 动态偏移重算依赖）
    if (AppControlShm.ACCEPT_PAD_HEADER_SIZE % 64 != 0) @compileError("ACCEPT_PAD_HEADER_SIZE must stay 64-byte aligned");
    if (@sizeOf(AppAcceptEntry) % 64 != 0) @compileError("AppAcceptEntry must stay a multiple of 64 bytes");
}
