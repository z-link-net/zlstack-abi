// zlstack-abi/src/shm_control.zig
// 跨进程无锁生命周期控制环 (AppControlShm) ABI 契约定义
//
// 目标：彻底消除 Accept / Close 控制事件对 UDS 串行 IPC 的依赖，
// 通过共享大页内存 SPSC 无锁环实现数据面直推与应用端批量无锁消费。

const std = @import("std");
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

/// 共享大页内存生命周期控制环总控区 (在 HugePage 独立映射或追加)
pub const AppControlShm = extern struct {
    pub const RING_CAPACITY: u32 = 32768;
    pub const RING_MASK: u32 = RING_CAPACITY - 1;

    // ------------------------------------------------------------------------
    // Accept SPSC 环控制游标：Worker Shard (单生产者) -> App (单消费者)
    // ------------------------------------------------------------------------
    accept_write_index: std.atomic.Value(u64) align(64),
    accept_read_index: std.atomic.Value(u64) align(64),
    accept_drop_count: std.atomic.Value(u64) align(64),

    // ------------------------------------------------------------------------
    // Close SPSC 环控制游标：App (单生产者) -> Worker Shard (单消费者)
    // ------------------------------------------------------------------------
    close_write_index: std.atomic.Value(u64) align(64),
    close_read_index: std.atomic.Value(u64) align(64),
    close_drop_count: std.atomic.Value(u64) align(64),

    // ------------------------------------------------------------------------
    // 双端状态字与滞后合并通知控制
    // ------------------------------------------------------------------------
    app_sleeping_count: std.atomic.Value(u32) align(64),
    daemon_sleeping_flags: std.atomic.Value(u32) align(64),
    reserved: [56]u8 align(64) = [_]u8{0} ** 56,

    // ------------------------------------------------------------------------
    // 实体数据槽位连续存储区
    // ------------------------------------------------------------------------
    accept_entries: [RING_CAPACITY]AppAcceptEntry align(64),
    close_entries: [RING_CAPACITY]AppCloseEntry align(64),

    /// 初始化控制环结构
    pub fn init(self: *AppControlShm) void {
        self.accept_write_index = std.atomic.Value(u64).init(0);
        self.accept_read_index = std.atomic.Value(u64).init(0);
        self.accept_drop_count = std.atomic.Value(u64).init(0);

        self.close_write_index = std.atomic.Value(u64).init(0);
        self.close_read_index = std.atomic.Value(u64).init(0);
        self.close_drop_count = std.atomic.Value(u64).init(0);

        self.app_sleeping_count = std.atomic.Value(u32).init(0);
        self.daemon_sleeping_flags = std.atomic.Value(u32).init(0);
        @memset(&self.reserved, 0);
    }

    /// Accept 环批量推入 (Worker Shard 独占单生产者)
    pub fn pushAcceptBatch(self: *AppControlShm, entries: []const AppAcceptEntry) usize {
        if (entries.len == 0) return 0;
        const w = self.accept_write_index.load(.monotonic);
        const r = self.accept_read_index.load(.acquire);
        const used = w -% r;
        if (used >= RING_CAPACITY) {
            _ = self.accept_drop_count.fetchAdd(entries.len, .monotonic);
            return 0;
        }

        const available = RING_CAPACITY - used;
        const to_push: usize = @min(entries.len, available);

        var i: usize = 0;
        while (i < to_push) : (i += 1) {
            self.accept_entries[(w + i) & RING_MASK] = entries[i];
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
        const r = self.accept_read_index.load(.monotonic);
        const w = self.accept_write_index.load(.acquire);
        if (r == w) return 0;

        const available = w -% r;
        const to_pop: usize = @min(out.len, available);

        var i: usize = 0;
        while (i < to_pop) : (i += 1) {
            out[i] = self.accept_entries[(r + i) & RING_MASK];
        }

        self.accept_read_index.store(r + to_pop, .release);
        return to_pop;
    }

    /// Close 环批量推入 (App 侧独占单生产者)
    pub fn pushCloseBatch(self: *AppControlShm, entries: []const AppCloseEntry) usize {
        if (entries.len == 0) return 0;
        const w = self.close_write_index.load(.monotonic);
        const r = self.close_read_index.load(.acquire);
        const used = w -% r;
        if (used >= RING_CAPACITY) {
            _ = self.close_drop_count.fetchAdd(entries.len, .monotonic);
            return 0;
        }

        const available = RING_CAPACITY - used;
        const to_push: usize = @min(entries.len, available);

        var i: usize = 0;
        while (i < to_push) : (i += 1) {
            self.close_entries[(w + i) & RING_MASK] = entries[i];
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
        const r = self.close_read_index.load(.monotonic);
        const w = self.close_write_index.load(.acquire);
        if (r == w) return 0;

        const available = w -% r;
        const to_pop: usize = @min(out.len, available);

        var i: usize = 0;
        while (i < to_pop) : (i += 1) {
            out[i] = self.close_entries[(r + i) & RING_MASK];
        }

        self.close_read_index.store(r + to_pop, .release);
        return to_pop;
    }
};
