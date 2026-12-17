# Nanowire — Segment #1 Target List: Crypto Options & Perps Market Makers

> **Confidential Commercial Playbook — Boggs Systems Corporation**
> **Delivery Model:** Silicon-IP SaaS (Compiled FPGA Bitstream / IEEE 1735 IP + Control Plane Subscription)
> **Target Deal Size (ACV):** \$100K – \$300K / yr (`90%+` gross margin, \$0 hardware inventory) | **Target Sales Cycle:** 30–60 Days

---

## Why Segment #1 Is Our Fastest Commercial Wedge

Crypto options and perpetual futures market makers operate 24/7/365 across fragmented venues (**Deribit, Paradigm, Binance Futures, OKX, Bybit, Coinbase, Hyperliquid**), where **Binance Perpetuals lead Deribit options and spot venues by milliseconds**. Unlike Tier-1 banks (9–18 month procurement) or top-5 TradFi HFTs (Jump, Jane Street, Optiver—who already employ 15+ FPGA engineers), **mid-tier crypto MMs**:
- Run lean 10–60 person engineering teams using C++/Rust on AWS (`eu-west-1` / `ap-northeast-1` / `us-east-1`) or colocation **Alveo U55C / U250** cards,
- Lose millions annually to **Binance-Perp → Deribit-Options/Spot toxic sweeps**, and
- Can approve and launch a **30-Day Read-Only Shadow-Mode Pilot** in days without bank vendor committees.

---

## Tier 1A — Mid-Tier & Boutique Crypto Options / Perps MMs (`P0` First-Call Pilots)

*Sweet spot: large enough to feel \$500K–\$3M+/yr in toxic-sweep adverse selection, lean enough to say "yes" in 2 calls.*

| # | Firm | Hub | Key Venues | Specific Pain & Nanowire Fit | Target Buyer | Est. ACV | Priority |
|---:|---|---|---|---|---|---|---|
| 1 | **Keyrock** | Brussels / London | Deribit, Paradigm, Binance, OKX, Kraken, Coinbase | Multi-venue spot + dedicated options/OTC desks; gets picked off on cross-venue lead-lag sweeps during Asia/NY opens | Head of Options / CTO / VP Engineering | \$150K–\$250K | **P0** |
| 2 | **Auros** | Hong Kong / London | Binance, OKX, Bybit, Deribit | High-frequency algorithmic MM running massive quoted pair counts (`1,024`-symbol BRAM fits their multi-pair footprint cleanly) | Co-Founder / Head of Trading Systems | \$150K–\$250K | **P0** |
| 3 | **Pulsar Trading** | Hong Kong / Singapore | Deribit, Paradigm, OKX, Bybit | Multi-strategy prop & options/perps LP; zero internal FPGA team—BYO-FPGA bitstream / AWS F2 pilot is instant upgrade | Head of Quant / CTO | \$125K–\$225K | **P0** |
| 4 | **OrBit Markets** | Singapore | Deribit, Paradigm, OKX | Institutional crypto options & structured derivatives desk; heavy **0DTE/short-dated Gamma** & multi-strike sweep exposure | Head of Options Trading / CTO | \$125K–\$200K | **P0** |
| 5 | **QCP Capital** | Singapore | Deribit, Paradigm, Bybit | One of Asia's largest crypto options & structured-vol desks; needs proactive **Dynamic-Delta Mass-Cancel (`0xC2`)** on BTC/ETH vol spikes | Head of Trading / Head of Engineering | \$150K–\$250K | **P0** |
| 6 | **Efficient Frontier** | Tel Aviv / Global | Binance, OKX, Bybit, Kraken, Deribit | Lean, engineering-heavy algorithmic MM; ideal design partner for **30-day Shadow Mode** on spot/perps + Binance SBE lead | CEO / CTO / Head of Infra | \$100K–\$175K | **P0** |
| 7 | **Selini Capital** | London / NYC | Deribit, Paradigm, OKX, Bybit | Vol & market-neutral derivatives specialist; Twin-Bank hot-swap lets their quants swap GBDT regimes live without pausing | Managing Partner / Head of Vol Tech | \$125K–\$200K | **P0** |
| 8 | **Kronos Research** | Taipei | Binance, OKX, Bybit, Woo X | Ultra-high-throughput Asian perps/spot MM; sensitive to millisecond toxic liquidation cascades (`f5_liq_impulse`) | CTO / Head of Low-Latency Infra | \$150K–\$250K | **P0** |
| 9 | **Portofino Technologies** | Zug / London | Binance, Coinbase, Kraken, Deribit | Built by ex-Citadel Securities engineers; appreciates sub-25ns hardware rigor & clean AXI-Stream / IEEE 1735 IP integration | CTO / Head of Trading Engineering | \$150K–\$250K | **P0** |
| 10 | **Amber Group** | Singapore / HK | Deribit, Paradigm, Binance, OKX | Large institutional options & block-vol LP; high notional resting quotes exposed to sudden macro/ETF prints | Head of Quantitative Trading / CTO | \$175K–\$300K | **P0** |

