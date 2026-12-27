<!-- DO NOT EDIT. Generated from zlstack-abi/contract/zlstack-contract.json. -->

# Generated contract tables

## Versions

| Axis | Value |
|---|---|
| ABI | 0.1.0 |
| Pool layout | 7 |
| Management | 1 |
| SHM control | 1 / dynamic 2 |
| SHM pool header | 1 |
| Stats file | 1 |

## Paths

| Key | Value |
|---|---|
| `app_ipc` | `/var/run/zlstack.sock` |
| `mgmt` | `/var/run/zlstack-mgmt.sock` |
| `proc` | `/var/run/zlstack/` |
| `env_app_ipc` | `ZLSTACK_IPC_PATH` |

## Magic

| Namespace | Text | Value |
|---|---|---|
| `ipc` | `ZLST` | `0x5A4C5354` |
| `shm_control` | `ZLSC` | `0x5A4C5343` |
| `mgmt` | `ZLMG` | `0x5A4C4D47` |
| `shm_pool` | `ZLSP` | `0x5A4C5350` |
| `shard_direct` | `ZLSD` | `0x5A4C5344` |
| `stats_file` | `ZLST` | `0x5A4C5354` |

## IPC messages

| Value | Name |
|---|---|
| 1 | `register_app` |
| 2 | `bind_port` |
| 3 | `connect_req` |
| 4 | `accept_conn` |
| 5 | `close_conn` |
| 6 | `async_event` |
| 7 | `register_async` |
| 8 | `bind_port_all` |
| 9 | `register_worker` |
| 10 | `bind_udp_port` |
| 11 | `handoff_takeover` |
| 12 | `accept_conn_batch` |
| 13 | `close_conn_batch` |
| 14 | `share_umem` |
| 15 | `set_tls_crypto` |
| 16 | `get_dns_config` |
| 17 | `bind_udp_auto` |
| 18 | `shard_direct_attach` |

| Limit | Value |
|---|---|
| `accept_batch_max` | 64 |
| `close_batch_max` | 32 |
| `max_record_bytes` | 4096 |

## Capability bits

| Group | Name | Bit |
|---|---|---|
| C ABI | `zero_copy` | 0 |
| C ABI | `af_xdp` | 1 |
| C ABI | `dpdk` | 2 |
| C ABI | `tls` | 3 |
| C ABI | `http3_quic` | 4 |
| C ABI | `tcp_fast_open` | 8 |
| C ABI | `tcp_sack` | 9 |
| C ABI | `batch_send` | 10 |
| IPC | `dynamic_ring` | 0 |
| IPC | `dns_config` | 32 |
| IPC | `udp_auto` | 33 |
| IPC | `peer_passthrough_v2` | 36 |
| IPC | `worker_rx_efd` | 34 |
| IPC | `shard_direct` | 35 |

## Events

| Name | Value |
|---|---|
| `accept_ready` | 1 |
| `recv_ready` | 2 |
| `send_ready` | 3 |
| `closed` | 4 |
| `err` | 5 |
| `connected` | 6 |
| `udp_recv_ready` | 7 |
| `reset` | 8 |

## Runtime configuration

| Key | Value |
|---|---|
| `not_supported` | `0xFFFFFFFF` |

## Errors

| Name | Value |
|---|---|
| `SUCCESS` | 0 |
| `WOULD_BLOCK` | -1 |
| `BAD_FD` | -2 |
| `NO_MEMORY` | -3 |
| `INVALID` | -4 |
| `NOT_SUPPORTED` | -5 |
| `BACKEND_UNAVAILABLE` | -6 |
| `CONN_RESET` | -7 |
| `TIMED_OUT` | -8 |
| `CONN_REFUSED` | -9 |
| `ADDR_IN_USE` | -10 |
| `CLOSED` | -11 |
| `BUFFER_TOO_SMALL` | -12 |
| `DNS_NOT_CONFIGURED` | -13 |
| `UNKNOWN` | -99 |

## Layout sizes

| Type | Bytes |
|---|---|
| `Handle` | 8 |
| `Event` | 64 |
| `Config` | 56 |
| `IpcHeader` | 8 |
| `ShmDescriptor` | 24 |
| `SocketAddr` | 32 |
| `PacketDesc` | 8 |
| `TlsCryptoInfo` | 80 |
| `AppAcceptEntry` | 128 |
| `AppCloseEntry` | 32 |
| `ZlstackBuf` | 32 |
| `SocketStats` | 40 |

## Defaults

| Key | Value |
|---|---|
| `buffer_count` | 65536 |
| `buffer_size` | 2048 |
| `ring_capacity` | 65536 |
| `control_ring_capacity_v1` | 32768 |
| `control_ring_capacity_v2` | 65536 |
| `control_ring_capacity_v2_max` | 131072 |
| `lend_chunks` | 4096 |
| `umem_chunk_size` | 4096 |
| `umem_headroom` | 256 |
| `max_shm_shards` | 16 |
| `max_af_xdp_queues` | 4 |
| `lifecycle_ring_capacity` | 65536 |
| `udp_sub_ring_capacity` | 65536 |
| `max_lend_stack_per_queue` | 16384 |
| `shard_direct_layout_version` | 1 |
| `shard_direct_max_lanes` | 64 |
| `shard_direct_ring_capacity` | 256 |
| `shard_direct_slot_bytes` | 128 |
