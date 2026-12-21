#!/usr/bin/env python3
"""Nanowire Out-of-Band Control Plane Daemon (RBAC, 4-Eyes Risk, Signed Models, SHA-256 Audit, Prometheus & UI)."""

from __future__ import annotations

import argparse
import hashlib
import hmac
import json
import os
import ssl
import subprocess
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any


ROOT = Path(__file__).resolve().parent.parent
OP_MODES = {"SHADOW_TAP": 0, "RISK_FIREWALL_ONLY": 1, "FULL_SHIELD": 2}
VALID_ROLES = {"it_ops", "quant", "risk_officer"}
DEV_HMAC_DEFAULT = "nanowire-local-dev-secret-v1"


def load_aws_secret(secret_id: str, region: str | None = None) -> dict[str, Any]:
    """Fetch JSON secret payload from AWS Secrets Manager (via boto3 or aws CLI)."""
    try:
        import boto3  # type: ignore

        client = boto3.client("secretsmanager", region_name=region) if region else boto3.client("secretsmanager")
        resp = client.get_secret_value(SecretId=secret_id)
        secret_str = resp.get("SecretString") or "{}"
        return json.loads(secret_str)
    except ImportError:
        cmd = ["aws", "secretsmanager", "get-secret-value", "--secret-id", secret_id, "--query", "SecretString", "--output", "text"]
        if region:
            cmd.extend(["--region", region])
        out = subprocess.check_output(cmd, text=True)
        return json.loads(out.strip() or "{}")


def validate_production_security(cfg: dict[str, Any], *, production: bool, tls_enabled: bool) -> None:
    """Fail-closed startup guard: refuse to boot in production with insecure defaults."""
    if not production:
        return
    if not tls_enabled:
        raise RuntimeError("SECURITY_FAIL_CLOSED: mTLS (--tls-cert, --tls-key, --tls-ca) is mandatory in production mode")
    rbac = cfg.get("rbac") or {}
    hmac_secret = str(rbac.get("model_hmac_secret") or "")
    if len(hmac_secret) < 32 or hmac_secret == DEV_HMAC_DEFAULT:
        raise RuntimeError("SECURITY_FAIL_CLOSED: model_hmac_secret must be >=32 chars and not the local dev secret")
    tokens = rbac.get("tokens") or {}
    dev_tokens = [k for k in tokens if str(k).startswith("tok-")]
    if dev_tokens:
        raise RuntimeError(f"SECURITY_FAIL_CLOSED: hardcoded dev tokens ({len(dev_tokens)}) are forbidden in production mode")


def create_mtls_ssl_context(cert_file: str, key_file: str, ca_file: str) -> ssl.SSLContext:
    """Create a strict TLS 1.3 (fallback TLS 1.2) mutual-TLS server SSLContext."""
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.minimum_version = ssl.TLSVersion.TLSv1_3 if hasattr(ssl.TLSVersion, "TLSv1_3") else ssl.TLSVersion.TLSv1_2
    ctx.verify_mode = ssl.CERT_REQUIRED
    ctx.load_cert_chain(certfile=cert_file, keyfile=key_file)
    ctx.load_verify_locations(cafile=ca_file)
    return ctx


def compute_bank_crc16(bank: list[dict[str, Any]]) -> int:
    crc = 0
    for t in bank:
        tree_xor = (
            int(t["root_thresh"])
            ^ int(t["left_thresh"])
            ^ int(t["right_thresh"])
            ^ int(t["leaves"][0])
            ^ int(t["leaves"][1])
            ^ int(t["leaves"][2])
            ^ int(t["leaves"][3])
        ) & 0xFFFF
        crc ^= tree_xor
    return crc


def sign_bank_hmac(bank: list[dict[str, Any]], secret: str) -> str:
    canonical = json.dumps(bank, sort_keys=True, separators=(",", ":")).encode("utf-8")
    return hmac.new(secret.encode("utf-8"), canonical, hashlib.sha256).hexdigest()


def bank_score_bounds(trees: list[dict[str, Any]]) -> tuple[int, int]:
    """Compute minimum and maximum reachable GBDT sum across 4 hardware trees."""
    min_s = sum(min(int(v) for v in t["leaves"]) for t in trees)
    max_s = sum(max(int(v) for v in t["leaves"]) for t in trees)
    return min_s, max_s


