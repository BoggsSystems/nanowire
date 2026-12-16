#!/usr/bin/env python3
"""Zero-dependency AXI4-Lite & AXI-Stream TCP bridge client for live Verilator RTL co-simulation."""

from __future__ import annotations

import json
import socket
import threading
from typing import Any


REG_CTRL = 0x0000
REG_STATUS = 0x0004
REG_MAX_NOTIONAL = 0x0008
REG_MAX_POS_COLLAR = 0x000C
REG_RATE_SKEW = 0x0010
REG_TOXIC_THRESH = 0x0014
REG_WDOG_LIMIT = 0x0018
REG_BANK_CMD = 0x0020
REG_TREE_SEL = 0x0024
REG_TREE_THRESH0 = 0x0028
REG_TREE_THRESH1 = 0x002C
REG_TREE_LEAVES1 = 0x0030
REG_TREE_LEAF3_WE = 0x0034

REG_SYM_SLOT = 0x0040
REG_SYM_MAX_POS = 0x0044
REG_SYM_SECID_WE = 0x0048
REG_SYM_OPT_CFG = 0x004C
REG_MASS_CXL_CMD = 0x0050

REG_CNT_TICKS = 0x0100
REG_CNT_HW_CANCELS = 0x0104
REG_CNT_SHADOW_CANCELS = 0x0108
REG_CNT_RACES_ABSORBED = 0x010C
REG_LAST_PTP_LO = 0x0110
REG_LAST_PTP_HI = 0x0114
REG_CNT_MASS_CANCELS = 0x0118


def _u16(val: int) -> int:
    return int(val) & 0xFFFF


def _u32(val: int) -> int:
    return int(val) & 0xFFFFFFFF


