#!/usr/bin/env python3
"""Nanowire Phase-0 Bit-Exact Fixed-Point Market-Making Golden Model & Vector Generator."""

from __future__ import annotations

import csv
import json
import random
from pathlib import Path


def clamp_s16(val: int) -> int:
    if val > 32767:
        return 32767
    if val < -32768:
        return -32768
    return val


def compute_bank_crc16(bank: list[dict]) -> int:
    crc = 0
    for t in bank:
        tree_xor = (
            t["root_thresh"]
            ^ t["left_thresh"]
            ^ t["right_thresh"]
            ^ t["leaves"][0]
            ^ t["leaves"][1]
            ^ t["leaves"][2]
            ^ t["leaves"][3]
        ) & 0xFFFF
        crc ^= tree_xor
    return crc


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


def compute_bank_crc16_v2(bank: list[dict]) -> int:
    crc = 0
    for t in bank:
        x = 0
        for v in t["thresh"]:
            x ^= int(v) & 0xFFFF
        for v in t["leaves"]:
            x ^= int(v) & 0xFFFF
        crc ^= (x & 0xFFFF)
    return crc


def eval_tree_d3(tree: dict, feats: list[int]) -> int:
    tf = tree["feats"]
    tt = tree["thresh"]
    n0 = 1 if feats[tf[0]] <= tt[0] else 2
    n1 = (2 * n0 + 1) if feats[tf[n0]] <= tt[n0] else (2 * n0 + 2)
    leaf_base = (n1 - 3) * 2
    leaf_idx = leaf_base if feats[tf[n1]] <= tt[n1] else (leaf_base + 1)
    return int(tree["leaves"][leaf_idx])


class NanowireGoldenModel:
    def __init__(self, spec: dict) -> None:
        self.risk = spec["risk"]
        self.banks = spec["banks"]
        self.prev_mid_px = 0
        self.ofi_acc = 0
        self.vol_acc = 0
        self.liq_acc = 0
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
        sim_fill: int = 0,
        hw_rollback: int = 0,
        lead_mid_px: int = 0,
        liq_signed_qty: int = 0,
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
        liq_next = self.liq_acc - (self.liq_acc >> 2) + liq_signed_qty
        self.ofi_acc = ofi_next
        self.vol_acc = vol_next
        self.liq_acc = liq_next
        f2_ofi = clamp_s16(ofi_next)
        f3_vol = clamp_s16(vol_next)
        f4_lead_delta = 0 if lead_mid_px == 0 else clamp_s16(lead_mid_px - mid_px)
        f5_liq_impulse = clamp_s16(liq_next)
        feats = [f0_spread, f1_imbalance, f2_ofi, f3_vol, f4_lead_delta, f5_liq_impulse]

        # Stage 3: Twin-Memory Ping-Pong SRAM GBDT (atomic swap + 1-cycle rollback)
        rollback_ev = 1 if hw_rollback else 0
        if rollback_ev or bank_swap:
            self.active_bank ^= 1
        bank_epoch = self.active_bank
        trees = self.banks[self.active_bank]
        ml_score = clamp_s16(sum(eval_tree(t, feats) for t in trees))

        # Stage 4: Two-Sided Inventory-Skewing Quote & Downstream Risk Firewall
        skew_shift = self.risk["skew_shift"]
        inv_skew = self.cur_pos >> skew_shift

        q_bid_px = clamp_s16(bid_px - inv_skew)
        q_ask_px = clamp_s16(ask_px - inv_skew)
        if q_bid_px >= q_ask_px:
            q_bid_px = clamp_s16(q_ask_px - 1)

        toxic_sell = 1 if ml_score <= self.risk["toxic_sell_thresh"] else 0
        toxic_buy = 1 if ml_score >= self.risk["toxic_buy_thresh"] else 0

        bid_notional = q_bid_px * order_qty_in
        ask_notional = q_ask_px * order_qty_in
        bid_pos_exceed = abs(self.cur_pos + order_qty_in) > self.risk["max_pos"]
        ask_pos_exceed = abs(self.cur_pos - order_qty_in) > self.risk["max_pos"]
        bid_collar_exceed = abs(q_bid_px - mid_px) > self.risk["max_collar"]
        ask_collar_exceed = abs(q_ask_px - mid_px) > self.risk["max_collar"]
        rate_count = sum(self.rate_window)

        mask = 0
        if kill_switch:
            mask |= 1 << 0
        if (bid_notional > self.risk["max_notional"]) or (ask_notional > self.risk["max_notional"]):
            mask |= 1 << 1
        if bid_pos_exceed or ask_pos_exceed:
            mask |= 1 << 2
        if bid_collar_exceed or ask_collar_exceed:
            mask |= 1 << 3
        if rate_count >= self.risk["max_rate"]:
            mask |= 1 << 4

        bid_hard_block = (
            kill_switch
            or (bid_notional > self.risk["max_notional"])
            or bid_pos_exceed
            or bid_collar_exceed
            or (rate_count >= self.risk["max_rate"])
        )
        ask_hard_block = (
            kill_switch
            or (ask_notional > self.risk["max_notional"])
            or ask_pos_exceed
            or ask_collar_exceed
            or (rate_count >= self.risk["max_rate"])
        )

        bid_quote_valid = 1 if ((not toxic_sell) and (not bid_hard_block)) else 0
        ask_quote_valid = 1 if ((not toxic_buy) and (not ask_hard_block)) else 0
        cancel_bid = 1 if (toxic_sell or kill_switch) else 0
        cancel_ask = 1 if (toxic_buy or kill_switch) else 0

        if sim_fill == 1 and bid_quote_valid:
            self.cur_pos = clamp_s16(self.cur_pos + order_qty_in)
        elif sim_fill == 2 and ask_quote_valid:
            self.cur_pos = clamp_s16(self.cur_pos - order_qty_in)

        any_quote = 1 if (bid_quote_valid or ask_quote_valid) else 0
        self.rate_window = [any_quote] + self.rate_window[:-1]

        return {
            "ml_score": ml_score,
            "bid_quote_px": q_bid_px,
            "ask_quote_px": q_ask_px,
            "bid_quote_valid": bid_quote_valid,
            "ask_quote_valid": ask_quote_valid,
            "cancel_bid": cancel_bid,
            "cancel_ask": cancel_ask,
            "risk_reject_mask": mask,
            "cur_pos_out": self.cur_pos,
            "bank_epoch": bank_epoch,
            "rollback_ev": rollback_ev,
        }


