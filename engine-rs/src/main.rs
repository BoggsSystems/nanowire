use std::env;
use std::fs::File;
use std::hint::black_box;
use std::io::{BufRead, BufReader};
use std::time::Instant;

#[repr(C)]
#[derive(Clone, Copy, Default)]
struct GbdtTree {
    root_feat: usize,
    root_thresh: i16,
    left_feat: usize,
    left_thresh: i16,
    right_feat: usize,
    right_thresh: i16,
    leaves: [i16; 4],
}

#[repr(C)]
#[derive(Clone, Copy)]
struct RiskCfg {
    max_notional: i32,
    max_pos: i16,
    max_collar: i16,
    max_rate: u32,
    skew_shift: u32,
    toxic_sell_thresh: i16,
    toxic_buy_thresh: i16,
}

#[repr(C)]
#[derive(Clone, Copy)]
struct TickVec {
    tick: i32,
    bid_px: i16,
    bid_qty: i16,
    ask_px: i16,
    ask_qty: i16,
    trade_sq: i16,
    order_qty: i16,
    kill_switch: u8,
    bank_swap: u8,
    sim_fill: u8,
    hw_rollback: u8,
    lead_mid_px: i16,
    liq_signed_qty: i16,
    exp_ml_score: i16,
    exp_bid_qpx: i16,
    exp_ask_qpx: i16,
    exp_bid_valid: u8,
    exp_ask_valid: u8,
    exp_cxl_bid: u8,
    exp_cxl_ask: u8,
    exp_risk_mask: u8,
    exp_cur_pos: i16,
    exp_bank_epoch: u8,
    exp_rollback_ev: u8,
}

#[repr(C)]
#[derive(Clone, Copy)]
struct StepOut {
    ml_score: i16,
    bid_quote_px: i16,
    ask_quote_px: i16,
    bid_quote_valid: u8,
    ask_quote_valid: u8,
    cancel_bid: u8,
    cancel_ask: u8,
    risk_reject_mask: u8,
    cur_pos_out: i16,
    bank_epoch: u8,
    rollback_ev: u8,
}

#[repr(C)]
struct NanowireEngine {
    banks: [[GbdtTree; 4]; 2],
    risk: RiskCfg,
    prev_mid_px: i16,
    ofi_acc: i32,
    vol_acc: i32,
    liq_acc: i32,
    active_bank: usize,
    cur_pos: i16,
    rate_reg: u16,
}

#[inline(always)]
fn clamp_s16(v: i32) -> i16 {
    v.clamp(-32768, 32767) as i16
}

#[inline(always)]
fn eval_tree(t: &GbdtTree, f: &[i16; 6]) -> i32 {
    let idx = if f[t.root_feat] <= t.root_thresh {
        if f[t.left_feat] <= t.left_thresh { 0 } else { 1 }
    } else {
        if f[t.right_feat] <= t.right_thresh { 2 } else { 3 }
    };
    t.leaves[idx] as i32
}

impl NanowireEngine {
    fn new(banks: [[GbdtTree; 4]; 2], risk: RiskCfg) -> Self {
        Self {
            banks,
            risk,
            prev_mid_px: 0,
            ofi_acc: 0,
            vol_acc: 0,
            liq_acc: 0,
            active_bank: 0,
            cur_pos: 0,
            rate_reg: 0,
        }
    }

    fn reset(&mut self) {
        self.prev_mid_px = 0;
        self.ofi_acc = 0;
        self.vol_acc = 0;
        self.liq_acc = 0;
        self.active_bank = 0;
        self.cur_pos = 0;
        self.rate_reg = 0;
    }

