# Provisional Invention Disclosure: Zero-Stall Twin-Memory Switch with Integrity-Gated Arming & 1-Cycle Autonomous Rollback

> [!IMPORTANT]
> **CONFIDENTIAL — ATTORNEY-CLIENT PRIVILEGED / IP DISCLOSURE**
> **Inventor:** Jeff Boggs  
> **Assignee:** Boggs Systems Corporation (Ontario, Canada)  
> **Governing Function:** `04 — Legal & Compliance` / `06 — Research & Development`  
> **Reduction to Practice:** Verified in `rtl/gbdt_inference.sv` + Verilator 5.054 (`1,024 / 1,024` ticks, `0` bit mismatches, inline SVA proofs passing)

---

## 1. Title of Invention

**Zero-Stall Dual-Bank On-Chip Machine Learning Inference Circuit with Frame-Boundary Switching, Hardware Integrity-Gated Arming, and Single-Cycle Autonomous Rollback**

---

## 2. Technical Field & Applications

The present disclosure relates to **reconfigurable semiconductor hardware architectures (FPGA and ASIC)** for **ultra-low-latency streaming machine learning inference**—including electronic financial trading appliances, wire-speed cybersecurity/DDoS packet inspection switches, 5G/6G telecom routers, and real-time autonomous sensor pipelines where an incoming data stream cannot be paused or drained during model updates.

---

## 3. Background & Distinction Over Prior Art

Generic double-buffering (two memory banks alternating between read and write) is well-known in graphics framebuffers and audio codecs. However, prior-art double-buffering and FPGA partial reconfiguration fail in **deterministic, sub-microsecond streaming AI inference**:

1. **FPGA Partial Reconfiguration:** Requires hundreds of microseconds to milliseconds, stalls or resets the datapath, and drops incoming packets.
2. **Naive Dual-Port SRAM Overwrites:** Writing new model weights into active memory risks read-while-write metastability or **mixed-model evaluation** (where early pipeline stages evaluate features against Model A and later stages evaluate against Model B).
3. **Host-Dependent Recovery:** When a newly deployed ML model exhibits anomalous behavior on live out-of-distribution traffic, waiting for a host CPU or human operator to re-upload the prior model takes milliseconds to seconds—long enough to cause catastrophic financial or network damage.

**The Invention** solves all three problems purely in single-clock-domain hardware with **zero pipeline drain, zero stall cycles, cryptographic/checksum arming interlocks, and 1-cycle autonomous hardware rollback**.

---

## 4. Detailed Hardware Embodiment (Reduction to Practice)

