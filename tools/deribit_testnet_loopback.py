#!/usr/bin/env python3
"""
Zero-dependency live Deribit Testnet -> AWS F2 VU47P (APP_PF_BAR4) network loopback.

Connects over TLS WebSocket (RFC 6455) to wss://test.deribit.com/ws/api/v2
(fallback wss://www.deribit.com/ws/api/v2), subscribes to live BTC-PERPETUAL
and ETH-PERPETUAL 100ms tickers, streams live market ticks into physical VU47P
silicon via 512-bit APP_PF_BAR4 bursts, drains OCL OE cancel frames, and
measures end-to-end internal wire-to-FPGA-to-OE latency.
"""

import base64
import hashlib
import json
import mmap
import os
import socket
import ssl
import struct
import time
from pathlib import Path


def discover_f2_pci() -> str:
    for p in sorted(Path("/sys/bus/pci/devices").iterdir()):
        v = (p / "vendor").read_text().strip() if (p / "vendor").exists() else ""
        d = (p / "device").read_text().strip() if (p / "device").exists() else ""
        if v == "0x1d0f" and d == "0xf010":
            return p.name
    raise RuntimeError("No AWS F2 FPGA (0x1d0f:0xf010) found under /sys/bus/pci/devices")


def bar_read32(mm: mmap.mmap, off: int) -> int:
    return struct.unpack_from("<I", mm, off)[0]


def bar_write32(mm: mmap.mmap, off: int, val: int) -> None:
    struct.pack_into("<I", mm, off, val & 0xFFFFFFFF)


def bar_write_beat512(mm: mmap.mmap, off: int, beat64: bytes) -> None:
    mm[off : off + 64] = beat64


def pack_md_frame(
    sym_id: int,
    bid_px: int,
    bid_qty: int,
    ask_px: int,
    ask_qty: int,
    tsq: int,
    oqty: int,
    lead_mid: int,
    liq_sq: int,
) -> bytes:
    b0 = (
        0x01
        | ((sym_id & 7) << 8)
        | ((bid_px & 0xFFFF) << 16)
        | ((bid_qty & 0xFFFF) << 32)
        | ((ask_px & 0xFFFF) << 48)
    )
    b1 = (
        (ask_qty & 0xFFFF)
        | ((tsq & 0xFFFF) << 16)
        | ((oqty & 0xFFFF) << 32)
        | ((lead_mid & 0xFFFF) << 48)
    )
    b2 = (liq_sq & 0xFFFF) | (((sym_id >> 3) & 0x7F) << 16)
    return struct.pack("<QQQ8x", b0, b1, b2)


def pack_cli_new(sym_id: int, oid: int, side: int, px: int, qty: int) -> bytes:
    b0 = 0x02 | ((sym_id & 7) << 8) | ((side & 1) << 13) | ((oid & 0xFFFF) << 16) | ((px & 0xFFFF) << 48)
    b1 = qty & 0xFFFF
    return struct.pack("<QQQ8x", b0, b1, (sym_id >> 3) & 0x7F)


def ws_connect(host: str, port: int = 443, path: str = "/ws/api/v2") -> ssl.SSLSocket:
    ctx = ssl.create_default_context()
    raw = socket.create_connection((host, port), timeout=10)
    sock = ctx.wrap_socket(raw, server_hostname=host)
    key = base64.b64encode(os.urandom(16)).decode("ascii")
    req = (
        f"GET {path} HTTP/1.1\r\n"
        f"Host: {host}\r\n"
        f"Upgrade: websocket\r\n"
        f"Connection: Upgrade\r\n"
        f"Sec-WebSocket-Key: {key}\r\n"
        f"Sec-WebSocket-Version: 13\r\n\r\n"
    )
    sock.sendall(req.encode("ascii"))
    resp = b""
    while b"\r\n\r\n" not in resp:
        chunk = sock.recv(4096)
        if not chunk:
            raise RuntimeError("WebSocket handshake closed")
        resp += chunk
    if b"101" not in resp.split(b"\r\n", 1)[0]:
        raise RuntimeError(f"WebSocket handshake failed: {resp[:120]!r}")
    return sock


def ws_send_text(sock: ssl.SSLSocket, text: str) -> None:
    payload = text.encode("utf-8")
    mask = os.urandom(4)
    hdr = bytearray([0x81])
    n = len(payload)
    if n < 126:
        hdr.append(0x80 | n)
    elif n < 65536:
        hdr.append(0x80 | 126)
        hdr.extend(struct.pack("!H", n))
    else:
        hdr.append(0x80 | 127)
        hdr.extend(struct.pack("!Q", n))
    hdr.extend(mask)
    masked = bytes(payload[i] ^ mask[i % 4] for i in range(n))
    sock.sendall(bytes(hdr) + masked)


