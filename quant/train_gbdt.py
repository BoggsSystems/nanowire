#!/usr/bin/env python3
"""Nanowire Quant Training Bridge: Train 6-Feature LightGBM & Export Bank 1 to spec/nanowire.json."""

from __future__ import annotations

import argparse
import csv
import gzip
import json
import math
import zlib
from pathlib import Path

import lightgbm as lgb
import numpy as np


FEAT_NAMES = ["f0_spread", "f1_imbalance", "f2_ofi", "f3_vol", "f4_lead_delta", "f5_liq_impulse"]
FEAT_NAMES_V2 = FEAT_NAMES + [
    "f6_mid_momentum",
    "f7_spread_delta",
    "f8_depth_total",
    "f9_trade_pressure",
    "f10_lead_accel",
    "f11_pos_skew",
]


def clamp_s16(val: int) -> int:
    return max(-32768, min(32767, int(val)))


def load_csv_stream(csv_path: Path):
    bid_px, bid_qty, ask_px, ask_qty, trade_sq, lead_mid, liq_sq = [], [], [], [], [], [], []
    opener = gzip.open if str(csv_path).endswith(".gz") else open
    with opener(csv_path, "rt", encoding="utf-8") as f:
        r = csv.DictReader(f)
        try:
            for row in r:
                b = int(row["bid_px"])
                a = int(row["ask_px"])
                if b <= 0 or a <= b:
                    continue
                bid_px.append(b)
                bid_qty.append(int(row["bid_qty"]))
                ask_px.append(a)
                ask_qty.append(int(row["ask_qty"]))
                trade_sq.append(int(row["trade_signed_qty"]))
                lead_mid.append(int(row.get("lead_mid_px", 0)))
                liq_sq.append(int(row.get("liq_signed_qty", 0)))
        except (EOFError, OSError, zlib.error, ValueError, KeyError):
            pass
    bp = np.array(bid_px, dtype=np.int32)
    bq = np.array(bid_qty, dtype=np.int32)
    ap = np.array(ask_px, dtype=np.int32)
    aq = np.array(ask_qty, dtype=np.int32)
    tsq = np.array(trade_sq, dtype=np.int32)
    lm = np.array(lead_mid, dtype=np.int32)
    lq = np.array(liq_sq, dtype=np.int32)
    mid = (bp + ap) >> 1
    return bp, bq, ap, aq, tsq, lm, lq, mid


def generate_microstructure_stream(n_ticks: int = 20000, seed: int = 42):
    rng = np.random.default_rng(seed)
    mid = np.zeros(n_ticks, dtype=np.int32)
    bid_px = np.zeros(n_ticks, dtype=np.int32)
    ask_px = np.zeros(n_ticks, dtype=np.int32)
    bid_qty = np.zeros(n_ticks, dtype=np.int32)
    ask_qty = np.zeros(n_ticks, dtype=np.int32)
    trade_sq = np.zeros(n_ticks, dtype=np.int32)
    lead_mid = np.zeros(n_ticks, dtype=np.int32)
    liq_sq = np.zeros(n_ticks, dtype=np.int32)

    cur_mid = 10000
    regime = 0
    regime_left = 0

    for i in range(n_ticks):
        if regime_left <= 0:
            r = rng.random()
            if r < 0.08:
                regime = 1
                regime_left = int(rng.integers(8, 22))
            elif r < 0.16:
                regime = -1
                regime_left = int(rng.integers(8, 22))
            else:
                regime = 0
                regime_left = int(rng.integers(25, 80))
        regime_left -= 1

        if regime == 1:
            cur_mid += int(rng.choice([0, 1, 1, 2]))
            bq = int(rng.integers(28, 55))
            aq = int(rng.integers(3, 14))
            tsq = int(rng.integers(12, 32))
            spread = int(rng.choice([2, 4]))
            lm = cur_mid + int(rng.integers(3, 8))
            lq = int(rng.integers(10, 45))
        elif regime == -1:
            cur_mid += int(rng.choice([0, -1, -1, -2]))
            bq = int(rng.integers(3, 14))
            aq = int(rng.integers(28, 55))
            tsq = int(rng.integers(-32, -12))
            spread = int(rng.choice([2, 4]))
            lm = cur_mid - int(rng.integers(3, 8))
            lq = int(rng.integers(-45, -10))
        else:
            cur_mid += int(rng.choice([-1, 0, 0, 0, 0, 1]))
            bq = int(rng.integers(12, 36))
            aq = int(rng.integers(12, 36))
            tsq = int(rng.integers(-8, 9))
            spread = int(rng.choice([2, 2, 4]))
            lm = cur_mid + int(rng.choice([-1, 0, 0, 1]))
            lq = 0

        mid[i] = cur_mid
        bid_px[i] = cur_mid - (spread >> 1)
        ask_px[i] = bid_px[i] + spread
        bid_qty[i] = bq
        ask_qty[i] = aq
        trade_sq[i] = tsq
        lead_mid[i] = lm
        liq_sq[i] = lq

    return bid_px, bid_qty, ask_px, ask_qty, trade_sq, lead_mid, liq_sq, mid


