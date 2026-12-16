#include "Vorder_tracker.h"
#include "verilated.h"

#include <cassert>
#include <cstdint>
#include <iostream>

static void step_clk(Vorder_tracker* dut) {
    dut->clk = 0;
    dut->eval();
    dut->clk = 1;
    dut->eval();
}

static void clear_inputs(Vorder_tracker* dut) {
    dut->session_reset     = 0;
    dut->cli_new_valid     = 0;
    dut->cli_new_side      = 0;
    dut->cli_new_order_id  = 0;
    dut->cli_new_price     = 0;
    dut->cli_new_qty       = 0;
    dut->cli_cxl_valid     = 0;
    dut->cli_cxl_side      = 0;
    dut->cli_cxl_order_id  = 0;
    dut->exch_rpt_valid    = 0;
    dut->exch_rpt_type     = 0;
    dut->exch_rpt_side     = 0;
    dut->exch_rpt_order_id = 0;
    dut->exch_rpt_fill_qty = 0;
    dut->shield_cancel_bid = 0;
    dut->shield_cancel_ask = 0;
}

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    auto* dut = new Vorder_tracker;

    dut->rst_n = 0;
    clear_inputs(dut);
    for (int i = 0; i < 4; ++i) step_clk(dut);
    dut->rst_n = 1;
    step_clk(dut);

    // -------------------------------------------------------------------------
    // Scenario 1: Full Fill disarms slot & updates cur_pos; shield suppressed
    // -------------------------------------------------------------------------
    dut->cli_new_valid    = 1;
    dut->cli_new_side     = 0; // Bid
    dut->cli_new_order_id = 1001;
    dut->cli_new_price    = 10000;
    dut->cli_new_qty      = 10;
    step_clk(dut);
    clear_inputs(dut);
    assert(dut->bid_state == 1 && dut->bid_leaves_qty == 10);

    dut->exch_rpt_valid    = 1;
    dut->exch_rpt_type     = 1; // FILL
    dut->exch_rpt_side     = 0;
    dut->exch_rpt_order_id = 1001;
    dut->exch_rpt_fill_qty = 10;
    step_clk(dut);
    clear_inputs(dut);
    assert(dut->bid_state == 0 && dut->bid_leaves_qty == 0);
    assert(static_cast<int16_t>(dut->cur_pos) == 10);
    assert(dut->forward_to_client == 1);

    dut->shield_cancel_bid = 1;
    step_clk(dut);
    clear_inputs(dut);
    assert(dut->tx_hw_cxl_valid == 0); // Must NOT cancel an already-filled order

    // -------------------------------------------------------------------------
    // Scenario 2: Partial Fill keeps slot armed -> Shield fires pre-staged cancel
    // -------------------------------------------------------------------------
    dut->cli_new_valid    = 1;
    dut->cli_new_side     = 0;
    dut->cli_new_order_id = 1002;
    dut->cli_new_price    = 10002;
    dut->cli_new_qty      = 10;
    step_clk(dut);
    clear_inputs(dut);

    dut->exch_rpt_valid    = 1;
    dut->exch_rpt_type     = 1; // Partial FILL of 4
    dut->exch_rpt_side     = 0;
    dut->exch_rpt_order_id = 1002;
    dut->exch_rpt_fill_qty = 4;
    step_clk(dut);
    clear_inputs(dut);
    assert(dut->bid_state == 1 && dut->bid_leaves_qty == 6);
    assert(static_cast<int16_t>(dut->cur_pos) == 14);

    dut->shield_cancel_bid = 1;
    step_clk(dut);
    clear_inputs(dut);
    assert(dut->tx_hw_cxl_valid == 1 && dut->tx_hw_cxl_side == 0);
    assert((dut->tx_hw_cxl_frame & 0xFFFFFFFFULL) == 1002ULL);
    assert(dut->bid_state == 2); // ORD_PENDING_CXL
    assert(dut->cli_notify_valid == 1);
    assert(dut->tcp_seq_offset == 1);

    dut->exch_rpt_valid    = 1;
    dut->exch_rpt_type     = 2; // CXL_ACK
    dut->exch_rpt_side     = 0;
    dut->exch_rpt_order_id = 1002;
    step_clk(dut);
    clear_inputs(dut);
    assert(dut->bid_state == 0 && dut->forward_to_client == 1);

    // -------------------------------------------------------------------------
    // Scenario 3: Asymmetric Selective Cancel (Bid pulled, Ask stays LIVE)
    // -------------------------------------------------------------------------
    dut->cli_new_valid    = 1;
    dut->cli_new_side     = 0;
    dut->cli_new_order_id = 1003;
    dut->cli_new_price    = 10000;
    dut->cli_new_qty      = 10;
    step_clk(dut);
    dut->cli_new_side     = 1; // Ask
    dut->cli_new_order_id = 2001;
    dut->cli_new_price    = 10004;
    dut->cli_new_qty      = 10;
    step_clk(dut);
    clear_inputs(dut);
    assert(dut->bid_state == 1 && dut->ask_state == 1);

    dut->shield_cancel_bid = 1;
    step_clk(dut);
    clear_inputs(dut);
    assert(dut->tx_hw_cxl_valid == 1 && dut->tx_hw_cxl_side == 0);
    assert(dut->bid_state == 2);
    assert(dut->ask_state == 1); // Ask untouched in FIFO queue!

    // -------------------------------------------------------------------------
    // Scenario 4: Photo-Finish Fill-vs-Cancel Race -> Absorb Too-Late-to-Cancel
    // -------------------------------------------------------------------------
    dut->shield_cancel_ask = 1; // Cancel Ask #2001
    step_clk(dut);
    clear_inputs(dut);
    assert(dut->tx_hw_cxl_valid == 1 && dut->tx_hw_cxl_side == 1);
    assert(dut->ask_state == 2);

    // Fill #2001 arrives BEFORE cancel reaches exchange
    dut->exch_rpt_valid    = 1;
    dut->exch_rpt_type     = 1; // FILL
    dut->exch_rpt_side     = 1;
    dut->exch_rpt_order_id = 2001;
    dut->exch_rpt_fill_qty = 10;
    step_clk(dut);
    clear_inputs(dut);
    assert(dut->ask_state == 0);
    assert(static_cast<int16_t>(dut->cur_pos) == 4); // 14 - 10 = 4
    assert(dut->forward_to_client == 1);

    // Late "Too Late to Cancel" (CXL_REJ) arrives -> must be ABSORBED silently!
    dut->exch_rpt_valid    = 1;
    dut->exch_rpt_type     = 3; // CXL_REJ
    dut->exch_rpt_side     = 1;
    dut->exch_rpt_order_id = 2001;
    step_clk(dut);
    clear_inputs(dut);
    assert(dut->absorb_cxl_rej == 1);
    assert(dut->forward_to_client == 0);
    assert(dut->race_absorbed_cnt == 1);

    // -------------------------------------------------------------------------
    // Scenario 5: Client-Initiated Cancel clears slot
    // -------------------------------------------------------------------------
    dut->cli_new_valid    = 1;
    dut->cli_new_side     = 1;
    dut->cli_new_order_id = 2002;
    dut->cli_new_price    = 10006;
    dut->cli_new_qty      = 5;
    step_clk(dut);
    clear_inputs(dut);
    assert(dut->ask_state == 1);

    dut->cli_cxl_valid    = 1;
    dut->cli_cxl_side     = 1;
    dut->cli_cxl_order_id = 2002;
    step_clk(dut);
    clear_inputs(dut);
    assert(dut->ask_state == 0);

    // -------------------------------------------------------------------------
    // Scenario 6: TCP Session Disconnect flushes all slots in 1 cycle
    // -------------------------------------------------------------------------
    dut->cli_new_valid    = 1;
    dut->cli_new_side     = 0;
    dut->cli_new_order_id = 1004;
    dut->cli_new_price    = 10000;
    dut->cli_new_qty      = 10;
    step_clk(dut);
    clear_inputs(dut);
    assert(dut->bid_state == 1);

    dut->session_reset = 1;
    step_clk(dut);
    clear_inputs(dut);
    assert(dut->bid_state == 0 && dut->ask_state == 0);
    assert(dut->tcp_seq_offset == 0);

    std::cout << "==========================================================\n";
    std::cout << "  NANOWIRE OPEN-ORDER TRACKER & PRE-STAGED CANCEL BENCH\n";
    std::cout << "==========================================================\n";
    std::cout << "  1. Full Fill Disarm & Inventory Sync   : PASS\n";
    std::cout << "  2. Partial Fill -> 1-Cycle HW Cancel   : PASS\n";
    std::cout << "  3. Asymmetric Selective Cancel         : PASS\n";
    std::cout << "  4. Photo-Finish Race CXL_REJ Absorbed  : PASS (count=" << dut->race_absorbed_cnt << ")\n";
    std::cout << "  5. Client-Initiated Cancel Sync        : PASS\n";
    std::cout << "  6. Session Disconnect 1-Cycle Flush    : PASS\n";
    std::cout << "==========================================================\n";

    delete dut;
    return 0;
}
