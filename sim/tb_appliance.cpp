#include "Vnanowire_appliance_top.h"
#include "verilated.h"

#include <arpa/inet.h>
#include <netinet/in.h>
#include <sys/socket.h>
#include <unistd.h>

#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <iostream>
#include <sstream>
#include <string>
#include <vector>

struct CapturedFrame {
    uint64_t b0;
    uint64_t b1;
};

struct TreeCfg {
    int root_feat, left_feat, right_feat;
    int16_t root_thresh, left_thresh, right_thresh;
    int16_t leaf0, leaf1, leaf2, leaf3;
};

static uint16_t compute_crc16(const std::vector<TreeCfg>& trees) {
    uint16_t crc = 0;
    for (const auto& t : trees) {
        uint16_t txor = ((uint16_t)t.root_thresh ^ (uint16_t)t.left_thresh ^
                         (uint16_t)t.right_thresh ^ (uint16_t)t.leaf0 ^
                         (uint16_t)t.leaf1 ^ (uint16_t)t.leaf2 ^ (uint16_t)t.leaf3);
        crc ^= txor;
    }
    return crc;
}

class ApplianceHarness {
public:
    Vnanowire_appliance_top* dut;
    std::vector<CapturedFrame> oe_frames;
    std::vector<CapturedFrame> tap_frames;
    uint64_t oe_b0 = 0;
    bool oe_in_pkt = false;
    uint64_t tap_b0 = 0;
    bool tap_in_pkt = false;
    uint64_t ptp_ns = 1700000000000000000ULL;

