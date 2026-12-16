#include "Vparsers_tb_top.h"
#include "verilated.h"

#include <cstdint>
#include <cstring>
#include <iostream>
#include <vector>

static void put_le16(uint8_t* p, uint16_t v) {
    p[0] = v & 0xFF;
    p[1] = (v >> 8) & 0xFF;
}

static void put_le64(uint8_t* p, uint64_t v) {
    for (int i = 0; i < 8; ++i) p[i] = (v >> (8 * i)) & 0xFF;
}

static void put_be16(uint8_t* p, uint16_t v) {
    p[0] = (v >> 8) & 0xFF;
    p[1] = v & 0xFF;
}

static void put_be32(uint8_t* p, uint32_t v) {
    p[0] = (v >> 24) & 0xFF;
    p[1] = (v >> 16) & 0xFF;
    p[2] = (v >> 8) & 0xFF;
    p[3] = v & 0xFF;
}

static uint64_t bytes_to_u64(const uint8_t* p) {
    uint64_t v = 0;
    for (int i = 0; i < 8; ++i) v |= ((uint64_t)p[i]) << (8 * i);
    return v;
}

class ParserHarness {
public:
    Vparsers_tb_top* dut;
    uint64_t ptp_ns = 1700000001234567890ULL;

    ParserHarness() {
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

    ~ParserHarness() {
        dut->final();
        delete dut;
    }

    void step(int n = 1) {
        for (int i = 0; i < n; ++i) {
            dut->clk = 1;
            dut->eval();
            dut->clk = 0;
            dut->eval();
        }
    }

    void reset() {
        dut->rst_n = 0;
        step(4);
        dut->rst_n = 1;
        step(2);
    }

    void send_sbe_frame(const uint8_t frame[32]) {
        dut->ptp_ts_ns = ptp_ns;
        for (int b = 0; b < 4; ++b) {
            dut->sbe_axis_tvalid = 1;
            dut->sbe_axis_tdata = bytes_to_u64(frame + b * 8);
            dut->sbe_axis_tlast = (b == 3) ? 1 : 0;
            dut->clk = 1;
            dut->eval();
            dut->clk = 0;
            dut->eval();
        }
        dut->sbe_axis_tvalid = 0;
        dut->sbe_axis_tlast = 0;
        dut->sbe_axis_tdata = 0;
    }

    void send_ouch_rx(const std::vector<uint8_t>& frame) {
        int beats = (int)(frame.size() / 8);
        for (int b = 0; b < beats; ++b) {
            dut->ouch_rx_tvalid = 1;
            dut->ouch_rx_tdata = bytes_to_u64(frame.data() + b * 8);
            dut->ouch_rx_tlast = (b == beats - 1) ? 1 : 0;
            dut->clk = 1;
            dut->eval();
            dut->clk = 0;
            dut->eval();
        }
        dut->ouch_rx_tvalid = 0;
        dut->ouch_rx_tlast = 0;
        dut->ouch_rx_tdata = 0;
    }
};

static void build_sbe_frame(uint8_t out[32], uint16_t blk_len, uint16_t tmpl_id,
                            uint16_t schema_id, uint16_t version, uint64_t exch_ts,
                            uint16_t sym_id, int16_t bid_px, int16_t bid_qty,
                            int16_t ask_px, int16_t ask_qty, int16_t trade_sq,
                            int16_t lead_mid, int16_t liq_signed) {
    std::memset(out, 0, 32);
    put_le16(out + 0, blk_len);
    put_le16(out + 2, tmpl_id);
    put_le16(out + 4, schema_id);
    put_le16(out + 6, version);
    put_le64(out + 8, exch_ts);
    put_le16(out + 16, sym_id);
    put_le16(out + 18, (uint16_t)bid_px);
    put_le16(out + 20, (uint16_t)bid_qty);
    put_le16(out + 22, (uint16_t)ask_px);
    put_le16(out + 24, (uint16_t)ask_qty);
    put_le16(out + 26, (uint16_t)trade_sq);
    put_le16(out + 28, (uint16_t)lead_mid);
    put_le16(out + 30, (uint16_t)liq_signed);
}

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    ParserHarness h;
    h.reset();

