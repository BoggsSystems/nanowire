#!/usr/bin/env python3
"""Offline Model Capacity Ablation on 15M Real Multi-Venue Ticks (Gate 0A).

Compares:
  1. 4 x Depth-2 GBDT (baseline Bank 1 hardware)
  2. 16 x Depth-3 GBDT
  3. 16 x Depth-3 GBDT + Linear (Ridge) layer

Evaluated strictly out-of-sample (last 40% chronological split) at fixed
train-calibrated fill-retention targets (80%, 65%, 35%).
"""

from __future__ import annotations

import sys
import time
from pathlib import Path

import lightgbm as lgb
import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))
from train_gbdt import extract_hw_features, load_csv_stream  # noqa: E402

try:
    from sklearn.linear_model import Ridge
except ImportError:  # pragma: no cover
    Ridge = None


PAIRS = ["BTC_USD", "ETH_USD", "SOL_USD", "XRP_USD", "LINK_USD"]
DATA_DIR = Path(__file__).resolve().parent.parent / "data" / "eu_24h"
HORIZON = 5
RETENTION_TARGETS = [0.80, 0.65, 0.35]


def fit_ridge_std(X_tr: np.ndarray, y_tr: np.ndarray, sw: np.ndarray, X_te: np.ndarray, alpha: float = 10.0):
    mu = X_tr.mean(axis=0)
    sd = np.maximum(X_tr.std(axis=0), 1e-6)
    X_tr_s = (X_tr - mu) / sd
    X_te_s = (X_te - mu) / sd
    if Ridge is not None:
        m = Ridge(alpha=alpha)
        m.fit(X_tr_s, y_tr, sample_weight=sw)
        return m.predict(X_tr_s), m.predict(X_te_s)
    # Pure-NumPy weighted Ridge fallback
    W = sw[:, None]
    Xw = X_tr_s * np.sqrt(W)
    yw = y_tr * np.sqrt(sw)
    A = Xw.T @ Xw + alpha * np.eye(X_tr_s.shape[1])
    beta = np.linalg.solve(A, Xw.T @ yw)
    bias = np.average(y_tr - X_tr_s @ beta, weights=sw)
    return X_tr_s @ beta + bias, X_te_s @ beta + bias


def eval_markout_bps(
    bid_px: np.ndarray,
    ask_px: np.ndarray,
    mid: np.ndarray,
    pred_tr: np.ndarray,
    pred_te: np.ndarray,
    y_te: np.ndarray,
    split: int,
):
    """Vectorized resting-quote adverse-selection markout in bps on OOS."""
    bp_te = bid_px[split:-HORIZON].astype(np.float64)
    ap_te = ask_px[split:-HORIZON].astype(np.float64)
    m_te = np.maximum(mid[split:-HORIZON].astype(np.float64), 1.0)
    bp_next = bid_px[split + 1 : -HORIZON + 1].astype(np.float64)
    ap_next = ask_px[split + 1 : -HORIZON + 1].astype(np.float64)
    m_next = mid[split + 1 : -HORIZON + 1].astype(np.float64)

    # Resting quote at current top-of-book gets crossed on next tick
    bid_fill = (ap_next <= bp_te) | ((m_next - m_te) <= -1.0)
    ask_fill = (bp_next >= ap_te) | ((m_next - m_te) >= 1.0)

    half_spread_bps = 0.5 * (ap_te - bp_te) / m_te * 10000.0
    y_bps = y_te / m_te * 10000.0

    # Markout for bid fill = half_spread + forward_mid_move; for ask fill = half_spread - forward_mid_move
    bid_mo = half_spread_bps + y_bps
    ask_mo = half_spread_bps - y_bps

    naive_vals = np.concatenate([bid_mo[bid_fill], ask_mo[ask_fill]])
    naive_bps = float(naive_vals.mean()) if len(naive_vals) else 0.0
    total_fills = len(naive_vals)

    # Calibrate threshold purely on train-set |pred| quantiles to hit target fill retention
    abs_tr = np.abs(pred_tr)
    res = {}
    for target_ret in RETENTION_TARGETS:
        # Pulling top (1 - target_ret) highest-|pred| directional quotes
        q = np.quantile(abs_tr, target_ret)
        if q <= 0:
            q = 1e-9
        keep_bid = bid_fill & (pred_te >= -q)
        keep_ask = ask_fill & (pred_te <= q)
        kept = np.concatenate([bid_mo[keep_bid], ask_mo[keep_ask]])
        ret_actual = (len(kept) / total_fills * 100.0) if total_fills else 0.0
        mo_bps = float(kept.mean()) if len(kept) else 0.0
        res[target_ret] = (ret_actual, mo_bps)
    return naive_bps, total_fills, res


