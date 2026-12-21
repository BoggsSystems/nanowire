#!/usr/bin/env python3
"""Hardened 24/7 Gateway Runner tying VenueAdapter + Resilience Primitives + HW OE Triggers."""

from __future__ import annotations

from typing import Any, Callable

from .adapters import VenueAdapter
from .resilience import (
    FeedState,
    OrderReconciliationLedger,
    ReconnectPolicy,
    SequenceGapTracker,
    TokenBucketRateLimiter,
)


class HardenedGateway:
    """Fault-tolerant production gateway protecting live order-entry & shadow feeds."""

    def __init__(
        self,
        adapter: VenueAdapter,
        rate_limiter: TokenBucketRateLimiter,
        seq_tracker: SequenceGapTracker,
        ledger: OrderReconciliationLedger,
        reconnect_policy: ReconnectPolicy,
        *,
        on_fail_closed: Callable[[str], None] | None = None,
    ) -> None:
        self.adapter = adapter
        self.rate_limiter = rate_limiter
        self.seq_tracker = seq_tracker
        self.ledger = ledger
        self.reconnect_policy = reconnect_policy
        self.on_fail_closed = on_fail_closed
        self.quoting_halted = False
        self.mass_cancels_sent = 0
        self.cancels_sent = 0

    def start_or_reconnect(self) -> dict[str, list[str]]:
        """Connect with exponential backoff on errors, then reconcile open orders."""
        while True:
            try:
                self.adapter.connect()
                self.reconnect_policy.record_heartbeat_ok()
                break
            except Exception as exc:
                self.quoting_halted = True
                self.reconnect_policy.next_backoff_s()
                if self.on_fail_closed:
                    self.on_fail_closed(f"connect_error:{exc}")

        open_orders = self.adapter.fetch_open_orders()
        recon = self.ledger.reconcile(open_orders)
        for orphan_id in recon["orphans_to_cancel"]:
            sym = self.ledger.orders[orphan_id].symbol
            self.send_cancel(orphan_id, sym)
        self.quoting_halted = self.seq_tracker.state != FeedState.SYNCED
        return recon

    def check_heartbeat(self) -> bool:
        """Poll venue heartbeat; engage fail-closed 0xC2 mass-cancel if missed threshold trips."""
        ok = False
        try:
            ok = self.adapter.heartbeat()
        except Exception:
            ok = False

        if ok:
            self.reconnect_policy.record_heartbeat_ok()
            return True

        tripped = self.reconnect_policy.record_missed_heartbeat()
        if tripped:
            self.quoting_halted = True
            self.trigger_mass_cancel(group_id=0, reason="missed_heartbeats_fail_closed")
        return False

    def on_market_tick(self, seq: int) -> bool:
        """Validate sequence continuity; halt quoting on gap until snapshot resync."""
        ok = self.seq_tracker.on_seq(seq)
        if not ok:
            self.quoting_halted = True
        return ok

    def on_snapshot_resync(self, snapshot_seq: int) -> None:
        self.seq_tracker.apply_snapshot(snapshot_seq)
        self.quoting_halted = False

    def send_cancel(self, cl_ord_id: str, symbol: str) -> dict[str, Any] | None:
        if not self.rate_limiter.try_acquire(1.0, critical=False):
            return None
        res = self.adapter.send_cancel(cl_ord_id, symbol)
        self.cancels_sent += 1
        return res

    def trigger_mass_cancel(self, group_id: int, symbol: str | None = None, reason: str = "hw_0xC2") -> dict[str, Any]:
        """Critical 0xC2 mass-cancel always bypasses rate-limit throttling."""
        self.rate_limiter.try_acquire(1.0, critical=True)
        res = self.adapter.send_mass_cancel(group_id, symbol)
        self.mass_cancels_sent += 1
        if self.on_fail_closed:
            self.on_fail_closed(reason)
        return res
