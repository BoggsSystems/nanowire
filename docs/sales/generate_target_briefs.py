#!/usr/bin/env python3
"""Generate 26 bespoke 1-page Nanowire ABM target brief PDFs."""

import pathlib
import re
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parents[3]
SALES_DIR = pathlib.Path(__file__).resolve().parent
OUT_DIR = SALES_DIR / "target_briefs"
RENDER_SCRIPT = ROOT / ".agents/skills/executive-dossier-pdf/scripts/render_dossier_pdf.py"
PYTHON = ROOT / ".venv/bin/python3"

FIRMS = [
    ("W1", 1, "Keyrock", "Brussels / London", "eu-west-1 + us-east-1", "Deribit, Paradigm, Coinbase, Kraken", "Tier 1/2 ($200K–$350K)", 275000, "Jeremy De Groodt", "Co-Founder & CTO", "Multi-venue options + spot LP; 48h eu-west-1 Shadow Audit proves Deribit-vs-Perp markout lift", "options"),
    ("W1", 2, "Portofino Technologies", "Zug / London", "eu-west-1 + us-east-1", "Coinbase, Kraken, Deribit, Binance", "Tier 1/2 ($200K–$350K)", 275000, "Léonard Lancia", "Co-Founder & CEO", "Ex-Citadel engineers; appreciates 512-bit PCIS DMA rigor + zero-pause Twin-Bank GBDT hot-swap", "cto"),
    ("W1", 3, "Selini Capital", "London / NYC", "eu-west-1 + us-east-1", "Deribit, Paradigm, OKX, Bybit", "Tier 1 ($180K–$250K)", 225000, "Jordi Alexander", "Founder, CEO & CIO", "Pure vol/derivatives desk; Twin-Bank CRC-16 swap + 0xC2 Call/Put Shield tailored for vol spikes", "options"),
    ("W1", 4, "FalconX (incl. Arbelos Markets)", "San Mateo / Chicago / London", "us-east-1 + eu-west-1", "Deribit, Paradigm, CME, Coinbase", "Tier 2 ($350K–$450K)", 400000, "Joshua Lim", "Global Co-Head of Markets", "Massive institutional options RFQ + Arbelos vol book; AWS EDP draw + KMS-signed audit logs", "options"),
    ("W1", 5, "Efficient Frontier", "Tel Aviv / Global", "eu-west-1 + us-east-1", "Kraken, Coinbase, Deribit, Binance", "Tier 1 ($180K–$225K)", 200000, "Alon Elmaliah", "Co-Founder & CTO", "Lean engineering-led MM; ideal first design partner for 48h VPC Shadow Audit + AWS Marketplace PO", "cto"),
    ("W1", 6, "GSR", "London / NYC / Zug", "eu-west-1 + us-east-1", "Deribit, Paradigm, Coinbase, Kraken", "Tier 2 ($300K–$400K)", 350000, "Rich Rosenblum", "Co-CEO", "Veteran institutional LP; S3 Object Lock WORM + CloudTrail satisfies Risk & Compliance fast", "cro"),
    ("W1", 7, "B2C2", "London / Jersey City", "eu-west-1 + us-east-1", "Deribit, Paradigm, CME, Spot ECNs", "Tier 2 ($300K–$400K)", 350000, "Simon Heinrich", "Chief Information Officer", "Prime/OTC dealer hedging on lit books; Smart Asymmetric Shield preserves benign FIFO queue", "cto"),
    ("W1", 8, "Galaxy Digital Trading", "NYC / London", "us-east-1 + eu-west-1", "Deribit, Paradigm, CME, Coinbase", "Tier 2 ($350K–$450K)", 400000, "Rob Cornish", "Chief Technology Officer", "Public-company governance; SHA-256 + AWS KMS-attested Shadow Report is built for their CRO", "cro"),
    ("W1", 9, "Nonco", "NYC / LATAM", "us-east-1", "Coinbase, Kraken, Binance, OTC", "Tier 1 ($180K–$250K)", 225000, "Caue Teixeira", "CTO", "High-volume US/LATAM LP; direct us-east-1 co-location alongside Coinbase & Kraken", "cto"),
    ("W1", 10, "Wintermute", "London / Singapore", "eu-west-1", "Deribit, Paradigm, Coinbase, Binance", "Tier 2 ($350K–$500K)", 450000, "Harro Mantel", "CTO", "Dominant LP; pitch encrypted AGFI pilot in eu-west-1 leading to IEEE 1735 / 0xC2 IP license", "options"),
    ("W1", 11, "Flow Traders Digital", "Amsterdam / NYC", "eu-west-1 + us-east-1", "Deribit, CME, Coinbase, ETPs", "Tier 2 ($350K–$450K)", 400000, "Owain Lloyd", "CTO & Executive Director", "Bridges IBIT/ETH ETF options + Deribit; instant VPC pilot using recorded CME/Deribit captures", "options"),
    ("W1", 12, "DV Chain (DV Trading)", "Chicago", "us-east-1", "Coinbase, Kraken, Deribit, CME", "Tier 1/2 ($200K–$300K)", 250000, "Garrett See", "CEO & Co-Founder", "Pragmatic Chicago prop MM; fast Shadow-Mode evaluation in us-east-1 with zero CapEx", "cto"),
    ("W2", 13, "Hidden Road", "NYC / London", "us-east-1 + eu-west-1", "Prime Clearing / Deribit", "Tier 2 ($350K–$450K)", 400000, "Marc Asch", "Founder & CEO", "Prime broker risk firewall; KMS-signed + S3 WORM hardware logs align with prime clearing audits", "cro"),
    ("W2", 14, "Laser Digital (Nomura)", "Zurich / Dubai", "eu-west-1", "Deribit, Paradigm, CME", "Tier 2 ($350K–$400K)", 375000, "Jez Mohideen", "Co-Founder & CEO", "Bank-backed digital desk; AWS Marketplace Private Offer bypasses lengthy Nomura vendor onboarding", "cro"),
    ("W2", 15, "Marex Digital Assets", "London / Chicago", "eu-west-1 + us-east-1", "Deribit, CME", "Tier 1/2 ($250K–$350K)", 300000, "Mehdi Mlaiki", "Head of Trading / Co-Head of Derivatives Engine", "Clearing/derivatives LP; pre-trade hardware kill-switch + Shadow Audit proof", "cro"),
    ("W2", 16, "Cumberland (DRW Crypto)", "Chicago / London", "us-east-1 + eu-west-1", "Deribit, CME, Coinbase, Kraken", "Tier 2/3 ($350K–$500K)", 425000, "Chris Zuehlke", "Global Co-Head & Partner", "License Patent #3 (0xC2) + Race Absorber via encrypted AGFI pilot first, then Alveo IP", "cto"),
    ("W2", 17, "QCP Capital", "Singapore", "eu-west-1 (LD4)", "Deribit, Paradigm, Bybit", "Tier 1 ($180K–$250K)", 225000, "Ivan Lee", "Head of Trading", "Major BTC/ETH options vol desk; pilot on eu-west-1 for Deribit LD4 gamma/vega sweep defense", "options"),
    ("W2", 18, "OrBit Markets", "Singapore", "eu-west-1 (LD4)", "Deribit, Paradigm, OKX", "Tier 1 ($180K–$250K)", 225000, "Tianjiao (TJ) Sun", "Co-Founder & CTO", "Pure structured options desk; 0DTE/short-dated 0xC2 Dynamic-Delta protection in eu-west-1", "options"),
    ("W2", 19, "Pulsar Trading", "HK / Singapore", "eu-west-1 / ap-northeast-1", "Deribit, Paradigm, OKX, Bybit", "Tier 1 ($180K–$250K)", 225000, "Jacky Chung", "Co-Founder & CEO", "Zero internal FPGA team; instant Virtex UltraScale+ upgrade on AWS F2 with $0 hardware CapEx", "cto"),
    ("W2", 20, "Auros", "HK / London", "eu-west-1", "Deribit, Binance, OKX, Bybit", "Tier 1/2 ($200K–$300K)", 250000, "Adriaan Meeling", "Chief Technology Officer", "High pair-count MM; 1,024-symbol BRAM pipeline matches their multi-pair quoting footprint", "cto"),
    ("W3", 21, "Akuna Capital / Akuna Digital", "Chicago / Sydney", "us-east-1", "Deribit -> Cboe, Nasdaq, MIAX", "Tier 2 -> Tier 3 ($350K -> $750K+)", 550000, "Jared Rodriguez", "CTO", "#1 Bridge Firm: Live AWS F2 production on crypto options first, then expand into U.S. equity options cages", "colo"),
    ("W3", 22, "Belvedere Trading", "Chicago", "us-east-1", "Cboe, CME, Nasdaq, MIAX", "Tier 3 ($500K–$850K)", 650000, "Matt Sochacki", "CTO", "48h us-east-1 PCAP Shadow Audit proves 0xC2 Dynamic-Delta purge-port speed before NY4/Aurora Alveo rollout", "colo"),
    ("W3", 23, "Wolverine Trading", "Chicago", "us-east-1", "Cboe, ISE, MIAX, BOX", "Tier 3 ($500K–$1M)", 750000, "Christopher Gust", "Founder & Managing Partner", "High-strike options specialist; AWS Shadow Audit benchmarks Nanowire against existing software risk monitors", "colo"),
    ("W3", 24, "Group One Trading", "Chicago / NYC", "us-east-1", "Cboe, NYSE Arca, Nasdaq PHLX", "Tier 3 ($500K–$750K)", 600000, "Ryan Rastedt", "CTO", "Tier-2 OMM squeezed by Citadel/SIG; turnkey 0xC2 + Twin-Bank AI without hiring a 10-person FPGA team", "colo"),
    ("W3", 25, "Matrix Executions", "Chicago", "us-east-1", "U.S. Multi-Listed Options", "Tier 3 ($500K–$750K)", 600000, "Matt Otto", "CTO", "Lean institutional options broker/MM; fast VPC PCAP proof -> physical Alveo colocation", "colo"),
    ("W3", 26, "PEAK6", "Chicago", "us-east-1", "Cboe, Nasdaq, MIAX", "Tier 3 ($500K–$850K)", 650000, "Clay Johnson", "CTO", "Tech-forward options firm; KMS-signed Shadow Audit gives quantitative proof in 1 week", "colo"),
]