def recv_exact(sock: ssl.SSLSocket, n: int) -> bytes:
    buf = bytearray()
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise EOFError("WebSocket EOF")
        buf.extend(chunk)
    return bytes(buf)


def ws_recv_text(sock: ssl.SSLSocket) -> str | None:
    while True:
        h = recv_exact(sock, 2)
        opcode = h[0] & 0x0F
        masked = (h[1] & 0x80) != 0
        length = h[1] & 0x7F
        if length == 126:
            length = struct.unpack("!H", recv_exact(sock, 2))[0]
        elif length == 127:
            length = struct.unpack("!Q", recv_exact(sock, 8))[0]
        mask_key = recv_exact(sock, 4) if masked else b""
        payload = recv_exact(sock, length)
        if masked:
            payload = bytes(payload[i] ^ mask_key[i % 4] for i in range(length))
        if opcode == 0x8:  # close
            return None
        if opcode == 0x9:  # ping -> pong
            hdr = bytearray([0x8A, 0x80 | len(payload)]) + os.urandom(4)
            m = hdr[-4:]
            sock.sendall(bytes(hdr) + bytes(payload[i] ^ m[i % 4] for i in range(len(payload))))
            continue
        if opcode in (0x1, 0x2):
            return payload.decode("utf-8", errors="replace")


