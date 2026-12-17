//! AWS EC2 F2 512-bit PCIS DMA Host Feeder Daemon
//!
//! Packs Nanowire 192-bit (3-beat) wire frames into 64-byte aligned 512-bit AXI4 DMA beats
//! (2 frames per 512-bit beat) for zero-copy streaming over `/dev/xdma0_h2c_0` and
//! `/dev/xdma0_c2h_0`, and unpacks 4 x 128-bit OE cancel frames (0xC1 / 0xC2) per beat.

use std::env;
use std::fs::OpenOptions;
use std::io::{Read, Seek, SeekFrom, Write};
use std::time::Instant;

#[repr(C, align(64))]
#[derive(Clone, Copy)]
struct DmaBeat512 {
    bytes: [u8; 64],
}

impl DmaBeat512 {
    #[inline(always)]
    fn zero() -> Self {
        Self { bytes: [0u8; 64] }
    }

    #[inline(always)]
    fn pack_slot(&mut self, slot: usize, b0: u64, b1: u64, b2: u64) {
        let base = slot * 32;
        self.bytes[base..base + 8].copy_from_slice(&b0.to_le_bytes());
        self.bytes[base + 8..base + 16].copy_from_slice(&b1.to_le_bytes());
        self.bytes[base + 16..base + 24].copy_from_slice(&b2.to_le_bytes());
    }

    #[inline(always)]
    fn unpack_oe_slot(&self, slot: usize) -> Option<(u64, u64)> {
        let base = slot * 16;
        let b0 = u64::from_le_bytes(self.bytes[base..base + 8].try_into().ok()?);
        if (b0 & 0xFF) == 0 {
            return None;
        }
        let b1 = u64::from_le_bytes(self.bytes[base + 8..base + 16].try_into().ok()?);
        Some((b0, b1))
    }
}

#[inline(always)]
fn pack_md_frame(
    sym_id: u16,
    bid_px: i16,
    bid_qty: i16,
    ask_px: i16,
    ask_qty: i16,
    tsq: i16,
    oqty: i16,
    lead_mid: i16,
    liq_sq: i16,
) -> (u64, u64, u64) {
    let b0 = 0x01u64
        | (((sym_id & 7) as u64) << 8)
        | (((bid_px as u16) as u64) << 16)
        | (((bid_qty as u16) as u64) << 32)
        | (((ask_px as u16) as u64) << 48);
    let b1 = ((ask_qty as u16) as u64)
        | (((tsq as u16) as u64) << 16)
        | (((oqty as u16) as u64) << 32)
        | (((lead_mid as u16) as u64) << 48);
    let b2 = ((liq_sq as u16) as u64) | ((((sym_id >> 3) & 0x7F) as u64) << 16);
    (b0, b1, b2)
}

fn run_benchmark(ticks: usize) {
    let n_beats = (ticks + 1) / 2;
    let mut ring = vec![DmaBeat512::zero(); n_beats];
    let mut latencies_ns = Vec::with_capacity(n_beats);

    let t_start = Instant::now();
    for b in 0..n_beats {
        let t0 = Instant::now();
        let sym0 = (b * 2) as u16 & 0x3FF;
        let sym1 = (b * 2 + 1) as u16 & 0x3FF;
        let (b0, b1, b2) = pack_md_frame(sym0, 1000, 10, 1002, 10, 0, 5, 1001, 0);
        ring[b].pack_slot(0, b0, b1, b2);
        if b * 2 + 1 < ticks {
            let (c0, c1, c2) = pack_md_frame(sym1, 1000, 10, 1002, 10, 0, 5, 1015, 0);
            ring[b].pack_slot(1, c0, c1, c2);
        }
        latencies_ns.push(t0.elapsed().as_nanos() as u64);
    }
    let elapsed = t_start.elapsed().as_secs_f64();

    // Verify bit-exact OE cancel unpacking on a 512-bit C2H beat carrying 0xC1 + 0xC2
    let mut c2h = DmaBeat512::zero();
    let c1_b0: u64 = 0xC1u64 | (0u64 << 8);
    let c2_b0: u64 = 0xC2u64 | (1u64 << 8) | (2u64 << 14) | (38u64 << 32);
    c2h.bytes[0..8].copy_from_slice(&c1_b0.to_le_bytes());
    c2h.bytes[8..16].copy_from_slice(&1700000000000000000u64.to_le_bytes());
    c2h.bytes[16..24].copy_from_slice(&c2_b0.to_le_bytes());
    c2h.bytes[24..32].copy_from_slice(&1700000000000000024u64.to_le_bytes());

    let f0 = c2h.unpack_oe_slot(0).expect("missing 0xC1 frame");
    let f1 = c2h.unpack_oe_slot(1).expect("missing 0xC2 frame");
    assert_eq!(f0.0 & 0xFF, 0xC1);
    assert_eq!(f1.0 & 0xFF, 0xC2);
    assert_eq!((f1.0 >> 8) & 0x3F, 1);
    assert_eq!((f1.0 >> 14) & 0x3, 2);

    latencies_ns.sort_unstable();
    let p50 = latencies_ns[latencies_ns.len() / 2];
    let p99 = latencies_ns[(latencies_ns.len() * 99) / 100];
    let mtps = (ticks as f64 / elapsed) / 1e6;
    println!(
        "F2_FEEDER_BENCHMARK PASS: ticks={} beats={} | {:.2} M ticks/sec ({:.2} ns/tick) | pack_beat P50={} ns P99={} ns | 0xC1/0xC2 unpack verified",
        ticks,
        n_beats,
        mtps,
        (elapsed * 1e9) / ticks as f64,
        p50,
        p99
    );
}

