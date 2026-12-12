//! 由 zlstack-abi/tools/contract/generate.py 生成的 ABI 契约清单（请勿手改）。

pub const schema = "zlstack.contract/v1";

pub const abi_version = struct {
    pub const major: u32 = 0;
    pub const minor: u32 = 1;
    pub const patch: u32 = 0;
};

pub const pool_layout_version: u64 = 5;
pub const mgmt_version: u16 = 1;
pub const shm_control_version: u32 = 1;
pub const shm_control_dynamic_version: u32 = 2;
pub const shm_pool_header_version: u32 = 1;
pub const stats_file_version: u16 = 1;

pub const paths = struct {
    pub const app_ipc = "/var/run/zlstack.sock";
    pub const mgmt = "/var/run/zlstack-mgmt.sock";
    pub const proc = "/var/run/zlstack/";
    pub const env_app_ipc = "ZLSTACK_IPC_PATH";
};

pub const magic = struct {
    pub const ipc: u32 = 0x5A4C5354;
    pub const ipc_text = "ZLST";
    pub const shm_control: u32 = 0x5A4C5343;
    pub const shm_control_text = "ZLSC";
    pub const mgmt: u32 = 0x5A4C4D47;
    pub const mgmt_text = "ZLMG";
    pub const shm_pool: u32 = 0x5A4C5350;
    pub const shm_pool_text = "ZLSP";
    pub const stats_file: u32 = 0x5A4C5354;
    pub const stats_file_text = "ZLST";
};

pub const ipc = struct {
    pub const register_app: u8 = 1;
    pub const bind_port: u8 = 2;
    pub const connect_req: u8 = 3;
    pub const accept_conn: u8 = 4;
    pub const close_conn: u8 = 5;
    pub const async_event: u8 = 6;
    pub const register_async: u8 = 7;
    pub const bind_port_all: u8 = 8;
    pub const register_worker: u8 = 9;
    pub const bind_udp_port: u8 = 10;
    pub const handoff_takeover: u8 = 11;
    pub const accept_conn_batch: u8 = 12;
    pub const close_conn_batch: u8 = 13;
    pub const share_umem: u8 = 14;
    pub const set_tls_crypto: u8 = 15;
    pub const get_dns_config: u8 = 16;
    pub const bind_udp_auto: u8 = 17;
    pub const prepare_udp_ownership: u8 = 18;
    pub const activate_udp_ownership: u8 = 19;
    pub const accept_batch_max: usize = 64;
    pub const close_batch_max: usize = 32;
    pub const max_record_bytes: usize = 1024;
};

pub const capabilities = struct {
    pub const abi = struct {
        pub const zero_copy_bit: u6 = 0;
        pub const zero_copy: u64 = 1 << 0;
        pub const af_xdp_bit: u6 = 1;
        pub const af_xdp: u64 = 1 << 1;
        pub const dpdk_bit: u6 = 2;
        pub const dpdk: u64 = 1 << 2;
        pub const tls_bit: u6 = 3;
        pub const tls: u64 = 1 << 3;
        pub const http3_quic_bit: u6 = 4;
        pub const http3_quic: u64 = 1 << 4;
        pub const tcp_fast_open_bit: u6 = 8;
        pub const tcp_fast_open: u64 = 1 << 8;
        pub const tcp_sack_bit: u6 = 9;
        pub const tcp_sack: u64 = 1 << 9;
        pub const batch_send_bit: u6 = 10;
        pub const batch_send: u64 = 1 << 10;
    };
    pub const frozen_abi_mask: u64 = 0x0000000000000001;
    pub const ipc = struct {
        pub const dynamic_ring_bit: u6 = 0;
        pub const dynamic_ring: u64 = 1 << 0;
        pub const dns_config_bit: u6 = 32;
        pub const dns_config: u64 = 1 << 32;
        pub const udp_auto_bit: u6 = 33;
        pub const udp_auto: u64 = 1 << 33;
        pub const udp_ownership_prepare_bit: u6 = 34;
        pub const udp_ownership_prepare: u64 = 1 << 34;
        pub const udp_ownership_activate_bit: u6 = 35;
        pub const udp_ownership_activate: u64 = 1 << 35;
    };
};

pub const events = struct {
    pub const accept_ready: u8 = 1;
    pub const recv_ready: u8 = 2;
    pub const send_ready: u8 = 3;
    pub const closed: u8 = 4;
    pub const err: u8 = 5;
    pub const connected: u8 = 6;
    pub const udp_recv_ready: u8 = 7;
    pub const reset: u8 = 8;
};

pub const config = struct {
    pub const not_supported: u32 = 4294967295;
};

pub const errors = struct {
    pub const SUCCESS: c_int = 0;
    pub const WOULD_BLOCK: c_int = -1;
    pub const BAD_FD: c_int = -2;
    pub const NO_MEMORY: c_int = -3;
    pub const INVALID: c_int = -4;
    pub const NOT_SUPPORTED: c_int = -5;
    pub const BACKEND_UNAVAILABLE: c_int = -6;
    pub const CONN_RESET: c_int = -7;
    pub const TIMED_OUT: c_int = -8;
    pub const CONN_REFUSED: c_int = -9;
    pub const ADDR_IN_USE: c_int = -10;
    pub const CLOSED: c_int = -11;
    pub const BUFFER_TOO_SMALL: c_int = -12;
    pub const DNS_NOT_CONFIGURED: c_int = -13;
    pub const UNKNOWN: c_int = -99;
};

pub const layouts = struct {
    pub const Handle: usize = 8;
    pub const Event: usize = 64;
    pub const Config: usize = 56;
    pub const IpcHeader: usize = 8;
    pub const ShmDescriptor: usize = 24;
    pub const SocketAddr: usize = 32;
    pub const PacketDesc: usize = 8;
    pub const TlsCryptoInfo: usize = 80;
    pub const AppAcceptEntry: usize = 128;
    pub const AppCloseEntry: usize = 32;
    pub const ZlstackBuf: usize = 32;
    pub const SocketStats: usize = 40;
};

pub const defaults = struct {
    pub const buffer_count: u32 = 65536;
    pub const buffer_size: u32 = 2048;
    pub const ring_capacity: u32 = 65536;
    pub const control_ring_capacity_v1: u32 = 32768;
    pub const control_ring_capacity_v2: u32 = 65536;
    pub const control_ring_capacity_v2_max: u32 = 131072;
    pub const lend_chunks: u32 = 4096;
    pub const umem_chunk_size: u32 = 4096;
    pub const umem_headroom: u32 = 256;
    pub const max_shm_shards: u32 = 4;
    pub const max_af_xdp_queues: u32 = 4;
    pub const lifecycle_ring_capacity: u32 = 65536;
    pub const udp_sub_ring_capacity: u32 = 65536;
    pub const max_lend_stack_per_queue: u32 = 16384;
};
