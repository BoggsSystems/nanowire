# Nanowire™ — AWS Co-Sell Target Account Playbook

**Prepared for:** AWS Capital Markets Solutions Architects (SAs), EC2 F2 Specialists, and FSI Account Managers  
**Vendor:** Boggs Systems Corporation (`https://nanowire.systems`)  
**Target AWS Services:** EC2 F2 (`f2.6xlarge` / AMD Virtex UltraScale+ `VU47P`), AWS KMS, Amazon S3 Object Lock (WORM), AWS Marketplace Private Offers (EDP-eligible)

---

## 1. Executive Summary — Why AWS Field Teams Care

Building production FPGA trading infrastructure from scratch takes 12–18 months of specialized RTL engineering. As a result, many institutional digital-asset and derivatives desks want deterministic hardware risk defense on AWS, but never spin up **EC2 F2 (`VU47P`)** instances.

**Nanowire™ solves the EC2 F2 adoption bottleneck in 48 hours:**
- **100% In-VPC, Zero-Egress Architecture:** Encrypted AGFI bitstream deploys directly inside the trading firm's own AWS VPC (`eu-west-1` or `us-east-1`). No order flow or PCAP data ever leaves their VPC.
- **Sticky AWS Compute & Security Pull-Through:** Every production deployment drives 24/7 **`f2.6xlarge`** consumption, **AWS KMS** cryptographic attestation, and **Amazon S3 Object Lock (WORM)** immutable compliance logging.
- **Zero-Friction Sales Wedge:** We offer strategic trading accounts a **free 48-hour zero-egress VPC Shadow Audit** on their own historical PCAPs. They receive a KMS-signed Shadow Audit Report proving exact markout savings before spending a dollar.
- **AWS Marketplace EDP Drawdown:** Production licenses transact at **\$225K–\$450K/yr** via **AWS Marketplace Private Offers**, counting directly toward the customer's AWS Enterprise Discount Program (EDP) commitment.

---

## 2. Quick-Scan AWS Account-Mapping Matrix (Wave 1 Anchor Accounts)

| # | Firm & Hub | AWS Region | Primary Buyer (Name & Title) | Key Venues | Specific Nanowire™ Offer & 48h Shadow Hook | Est. Marketplace PO (ACV) |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **1** | **Keyrock** (Brussels / London) | `eu-west-1` + `us-east-1` | **Jeremy De Groodt** (Co-Founder & CTO) | Deribit, Paradigm, Coinbase, Kraken | Multi-venue options + spot LP; 48h `eu-west-1` Shadow Audit proving Deribit-vs-Perp markout lift | **\$275K/yr** |
| **2** | **Portofino Technologies** (Zug / London) | `eu-west-1` + `us-east-1` | **Léonard Lancia** (Co-Founder & CEO) | Coinbase, Kraken, Deribit, Binance | Ex-Citadel engineering team; 512-bit PCIS DMA rigor + zero-pause Twin-Bank GBDT hot-swap | **\$275K/yr** |
| **3** | **Selini Capital** (London / NYC) | `eu-west-1` + `us-east-1` | **Jordi Alexander** (Founder, CEO & CIO) | Deribit, Paradigm, OKX, Bybit | Pure vol/derivatives desk; Twin-Bank CRC-16 swap + `0xC2` Call/Put Shield for vol spikes | **\$225K/yr** |
| **4** | **FalconX (incl. Arbelos)** (San Mateo / Chicago / London) | `us-east-1` + `eu-west-1` | **Joshua Lim** (Global Co-Head of Markets) | Deribit, Paradigm, CME, Coinbase | Institutional options RFQ + Arbelos vol book; AWS EDP drawdown + KMS-signed WORM audit logs | **\$400K/yr** |
| **5** | **Efficient Frontier** (Tel Aviv / Global) | `eu-west-1` + `us-east-1` | **Alon Elmaliah** (Co-Founder & CTO) | Kraken, Coinbase, Deribit, Binance | Lean engineering-led MM; fast design partner for 48h VPC Shadow Audit + Marketplace PO | **\$200K/yr** |
| **6** | **GSR** (London / NYC / Zug) | `eu-west-1` + `us-east-1` | **Rich Rosenblum** (Co-CEO) | Deribit, Paradigm, Coinbase, Kraken | Veteran institutional LP; S3 Object Lock WORM + CloudTrail satisfies Risk & Compliance fast | **\$350K/yr** |
| **7** | **B2C2** (London / Jersey City) | `eu-west-1` + `us-east-1` | **Simon Heinrich** (CIO) | Deribit, Paradigm, CME, Spot ECNs | Prime/OTC dealer hedging on lit books; Smart Asymmetric Shield preserves benign FIFO queue | **\$350K/yr** |
| **8** | **Galaxy Digital Trading** (NYC / London) | `us-east-1` + `eu-west-1` | **Rob Cornish** (CTO) | Deribit, Paradigm, CME, Coinbase | Public-company governance; SHA-256 + AWS KMS-attested Shadow Report built for their CRO | **\$400K/yr** |
| **9** | **Nonco** (NYC / LATAM) | `us-east-1` | **Caue Teixeira** (CTO) | Coinbase, Kraken, Binance, OTC | High-volume US/LATAM LP; direct `us-east-1` co-location alongside Coinbase & Kraken | **\$225K/yr** |
| **10** | **Wintermute** (London / Singapore) | `eu-west-1` | **Harro Mantel** (CTO) | Deribit, Paradigm, Coinbase, Binance | Dominant LP; encrypted AGFI pilot in `eu-west-1` leading to IEEE 1735 / `0xC2` IP license | **\$450K/yr** |

