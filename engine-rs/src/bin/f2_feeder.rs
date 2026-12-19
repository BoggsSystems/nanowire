//! AWS EC2 F2 512-bit PCIS DMA Host Feeder Daemon
//!
//! Packs Nanowire 192-bit (3-beat) wire frames into 64-byte aligned 512-bit AXI4 DMA beats
//! (2 frames per 512-bit beat) for zero-copy streaming over `/dev/xdma0_h2c_0` and
//! `/dev/xdma0_c2h_0`, and unpacks 4 x 128-bit OE cancel frames (0xC1 / 0xC2) per beat.

use std::env;
use std::fs::{self, File, OpenOptions};
use std::io::{BufRead, BufReader, BufWriter, Read, Seek, SeekFrom, Write};
use std::process::Command;
use std::time::Instant;

const SHA256_K: [u32; 64] = [
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
];

fn sha256_hex(data: &[u8]) -> String {
    let mut h: [u32; 8] = [
        0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
        0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
    ];
    let bit_len = (data.len() as u64).wrapping_mul(8);
    let mut padded = data.to_vec();
    padded.push(0x80);
    while (padded.len() % 64) != 56 {
        padded.push(0);
    }
    padded.extend_from_slice(&bit_len.to_be_bytes());

    for chunk in padded.chunks_exact(64) {
        let mut w = [0u32; 64];
        for i in 0..16 {
            w[i] = u32::from_be_bytes(chunk[i * 4..i * 4 + 4].try_into().unwrap());
        }
        for i in 16..64 {
            let s0 = w[i - 15].rotate_right(7) ^ w[i - 15].rotate_right(18) ^ (w[i - 15] >> 3);
            let s1 = w[i - 2].rotate_right(17) ^ w[i - 2].rotate_right(19) ^ (w[i - 2] >> 10);
            w[i] = w[i - 16].wrapping_add(s0).wrapping_add(w[i - 7]).wrapping_add(s1);
        }
        let [mut a, mut b, mut c, mut d, mut e, mut f, mut g, mut hh] = h;
        for i in 0..64 {
            let s1 = e.rotate_right(6) ^ e.rotate_right(11) ^ e.rotate_right(25);
            let ch = (e & f) ^ ((!e) & g);
            let temp1 = hh.wrapping_add(s1).wrapping_add(ch).wrapping_add(SHA256_K[i]).wrapping_add(w[i]);
            let s0 = a.rotate_right(2) ^ a.rotate_right(13) ^ a.rotate_right(22);
            let maj = (a & b) ^ (a & c) ^ (b & c);
            let temp2 = s0.wrapping_add(maj);
            hh = g;
            g = f;
            f = e;
            e = d.wrapping_add(temp1);
            d = c;
            c = b;
            b = a;
            a = temp1.wrapping_add(temp2);
        }
        h[0] = h[0].wrapping_add(a);
        h[1] = h[1].wrapping_add(b);
        h[2] = h[2].wrapping_add(c);
        h[3] = h[3].wrapping_add(d);
        h[4] = h[4].wrapping_add(e);
        h[5] = h[5].wrapping_add(f);
        h[6] = h[6].wrapping_add(g);
        h[7] = h[7].wrapping_add(hh);
    }

    let mut out = String::with_capacity(64);
    for word in h {
        out.push_str(&format!("{:08x}", word));
    }
    out
}

struct ShadowAuditLogger {
    path: String,
    writer: BufWriter<File>,
    agfi_id: String,
    model_crc16: String,
    seq: u64,
    c1_triggers: u64,
    c2_triggers: u64,
    c3_vetos: u64,
    c4_quotes: u64,
    c5_hedges: u64,
    prev_hash: String,
}

impl ShadowAuditLogger {
    fn new(path: &str, agfi_id: &str, model_crc16: &str) -> std::io::Result<Self> {
        let file = File::create(path)?;
        Ok(Self {
            path: path.to_string(),
            writer: BufWriter::new(file),
            agfi_id: agfi_id.to_string(),
            model_crc16: model_crc16.to_string(),
            seq: 0,
            c1_triggers: 0,
            c2_triggers: 0,
            c3_vetos: 0,
            c4_quotes: 0,
            c5_hedges: 0,
            prev_hash: "0".repeat(64),
        })
    }