---

## Tier 1B — Major Crypto-Native LPs & Prime Desks (`P1` Scale Accounts)

*Larger organizations with dedicated low-latency teams; pitch **Flavor B ("Nanowire Inside" IEEE 1735 Encrypted IP Core)** or **Flavor A** for secondary options venues.*

| # | Firm | Hub | Key Venues | Specific Pain & Nanowire Fit | Target Buyer | Est. ACV | Priority |
|---:|---|---|---|---|---|---|---|
| 11 | **Wintermute** | London / Singapore | Deribit, Paradigm, Binance, Coinbase, Bybit | Dominant CeFi/DeFi options & spot LP; pitch **IEEE 1735 Encrypted IP** (`1.01%` LUTs) + **Patent #3 (`0xC2`)** for options chains | Head of Hardware / Head of Options | \$250K–\$400K | **P1** |
| 12 | **GSR** | London / NYC / Zug | Deribit, Paradigm, Coinbase, Kraken | Veteran crypto options/OTC LP; strong fit for **Shadow Mode → Risk Firewall → Full Shield** compliance audit trail | CTO / Head of Systematic Trading | \$200K–\$350K | **P1** |
| 13 | **B2C2** | London / Jersey City | Deribit, Paradigm, CME, Spot ECNs | Institutional prime/OTC dealer hedging on lit books; needs **Smart Asymmetric Shield** + **Fill-vs-Cancel Race Absorber** | Head of Electronic Trading Tech | \$200K–\$350K | **P1** |
| 14 | **FalconX (incl. Arbelos Markets)** | San Mateo / Chicago / London | Deribit, Paradigm, Derive, CME | Massive institutional options RFQ flow + Arbelos derivatives desk; high value from **Dynamic-Delta Options Mass-Cancel** | Head of Derivatives / CTO | \$200K–\$350K | **P1** |
| 15 | **Cumberland (DRW Crypto)** | Chicago / London | Deribit, CME, Coinbase, Kraken | Likely has internal FPGA talent, *but* Patent #3 (`0xC2`) + Race Absorber IP can license cleanly onto existing Alveo cards | Head of Crypto Execution Tech | \$250K–\$500K | **P1** |
| 16 | **Galaxy Digital Trading** | NYC / London | Deribit, Paradigm, CME | Institutional derivatives/OTC desk; values **4-Eyes RBAC, PTP Mirror TAP & SHA-256 audit log** alongside anti-sniping | Head of Systematic / Algo Infra | \$200K–\$350K | **P1** |
| 17 | **Nonco** | NYC / LATAM | Binance, Coinbase, OTC | Institutional high-volume spot/FX-style crypto LP; latency-arbitrage protection during volatile macro opens | Co-Founder / Head of Tech | \$125K–\$200K | **P1** |

---

## Tier 1C — TradFi-Adjacent Digital Asset Desks (`P2` Bridge to Segment #2)

*Closing any of these opens a direct warm bridge into **Segment #2 (Tier-2 U.S. Equity/Index Options Market Makers)**.*

