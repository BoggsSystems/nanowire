#!/usr/bin/env python3
"""Multi-Venue 5-Pair Top-5 Depth + Forced-Liquidation Live Recorder for Nanowire Gate 0A."""

from __future__ import annotations

import argparse
import asyncio
import csv
import gzip
import json
import ssl
import statistics
import time
from pathlib import Path

import websockets

try:
    import certifi
except ImportError:
    certifi = None


PAIRS = {
    "BTC/USD": {"slug": "BTC_USD", "scale": 10.0, "qty_mult": 1000.0, "bin": "btcusdt", "okx": "BTC-USDT-SWAP", "cb": "BTC-USD", "hl": "BTC"},
    "ETH/USD": {"slug": "ETH_USD", "scale": 100.0, "qty_mult": 100.0, "bin": "ethusdt", "okx": "ETH-USDT-SWAP", "cb": "ETH-USD", "hl": "ETH"},
    "SOL/USD": {"slug": "SOL_USD", "scale": 100.0, "qty_mult": 10.0, "bin": "solusdt", "okx": "SOL-USDT-SWAP", "cb": "SOL-USD", "hl": "SOL"},
    "XRP/USD": {"slug": "XRP_USD", "scale": 10000.0, "qty_mult": 1.0, "bin": "xrpusdt", "okx": "XRP-USDT-SWAP", "cb": "XRP-USD", "hl": "XRP"},
    "LINK/USD": {"slug": "LINK_USD", "scale": 1000.0, "qty_mult": 10.0, "bin": "linkusdt", "okx": "LINK-USDT-SWAP", "cb": "LINK-USD", "hl": "LINK"},
}

BIN_TO_PAIR = {v["bin"].upper(): k for k, v in PAIRS.items()}
OKX_TO_PAIR = {v["okx"]: k for k, v in PAIRS.items()}
CB_TO_PAIR = {v["cb"]: k for k, v in PAIRS.items()}
HL_TO_PAIR = {v["hl"]: k for k, v in PAIRS.items()}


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


def top5_depth(bids: dict[float, float], asks: dict[float, float]) -> tuple[float, float, float, float]:
    top_bids = sorted(bids.keys(), reverse=True)[:5]
    top_asks = sorted(asks.keys())[:5]
    best_bid = top_bids[0]
    best_ask = top_asks[0]
    bid_sum = sum(bids[p] for p in top_bids)
    ask_sum = sum(asks[p] for p in top_asks)
    return best_bid, best_ask, bid_sum, ask_sum


def maintain_book(book: dict[str, dict[float, float]], upd_bids: bool, upd_asks: bool) -> None:
    bids, asks = book["bids"], book["asks"]
    if upd_bids and bids and asks:
        max_b = max(bids)
        for p in [k for k in asks if k <= max_b]:
            asks.pop(p, None)
    if upd_asks and bids and asks:
        min_a = min(asks)
        for p in [k for k in bids if k >= min_a]:
            bids.pop(p, None)
    if len(bids) > 10:
        for p in sorted(bids.keys(), reverse=True)[10:]:
            bids.pop(p, None)
    if len(asks) > 10:
        for p in sorted(asks.keys())[:10]:
            pass
        keep = set(sorted(asks.keys())[:10])
        for p in [k for k in asks if k not in keep]:
            asks.pop(p, None)


async def binance_futures_task(state: dict, ssl_ctx: ssl.SSLContext, duration: int, t_start: float) -> None:
    streams = "/".join(
        [f"{v['bin']}@bookTicker" for v in PAIRS.values()] +
        [f"{v['bin']}@forceOrder" for v in PAIRS.values()]
    )
    url = f"wss://fstream.binance.com/stream?streams={streams}"
    while not state["stop"] and (time.monotonic() - t_start) < duration:
        try:
            async with websockets.connect(url, ssl=ssl_ctx, ping_interval=20, ping_timeout=20) as ws:
                state["active_feeds"].add("binance_futures")
                while not state["stop"] and (time.monotonic() - t_start) < duration:
                    raw = await asyncio.wait_for(ws.recv(), timeout=5.0)
                    msg = json.loads(raw)
                    data = msg.get("data", {})
                    ev = data.get("e")
                    now = time.monotonic()
                    if ev == "bookTicker":
                        pair = BIN_TO_PAIR.get(data.get("s", ""))
                        if pair:
                            mid = 0.5 * (float(data["b"]) + float(data["a"]))
                            state["leads"][pair]["binance"] = (mid, now)
                    elif ev == "forceOrder":
                        o = data.get("o", {})
                        pair = BIN_TO_PAIR.get(o.get("s", ""))
                        if pair:
                            # SELL liquidation = long liquidated (downward); BUY = short liquidated (upward)
                            sign = -1 if o.get("S") == "SELL" else 1
                            qty = float(o.get("q", 0.0))
                            qmult = PAIRS[pair]["qty_mult"]
                            state["liq_pending"][pair] += sign * max(1, round(qty * qmult))
                            state["liq_events"] += 1
        except asyncio.TimeoutError:
            continue
        except Exception as exc:
            state["feed_errors"]["binance_futures"] = str(exc)
            await asyncio.sleep(5)


