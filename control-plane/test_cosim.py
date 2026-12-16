#!/usr/bin/env python3
"""Phase 3 End-to-End Co-Simulation Test: Control Plane HTTP/RBAC <-> Live Verilator RTL."""

from __future__ import annotations

import json
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request
from http.server import ThreadingHTTPServer
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from rtl_bridge import REG_MAX_POS_COLLAR, RtlAxiBridge
from server import ControlPlaneState, compute_bank_crc16, make_handler, sign_bank_hmac

ROOT = Path(__file__).resolve().parent.parent
SIM_BIN = ROOT / "obj_dir_appliance" / "Vnanowire_appliance_top"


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
        with urllib.request.urlopen(req, timeout=5) as resp:
            return resp.status, resp.read().decode("utf-8")
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode("utf-8")


def main() -> int:
    if not SIM_BIN.exists():
        print(f"Missing {SIM_BIN}; build with `make appliance` first.", file=sys.stderr)
        return 1

    bport = free_port()
    proc = subprocess.Popen(
        [str(SIM_BIN), "--bridge-port", str(bport)],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    try:
        ready_line = proc.stdout.readline() if proc.stdout else ""
        assert "BRIDGE_READY" in ready_line, f"Bridge failed to start: {ready_line}"

        bridge = RtlAxiBridge("127.0.0.1", bport)
        with tempfile.TemporaryDirectory() as td:
            audit_path = Path(td) / "cosim_audit.jsonl"
            cfg_path = ROOT / "config" / "nanowire-config.json"
            spec_path = ROOT / "spec" / "nanowire.json"
            cfg = json.loads(cfg_path.read_text(encoding="utf-8"))
            secret = cfg["rbac"]["model_hmac_secret"]

            state = ControlPlaneState(cfg_path, spec_path, audit_path, rtl_bridge=bridge)
            srv = ThreadingHTTPServer(("127.0.0.1", 0), make_handler(state))
            t = threading.Thread(target=srv.serve_forever, daemon=True)
            t.start()
            base = f"http://127.0.0.1:{srv.server_address[1]}"

            try:
                # 1. Initial RTL-backed status
                code, raw = http_req(base, "GET", "/api/status", token="tok-it-ops")
                assert code == 200
                st = json.loads(raw)
                assert st["op_mode"] == "SHADOW_TAP"
                assert st["tx_laser_en"] is False
                assert st["telemetry_hw"]["rtl_attached"] is True
                print("[PASS] Co-Sim 1: Initial SHADOW_TAP & Live RTL CSR Sync")

                # 2. IT Ops switches to FULL_SHIELD -> live RTL tx_laser_en == True
                code, raw = http_req(base, "POST", "/api/mode", token="tok-it-ops", body={"op_mode": "FULL_SHIELD"})
                assert code == 200
                st = json.loads(raw)
                assert st["tx_laser_en"] is True
                assert st["telemetry_hw"]["effective_op_mode"] == 2
                print("[PASS] Co-Sim 2: FULL_SHIELD Mode Propagated to Live RTL CSR")

                # 3. Quant stages signed toxic model -> flips to Bank 1 -> RTL active_bank == 1
                toxic_tree = {
                    "root_feat": 4, "root_thresh": -1,
                    "left_feat": 4, "left_thresh": -1,
                    "right_feat": 4, "right_thresh": 0,
                    "leaves": [-30, -30, 0, 30],
                }
                trees = [dict(toxic_tree) for _ in range(4)]
                crc16 = compute_bank_crc16(trees)
                sig = sign_bank_hmac(trees, secret)
                code, _ = http_req(
                    base, "POST", "/api/model/stage", token="tok-quant",
                    body={"trees": trees, "crc16": crc16, "hmac_sha256": sig},
                )
                assert code == 200
                code, raw = http_req(base, "POST", "/api/model/flip", token="tok-quant", body={})
                assert code == 200
                assert json.loads(raw)["active_bank"] == 1
                code, raw = http_req(base, "GET", "/api/status", token="tok-it-ops")
                assert json.loads(raw)["active_bank"] == 1
                print("[PASS] Co-Sim 3: Signed Model Staged & Flipped to Bank 1 in Live RTL")

                # 4. Inject resting orders on Sym 0 & Sym 2 + toxic sweep on Sym 0
                bridge.send_cli_new(0, 0, 5001, 1000, 10)
                bridge.send_cli_new(2, 0, 6001, 2000, 10)
                bridge.send_md_tick(0, 1000, 10, 1002, 10, 0, 5, 990, 0)
                frames = bridge.drain_frames()
                assert len(frames["oe_frames"]) == 1, f"Expected 1 OE frame, got {frames}"
                assert (frames["oe_frames"][0]["b0"] >> 8) & 0x7 == 0
                assert len(frames["tap_frames"]) >= 1
                print("[PASS] Co-Sim 4: Live Wire Frame Cancel Egress + PTP Mirror TAP Verified")

                # 5. Photo-finish race absorbed -> CSR + Prometheus /metrics
                bridge.send_exch_rpt(0, 3, 0, 5001, 0)
                code, raw = http_req(base, "GET", "/metrics")
                assert code == 200
                assert "nanowire_hw_cancels_total 1" in raw
                assert "nanowire_races_absorbed_total 1" in raw
                print("[PASS] Co-Sim 5: Photo-Finish Race Absorbed Reflected in Prometheus /metrics")

                # 6. Separation of duties + 4-eyes risk cap raise -> RTL CSR updated
                code, _ = http_req(base, "POST", "/api/risk/propose", token="tok-quant", body={"updates": {"max_pos": 250}})
                assert code == 403
                code, raw = http_req(base, "POST", "/api/risk/propose", token="tok-risk-1", body={"updates": {"max_pos": 250}})
                assert code == 202
                pid = json.loads(raw)["proposal_id"]
                code, _ = http_req(base, "POST", "/api/risk/approve", token="tok-risk-2", body={"proposal_id": pid})
                assert code == 200
                reg_val = bridge.axi_read(REG_MAX_POS_COLLAR)
                assert (reg_val & 0xFFFF) == 250, f"Expected RTL max_pos=250, got {reg_val & 0xFFFF}"
                print("[PASS] Co-Sim 6: 4-Eyes Risk Approval Updated Live RTL REG_MAX_POS_COLLAR=250")

                # 8. Provision slot 347 (ESZ6) in 1,024-symbol BRAM core & test per-symbol Kill-Switch
                code, raw = http_req(
                    base, "POST", "/api/symbols/provision", token="tok-it-ops",
                    body={"slot_id": 347, "symbol": "ESZ6", "sec_id": 42002318, "mode": 2},
                )
                assert code == 200
                bridge.send_cli_new(347, 0, 7001, 5000, 10)
                code, _ = http_req(
                    base, "POST", "/api/symbols/kill", token="tok-risk-1",
                    body={"slot_id": 347, "engaged": True},
                )
                assert code == 200
                fr347 = bridge.drain_frames()
                assert len(fr347["oe_frames"]) == 1, f"Expected 1 OE cancel for slot 347 kill, got {fr347}"
                b0 = fr347["oe_frames"][0]["b0"]
                oe_sym = ((b0 >> 8) & 0x7) | (((b0 >> 12) & 0x7F) << 3)
                assert oe_sym == 347, f"Expected sym=347, got {oe_sym}"
                code, raw = http_req(base, "GET", "/api/symbols", token="tok-it-ops")
                assert code == 200 and json.loads(raw)["capacity"] == 1024
                print("[PASS] Co-Sim 8: 1,024-Symbol Provisioning & Per-Symbol Kill-Switch (ESZ6 slot 347)")

                # 9. Options Underlying-Driven Asymmetric Mass-Cancel + Risk Officer Manual Group Pull
                code, _ = http_req(
                    base, "POST", "/api/symbols/provision", token="tok-it-ops",
                    body={"slot_id": 10, "symbol": "NVDA", "sec_id": 770010, "mode": 2, "group_id": 1, "opt_role": 1, "opt_delta": 255},
                )
                assert code == 200
                bridge.send_md_tick(10, 1000, 10, 1002, 10, 0, 5, 1015, 0)
                mc_frames = bridge.drain_frames()
                assert len(mc_frames["oe_frames"]) == 1, f"Expected 1 Mass-Cancel frame, got {mc_frames}"
                mc_b0 = mc_frames["oe_frames"][0]["b0"]
                assert (mc_b0 & 0xFF) == 0xC2 and ((mc_b0 >> 8) & 0x3F) == 1 and ((mc_b0 >> 14) & 0x3) == 2
                code, _ = http_req(
                    base, "POST", "/api/options/mass-cancel", token="tok-risk-1",
                    body={"group_id": 1, "mask": 3, "min_delta": 0},
                )
                assert code == 200
                mc_frames2 = bridge.drain_frames()
                assert len(mc_frames2["oe_frames"]) == 1 and (mc_frames2["oe_frames"][0]["b0"] & 0xFF) == 0xC2
                code, raw = http_req(base, "GET", "/metrics")
                assert code == 200 and "nanowire_mass_cancels_total 2" in raw
                print("[PASS] Co-Sim 9: Options Asymmetric Mass-Cancel (0xC2) & Risk Officer Group Pull")

                # 10. Kill-Switch -> RTL tx_laser_en == False
                code, _ = http_req(base, "POST", "/api/kill-switch", token="tok-risk-1", body={"engaged": True})
                assert code == 200
                code, raw = http_req(base, "GET", "/api/status", token="tok-it-ops")
                assert json.loads(raw)["tx_laser_en"] is False
                print("[PASS] Co-Sim 10: Global Kill-Switch Immediately Disabled Live RTL TX Laser")

                # 11. Rollback + Audit Chain Integrity
                code, raw = http_req(base, "POST", "/api/model/rollback", token="tok-quant", body={})
                assert code == 200
                assert json.loads(raw)["active_bank"] == 0
                code, raw = http_req(base, "GET", "/api/audit/verify", token="tok-it-ops")
                assert code == 200 and json.loads(raw)["valid"] is True
                print("[PASS] Co-Sim 11: 1-Cycle RTL Rollback & SHA-256 Audit Chain Verified")
                print("ALL 11 CONTROL-PLANE <-> RTL CO-SIMULATION TESTS PASSED")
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
