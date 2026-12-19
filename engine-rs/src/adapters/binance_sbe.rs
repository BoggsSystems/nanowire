//! Binance SBE (Simple Binary Encoding) Adapter (Wave 1 Spot/Perp + Lead-Lag).

use super::{ExchangeAdapter, FpgaIngressFrame, OeAction};

pub const SBE_HEADER_LEN: usize = 8;
pub const TEMPLATE_BEST_BID_ASK: u16 = 10001;

pub struct BinanceSbeAdapter {
    pub default_sym_id: u16,
}

impl Default for BinanceSbeAdapter {
    fn default() -> Self {
        Self { default_sym_id: 0 }
    }
}

#[inline]
fn read_u16_le(b: &[u8], off: usize) -> u16 {
    u16::from_le_bytes([b[off], b[off + 1]])
}

#[inline]
fn read_i64_le(b: &[u8], off: usize) -> i64 {
    i64::from_le_bytes([
        b[off],
        b[off + 1],
        b[off + 2],
        b[off + 3],
        b[off + 4],
        b[off + 5],
        b[off + 6],
        b[off + 7],
    ])
}

impl ExchangeAdapter for BinanceSbeAdapter {
    fn name(&self) -> &'static str {
        "binance-sbe-v1"
    }

    /// Decodes an 8-byte SBE header + `BestBidAskStreamEvent` (`templateId = 10001`):
    /// - `[0..2]` blockLength, `[2..4]` templateId, `[4..6]` schemaId, `[6..8]` version
    /// - `[8..16]` eventTime (i64), `[16..24]` bookUpdateId (i64)
    /// - `[24..26]` sym_id (u16), `[26..34]` bidPrice (i64), `[34..42]` bidQty (i64)
    /// - `[42..50]` askPrice (i64), `[50..58]` askQty (i64)
    fn decode_ingress(&self, raw: &[u8]) -> Option<FpgaIngressFrame> {
        if raw.len() < 58 {
            return None;
        }
        let template_id = read_u16_le(raw, 2);
        if template_id != TEMPLATE_BEST_BID_ASK {
            return None;
        }
        let sym_id = if read_u16_le(raw, 24) == 0 {
            self.default_sym_id
        } else {
            read_u16_le(raw, 24)
        };
        let bid_px = read_i64_le(raw, 26).clamp(i16::MIN as i64, i16::MAX as i64) as i16;
        let bid_qty = read_i64_le(raw, 34).clamp(i16::MIN as i64, i16::MAX as i64) as i16;
        let ask_px = read_i64_le(raw, 42).clamp(i16::MIN as i64, i16::MAX as i64) as i16;
        let ask_qty = read_i64_le(raw, 50).clamp(i16::MIN as i64, i16::MAX as i64) as i16;
        let mid = ((bid_px as i32 + ask_px as i32) / 2) as i16;

        Some(FpgaIngressFrame::md_tick(
            sym_id, bid_px, bid_qty, ask_px, ask_qty, 0, 0, mid, 0,
        ))
    }

    fn encode_egress(&self, action: &OeAction, out: &mut Vec<u8>) -> usize {
        let start = out.len();
        match *action {
            OeAction::SingleCancel { sym_id, side, seq } => {
                out.extend_from_slice(&8u16.to_le_bytes()); // blockLength
                out.extend_from_slice(&0x00C1u16.to_le_bytes()); // templateId
                out.extend_from_slice(&1u16.to_le_bytes()); // schemaId
                out.extend_from_slice(&1u16.to_le_bytes()); // version
                out.extend_from_slice(&sym_id.to_le_bytes());
                out.push(side);
                out.push(0);
                out.extend_from_slice(&seq.to_le_bytes());
            }
            OeAction::MassCancel { group_id, mask, min_delta } => {
                out.extend_from_slice(&4u16.to_le_bytes());
                out.extend_from_slice(&0x00C2u16.to_le_bytes());
                out.extend_from_slice(&1u16.to_le_bytes());
                out.extend_from_slice(&1u16.to_le_bytes());
                out.push(group_id);
                out.push(mask);
                out.push(min_delta);
                out.push(0);
            }
            OeAction::SentinelVeto { acct_id, sym_id, order_id, reason_mask } => {
                out.extend_from_slice(&10u16.to_le_bytes());
                out.extend_from_slice(&0x00C3u16.to_le_bytes());
                out.extend_from_slice(&1u16.to_le_bytes());
                out.extend_from_slice(&1u16.to_le_bytes());
                out.extend_from_slice(&acct_id.to_le_bytes());
                out.extend_from_slice(&sym_id.to_le_bytes());
                out.extend_from_slice(&order_id.to_le_bytes());
                out.push(reason_mask);
                out.push(0);
            }
            OeAction::QuoteUpdate { slot, group_id, bid, ask, qty } => {
                out.extend_from_slice(&10u16.to_le_bytes());
                out.extend_from_slice(&0x00C4u16.to_le_bytes());
                out.extend_from_slice(&1u16.to_le_bytes());
                out.extend_from_slice(&1u16.to_le_bytes());
                out.extend_from_slice(&slot.to_le_bytes());
                out.push(group_id);
                out.push(0);
                out.extend_from_slice(&bid.to_le_bytes());
                out.extend_from_slice(&ask.to_le_bytes());
                out.extend_from_slice(&qty.to_le_bytes());
            }
            OeAction::AutoHedge { sym_id, group_id, side, qty } => {
                out.extend_from_slice(&6u16.to_le_bytes());
                out.extend_from_slice(&0x00C5u16.to_le_bytes());
                out.extend_from_slice(&1u16.to_le_bytes());
                out.extend_from_slice(&1u16.to_le_bytes());
                out.extend_from_slice(&sym_id.to_le_bytes());
                out.push(group_id);
                out.push(side);
                out.extend_from_slice(&qty.to_le_bytes());
            }
        }
        out.len() - start
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn binance_sbe_roundtrip() {
        let adapter = BinanceSbeAdapter { default_sym_id: 0 };
        let mut msg = Vec::with_capacity(58);
        msg.extend_from_slice(&50u16.to_le_bytes());
        msg.extend_from_slice(&TEMPLATE_BEST_BID_ASK.to_le_bytes());
        msg.extend_from_slice(&1u16.to_le_bytes());
        msg.extend_from_slice(&0u16.to_le_bytes());
        msg.extend_from_slice(&1_700_000_000i64.to_le_bytes());
        msg.extend_from_slice(&999i64.to_le_bytes());
        msg.extend_from_slice(&5u16.to_le_bytes());
        msg.extend_from_slice(&1000i64.to_le_bytes());
        msg.extend_from_slice(&12i64.to_le_bytes());
        msg.extend_from_slice(&1002i64.to_le_bytes());
        msg.extend_from_slice(&15i64.to_le_bytes());

        let fr = adapter.decode_ingress(&msg).expect("SBE decode failed");
        assert_eq!(fr, FpgaIngressFrame::md_tick(5, 1000, 12, 1002, 15, 0, 0, 1001, 0));

        let mut out = Vec::with_capacity(32);
        let n = adapter.encode_egress(
            &OeAction::AutoHedge { sym_id: 5, group_id: 1, side: 1, qty: 25 },
            &mut out,
        );
        assert_eq!(n, SBE_HEADER_LEN + 6);
        assert_eq!(read_u16_le(&out, 2), 0x00C5);
    }
}
