module risk_gate
    import nanowire_pkg::*;
(
    input  logic               clk,
    input  logic               rst_n,

    // Risk Policy CSRs
    input  logic signed [31:0] cfg_max_notional,
    input  logic signed [15:0] cfg_max_pos,
    input  logic signed [15:0] cfg_max_collar,
    input  logic [4:0]         cfg_max_rate,

    // From Stage 3 (GBDT Inference)
    input  logic               s3_valid,
    input  logic signed [15:0] s3_ml_score,
    input  action_e            s3_action,
    input  logic               s3_side,
    input  logic signed [15:0] s3_price,
    input  logic signed [15:0] s3_qty,
    input  logic signed [15:0] s3_mid_px,
    input  logic               s3_kill_switch,

    // Stage 4 TX Egress
    output logic               tx_valid,
    output logic               tx_order_valid,
    output logic               tx_cancel_valid,
    output action_e            tx_action,
    output logic               tx_side,
    output logic signed [15:0] tx_price,
    output logic signed [15:0] tx_qty,
    output logic signed [15:0] tx_ml_score,
    output logic [4:0]         risk_reject_mask
);

    logic signed [15:0] cur_pos;
    logic [15:0]        rate_shift_reg;

    logic               is_order_act;
    logic               is_cancel_act;
    logic signed [31:0] notional_w;
    logic signed [31:0] signed_qty_w;
    logic signed [31:0] next_pos_w;
    logic signed [31:0] collar_diff_w;
    logic [4:0]         rate_count_w;
    logic [4:0]         mask_w;
    logic               order_ok_w;
    logic               cancel_ok_w;

    always_comb begin
        is_order_act  = (s3_action == ACT_QUOTE) || (s3_action == ACT_FIRE_IOC);
        is_cancel_act = (s3_action == ACT_CANCEL_TOXIC);

        notional_w    = 32'(s3_price) * 32'(s3_qty);
        signed_qty_w  = (s3_side == 1'b0) ? 32'(s3_qty) : -32'(s3_qty);
        next_pos_w    = 32'(cur_pos) + signed_qty_w;
        collar_diff_w = abs_s32(32'(s3_price) - 32'(s3_mid_px));

        rate_count_w = 5'd0;
        for (int i = 0; i < 16; i++) begin
            rate_count_w = rate_count_w + {4'd0, rate_shift_reg[i]};
        end

        mask_w[0] = s3_kill_switch;
        mask_w[1] = is_order_act && (notional_w > cfg_max_notional);
        mask_w[2] = is_order_act && (abs_s32(next_pos_w) > 32'(cfg_max_pos));
        mask_w[3] = is_order_act && (collar_diff_w > 32'(cfg_max_collar));
        mask_w[4] = is_order_act && (rate_count_w >= cfg_max_rate);

        order_ok_w  = s3_valid && is_order_act && (mask_w == 5'b0);
        cancel_ok_w = s3_valid && (is_cancel_act || s3_kill_switch);
    end

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            cur_pos          <= 16'sd0;
            rate_shift_reg   <= 16'b0;
            tx_valid         <= 1'b0;
            tx_order_valid   <= 1'b0;
            tx_cancel_valid  <= 1'b0;
            tx_action        <= ACT_NONE;
            tx_side          <= 1'b0;
            tx_price         <= 16'sd0;
            tx_qty           <= 16'sd0;
            tx_ml_score      <= 16'sd0;
            risk_reject_mask <= 5'b0;
        end else begin
            tx_valid         <= s3_valid;
            tx_order_valid   <= order_ok_w;
            tx_cancel_valid  <= cancel_ok_w;
            tx_action        <= s3_action;
            tx_side          <= s3_side;
            tx_price         <= s3_price;
            tx_qty           <= s3_qty;
            tx_ml_score      <= s3_ml_score;
            risk_reject_mask <= mask_w;

            if (s3_valid) begin
                if (order_ok_w && (s3_action == ACT_FIRE_IOC)) begin
                    cur_pos <= clamp_s16(next_pos_w);
                end
                rate_shift_reg <= {rate_shift_reg[14:0], order_ok_w};
            end

            // Inline Formal / SVA Safety Invariants
            assert (!(s3_valid && s3_kill_switch && order_ok_w))
                else $fatal(1, "SVA VIOLATION: Order approved while kill_switch asserted!");
            assert (!(order_ok_w && (mask_w != 5'b0)))
                else $fatal(1, "SVA VIOLATION: Order approved with non-zero risk_reject_mask!");
            assert (!(order_ok_w && (notional_w > cfg_max_notional)))
                else $fatal(1, "SVA VIOLATION: Order approved exceeding max_notional!");
        end
    end

endmodule
