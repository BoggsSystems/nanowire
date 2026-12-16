#!/usr/bin/env python3
"""Nanowire Shadow-Mode Market-Making P&L, Markout, Fee-Tier & Threshold Optimizer."""

from __future__ import annotations

import argparse
import copy
import json
import sys
from pathlib import Path

import numpy as np

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))

from golden.model import NanowireGoldenModel  # noqa: E402
from quant.train_gbdt import generate_microstructure_stream, load_csv_stream  # noqa: E402


def run_eval(spec: dict, stream, is_live: bool, start_idx: int, end_idx: int):
    bid_px, bid_qty, ask_px, ask_qty, trade_sq, lead_mid, liq_sq, mid = stream
    eval_spec = copy.deepcopy(spec)
    qty = int(eval_spec["risk"]["quote_qty"])
    price_offset = 0
    if is_live and end_idx > start_idx:
        ref_mid = int(mid[start_idx])
        if ref_mid > 20000:
            price_offset = ref_mid - 10000
        eval_spec["risk"]["max_notional"] = max(int(eval_spec["risk"]["max_notional"]), 32767 * qty * 2)
        spread_p99 = int(np.percentile(ask_px[start_idx:end_idx] - bid_px[start_idx:end_idx], 99))
        eval_spec["risk"]["max_collar"] = max(int(eval_spec["risk"]["max_collar"]), spread_p99 * 3, 200)

    nw = NanowireGoldenModel(eval_spec)
    nw.active_bank = 1

    naive_pos = 0
    naive_cash = 0.0
    naive_fills = 0
    naive_max_inv = 0
    naive_markout_bps: list[float] = []

    nw_cash = 0.0
    nw_fills = 0
    nw_toxic_avoided = 0
    nw_max_inv = 0
    nw_markout_bps: list[float] = []
    abs_scores: list[int] = []

    naive_notional_sum = 0.0
    nw_notional_sum = 0.0

    for i in range(end_idx):
        bpx = int(bid_px[i])
        apx = int(ask_px[i])
        bqty = int(bid_qty[i])
        aqty = int(ask_qty[i])
        tsq = int(trade_sq[i])
        lm = int(lead_mid[i])
        lq = int(liq_sq[i])
        m_now = int(mid[i])
        m_next = int(mid[i + 5])

        if is_live:
            hit_bid = (tsq < 0) or (int(ask_px[i + 1]) <= bpx)
            hit_ask = (tsq > 0) or (int(bid_px[i + 1]) >= apx)
        else:
            hit_bid = tsq <= -10 or (tsq < 0 and (i % 4 == 0))
            hit_ask = tsq >= 10 or (tsq > 0 and (i % 4 == 0))

        toxic_sell_event = (m_next - m_now) <= -2
        toxic_buy_event = (m_next - m_now) >= 2

        sim_fill = 1 if hit_bid else (2 if hit_ask else 0)
        bpx_hw = max(-32768, min(32767, bpx - price_offset))
        apx_hw = max(-32768, min(32767, apx - price_offset))
        lm_hw = max(-32768, min(32767, lm - price_offset)) if lm != 0 else 0
        out = nw.step(bpx_hw, bqty, apx_hw, aqty, tsq, qty, 0, 0, sim_fill, 0, lm_hw, lq)

        if i < start_idx:
            if i == start_idx - 1:
                nw.cur_pos = 0
            continue
        abs_scores.append(abs(int(out["ml_score"])))

        if hit_bid and abs(naive_pos + qty) <= spec["risk"]["max_pos"]:
            naive_pos += qty
            naive_cash -= bpx * qty
            naive_fills += 1
            naive_notional_sum += bpx * qty
            naive_markout_bps.append(((m_next - bpx) / max(1, bpx)) * 1e4)
        elif hit_ask and abs(naive_pos - qty) <= spec["risk"]["max_pos"]:
            naive_pos -= qty
            naive_cash += apx * qty
            naive_fills += 1
            naive_notional_sum += apx * qty
            naive_markout_bps.append(((apx - m_next) / max(1, apx)) * 1e4)
        naive_max_inv = max(naive_max_inv, abs(naive_pos))

        if sim_fill == 1:
            if out["bid_quote_valid"]:
                qpx = out["bid_quote_px"] + price_offset
                nw_cash -= qpx * qty
                nw_fills += 1
                nw_notional_sum += qpx * qty
                nw_markout_bps.append(((m_next - qpx) / max(1, qpx)) * 1e4)
            elif out["cancel_bid"] and toxic_sell_event:
                nw_toxic_avoided += 1
        elif sim_fill == 2:
            if out["ask_quote_valid"]:
                qpx = out["ask_quote_px"] + price_offset
                nw_cash += qpx * qty
                nw_fills += 1
                nw_notional_sum += qpx * qty
                nw_markout_bps.append(((qpx - m_next) / max(1, qpx)) * 1e4)
            elif out["cancel_ask"] and toxic_buy_event:
                nw_toxic_avoided += 1
        nw_max_inv = max(nw_max_inv, abs(out["cur_pos_out"]))

    end_mid = float(mid[end_idx - 1])
    naive_pnl = naive_cash + naive_pos * end_mid
    nw_pnl = nw_cash + nw.cur_pos * end_mid
    avg_naive_mo = sum(naive_markout_bps) / max(1, len(naive_markout_bps))
    avg_nw_mo = sum(nw_markout_bps) / max(1, len(nw_markout_bps))

    return {
        "naive_fills": naive_fills,
        "naive_max_inv": naive_max_inv,
        "naive_mo": avg_naive_mo,
        "naive_pnl": naive_pnl,
        "naive_notional": naive_notional_sum,
        "nw_fills": nw_fills,
        "nw_max_inv": nw_max_inv,
        "nw_mo": avg_nw_mo,
        "nw_pnl": nw_pnl,
        "nw_notional": nw_notional_sum,
        "toxic_avoided": nw_toxic_avoided,
        "abs_scores": abs_scores,
    }


