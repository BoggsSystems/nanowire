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

    logic               cfg_sym_we;
    logic [9:0]         cfg_sym_slot;
    logic [31:0]        cfg_sym_sec_id;
    logic               cfg_sym_enabled;
    logic               cfg_sym_kill;
    logic [1:0]         cfg_sym_mode;
    logic [3:0]         cfg_sym_skew_shift;
    logic [15:0]        cfg_sym_max_pos;
    logic [5:0]         cfg_sym_group_id;
    logic [1:0]         cfg_sym_opt_role;
    logic [7:0]         cfg_sym_opt_delta;
    logic               cfg_mass_cxl_req;
    logic [5:0]         cfg_mass_cxl_group;
    logic [1:0]         cfg_mass_cxl_mask;
    logic [7:0]         cfg_mass_cxl_min_delta;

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
    logic [31:0] cnt_mass_cancels;
    logic [63:0] last_ptp_ts_ns;

    logic        active_bank_r;
    logic        bank_armed_r [2];
    logic        core_swap_rejected_w;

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
        .cfg_sym_we            (cfg_sym_we),
        .cfg_sym_slot          (cfg_sym_slot),
        .cfg_sym_sec_id        (cfg_sym_sec_id),
        .cfg_sym_enabled       (cfg_sym_enabled),
        .cfg_sym_kill          (cfg_sym_kill),
        .cfg_sym_mode          (cfg_sym_mode),
        .cfg_sym_skew_shift    (cfg_sym_skew_shift),
        .cfg_sym_max_pos       (cfg_sym_max_pos),
        .cfg_sym_group_id      (cfg_sym_group_id),
        .cfg_sym_opt_role      (cfg_sym_opt_role),
        .cfg_sym_opt_delta     (cfg_sym_opt_delta),
        .cfg_mass_cxl_req      (cfg_mass_cxl_req),
        .cfg_mass_cxl_group    (cfg_mass_cxl_group),
        .cfg_mass_cxl_mask     (cfg_mass_cxl_mask),
        .cfg_mass_cxl_min_delta(cfg_mass_cxl_min_delta),

        .st_tx_laser_en        (tx_laser_en),
        .st_bypass_relay_en    (bypass_relay_en),
        .st_active_bank        (active_bank_r),
        .st_ptp_locked         (ptp_locked),
        .st_watchdog_expired   (watchdog_expired),
        .st_swap_rejected      (core_swap_rejected_w),
        .st_effective_op_mode  (effective_op_mode_out),
        .cnt_ticks             (cnt_ticks),
        .cnt_hw_cancels        (cnt_hw_cancels),
        .cnt_shadow_cancels    (cnt_shadow_cancels),
        .cnt_races_absorbed    (cnt_races_absorbed),
        .cnt_mass_cancels      (cnt_mass_cancels),
        .last_ptp_ts_ns        (last_ptp_ts_ns)
    );

    // -------------------------------------------------------------------------
    // AXI-Stream Wire Parser Instance (10-bit symbol_id)
    // -------------------------------------------------------------------------
    logic [9:0]         wp_sym_id;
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
    // 1,024-Symbol SecurityID LUT & Per-Symbol Config BRAM
    // -------------------------------------------------------------------------
    logic [9:0]  sym_cfg_rd_id;
    logic        sym_cfg_enabled, sym_cfg_kill;
    logic [1:0]  sym_cfg_mode;
    logic [3:0]  sym_cfg_skew_shift;
    logic [15:0] sym_cfg_max_pos;
    logic [5:0]  sym_cfg_group_id;
    logic [1:0]  sym_cfg_opt_role;
    logic [7:0]  sym_cfg_opt_delta;
    logic        lut_hit_unused;
    logic [9:0]  lut_sym_unused;

    symbol_lut u_sym_lut (
        .clk                (clk),
        .rst_n              (rst_n),
        .cfg_sym_we         (cfg_sym_we),
        .cfg_sym_slot       (cfg_sym_slot),
        .cfg_sym_sec_id     (cfg_sym_sec_id),
        .cfg_sym_enabled    (cfg_sym_enabled),
        .cfg_sym_kill       (cfg_sym_kill),
        .cfg_sym_mode       (cfg_sym_mode),
        .cfg_sym_skew_shift (cfg_sym_skew_shift),
        .cfg_sym_max_pos    (cfg_sym_max_pos),
        .cfg_sym_group_id   (cfg_sym_group_id),
        .cfg_sym_opt_role   (cfg_sym_opt_role),
        .cfg_sym_opt_delta  (cfg_sym_opt_delta),
        .lookup_req         (1'b0),
        .lookup_sec_id      (32'd0),
        .lookup_hit         (lut_hit_unused),
        .lookup_sym_id      (lut_sym_unused),
        .rd_sym_id          (sym_cfg_rd_id),
        .rd_sym_enabled     (sym_cfg_enabled),
        .rd_sym_kill        (sym_cfg_kill),
        .rd_sym_mode        (sym_cfg_mode),
        .rd_sym_skew_shift  (sym_cfg_skew_shift),
        .rd_sym_max_pos     (sym_cfg_max_pos),
        .rd_sym_group_id    (sym_cfg_group_id),
        .rd_sym_opt_role    (sym_cfg_opt_role),
        .rd_sym_opt_delta   (sym_cfg_opt_delta)
    );

    // -------------------------------------------------------------------------
    // Shared 1,024-Symbol BRAM Pipeline Core
    // -------------------------------------------------------------------------
    logic               core_hw_cxl_valid, core_hw_cxl_side;
    logic [9:0]         core_hw_cxl_sym;
    logic [63:0]        core_hw_cxl_frame;
    logic [31:0]        core_hw_cxl_seq, core_tcp_seq_offset;
    logic               core_absorb_cxl_rej, core_shadow_cxl_evt, core_rollback_evt;
    logic [9:0]         core_evt_sym;
    logic signed [15:0] core_evt_ml_score, core_evt_cur_pos;
    logic               core_evt_bank_epoch;
    logic               core_quote_ok_unused;
    logic               core_mass_cxl_valid;
    logic [5:0]         core_mass_cxl_group;
    logic [1:0]         core_mass_cxl_mask;
    logic [7:0]         core_mass_cxl_min_delta;

    nanowire_bram_core u_core (
        .clk                   (clk),
        .rst_n                 (rst_n),
        .session_reset         (session_reset),
        .global_op_mode        (rg_op_mode),
        .global_kill_switch    (eff_kill_switch),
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
        .cfg_sym_we            (cfg_sym_we),
        .cfg_sym_slot          (cfg_sym_slot),
        .cfg_sym_kill          (cfg_sym_kill),
        .cfg_mass_cxl_req      (cfg_mass_cxl_req),
        .cfg_mass_cxl_group    (cfg_mass_cxl_group),
        .cfg_mass_cxl_mask     (cfg_mass_cxl_mask),
        .cfg_mass_cxl_min_delta(cfg_mass_cxl_min_delta),
        .sym_cfg_rd_id         (sym_cfg_rd_id),
        .sym_cfg_enabled       (sym_cfg_enabled),
        .sym_cfg_kill          (sym_cfg_kill),
        .sym_cfg_mode          (sym_cfg_mode),
        .sym_cfg_skew_shift    (sym_cfg_skew_shift),
        .sym_cfg_max_pos       (sym_cfg_max_pos),
        .sym_cfg_group_id      (sym_cfg_group_id),
        .sym_cfg_opt_role      (sym_cfg_opt_role),
        .sym_cfg_opt_delta     (sym_cfg_opt_delta),
        .md_valid              (wp_md_valid),
        .md_sym_id             (wp_sym_id),
        .md_bid_px             (wp_bid_px),
        .md_bid_qty            (wp_bid_qty),
        .md_ask_px             (wp_ask_px),
        .md_ask_qty            (wp_ask_qty),
        .md_trade_sq           (wp_trade_sq),
        .md_order_qty          (wp_order_qty),
        .md_lead_mid           (wp_lead_mid),
        .md_liq_signed         (wp_liq_signed),
        .ord_sym_id            (wp_sym_id),
        .cli_new_valid         (wp_cli_new_valid),
        .cli_cxl_valid         (wp_cli_cxl_valid),
        .cli_side              (wp_cli_side),
        .cli_order_id          (wp_cli_order_id),
        .cli_price             (wp_cli_price),
        .cli_qty               (wp_cli_qty),
        .exch_rpt_valid        (wp_exch_rpt_valid),
        .exch_rpt_type         (wp_exch_rpt_type),
        .exch_rpt_side         (wp_exch_rpt_side),
        .exch_rpt_order_id     (wp_exch_rpt_order_id),
        .exch_rpt_fill_qty     (wp_exch_rpt_fill_qty),
        .tx_hw_cxl_valid       (core_hw_cxl_valid),
        .tx_hw_cxl_sym         (core_hw_cxl_sym),
        .tx_hw_cxl_side        (core_hw_cxl_side),
        .tx_hw_cxl_frame       (core_hw_cxl_frame),
        .tx_hw_cxl_seq         (core_hw_cxl_seq),
        .tcp_seq_offset        (core_tcp_seq_offset),
        .absorb_cxl_rej        (core_absorb_cxl_rej),
        .shadow_cxl_evt        (core_shadow_cxl_evt),
        .rollback_evt          (core_rollback_evt),
        .evt_sym               (core_evt_sym),
        .evt_ml_score          (core_evt_ml_score),
        .evt_cur_pos           (core_evt_cur_pos),
        .evt_bank_epoch        (core_evt_bank_epoch),
        .tx_quote_ok           (core_quote_ok_unused),
        .swap_rejected         (core_swap_rejected_w),
        .tx_mass_cxl_valid     (core_mass_cxl_valid),
        .tx_mass_cxl_group     (core_mass_cxl_group),
        .tx_mass_cxl_mask      (core_mass_cxl_mask),
        .tx_mass_cxl_min_delta (core_mass_cxl_min_delta)
    );

    assign active_bank_out = active_bank_r;

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            cnt_ticks          <= 32'd0;
            cnt_hw_cancels     <= 32'd0;
            cnt_shadow_cancels <= 32'd0;
            cnt_races_absorbed <= 32'd0;
            cnt_mass_cancels   <= 32'd0;
            last_ptp_ts_ns     <= 64'd0;
            active_bank_r      <= 1'b0;
            bank_armed_r[0]    <= 1'b1;
            bank_armed_r[1]    <= 1'b0;
        end else begin
            if (wp_md_valid) begin
                cnt_ticks      <= cnt_ticks + 32'd1;
                last_ptp_ts_ns <= wp_ptp_ts_ns;
            end
            if (core_hw_cxl_valid && tx_laser_en && !bypass_relay_en) begin
                cnt_hw_cancels <= cnt_hw_cancels + 32'd1;
            end
            if (core_shadow_cxl_evt) begin
                cnt_shadow_cancels <= cnt_shadow_cancels + 32'd1;
            end
            if (core_absorb_cxl_rej) begin
                cnt_races_absorbed <= cnt_races_absorbed + 32'd1;
            end
            if (core_mass_cxl_valid && tx_laser_en && !bypass_relay_en) begin
                cnt_mass_cancels <= cnt_mass_cancels + 32'd1;
            end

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
    wire [3:0] tap_flags_w = {core_absorb_cxl_rej, core_rollback_evt, core_shadow_cxl_evt, core_hw_cxl_valid | core_mass_cxl_valid};

    cancel_emitter u_emitter (
        .clk               (clk),
        .rst_n             (rst_n),
        .tx_laser_en       (tx_laser_en),
        .bypass_relay_en   (bypass_relay_en),
        .hw_cxl_valid      (core_hw_cxl_valid),
        .hw_cxl_sym        (core_hw_cxl_sym),
        .hw_cxl_side       (core_hw_cxl_side),
        .hw_cxl_frame      (core_hw_cxl_frame),
        .hw_cxl_seq        (core_hw_cxl_seq),
        .tcp_seq_offset    (core_tcp_seq_offset),
        .mass_cxl_valid    (core_mass_cxl_valid),
        .mass_cxl_group    (core_mass_cxl_group),
        .mass_cxl_mask     (core_mass_cxl_mask),
        .mass_cxl_min_delta(core_mass_cxl_min_delta),
        .tap_valid         (tap_flags_w != 4'd0),
        .tap_ptp_ts_ns     (ptp_ts_ns),
        .tap_sym_id        (core_evt_sym),
        .tap_event_flags   (tap_flags_w),
        .tap_bank_epoch    (core_evt_bank_epoch),
        .tap_ml_score      (core_evt_ml_score),
        .tap_cur_pos       (core_evt_cur_pos),
        .m_axis_oe_tdata   (m_axis_oe_tdata),
        .m_axis_oe_tvalid  (m_axis_oe_tvalid),
        .m_axis_oe_tready  (m_axis_oe_tready),
        .m_axis_oe_tlast   (m_axis_oe_tlast),
        .m_axis_tap_tdata  (m_axis_tap_tdata),
        .m_axis_tap_tvalid (m_axis_tap_tvalid),
        .m_axis_tap_tready (m_axis_tap_tready),
        .m_axis_tap_tlast  (m_axis_tap_tlast)
    );

    logic _unused_top_ok;
    assign _unused_top_ok = &{1'b0, wp_ptp_ts_ns[0], cfg_bank_crc[0], lut_hit_unused, lut_sym_unused, core_quote_ok_unused};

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