def verify_audit_chain(audit_path: Path) -> tuple[bool, int, int | None]:
    if not audit_path.exists():
        return True, 0, None
    prev_hash = "0" * 64
    count = 0
    with audit_path.open("r", encoding="utf-8") as f:
        for line_no, raw in enumerate(f, start=1):
            raw = raw.strip()
            if not raw:
                continue
            try:
                rec = json.loads(raw)
            except json.JSONDecodeError:
                return False, count, line_no
            if rec.get("prev_hash") != prev_hash:
                return False, count, line_no
            stored_hash = rec.get("hash")
            payload = {k: v for k, v in rec.items() if k != "hash"}
            expected_hash = hashlib.sha256(
                json.dumps(payload, sort_keys=True, separators=(",", ":")).encode("utf-8")
            ).hexdigest()
            if stored_hash != expected_hash:
                return False, count, line_no
            prev_hash = stored_hash
            count += 1
    return True, count, None


class ControlPlaneState:
    def __init__(self, cfg_path: Path, spec_path: Path, audit_path: Path, rtl_bridge: Any | None = None) -> None:
        self.lock = threading.Lock()
        self.cfg = json.loads(cfg_path.read_text(encoding="utf-8"))
        self.spec = json.loads(spec_path.read_text(encoding="utf-8"))
        self.audit_path = audit_path
        self.audit_path.parent.mkdir(parents=True, exist_ok=True)
        self.rtl_bridge = rtl_bridge

        self.op_mode: str = self.cfg["op_mode"]
        self.kill_switch: bool = False
        self.active_bank: int = 0
        self.banks: list[list[dict[str, Any]]] = self.spec["banks"]
        self.bank_armed: list[bool] = [True, False]
        self.risk: dict[str, Any] = dict(self.spec["risk"])
        self.pending_proposals: dict[str, dict[str, Any]] = {}
        self.proposal_seq: int = 0
        self.symbols: dict[int, dict[str, Any]] = {}
        for idx, sym_cfg in enumerate(self.cfg.get("symbols", [])):
            slot_id = int(sym_cfg.get("slot_id", idx))
            self.symbols[slot_id] = {
                "slot_id": slot_id,
                "symbol": sym_cfg["symbol"],
                "sec_id": int(sym_cfg.get("sec_id", slot_id)),
                "enabled": bool(sym_cfg.get("enabled", True)),
                "kill": False,
                "mode": int(sym_cfg.get("mode", 2)),
                "skew_shift": int(sym_cfg.get("skew_shift", 0)),
                "max_pos": int(sym_cfg.get("max_pos", 0)),
                "group_id": int(sym_cfg.get("group_id", 0)),
                "opt_role": int(sym_cfg.get("opt_role", 0)),
                "opt_delta": int(sym_cfg.get("opt_delta", 0)),
            }
        self.audit_count: int = 0
        self.last_hash: str = "0" * 64
        if self.audit_path.exists():
            ok, cnt, _ = verify_audit_chain(self.audit_path)
            if ok and cnt > 0:
                self.audit_count = cnt
                last_line = [ln for ln in self.audit_path.read_text().splitlines() if ln.strip()][-1]
                self.last_hash = json.loads(last_line)["hash"]

        if self.rtl_bridge is not None:
            self.rtl_bridge.set_ctrl(OP_MODES[self.op_mode], self.kill_switch)
            self.rtl_bridge.apply_risk(self.risk)
            self.rtl_bridge.stage_bank(0, self.banks[0], compute_bank_crc16(self.banks[0]))
            for s_rec in self.symbols.values():
                self.rtl_bridge.provision_symbol(
                    s_rec["slot_id"], s_rec["sec_id"], s_rec["enabled"],
                    s_rec["kill"], s_rec["mode"], s_rec["skew_shift"], s_rec["max_pos"],
                    s_rec["group_id"], s_rec["opt_role"], s_rec["opt_delta"],
                )

        self.record_audit("SYSTEM", "INIT", {"appliance_id": self.cfg["appliance_id"], "op_mode": self.op_mode, "rtl_attached": self.rtl_bridge is not None})

    def record_audit(self, actor: str, action: str, details: dict[str, Any]) -> dict[str, Any]:
        entry = {
            "seq": self.audit_count + 1,
            "ts_ms": int(time.time() * 1000),
            "actor": actor,
            "action": action,
            "details": details,
            "prev_hash": self.last_hash,
        }
        digest = hashlib.sha256(
            json.dumps(entry, sort_keys=True, separators=(",", ":")).encode("utf-8")
        ).hexdigest()
        entry["hash"] = digest
        with self.audit_path.open("a", encoding="utf-8") as f:
            f.write(json.dumps(entry, separators=(",", ":")) + "\n")
        self.last_hash = digest
        self.audit_count += 1
        return entry

    def auth(self, token: str | None, peer_cert: dict[str, Any] | None = None) -> dict[str, str] | None:
        if peer_cert:
            cn = ""
            ou = ""
            for rdn in peer_cert.get("subject", ()):
                for key, val in rdn:
                    if key == "commonName":
                        cn = str(val)
                    elif key == "organizationalUnitName":
                        ou = str(val)
            if cn and ou in VALID_ROLES:
                return {"user": cn, "role": ou, "auth_method": "mtls"}
        if not token:
            return None
        for expected_tok, ident in (self.cfg.get("rbac", {}).get("tokens") or {}).items():
            if hmac.compare_digest(str(expected_tok), str(token)):
                return ident
        return None

    def status_snapshot(self) -> dict[str, Any]:
        hw: dict[str, Any] | None = None
        if self.rtl_bridge is not None:
            hw = self.rtl_bridge.read_telemetry()
        return {
            "appliance_id": self.cfg["appliance_id"],
            "op_mode": self.op_mode,
            "op_mode_code": OP_MODES[self.op_mode],
            "tx_laser_en": hw["tx_laser_en"] if hw else (self.op_mode != "SHADOW_TAP"),
            "failover_policy": self.cfg["failover_policy"],
            "kill_switch": self.kill_switch,
            "active_bank": hw["active_bank"] if hw else self.active_bank,
            "bank_armed": list(self.bank_armed),
            "risk": dict(self.risk),
            "pending_proposals": len(self.pending_proposals),
            "audit_events": self.audit_count,
            "telemetry_hw": {
                "ptp_offset_ns": 4.2,
                "ptp_locked": hw["ptp_locked"] if hw else True,
                "fpga_die_temp_c": 51.4,
                "sfp28_rx_dbm": [-2.1, -2.3, -1.9, -2.0],
                "core_pipeline_cycles": 5,
                "rtl_attached": hw is not None,
                "effective_op_mode": hw["effective_op_mode"] if hw else OP_MODES[self.op_mode],
                "bypass_relay_en": hw["bypass_relay_en"] if hw else False,
                "watchdog_expired": hw["watchdog_expired"] if hw else False,
                "hw_ticks": hw["hw_ticks"] if hw else 0,
                "hw_cancels": hw["hw_cancels"] if hw else 0,
                "shadow_cancels": hw["shadow_cancels"] if hw else 0,
                "races_absorbed": hw["races_absorbed"] if hw else 0,
                "mass_cancels": hw["mass_cancels"] if hw else 0,
                "last_ptp_ts_ns": hw["last_ptp_ts_ns"] if hw else 0,
            },
        }


