#!/usr/bin/env python3
"""nanowire-ctl: Operator CLI for the Nanowire Out-of-Band Control Plane."""

from __future__ import annotations

import argparse
import json
import urllib.error
import urllib.request
from pathlib import Path

from server import compute_bank_crc16, sign_bank_hmac


def api_call(url: str, method: str = "GET", token: str | None = None, payload: dict | None = None):
    data = json.dumps(payload).encode("utf-8") if payload is not None else None
    req = urllib.request.Request(url, data=data, method=method)
    if token:
        req.add_header("X-Nanowire-Token", token)
    if data is not None:
        req.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(req, timeout=5) as resp:
            return resp.status, json.loads(resp.read().decode("utf-8"))
    except urllib.error.HTTPError as exc:
        return exc.code, json.loads(exc.read().decode("utf-8"))


def main() -> None:
    parser = argparse.ArgumentParser(prog="nanowire-ctl")
    parser.add_argument("--url", default="http://127.0.0.1:8090")
    parser.add_argument("--token", default="tok-it-ops")
    sub = parser.add_subparsers(dest="cmd", required=True)

    sub.add_parser("status")

    p_mode = sub.add_parser("mode")
    p_mode.add_argument("op_mode", choices=["SHADOW_TAP", "RISK_FIREWALL_ONLY", "FULL_SHIELD"])

    p_ks = sub.add_parser("kill-switch")
    p_ks.add_argument("state", choices=["on", "off"])

    p_model = sub.add_parser("model")
    m_sub = p_model.add_subparsers(dest="model_cmd", required=True)
    p_stage = m_sub.add_parser("stage")
    p_stage.add_argument("spec_path")
    p_stage.add_argument("--secret", default="nanowire-local-dev-secret-v1")
    m_sub.add_parser("flip")
    m_sub.add_parser("rollback")

    p_risk = sub.add_parser("risk")
    r_sub = p_risk.add_subparsers(dest="risk_cmd", required=True)
    p_prop = r_sub.add_parser("propose")
    p_prop.add_argument("--max-notional", type=int)
    p_prop.add_argument("--max-pos", type=int)
    p_app = r_sub.add_parser("approve")
    p_app.add_argument("proposal_id")

    p_audit = sub.add_parser("audit")
    a_sub = p_audit.add_subparsers(dest="audit_cmd", required=True)
    a_sub.add_parser("verify")

    p_sym = sub.add_parser("symbols")
    s_sub = p_sym.add_subparsers(dest="sym_cmd", required=True)
    s_sub.add_parser("list")
    p_sprov = s_sub.add_parser("provision")
    p_sprov.add_argument("--slot", type=int, required=True)
    p_sprov.add_argument("--name", required=True)
    p_sprov.add_argument("--sec-id", type=int, required=True)
    p_sprov.add_argument("--max-pos", type=int, default=0)
    p_sprov.add_argument("--skew", type=int, default=0)
    p_sprov.add_argument("--mode", type=int, default=2)
    p_sprov.add_argument("--group-id", type=int, default=0)
    p_sprov.add_argument("--opt-role", type=int, default=0)
    p_sprov.add_argument("--delta", type=int, default=0)
    p_skill = s_sub.add_parser("kill")
    p_skill.add_argument("--slot", type=int, required=True)
    p_skill.add_argument("--state", choices=["on", "off"], default="on")

    p_opt = sub.add_parser("options")
    o_sub = p_opt.add_subparsers(dest="opt_cmd", required=True)
    p_mc = o_sub.add_parser("mass-cancel")
    p_mc.add_argument("--group-id", type=int, required=True)
    p_mc.add_argument("--mask", type=int, default=3)
    p_mc.add_argument("--min-delta", type=int, default=0)

    args = parser.parse_args()

    if args.cmd == "status":
        code, out = api_call(f"{args.url}/api/status")
    elif args.cmd == "mode":
        code, out = api_call(f"{args.url}/api/mode", "POST", args.token, {"op_mode": args.op_mode})
    elif args.cmd == "kill-switch":
        code, out = api_call(f"{args.url}/api/kill-switch", "POST", args.token, {"engaged": args.state == "on"})
    elif args.cmd == "model":
        if args.model_cmd == "stage":
            spec = json.loads(Path(args.spec_path).read_text())
            trees = spec["banks"][1]
            code, out = api_call(
                f"{args.url}/api/model/stage",
                "POST",
                args.token,
                {"trees": trees, "crc16": compute_bank_crc16(trees), "hmac_sha256": sign_bank_hmac(trees, args.secret)},
            )
        elif args.model_cmd == "flip":
            code, out = api_call(f"{args.url}/api/model/flip", "POST", args.token, {})
        else:
            code, out = api_call(f"{args.url}/api/model/rollback", "POST", args.token, {})
    elif args.cmd == "risk":
        if args.risk_cmd == "propose":
            updates = {}
            if args.max_notional is not None:
                updates["max_notional"] = args.max_notional
            if args.max_pos is not None:
                updates["max_pos"] = args.max_pos
            code, out = api_call(f"{args.url}/api/risk/propose", "POST", args.token, {"updates": updates})
        else:
            code, out = api_call(f"{args.url}/api/risk/approve", "POST", args.token, {"proposal_id": args.proposal_id})
    elif args.cmd == "audit":
        code, out = api_call(f"{args.url}/api/audit/verify")
    elif args.cmd == "symbols":
        if args.sym_cmd == "list":
            code, out = api_call(f"{args.url}/api/symbols")
        elif args.sym_cmd == "provision":
            code, out = api_call(
                f"{args.url}/api/symbols/provision",
                "POST",
                args.token,
                {
                    "slot_id": args.slot,
                    "symbol": args.name,
                    "sec_id": args.sec_id,
                    "max_pos": args.max_pos,
                    "skew_shift": args.skew,
                    "mode": args.mode,
                    "group_id": args.group_id,
                    "opt_role": args.opt_role,
                    "opt_delta": args.delta,
                },
            )
        else:
            code, out = api_call(
                f"{args.url}/api/symbols/kill",
                "POST",
                args.token,
                {"slot_id": args.slot, "engaged": args.state == "on"},
            )
    elif args.cmd == "options":
        code, out = api_call(
            f"{args.url}/api/options/mass-cancel",
            "POST",
            args.token,
            {"group_id": args.group_id, "mask": args.mask, "min_delta": args.min_delta},
        )
    else:
        raise SystemExit(1)

    print(f"HTTP {code}")
    print(json.dumps(out, indent=2))
    if code >= 400:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
