#!/usr/bin/env python3
"""Live L2 Incremental Order-Book + Trade Recorder (Kraken Pro WebSocket v2 -> Nanowire CSV)."""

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


async def record_kraken(symbol: str, duration: int, max_ticks: int, out_path: Path) -> None:
    out_path.parent.mkdir(parents=True, exist_ok=True)
    url = "wss://ws.kraken.com/v2"

    bids: dict[float, float] = {}
    asks: dict[float, float] = {}
    ref_mid_usd: float | None = None
    tick = 0
    t_start = time.monotonic()

    print(f"Connecting to {url} for {symbol} (duration={duration}s, max_ticks={max_ticks})...")

    with out_path.open("w", newline="") as f:
        w = csv.writer(f)
        w.writerow([
            "tick", "ts_ms", "bid_px_usd", "ask_px_usd",
            "bid_px", "bid_qty", "ask_px", "ask_qty", "trade_signed_qty",
        ])

        ssl_ctx = ssl.create_default_context(cafile=certifi.where()) if certifi else ssl.create_default_context()
        async with websockets.connect(url, ssl=ssl_ctx, ping_interval=20, ping_timeout=20) as ws:
            await ws.send(json.dumps({
                "method": "subscribe",
                "params": {"channel": "book", "symbol": [symbol], "depth": 10},
            }))
            await ws.send(json.dumps({
                "method": "subscribe",
                "params": {"channel": "trade", "symbol": [symbol]},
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
                            ts_ms = int(time.time() * 1000)

                            w.writerow([tick, ts_ms, f"{best_bid:.2f}", f"{best_ask:.2f}", b_px, b_qty, a_px, a_qty, 0])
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

                    for tr in msg["data"]:
                        sign = 1 if tr["side"] == "buy" else -1
                        tsq = clamp_s16(sign * max(1, round(float(tr["qty"]) * 1000.0)))
                        ts_ms = int(time.time() * 1000)
                        w.writerow([tick, ts_ms, f"{best_bid:.2f}", f"{best_ask:.2f}", b_px, b_qty, a_px, a_qty, tsq])
                        tick += 1
                        if tick >= max_ticks:
                            break

    elapsed = time.monotonic() - t_start
    print(f"Captured {tick} live {symbol} ticks in {elapsed:.1f}s -> {out_path}")


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--symbol", default="BTC/USD")
    parser.add_argument("--duration", type=int, default=60)
    parser.add_argument("--max-ticks", type=int, default=1500)
    parser.add_argument("--out", default=str(Path(__file__).resolve().parent.parent / "data" / "live_l2.csv"))
    args = parser.parse_args()
    asyncio.run(record_kraken(args.symbol, args.duration, args.max_ticks, Path(args.out)))


if __name__ == "__main__":
    main()
