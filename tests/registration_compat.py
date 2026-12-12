#!/usr/bin/env python3
"""Replay frozen IPC registration records against a daemon and the SDK on Linux."""
import argparse
import array
import ctypes
import json
import os
from pathlib import Path
import socket
import struct
import subprocess
import sys
import tempfile
import time

HEADER = struct.Struct("<IBBH")
RESPONSE = struct.Struct("<i128s4xQQQQQIIQ")
OWNERSHIP = (1 << 34) | (1 << 35)
MAGIC = 0x5A4C5354
UNKNOWN = -99


def packet(payload):
    return HEADER.pack(MAGIC, 1, 0, len(payload)) + payload


def legacy_requests(daemon):
    cases = (
        ("v1-short", struct.pack("<iI", os.getpid(), 1), 1, 32768),
        ("v2-default", struct.pack("<iIII", os.getpid(), 1, 0, 2), 2, 32768),
        ("v2-dynamic", struct.pack("<iIII", os.getpid(), 1, 65536, 2), 2, 65536),
    )
    for name, request, version, capacity in cases:
        with socket.socket(socket.AF_UNIX, socket.SOCK_SEQPACKET) as peer:
            peer.settimeout(5)
            peer.connect(str(daemon))
            peer.sendall(packet(request))
            data, ancillary, flags, _ = peer.recvmsg(1024, socket.CMSG_SPACE(8), socket.MSG_CMSG_CLOEXEC)
            fds = array.array("i")
            try:
                for level, kind, raw in ancillary:
                    if (level, kind) == (socket.SOL_SOCKET, socket.SCM_RIGHTS):
                        fds.frombytes(raw)
                assert len(fds) == 2 and flags & (socket.MSG_TRUNC | socket.MSG_CTRUNC) == 0, name
                assert HEADER.unpack_from(data) == (MAGIC, 1, 0, RESPONSE.size), name
                status, path, size, rx, tx, ctl, ctl_size, abi, cap, caps = RESPONSE.unpack(data[HEADER.size:])
                assert (status, abi, cap) == (0, version, capacity), (name, status, abi, cap)
                assert caps & OWNERSHIP == OWNERSHIP and bool(caps & 1) == (version == 2), (name, caps)
                backing = Path(os.fsdecode(path.split(b"\0", 1)[0]))
                assert backing.stat().st_size >= size and 0 < rx < tx < ctl < size and ctl + ctl_size <= size
            finally:
                for fd in fds:
                    os.close(fd)
        deadline = time.monotonic() + 5
        while backing.exists() and time.monotonic() < deadline:
            time.sleep(0.01)
        assert not backing.exists(), f"{name}: pool remained published after disconnect"
        print(json.dumps(dict(case=name, abi=abi, capacity=cap, caps=caps, fd_count=2, pool_unlinked=True)))


def sdk_attempt(provider, expected_status, expected_fd_delta):
    lib = ctypes.CDLL(provider)
    lib.zstack_engine_create.argtypes = [ctypes.c_void_p]
    lib.zstack_engine_create.restype = ctypes.c_int
    lib.zstack_is_initialized.restype = ctypes.c_uint8
    lib.zstack_engine_destroy.restype = None
    before = len(os.listdir("/proc/self/fd"))
    result = lib.zstack_engine_create(None)
    running = lib.zstack_is_initialized()
    lib.zstack_engine_destroy()
    after = len(os.listdir("/proc/self/fd"))
    maps = Path("/proc/self/maps").read_text()
    assert (result, running, after - before) == (expected_status, int(expected_status == 0), expected_fd_delta), (
        result, running, before, after
    )
    pool_mapped = "abi-compat.pool" in maps or "zlstack_shm_pool_" in maps
    if expected_fd_delta == 0:
        assert not pool_mapped, "SDK left a pool mapped after destroy"
    print(json.dumps(dict(status=result, initialized=running, fd_before=before, fd_after=after,
                          pool_mapped_after=pool_mapped)))


