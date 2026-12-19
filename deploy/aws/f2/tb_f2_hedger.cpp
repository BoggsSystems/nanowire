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

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    auto* dut = new Vcl_nanowire_f2_top;
    dut->rst_main_n = 0;
    step(dut, 8);
    dut->rst_main_n = 1;
    step(dut, 8);

    // Enable FULL_SHIELD (op_mode=2) & Feature Mask = 0x7 (Hedger OFF)
    ocl_write(dut, 0x0000, 0x00000002);
    ocl_write(dut, 0x0054, 0x00000007);
    step(dut, 6);

    // Provision strike 16 (group 1) delta = +0.50 (+128 Q8.8) via Quoter CSR
    ocl_write(dut, 0x0064, 16U | (1U << 10));
    ocl_write(dut, 0x0068, 128U);
    ocl_write(dut, 0x006C, 1000U | (200U << 16));
    ocl_write(dut, 0x0070, 2U | (10U << 16));
    step(dut, 6);

    // Provision Hedger for group 1: enabled=1, hedge_sym=0, thresh=256 (1.00), max_qty=100
    ocl_write(dut, 0x0074, 1U | (1U << 6) | (0U << 7));
    ocl_write(dut, 0x0078, 256U | (100U << 16));
    step(dut, 6);

    // Test 1: Feature Gate OFF (bit 3 = 0) -> option fill emits 0 hedges
    pcis_write_single(dut, make_3beat(0x04, 16, 0, 1, 500, 0, 0, 100, 0, 0, 0, 0));
    step(dut, 20);
    assert(pcis_read_beat(dut, 0x0000).empty());
    assert(ocl_read(dut, 0x0124) == 0);
    std::cout << "[PASS] HEDGER 1: Feature Gate OFF emits 0 hedges\n";

    // Test 2: Enable All 4 Modules (REG_FEATURE_MASK = 0xF)
    ocl_write(dut, 0x0054, 0x0000000F);
    step(dut, 6);

    // Sell 100 Calls (sym=16, RPT_FILL=0, side=1 SELL, qty=100) -> net_delta = -50.00 -> BUY 50
    pcis_write_single(dut, make_3beat(0x04, 16, 0, 1, 501, 0, 0, 100, 0, 0, 0, 0));
    step(dut, 20);
    auto h1 = pcis_read_beat(dut, 0x0000);
    assert(h1.size() == 1 && (h1[0].b0 & 0xFF) == 0xC5);
    assert(((h1[0].b0 >> 8) & 0x3FF) == 0);   // hedge_sym = 0
    assert(((h1[0].b0 >> 18) & 0x1) == 0);    // side = 0 (BUY)
    assert(((h1[0].b0 >> 24) & 0xFFFF) == 50); // qty = 50
    assert((h1[0].b1 & 0x3F) == 1);           // group = 1
    assert(ocl_read(dut, 0x0124) == 1);
    std::cout << "[PASS] HEDGER 2: Sold 100x 0.50-delta Calls -> 0xC5 BUY 50 Futures (CNT=1)\n";

    // Test 3: Fractional accumulation: Buy 1 Call (+0.50) -> no hedge; Buy 1 more Call (+0.50 -> +1.00) -> SELL 1
    pcis_write_single(dut, make_3beat(0x04, 16, 0, 0, 502, 0, 0, 1, 0, 0, 0, 0));
    step(dut, 20);
    assert(pcis_read_beat(dut, 0x0000).empty());
    assert(ocl_read(dut, 0x0124) == 1);

    pcis_write_single(dut, make_3beat(0x04, 16, 0, 0, 503, 0, 0, 1, 0, 0, 0, 0));
    step(dut, 20);
    auto h2 = pcis_read_beat(dut, 0x0000);
    assert(h2.size() == 1 && (h2[0].b0 & 0xFF) == 0xC5);
    assert(((h2[0].b0 >> 18) & 0x1) == 1);    // side = 1 (SELL)
    assert(((h2[0].b0 >> 24) & 0xFFFF) == 1); // qty = 1
    assert(ocl_read(dut, 0x0124) == 2);
    std::cout << "[PASS] HEDGER 3: Fractional +0.50 + +0.50 Accumulation -> 0xC5 SELL 1 Future (CNT=2)\n";

    // Test 4: Global Kill Switch halts 0xC5 emission immediately
    ocl_write(dut, 0x0000, 0x00000006); // op_mode=2, kill_switch=1
    step(dut, 6);
    pcis_write_single(dut, make_3beat(0x04, 16, 0, 1, 504, 0, 0, 100, 0, 0, 0, 0));
    step(dut, 20);
    assert(pcis_read_beat(dut, 0x0000).empty());
    assert(ocl_read(dut, 0x0124) == 2);
    std::cout << "[PASS] HEDGER 4: Global Kill Switch halts 0xC5 emission\n";

    std::cout << "ALL NANOWIRE HEDGER AUTO-DELTA TESTS PASSED\n";
    delete dut;
    return 0;
}
