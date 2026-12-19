//! Institutional FIX 4.4 Adapter (Wave 2 Prime Brokers & DMA Desks).

use std::fmt::Write as _;

use super::{ExchangeAdapter, FpgaIngressFrame, OeAction};

pub struct Fix44Adapter {
    pub default_sym_id: u16,
    pub sender_comp_id: &'static str,
    pub target_comp_id: &'static str,
}

impl Default for Fix44Adapter {
    fn default() -> Self {
        Self {
            default_sym_id: 0,
            sender_comp_id: "NANOWIRE",
            target_comp_id: "EXCHANGE",
        }
    }
}

fn find_fix_tag<'a>(msg: &'a str, tag: &str) -> Option<&'a str> {
    let delim = if msg.contains('\x01') { '\x01' } else { '|' };
    for field in msg.split(delim) {
        if let Some((k, v)) = field.split_once('=') {
            if k == tag {
                return Some(v);
            }
        }
    }
    None
}

fn build_fix_frame(body: &str, out: &mut Vec<u8>) -> usize {
    let start = out.len();
    let header = format!("8=FIX.4.4\x019={}\x01", body.len());
    out.extend_from_slice(header.as_bytes());
    out.extend_from_slice(body.as_bytes());
    let sum: u32 = out[start..].iter().map(|&b| b as u32).sum();
    let cksum = sum % 256;
    let trailer = format!("10={:03}\x01", cksum);
    out.extend_from_slice(trailer.as_bytes());
    out.len() - start
}