class NanowireV2GoldenModel:
    """Bit-exact v2 model: 12 features, 16 depth-3 trees, 8 independent Twin-Bank profiles."""

    def __init__(self, spec: dict, num_profiles: int = 8) -> None:
        self.risk = spec["risk"]
        # profiles[profile_id][bank_id] -> 16 depth-3 trees
        self.profiles = spec.get("profiles") or [copy_banks for copy_banks in [spec["banks"]] * num_profiles]
        self.active_bank = [0] * num_profiles
        self.prev_mid_px = 0
        self.prev_spread = 0
        self.prev_lead_px = 0
        self.ofi_acc = 0
        self.vol_acc = 0
        self.liq_acc = 0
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
        sim_fill: int = 0,
        hw_rollback: int = 0,
        lead_mid_px: int = 0,
        liq_signed_qty: int = 0,
        profile_id: int = 0,
    ) -> dict:
        pid = profile_id & 7
        mid_px = clamp_s16((bid_px + ask_px) >> 1)
        mid_mom = clamp_s16(mid_px - self.prev_mid_px)
        mid_delta = abs(mid_px - self.prev_mid_px)
        self.prev_mid_px = mid_px

        f0 = clamp_s16(ask_px - bid_px)
        f7 = clamp_s16(f0 - self.prev_spread)
        self.prev_spread = f0

        f1 = clamp_s16(bid_qty - ask_qty)
        ofi_next = self.ofi_acc - (self.ofi_acc >> 2) + trade_signed_qty
        vol_next = self.vol_acc - (self.vol_acc >> 2) + mid_delta
        liq_next = self.liq_acc - (self.liq_acc >> 2) + liq_signed_qty
        self.ofi_acc = ofi_next
        self.vol_acc = vol_next
        self.liq_acc = liq_next

        f4 = 0 if lead_mid_px == 0 else clamp_s16(lead_mid_px - mid_px)
        f10 = 0 if (lead_mid_px == 0 or self.prev_lead_px == 0) else clamp_s16(lead_mid_px - self.prev_lead_px)
        if lead_mid_px != 0:
            self.prev_lead_px = lead_mid_px

        feats = [
            f0,
            f1,
            clamp_s16(ofi_next),
            clamp_s16(vol_next),
            f4,
            clamp_s16(liq_next),
            mid_mom,
            f7,
            clamp_s16(bid_qty + ask_qty),
            clamp_s16(trade_signed_qty),
            f10,
            clamp_s16(self.cur_pos),
        ]

        bank_epoch = 0
        rollback_ev = 0
        if hw_rollback:
            self.active_bank[pid] ^= 1
            rollback_ev = 1
        elif bank_swap:
            self.active_bank[pid] ^= 1
            bank_epoch = 1

        ml_score = sum(eval_tree_d3(t, feats) for t in self.profiles[pid][self.active_bank[pid]])

        skew = self.cur_pos >> int(self.risk["skew_shift"])
        q_bid_px = clamp_s16(bid_px - skew)
        q_ask_px = clamp_s16(ask_px - skew)

        toxic_sell = ml_score <= int(self.risk["toxic_sell_thresh"])
        toxic_buy = ml_score >= int(self.risk["toxic_buy_thresh"])

        bid_notional = q_bid_px * order_qty_in
        ask_notional = q_ask_px * order_qty_in
        max_notional = int(self.risk["max_notional"])
        max_pos = int(self.risk["max_pos"])
        max_collar = int(self.risk["max_collar"])
        max_rate = int(self.risk["max_rate"])

        bid_notional_ex = bid_notional > max_notional
        ask_notional_ex = ask_notional > max_notional
        bid_pos_ex = abs(self.cur_pos + order_qty_in) > max_pos
        ask_pos_ex = abs(self.cur_pos - order_qty_in) > max_pos
        bid_collar_ex = abs(q_bid_px - mid_px) > max_collar
        ask_collar_ex = abs(q_ask_px - mid_px) > max_collar
        rate_ex = sum(self.rate_window) >= max_rate

        bid_hard_block = bool(kill_switch or bid_notional_ex or bid_pos_ex or bid_collar_ex or rate_ex)
        ask_hard_block = bool(kill_switch or ask_notional_ex or ask_pos_ex or ask_collar_ex or rate_ex)

        bid_quote_valid = 1 if ((not toxic_sell) and (not bid_hard_block)) else 0
        ask_quote_valid = 1 if ((not toxic_buy) and (not ask_hard_block)) else 0
        cancel_bid = 1 if (toxic_sell or kill_switch) else 0
        cancel_ask = 1 if (toxic_buy or kill_switch) else 0

        if sim_fill == 1 and bid_quote_valid:
            self.cur_pos = clamp_s16(self.cur_pos + order_qty_in)
        elif sim_fill == 2 and ask_quote_valid:
            self.cur_pos = clamp_s16(self.cur_pos - order_qty_in)

        any_quote = 1 if (bid_quote_valid or ask_quote_valid) else 0
        self.rate_window = [any_quote] + self.rate_window[:-1]

        return {
            "ml_score": ml_score,
            "bid_quote_px": q_bid_px,
            "ask_quote_px": q_ask_px,
            "bid_quote_valid": bid_quote_valid,
            "ask_quote_valid": ask_quote_valid,
            "cancel_bid": cancel_bid,
            "cancel_ask": cancel_ask,
            "cur_pos_out": self.cur_pos,
            "bank_epoch": bank_epoch,
            "rollback_ev": rollback_ev,
        }


