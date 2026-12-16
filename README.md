# Nanowire

**AI-Native Wire-Speed HFT & Market-Making Execution Appliance ("Software-in-Silicon")**

Nanowire collapses the entire electronic market-making stack—limit order book, streaming microstructure features, inventory-skewed quoting, quantized on-chip SRAM GBDT toxic-flow shielding, and a formally verified downstream risk firewall—into a single canonical specification that compiles to **both**:
- **Target A (GCP Bare Metal / Mac):** Zero-dependency, L1-cache-resident Rust engine (`engine-rs/`).
- **Target B (FPGA / ASIC):** Single-clock-domain SystemVerilog RTL (`rtl/`) verified cycle-by-cycle in Verilator with inline SVA safety invariants.

---

## Architecture Overview (3 Isolated Planes)

```text
  [Plane 3: GCP / Air-Gapped AI-Native Intent-to-Silicon Factory]
     Canonical Spec (spec/nanowire.json) + LightGBM Quant Bridge (quant/)
       ├─► Target A: Lock-Free Rust L1-Cache Engine (engine-rs/)
       └─► Target B: SystemVerilog RTL + Verilator Parity + Formal SVA (rtl/)
                 │ (Signed Weights & Bitstreams)
                 ▼
  [Plane 2: 1U Appliance Control Plane (Hardened Linux + TPM 2.0)]
     Out-of-Band Risk Limits • Atomic Ping-Pong SRAM Swaps • ns Telemetry
                 │ (AXI-Lite CSRs / Weight DMA — Zero Hot-Path Touch)
                 ▼
  [Plane 1: Silicon Data Plane (v1: AMD Alveo UL3524 FPGA ──► v2: ASIC)]
     25G/100G Fiber ─► Cut-Thru MAC ─► LOB ─► Features ─► Nano-ML ─► Risk Gate ─► Fiber Out
```

---

## Quickstart: Run Full Stack Locally

```bash
make all
```

`make all` runs:
1. **`make quant`** — Trains a 4-tree depth-2 **LightGBM** toxic-flow model (`quant/train_gbdt.py`), exports quantized Bank 1 into `spec/nanowire.json`, and runs the 10,000-tick **Shadow-Mode Market-Making P&L Simulator** (`quant/shadow_mm.py`).
2. **`make sim`** — Generates 1,024 deterministic golden vectors (`golden/model.py`), compiles `rtl/*.sv` with Verilator (`--assert -Wall`), and verifies **0 bit mismatches** across two-sided quoting, inventory skewing, atomic Ping-Pong SRAM bank swaps, all 5 risk checks, and hardware kill-switch assertions.
3. **`make rust`** — Compiles `engine-rs/` offline (`--release`, LTO), verifies **0 bit mismatches** against the Golden/RTL outputs, and runs a **10,000,000-tick** L1-cache latency & throughput benchmark.

---

## Repository Layout

```text
nanowire/
├── docs/ARCHITECTURE.md       # Formal Product & Hardware/Software Blueprint
├── spec/nanowire.json         # Canonical risk, skew & dual-bank GBDT weights
├── golden/model.py            # Bit-exact fixed-point golden model & vector gen
├── quant/
│   ├── train_gbdt.py          # LightGBM -> quantized Bank 1 exporter
│   ├── shadow_mm.py           # Naive MM vs. Nanowire MM Shadow-Mode P&L sim
│   └── record_l2.py           # Live Kraken Pro WebSocket v2 L2 + trade recorder
├── engine-rs/                 # Target A: Zero-dependency L1-cache Rust engine
├── rtl/                       # Target B: Single-clock-domain SystemVerilog RTL
├── sim/tb_nanowire.cpp        # Verilator C++ differential parity testbench
├── deploy/gcp/                # Dockerfile + C4/Bare-Metal GCP benchmark runner
└── Makefile
```

---

## Deploying & Benchmarking on GCP

```bash
chmod +x deploy/gcp/run_gcp_bench.sh
GCP_PROJECT_ID=<your-gcp-project> ./deploy/gcp/run_gcp_bench.sh
```

Or build and run via `deploy/gcp/Dockerfile` on any GCP C4 / U4C bare-metal node.
