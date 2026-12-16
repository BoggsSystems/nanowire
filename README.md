# Nanowire

**AI-Native Wire-Speed HFT & Quant Execution Appliance ("Software-in-Silicon")**

Nanowire collapses the entire high-frequency trading software stack—market feed parsing, hardware limit order book, streaming microstructure features, quantized on-chip SRAM ML inference, and a formally verified risk firewall—directly into a single-clock-domain spatial silicon pipeline.

---

## Architecture Overview (3 Isolated Planes)

```text
  [Plane 3: GCP / Air-Gapped AI-Native Intent-to-Silicon Factory]
     Canonical Spec (JSON / SBE / SystemRDL / Risk Invariants)
       ├─► Target A: Bare-Metal Rust/AVX-512 (GCP C4/U4C: ~2–15 μs)
       └─► Target B: SystemVerilog RTL + Verilator Parity + Formal SVA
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

## Quickstart: Phase-0 Software-in-Silicon Verification

Requires `python3` (stdlib only), `verilator`, and `g++`/`clang++`.

```bash
make sim
```

`make sim` runs:
1. `python3 golden/model.py` — Generates `sim/vectors.csv` (1,024 deterministic market ticks including toxic flow, atomic Ping-Pong SRAM bank swaps, all 5 risk breaches, and hardware kill-switch assertions) and `sim/banks.csv`.
2. `verilator --cc --exe --build --assert -Wall` — Compiles the single-clock-domain SystemVerilog RTL (`rtl/*.sv`) with inline SVA assertions and the C++ differential testbench (`sim/tb_nanowire.cpp`).
3. `./obj_dir/Vnanowire_top` — Streams all 1,024 ticks at 1 tick/cycle (100% wire rate) and asserts **0 bit mismatches** against the Python fixed-point golden model.

---

## Phase-0 Verified Core Pipeline Latency

| Pipeline Stage | Module | Cycles | @ 322.27 MHz (25G) | @ 644.53 MHz (100G) |
| :--- | :--- | :---: | :---: | :---: |
| **Stage 1: Hardware LOB** | `lob_top.sv` | 1 | 3.10 ns | 1.55 ns |
| **Stage 2: Streaming Features** | `feature_engine.sv` | 1 | 3.10 ns | 1.55 ns |
| **Stage 3: Ping-Pong GBDT Core** | `gbdt_inference.sv` | 2 | 6.21 ns | 3.10 ns |
| **Stage 4: Formal Risk Firewall** | `risk_gate.sv` | 1 | 3.10 ns | 1.55 ns |
| **Core Compute Total** | `nanowire_top.sv` | **5** | **15.52 ns** | **7.76 ns** |
| **+ Cut-Through L1/L2 MAC & TOE** | *(v1 FPGA / v2 ASIC)* | — | ~110–280 ns | ~35–75 ns |

---

## Repository Layout

```text
nanowire/
├── docs/
│   └── ARCHITECTURE.md        # Formal Product & Hardware/Software Architecture Blueprint
├── spec/
│   └── nanowire.json          # Canonical risk thresholds & dual-bank GBDT weights
├── golden/
│   └── model.py               # Bit-exact fixed-point golden model & vector generator
├── rtl/
│   ├── nanowire_pkg.sv        # Shared types, action enums, risk bitmasks, clamp_s16
│   ├── lob_top.sv             # Stage 1: Hardware Limit Order Book & mid-price
│   ├── feature_engine.sv      # Stage 2: Divider-free spread, imbalance, EWMA OFI & vol
│   ├── gbdt_inference.sv      # Stage 3: Dual-bank Ping-Pong SRAM 4-tree parallel GBDT
│   ├── risk_gate.sv           # Stage 4: Downstream 5-check risk firewall + SVA proofs
│   └── nanowire_top.sv        # Single-clock-domain top-level pipeline
├── sim/
│   └── tb_nanowire.cpp        # Verilator C++ differential parity & latency benchmark
└── Makefile
```

---

## Phased Roadmap

* **Phase 0 (Current):** Canonical Spec → Bit-Exact Golden Model → SystemVerilog RTL → Verilator Differential & SVA Verification.
* **Phase 1 (GCP Bare Metal):** Compile the identical fixed-point golden model to lock-free Rust/C++ + DPDK + L1-cache AVX-512 on GCP C4 / CME U4C (~2–15 μs) to prove live alpha.
* **Phase 2 (1U FPGA Appliance):** Deploy Target B onto AMD Alveo UL3524 inside a 1U colocation box (<250 ns wire-to-wire, Shadow Mode, ms Ping-Pong SRAM swaps).
* **Phase 3 (Custom ASIC):** Freeze the proven MAC + TOE + Risk Gate + SRAM Nano-ML fabric into custom silicon (<50 ns wire-to-wire).
