#!/usr/bin/env python3
"""Live Real-Data Multi-Symbol Virtual 1U Appliance Replay (5 Pairs -> Verilator RTL + Control Plane)."""

from __future__ import annotations

import argparse
import json
import socket
import subprocess
import sys
import tempfile
import threading
import urllib.error
import urllib.request
from http.server import ThreadingHTTPServer
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))
sys.path.insert(0, str(ROOT / "control-plane"))

from quant.train_gbdt import load_csv_stream  # noqa: E402
from rtl_bridge import RtlAxiBridge  # noqa: E402
from server import ControlPlaneState, compute_bank_crc16, make_handler, sign_bank_hmac  # noqa: E402

PAIRS = [
    (0, "BTC/USD", "BTC_USD.csv.gz"),
    (1, "ETH/USD", "ETH_USD.csv.gz"),
    (2, "SOL/USD", "SOL_USD.csv.gz"),
    (3, "XRP/USD", "XRP_USD.csv.gz"),
    (4, "LINK/USD", "LINK_USD.csv.gz"),
]


def clamp16(v: int) -> int:
    return max(-32768, min(32767, int(v)))


def free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return int(s.getsockname()[1])


def http_req(base: str, method: str, path: str, token: str | None = None, body: dict | None = None) -> tuple[int, str]:
    headers = {}
    if token:
        headers["X-Nanowire-Token"] = token
    data = None
    if body is not None:
        headers["Content-Type"] = "application/json"
        data = json.dumps(body).encode("utf-8")
    req = urllib.request.Request(base + path, data=data, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=10) as resp:
            return resp.status, resp.read().decode("utf-8")
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode("utf-8")


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--data-dir", required=True)
    parser.add_argument("--max-ticks-per-sym", type=int, default=500)
    args = parser.parse_args()

    data_dir = Path(args.data_dir)
    sim_bin = ROOT / "obj_dir_appliance" / "Vnanowire_appliance_top"
    if not sim_bin.exists():
        print(f"Missing {sim_bin}", file=sys.stderr)
        return 1

    # Load up to max_ticks_per_sym for each available pair, centering prices around 1000 for int16 RTL
    streams: dict[int, tuple[str, list[tuple[int, int, int, int, int, int, int]]]] = {}
    for sym_id, label, fname in PAIRS:
        fpath = data_dir / fname
        if not fpath.exists():
            continue
        bp, bq, ap, aq, tsq, lm, lq, mid = load_csv_stream(fpath)
        n = min(len(bp), args.max_ticks_per_sym)
        if n == 0:
            continue
        base_mid = int(mid[0])
        rows = []
        for i in range(n):
            bpx = clamp16(int(bp[i]) - base_mid + 1000)
            apx = clamp16(int(ap[i]) - base_mid + 1000)
            lmid = clamp16(int(lm[i]) - base_mid + 1000) if int(lm[i]) != 0 else 0
            rows.append((
                bpx,
                clamp16(max(1, int(bq[i]))),
                apx,
                clamp16(max(1, int(aq[i]))),
                clamp16(int(tsq[i])),
                lmid,
                clamp16(int(lq[i])),
            ))
        streams[sym_id] = (label, rows)

    if not streams:
        print("No streams loaded!", file=sys.stderr)
        return 1

    bport = free_port()
    proc = subprocess.Popen(
        [str(sim_bin), "--bridge-port", str(bport)],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    try:
        ready = proc.stdout.readline() if proc.stdout else ""
        assert "BRIDGE_READY" in ready, f"RTL bridge failed: {ready}"
        bridge = RtlAxiBridge("127.0.0.1", bport)

        with tempfile.TemporaryDirectory() as td:
            cfg_path = ROOT / "config" / "nanowire-config.json"
            spec_path = ROOT / "spec" / "nanowire.json"
            cfg = json.loads(cfg_path.read_text(encoding="utf-8"))
            spec = json.loads(spec_path.read_text(encoding="utf-8"))
            secret = cfg["rbac"]["model_hmac_secret"]

            state = ControlPlaneState(cfg_path, spec_path, Path(td) / "live_audit.jsonl", rtl_bridge=bridge)
            srv = ThreadingHTTPServer(("127.0.0.1", 0), make_handler(state))
            t = threading.Thread(target=srv.serve_forever, daemon=True)
            t.start()
            base = f"http://127.0.0.1:{srv.server_address[1]}"

            try:
                # 1. Switch to FULL_SHIELD as it_ops
                code, _ = http_req(base, "POST", "/api/mode", token="tok-it-ops", body={"op_mode": "FULL_SHIELD"})
                assert code == 200

                # 2. Stage & flip trained Bank 1 model as quant
                bank1 = spec["banks"][1]
                crc16 = compute_bank_crc16(bank1)
                sig = sign_bank_hmac(bank1, secret)
                code, _ = http_req(
                    base, "POST", "/api/model/stage", token="tok-quant",
                    body={"trees": bank1, "crc16": crc16, "hmac_sha256": sig},
                )
                assert code == 200
                code, raw = http_req(base, "POST", "/api/model/flip", token="tok-quant", body={})
                assert code == 200 and json.loads(raw)["active_bank"] == 1

                # 3. Arm resting bid & ask orders on all active symbols
                oid = 10000
                for sym_id in streams:
                    bridge.send_cli_new(sym_id, 0, oid, 1000, 10)
                    oid += 1
                    bridge.send_cli_new(sym_id, 1, oid, 1002, 10)
                    oid += 1

                # 4. Stream interleaved real market ticks across all 5 symbols
                max_len = max(len(v[1]) for v in streams.values())
                total_ticks = 0
                oe_total = 0
                tap_total = 0
                per_sym_cancels = {s: 0 for s in streams}

                for i in range(max_len):
                    for sym_id, (_, rows) in streams.items():
                        if i >= len(rows):
                            continue
                        bpx, bq, apx, aq, tsq, lmid, lq = rows[i]
                        bridge.send_md_tick(sym_id, bpx, bq, apx, aq, tsq, 10, lmid, lq)
                        total_ticks += 1
                        frames = bridge.drain_frames()
                        if frames["oe_frames"]:
                            oe_total += len(frames["oe_frames"])
                            for fr in frames["oe_frames"]:
                                s = fr["b0"] & 0x700
                                sym_out = s >> 8
                                side_out = (fr["b0"] >> 11) & 1
                                if sym_out in per_sym_cancels:
                                    per_sym_cancels[sym_out] += 1
                                # Re-arm resting quote on canceled side
                                bridge.send_cli_new(sym_out, side_out, oid, bpx if side_out == 0 else apx, 10)
                                oid += 1
                        tap_total += len(frames["tap_frames"])

                _, st_raw = http_req(base, "GET", "/api/status", token="tok-it-ops")
                st = json.loads(st_raw)
                _, aud_raw = http_req(base, "GET", "/api/audit/verify", token="tok-it-ops")
                aud = json.loads(aud_raw)

                print("==========================================================")
                print("  NANOWIRE VIRTUAL 1U APPLIANCE — LIVE MULTI-SYMBOL REPLAY")
                print("==========================================================")
                print(f"  Active Symbols     : {len(streams)} ({', '.join(v[0] for v in streams.values())})")
                print(f"  Real Ticks Replayed: {total_ticks}")
                print(f"  Active ML Bank     : Bank {st['active_bank']} (Signed HMAC+CRC16 Hot-Swap)")
                print(f"  HW OE Cancels Fired: {st['telemetry_hw']['hw_cancels']} (AXI-Stream OE frames: {oe_total})")
                print(f"  PTP Mirror TAP Out : {tap_total} frames (last_ptp_ts_ns={st['telemetry_hw']['last_ptp_ts_ns']})")
                for sym_id, (label, _) in streams.items():
                    print(f"    - {label:<9}: {per_sym_cancels[sym_id]} live hardware cancels")
                print(f"  SHA-256 Audit Log  : valid={aud['valid']} (entries={aud['entries']})")
                print("==========================================================")
            finally:
                srv.shutdown()
                srv.server_close()
                bridge.close()
    finally:
        if proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                proc.kill()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