---

## 3. Per-Account "What We Offer" Cheat Cards (Top 5 Anchor Accounts)

### Account 1: Keyrock (`eu-west-1` + `us-east-1` — \$275K/yr)
- **Customer Pain:** Quoting simultaneously across Deribit, Paradigm, Coinbase, and Kraken creates cross-venue toxic-sweep exposure during rapid basis/vol moves.
- **Nanowire™ Module Fit:** `0xC1` Toxic-Sweep Purge + `0xC2` Dynamic Call/Put Shield + Twin-Bank GBDT risk scoring + Sentinel WORM.
- **48-Hour Shadow Deliverable:** Replay historical Deribit + Perp PCAPs in their `eu-west-1` VPC to quantify exact basis-point markout lift and benign-queue preservation.
- **AWS Pull-Through:** Multi-region 24/7 `f2.6xlarge`, S3 Object Lock WORM, KMS attestation, and \$275K/yr Marketplace Private Offer.

### Account 2: Portofino Technologies (`eu-west-1` + `us-east-1` — \$275K/yr)
- **Customer Pain:** Ex-Citadel engineering standards demand deterministic sub-microsecond hardware execution without stalling live quoting during model updates.
- **Nanowire™ Module Fit:** 512-bit PCIS DMA datapath + Twin-Bank GBDT zero-pause weight hot-swap + `0xC1`/`0xC2` hardware purge.
- **48-Hour Shadow Deliverable:** Deterministic latency histogram + Twin-Bank live model swap benchmark inside their own VPC.
- **AWS Pull-Through:** 24/7 `f2.6xlarge` compute in `eu-west-1` + \$275K/yr AWS Marketplace Private Offer.

### Account 3: Selini Capital (`eu-west-1` + `us-east-1` — \$225K/yr)
- **Customer Pain:** Pure volatility and options books (Deribit, Paradigm, OKX, Bybit) suffer severe gamma/vega adverse selection during sudden vol regime shifts.
- **Nanowire™ Module Fit:** `0xC2` Call/Put Asymmetric Shield + `0xC4` 16-Strike Quoter + Twin-Bank CRC-16 verified weight hot-swap.
- **48-Hour Shadow Deliverable:** Vol-spike PCAP replay proving selective toxic-quote purge while keeping passive gamma inventory resting safely.
- **AWS Pull-Through:** `f2.6xlarge` VPC deployment + \$225K/yr Marketplace Private Offer.

### Account 4: FalconX incl. Arbelos Markets (`us-east-1` + `eu-west-1` — \$400K/yr)
- **Customer Pain:** Large institutional options RFQ flow combined with the Arbelos volatility book requires both microsecond toxic-flow defense and institutional-grade auditability.
- **Nanowire™ Module Fit:** Full 4-Module Silicon Suite (`0xC1`, `0xC2`, `0xC4`, `0xC5` Hedger) + **Sentinel Compliance WORM**.
- **48-Hour Shadow Deliverable:** KMS-signed, SHA-256 attested Shadow Audit Report plus S3 Object Lock WORM compliance telemetry ready for institutional risk review.
- **AWS Pull-Through:** High-value `f2.6xlarge` cluster + KMS + S3 Object Lock + **\$400K/yr AWS EDP-eligible Private Offer**.

### Account 5: Galaxy Digital Trading / GSR (`us-east-1` + `eu-west-1` — \$350K–\$400K/yr)
- **Customer Pain:** Public-company and institutional prime governance requires provable pre-trade risk controls and immutable audit trails across every electronic execution path.
- **Nanowire™ Module Fit:** `0xC1`/`0xC2` Pre-Trade Risk Shield + Sentinel Compliance WORM (S3 Object Lock + AWS CloudTrail + KMS signatures).
- **48-Hour Shadow Deliverable:** CRO-ready compliance & markout dossier generated directly inside their VPC with zero external data egress.
- **AWS Pull-Through:** Sticky multi-year `f2.6xlarge` + KMS + S3 Object Lock + \$350K–\$400K/yr Marketplace Private Offer.

---

## 4. Zero-Friction AWS SA Handoff Kit

### Copy-Paste Forwardable Intro Blurb (Slack or Email)
> *"Sharing a quick intro to Boggs Systems (Nanowire™)—an encrypted FPGA risk, toxic-sweep, and options mass-cancel appliance running natively on AWS EC2 F2 (`f2.6xlarge`). It deploys 100% inside your own VPC with KMS-signed S3 Object Lock (WORM) audit logs and transacts via AWS Marketplace Private Offer (EDP-eligible). They offer a free 48-hour zero-egress VPC Shadow Audit on your historical PCAPs—worth a 20-minute live VU47P silicon walkthrough?"*

### Ready-Made Collateral & Live Demo Booking
- **26 Bespoke Client Briefs Ready:** We have already prepared tailored 1-page technical briefs (`Nanowire_Brief_<firm>.pdf`) for every Wave 1–3 trading firm on our target roster.
- **Live Silicon Demo Booking:** AWS SAs and customer CTOs can book a live 20-minute EC2 F2 (`VU47P`) walkthrough directly at **`https://nanowire.systems`**.