def run_pair(pair: str):
    path = DATA_DIR / f"{pair}.csv.gz"
    t0 = time.time()
    bp, bq, ap, aq, tsq, lm, lq, mid = load_csv_stream(path)
    X_all = extract_hw_features(bp, bq, ap, aq, tsq, lm, lq)
    y_all = (mid[HORIZON:] - mid[:-HORIZON]).astype(np.float64)
    X = X_all[:-HORIZON].astype(np.float32)

    n = len(y_all)
    split = int(n * 0.60)
    X_tr, X_te = X[:split], X[split:]
    y_tr, y_te = y_all[:split], y_all[split:]

    # Dead-zone + 4x tail weighting (matches train_gbdt.py)
    abs_y = np.abs(y_tr)
    sw = np.where(abs_y == 0, 0.25, 1.0)
    if np.any(abs_y > 0):
        tail = np.percentile(abs_y[abs_y > 0], 90)
        sw = np.where(abs_y >= tail, 4.0, sw)

    models = {}
    m_4d2 = lgb.LGBMRegressor(
        n_estimators=4, max_depth=2, num_leaves=4, learning_rate=0.25, random_state=42, verbose=-1
    )
    m_4d2.fit(X_tr, y_tr, sample_weight=sw)
    models["4xd2"] = (m_4d2.predict(X_tr), m_4d2.predict(X_te))

    m_16d3 = lgb.LGBMRegressor(
        n_estimators=16, max_depth=3, num_leaves=8, learning_rate=0.15, random_state=42, verbose=-1
    )
    m_16d3.fit(X_tr, y_tr, sample_weight=sw)
    models["16xd3"] = (m_16d3.predict(X_tr), m_16d3.predict(X_te))

    lin_tr, lin_te = fit_ridge_std(X_tr.astype(np.float64), y_tr, sw, X_te.astype(np.float64))
    m_res = lgb.LGBMRegressor(
        n_estimators=16, max_depth=3, num_leaves=8, learning_rate=0.15, random_state=42, verbose=-1
    )
    m_res.fit(X_tr, y_tr - lin_tr, sample_weight=sw)
    models["16xd3+Lin"] = (lin_tr + m_res.predict(X_tr), lin_te + m_res.predict(X_te))

    print(f"\n=== {pair} | total={n+HORIZON:,} | OOS={len(y_te):,} ({time.time()-t0:.1f}s) ===")
    naive_bps = 0.0
    for name, (p_tr, p_te) in models.items():
        corr = float(np.corrcoef(p_te, y_te)[0, 1]) if np.std(p_te) > 1e-9 else 0.0
        naive_bps, tot_fills, res = eval_markout_bps(bp, ap, mid, p_tr, p_te, y_te, split)
        r80, m80 = res[0.80]
        r65, m65 = res[0.65]
        r35, m35 = res[0.35]
        print(
            f"  {name:10s} | Corr={corr:+.4f} | Naive={naive_bps:+.2f} bps (n={tot_fills:,}) | "
            f"@80%({r80:4.1f}%): {m80:+.2f} bps | @65%({r65:4.1f}%): {m65:+.2f} bps | @35%({r35:4.1f}%): {m35:+.2f} bps"
        )


def main():
    for p in PAIRS:
        run_pair(p)


if __name__ == "__main__":
    main()
