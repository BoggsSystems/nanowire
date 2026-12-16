module risk_gate
    import nanowire_pkg::*;
#(
    parameter bit USE_EXT_POS = 1'b0
) (
    input  logic               clk,
    input  logic               rst_n,

    // Risk & Market-Making Policy CSRs
    input  logic signed [31:0] cfg_max_notional,
    input  logic signed [15:0] cfg_max_pos,
    input  logic signed [15:0] cfg_max_collar,
    input  logic [4:0]         cfg_max_rate,
    input  logic [3:0]         cfg_skew_shift,
    input  logic signed [15:0] cfg_toxic_sell_thresh,
    input  logic signed [15:0] cfg_toxic_buy_thresh,
    input  logic [1:0]         cfg_op_mode, // 0=SHADOW_TAP, 1=RISK_FIREWALL_ONLY, 2=FULL_SHIELD

    // From Stage 3 (GBDT Inference)
    input  logic               s3_valid,
    input  logic signed [15:0] s3_ml_score,
    input  logic signed [15:0] s3_bid_px,
    input  logic signed [15:0] s3_ask_px,
    input  logic signed [15:0] s3_mid_px,
    input  logic signed [15:0] s3_order_qty,
    input  logic               s3_kill_switch,
    input  logic [1:0]         s3_sim_fill,
    input  logic               s3_bank_epoch,
    input  logic               s3_rollback_event,
    input  logic signed [15:0] ext_pos_in,

    // Stage 4 TX Egress (Two-Sided Market Making)
    output logic               tx_valid,
    output logic signed [15:0] tx_ml_score,
    output logic signed [15:0] bid_quote_px,
    output logic signed [15:0] ask_quote_px,
    output logic               bid_quote_valid,
    output logic               ask_quote_valid,
    output logic               cancel_bid,
    output logic               cancel_ask,
    output logic [4:0]         risk_reject_mask,
    output logic signed [15:0] cur_pos_out,
    output logic               tx_bank_epoch,
    output logic               tx_rollback_event,
    output logic               tx_laser_en,
    output logic               shadow_cancel_bid,
    output logic               shadow_cancel_ask
);

    logic signed [15:0] cur_pos;
    logic signed [15:0] eff_pos_w;
    logic [15:0]        rate_shift_reg;

    logic signed [15:0] inv_skew_w;
    logic signed [15:0] q_bid_raw_w, q_ask_w, q_bid_w;
    logic               toxic_sell_w, toxic_buy_w;

    logic signed [31:0] bid_notional_w, ask_notional_w;
    logic               bid_pos_exceed_w, ask_pos_exceed_w;
    logic               bid_collar_exceed_w, ask_collar_exceed_w;
    logic [4:0]         rate_count_w;
    logic [4:0]         mask_w;
    logic               bid_hard_block_w, ask_hard_block_w;
    logic               bid_ok_w, ask_ok_w;
    logic               cxl_bid_w, cxl_ask_w;
    logic               laser_en_w;
    logic               live_bid_ok_w, live_ask_ok_w;
    logic               live_cxl_bid_w, live_cxl_ask_w;
    logic signed [15:0] next_pos_w;

    always_comb begin
        eff_pos_w   = USE_EXT_POS ? ext_pos_in : cur_pos;
        inv_skew_w  = 16'(32'(eff_pos_w) >>> cfg_skew_shift);
        q_bid_raw_w = clamp_s16(32'(s3_bid_px) - 32'(inv_skew_w));
        q_ask_w     = clamp_s16(32'(s3_ask_px) - 32'(inv_skew_w));
        q_bid_w     = (q_bid_raw_w >= q_ask_w) ? clamp_s16(32'(q_ask_w) - 32'sd1) : q_bid_raw_w;

        toxic_sell_w = (s3_ml_score <= cfg_toxic_sell_thresh);
        toxic_buy_w  = (s3_ml_score >= cfg_toxic_buy_thresh);

        bid_notional_w      = 32'(q_bid_w) * 32'(s3_order_qty);
        ask_notional_w      = 32'(q_ask_w) * 32'(s3_order_qty);
        bid_pos_exceed_w    = (abs_s32(32'(eff_pos_w) + 32'(s3_order_qty)) > 32'(cfg_max_pos));
        ask_pos_exceed_w    = (abs_s32(32'(eff_pos_w) - 32'(s3_order_qty)) > 32'(cfg_max_pos));
        bid_collar_exceed_w = (abs_s32(32'(q_bid_w) - 32'(s3_mid_px)) > 32'(cfg_max_collar));
        ask_collar_exceed_w = (abs_s32(32'(q_ask_w) - 32'(s3_mid_px)) > 32'(cfg_max_collar));

        rate_count_w = 5'd0;
        for (int i = 0; i < 16; i++) begin
            rate_count_w = rate_count_w + {4'd0, rate_shift_reg[i]};
        end

        mask_w[0] = s3_kill_switch;
        mask_w[1] = (bid_notional_w > cfg_max_notional) || (ask_notional_w > cfg_max_notional);
        mask_w[2] = bid_pos_exceed_w || ask_pos_exceed_w;
        mask_w[3] = bid_collar_exceed_w || ask_collar_exceed_w;
        mask_w[4] = (rate_count_w >= cfg_max_rate);

        bid_hard_block_w = s3_kill_switch || (bid_notional_w > cfg_max_notional) || bid_pos_exceed_w || bid_collar_exceed_w || (rate_count_w >= cfg_max_rate);
        ask_hard_block_w = s3_kill_switch || (ask_notional_w > cfg_max_notional) || ask_pos_exceed_w || ask_collar_exceed_w || (rate_count_w >= cfg_max_rate);

        bid_ok_w  = s3_valid && !toxic_sell_w && !bid_hard_block_w;
        ask_ok_w  = s3_valid && !toxic_buy_w  && !ask_hard_block_w;
        cxl_bid_w = s3_valid && (toxic_sell_w || s3_kill_switch);
        cxl_ask_w = s3_valid && (toxic_buy_w  || s3_kill_switch);

        // Operating Mode Gate: SHADOW_TAP (0) physically disables live TX laser
        laser_en_w = (cfg_op_mode != 2'd0);
        if (cfg_op_mode == 2'd0) begin
            live_bid_ok_w  = 1'b0;
            live_ask_ok_w  = 1'b0;
            live_cxl_bid_w = 1'b0;
            live_cxl_ask_w = 1'b0;
        end else if (cfg_op_mode == 2'd1) begin
            // RISK_FIREWALL_ONLY: hard risk limits & kill-switch enforced; AI cancels shadow-only
            live_bid_ok_w  = s3_valid && !bid_hard_block_w;
            live_ask_ok_w  = s3_valid && !ask_hard_block_w;
            live_cxl_bid_w = s3_valid && s3_kill_switch;
            live_cxl_ask_w = s3_valid && s3_kill_switch;
        end else begin
            // FULL_SHIELD (2): full autonomous anti-sniping reflex armed
            live_bid_ok_w  = bid_ok_w;
            live_ask_ok_w  = ask_ok_w;
            live_cxl_bid_w = cxl_bid_w;
            live_cxl_ask_w = cxl_ask_w;
        end

        if (s3_sim_fill == 2'd1 && bid_ok_w) begin
            next_pos_w = clamp_s16(32'(cur_pos) + 32'(s3_order_qty));
        end else if (s3_sim_fill == 2'd2 && ask_ok_w) begin
            next_pos_w = clamp_s16(32'(cur_pos) - 32'(s3_order_qty));
        end else begin
            next_pos_w = cur_pos;
        end
    end

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            cur_pos           <= 16'sd0;
            rate_shift_reg    <= 16'b0;
            tx_valid          <= 1'b0;
            tx_ml_score       <= 16'sd0;
            bid_quote_px      <= 16'sd0;
            ask_quote_px      <= 16'sd0;
            bid_quote_valid   <= 1'b0;
            ask_quote_valid   <= 1'b0;
            cancel_bid        <= 1'b0;
            cancel_ask        <= 1'b0;
            risk_reject_mask  <= 5'b0;
            cur_pos_out       <= 16'sd0;
            tx_bank_epoch     <= 1'b0;
            tx_rollback_event <= 1'b0;
            tx_laser_en       <= 1'b0;
            shadow_cancel_bid <= 1'b0;
            shadow_cancel_ask <= 1'b0;
        end else begin
            tx_valid          <= s3_valid;
            tx_ml_score       <= s3_ml_score;
            bid_quote_px      <= q_bid_w;
            ask_quote_px      <= q_ask_w;
            bid_quote_valid   <= live_bid_ok_w;
            ask_quote_valid   <= live_ask_ok_w;
            cancel_bid        <= live_cxl_bid_w;
            cancel_ask        <= live_cxl_ask_w;
            risk_reject_mask  <= mask_w;
            cur_pos_out       <= USE_EXT_POS ? eff_pos_w : next_pos_w;
            tx_bank_epoch     <= s3_bank_epoch;
            tx_rollback_event <= s3_rollback_event;
            tx_laser_en       <= laser_en_w;
            shadow_cancel_bid <= cxl_bid_w;
            shadow_cancel_ask <= cxl_ask_w;

            if (s3_valid) begin
                cur_pos        <= next_pos_w;
                rate_shift_reg <= {rate_shift_reg[14:0], (bid_ok_w || ask_ok_w)};
            end

            // Inline Formal / SVA Safety Invariants
`ifndef SYNTHESIS
            assert (!((cfg_op_mode == 2'd0) && (laser_en_w || live_bid_ok_w || live_ask_ok_w || live_cxl_bid_w || live_cxl_ask_w)))
                else $fatal(1, "SVA VIOLATION: Live TX enabled in SHADOW_TAP mode!");
            assert (!(s3_valid && s3_kill_switch && (live_bid_ok_w || live_ask_ok_w)))
                else $fatal(1, "SVA VIOLATION: Quote emitted while kill_switch asserted!");
            assert (!(s3_valid && s3_kill_switch && laser_en_w && !(live_cxl_bid_w && live_cxl_ask_w)))
                else $fatal(1, "SVA VIOLATION: Kill switch failed to cancel both sides!");
            assert (!(live_bid_ok_w && ((bid_notional_w > cfg_max_notional) || bid_pos_exceed_w)))
                else $fatal(1, "SVA VIOLATION: Bid quote violated hard risk limit!");
            assert (!(live_ask_ok_w && ((ask_notional_w > cfg_max_notional) || ask_pos_exceed_w)))
                else $fatal(1, "SVA VIOLATION: Ask quote violated hard risk limit!");
`endif
        end
    end

endmodule