    ApplianceHarness() {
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

    ~ApplianceHarness() {
        dut->final();
        delete dut;
    }

    void step_clk(int n = 1) {
        for (int i = 0; i < n; ++i) {
            ptp_ns += 3; // ~3.1 ns per 322 MHz cycle
            dut->ptp_ts_ns = ptp_ns;

            dut->clk = 1;
            dut->eval();

            if (dut->m_axis_oe_tvalid && dut->m_axis_oe_tready) {
                if (!oe_in_pkt) {
                    oe_b0 = dut->m_axis_oe_tdata;
                    oe_in_pkt = true;
                    if (dut->m_axis_oe_tlast) {
                        oe_frames.push_back({oe_b0, oe_b0});
                        oe_in_pkt = false;
                    }
                } else {
                    oe_frames.push_back({oe_b0, dut->m_axis_oe_tdata});
                    oe_in_pkt = false;
                }
            }
            if (dut->m_axis_tap_tvalid && dut->m_axis_tap_tready) {
                if (!tap_in_pkt) {
                    tap_b0 = dut->m_axis_tap_tdata;
                    tap_in_pkt = true;
                    if (dut->m_axis_tap_tlast) {
                        tap_frames.push_back({tap_b0, tap_b0});
                        tap_in_pkt = false;
                    }
                } else {
                    tap_frames.push_back({tap_b0, dut->m_axis_tap_tdata});
                    tap_in_pkt = false;
                }
            }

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
        oe_frames.clear();
        tap_frames.clear();
    }

    void axi_write(uint16_t addr, uint32_t data) {
        dut->s_axi_awaddr = addr & 0xFFF;
        dut->s_axi_awvalid = 1;
        dut->s_axi_wdata = data;
        dut->s_axi_wstrb = 0xF;
        dut->s_axi_wvalid = 1;
        dut->s_axi_bready = 1;
        dut->eval();

        for (int t = 0; t < 32 && !(dut->s_axi_awready && dut->s_axi_wready); ++t) {
            step_axi(1);
        }
        step_axi(1); // handshake posedge
        dut->s_axi_awvalid = 0;
        dut->s_axi_wvalid = 0;
        dut->eval();

        for (int t = 0; t < 32 && !dut->s_axi_bvalid; ++t) {
            step_axi(1);
        }
        step_axi(3); // complete bvalid & CDC propagation
    }

    uint32_t axi_read(uint16_t addr) {
        step_axi(2); // flush 2-FF clk -> s_axi_aclk readback sync
        dut->s_axi_araddr = addr & 0xFFF;
        dut->s_axi_arvalid = 1;
        dut->s_axi_rready = 1;
        dut->eval();

        for (int t = 0; t < 32 && !dut->s_axi_arready; ++t) {
            step_axi(1);
        }
        step_axi(1); // ar handshake posedge -> rvalid becomes 1
        dut->s_axi_arvalid = 0;
        dut->eval();

        for (int t = 0; t < 32 && !dut->s_axi_rvalid; ++t) {
            step_axi(1);
        }
        uint32_t val = dut->s_axi_rdata;
        step_axi(1); // complete rvalid && rready
        return val;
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
        uint16_t crc = compute_crc16(trees);
        axi_write(0x0020, ((uint32_t)crc << 16) | ((bank_sel & 1) << 3) | 0x1);
    }

    void send_axis_3beat(uint8_t msg_type, uint16_t sym_id, uint8_t sub_type, uint8_t side,
                         int16_t f0, int16_t f1, int16_t f2, int16_t f3,
                         int16_t f4, int16_t f5, int16_t f6, int16_t f7) {
        uint64_t b0 = (uint64_t)msg_type | ((uint64_t)(sym_id & 7) << 8) |
                      ((uint64_t)(sub_type & 3) << 11) | ((uint64_t)(side & 1) << 13) |
                      ((uint64_t)(uint16_t)f0 << 16) | ((uint64_t)(uint16_t)f1 << 32) |
                      ((uint64_t)(uint16_t)f2 << 48);
        uint64_t b1 = (uint64_t)(uint16_t)f3 | ((uint64_t)(uint16_t)f4 << 16) |
                      ((uint64_t)(uint16_t)f5 << 32) | ((uint64_t)(uint16_t)f6 << 48);
        uint64_t b2 = (uint64_t)(uint16_t)f7 | ((uint64_t)((sym_id >> 3) & 0x7F) << 16);

        dut->s_axis_rx_tvalid = 1;
        dut->s_axis_rx_tdata = b0;
        dut->s_axis_rx_tlast = 0;
        step_clk(1);

        dut->s_axis_rx_tdata = b1;
        dut->s_axis_rx_tlast = 0;
        step_clk(1);

        dut->s_axis_rx_tdata = b2;
        dut->s_axis_rx_tlast = 1;
        step_clk(1);

        dut->s_axis_rx_tvalid = 0;
        dut->s_axis_rx_tlast = 0;
        dut->s_axis_rx_tdata = 0;
    }

    void send_md_tick(uint16_t sym_id, int16_t bid_px, int16_t bid_qty, int16_t ask_px, int16_t ask_qty,
                      int16_t trade_sq, int16_t order_qty, int16_t lead_mid, int16_t liq_signed) {
        send_axis_3beat(0x01, sym_id, 0, 0, bid_px, bid_qty, ask_px, ask_qty,
                        trade_sq, order_qty, lead_mid, liq_signed);
        step_clk(12);
    }

    void send_cli_new(uint16_t sym_id, uint8_t side, uint32_t order_id, int16_t price, int16_t qty) {
        send_axis_3beat(0x02, sym_id, 0, side,
                        (int16_t)(order_id & 0xFFFF), (int16_t)((order_id >> 16) & 0xFFFF),
                        price, qty, 0, 0, 0, 0);
        step_clk(4);
    }

    void send_exch_rpt(uint16_t sym_id, uint8_t rpt_type, uint8_t side, uint32_t order_id, int16_t fill_qty) {
        send_axis_3beat(0x04, sym_id, rpt_type, side,
                        (int16_t)(order_id & 0xFFFF), (int16_t)((order_id >> 16) & 0xFFFF),
                        0, fill_qty, 0, 0, 0, 0);
        step_clk(4);
    }

    void provision_symbol(uint16_t slot, uint32_t sec_id, bool enabled, bool kill,
                          uint8_t mode, uint8_t skew, int16_t max_pos,
                          uint8_t group_id = 0, uint8_t opt_role = 0, uint8_t opt_delta = 0) {
        uint32_t reg_slot = (slot & 0x3FF) | ((enabled ? 1U : 0U) << 10) |
                            ((kill ? 1U : 0U) << 11) | ((uint32_t)(mode & 3) << 12) |
                            ((uint32_t)(skew & 0xF) << 14);
        uint32_t reg_opt = (group_id & 0x3F) | ((uint32_t)(opt_role & 3) << 6) |
                           ((uint32_t)opt_delta << 8);
        axi_write(0x0040, reg_slot);
        axi_write(0x0044, (uint16_t)max_pos);
        axi_write(0x004C, reg_opt);
        axi_write(0x0048, sec_id);
    }
};

static std::vector<TreeCfg> make_toxic_trees(int16_t neg_leaf, int16_t pos_leaf) {
    TreeCfg t{4, 4, 4, -1, -1, 0, neg_leaf, neg_leaf, 0, pos_leaf};
    return {t, t, t, t};
}

static bool run_7_scenarios() {
    ApplianceHarness h;
    h.reset();

    // Load toxic-detection model into Bank 0
    h.load_bank(0, make_toxic_trees(-30, 30));
    h.axi_write(0x0018, 5000); // generous watchdog limit during functional tests
    h.axi_write(0x0000, (1 << 5) | (1 << 4) | (1 << 3) | 0x0); // SHADOW_TAP, fail_open=1, wdog_en=1, kick

    // Scenario 1: Dual-clock AXI4-Lite CSR read/write + CDC verification
    h.axi_write(0x0008, 75000000);
    uint32_t rd_not = h.axi_read(0x0008);
    if (rd_not != 75000000) {
        std::cerr << "[FAIL] Scenario 1: REG_MAX_NOTIONAL mismatch: " << rd_not << "\n";
        return false;
    }
    std::cout << "[PASS] Scenario 1: Dual-Clock AXI4-Lite CSR & CDC Readback\n";

    // Scenario 2: SHADOW_TAP Lockout (tx_laser_en==0, oe_frames==0, tap_frames>=1 with PTP)
    h.send_cli_new(0, 0, 1001, 1000, 10);
    h.send_md_tick(0, 1000, 10, 1002, 10, 0, 5, 990, 0); // f4_lead_delta = -11 -> toxic sell
    if (h.dut->tx_laser_en != 0 || !h.oe_frames.empty() || h.tap_frames.empty()) {
        std::cerr << "[FAIL] Scenario 2: SHADOW_TAP lockout failed (laser="
                  << (int)h.dut->tx_laser_en << ", oe=" << h.oe_frames.size()
                  << ", tap=" << h.tap_frames.size() << ")\n";
        return false;
    }
    std::cout << "[PASS] Scenario 2: SHADOW_TAP Lockout (0 OE frames, PTP Mirror TAP recorded)\n";
    h.tap_frames.clear();

    // Scenario 3: Multi-Symbol Isolation (Sym 0 & Sym 2 live; toxic sweep on Sym 0 only cancels Sym 0)
    h.axi_write(0x0000, (1 << 5) | (1 << 4) | (1 << 3) | 0x2); // FULL_SHIELD
    h.send_cli_new(2, 0, 2001, 2000, 10);
    h.send_md_tick(0, 1000, 10, 1002, 10, 0, 5, 990, 0);
    if (h.oe_frames.size() != 1 || ((h.oe_frames[0].b0 >> 8) & 0x7) != 0) {
        std::cerr << "[FAIL] Scenario 3: Expected 1 OE cancel for sym 0, got " << h.oe_frames.size() << "\n";
        return false;
    }
    std::cout << "[PASS] Scenario 3: Multi-Symbol Isolation & 2-Beat AXI-Stream Cancel Egress\n";
    h.oe_frames.clear();

    // Scenario 4: Fill-vs-cancel photo-finish race absorbed on Sym 0
    h.send_exch_rpt(0, 3, 0, 1001, 0); // RPT_CXL_REJ for hw-canceled 1001
    uint32_t races = h.axi_read(0x010C);
    if (races != 1) {
        std::cerr << "[FAIL] Scenario 4: Expected REG_CNT_RACES_ABSORBED == 1, got " << races << "\n";
        return false;
    }
    std::cout << "[PASS] Scenario 4: Fill-vs-Cancel Photo-Finish Race Absorbed (CSR count=" << races << ")\n";

    // Scenario 5: Twin-Bank Model Load + CRC Commit + Atomic Swap + 1-Cycle Rollback via AXI-Lite
    h.load_bank(1, make_toxic_trees(0, 0)); // Bank 1: neutral/non-toxic
    h.axi_write(0x0020, 0x2); // swap to Bank 1
    if (h.dut->active_bank_out != 1) {
        std::cerr << "[FAIL] Scenario 5: Expected active_bank_out == 1 after swap\n";
        return false;
    }
    h.axi_write(0x0020, 0x4); // 1-cycle rollback to Bank 0
    if (h.dut->active_bank_out != 0) {
        std::cerr << "[FAIL] Scenario 5: Expected active_bank_out == 0 after rollback\n";
        return false;
    }
    std::cout << "[PASS] Scenario 5: Twin-Bank CRC Commit, Atomic Swap & 1-Cycle Rollback via AXI-Lite\n";

    // Scenario 6: PTP Clock-Loss Interlock -> effective_op_mode drops 2 -> 1, AI cancel suppressed
    h.dut->ptp_locked = 0;
    h.step_axi(2);
    if (h.dut->effective_op_mode_out != 1) {
        std::cerr << "[FAIL] Scenario 6: Expected effective_op_mode_out == 1 when PTP unlocked\n";
        return false;
    }
    h.oe_frames.clear();
    h.send_cli_new(1, 0, 3001, 500, 10);
    h.send_md_tick(1, 500, 10, 502, 10, 0, 5, 490, 0);
    if (!h.oe_frames.empty()) {
        std::cerr << "[FAIL] Scenario 6: AI cancel should be suppressed when PTP unlocked\n";
        return false;
    }
    h.dut->ptp_locked = 1;
    h.step_axi(2);
    std::cout << "[PASS] Scenario 6: PTP Clock-Loss Interlock (Auto-Downgrade to RISK_FIREWALL_ONLY)\n";

    // Scenario 7: 1,024-Symbol BRAM Isolation + SecurityID Provisioning + Per-Symbol Kill-Switch
    h.provision_symbol(347, 42002318, true, false, 2, 0, 0);
    h.provision_symbol(999, 999001, true, false, 2, 0, 0);
    h.oe_frames.clear();
    h.send_cli_new(347, 0, 4001, 5000, 10);
    h.send_cli_new(999, 0, 4002, 6000, 10);
    h.send_md_tick(347, 5000, 10, 5002, 10, 0, 5, 4990, 0);
    if (h.oe_frames.size() != 1) {
        std::cerr << "[FAIL] Scenario 7a: Expected 1 OE cancel for sym 347, got " << h.oe_frames.size() << "\n";
        return false;
    }
    uint16_t oe_sym = ((h.oe_frames[0].b0 >> 8) & 0x7) | (((h.oe_frames[0].b0 >> 12) & 0x7F) << 3);
    if (oe_sym != 347) {
        std::cerr << "[FAIL] Scenario 7b: Expected 10-bit OE sym==347, got " << oe_sym << "\n";
        return false;
    }
    h.oe_frames.clear();
    h.send_cli_new(347, 0, 4003, 5000, 10);
    h.provision_symbol(347, 42002318, true, true, 2, 0, 0);
    h.step_clk(8);
    if (h.oe_frames.size() != 1) {
        std::cerr << "[FAIL] Scenario 7c: Per-symbol kill-switch failed to cancel slot 347\n";
        return false;
    }
    h.oe_frames.clear();
    h.send_md_tick(999, 6000, 10, 6002, 10, 0, 5, 6001, 0);
    if (!h.oe_frames.empty()) {
        std::cerr << "[FAIL] Scenario 7d: Slot 999 should remain unaffected by slot 347 kill\n";
        return false;
    }
    std::cout << "[PASS] Scenario 7: 1,024-Symbol BRAM Isolation, SecurityID LUT & Per-Symbol Kill\n";

    // Scenario 8: Options Underlying-Driven Asymmetric Mass-Cancel + Dynamic Delta + SHADOW_TAP Lockout
    h.provision_symbol(10, 770010, true, false, 2, 0, 0, 1, 1, 255); // NVDA underlying, group=1, role=UNDERLYING
    h.provision_symbol(20, 770020, true, false, 2, 0, 0, 2, 1, 255); // SPY underlying, group=2
    h.oe_frames.clear();
    // Upward toxic sweep on NVDA (lead_mid=1015 > mid=1001 -> score=+120 -> min_delta=38, mask=2'b10 PULL_CALL_ASK_PUT_BID)
    h.send_md_tick(10, 1000, 10, 1002, 10, 0, 5, 1015, 0);
    if (h.oe_frames.size() != 1 || (h.oe_frames[0].b0 & 0xFF) != 0xC2 ||
        ((h.oe_frames[0].b0 >> 8) & 0x3F) != 1 || ((h.oe_frames[0].b0 >> 14) & 0x3) != 2 ||
        ((h.oe_frames[0].b0 >> 16) & 0xFF) != 38 || h.axi_read(0x0118) != 1) {
        std::cerr << "[FAIL] Scenario 8a: Options UP Mass-Cancel mismatch\n";
        return false;
    }
    h.oe_frames.clear();
    // Downward toxic sweep on NVDA (lead_mid=990 < mid=1001 -> mask=2'b01 PULL_CALL_BID_PUT_ASK)
    h.send_md_tick(10, 1000, 10, 1002, 10, 0, 5, 990, 0);
    if (h.oe_frames.size() != 1 || (h.oe_frames[0].b0 & 0xFF) != 0xC2 ||
        ((h.oe_frames[0].b0 >> 14) & 0x3) != 1 || h.axi_read(0x0118) != 2) {
        std::cerr << "[FAIL] Scenario 8b: Options DOWN Mass-Cancel mismatch\n";
        return false;
    }
    // SHADOW_TAP lockout must block 0xC2 Mass-Cancel egress
    h.axi_write(0x0000, (1 << 5) | (1 << 4) | (1 << 3) | 0x0); // SHADOW_TAP
    h.oe_frames.clear();
    h.send_md_tick(10, 1000, 10, 1002, 10, 0, 5, 1015, 0);
    if (!h.oe_frames.empty()) {
        std::cerr << "[FAIL] Scenario 8c: SHADOW_TAP failed to block Mass-Cancel\n";
        return false;
    }
    std::cout << "[PASS] Scenario 8: Options Asymmetric Mass-Cancel (0xC2), Dynamic Delta & SHADOW Lockout\n";

    // Scenario 9: Hardware Watchdog Expiry -> bypass_relay_en==1, tx_laser_en==0
    h.axi_write(0x0018, 20); // short watchdog limit
    h.axi_write(0x0000, (1 << 5) | (1 << 4) | (1 << 3) | 0x2); // kick
    h.step_clk(40);
    if (h.dut->watchdog_expired_out != 1 || h.dut->bypass_relay_en != 1 || h.dut->tx_laser_en != 0) {
        std::cerr << "[FAIL] Scenario 9: Watchdog optical bypass failed\n";
        return false;
    }
    std::cout << "[PASS] Scenario 9: Hardware Watchdog Expiry -> Fail-Open Optical Bypass\n";
    return true;
}

// -----------------------------------------------------------------------------
// Minimal JSON helpers for Phase 3 Co-Simulation Bridge
// -----------------------------------------------------------------------------
static std::string extract_str(const std::string& s, const std::string& key) {
    std::string pat = "\"" + key + "\"";
    auto p = s.find(pat);
    if (p == std::string::npos) return "";
    p = s.find(':', p + pat.size());
    if (p == std::string::npos) return "";
    p = s.find('"', p);
    if (p == std::string::npos) return "";
    auto q = s.find('"', p + 1);
    if (q == std::string::npos) return "";
    return s.substr(p + 1, q - p - 1);
}

static int64_t extract_int(const std::string& s, const std::string& key, int64_t def = 0) {
    std::string pat = "\"" + key + "\"";
    auto p = s.find(pat);
    if (p == std::string::npos) return def;
    p = s.find(':', p + pat.size());
    if (p == std::string::npos) return def;
    while (p + 1 < s.size() && (s[p + 1] == ' ' || s[p + 1] == '\t')) ++p;
    return std::stoll(s.substr(p + 1));
}

static std::string frames_to_json(const std::vector<CapturedFrame>& fr) {
    std::ostringstream os;
    os << "[";
    for (size_t i = 0; i < fr.size(); ++i) {
        if (i > 0) os << ",";
        os << "{\"b0\":" << fr[i].b0 << ",\"b1\":" << fr[i].b1 << "}";
    }
    os << "]";
    return os.str();
}

static int run_bridge_server(int port) {
    ApplianceHarness h;
    h.reset();
    h.axi_write(0x0018, 5000000); // long watchdog limit in co-sim unless overridden

    int srv = socket(AF_INET, SOCK_STREAM, 0);
    if (srv < 0) {
        perror("socket");
        return 1;
    }
    int opt = 1;
    setsockopt(srv, SOL_SOCKET, SO_REUSEADDR, &opt, sizeof(opt));

    sockaddr_in addr{};
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    addr.sin_port = htons((uint16_t)port);
    if (bind(srv, (sockaddr*)&addr, sizeof(addr)) < 0) {
        perror("bind");
        close(srv);
        return 1;
    }
    if (listen(srv, 4) < 0) {
        perror("listen");
        close(srv);
        return 1;
    }
    std::cout << "BRIDGE_READY port=" << port << std::endl;

    bool running = true;
    while (running) {
        int cli = accept(srv, nullptr, nullptr);
        if (cli < 0) break;
        std::string buf;
        char tmp[4096];
        while (running) {
            ssize_t n = recv(cli, tmp, sizeof(tmp), 0);
            if (n <= 0) break;
            buf.append(tmp, (size_t)n);
            size_t nl;
            while ((nl = buf.find('\n')) != std::string::npos) {
                std::string line = buf.substr(0, nl);
                buf.erase(0, nl + 1);
                if (line.empty()) continue;

                std::string cmd = extract_str(line, "cmd");
                std::ostringstream resp;
                if (cmd == "axi_write") {
                    uint16_t a = (uint16_t)extract_int(line, "addr");
                    uint32_t v = (uint32_t)extract_int(line, "val");
                    h.axi_write(a, v);
                    resp << "{\"ok\":true}";
                } else if (cmd == "axi_read") {
                    uint16_t a = (uint16_t)extract_int(line, "addr");
                    uint32_t v = h.axi_read(a);
                    resp << "{\"ok\":true,\"val\":" << v << "}";
                } else if (cmd == "send_md_tick") {
                    h.send_md_tick(
                        (uint16_t)extract_int(line, "sym"),
                        (int16_t)extract_int(line, "bid_px"),
                        (int16_t)extract_int(line, "bid_qty"),
                        (int16_t)extract_int(line, "ask_px"),
                        (int16_t)extract_int(line, "ask_qty"),
                        (int16_t)extract_int(line, "trade_sq"),
                        (int16_t)extract_int(line, "order_qty"),
                        (int16_t)extract_int(line, "lead_mid"),
                        (int16_t)extract_int(line, "liq_signed"));
                    resp << "{\"ok\":true}";
                } else if (cmd == "send_cli_new") {
                    h.send_cli_new(
                        (uint16_t)extract_int(line, "sym"),
                        (uint8_t)extract_int(line, "side"),
                        (uint32_t)extract_int(line, "order_id"),
                        (int16_t)extract_int(line, "price"),
                        (int16_t)extract_int(line, "qty"));
                    resp << "{\"ok\":true}";
                } else if (cmd == "send_exch_rpt") {
                    h.send_exch_rpt(
                        (uint16_t)extract_int(line, "sym"),
                        (uint8_t)extract_int(line, "rpt_type"),
                        (uint8_t)extract_int(line, "side"),
                        (uint32_t)extract_int(line, "order_id"),
                        (int16_t)extract_int(line, "fill_qty"));
                    resp << "{\"ok\":true}";
                } else if (cmd == "set_ptp") {
                    h.dut->ptp_locked = (uint8_t)extract_int(line, "locked", 1);
                    h.step_axi(2);
                    resp << "{\"ok\":true}";
                } else if (cmd == "step") {
                    h.step_clk((int)extract_int(line, "cycles", 10));
                    resp << "{\"ok\":true}";
                } else if (cmd == "drain_frames") {
                    resp << "{\"ok\":true,\"oe_frames\":" << frames_to_json(h.oe_frames)
                         << ",\"tap_frames\":" << frames_to_json(h.tap_frames) << "}";
                    h.oe_frames.clear();
                    h.tap_frames.clear();
                } else if (cmd == "quit") {
                    resp << "{\"ok\":true}";
                    running = false;
                } else {
                    resp << "{\"ok\":false,\"error\":\"unknown_cmd\"}";
                }
                std::string out = resp.str() + "\n";
                send(cli, out.data(), out.size(), 0);
            }
        }
        close(cli);
    }
    close(srv);
    return 0;
}

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    for (int i = 1; i + 1 < argc; ++i) {
        if (std::string(argv[i]) == "--bridge-port") {
            return run_bridge_server(std::atoi(argv[i + 1]));
        }
    }
    if (!run_7_scenarios()) {
        return 1;
    }
    std::cout << "ALL 9 APPLIANCE HARDWARE SCENARIOS PASSED\n";
    return 0;
}