async def okx_task(state: dict, ssl_ctx: ssl.SSLContext, duration: int, t_start: float) -> None:
    url = "wss://ws.okx.com:8443/ws/v5/public"
    args = [{"channel": "tickers", "instId": v["okx"]} for v in PAIRS.values()]
    while not state["stop"] and (time.monotonic() - t_start) < duration:
        try:
            async with websockets.connect(url, ssl=ssl_ctx, ping_interval=20, ping_timeout=20) as ws:
                await ws.send(json.dumps({"op": "subscribe", "args": args}))
                state["active_feeds"].add("okx")
                while not state["stop"] and (time.monotonic() - t_start) < duration:
                    raw = await asyncio.wait_for(ws.recv(), timeout=5.0)
                    msg = json.loads(raw)
                    for d in msg.get("data", []):
                        pair = OKX_TO_PAIR.get(d.get("instId", ""))
                        if pair and d.get("bidPx") and d.get("askPx"):
                            mid = 0.5 * (float(d["bidPx"]) + float(d["askPx"]))
                            state["leads"][pair]["okx"] = (mid, time.monotonic())
        except asyncio.TimeoutError:
            continue
        except Exception as exc:
            state["feed_errors"]["okx"] = str(exc)
            await asyncio.sleep(5)


async def coinbase_task(state: dict, ssl_ctx: ssl.SSLContext, duration: int, t_start: float) -> None:
    url = "wss://ws-feed.exchange.coinbase.com"
    pids = [v["cb"] for v in PAIRS.values()]
    while not state["stop"] and (time.monotonic() - t_start) < duration:
        try:
            async with websockets.connect(url, ssl=ssl_ctx, ping_interval=20, ping_timeout=20) as ws:
                await ws.send(json.dumps({"type": "subscribe", "product_ids": pids, "channels": ["ticker"]}))
                state["active_feeds"].add("coinbase")
                while not state["stop"] and (time.monotonic() - t_start) < duration:
                    raw = await asyncio.wait_for(ws.recv(), timeout=5.0)
                    msg = json.loads(raw)
                    if msg.get("type") == "ticker" and "best_bid" in msg and "best_ask" in msg:
                        pair = CB_TO_PAIR.get(msg.get("product_id", ""))
                        if pair:
                            mid = 0.5 * (float(msg["best_bid"]) + float(msg["best_ask"]))
                            state["leads"][pair]["coinbase"] = (mid, time.monotonic())
        except asyncio.TimeoutError:
            continue
        except Exception as exc:
            state["feed_errors"]["coinbase"] = str(exc)
            await asyncio.sleep(5)


async def hyperliquid_task(state: dict, ssl_ctx: ssl.SSLContext, duration: int, t_start: float) -> None:
    url = "wss://api.hyperliquid.xyz/ws"
    while not state["stop"] and (time.monotonic() - t_start) < duration:
        try:
            async with websockets.connect(url, ssl=ssl_ctx, ping_interval=20, ping_timeout=20) as ws:
                await ws.send(json.dumps({"method": "subscribe", "subscription": {"type": "allMids"}}))
                state["active_feeds"].add("hyperliquid")
                while not state["stop"] and (time.monotonic() - t_start) < duration:
                    raw = await asyncio.wait_for(ws.recv(), timeout=5.0)
                    msg = json.loads(raw)
                    if msg.get("channel") == "allMids":
                        mids = msg.get("data", {}).get("mids", {})
                        now = time.monotonic()
                        for hl_sym, pair in HL_TO_PAIR.items():
                            if hl_sym in mids:
                                state["leads"][pair]["hyperliquid"] = (float(mids[hl_sym]), now)
        except asyncio.TimeoutError:
            continue
        except Exception as exc:
            state["feed_errors"]["hyperliquid"] = str(exc)
            await asyncio.sleep(5)


