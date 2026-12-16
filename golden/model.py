#!/usr/bin/env python3
"""Nanowire Phase-0 Bit-Exact Fixed-Point Golden Model & Vector Generator."""

from __future__ import annotations

import csv
import json
import random
from pathlib import Path

ACT_NONE = 0
ACT_QUOTE = 1
ACT_CANCEL_TOXIC = 2
ACT_FIRE_IOC = 3


def clamp_s16(val: int) -> int:
    if val > 32767:
        return 32767
    if val < -32768:
        return -32768
    return val


def eval_tree(tree: dict, feats: list[int]) -> int:
    rf = tree["root_feat"]
    rt = tree["root_thresh"]
    if feats[rf] <= rt:
        lf = tree["left_feat"]
        lt = tree["left_thresh"]
        idx = 0 if feats[lf] <= lt else 1
    else:
        rf2 = tree["right_feat"]
        rt2 = tree["right_thresh"]
        idx = 2 if feats[rf2] <= rt2 else 3
    return int(tree["leaves"][idx])


class NanowireGoldenModel:
    def __init__(self, spec: dict) -> None:
        self.risk = spec["risk"]
        self.banks = spec["banks"]
        self.prev_mid_px = 0
        self.ofi_acc = 0
        self.vol_acc = 0
        self.active_bank = 0
        self.cur_pos = 0
        self.rate_window = [0] * 16

    def step(
        self,
        bid_px: int,
        bid_qty: int,
        ask_px: int,
        ask_qty: int,
        trade_signed_qty: int,
        order_qty_in: int,
        kill_switch: int,
        bank_swap: int,
    ) -> dict:
        # Stage 1: Hardware LOB
        mid_px = clamp_s16((bid_px + ask_px) >> 1)
        mid_delta = abs(mid_px - self.prev_mid_px)
        self.prev_mid_px = mid_px

        # Stage 2: Streaming Fixed-Point Feature Engine (divider-free)
        f0_spread = clamp_s16(ask_px - bid_px)
        f1_imbalance = clamp_s16(bid_qty - ask_qty)
        ofi_next = self.ofi_acc - (self.ofi_acc >> 2) + trade_signed_qty
        vol_next = self.vol_acc - (self.vol_acc >> 2) + mid_delta
        self.ofi_acc = ofi_next
        self.vol_acc = vol_next
        f2_ofi = clamp_s16(ofi_next)
        f3_vol = clamp_s16(vol_next)
        feats = [f0_spread, f1_imbalance, f2_ofi, f3_vol]

        # Stage 3: Ping-Pong SRAM GBDT Inference (atomic bank swap)
        if bank_swap:
            self.active_bank ^= 1
        trees = self.banks[self.active_bank]
        ml_score = clamp_s16(sum(eval_tree(t, feats) for t in trees))

        if ml_score <= self.risk["cancel_thresh"]:
            action = ACT_CANCEL_TOXIC
            side = 0
            price = mid_px
            qty = 0
        elif ml_score >= self.risk["fire_thresh"]:
            action = ACT_FIRE_IOC
            side = 0 if f1_imbalance >= 0 else 1
            price = ask_px if side == 0 else bid_px
            qty = order_qty_in
        else:
            action = ACT_QUOTE
            side = 0
            price = bid_px
            qty = order_qty_in

        # Stage 4: Downstream Formally Verified Risk Gate
        is_order_act = action in (ACT_QUOTE, ACT_FIRE_IOC)
        is_cancel_act = action == ACT_CANCEL_TOXIC

        notional = price * qty
        signed_qty = qty if side == 0 else -qty
        next_pos = self.cur_pos + signed_qty
        collar_diff = abs(price - mid_px)
        rate_count = sum(self.rate_window)

        mask = 0
        if kill_switch:
            mask |= 1 << 0
        if is_order_act and notional > self.risk["max_notional"]:
            mask |= 1 << 1
        if is_order_act and abs(next_pos) > self.risk["max_pos"]:
            mask |= 1 << 2
        if is_order_act and collar_diff > self.risk["max_collar"]:
            mask |= 1 << 3
        if is_order_act and rate_count >= self.risk["max_rate"]:
            mask |= 1 << 4

        tx_order_valid = 1 if (is_order_act and mask == 0) else 0
        tx_cancel_valid = 1 if (is_cancel_act or kill_switch) else 0

        if tx_order_valid and action == ACT_FIRE_IOC:
            self.cur_pos = clamp_s16(next_pos)

        self.rate_window = [tx_order_valid] + self.rate_window[:-1]

        return {
            "ml_score": ml_score,
            "tx_action": action,
            "tx_side": side,
            "tx_price": price,
            "tx_qty": qty,
            "tx_order_valid": tx_order_valid,
            "tx_cancel_valid": tx_cancel_valid,
            "risk_reject_mask": mask,
        }


