//! Deribit JSON-RPC 2.0 Exchange Adapter (Wave 1 Crypto Options & Perps).

use std::io::Write;

use super::{ExchangeAdapter, FpgaIngressFrame, OeAction};

pub struct DeribitAdapter {
    pub default_sym_id: u16,
    pub price_scale: f64,
    pub qty_scale: f64,
    pub currency: &'static str,
}

impl Default for DeribitAdapter {
    fn default() -> Self {
        Self {
            default_sym_id: 0,
            price_scale: 1.0,
            qty_scale: 1.0,
            currency: "BTC",
        }
    }
}

fn extract_json_f64(json: &str, key: &str) -> Option<f64> {
    let idx = json.find(key)?;
    let rest = &json[idx + key.len()..];
    let colon = rest.find(':')?;
    let val_str = rest[colon + 1..].trim_start();
    let end = val_str
        .find(|c: char| !c.is_ascii_digit() && c != '.' && c != '-' && c != 'e' && c != 'E' && c != '+')
        .unwrap_or(val_str.len());
    val_str[..end].parse::<f64>().ok()
}

fn extract_json_str<'a>(json: &'a str, key: &str) -> Option<&'a str> {
    let idx = json.find(key)?;
    let rest = &json[idx + key.len()..];
    let colon = rest.find(':')?;
    let after_colon = rest[colon + 1..].trim_start();
    if !after_colon.starts_with('"') {
        return None;
    }
    let inner = &after_colon[1..];
    let end = inner.find('"')?;
    Some(&inner[..end])
}

#[inline]
fn clamp_i16(v: f64) -> i16 {
    v.round().clamp(i16::MIN as f64, i16::MAX as f64) as i16
}