def extract_hw_features(bid_px, bid_qty, ask_px, ask_qty, trade_sq, lead_mid, liq_sq):
    n = len(bid_px)
    X = np.zeros((n, 6), dtype=np.int32)
    prev_mid = 0
    ofi_acc = 0
    vol_acc = 0
    liq_acc = 0
    for i in range(n):
        mid_px = (int(bid_px[i]) + int(ask_px[i])) >> 1
        mid_delta = abs(mid_px - prev_mid)
        prev_mid = mid_px

        f0 = clamp_s16(int(ask_px[i]) - int(bid_px[i]))
        f1 = clamp_s16(int(bid_qty[i]) - int(ask_qty[i]))
        ofi_next = ofi_acc - (ofi_acc >> 2) + int(trade_sq[i])
        vol_next = vol_acc - (vol_acc >> 2) + mid_delta
        liq_next = liq_acc - (liq_acc >> 2) + int(liq_sq[i])
        ofi_acc = ofi_next
        vol_acc = vol_next
        liq_acc = liq_next

        lm = int(lead_mid[i])
        f4 = 0 if lm == 0 else clamp_s16(lm - mid_px)

        X[i, 0] = f0
        X[i, 1] = f1
        X[i, 2] = clamp_s16(ofi_next)
        X[i, 3] = clamp_s16(vol_next)
        X[i, 4] = f4
        X[i, 5] = clamp_s16(liq_next)
    return X


def extract_hw_features_v2(bid_px, bid_qty, ask_px, ask_qty, trade_sq, lead_mid, liq_sq):
    """Bit-exact 12-feature hardware extractor for Nanowire™ v2."""
    n = len(bid_px)
    X = np.zeros((n, 12), dtype=np.int32)
    prev_mid = 0
    prev_spread = 0
    prev_lead = 0
    ofi_acc = 0
    vol_acc = 0
    liq_acc = 0
    for i in range(n):
        bpx = int(bid_px[i])
        apx = int(ask_px[i])
        bqty = int(bid_qty[i])
        aqty = int(ask_qty[i])
        tsq = int(trade_sq[i])
        lm = int(lead_mid[i])
        lq = int(liq_sq[i])

        mid_px = (bpx + apx) >> 1
        mid_mom = clamp_s16(mid_px - prev_mid)
        mid_delta = abs(mid_px - prev_mid)
        prev_mid = mid_px

        f0 = clamp_s16(apx - bpx)
        f7 = clamp_s16(f0 - prev_spread)
        prev_spread = f0

        f1 = clamp_s16(bqty - aqty)
        ofi_next = ofi_acc - (ofi_acc >> 2) + tsq
        vol_next = vol_acc - (vol_acc >> 2) + mid_delta
        liq_next = liq_acc - (liq_acc >> 2) + lq
        ofi_acc = ofi_next
        vol_acc = vol_next
        liq_acc = liq_next

        f4 = 0 if lm == 0 else clamp_s16(lm - mid_px)
        f10 = 0 if (lm == 0 or prev_lead == 0) else clamp_s16(lm - prev_lead)
        if lm != 0:
            prev_lead = lm

        X[i, 0] = f0
        X[i, 1] = f1
        X[i, 2] = clamp_s16(ofi_next)
        X[i, 3] = clamp_s16(vol_next)
        X[i, 4] = f4
        X[i, 5] = clamp_s16(liq_next)
        X[i, 6] = mid_mom
        X[i, 7] = f7
        X[i, 8] = clamp_s16(bqty + aqty)
        X[i, 9] = clamp_s16(tsq)
        X[i, 10] = f10
        X[i, 11] = 0
    return X


