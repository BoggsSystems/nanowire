#include "Vnanowire_appliance_top.h"
#include "verilated.h"

#include <cassert>
#include <cstdint>
#include <iostream>
#include <random>
#include <vector>

struct TreeCfg {
    int root_feat, left_feat, right_feat;
    int16_t root_thresh, left_thresh, right_thresh;
    int16_t leaf0, leaf1, leaf2, leaf3;
};

static uint16_t compute_crc16(const std::vector<TreeCfg>& trees) {
    uint16_t crc = 0;
    for (const auto& t : trees) {
        crc ^= ((uint16_t)t.root_thresh ^ (uint16_t)t.left_thresh ^
                (uint16_t)t.right_thresh ^ (uint16_t)t.leaf0 ^
                (uint16_t)t.leaf1 ^ (uint16_t)t.leaf2 ^ (uint16_t)t.leaf3);
    }
    return crc;
}

class FuzzAppliance {
public:
    Vnanowire_appliance_top* dut;
    uint64_t ptp_ns = 1700000000000000000ULL;

    FuzzAppliance() {
        dut = new Vnanowire_appliance_top();
        dut->clk = 0;
        dut->rst_n = 0;
        dut->s_axi_aclk = 0;
        dut->s_axi_aresetn = 0;
        dut->s_axi_awaddr = 0;
        dut->s_axi_awvalid = 0;
        dut->s_axi_wdata = 0;
        dut->s_axi_wstrb = 0xF;
        dut->s_axi_wvalid = 0;
        dut->s_axi_bready = 1;
        dut->s_axi_araddr = 0;
        dut->s_axi_arvalid = 0;
        dut->s_axi_rready = 1;
        dut->s_axis_rx_tdata = 0;
        dut->s_axis_rx_tvalid = 0;
        dut->s_axis_rx_tlast = 0;
        dut->m_axis_oe_tready = 1;
        dut->m_axis_tap_tready = 1;
        dut->ptp_ts_ns = ptp_ns;
        dut->ptp_locked = 1;
        dut->hw_epo_kill_in = 0;
        dut->session_reset = 0;
    }

    ~FuzzAppliance() {
        dut->final();
        delete dut;
    }

    void step_clk(int n = 1) {
        for (int i = 0; i < n; ++i) {
            ptp_ns += 3;
            dut->ptp_ts_ns = ptp_ns;
            dut->clk = 1;
            dut->eval();
            dut->clk = 0;
            dut->eval();
        }
    }

    void step_axi(int n = 1) {
        for (int i = 0; i < n; ++i) {
            dut->s_axi_aclk = 1;
            dut->eval();
            step_clk(2);
            dut->s_axi_aclk = 0;
            dut->eval();
            step_clk(1);
        }
    }

    void reset() {
        dut->rst_n = 0;
        dut->s_axi_aresetn = 0;
        step_axi(4);
        dut->rst_n = 1;
        dut->s_axi_aresetn = 1;
        step_axi(4);
    }

    void axi_write(uint16_t addr, uint32_t data) {
        dut->s_axi_awaddr = addr & 0xFFF;
        dut->s_axi_awvalid = 1;
        dut->s_axi_wdata = data;
        dut->s_axi_wstrb = 0xF;
        dut->s_axi_wvalid = 1;
        dut->s_axi_bready = 1;
        dut->eval();
        for (int t = 0; t < 32 && !(dut->s_axi_awready && dut->s_axi_wready); ++t) step_axi(1);
        step_axi(1);
        dut->s_axi_awvalid = 0;
        dut->s_axi_wvalid = 0;
        dut->eval();
        for (int t = 0; t < 32 && !dut->s_axi_bvalid; ++t) step_axi(1);
        step_axi(3);
    }

    void load_bank(int bank_sel, const std::vector<TreeCfg>& trees) {
        for (int idx = 0; idx < 4; ++idx) {
            const auto& t = trees[idx];
            uint32_t sel = ((t.right_feat & 7) << 9) | ((t.left_feat & 7) << 6) |
                           ((t.root_feat & 7) << 3) | ((idx & 3) << 1) | (bank_sel & 1);
            axi_write(0x0024, sel);
            axi_write(0x0028, ((uint32_t)(uint16_t)t.left_thresh << 16) | (uint16_t)t.root_thresh);
            axi_write(0x002C, ((uint32_t)(uint16_t)t.leaf0 << 16) | (uint16_t)t.right_thresh);
            axi_write(0x0030, ((uint32_t)(uint16_t)t.leaf2 << 16) | (uint16_t)t.leaf1);
            axi_write(0x0034, (uint16_t)t.leaf3);
        }
        axi_write(0x0020, ((uint32_t)compute_crc16(trees) << 16) | ((bank_sel & 1) << 3) | 0x1);
    }
};

static uint64_t extreme_pattern(std::mt19937_64& rng, int mode) {
    switch (mode) {
        case 0: return 0ULL;
        case 1: return 0xFFFFFFFFFFFFFFFFULL;
        case 2: return 0x8000800080008000ULL; // INT16_MIN packed
        case 3: return 0x7FFF7FFF7FFF7FFFULL; // INT16_MAX packed
        default: return rng();
    }
}

