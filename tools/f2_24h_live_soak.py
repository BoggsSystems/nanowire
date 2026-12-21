#!/usr/bin/env python3
"""
24-Hour Continuous Live Market Silicon Soak on AWS F2 (VU47P).

Streams live Deribit public market data (BTC-PERPETUAL, ETH-PERPETUAL) over TLS WebSocket
for 24 hours straight into physical VU47P silicon via 512-bit BAR4 DMA, using the calibrated
Bank 1 GBDT model (CRC-16 0x06B7). Tracks memory/FD stability, auto-reconnects on socket drops,
writes SHA-256 hash-chained trigger logs, signs the final manifest with AWS KMS, and archives
to Amazon S3 Object Lock (WORM).
"""

from __future__ import annotations

import argparse
import base64
import gzip
import hashlib
import json
import mmap
import os
import random
import socket
import ssl
import struct
import subprocess
import time
from pathlib import Path
from typing import Any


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
    sym_id: int, bid_px: int, bid_qty: int, ask_px: int, ask_qty: int,
    trade_sq: int, order_qty: int, lead_mid: int, liq_sq: int,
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
        | ((trade_sq & 0xFFFF) << 16)
        | ((order_qty & 0xFFFF) << 32)
        | ((lead_mid & 0xFFFF) << 48)
    )
    b2 = (liq_sq & 0xFFFF) | (((sym_id >> 3) & 0x7F) << 16)
    return struct.pack("<QQQQ", b0, b1, b2, 0)


def pack_cli_new(sym_id: int, order_id: int, side: int, px: int, qty: int) -> bytes:
    b0 = (
        0x02
        | ((sym_id & 7) << 8)
        | ((side & 1) << 13)
        | ((order_id & 0xFFFF) << 16)
        | (((order_id >> 16) & 0xFFFF) << 32)
        | ((px & 0xFFFF) << 48)
    )
    b1 = qty & 0xFFFF
    b2 = ((sym_id >> 3) & 0x7F) << 16
    return struct.pack("<QQQQ", b0, b1, b2, 0)


def compute_bank_crc16(bank: list[dict[str, Any]]) -> int:
    crc = 0
    for t in bank:
        crc ^= (
            int(t["root_thresh"])
            ^ int(t["left_thresh"])
            ^ int(t["right_thresh"])
            ^ int(t["leaves"][0])
            ^ int(t["leaves"][1])
            ^ int(t["leaves"][2])
            ^ int(t["leaves"][3])
        ) & 0xFFFF
    return crc


def ws_connect(host: str, path: str = "/ws/api/v2", port: int = 443) -> ssl.SSLSocket:
    ctx = ssl.create_default_context()
    raw = socket.create_connection((host, port), timeout=15)
    sock = ctx.wrap_socket(raw, server_hostname=host)
    sock.settimeout(20)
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
    buf = b""
    while b"\r\n\r\n" not in buf:
        chunk = sock.recv(4096)
        if not chunk:
            raise RuntimeError(f"WebSocket handshake closed by {host}")
        buf += chunk
    if b"101 " not in buf.split(b"\r\n", 1)[0]:
        raise RuntimeError(f"Unexpected WebSocket status: {buf[:120]!r}")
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
    masked = bytes(b ^ mask[i % 4] for i, b in enumerate(payload))
    sock.sendall(bytes(hdr) + masked)


def _recv_exact(sock: ssl.SSLSocket, n: int) -> bytes:
    buf = bytearray()
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise EOFError("WebSocket closed")
        buf.extend(chunk)
    return bytes(buf)


def ws_recv_text(sock: ssl.SSLSocket) -> str | None:
    while True:
        b0, b1 = _recv_exact(sock, 2)
        opcode = b0 & 0x0F
        masked = (b1 & 0x80) != 0
        ln = b1 & 0x7F
        if ln == 126:
            ln = struct.unpack("!H", _recv_exact(sock, 2))[0]
        elif ln == 127:
            ln = struct.unpack("!Q", _recv_exact(sock, 8))[0]
        mask_key = _recv_exact(sock, 4) if masked else b""
        data = _recv_exact(sock, ln) if ln > 0 else b""
        if masked:
            data = bytes(b ^ mask_key[i % 4] for i, b in enumerate(data))
        if opcode == 0x8:
            return None
        if opcode == 0x9:  # Ping -> Pong
            pong_hdr = bytearray([0x8A, 0x80 | min(len(data), 125)])
            m = os.urandom(4)
            pong_hdr.extend(m)
            pong_hdr.extend(bytes(b ^ m[i % 4] for i, b in enumerate(data[:125])))
            sock.sendall(bytes(pong_hdr))
            continue
        if opcode == 0x1:
            return data.decode("utf-8", errors="replace")


