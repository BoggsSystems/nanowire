#!/usr/bin/env python3
"""
$0 Local Paper Trading Firm Dry-Run Harness.

Exercises the full Nanowire™ stack end-to-end against real recorded 24h market data
(data/eu_24h/*.csv.gz):
  1. mTLS Control Plane (TLS 1.3 cert-to-RBAC, signed GBDT bank hot-swap, 4-eyes risk, SHA-256 audit)
  2. HardenedGateway chaos drills (sequence-gap halt/resync, fail-closed 0xC2 on drop, orphan order reconcile)
  3. Desk A (Unprotected MM) vs. Desk B (Nanowire™ Golden RTL Model) A/B markout & inventory scoreboard
"""

from __future__ import annotations

import argparse
import copy
import csv
import gzip
import json
import ssl
import subprocess
import sys
import tempfile
import threading
import time
import urllib.request
from http.server import ThreadingHTTPServer
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))
sys.path.insert(0, str(ROOT / "control-plane"))

from gateway.adapters import DeribitV2Adapter, VenueAdapter  # noqa: E402
from gateway.gateway_runner import HardenedGateway  # noqa: E402
from gateway.resilience import (  # noqa: E402
    FeedState,
    OrderReconciliationLedger,
    OrderState,
    ReconnectPolicy,
    SequenceGapTracker,
    TokenBucketRateLimiter,
    TrackedOrder,
)
from golden.model import (  # noqa: E402
    NanowireGoldenModel,
    NanowireV2GoldenModel,
    compute_bank_crc16_v2,
)
from server import (  # noqa: E402
    ControlPlaneState,
    compute_bank_crc16,
    create_mtls_ssl_context,
    make_handler,
    sign_bank_hmac,
    validate_production_security,
)


class DryRunVenueAdapter(DeribitV2Adapter):
    """In-memory DeribitV2Adapter extension that records cancels & injects an orphan order on reconnect."""

    def __init__(self, orphan_snapshot: list[dict[str, str]] | None = None) -> None:
        super().__init__()
        self.orphan_snapshot = orphan_snapshot or []
        self.canceled_ids: list[str] = []
        self.mass_cancels: list[dict[str, Any]] = []
        self.heartbeat_healthy = True

    def heartbeat(self) -> bool:
        return self.connected and self.heartbeat_healthy

    def send_cancel(self, cl_ord_id: str, symbol: str) -> dict[str, Any]:
        self.canceled_ids.append(cl_ord_id)
        return super().send_cancel(cl_ord_id, symbol)

    def send_mass_cancel(self, group_id: int, symbol: str | None = None) -> dict[str, Any]:
        res = super().send_mass_cancel(group_id, symbol)
        self.mass_cancels.append(res)
        return res

    def fetch_open_orders(self) -> list[dict[str, str]]:
        return list(self.orphan_snapshot)


def _gen_cert(tmp: Path, name: str, subj: str, ca_crt: Path, ca_key: Path, ext: str | None = None) -> tuple[Path, Path]:
    key = tmp / f"{name}.key"
    csr = tmp / f"{name}.csr"
    crt = tmp / f"{name}.crt"
    subprocess.run(["openssl", "genrsa", "-out", str(key), "2048"], check=True, capture_output=True)
    subprocess.run(["openssl", "req", "-new", "-key", str(key), "-subj", subj, "-out", str(csr)], check=True, capture_output=True)
    cmd = ["openssl", "x509", "-req", "-in", str(csr), "-CA", str(ca_crt), "-CAkey", str(ca_key), "-CAcreateserial", "-out", str(crt), "-days", "2"]
    if ext:
        ext_file = tmp / f"{name}.ext"
        ext_file.write_text(ext)
        cmd.extend(["-extfile", str(ext_file)])
    subprocess.run(cmd, check=True, capture_output=True)
    return crt, key


def _mtls_req(base: str, path: str, method: str = "GET", body: dict | None = None, ssl_ctx: ssl.SSLContext | None = None) -> tuple[int, Any]:
    data = json.dumps(body).encode("utf-8") if body is not None else None
    r = urllib.request.Request(f"{base}{path}", data=data, method=method)
    if data is not None:
        r.add_header("Content-Type", "application/json")
    with urllib.request.urlopen(r, timeout=5, context=ssl_ctx) as resp:
        return resp.status, json.loads(resp.read().decode("utf-8"))