    #[inline(always)]
    fn step(&mut self, v: &TickVec) -> StepOut {
        let mid_px = clamp_s16(((v.bid_px as i32) + (v.ask_px as i32)) >> 1);
        let mid_delta = ((mid_px as i32) - (self.prev_mid_px as i32)).abs();
        self.prev_mid_px = mid_px;

        let f0 = clamp_s16((v.ask_px as i32) - (v.bid_px as i32));
        let f1 = clamp_s16((v.bid_qty as i32) - (v.ask_qty as i32));
        let ofi_next = self.ofi_acc - (self.ofi_acc >> 2) + (v.trade_sq as i32);
        let vol_next = self.vol_acc - (self.vol_acc >> 2) + mid_delta;
        let liq_next = self.liq_acc - (self.liq_acc >> 2) + (v.liq_signed_qty as i32);
        self.ofi_acc = ofi_next;
        self.vol_acc = vol_next;
        self.liq_acc = liq_next;
        let f4 = if v.lead_mid_px == 0 {
            0
        } else {
            clamp_s16((v.lead_mid_px as i32) - (mid_px as i32))
        };
        let feats = [f0, f1, clamp_s16(ofi_next), clamp_s16(vol_next), f4, clamp_s16(liq_next)];

        let rollback_ev = (v.hw_rollback != 0) as u8;
        if rollback_ev != 0 || v.bank_swap != 0 {
            self.active_bank ^= 1;
        }
        let bank_epoch = self.active_bank as u8;
        let trees = &self.banks[self.active_bank];
        let sum = eval_tree(&trees[0], &feats)
            + eval_tree(&trees[1], &feats)
            + eval_tree(&trees[2], &feats)
            + eval_tree(&trees[3], &feats);
        let ml_score = clamp_s16(sum);

        let inv_skew = (self.cur_pos as i32) >> self.risk.skew_shift;
        let q_bid_raw = clamp_s16((v.bid_px as i32) - inv_skew);
        let q_ask = clamp_s16((v.ask_px as i32) - inv_skew);
        let q_bid = if q_bid_raw >= q_ask {
            clamp_s16((q_ask as i32) - 1)
        } else {
            q_bid_raw
        };

        let toxic_sell = ml_score <= self.risk.toxic_sell_thresh;
        let toxic_buy = ml_score >= self.risk.toxic_buy_thresh;

        let qty = v.order_qty as i32;
        let bid_notional = (q_bid as i32) * qty;
        let ask_notional = (q_ask as i32) * qty;
        let bid_pos_exceed = ((self.cur_pos as i32) + qty).abs() > (self.risk.max_pos as i32);
        let ask_pos_exceed = ((self.cur_pos as i32) - qty).abs() > (self.risk.max_pos as i32);
        let bid_collar_exceed = ((q_bid as i32) - (mid_px as i32)).abs() > (self.risk.max_collar as i32);
        let ask_collar_exceed = ((q_ask as i32) - (mid_px as i32)).abs() > (self.risk.max_collar as i32);
        let rate_count = self.rate_reg.count_ones();
        let rate_exceed = rate_count >= self.risk.max_rate;
        let kill = v.kill_switch != 0;

        let mut mask: u8 = 0;
        if kill { mask |= 1 << 0; }
        if bid_notional > self.risk.max_notional || ask_notional > self.risk.max_notional { mask |= 1 << 1; }
        if bid_pos_exceed || ask_pos_exceed { mask |= 1 << 2; }
        if bid_collar_exceed || ask_collar_exceed { mask |= 1 << 3; }
        if rate_exceed { mask |= 1 << 4; }

        let bid_hard = kill || (bid_notional > self.risk.max_notional) || bid_pos_exceed || bid_collar_exceed || rate_exceed;
        let ask_hard = kill || (ask_notional > self.risk.max_notional) || ask_pos_exceed || ask_collar_exceed || rate_exceed;

        let bid_ok = (!toxic_sell && !bid_hard) as u8;
        let ask_ok = (!toxic_buy && !ask_hard) as u8;
        let cxl_bid = (toxic_sell || kill) as u8;
        let cxl_ask = (toxic_buy || kill) as u8;

        if v.sim_fill == 1 && bid_ok != 0 {
            self.cur_pos = clamp_s16((self.cur_pos as i32) + qty);
        } else if v.sim_fill == 2 && ask_ok != 0 {
            self.cur_pos = clamp_s16((self.cur_pos as i32) - qty);
        }

        let any_quote = (bid_ok != 0 || ask_ok != 0) as u16;
        self.rate_reg = (self.rate_reg << 1) | any_quote;

        StepOut {
            ml_score,
            bid_quote_px: q_bid,
            ask_quote_px: q_ask,
            bid_quote_valid: bid_ok,
            ask_quote_valid: ask_ok,
            cancel_bid: cxl_bid,
            cancel_ask: cxl_ask,
            risk_reject_mask: mask,
            cur_pos_out: self.cur_pos,
            bank_epoch,
            rollback_ev,
        }
    }
}

