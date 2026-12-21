module nanowire_bram_core
    import nanowire_pkg::*;
(
    input  logic               clk,
    input  logic               rst_n,
    input  logic               session_reset,

    // Global & Safety Config (clk domain)
    input  logic [1:0]         global_op_mode,
    input  logic               global_kill_switch,
    input  logic signed [31:0] cfg_max_notional,
    input  logic signed [15:0] cfg_max_pos,
    input  logic signed [15:0] cfg_max_collar,
    input  logic [4:0]         cfg_max_rate,
    input  logic [3:0]         cfg_skew_shift,
    input  logic signed [15:0] cfg_toxic_sell_thresh,
    input  logic signed [15:0] cfg_toxic_buy_thresh,

    // Twin-Bank ML Config & Commands (v1 + v2 Multi-Profile)
    input  logic               cfg_tree_we,
    input  logic               cfg_tree_is_v2,
    input  logic [2:0]         cfg_profile_id,
    input  logic               cfg_bank_sel,
    input  logic [3:0]         cfg_tree_idx_v2,
    input  gbdt_tree_v2_t      cfg_tree_v2_data,
    input  logic               cfg_bank_commit,
    input  logic [15:0]        cfg_bank_crc,
    input  logic               cfg_bank_swap,
    input  logic               hw_rollback_req,

    // Instant Per-Symbol Kill & Manual Mass-Cancel Pulse (from CSR)
    input  logic               cfg_sym_we,
    input  logic [9:0]         cfg_sym_slot,
    input  logic               cfg_sym_kill,
    input  logic [5:0]         cfg_sym_group_id,
    input  logic               cfg_mass_cxl_req,
    input  logic [5:0]         cfg_mass_cxl_group,
    input  logic [1:0]         cfg_mass_cxl_mask,
    input  logic [7:0]         cfg_mass_cxl_min_delta,

    // Per-Symbol Config Lookup Interface (to symbol_lut)
    output logic [9:0]         sym_cfg_rd_id,
    input  logic               sym_cfg_enabled,
    input  logic               sym_cfg_kill,
    input  logic [1:0]         sym_cfg_mode,
    input  logic [3:0]         sym_cfg_skew_shift,
    input  logic [15:0]        sym_cfg_max_pos,
    input  logic [5:0]         sym_cfg_group_id,
    input  logic [1:0]         sym_cfg_opt_role,
    input  logic [7:0]         sym_cfg_opt_delta,

    // Parsed Market Data Ingress (10-bit symbol_id)
    input  logic               md_valid,
    input  logic [9:0]         md_sym_id,
    input  logic signed [15:0] md_bid_px,
    input  logic signed [15:0] md_bid_qty,
    input  logic signed [15:0] md_ask_px,
    input  logic signed [15:0] md_ask_qty,
    input  logic signed [15:0] md_trade_sq,
    input  logic signed [15:0] md_order_qty,
    input  logic signed [15:0] md_lead_mid,
    input  logic signed [15:0] md_liq_signed,

    // Parsed Client Order & Execution Report Ingress (10-bit symbol_id)
    input  logic [9:0]         ord_sym_id,
    input  logic               cli_new_valid,
    input  logic               cli_cxl_valid,
    input  logic               cli_side,
    input  logic [31:0]        cli_order_id,
    input  logic signed [15:0] cli_price,
    input  logic signed [15:0] cli_qty,

    input  logic               exch_rpt_valid,
    input  logic [1:0]         exch_rpt_type,
    input  logic               exch_rpt_side,
    input  logic [31:0]        exch_rpt_order_id,
    input  logic signed [15:0] exch_rpt_fill_qty,

    // Hardware Cancel Egress & Telemetry
    output logic               tx_hw_cxl_valid,
    output logic [9:0]         tx_hw_cxl_sym,
    output logic               tx_hw_cxl_side,
    output logic [63:0]        tx_hw_cxl_frame,
    output logic [31:0]        tx_hw_cxl_seq,
    output logic [31:0]        tcp_seq_offset,

    output logic               absorb_cxl_rej,
    output logic               shadow_cxl_evt,
    output logic               rollback_evt,
    output logic [9:0]         evt_sym,
    output logic signed [15:0] evt_ml_score,
    output logic signed [15:0] evt_cur_pos,
    output logic               evt_bank_epoch,
    output logic               tx_quote_ok,
    output logic               swap_rejected,

    // Options Asymmetric Mass-Cancel Egress
    output logic               tx_mass_cxl_valid,
    output logic [5:0]         tx_mass_cxl_group,
    output logic [1:0]         tx_mass_cxl_mask,
    output logic [7:0]         tx_mass_cxl_min_delta
);

    localparam int MAX_SYMS = 1024;
    localparam logic [1:0] ORD_EMPTY       = 2'd0;
    localparam logic [1:0] ORD_LIVE        = 2'd1;
    localparam logic [1:0] ORD_PENDING_CXL = 2'd2;

    localparam logic [1:0] RPT_FILL    = 2'd1;
    localparam logic [1:0] RPT_CXL_ACK = 2'd2;
    localparam logic [1:0] RPT_CXL_REJ = 2'd3;

    // -------------------------------------------------------------------------
    // Stage 1: Shared LOB Top-of-Book + 1024-Entry prev_mid / prev_lead / profile BRAMs
    // -------------------------------------------------------------------------
    logic signed [15:0] bram_prev_mid    [MAX_SYMS];
    logic signed [15:0] bram_prev_spread [MAX_SYMS];
    logic signed [15:0] bram_prev_lead   [MAX_SYMS];
    logic [2:0]         bram_sym_profile [MAX_SYMS];

    logic               s1_valid;
    logic [9:0]         s1_sym;
    logic [2:0]         s1_profile_id;
    logic signed [15:0] s1_bid_px, s1_bid_qty, s1_ask_px, s1_ask_qty;
    logic signed [15:0] s1_mid_px, s1_mid_delta, s1_mid_mom, s1_trade_sq, s1_order_qty;
    logic signed [15:0] s1_lead_mid, s1_lead_accel, s1_liq_signed;

    logic signed [31:0] s1_mid_sum_w, s1_mid_diff_w, s1_mid_mom_w, s1_lead_accel_w;
    logic signed [15:0] s1_mid_next_w, s1_prev_lead_r;

    always_comb begin
        s1_mid_sum_w    = 32'(md_bid_px) + 32'(md_ask_px);
        s1_mid_next_w   = clamp_s16(s1_mid_sum_w >>> 1);
        s1_mid_mom_w    = 32'(s1_mid_next_w) - 32'(bram_prev_mid[md_sym_id]);
        s1_mid_diff_w   = abs_s32(s1_mid_mom_w);
        s1_prev_lead_r  = bram_prev_lead[md_sym_id];
        s1_lead_accel_w = (md_lead_mid == 16'sd0 || s1_prev_lead_r == 16'sd0)
                          ? 32'sd0
                          : (32'(md_lead_mid) - 32'(s1_prev_lead_r));
    end

    always_ff @(posedge clk) begin
        if (!rst_n) begin