int main() {
    FuzzAppliance f;
    f.reset();

    TreeCfg t{4, 4, 4, -1, -1, 0, -30, -30, 0, 30};
    f.load_bank(0, {t, t, t, t});
    f.axi_write(0x0018, 1000000); // large watchdog limit for fuzzing
    // SHADOW_TAP (op_mode=0), wdog_en=1, kick=1
    f.axi_write(0x0000, (1 << 4) | (1 << 3) | 0x0);

    std::mt19937_64 rng(0xB0665001ULL);

    // Phase 1: 100,000 cycles in SHADOW_TAP -> tx_laser_en MUST remain 0
    for (int cyc = 0; cyc < 100000; ++cyc) {
        int pat = (cyc < 1000) ? (cyc % 5) : 4;
        f.dut->s_axis_rx_tvalid = (rng() % 5 != 0) ? 1 : 0;
        f.dut->s_axis_rx_tdata = extreme_pattern(rng, pat);
        f.dut->s_axis_rx_tlast = (rng() % 4 == 0) ? 1 : 0;
        f.dut->m_axis_oe_tready = 1;
        f.dut->m_axis_tap_tready = 1;
        f.step_clk(1);
        assert(f.dut->tx_laser_en == 0 && "SHADOW_TAP invariant violated: tx_laser_en != 0");
    }

    // Phase 2: 250,000 cycles in FULL_SHIELD with extreme boundaries, truncated/jumbo frames & backpressure
    f.axi_write(0x0000, (1 << 4) | (1 << 3) | 0x2); // FULL_SHIELD
    int stall_streak = 0;
    int max_recovery_stall = 0;
    uint64_t oe_beats_observed = 0;

    for (int cyc = 0; cyc < 250000; ++cyc) {
        bool allow_ready = (cyc % 32) < 24;
        f.dut->m_axis_oe_tready = allow_ready ? 1 : 0;
        f.dut->m_axis_tap_tready = allow_ready ? 1 : 0;

        int pat = (cyc % 20 == 0) ? ((cyc / 20) % 4) : 4;
        f.dut->s_axis_rx_tvalid = (rng() % 4 != 0) ? 1 : 0;
        f.dut->s_axis_rx_tdata = extreme_pattern(rng, pat);
        // Mix truncated 1-beat packets, normal 3-beat packets, and oversized 16-beat packets
        if (cyc % 17 == 0) f.dut->s_axis_rx_tlast = 1;
        else if (cyc % 19 == 0) f.dut->s_axis_rx_tlast = 0;
        else f.dut->s_axis_rx_tlast = (rng() % 3 == 0) ? 1 : 0;

        f.step_clk(1);
        if (f.dut->m_axis_oe_tvalid && f.dut->m_axis_oe_tready) oe_beats_observed++;

        if (allow_ready && !f.dut->s_axis_rx_tready) {
            stall_streak++;
            if (stall_streak > max_recovery_stall) max_recovery_stall = stall_streak;
            assert(stall_streak <= 64 && "Permanent s_axis_rx_tready deadlock detected!");
        } else {
            stall_streak = 0;
        }
    }

    // Phase 3: 50,000 cycles of mid-packet EPO kill & session_reset abuse
    f.dut->m_axis_oe_tready = 1;
    f.dut->m_axis_tap_tready = 1;
    for (int cyc = 0; cyc < 50000; ++cyc) {
        bool epo = ((cyc / 100) % 5 == 2);
        bool srst = (cyc % 250 == 125);
        f.dut->hw_epo_kill_in = epo ? 1 : 0;
        f.dut->session_reset = srst ? 1 : 0;
        f.dut->s_axis_rx_tvalid = 1;
        f.dut->s_axis_rx_tdata = rng();
        f.dut->s_axis_rx_tlast = (cyc % 3 == 2) ? 1 : 0;
        f.step_clk(1);
        if (epo) {
            assert(f.dut->tx_laser_en == 0 && "EPO kill failed to drop tx_laser_en!");
        }
    }
    f.dut->hw_epo_kill_in = 0;
    f.dut->session_reset = 0;
    f.dut->s_axis_rx_tvalid = 0;
    f.step_clk(16);
    assert(f.dut->s_axis_rx_tready == 1 && "Failed to recover s_axis_rx_tready after EPO/reset");

    std::cout << "==========================================================\n";
    std::cout << "  NANOWIRE APPLIANCE RTL FUZZING & BOUNDARY ABUSE SUITE\n";
    std::cout << "==========================================================\n";
    std::cout << "  Phase 1 (SHADOW_TAP 100k cycles)  : PASS (tx_laser_en=0)\n";
    std::cout << "  Phase 2 (FULL_SHIELD 250k cycles) : PASS (max_stall=" << max_recovery_stall
              << ", oe_beats=" << oe_beats_observed << ")\n";
    std::cout << "  Phase 3 (EPO/Reset 50k cycles)    : PASS (clean recovery)\n";
    std::cout << "  Total Abused Cycles               : 400,000 (0 defects)\n";
    std::cout << "==========================================================\n";
    return 0;
}