def lgb_node_to_hw_tree_d3(tree_structure: dict, scale: float) -> dict:
    """Convert a LightGBM depth<=3 tree dict into 7-split / 8-leaf hardware v2 tree."""
    def q_leaf(v: float) -> int:
        return clamp_s16(round(v * scale))

    feats = [0] * 7
    thresh = [0] * 7
    leaves = [0] * 8

    def fill(node: dict, node_idx: int, leaf_start: int, leaf_count: int) -> None:
        if "leaf_value" in node or node_idx >= 7:
            val = node.get("leaf_value", 0.0)
            if "leaf_value" not in node:
                # Collapse deeper subtrees if any by averaging children
                def mean_leaf(n: dict) -> float:
                    if "leaf_value" in n:
                        return float(n["leaf_value"])
                    return 0.5 * (mean_leaf(n["left_child"]) + mean_leaf(n["right_child"]))
                val = mean_leaf(node)
            qv = q_leaf(float(val))
            for k in range(leaf_start, leaf_start + leaf_count):
                leaves[k] = qv
            return

        feats[node_idx] = int(node["split_feature"])
        thresh[node_idx] = clamp_s16(math.floor(float(node["threshold"])))
        half = leaf_count // 2
        fill(node["left_child"], 2 * node_idx + 1, leaf_start, half)
        fill(node["right_child"], 2 * node_idx + 2, leaf_start + half, half)

    fill(tree_structure, 0, 0, 8)
    return {"feats": feats, "thresh": thresh, "leaves": leaves}


