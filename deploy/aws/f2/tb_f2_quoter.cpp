#include <cassert>
#include <cstdint>
#include <cstring>
#include <iostream>
#include <vector>
#include "Vcl_nanowire_f2_top.h"
#include "verilated.h"

static void step(Vcl_nanowire_f2_top* dut, int n = 1) {
    for (int i = 0; i < n; ++i) {
        dut->clk_main_a0 = 0;
        dut->eval();
        dut->clk_main_a0 = 1;
        dut->eval();
    }
}

static void ocl_write(Vcl_nanowire_f2_top* dut, uint32_t addr, uint32_t data) {
    dut->ocl_cl_awaddr  = addr;
    dut->ocl_cl_awvalid = 1;
    dut->ocl_cl_wdata   = data;
    dut->ocl_cl_wstrb   = 0xF;
    dut->ocl_cl_wvalid  = 1;
    dut->ocl_cl_bready  = 1;
    bool aw_done = false, w_done = false;
    for (int t = 0; t < 32; ++t) {
        dut->clk_main_a0 = 0;
        dut->eval();
        bool aw_r = dut->cl_ocl_awready;
        bool w_r  = dut->cl_ocl_wready;
        dut->clk_main_a0 = 1;
        dut->eval();
        if (dut->ocl_cl_awvalid && aw_r) aw_done = true;
        if (dut->ocl_cl_wvalid  && w_r)  w_done  = true;
        if (aw_done) dut->ocl_cl_awvalid = 0;
        if (w_done)  dut->ocl_cl_wvalid  = 0;
        if (dut->cl_ocl_bvalid) break;
    }
    step(dut, 1);
    dut->ocl_cl_bready = 0;
    step(dut, 2);
}

static uint32_t ocl_read(Vcl_nanowire_f2_top* dut, uint32_t addr) {
    dut->ocl_cl_araddr  = addr;
    dut->ocl_cl_arvalid = 1;
    dut->ocl_cl_rready  = 1;
    uint32_t res = 0;
    for (int t = 0; t < 32; ++t) {
        dut->clk_main_a0 = 0;
        dut->eval();
        bool ar_r = dut->cl_ocl_arready;
        dut->clk_main_a0 = 1;
        dut->eval();
        if (dut->ocl_cl_arvalid && ar_r) dut->ocl_cl_arvalid = 0;
        if (dut->cl_ocl_rvalid) {
            res = dut->cl_ocl_rdata;
            break;
        }
    }
    step(dut, 1);
    dut->ocl_cl_rready = 0;
    step(dut, 2);
    return res;
}

struct Frame128 { uint64_t b0; uint64_t b1; };
struct Frame192 { uint64_t b0; uint64_t b1; uint64_t b2; };

static Frame192 make_3beat(uint8_t msg_type, uint16_t sym_id, uint8_t sub_type, uint8_t side,
                           int16_t f0, int16_t f1, int16_t f2, int16_t f3,
                           int16_t f4, int16_t f5, int16_t f6, int16_t f7) {
    Frame192 fr{};
    fr.b0 = (uint64_t)msg_type | ((uint64_t)(sym_id & 7) << 8) |
            ((uint64_t)(sub_type & 3) << 11) | ((uint64_t)(side & 1) << 13) |
            ((uint64_t)(uint16_t)f0 << 16) | ((uint64_t)(uint16_t)f1 << 32) |
            ((uint64_t)(uint16_t)f2 << 48);
    fr.b1 = (uint64_t)(uint16_t)f3 | ((uint64_t)(uint16_t)f4 << 16) |
            ((uint64_t)(uint16_t)f5 << 32) | ((uint64_t)(uint16_t)f6 << 48);
    fr.b2 = (uint64_t)(uint16_t)f7 | ((uint64_t)((sym_id >> 3) & 0x7F) << 16);
    return fr;
}