    // 1. CME MDP 3.0 SBE (templateId=46)
    uint8_t sbe[32];
    uint64_t exch_ts = 1700000001000000111ULL;
    build_sbe_frame(sbe, 24, 46, 1, 9, exch_ts, 347, 5025, 40, 5026, 35, -12, 5020, 0);
    h.send_sbe_frame(sbe);
    if (!h.dut->sbe_md_valid || h.dut->sbe_parse_err || h.dut->sbe_venue_type != 1 ||
        h.dut->sbe_symbol_id != 347 || (int16_t)h.dut->sbe_bid_px != 5025 ||
        (int16_t)h.dut->sbe_ask_px != 5026 || (int16_t)h.dut->sbe_lead_mid != 5020 ||
        h.dut->sbe_exch_ts_out != exch_ts || h.dut->sbe_ptp_ts_out != h.ptp_ns) {
        std::cerr << "[FAIL] Scenario 1: CME MDP 3.0 SBE parse mismatch\n";
        return 1;
    }
    std::cout << "[PASS] Scenario 1: CME MDP 3.0 SBE (templateId=46, sym=347, 4-beat cut-through)\n";

    // 2. Binance SBE BestBidAsk (templateId=10001)
    build_sbe_frame(sbe, 24, 10001, 1, 0, exch_ts + 50, 2, 9500, 120, 9501, 80, 15, 9505, 0);
    h.send_sbe_frame(sbe);
    if (!h.dut->sbe_md_valid || h.dut->sbe_venue_type != 2 || h.dut->sbe_symbol_id != 2 ||
        (int16_t)h.dut->sbe_bid_px != 9500 || (int16_t)h.dut->sbe_ask_qty != 80) {
        std::cerr << "[FAIL] Scenario 2: Binance SBE BestBidAsk mismatch\n";
        return 1;
    }
    std::cout << "[PASS] Scenario 2: Binance SBE BestBidAsk (templateId=10001, sym=2)\n";

    // 3. Binance SBE Liquidation (templateId=10002) & Unknown Template Guard
    build_sbe_frame(sbe, 24, 10002, 1, 0, exch_ts + 90, 0, 9490, 10, 9495, 50, -30, 9480, -250);
    h.send_sbe_frame(sbe);
    if (!h.dut->sbe_md_valid || h.dut->sbe_venue_type != 3 || (int16_t)h.dut->sbe_liq_signed != -250) {
        std::cerr << "[FAIL] Scenario 3a: Binance SBE Liquidation mismatch\n";
        return 1;
    }
    build_sbe_frame(sbe, 24, 9999, 1, 0, exch_ts, 0, 100, 1, 101, 1, 0, 0, 0);
    h.send_sbe_frame(sbe);
    if (h.dut->sbe_md_valid || !h.dut->sbe_parse_err) {
        std::cerr << "[FAIL] Scenario 3b: Unknown SBE template should assert parse_err\n";
        return 1;
    }
    std::cout << "[PASS] Scenario 3: Binance SBE Liquidation + Unknown Template Guard\n";

    // 4. Nasdaq OUCH 5.0 Big-Endian 'O' (Enter Order) & 'X' (Client Cancel)
    std::vector<uint8_t> ouch_o(24, 0);
    ouch_o[0] = 'O';
    put_be32(ouch_o.data() + 1, 0x12345678);
    ouch_o[5] = 'B';
    put_be16(ouch_o.data() + 6, 512);
    put_be32(ouch_o.data() + 8, 250);  // qty
    put_be32(ouch_o.data() + 12, 4210); // px
    h.send_ouch_rx(ouch_o);
    if (!h.dut->ouch_cli_new_valid || h.dut->ouch_cli_order_id != 0x12345678 ||
        h.dut->ouch_cli_side != 0 || h.dut->ouch_symbol_id != 512 ||
        (int16_t)h.dut->ouch_cli_qty != 250 || (int16_t)h.dut->ouch_cli_price != 4210) {
        std::cerr << "[FAIL] Scenario 4a: OUCH 'O' Enter Order decode mismatch\n";
        return 1;
    }
    std::vector<uint8_t> ouch_x(16, 0);
    ouch_x[0] = 'X';
    put_be32(ouch_x.data() + 1, 0xCAFEBABE);
    ouch_x[5] = 'S';
    put_be16(ouch_x.data() + 6, 7);
    h.send_ouch_rx(ouch_x);
    if (!h.dut->ouch_cli_cxl_valid || h.dut->ouch_cli_order_id != 0xCAFEBABE ||
        h.dut->ouch_cli_side != 1 || h.dut->ouch_symbol_id != 7) {
        std::cerr << "[FAIL] Scenario 4b: OUCH 'X' Client Cancel decode mismatch\n";
        return 1;
    }
    std::cout << "[PASS] Scenario 4: Nasdaq OUCH 5.0 Big-Endian 'O' & 'X' Hardware Byte-Swap\n";