    fn record_oe_frame(&mut self, ob0: u64, ob1: u64) -> std::io::Result<()> {
        let opcode = (ob0 & 0xFF) as u8;
        let symbol_id = match opcode {
            0xC1 => ((ob0 >> 8) & 0x3FF) as u16,
            0xC3 => ((ob0 >> 14) & 0x3FF) as u16,
            0xC4 => (ob1 & 0x3FF) as u16, // strike_slot for 0xC4 Quoter
            0xC5 => ((ob0 >> 8) & 0x3FF) as u16, // hedge_sym for 0xC5 Hedger
            _ => 0,
        };
        let group_id = match opcode {
            0xC2 => ((ob0 >> 8) & 0x3F) as u16,
            0xC3 => (ob1 & 0x3FF) as u16, // account_id for 0xC3 Sentinel VETO
            0xC4 => ((ob1 >> 10) & 0x3F) as u16, // group_id for 0xC4 Quoter
            0xC5 => (ob1 & 0x3F) as u16, // group_id for 0xC5 Hedger
            _ => 0,
        };
        let side_mask = match opcode {
            0xC2 => ((ob0 >> 14) & 0x3) as u8,
            0xC3 => ((ob0 >> 24) & 0x3F) as u8, // 6-bit veto reason_mask for 0xC3
            0xC5 => ((ob0 >> 18) & 0x1) as u8, // hedge_side (0=BUY, 1=SELL) for 0xC5
            _ => 0,
        };
        let hw_ts_ns = ob1;

        if opcode == 0xC1 {
            self.c1_triggers += 1;
        } else if opcode == 0xC2 {
            self.c2_triggers += 1;
        } else if opcode == 0xC3 {
            self.c3_vetos += 1;
        } else if opcode == 0xC4 {
            self.c4_quotes += 1;
        } else if opcode == 0xC5 {
            self.c5_hedges += 1;
        }

        let canonical = format!(
            "{}|{}|{}|{}|0x{:02X}|{}|{}|{}|{}",
            self.prev_hash, self.seq, self.agfi_id, self.model_crc16,
            opcode, symbol_id, group_id, side_mask, hw_ts_ns
        );
        let record_hash = sha256_hex(canonical.as_bytes());
        let line = format!(
            "{{\"seq\":{},\"agfi_id\":\"{}\",\"model_crc16\":\"{}\",\"opcode\":\"0x{:02X}\",\"symbol_id\":{},\"group_id\":{},\"side_mask\":{},\"hw_ts_ns\":{},\"prev_hash\":\"{}\",\"record_hash\":\"{}\"}}\n",
            self.seq, self.agfi_id, self.model_crc16, opcode, symbol_id, group_id, side_mask, hw_ts_ns, self.prev_hash, record_hash
        );
        self.writer.write_all(line.as_bytes())?;
        self.prev_hash = record_hash;
        self.seq += 1;
        Ok(())
    }

