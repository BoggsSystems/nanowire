#!/usr/bin/env python3
"""Full 1,024-Instrument Capacity & Burst Stress Test (Live RTL + Control Plane).

Exercises:
  1. Provisioning all 1,024 BRAM slots (32 option underlyings + 512 option strikes + 480 spot/futures)
  2. SecurityID 10-bit XOR hash-collision audit (sequential CME-style vs random OPRA-style IDs)
  3. 2,048 simultaneous resting orders across all 1,024 slots + 10,240+ interleaved ticks
  4. Burst of 32 single-symbol 0xC1 cancels + 32 Options 0xC2 Asymmetric Mass-Cancels (0 FIFO drops)
  5. Per-symbol Kill-Switch across 8 boundary slots + SHA-256 audit verification
"""

from __future__ import annotations

from http.server import ThreadingHTTPServer
import json
import random
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "control-plane"))

from rtl_bridge import RtlAxiBridge  # noqa: E402
from server import ControlPlaneState, compute_bank_crc16, make_handler, sign_bank_hmac  # noqa: E402


def free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return int(s.getsockname()[1])


def http_req(base: str, method: str, path: str, token: str, body: dict | None = None) -> tuple[int, str]:
    headers = {"X-Nanowire-Token": token}
    data = None
    if body is not None:
        headers["Content-Type"] = "application/json"
        data = json.dumps(body).encode("utf-8")
    req = urllib.request.Request(f"{base}{path}", data=data, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=10) as resp:
            return resp.status, resp.read().decode("utf-8")
    except urllib.error.HTTPError as exc:
        return exc.code, exc.read().decode("utf-8")


def hash_sec_id(sid: int) -> int:
    return (sid & 0x3FF) ^ ((sid >> 10) & 0x3FF) ^ ((sid >> 20) & 0x3FF) ^ ((sid >> 30) & 0x3)


def measure_hash_collisions() -> tuple[int, int, int, int]:
    seq_ids = [100001 + i for i in range(1024)]
    rng = random.Random(42)
    rand_ids = rng.sample(range(1_000_000, 999_999_999), 1024)

    def _sim(ids: list[int], ways: int) -> int:
        buckets: dict[int, int] = {}
        drops = 0
        for x in ids:
            h = hash_sec_id(x)
            cnt = buckets.get(h, 0)
            if cnt >= ways:
                drops += 1
            else:
                buckets[h] = cnt + 1
        return drops

    return _sim(seq_ids, 1), _sim(seq_ids, 4), _sim(rand_ids, 1), _sim(rand_ids, 4)


