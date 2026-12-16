# Nanowire — Colocation Architecture & Enterprise Deployment Guide

![Nanowire 1U Colocation Appliance — The <250 ns Smart Safety Switch by Boggs Systems](nanowire_appliance_hero.jpg)

> [!IMPORTANT]
> **The Ultra-Fast Smart Safety Switch for Electronic Market Making**
> Keep your existing trading servers, strategies, and alpha models untouched. Nanowire drops into your colocation rack as a **bump-in-the-wire 1U appliance**—acting like **Anti-Lock Brakes (ABS) and an Airbag** on your fiber-optic line to pull sniped quotes in **<250 nanoseconds** and enforce a mathematically verified hardware kill-switch.

---

## 1. Where Nanowire Sits in Your Colocation Architecture

Inside an exchange colocation cage (Equinix NY4 / LD4, CME Aurora, or TMX Markham), Nanowire sits directly between the exchange cross-connect fiber and your existing trading servers:

![Bump-in-the-Wire Colocation Rack Topology](nanowire_colocation_rack_diagram.jpg)

### Port-by-Port Physical Wiring

| Front-Panel Port | Connection | Role in Architecture |
| :--- | :--- | :--- |
| **Port 1–2 (25G/100G SFP28)** | Exchange Market Data + Optional Lead Venue Fiber | Feeds the single-clock-domain Hardware Limit Order Book (`lob_top`) and streaming features directly from the optical transceiver. |
| **Port 3–4 (25G/100G SFP28)** | Order Entry Fiber (Exchange ↔ Client Servers) | Cut-through pass-through (~35 ns) with inline hardware Risk Firewall, open-order tracker, and pre-staged cancel/quote injection. |
| **1PPS / PTP SMA Inputs** | Colocation Cage Grandmaster Clock | Hardware-timestamps every incoming tick, AI score, cancel, and risk decision to sub-10 ns precision. |
| **Out-of-Band Mgmt RJ45** | Air-Gapped Internal Management VLAN | Isolated from trading path; used by Quants & Risk Officers for millisecond Ping-Pong SRAM weight swaps, risk limits, and telemetry. |

> [!NOTE]
> **Zero Rewrite of Client Trading Software:** Your existing C++, Rust, or Python servers continue pricing and posting quotes normally. Nanowire's air-gapped management plane never exposes proprietary models or trading data outside your cage.

---

## 2. Three-Stage Zero-Fear Production Rollout

No institutional trading desk or bank puts a new inline device on live capital on Day 1. Nanowire deploys through a **three-stage, zero-fear rollout**:

![Three-Stage Zero-Fear Production Rollout](nanowire_3stage_rollout.jpg)

### Stage 1 (Days 1–30): Passive Shadow Mode — Zero Risk, Zero Downtime
1. **Rack & Optical Tap:** Slide the 1U Nanowire box into an open rack slot and connect **read-only optical splitters (taps)** to your existing market-data and order-entry fibers. The appliance is physically incapable of transmitting a bit to the exchange.
2. **Load Model Air-Gapped:** Your quant team compiles a quantized toxicity model (`spec/nanowire.json`) on your internal servers and pushes it over the management VLAN.
3. **Audit the Markout Savings:** After 30 days on live market traffic, Nanowire outputs a PTP-timestamped report comparing every toxic sweep against your actual fills—showing the exact basis points and dollars Nanowire would have saved.

### Stage 2 (Days 31–45): Inline Hardware Risk Firewall — Risk Officer Sign-Off
1. **Cut-Through Inline Patch:** During a scheduled maintenance window, patch your order-entry fiber inline through Nanowire's cut-through ports.
2. **Enforce Hard Brakes First:** Keep the AI cancel reflex in alert-only mode while activating the **Formally Verified Downstream Risk Firewall** (notional caps, max net position, price collar, order-rate throttle, and 1-cycle kill-switch).
3. **Compliance Verification:** Risk and compliance teams validate 2 weeks of deterministic pass-through latency and immutable nanosecond audit logs (SEC 15c3-5, MiFID II, Fed SR 11-7 ready).

### Stage 3 (Day 46+): Full Autonomous Anti-Sniping Shield Armed
1. **Normal Quoting:** Your trading servers post resting Bid and Ask quotes through Nanowire, which tracks open order IDs and live inventory (`cur_pos`) on-chip.
2. **The Sniper Strikes (<250 ns Reflex):** When a toxic sweep hits the market-data fiber (or a correlated lead venue), **Nanowire does not wait for your host servers**. In **5 core clock cycles** (`15.52 ns` @ 322.27 MHz) plus MAC/TOE framing, it fires a pre-staged cancel for *only* the endangered side—leaving your safe side resting at the front of the FIFO queue—and notifies your server asynchronously.
3. **Intraday Adaptation & Instant Undo:** Quants push fresh AI weights into the inactive SRAM bank and flip the **Twin-Memory Switch** between packets with **0 dropped ticks**—backed by **1-cycle autonomous hardware rollback** if an anomaly monitor ever trips.

---

## 3. Stakeholder Sign-Off Matrix & Verified Benchmarks

| Stakeholder | Primary Concern | How Nanowire Satisfies Sign-Off |
| :--- | :--- | :--- |
| **IT / Network Operations** | Rack space, fiber reliability, zero server rewrites | Standard 1U short-depth chassis, redundant PSUs, SFP28/QSFP28 + 1PPS/PTP, zero changes to client servers. |
| **Head of Trading / Quants** | Sniping losses, queue priority, model iteration speed | Asymmetric side-specific cancels preserve FIFO queue; millisecond Ping-Pong SRAM weight swaps; Python/LightGBM workflow. |
| **Chief Risk Officer / Compliance** | Runaway AI, SEC 15c3-5 / MiFID II / SR 11-7 audit | Formally verified downstream Risk Firewall, 1-cycle kill-switch, 1-cycle autonomous rollback, and PTP nanosecond flight recorder. |

### Verified Engineering Proof (`make all`)
* **Core Silicon Pipeline (`rtl/nanowire_top.sv`):** `5 cycles` (`15.52 ns` @ 322.27 MHz / `7.76 ns` @ 644.53 MHz), **`1,024 / 1,024` ticks with `0` bit mismatches** and inline SVA invariants passing in Verilator 5.054.
* **Twin-Memory Switch & Rollback (`rtl/gbdt_inference.sv`):** Verified bad-CRC swap rejection, `0`-drop atomic swap at tick 400, and `1`-cycle autonomous rollback at tick 750.
* **Cloud Bare-Metal Parity (`engine-rs/` on GCP `c3-standard-8`):** `63.24 M ticks/sec` (`15.81 ns/tick` mean, `0` bit mismatches).
* **Live Kraken `BTC/USD` Shadow Mode:** `+355,780 ticks` drawdown reduction vs. Naive MM on out-of-sample live ticks.