    fn finish(
        mut self,
        total_ticks: u64,
        p50_ns: u64,
        p99_ns: u64,
        kms_key_id: Option<&str>,
        s3_worm_uri: Option<&str>,
        worm_mode: &str,
        worm_retain_until: Option<&str>,
    ) -> std::io::Result<()> {
        self.writer.flush()?;
        drop(self.writer);

        let raw_records = fs::read(&self.path)?;
        let records_sha256 = sha256_hex(&raw_records);
        let manifest_path = format!("{}.manifest.json", self.path);
        let manifest_json = format!(
            "{{\n  \"agfi_id\": \"{}\",\n  \"model_crc16\": \"{}\",\n  \"total_ticks\": {},\n  \"total_triggers\": {},\n  \"c1_triggers\": {},\n  \"c2_triggers\": {},\n  \"c3_vetos\": {},\n  \"c4_quotes\": {},\n  \"c5_hedges\": {},\n  \"p50_ns\": {},\n  \"p99_ns\": {},\n  \"chain_head_hash\": \"{}\",\n  \"records_file\": \"{}\",\n  \"records_sha256\": \"{}\"\n}}\n",
            self.agfi_id, self.model_crc16, total_ticks, self.seq,
            self.c1_triggers, self.c2_triggers, self.c3_vetos, self.c4_quotes, self.c5_hedges, p50_ns, p99_ns,
            self.prev_hash, self.path, records_sha256
        );
        fs::write(&manifest_path, manifest_json.as_bytes())?;
        println!(
            "SHADOW_AUDIT_WRITTEN: records={} head={} manifest={}",
            self.seq, self.prev_hash, manifest_path
        );

        let mut sig_path_opt: Option<String> = None;
        if let Some(key_id) = kms_key_id {
            let sig_out = Command::new("aws")
                .args([
                    "kms", "sign",
                    "--key-id", key_id,
                    "--message-type", "RAW",
                    "--signing-algorithm", "RSASSA_PSS_SHA_256",
                    "--message", &format!("fileb://{}", manifest_path),
                    "--query", "Signature",
                    "--output", "text",
                ])
                .output()?;
            if !sig_out.status.success() {
                return Err(std::io::Error::new(
                    std::io::ErrorKind::Other,
                    format!("aws kms sign failed: {}", String::from_utf8_lossy(&sig_out.stderr)),
                ));
            }
            let sig_path = format!("{}.sig.b64", manifest_path);
            fs::write(&sig_path, &sig_out.stdout)?;
            println!("KMS_SIGNATURE_WRITTEN: {}", sig_path);
            sig_path_opt = Some(sig_path);
        }

        if let Some(s3_base) = s3_worm_uri {
            let retain_until = match worm_retain_until {
                Some(ts) => ts.to_string(),
                None => {
                    let out = Command::new("date")
                        .args(["-u", "-v+1d", "+%Y-%m-%dT%H:%M:%SZ"])
                        .output()
                        .ok()
                        .filter(|o| o.status.success())
                        .or_else(|| {
                            Command::new("date")
                                .args(["-u", "-d", "+1 day", "+%Y-%m-%dT%H:%M:%SZ"])
                                .output()
                                .ok()
                                .filter(|o| o.status.success())
                        });
                    match out {
                        Some(o) => String::from_utf8_lossy(&o.stdout).trim().to_string(),
                        None => "2026-12-20T00:00:00Z".to_string(),
                    }
                }
            };
            let stripped = s3_base.trim_start_matches("s3://").trim_end_matches('/');
            let (bucket, prefix) = match stripped.find('/') {
                Some(idx) => (&stripped[..idx], &stripped[idx + 1..]),
                None => (stripped, ""),
            };
            let mut files = vec![self.path.clone(), manifest_path.clone()];
            if let Some(sp) = sig_path_opt {
                files.push(sp);
            }
            for f in files {
                let fname = std::path::Path::new(&f)
                    .file_name()
                    .and_then(|n| n.to_str())
                    .unwrap_or("audit.bin");
                let key = if prefix.is_empty() {
                    fname.to_string()
                } else {
                    format!("{}/{}", prefix, fname)
                };
                let cp_out = Command::new("aws")
                    .args([
                        "s3api", "put-object",
                        "--bucket", bucket,
                        "--key", &key,
                        "--body", &f,
                        "--object-lock-mode", worm_mode,
                        "--object-lock-retain-until-date", &retain_until,
                    ])
                    .output()?;
                if !cp_out.status.success() {
                    return Err(std::io::Error::new(
                        std::io::ErrorKind::Other,
                        format!("aws s3api put-object failed: {}", String::from_utf8_lossy(&cp_out.stderr)),
                    ));
                }
                println!("S3_WORM_ARCHIVED: s3://{}/{} (mode={}, retain_until={})", bucket, key, worm_mode, retain_until);
            }
        }
        Ok(())
    }
}

fn extract_json_str<'a>(line: &'a str, key: &str) -> Option<&'a str> {
    let pat = format!("\"{}\":\"", key);
    let start = line.find(&pat)? + pat.len();
    let rest = &line[start..];
    let end = rest.find('"')?;
    Some(&rest[..end])
}

fn extract_json_u64(line: &str, key: &str) -> Option<u64> {
    let pat = format!("\"{}\":", key);
    let start = line.find(&pat)? + pat.len();
    let rest = line[start..].trim_start();
    let end = rest.find(|c: char| !c.is_ascii_digit()).unwrap_or(rest.len());
    rest[..end].parse::<u64>().ok()
}