static void pcis_write_single(Vcl_nanowire_f2_top* dut, const Frame192& fr) {
    dut->sh_cl_dma_pcis_awid    = 1;
    dut->sh_cl_dma_pcis_awaddr  = 0;
    dut->sh_cl_dma_pcis_awlen   = 0;
    dut->sh_cl_dma_pcis_awsize  = 6;
    dut->sh_cl_dma_pcis_awburst = 1;
    dut->sh_cl_dma_pcis_awvalid = 1;
    dut->sh_cl_dma_pcis_bready  = 1;
    while (true) {
        dut->clk_main_a0 = 0; dut->eval();
        bool r = dut->cl_sh_dma_pcis_awready;
        dut->clk_main_a0 = 1; dut->eval();
        if (r) break;
    }
    dut->sh_cl_dma_pcis_awvalid = 0;

    std::memset(&dut->sh_cl_dma_pcis_wdata[0], 0, 64);
    std::memcpy(&dut->sh_cl_dma_pcis_wdata[0], &fr.b0, 8);
    std::memcpy(&dut->sh_cl_dma_pcis_wdata[2], &fr.b1, 8);
    std::memcpy(&dut->sh_cl_dma_pcis_wdata[4], &fr.b2, 8);
    dut->sh_cl_dma_pcis_wstrb  = 0xFFFFFFFFFFFFFFFFULL;
    dut->sh_cl_dma_pcis_wlast  = 1;
    dut->sh_cl_dma_pcis_wvalid = 1;
    while (true) {
        dut->clk_main_a0 = 0; dut->eval();
        bool r = dut->cl_sh_dma_pcis_wready;
        dut->clk_main_a0 = 1; dut->eval();
        if (r) break;
    }
    dut->sh_cl_dma_pcis_wvalid = 0;
    dut->sh_cl_dma_pcis_wlast  = 0;
    for (int t = 0; t < 32 && !dut->cl_sh_dma_pcis_bvalid; ++t) step(dut, 1);
    step(dut, 1);
    dut->sh_cl_dma_pcis_bready = 0;
}

static std::vector<Frame128> pcis_read_beat(Vcl_nanowire_f2_top* dut, uint64_t addr) {
    dut->sh_cl_dma_pcis_arid    = 2;
    dut->sh_cl_dma_pcis_araddr  = addr;
    dut->sh_cl_dma_pcis_arlen   = 0;
    dut->sh_cl_dma_pcis_arsize  = 6;
    dut->sh_cl_dma_pcis_arburst = 1;
    dut->sh_cl_dma_pcis_arvalid = 1;
    dut->sh_cl_dma_pcis_rready  = 1;
    while (true) {
        dut->clk_main_a0 = 0; dut->eval();
        bool r = dut->cl_sh_dma_pcis_arready;
        dut->clk_main_a0 = 1; dut->eval();
        if (r) break;
    }
    dut->sh_cl_dma_pcis_arvalid = 0;
    for (int t = 0; t < 32 && !dut->cl_sh_dma_pcis_rvalid; ++t) step(dut, 1);
    std::vector<Frame128> out;
    for (int s = 0; s < 4; ++s) {
        Frame128 f{};
        std::memcpy(&f.b0, &dut->cl_sh_dma_pcis_rdata[s * 4 + 0], 8);
        std::memcpy(&f.b1, &dut->cl_sh_dma_pcis_rdata[s * 4 + 2], 8);
        if ((f.b0 & 0xFF) != 0) out.push_back(f);
    }
    step(dut, 1);
    dut->sh_cl_dma_pcis_rready = 0;
    return out;
}