    // 5. Nasdaq OUCH 5.0 'E' (Fill), 'C' (Cancel Ack), 'J' (Cancel Reject)
    std::vector<uint8_t> ouch_e(24, 0);
    ouch_e[0] = 'E';
    put_be32(ouch_e.data() + 1, 0x12345678);
    ouch_e[5] = 'B';
    put_be16(ouch_e.data() + 6, 512);
    put_be32(ouch_e.data() + 8, 75);
    h.send_ouch_rx(ouch_e);
    if (!h.dut->ouch_exch_rpt_valid || h.dut->ouch_exch_rpt_type != 1 ||
        (int16_t)h.dut->ouch_exch_rpt_fill_qty != 75) {
        std::cerr << "[FAIL] Scenario 5a: OUCH 'E' Fill mismatch\n";
        return 1;
    }
    std::vector<uint8_t> ouch_c(16, 0);
    ouch_c[0] = 'C';
    put_be32(ouch_c.data() + 1, 0x11223344);
    ouch_c[5] = 'S';
    put_be16(ouch_c.data() + 6, 3);
    h.send_ouch_rx(ouch_c);
    if (!h.dut->ouch_exch_rpt_valid || h.dut->ouch_exch_rpt_type != 2) {
        std::cerr << "[FAIL] Scenario 5b: OUCH 'C' Cancel Ack mismatch\n";
        return 1;
    }
    std::vector<uint8_t> ouch_j(16, 0);
    ouch_j[0] = 'J';
    put_be32(ouch_j.data() + 1, 0x55667788);
    ouch_j[5] = 'B';
    put_be16(ouch_j.data() + 6, 3);
    h.send_ouch_rx(ouch_j);
    if (!h.dut->ouch_exch_rpt_valid || h.dut->ouch_exch_rpt_type != 3) {
        std::cerr << "[FAIL] Scenario 5c: OUCH 'J' Cancel Reject mismatch\n";
        return 1;
    }
    std::cout << "[PASS] Scenario 5: Nasdaq OUCH 5.0 'E' (Fill), 'C' (Ack), 'J' (Reject)\n";

    // 6. Pre-Staged OUCH 5.0 'X' Cancel Wire Emitter + tx_laser_en=0 Lockout
    h.dut->tx_laser_en = 1;
    h.dut->shield_cxl_valid = 1;
    h.dut->shield_cxl_side = 1; // 'S'
    h.dut->shield_cxl_sym = 347;
    h.dut->shield_cxl_order_id = 0xDEADBEEF;
    h.step(1);
    h.dut->shield_cxl_valid = 0;

    if (!h.dut->ouch_tx_tvalid || h.dut->ouch_tx_tlast) {
        std::cerr << "[FAIL] Scenario 6a: Expected Beat 0 of OUCH 'X' TX frame\n";
        return 1;
    }
    uint8_t tx_bytes[16];
    uint64_t b0 = h.dut->ouch_tx_tdata;
    std::memcpy(tx_bytes, &b0, 8);
    h.step(1);
    if (!h.dut->ouch_tx_tvalid || !h.dut->ouch_tx_tlast) {
        std::cerr << "[FAIL] Scenario 6b: Expected Beat 1 (tlast=1) of OUCH 'X' TX frame\n";
        return 1;
    }
    uint64_t b1 = h.dut->ouch_tx_tdata;
    std::memcpy(tx_bytes + 8, &b1, 8);
    h.step(1);

    if (tx_bytes[0] != 'X' || tx_bytes[1] != 0xDE || tx_bytes[2] != 0xAD ||
        tx_bytes[3] != 0xBE || tx_bytes[4] != 0xEF || tx_bytes[5] != 'S' ||
        tx_bytes[6] != 0x01 || tx_bytes[7] != 0x5B || b1 != 0ULL) {
        std::cerr << "[FAIL] Scenario 6c: OUCH 'X' wire byte layout mismatch\n";
        return 1;
    }

    // Verify tx_laser_en = 0 lockout
    h.dut->tx_laser_en = 0;
    h.dut->shield_cxl_valid = 1;
    h.step(1);
    h.dut->shield_cxl_valid = 0;
    h.step(2);
    if (h.dut->ouch_tx_tvalid) {
        std::cerr << "[FAIL] Scenario 6d: OUCH TX emitted while tx_laser_en == 0\n";
        return 1;
    }
    std::cout << "[PASS] Scenario 6: OUCH 5.0 'X' Big-Endian Wire Emitter + tx_laser_en Lockout\n";
    std::cout << "ALL 6 EXCHANGE WIRE PARSER SCENARIOS PASSED\n";
    return 0;
}