`ifndef SYNTHESIS
            /* verilator lint_off BLKSEQ */
            for (int i = 0; i < MAX_SYMS; i++) begin
                bram_prev_mid[i]    = 16'sd0;
                bram_prev_lead[i]   = 16'sd0;
                bram_sym_profile[i] = 3'd0;
            end
            /* verilator lint_on BLKSEQ */
`endif
            s1_valid      <= 1'b0;
            s1_sym        <= 10'd0;
            s1_profile_id <= 3'd0;
            s1_bid_px     <= 16'sd0; s1_bid_qty    <= 16'sd0;
            s1_ask_px     <= 16'sd0; s1_ask_qty    <= 16'sd0;
            s1_mid_px     <= 16'sd0; s1_mid_delta  <= 16'sd0; s1_mid_mom <= 16'sd0;
            s1_trade_sq   <= 16'sd0; s1_order_qty  <= 16'sd0;
            s1_lead_mid   <= 16'sd0; s1_lead_accel <= 16'sd0; s1_liq_signed <= 16'sd0;
        end else begin
            if (cfg_sym_we) begin
                bram_sym_profile[cfg_sym_slot] <= cfg_sym_group_id[2:0];
            end
            s1_valid <= md_valid;
            if (md_valid) begin
                bram_prev_mid[md_sym_id] <= s1_mid_next_w;
                if (md_lead_mid != 16'sd0) bram_prev_lead[md_sym_id] <= md_lead_mid;
                s1_sym        <= md_sym_id;
                s1_profile_id <= bram_sym_profile[md_sym_id];
                s1_bid_px     <= md_bid_px;
                s1_bid_qty    <= md_bid_qty;
                s1_ask_px     <= md_ask_px;
                s1_ask_qty    <= md_ask_qty;
                s1_mid_px     <= s1_mid_next_w;
                s1_mid_delta  <= clamp_s16(s1_mid_diff_w);
                s1_mid_mom    <= clamp_s16(s1_mid_mom_w);
                s1_trade_sq   <= md_trade_sq;
                s1_order_qty  <= md_order_qty;
                s1_lead_mid   <= md_lead_mid;
                s1_lead_accel <= clamp_s16(s1_lead_accel_w);
                s1_liq_signed <= md_liq_signed;
            end
        end
    end

    // -------------------------------------------------------------------------
    // Stage 2: Shared 12-Feature Engine + 1024-Entry EWMA BRAMs
    // -------------------------------------------------------------------------
    logic signed [31:0] bram_ofi_acc [MAX_SYMS];
    logic signed [31:0] bram_vol_acc [MAX_SYMS];
    logic signed [31:0] bram_liq_acc [MAX_SYMS];

    logic               s2_valid;
    logic [9:0]         s2_sym;
    logic [2:0]         s2_profile_id;
    logic signed [15:0] s2_feats [12];
    logic signed [15:0] s2_bid_px, s2_ask_px, s2_mid_px, s2_order_qty;

    logic signed [31:0] s2_ofi_r, s2_vol_r, s2_liq_r;
    logic signed [31:0] s2_ofi_next_w, s2_vol_next_w, s2_liq_next_w;
    logic signed [31:0] s2_spread_w, s2_imb_w, s2_lead_delta_w, s2_spread_delta_w, s2_depth_tot_w;

    always_comb begin
        s2_ofi_r          = bram_ofi_acc[s1_sym];
        s2_vol_r          = bram_vol_acc[s1_sym];
        s2_liq_r          = bram_liq_acc[s1_sym];
        s2_spread_w       = 32'(s1_ask_px) - 32'(s1_bid_px);
        s2_spread_delta_w = s2_spread_w - 32'(bram_prev_spread[s1_sym]);
        s2_imb_w          = 32'(s1_bid_qty) - 32'(s1_ask_qty);
        s2_depth_tot_w    = 32'(s1_bid_qty) + 32'(s1_ask_qty);
        s2_ofi_next_w     = s2_ofi_r - (s2_ofi_r >>> 2) + 32'(s1_trade_sq);
        s2_vol_next_w     = s2_vol_r - (s2_vol_r >>> 2) + 32'(s1_mid_delta);
        s2_liq_next_w     = s2_liq_r - (s2_liq_r >>> 2) + 32'(s1_liq_signed);
        s2_lead_delta_w   = (s1_lead_mid == 16'sd0) ? 32'sd0 : (32'(s1_lead_mid) - 32'(s1_mid_px));
    end

    always_ff @(posedge clk) begin
        if (!rst_n) begin
`ifndef SYNTHESIS
            /* verilator lint_off BLKSEQ */
            for (int i = 0; i < MAX_SYMS; i++) begin
                bram_ofi_acc[i]     = 32'sd0;
                bram_vol_acc[i]     = 32'sd0;
                bram_liq_acc[i]     = 32'sd0;
                bram_prev_spread[i] = 16'sd0;
            end
            /* verilator lint_on BLKSEQ */
`endif
            s2_valid      <= 1'b0;
            s2_sym        <= 10'd0;
            s2_profile_id <= 3'd0;
            for (int k = 0; k < 12; k++) s2_feats[k] <= 16'sd0;
            s2_bid_px     <= 16'sd0; s2_ask_px    <= 16'sd0;
            s2_mid_px     <= 16'sd0; s2_order_qty <= 16'sd0;
        end else begin
            s2_valid <= s1_valid;
            if (s1_valid) begin
                bram_ofi_acc[s1_sym]     <= s2_ofi_next_w;
                bram_vol_acc[s1_sym]     <= s2_vol_next_w;
                bram_liq_acc[s1_sym]     <= s2_liq_next_w;
                bram_prev_spread[s1_sym] <= clamp_s16(s2_spread_w);
                s2_sym        <= s1_sym;
                s2_profile_id <= s1_profile_id;
                s2_feats[0]   <= clamp_s16(s2_spread_w);
                s2_feats[1]   <= clamp_s16(s2_imb_w);
                s2_feats[2]   <= clamp_s16(s2_ofi_next_w);
                s2_feats[3]   <= clamp_s16(s2_vol_next_w);
                s2_feats[4]   <= clamp_s16(s2_lead_delta_w);
                s2_feats[5]   <= clamp_s16(s2_liq_next_w);
                s2_feats[6]   <= s1_mid_mom;
                s2_feats[7]   <= clamp_s16(s2_spread_delta_w);
                s2_feats[8]   <= clamp_s16(s2_depth_tot_w);
                s2_feats[9]   <= s1_trade_sq;
                s2_feats[10]  <= s1_lead_accel;
                s2_feats[11]  <= bram_cur_pos[s1_sym];
                s2_bid_px     <= s1_bid_px;
                s2_ask_px     <= s1_ask_px;
                s2_mid_px     <= s1_mid_px;
                s2_order_qty  <= s1_order_qty;
            end
        end
    end

    // -------------------------------------------------------------------------
    // Stage 3: Multi-Profile Twin-Bank v2 GBDT Inference (8x2x16xD3) + 2-Cycle sym Sideband
    // -------------------------------------------------------------------------
    logic               s3_valid;
    logic [9:0]         s3a_sym, s3_sym;
    logic signed [15:0] s3_ml_score, s3_bid_px, s3_ask_px, s3_mid_px, s3_order_qty;
    logic               s3_kill_unused;
    logic [1:0]         s3_fill_unused;
    logic               s3_bank_epoch, s3_rollback_event;
    logic               gbdt_active_bank0_unused;
    logic               _unused_grp_hi;
    assign _unused_grp_hi = &{1'b0, cfg_sym_group_id[5:3]};

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            s3a_sym <= 10'd0;
            s3_sym  <= 10'd0;
        end else begin
            s3a_sym <= s2_sym;
            s3_sym  <= s3a_sym;
        end
    end

    gbdt_inference_v2 u_shared_gbdt (
        .clk               (clk),
        .rst_n             (rst_n),
        .cfg_tree_we       (cfg_tree_we),
        .cfg_tree_is_v2    (cfg_tree_is_v2),
        .cfg_profile_id    (cfg_profile_id),
        .cfg_bank_sel      (cfg_bank_sel),
        .cfg_tree_idx      (cfg_tree_idx_v2),
        .cfg_tree_data     (cfg_tree_v2_data),
        .cfg_bank_commit   (cfg_bank_commit),
        .cfg_bank_crc      (cfg_bank_crc),
        .cfg_bank_swap     (cfg_bank_swap),
        .hw_rollback_req   (hw_rollback_req),
        .s2_valid          (s2_valid),
        .s2_profile_id     (s2_profile_id),
        .s2_feats          (s2_feats),
        .s2_bid_px         (s2_bid_px),
        .s2_ask_px         (s2_ask_px),
        .s2_mid_px         (s2_mid_px),
        .s2_order_qty      (s2_order_qty),
        .s2_kill_switch    (1'b0),
        .s2_sim_fill       (2'd0),
        .s3_valid          (s3_valid),
        .s3_ml_score       (s3_ml_score),
        .s3_bid_px         (s3_bid_px),
        .s3_ask_px         (s3_ask_px),
        .s3_mid_px         (s3_mid_px),
        .s3_order_qty      (s3_order_qty),
        .s3_kill_switch    (s3_kill_unused),
        .s3_sim_fill       (s3_fill_unused),
        .s3_bank_epoch     (s3_bank_epoch),
        .s3_rollback_event (s3_rollback_event),
        .swap_rejected     (swap_rejected),
        .active_bank0_out  (gbdt_active_bank0_unused)
    );

    // -------------------------------------------------------------------------
    // Stage 4: Shared Risk Gate + Per-Symbol BRAM Overrides (Registered 1 cyc)
    // -------------------------------------------------------------------------
    logic [15:0]        bram_rate_sr [MAX_SYMS];
    logic signed [15:0] bram_cur_pos [MAX_SYMS];

    assign sym_cfg_rd_id = s3_sym;

    logic [1:0]         s4_eff_mode_w;
    logic               s4_eff_kill_w;
    logic [3:0]         s4_eff_skew_w;
    logic signed [15:0] s4_eff_max_pos_w;
    logic signed [15:0] s4_pos_r, s4_inv_skew_w, s4_q_bid_raw_w, s4_q_ask_w, s4_q_bid_w;
    logic               s4_toxic_sell_w, s4_toxic_buy_w;
    logic signed [31:0] s4_bid_not_w, s4_ask_not_w;
    logic               s4_bid_pos_ex_w, s4_ask_pos_ex_w, s4_bid_col_ex_w, s4_ask_col_ex_w;
    logic [4:0]         s4_rate_cnt_w;
    logic               s4_bid_hard_w, s4_ask_hard_w, s4_bid_ok_w, s4_ask_ok_w;
    logic               s4_cxl_bid_w, s4_cxl_ask_w;
    logic               s4_live_cxl_bid_w, s4_live_cxl_ask_w;

    logic               s4_valid;
    (* max_fanout = 32 *) logic [9:0] s4_sym;
    logic               s4_cxl_bid, s4_cxl_ask;
    logic               s4_sh_cxl_bid, s4_sh_cxl_ask;
    logic signed [15:0] s4_ml_score;
    logic               s4_bank_epoch, s4_rollback_event;

    logic               s4_auto_mcxl_w;
    logic [1:0]         s4_auto_mcxl_mask_w;
    logic [7:0]         s4_auto_mcxl_delta_w;
    logic signed [31:0] s4_abs_score_w;

    always_comb begin
        s4_eff_mode_w    = (!sym_cfg_enabled) ? 2'd0 :
                           ((sym_cfg_mode < global_op_mode) ? sym_cfg_mode : global_op_mode);
        s4_eff_kill_w    = global_kill_switch || sym_cfg_kill;
        s4_eff_skew_w    = (sym_cfg_skew_shift == 4'd0) ? cfg_skew_shift : sym_cfg_skew_shift;
        s4_eff_max_pos_w = (sym_cfg_max_pos == 16'sd0) ? cfg_max_pos : signed'(sym_cfg_max_pos);

        s4_pos_r       = bram_cur_pos[s3_sym];
        s4_inv_skew_w  = 16'(32'(s4_pos_r) >>> s4_eff_skew_w);
        s4_q_bid_raw_w = clamp_s16(32'(s3_bid_px) - 32'(s4_inv_skew_w));
        s4_q_ask_w     = clamp_s16(32'(s3_ask_px) - 32'(s4_inv_skew_w));
        s4_q_bid_w     = (s4_q_bid_raw_w >= s4_q_ask_w) ? clamp_s16(32'(s4_q_ask_w) - 32'sd1) : s4_q_bid_raw_w;

        s4_toxic_sell_w = (s3_ml_score <= cfg_toxic_sell_thresh);
        s4_toxic_buy_w  = (s3_ml_score >= cfg_toxic_buy_thresh);

        s4_bid_not_w    = 32'(s4_q_bid_w) * 32'(s3_order_qty);
        s4_ask_not_w    = 32'(s4_q_ask_w) * 32'(s3_order_qty);
        s4_bid_pos_ex_w = (abs_s32(32'(s4_pos_r) + 32'(s3_order_qty)) > 32'(s4_eff_max_pos_w));
        s4_ask_pos_ex_w = (abs_s32(32'(s4_pos_r) - 32'(s3_order_qty)) > 32'(s4_eff_max_pos_w));
        s4_bid_col_ex_w = (abs_s32(32'(s4_q_bid_w) - 32'(s3_mid_px)) > 32'(cfg_max_collar));
        s4_ask_col_ex_w = (abs_s32(32'(s4_q_ask_w) - 32'(s3_mid_px)) > 32'(cfg_max_collar));

        s4_rate_cnt_w = 5'd0;
        for (int i = 0; i < 16; i++) s4_rate_cnt_w = s4_rate_cnt_w + {4'd0, bram_rate_sr[s3_sym][i]};

        s4_bid_hard_w = s4_eff_kill_w || (s4_bid_not_w > cfg_max_notional) || s4_bid_pos_ex_w || s4_bid_col_ex_w || (s4_rate_cnt_w >= cfg_max_rate);
        s4_ask_hard_w = s4_eff_kill_w || (s4_ask_not_w > cfg_max_notional) || s4_ask_pos_ex_w || s4_ask_col_ex_w || (s4_rate_cnt_w >= cfg_max_rate);

        s4_bid_ok_w  = s3_valid && !s4_toxic_sell_w && !s4_bid_hard_w;
        s4_ask_ok_w  = s3_valid && !s4_toxic_buy_w  && !s4_ask_hard_w;
        s4_cxl_bid_w = s3_valid && (s4_toxic_sell_w || s4_eff_kill_w);
        s4_cxl_ask_w = s3_valid && (s4_toxic_buy_w  || s4_eff_kill_w);

        if (s4_eff_mode_w == 2'd0) begin
            s4_live_cxl_bid_w = 1'b0;
            s4_live_cxl_ask_w = 1'b0;
        end else if (s4_eff_mode_w == 2'd1) begin
            s4_live_cxl_bid_w = s3_valid && s4_eff_kill_w;
            s4_live_cxl_ask_w = s3_valid && s4_eff_kill_w;
        end else begin
            s4_live_cxl_bid_w = s4_cxl_bid_w;
            s4_live_cxl_ask_w = s4_cxl_ask_w;
        end

        // Options Underlying-Driven Asymmetric Mass-Cancel + Dynamic Delta Cutoff
        s4_abs_score_w = abs_s32(32'(s3_ml_score));
        if (s4_abs_score_w >= 32'sd120) begin
            s4_auto_mcxl_delta_w = 8'd38;  // ~0.15 Delta: violent sweep -> pull wings too
        end else if (s4_abs_score_w >= 32'sd95) begin
            s4_auto_mcxl_delta_w = 8'd89;  // ~0.35 Delta
        end else begin
            s4_auto_mcxl_delta_w = 8'd128; // ~0.50 Delta: moderate sweep -> ATM/ITM only
        end
        s4_auto_mcxl_mask_w = {s4_live_cxl_ask_w, s4_live_cxl_bid_w}; // [1]=UP(CallAsk+PutBid), [0]=DOWN(CallBid+PutAsk)
        s4_auto_mcxl_w      = s3_valid && (sym_cfg_opt_role == 2'd1) && (sym_cfg_group_id != 6'd0) &&
                              (s4_eff_mode_w == 2'd2) && (s4_live_cxl_bid_w || s4_live_cxl_ask_w);
    end

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            s4_valid          <= 1'b0;
            s4_sym            <= 10'd0;
            s4_cxl_bid        <= 1'b0;
            s4_cxl_ask        <= 1'b0;
            s4_sh_cxl_bid     <= 1'b0;
            s4_sh_cxl_ask     <= 1'b0;
            s4_ml_score       <= 16'sd0;
            s4_bank_epoch     <= 1'b0;
            s4_rollback_event <= 1'b0;
            tx_quote_ok       <= 1'b0;
            tx_mass_cxl_valid <= 1'b0;
            tx_mass_cxl_group <= 6'd0;
            tx_mass_cxl_mask  <= 2'd0;
            tx_mass_cxl_min_delta <= 8'd0;
        end else begin
            s4_valid          <= s3_valid;
            s4_sym            <= s3_sym;
            s4_cxl_bid        <= s4_live_cxl_bid_w;
            s4_cxl_ask        <= s4_live_cxl_ask_w;
            s4_sh_cxl_bid     <= s4_cxl_bid_w;
            s4_sh_cxl_ask     <= s4_cxl_ask_w;
            s4_ml_score       <= s3_ml_score;
            s4_bank_epoch     <= s3_bank_epoch;
            s4_rollback_event <= s3_rollback_event;
            tx_quote_ok       <= s4_bid_ok_w || s4_ask_ok_w;
            if (cfg_mass_cxl_req && (global_op_mode != 2'd0) && !global_kill_switch) begin
                tx_mass_cxl_valid     <= 1'b1;
                tx_mass_cxl_group     <= cfg_mass_cxl_group;
                tx_mass_cxl_mask      <= cfg_mass_cxl_mask;
                tx_mass_cxl_min_delta <= cfg_mass_cxl_min_delta;
            end else if (s4_auto_mcxl_w) begin
                tx_mass_cxl_valid     <= 1'b1;
                tx_mass_cxl_group     <= sym_cfg_group_id;
                tx_mass_cxl_mask      <= s4_auto_mcxl_mask_w;
                tx_mass_cxl_min_delta <= s4_auto_mcxl_delta_w;
            end else begin
                tx_mass_cxl_valid     <= 1'b0;
            end
            if (s3_valid) begin
                bram_rate_sr[s3_sym] <= {bram_rate_sr[s3_sym][14:0], (s4_bid_ok_w || s4_ask_ok_w)};
            end
        end
    end

    // -------------------------------------------------------------------------
    // Stage 5: Shared 1,024-Symbol Order Tracker FSM & Pre-Staged Cancels
    // -------------------------------------------------------------------------
    logic [1:0]  bram_bid_state       [MAX_SYMS];
    logic [1:0]  bram_ask_state       [MAX_SYMS];
    logic [31:0] bram_bid_oid         [MAX_SYMS];
    logic [31:0] bram_ask_oid         [MAX_SYMS];
    logic signed [15:0] bram_bid_lvs  [MAX_SYMS];
    logic signed [15:0] bram_ask_lvs  [MAX_SYMS];
    logic [63:0] bram_bid_cxl         [MAX_SYMS];
    logic [63:0] bram_ask_cxl         [MAX_SYMS];
    logic [31:0] bram_last_cxl_bid    [MAX_SYMS];
    logic [31:0] bram_last_cxl_ask    [MAX_SYMS];

    initial begin
        for (int i = 0; i < MAX_SYMS; i++) begin
            bram_prev_mid[i]     = 16'sd0;
            bram_ofi_acc[i]      = 32'sd0;
            bram_vol_acc[i]      = 32'sd0;
            bram_liq_acc[i]      = 32'sd0;
            bram_rate_sr[i]      = 16'd0;
            bram_cur_pos[i]      = 16'sd0;
            bram_bid_state[i]    = ORD_EMPTY;
            bram_ask_state[i]    = ORD_EMPTY;
            bram_bid_oid[i]      = 32'd0;
            bram_ask_oid[i]      = 32'd0;
            bram_bid_lvs[i]      = 16'sd0;
            bram_ask_lvs[i]      = 16'sd0;
            bram_bid_cxl[i]      = 64'd0;
            bram_ask_cxl[i]      = 64'd0;
            bram_last_cxl_bid[i] = 32'd0;
            bram_last_cxl_ask[i] = 32'd0;
        end
    end

    logic        csr_kill_pulse_w;
    logic        use_csr_kill_w;
    logic        csr_kill_pulse_r;
    logic [9:0]  cfg_sym_slot_r;
    logic        fire_bid_w, fire_ask_w;
    logic [9:0]  fire_sym_w;
    logic        absorb_w;
    logic        st_bid_we, st_ask_we;
    logic [9:0]  st_bid_waddr, st_ask_waddr;
    logic [1:0]  st_bid_wdata, st_ask_wdata;
    logic [31:0] tx_hw_cxl_oid_r;

    wire signed [16:0] bid_lvs_rem_w = {bram_bid_lvs[ord_sym_id][15], bram_bid_lvs[ord_sym_id]} - {exch_rpt_fill_qty[15], exch_rpt_fill_qty};
    wire signed [16:0] ask_lvs_rem_w = {bram_ask_lvs[ord_sym_id][15], bram_ask_lvs[ord_sym_id]} - {exch_rpt_fill_qty[15], exch_rpt_fill_qty};

    assign csr_kill_pulse_w = cfg_sym_we && cfg_sym_kill && (global_op_mode != 2'd0) && !global_kill_switch;

    always_comb begin
        // Registered priority select + local CSR pipeline breaks cross-module LUTRAM WE path
        use_csr_kill_w = !(s4_cxl_bid || s4_cxl_ask) && csr_kill_pulse_r;
        fire_sym_w     = use_csr_kill_w ? cfg_sym_slot_r : s4_sym;
        fire_bid_w     = (use_csr_kill_w ? 1'b1 : s4_cxl_bid) && (bram_bid_state[fire_sym_w] == ORD_LIVE) &&
                         !(exch_rpt_valid && (ord_sym_id == fire_sym_w) && !exch_rpt_side && (exch_rpt_order_id == bram_bid_oid[fire_sym_w]));
        fire_ask_w     = (use_csr_kill_w ? 1'b1 : s4_cxl_ask) && (bram_ask_state[fire_sym_w] == ORD_LIVE) &&
                         !(exch_rpt_valid && (ord_sym_id == fire_sym_w) &&  exch_rpt_side && (exch_rpt_order_id == bram_ask_oid[fire_sym_w]));

        absorb_w = exch_rpt_valid && (exch_rpt_type == RPT_CXL_REJ) && (exch_rpt_order_id != 32'd0) &&
                   ((tx_hw_cxl_valid && (ord_sym_id == tx_hw_cxl_sym) && (exch_rpt_side == tx_hw_cxl_side) && (exch_rpt_order_id == tx_hw_cxl_oid_r)) ||
                    (!exch_rpt_side && (exch_rpt_order_id == bram_last_cxl_bid[ord_sym_id])) ||
                    ( exch_rpt_side && (exch_rpt_order_id == bram_last_cxl_ask[ord_sym_id])));

        // Single arbitrated write port for bram_bid_state (enables LUTRAM inference)
        st_bid_we    = 1'b0;
        st_bid_waddr = ord_sym_id;
        st_bid_wdata = ORD_EMPTY;
        if (fire_bid_w) begin
            st_bid_we    = 1'b1;
            st_bid_waddr = fire_sym_w;
            st_bid_wdata = ORD_PENDING_CXL;
        end else if (exch_rpt_valid && !exch_rpt_side &&
                     (bram_bid_state[ord_sym_id] != ORD_EMPTY) &&
                     (bram_bid_oid[ord_sym_id] == exch_rpt_order_id) &&
                     (((exch_rpt_type == RPT_FILL) && (bid_lvs_rem_w <= 17'sd0)) ||
                      (exch_rpt_type == RPT_CXL_ACK) || (exch_rpt_type == RPT_CXL_REJ))) begin
            st_bid_we    = 1'b1;
            st_bid_waddr = ord_sym_id;
            st_bid_wdata = ORD_EMPTY;
        end else if (cli_cxl_valid && !cli_side &&
                     (bram_bid_state[ord_sym_id] != ORD_EMPTY) &&
                     (bram_bid_oid[ord_sym_id] == cli_order_id)) begin
            st_bid_we    = 1'b1;
            st_bid_waddr = ord_sym_id;
            st_bid_wdata = ORD_EMPTY;
        end else if (cli_new_valid && !cli_side) begin
            st_bid_we    = 1'b1;
            st_bid_waddr = ord_sym_id;
            st_bid_wdata = ORD_LIVE;
        end

        // Single arbitrated write port for bram_ask_state (enables LUTRAM inference)
        st_ask_we    = 1'b0;
        st_ask_waddr = ord_sym_id;
        st_ask_wdata = ORD_EMPTY;
        if (!fire_bid_w && fire_ask_w) begin
            st_ask_we    = 1'b1;
            st_ask_waddr = fire_sym_w;
            st_ask_wdata = ORD_PENDING_CXL;
        end else if (exch_rpt_valid && exch_rpt_side &&
                     (bram_ask_state[ord_sym_id] != ORD_EMPTY) &&
                     (bram_ask_oid[ord_sym_id] == exch_rpt_order_id) &&
                     (((exch_rpt_type == RPT_FILL) && (ask_lvs_rem_w <= 17'sd0)) ||
                      (exch_rpt_type == RPT_CXL_ACK) || (exch_rpt_type == RPT_CXL_REJ))) begin
            st_ask_we    = 1'b1;
            st_ask_waddr = ord_sym_id;
            st_ask_wdata = ORD_EMPTY;
        end else if (cli_cxl_valid && cli_side &&
                     (bram_ask_state[ord_sym_id] != ORD_EMPTY) &&
                     (bram_ask_oid[ord_sym_id] == cli_order_id)) begin
            st_ask_we    = 1'b1;
            st_ask_waddr = ord_sym_id;
            st_ask_wdata = ORD_EMPTY;
        end else if (cli_new_valid && cli_side) begin
            st_ask_we    = 1'b1;
            st_ask_waddr = ord_sym_id;
            st_ask_wdata = ORD_LIVE;
        end
    end

    always_ff @(posedge clk) begin
        if (!rst_n || session_reset) begin
`ifndef SYNTHESIS
            /* verilator lint_off BLKSEQ */
            for (int i = 0; i < MAX_SYMS; i++) begin
                bram_bid_state[i]    = ORD_EMPTY;
                bram_ask_state[i]    = ORD_EMPTY;
                bram_bid_oid[i]      = 32'd0;
                bram_ask_oid[i]      = 32'd0;
                bram_bid_lvs[i]      = 16'sd0;
                bram_ask_lvs[i]      = 16'sd0;
                bram_bid_cxl[i]      = 64'd0;
                bram_ask_cxl[i]      = 64'd0;
                bram_last_cxl_bid[i] = 32'd0;
                bram_last_cxl_ask[i] = 32'd0;
                if (!rst_n) bram_cur_pos[i] = 16'sd0;
            end
            /* verilator lint_on BLKSEQ */
`endif
            tx_hw_cxl_valid  <= 1'b0;
            tx_hw_cxl_sym    <= 10'd0;
            csr_kill_pulse_r <= 1'b0;
            cfg_sym_slot_r   <= 10'd0;
            tx_hw_cxl_side  <= 1'b0;
            tx_hw_cxl_frame <= 64'd0;
            tx_hw_cxl_seq   <= 32'd0;
            tx_hw_cxl_oid_r <= 32'd0;
            tcp_seq_offset  <= 32'd0;
            absorb_cxl_rej  <= 1'b0;
            shadow_cxl_evt  <= 1'b0;
            rollback_evt    <= 1'b0;
            evt_sym         <= 10'd0;
            evt_ml_score    <= 16'sd0;
            evt_cur_pos     <= 16'sd0;
            evt_bank_epoch  <= 1'b0;
        end else begin
            csr_kill_pulse_r <= csr_kill_pulse_w;
            cfg_sym_slot_r   <= cfg_sym_slot;
            tx_hw_cxl_valid <= 1'b0;
            absorb_cxl_rej  <= absorb_w;
            shadow_cxl_evt  <= s4_valid && (s4_sh_cxl_bid || s4_sh_cxl_ask);
            rollback_evt    <= s4_valid && s4_rollback_event;
            evt_sym         <= absorb_w ? ord_sym_id : (fire_bid_w || fire_ask_w ? fire_sym_w : s4_sym);
            evt_ml_score    <= s4_ml_score;
            evt_cur_pos     <= bram_cur_pos[s4_sym];
            evt_bank_epoch  <= s4_bank_epoch;

            // 1. Client New Order
            if (cli_new_valid) begin
                if (!cli_side) begin
                    bram_bid_oid[ord_sym_id]   <= cli_order_id;
                    bram_bid_lvs[ord_sym_id]   <= cli_qty;
                    bram_bid_cxl[ord_sym_id]   <= {15'h434E, cli_price, 1'b0, cli_order_id};
                end else begin
                    bram_ask_oid[ord_sym_id]   <= cli_order_id;
                    bram_ask_lvs[ord_sym_id]   <= cli_qty;
                    bram_ask_cxl[ord_sym_id]   <= {15'h434E, cli_price, 1'b1, cli_order_id};
                end
            end

            // 2. Exchange Execution Reports (single write port on bram_bid_lvs / bram_ask_lvs)
            if (exch_rpt_valid) begin
                if (!exch_rpt_side && (bram_bid_state[ord_sym_id] != ORD_EMPTY) && (bram_bid_oid[ord_sym_id] == exch_rpt_order_id)) begin
                    if (exch_rpt_type == RPT_FILL) begin
                        bram_cur_pos[ord_sym_id] <= clamp_s16(32'(bram_cur_pos[ord_sym_id]) + 32'(exch_rpt_fill_qty));
                        bram_bid_lvs[ord_sym_id] <= (bid_lvs_rem_w <= 17'sd0) ? 16'sd0 : 16'(bid_lvs_rem_w);
                    end
                end else if (exch_rpt_side && (bram_ask_state[ord_sym_id] != ORD_EMPTY) && (bram_ask_oid[ord_sym_id] == exch_rpt_order_id)) begin
                    if (exch_rpt_type == RPT_FILL) begin
                        bram_cur_pos[ord_sym_id] <= clamp_s16(32'(bram_cur_pos[ord_sym_id]) - 32'(exch_rpt_fill_qty));
                        bram_ask_lvs[ord_sym_id] <= (ask_lvs_rem_w <= 17'sd0) ? 16'sd0 : 16'(ask_lvs_rem_w);
                    end
                end
            end

            // 4. Fire Pre-Staged Hardware Cancel
            if (fire_bid_w) begin
                tx_hw_cxl_oid_r               <= bram_bid_oid[fire_sym_w];
                tx_hw_cxl_valid               <= 1'b1;
                tx_hw_cxl_sym                 <= fire_sym_w;
                tx_hw_cxl_side                <= 1'b0;
                tx_hw_cxl_frame               <= bram_bid_cxl[fire_sym_w];
                tx_hw_cxl_seq                 <= tcp_seq_offset + 32'd1;
                tcp_seq_offset                <= tcp_seq_offset + 32'd1;
            end else if (fire_ask_w) begin
                tx_hw_cxl_oid_r               <= bram_ask_oid[fire_sym_w];
                tx_hw_cxl_valid               <= 1'b1;
                tx_hw_cxl_sym                 <= fire_sym_w;
                tx_hw_cxl_side                <= 1'b1;
                tx_hw_cxl_frame               <= bram_ask_cxl[fire_sym_w];
                tx_hw_cxl_seq                 <= tcp_seq_offset + 32'd1;
                tcp_seq_offset                <= tcp_seq_offset + 32'd1;
            end

            // 5. Single arbitrated LUTRAM write per side
            if (st_bid_we) bram_bid_state[st_bid_waddr] <= st_bid_wdata;
            if (st_ask_we) bram_ask_state[st_ask_waddr] <= st_ask_wdata;

            // 6. Registered last-cancel OID LUTRAM writeback (decoupled from Stage 5 fire path)
            if (tx_hw_cxl_valid && !tx_hw_cxl_side) bram_last_cxl_bid[tx_hw_cxl_sym] <= tx_hw_cxl_oid_r;
            if (tx_hw_cxl_valid &&  tx_hw_cxl_side) bram_last_cxl_ask[tx_hw_cxl_sym] <= tx_hw_cxl_oid_r;
        end
    end

    logic _unused_core_ok;
    assign _unused_core_ok = &{1'b0, s3_kill_unused, s3_fill_unused, sym_cfg_opt_delta};

endmodule
