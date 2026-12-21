#!/usr/bin/env python3
"""Automated Chaos & Resilience Test Suite for Nanowire™ Production Exchange Gateway."""

from __future__ import annotations

import sys
from pathlib import Path
from typing import Any

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

from gateway.adapters import (  # noqa: E402
    CmeILink3SbeAdapter,
    CoinbaseExchangeAdapter,
    DeribitV2Adapter,
    VenueAdapter,
)
from gateway.gateway_runner import HardenedGateway  # noqa: E402
from gateway.resilience import (  # noqa: E402
    FeedState,
    OrderReconciliationLedger,
    OrderState,
    ReconnectPolicy,
    SequenceGapTracker,
    TokenBucketRateLimiter,
    TrackedOrder,
)


class ChaosMockVenue(VenueAdapter):
    """Programmable chaos venue simulating connect failures, dropped heartbeats & orphan orders."""

    def __init__(self, fail_connects: int = 0, open_orders_snapshot: list[dict[str, str]] | None = None) -> None:
        self.fail_connects = fail_connects
        self.connect_attempts = 0
        self.connected = False
        self.heartbeat_ok = True
        self.open_orders_snapshot = open_orders_snapshot or []
        self.canceled_ids: list[str] = []
        self.mass_cancels: list[int] = []

    def connect(self) -> None:
        self.connect_attempts += 1
        if self.connect_attempts <= self.fail_connects:
            raise ConnectionError(f"simulated disconnect storm #{self.connect_attempts}")
        self.connected = True

    def heartbeat(self) -> bool:
        return self.connected and self.heartbeat_ok

    def send_cancel(self, cl_ord_id: str, symbol: str) -> dict[str, Any]:
        self.canceled_ids.append(cl_ord_id)
        return {"canceled": cl_ord_id, "symbol": symbol}

    def send_mass_cancel(self, group_id: int, symbol: str | None = None) -> dict[str, Any]:
        self.mass_cancels.append(group_id)
        return {"mass_cancel_group": group_id, "symbol": symbol}

    def fetch_open_orders(self) -> list[dict[str, str]]:
        return list(self.open_orders_snapshot)

    def close(self) -> None:
        self.connected = False


def test_disconnect_storm_and_fail_closed() -> None:
    venue = ChaosMockVenue(fail_connects=4)
    events: list[str] = []
    gw = HardenedGateway(
        venue,
        TokenBucketRateLimiter(10.0, 5.0),
        SequenceGapTracker(),
        OrderReconciliationLedger(),
        ReconnectPolicy(base_delay_s=0.1, max_delay_s=2.0, max_missed_heartbeats=3),
        on_fail_closed=events.append,
    )
    gw.start_or_reconnect()
    assert venue.connect_attempts == 5 and venue.connected is True
    assert len([e for e in events if e.startswith("connect_error:")]) == 4

    # Simulate 3 missed heartbeats -> must trip fail-closed 0xC2 mass cancel & halt quoting
    venue.heartbeat_ok = False
    assert gw.check_heartbeat() is False
    assert gw.check_heartbeat() is False
    assert gw.check_heartbeat() is False
    assert gw.quoting_halted is True
    assert gw.mass_cancels_sent == 1 and "missed_heartbeats_fail_closed" in events


def test_sequence_gap_recovery() -> None:
    venue = ChaosMockVenue()
    gw = HardenedGateway(
        venue,
        TokenBucketRateLimiter(10.0, 5.0),
        SequenceGapTracker(max_gap_before_halt=1),
        OrderReconciliationLedger(),
        ReconnectPolicy(),
    )
    gw.start_or_reconnect()
    assert gw.on_market_tick(1) is True
    assert gw.on_market_tick(2) is True
    assert gw.on_market_tick(3) is True
    # Gap from 3 -> 7 must halt quoting
    assert gw.on_market_tick(7) is False
    assert gw.seq_tracker.state == FeedState.HALTED_RESYNC
    assert gw.quoting_halted is True
    # Subsequent ticks remain blocked until snapshot resync
    assert gw.on_market_tick(8) is False
    gw.on_snapshot_resync(7)
    assert gw.seq_tracker.state == FeedState.SYNCED
    assert gw.quoting_halted is False
    assert gw.on_market_tick(8) is True


