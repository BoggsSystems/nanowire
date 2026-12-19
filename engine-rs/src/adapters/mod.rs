//! Turnkey Exchange Adapters for Nanowire™ AWS F2 & Colocation.
//!
//! Zero-allocation codecs translating exchange native wire formats
//! (Deribit JSON-RPC, Binance SBE, Institutional FIX 4.4) into Nanowire's
//! 192-bit FPGA ingress frames and decoding 128-bit hardware egress actions
//! (`0xC1`–`0xC5`).

pub mod binance_sbe;
pub mod deribit;
pub mod fix44;

/// 3-beat (192-bit) ingress frame matching `wire_parser.sv`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct FpgaIngressFrame {
    pub b0: u64,
    pub b1: u64,
    pub b2: u64,
}

impl FpgaIngressFrame {
    #[inline]
    #[allow(clippy::too_many_arguments)]
    pub fn pack_3beat(
        msg_type: u8,
        sym_id: u16,
        sub_type: u8,
        side: u8,
        f0: i16,
        f1: i16,
        f2: i16,
        f3: i16,
        f4: i16,
        f5: i16,
        f6: i16,
        f7: i16,
    ) -> Self {
        let sym = (sym_id & 0x3FF) as u64;
        let b0 = (msg_type as u64)
            | ((sym & 0x7) << 8)
            | (((sub_type & 0x3) as u64) << 11)
            | (((side & 0x1) as u64) << 13)
            | (((f0 as u16) as u64) << 16)
            | (((f1 as u16) as u64) << 32)
            | (((f2 as u16) as u64) << 48);
        let b1 = ((f3 as u16) as u64)
            | (((f4 as u16) as u64) << 16)
            | (((f5 as u16) as u64) << 32)
            | (((f6 as u16) as u64) << 48);
        let b2 = ((f7 as u16) as u64) | (((sym >> 3) & 0x7F) << 16);
        Self { b0, b1, b2 }
    }

    #[inline]
    #[allow(clippy::too_many_arguments)]
    pub fn md_tick(
        sym_id: u16,
        bid_px: i16,
        bid_qty: i16,
        ask_px: i16,
        ask_qty: i16,
        trade_sq: i16,
        order_qty: i16,
        lead_mid: i16,
        liq_signed: i16,
    ) -> Self {
        Self::pack_3beat(
            0x01, sym_id, 0, 0, bid_px, bid_qty, ask_px, ask_qty, trade_sq, order_qty, lead_mid,
            liq_signed,
        )
    }

    #[inline]
    pub fn cli_new(sym_id: u16, side: u8, order_id: u32, price: i16, qty: i16) -> Self {
        let f0 = (order_id & 0xFFFF) as i16;
        let f1 = ((order_id >> 16) & 0xFFFF) as i16;
        Self::pack_3beat(0x02, sym_id, 0, side, f0, f1, price, qty, 0, 0, 0, 0)
    }

    #[inline]
    pub fn exch_fill(sym_id: u16, side: u8, order_id: u32, fill_qty: i16) -> Self {
        let f0 = (order_id & 0xFFFF) as i16;
        let f1 = ((order_id >> 16) & 0xFFFF) as i16;
        Self::pack_3beat(0x04, sym_id, 0, side, f0, f1, 0, fill_qty, 0, 0, 0, 0)
    }
}

/// Decoded hardware order-entry egress action from `cancel_emitter.sv` (`0xC1`–`0xC5`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum OeAction {
    SingleCancel {
        sym_id: u16,
        side: u8,
        seq: u32,
    },
    MassCancel {
        group_id: u8,
        mask: u8,
        min_delta: u8,
    },
    SentinelVeto {
        acct_id: u16,
        sym_id: u16,
        order_id: u32,
        reason_mask: u8,
    },
    QuoteUpdate {
        slot: u16,
        group_id: u8,
        bid: i16,
        ask: i16,
        qty: u16,
    },
    AutoHedge {
        sym_id: u16,
        group_id: u8,
        side: u8,
        qty: u16,
    },
}

impl OeAction {
    /// Decode a 128-bit (`ob0`, `ob1`) OE egress frame emitted by `cancel_emitter.sv`.
    #[inline]
    pub fn decode(ob0: u64, ob1: u64) -> Option<Self> {
        let opcode = (ob0 & 0xFF) as u8;
        match opcode {
            0xC1 => {
                let sym_lo = ((ob0 >> 8) & 0x7) as u16;
                let side = ((ob0 >> 11) & 0x1) as u8;
                let sym_hi = ((ob0 >> 12) & 0x7F) as u16;
                let seq = ((ob0 >> 19) & 0x1FFF_FFFF) as u32;
                Some(Self::SingleCancel {
                    sym_id: (sym_hi << 3) | sym_lo,
                    side,
                    seq,
                })
            }
            0xC2 => Some(Self::MassCancel {
                group_id: ((ob0 >> 8) & 0x3F) as u8,
                mask: ((ob0 >> 14) & 0x3) as u8,
                min_delta: ((ob0 >> 16) & 0xFF) as u8,
            }),
            0xC3 => Some(Self::SentinelVeto {
                acct_id: (ob1 & 0x3FF) as u16,
                sym_id: ((ob0 >> 14) & 0x3FF) as u16,
                reason_mask: ((ob0 >> 24) & 0x3F) as u8,
                order_id: ((ob0 >> 32) & 0xFFFF_FFFF) as u32,
            }),
            0xC4 => Some(Self::QuoteUpdate {
                qty: ((ob0 >> 16) & 0xFFFF) as u16,
                bid: ((ob0 >> 32) & 0xFFFF) as i16,
                ask: ((ob0 >> 48) & 0xFFFF) as i16,
                slot: (ob1 & 0x3FF) as u16,
                group_id: ((ob1 >> 10) & 0x3F) as u8,
            }),
            0xC5 => Some(Self::AutoHedge {
                sym_id: ((ob0 >> 8) & 0x3FF) as u16,
                side: ((ob0 >> 18) & 0x1) as u8,
                qty: ((ob0 >> 24) & 0xFFFF) as u16,
                group_id: (ob1 & 0x3F) as u8,
            }),
            _ => None,
        }
    }
}

/// Pluggable zero-allocation exchange adapter interface.
pub trait ExchangeAdapter {
    fn name(&self) -> &'static str;
    fn decode_ingress(&self, raw: &[u8]) -> Option<FpgaIngressFrame>;
    fn encode_egress(&self, action: &OeAction, out: &mut Vec<u8>) -> usize;
}