fn verify_audit(audit_in: &str) -> Result<(), String> {
    let file = File::open(audit_in).map_err(|e| format!("open {}: {}", audit_in, e))?;
    let reader = BufReader::new(file);
    let mut expected_prev = "0".repeat(64);
    let mut expected_seq = 0u64;

    for (idx, line_res) in reader.lines().enumerate() {
        let line = line_res.map_err(|e| format!("read line {}: {}", idx, e))?;
        if line.trim().is_empty() {
            continue;
        }
        let seq = extract_json_u64(&line, "seq").ok_or_else(|| format!("line {}: missing seq", idx))?;
        let agfi_id = extract_json_str(&line, "agfi_id").ok_or_else(|| format!("line {}: missing agfi_id", idx))?;
        let model_crc16 = extract_json_str(&line, "model_crc16").ok_or_else(|| format!("line {}: missing model_crc16", idx))?;
        let opcode = extract_json_str(&line, "opcode").ok_or_else(|| format!("line {}: missing opcode", idx))?;
        let symbol_id = extract_json_u64(&line, "symbol_id").ok_or_else(|| format!("line {}: missing symbol_id", idx))?;
        let group_id = extract_json_u64(&line, "group_id").ok_or_else(|| format!("line {}: missing group_id", idx))?;
        let side_mask = extract_json_u64(&line, "side_mask").ok_or_else(|| format!("line {}: missing side_mask", idx))?;
        let hw_ts_ns = extract_json_u64(&line, "hw_ts_ns").ok_or_else(|| format!("line {}: missing hw_ts_ns", idx))?;
        let prev_hash = extract_json_str(&line, "prev_hash").ok_or_else(|| format!("line {}: missing prev_hash", idx))?;
        let record_hash = extract_json_str(&line, "record_hash").ok_or_else(|| format!("line {}: missing record_hash", idx))?;

        if seq != expected_seq {
            return Err(format!("line {}: seq mismatch (got {}, expected {})", idx, seq, expected_seq));
        }
        if prev_hash != expected_prev {
            return Err(format!("line {}: prev_hash mismatch", idx));
        }
        let canonical = format!(
            "{}|{}|{}|{}|{}|{}|{}|{}|{}",
            prev_hash, seq, agfi_id, model_crc16, opcode, symbol_id, group_id, side_mask, hw_ts_ns
        );
        let computed = sha256_hex(canonical.as_bytes());
        if computed != record_hash {
            return Err(format!("line {}: record_hash tampered (computed {}, got {})", idx, computed, record_hash));
        }
        expected_prev = record_hash.to_string();
        expected_seq += 1;
    }

    let raw = fs::read(audit_in).map_err(|e| format!("read {}: {}", audit_in, e))?;
    let records_sha256 = sha256_hex(&raw);
    let manifest_path = format!("{}.manifest.json", audit_in);
    if let Ok(m_str) = fs::read_to_string(&manifest_path) {
        let compact: String = m_str.chars().filter(|c| !c.is_whitespace()).collect();
        let m_head = extract_json_str(&compact, "chain_head_hash")
            .ok_or_else(|| "manifest missing chain_head_hash".to_string())?;
        let m_sha = extract_json_str(&compact, "records_sha256")
            .ok_or_else(|| "manifest missing records_sha256".to_string())?;
        if m_head != expected_prev {
            return Err(format!("manifest chain_head_hash mismatch ({} != {})", m_head, expected_prev));
        }
        if m_sha != records_sha256 {
            return Err(format!("manifest records_sha256 mismatch ({} != {})", m_sha, records_sha256));
        }
    }

    println!(
        "AUDIT_CHAIN_VERIFIED: records={} head={} records_sha256={}",
        expected_seq, expected_prev, records_sha256
    );
    Ok(())
}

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