The architecture is implemented and verified in [gbdt_inference.sv](file:///Users/jeffboggs/boggs-systems/nanowire/rtl/gbdt_inference.sv) and [nanowire_top.sv](file:///Users/jeffboggs/boggs-systems/nanowire/rtl/nanowire_top.sv) inside a single transceiver-recovered clock domain (`clk`):

```text
  Out-of-Band Control Port (cfg_tree_we, cfg_bank_sel, cfg_tree_idx, cfg_tree_data)
       │
       ▼ [Write-Protect Interlock: blocked if cfg_bank_sel == active_bank && s2_valid]
  ┌─────────────────────────┐      ┌─────────────────────────┐
  │   BANK 0 SRAM (4 Trees) │      │   BANK 1 SRAM (4 Trees) │
  │   bank_armed[0] + CRC16 │      │   bank_armed[1] + CRC16 │
  └────────────┬────────────┘      └────────────┬────────────┘
               │                                │
               └──────────────┬─────────────────┘
                              ▼  eff_bank = (rollback_fire || swap_fire) ? ~active_bank : active_bank
                     ┌─────────────────┐
                     │  1-Cycle Mux &  │◄── cfg_bank_swap (frame-boundary aligned)
                     │  Epoch Tagger   │◄── hw_rollback_req (1-cycle autonomous undo)
                     └────────┬────────┘
                              ▼ (s3a_bank_epoch rides with packet — 0 drain cycles)
                     Parallel Tree Evaluator ─► Adder Tree ─► Downstream Risk Firewall
```

### Four Coupled Hardware Mechanisms

1. **Active-Bank Write-Protection Interlock (`write_allowed`):**
   - While live data is valid (`s2_valid == 1`), hardware gates `write_allowed = cfg_tree_we && ((cfg_bank_sel != active_bank) || !s2_valid)`, physically preventing any control-plane write from corrupting the currently active inference bank.
2. **Hardware Checksum & Integrity-Gated Arming (`bank_crc`, `bank_armed`):**
   - As model parameters are written to the inactive bank, hardware accumulates a running 16-bit integrity checksum (`bank_crc[cfg_bank_sel]`).
   - Writing any tree clears `bank_armed[cfg_bank_sel] <= 0`. Only when `cfg_bank_commit` is pulsed with a matching `cfg_bank_crc` does `bank_armed` transition to `1`.
   - Any swap request (`cfg_bank_swap`) targeting an unarmed bank is **physically rejected** (`swap_rejected <= 1`), leaving `active_bank` undisturbed.
3. **Zero-Drain Frame-Boundary Switching & Epoch Tagging (`eff_bank`, `s3_bank_epoch`):**
   - On a valid `swap_fire = !rollback_fire && cfg_bank_swap && bank_armed[~active_bank]`, `eff_bank` flips immediately at the inter-frame boundary so the arriving packet evaluates 100% under the new bank in the same clock cycle (**0 stall cycles, 0 dropped packets**), while `s3a_bank_epoch` tags the packet through downstream stages so telemetry/audit logs record the exact model bank used for every decision.
4. **1-Cycle Autonomous Hardware Rollback (`hw_rollback_req`, `rollback_fire`):**
   - Because the prior proven model remains intact and `bank_armed` in the alternate bank, asserting `hw_rollback_req` (from a downstream hardware anomaly or risk-trip detector) **atomically reverts `active_bank <= ~active_bank` in 1 clock cycle (~1.5–3.1 ns)** with zero host CPU involvement and zero dropped packets.

---

## 5. Verified Reduction-to-Practice Evidence

| Verification Check | Measured Result | Source |
| :--- | :--- | :--- |
| **Verilator 5.054 RTL + SVA (`make sim`)** | `1,024 / 1,024` ticks verified, **`0` bit mismatches** | `sim/tb_nanowire.cpp` |
| **Bad-CRC / Unarmed Swap Rejection** | `PASS` — `swap_rejected` asserted, `active_bank` held | `rtl/gbdt_inference.sv` |
| **Atomic Frame-Boundary Swap** | Tick `400`: Bank `0 → 1`, **`0` dropped ticks** | `rtl/gbdt_inference.sv` |
| **1-Cycle Autonomous Rollback** | Tick `750`: Bank `1 → 0`, `tx_rollback_event = 1`, **`0` dropped ticks** | `rtl/gbdt_inference.sv` |
| **Inline Formal SVA Invariants** | `0` violations across `swap_fire`, `write_allowed`, and `risk_gate` | `rtl/gbdt_inference.sv`, `rtl/risk_gate.sv` |

---

## 6. Draft Claim Candidates (For Patent Counsel)

### Independent Claims

* **Claim 1 (Apparatus — Integrated Circuit):** An integrated circuit for wire-speed streaming machine learning inference operating in a single clock domain, comprising: (a) a first on-chip memory bank and a second on-chip memory bank each configured to store quantized machine learning model parameters; (b) a write-protection interlock circuit configured to permit parameter writes only to an inactive one of the first and second memory banks while streaming data is valid; (c) an integrity verification circuit configured to compute a hardware checksum over parameters written to the inactive memory bank and assert an armed flag only upon a match with a committed reference checksum; (d) a frame-boundary switching multiplexer configured to atomically switch an active bank pointer between the first and second memory banks in a single clock cycle at a packet boundary without draining the pipeline, conditioned on the target bank's armed flag being asserted; and (e) a single-cycle autonomous rollback circuit configured to revert the active bank pointer to the prior armed memory bank in one clock cycle upon assertion of a hardware anomaly or risk-trip signal.
* **Claim 2 (Method):** A computer-implemented hardware method for zero-stall machine learning model updates in a streaming packet pipeline, comprising: evaluating incoming packets against a first armed on-chip memory bank; loading updated quantized model parameters into a second on-chip memory bank while hardware write-protection blocks writes to the first bank; verifying a hardware checksum of the second bank prior to setting an armed state; atomically switching packet evaluation to the second bank at an inter-packet boundary with zero stall cycles while tagging each packet with a single-bit bank epoch identifier; and autonomously reverting evaluation to the first bank in a single clock cycle upon a downstream hardware rollback trigger.
* **Claim 3 (Non-Transitory Hardware Description / Bitstream):** A non-transitory computer-readable medium storing hardware description code (RTL) or a synthesized FPGA bitstream which, when instantiated on programmable logic or fabricated as an ASIC, implements the apparatus of Claim 1.

### Dependent Claims (Narrowing & Fallbacks)

* **Claim 4:** The apparatus of Claim 1, wherein the quantized machine learning model comprises an ensemble of parallel decision trees (GBDTs) evaluated in a single combinational/pipelined stage.
* **Claim 5:** The apparatus of Claim 1, further comprising a single-bit epoch tag propagated alongside each packet from the inference stage through a downstream hardware risk gate to an audit telemetry ring.
* **Claim 6:** The apparatus of Claim 1, wherein the hardware anomaly signal is generated by a formally verified downstream financial risk firewall upon breach of a notional, position, price-collar, or kill-switch invariant.
* **Claim 7:** The apparatus of Claim 1, wherein attempting a swap to an unarmed bank asserts a hardware rejection flag without altering the active bank pointer or dropping an incoming packet.

---

## 7. Next Steps for Patent Counsel

1. **Prior-Art & FTO Search:** Focused USPTO/EPO search on dual-bank FPGA ML weight updates (AMD/Xilinx, Intel, Exegy, Myrtle.ai, Xelera, Arista/Metamako).
2. **Cross-Model Red-Team Review:** Independent §101 (*Alice*) and §103 (obviousness) critique of Claims 1–7 prior to provisional filing.
3. **Provisional Filing:** File USPTO/CIPO Provisional Application attaching `rtl/gbdt_inference.sv` and Verilator verification logs as concrete reduction-to-practice exhibits.
