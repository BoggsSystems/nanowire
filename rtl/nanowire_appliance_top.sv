module nanowire_appliance_top
    import nanowire_pkg::*;
(
    // Data-Plane Clock & Reset
    input  logic               clk,
    input  logic               rst_n,

    // Management AXI4-Lite Clock & Reset
    input  logic               s_axi_aclk,
    input  logic               s_axi_aresetn,

    // AXI4-Lite Slave CSR Interface
    input  logic [11:0]        s_axi_awaddr,
    input  logic               s_axi_awvalid,
    output logic               s_axi_awready,
    input  logic [31:0]        s_axi_wdata,
    input  logic [3:0]         s_axi_wstrb,
    input  logic               s_axi_wvalid,
    output logic               s_axi_wready,
    output logic [1:0]         s_axi_bresp,
    output logic               s_axi_bvalid,
    input  logic               s_axi_bready,

    input  logic [11:0]        s_axi_araddr,
    input  logic               s_axi_arvalid,
    output logic               s_axi_arready,
    output logic [31:0]        s_axi_rdata,
    output logic [1:0]         s_axi_rresp,
    output logic               s_axi_rvalid,
    input  logic               s_axi_rready,

    // 64-bit AXI-Stream RX (Market Data + Client Orders + Execution Reports)
    input  logic [63:0]        s_axis_rx_tdata,
    input  logic               s_axis_rx_tvalid,
    output logic               s_axis_rx_tready,
    input  logic               s_axis_rx_tlast,

    // 64-bit AXI-Stream OE TX (Pre-Staged Hardware Cancels)
    output logic [63:0]        m_axis_oe_tdata,
    output logic               m_axis_oe_tvalid,
    input  logic               m_axis_oe_tready,
    output logic               m_axis_oe_tlast,

    // 64-bit AXI-Stream Compliance Mirror TAP
    output logic [63:0]        m_axis_tap_tdata,
    output logic               m_axis_tap_tvalid,
    input  logic               m_axis_tap_tready,
    output logic               m_axis_tap_tlast,

    // Hardware Timing, EPO & Session Control
    input  logic [63:0]        ptp_ts_ns,
    input  logic               ptp_locked,
    input  logic               hw_epo_kill_in,
    input  logic               session_reset,

    // Physical Hardware Safety & Front-Panel Status Pins
    output logic               tx_laser_en,
    output logic               bypass_relay_en,
    output logic               active_bank_out,
    output logic [1:0]         effective_op_mode_out,
    output logic               watchdog_expired_out
);

    // -------------------------------------------------------------------------
    // CSR Synchronized Outputs (clk domain)
    // -------------------------------------------------------------------------
    logic [1:0]         cfg_op_mode;
    logic               cfg_kill_switch;
    logic               cfg_fail_open_en;
    logic               cfg_watchdog_en;
    logic               watchdog_kick_pulse;
    logic [31:0]        cfg_wdog_limit;

    logic signed [31:0] cfg_max_notional;
    logic signed [15:0] cfg_max_pos;
    logic signed [15:0] cfg_max_collar;
    logic [4:0]         cfg_max_rate;
    logic [3:0]         cfg_skew_shift;
    logic signed [15:0] cfg_toxic_sell_thresh;
    logic signed [15:0] cfg_toxic_buy_thresh;

    logic               cfg_tree_we;
    logic               cfg_bank_sel;
    logic [1:0]         cfg_tree_idx;
    gbdt_tree_t         cfg_tree_data;
    logic               cfg_bank_commit;
    logic [15:0]        cfg_bank_crc;
    logic               cfg_bank_swap;
    logic               hw_rollback_req;

    // -------------------------------------------------------------------------
    // Safety Interlocks: PTP Clock-Lock, Watchdog & Optical Bypass
    // -------------------------------------------------------------------------
    logic [31:0] wdog_cnt;
    logic        watchdog_expired;
    logic        eff_kill_switch;
    logic [1:0]  rg_op_mode;

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            wdog_cnt         <= 32'd0;
            watchdog_expired <= 1'b0;
        end else begin
            if (watchdog_kick_pulse) begin
                wdog_cnt         <= 32'd0;
                watchdog_expired <= 1'b0;
            end else if (cfg_watchdog_en) begin
                if (wdog_cnt >= cfg_wdog_limit) begin
                    watchdog_expired <= 1'b1;
                end else begin
                    wdog_cnt <= wdog_cnt + 32'd1;
                end
            end
        end
    end

    assign watchdog_expired_out  = watchdog_expired;
    assign bypass_relay_en       = (!rst_n) || (watchdog_expired && cfg_fail_open_en);
    assign effective_op_mode_out = (!ptp_locked && (cfg_op_mode == 2'd2)) ? 2'd1 : cfg_op_mode;
    assign eff_kill_switch       = cfg_kill_switch || hw_epo_kill_in;
    assign tx_laser_en           = (effective_op_mode_out != 2'd0) && !bypass_relay_en && !eff_kill_switch;
    assign rg_op_mode            = bypass_relay_en ? 2'd0 : effective_op_mode_out;

    // -------------------------------------------------------------------------
    // Telemetry Counters & Active Bank Tracker
    // -------------------------------------------------------------------------
    logic [31:0] cnt_ticks;
    logic [31:0] cnt_hw_cancels;
    logic [31:0] cnt_shadow_cancels;
    logic [31:0] cnt_races_absorbed;
    logic [63:0] last_ptp_ts_ns;

    logic        active_bank_r;
    logic        bank_armed_r [2];
    logic        swap_rejected_any_w;

    // -------------------------------------------------------------------------
    // AXI4-Lite CSR Slave Instance
    // -------------------------------------------------------------------------
    axi_lite_csr u_csr (
        .s_axi_aclk            (s_axi_aclk),
        .s_axi_aresetn         (s_axi_aresetn),
        .s_axi_awaddr          (s_axi_awaddr),
        .s_axi_awvalid         (s_axi_awvalid),
        .s_axi_awready         (s_axi_awready),
        .s_axi_wdata           (s_axi_wdata),
        .s_axi_wstrb           (s_axi_wstrb),
        .s_axi_wvalid          (s_axi_wvalid),
        .s_axi_wready          (s_axi_wready),
        .s_axi_bresp           (s_axi_bresp),
        .s_axi_bvalid          (s_axi_bvalid),
        .s_axi_bready          (s_axi_bready),
        .s_axi_araddr          (s_axi_araddr),
        .s_axi_arvalid         (s_axi_arvalid),
        .s_axi_arready         (s_axi_arready),
        .s_axi_rdata           (s_axi_rdata),
        .s_axi_rresp           (s_axi_rresp),
        .s_axi_rvalid          (s_axi_rvalid),
        .s_axi_rready          (s_axi_rready),

        .clk                   (clk),
        .rst_n                 (rst_n),
        .cfg_op_mode           (cfg_op_mode),
        .cfg_kill_switch       (cfg_kill_switch),
        .cfg_fail_open_en      (cfg_fail_open_en),
        .cfg_watchdog_en       (cfg_watchdog_en),
        .watchdog_kick_pulse   (watchdog_kick_pulse),
        .cfg_wdog_limit        (cfg_wdog_limit),
        .cfg_max_notional      (cfg_max_notional),
        .cfg_max_pos           (cfg_max_pos),
        .cfg_max_collar        (cfg_max_collar),
        .cfg_max_rate          (cfg_max_rate),
        .cfg_skew_shift        (cfg_skew_shift),
        .cfg_toxic_sell_thresh (cfg_toxic_sell_thresh),
        .cfg_toxic_buy_thresh  (cfg_toxic_buy_thresh),
        .cfg_tree_we           (cfg_tree_we),
        .cfg_bank_sel          (cfg_bank_sel),
        .cfg_tree_idx          (cfg_tree_idx),
        .cfg_tree_data         (cfg_tree_data),
        .cfg_bank_commit       (cfg_bank_commit),
        .cfg_bank_crc          (cfg_bank_crc),
        .cfg_bank_swap         (cfg_bank_swap),
        .hw_rollback_req       (hw_rollback_req),

        .st_tx_laser_en        (tx_laser_en),
        .st_bypass_relay_en    (bypass_relay_en),
        .st_active_bank        (active_bank_r),
        .st_ptp_locked         (ptp_locked),
        .st_watchdog_expired   (watchdog_expired),
        .st_swap_rejected      (swap_rejected_any_w),
        .st_effective_op_mode  (effective_op_mode_out),
        .cnt_ticks             (cnt_ticks),
        .cnt_hw_cancels        (cnt_hw_cancels),
        .cnt_shadow_cancels    (cnt_shadow_cancels),
        .cnt_races_absorbed    (cnt_races_absorbed),
        .last_ptp_ts_ns        (last_ptp_ts_ns)
    );

    // -------------------------------------------------------------------------
    // AXI-Stream Wire Parser Instance
    // -------------------------------------------------------------------------
    logic [2:0]         wp_sym_id;
    logic [63:0]        wp_ptp_ts_ns;
    logic               wp_md_valid;
    logic signed [15:0] wp_bid_px, wp_bid_qty, wp_ask_px, wp_ask_qty;
    logic signed [15:0] wp_trade_sq, wp_order_qty, wp_lead_mid, wp_liq_signed;
    logic               wp_cli_new_valid, wp_cli_cxl_valid, wp_cli_side;
    logic [31:0]        wp_cli_order_id;
    logic signed [15:0] wp_cli_price, wp_cli_qty;
    logic               wp_exch_rpt_valid, wp_exch_rpt_side;
    logic [1:0]         wp_exch_rpt_type;
    logic [31:0]        wp_exch_rpt_order_id;
    logic signed [15:0] wp_exch_rpt_fill_qty;

    wire_parser u_parser (
        .clk                 (clk),
        .rst_n               (rst_n),
        .s_axis_tdata        (s_axis_rx_tdata),
        .s_axis_tvalid       (s_axis_rx_tvalid),
        .s_axis_tready       (s_axis_rx_tready),
        .s_axis_tlast        (s_axis_rx_tlast),
        .ptp_ts_ns           (ptp_ts_ns),
        .out_symbol_id       (wp_sym_id),
        .out_ptp_ts_ns       (wp_ptp_ts_ns),
        .md_valid            (wp_md_valid),
        .md_bid_px           (wp_bid_px),
        .md_bid_qty          (wp_bid_qty),
        .md_ask_px           (wp_ask_px),
        .md_ask_qty          (wp_ask_qty),
        .md_trade_signed_qty (wp_trade_sq),
        .md_order_qty        (wp_order_qty),
        .md_lead_mid         (wp_lead_mid),
        .md_liq_signed       (wp_liq_signed),
        .cli_new_valid       (wp_cli_new_valid),
        .cli_cxl_valid       (wp_cli_cxl_valid),
        .cli_side            (wp_cli_side),
        .cli_order_id        (wp_cli_order_id),
        .cli_price           (wp_cli_price),
        .cli_qty             (wp_cli_qty),
        .exch_rpt_valid      (wp_exch_rpt_valid),
        .exch_rpt_type       (wp_exch_rpt_type),
        .exch_rpt_side       (wp_exch_rpt_side),
        .exch_rpt_order_id   (wp_exch_rpt_order_id),
        .exch_rpt_fill_qty   (wp_exch_rpt_fill_qty)
    );

    // -------------------------------------------------------------------------
    // 8 Parallel Symbol Lanes (LOB -> Features -> GBDT -> Risk Gate <-> Tracker)
    // -------------------------------------------------------------------------
    logic [7:0]         lane_swap_rejected;
    logic [7:0]         lane_hw_cxl_valid;
    logic [7:0]         lane_hw_cxl_side;
    logic [63:0]        lane_hw_cxl_frame [8];
    logic [31:0]        lane_hw_cxl_seq [8];
    logic [31:0]        lane_tcp_seq_offset [8];
    logic [7:0]         lane_absorb_cxl_rej;
    logic [7:0]         lane_shadow_cxl;
    logic [7:0]         lane_rollback_evt;
    logic [7:0]         lane_bank_epoch;
    logic signed [15:0] lane_ml_score [8];
    logic signed [15:0] lane_cur_pos [8];

    // Unused per-lane diagnostic signals
    logic [7:0]         lane_unused_tx_valid;
    logic [7:0]         lane_unused_bid_qv, lane_unused_ask_qv;
    logic signed [15:0] lane_unused_bid_qpx [8], lane_unused_ask_qpx [8];
    logic [4:0]         lane_unused_rmask [8];
    logic signed [15:0] lane_unused_rg_pos [8];
    logic [7:0]         lane_unused_rg_laser;
    logic [7:0]         lane_unused_cli_notify, lane_unused_fwd;
    logic [1:0]         lane_unused_bst [8], lane_unused_ast [8];
    logic signed [15:0] lane_unused_blq [8], lane_unused_alq [8];
    logic [15:0]        lane_unused_rcnt [8];

    generate
        for (genvar s = 0; s < 8; s++) begin : gen_sym_lane
            wire sym_md_v     = wp_md_valid       && (wp_sym_id == 3'(s));
            wire sym_cnew_v   = wp_cli_new_valid  && (wp_sym_id == 3'(s));
            wire sym_ccxl_v   = wp_cli_cxl_valid  && (wp_sym_id == 3'(s));
            wire sym_exch_v   = wp_exch_rpt_valid && (wp_sym_id == 3'(s));

            logic               s1_valid;
            logic signed [15:0] s1_bid_px, s1_bid_qty, s1_ask_px, s1_ask_qty;
            logic signed [15:0] s1_mid_px, s1_mid_delta, s1_trade_sq, s1_order_qty;
            logic               s1_kill_switch;
            logic [1:0]         s1_sim_fill;
            logic signed [15:0] s1_lead_mid, s1_liq_signed;

            logic               s2_valid;
            logic signed [15:0] s2_f0, s2_f1, s2_f2, s2_f3, s2_f4, s2_f5;
            logic signed [15:0] s2_bid_px, s2_ask_px, s2_mid_px, s2_order_qty;
            logic               s2_kill_switch;
            logic [1:0]         s2_sim_fill;

            logic               s3_valid;
            logic signed [15:0] s3_ml_score, s3_bid_px, s3_ask_px, s3_mid_px, s3_order_qty;
            logic               s3_kill_switch;
            logic [1:0]         s3_sim_fill;
            logic               s3_bank_epoch, s3_rollback_event;

            logic               rg_cxl_bid, rg_cxl_ask;
            logic               rg_sh_cxl_bid, rg_sh_cxl_ask;

            lob_top u_lob (
                .clk              (clk),
                .rst_n            (rst_n),
                .tick_valid       (sym_md_v),
                .bid_px           (wp_bid_px),
                .bid_qty          (wp_bid_qty),
                .ask_px           (wp_ask_px),
                .ask_qty          (wp_ask_qty),
                .trade_signed_qty (wp_trade_sq),
                .order_qty_in     (wp_order_qty),
                .kill_switch_in   (eff_kill_switch),
                .sim_fill_in      (2'd0),
                .lead_mid_in      (wp_lead_mid),
                .liq_signed_in    (wp_liq_signed),
                .s1_valid         (s1_valid),
                .s1_bid_px        (s1_bid_px),
                .s1_bid_qty       (s1_bid_qty),
                .s1_ask_px        (s1_ask_px),
                .s1_ask_qty       (s1_ask_qty),
                .s1_mid_px        (s1_mid_px),
                .s1_mid_delta     (s1_mid_delta),
                .s1_trade_sq      (s1_trade_sq),
                .s1_order_qty     (s1_order_qty),
                .s1_kill_switch   (s1_kill_switch),
                .s1_sim_fill      (s1_sim_fill),
                .s1_lead_mid      (s1_lead_mid),
                .s1_liq_signed    (s1_liq_signed)
            );

            feature_engine u_feat (
                .clk               (clk),
                .rst_n             (rst_n),
                .s1_valid          (s1_valid),
                .s1_bid_px         (s1_bid_px),
                .s1_bid_qty        (s1_bid_qty),
                .s1_ask_px         (s1_ask_px),
                .s1_ask_qty        (s1_ask_qty),
                .s1_mid_px         (s1_mid_px),
                .s1_mid_delta      (s1_mid_delta),
                .s1_trade_sq       (s1_trade_sq),
                .s1_order_qty      (s1_order_qty),
                .s1_kill_switch    (s1_kill_switch),
                .s1_sim_fill       (s1_sim_fill),
                .s1_lead_mid       (s1_lead_mid),
                .s1_liq_signed     (s1_liq_signed),
                .s2_valid          (s2_valid),
                .s2_f0_spread      (s2_f0),
                .s2_f1_imbalance   (s2_f1),
                .s2_f2_ofi         (s2_f2),
                .s2_f3_vol         (s2_f3),
                .s2_f4_lead_delta  (s2_f4),
                .s2_f5_liq_impulse (s2_f5),
                .s2_bid_px         (s2_bid_px),
                .s2_ask_px         (s2_ask_px),
                .s2_mid_px         (s2_mid_px),
                .s2_order_qty      (s2_order_qty),
                .s2_kill_switch    (s2_kill_switch),
                .s2_sim_fill       (s2_sim_fill)
            );

            gbdt_inference u_gbdt (
                .clk               (clk),
                .rst_n             (rst_n),
                .cfg_tree_we       (cfg_tree_we),
                .cfg_bank_sel      (cfg_bank_sel),
                .cfg_tree_idx      (cfg_tree_idx),
                .cfg_tree_data     (cfg_tree_data),
                .cfg_bank_commit   (cfg_bank_commit),
                .cfg_bank_crc      (cfg_bank_crc),
                .cfg_bank_swap     (cfg_bank_swap),
                .hw_rollback_req   (hw_rollback_req),
                .s2_valid          (s2_valid),
                .s2_f0_spread      (s2_f0),
                .s2_f1_imbalance   (s2_f1),
                .s2_f2_ofi         (s2_f2),
                .s2_f3_vol         (s2_f3),
                .s2_f4_lead_delta  (s2_f4),
                .s2_f5_liq_impulse (s2_f5),
                .s2_bid_px         (s2_bid_px),
                .s2_ask_px         (s2_ask_px),
                .s2_mid_px         (s2_mid_px),
                .s2_order_qty      (s2_order_qty),
                .s2_kill_switch    (s2_kill_switch),
                .s2_sim_fill       (s2_sim_fill),
                .s3_valid          (s3_valid),
                .s3_ml_score       (s3_ml_score),
                .s3_bid_px         (s3_bid_px),
                .s3_ask_px         (s3_ask_px),
                .s3_mid_px         (s3_mid_px),
                .s3_order_qty      (s3_order_qty),
                .s3_kill_switch    (s3_kill_switch),
                .s3_sim_fill       (s3_sim_fill),
                .s3_bank_epoch     (s3_bank_epoch),
                .s3_rollback_event (s3_rollback_event),
                .swap_rejected     (lane_swap_rejected[s])
            );

            risk_gate #(.USE_EXT_POS(1'b1)) u_risk (
                .clk                   (clk),
                .rst_n                 (rst_n),
                .cfg_max_notional      (cfg_max_notional),
                .cfg_max_pos           (cfg_max_pos),
                .cfg_max_collar        (cfg_max_collar),
                .cfg_max_rate          (cfg_max_rate),
                .cfg_skew_shift        (cfg_skew_shift),
                .cfg_toxic_sell_thresh (cfg_toxic_sell_thresh),
                .cfg_toxic_buy_thresh  (cfg_toxic_buy_thresh),
                .cfg_op_mode           (rg_op_mode),
                .s3_valid              (s3_valid),
                .s3_ml_score           (s3_ml_score),
                .s3_bid_px             (s3_bid_px),
                .s3_ask_px             (s3_ask_px),
                .s3_mid_px             (s3_mid_px),
                .s3_order_qty          (s3_order_qty),
                .s3_kill_switch        (s3_kill_switch),
                .s3_sim_fill           (s3_sim_fill),
                .s3_bank_epoch         (s3_bank_epoch),
                .s3_rollback_event     (s3_rollback_event),
                .ext_pos_in            (lane_cur_pos[s]),
                .tx_valid              (lane_unused_tx_valid[s]),
                .tx_ml_score           (lane_ml_score[s]),
                .bid_quote_px          (lane_unused_bid_qpx[s]),
                .ask_quote_px          (lane_unused_ask_qpx[s]),
                .bid_quote_valid       (lane_unused_bid_qv[s]),
                .ask_quote_valid       (lane_unused_ask_qv[s]),
                .cancel_bid            (rg_cxl_bid),
                .cancel_ask            (rg_cxl_ask),
                .risk_reject_mask      (lane_unused_rmask[s]),
                .cur_pos_out           (lane_unused_rg_pos[s]),
                .tx_bank_epoch         (lane_bank_epoch[s]),
                .tx_rollback_event     (lane_rollback_evt[s]),
                .tx_laser_en           (lane_unused_rg_laser[s]),
                .shadow_cancel_bid     (rg_sh_cxl_bid),
                .shadow_cancel_ask     (rg_sh_cxl_ask)
            );

            order_tracker u_tracker (
                .clk                (clk),
                .rst_n              (rst_n),
                .session_reset      (session_reset),
                .cli_new_valid      (sym_cnew_v),
                .cli_new_side       (wp_cli_side),
                .cli_new_order_id   (wp_cli_order_id),
                .cli_new_price      (wp_cli_price),
                .cli_new_qty        (wp_cli_qty),
                .cli_cxl_valid      (sym_ccxl_v),
                .cli_cxl_side       (wp_cli_side),
                .cli_cxl_order_id   (wp_cli_order_id),
                .exch_rpt_valid     (sym_exch_v),
                .exch_rpt_type      (wp_exch_rpt_type),
                .exch_rpt_side      (wp_exch_rpt_side),
                .exch_rpt_order_id  (wp_exch_rpt_order_id),
                .exch_rpt_fill_qty  (wp_exch_rpt_fill_qty),
                .shield_cancel_bid  (rg_cxl_bid),
                .shield_cancel_ask  (rg_cxl_ask),
                .tx_hw_cxl_valid    (lane_hw_cxl_valid[s]),
                .tx_hw_cxl_side     (lane_hw_cxl_side[s]),
                .tx_hw_cxl_frame    (lane_hw_cxl_frame[s]),
                .tx_hw_cxl_seq      (lane_hw_cxl_seq[s]),
                .tcp_seq_offset     (lane_tcp_seq_offset[s]),
                .cli_notify_valid   (lane_unused_cli_notify[s]),
                .absorb_cxl_rej     (lane_absorb_cxl_rej[s]),
                .forward_to_client  (lane_unused_fwd[s]),
                .cur_pos            (lane_cur_pos[s]),
                .bid_state          (lane_unused_bst[s]),
                .ask_state          (lane_unused_ast[s]),
                .bid_leaves_qty     (lane_unused_blq[s]),
                .ask_leaves_qty     (lane_unused_alq[s]),
                .race_absorbed_cnt  (lane_unused_rcnt[s])
            );

            assign lane_shadow_cxl[s] = (rg_sh_cxl_bid || rg_sh_cxl_ask);
        end
    endgenerate

    // -------------------------------------------------------------------------
    // Lane Arbitration & Telemetry Aggregation
    // -------------------------------------------------------------------------
    logic               arb_cxl_valid;
    logic [2:0]         arb_cxl_sym;
    logic               arb_cxl_side;
    logic [63:0]        arb_cxl_frame;
    logic [31:0]        arb_cxl_seq;
    logic [31:0]        arb_tcp_off;

    logic               arb_tap_valid;
    logic [2:0]         arb_tap_sym;
    logic [3:0]         arb_tap_flags;
    logic               arb_tap_epoch;
    logic signed [15:0] arb_tap_score;
    logic signed [15:0] arb_tap_pos;

    always_comb begin
        arb_cxl_valid = 1'b0;
        arb_cxl_sym   = 3'd0;
        arb_cxl_side  = 1'b0;
        arb_cxl_frame = 64'd0;
        arb_cxl_seq   = 32'd0;
        arb_tcp_off   = 32'd0;
        for (int i = 0; i < 8; i++) begin
            if (!arb_cxl_valid && lane_hw_cxl_valid[i]) begin
                arb_cxl_valid = 1'b1;
                arb_cxl_sym   = 3'(i);
                arb_cxl_side  = lane_hw_cxl_side[i];
                arb_cxl_frame = lane_hw_cxl_frame[i];
                arb_cxl_seq   = lane_hw_cxl_seq[i];
                arb_tcp_off   = lane_tcp_seq_offset[i];
            end
        end

        arb_tap_valid = 1'b0;
        arb_tap_sym   = 3'd0;
        arb_tap_flags = 4'd0;
        arb_tap_epoch = active_bank_r;
        arb_tap_score = 16'sd0;
        arb_tap_pos   = 16'sd0;
        for (int i = 0; i < 8; i++) begin
            logic [3:0] fl;
            fl = {lane_absorb_cxl_rej[i], lane_rollback_evt[i], lane_shadow_cxl[i], lane_hw_cxl_valid[i]};
            if (!arb_tap_valid && (fl != 4'd0)) begin
                arb_tap_valid = 1'b1;
                arb_tap_sym   = 3'(i);
                arb_tap_flags = fl;
                arb_tap_epoch = lane_bank_epoch[i];
                arb_tap_score = lane_ml_score[i];
                arb_tap_pos   = lane_cur_pos[i];
            end
        end
    end

    assign swap_rejected_any_w = |lane_swap_rejected;
    assign active_bank_out     = active_bank_r;

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            cnt_ticks          <= 32'd0;
            cnt_hw_cancels     <= 32'd0;
            cnt_shadow_cancels <= 32'd0;
            cnt_races_absorbed <= 32'd0;
            last_ptp_ts_ns     <= 64'd0;
            active_bank_r      <= 1'b0;
            bank_armed_r[0]    <= 1'b1;
            bank_armed_r[1]    <= 1'b0;
        end else begin
            if (wp_md_valid) begin
                cnt_ticks      <= cnt_ticks + 32'd1;
                last_ptp_ts_ns <= wp_ptp_ts_ns;
            end
            if (arb_cxl_valid && tx_laser_en && !bypass_relay_en) begin
                cnt_hw_cancels <= cnt_hw_cancels + 32'd1;
            end
            if (|lane_shadow_cxl) begin
                cnt_shadow_cancels <= cnt_shadow_cancels + 32'd1;
            end
            if (|lane_absorb_cxl_rej) begin
                cnt_races_absorbed <= cnt_races_absorbed + 32'd1;
            end

            // Mirror bank arming/swap state for instant CSR readback
            if (cfg_bank_commit) begin
                bank_armed_r[cfg_bank_sel] <= 1'b1;
            end
            if (hw_rollback_req && bank_armed_r[~active_bank_r]) begin
                active_bank_r <= ~active_bank_r;
            end else if (cfg_bank_swap && bank_armed_r[~active_bank_r]) begin
                active_bank_r <= ~active_bank_r;
            end
        end
    end

    // -------------------------------------------------------------------------
    // AXI-Stream Cancel Emitter & Compliance Mirror TAP
    // -------------------------------------------------------------------------
    cancel_emitter u_emitter (
        .clk               (clk),
        .rst_n             (rst_n),
        .tx_laser_en       (tx_laser_en),
        .bypass_relay_en   (bypass_relay_en),
        .hw_cxl_valid      (arb_cxl_valid),
        .hw_cxl_sym        (arb_cxl_sym),
        .hw_cxl_side       (arb_cxl_side),
        .hw_cxl_frame      (arb_cxl_frame),
        .hw_cxl_seq        (arb_cxl_seq),
        .tcp_seq_offset    (arb_tcp_off),
        .tap_valid         (arb_tap_valid),
        .tap_ptp_ts_ns     (ptp_ts_ns),
        .tap_sym_id        (arb_tap_sym),
        .tap_event_flags   (arb_tap_flags),
        .tap_bank_epoch    (arb_tap_epoch),
        .tap_ml_score      (arb_tap_score),
        .tap_cur_pos       (arb_tap_pos),
        .m_axis_oe_tdata   (m_axis_oe_tdata),
        .m_axis_oe_tvalid  (m_axis_oe_tvalid),
        .m_axis_oe_tready  (m_axis_oe_tready),
        .m_axis_oe_tlast   (m_axis_oe_tlast),
        .m_axis_tap_tdata  (m_axis_tap_tdata),
        .m_axis_tap_tvalid (m_axis_tap_tvalid),
        .m_axis_tap_tready (m_axis_tap_tready),
        .m_axis_tap_tlast  (m_axis_tap_tlast)
    );

    // Unused helper signals lint suppression
    logic _unused_top_ok;
    assign _unused_top_ok = &{1'b0, wp_ptp_ts_ns[0], lane_unused_tx_valid,
                              lane_unused_bid_qv, lane_unused_ask_qv,
                              lane_unused_rg_laser, lane_unused_cli_notify,
                              lane_unused_fwd, cfg_bank_crc[0]};

    // -------------------------------------------------------------------------
    // Inline Formal / SVA Hardware Safety Proofs
    // -------------------------------------------------------------------------
`ifndef SYNTHESIS
    always @(posedge clk) begin
        if (rst_n) begin
            assert (!((effective_op_mode_out == 2'd0) && (tx_laser_en || m_axis_oe_tvalid)))
                else $fatal(1, "APPLIANCE SVA VIOLATION: Live TX in SHADOW_TAP mode!");
            assert (!(bypass_relay_en && (tx_laser_en || m_axis_oe_tvalid)))
                else $fatal(1, "APPLIANCE SVA VIOLATION: Live TX while optical bypass active!");
            assert (!(!ptp_locked && (effective_op_mode_out == 2'd2)))
                else $fatal(1, "APPLIANCE SVA VIOLATION: FULL_SHIELD active without PTP lock!");
        end
    end
`endif

endmodule