def main() -> None:
    rtl_bin = ROOT / "obj_dir_appliance" / "Vnanowire_appliance_top"
    if not rtl_bin.exists():
        raise FileNotFoundError(f"Missing RTL simulator binary: {rtl_bin}")

    cfg_path = ROOT / "config" / "nanowire-config.json"
    spec_path = ROOT / "spec" / "nanowire.json"
    cfg = json.loads(cfg_path.read_text(encoding="utf-8"))
    hmac_secret = cfg["rbac"]["model_hmac_secret"]

    bport = free_port()
    rtl_proc = subprocess.Popen(
        [str(rtl_bin), "--bridge-port", str(bport)],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    bridge = None
    srv = None
    try:
        ready_line = rtl_proc.stdout.readline() if rtl_proc.stdout else ""
        assert "BRIDGE_READY" in ready_line, f"Bridge failed to start: {ready_line}"
        bridge = RtlAxiBridge("127.0.0.1", bport, timeout=10.0)

        with tempfile.TemporaryDirectory() as tmpdir:
            audit_path = Path(tmpdir) / "audit_1024.jsonl"
            state = ControlPlaneState(cfg_path, spec_path, audit_path, rtl_bridge=bridge)
            srv = ThreadingHTTPServer(("127.0.0.1", 0), make_handler(state))
            t = threading.Thread(target=srv.serve_forever, daemon=True)
            t.start()
            base = f"http://127.0.0.1:{srv.server_address[1]}"

            # -----------------------------------------------------------------
            # Phase 1: Provision all 1,024 slots via Control Plane -> AXI-Lite
            # -----------------------------------------------------------------
            t0 = time.time()
            for slot in range(1024):
                if slot < 32:
                    sym = f"UND{slot:02d}"
                    role, gid, delta = 1, slot + 1, 255
                elif slot < 544:
                    idx = slot - 32
                    gid = (idx % 32) + 1
                    role = 2 if (idx % 2 == 0) else 3
                    delta = 40 + ((idx * 17) % 180)
                    sym = f"OPT{slot:04d}"
                else:
                    sym = f"EQF{slot:04d}"
                    role, gid, delta = 0, 0, 0

                code, resp = http_req(
                    base, "POST", "/api/symbols/provision", "tok-it-ops",
                    {
                        "slot_id": slot,
                        "symbol": sym,
                        "sec_id": 500000 + slot,
                        "mode": 2,
                        "group_id": gid,
                        "opt_role": role,
                        "opt_delta": delta,
                    },
                )
                assert code == 200, f"Provision failed at slot {slot}: {code} {resp}"
            prov_elapsed = time.time() - t0
            code, raw = http_req(base, "GET", "/api/symbols", "tok-it-ops")
            assert code == 200
            sym_list = json.loads(raw)["symbols"]
            assert len(sym_list) == 1024, f"Expected 1024 symbols, got {len(sym_list)}"
            print(
                f"[PASS] Phase 1: Provisioned 1,024/1,024 slots in {prov_elapsed:.2f}s "
                f"({prov_elapsed / 1024 * 1000:.2f} ms/symbol)"
            )

            # -----------------------------------------------------------------
            # Phase 2: SecurityID 10-bit XOR Hash Collision Audit (1-Way vs 4-Way)
            # -----------------------------------------------------------------
            seq_1w, seq_4w, rand_1w, rand_4w = measure_hash_collisions()
            assert seq_4w == 0, f"Expected 0 4-way sequential collisions, got {seq_4w}"
            assert rand_4w <= 10, f"Expected <=10 4-way random collisions, got {rand_4w}"
            print(
                f"[PASS] Phase 2: SecurityID LUT Collisions (1,024 IDs) -> "
                f"Sequential CME: {seq_1w} (1-way) -> {seq_4w} (4-way) | "
                f"Random 32-bit OPRA/Nasdaq: {rand_1w} (1-way) -> {rand_4w} (4-way)"
            )

            # -----------------------------------------------------------------
            # Phase 3: FULL_SHIELD + Twin-Bank Flip + 2,048 Resting Orders + 10K+ Ticks
            # -----------------------------------------------------------------
            code, _ = http_req(base, "POST", "/api/mode", "tok-it-ops", {"op_mode": "FULL_SHIELD"})
            assert code == 200
            toxic_tree = {
                "root_feat": 4, "root_thresh": -1,
                "left_feat": 4, "left_thresh": -1,
                "right_feat": 4, "right_thresh": 0,
                "leaves": [-30, -30, 0, 30],
            }
            trees = [dict(toxic_tree) for _ in range(4)]
            code, _ = http_req(
                base, "POST", "/api/model/stage", "tok-quant",
                {
                    "trees": trees,
                    "crc16": compute_bank_crc16(trees),
                    "hmac_sha256": sign_bank_hmac(trees, hmac_secret),
                },
            )
            assert code == 200
            code, _ = http_req(base, "POST", "/api/model/flip", "tok-quant", {})
            assert code == 200

            # Post Bid + Ask resting orders on all 1,024 slots (2,048 simultaneous resting orders)
            for slot in range(1024):
                bridge.send_cli_new(slot, 0, 10000 + slot * 2, 1000 + (slot & 0x3F), 10)
                bridge.send_cli_new(slot, 1, 10001 + slot * 2, 1002 + (slot & 0x3F), 10)
            bridge.drain_frames()

            # 3A: 10,240 benign ticks (10 passes x 1,024 slots) -> must produce ZERO false cancels
            t1 = time.time()
            for _ in range(10):
                for slot in range(1024):
                    px = 1000 + (slot & 0x3F)
                    bridge.send_md_tick(slot, px, 20, px + 2, 20, 0, 5, px + 1, 0)
            benign_fr = bridge.drain_frames()
            assert len(benign_fr["oe_frames"]) == 0, f"Unexpected false cancels on benign flow: {len(benign_fr['oe_frames'])}"
            benign_elapsed = time.time() - t1
            print(f"[PASS] Phase 3A: 10,240 benign ticks across all 1,024 slots -> 0 false cancels ({benign_elapsed:.2f}s)")

            # 3B: Toxic sweeps on 32 spot slots (544..575) -> exact 0xC1 single cancels on those 32 slots
            c1_syms = set()
            for slot in range(544, 576):
                px = 1000 + (slot & 0x3F)
                bridge.send_md_tick(slot, px, 10, px + 2, 10, 0, 5, px - 12, 0)
                fr = bridge.drain_frames()
                assert len(fr["oe_frames"]) == 1, f"Expected 1 0xC1 frame for slot {slot}, got {len(fr['oe_frames'])}"
                b0 = fr["oe_frames"][0]["b0"]
                assert (b0 & 0xFF) == 0xC1
                oe_sym = ((b0 >> 8) & 0x7) | (((b0 >> 12) & 0x7F) << 3)
                c1_syms.add(oe_sym)
            assert c1_syms == set(range(544, 576)), f"Slot isolation mismatch: {c1_syms}"
            print("[PASS] Phase 3B: 32 targeted spot sweeps -> 32 exact 0xC1 cancels (100% slot isolation)")

            # 3C: Burst of 32 Options Underlying sweeps (slots 0..31)
            # Underlyings with resting quotes emit both 0xC1 (own quote) and 0xC2 (option chain mass-cancel)
            c2_groups = set()
            c1_und_syms = set()
            for slot in range(32):
                px = 1000 + (slot & 0x3F)
                lead = (px - 15) if (slot % 2 == 0) else (px + 15)
                bridge.send_md_tick(slot, px, 10, px + 2, 10, 0, 5, lead, 0)
                fr = bridge.drain_frames()
                for f in fr["oe_frames"]:
                    b0 = f["b0"]
                    opcode = b0 & 0xFF
                    if opcode == 0xC2:
                        c2_groups.add((b0 >> 8) & 0x3F)
                    elif opcode == 0xC1:
                        c1_und_syms.add(((b0 >> 8) & 0x7) | (((b0 >> 12) & 0x7F) << 3))
            assert c2_groups == set(range(1, 33)), f"Expected all 32 option groups, got {len(c2_groups)}"
            assert c1_und_syms == set(range(32)), f"Expected all 32 underlying 0xC1 cancels, got {len(c1_und_syms)}"
            print("[PASS] Phase 3C: 32 Options Underlying sweeps -> all 32 0xC2 Mass-Cancels + 32 0xC1 cancels emitted (0 drops)")

            # 3D: Per-symbol Kill-Switch on 8 boundary slots (adjacent neighbors untouched)
            kill_slots = [0, 127, 256, 511, 512, 768, 999, 1023]
            for s in kill_slots:
                code, _ = http_req(base, "POST", "/api/symbols/kill", "tok-risk-1", {"slot_id": s, "engaged": True})
                assert code == 200
                fr = bridge.drain_frames()
                assert len(fr["oe_frames"]) == 1
                b0 = fr["oe_frames"][0]["b0"]
                oe_sym = ((b0 >> 8) & 0x7) | (((b0 >> 12) & 0x7F) << 3)
                assert oe_sym == s, f"Kill bleed: expected {s}, got {oe_sym}"
            print(f"[PASS] Phase 3D: Per-symbol Kill-Switch across 8 boundary slots {kill_slots} -> 0 bleed")

            # -----------------------------------------------------------------
            # Phase 4: CSR Telemetry & SHA-256 Audit Verification
            # -----------------------------------------------------------------
            st = json.loads(http_req(base, "GET", "/api/status", "tok-it-ops")[1])
            hw = st["telemetry_hw"]
            assert hw["hw_ticks"] >= 10304, f"Expected >=10304 hw_ticks, got {hw['hw_ticks']}"
            assert hw["hw_cancels"] == 72, f"Expected 72 single cancels (32+32+8), got {hw['hw_cancels']}"
            assert hw["mass_cancels"] == 32, f"Expected 32 mass cancels, got {hw['mass_cancels']}"

            code, audit_raw = http_req(base, "GET", "/api/audit/verify", "tok-it-ops")
            assert code == 200
            audit = json.loads(audit_raw)
            assert audit["valid"] is True and audit["entries"] >= 1035, f"Audit failed: {audit}"
            print(
                f"[PASS] Phase 4: CSR hw_ticks={hw['hw_ticks']}, hw_cancels={hw['hw_cancels']}, "
                f"mass_cancels={hw['mass_cancels']} | SHA-256 audit valid=True ({audit['entries']} entries)"
            )
            print("ALL 1,024-INSTRUMENT STRESS TESTS PASSED")
    finally:
        if srv is not None:
            srv.shutdown()
            srv.server_close()
        if bridge is not None:
            bridge.close()
        if rtl_proc.poll() is None:
            rtl_proc.terminate()
            try:
                rtl_proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                rtl_proc.kill()


if __name__ == "__main__":
    main()