fn run_benchmark(
    ticks: usize,
    audit_out: Option<&str>,
    agfi_id: &str,
    model_crc16: &str,
    kms_key_id: Option<&str>,
    s3_worm_uri: Option<&str>,
    worm_mode: &str,
    worm_retain_until: Option<&str>,
) {
    assert_eq!(
        sha256_hex(b"abc"),
        "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    );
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

    if let Some(out_path) = audit_out {
        let mut logger = ShadowAuditLogger::new(out_path, agfi_id, model_crc16)
            .expect("failed to create shadow audit log");
        logger.record_oe_frame(f0.0, f0.1).expect("failed to write 0xC1 record");
        logger.record_oe_frame(f1.0, f1.1).expect("failed to write 0xC2 record");
        logger
            .finish(ticks as u64, p50, p99, kms_key_id, s3_worm_uri, worm_mode, worm_retain_until)
            .expect("failed to finalize shadow audit manifest");
    }
}

fn run_xdma(
    h2c_path: &str,
    c2h_path: &str,
    count: usize,
    audit_out: Option<&str>,
    agfi_id: &str,
    model_crc16: &str,
    kms_key_id: Option<&str>,
    s3_worm_uri: Option<&str>,
    worm_mode: &str,
    worm_retain_until: Option<&str>,
) -> std::io::Result<()> {
    let mut h2c = OpenOptions::new().write(true).open(h2c_path)?;
    let mut c2h = OpenOptions::new().read(true).open(c2h_path)?;
    let mut logger = match audit_out {
        Some(p) => Some(ShadowAuditLogger::new(p, agfi_id, model_crc16)?),
        None => None,
    };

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
                    if let Some(ref mut l) = logger {
                        l.record_oe_frame(ob0, ob1)?;
                    }
                }
            }
        }
    }
    if let Some(l) = logger {
        l.finish(count as u64, 0, 0, kms_key_id, s3_worm_uri, worm_mode, worm_retain_until)?;
    }
    Ok(())
}

#[cfg(target_os = "linux")]
mod bar4_sysfs {
    use super::*;
    use std::os::unix::io::AsRawFd;

    extern "C" {
        fn mmap(addr: *mut u8, len: usize, prot: i32, flags: i32, fd: i32, offset: isize) -> *mut u8;
        fn munmap(addr: *mut u8, len: usize) -> i32;
    }

    const PROT_READ_WRITE: i32 = 0x3;
    const MAP_SHARED: i32 = 0x1;

    fn discover_f2_pci() -> std::io::Result<String> {
        for entry in fs::read_dir("/sys/bus/pci/devices")? {
            let entry = entry?;
            let p = entry.path();
            let v = fs::read_to_string(p.join("vendor")).unwrap_or_default();
            let d = fs::read_to_string(p.join("device")).unwrap_or_default();
            if v.trim() == "0x1d0f" && d.trim() == "0xf010" {
                if let Some(name) = p.file_name().and_then(|n| n.to_str()) {
                    return Ok(name.to_string());
                }
            }
        }
        Err(std::io::Error::new(
            std::io::ErrorKind::NotFound,
            "No AWS F2 FPGA (0x1d0f:0xf010) found in /sys/bus/pci/devices",
        ))
    }

    #[inline(always)]
    unsafe fn bar_read32(base: *mut u8, off: usize) -> u32 {
        std::ptr::read_volatile(base.add(off) as *const u32)
    }

    #[inline(always)]
    unsafe fn bar_write32(base: *mut u8, off: usize, val: u32) {
        std::ptr::write_volatile(base.add(off) as *mut u32, val);
    }

    #[inline(always)]
    unsafe fn bar_write_beat512(base: *mut u8, off: usize, beat: &DmaBeat512) {
        let words = beat.bytes.as_ptr() as *const u64;
        let dst = base.add(off) as *mut u64;
        for w in 0..8 {
            std::ptr::write_volatile(dst.add(w), *words.add(w));
        }
    }

