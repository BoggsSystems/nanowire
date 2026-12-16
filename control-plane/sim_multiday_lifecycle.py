#!/usr/bin/env python3
"""5-Day Production Lifecycle E2E Simulation: Provisioning, Live Ticks, Futures Roll, Options Mass-Cancel, 4-Eyes & Faults."""

from __future__ import annotations

import argparse
import csv
import gzip
import json
import socket
import subprocess
import sys
import tempfile
import threading
import urllib.error
import urllib.request
import zlib
from http.server import ThreadingHTTPServer
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))
sys.path.insert(0, str(ROOT / "control-plane"))

from rtl_bridge import REG_MAX_POS_COLLAR, RtlAxiBridge  # noqa: E402
from server import ControlPlaneState, compute_bank_crc16, make_handler, sign_bank_hmac  # noqa: E402

CRYPTO_PAIRS = [
    (0, "BTC/USD", "BTC_USD.csv.gz", 100001),
    (1, "ETH/USD", "ETH_USD.csv.gz", 100002),
    (2, "SOL/USD", "SOL_USD.csv.gz", 100003),
    (3, "XRP/USD", "XRP_USD.csv.gz", 100004),
    (4, "LINK/USD", "LINK_USD.csv.gz", 100005),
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


def load_centered_streams(data_dir: Path, max_ticks_per_sym: int) -> dict[int, list[tuple[int, int, int, int, int, int, int]]]:
    streams: dict[int, list[tuple[int, int, int, int, int, int, int]]] = {}
    for sym_id, _, fname, _ in CRYPTO_PAIRS:
        fpath = data_dir / fname
        if not fpath.exists():
            continue
        raw_rows: list[tuple[int, int, int, int, int, int, int]] = []
        with gzip.open(fpath, "rt", encoding="utf-8") as f:
            try:
                for r in csv.DictReader(f):
                    b = int(r["bid_px"])
                    a = int(r["ask_px"])
                    if b <= 0 or a <= b:
                        continue
                    raw_rows.append((
                        b, int(r["bid_qty"]), a, int(r["ask_qty"]),
                        int(r["trade_signed_qty"]), int(r.get("lead_mid_px", 0)), int(r.get("liq_signed_qty", 0)),
                    ))
                    if len(raw_rows) >= max_ticks_per_sym:
                        break
            except (EOFError, OSError, zlib.error, ValueError, KeyError):
                pass
        if not raw_rows:
            continue
        base_mid = (raw_rows[0][0] + raw_rows[0][2]) >> 1
        rows = []
        for b, bq, a, aq, tsq, lm, lq in raw_rows:
            bpx = clamp16(b - base_mid + 1000)
            apx = clamp16(a - base_mid + 1000)
            if apx <= bpx:
                apx = clamp16(bpx + 1)
            lmid = clamp16(lm - base_mid + 1000) if lm != 0 else 0
            rows.append((bpx, clamp16(max(1, bq)), apx, clamp16(max(1, aq)), clamp16(tsq), lmid, clamp16(lq)))
        streams[sym_id] = rows
    return streams


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--data-dir", required=True)
    parser.add_argument("--ticks-per-day", type=int, default=120)
    args = parser.parse_args()

    sim_bin = ROOT / "obj_dir_appliance" / "Vnanowire_appliance_top"
    if not sim_bin.exists():
        print(f"Missing {sim_bin}; run `make appliance` first.", file=sys.stderr)
        return 1

    streams = load_centered_streams(Path(args.data_dir), args.ticks_per_day * 3)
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
            secret = cfg["rbac"]["model_hmac_secret"]

            state = ControlPlaneState(cfg_path, spec_path, Path(td) / "multiday_audit.jsonl", rtl_bridge=bridge)
            srv = ThreadingHTTPServer(("127.0.0.1", 0), make_handler(state))
            t = threading.Thread(target=srv.serve_forever, daemon=True)
            t.start()
            base = f"http://127.0.0.1:{srv.server_address[1]}"

            try:
                # -----------------------------------------------------------------
                # DAY 1: Commissioning & SHADOW_TAP Pilot
                # -----------------------------------------------------------------
                code, raw = http_req(base, "GET", "/api/status", token="tok-it-ops")
                assert code == 200
                st = json.loads(raw)
                assert st["op_mode"] == "SHADOW_TAP" and st["tx_laser_en"] is False and st["telemetry_hw"]["rtl_attached"]

                for sym_id, name, _, sec_id in CRYPTO_PAIRS:
                    c, _ = http_req(
                        base, "POST", "/api/symbols/provision", token="tok-it-ops",
                        body={"slot_id": sym_id, "symbol": name, "sec_id": sec_id, "mode": 2},
                    )
                    assert c == 200

                bridge.send_cli_new(0, 0, 10001, 1000, 10)
                day1_ticks = 0
                for sym_id, rows in streams.items():
                    for r in rows[: args.ticks_per_day]:
                        bridge.send_md_tick(sym_id, r[0], r[1], r[2], r[3], r[4], 10, r[5], r[6])
                        day1_ticks += 1
                # Inject synthetic shadow sweep (Bank 0 default)
                bridge.send_md_tick(0, 1000, 10, 1002, 10, -25, 10, 985, -100)
                d1_fr = bridge.drain_frames()
                assert len(d1_fr["oe_frames"]) == 0, f"SHADOW_TAP leaked OE frames: {d1_fr}"
                print(f"[PASS] Day 1 (Shadow Pilot): 5 pairs provisioned, {day1_ticks} live ticks, 0 OE leaks, {len(d1_fr['tap_frames'])} TAP events")

                # -----------------------------------------------------------------
                # DAY 2: Go-Live (FULL_SHIELD), Signed AI Hot-Swap & Race Absorption
                # -----------------------------------------------------------------
                c, raw = http_req(base, "POST", "/api/mode", token="tok-it-ops", body={"op_mode": "FULL_SHIELD"})
                assert c == 200 and json.loads(raw)["tx_laser_en"] is True

                toxic_tree = {
                    "root_feat": 4, "root_thresh": -1,
                    "left_feat": 4, "left_thresh": -1,
                    "right_feat": 4, "right_thresh": 0,
                    "leaves": [-30, -30, 0, 30],
                }
                bank1 = [dict(toxic_tree) for _ in range(4)]
                c, _ = http_req(
                    base, "POST", "/api/model/stage", token="tok-quant",
                    body={"trees": bank1, "crc16": compute_bank_crc16(bank1), "hmac_sha256": sign_bank_hmac(bank1, secret)},
                )
                assert c == 200
                c, raw = http_req(base, "POST", "/api/model/flip", token="tok-quant", body={})
                assert c == 200 and json.loads(raw)["active_bank"] == 1

                # Stream live ticks on Day 2 then trigger photo-finish fill-vs-cancel race on BTC (slot 0)
                day2_ticks = 0
                for sym_id, rows in streams.items():
                    for r in rows[args.ticks_per_day : args.ticks_per_day * 2]:
                        bridge.send_md_tick(sym_id, r[0], r[1], r[2], r[3], r[4], 10, r[5], r[6])
                        day2_ticks += 1
                bridge.drain_frames()
                bridge.send_cli_new(0, 0, 20001, 1000, 10)
                bridge.send_md_tick(0, 1000, 10, 1002, 10, 0, 10, 990, 0) # toxic sell -> cancels 20001
                d2_fr = bridge.drain_frames()
                assert len(d2_fr["oe_frames"]) == 1 and (d2_fr["oe_frames"][0]["b0"] & 0xFF) == 0xC1
                bridge.send_exch_rpt(0, 3, 0, 20001, 0) # RPT_CXL_REJ -> absorbed
                _, st2 = http_req(base, "GET", "/api/status", token="tok-it-ops")
                assert json.loads(st2)["telemetry_hw"]["races_absorbed"] >= 1
                print(f"[PASS] Day 2 (Go-Live & Hot-Swap): Bank 1 live, {day2_ticks} ticks, 0xC1 cancel & race absorbed")

                # -----------------------------------------------------------------
                # DAY 3: Quarterly Futures Roll (ESZ6 -> ESH7) & NVDA Options Launch
                # -----------------------------------------------------------------
                c, _ = http_req(
                    base, "POST", "/api/symbols/provision", token="tok-it-ops",
                    body={"slot_id": 347, "symbol": "ESZ6", "sec_id": 42002318, "mode": 2},
                )
                assert c == 200
                bridge.send_cli_new(347, 0, 30001, 5000, 10)
                bridge.send_md_tick(347, 5000, 10, 5002, 10, 0, 5, 5001, 0) # safe

                # Roll to ESH7 (348) & disable ESZ6 (347) mid-stream
                c, _ = http_req(
                    base, "POST", "/api/symbols/provision", token="tok-it-ops",
                    body={"slot_id": 348, "symbol": "ESH7", "sec_id": 42002319, "mode": 2},
                )
                assert c == 200
                c, _ = http_req(
                    base, "POST", "/api/symbols/provision", token="tok-it-ops",
                    body={"slot_id": 347, "symbol": "ESZ6", "sec_id": 42002318, "enabled": False, "mode": 0},
                )
                assert c == 200
                bridge.send_cli_new(348, 0, 30002, 5010, 10)
                bridge.send_md_tick(348, 5010, 10, 5012, 10, 0, 5, 5011, 0) # safe on ESH7
                bridge.drain_frames()

                # Launch NVDA Options Chain (slot 10, group=1, role=UNDERLYING) & fire upward sweep
                c, _ = http_req(
                    base, "POST", "/api/symbols/provision", token="tok-it-ops",
                    body={"slot_id": 10, "symbol": "NVDA", "sec_id": 770010, "mode": 2, "group_id": 1, "opt_role": 1, "opt_delta": 255},
                )
                assert c == 200
                bridge.send_md_tick(10, 1000, 10, 1002, 10, 0, 5, 1015, 0)
                d3_fr = bridge.drain_frames()
                assert len(d3_fr["oe_frames"]) == 1
                mc_b0 = d3_fr["oe_frames"][0]["b0"]
                assert (mc_b0 & 0xFF) == 0xC2 and ((mc_b0 >> 8) & 0x3F) == 1 and ((mc_b0 >> 14) & 0x3) == 2
                assert ((mc_b0 >> 16) & 0xFF) == 38
                print("[PASS] Day 3 (Futures Roll & Options): ESZ6->ESH7 rolled zero-downtime, NVDA 0xC2 Mass-Cancel fired")

                # -----------------------------------------------------------------
                # DAY 4: Volatility Event (4-Eyes, Per-Symbol Kill, Rollback, Manual Mass-Cancel)
                # -----------------------------------------------------------------
                c, _ = http_req(base, "POST", "/api/risk/propose", token="tok-quant", body={"updates": {"max_pos": 300}})
                assert c == 403
                c, raw = http_req(base, "POST", "/api/risk/propose", token="tok-risk-1", body={"updates": {"max_pos": 300}})
                assert c == 202
                pid = json.loads(raw)["proposal_id"]
                c, _ = http_req(base, "POST", "/api/risk/approve", token="tok-risk-2", body={"proposal_id": pid})
                assert c == 200 and (bridge.axi_read(REG_MAX_POS_COLLAR) & 0xFFFF) == 300

                # Per-symbol Kill-Switch on XRP/USD (slot 3) while BTC/USD (slot 0) stays live
                bridge.send_cli_new(3, 0, 40001, 2000, 10)
                bridge.send_cli_new(0, 0, 40002, 1000, 10)
                bridge.drain_frames()
                c, _ = http_req(base, "POST", "/api/symbols/kill", token="tok-risk-1", body={"slot_id": 3, "engaged": True})
                assert c == 200
                d4_fr = bridge.drain_frames()
                assert len(d4_fr["oe_frames"]) == 1
                b0 = d4_fr["oe_frames"][0]["b0"]
                assert (((b0 >> 8) & 0x7) | (((b0 >> 12) & 0x7F) << 3)) == 3

                # 1-cycle model rollback (Bank 1 -> Bank 0) + Risk Officer manual NVDA group pull
                c, raw = http_req(base, "POST", "/api/model/rollback", token="tok-quant", body={})
                assert c == 200 and json.loads(raw)["active_bank"] == 0
                c, _ = http_req(
                    base, "POST", "/api/options/mass-cancel", token="tok-risk-1",
                    body={"group_id": 1, "mask": 3, "min_delta": 0},
                )
                assert c == 200
                d4_mc = bridge.drain_frames()
                assert len(d4_mc["oe_frames"]) == 1 and (d4_mc["oe_frames"][0]["b0"] & 0xFF) == 0xC2
                print("[PASS] Day 4 (Volatility Controls): 4-eyes max_pos=300, XRP slot-3 kill, 1-cyc rollback, manual NVDA pull")

                # -----------------------------------------------------------------
                # DAY 5: Fault Injection (PTP Loss, Global Kill-Switch) & Regulatory Audit
                # -----------------------------------------------------------------
                bridge.set_ptp(False)
                _, st5a = http_req(base, "GET", "/api/status", token="tok-it-ops")
                s5a = json.loads(st5a)
                assert s5a["telemetry_hw"]["ptp_locked"] is False and s5a["telemetry_hw"]["effective_op_mode"] == 1
                bridge.set_ptp(True)
                _, st5b = http_req(base, "GET", "/api/status", token="tok-it-ops")
                assert json.loads(st5b)["telemetry_hw"]["effective_op_mode"] == 2

                c, _ = http_req(base, "POST", "/api/kill-switch", token="tok-risk-1", body={"engaged": True})
                assert c == 200
                _, st5c = http_req(base, "GET", "/api/status", token="tok-it-ops")
                s5c = json.loads(st5c)
                assert s5c["tx_laser_en"] is False

                _, aud_raw = http_req(base, "GET", "/api/audit/verify", token="tok-it-ops")
                aud = json.loads(aud_raw)
                assert aud["valid"] is True
                _, sym_raw = http_req(base, "GET", "/api/symbols", token="tok-it-ops")
                syms = json.loads(sym_raw)
                _, met_raw = http_req(base, "GET", "/metrics")
                assert "nanowire_mass_cancels_total 2" in met_raw

                print("==========================================================")
                print("  5-DAY PRODUCTION LIFECYCLE E2E SCORECARD — ALL PASSED")
                print("==========================================================")
                print(f"  Total Live Ticks Processed : {s5c['telemetry_hw']['hw_ticks']}")
                print(f"  Provisioned Instruments    : {syms['provisioned']} / {syms['capacity']} slots")
                print(f"  HW Single Cancels (0xC1)   : {s5c['telemetry_hw']['hw_cancels']}")
                print(f"  Options Mass-Cancels (0xC2): {s5c['telemetry_hw']['mass_cancels']}")
                print(f"  Photo-Finish Races Absorbed: {s5c['telemetry_hw']['races_absorbed']}")
                print(f"  SHA-256 Audit Chain        : valid={aud['valid']} ({aud['entries']} entries)")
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