def slugify(name: str) -> str:
    return re.sub(r"[^a-z0-9]+", "_", name.lower()).strip("_")


def suite_for_persona(persona: str) -> tuple[str, str]:
    if persona == "options":
        return "Options Triad (`0xD`: Shield + Quoter + Hedger)", "$350,000 / yr"
    if persona == "cro":
        return "Core Suite (`0x3`: Shield + Sentinel Compliance Gate)", "$225,000 / yr"
    if persona == "colo":
        return "Options Triad (`0xD`) -> Sovereign Alveo Colocation (`0xF`)", "$500,000 – $750,000 / yr"
    return "Full 4-Module Silicon Suite (`0xF`: Shield + Sentinel + Quoter + Hedger)", "$450,000 / yr"


def main() -> None:
    OUT_DIR.mkdir(parents=True, exist_ok=True)
    for wave, rank, firm, hub, aws_region, venues, tier, acv, exec_name, exec_title, hook, persona in FIRMS:
        slug = slugify(firm)
        md_path = OUT_DIR / f"Nanowire_Brief_{slug}.md"
        pdf_path = OUT_DIR / f"Nanowire_Brief_{slug}.pdf"
        suite_name, suite_price = suite_for_persona(persona)
        days = 252 if persona == "colo" else 365
        vol_b = 1.5 if acv >= 350000 else 0.5
        cons_m = round(vol_b * 1000 * days * 0.05 * 1e-4, 2)
        real_m = round(vol_b * 1000 * days * 0.15 * 1e-4, 2)
        vol_m = round(vol_b * 1000 * days * 0.25 * 1e-4, 2)

        md = f"""# Nanowire™ Executive Brief — {firm}

> **Prepared For:** {exec_name}, {exec_title} — **{firm}** ({hub})  
> **Target Infrastructure:** AWS `{aws_region}` · **Venues:** {venues}  
> **Recommended Suite:** {suite_name} · **Est. ACV:** {suite_price}

---

## 1. Why Nanowire™ for {firm}

{hook}.

By compiling directly to an **AWS-encrypted Amazon FPGA Image (AGFI)** on **EC2 F2 (`AMD Virtex UltraScale+ VU47P`)**, {firm} eliminates the **\\$3M–\\$10M/yr** in-house FPGA engineering tax and proves exact basis-point markout savings inside your own VPC in **48 hours**—with **\\$0 hardware CapEx** and **zero data egress**.

| Hardware Module | Core Latency | What It Delivers for {firm} |
| :--- | :---: | :--- |
| **Shield (`0x1` / `0xC1`–`0xC2`)** | `25 ns` | Twin-Bank GBDT toxic-sweep scoring & Dynamic-Delta options mass-cancel (`97.54%` benign fill retention). |
| **Sentinel (`0x2` / `0xC3`)** | `8 ns` | 6 SEC 15c3-5 / MiFID II hardware risk invariants across 1,024 sub-accounts + KMS/S3 WORM audit. |
| **Quoter (`0x4` / `0xC4`)** | `76 ns` | 16-strike Delta-Gamma repricing per underlying tick, suppressed in the same cycle a `0xC2` sweep fires. |
| **Hedger (`0x8` / `0xC5`)** | `16 ns` | Instant `Q8.8` BRAM delta accumulation and `0xC5` futures/perp IOC hedging before software reacts. |

---

## 2. Illustrative Desk ROI Model (`\\${vol_b:.1f}B/day` Passive Volume, `{days}d`)

| Scenario | Adverse Selection Saved | Annual Recovered P&L | Illustrative Payback |
| :--- | :---: | :---: | :---: |
| **Conservative** | `0.05 bps` | **\\${cons_m:.2f}M / yr** | Weeks |
| **Realistic** | `0.15 bps` | **\\${real_m:.2f}M / yr** | Days |
| **Volatile Regime** | `0.25 bps` | **\\${vol_m:.2f}M / yr** | Days |

---

## 3. 48-Hour Zero-Trust VPC Pilot Activation

1. **Day 1 (30-Min Live Silicon Demo):** Live walkthrough on our AWS `f2.6xlarge` (`VU47P`) showing `0xC1`/`0xC2` cancels and zero-pause Twin-Bank AI model hot-swaps.
2. **Days 2–7 (Self-Serve VPC Shadow Audit):** Share your 12-digit AWS Account ID to receive private AGFI `load-permission` in `{aws_region}`. Replay your own historical captures and receive an **AWS KMS-signed, SHA-256 hash-chained Shadow Audit Dossier**.
3. **Week 2 (Production):** Transact via **AWS Marketplace Private Offer** (100% AWS EDP-eligible) or deploy identical RTL onto physical **Alveo U55C / UL3524** colocation cards.
"""
        md_path.write_text(md, encoding="utf-8")
        res = subprocess.run(
            [
                str(PYTHON),
                str(RENDER_SCRIPT),
                "--input",
                str(md_path),
                "--output",
                str(pdf_path),
                "--entity",
                "Boggs Systems Corporation",
                "--domain",
                "07 — Commercial & Revenue",
                "--author",
                "Jeffrey Boggs, Founder & CEO",
                "--classification",
                f"CONFIDENTIAL PROSPECT BRIEF — {firm.upper()}",
            ],
            capture_output=True,
            text=True,
            check=True,
        )
        if not pdf_path.exists() or pdf_path.stat().st_size == 0:
            raise RuntimeError(f"Failed to generate {pdf_path}")
    print(f"Generated {len(FIRMS)} bespoke target brief PDFs in {OUT_DIR}")


if __name__ == "__main__":
    main()