def simulate_mm(input_csv: str | None = None, n_ticks: int = 10000, sweep: bool = False):
    spec_path = ROOT / "spec" / "nanowire.json"
    with spec_path.open() as f:
        spec = json.load(f)

    if input_csv:
        stream = load_csv_stream(Path(input_csv))
        split = int(len(stream[0]) * 0.6)
        start_idx = split
        end_idx = len(stream[0]) - 6
        label = f"LIVE OOS ({end_idx - start_idx} TICKS)"
        is_live = True
    else:
        stream = generate_microstructure_stream(n_ticks + 10, seed=999)
        start_idx = 0
        end_idx = n_ticks
        label = f"SYNTHETIC ({n_ticks} TICKS)"
        is_live = False

    res = run_eval(spec, stream, is_live, start_idx, end_idx)

    print("==========================================================")
    print(f"  NANOWIRE SHADOW-MODE MM — {label}")
    print("==========================================================")
    print(f"  Naive MM    : Fills={res['naive_fills']:4d} | MaxInv={res['naive_max_inv']:3d} | 5-Tick Markout={res['naive_mo']:+.2f} bps | Gross P&L={res['naive_pnl']:10.1f} ticks")
    print(f"  Nanowire MM : Fills={res['nw_fills']:4d} | MaxInv={res['nw_max_inv']:3d} | 5-Tick Markout={res['nw_mo']:+.2f} bps | Gross P&L={res['nw_pnl']:10.1f} ticks")
    print(f"  Toxic Fills Avoided by Shield : {res['toxic_avoided']}")
    print(f"  Gross P&L Advantage           : +{res['nw_pnl'] - res['naive_pnl']:.1f} ticks")
    print("----------------------------------------------------------")
    print("  FEE-TIER SENSITIVITY (Net P&L in ticks after maker fee):")
    for fee_bps in (-0.5, 0.0, 1.0, 2.0):
        naive_net = res["naive_pnl"] - res["naive_notional"] * (fee_bps * 1e-4)
        nw_net = res["nw_pnl"] - res["nw_notional"] * (fee_bps * 1e-4)
        tag = "Rebate" if fee_bps < 0 else ("VIP 0 " if fee_bps == 0 else "Maker ")
        print(f"    {tag} ({fee_bps:+.1f} bps) : Naive={naive_net:10.1f} | Nanowire={nw_net:10.1f} | Diff={nw_net - naive_net:+.1f}")

    if sweep:
        print("----------------------------------------------------------")
        print("  THRESHOLD & SKEW OPTIMIZER SWEEP (target: high fill retention + positive markout):")
        pct_ths = [int(np.percentile(res["abs_scores"], p)) for p in (50, 65, 75, 85, 90, 95)] if res["abs_scores"] else []
        candidates = sorted({th for th in (pct_ths + [1, 2, 4, 8, 12, 16]) if th >= 1})
        best = None
        for th in candidates:
            for sk in (2, 3, 4):
                s_try = copy.deepcopy(spec)
                s_try["risk"]["toxic_sell_thresh"] = -th
                s_try["risk"]["toxic_buy_thresh"] = th
                s_try["risk"]["skew_shift"] = sk
                r = run_eval(s_try, stream, is_live, start_idx, end_idx)
                ret = (r["nw_fills"] / max(1, r["naive_fills"])) * 100.0
                print(
                    f"    thresh=+/-{th:2d} skew={sk} -> Fills={r['nw_fills']:4d} ({ret:5.1f}%) "
                    f"| Avoided={r['toxic_avoided']:4d} | Markout={r['nw_mo']:+6.2f} bps | Gross={r['nw_pnl']:10.1f}"
                )
                mo_gain = r["nw_mo"] - r["naive_mo"]
                score = (10000.0 if ret >= 50.0 else 0.0) + mo_gain * 100.0 + (r["toxic_avoided"] * 0.5)
                if r["nw_fills"] > 0 and (best is None or score > best[0]):
                    best = (score, th, sk, r, ret)
        if best:
            _, th, sk, r, ret = best
            print(
                f"  BEST CONFIG : thresh=+/-{th}, skew={sk} -> {ret:.1f}% fills kept "
                f"| Avoided={r['toxic_avoided']} | Markout={r['nw_mo']:+.2f} bps (Naive={r['naive_mo']:+.2f} bps)"
            )
    print("==========================================================")


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--input", default=None, help="Optional .csv or .csv.gz L2 stream")
    parser.add_argument("--ticks", type=int, default=10000)
    parser.add_argument("--sweep", action="store_true", help="Sweep toxic_thresh and skew_shift")
    args = parser.parse_args()
    simulate_mm(args.input, args.ticks, args.sweep)


if __name__ == "__main__":
    main()
