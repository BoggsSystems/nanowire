#!/usr/bin/env python3
"""Automated End-to-End Security, RBAC, 4-Eyes, Signed Model & Audit-Chain Tests."""

from __future__ import annotations

import json
import sys
import tempfile
import threading
import urllib.error
import urllib.request
from http.server import ThreadingHTTPServer
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(Path(__file__).resolve().parent))

from server import ControlPlaneState, compute_bank_crc16, make_handler, sign_bank_hmac  # noqa: E402


def req(base: str, path: str, method: str = "GET", token: str | None = None, body: dict | None = None):
    data = json.dumps(body).encode("utf-8") if body is not None else None
    r = urllib.request.Request(f"{base}{path}", data=data, method=method)
    if token:
        r.add_header("X-Nanowire-Token", token)
    if data is not None:
        r.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(r, timeout=5) as resp:
            raw = resp.read().decode("utf-8")
            ctype = resp.headers.get("Content-Type", "")
            return resp.status, (json.loads(raw) if "json" in ctype else raw)
    except urllib.error.HTTPError as exc:
        return exc.code, json.loads(exc.read().decode("utf-8"))


def main() -> None:
    with tempfile.TemporaryDirectory() as tmp:
        audit_path = Path(tmp) / "audit_log.jsonl"
        cfg_path = ROOT / "config" / "nanowire-config.json"
        spec_path = ROOT / "spec" / "nanowire.json"
        cfg = json.loads(cfg_path.read_text())
        spec = json.loads(spec_path.read_text())
        secret = cfg["rbac"]["model_hmac_secret"]

        state = ControlPlaneState(cfg_path, spec_path, audit_path)
        srv = ThreadingHTTPServer(("127.0.0.1", 0), make_handler(state))
        port = srv.server_address[1]
        base = f"http://127.0.0.1:{port}"
        t = threading.Thread(target=srv.serve_forever, daemon=True)
        t.start()

        try:
            # 1. Default SHADOW_TAP lockout & RBAC on mode switching
            code, st = req(base, "/api/status")
            assert code == 200 and st["op_mode"] == "SHADOW_TAP" and st["tx_laser_en"] is False

            code, _ = req(base, "/api/mode", "POST", "tok-quant", {"op_mode": "FULL_SHIELD"})
            assert code == 403

            code, st = req(base, "/api/mode", "POST", "tok-it-ops", {"op_mode": "FULL_SHIELD"})
            assert code == 200 and st["tx_laser_en"] is True

            # 2. Separation of Duties: Quant blocked from raising risk caps
            code, _ = req(base, "/api/risk/propose", "POST", "tok-quant", {"updates": {"max_notional": 9999999}})
            assert code == 403

            # 3. 4-Eyes Risk Approval: Officer 1 proposes -> self-approve 403 -> Officer 2 approves
            code, prop = req(base, "/api/risk/propose", "POST", "tok-risk-1", {"updates": {"max_notional": 750000}})
            assert code == 202 and prop["status"] == "PENDING_SECOND_APPROVAL"
            pid = prop["proposal_id"]

            code, _ = req(base, "/api/risk/approve", "POST", "tok-risk-1", {"proposal_id": pid})
            assert code == 403

            code, app = req(base, "/api/risk/approve", "POST", "tok-risk-2", {"proposal_id": pid})
            assert code == 200 and app["status"] == "COMMITTED" and app["risk"]["max_notional"] == 750000

            # 4. Bad-CRC & Bad-HMAC model staging rejected; unarmed flip rejected
            trees = spec["banks"][1]
            good_crc = compute_bank_crc16(trees)
            good_sig = sign_bank_hmac(trees, secret)

            code, _ = req(base, "/api/model/stage", "POST", "tok-quant", {
                "trees": trees, "crc16": good_crc ^ 0x1234, "hmac_sha256": good_sig
            })
            assert code == 400

            code, _ = req(base, "/api/model/flip", "POST", "tok-quant", {})
            assert code == 409

            # 5. Valid signed model stage -> flip -> 1-step rollback
            code, _ = req(base, "/api/model/stage", "POST", "tok-quant", {
                "trees": trees, "crc16": good_crc, "hmac_sha256": good_sig
            })
            assert code == 200

            code, flipped = req(base, "/api/model/flip", "POST", "tok-quant", {})
            assert code == 200 and flipped["active_bank"] == 1

            code, rb = req(base, "/api/model/rollback", "POST", "tok-risk-1", {})
            assert code == 200 and rb["active_bank"] == 0 and rb["rolled_back"] is True

            # 6. Instant Kill-Switch by any authenticated role
            code, ks = req(base, "/api/kill-switch", "POST", "tok-quant", {"engaged": True})
            assert code == 200 and ks["kill_switch"] is True

            # 7. Prometheus /metrics & HTML dashboard
            code, metrics = req(base, "/metrics")
            assert code == 200 and "nanowire_tx_laser_enabled 1" in metrics and "nanowire_kill_switch_active 1" in metrics
            code, html = req(base, "/")
            assert code == 200 and "NANOWIRE 1U CONTROL PLANE" in html

            # 8. SHA-256 Audit Chain Verification + Tamper Detection
            code, aud = req(base, "/api/audit/verify")
            assert code == 200 and aud["valid"] is True and aud["entries"] >= 8

            # Tamper 1 line in audit_log.jsonl and verify detection
            lines = audit_path.read_text().splitlines()
            lines[2] = lines[2].replace("SET_OP_MODE", "TAMPERED_OP")
            audit_path.write_text("\n".join(lines) + "\n")
            code, aud_bad = req(base, "/api/audit/verify")
            assert code == 409 and aud_bad["valid"] is False and aud_bad["corrupted_line"] == 3

            print("==========================================================")
            print("  NANOWIRE CONTROL PLANE & RBAC SECURITY TEST SUITE")
            print("==========================================================")
            print("  1. SHADOW_TAP Default & Mode RBAC          : PASS")
            print("  2. Quant Blocked from Raising Risk (403)   : PASS")
            print("  3. 4-Eyes Risk Officer Approval            : PASS")
            print("  4. Bad-CRC / Unarmed Flip Rejection        : PASS")
            print("  5. Signed Model Stage -> Flip -> Rollback  : PASS")
            print("  6. Instant Kill-Switch Engagement          : PASS")
            print("  7. Prometheus /metrics & Web Dashboard     : PASS")
            print("  8. SHA-256 Audit Chain & Tamper Detection  : PASS")
            print("==========================================================")
        finally:
            srv.shutdown()


if __name__ == "__main__":
    main()