DASHBOARD_HTML = """<!doctype html>
<html lang="en"><head><meta charset="utf-8">
<title>Nanowire 1U Control Plane</title>
<style>
  body { font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif; background:#0B192C; color:#E2E8F0; margin:0; padding:24px; }
  .hdr { display:flex; justify-content:space-between; align-items:center; border-bottom:2px solid #0D9488; padding-bottom:12px; margin-bottom:20px; }
  .title { font-size:22px; font-weight:700; color:#F8FAFC; }
  .badge { background:#0D9488; color:#fff; padding:4px 10px; border-radius:6px; font-size:12px; font-weight:600; }
  .grid { display:grid; grid-template-columns:repeat(auto-fit, minmax(240px, 1fr)); gap:16px; }
  .card { background:#0F2942; border:1px solid #1E3A5F; border-radius:10px; padding:16px; }
  .lbl { font-size:11px; text-transform:uppercase; color:#94A3B8; letter-spacing:0.06em; }
  .val { font-size:22px; font-weight:700; margin-top:6px; color:#5EEAD4; }
  pre { background:#08121E; padding:14px; border-radius:8px; overflow:auto; font-size:12px; border:1px solid #1E3A5F; }
</style></head><body>
<div class="hdr"><div class="title">NANOWIRE 1U CONTROL PLANE</div><div class="badge" id="mode">LOADING...</div></div>
<div class="grid">
  <div class="card"><div class="lbl">TX Optical Laser</div><div class="val" id="laser">-</div></div>
  <div class="card"><div class="lbl">Active ML SRAM Bank</div><div class="val" id="bank">-</div></div>
  <div class="card"><div class="lbl">Hardware Kill-Switch</div><div class="val" id="kill">-</div></div>
  <div class="card"><div class="lbl">PTP Clock Drift / Die Temp</div><div class="val" id="hw">-</div></div>
</div>
<h3 style="margin-top:24px;color:#94A3B8;">Live Appliance Snapshot</h3>
<pre id="raw">Loading...</pre>
<script>
async function refresh() {
  const r = await fetch('/api/status'); const d = await r.json();
  document.getElementById('mode').textContent = d.appliance_id + ' • ' + d.op_mode;
  document.getElementById('laser').textContent = d.tx_laser_en ? 'ENABLED (INLINE)' : 'LOCKED OFF (SHADOW)';
  document.getElementById('bank').textContent = 'Bank ' + d.active_bank + ' (Armed: ' + d.bank_armed.join('/') + ')';
  document.getElementById('kill').textContent = d.kill_switch ? 'ENGAGED' : 'ARMED / READY';
  document.getElementById('hw').textContent = d.telemetry_hw.ptp_offset_ns + ' ns | ' + d.telemetry_hw.fpga_die_temp_c + ' °C';
  document.getElementById('raw').textContent = JSON.stringify(d, null, 2);
}
refresh(); setInterval(refresh, 2000);
</script></body></html>
"""