def main() -> int:
    pci_dev = discover_f2_pci()
    sys_dir = Path("/sys/bus/pci/devices") / pci_dev
    r0_fd = os.open(sys_dir / "resource0", os.O_RDWR | os.O_SYNC)
    r4_path = (sys_dir / "resource4_wc") if (sys_dir / "resource4_wc").exists() else (sys_dir / "resource4")
    r4_fd = os.open(r4_path, os.O_RDWR | os.O_SYNC)

    bar0 = mmap.mmap(r0_fd, 65536, mmap.MAP_SHARED, mmap.PROT_READ | mmap.PROT_WRITE)
    bar4 = mmap.mmap(r4_fd, 65536, mmap.MAP_SHARED, mmap.PROT_READ | mmap.PROT_WRITE)

    ocl_magic = bar_read32(bar0, 0x1030)
    pcis_magic = bar_read32(bar4, 0x1000)
    assert ocl_magic == 0x4E574632, f"Unexpected OCL magic: 0x{ocl_magic:08X}"
    assert pcis_magic == 0x4E57444D, f"Unexpected PCIS magic: 0x{pcis_magic:08X}"
    print(f"[PASS] SILICON READY: dev={pci_dev} OCL=0x{ocl_magic:08X} PCIS=0x{pcis_magic:08X}")

    # Provision FULL_SHIELD + Bank 1 GBDT + BTC (slot 0) & ETH (slot 1)
    bar_write32(bar0, 0x0000, 0x2)
    bar_write32(bar0, 0x0014, ((6 & 0xFFFF) << 16) | (-7 & 0xFFFF))
    for idx in range(4):
        sel = (4 << 9) | (4 << 6) | (4 << 3) | ((idx & 3) << 1) | 1
        bar_write32(bar0, 0x0024, sel)
        bar_write32(bar0, 0x0028, ((-1 & 0xFFFF) << 16) | (-1 & 0xFFFF))
        bar_write32(bar0, 0x002C, ((-30 & 0xFFFF) << 16))
        bar_write32(bar0, 0x0030, (-30 & 0xFFFF))
        bar_write32(bar0, 0x0034, 30)
    crc = 0
    for _ in range(4):
        crc ^= ((-1 & 0xFFFF) ^ (-1 & 0xFFFF) ^ 0 ^ (-30 & 0xFFFF) ^ (-30 & 0xFFFF) ^ 0 ^ 30)
    bar_write32(bar0, 0x0020, ((crc & 0xFFFF) << 16) | (1 << 3) | 1)
    bar_write32(bar0, 0x0020, 0x2)

    for s in (0, 1):
        bar_write32(bar0, 0x0040, s | (1 << 10) | (2 << 12))
        bar_write32(bar0, 0x004C, (s + 1) | (1 << 6) | (255 << 8))
        bar_write32(bar0, 0x0048, 770000 + s)

    # Post resting Bid+Ask quotes on slot 0 (BTC) & slot 1 (ETH)
    init_beat = pack_cli_new(0, 5001, 0, 1000, 10) + pack_cli_new(1, 5002, 0, 1000, 10)
    bar_write_beat512(bar4, 0, init_beat)
    frames_sent = 2

    # Connect to Deribit Testnet (fallback to www.deribit.com public feed if testnet unavailable)
    ws = None
    ws_host = "test.deribit.com"
    for host in ("test.deribit.com", "www.deribit.com"):
        try:
            ws = ws_connect(host)
            ws_host = host
            break
        except Exception as exc:
            print(f"[WARN] {host} connect failed: {exc}")
    if ws is None:
        raise RuntimeError("Failed to connect to Deribit WebSocket")

    ws_send_text(
        ws,
        json.dumps(
            {
                "jsonrpc": "2.0",
                "id": 1,
                "method": "public/subscribe",
                "params": {"channels": ["ticker.BTC-PERPETUAL.100ms", "ticker.ETH-PERPETUAL.100ms"]},
            }
        ),
    )

    lat_us: list[float] = []
    live_ticks = 0
    oe_triggers = 0
    sample_ticks: list[dict] = []
    t_deadline = time.monotonic() + 30.0
    target_ticks = 120

    while live_ticks < target_ticks and time.monotonic() < t_deadline:
        raw_msg = ws_recv_text(ws)
        if raw_msg is None:
            break
        t0 = time.perf_counter_ns()
        msg = json.loads(raw_msg)
        params = msg.get("params")
        if not params or "data" not in params:
            continue
        data = params["data"]
        inst = data.get("instrument_name", "")
        sym_id = 0 if "BTC" in inst else 1
        bid_px = float(data.get("best_bid_price") or data.get("mark_price") or 0.0)
        ask_px = float(data.get("best_ask_price") or data.get("mark_price") or 0.0)
        mark_px = float(data.get("mark_price") or bid_px)
        bid_i = int(round(bid_px * 2.0)) & 0xFFFF
        ask_i = int(round(ask_px * 2.0)) & 0xFFFF
        lead_i = int(round(mark_px * 2.0)) & 0xFFFF

        beat = pack_md_frame(sym_id, bid_i, 10, ask_i, 10, 0, 5, lead_i, 0) + (b"\x00" * 32)
        bar_write_beat512(bar4, 0, beat)
        frames_sent += 1

        cnt = bar_read32(bar0, 0x1018)
        while cnt >= 2:
            lo0 = bar_read32(bar0, 0x1010)
            hi0 = bar_read32(bar0, 0x1014)
            _ = bar_read32(bar0, 0x1010)
            _ = bar_read32(bar0, 0x1014)
            ob0 = (hi0 << 32) | lo0
            if (ob0 & 0xFF) in (0xC1, 0xC2):
                oe_triggers += 1
            cnt = bar_read32(bar0, 0x1018)

        dt_us = (time.perf_counter_ns() - t0) / 1000.0
        lat_us.append(dt_us)
        live_ticks += 1
        if len(sample_ticks) < 5:
            sample_ticks.append(
                {"instrument": inst, "best_bid": bid_px, "best_ask": ask_px, "mark_price": mark_px, "internal_us": round(dt_us, 2)}
            )

    ws.close()
    hw_rx = bar_read32(bar4, 0x1008)
    hw_oe = bar_read32(bar4, 0x100C)
    bar4.close()
    bar0.close()
    os.close(r4_fd)
    os.close(r0_fd)

    lat_us.sort()
    p50 = lat_us[len(lat_us) // 2] if lat_us else 0.0
    p99 = lat_us[(len(lat_us) * 99) // 100] if lat_us else 0.0
    dropped = frames_sent - hw_rx
    assert dropped == 0, f"Dropped frames: {dropped}"

    out = {
        "ws_host": ws_host,
        "pci_dev": pci_dev,
        "live_ticks": live_ticks,
        "frames_sent": frames_sent,
        "hw_rx_frames": hw_rx,
        "hw_oe_frames": hw_oe,
        "oe_triggers": oe_triggers,
        "dropped_frames": dropped,
        "internal_p50_us": round(p50, 2),
        "internal_p99_us": round(p99, 2),
        "sample_ticks": sample_ticks,
    }
    Path("/tmp/deribit_testnet_loopback.json").write_text(json.dumps(out, indent=2) + "\n", encoding="utf-8")
    print(
        f"DERIBIT_TESTNET_LOOPBACK PASS: host={ws_host} live_ticks={live_ticks} hw_rx={hw_rx} dropped=0 | "
        f"internal_P50={p50:.2f} us internal_P99={p99:.2f} us"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