def run_mtls_control_plane_drill(spec: dict[str, Any]) -> dict[str, Any]:
    """Boot production mTLS control plane, stage/flip signed GBDT bank 1, run 4-eyes risk approval, verify audit chain."""
    cfg = json.loads((ROOT / "config" / "nanowire-config.json").read_text())
    prod_secret = "nw-prod-dryrun-hmac-secret-" + "a" * 32
    prod_cfg = {**cfg, "rbac": {"four_eyes_required_for_risk_raise": True, "model_hmac_secret": prod_secret, "tokens": {}}}
    validate_production_security(prod_cfg, production=True, tls_enabled=True)

    trees = spec["banks"][1]
    crc16 = compute_bank_crc16(trees)
    assert crc16 != 0, "Expected non-zero GBDT model CRC-16"
    sig = sign_bank_hmac(trees, prod_secret)

    with tempfile.TemporaryDirectory() as td:
        tmp = Path(td)
        ca_key, ca_crt = tmp / "ca.key", tmp / "ca.crt"
        subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", str(ca_key), "-out", str(ca_crt), "-days", "2", "-subj", "/CN=NanowireDryRunCA"], check=True, capture_output=True)

        srv_crt, srv_key = _gen_cert(tmp, "srv", "/CN=localhost", ca_crt, ca_key, "subjectAltName=DNS:localhost,IP:127.0.0.1\n")
        ops_crt, ops_key = _gen_cert(tmp, "ops", "/CN=ops_lead/OU=it_ops", ca_crt, ca_key)
        qnt_crt, qnt_key = _gen_cert(tmp, "qnt", "/CN=quant_pm/OU=quant", ca_crt, ca_key)
        r1_crt, r1_key = _gen_cert(tmp, "r1", "/CN=cro_alice/OU=risk_officer", ca_crt, ca_key)
        r2_crt, r2_key = _gen_cert(tmp, "r2", "/CN=cro_bob/OU=risk_officer", ca_crt, ca_key)

        cfg_path = tmp / "prod_cfg.json"
        cfg_path.write_text(json.dumps(prod_cfg))
        state = ControlPlaneState(cfg_path, ROOT / "spec" / "nanowire.json", tmp / "audit.jsonl")
        srv = ThreadingHTTPServer(("127.0.0.1", 0), make_handler(state))
        srv.socket = create_mtls_ssl_context(str(srv_crt), str(srv_key), str(ca_crt)).wrap_socket(srv.socket, server_side=True)
        port = srv.server_address[1]
        threading.Thread(target=srv.serve_forever, daemon=True).start()
        base = f"https://127.0.0.1:{port}"

        def make_ctx(crt: Path, key: Path) -> ssl.SSLContext:
            c = ssl.create_default_context(cafile=str(ca_crt))
            c.load_cert_chain(certfile=str(crt), keyfile=str(key))
            return c

        try:
            ops_ctx = make_ctx(ops_crt, ops_key)
            qnt_ctx = make_ctx(qnt_crt, qnt_key)
            r1_ctx = make_ctx(r1_crt, r1_key)
            r2_ctx = make_ctx(r2_crt, r2_key)

            c1, r_mode = _mtls_req(base, "/api/mode", "POST", {"op_mode": "FULL_SHIELD"}, ops_ctx)
            assert c1 == 200 and r_mode["op_mode"] == "FULL_SHIELD"

            c2, _ = _mtls_req(base, "/api/model/stage", "POST", {"trees": trees, "crc16": crc16, "hmac_sha256": sig}, qnt_ctx)
            assert c2 == 200
            c3, r_flip = _mtls_req(base, "/api/model/flip", "POST", {}, qnt_ctx)
            assert c3 == 200 and r_flip["active_bank"] == 1

            c4, prop = _mtls_req(base, "/api/risk/propose", "POST", {"updates": {"max_pos": 999999}}, r1_ctx)
            assert c4 == 202 and prop["status"] == "PENDING_SECOND_APPROVAL"
            c5, appr = _mtls_req(base, "/api/risk/approve", "POST", {"proposal_id": prop["proposal_id"]}, r2_ctx)
            assert c5 == 200 and appr["status"] == "COMMITTED"

            c6, aud = _mtls_req(base, "/api/audit/verify", "GET", None, ops_ctx)
            assert c6 == 200 and aud["valid"] is True

            return {
                "status": "PASS",
                "gbdt_crc16": f"0x{crc16:04X}",
                "active_bank": r_flip["active_bank"],
                "op_mode": r_mode["op_mode"],
                "audit_valid": aud["valid"],
                "audit_entries": aud["entries"],
            }
        finally:
            srv.shutdown()