impl ExchangeAdapter for DeribitAdapter {
    fn name(&self) -> &'static str {
        "deribit-jsonrpc-v2"
    }

    fn decode_ingress(&self, raw: &[u8]) -> Option<FpgaIngressFrame> {
        let text = std::str::from_utf8(raw).ok()?;
        if text.contains("\"best_bid_price\"") && text.contains("\"best_ask_price\"") {
            let bid_px = extract_json_f64(text, "\"best_bid_price\"")? * self.price_scale;
            let ask_px = extract_json_f64(text, "\"best_ask_price\"")? * self.price_scale;
            let bid_qty = extract_json_f64(text, "\"best_bid_amount\"").unwrap_or(1.0) * self.qty_scale;
            let ask_qty = extract_json_f64(text, "\"best_ask_amount\"").unwrap_or(1.0) * self.qty_scale;
            let mid = ((bid_px + ask_px) * 0.5) as f64;
            return Some(FpgaIngressFrame::md_tick(
                self.default_sym_id,
                clamp_i16(bid_px),
                clamp_i16(bid_qty),
                clamp_i16(ask_px),
                clamp_i16(ask_qty),
                0,
                0,
                clamp_i16(mid),
                0,
            ));
        }

        if text.contains("\"user.trades\"") || (text.contains("\"direction\"") && text.contains("\"amount\"")) {
            let dir = extract_json_str(text, "\"direction\"")?;
            let side = if dir.eq_ignore_ascii_case("sell") { 1 } else { 0 };
            let qty = extract_json_f64(text, "\"amount\"")? * self.qty_scale;
            let oid = extract_json_f64(text, "\"order_id\"").unwrap_or(0.0) as u32;
            return Some(FpgaIngressFrame::exch_fill(
                self.default_sym_id,
                side,
                oid,
                clamp_i16(qty),
            ));
        }

        None
    }

    fn encode_egress(&self, action: &OeAction, out: &mut Vec<u8>) -> usize {
        let start = out.len();
        match *action {
            OeAction::SingleCancel { sym_id, side, seq } => {
                let _ = write!(
                    out,
                    "{{\"jsonrpc\":\"2.0\",\"id\":{},\"method\":\"private/cancel\",\"params\":{{\"order_id\":\"nw-{}-{}-{}\"}}}}\n",
                    seq, sym_id, side, seq
                );
            }
            OeAction::MassCancel { group_id, mask, min_delta } => {
                let kind = match mask {
                    1 | 2 | 3 => "option",
                    _ => "any",
                };
                let _ = write!(
                    out,
                    "{{\"jsonrpc\":\"2.0\",\"id\":{},\"method\":\"private/cancel_all_by_currency\",\"params\":{{\"currency\":\"{}\",\"kind\":\"{}\",\"label\":\"grp-{}-d{}\"}}}}\n",
                    group_id, self.currency, kind, group_id, min_delta
                );
            }
            OeAction::SentinelVeto { acct_id, sym_id, order_id, reason_mask } => {
                let _ = write!(
                    out,
                    "{{\"event\":\"sentinel_veto\",\"opcode\":\"0xC3\",\"acct_id\":{},\"sym_id\":{},\"order_id\":{},\"reason_mask\":{}}}\n",
                    acct_id, sym_id, order_id, reason_mask
                );
            }
            OeAction::QuoteUpdate { slot, group_id, bid, ask, qty } => {
                let _ = write!(
                    out,
                    "{{\"jsonrpc\":\"2.0\",\"id\":{},\"method\":\"private/edit\",\"params\":{{\"instrument_slot\":{},\"group_id\":{},\"bid_price\":{},\"ask_price\":{},\"amount\":{}}}}}\n",
                    slot, slot, group_id, bid, ask, qty
                );
            }
            OeAction::AutoHedge { sym_id, group_id, side, qty } => {
                let method = if side == 0 { "private/buy" } else { "private/sell" };
                let _ = write!(
                    out,
                    "{{\"jsonrpc\":\"2.0\",\"id\":{},\"method\":\"{}\",\"params\":{{\"instrument_id\":{},\"group_id\":{},\"amount\":{},\"type\":\"market\",\"time_in_force\":\"immediate_or_cancel\"}}}}\n",
                    sym_id, method, sym_id, group_id, qty
                );
            }
        }
        out.len() - start
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn deribit_decode_ticker_and_fill() {
        let adapter = DeribitAdapter {
            default_sym_id: 16,
            price_scale: 1.0,
            qty_scale: 1.0,
            currency: "BTC",
        };
        let ticker = br#"{"jsonrpc":"2.0","method":"subscription","params":{"channel":"ticker.BTC-PERP","data":{"best_bid_price":1000,"best_bid_amount":5,"best_ask_price":1002,"best_ask_amount":8}}}"#;
        let fr = adapter.decode_ingress(ticker).expect("ticker decode failed");
        assert_eq!(fr, FpgaIngressFrame::md_tick(16, 1000, 5, 1002, 8, 0, 0, 1001, 0));

        let fill = br#"{"params":{"channel":"user.trades.BTC","data":{"direction":"sell","amount":100,"order_id":501}}}"#;
        let fr_fill = adapter.decode_ingress(fill).expect("fill decode failed");
        assert_eq!(fr_fill, FpgaIngressFrame::exch_fill(16, 1, 501, 100));
    }

    #[test]
    fn deribit_encode_all_opcodes() {
        let adapter = DeribitAdapter::default();
        let mut buf = Vec::with_capacity(512);
        let actions = [
            OeAction::SingleCancel { sym_id: 3, side: 1, seq: 42 },
            OeAction::MassCancel { group_id: 1, mask: 2, min_delta: 38 },
            OeAction::SentinelVeto { acct_id: 7, sym_id: 0, order_id: 103, reason_mask: 0x04 },
            OeAction::QuoteUpdate { slot: 16, group_id: 1, bid: 211, ask: 215, qty: 10 },
            OeAction::AutoHedge { sym_id: 0, group_id: 1, side: 0, qty: 50 },
        ];
        for a in &actions {
            buf.clear();
            let n = adapter.encode_egress(a, &mut buf);
            assert!(n > 0);
        }
        buf.clear();
        adapter.encode_egress(&actions[4], &mut buf);
        let s = std::str::from_utf8(&buf).unwrap();
        assert!(s.contains("\"method\":\"private/buy\""));
        assert!(s.contains("immediate_or_cancel"));
    }
}
