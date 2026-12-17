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

struct Frame128 {
    uint64_t b0;
    uint64_t b1;
};

struct Frame192 {
    uint64_t b0;
    uint64_t b1;
    uint64_t b2;
};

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

static void pcis_write_burst(Vcl_nanowire_f2_top* dut, const std::vector<Frame192>& frames) {
    size_t nbeats = (frames.size() + 1) / 2; // 2 x 256-bit slots per 512-bit beat
    dut->sh_cl_dma_pcis_awid    = 1;
    dut->sh_cl_dma_pcis_awaddr  = 0;
    dut->sh_cl_dma_pcis_awlen   = (uint8_t)(nbeats - 1);
    dut->sh_cl_dma_pcis_awsize  = 6; // 64 bytes
    dut->sh_cl_dma_pcis_awburst = 1;
    dut->sh_cl_dma_pcis_awvalid = 1;
    dut->sh_cl_dma_pcis_bready  = 1;

    while (true) {
        dut->clk_main_a0 = 0; dut->eval();
        bool aw_r = dut->cl_sh_dma_pcis_awready;
        dut->clk_main_a0 = 1; dut->eval();
        if (aw_r) { dut->sh_cl_dma_pcis_awvalid = 0; break; }
    }

    for (size_t b = 0; b < nbeats; ++b) {
        uint32_t words[16] = {0};
        for (int s = 0; s < 2; ++s) {
            size_t idx = b * 2 + s;
            if (idx < frames.size()) {
                std::memcpy(&words[s * 8 + 0], &frames[idx].b0, 8);
                std::memcpy(&words[s * 8 + 2], &frames[idx].b1, 8);
                std::memcpy(&words[s * 8 + 4], &frames[idx].b2, 8);
            }
        }
        for (int w = 0; w < 16; ++w) dut->sh_cl_dma_pcis_wdata[w] = words[w];
        dut->sh_cl_dma_pcis_wstrb  = 0xFFFFFFFFFFFFFFFFULL;
        dut->sh_cl_dma_pcis_wlast  = (b + 1 == nbeats) ? 1 : 0;
        dut->sh_cl_dma_pcis_wvalid = 1;
        while (true) {
            dut->clk_main_a0 = 0; dut->eval();
            bool w_r = dut->cl_sh_dma_pcis_wready;
            dut->clk_main_a0 = 1; dut->eval();
            if (w_r) break;
        }
    }
    dut->sh_cl_dma_pcis_wvalid = 0;
    dut->sh_cl_dma_pcis_wlast  = 0;
    for (int t = 0; t < 32 && !dut->cl_sh_dma_pcis_bvalid; ++t) step(dut, 1);
    assert(dut->cl_sh_dma_pcis_bvalid == 1);
    step(dut, 1);
    dut->sh_cl_dma_pcis_bready = 0;
}

