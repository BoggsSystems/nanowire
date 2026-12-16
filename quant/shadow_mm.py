#!/usr/bin/env python3
"""Nanowire Shadow-Mode Market-Making P&L Simulator (Naive MM vs. Nanowire MM)."""

from __future__ import annotations

import json
import sys
from pathlib import Path

import numpy as np

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))

from golden.model import NanowireGoldenModel  # noqa: E402
from quant.train_gbdt import generate_microstructure_stream  # noqa: E402


def simulate_mm(n_ticks: int = 10000):
    spec_path = ROOT / "spec" / "nanowire.json"
    with spec_path.open() as f:
        spec = json.load(f)

    bid_px, bid_qty, ask_px, ask_qty, trade_sq, mid = generate_microstructure_stream(n_ticks + 10, seed=999)

    # Use Bank 1 (LightGBM-trained weights)
    nw = NanowireGoldenModel(spec)
    nw.active_bank = 1

    # Portfolio state for Naive MM vs. Nanowire MM
    naive_pos = 0
    naive_cash = 0.0
    naive_fills = 0
    naive_toxic_fills = 0
    naive_max_inv = 0

    nw_cash = 0.0
    nw_fills = 0
    nw_toxic_avoided = 0
    nw_max_inv = 0

    qty = int(spec["risk"]["quote_qty"])

    for i in range(n_ticks):
        bpx = int(bid_px[i])
        apx = int(ask_px[i])
        bqty = int(bid_qty[i])
        aqty = int(ask_qty[i])
        tsq = int(trade_sq[i])
        m_now = int(mid[i])
        m_next = int(mid[i + 5])

        # Determine market taker flow hitting resting quotes
        hit_bid = tsq <= -10 or (tsq < 0 and (i % 4 == 0))
        hit_ask = tsq >= 10 or (tsq > 0 and (i % 4 == 0))
        toxic_sell_event = (m_next - m_now) <= -2
        toxic_buy_event = (m_next - m_now) >= 2

        # --- 1. Naive Market Maker (static quotes, no toxic-flow shield, no skew) ---
        if hit_bid and abs(naive_pos + qty) <= spec["risk"]["max_pos"]:
            naive_pos += qty
            naive_cash -= bpx * qty
            naive_fills += 1
            if toxic_sell_event:
                naive_toxic_fills += 1
        elif hit_ask and abs(naive_pos - qty) <= spec["risk"]["max_pos"]:
            naive_pos -= qty
            naive_cash += apx * qty
            naive_fills += 1
            if toxic_buy_event:
                naive_toxic_fills += 1
        naive_max_inv = max(naive_max_inv, abs(naive_pos))

        # --- 2. Nanowire Market Maker (hardware GBDT shield + inventory skew) ---
        # First query quotes without fill, then apply fill if quote remained active
        sim_fill = 1 if hit_bid else (2 if hit_ask else 0)
        prev_pos = nw.cur_pos
        out = nw.step(bpx, bqty, apx, aqty, tsq, qty, 0, 0, sim_fill)

        if sim_fill == 1:
            if out["bid_quote_valid"]:
                nw_cash -= out["bid_quote_px"] * qty
                nw_fills += 1
            elif out["cancel_bid"] and toxic_sell_event:
                nw_toxic_avoided += 1
        elif sim_fill == 2:
            if out["ask_quote_valid"]:
                nw_cash += out["ask_quote_px"] * qty
                nw_fills += 1
            elif out["cancel_ask"] and toxic_buy_event:
                nw_toxic_avoided += 1
        nw_max_inv = max(nw_max_inv, abs(out["cur_pos_out"]))
        _ = prev_pos

    end_mid = float(mid[n_ticks - 1])
    naive_pnl = naive_cash + naive_pos * end_mid
    nw_pnl = nw_cash + nw.cur_pos * end_mid

    print("==========================================================")
    print("  NANOWIRE SHADOW-MODE MARKET-MAKING P&L (10,000 TICKS)")
    print("==========================================================")
    print(f"  Naive MM    : Fills={naive_fills:4d} | MaxInv={naive_max_inv:3d} | Net P&L={naive_pnl:10.1f} ticks")
    print(f"  Nanowire MM : Fills={nw_fills:4d} | MaxInv={nw_max_inv:3d} | Net P&L={nw_pnl:10.1f} ticks")
    print(f"  Toxic Fills Avoided by Hardware Shield : {nw_toxic_avoided}")
    print(f"  Nanowire Advantage                     : +{nw_pnl - naive_pnl:.1f} ticks")
    print("==========================================================")


if __name__ == "__main__":
    simulate_mm()
