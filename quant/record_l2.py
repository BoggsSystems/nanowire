#!/usr/bin/env python3
"""Live L2 Top-of-Book + Trade Recorder (Kraken Pro WebSocket v2 -> Nanowire CSV)."""

from __future__ import annotations

import asyncio
import csv
import json
from pathlib import Path

import websockets


async def record_kraken(symbol: str = "BTC/USD", max_ticks: int = 5000) -> None:
    out_dir = Path(__file__).resolve().parent.parent / "data"
    out_dir.mkdir(parents=True, exist_ok=True)
    out_path = out_dir / "live_l2.csv"

    url = "wss://ws.kraken.com/v2"
    bid_px = ask_px = bid_qty = ask_qty = 0

    with out_path.open("w", newline="") as f:
        w = csv.writer(f)
        w.writerow(["tick", "bid_px", "bid_qty", "ask_px", "ask_qty", "trade_signed_qty"])

        async with websockets.connect(url) as ws:
            await ws.send(json.dumps({
                "method": "subscribe",
                "params": {"channel": "book", "symbol": [symbol], "depth": 10},
            }))
            await ws.send(json.dumps({
                "method": "subscribe",
                "params": {"channel": "trade", "symbol": [symbol]},
            }))

            tick = 0
            while tick < max_ticks:
                msg = json.loads(await ws.recv())
                ch = msg.get("channel")
                if ch == "book" and "data" in msg:
                    d = msg["data"][0]
                    if d.get("bids"):
                        bid_px = int(round(float(d["bids"][0]["price"])))
                        bid_qty = int(round(float(d["bids"][0]["qty"]) * 1000))
                    if d.get("asks"):
                        ask_px = int(round(float(d["asks"][0]["price"])))
                        ask_qty = int(round(float(d["asks"][0]["qty"]) * 1000))
                    if bid_px > 0 and ask_px > 0:
                        w.writerow([tick, bid_px, bid_qty, ask_px, ask_qty, 0])
                        tick += 1
                elif ch == "trade" and "data" in msg and bid_px > 0:
                    for tr in msg["data"]:
                        sign = 1 if tr["side"] == "buy" else -1
                        tsq = sign * max(1, int(round(float(tr["qty"]) * 1000)))
                        w.writerow([tick, bid_px, bid_qty, ask_px, ask_qty, tsq])
                        tick += 1
                        if tick >= max_ticks:
                            break

    print(f"Recorded {max_ticks} live L2 ticks -> {out_path}")


if __name__ == "__main__":
    asyncio.run(record_kraken())
