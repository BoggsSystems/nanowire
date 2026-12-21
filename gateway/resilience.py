#!/usr/bin/env python3
"""Core 24/7 Exchange Gateway Resilience Primitives (Rate Limiter, Seq-Gap Tracker, Reconciliation, Reconnect)."""

from __future__ import annotations

import random
import time
from dataclasses import dataclass, field
from enum import Enum
from typing import Callable


class TokenBucketRateLimiter:
    """Deterministic token-bucket rate limiter with critical bypass for 0xC2 mass-cancel."""

    def __init__(self, rate_per_sec: float, burst: float, clock: Callable[[], float] = time.monotonic) -> None:
        if rate_per_sec <= 0 or burst <= 0:
            raise ValueError("rate_per_sec and burst must be > 0")
        self.rate_per_sec = float(rate_per_sec)
        self.burst = float(burst)
        self._clock = clock
        self._tokens = float(burst)
        self._last_ts = self._clock()
        self.throttled_count = 0
        self.critical_bypass_count = 0

    def _refill(self) -> None:
        now = self._clock()
        elapsed = max(0.0, now - self._last_ts)
        self._tokens = min(self.burst, self._tokens + elapsed * self.rate_per_sec)
        self._last_ts = now

    def try_acquire(self, cost: float = 1.0, *, critical: bool = False) -> bool:
        """Acquire tokens; critical 0xC2 mass-cancels bypass throttling so safety exits never stall."""
        self._refill()
        if critical:
            self.critical_bypass_count += 1
            self._tokens = max(0.0, self._tokens - cost)
            return True
        if self._tokens >= cost:
            self._tokens -= cost
            return True
        self.throttled_count += 1
        return False


class FeedState(str, Enum):
    SYNCED = "SYNCED"
    HALTED_RESYNC = "HALTED_RESYNC"


@dataclass
class SequenceGapTracker:
    """Per-channel sequence-number tracker that halts quoting on gaps until snapshot resync."""

    max_gap_before_halt: int = 1
    state: FeedState = FeedState.SYNCED
    last_seq: int | None = None
    gap_events: int = 0
    duplicate_events: int = 0

    def on_seq(self, seq: int) -> bool:
        """Process incoming sequence number. Returns True if contiguous/valid, False if halted or stale."""
        if self.state == FeedState.HALTED_RESYNC:
            return False
        if self.last_seq is None:
            self.last_seq = seq
            return True
        if seq <= self.last_seq:
            self.duplicate_events += 1
            return False
        delta = seq - self.last_seq
        if delta > self.max_gap_before_halt:
            self.gap_events += 1
            self.state = FeedState.HALTED_RESYNC
            return False
        self.last_seq = seq
        return True

    def apply_snapshot(self, snapshot_seq: int) -> None:
        """Clear HALTED_RESYNC state after a verified venue orderbook snapshot."""
        self.last_seq = snapshot_seq
        self.state = FeedState.SYNCED


class OrderState(str, Enum):
    PENDING_NEW = "PENDING_NEW"
    OPEN = "OPEN"
    PENDING_CANCEL = "PENDING_CANCEL"
    CANCELED = "CANCELED"
    FILLED = "FILLED"
    ORPHANED = "ORPHANED"


@dataclass
class TrackedOrder:
    cl_ord_id: str
    symbol: str
    side: str
    qty: float
    px: float
    venue_ord_id: str | None = None
    state: OrderState = OrderState.PENDING_NEW


@dataclass
class OrderReconciliationLedger:
    """Reconciles local hardware/software order state against venue open-orders snapshot on reconnect."""

    orders: dict[str, TrackedOrder] = field(default_factory=dict)

    def register_local(self, order: TrackedOrder) -> None:
        self.orders[order.cl_ord_id] = order

    def mark_state(self, cl_ord_id: str, state: OrderState, venue_ord_id: str | None = None) -> None:
        if cl_ord_id in self.orders:
            self.orders[cl_ord_id].state = state
            if venue_ord_id:
                self.orders[cl_ord_id].venue_ord_id = venue_ord_id

    def reconcile(self, exchange_open_orders: list[dict[str, str]]) -> dict[str, list[str]]:
        """
        Compare local live orders against exchange snapshot.
        Returns {"reconciled": [...], "marked_filled_or_closed": [...], "orphans_to_cancel": [...]}.
        """
        exch_by_cl = {o["cl_ord_id"]: o for o in exchange_open_orders if o.get("cl_ord_id")}
        reconciled: list[str] = []
        closed_locally: list[str] = []
        orphans_to_cancel: list[str] = []

        for cl_id, local in list(self.orders.items()):
            if local.state in {OrderState.OPEN, OrderState.PENDING_NEW, OrderState.PENDING_CANCEL}:
                if cl_id in exch_by_cl:
                    local.state = OrderState.OPEN
                    local.venue_ord_id = exch_by_cl[cl_id].get("venue_ord_id") or local.venue_ord_id
                    reconciled.append(cl_id)
                else:
                    local.state = OrderState.FILLED
                    closed_locally.append(cl_id)

        for cl_id, exch in exch_by_cl.items():
            if cl_id not in self.orders or self.orders[cl_id].state in {OrderState.CANCELED, OrderState.FILLED}:
                self.orders[cl_id] = TrackedOrder(
                    cl_ord_id=cl_id,
                    symbol=exch.get("symbol", "UNKNOWN"),
                    side=exch.get("side", "BUY"),
                    qty=float(exch.get("qty", 0.0)),
                    px=float(exch.get("px", 0.0)),
                    venue_ord_id=exch.get("venue_ord_id"),
                    state=OrderState.ORPHANED,
                )
                orphans_to_cancel.append(cl_id)

        return {
            "reconciled": reconciled,
            "marked_filled_or_closed": closed_locally,
            "orphans_to_cancel": orphans_to_cancel,
        }


@dataclass
class ReconnectPolicy:
    """Exponential backoff + jitter reconnect policy with fail-closed cancel-on-disconnect."""

    base_delay_s: float = 0.25
    max_delay_s: float = 15.0
    max_missed_heartbeats: int = 3
    consecutive_failures: int = 0
    missed_heartbeats: int = 0
    fail_closed_trips: int = 0

    def next_backoff_s(self, jitter_rng: random.Random | None = None) -> float:
        self.consecutive_failures += 1
        exp = min(self.max_delay_s, self.base_delay_s * (2 ** (self.consecutive_failures - 1)))
        rng = jitter_rng or random
        return round(exp * rng.uniform(0.8, 1.2), 4)

    def record_heartbeat_ok(self) -> None:
        self.missed_heartbeats = 0
        self.consecutive_failures = 0

    def record_missed_heartbeat(self) -> bool:
        """Returns True if missed heartbeats crossed fail-closed threshold."""
        self.missed_heartbeats += 1
        if self.missed_heartbeats >= self.max_missed_heartbeats:
            self.fail_closed_trips += 1
            return True
        return False
