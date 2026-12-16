#!/usr/bin/env python3
"""Dual-Venue Live L2 + Cross-Venue Lead-Lag Recorder (Kraken BTC/USD + Coinbase BTC-USD)."""

from __future__ import annotations

import argparse
import asyncio
import csv
import json
import ssl
import time
from pathlib import Path

import websockets

try:
    import certifi
except ImportError:
    certifi = None


def clamp_s16(val: int) -> int:
    return max(-32768, min(32767, int(val)))


def apply_levels(book_side: dict[float, float], levels: list[dict]) -> None:
    for lvl in levels:
        px = float(lvl["price"])
        qty = float(lvl["qty"])
        if qty <= 0.0:
            book_side.pop(px, None)
        else:
            book_side[px] = qty


async def coinbase_lead_feed(
    state: dict,
    ssl_ctx: ssl.SSLContext,
    duration: int,
    t_start: float,
) -> None:
    url = "wss://ws-feed.exchange.coinbase.com"
    try:
        async with websockets.connect(url, ssl=ssl_ctx, ping_interval=20, ping_timeout=20) as ws:
            await ws.send(json.dumps({
                "type": "subscribe",
                "product_ids": ["BTC-USD"],
                "channels": ["ticker"],
            }))
            while not state["stop"] and (time.monotonic() - t_start) < duration:
                try:
                    raw = await asyncio.wait_for(ws.recv(), timeout=2.0)
                except asyncio.TimeoutError:
                    continue
                msg = json.loads(raw)
                if msg.get("type") == "ticker" and "best_bid" in msg and "best_ask" in msg:
                    cb_bid = float(msg["best_bid"])
                    cb_ask = float(msg["best_ask"])
                    if cb_bid > 0 and cb_ask > 0:
                        state["lead_mid_usd"] = 0.5 * (cb_bid + cb_ask)
    except Exception as exc:
        print(f"[Coinbase lead warning] {exc}")


async def record_dual_venue(duration: int, max_ticks: int, out_path: Path) -> None:
    out_path.parent.mkdir(parents=True, exist_ok=True)
    ssl_ctx = ssl.create_default_context(cafile=certifi.where()) if certifi else ssl.create_default_context()

    state: dict = {
        "lead_mid_usd": None,
        "stop": False,
    }
    bids: dict[float, float] = {}
    asks: dict[float, float] = {}
    ref_mid_usd: float | None = None
    tick = 0
    t_start = time.monotonic()

    print(f"Connecting dual-venue feeds: Kraken BTC/USD + Coinbase BTC-USD (duration={duration}s, max_ticks={max_ticks})...")

    cb_task = asyncio.create_task(coinbase_lead_feed(state, ssl_ctx, duration, t_start))

    try:
        with out_path.open("w", newline="") as f:
            w = csv.writer(f)
            w.writerow([
                "tick", "ts_ms", "bid_px_usd", "ask_px_usd", "lead_mid_usd",
                "bid_px", "bid_qty", "ask_px", "ask_qty", "trade_signed_qty", "lead_mid_px",
            ])

            url = "wss://ws.kraken.com/v2"
            async with websockets.connect(url, ssl=ssl_ctx, ping_interval=20, ping_timeout=20) as ws:
                await ws.send(json.dumps({
                    "method": "subscribe",
                    "params": {"channel": "book", "symbol": ["BTC/USD"], "depth": 10},
                }))
                await ws.send(json.dumps({
                    "method": "subscribe",
                    "params": {"channel": "trade", "symbol": ["BTC/USD"]},
                }))

                while tick < max_ticks and (time.monotonic() - t_start) < duration:
                    remaining = max(0.5, duration - (time.monotonic() - t_start))
                    try:
                        raw = await asyncio.wait_for(ws.recv(), timeout=remaining)
                    except asyncio.TimeoutError:
                        break

                    msg = json.loads(raw)
                    ch = msg.get("channel")
                    if ch == "book" and "data" in msg:
                        for d in msg["data"]:
                            apply_levels(bids, d.get("bids", []))
                            apply_levels(asks, d.get("asks", []))

                        if bids and asks:
                            best_bid = max(bids)
                            best_ask = min(asks)
                            if best_bid < best_ask:
                                if ref_mid_usd is None:
                                    ref_mid_usd = 0.5 * (best_bid + best_ask)
                                    print(f"Locked reference mid: ${ref_mid_usd:,.2f} (1 tick = $0.10)")

                                b_px = clamp_s16(10000 + round((best_bid - ref_mid_usd) * 10.0))
                                a_px = clamp_s16(10000 + round((best_ask - ref_mid_usd) * 10.0))
                                b_qty = clamp_s16(max(1, round(bids[best_bid] * 1000.0)))
                                a_qty = clamp_s16(max(1, round(asks[best_ask] * 1000.0)))

                                lead_usd = state["lead_mid_usd"]
                                lead_px = 0 if lead_usd is None else clamp_s16(10000 + round((lead_usd - ref_mid_usd) * 10.0))
                                lead_usd_str = f"{lead_usd:.2f}" if lead_usd is not None else "0.00"
                                ts_ms = int(time.time() * 1000)

                                w.writerow([
                                    tick, ts_ms, f"{best_bid:.2f}", f"{best_ask:.2f}", lead_usd_str,
                                    b_px, b_qty, a_px, a_qty, 0, lead_px,
                                ])
                                tick += 1
                                if tick >= max_ticks:
                                    break

                    elif ch == "trade" and "data" in msg and bids and asks and ref_mid_usd is not None:
                        best_bid = max(bids)
                        best_ask = min(asks)
                        b_px = clamp_s16(10000 + round((best_bid - ref_mid_usd) * 10.0))
                        a_px = clamp_s16(10000 + round((best_ask - ref_mid_usd) * 10.0))
                        b_qty = clamp_s16(max(1, round(bids[best_bid] * 1000.0)))
                        a_qty = clamp_s16(max(1, round(asks[best_ask] * 1000.0)))

                        lead_usd = state["lead_mid_usd"]
                        lead_px = 0 if lead_usd is None else clamp_s16(10000 + round((lead_usd - ref_mid_usd) * 10.0))
                        lead_usd_str = f"{lead_usd:.2f}" if lead_usd is not None else "0.00"

                        for tr in msg["data"]:
                            sign = 1 if tr["side"] == "buy" else -1
                            tsq = clamp_s16(sign * max(1, round(float(tr["qty"]) * 1000.0)))
                            ts_ms = int(time.time() * 1000)
                            w.writerow([
                                tick, ts_ms, f"{best_bid:.2f}", f"{best_ask:.2f}", lead_usd_str,
                                b_px, b_qty, a_px, a_qty, tsq, lead_px,
                            ])
                            tick += 1
                            if tick >= max_ticks:
                                break
    finally:
        state["stop"] = True
        await cb_task

    elapsed = time.monotonic() - t_start
    print(f"Captured {tick} dual-venue BTC/USD ticks in {elapsed:.1f}s -> {out_path}")


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--duration", type=int, default=90)
    parser.add_argument("--max-ticks", type=int, default=3000)
    parser.add_argument("--out", default=str(Path(__file__).resolve().parent.parent / "data" / "live_dual_l2.csv"))
    args = parser.parse_args()
    asyncio.run(record_dual_venue(args.duration, args.max_ticks, Path(args.out)))


if __name__ == "__main__":
    main()