fn run_xdma(h2c_path: &str, c2h_path: &str, count: usize) -> std::io::Result<()> {
    let mut h2c = OpenOptions::new().write(true).open(h2c_path)?;
    let mut c2h = OpenOptions::new().read(true).open(c2h_path)?;

    // Read PCIS status beat at 0x1000
    c2h.seek(SeekFrom::Start(0x1000))?;
    let mut st = DmaBeat512::zero();
    c2h.read_exact(&mut st.bytes)?;
    let magic = u32::from_le_bytes(st.bytes[0..4].try_into().unwrap());
    println!("XDMA Status Magic: 0x{:08X}", magic);

    let mut beat = DmaBeat512::zero();
    let (b0, b1, b2) = pack_md_frame(0, 1000, 10, 1002, 10, 0, 5, 990, 0);
    beat.pack_slot(0, b0, b1, b2);
    for i in 0..count {
        h2c.seek(SeekFrom::Start(0))?;
        h2c.write_all(&beat.bytes)?;
        if i % 1024 == 0 {
            c2h.seek(SeekFrom::Start(0))?;
            let mut rx = DmaBeat512::zero();
            c2h.read_exact(&mut rx.bytes)?;
            for s in 0..4 {
                if let Some((ob0, ob1)) = rx.unpack_oe_slot(s) {
                    println!("OE Cancel: opcode=0x{:02X} ts={}", ob0 & 0xFF, ob1);
                }
            }
        }
    }
    Ok(())
}

fn main() {
    let args: Vec<String> = env::args().collect();
    let mut mode = "benchmark".to_string();
    let mut ticks: usize = 1_000_000;
    let mut h2c = "/dev/xdma0_h2c_0".to_string();
    let mut c2h = "/dev/xdma0_c2h_0".to_string();

    let mut i = 1;
    while i < args.len() {
        match args[i].as_str() {
            "--mode" if i + 1 < args.len() => {
                mode = args[i + 1].clone();
                i += 2;
            }
            "--ticks" if i + 1 < args.len() => {
                ticks = args[i + 1].parse().unwrap_or(1_000_000);
                i += 2;
            }
            "--h2c" if i + 1 < args.len() => {
                h2c = args[i + 1].clone();
                i += 2;
            }
            "--c2h" if i + 1 < args.len() => {
                c2h = args[i + 1].clone();
                i += 2;
            }
            _ => i += 1,
        }
    }

    match mode.as_str() {
        "benchmark" => run_benchmark(ticks),
        "xdma" => {
            if let Err(e) = run_xdma(&h2c, &c2h, ticks) {
                eprintln!("XDMA error: {}", e);
                std::process::exit(1);
            }
        }
        other => {
            eprintln!("Unknown --mode {} (use benchmark or xdma)", other);
            std::process::exit(1);
        }
    }
}