def lgb_node_to_hw_tree(tree_structure: dict, scale: float) -> dict:
    """Convert a LightGBM depth<=2 tree dict into fixed 4-leaf hardware gbdt_tree_t."""
    def is_leaf(n: dict) -> bool:
        return "leaf_value" in n

    def q_leaf(v: float) -> int:
        return clamp_s16(round(v * scale))

    root = tree_structure
    if is_leaf(root):
        lv = q_leaf(root["leaf_value"])
        return {
            "root_feat": 0, "root_thresh": 0,
            "left_feat": 0, "left_thresh": 0,
            "right_feat": 0, "right_thresh": 0,
            "leaves": [lv, lv, lv, lv],
        }

    rf = int(root["split_feature"])
    rt = clamp_s16(math.floor(float(root["threshold"])))
    left = root["left_child"]
    right = root["right_child"]

    if is_leaf(left):
        lv = q_leaf(left["leaf_value"])
        lf, lt, l0, l1 = 0, 0, lv, lv
    else:
        lf = int(left["split_feature"])
        lt = clamp_s16(math.floor(float(left["threshold"])))
        l0 = q_leaf(left["left_child"]["leaf_value"])
        l1 = q_leaf(left["right_child"]["leaf_value"])

    if is_leaf(right):
        rv = q_leaf(right["leaf_value"])
        rf2, rt2, l2, l3 = 0, 0, rv, rv
    else:
        rf2 = int(right["split_feature"])
        rt2 = clamp_s16(math.floor(float(right["threshold"])))
        l2 = q_leaf(right["left_child"]["leaf_value"])
        l3 = q_leaf(right["right_child"]["leaf_value"])

    return {
        "root_feat": rf,
        "root_thresh": rt,
        "left_feat": lf,
        "left_thresh": lt,
        "right_feat": rf2,
        "right_thresh": rt2,
        "leaves": [l0, l1, l2, l3],
    }


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--input", default=None, help="Optional .csv or .csv.gz L2 stream")
    parser.add_argument("--ticks", type=int, default=20000)
    parser.add_argument("--horizon", type=int, default=5)
    parser.add_argument("--max-rows", type=int, default=0, help="Optional cap on rows loaded from input CSV (0 = all)")
    args = parser.parse_args()

    if args.input:
        bid_px, bid_qty, ask_px, ask_qty, trade_sq, lead_mid, liq_sq, mid = load_csv_stream(Path(args.input))
        if args.max_rows > 0 and len(bid_px) > args.max_rows:
            bid_px = bid_px[:args.max_rows]
            bid_qty = bid_qty[:args.max_rows]
            ask_px = ask_px[:args.max_rows]
            ask_qty = ask_qty[:args.max_rows]
            trade_sq = trade_sq[:args.max_rows]
            lead_mid = lead_mid[:args.max_rows]
            liq_sq = liq_sq[:args.max_rows]
            mid = mid[:args.max_rows]
        src_label = f"Live CSV ({args.input})"
        split = int(len(bid_px) * 0.6)
    else:
        bid_px, bid_qty, ask_px, ask_qty, trade_sq, lead_mid, liq_sq, mid = generate_microstructure_stream(args.ticks, seed=42)
        src_label = "Synthetic Multi-Venue + Liquidations"
        split = int(len(bid_px) * 0.7)

    n_total = len(bid_px)
    X = extract_hw_features(bid_px, bid_qty, ask_px, ask_qty, trade_sq, lead_mid, liq_sq)

    y = np.zeros(n_total, dtype=np.float32)
    y[:-args.horizon] = mid[args.horizon:] - mid[:-args.horizon]

    X_train, y_train = X[:split], y[:split]
    X_test, y_test = X[split:-args.horizon], y[split:-args.horizon]

    if args.input and len(y_train) > 0:
        dead_zone = min(2.0, max(1.0, float(np.percentile(np.abs(y_train), 70))))
        y_fit = np.where(np.abs(y_train) < dead_zone, 0.0, y_train)
        sample_weight = np.where(np.abs(y_train) >= dead_zone, 4.0, 1.0)
    else:
        y_fit = y_train
        sample_weight = None

    min_samples = max(10, min(50, len(X_train) // 25))
    model = lgb.LGBMRegressor(
        n_estimators=4,
        max_depth=2,
        num_leaves=4,
        learning_rate=0.35,
        min_child_samples=min_samples,
        subsample=1.0,
        random_state=42,
        verbose=-1,
    )
    model.fit(X_train, y_fit, sample_weight=sample_weight)

    train_preds = model.predict(X_train)
    preds = model.predict(X_test)
    if np.std(preds) > 1e-9 and np.std(y_test) > 1e-9:
        corr = float(np.corrcoef(preds, y_test)[0, 1])
    else:
        corr = 0.0

    spec_path = Path(__file__).resolve().parent.parent / "spec" / "nanowire.json"
    with spec_path.open() as f:
        spec = json.load(f)
    toxic_sell = int(spec["risk"]["toxic_sell_thresh"])
    toxic_buy = int(spec["risk"]["toxic_buy_thresh"])

    p95 = float(np.percentile(np.abs(train_preds), 95))
    if args.input and p95 > 1e-4:
        scale = min(64.0, max(4.0, 18.0 / p95))
    else:
        scale = 12.0

    dump = model.booster_.dump_model()

    def _raw_leaf_vals(node: dict) -> list[float]:
        if "leaf_value" in node:
            return [float(node["leaf_value"])]
        return _raw_leaf_vals(node["left_child"]) + _raw_leaf_vals(node["right_child"])

    raw_min = sum(min(_raw_leaf_vals(t["tree_structure"])) for t in dump["tree_info"])
    raw_max = sum(max(_raw_leaf_vals(t["tree_structure"])) for t in dump["tree_info"])

    hw_trees = [lgb_node_to_hw_tree(t["tree_structure"], scale) for t in dump["tree_info"]]
    min_sum = sum(min(t["leaves"]) for t in hw_trees)
    max_sum = sum(max(t["leaves"]) for t in hw_trees)

    if min_sum > toxic_sell or max_sum < toxic_buy:
        needed_scales = [scale]
        if min_sum > toxic_sell and raw_min < -1e-9:
            needed_scales.append((toxic_sell * 1.4) / raw_min)
        if max_sum < toxic_buy and raw_max > 1e-9:
            needed_scales.append((toxic_buy * 1.4) / raw_max)
        scale = min(4096.0, max(needed_scales))
        hw_trees = [lgb_node_to_hw_tree(t["tree_structure"], scale) for t in dump["tree_info"]]
        min_sum = sum(min(t["leaves"]) for t in hw_trees)
        max_sum = sum(max(t["leaves"]) for t in hw_trees)

    importances = dict(zip(FEAT_NAMES, model.feature_importances_.tolist()))

    spec["banks"][1] = hw_trees
    with spec_path.open("w") as f:
        json.dump(spec, f, indent=2)
        f.write("\n")

    print("==========================================================")
    print("  NANOWIRE QUANT BRIDGE (6-Feat LightGBM -> Bank 1)")
    print("==========================================================")
    print(f"  Data Source        : {src_label}")
    print(f"  Training Ticks     : {split} | Test Ticks: {len(X_test)}")
    print(f"  Out-of-Sample Corr : {corr:.4f} (forward {args.horizon}-tick move)")
    print(f"  Feature Splits     : {importances}")
    print(f"  Exported Bank 1    : 4 depth-2 quantized trees (scale={scale:.2f})")
    print(f"  Reachable Score    : [{min_sum}, {max_sum}] vs Thresholds [{toxic_sell}, {toxic_buy}]")
    print("==========================================================")


if __name__ == "__main__":
    main()