impl ExchangeAdapter for Fix44Adapter {
    fn name(&self) -> &'static str {
        "fix-4.4-institutional"
    }

    fn decode_ingress(&self, raw: &[u8]) -> Option<FpgaIngressFrame> {
        let msg = std::str::from_utf8(raw).ok()?;
        let msg_type = find_fix_tag(msg, "35")?;
        let sym_id = find_fix_tag(msg, "48")
            .and_then(|s| s.parse::<u16>().ok())
            .unwrap_or(self.default_sym_id);

        match msg_type {
            // MarketDataSnapshotFullRefresh: 132=bid, 134=bid_qty, 133=ask, 135=ask_qty
            "W" => {
                let bid = find_fix_tag(msg, "132")?.parse::<i16>().ok()?;
                let ask = find_fix_tag(msg, "133")?.parse::<i16>().ok()?;
                let bqty = find_fix_tag(msg, "134").and_then(|s| s.parse::<i16>().ok()).unwrap_or(1);
                let aqty = find_fix_tag(msg, "135").and_then(|s| s.parse::<i16>().ok()).unwrap_or(1);
                let mid = ((bid as i32 + ask as i32) / 2) as i16;
                Some(FpgaIngressFrame::md_tick(sym_id, bid, bqty, ask, aqty, 0, 0, mid, 0))
            }
            // NewOrderSingle: 1=Account(0..1023), 11=ClOrdID, 54=Side(1=Buy,2=Sell), 44=Price, 38=OrderQty
            "D" => {
                let acct = find_fix_tag(msg, "1").and_then(|s| s.parse::<u32>().ok()).unwrap_or(0) & 0x3FF;
                let base_oid = find_fix_tag(msg, "11").and_then(|s| s.parse::<u32>().ok()).unwrap_or(0) & 0xFFFF;
                let packed_oid = (acct << 16) | base_oid;
                let side = if find_fix_tag(msg, "54") == Some("2") { 1 } else { 0 };
                let price = find_fix_tag(msg, "44")?.parse::<i16>().ok()?;
                let qty = find_fix_tag(msg, "38")?.parse::<i16>().ok()?;
                Some(FpgaIngressFrame::cli_new(sym_id, side, packed_oid, price, qty))
            }
            // ExecutionReport (Fill): 150=F/2, 54=Side, 32=LastQty, 11=ClOrdID
            "8" => {
                let side = if find_fix_tag(msg, "54") == Some("2") { 1 } else { 0 };
                let qty = find_fix_tag(msg, "32")
                    .or_else(|| find_fix_tag(msg, "38"))?
                    .parse::<i16>()
                    .ok()?;
                let oid = find_fix_tag(msg, "11").and_then(|s| s.parse::<u32>().ok()).unwrap_or(0);
                Some(FpgaIngressFrame::exch_fill(sym_id, side, oid, qty))
            }
            _ => None,
        }
    }

    fn encode_egress(&self, action: &OeAction, out: &mut Vec<u8>) -> usize {
        let mut body = String::with_capacity(128);
        match *action {
            OeAction::SingleCancel { sym_id, side, seq } => {
                let _ = write!(
                    body,
                    "35=F\x0149={}\x0156={}\x0111=CXL{}\x0148={}\x0154={}\x01",
                    self.sender_comp_id,
                    self.target_comp_id,
                    seq,
                    sym_id,
                    if side == 0 { 1 } else { 2 }
                );
            }
            OeAction::MassCancel { group_id, mask, min_delta } => {
                let _ = write!(
                    body,
                    "35=q\x0149={}\x0156={}\x01530=1\x0158=GRP{}-M{}-D{}\x01",
                    self.sender_comp_id, self.target_comp_id, group_id, mask, min_delta
                );
            }
            OeAction::SentinelVeto { acct_id, sym_id, order_id, reason_mask } => {
                let _ = write!(
                    body,
                    "35=8\x0149={}\x0156={}\x011={}\x0148={}\x0111={}\x01150=8\x0139=8\x0158=SENTINEL_VETO_0x{:02X}\x01",
                    self.sender_comp_id, self.target_comp_id, acct_id, sym_id, order_id, reason_mask
                );
            }
            OeAction::QuoteUpdate { slot, group_id, bid, ask, qty } => {
                let _ = write!(
                    body,
                    "35=S\x0149={}\x0156={}\x01117=Q{}\x0148={}\x01132={}\x01133={}\x01134={}\x01135={}\x0158=GRP{}\x01",
                    self.sender_comp_id, self.target_comp_id, slot, slot, bid, ask, qty, qty, group_id
                );
            }
            OeAction::AutoHedge { sym_id, group_id, side, qty } => {
                let _ = write!(
                    body,
                    "35=D\x0149={}\x0156={}\x0148={}\x0154={}\x0138={}\x0140=1\x0159=3\x0158=HEDG_GRP{}\x01",
                    self.sender_comp_id,
                    self.target_comp_id,
                    sym_id,
                    if side == 0 { 1 } else { 2 },
                    qty,
                    group_id
                );
            }
        }
        build_fix_frame(&body, out)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn fix44_decode_and_encode() {
        let adapter = Fix44Adapter::default();

        // 35=D NewOrderSingle with Account=7 packed into order_id[25:16]
        let new_ord = b"8=FIX.4.4|35=D|1=7|11=103|48=0|54=1|44=1000|38=80|";
        let fr = adapter.decode_ingress(new_ord).expect("FIX 35=D failed");
        assert_eq!(fr, FpgaIngressFrame::cli_new(0, 0, (7 << 16) | 103, 1000, 80));

        // 35=8 ExecutionReport Fill
        let fill = b"8=FIX.4.4|35=8|48=16|54=2|32=100|11=501|";
        let fr_fill = adapter.decode_ingress(fill).expect("FIX 35=8 failed");
        assert_eq!(fr_fill, FpgaIngressFrame::exch_fill(16, 1, 501, 100));

        // Verify valid FIX checksum trailer on 0xC3 Sentinel Veto
        let mut out = Vec::with_capacity(128);
        adapter.encode_egress(
            &OeAction::SentinelVeto { acct_id: 7, sym_id: 0, order_id: 103, reason_mask: 0x04 },
            &mut out,
        );
        let txt = std::str::from_utf8(&out).unwrap();
        assert!(txt.starts_with("8=FIX.4.4\x019="));
        assert!(txt.contains("150=8\x01"));
        assert!(txt.contains("\x0110="));
    }
}