def test_rate_limit_and_critical_mass_cancel_bypass() -> None:
    now = [100.0]
    limiter = TokenBucketRateLimiter(rate_per_sec=10.0, burst=5.0, clock=lambda: now[0])
    venue = ChaosMockVenue()
    gw = HardenedGateway(
        venue,
        limiter,
        SequenceGapTracker(),
        OrderReconciliationLedger(),
        ReconnectPolicy(),
    )
    gw.start_or_reconnect()

    sent = 0
    for i in range(50):
        if gw.send_cancel(f"ORD-{i}", "BTC-PERPETUAL") is not None:
            sent += 1
    assert sent == 5 and limiter.throttled_count == 45

    # Even with empty bucket, critical 0xC2 mass-cancel MUST bypass and succeed
    res = gw.trigger_mass_cancel(group_id=7, symbol="BTC-PERPETUAL")
    assert res["mass_cancel_group"] == 7
    assert limiter.critical_bypass_count == 1
    assert gw.mass_cancels_sent == 1


def test_order_id_reconciliation() -> None:
    ledger = OrderReconciliationLedger()
    ledger.register_local(TrackedOrder("CL-1", "BTC-PERPETUAL", "BUY", 1.0, 50000.0, state=OrderState.OPEN))
    ledger.register_local(TrackedOrder("CL-2", "ETH-PERPETUAL", "SELL", 2.0, 2500.0, state=OrderState.OPEN))
    ledger.register_local(TrackedOrder("CL-3", "SOL-PERPETUAL", "BUY", 10.0, 120.0, state=OrderState.PENDING_NEW))

    # Exchange reports CL-1 open, CL-2 filled (missing), CL-3 open, plus unknown ORPHAN-99
    snapshot = [
        {"cl_ord_id": "CL-1", "venue_ord_id": "DB-101", "symbol": "BTC-PERPETUAL", "side": "BUY", "qty": "1.0", "px": "50000.0"},
        {"cl_ord_id": "CL-3", "venue_ord_id": "DB-103", "symbol": "SOL-PERPETUAL", "side": "BUY", "qty": "10.0", "px": "120.0"},
        {"cl_ord_id": "ORPHAN-99", "venue_ord_id": "DB-999", "symbol": "ETH-PERPETUAL", "side": "SELL", "qty": "5.0", "px": "2510.0"},
    ]
    venue = ChaosMockVenue(open_orders_snapshot=snapshot)
    gw = HardenedGateway(
        venue,
        TokenBucketRateLimiter(10.0, 10.0),
        SequenceGapTracker(),
        ledger,
        ReconnectPolicy(),
    )
    recon = gw.start_or_reconnect()
    assert set(recon["reconciled"]) == {"CL-1", "CL-3"}
    assert recon["marked_filled_or_closed"] == ["CL-2"]
    assert recon["orphans_to_cancel"] == ["ORPHAN-99"]
    assert ledger.orders["CL-2"].state == OrderState.FILLED
    assert "ORPHAN-99" in venue.canceled_ids


def test_venue_adapter_framing() -> None:
    db = DeribitV2Adapter()
    mc = db.send_mass_cancel(1, "BTC-PERPETUAL")
    assert '"method": "private/cancel_all_by_instrument"' in mc["payload"]

    cb = CoinbaseExchangeAdapter()
    fx = cb.send_cancel("ORD-1", "BTC-USD")
    assert "35=F\x01" in fx["fix_msg"] and "55=BTC-USD\x01" in fx["fix_msg"]

    cme = CmeILink3SbeAdapter()
    frame = cme.pack_mass_action(group_id=3, security_id=42)
    hdr = CmeILink3SbeAdapter.unpack_header(frame)
    assert hdr["template_id"] == CmeILink3SbeAdapter.TEMPLATE_MASS_ACTION
    assert hdr["schema_id"] == CmeILink3SbeAdapter.SCHEMA_ID


def main() -> None:
    test_disconnect_storm_and_fail_closed()
    test_sequence_gap_recovery()
    test_rate_limit_and_critical_mass_cancel_bypass()
    test_order_id_reconciliation()
    test_venue_adapter_framing()
    print("==========================================================")
    print("  NANOWIRE PRODUCTION EXCHANGE GATEWAY CHAOS TEST SUITE")
    print("==========================================================")
    print("  1. Disconnect Storm & Fail-Closed 0xC2     : PASS")
    print("  2. Sequence-Gap Halt & Snapshot Resync     : PASS")
    print("  3. Rate-Limit Governor & 0xC2 Bypass       : PASS")
    print("  4. Order-ID / Orphan Snapshot Reconcile    : PASS")
    print("  5. Deribit v2, Coinbase FIX, CME iLink3    : PASS")
    print("==========================================================")


if __name__ == "__main__":
    main()
