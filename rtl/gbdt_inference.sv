module gbdt_inference
    import nanowire_pkg::*;
(
    input  logic               clk,
    input  logic               rst_n,

    // Out-of-Band Config / Ping-Pong SRAM Write Port
    input  logic               cfg_tree_we,
    input  logic               cfg_bank_sel,
    input  logic [1:0]         cfg_tree_idx,
    input  gbdt_tree_t         cfg_tree_data,
    input  logic               cfg_bank_swap,
    input  logic signed [15:0] cfg_cancel_thresh,
    input  logic signed [15:0] cfg_fire_thresh,

    // From Stage 2 (Features)
    input  logic               s2_valid,
    input  logic signed [15:0] s2_f0_spread,
    input  logic signed [15:0] s2_f1_imbalance,
    input  logic signed [15:0] s2_f2_ofi,
    input  logic signed [15:0] s2_f3_vol,
    input  logic signed [15:0] s2_bid_px,
    input  logic signed [15:0] s2_ask_px,
    input  logic signed [15:0] s2_mid_px,
    input  logic signed [15:0] s2_order_qty,
    input  logic               s2_kill_switch,

    // Stage 3b Registered Output (2 cycles total)
    output logic               s3_valid,
    output logic signed [15:0] s3_ml_score,
    output action_e            s3_action,
    output logic               s3_side,
    output logic signed [15:0] s3_price,
    output logic signed [15:0] s3_qty,
    output logic signed [15:0] s3_mid_px,
    output logic               s3_kill_switch
);

    // Dual-bank Ping-Pong SRAM: 2 banks x 4 depth-2 trees
    gbdt_tree_t bank_mem [2][4];
    logic       active_bank;
    logic       eff_bank;

    function automatic logic signed [15:0] eval_tree_hw(
        input gbdt_tree_t t,
        input logic signed [15:0] f0,
        input logic signed [15:0] f1,
        input logic signed [15:0] f2,
        input logic signed [15:0] f3
    );
        logic signed [15:0] feats [4];
        logic [1:0] leaf_idx;
        feats[0] = f0;
        feats[1] = f1;
        feats[2] = f2;
        feats[3] = f3;

        if (feats[t.root_feat] <= t.root_thresh) begin
            leaf_idx = (feats[t.left_feat] <= t.left_thresh) ? 2'd0 : 2'd1;
        end else begin
            leaf_idx = (feats[t.right_feat] <= t.right_thresh) ? 2'd2 : 2'd3;
        end

        case (leaf_idx)
            2'd0: return t.leaf0;
            2'd1: return t.leaf1;
            2'd2: return t.leaf2;
            2'd3: return t.leaf3;
        endcase
    endfunction

    assign eff_bank = cfg_bank_swap ? ~active_bank : active_bank;

    // Cycle 3a registers (parallel tree evaluation)
    logic               s3a_valid;
    logic signed [15:0] s3a_leaf [4];
    logic signed [15:0] s3a_f1_imb;
    logic signed [15:0] s3a_bid_px;
    logic signed [15:0] s3a_ask_px;
    logic signed [15:0] s3a_mid_px;
    logic signed [15:0] s3a_order_qty;
    logic               s3a_kill_switch;

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            active_bank     <= 1'b0;
            s3a_valid       <= 1'b0;
            s3a_f1_imb      <= 16'sd0;
            s3a_bid_px      <= 16'sd0;
            s3a_ask_px      <= 16'sd0;
            s3a_mid_px      <= 16'sd0;
            s3a_order_qty   <= 16'sd0;
            s3a_kill_switch <= 1'b0;
            for (int i = 0; i < 4; i++) begin
                s3a_leaf[i] <= 16'sd0;
            end
        end else begin
            if (cfg_tree_we) begin
                bank_mem[cfg_bank_sel][cfg_tree_idx] <= cfg_tree_data;
            end
            if (cfg_bank_swap) begin
                active_bank <= ~active_bank;
            end

            s3a_valid       <= s2_valid;
            s3a_f1_imb      <= s2_f1_imbalance;
            s3a_bid_px      <= s2_bid_px;
            s3a_ask_px      <= s2_ask_px;
            s3a_mid_px      <= s2_mid_px;
            s3a_order_qty   <= s2_order_qty;
            s3a_kill_switch <= s2_kill_switch;

            for (int i = 0; i < 4; i++) begin
                s3a_leaf[i] <= eval_tree_hw(
                    bank_mem[eff_bank][i],
                    s2_f0_spread,
                    s2_f1_imbalance,
                    s2_f2_ofi,
                    s2_f3_vol
                );
            end
        end
    end

    // Cycle 3b combinational adder tree & action decode
    logic signed [31:0] score_sum_w;
    logic signed [15:0] score_clamped_w;
    action_e            act_w;
    logic               side_w;
    logic signed [15:0] price_w;
    logic signed [15:0] qty_w;

    always_comb begin
        score_sum_w = 32'(s3a_leaf[0]) + 32'(s3a_leaf[1]) + 32'(s3a_leaf[2]) + 32'(s3a_leaf[3]);
        score_clamped_w = clamp_s16(score_sum_w);

        if (score_clamped_w <= cfg_cancel_thresh) begin
            act_w   = ACT_CANCEL_TOXIC;
            side_w  = 1'b0;
            price_w = s3a_mid_px;
            qty_w   = 16'sd0;
        end else if (score_clamped_w >= cfg_fire_thresh) begin
            act_w   = ACT_FIRE_IOC;
            side_w  = (s3a_f1_imb >= 16'sd0) ? 1'b0 : 1'b1;
            price_w = (side_w == 1'b0) ? s3a_ask_px : s3a_bid_px;
            qty_w   = s3a_order_qty;
        end else begin
            act_w   = ACT_QUOTE;
            side_w  = 1'b0;
            price_w = s3a_bid_px;
            qty_w   = s3a_order_qty;
        end
    end

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            s3_valid       <= 1'b0;
            s3_ml_score    <= 16'sd0;
            s3_action      <= ACT_NONE;
            s3_side        <= 1'b0;
            s3_price       <= 16'sd0;
            s3_qty         <= 16'sd0;
            s3_mid_px      <= 16'sd0;
            s3_kill_switch <= 1'b0;
        end else begin
            s3_valid       <= s3a_valid;
            s3_ml_score    <= score_clamped_w;
            s3_action      <= act_w;
            s3_side        <= side_w;
            s3_price       <= price_w;
            s3_qty         <= qty_w;
            s3_mid_px      <= s3a_mid_px;
            s3_kill_switch <= s3a_kill_switch;
        end
    end

endmodule