    pub fn run_bar4(
        pci_dev: Option<&str>,
        ticks: usize,
        audit_out: Option<&str>,
        agfi_id: &str,
        model_crc16: &str,
        kms_key_id: Option<&str>,
        s3_worm_uri: Option<&str>,
        worm_mode: &str,
        worm_retain_until: Option<&str>,
    ) -> std::io::Result<()> {
        let dev = match pci_dev {
            Some(d) => d.to_string(),
            None => discover_f2_pci()?,
        };
        let sys_dir = format!("/sys/bus/pci/devices/{}", dev);
        let r0_file = OpenOptions::new().read(true).write(true).open(format!("{}/resource0", sys_dir))?;
        let r4_path = if std::path::Path::new(&format!("{}/resource4_wc", sys_dir)).exists() {
            format!("{}/resource4_wc", sys_dir)
        } else {
            format!("{}/resource4", sys_dir)
        };
        let r4_file = OpenOptions::new().read(true).write(true).open(&r4_path)?;

        let map_len = 64 * 1024;
        let bar0 = unsafe { mmap(std::ptr::null_mut(), map_len, PROT_READ_WRITE, MAP_SHARED, r0_file.as_raw_fd(), 0) };
        if bar0 as isize == -1 {
            return Err(std::io::Error::last_os_error());
        }
        let bar4 = unsafe { mmap(std::ptr::null_mut(), map_len, PROT_READ_WRITE, MAP_SHARED, r4_file.as_raw_fd(), 0) };
        if bar4 as isize == -1 {
            unsafe { munmap(bar0, map_len) };
            return Err(std::io::Error::last_os_error());
        }

        let ocl_magic = unsafe { bar_read32(bar0, 0x1030) };
        let pcis_magic = unsafe { bar_read32(bar4, 0x1000) };
        if ocl_magic != 0x4E574632 || pcis_magic != 0x4E57444D {
            unsafe { munmap(bar4, map_len); munmap(bar0, map_len); }
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                format!("Unexpected magic on {}: OCL=0x{:08X} PCIS=0x{:08X}", dev, ocl_magic, pcis_magic),
            ));
        }
        println!("F2_BAR4_READY: dev={} OCL=0x{:08X} PCIS=0x{:08X}", dev, ocl_magic, pcis_magic);

        // Configure FULL_SHIELD, stage/commit/swap Bank 1, provision NVDA Slot 10
        unsafe {
            bar_write32(bar0, 0x0000, 0x00000002);
            for idx in 0..4u32 {
                let sel = (4 << 9) | (4 << 6) | (4 << 3) | ((idx & 3) << 1) | 1;
                bar_write32(bar0, 0x0024, sel);
                bar_write32(bar0, 0x0028, (((-1i16 as u16) as u32) << 16) | ((-1i16 as u16) as u32));
                bar_write32(bar0, 0x002C, ((-30i16 as u16) as u32) << 16);
                bar_write32(bar0, 0x0030, (-30i16 as u16) as u32);
                bar_write32(bar0, 0x0034, 30u32);
            }
            let mut crc: u16 = 0;
            for _ in 0..4 {
                crc ^= (-1i16 as u16) ^ (-1i16 as u16) ^ 0 ^ (-30i16 as u16) ^ (-30i16 as u16) ^ 0 ^ 30u16;
            }
            bar_write32(bar0, 0x0020, ((crc as u32) << 16) | (1 << 3) | 1);
            bar_write32(bar0, 0x0020, 0x2);
            bar_write32(bar0, 0x0040, 10 | (1 << 10) | (2 << 12));
            bar_write32(bar0, 0x004C, 1 | (1 << 6) | (255 << 8));
            bar_write32(bar0, 0x0048, 770010);
        }

        let mut logger = match audit_out {
            Some(p) => Some(ShadowAuditLogger::new(p, agfi_id, model_crc16)?),
            None => None,
        };

        // Post CLI_NEW Bid on slot 0
        let mut init_beat = DmaBeat512::zero();
        let c_b0: u64 = 0x02u64 | (5001u64 << 16) | (1000u64 << 48);
        let c_b1: u64 = 10u64;
        init_beat.pack_slot(0, c_b0, c_b1, 0);
        unsafe { bar_write_beat512(bar4, 0, &init_beat); }

        let mut sweep_beat = DmaBeat512::zero();
        let (s0, s1, s2) = pack_md_frame(0, 1000, 10, 1002, 10, 0, 5, 1001, 0);
        sweep_beat.pack_slot(0, s0, s1, s2);
        let (s3, s4, s5) = pack_md_frame(10, 1000, 10, 1002, 10, 0, 5, 1001, 0);
        sweep_beat.pack_slot(1, s3, s4, s5);

        let mut trig_beat = DmaBeat512::zero();
        let (t0, t1, t2) = pack_md_frame(0, 1000, 10, 1002, 10, 0, 5, 990, 0);
        trig_beat.pack_slot(0, t0, t1, t2);
        let (t3, t4, t5) = pack_md_frame(10, 1000, 10, 1002, 10, 0, 5, 1015, 0);
        trig_beat.pack_slot(1, t3, t4, t5);

        let n_beats = (ticks + 1) / 2;
        let mut lats = Vec::with_capacity(n_beats);
        let mut c1_cnt = 0u64;
        let mut c2_cnt = 0u64;
        let mut c3_cnt = 0u64;
        let mut c4_cnt = 0u64;
        let mut c5_cnt = 0u64;
        let t_start = Instant::now();

        for b in 0..n_beats {
            let src = if b % 100 == 0 { &trig_beat } else { &sweep_beat };
            let tb = Instant::now();
            unsafe { bar_write_beat512(bar4, 0, src); }
            lats.push(tb.elapsed().as_nanos() as u64);
            if b % 16 == 15 {
                unsafe {
                    let mut cnt = bar_read32(bar0, 0x1018);
                    while cnt >= 2 {
                        let lo0 = bar_read32(bar0, 0x1010) as u64;
                        let hi0 = bar_read32(bar0, 0x1014) as u64;
                        let lo1 = bar_read32(bar0, 0x1010) as u64;
                        let hi1 = bar_read32(bar0, 0x1014) as u64;
                        let ob0 = (hi0 << 32) | lo0;
                        let ob1 = (hi1 << 32) | lo1;
                        let op = (ob0 & 0xFF) as u8;
                        if op == 0xC1 { c1_cnt += 1; }
                        else if op == 0xC2 { c2_cnt += 1; }
                        else if op == 0xC3 { c3_cnt += 1; }
                        else if op == 0xC4 { c4_cnt += 1; }
                        else if op == 0xC5 { c5_cnt += 1; }
                        if op == 0xC1 || op == 0xC2 || op == 0xC3 || op == 0xC4 || op == 0xC5 {
                            if let Some(ref mut l) = logger {
                                l.record_oe_frame(ob0, ob1)?;
                            }
                        }
                        cnt = bar_read32(bar0, 0x1018);
                    }
                }
            }
        }
        std::thread::sleep(std::time::Duration::from_micros(50));
        unsafe {
            let mut cnt = bar_read32(bar0, 0x1018);
            while cnt >= 2 {
                let lo0 = bar_read32(bar0, 0x1010) as u64;
                let hi0 = bar_read32(bar0, 0x1014) as u64;
                let lo1 = bar_read32(bar0, 0x1010) as u64;
                let hi1 = bar_read32(bar0, 0x1014) as u64;
                let ob0 = (hi0 << 32) | lo0;
                let ob1 = (hi1 << 32) | lo1;
                let op = (ob0 & 0xFF) as u8;
                if op == 0xC1 { c1_cnt += 1; }
                else if op == 0xC2 { c2_cnt += 1; }
                else if op == 0xC3 { c3_cnt += 1; }
                else if op == 0xC4 { c4_cnt += 1; }
                else if op == 0xC5 { c5_cnt += 1; }
                if op == 0xC1 || op == 0xC2 || op == 0xC3 || op == 0xC4 || op == 0xC5 {
                    if let Some(ref mut l) = logger {
                        l.record_oe_frame(ob0, ob1)?;
                    }
                }
                cnt = bar_read32(bar0, 0x1018);
            }
        }

        let elapsed = t_start.elapsed().as_secs_f64();
        let hw_rx = unsafe { bar_read32(bar4, 0x1008) };
        let hw_oe = unsafe { bar_read32(bar4, 0x100C) };
        unsafe { munmap(bar4, map_len); munmap(bar0, map_len); }

        lats.sort_unstable();
        let p50 = lats[lats.len() / 2];
        let p99 = lats[(lats.len() * 99) / 100];
        let mtps = ((n_beats * 2) as f64 / elapsed) / 1e6;
        println!(
            "F2_FEEDER_BAR4 PASS: ticks={} hw_rx={} hw_oe={} | {:.2} M ticks/sec | P50={} ns P99={} ns | 0xC1={} 0xC2={} 0xC3={} 0xC4={} 0xC5={}",
            n_beats * 2, hw_rx, hw_oe, mtps, p50, p99, c1_cnt, c2_cnt, c3_cnt, c4_cnt, c5_cnt
        );
        if let Some(l) = logger {
            l.finish((n_beats * 2) as u64, p50, p99, kms_key_id, s3_worm_uri, worm_mode, worm_retain_until)?;
        }
        Ok(())
    }
}

