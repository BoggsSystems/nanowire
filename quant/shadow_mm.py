#!/usr/bin/env python3
"""Nanowire Shadow-Mode Market-Making P&L, Markout & Fee-Tier Sensitivity Simulator."""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))

from golden.model import NanowireGoldenModel  # noqa: E402
from quant.train_gbdt import generate_microstructure_stream, load_csv_stream  # noqa: E402


def simulate_mm(input_csv: str | None = None, n_ticks: int = 10000):
    spec_path = ROOT / "spec" / "nanowire.json"
    with spec_path.open() as f:
        spec = json.load(f)

    if input_csv:
        bid_px, bid_qty, ask_px, ask_qty, trade_sq, lead_mid, mid = load_csv_stream(Path(input_csv))
        split = int(len(bid_px) * 0.6)
        start_idx = split
        end_idx = len(bid_px) - 6
        label = f"LIVE DUAL-VENUE OOS ({end_idx - start_idx} TICKS)"
    else:
        bid_px, bid_qty, ask_px, ask_qty, trade_sq, lead_mid, mid = generate_microstructure_stream(n_ticks + 10, seed=999)
        start_idx = 0
        end_idx = n_ticks
        label = f"SYNTHETIC DUAL-VENUE ({n_ticks} TICKS)"

    nw = NanowireGoldenModel(spec)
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

    qty = int(spec["risk"]["quote_qty"])
    naive_notional_sum = 0.0
    nw_notional_sum = 0.0

    for i in range(end_idx):
        bpx = int(bid_px[i])
        apx = int(ask_px[i])
        bqty = int(bid_qty[i])
        aqty = int(ask_qty[i])
        tsq = int(trade_sq[i])
        lm = int(lead_mid[i])
        m_now = int(mid[i])
        m_next = int(mid[i + 5])

        if input_csv:
            hit_bid = (tsq < 0) or (int(ask_px[i + 1]) <= bpx)
            hit_ask = (tsq > 0) or (int(bid_px[i + 1]) >= apx)
        else:
            hit_bid = tsq <= -10 or (tsq < 0 and (i % 4 == 0))
            hit_ask = tsq >= 10 or (tsq > 0 and (i % 4 == 0))

        toxic_sell_event = (m_next - m_now) <= -2
        toxic_buy_event = (m_next - m_now) >= 2

        sim_fill = 1 if hit_bid else (2 if hit_ask else 0)
        out = nw.step(bpx, bqty, apx, aqty, tsq, qty, 0, 0, sim_fill, 0, lm)

        if i < start_idx:
            if i == start_idx - 1:
                nw.cur_pos = 0
            continue

        # --- 1. Naive Market Maker ---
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

        # --- 2. Nanowire Market Maker ---
        if sim_fill == 1:
            if out["bid_quote_valid"]:
                qpx = out["bid_quote_px"]
                nw_cash -= qpx * qty
                nw_fills += 1
                nw_notional_sum += qpx * qty
                nw_markout_bps.append(((m_next - qpx) / max(1, qpx)) * 1e4)
            elif out["cancel_bid"] and toxic_sell_event:
                nw_toxic_avoided += 1
        elif sim_fill == 2:
            if out["ask_quote_valid"]:
                qpx = out["ask_quote_px"]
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

    print("==========================================================")
    print(f"  NANOWIRE SHADOW-MODE MM — {label}")
    print("==========================================================")
    print(f"  Naive MM    : Fills={naive_fills:4d} | MaxInv={naive_max_inv:3d} | 5-Tick Markout={avg_naive_mo:+.2f} bps | Gross P&L={naive_pnl:10.1f} ticks")
    print(f"  Nanowire MM : Fills={nw_fills:4d} | MaxInv={nw_max_inv:3d} | 5-Tick Markout={avg_nw_mo:+.2f} bps | Gross P&L={nw_pnl:10.1f} ticks")
    print(f"  Toxic Fills Avoided by Shield : {nw_toxic_avoided}")
    print(f"  Gross P&L Advantage           : +{nw_pnl - naive_pnl:.1f} ticks")
    print("----------------------------------------------------------")
    print("  FEE-TIER SENSITIVITY (Net P&L in ticks after maker fee):")
    for fee_bps in (-0.5, 0.0, 1.0, 2.0):
        naive_net = naive_pnl - naive_notional_sum * (fee_bps * 1e-4)
        nw_net = nw_pnl - nw_notional_sum * (fee_bps * 1e-4)
        tag = "Rebate" if fee_bps < 0 else ("VIP 0 " if fee_bps == 0 else "Maker ")
        print(f"    {tag} ({fee_bps:+.1f} bps) : Naive={naive_net:10.1f} | Nanowire={nw_net:10.1f} | Diff={nw_net - naive_net:+.1f}")
    print("==========================================================")


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--input", default=None, help="Optional live/recorded L2 CSV")
    parser.add_argument("--ticks", type=int, default=10000)
    args = parser.parse_args()
    simulate_mm(args.input, args.ticks)


if __name__ == "__main__":
    main()