def get_lead_consensus(state: dict, pair: str) -> float | None:
    now = time.monotonic()
    vals = [px for px, ts in state["leads"][pair].values() if (now - ts) <= 10.0 and px > 0.0]
    if not vals:
        return None
    return float(statistics.median(vals))


async def record_all(duration: int, max_ticks: int, out_dir: Path) -> None:
    out_dir.mkdir(parents=True, exist_ok=True)
    ssl_ctx = ssl.create_default_context(cafile=certifi.where()) if certifi else ssl.create_default_context()

    state: dict = {
        "stop": False,
        "leads": {p: {} for p in PAIRS},
        "liq_pending": {p: 0 for p in PAIRS},
        "liq_events": 0,
        "active_feeds": set(),
        "feed_errors": {},
    }

    books = {p: {"bids": {}, "asks": {}} for p in PAIRS}
    ref_mids: dict[str, float] = {}
    tick_counts = {p: 0 for p in PAIRS}
    files = {}
    writers = {}

    for pair, cfg in PAIRS.items():
        fp = gzip.open(out_dir / f"{cfg['slug']}.csv.gz", "wt", newline="")
        files[pair] = fp
        w = csv.writer(fp)
        w.writerow([
            "tick", "ts_ms", "bid_px_usd", "ask_px_usd", "lead_mid_usd",
            "bid_px", "bid_qty", "ask_px", "ask_qty",
            "trade_signed_qty", "lead_mid_px", "liq_signed_qty",
        ])
        writers[pair] = w

    t_start = time.monotonic()
    bg_tasks = [
        asyncio.create_task(binance_futures_task(state, ssl_ctx, duration, t_start)),
        asyncio.create_task(okx_task(state, ssl_ctx, duration, t_start)),
        asyncio.create_task(coinbase_task(state, ssl_ctx, duration, t_start)),
        asyncio.create_task(hyperliquid_task(state, ssl_ctx, duration, t_start)),
    ]

    symbols = list(PAIRS.keys())
    total_ticks = 0
    last_log = t_start

    try:
        while total_ticks < max_ticks and (time.monotonic() - t_start) < duration:
            try:
                async with websockets.connect("wss://ws.kraken.com/v2", ssl=ssl_ctx, ping_interval=20, ping_timeout=20) as ws:
                    books = {p: {"bids": {}, "asks": {}} for p in PAIRS}
                    await ws.send(json.dumps({"method": "subscribe", "params": {"channel": "book", "symbol": symbols, "depth": 10}}))
                    await ws.send(json.dumps({"method": "subscribe", "params": {"channel": "trade", "symbol": symbols}}))
                    state["active_feeds"].add("kraken")

                    while total_ticks < max_ticks and (time.monotonic() - t_start) < duration:
                        try:
                            raw = await asyncio.wait_for(ws.recv(), timeout=5.0)
                        except asyncio.TimeoutError:
                            continue
                        msg = json.loads(raw)
                        ch = msg.get("channel")

                        if ch == "book" and "data" in msg:
                            is_snap = (msg.get("type") == "snapshot")
                            for d in msg["data"]:
                                pair = d.get("symbol")
                                if pair not in PAIRS:
                                    continue
                                if is_snap:
                                    books[pair] = {"bids": {}, "asks": {}}
                                apply_levels(books[pair]["bids"], d.get("bids", []))
                                apply_levels(books[pair]["asks"], d.get("asks", []))
                                maintain_book(books[pair], bool(d.get("bids")), bool(d.get("asks")))
                                b, a = books[pair]["bids"], books[pair]["asks"]
                                if not (b and a):
                                    continue
                                best_bid, best_ask, bid_d5, ask_d5 = top5_depth(b, a)
                                if best_bid >= best_ask:
                                    continue
                                if pair not in ref_mids:
                                    ref_mids[pair] = 0.5 * (best_bid + best_ask)
                                ref = ref_mids[pair]
                                cfg = PAIRS[pair]
                                b_px = clamp_s16(10000 + round((best_bid - ref) * cfg["scale"]))
                                a_px = clamp_s16(10000 + round((best_ask - ref) * cfg["scale"]))
                                if a_px <= b_px:
                                    a_px = clamp_s16(b_px + 1)
                                b_qty = clamp_s16(max(1, round(bid_d5 * cfg["qty_mult"])))
                                a_qty = clamp_s16(max(1, round(ask_d5 * cfg["qty_mult"])))
                                lead_usd = get_lead_consensus(state, pair)
                                lead_px = 0 if lead_usd is None else clamp_s16(10000 + round((lead_usd - ref) * cfg["scale"]))
                                liq_sq = clamp_s16(state["liq_pending"][pair])
                                state["liq_pending"][pair] = 0
                                ts_ms = int(time.time() * 1000)

                                writers[pair].writerow([
                                    tick_counts[pair], ts_ms, f"{best_bid:.5f}", f"{best_ask:.5f}",
                                    f"{lead_usd:.5f}" if lead_usd is not None else "0.00000",
                                    b_px, b_qty, a_px, a_qty, 0, lead_px, liq_sq,
                                ])
                                tick_counts[pair] += 1
                                total_ticks += 1

                        elif ch == "trade" and "data" in msg:
                            for tr in msg["data"]:
                                pair = tr.get("symbol")
                                if pair not in PAIRS or pair not in ref_mids:
                                    continue
                                b, a = books[pair]["bids"], books[pair]["asks"]
                                if not (b and a):
                                    continue
                                best_bid, best_ask, bid_d5, ask_d5 = top5_depth(b, a)
                                if best_bid >= best_ask:
                                    continue
                                ref = ref_mids[pair]
                                cfg = PAIRS[pair]
                                b_px = clamp_s16(10000 + round((best_bid - ref) * cfg["scale"]))
                                a_px = clamp_s16(10000 + round((best_ask - ref) * cfg["scale"]))
                                if a_px <= b_px:
                                    a_px = clamp_s16(b_px + 1)
                                b_qty = clamp_s16(max(1, round(bid_d5 * cfg["qty_mult"])))
                                a_qty = clamp_s16(max(1, round(ask_d5 * cfg["qty_mult"])))
                                lead_usd = get_lead_consensus(state, pair)
                                lead_px = 0 if lead_usd is None else clamp_s16(10000 + round((lead_usd - ref) * cfg["scale"]))
                                sign = 1 if tr["side"] == "buy" else -1
                                tsq = clamp_s16(sign * max(1, round(float(tr["qty"]) * cfg["qty_mult"])))
                                liq_sq = clamp_s16(state["liq_pending"][pair])
                                state["liq_pending"][pair] = 0
                                ts_ms = int(time.time() * 1000)

                                writers[pair].writerow([
                                    tick_counts[pair], ts_ms, f"{best_bid:.5f}", f"{best_ask:.5f}",
                                    f"{lead_usd:.5f}" if lead_usd is not None else "0.00000",
                                    b_px, b_qty, a_px, a_qty, tsq, lead_px, liq_sq,
                                ])
                                tick_counts[pair] += 1
                                total_ticks += 1

                        if time.monotonic() - last_log >= 15.0:
                            for fp in files.values():
                                fp.flush()
                            last_log = time.monotonic()
                            print(
                                f"[{int(last_log - t_start)}s] total={total_ticks} "
                                f"feeds={sorted(state['active_feeds'])} liqs={state['liq_events']} "
                                f"counts={tick_counts}",
                                flush=True,
                            )
            except Exception as exc:
                print(f"[Kraken reconnect] {exc}", flush=True)
                await asyncio.sleep(3)
    finally:
        state["stop"] = True
        for t in bg_tasks:
            t.cancel()
        await asyncio.gather(*bg_tasks, return_exceptions=True)
        for fp in files.values():
            fp.close()

    print(f"Finished capture: total={total_ticks} ticks | feeds={sorted(state['active_feeds'])} | errors={state['feed_errors']}")


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--duration", type=int, default=86400)
    parser.add_argument("--max-ticks", type=int, default=10000000)
    parser.add_argument("--out-dir", default=str(Path(__file__).resolve().parent.parent / "data" / "multi"))
    args = parser.parse_args()
    asyncio.run(record_all(args.duration, args.max_ticks, Path(args.out_dir)))


if __name__ == "__main__":
    main()