static void provision_strike(Vcl_nanowire_f2_top* dut, uint16_t slot, bool is_put,
                             int16_t delta_q8, int16_t gamma_q8,
                             int16_t ref_spot, int16_t ref_theo,
                             uint16_t half_spread, uint16_t qty) {
    uint32_t cfg0 = (slot & 0x3FFU) | (1U << 10) | ((is_put ? 1U : 0U) << 11);
    uint32_t greeks = ((uint32_t)(uint16_t)delta_q8) | (((uint32_t)(uint16_t)gamma_q8) << 16);
    uint32_t ref    = ((uint32_t)(uint16_t)ref_spot) | (((uint32_t)(uint16_t)ref_theo) << 16);
    uint32_t sq     = ((uint32_t)half_spread) | (((uint32_t)qty) << 16);
    ocl_write(dut, 0x0064, cfg0);
    ocl_write(dut, 0x0068, greeks);
    ocl_write(dut, 0x006C, ref);
    ocl_write(dut, 0x0070, sq);
    step(dut, 6);
}

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    auto* dut = new Vcl_nanowire_f2_top;
    dut->rst_main_n = 0;
    step(dut, 8);
    dut->rst_main_n = 1;
    step(dut, 8);

    // Enable FULL_SHIELD (op_mode=2) and Feature Mask = 0x3 (Shield + Sentinel, Quoter OFF)
    ocl_write(dut, 0x0000, 0x00000002);
    ocl_write(dut, 0x0054, 0x00000003);
    step(dut, 6);

    // Provision Underlying Symbol 0 in Group 1 (opt_role = 1)
    ocl_write(dut, 0x004C, 1U | (1U << 6)); // group_id=1, opt_role=1
    ocl_write(dut, 0x0040, 0U | (1U << 10)); // slot=0, enabled=1
    ocl_write(dut, 0x0044, 1000U);
    ocl_write(dut, 0x0048, 5001U);
    step(dut, 6);

    // Provision 3 strikes in Group 1: slots (1<<4)|0 = 16, 17, 18
    // 1) ATM Call: delta=+0.50 (128), gamma=+0.10*256? Wait: 0.5*Gamma in Q8.8: let gamma_q8 = 26 (~0.10156),
    //    or exact integer math: let gamma_q8 = 655 (so (655 * 100) >> 16 = 0? No: 655*100/65536 = 0.999 -> 0).
    //    Use dS = +20 ticks: dS^2 = 400.
    //    With gamma_q8 = 512 (0.5*Gamma = 2.0/256? In Q8.8, 512/65536 = 1/128 -> 400/128 = 3 ticks):
    //    Let's test exact Q8.8 numbers:
    //    Strike 16 (ATM Call): delta_q8 = +128 (+0.50), gamma_q8 = +512, ref_spot=1000, ref_theo=200, hs=2, qty=10
    //      For dS = +20: delta_term = (128*20)>>8 = 10; gamma_term = (512*400)>>16 = 3 => theo = 213 => bid=211, ask=215
    //    Strike 17 (OTM Call): delta_q8 = +64 (+0.25), gamma_q8 = +256, ref_spot=1000, ref_theo=100, hs=3, qty=15
    //      For dS = +20: delta_term = (64*20)>>8 = 5; gamma_term = (256*400)>>16 = 1 => theo = 106 => bid=103, ask=109
    //    Strike 18 (ATM Put):  delta_q8 = -128 (-0.50), gamma_q8 = +512, ref_spot=1000, ref_theo=200, hs=2, qty=10
    //      For dS = +20: delta_term = (-128*20)>>8 = -10; gamma_term = (512*400)>>16 = 3 => theo = 193 => bid=191, ask=195
    provision_strike(dut, 16, false,  128, 512, 1000, 200, 2, 10);
    provision_strike(dut, 17, false,   64, 256, 1000, 100, 3, 15);
    provision_strike(dut, 18, true,  -128, 512, 1000, 200, 2, 10);

    // Test 1: Quoter OFF (REG_FEATURE_MASK bit 2 = 0) -> 0xC4 count must be 0
    pcis_write_single(dut, make_3beat(0x01, 0, 0, 0, 1019, 10, 1021, 10, 0, 5, 1020, 0));
    step(dut, 24);
    assert(pcis_read_beat(dut, 0x0000).empty());
    assert(ocl_read(dut, 0x0120) == 0);
    std::cout << "[PASS] QUOTER 1: Feature Gate OFF emits 0 quotes\n";

    // Test 2: Enable Quoter (REG_FEATURE_MASK = 0x7) and send underlying tick mid=1020 (+20 move)
    ocl_write(dut, 0x0054, 0x00000007);
    step(dut, 6);
    pcis_write_single(dut, make_3beat(0x01, 0, 0, 0, 1019, 10, 1021, 10, 0, 5, 1020, 0));
    step(dut, 24);

    auto q_frames = pcis_read_beat(dut, 0x0000);
    assert(q_frames.size() == 3);
    for (size_t i = 0; i < q_frames.size(); ++i) {
        uint64_t b0 = q_frames[i].b0;
        uint64_t b1 = q_frames[i].b1;
        assert((b0 & 0xFF) == 0xC4);
        uint16_t qty  = (uint16_t)((b0 >> 16) & 0xFFFF);
        int16_t  bid  = (int16_t)((b0 >> 32) & 0xFFFF);
        int16_t  ask  = (int16_t)((b0 >> 48) & 0xFFFF);
        uint16_t slot = (uint16_t)(b1 & 0x3FF);
        uint16_t grp  = (uint16_t)((b1 >> 10) & 0x3F);
        assert(grp == 1);
        if (slot == 16) { assert(bid == 211 && ask == 215 && qty == 10); }
        else if (slot == 17) { assert(bid == 103 && ask == 109 && qty == 15); }
        else if (slot == 18) { assert(bid == 191 && ask == 195 && qty == 10); }
        else { assert(false && "Unexpected strike slot"); }
    }
    assert(ocl_read(dut, 0x0120) == 3);
    std::cout << "[PASS] QUOTER 2: 3-Strike Delta-Gamma Reprice (0xC4) verified (bid/ask exact, CNT=3)\n";

    // Test 3: Global Kill Switch halts Quoter immediately
    ocl_write(dut, 0x0000, 0x00000006); // op_mode=2, kill_switch=1 (bit 2)
    step(dut, 6);
    pcis_write_single(dut, make_3beat(0x01, 0, 0, 0, 1029, 10, 1031, 10, 0, 5, 1030, 0));
    step(dut, 24);
    assert(pcis_read_beat(dut, 0x0000).empty());
    assert(ocl_read(dut, 0x0120) == 3);
    std::cout << "[PASS] QUOTER 3: Global Kill Switch halts 0xC4 emission\n";

    std::cout << "ALL NANOWIRE QUOTER DELTA-GAMMA TESTS PASSED\n";
    delete dut;
    return 0;
}
