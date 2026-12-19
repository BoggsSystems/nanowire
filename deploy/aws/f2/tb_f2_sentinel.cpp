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

    // Enable FULL_SHIELD (op_mode=2) & Feature Mask = 0x3 (SHIELD_EN | SENTINEL_EN)
    ocl_write(dut, 0x0000, 0x00000002);
    ocl_write(dut, 0x0054, 0x00000003);
    step(dut, 6);

    // Test 1: Unprovisioned account 7 -> VETO_ACCT_DISABLED (0x20)
    pcis_write_single(dut, make_3beat(0x02, 0, 0, 0, 101, 7, 1000, 10, 0, 0, 0, 0));
    step(dut, 20);
    auto v1 = pcis_read_beat(dut, 0x0000);
    assert(v1.size() == 1 && (v1[0].b0 & 0xFF) == 0xC3);
    assert(((v1[0].b0 >> 24) & 0x3F) & 0x20);
    assert((v1[0].b1 & 0x3FF) == 7);
    std::cout << "[PASS] SENTINEL 1: VETO_ACCT_DISABLED (0xC3, acct=7)\n";

    // Provision account 7: enabled=1, kill=0, max_qty=50, max_collar=10, max_rate=3, max_notional=100000
    ocl_write(dut, 0x0058, 7U | (1U << 10) | (50U << 12));
    ocl_write(dut, 0x005C, 10U | (3U << 16));
    ocl_write(dut, 0x0060, 100000U);
    step(dut, 8);

    // Send MD_TICK (bid=1000, ask=1002 -> mid=1001) & valid order (px=1000, qty=10 -> not=10000)
    pcis_write_single(dut, make_3beat(0x01, 0, 0, 0, 1000, 10, 1002, 10, 0, 5, 1001, 0));
    pcis_write_single(dut, make_3beat(0x02, 0, 0, 0, 102, 7, 1000, 10, 0, 0, 0, 0));
    step(dut, 20);
    assert(pcis_read_beat(dut, 0x0000).empty());
    std::cout << "[PASS] SENTINEL 2: Valid Order Passed (no 0xC3)\n";

    // Test 3: Fat-finger max_qty (qty=80 > 50) -> VETO_MAX_QTY (0x04)
    pcis_write_single(dut, make_3beat(0x02, 0, 0, 0, 103, 7, 1000, 80, 0, 0, 0, 0));
    step(dut, 20);
    auto v3 = pcis_read_beat(dut, 0x0000);
    assert(v3.size() == 1 && (v3[0].b0 & 0xFF) == 0xC3 && (((v3[0].b0 >> 24) & 0x3F) & 0x04));
    std::cout << "[PASS] SENTINEL 3: VETO_MAX_QTY (qty=80 > 50)\n";

    // Test 4: Price collar (px=1050 vs mid=1001 -> |49| > 10) -> VETO_PRICE_COLLAR (0x08)
    pcis_write_single(dut, make_3beat(0x02, 0, 0, 0, 104, 7, 1050, 10, 0, 0, 0, 0));
    step(dut, 20);
    auto v4 = pcis_read_beat(dut, 0x0000);
    assert(v4.size() == 1 && (v4[0].b0 & 0xFF) == 0xC3 && (((v4[0].b0 >> 24) & 0x3F) & 0x08));
    std::cout << "[PASS] SENTINEL 4: VETO_PRICE_COLLAR (px=1050 vs mid=1001)\n";

    // Test 5: Max notional (used=10000 + 50*2000=100000 -> 110000 > 100000) -> VETO_NOTIONAL (0x02)
    pcis_write_single(dut, make_3beat(0x02, 0, 0, 0, 105, 7, 2000, 50, 0, 0, 0, 0));
    step(dut, 20);
    auto v5 = pcis_read_beat(dut, 0x0000);
    assert(v5.size() == 1 && (v5[0].b0 & 0xFF) == 0xC3 && (((v5[0].b0 >> 24) & 0x3F) & 0x02));
    std::cout << "[PASS] SENTINEL 5: VETO_NOTIONAL (110,000 > 100,000)\n";

    // Test 6: Rate limit (send 2 more valid orders -> rate=3, 4th trips VETO_RATE_LIMIT 0x10)
    pcis_write_single(dut, make_3beat(0x02, 0, 0, 0, 106, 7, 1000, 10, 0, 0, 0, 0));
    pcis_write_single(dut, make_3beat(0x02, 0, 0, 0, 107, 7, 1000, 10, 0, 0, 0, 0));
    pcis_write_single(dut, make_3beat(0x02, 0, 0, 0, 108, 7, 1000, 10, 0, 0, 0, 0));
    step(dut, 20);
    auto v6 = pcis_read_beat(dut, 0x0000);
    assert(v6.size() == 1 && (v6[0].b0 & 0xFF) == 0xC3 && (((v6[0].b0 >> 24) & 0x3F) & 0x10));
    std::cout << "[PASS] SENTINEL 6: VETO_RATE_LIMIT (4th order > max_rate=3)\n";

    // Test 7: Per-account kill switch -> VETO_KILL_SWITCH (0x01)
    ocl_write(dut, 0x0058, 7U | (1U << 10) | (1U << 11) | (50U << 12));
    ocl_write(dut, 0x0060, 100000U);
    step(dut, 8);
    pcis_write_single(dut, make_3beat(0x02, 0, 0, 0, 109, 7, 1000, 10, 0, 0, 0, 0));
    step(dut, 20);
    auto v7 = pcis_read_beat(dut, 0x0000);
    assert(v7.size() == 1 && (v7[0].b0 & 0xFF) == 0xC3 && (((v7[0].b0 >> 24) & 0x3F) & 0x01));
    std::cout << "[PASS] SENTINEL 7: VETO_KILL_SWITCH (acct_kill=1)\n";

    uint32_t veto_cnt = ocl_read(dut, 0x011C);
    assert(veto_cnt == 6);
    std::cout << "[PASS] SENTINEL CSR CNT_SENTINEL_VETOS = " << veto_cnt << "\n";
    std::cout << "ALL NANOWIRE SENTINEL PRE-TRADE RISK FIREWALL TESTS PASSED\n";

    delete dut;
    return 0;
}