def generate_vectors(num_ticks: int = 1024) -> list[dict]:
    rng = random.Random(20261215)
    vectors = []
    mid = 1000
    for i in range(num_ticks):
        mid += rng.choice([-1, 0, 0, 0, 1])
        spread = rng.choice([2, 2, 4, 4])
        bid_px = mid - (spread >> 1)
        ask_px = bid_px + spread
        bid_qty = rng.randint(10, 40)
        ask_qty = rng.randint(10, 40)
        trade_sq = rng.randint(-10, 10)
        order_qty = 10
        kill_sw = 0
        bank_swap = 1 if i == 400 else 0
        hw_rollback = 1 if i == 750 else 0
        sim_fill = 0
        lead_mid_px = mid
        liq_sq = 0

        if 40 <= i <= 65 and (i % 2 == 0):
            sim_fill = 1
        elif 150 <= i <= 180:
            bid_qty = 5
            ask_qty = 35
            trade_sq = -25
            lead_mid_px = mid - 6
            liq_sq = -40
        elif 250 <= i <= 290:
            bid_qty = 45
            ask_qty = 5
            trade_sq = 25
            lead_mid_px = mid + 6
            liq_sq = 40
        elif 310 <= i <= 335 and (i % 2 == 0):
            sim_fill = 2
        elif 410 <= i <= 450:
            bid_qty = 35
            ask_qty = 10
            trade_sq = 20
            lead_mid_px = mid + 5
            liq_sq = 30
        elif 600 <= i <= 605:
            order_qty = 600
        elif 650 <= i <= 655:
            bid_px = mid - 60
            ask_px = mid + 60
            order_qty = 5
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
                "sim_fill": sim_fill,
                "hw_rollback": hw_rollback,
                "lead_mid_px": lead_mid_px,
                "liq_signed_qty": liq_sq,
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
                r["skew_shift"],
                r["toxic_sell_thresh"],
                r["toxic_buy_thresh"],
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
            w.writerow(["BANK_CRC", b_idx, compute_bank_crc16(bank)])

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
        "sim_fill",
        "hw_rollback",
        "lead_mid_px",
        "liq_signed_qty",
        "ml_score",
        "bid_quote_px",
        "ask_quote_px",
        "bid_quote_valid",
        "ask_quote_valid",
        "cancel_bid",
        "cancel_ask",
        "risk_reject_mask",
        "cur_pos_out",
        "bank_epoch",
        "rollback_ev",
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
                v["sim_fill"],
                v["hw_rollback"],
                v["lead_mid_px"],
                v["liq_signed_qty"],
            )
            w.writerow({**v, **out})

    print(f"Generated {len(vectors)} golden vectors -> {vec_path}")


if __name__ == "__main__":
    main()