#[cfg(not(target_os = "linux"))]
mod bar4_sysfs {
    pub fn run_bar4(
        _pci_dev: Option<&str>,
        _ticks: usize,
        _audit_out: Option<&str>,
        _agfi_id: &str,
        _model_crc16: &str,
        _kms_key_id: Option<&str>,
        _s3_worm_uri: Option<&str>,
        _worm_mode: &str,
        _worm_retain_until: Option<&str>,
    ) -> std::io::Result<()> {
        Err(std::io::Error::new(
            std::io::ErrorKind::Unsupported,
            "--mode bar4 requires Linux sysfs PCIe (/sys/bus/pci/devices/*/resource4_wc) on AWS EC2 F2",
        ))
    }
}

fn main() {
    let args: Vec<String> = env::args().collect();
    let mut mode = "benchmark".to_string();
    let mut ticks: usize = 1_000_000;
    let mut h2c = "/dev/xdma0_h2c_0".to_string();
    let mut c2h = "/dev/xdma0_c2h_0".to_string();
    let mut audit_out: Option<String> = None;
    let mut audit_in: Option<String> = None;
    let mut agfi_id = "agfi-unregistered".to_string();
    let mut model_crc16 = "0x0000".to_string();
    let mut kms_key_id: Option<String> = None;
    let mut s3_worm_uri: Option<String> = None;
    let mut pci_dev: Option<String> = None;
    let mut worm_mode = "GOVERNANCE".to_string();
    let mut worm_retain_until: Option<String> = None;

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
            "--audit-out" if i + 1 < args.len() => {
                audit_out = Some(args[i + 1].clone());
                i += 2;
            }
            "--audit-in" if i + 1 < args.len() => {
                audit_in = Some(args[i + 1].clone());
                i += 2;
            }
            "--agfi-id" if i + 1 < args.len() => {
                agfi_id = args[i + 1].clone();
                i += 2;
            }
            "--model-crc16" if i + 1 < args.len() => {
                model_crc16 = args[i + 1].clone();
                i += 2;
            }
            "--kms-key-id" if i + 1 < args.len() => {
                kms_key_id = Some(args[i + 1].clone());
                i += 2;
            }
            "--s3-worm-uri" if i + 1 < args.len() => {
                s3_worm_uri = Some(args[i + 1].clone());
                i += 2;
            }
            "--pci-dev" if i + 1 < args.len() => {
                pci_dev = Some(args[i + 1].clone());
                i += 2;
            }
            "--worm-mode" if i + 1 < args.len() => {
                worm_mode = args[i + 1].clone();
                i += 2;
            }
            "--worm-retain-until" if i + 1 < args.len() => {
                worm_retain_until = Some(args[i + 1].clone());
                i += 2;
            }
            _ => i += 1,
        }
    }

    match mode.as_str() {
        "benchmark" => run_benchmark(
            ticks,
            audit_out.as_deref(),
            &agfi_id,
            &model_crc16,
            kms_key_id.as_deref(),
            s3_worm_uri.as_deref(),
            &worm_mode,
            worm_retain_until.as_deref(),
        ),
        "bar4" => {
            if let Err(e) = bar4_sysfs::run_bar4(
                pci_dev.as_deref(),
                ticks,
                audit_out.as_deref(),
                &agfi_id,
                &model_crc16,
                kms_key_id.as_deref(),
                s3_worm_uri.as_deref(),
                &worm_mode,
                worm_retain_until.as_deref(),
            ) {
                eprintln!("BAR4 error: {}", e);
                std::process::exit(1);
            }
        }
        "xdma" => {
            if let Err(e) = run_xdma(
                &h2c,
                &c2h,
                ticks,
                audit_out.as_deref(),
                &agfi_id,
                &model_crc16,
                kms_key_id.as_deref(),
                s3_worm_uri.as_deref(),
                &worm_mode,
                worm_retain_until.as_deref(),
            ) {
                eprintln!("XDMA error: {}", e);
                std::process::exit(1);
            }
        }
        "verify-audit" => {
            let path = audit_in.as_deref().unwrap_or_else(|| {
                eprintln!("--audit-in <path> is required for --mode verify-audit");
                std::process::exit(1);
            });
            if let Err(e) = verify_audit(path) {
                eprintln!("AUDIT_CHAIN_FAILED: {}", e);
                std::process::exit(1);
            }
        }
        other => {
            eprintln!("Unknown --mode {} (use benchmark, bar4, xdma, or verify-audit)", other);
            std::process::exit(1);
        }
    }
}