| # | Firm | Hub | Key Venues | Specific Pain & Nanowire Fit | Target Buyer | Est. ACV | Priority |
|---:|---|---|---|---|---|---|---|
| 18 | **Akuna Digital Assets** | Chicago / Sydney | Deribit, Paradigm, CME | **Highest-value bridge firm:** win on crypto options → expand directly to Akuna's core **Cboe/Nasdaq/MIAX** options desks | Head of Crypto Options / CTO | \$250K–\$500K | **P1** |
| 19 | **Flow Traders Digital** | Amsterdam / NYC | Deribit, CME, ETPs | Major ETP/options LP bridging IBIT/ETH ETF options + Deribit; **CME MDP 3.0 + SBE** parsers already built in RTL | Head of Digital Assets Tech | \$250K–\$400K | **P1** |
| 20 | **DV Chain (DV Trading)** | Chicago | Deribit, CME, Coinbase, Kraken | Prop/MM desk active across crypto + CME futures; loves **BYO-FPGA** fast integration | Head of Crypto Trading / Infra | \$150K–\$250K | **P2** |
| 21 | **Virtu Digital Assets** | NYC | Coinbase, Kraken, CME | Already runs heavy FPGA infra; target only with **Patent #1/#2/#3 IP licensing** after initial pilot proof | Head of Crypto Market Making | \$250K–\$500K | **P2** |
| 22 | **Laser Digital (Nomura)** | Zurich / Dubai | Deribit, Paradigm, CME | Bank-backed digital derivatives desk; strong compliance + **Shadow Mode** audit requirements | Head of Trading Technology | \$200K–\$350K | **P2** |
| 23 | **Marex Digital Assets** | London / Chicago | Deribit, CME | Institutional derivatives/clearing LP; values **Risk-Reducing-Only Gating** & hardware kill-switches | Head of Electronic Derivatives | \$150K–\$275K | **P2** |
| 24 | **Hidden Road** | NYC / London | Prime Clearing / Deribit | Prime broker + risk firewall buyer; interested in **pre-trade hardware risk gates & PTP compliance tap** | CTO / Chief Risk Officer | \$200K–\$350K | **P2** |

---

## Top-5 Immediate Outreach Queue (Start Here)

1. **Keyrock** *(Brussels/London)* — Active on Deribit/Paradigm + multi-venue spot; clear cross-venue sniping pain.
2. **OrBit Markets** *(Singapore)* — Pure crypto options & structured derivatives; direct fit for **Patent #3 (`0xC2`)**.
3. **QCP Capital** *(Singapore)* — Major Deribit/Paradigm vol desk; fast executive decision-making.
4. **Pulsar Trading** *(HK/Singapore)* — Lean prop options/perps desk without a 15-person FPGA team.
5. **Efficient Frontier** *(Tel Aviv)* — Engineering-led MM ideal for a **30-Day Shadow-Mode Design Partner**.

---

## Ready-to-Send Outreach Message (LinkedIn / Email)

> **Subject:** Cutting Deribit / spot sniping in `<25 ns` FPGA silicon (no hardware CapEx)
>
> Hi `[Name]`,
>
> We built **Nanowire**—a lean (`1.01%` LUT) FPGA pre-trade anti-sniping & options purge-port engine that drops directly onto standard AMD Alveo cards (or AWS F2) with **zero hardware CapEx** and **no changes to your strategy server**.
>
> Two things we've already proven on **15M ticks of live multi-venue flow** and **AMD Vivado Virtex UltraScale+ silicon**:
> 1. **Smart Asymmetric Shield + Twin-Bank Hot-Swap:** Pulls *only* the endangered bid or ask in `<25 ns` (keeping safe-side queue priority alive), absorbs Fill-vs-Cancel races in hardware, and swaps your quant's GBDT weights with zero pause. On 3M+ live OOS BTC/ETH ticks, even a baseline 4-tree model cut adverse selection by **+1.01 to +1.72 bps** (`68.7%` fills kept).
> 2. **Proactive Options Dynamic-Delta Mass-Cancel (`0xC2`):** Fires on the *underlying* sweep before a single strike is hit—pulling only Calls *or* Puts above a toxicity-scaled Delta cutoff.
>
> We're onboarding 2 design partners for a **zero-risk 30-day Shadow-Mode pilot** (read-only tap—physically cannot send orders, just proves exact dollar markout savings on your live book). Open to a 15-minute technical walkthrough this week?
>
> Best,
> **Jeffrey Boggs** — Founder, Boggs Systems Corporation

---

## Disqualification Criteria (Skip These)
- **Tiny retail/API bots (<\$5M AUM):** Can't justify \$100K+/yr ACV and don't colocate FPGAs.
- **Pure directional / trend hedge funds:** They *are* the aggressive takers, not passive market makers getting sniped.
- **Tier-1 Mega-HFTs (Jump, Jane Street, Optiver) on Day 1:** Already have 15–30 person in-house FPGA teams; save them for later IP licensing once you have 2+ live pilots.