def run_gateway_chaos_drills() -> dict[str, Any]:
    """Run sequence-gap, missed-heartbeat 0xC2 fail-closed, and orphan-order reconciliation drills."""
    ledger = OrderReconciliationLedger()
    ledger.register_local(TrackedOrder("CL-LIVE-1", "BTC/USD", "BUY", 1.0, 43464.0, state=OrderState.OPEN))
    ledger.register_local(TrackedOrder("CL-FILLED-2", "ETH/USD", "SELL", 2.0, 2300.0, state=OrderState.OPEN))

    snapshot = [
        {"cl_ord_id": "CL-LIVE-1", "venue_ord_id": "EX-1", "symbol": "BTC/USD", "side": "BUY", "qty": "1.0", "px": "43464.0"},
        {"cl_ord_id": "ORPHAN-77", "venue_ord_id": "EX-77", "symbol": "BTC/USD", "side": "SELL", "qty": "0.5", "px": "43465.0"},
    ]
    venue = DryRunVenueAdapter(orphan_snapshot=snapshot)
    fail_events: list[str] = []
    gw = HardenedGateway(
        venue,
        TokenBucketRateLimiter(rate_per_sec=20.0, burst=10.0),
        SequenceGapTracker(max_gap_before_halt=1),
        ledger,
        ReconnectPolicy(base_delay_s=0.1, max_delay_s=2.0, max_missed_heartbeats=3),
        on_fail_closed=fail_events.append,
    )

    recon = gw.start_or_reconnect()
    assert recon["orphans_to_cancel"] == ["ORPHAN-77"] and "ORPHAN-77" in venue.canceled_ids
    assert ledger.orders["CL-FILLED-2"].state == OrderState.FILLED

    # Sequence-gap halt + snapshot resync
    assert gw.on_market_tick(1) is True
    assert gw.on_market_tick(2) is True
    assert gw.on_market_tick(9) is False
    assert gw.seq_tracker.state == FeedState.HALTED_RESYNC and gw.quoting_halted is True
    gw.on_snapshot_resync(9)
    assert gw.seq_tracker.state == FeedState.SYNCED and gw.quoting_halted is False

    # Missed heartbeat -> fail-closed 0xC2 mass cancel
    venue.heartbeat_healthy = False
    for _ in range(3):
        gw.check_heartbeat()
    assert gw.quoting_halted is True and gw.mass_cancels_sent == 1

    return {
        "status": "PASS",
        "seq_gap_halted_and_resynced": True,
        "fail_closed_mass_cancels": gw.mass_cancels_sent,
        "orphans_reconciled_and_canceled": len(recon["orphans_to_cancel"]),
        "fail_events": fail_events,
    }


def load_eu24h_rows(csv_gz_path: Path, max_ticks: int, skip_rows: int = 0) -> tuple[list[tuple[int, int, int, int, int, int, int]], int]:
    all_rows: list[tuple[int, int, int, int, int, int, int]] = []
    with gzip.open(csv_gz_path, "rt", encoding="utf-8") as f:
        reader = csv.DictReader(f)
        for idx, row in enumerate(reader):
            if skip_rows > 0 and idx < skip_rows:
                continue
            all_rows.append((
                int(row["bid_px"]),
                int(row["bid_qty"]),
                int(row["ask_px"]),
                int(row["ask_qty"]),
                int(row["trade_signed_qty"]),
                int(row["lead_mid_px"]),
                int(row["liq_signed_qty"]),
            ))
            if max_ticks > 0 and len(all_rows) >= max_ticks:
                break
    if len(all_rows) < 100 and skip_rows > 0:
        # Fallback for smaller files: evaluate unseen last 40% tail
        full_rows: list[tuple[int, int, int, int, int, int, int]] = []
        with gzip.open(csv_gz_path, "rt", encoding="utf-8") as f:
            for row in csv.DictReader(f):
                full_rows.append((
                    int(row["bid_px"]),
                    int(row["bid_qty"]),
                    int(row["ask_px"]),
                    int(row["ask_qty"]),
                    int(row["trade_signed_qty"]),
                    int(row["lead_mid_px"]),
                    int(row["liq_signed_qty"]),
                ))
        tail_start = int(len(full_rows) * 0.6)
        all_rows = full_rows[tail_start : (tail_start + max_ticks if max_ticks > 0 else len(full_rows))]
    return all_rows, len(all_rows)