static std::vector<Frame128> pcis_read_beat(Vcl_nanowire_f2_top* dut, uint64_t addr) {
    dut->sh_cl_dma_pcis_arid    = 2;
    dut->sh_cl_dma_pcis_araddr  = addr;
    dut->sh_cl_dma_pcis_arlen   = 0; // 1 beat = up to 4 OE frames
    dut->sh_cl_dma_pcis_arsize  = 6;
    dut->sh_cl_dma_pcis_arburst = 1;
    dut->sh_cl_dma_pcis_arvalid = 1;
    dut->sh_cl_dma_pcis_rready  = 1;

    while (true) {
        dut->clk_main_a0 = 0; dut->eval();
        bool ar_r = dut->cl_sh_dma_pcis_arready;
        dut->clk_main_a0 = 1; dut->eval();
        if (ar_r) { dut->sh_cl_dma_pcis_arvalid = 0; break; }
    }
    for (int t = 0; t < 32 && !dut->cl_sh_dma_pcis_rvalid; ++t) step(dut, 1);
    assert(dut->cl_sh_dma_pcis_rvalid == 1);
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

    // 1. Verify OCL BAR0 magic & PCIS DMA magic
    uint32_t ocl_magic = ocl_read(dut, 0x1030);
    assert(ocl_magic == 0x4E574632U);
    auto st_frames = pcis_read_beat(dut, 0x1000);
    assert(!st_frames.empty() && (uint32_t)(st_frames[0].b0 & 0xFFFFFFFFU) == 0x4E57444DU); // "NWDM"
    std::cout << "[PASS] PCIS 1: OCL Magic=0x4E574632 (NWF2) & PCIS DMA Magic=0x4E57444D (NWDM)\n";

    // 2. Configure FULL_SHIELD, stage/flip Bank 1 lead-delta toxic model, provision NVDA underlying (slot 10)
    ocl_write(dut, 0x0000, 0x00000002); // op_mode=FULL_SHIELD
    for (int idx = 0; idx < 4; ++idx) {
        uint32_t sel = (4U << 9) | (4U << 6) | (4U << 3) | ((idx & 3U) << 1) | 1U;
        ocl_write(dut, 0x0024, sel);
        ocl_write(dut, 0x0028, ((uint32_t)(uint16_t)-1 << 16) | (uint16_t)-1);
        ocl_write(dut, 0x002C, ((uint32_t)(uint16_t)-30 << 16) | (uint16_t)0);
        ocl_write(dut, 0x0030, ((uint32_t)(uint16_t)0 << 16) | (uint16_t)-30);
        ocl_write(dut, 0x0034, (uint16_t)30);
    }
    uint16_t crc = 0;
    for (int idx = 0; idx < 4; ++idx) {
        crc ^= (uint16_t)-1 ^ (uint16_t)-1 ^ (uint16_t)0 ^
               (uint16_t)-30 ^ (uint16_t)-30 ^ (uint16_t)0 ^ (uint16_t)30;
    }
    ocl_write(dut, 0x0020, ((uint32_t)crc << 16) | (1U << 3) | 0x1U); // commit Bank 1
    ocl_write(dut, 0x0020, 0x2U);                                     // swap to Bank 1
    step(dut, 6);
    assert(dut->active_bank_out == 1);
    assert(dut->tx_laser_en == 1);

    // Provision slot 10 as NVDA Option Underlying (group_id=1, opt_role=1, opt_delta=255)
    ocl_write(dut, 0x0040, 10U | (1U << 10) | (2U << 12)); // slot=10, en=1, mode=2
    ocl_write(dut, 0x004C, 1U | (1U << 6) | (255U << 8));  // group=1, role=1, delta=255
    ocl_write(dut, 0x0048, 770010U);

    // 3. Stream a 2-beat (3-frame) 512-bit AXI4 PCIS write burst:
    //    Frame 0: CLI_NEW Bid on slot 0 (oid=5001)
    //    Frame 1: MD_TICK Bearish Sweep on slot 0 (lead=990 vs mid=1001) -> triggers 0xC1
    //    Frame 2: MD_TICK Bullish Sweep on slot 10 NVDA (lead=1015 vs mid=1001) -> triggers 0xC2 (group=1, mask=1)
    std::vector<Frame192> burst = {
        make_3beat(0x02, 0,  0, 0, 5001, 0,    1000, 10,   0,  0, 0, 0),
        make_3beat(0x01, 0,  0, 0, 1000, 10,   1002, 10,   0,  5, 990, 0),
        make_3beat(0x01, 10, 0, 0, 1000, 10,   1002, 10,   0,  5, 1015, 0),
    };
    pcis_write_burst(dut, burst);
    step(dut, 40);

    // 4. Read back packed 512-bit AXI4 PCIS OE Cancel burst
    auto oe_frames = pcis_read_beat(dut, 0x0000);
    assert(oe_frames.size() == 2);
    assert((oe_frames[0].b0 & 0xFF) == 0xC1);
    assert((oe_frames[1].b0 & 0xFF) == 0xC2);
    assert(((oe_frames[1].b0 >> 8) & 0x3F) == 1);  // group_id=1
    assert(((oe_frames[1].b0 >> 14) & 0x3) == 2);  // mask=2'b10 (Calls/Ask side)
    std::cout << "[PASS] PCIS 2: 2-Beat 512-bit Write Burst -> Unpacked 3 Frames -> Read Back 0xC1 + 0xC2 (group=1, mask=Calls)\n";
    std::cout << "ALL AWS F2 512-BIT PCIS DMA TESTS PASSED\n";

    delete dut;
    return 0;
}