fn load_banks(path: &str) -> ([[GbdtTree; 4]; 2], RiskCfg) {
    let f = File::open(path).expect("failed to open banks.csv");
    let reader = BufReader::new(f);
    let mut banks = [[GbdtTree::default(); 4]; 2];
    let mut risk = RiskCfg {
        max_notional: 0,
        max_pos: 0,
        max_collar: 0,
        max_rate: 0,
        skew_shift: 0,
        toxic_sell_thresh: 0,
        toxic_buy_thresh: 0,
    };

    for line in reader.lines().map_while(Result::ok) {
        if line.is_empty() { continue; }
        let c: Vec<&str> = line.split(',').collect();
        if c[0] == "RISK" {
            risk.max_notional = c[1].parse().unwrap();
            risk.max_pos = c[2].parse().unwrap();
            risk.max_collar = c[3].parse().unwrap();
            risk.max_rate = c[4].parse().unwrap();
            risk.skew_shift = c[5].parse().unwrap();
            risk.toxic_sell_thresh = c[6].parse().unwrap();
            risk.toxic_buy_thresh = c[7].parse().unwrap();
        } else if c[0] == "TREE" {
            let b: usize = c[1].parse().unwrap();
            let idx: usize = c[2].parse().unwrap();
            banks[b][idx] = GbdtTree {
                root_feat: c[3].parse().unwrap(),
                root_thresh: c[4].parse().unwrap(),
                left_feat: c[5].parse().unwrap(),
                left_thresh: c[6].parse().unwrap(),
                right_feat: c[7].parse().unwrap(),
                right_thresh: c[8].parse().unwrap(),
                leaves: [
                    c[9].parse().unwrap(),
                    c[10].parse().unwrap(),
                    c[11].parse().unwrap(),
                    c[12].parse().unwrap(),
                ],
            };
        }
    }
    (banks, risk)
}

fn load_vectors(path: &str) -> Vec<TickVec> {
    let f = File::open(path).expect("failed to open vectors.csv");
    let reader = BufReader::new(f);
    let mut vecs = Vec::new();
    for (i, line) in reader.lines().map_while(Result::ok).enumerate() {
        if i == 0 || line.is_empty() { continue; }
        let c: Vec<&str> = line.split(',').collect();
        vecs.push(TickVec {
            tick: c[0].parse().unwrap(),
            bid_px: c[1].parse().unwrap(),
            bid_qty: c[2].parse().unwrap(),
            ask_px: c[3].parse().unwrap(),
            ask_qty: c[4].parse().unwrap(),
            trade_sq: c[5].parse().unwrap(),
            order_qty: c[6].parse().unwrap(),
            kill_switch: c[7].parse().unwrap(),
            bank_swap: c[8].parse().unwrap(),
            sim_fill: c[9].parse().unwrap(),
            hw_rollback: c[10].parse().unwrap(),
            lead_mid_px: c[11].parse().unwrap(),
            liq_signed_qty: c[12].parse().unwrap(),
            exp_ml_score: c[13].parse().unwrap(),
            exp_bid_qpx: c[14].parse().unwrap(),
            exp_ask_qpx: c[15].parse().unwrap(),
            exp_bid_valid: c[16].parse().unwrap(),
            exp_ask_valid: c[17].parse().unwrap(),
            exp_cxl_bid: c[18].parse().unwrap(),
            exp_cxl_ask: c[19].parse().unwrap(),
            exp_risk_mask: c[20].parse().unwrap(),
            exp_cur_pos: c[21].parse().unwrap(),
            exp_bank_epoch: c[22].parse().unwrap(),
            exp_rollback_ev: c[23].parse().unwrap(),
        });
    }
    vecs
}

