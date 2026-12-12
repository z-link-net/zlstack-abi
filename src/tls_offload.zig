//! 硬件 Inline TLS 卸载与控制面 ABI 契约规范。
// 阶段三：定义 TlsCryptoInfo 布局、密码套件与安全清零约定。

const std = @import("std");

/// 统一 SOL_TLS 套接字选项层级别号 (对齐 Linux kTLS / ZLStack 硬件卸载拓展)
pub const SOL_TLS: i32 = 282;

/// TLS 套接字控制选项操作码
pub const TLS_TX: i32 = 1; // 下发发送方向加密密钥
pub const TLS_RX: i32 = 2; // 下发接收方向解密密钥
pub const TLS_INFO: i32 = 3; // 查询当前连接 TLS 硬件卸载状态

/// 支持的硬件卸载密码算法套件
pub const TlsCipherType = enum(u16) {
    aes_gcm_128 = 1,
    aes_gcm_256 = 2,
    chacha20_poly1305 = 3,
    // 国密套件 (GB/T 38636-2020)
    sm4_gcm = 4,
    // 后量子混合套件 (记录层仍用 AES-128-GCM)
    mlkem768_x25519 = 5,
};

/// 80 字节定长、8 字节对齐的 TLS 密钥材料注入结构体 (C-ABI 兼容)
///
/// F10 安全约定：本结构含**明文对称密钥材料**（key/iv/salt）。消费方（zlstack/zlcore）
/// 在密钥生命周期结束（连接关闭、重协商、卸载回退软件路径）后 **必须**调用
/// `secureZero()` 显式清零，不得仅依赖作用域结束（栈/堆残留可被 core dump / 内存
/// 转储读取）。该结构不得写入日志、持久化或以任意形式复制到高寿命缓冲。
pub const TlsCryptoInfo = extern struct {
    cipher_type: TlsCipherType,
    direction: u16, // 1=TX, 2=RX
    key_len: u16, // 密钥长度 (16 或 32 字节)
    iv_len: u16, // IV 长度 (通常为 12 字节)
    salt_len: u16, // Salt 长度 (通常为 4 字节)
    pad0: [6]u8 = [_]u8{0} ** 6,
    seq_num: u64, // 握手完成时协商确定的初始 TCP/TLS 记录序列号

    key: [32]u8, // 对称密钥实体
    iv: [16]u8, // 初始向量
    salt: [4]u8, // 盐值
    reserved: [4]u8 = [_]u8{0} ** 4,

    /// F10: 安全清零密钥敏感字段（volatile 写，防止编译器将“看似无后续读”的清零优化掉）。
    /// 不动 cipher_type/direction 等元数据，仅供生命周期结束时抹除密钥材料。
    pub fn secureZero(self: *TlsCryptoInfo) void {
        const kp: *volatile [32]u8 = &self.key;
        kp.* = [_]u8{0} ** 32;
        const ip: *volatile [16]u8 = &self.iv;
        ip.* = [_]u8{0} ** 16;
        const sp: *volatile [4]u8 = &self.salt;
        sp.* = [_]u8{0} ** 4;
    }
};

comptime {
    if (@sizeOf(TlsCryptoInfo) != 80) @compileError("TlsCryptoInfo must be exactly 80 bytes");
    if (@alignOf(TlsCryptoInfo) != 8) @compileError("TlsCryptoInfo alignment must be 8 bytes");
}

/// 硬件卸载状态信息结构
pub const TlsOffloadState = enum(u32) {
    none = 0, // 未启用 TLS
    software = 1, // 纯软件零拷贝解密
    hardware_inline = 2, // 网卡芯片线速 Inline 卸载
    fallback_software = 3, // 硬件失败降级回退为软件模式
};

test "tls_offload: tls crypto info size and alignment" {
    try std.testing.expectEqual(@as(usize, 80), @sizeOf(TlsCryptoInfo));
    try std.testing.expectEqual(@as(usize, 8), @alignOf(TlsCryptoInfo));

    var info = TlsCryptoInfo{
        .cipher_type = .aes_gcm_128,
        .direction = 1,
        .key_len = 16,
        .iv_len = 12,
        .salt_len = 4,
        .seq_num = 0,
        .key = [_]u8{0} ** 32,
        .iv = [_]u8{0} ** 16,
        .salt = [_]u8{0} ** 4,
    };
    @memcpy(info.key[0..16], "0123456789abcdef");
    try std.testing.expectEqual(@as(u16, 16), info.key_len);
    try std.testing.expectEqual(TlsCipherType.aes_gcm_128, info.cipher_type);
}