def make_handler(state: ControlPlaneState):
    class Handler(BaseHTTPRequestHandler):
        def log_message(self, format: str, *args: Any) -> None:
            return

        def _send_json(self, code: int, payload: dict[str, Any]) -> None:
            body = json.dumps(payload, indent=2).encode("utf-8")
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def _read_json(self) -> dict[str, Any]:
            n = int(self.headers.get("Content-Length", "0"))
            raw = self.rfile.read(n) if n > 0 else b"{}"
            return json.loads(raw.decode("utf-8"))

        def do_GET(self) -> None:
            if self.path == "/":
                body = DASHBOARD_HTML.encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "text/html; charset=utf-8")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
                return

            if self.path == "/api/status":
                with state.lock:
                    snap = state.status_snapshot()
                self._send_json(200, snap)
                return

            if self.path == "/api/symbols":
                with state.lock:
                    syms = [state.symbols[k] for k in sorted(state.symbols)]
                self._send_json(200, {"capacity": 1024, "provisioned": len(syms), "symbols": syms})
                return

            if self.path == "/api/audit/verify":
                with state.lock:
                    ok, count, bad_line = verify_audit_chain(state.audit_path)
                self._send_json(200 if ok else 409, {"valid": ok, "entries": count, "corrupted_line": bad_line})
                return

            if self.path == "/metrics":
                with state.lock:
                    s = state.status_snapshot()
                lines = [
                    "# HELP nanowire_tx_laser_enabled 1 if inline TX laser is enabled",
                    "# TYPE nanowire_tx_laser_enabled gauge",
                    f"nanowire_tx_laser_enabled {1 if s['tx_laser_en'] else 0}",
                    "# HELP nanowire_active_bank Active Ping-Pong ML SRAM bank (0 or 1)",
                    "# TYPE nanowire_active_bank gauge",
                    f"nanowire_active_bank {s['active_bank']}",
                    "# HELP nanowire_kill_switch_active 1 if hardware kill-switch is engaged",
                    "# TYPE nanowire_kill_switch_active gauge",
                    f"nanowire_kill_switch_active {1 if s['kill_switch'] else 0}",
                    "# HELP nanowire_ptp_offset_ns PTP clock drift in nanoseconds",
                    "# TYPE nanowire_ptp_offset_ns gauge",
                    f"nanowire_ptp_offset_ns {s['telemetry_hw']['ptp_offset_ns']}",
                    "# HELP nanowire_fpga_temp_c FPGA die temperature in Celsius",
                    "# TYPE nanowire_fpga_temp_c gauge",
                    f"nanowire_fpga_temp_c {s['telemetry_hw']['fpga_die_temp_c']}",
                    "# HELP nanowire_audit_events_total Total SHA-256 chained audit events",
                    "# TYPE nanowire_audit_events_total counter",
                    f"nanowire_audit_events_total {s['audit_events']}",
                    "# HELP nanowire_hw_cancels_total Hardware wire cancels emitted",
                    "# TYPE nanowire_hw_cancels_total counter",
                    f"nanowire_hw_cancels_total {s['telemetry_hw']['hw_cancels']}",
                    "# HELP nanowire_races_absorbed_total Photo-finish fill-vs-cancel races absorbed",
                    "# TYPE nanowire_races_absorbed_total counter",
                    f"nanowire_races_absorbed_total {s['telemetry_hw']['races_absorbed']}",
                    "# HELP nanowire_mass_cancels_total Options asymmetric mass-cancel packets emitted",
                    "# TYPE nanowire_mass_cancels_total counter",
                    f"nanowire_mass_cancels_total {s['telemetry_hw']['mass_cancels']}",
                    "# HELP nanowire_bypass_relay_enabled 1 if optical bypass relay is active",
                    "# TYPE nanowire_bypass_relay_enabled gauge",
                    f"nanowire_bypass_relay_enabled {1 if s['telemetry_hw']['bypass_relay_en'] else 0}",
                ]
                body = ("\n".join(lines) + "\n").encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "text/plain; version=0.0.4")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
                return

            self._send_json(404, {"error": "not_found"})

        def _peer_cert(self) -> dict[str, Any] | None:
            if isinstance(self.connection, ssl.SSLSocket):
                return self.connection.getpeercert()
            return None

        def do_POST(self) -> None:
            ident = state.auth(self.headers.get("X-Nanowire-Token"), peer_cert=self._peer_cert())
            if not ident:
                self._send_json(401, {"error": "unauthorized"})
                return
            user, role = ident["user"], ident["role"]
            body = self._read_json()

            with state.lock:
                if self.path == "/api/mode":
                    if role != "it_ops":
                        state.record_audit(user, "DENIED_MODE_CHANGE", {"role": role})
                        self._send_json(403, {"error": "forbidden: requires it_ops role"})
                        return
                    mode = body.get("op_mode")
                    if mode not in OP_MODES:
                        self._send_json(400, {"error": "invalid op_mode"})
                        return
                    state.op_mode = mode
                    if state.rtl_bridge is not None:
                        state.rtl_bridge.set_ctrl(OP_MODES[state.op_mode], state.kill_switch)
                    state.record_audit(user, "SET_OP_MODE", {"op_mode": mode, "tx_laser_en": mode != "SHADOW_TAP"})
                    self._send_json(200, state.status_snapshot())
                    return

                if self.path == "/api/kill-switch":
                    engaged = bool(body.get("engaged", True))
                    state.kill_switch = engaged
                    if state.rtl_bridge is not None:
                        state.rtl_bridge.set_ctrl(OP_MODES[state.op_mode], state.kill_switch)
                    state.record_audit(user, "KILL_SWITCH", {"engaged": engaged, "role": role})
                    self._send_json(200, {"kill_switch": state.kill_switch})
                    return

                if self.path == "/api/model/stage":
                    if role not in ("quant", "it_ops"):
                        self._send_json(403, {"error": "forbidden: requires quant or it_ops"})
                        return
                    trees = body.get("trees")
                    crc_in = body.get("crc16")
                    sig_in = body.get("hmac_sha256")
                    if not isinstance(trees, list) or len(trees) != 4:
                        self._send_json(400, {"error": "expected 4 depth-2 trees"})
                        return
                    secret = state.cfg["rbac"]["model_hmac_secret"]
                    exp_crc = compute_bank_crc16(trees)
                    exp_sig = sign_bank_hmac(trees, secret)
                    if crc_in != exp_crc or not hmac.compare_digest(str(sig_in or ""), exp_sig):
                        target = 1 - state.active_bank
                        state.bank_armed[target] = False
                        state.record_audit(user, "MODEL_STAGE_REJECTED", {"crc_match": crc_in == exp_crc})
                        self._send_json(400, {"error": "integrity check failed (bad CRC16 or HMAC)", "bank_armed": state.bank_armed})
                        return
                    min_s, max_s = bank_score_bounds(trees)
                    toxic_sell = int(state.risk.get("toxic_sell_thresh", -18))
                    toxic_buy = int(state.risk.get("toxic_buy_thresh", 18))
                    if min_s > toxic_sell or max_s < toxic_buy:
                        target = 1 - state.active_bank
                        state.bank_armed[target] = False
                        state.record_audit(
                            user,
                            "MODEL_STAGE_REJECTED_DEAD_BANK",
                            {"min_score": min_s, "max_score": max_s, "toxic_sell_thresh": toxic_sell, "toxic_buy_thresh": toxic_buy},
                        )
                        self._send_json(
                            400,
                            {
                                "error": "dead model bank: reachable score range cannot cross toxic thresholds",
                                "min_score": min_s,
                                "max_score": max_s,
                                "toxic_sell_thresh": toxic_sell,
                                "toxic_buy_thresh": toxic_buy,
                            },
                        )
                        return
                    target = 1 - state.active_bank
                    state.banks[target] = trees
                    state.bank_armed[target] = True
                    if state.rtl_bridge is not None:
                        state.rtl_bridge.stage_bank(target, trees, exp_crc)
                    state.record_audit(user, "MODEL_STAGED", {"target_bank": target, "crc16": exp_crc})
                    self._send_json(200, {"staged_bank": target, "crc16": exp_crc, "bank_armed": state.bank_armed})
                    return

                if self.path == "/api/model/flip":
                    if role not in ("quant", "it_ops"):
                        self._send_json(403, {"error": "forbidden"})
                        return
                    target = 1 - state.active_bank
                    if not state.bank_armed[target]:
                        state.record_audit(user, "MODEL_FLIP_REJECTED", {"target_bank": target})
                        self._send_json(409, {"error": "target bank is not armed"})
                        return
                    state.active_bank = target
                    if state.rtl_bridge is not None:
                        state.rtl_bridge.flip_bank(target)
                    state.record_audit(user, "MODEL_FLIPPED", {"active_bank": state.active_bank})
                    self._send_json(200, {"active_bank": state.active_bank})
                    return

                if self.path == "/api/model/rollback":
                    target = 1 - state.active_bank
                    if not state.bank_armed[target]:
                        self._send_json(409, {"error": "prior bank is not armed"})
                        return
                    state.active_bank = target
                    if state.rtl_bridge is not None:
                        state.rtl_bridge.rollback_bank()
                    state.record_audit(user, "MODEL_ROLLBACK", {"active_bank": state.active_bank, "role": role})
                    self._send_json(200, {"active_bank": state.active_bank, "rolled_back": True})
                    return

                if self.path == "/api/risk/propose":
                    if role != "risk_officer":
                        state.record_audit(user, "DENIED_RISK_CHANGE", {"role": role})
                        self._send_json(403, {"error": "forbidden: separation of duties requires risk_officer"})
                        return
                    updates = body.get("updates", {})
                    raises_limit = any(
                        k in state.risk and float(v) > float(state.risk[k])
                        for k, v in updates.items()
                        if k in ("max_notional", "max_pos", "max_collar", "max_rate")
                    )
                    if raises_limit and state.cfg["rbac"]["four_eyes_required_for_risk_raise"]:
                        state.proposal_seq += 1
                        pid = f"RISK-{state.proposal_seq:04d}"
                        state.pending_proposals[pid] = {"proposer": user, "updates": updates}
                        state.record_audit(user, "RISK_PROPOSED_4EYES", {"proposal_id": pid, "updates": updates})
                        self._send_json(202, {"status": "PENDING_SECOND_APPROVAL", "proposal_id": pid})
                        return
                    state.risk.update(updates)
                    if state.rtl_bridge is not None:
                        state.rtl_bridge.apply_risk(state.risk)
                    state.record_audit(user, "RISK_COMMITTED", {"updates": updates})
                    self._send_json(200, {"status": "COMMITTED", "risk": state.risk})
                    return

                if self.path == "/api/risk/approve":
                    if role != "risk_officer":
                        self._send_json(403, {"error": "forbidden: requires risk_officer"})
                        return
                    pid = body.get("proposal_id")
                    prop = state.pending_proposals.get(pid)
                    if not prop:
                        self._send_json(404, {"error": "proposal not found"})
                        return
                    if prop["proposer"] == user:
                        state.record_audit(user, "DENIED_SELF_APPROVAL", {"proposal_id": pid})
                        self._send_json(403, {"error": "4-eyes violation: approver must differ from proposer"})
                        return
                    state.risk.update(prop["updates"])
                    del state.pending_proposals[pid]
                    if state.rtl_bridge is not None:
                        state.rtl_bridge.apply_risk(state.risk)
                    state.record_audit(user, "RISK_APPROVED_4EYES", {"proposal_id": pid, "updates": prop["updates"]})
                    self._send_json(200, {"status": "COMMITTED", "proposal_id": pid, "risk": state.risk})
                    return

                if self.path == "/api/symbols/provision":
                    if role != "it_ops":
                        state.record_audit(user, "DENIED_SYMBOL_PROVISION", {"role": role})
                        self._send_json(403, {"error": "forbidden: requires it_ops role"})
                        return
                    slot_id = int(body.get("slot_id", -1))
                    if slot_id < 0 or slot_id >= 1024:
                        self._send_json(400, {"error": "slot_id must be 0..1023"})
                        return
                    rec = {
                        "slot_id": slot_id,
                        "symbol": str(body.get("symbol", f"SYM-{slot_id}")),
                        "sec_id": int(body.get("sec_id", slot_id)),
                        "enabled": bool(body.get("enabled", True)),
                        "kill": bool(body.get("kill", False)),
                        "mode": int(body.get("mode", 2)),
                        "skew_shift": int(body.get("skew_shift", 0)),
                        "max_pos": int(body.get("max_pos", 0)),
                        "group_id": int(body.get("group_id", 0)),
                        "opt_role": int(body.get("opt_role", 0)),
                        "opt_delta": int(body.get("opt_delta", 0)),
                    }
                    state.symbols[slot_id] = rec
                    if state.rtl_bridge is not None:
                        state.rtl_bridge.provision_symbol(
                            rec["slot_id"], rec["sec_id"], rec["enabled"],
                            rec["kill"], rec["mode"], rec["skew_shift"], rec["max_pos"],
                            rec["group_id"], rec["opt_role"], rec["opt_delta"],
                        )
                    state.record_audit(user, "SYMBOL_PROVISIONED", rec)
                    self._send_json(200, {"provisioned": rec})
                    return

                if self.path == "/api/symbols/kill":
                    if role != "risk_officer":
                        state.record_audit(user, "DENIED_SYMBOL_KILL", {"role": role})
                        self._send_json(403, {"error": "forbidden: requires risk_officer role"})
                        return
                    slot_id = int(body.get("slot_id", -1))
                    if slot_id not in state.symbols:
                        self._send_json(404, {"error": "symbol slot not provisioned"})
                        return
                    engaged = bool(body.get("engaged", True))
                    rec = state.symbols[slot_id]
                    rec["kill"] = engaged
                    if state.rtl_bridge is not None:
                        state.rtl_bridge.provision_symbol(
                            rec["slot_id"], rec["sec_id"], rec["enabled"],
                            rec["kill"], rec["mode"], rec["skew_shift"], rec["max_pos"],
                            rec["group_id"], rec["opt_role"], rec["opt_delta"],
                        )
                    state.record_audit(user, "SYMBOL_KILL_SWITCH", {"slot_id": slot_id, "symbol": rec["symbol"], "engaged": engaged})
                    self._send_json(200, {"slot_id": slot_id, "kill": engaged, "symbol": rec["symbol"]})
                    return

                if self.path == "/api/options/mass-cancel":
                    if role != "risk_officer":
                        state.record_audit(user, "DENIED_OPTIONS_MASS_CANCEL", {"role": role})
                        self._send_json(403, {"error": "forbidden: requires risk_officer role"})
                        return
                    group_id = int(body.get("group_id", 0))
                    mask = int(body.get("mask", 3))
                    min_delta = int(body.get("min_delta", 0))
                    if group_id <= 0 or group_id > 63:
                        self._send_json(400, {"error": "group_id must be 1..63"})
                        return
                    if state.rtl_bridge is not None:
                        state.rtl_bridge.trigger_mass_cancel(group_id, mask, min_delta)
                    state.record_audit(user, "OPTIONS_MASS_CANCEL", {"group_id": group_id, "mask": mask, "min_delta": min_delta})
                    self._send_json(200, {"group_id": group_id, "mask": mask, "min_delta": min_delta, "triggered": True})
                    return

                self._send_json(404, {"error": "not_found"})

    return Handler


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=8090)
    parser.add_argument("--config", default=str(ROOT / "config" / "nanowire-config.json"))
    parser.add_argument("--spec", default=str(ROOT / "spec" / "nanowire.json"))
    parser.add_argument("--audit-log", default=str(ROOT / "data" / "audit_log.jsonl"))
    parser.add_argument("--rtl-bridge", default=None, help="Optional host:port for live Verilator RTL bridge")
    parser.add_argument("--production", action="store_true", help="Enforce fail-closed mTLS & non-dev secrets")
    parser.add_argument("--tls-cert", default=None, help="Server TLS certificate PEM path")
    parser.add_argument("--tls-key", default=None, help="Server TLS private key PEM path")
    parser.add_argument("--tls-ca", default=None, help="Client CA certificate bundle PEM path (enables mTLS)")
    parser.add_argument("--aws-secret-id", default=None, help="AWS Secrets Manager ID for model_hmac_secret & tokens")
    parser.add_argument("--aws-region", default=None, help="AWS region for Secrets Manager")
    args = parser.parse_args()

    bridge = None
    if args.rtl_bridge:
        from rtl_bridge import RtlAxiBridge
        h, p = args.rtl_bridge.split(":")
        bridge = RtlAxiBridge(h, int(p))

    state = ControlPlaneState(Path(args.config), Path(args.spec), Path(args.audit_log), rtl_bridge=bridge)
    if args.aws_secret_id:
        secret_data = load_aws_secret(args.aws_secret_id, region=args.aws_region)
        state.cfg.setdefault("rbac", {}).update(secret_data)
    env_hmac = os.environ.get("NANOWIRE_MODEL_HMAC_SECRET")
    if env_hmac:
        state.cfg.setdefault("rbac", {})["model_hmac_secret"] = env_hmac

    is_prod = bool(args.production or os.environ.get("NANOWIRE_ENV", "").lower() == "production")
    tls_files = (args.tls_cert, args.tls_key, args.tls_ca)
    tls_enabled = all(bool(x) for x in tls_files)
    if any(bool(x) for x in tls_files) and not tls_enabled:
        raise RuntimeError("All of --tls-cert, --tls-key, and --tls-ca must be provided together")
    validate_production_security(state.cfg, production=is_prod, tls_enabled=tls_enabled)

    srv = ThreadingHTTPServer((args.host, args.port), make_handler(state))
    scheme = "http"
    if tls_enabled:
        ctx = create_mtls_ssl_context(args.tls_cert, args.tls_key, args.tls_ca)
        srv.socket = ctx.wrap_socket(srv.socket, server_side=True)
        scheme = "https"
    print(f"Nanowire Control Plane listening on {scheme}://{args.host}:{args.port} (mode={state.op_mode}, mtls={tls_enabled})")
    srv.serve_forever()


if __name__ == "__main__":
    main()