def generate_vectors(num_ticks: int = 1024) -> list[dict]:
    rng = random.Random(20261215)
    vectors = []
    mid = 1000
    for i in range(num_ticks):
        # Default healthy tick
        mid += rng.choice([-1, 0, 0, 0, 1])
        spread = rng.choice([1, 2, 2, 4])
        bid_px = mid - (spread >> 1)
        ask_px = bid_px + spread
        bid_qty = rng.randint(10, 40)
        ask_qty = rng.randint(10, 40)
        trade_sq = rng.randint(-12, 12)
        order_qty = 10
        kill_sw = 0
        bank_swap = 1 if i == 400 else 0

        # Regime 1: Toxic flow sweep (ticks 150..180)
        if 150 <= i <= 180:
            bid_qty = 5
            ask_qty = 35
            trade_sq = -25

        # Regime 2: Strong bullish alpha burst (ticks 250..290) -> triggers IOC & rate limit
        elif 250 <= i <= 290:
            bid_qty = 45
            ask_qty = 5
            trade_sq = 25
            order_qty = 15

        # Regime 3: Post-swap Bank 1 regime (ticks 410..450)
        elif 410 <= i <= 450:
            bid_qty = 35
            ask_qty = 10
            trade_sq = 20

        # Regime 4: Explicit notional breach (tick 600..605)
        elif 600 <= i <= 605:
            order_qty = 600  # 1000 * 600 = 600,000 > 500,000

        # Regime 5: Explicit price collar breach (tick 650..655)
        elif 650 <= i <= 655:
            bid_px = mid - 60
            ask_px = mid + 60
            order_qty = 5

        # Regime 6: Hardware kill-switch assertion (ticks 750..760)
        elif 750 <= i <= 760:
            kill_sw = 1

        vectors.append(
            {
                "tick": i,
                "bid_px": bid_px,
                "bid_qty": bid_qty,
                "ask_px": ask_px,
                "ask_qty": ask_qty,
                "trade_signed_qty": trade_sq,
                "order_qty_in": order_qty,
                "kill_switch": kill_sw,
                "bank_swap": bank_swap,
            }
        )
    return vectors


def main() -> None:
    root = Path(__file__).resolve().parent.parent
    spec_path = root / "spec" / "nanowire.json"
    sim_dir = root / "sim"
    sim_dir.mkdir(parents=True, exist_ok=True)

    with spec_path.open() as f:
        spec = json.load(f)

    # Emit banks & risk config for C++ Verilator testbench
    banks_path = sim_dir / "banks.csv"
    with banks_path.open("w", newline="") as f:
        w = csv.writer(f)
        r = spec["risk"]
        w.writerow(
            [
                "RISK",
                r["max_notional"],
                r["max_pos"],
                r["max_collar"],
                r["max_rate"],
                r["cancel_thresh"],
                r["fire_thresh"],
            ]
        )
        for b_idx, bank in enumerate(spec["banks"]):
            for t_idx, tree in enumerate(bank):
                w.writerow(
                    [
                        "TREE",
                        b_idx,
                        t_idx,
                        tree["root_feat"],
                        tree["root_thresh"],
                        tree["left_feat"],
                        tree["left_thresh"],
                        tree["right_feat"],
                        tree["right_thresh"],
                        tree["leaves"][0],
                        tree["leaves"][1],
                        tree["leaves"][2],
                        tree["leaves"][3],
                    ]
                )

    model = NanowireGoldenModel(spec)
    vectors = generate_vectors(1024)
    vec_path = sim_dir / "vectors.csv"
    fieldnames = [
        "tick",
        "bid_px",
        "bid_qty",
        "ask_px",
        "ask_qty",
        "trade_signed_qty",
        "order_qty_in",
        "kill_switch",
        "bank_swap",
        "ml_score",
        "tx_action",
        "tx_side",
        "tx_price",
        "tx_qty",
        "tx_order_valid",
        "tx_cancel_valid",
        "risk_reject_mask",
    ]
    with vec_path.open("w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=fieldnames)
        w.writeheader()
        for v in vectors:
            out = model.step(
                v["bid_px"],
                v["bid_qty"],
                v["ask_px"],
                v["ask_qty"],
                v["trade_signed_qty"],
                v["order_qty_in"],
                v["kill_switch"],
                v["bank_swap"],
            )
            w.writerow({**v, **out})

    print(f"Generated {len(vectors)} golden vectors -> {vec_path}")


if __name__ == "__main__":
    main()