fn main() {
    let args: Vec<String> = env::args().collect();
    if args.len() < 4 {
        eprintln!("Usage: {} [--verify|--bench|--all] <banks.csv> <vectors.csv>", args[0]);
        std::process::exit(1);
    }
    let mode = &args[1];
    let (banks, risk) = load_banks(&args[2]);
    let vecs = load_vectors(&args[3]);

    let mut engine = NanowireEngine::new(banks, risk);

    if mode == "--verify" || mode == "--all" {
        let mut mismatches = 0usize;
        for v in &vecs {
            let o = engine.step(v);
            if o.ml_score != v.exp_ml_score
                || o.bid_quote_px != v.exp_bid_qpx
                || o.ask_quote_px != v.exp_ask_qpx
                || o.bid_quote_valid != v.exp_bid_valid
                || o.ask_quote_valid != v.exp_ask_valid
                || o.cancel_bid != v.exp_cxl_bid
                || o.cancel_ask != v.exp_cxl_ask
                || o.risk_reject_mask != v.exp_risk_mask
                || o.cur_pos_out != v.exp_cur_pos
                || o.bank_epoch != v.exp_bank_epoch
                || o.rollback_ev != v.exp_rollback_ev
            {
                if mismatches < 10 {
                    eprintln!("RUST MISMATCH at tick {}", v.tick);
                }
                mismatches += 1;
            }
        }
        println!("==========================================================");
        println!("  NANOWIRE TARGET-A (RUST L1-CACHE) PARITY CHECK");
        println!("==========================================================");
        println!("  Ticks Verified     : {} / {}", vecs.len(), vecs.len());
        println!("  Bit Mismatches     : {}", mismatches);
        println!("  Engine Struct Size : {} bytes (fits in L1d cache)", std::mem::size_of::<NanowireEngine>());
        println!("==========================================================");
        if mismatches != 0 {
            std::process::exit(1);
        }
    }

    if mode == "--bench" || mode == "--all" {
        engine.reset();
        const TOTAL_TICKS: usize = 10_000_000;
        let n = vecs.len();
        let t0 = Instant::now();
        let mut sink: i64 = 0;
        for i in 0..TOTAL_TICKS {
            let v = &vecs[i & (n - 1)];
            let o = engine.step(black_box(v));
            sink = sink.wrapping_add(o.bid_quote_px as i64 + o.ml_score as i64);
        }
        black_box(sink);
        let elapsed = t0.elapsed();
        let total_ns = elapsed.as_secs_f64() * 1e9;
        let avg_ns = total_ns / (TOTAL_TICKS as f64);
        let mticks = (TOTAL_TICKS as f64) / elapsed.as_secs_f64() / 1e6;

        const SAMPLES: usize = 100_000;
        let mut lats = Vec::with_capacity(SAMPLES);
        for i in 0..SAMPLES {
            let v = &vecs[i & (n - 1)];
            let s0 = Instant::now();
            let o = engine.step(black_box(v));
            black_box(o);
            lats.push(s0.elapsed().as_nanos() as u64);
        }
        lats.sort_unstable();
        let p50 = lats[SAMPLES / 2];
        let p99 = lats[(SAMPLES * 99) / 100];
        let p999 = lats[(SAMPLES * 999) / 1000];

        println!("==========================================================");
        println!("  NANOWIRE TARGET-A (RUST L1-CACHE) LATENCY BENCHMARK");
        println!("==========================================================");
        println!("  Sustained Ticks    : {} ticks in {:.2} ms", TOTAL_TICKS, elapsed.as_secs_f64() * 1e3);
        println!("  Throughput         : {:.2} M ticks/sec", mticks);
        println!("  Mean Compute Time  : {:.2} ns/tick", avg_ns);
        println!("  Sampled Timer      : P50={} ns | P99={} ns | P99.9={} ns", p50, p99, p999);
        println!("==========================================================");
    }
}