class RtlAxiBridge:
    """Thread-safe TCP JSON client talking to Vnanowire_appliance_top --bridge-port."""

    def __init__(self, host: str = "127.0.0.1", port: int = 9900, timeout: float = 5.0) -> None:
        self.host = host
        self.port = port
        self._lock = threading.Lock()
        self._sock = socket.create_connection((host, port), timeout=timeout)
        self._rfile = self._sock.makefile("r", encoding="utf-8")

    def close(self) -> None:
        with self._lock:
            try:
                self._send_locked({"cmd": "quit"})
            except OSError:
                pass
            try:
                self._rfile.close()
                self._sock.close()
            except OSError:
                pass

    def _send_locked(self, payload: dict[str, Any]) -> dict[str, Any]:
        line = json.dumps(payload, separators=(",", ":")) + "\n"
        self._sock.sendall(line.encode("utf-8"))
        resp_line = self._rfile.readline()
        if not resp_line:
            raise ConnectionError("RTL bridge closed connection")
        resp = json.loads(resp_line)
        if not resp.get("ok"):
            raise RuntimeError(f"RTL bridge command failed: {resp}")
        return resp

    def axi_write(self, addr: int, val: int) -> None:
        with self._lock:
            self._send_locked({"cmd": "axi_write", "addr": addr, "val": _u32(val)})

    def axi_read(self, addr: int) -> int:
        with self._lock:
            resp = self._send_locked({"cmd": "axi_read", "addr": addr})
            return int(resp["val"])

    def set_ctrl(
        self,
        op_mode: int,
        kill_switch: bool,
        fail_open: bool = True,
        watchdog_en: bool = True,
        kick_wdog: bool = True,
    ) -> None:
        val = (
            (int(op_mode) & 0x3)
            | ((1 if kill_switch else 0) << 2)
            | ((1 if fail_open else 0) << 3)
            | ((1 if kick_wdog else 0) << 4)
            | ((1 if watchdog_en else 0) << 5)
        )
        self.axi_write(REG_CTRL, val)

    def apply_risk(self, risk: dict[str, Any]) -> None:
        self.axi_write(REG_MAX_NOTIONAL, _u32(risk["max_notional"]))
        pos_collar = (_u16(risk["max_collar"]) << 16) | _u16(risk["max_pos"])
        self.axi_write(REG_MAX_POS_COLLAR, pos_collar)
        rate_skew = ((int(risk["skew_shift"]) & 0xF) << 8) | (int(risk["max_rate"]) & 0x1F)
        self.axi_write(REG_RATE_SKEW, rate_skew)
        toxic = (_u16(risk["toxic_buy_thresh"]) << 16) | _u16(risk["toxic_sell_thresh"])
        self.axi_write(REG_TOXIC_THRESH, toxic)

    def stage_bank(self, bank_idx: int, trees: list[dict[str, Any]], crc16: int) -> None:
        for idx, t in enumerate(trees[:4]):
            sel = (
                ((int(t["right_feat"]) & 0x7) << 9)
                | ((int(t["left_feat"]) & 0x7) << 6)
                | ((int(t["root_feat"]) & 0x7) << 3)
                | ((idx & 0x3) << 1)
                | (bank_idx & 0x1)
            )
            self.axi_write(REG_TREE_SEL, sel)
            self.axi_write(REG_TREE_THRESH0, (_u16(t["left_thresh"]) << 16) | _u16(t["root_thresh"]))
            self.axi_write(REG_TREE_THRESH1, (_u16(t["leaves"][0]) << 16) | _u16(t["right_thresh"]))
            self.axi_write(REG_TREE_LEAVES1, (_u16(t["leaves"][2]) << 16) | _u16(t["leaves"][1]))
            self.axi_write(REG_TREE_LEAF3_WE, _u16(t["leaves"][3]))
        cmd_val = ((crc16 & 0xFFFF) << 16) | ((bank_idx & 0x1) << 3) | 0x1
        self.axi_write(REG_BANK_CMD, cmd_val)

    def flip_bank(self, bank_idx: int) -> None:
        self.axi_write(REG_BANK_CMD, ((bank_idx & 0x1) << 3) | 0x2)

    def rollback_bank(self) -> None:
        self.axi_write(REG_BANK_CMD, 0x4)

    def provision_symbol(
        self,
        slot_id: int,
        sec_id: int,
        enabled: bool = True,
        kill: bool = False,
        mode: int = 2,
        skew_shift: int = 0,
        max_pos: int = 0,
        group_id: int = 0,
        opt_role: int = 0,
        opt_delta: int = 0,
    ) -> None:
        reg_slot = (
            (int(slot_id) & 0x3FF)
            | ((1 if enabled else 0) << 10)
            | ((1 if kill else 0) << 11)
            | ((int(mode) & 0x3) << 12)
            | ((int(skew_shift) & 0xF) << 14)
        )
        reg_opt = (
            (int(group_id) & 0x3F)
            | ((int(opt_role) & 0x3) << 6)
            | ((int(opt_delta) & 0xFF) << 8)
        )
        self.axi_write(REG_SYM_SLOT, reg_slot)
        self.axi_write(REG_SYM_MAX_POS, _u16(max_pos))
        self.axi_write(REG_SYM_OPT_CFG, reg_opt)
        self.axi_write(REG_SYM_SECID_WE, _u32(sec_id))

    def trigger_mass_cancel(self, group_id: int, mask: int = 3, min_delta: int = 0) -> None:
        cmd = (int(group_id) & 0x3F) | ((int(mask) & 0x3) << 6) | ((int(min_delta) & 0xFF) << 8)
        self.axi_write(REG_MASS_CXL_CMD, cmd)

    def read_telemetry(self) -> dict[str, Any]:
        status = self.axi_read(REG_STATUS)
        ticks = self.axi_read(REG_CNT_TICKS)
        hw_cancels = self.axi_read(REG_CNT_HW_CANCELS)
        shadow_cancels = self.axi_read(REG_CNT_SHADOW_CANCELS)
        races_absorbed = self.axi_read(REG_CNT_RACES_ABSORBED)
        mass_cancels = self.axi_read(REG_CNT_MASS_CANCELS)
        ptp_lo = self.axi_read(REG_LAST_PTP_LO)
        ptp_hi = self.axi_read(REG_LAST_PTP_HI)
        return {
            "tx_laser_en": bool(status & 0x01),
            "bypass_relay_en": bool(status & 0x02),
            "active_bank": (status >> 2) & 0x1,
            "ptp_locked": bool(status & 0x08),
            "watchdog_expired": bool(status & 0x10),
            "swap_rejected": bool(status & 0x20),
            "effective_op_mode": (status >> 6) & 0x3,
            "hw_ticks": ticks,
            "hw_cancels": hw_cancels,
            "shadow_cancels": shadow_cancels,
            "races_absorbed": races_absorbed,
            "mass_cancels": mass_cancels,
            "last_ptp_ts_ns": (ptp_hi << 32) | ptp_lo,
        }

    def send_md_tick(
        self,
        sym: int,
        bid_px: int,
        bid_qty: int,
        ask_px: int,
        ask_qty: int,
        trade_sq: int,
        order_qty: int,
        lead_mid: int,
        liq_signed: int,
    ) -> None:
        with self._lock:
            self._send_locked(
                {
                    "cmd": "send_md_tick",
                    "sym": sym,
                    "bid_px": bid_px,
                    "bid_qty": bid_qty,
                    "ask_px": ask_px,
                    "ask_qty": ask_qty,
                    "trade_sq": trade_sq,
                    "order_qty": order_qty,
                    "lead_mid": lead_mid,
                    "liq_signed": liq_signed,
                }
            )

    def send_cli_new(self, sym: int, side: int, order_id: int, price: int, qty: int) -> None:
        with self._lock:
            self._send_locked(
                {
                    "cmd": "send_cli_new",
                    "sym": sym,
                    "side": side,
                    "order_id": order_id,
                    "price": price,
                    "qty": qty,
                }
            )

    def send_exch_rpt(self, sym: int, rpt_type: int, side: int, order_id: int, fill_qty: int = 0) -> None:
        with self._lock:
            self._send_locked(
                {
                    "cmd": "send_exch_rpt",
                    "sym": sym,
                    "rpt_type": rpt_type,
                    "side": side,
                    "order_id": order_id,
                    "fill_qty": fill_qty,
                }
            )

    def set_ptp(self, locked: bool) -> None:
        with self._lock:
            self._send_locked({"cmd": "set_ptp", "locked": 1 if locked else 0})

    def drain_frames(self) -> dict[str, list[dict[str, int]]]:
        with self._lock:
            resp = self._send_locked({"cmd": "drain_frames"})
            return {"oe_frames": resp["oe_frames"], "tap_frames": resp["tap_frames"]}