def old_responses(provider):
    cases = (
        ("legacy", 1, 0, True, 0, 0x5A4C5350, "incompatible daemon registration: UnsupportedUdpOwnershipProtocol"),
        ("v2-no-ownership", 2, 1, True, 0, 0x5A4C5350, "incompatible daemon registration: UnsupportedUdpOwnershipProtocol"),
        ("prepare-only", 1, 1 << 34, True, 0, 0x5A4C5350, "incompatible daemon registration: UnsupportedUdpOwnershipProtocol"),
        ("activate-only", 1, 1 << 35, True, 0, 0x5A4C5350, "incompatible daemon registration: UnsupportedUdpOwnershipProtocol"),
        ("wrong-layout", 1, OWNERSHIP, True, 0, 0x5A4C5350, "incompatible daemon registration: LayoutMismatch"),
        ("bad-shm-magic", 2, OWNERSHIP | 1, True, 0, 0xDEADBEEF, None),
        ("missing-fds", 2, OWNERSHIP | 1, False, 0, 0x5A4C5350, None),
        ("daemon-error", 2, OWNERSHIP | 1, False, -5, 0x5A4C5350, None),
    )
    for name, abi_ver, caps, send_fds, resp_status, pool_magic, expected_log in cases:
        with tempfile.TemporaryDirectory(prefix="abi-compat-", dir="/tmp") as scratch:
            endpoint = str(Path(scratch) / "ipc.sock")
            pool = Path(scratch) / "abi-compat.pool"
            size = 65536
            if name in ("wrong-layout", "bad-shm-magic"):
                with pool.open("wb") as backing:
                    backing.write(struct.pack("<IIQ", pool_magic, 1, size))
                    backing.truncate(size)
            with socket.socket(socket.AF_UNIX, socket.SOCK_SEQPACKET) as listener:
                listener.bind(endpoint)
                listener.listen()
                listener.settimeout(7)
                env = {**os.environ, "ZLSTACK_IPC_PATH": endpoint, "ZLWEBSERVER_WORKERS": "1"}
                with subprocess.Popen([sys.executable, __file__, "--attempt", str(provider)],
                                      env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as child:
                    try:
                        with listener.accept()[0] as peer:
                            peer.settimeout(7)
                            data = peer.recv(1024)
                            assert HEADER.unpack_from(data) == (MAGIC, 1, 0, 16), name
                            assert len(data) == HEADER.size + 16 and struct.unpack_from("<I", data, 20)[0] == 2
                            fds = [os.eventfd(0, os.EFD_CLOEXEC) for _ in range(2)] if send_fds else []
                            try:
                                response = RESPONSE.pack(resp_status, os.fsencode(pool), size, 0, 0, 0, 0, abi_ver, 32768, caps)
                                anc = [(socket.SOL_SOCKET, socket.SCM_RIGHTS, array.array("i", fds))] if fds else []
                                peer.sendmsg([packet(response)], anc)
                            finally:
                                for fd in fds:
                                    os.close(fd)
                            assert peer.recv(1) == b"", name
                        stdout, stderr = child.communicate(timeout=7)
                    except BaseException:
                        child.kill()
                        raise
                    assert child.returncode == 0, (name, stdout, stderr)
                    if expected_log is not None:
                        assert expected_log in stderr, (name, stderr)
                    print(json.dumps(dict(case=name, peer_disconnected=True, sdk=json.loads(stdout))))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--daemon", type=Path)
    parser.add_argument("--sdk", type=Path)
    parser.add_argument("--attempt", type=Path, help=argparse.SUPPRESS)
    parser.add_argument("--expected-status", type=int, default=UNKNOWN, help=argparse.SUPPRESS)
    parser.add_argument("--historical-fd-delta", type=int, default=0, help=argparse.SUPPRESS)
    args = parser.parse_args()
    if not __debug__:
        parser.error("run without Python optimization so assertions stay enabled")
    if args.attempt:
        sdk_attempt(args.attempt.resolve(), args.expected_status, args.historical_fd_delta)
        return
    if not args.daemon and not args.sdk:
        parser.error("supply --daemon or --sdk")
    if args.daemon:
        legacy_requests(args.daemon.resolve())
    if args.sdk:
        old_responses(args.sdk.resolve())
    print("ABI_REGISTRATION_COMPAT_PASS")


if __name__ == "__main__":
    main()
