#include "Vparsers_tb_top.h"
#include "verilated.h"

#include <cassert>
#include <cstdint>
#include <iostream>
#include <random>

class FuzzParsers {
public:
    Vparsers_tb_top* dut;
    uint64_t ptp_ns = 1700000001234567890ULL;

    FuzzParsers() {
        dut = new Vparsers_tb_top();
        dut->clk = 0;
        dut->rst_n = 0;
        dut->sbe_axis_tdata = 0;
        dut->sbe_axis_tvalid = 0;
        dut->sbe_axis_tlast = 0;
        dut->ptp_ts_ns = ptp_ns;
        dut->tx_laser_en = 1;
        dut->ouch_rx_tdata = 0;
        dut->ouch_rx_tvalid = 0;
        dut->ouch_rx_tlast = 0;
        dut->shield_cxl_valid = 0;
        dut->shield_cxl_side = 0;
        dut->shield_cxl_sym = 0;
        dut->shield_cxl_order_id = 0;
        dut->ouch_tx_tready = 1;
    }

    ~FuzzParsers() {
        dut->final();
        delete dut;
    }

    void step(int n = 1) {
        for (int i = 0; i < n; ++i) {
            ptp_ns += 3;
            dut->ptp_ts_ns = ptp_ns;
            dut->clk = 1;
            dut->eval();
            dut->clk = 0;
            dut->eval();
        }
    }
};

int main() {
    FuzzParsers f;
    f.dut->rst_n = 0;
    f.step(6);
    f.dut->rst_n = 1;
    f.step(4);

    std::mt19937_64 rng(0xB0665002ULL);
    uint64_t ouch_tx_beats = 0;
    int tx_stall = 0;
    int max_tx_stall = 0;

    // 250,000 cycles of random, truncated, jumbo & boundary SBE + OUCH 5.0 wire fuzzing
    for (int cyc = 0; cyc < 250000; ++cyc) {
        bool laser = (cyc % 1000) >= 200; // 20% SHADOW lockout, 80% armed
        bool ready = (cyc % 16) < 12;

        f.dut->tx_laser_en = laser ? 1 : 0;
        f.dut->ouch_tx_tready = ready ? 1 : 0;

        f.dut->sbe_axis_tvalid = (rng() % 3 != 0) ? 1 : 0;
        f.dut->sbe_axis_tdata = (cyc % 25 == 0) ? 0xFFFFFFFFFFFFFFFFULL : rng();
        f.dut->sbe_axis_tlast = (rng() % 4 == 0) ? 1 : 0;

        f.dut->ouch_rx_tvalid = (rng() % 3 != 0) ? 1 : 0;
        f.dut->ouch_rx_tdata = (cyc % 29 == 0) ? 0ULL : rng();
        f.dut->ouch_rx_tlast = (rng() % 5 == 0) ? 1 : 0;

        f.dut->shield_cxl_valid = (rng() % 17 == 0) ? 1 : 0;
        f.dut->shield_cxl_side = rng() & 1;
        f.dut->shield_cxl_sym = rng() & 0xFF;
        f.dut->shield_cxl_order_id = (uint32_t)rng();

        f.step(1);

        if (!laser) {
            assert(f.dut->ouch_tx_tvalid == 0 && "tx_laser_en=0 leaked OUCH TX beat!");
        }
        if (f.dut->ouch_tx_tvalid && f.dut->ouch_tx_tready) {
            ouch_tx_beats++;
        }
        if (ready && !f.dut->sbe_axis_tready) {
            tx_stall++;
            if (tx_stall > max_tx_stall) max_tx_stall = tx_stall;
            assert(tx_stall <= 64 && "SBE parser tready deadlocked!");
        } else {
            tx_stall = 0;
        }
    }

    std::cout << "==========================================================\n";
    std::cout << "  NANOWIRE SBE & OUCH 5.0 PARSER FUZZING SUITE\n";
    std::cout << "==========================================================\n";
    std::cout << "  Abused Wire Cycles   : 250,000\n";
    std::cout << "  tx_laser_en Lockout  : PASS (0 leaked TX beats)\n";
    std::cout << "  Max Backpressure     : " << max_tx_stall << " cycles (0 deadlocks)\n";
    std::cout << "  OUCH TX Beats Egress : " << ouch_tx_beats << "\n";
    std::cout << "==========================================================\n";
    return 0;
}