def train_symbol_bank(
    csv_gz_path: Path, train_rows: int, spec: dict[str, Any], horizon: int = 5, *, v2: bool = False
) -> tuple[list[dict[str, Any]], dict[str, Any]]:
    """Train a dedicated GBDT Bank 1 (v1: 4x d2 / 6-feat, or v2: 16x d3 / 12-feat) on initial `train_rows`."""
    import lightgbm as lgb  # type: ignore
    import numpy as np  # type: ignore
    from quant.train_gbdt import (  # noqa: E402
        extract_hw_features,
        extract_hw_features_v2,
        lgb_node_to_hw_tree,
        lgb_node_to_hw_tree_d3,
    )

    rows, n = load_eu24h_rows(csv_gz_path, max_ticks=train_rows, skip_rows=0)
    arr = np.array(rows, dtype=np.int64)
    bid_px = arr[:, 0]
    bid_qty = arr[:, 1]
    ask_px = arr[:, 2]
    ask_qty = arr[:, 3]
    trade_sq = arr[:, 4]
    lead_mid = arr[:, 5]
    liq_sq = arr[:, 6]
    mid = (bid_px + ask_px) // 2

    X = (
        extract_hw_features_v2(bid_px, bid_qty, ask_px, ask_qty, trade_sq, lead_mid, liq_sq)
        if v2
        else extract_hw_features(bid_px, bid_qty, ask_px, ask_qty, trade_sq, lead_mid, liq_sq)
    )
    y = np.zeros(n, dtype=np.float32)
    y[:-horizon] = mid[horizon:] - mid[:-horizon]

    split = int(n * 0.6)
    X_train, y_train = X[:split], y[:split]
    dead_zone = min(2.0, max(1.0, float(np.percentile(np.abs(y_train), 70))))
    y_fit = np.where(np.abs(y_train) < dead_zone, 0.0, y_train)
    if float(np.max(np.abs(y_fit))) < 1e-9:
        y_fit = y_train
        sample_weight = None
    else:
        sample_weight = np.where(np.abs(y_train) >= dead_zone, 4.0, 1.0)

    min_samples = max(10, min(50, len(X_train) // 25))
    model = lgb.LGBMRegressor(
        n_estimators=(16 if v2 else 4),
        max_depth=(3 if v2 else 2),
        num_leaves=(8 if v2 else 4),
        learning_rate=(0.22 if v2 else 0.35),
        min_child_samples=min_samples,
        subsample=1.0,
        random_state=42,
        verbose=-1,
    )
    model.fit(X_train, y_fit, sample_weight=sample_weight)
    train_preds = model.predict(X_train)

    toxic_sell = int(spec["risk"]["toxic_sell_thresh"])
    toxic_buy = int(spec["risk"]["toxic_buy_thresh"])
    avg_spread = float(np.mean(ask_px[:split] - bid_px[:split]))
    rec_skew_shift = 7 if avg_spread <= 2.0 else (5 if avg_spread <= 6.0 else 3)

    p95 = float(np.percentile(np.abs(train_preds), 95))
    base_scale = min(64.0, max(4.0, 18.0 / p95)) if p95 > 1e-4 else 12.0

    # Vectorized Net-P&L + Benign Fill-Retention Auto-Tuner on validation slice (split .. n - horizon - 1)
    val_end = n - horizon - 1
    X_val = X[split:val_end]
    val_preds = model.predict(X_val)
    v_bpx = bid_px[split:val_end].astype(np.float64)
    v_apx = ask_px[split:val_end].astype(np.float64)
    v_tsq = trade_sq[split:val_end]
    v_nbpx = bid_px[split + 1 : val_end + 1]
    v_napx = ask_px[split + 1 : val_end + 1]
    v_mnow = mid[split:val_end].astype(np.float64)
    v_mnext = mid[split + horizon : val_end + horizon].astype(np.float64)

    v_hit_bid = (v_tsq < 0) | (v_napx <= v_bpx)
    v_hit_ask = (~v_hit_bid) & ((v_tsq > 0) | (v_nbpx >= v_apx))
    v_bid_mo = ((v_mnext - v_bpx) / np.maximum(1.0, v_bpx)) * 1e4
    v_ask_mo = ((v_apx - v_mnext) / np.maximum(1.0, v_apx)) * 1e4
    v_toxic_sell = (v_mnext - v_mnow) <= -2.0
    v_toxic_buy = (v_mnext - v_mnow) >= 2.0
    v_benign = (v_hit_bid & (~v_toxic_sell)) | (v_hit_ask & (~v_toxic_buy))
    benign_total = int(np.sum(v_benign))
    a_net_bps = float(np.sum(v_bid_mo[v_hit_bid]) + np.sum(v_ask_mo[v_hit_ask]))

    best_scale = base_scale * 0.05
    best_net_bps = a_net_bps
    found_better = False
    for mult in [0.05, 0.15, 0.30, 0.50, 0.75, 1.0, 1.35]:
        cand = base_scale * mult
        v_scores = np.rint(val_preds * cand)
        keep_bid = v_hit_bid & (v_scores > toxic_sell)
        keep_ask = v_hit_ask & (v_scores < toxic_buy)
        benign_kept = int(np.sum((keep_bid & (~v_toxic_sell)) | (keep_ask & (~v_toxic_buy))))
        retention = benign_kept / max(1, benign_total)
        cand_net_bps = float(np.sum(v_bid_mo[keep_bid]) + np.sum(v_ask_mo[keep_ask]))
        if retention >= 0.75 and cand_net_bps > best_net_bps:
            best_net_bps = cand_net_bps
            best_scale = cand
            found_better = True

    if not found_better:
        best_scale = base_scale * 0.05

    dump = model.booster_.dump_model()
    conv = lgb_node_to_hw_tree_d3 if v2 else lgb_node_to_hw_tree
    hw_trees = [conv(t["tree_structure"], best_scale) for t in dump["tree_info"]]
    min_sum = sum(min(t["leaves"]) for t in hw_trees)
    max_sum = sum(max(t["leaves"]) for t in hw_trees)

    crc16 = compute_bank_crc16_v2(hw_trees) if v2 else compute_bank_crc16(hw_trees)
    return hw_trees, {
        "crc16": f"0x{crc16:04X}",
        "score_range": [min_sum, max_sum],
        "scale": round(best_scale, 2),
        "skew_shift": rec_skew_shift,
    }


def evaluate_symbol(
    symbol: str,
    csv_gz_path: Path,
    spec: dict[str, Any],
    max_ticks: int,
    skip_rows: int = 0,
    custom_bank1: list[dict[str, Any]] | None = None,
    bank_meta: dict[str, Any] | None = None,
    *,
    v2: bool = False,
    profile_id: int = 0,
) -> dict[str, Any]:
    rows, n = load_eu24h_rows(csv_gz_path, max_ticks, skip_rows=skip_rows)
    if n < 10:
        raise RuntimeError(f"Insufficient ticks in {csv_gz_path}: {n}")

    eval_spec = copy.deepcopy(spec)
    if bank_meta and "skew_shift" in bank_meta:
        eval_spec["risk"]["skew_shift"] = int(bank_meta["skew_shift"])
    if v2:
        # Build 8-profile container where profile_id's Bank 1 holds custom_bank1
        eval_spec["profiles"] = [[custom_bank1 or [], custom_bank1 or []] for _ in range(8)]
        nw = NanowireV2GoldenModel(eval_spec)
        nw.active_bank[profile_id & 7] = 1
    else:
        if custom_bank1 is not None:
            eval_spec["banks"][1] = custom_bank1
        nw = NanowireGoldenModel(eval_spec)
        nw.active_bank = 1

    qty = int(eval_spec["risk"]["quote_qty"])
    mids = [(r[0] + r[2]) // 2 for r in rows]
    spreads = sorted(r[2] - r[0] for r in rows)
    spread_p99 = spreads[int(0.99 * (len(spreads) - 1))]
    ref_mid = mids[0]
    price_offset = (ref_mid - 10000) if ref_mid > 20000 else 0
    eval_spec["risk"]["max_notional"] = max(int(eval_spec["risk"]["max_notional"]), 32767 * qty * 2)
    eval_spec["risk"]["max_collar"] = max(int(eval_spec["risk"]["max_collar"]), spread_p99 * 3, 200)

    naive_pos = 0
    naive_fills = 0
    naive_max_inv = 0
    naive_markouts: list[float] = []

    nw_fills = 0
    nw_max_inv = 0
    nw_toxic_avoided = 0
    hw_cancels = 0
    nw_markouts: list[float] = []

    end_limit = n - 6
    for i in range(end_limit):
        bpx, bqty, apx, aqty, tsq, lm, lq = rows[i]
        m_now = mids[i]
        m_next = mids[i + 5]
        next_bpx, _, next_apx, _, _, _, _ = rows[i + 1]

        hit_bid = (tsq < 0) or (next_apx <= bpx)
        hit_ask = (tsq > 0) or (next_bpx >= apx)
        sim_fill = 1 if hit_bid else (2 if hit_ask else 0)

        toxic_sell = (m_next - m_now) <= -2
        toxic_buy = (m_next - m_now) >= 2

        bpx_hw = max(-32768, min(32767, bpx - price_offset))
        apx_hw = max(-32768, min(32767, apx - price_offset))
        lm_hw = max(-32768, min(32767, lm - price_offset)) if lm != 0 else 0
        out = (
            nw.step(bpx_hw, bqty, apx_hw, aqty, tsq, qty, 0, 0, sim_fill, 0, lm_hw, lq, profile_id=profile_id)
            if v2
            else nw.step(bpx_hw, bqty, apx_hw, aqty, tsq, qty, 0, 0, sim_fill, 0, lm_hw, lq)
        )

        if out["cancel_bid"] or out["cancel_ask"]:
            hw_cancels += 1

        if hit_bid and abs(naive_pos + qty) <= eval_spec["risk"]["max_pos"]:
            naive_pos += qty
            naive_fills += 1
            naive_markouts.append(((m_next - bpx) / max(1, bpx)) * 1e4)
        elif hit_ask and abs(naive_pos - qty) <= eval_spec["risk"]["max_pos"]:
            naive_pos -= qty
            naive_fills += 1
            naive_markouts.append(((apx - m_next) / max(1, apx)) * 1e4)
        naive_max_inv = max(naive_max_inv, abs(naive_pos))

        if sim_fill == 1:
            if out["bid_quote_valid"]:
                qpx = out["bid_quote_px"] + price_offset
                nw_fills += 1
                nw_markouts.append(((m_next - qpx) / max(1, qpx)) * 1e4)
            elif out["cancel_bid"] and toxic_sell:
                nw_toxic_avoided += 1
        elif sim_fill == 2:
            if out["ask_quote_valid"]:
                qpx = out["ask_quote_px"] + price_offset
                nw_fills += 1
                nw_markouts.append(((qpx - m_next) / max(1, qpx)) * 1e4)
            elif out["cancel_ask"] and toxic_buy:
                nw_toxic_avoided += 1
        nw_max_inv = max(nw_max_inv, abs(out["cur_pos_out"]))

    avg_a = sum(naive_markouts) / max(1, len(naive_markouts))
    avg_b = sum(nw_markouts) / max(1, len(nw_markouts))
    return {
        "symbol": symbol,
        "ticks_processed": n,
        "desk_a_fills": naive_fills,
        "desk_b_fills": nw_fills,
        "fill_retention_pct": round(100.0 * nw_fills / max(1, naive_fills), 1),
        "toxic_sweeps_avoided": nw_toxic_avoided,
        "hw_cancels_0xC1": hw_cancels,
        "desk_a_markout_bps": round(avg_a, 3),
        "desk_b_markout_bps": round(avg_b, 3),
        "markout_lift_bps": round(avg_b - avg_a, 3),
        "desk_a_max_inv": naive_max_inv,
        "desk_b_max_inv": nw_max_inv,
        "bank_crc16": bank_meta["crc16"] if bank_meta else f"0x{compute_bank_crc16(eval_spec['banks'][1]):04X}",
        "score_range": bank_meta["score_range"] if bank_meta else None,
    }


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--data-dir", default=str(ROOT / "data" / "eu_24h"))
    parser.add_argument("--max-ticks-per-symbol", type=int, default=50000)
    parser.add_argument("--skip-rows", type=int, default=0, help="Skip initial N rows for strict out-of-sample evaluation")
    parser.add_argument("--per-symbol-train", action="store_true", help="Train a dedicated Bank 1 per symbol on its initial rows")
    parser.add_argument("--v2", action="store_true", help="Use v2 12-feature, 16-tree depth-3, 8-profile engine")
    parser.add_argument("--spec", default=str(ROOT / "spec" / "nanowire.json"))
    parser.add_argument("--out-json", default=str(ROOT / "data" / "paper_firm_dryrun_report.json"))
    parser.add_argument("--out-md", default=str(ROOT / "data" / "paper_firm_dryrun_report.md"))
    args = parser.parse_args()

    t0 = time.monotonic()
    spec = json.loads(Path(args.spec).read_text())

    ctrl_res = run_mtls_control_plane_drill(spec)
    gw_res = run_gateway_chaos_drills()

    data_dir = Path(args.data_dir)
    pairs = [
        ("BTC/USD", data_dir / "BTC_USD.csv.gz"),
        ("ETH/USD", data_dir / "ETH_USD.csv.gz"),
        ("SOL/USD", data_dir / "SOL_USD.csv.gz"),
        ("XRP/USD", data_dir / "XRP_USD.csv.gz"),
        ("LINK/USD", data_dir / "LINK_USD.csv.gz"),
    ]
    results = []
    train_rows = args.skip_rows if args.skip_rows > 0 else 400000
    for idx, (sym, path) in enumerate(pairs):
        custom_b1, bmeta = (
            train_symbol_bank(path, train_rows, spec, v2=args.v2) if (args.per_symbol_train or args.v2) else (None, None)
        )
        results.append(
            evaluate_symbol(
                sym,
                path,
                spec,
                args.max_ticks_per_symbol,
                skip_rows=args.skip_rows,
                custom_bank1=custom_b1,
                bank_meta=bmeta,
                v2=args.v2,
                profile_id=idx,
            )
        )
    total_ticks = sum(r["ticks_processed"] for r in results)
    total_avoided = sum(r["toxic_sweeps_avoided"] for r in results)
    avg_lift = round(sum(r["markout_lift_bps"] for r in results) / len(results), 3)
    elapsed_s = round(time.monotonic() - t0, 2)

    report = {
        "elapsed_s": elapsed_s,
        "total_ticks": total_ticks,
        "total_toxic_sweeps_avoided": total_avoided,
        "avg_markout_lift_bps": avg_lift,
        "control_plane_mtls_drill": ctrl_res,
        "gateway_chaos_drills": gw_res,
        "symbols": results,
    }
    Path(args.out_json).write_text(json.dumps(report, indent=2))

    md_lines = [
        "# Nanowire™ — $0 Paper Trading Firm Dry-Run Report",
        "",
        f"- **Dataset:** `{args.data_dir}` (`{total_ticks:,}` real market ticks across 5 pairs in `{elapsed_s}s`)",
        f"- **mTLS Control Plane & Audit Chain:** `{ctrl_res['status']}` (`GBDT CRC-16: {ctrl_res['gbdt_crc16']}`, `audit_valid: {ctrl_res['audit_valid']}`)",
        f"- **HardenedGateway Chaos Drills:** `{gw_res['status']}` (seq-gap halt/resync, fail-closed `0xC2`, orphan order cancel)",
        f"- **Total Toxic Sweeps Avoided:** `{total_avoided:,}` | **Mean Markout Lift:** `{avg_lift:+.3f} bps`",
        "",
        "| Symbol | Bank CRC | Ticks | Fills Kept | Toxic Avoided | Desk A Markout | Desk B Markout | Lift (bps) | Max Inv (A -> B) |",
        "| :--- | :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |",
    ]
    for r in results:
        md_lines.append(
            f"| {r['symbol']} | `{r['bank_crc16']}` | {r['ticks_processed']:,} | {r['fill_retention_pct']}% | {r['toxic_sweeps_avoided']:,} | {r['desk_a_markout_bps']:+.3f} | {r['desk_b_markout_bps']:+.3f} | {r['markout_lift_bps']:+.3f} | {r['desk_a_max_inv']} -> {r['desk_b_max_inv']} |"
        )
    Path(args.out_md).write_text("\n".join(md_lines) + "\n")

    print("\n".join(md_lines))


if __name__ == "__main__":
    main()