def read_rss_mb() -> float:
    try:
        for line in Path("/proc/self/status").read_text().splitlines():
            if line.startswith("VmRSS:"):
                kb = int(line.split()[1])
                return round(kb / 1024.0, 2)
    except Exception:
        pass
    return 0.0


def count_open_fds() -> int:
    try:
        return len(os.listdir("/proc/self/fd"))
    except Exception:
        return 0


def load_calibrated_bank1(bar0: mmap.mmap, spec: dict[str, Any]) -> int:
    trees = spec["banks"][1]
    toxic_sell = int(spec["risk"]["toxic_sell_thresh"])
    toxic_buy = int(spec["risk"]["toxic_buy_thresh"])

    # Set FULL_SHIELD (op_mode=2) and thresholds
    bar_write32(bar0, 0x0000, 0x2)
    bar_write32(bar0, 0x0014, ((toxic_buy & 0xFFFF) << 16) | (toxic_sell & 0xFFFF))

    for idx, t in enumerate(trees):
        sel = (
            ((int(t["right_feat"]) & 7) << 9)
            | ((int(t["left_feat"]) & 7) << 6)
            | ((int(t["root_feat"]) & 7) << 3)
            | ((idx & 3) << 1)
            | 1
        )
        bar_write32(bar0, 0x0024, sel)
        bar_write32(bar0, 0x0028, (((int(t["left_thresh"]) & 0xFFFF) << 16) | (int(t["root_thresh"]) & 0xFFFF)))
        bar_write32(bar0, 0x002C, (((int(t["leaves"][0]) & 0xFFFF) << 16) | (int(t["right_thresh"]) & 0xFFFF)))
        bar_write32(bar0, 0x0030, (((int(t["leaves"][2]) & 0xFFFF) << 16) | (int(t["leaves"][1]) & 0xFFFF)))
        bar_write32(bar0, 0x0034, int(t["leaves"][3]) & 0xFFFF)

    crc = compute_bank_crc16(trees)
    bar_write32(bar0, 0x0020, ((crc & 0xFFFF) << 16) | (1 << 3) | 1)
    bar_write32(bar0, 0x0020, 0x2)

    for s in (0, 1):
        bar_write32(bar0, 0x0040, s | (1 << 10) | (2 << 12))
        bar_write32(bar0, 0x004C, (s + 1) | (1 << 6) | (255 << 8))
        bar_write32(bar0, 0x0048, 770000 + s)
    return crc


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--spec", default="/opt/nanowire/spec/nanowire.json")
    parser.add_argument("--duration-hours", type=float, default=24.0)
    parser.add_argument("--out-dir", default="/opt/nanowire/soak_out")
    parser.add_argument("--agfi-id", default="agfi-02b84d9bef5268a3b")
    parser.add_argument("--kms-key-id", default="alias/nanowire-shadow-audit")
    parser.add_argument("--worm-bucket", default="")
    parser.add_argument("--s3-prefix", default="")
    parser.add_argument("--region", default="us-east-1")
    args = parser.parse_args()

    out_dir = Path(args.out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)
    spec = json.loads(Path(args.spec).read_text(encoding="utf-8"))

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

    crc16 = load_calibrated_bank1(bar0, spec)
    assert crc16 != 0, "Calibrated Bank 1 CRC-16 must be non-zero"
    crc_hex = f"0x{crc16:04X}"

    init_beat = pack_cli_new(0, 5001, 0, 1000, 10) + pack_cli_new(1, 5002, 0, 1000, 10)
    bar_write_beat512(bar4, 0, init_beat)
    frames_sent = 2

    audit_path = out_dir / "f2_24h_soak_audit.jsonl"
    prev_hash = "0" * 64
    audit_count = 0

    t_start = time.monotonic()
    t_end = t_start + (args.duration_hours * 3600.0)
    last_ckpt = t_start - 295.0  # upload first checkpoint quickly once ticks start
    rss_start = read_rss_mb()

    live_ticks = 0
    oe_triggers = 0
    c1_triggers = 0
    c2_triggers = 0
    ws_reconnects = 0
    lat_reservoir: list[float] = []
    RESERVOIR_CAP = 50000
    rng = random.Random(42)

    ws: ssl.SSLSocket | None = None
    ws_host = "www.deribit.com"
    backoff_s = 1.0

    def connect_feed() -> ssl.SSLSocket:
        nonlocal ws_host
        for host in ("www.deribit.com", "test.deribit.com"):
            try:
                s = ws_connect(host)
                ws_host = host
                ws_send_text(s, json.dumps({"jsonrpc": "2.0", "id": 1, "method": "public/set_heartbeat", "params": {"interval": 15}}))
                ws_send_text(s, json.dumps({"jsonrpc": "2.0", "id": 2, "method": "public/subscribe", "params": {"channels": ["ticker.BTC-PERPETUAL.100ms", "ticker.ETH-PERPETUAL.100ms"]}}))
                return s
            except Exception as exc:
                print(f"[WARN] {host} connect failed: {exc}", flush=True)
        raise RuntimeError("All Deribit WebSocket endpoints failed")

    def write_checkpoint(final: bool = False) -> dict[str, Any]:
        hw_rx = bar_read32(bar4, 0x1008)
        hw_oe = bar_read32(bar4, 0x100C)
        dropped = frames_sent - hw_rx
        sorted_lat = sorted(lat_reservoir) if lat_reservoir else [0.0]
        p50 = sorted_lat[len(sorted_lat) // 2]
        p99 = sorted_lat[(len(sorted_lat) * 99) // 100]
        snap = {
            "status": "COMPLETED" if final else "RUNNING",
            "agfi_id": args.agfi_id,
            "pci_dev": pci_dev,
            "gbdt_crc16": crc_hex,
            "ws_host": ws_host,
            "elapsed_hours": round((time.monotonic() - t_start) / 3600.0, 4),
            "target_hours": args.duration_hours,
            "live_ticks": live_ticks,
            "frames_sent": frames_sent,
            "hw_rx_frames": hw_rx,
            "hw_oe_frames": hw_oe,
            "dropped_frames": dropped,
            "oe_triggers": oe_triggers,
            "c1_triggers": c1_triggers,
            "c2_triggers": c2_triggers,
            "ws_reconnects": ws_reconnects,
            "internal_p50_us": round(p50, 2),
            "internal_p99_us": round(p99, 2),
            "rss_mb_start": rss_start,
            "rss_mb_now": read_rss_mb(),
            "open_fds": count_open_fds(),
            "audit_events": audit_count,
            "hash_chain_head_sha256": prev_hash,
        }
        ckpt_path = out_dir / "live_progress.json"
        ckpt_path.write_text(json.dumps(snap, indent=2) + "\n", encoding="utf-8")
        if args.worm_bucket and args.s3_prefix:
            subprocess.run(
                ["aws", "s3", "cp", str(ckpt_path), f"s3://{args.worm_bucket}/{args.s3_prefix}/live_progress.json", "--region", args.region],
                capture_output=True,
            )
        return snap

    print(f"[SOAK_START] pci={pci_dev} agfi={args.agfi_id} crc16={crc_hex} duration_h={args.duration_hours}", flush=True)

    with audit_path.open("a", encoding="utf-8") as audit_f:
        while time.monotonic() < t_end:
            try:
                if ws is None:
                    ws = connect_feed()
                    backoff_s = 1.0
                raw_msg = ws_recv_text(ws)
                if raw_msg is None:
                    raise EOFError("Remote closed WebSocket")

                msg = json.loads(raw_msg)
                if msg.get("method") == "heartbeat":
                    if msg.get("params", {}).get("type") == "test_request":
                        ws_send_text(ws, json.dumps({"jsonrpc": "2.0", "id": 99, "method": "public/test", "params": {}}))
                    continue

                params = msg.get("params")
                if not params or "data" not in params:
                    continue

                t0 = time.perf_counter_ns()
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
                    op = ob0 & 0xFF
                    if op in (0xC1, 0xC2):
                        oe_triggers += 1
                        if op == 0xC1:
                            c1_triggers += 1
                        else:
                            c2_triggers += 1
                        rec = {
                            "seq": audit_count,
                            "opcode": f"0x{op:02X}",
                            "sym_id": sym_id,
                            "tick": live_ticks,
                            "ts_ns": time.time_ns(),
                            "prev_hash": prev_hash,
                        }
                        rec_hash = hashlib.sha256(json.dumps(rec, sort_keys=True, separators=(",", ":")).encode("utf-8")).hexdigest()
                        rec["hash"] = rec_hash
                        prev_hash = rec_hash
                        audit_count += 1
                        audit_f.write(json.dumps(rec, separators=(",", ":")) + "\n")
                    cnt = bar_read32(bar0, 0x1018)

                dt_us = (time.perf_counter_ns() - t0) / 1000.0
                if len(lat_reservoir) < RESERVOIR_CAP:
                    lat_reservoir.append(dt_us)
                else:
                    j = rng.randint(0, live_ticks)
                    if j < RESERVOIR_CAP:
                        lat_reservoir[j] = dt_us

                live_ticks += 1
                now_m = time.monotonic()
                if now_m - last_ckpt >= 300.0:
                    audit_f.flush()
                    write_checkpoint(final=False)
                    last_ckpt = now_m
            except Exception as exc:
                ws_reconnects += 1
                print(f"[RECONNECT #{ws_reconnects}] {exc} (sleeping {backoff_s:.1f}s)", flush=True)
                if ws is not None:
                    try:
                        ws.close()
                    except Exception:
                        pass
                    ws = None
                time.sleep(backoff_s)
                backoff_s = min(30.0, backoff_s * 2.0)

    if ws is not None:
        try:
            ws.close()
        except Exception:
            pass

    final_snap = write_checkpoint(final=True)
    bar4.close()
    bar0.close()
    os.close(r4_fd)
    os.close(r0_fd)

    # Compress audit log & compute file SHA-256
    audit_gz = out_dir / "f2_24h_soak_audit.jsonl.gz"
    h_file = hashlib.sha256()
    with audit_path.open("rb") as src, gzip.open(audit_gz, "wb") as dst:
        while True:
            blk = src.read(65536)
            if not blk:
                break
            h_file.update(blk)
            dst.write(blk)

    manifest = {
        **final_snap,
        "audit_file_sha256": h_file.hexdigest(),
        "audit_file_bytes": audit_path.stat().st_size,
    }
    manifest_path = out_dir / "f2_24h_soak_manifest.json"
    manifest_path.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")

    # Sign manifest with AWS KMS & upload to S3 Object Lock (WORM)
    if args.kms_key_id:
        sig_b64 = out_dir / "f2_24h_soak_manifest.json.sig.b64"
        sig_res = subprocess.run(
            [
                "aws", "kms", "sign",
                "--region", args.region,
                "--key-id", args.kms_key_id,
                "--message", f"fileb://{manifest_path}",
                "--message-type", "RAW",
                "--signing-algorithm", "RSASSA_PSS_SHA_256",
                "--query", "Signature",
                "--output", "text",
            ],
            capture_output=True, text=True,
        )
        if sig_res.returncode == 0:
            sig_b64.write_text(sig_res.stdout.strip() + "\n", encoding="utf-8")

    if args.worm_bucket and args.s3_prefix:
        for f in (manifest_path, audit_gz, out_dir / "f2_24h_soak_manifest.json.sig.b64"):
            if f.exists():
                subprocess.run(
                    ["aws", "s3", "cp", str(f), f"s3://{args.worm_bucket}/{args.s3_prefix}/{f.name}", "--region", args.region],
                    check=False,
                )

    print(f"[SOAK_DONE] ticks={live_ticks} dropped={final_snap['dropped_frames']} p50={final_snap['internal_p50_us']}us p99={final_snap['internal_p99_us']}us", flush=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
