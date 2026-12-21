module gbdt_inference_v2
    import nanowire_pkg::*;
(
    input  logic               clk,
    input  logic               rst_n,

    // Out-of-Band Config / Multi-Profile Twin-Bank SRAM Write & Integrity Port
    input  logic               cfg_tree_we,
    input  logic               cfg_tree_is_v2,
    input  logic [2:0]         cfg_profile_id,
    input  logic               cfg_bank_sel,
    input  logic [3:0]         cfg_tree_idx,
    input  gbdt_tree_v2_t      cfg_tree_data,
    input  logic               cfg_bank_commit,
    input  logic [15:0]        cfg_bank_crc,
    input  logic               cfg_bank_swap,
    input  logic               hw_rollback_req,

    // From Stage 2 (12 Features + Profile Selector)
    input  logic               s2_valid,
    input  logic [2:0]         s2_profile_id,
    input  logic signed [15:0] s2_feats [12],
    input  logic signed [15:0] s2_bid_px,
    input  logic signed [15:0] s2_ask_px,
    input  logic signed [15:0] s2_mid_px,
    input  logic signed [15:0] s2_order_qty,
    input  logic               s2_kill_switch,
    input  logic [1:0]         s2_sim_fill,

    // Stage 3b Registered Output (2 cycles total)
    output logic               s3_valid,
    output logic signed [15:0] s3_ml_score,
    output logic signed [15:0] s3_bid_px,
    output logic signed [15:0] s3_ask_px,
    output logic signed [15:0] s3_mid_px,
    output logic signed [15:0] s3_order_qty,
    output logic               s3_kill_switch,
    output logic [1:0]         s3_sim_fill,
    output logic               s3_bank_epoch,
    output logic               s3_rollback_event,
    output logic               swap_rejected,
    output logic               active_bank0_out
);

    localparam int NUM_PROFILES = 8;
    localparam int NUM_TREES    = 16;

    // 8 Profiles x 2 Ping-Pong Banks x 16 Depth-3 Trees
    gbdt_tree_v2_t bank_mem   [NUM_PROFILES][2][NUM_TREES];
    logic          bank_armed [NUM_PROFILES][2];
    logic [15:0]   bank_crc   [NUM_PROFILES][2];
    logic          active_bank[NUM_PROFILES];

    assign active_bank0_out = active_bank[0];

    logic        write_allowed;
    logic [15:0] tree_xor_w;
    logic        rollback_fire;
    logic        swap_fire;
    logic [2:0]  eff_profile_eval;
    logic        eff_bank_eval;

    function automatic logic signed [15:0] eval_tree_d3_hw(
        input gbdt_tree_v2_t t,
        input logic signed [15:0] feats_in [12]
    );
        logic signed [15:0] f16 [16];
        logic n1_right, n2_right, n3_right;
        logic [2:0] leaf_idx;

        for (int k = 0; k < 12; k++) f16[k] = feats_in[k];
        for (int k = 12; k < 16; k++) f16[k] = 16'sd0;

        n1_right = (f16[t.feat0] > t.thresh0);
        if (!n1_right) begin
            n2_right = (f16[t.feat1] > t.thresh1);
            if (!n2_right) begin
                n3_right = (f16[t.feat3] > t.thresh3);
                leaf_idx = n3_right ? 3'd1 : 3'd0;
            end else begin
                n3_right = (f16[t.feat4] > t.thresh4);
                leaf_idx = n3_right ? 3'd3 : 3'd2;
            end
        end else begin
            n2_right = (f16[t.feat2] > t.thresh2);
            if (!n2_right) begin
                n3_right = (f16[t.feat5] > t.thresh5);
                leaf_idx = n3_right ? 3'd5 : 3'd4;
            end else begin
                n3_right = (f16[t.feat6] > t.thresh6);
                leaf_idx = n3_right ? 3'd7 : 3'd6;
            end
        end

        case (leaf_idx)
            3'd0: return t.leaf0;
            3'd1: return t.leaf1;
            3'd2: return t.leaf2;
            3'd3: return t.leaf3;
            3'd4: return t.leaf4;
            3'd5: return t.leaf5;
            3'd6: return t.leaf6;
            3'd7: return t.leaf7;
        endcase
    endfunction

    always_comb begin
        // Active-Bank Write-Protection Interlock per profile
        write_allowed = cfg_tree_we && ((cfg_bank_sel != active_bank[cfg_profile_id]) || !s2_valid);
        if (cfg_tree_is_v2) begin
            tree_xor_w = cfg_tree_data.thresh0 ^ cfg_tree_data.thresh1 ^ cfg_tree_data.thresh2 ^
                         cfg_tree_data.thresh3 ^ cfg_tree_data.thresh4 ^ cfg_tree_data.thresh5 ^
                         cfg_tree_data.thresh6 ^ cfg_tree_data.leaf0 ^ cfg_tree_data.leaf1 ^
                         cfg_tree_data.leaf2 ^ cfg_tree_data.leaf3 ^ cfg_tree_data.leaf4 ^
                         cfg_tree_data.leaf5 ^ cfg_tree_data.leaf6 ^ cfg_tree_data.leaf7;
        end else begin
            tree_xor_w = cfg_tree_data.thresh0 ^ cfg_tree_data.thresh1 ^ cfg_tree_data.thresh2 ^
                         cfg_tree_data.leaf0 ^ cfg_tree_data.leaf2 ^ cfg_tree_data.leaf4 ^
                         cfg_tree_data.leaf6;
        end

        rollback_fire    = hw_rollback_req && bank_armed[cfg_profile_id][~active_bank[cfg_profile_id]];
        swap_fire        = !rollback_fire && cfg_bank_swap && bank_armed[cfg_profile_id][~active_bank[cfg_profile_id]];
        eff_profile_eval = (bank_armed[s2_profile_id][active_bank[s2_profile_id]] ||
                            ((rollback_fire || swap_fire) && (s2_profile_id == cfg_profile_id)))
                           ? s2_profile_id
                           : 3'd0;
        eff_bank_eval    = ((rollback_fire || swap_fire) && (eff_profile_eval == cfg_profile_id))
                           ? ~active_bank[eff_profile_eval]
                           : active_bank[eff_profile_eval];
    end

    // Cycle 3a registers (16 parallel depth-3 tree evaluations)
    logic               s3a_valid;
    logic signed [15:0] s3a_leaf [NUM_TREES];
    logic signed [15:0] s3a_bid_px, s3a_ask_px, s3a_mid_px, s3a_order_qty;
    logic               s3a_kill_switch;
    logic [1:0]         s3a_sim_fill;
    logic               s3a_bank_epoch;
    logic               s3a_rollback_ev;

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            for (int p = 0; p < NUM_PROFILES; p++) begin
                active_bank[p]   <= 1'b0;
                bank_armed[p][0] <= 1'b0;
                bank_armed[p][1] <= 1'b0;
                bank_crc[p][0]   <= 16'h0000;
                bank_crc[p][1]   <= 16'h0000;
                for (int b = 0; b < 2; b++) begin
                    for (int t = 0; t < NUM_TREES; t++) begin
                        bank_mem[p][b][t] <= '0;
                    end
                end
            end
            swap_rejected   <= 1'b0;
            s3a_valid       <= 1'b0;
            s3a_bid_px      <= 16'sd0;
            s3a_ask_px      <= 16'sd0;
            s3a_mid_px      <= 16'sd0;
            s3a_order_qty   <= 16'sd0;
            s3a_kill_switch <= 1'b0;
            s3a_sim_fill    <= 2'd0;
            s3a_bank_epoch  <= 1'b0;
            s3a_rollback_ev <= 1'b0;
            for (int i = 0; i < NUM_TREES; i++) begin
                s3a_leaf[i] <= 16'sd0;
            end
        end else begin
            if (write_allowed) begin
                bank_mem[cfg_profile_id][cfg_bank_sel][cfg_tree_idx] <= cfg_tree_data;
                bank_armed[cfg_profile_id][cfg_bank_sel] <= 1'b0;
                if (cfg_tree_idx == 4'd0) begin
                    bank_crc[cfg_profile_id][cfg_bank_sel] <= tree_xor_w;
                end else begin
                    bank_crc[cfg_profile_id][cfg_bank_sel] <= bank_crc[cfg_profile_id][cfg_bank_sel] ^ tree_xor_w;
                end
            end else if (cfg_bank_commit && ((cfg_bank_sel != active_bank[cfg_profile_id]) || !s2_valid)) begin
                bank_armed[cfg_profile_id][cfg_bank_sel] <= (bank_crc[cfg_profile_id][cfg_bank_sel] == cfg_bank_crc);
            end

            if (rollback_fire || swap_fire) begin
                active_bank[cfg_profile_id] <= ~active_bank[cfg_profile_id];
            end
            swap_rejected <= cfg_bank_swap && !bank_armed[cfg_profile_id][~active_bank[cfg_profile_id]];

            s3a_valid       <= s2_valid;
            s3a_bid_px      <= s2_bid_px;
            s3a_ask_px      <= s2_ask_px;
            s3a_mid_px      <= s2_mid_px;
            s3a_order_qty   <= s2_order_qty;
            s3a_kill_switch <= s2_kill_switch;
            s3a_sim_fill    <= s2_sim_fill;
            s3a_bank_epoch  <= eff_bank_eval;
            s3a_rollback_ev <= rollback_fire;

            for (int i = 0; i < NUM_TREES; i++) begin
                s3a_leaf[i] <= eval_tree_d3_hw(bank_mem[eff_profile_eval][eff_bank_eval][i], s2_feats);
            end

`ifndef SYNTHESIS
            assert (!((swap_fire || rollback_fire) && !bank_armed[cfg_profile_id][~active_bank[cfg_profile_id]]))
                else $fatal(1, "SVA VIOLATION: Switched to unarmed ML bank!");
            assert (!(write_allowed && s2_valid && (cfg_bank_sel == active_bank[cfg_profile_id])))
                else $fatal(1, "SVA VIOLATION: Active ML bank overwritten during live traffic!");
`endif
        end
    end

    // Cycle 3b combinational 16-way adder tree
    logic signed [31:0] score_sum_w;
    logic signed [15:0] score_clamped_w;

    always_comb begin
        score_sum_w = 32'sd0;
        for (int i = 0; i < NUM_TREES; i++) begin
            score_sum_w = score_sum_w + 32'(s3a_leaf[i]);
        end
        score_clamped_w = clamp_s16(score_sum_w);
    end

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            s3_valid          <= 1'b0;
            s3_ml_score       <= 16'sd0;
            s3_bid_px         <= 16'sd0;
            s3_ask_px         <= 16'sd0;
            s3_mid_px         <= 16'sd0;
            s3_order_qty      <= 16'sd0;
            s3_kill_switch    <= 1'b0;
            s3_sim_fill       <= 2'd0;
            s3_bank_epoch     <= 1'b0;
            s3_rollback_event <= 1'b0;
        end else begin
            s3_valid          <= s3a_valid;
            s3_ml_score       <= score_clamped_w;
            s3_bid_px         <= s3a_bid_px;
            s3_ask_px         <= s3a_ask_px;
            s3_mid_px         <= s3a_mid_px;
            s3_order_qty      <= s3a_order_qty;
            s3_kill_switch    <= s3a_kill_switch;
            s3_sim_fill       <= s3a_sim_fill;
            s3_bank_epoch     <= s3a_bank_epoch;
            s3_rollback_event <= s3a_rollback_ev;
        end
    end

endmodule
