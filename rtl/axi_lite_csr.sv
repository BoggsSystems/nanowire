module axi_lite_csr
    import nanowire_pkg::*;
(
    // AXI4-Lite Management Clock Domain
    input  logic               s_axi_aclk,
    input  logic               s_axi_aresetn,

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

    // Data-Plane Clock Domain
    input  logic               clk,
    input  logic               rst_n,

    // Synchronized Control & Risk Config Outputs (clk domain)
    output logic [1:0]         cfg_op_mode,
    output logic               cfg_kill_switch,
    output logic               cfg_fail_open_en,
    output logic               cfg_watchdog_en,
    output logic               watchdog_kick_pulse,
    output logic [31:0]        cfg_wdog_limit,

    output logic signed [31:0] cfg_max_notional,
    output logic signed [15:0] cfg_max_pos,
    output logic signed [15:0] cfg_max_collar,
    output logic [4:0]         cfg_max_rate,
    output logic [3:0]         cfg_skew_shift,
    output logic signed [15:0] cfg_toxic_sell_thresh,
    output logic signed [15:0] cfg_toxic_buy_thresh,

    // Synchronized GBDT Twin-Bank Config & Commands (clk domain)
    output logic               cfg_tree_we,
    output logic               cfg_tree_is_v2,
    output logic [2:0]         cfg_profile_id,
    output logic               cfg_bank_sel,
    output logic [1:0]         cfg_tree_idx,
    output logic [3:0]         cfg_tree_idx_v2,
    output gbdt_tree_t         cfg_tree_data,
    output gbdt_tree_v2_t      cfg_tree_v2_data,
    output logic               cfg_bank_commit,
    output logic [15:0]        cfg_bank_crc,
    output logic               cfg_bank_swap,
    output logic               hw_rollback_req,

    // Synchronized 1,024-Symbol Provisioning Outputs (clk domain)
    output logic               cfg_sym_we,
    output logic [9:0]         cfg_sym_slot,
    output logic [31:0]        cfg_sym_sec_id,
    output logic               cfg_sym_enabled,
    output logic               cfg_sym_kill,
    output logic [1:0]         cfg_sym_mode,
    output logic [3:0]         cfg_sym_skew_shift,
    output logic [15:0]        cfg_sym_max_pos,
    output logic [5:0]         cfg_sym_group_id,
    output logic [1:0]         cfg_sym_opt_role,
    output logic [7:0]         cfg_sym_opt_delta,

    // Manual Options Mass-Cancel Trigger (clk domain)
    output logic               cfg_mass_cxl_req,
    output logic [5:0]         cfg_mass_cxl_group,
    output logic [1:0]         cfg_mass_cxl_mask,
    output logic [7:0]         cfg_mass_cxl_min_delta,

    // Master Feature Gate & Sentinel Pre-Trade Risk Firewall (clk domain)
    output logic [31:0]        cfg_feature_mask,
    output logic               cfg_acct_we,
    output logic [9:0]         cfg_acct_id,
    output logic               cfg_acct_enabled,
    output logic               cfg_acct_kill,
    output logic [15:0]        cfg_acct_max_qty,
    output logic [15:0]        cfg_acct_max_collar,
    output logic [15:0]        cfg_acct_max_rate,
    output logic [31:0]        cfg_acct_max_notional,

    // Quoter Options Engine Provisioning (clk domain)
    output logic               cfg_q_we,
    output logic [9:0]         cfg_q_slot,
    output logic               cfg_q_enabled,
    output logic               cfg_q_is_put,
    output logic signed [15:0] cfg_q_delta_q8,
    output logic signed [15:0] cfg_q_gamma_q8,
    output logic signed [15:0] cfg_q_ref_spot,
    output logic signed [15:0] cfg_q_ref_theo,
    output logic [15:0]        cfg_q_half_spread,
    output logic [15:0]        cfg_q_qty,

    // Hedger Auto-Delta Engine Provisioning (clk domain)
    output logic               cfg_h_we,
    output logic [5:0]         cfg_h_group,
    output logic               cfg_h_enabled,
    output logic [9:0]         cfg_h_sym,
    output logic [15:0]        cfg_h_thresh_q8,
    output logic [15:0]        cfg_h_max_qty,

    // Live Hardware Status & Telemetry Inputs (clk domain)
    input  logic               st_tx_laser_en,
    input  logic               st_bypass_relay_en,
    input  logic               st_active_bank,
    input  logic               st_ptp_locked,
    input  logic               st_watchdog_expired,
    input  logic               st_swap_rejected,
    input  logic [1:0]         st_effective_op_mode,
    input  logic [31:0]        cnt_ticks,
    input  logic [31:0]        cnt_hw_cancels,
    input  logic [31:0]        cnt_shadow_cancels,
    input  logic [31:0]        cnt_races_absorbed,
    input  logic [31:0]        cnt_mass_cancels,
    input  logic [31:0]        cnt_sentinel_vetos,
    input  logic [31:0]        cnt_quotes_emitted,
    input  logic [31:0]        cnt_hedges_emitted,
    input  logic [63:0]        last_ptp_ts_ns
);

    // -------------------------------------------------------------------------
    // AXI4-Lite Write & Read FSM (s_axi_aclk domain)
    // -------------------------------------------------------------------------
    logic        aw_latched, w_latched;
    logic [11:0] aw_addr_r;
    logic [31:0] w_data_r;

    // CSR Storage (s_axi_aclk domain)
    logic [1:0]         r_op_mode;
    logic               r_kill_switch;
    logic               r_fail_open_en;
    logic               r_watchdog_en;
    logic [31:0]        r_wdog_limit;
    logic signed [31:0] r_max_notional;
    logic signed [15:0] r_max_pos;
    logic signed [15:0] r_max_collar;
    logic [4:0]         r_max_rate;
    logic [3:0]         r_skew_shift;
    logic signed [15:0] r_toxic_sell_thresh;
    logic signed [15:0] r_toxic_buy_thresh;

    logic               r_bank_sel;
    logic [15:0]        r_bank_crc;
    logic [1:0]         r_tree_idx;
    logic [2:0]         r_root_feat, r_left_feat, r_right_feat;
    logic signed [15:0] r_root_thresh, r_left_thresh, r_right_thresh;
    logic signed [15:0] r_leaf0, r_leaf1, r_leaf2, r_leaf3;

    // Toggle-CDC sources (s_axi_aclk domain)
    logic tog_wdog_kick;
    logic tog_bank_commit;
    logic tog_bank_swap;
    logic tog_hw_rollback;
    logic tog_tree_we;
    logic tog_sym_we;
    logic tog_mass_cxl;

    logic [9:0]  r_sym_slot;
    logic        r_sym_enabled, r_sym_kill;
    logic [1:0]  r_sym_mode;
    logic [3:0]  r_sym_skew_shift;
    logic [15:0] r_sym_max_pos;
    logic [31:0] r_sym_sec_id;
    logic [5:0]  r_sym_group_id;
    logic [1:0]  r_sym_opt_role;
    logic [7:0]  r_sym_opt_delta;
    logic [5:0]  r_mass_cxl_group;
    logic [1:0]  r_mass_cxl_mask;
    logic [7:0]  r_mass_cxl_min_delta;

    logic [31:0] r_feature_mask;
    logic        tog_acct_we;
    logic [9:0]  r_acct_id;
    logic        r_acct_enabled, r_acct_kill;
    logic [15:0] r_acct_max_qty, r_acct_max_collar, r_acct_max_rate;
    logic [31:0] r_acct_max_notional;

    logic               tog_q_we;
    logic [9:0]         r_q_slot;
    logic               r_q_enabled, r_q_is_put;
    logic signed [15:0] r_q_delta_q8, r_q_gamma_q8;
    logic signed [15:0] r_q_ref_spot, r_q_ref_theo;
    logic [15:0]        r_q_half_spread, r_q_qty;

    logic        tog_h_we;
    logic [5:0]  r_h_group;
    logic        r_h_enabled;
    logic [9:0]  r_h_sym;
    logic [15:0] r_h_thresh_q8, r_h_max_qty;

    // v2 Multi-Profile Depth-3 GBDT Config Registers
    logic [2:0]         r_profile_id;
    logic [3:0]         r_tree_idx_v2;
    logic               r_tree_is_v2;
    logic [3:0]         r_v2_feat  [7];
    logic signed [15:0] r_v2_thresh[7];
    logic signed [15:0] r_v2_leaf  [8];

    // 2-FF Readback Sync (clk -> s_axi_aclk)
    logic [7:0]  st_vec_m1, st_vec_m2;
    logic [31:0] cnt_ticks_m1, cnt_ticks_m2;
    logic [31:0] cnt_hw_cxl_m1, cnt_hw_cxl_m2;
    logic [31:0] cnt_sh_cxl_m1, cnt_sh_cxl_m2;
    logic [31:0] cnt_races_m1, cnt_races_m2;
    logic [31:0] cnt_mass_m1, cnt_mass_m2;
    logic [31:0] cnt_vetos_m1, cnt_vetos_m2;
    logic [31:0] cnt_quotes_m1, cnt_quotes_m2;
    logic [31:0] cnt_hedges_m1, cnt_hedges_m2;
    logic [63:0] ptp_ts_m1, ptp_ts_m2;

    always_ff @(posedge s_axi_aclk) begin
        if (!s_axi_aresetn) begin
            st_vec_m1     <= 8'd0; st_vec_m2     <= 8'd0;
            cnt_ticks_m1  <= 32'd0; cnt_ticks_m2  <= 32'd0;
            cnt_hw_cxl_m1 <= 32'd0; cnt_hw_cxl_m2 <= 32'd0;
            cnt_sh_cxl_m1 <= 32'd0; cnt_sh_cxl_m2 <= 32'd0;
            cnt_races_m1  <= 32'd0; cnt_races_m2  <= 32'd0;
            cnt_mass_m1   <= 32'd0; cnt_mass_m2   <= 32'd0;
            cnt_vetos_m1  <= 32'd0; cnt_vetos_m2  <= 32'd0;
            cnt_quotes_m1 <= 32'd0; cnt_quotes_m2 <= 32'd0;
            cnt_hedges_m1 <= 32'd0; cnt_hedges_m2 <= 32'd0;
            ptp_ts_m1     <= 64'd0; ptp_ts_m2     <= 64'd0;
        end else begin
            st_vec_m1     <= {st_effective_op_mode, st_swap_rejected, st_watchdog_expired,
                              st_ptp_locked, st_active_bank, st_bypass_relay_en, st_tx_laser_en};
            st_vec_m2     <= st_vec_m1;
            cnt_ticks_m1  <= cnt_ticks;          cnt_ticks_m2  <= cnt_ticks_m1;
            cnt_hw_cxl_m1 <= cnt_hw_cancels;     cnt_hw_cxl_m2 <= cnt_hw_cxl_m1;
            cnt_sh_cxl_m1 <= cnt_shadow_cancels; cnt_sh_cxl_m2 <= cnt_sh_cxl_m1;
            cnt_races_m1  <= cnt_races_absorbed; cnt_races_m2  <= cnt_races_m1;
            cnt_mass_m1   <= cnt_mass_cancels;   cnt_mass_m2   <= cnt_mass_m1;
            cnt_vetos_m1  <= cnt_sentinel_vetos; cnt_vetos_m2  <= cnt_vetos_m1;
            cnt_quotes_m1 <= cnt_quotes_emitted; cnt_quotes_m2 <= cnt_quotes_m1;
            cnt_hedges_m1 <= cnt_hedges_emitted; cnt_hedges_m2 <= cnt_hedges_m1;
            ptp_ts_m1     <= last_ptp_ts_ns;     ptp_ts_m2     <= ptp_ts_m1;
        end
    end

    assign s_axi_awready = !aw_latched && !s_axi_bvalid;
    assign s_axi_wready  = !w_latched && !s_axi_bvalid;
    assign s_axi_bresp   = 2'b00;
    assign s_axi_arready = !s_axi_rvalid;
    assign s_axi_rresp   = 2'b00;

    wire wr_fire_w = (aw_latched || s_axi_awvalid) && (w_latched || s_axi_wvalid) && !s_axi_bvalid;
    wire [11:0] wr_addr_w = aw_latched ? aw_addr_r : s_axi_awaddr;
    wire [31:0] wr_data_w = w_latched  ? w_data_r  : s_axi_wdata;

    // Unused byte-lane signals for 32-bit aligned CSRs
    logic _unused_ok;
    assign _unused_ok = &{1'b0, s_axi_awaddr[1:0], s_axi_araddr[1:0], s_axi_wstrb, wr_addr_w[1:0]};

    always_ff @(posedge s_axi_aclk) begin
        if (!s_axi_aresetn) begin
            aw_latched          <= 1'b0;
            w_latched           <= 1'b0;
            aw_addr_r           <= 12'd0;
            w_data_r            <= 32'd0;
            s_axi_bvalid        <= 1'b0;
            s_axi_rvalid        <= 1'b0;
            s_axi_rdata         <= 32'd0;

            r_op_mode           <= 2'd0; // SHADOW_TAP default
            r_kill_switch       <= 1'b0;
            r_fail_open_en      <= 1'b1;
            r_watchdog_en       <= 1'b1;
            r_wdog_limit        <= 32'd1000;
            r_max_notional      <= 32'sd50000000;
            r_max_pos           <= 16'sd50;
            r_max_collar        <= 16'sd200;
            r_max_rate          <= 5'd12;
            r_skew_shift        <= 4'd2;
            r_toxic_sell_thresh <= -16'sd80;
            r_toxic_buy_thresh  <= 16'sd80;

            r_bank_sel          <= 1'b0;
            r_bank_crc          <= 16'd0;
            r_tree_idx          <= 2'd0;
            r_profile_id        <= 3'd0;
            r_tree_idx_v2       <= 4'd0;
            r_tree_is_v2        <= 1'b0;
            for (int k = 0; k < 7; k++) begin
                r_v2_feat[k]   <= 4'd0;
                r_v2_thresh[k] <= 16'sd0;
            end
            for (int k = 0; k < 8; k++) begin
                r_v2_leaf[k]   <= 16'sd0;
            end
            r_root_feat         <= 3'd0;
            r_left_feat         <= 3'd0;
            r_right_feat        <= 3'd0;
            r_root_thresh       <= 16'sd0;
            r_left_thresh       <= 16'sd0;
            r_right_thresh      <= 16'sd0;
            r_leaf0             <= 16'sd0;
            r_leaf1             <= 16'sd0;
            r_leaf2             <= 16'sd0;
            r_leaf3             <= 16'sd0;

            tog_wdog_kick       <= 1'b0;
            tog_bank_commit     <= 1'b0;
            tog_bank_swap       <= 1'b0;
            tog_hw_rollback     <= 1'b0;
            tog_tree_we         <= 1'b0;
            tog_sym_we          <= 1'b0;
            tog_mass_cxl        <= 1'b0;
            r_sym_slot          <= 10'd0;
            r_sym_enabled       <= 1'b1;
            r_sym_kill          <= 1'b0;
            r_sym_mode          <= 2'd2;
            r_sym_skew_shift    <= 4'd0;
            r_sym_max_pos       <= 16'd0;
            r_sym_sec_id        <= 32'd0;
            r_sym_group_id      <= 6'd0;
            r_sym_opt_role      <= 2'd0;
            r_sym_opt_delta     <= 8'd0;
            r_mass_cxl_group    <= 6'd0;
            r_mass_cxl_mask     <= 2'd0;
            r_mass_cxl_min_delta <= 8'd0;
            r_feature_mask      <= 32'h0000_0001; // SHIELD_EN=1, SENTINEL_EN=0, QUOTER_EN=0
            tog_acct_we         <= 1'b0;
            r_acct_id           <= 10'd0;
            r_acct_enabled      <= 1'b0;
            r_acct_kill         <= 1'b0;
            r_acct_max_qty      <= 16'd0;
            r_acct_max_collar   <= 16'd0;
            r_acct_max_rate     <= 16'd0;
            r_acct_max_notional <= 32'd0;
            tog_q_we            <= 1'b0;
            r_q_slot            <= 10'd0;
            r_q_enabled         <= 1'b0;
            r_q_is_put          <= 1'b0;
            r_q_delta_q8        <= 16'sd0;
            r_q_gamma_q8        <= 16'sd0;
            r_q_ref_spot        <= 16'sd0;
            r_q_ref_theo        <= 16'sd0;
            r_q_half_spread     <= 16'd0;
            r_q_qty             <= 16'd0;
            tog_h_we            <= 1'b0;
            r_h_group           <= 6'd0;
            r_h_enabled         <= 1'b0;
            r_h_sym             <= 10'd0;
            r_h_thresh_q8       <= 16'd0;
            r_h_max_qty         <= 16'd0;
        end else begin
            // Write channel latching
            if (s_axi_awvalid && s_axi_awready && !wr_fire_w) begin
                aw_latched <= 1'b1;
                aw_addr_r  <= s_axi_awaddr;
            end
            if (s_axi_wvalid && s_axi_wready && !wr_fire_w) begin
                w_latched <= 1'b1;
                w_data_r  <= s_axi_wdata;
            end
            if (s_axi_bvalid && s_axi_bready) begin
                s_axi_bvalid <= 1'b0;
            end

            if (wr_fire_w) begin
                aw_latched   <= 1'b0;
                w_latched    <= 1'b0;
                s_axi_bvalid <= 1'b1;
                case (wr_addr_w[11:2])
                    10'h000: begin // 0x0000 REG_CTRL
                        r_op_mode      <= wr_data_w[1:0];
                        r_kill_switch  <= wr_data_w[2];
                        r_fail_open_en <= wr_data_w[3];
                        if (wr_data_w[4]) begin
                            tog_wdog_kick <= ~tog_wdog_kick;
                        end
                        r_watchdog_en  <= wr_data_w[5];
                    end
                    10'h002: r_max_notional <= signed'(wr_data_w); // 0x0008
                    10'h003: begin // 0x000C REG_MAX_POS_COLLAR
                        r_max_pos    <= signed'(wr_data_w[15:0]);
                        r_max_collar <= signed'(wr_data_w[31:16]);
                    end
                    10'h004: begin // 0x0010 REG_RATE_SKEW
                        r_max_rate   <= wr_data_w[4:0];
                        r_skew_shift <= wr_data_w[11:8];
                    end
                    10'h005: begin // 0x0014 REG_TOXIC_THRESH
                        r_toxic_sell_thresh <= signed'(wr_data_w[15:0]);
                        r_toxic_buy_thresh  <= signed'(wr_data_w[31:16]);
                    end
                    10'h006: r_wdog_limit <= wr_data_w; // 0x0018 REG_WDOG_LIMIT
                    10'h008: begin // 0x0020 REG_BANK_CMD
                        r_bank_sel   <= wr_data_w[3];
                        r_profile_id <= wr_data_w[6:4];
                        r_bank_crc   <= wr_data_w[31:16];
                        if (wr_data_w[0]) tog_bank_commit <= ~tog_bank_commit;
                        if (wr_data_w[1]) tog_bank_swap   <= ~tog_bank_swap;
                        if (wr_data_w[2]) tog_hw_rollback <= ~tog_hw_rollback;
                    end
                    10'h009: begin // 0x0024 REG_TREE_SEL
                        r_bank_sel   <= wr_data_w[0];
                        r_tree_idx   <= wr_data_w[2:1];
                        r_root_feat  <= wr_data_w[5:3];
                        r_left_feat  <= wr_data_w[8:6];
                        r_right_feat <= wr_data_w[11:9];
                    end
                    10'h00A: begin // 0x0028 REG_TREE_THRESH0
                        r_root_thresh <= signed'(wr_data_w[15:0]);
                        r_left_thresh <= signed'(wr_data_w[31:16]);
                    end
                    10'h00B: begin // 0x002C REG_TREE_THRESH1
                        r_right_thresh <= signed'(wr_data_w[15:0]);
                        r_leaf0        <= signed'(wr_data_w[31:16]);
                    end
                    10'h00C: begin // 0x0030 REG_TREE_LEAVES1
                        r_leaf1 <= signed'(wr_data_w[15:0]);
                        r_leaf2 <= signed'(wr_data_w[31:16]);
                    end
                    10'h00D: begin // 0x0034 REG_TREE_LEAF3_WE (Legacy depth-2 commit)
                        r_leaf3       <= signed'(wr_data_w[15:0]);
                        r_tree_is_v2  <= 1'b0;
                        r_tree_idx_v2 <= {2'b00, r_tree_idx};
                        tog_tree_we   <= ~tog_tree_we;
                    end
                    10'h028: begin // 0x00A0 REG_V2_TREE_SEL
                        r_bank_sel    <= wr_data_w[0];
                        r_tree_idx_v2 <= wr_data_w[4:1];
                        r_profile_id  <= wr_data_w[7:5];
                    end
                    10'h029: begin // 0x00A4 REG_V2_FEATS
                        r_v2_feat[0] <= wr_data_w[3:0];
                        r_v2_feat[1] <= wr_data_w[7:4];
                        r_v2_feat[2] <= wr_data_w[11:8];
                        r_v2_feat[3] <= wr_data_w[15:12];
                        r_v2_feat[4] <= wr_data_w[19:16];
                        r_v2_feat[5] <= wr_data_w[23:20];
                        r_v2_feat[6] <= wr_data_w[27:24];
                    end
                    10'h02A: begin // 0x00A8 REG_V2_THRESH01
                        r_v2_thresh[0] <= signed'(wr_data_w[15:0]);
                        r_v2_thresh[1] <= signed'(wr_data_w[31:16]);
                    end
                    10'h02B: begin // 0x00AC REG_V2_THRESH23
                        r_v2_thresh[2] <= signed'(wr_data_w[15:0]);
                        r_v2_thresh[3] <= signed'(wr_data_w[31:16]);
                    end
                    10'h02C: begin // 0x00B0 REG_V2_THRESH45
                        r_v2_thresh[4] <= signed'(wr_data_w[15:0]);
                        r_v2_thresh[5] <= signed'(wr_data_w[31:16]);
                    end
                    10'h02D: begin // 0x00B4 REG_V2_THRESH6_L0
                        r_v2_thresh[6] <= signed'(wr_data_w[15:0]);
                        r_v2_leaf[0]   <= signed'(wr_data_w[31:16]);
                    end
                    10'h02E: begin // 0x00B8 REG_V2_LEAVES12
                        r_v2_leaf[1] <= signed'(wr_data_w[15:0]);
                        r_v2_leaf[2] <= signed'(wr_data_w[31:16]);
                    end
                    10'h02F: begin // 0x00BC REG_V2_LEAVES34
                        r_v2_leaf[3] <= signed'(wr_data_w[15:0]);
                        r_v2_leaf[4] <= signed'(wr_data_w[31:16]);
                    end
                    10'h030: begin // 0x00C0 REG_V2_LEAVES56
                        r_v2_leaf[5] <= signed'(wr_data_w[15:0]);
                        r_v2_leaf[6] <= signed'(wr_data_w[31:16]);
                    end
                    10'h031: begin // 0x00C4 REG_V2_LEAF7_WE
                        r_v2_leaf[7] <= signed'(wr_data_w[15:0]);
                        r_tree_is_v2 <= 1'b1;
                        tog_tree_we  <= ~tog_tree_we;
                    end
                    10'h010: begin // 0x0040 REG_SYM_SLOT
                        r_sym_slot       <= wr_data_w[9:0];
                        r_sym_enabled    <= wr_data_w[10];
                        r_sym_kill       <= wr_data_w[11];
                        r_sym_mode       <= wr_data_w[13:12];
                        r_sym_skew_shift <= wr_data_w[17:14];
                    end
                    10'h011: r_sym_max_pos <= wr_data_w[15:0]; // 0x0044 REG_SYM_MAX_POS
                    10'h012: begin // 0x0048 REG_SYM_SECID_WE
                        r_sym_sec_id <= wr_data_w;
                        tog_sym_we   <= ~tog_sym_we;
                    end
                    10'h013: begin // 0x004C REG_SYM_OPT_CFG
                        r_sym_group_id  <= wr_data_w[5:0];
                        r_sym_opt_role  <= wr_data_w[7:6];
                        r_sym_opt_delta <= wr_data_w[15:8];
                    end
                    10'h014: begin // 0x0050 REG_MASS_CXL_CMD
                        r_mass_cxl_group     <= wr_data_w[5:0];
                        r_mass_cxl_mask      <= wr_data_w[7:6];
                        r_mass_cxl_min_delta <= wr_data_w[15:8];
                        tog_mass_cxl         <= ~tog_mass_cxl;
                    end
                    10'h015: r_feature_mask <= wr_data_w; // 0x0054 REG_FEATURE_MASK
                    10'h016: begin // 0x0058 REG_ACCT_CFG0
                        r_acct_id      <= wr_data_w[9:0];
                        r_acct_enabled <= wr_data_w[10];
                        r_acct_kill    <= wr_data_w[11];
                        r_acct_max_qty <= wr_data_w[27:12];
                    end
                    10'h017: begin // 0x005C REG_ACCT_CFG1
                        r_acct_max_collar <= wr_data_w[15:0];
                        r_acct_max_rate   <= wr_data_w[31:16];
                    end
                    10'h018: begin // 0x0060 REG_ACCT_MAX_NOTIONAL_WE
                        r_acct_max_notional <= wr_data_w;
                        tog_acct_we         <= ~tog_acct_we;
                    end
                    10'h019: begin // 0x0064 REG_QUOTER_CFG0
                        r_q_slot    <= wr_data_w[9:0];
                        r_q_enabled <= wr_data_w[10];
                        r_q_is_put  <= wr_data_w[11];
                    end
                    10'h01A: begin // 0x0068 REG_QUOTER_GREEKS
                        r_q_delta_q8 <= signed'(wr_data_w[15:0]);
                        r_q_gamma_q8 <= signed'(wr_data_w[31:16]);
                    end
                    10'h01B: begin // 0x006C REG_QUOTER_REF
                        r_q_ref_spot <= signed'(wr_data_w[15:0]);
                        r_q_ref_theo <= signed'(wr_data_w[31:16]);
                    end
                    10'h01C: begin // 0x0070 REG_QUOTER_SPREAD_WE
                        r_q_half_spread <= wr_data_w[15:0];
                        r_q_qty         <= wr_data_w[31:16];
                        tog_q_we        <= ~tog_q_we;
                    end
                    10'h01D: begin // 0x0074 REG_HEDGER_CFG0
                        r_h_group   <= wr_data_w[5:0];
                        r_h_enabled <= wr_data_w[6];
                        r_h_sym     <= wr_data_w[16:7];
                    end
                    10'h01E: begin // 0x0078 REG_HEDGER_CFG1_WE
                        r_h_thresh_q8 <= wr_data_w[15:0];
                        r_h_max_qty   <= wr_data_w[31:16];
                        tog_h_we      <= ~tog_h_we;
                    end
                    default: ;
                endcase
            end

            // Read channel
            if (s_axi_rvalid && s_axi_rready) begin
                s_axi_rvalid <= 1'b0;
            end else if (s_axi_arvalid && s_axi_arready) begin
                s_axi_rvalid <= 1'b1;
                case (s_axi_araddr[11:2])
                    10'h000: s_axi_rdata <= {26'd0, r_watchdog_en, 1'b0, r_fail_open_en, r_kill_switch, r_op_mode};
                    10'h001: s_axi_rdata <= {24'd0, st_vec_m2};
                    10'h002: s_axi_rdata <= unsigned'(r_max_notional);
                    10'h003: s_axi_rdata <= {unsigned'(r_max_collar), unsigned'(r_max_pos)};
                    10'h004: s_axi_rdata <= {20'd0, r_skew_shift, 3'd0, r_max_rate};
                    10'h005: s_axi_rdata <= {unsigned'(r_toxic_buy_thresh), unsigned'(r_toxic_sell_thresh)};
                    10'h006: s_axi_rdata <= r_wdog_limit;
                    10'h009: s_axi_rdata <= {20'd0, r_right_feat, r_left_feat, r_root_feat, r_tree_idx, r_bank_sel};
                    10'h010: s_axi_rdata <= {14'd0, r_sym_skew_shift, r_sym_mode, r_sym_kill, r_sym_enabled, r_sym_slot};
                    10'h011: s_axi_rdata <= {16'd0, r_sym_max_pos};
                    10'h012: s_axi_rdata <= r_sym_sec_id;
                    10'h013: s_axi_rdata <= {16'd0, r_sym_opt_delta, r_sym_opt_role, r_sym_group_id};
                    10'h015: s_axi_rdata <= r_feature_mask; // 0x0054
                    10'h016: s_axi_rdata <= {4'd0, r_acct_max_qty, r_acct_kill, r_acct_enabled, r_acct_id}; // 0x0058
                    10'h017: s_axi_rdata <= {r_acct_max_rate, r_acct_max_collar}; // 0x005C
                    10'h018: s_axi_rdata <= r_acct_max_notional; // 0x0060
                    10'h019: s_axi_rdata <= {20'd0, r_q_is_put, r_q_enabled, r_q_slot}; // 0x0064
                    10'h01A: s_axi_rdata <= {unsigned'(r_q_gamma_q8), unsigned'(r_q_delta_q8)}; // 0x0068
                    10'h01B: s_axi_rdata <= {unsigned'(r_q_ref_theo), unsigned'(r_q_ref_spot)}; // 0x006C
                    10'h01C: s_axi_rdata <= {r_q_qty, r_q_half_spread}; // 0x0070
                    10'h01D: s_axi_rdata <= {15'd0, r_h_sym, r_h_enabled, r_h_group}; // 0x0074
                    10'h01E: s_axi_rdata <= {r_h_max_qty, r_h_thresh_q8}; // 0x0078
                    10'h040: s_axi_rdata <= cnt_ticks_m2;  // 0x0100
                    10'h041: s_axi_rdata <= cnt_hw_cxl_m2; // 0x0104
                    10'h042: s_axi_rdata <= cnt_sh_cxl_m2; // 0x0108
                    10'h043: s_axi_rdata <= cnt_races_m2;  // 0x010C
                    10'h044: s_axi_rdata <= ptp_ts_m2[31:0];  // 0x0110
                    10'h045: s_axi_rdata <= ptp_ts_m2[63:32]; // 0x0114
                    10'h046: s_axi_rdata <= cnt_mass_m2;   // 0x0118
                    10'h047: s_axi_rdata <= cnt_vetos_m2;  // 0x011C
                    10'h048: s_axi_rdata <= cnt_quotes_m2; // 0x0120
                    10'h049: s_axi_rdata <= cnt_hedges_m2; // 0x0124
                    default: s_axi_rdata <= 32'h0;
                endcase
            end
        end
    end

    // -------------------------------------------------------------------------
    // 2-FF & Toggle-Handshake CDC into Data-Plane Clock (clk domain)
    // -------------------------------------------------------------------------
    logic [1:0]         op_mode_s1, op_mode_s2;
    logic               kill_s1, kill_s2;
    logic               fail_open_s1, fail_open_s2;
    logic               wdog_en_s1, wdog_en_s2;
    logic [31:0]        wdog_lim_s1, wdog_lim_s2;
    logic signed [31:0] max_not_s1, max_not_s2;
    logic signed [15:0] max_pos_s1, max_pos_s2;
    logic signed [15:0] max_col_s1, max_col_s2;
    logic [4:0]         max_rate_s1, max_rate_s2;
    logic [3:0]         skew_s1, skew_s2;
    logic signed [15:0] t_sell_s1, t_sell_s2;
    logic signed [15:0] t_buy_s1, t_buy_s2;

    logic               bank_sel_s1, bank_sel_s2;
    logic [15:0]        bank_crc_s1, bank_crc_s2;
    logic [1:0]         tree_idx_s1, tree_idx_s2;
    logic [2:0]         rf_s1, rf_s2, lf_s1, lf_s2, rtf_s1, rtf_s2;
    logic signed [15:0] rt_s1, rt_s2, lt_s1, lt_s2, rtt_s1, rtt_s2;
    logic signed [15:0] l0_s1, l0_s2, l1_s1, l1_s2, l2_s1, l2_s2, l3_s1, l3_s2;

    logic               wdog_kick_s1, wdog_kick_s2, wdog_kick_s3;
    logic               commit_s1, commit_s2, commit_s3;
    logic               swap_s1, swap_s2, swap_s3;
    logic               rb_s1, rb_s2, rb_s3;
    logic               twe_s1, twe_s2, twe_s3;
    logic               sym_we_s1, sym_we_s2, sym_we_s3;
    logic [9:0]         sym_slot_s1, sym_slot_s2;
    logic               sym_en_s1, sym_en_s2, sym_kill_s1, sym_kill_s2;
    logic [1:0]         sym_mode_s1, sym_mode_s2;
    logic [3:0]         sym_skew_s1, sym_skew_s2;
    logic [15:0]        sym_mpos_s1, sym_mpos_s2;
    logic [31:0]        sym_sec_s1, sym_sec_s2;
    logic [5:0]         sym_grp_s1, sym_grp_s2;
    logic [1:0]         sym_role_s1, sym_role_s2;
    logic [7:0]         sym_delta_s1, sym_delta_s2;
    logic               mcxl_s1, mcxl_s2, mcxl_s3;
    logic [5:0]         mcxl_grp_s1, mcxl_grp_s2;
    logic [1:0]         mcxl_msk_s1, mcxl_msk_s2;
    logic [7:0]         mcxl_md_s1, mcxl_md_s2;

    logic [31:0]        fmask_s1, fmask_s2;
    logic               acct_we_s1, acct_we_s2, acct_we_s3;
    logic [9:0]         acct_id_s1, acct_id_s2;
    logic               acct_en_s1, acct_en_s2, acct_kill_s1, acct_kill_s2;
    logic [15:0]        acct_mqty_s1, acct_mqty_s2;
    logic [15:0]        acct_mcol_s1, acct_mcol_s2;
    logic [15:0]        acct_mrat_s1, acct_mrat_s2;
    logic [31:0]        acct_mnot_s1, acct_mnot_s2;

    logic               q_we_s1, q_we_s2, q_we_s3;
    logic [9:0]         q_slot_s1, q_slot_s2;
    logic               q_en_s1, q_en_s2, q_put_s1, q_put_s2;
    logic signed [15:0] q_delta_s1, q_delta_s2, q_gamma_s1, q_gamma_s2;
    logic signed [15:0] q_rspot_s1, q_rspot_s2, q_rtheo_s1, q_rtheo_s2;
    logic [15:0]        q_hs_s1, q_hs_s2, q_qty_s1, q_qty_s2;

    logic        h_we_s1, h_we_s2, h_we_s3;
    logic [5:0]  h_grp_s1, h_grp_s2;
    logic        h_en_s1, h_en_s2;
    logic [9:0]  h_sym_s1, h_sym_s2;
    logic [15:0] h_thr_s1, h_thr_s2, h_mqty_s1, h_mqty_s2;

    logic [2:0]         prof_s1, prof_s2;
    logic [3:0]         tidx_v2_s1, tidx_v2_s2;
    logic               v2_is_s1, v2_is_s2;
    logic [3:0]         v2_f_s1 [7], v2_f_s2 [7];
    logic signed [15:0] v2_t_s1 [7], v2_t_s2 [7];
    logic signed [15:0] v2_l_s1 [8], v2_l_s2 [8];

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            op_mode_s1   <= 2'd0; op_mode_s2   <= 2'd0;
            kill_s1      <= 1'b0; kill_s2      <= 1'b0;
            fail_open_s1 <= 1'b1; fail_open_s2 <= 1'b1;
            wdog_en_s1   <= 1'b1; wdog_en_s2   <= 1'b1;
            wdog_lim_s1  <= 32'd1000; wdog_lim_s2 <= 32'd1000;
            max_not_s1   <= 32'sd50000000; max_not_s2 <= 32'sd50000000;
            max_pos_s1   <= 16'sd50; max_pos_s2 <= 16'sd50;
            max_col_s1   <= 16'sd200; max_col_s2 <= 16'sd200;
            max_rate_s1  <= 5'd12; max_rate_s2 <= 5'd12;
            skew_s1      <= 4'd2; skew_s2 <= 4'd2;
            t_sell_s1    <= -16'sd80; t_sell_s2 <= -16'sd80;
            t_buy_s1     <= 16'sd80;  t_buy_s2  <= 16'sd80;

            bank_sel_s1  <= 1'b0; bank_sel_s2 <= 1'b0;
            bank_crc_s1  <= 16'd0; bank_crc_s2 <= 16'd0;
            tree_idx_s1  <= 2'd0; tree_idx_s2 <= 2'd0;
            prof_s1      <= 3'd0; prof_s2     <= 3'd0;
            tidx_v2_s1   <= 4'd0; tidx_v2_s2  <= 4'd0;
            v2_is_s1     <= 1'b0; v2_is_s2    <= 1'b0;
            for (int k = 0; k < 7; k++) begin
                v2_f_s1[k] <= 4'd0; v2_f_s2[k] <= 4'd0;
                v2_t_s1[k] <= 16'sd0; v2_t_s2[k] <= 16'sd0;
            end
            for (int k = 0; k < 8; k++) begin
                v2_l_s1[k] <= 16'sd0; v2_l_s2[k] <= 16'sd0;
            end
            rf_s1 <= 3'd0; rf_s2 <= 3'd0; lf_s1 <= 3'd0; lf_s2 <= 3'd0; rtf_s1 <= 3'd0; rtf_s2 <= 3'd0;
            rt_s1 <= 16'sd0; rt_s2 <= 16'sd0; lt_s1 <= 16'sd0; lt_s2 <= 16'sd0; rtt_s1 <= 16'sd0; rtt_s2 <= 16'sd0;
            l0_s1 <= 16'sd0; l0_s2 <= 16'sd0; l1_s1 <= 16'sd0; l1_s2 <= 16'sd0;
            l2_s1 <= 16'sd0; l2_s2 <= 16'sd0; l3_s1 <= 16'sd0; l3_s2 <= 16'sd0;

            wdog_kick_s1 <= 1'b0; wdog_kick_s2 <= 1'b0; wdog_kick_s3 <= 1'b0;
            commit_s1    <= 1'b0; commit_s2    <= 1'b0; commit_s3    <= 1'b0;
            swap_s1      <= 1'b0; swap_s2      <= 1'b0; swap_s3      <= 1'b0;
            rb_s1        <= 1'b0; rb_s2        <= 1'b0; rb_s3        <= 1'b0;
            twe_s1       <= 1'b0; twe_s2       <= 1'b0; twe_s3       <= 1'b0;
            sym_we_s1    <= 1'b0; sym_we_s2    <= 1'b0; sym_we_s3    <= 1'b0;
            sym_slot_s1  <= 10'd0; sym_slot_s2 <= 10'd0;
            sym_en_s1    <= 1'b1; sym_en_s2   <= 1'b1;
            sym_kill_s1  <= 1'b0; sym_kill_s2 <= 1'b0;
            sym_mode_s1  <= 2'd2; sym_mode_s2 <= 2'd2;
            sym_skew_s1  <= 4'd0; sym_skew_s2 <= 4'd0;
            sym_mpos_s1  <= 16'd0; sym_mpos_s2 <= 16'd0;
            sym_sec_s1   <= 32'd0; sym_sec_s2  <= 32'd0;
            sym_grp_s1   <= 6'd0;  sym_grp_s2  <= 6'd0;
            sym_role_s1  <= 2'd0;  sym_role_s2 <= 2'd0;
            sym_delta_s1 <= 8'd0;  sym_delta_s2 <= 8'd0;
            mcxl_s1      <= 1'b0;  mcxl_s2 <= 1'b0; mcxl_s3 <= 1'b0;
            mcxl_grp_s1  <= 6'd0;  mcxl_grp_s2 <= 6'd0;
            mcxl_msk_s1  <= 2'd0;  mcxl_msk_s2 <= 2'd0;
            mcxl_md_s1   <= 8'd0;  mcxl_md_s2  <= 8'd0;
            fmask_s1     <= 32'h0000_0001; fmask_s2 <= 32'h0000_0001;
            acct_we_s1   <= 1'b0; acct_we_s2   <= 1'b0; acct_we_s3 <= 1'b0;
            acct_id_s1   <= 10'd0; acct_id_s2  <= 10'd0;
            acct_en_s1   <= 1'b0; acct_en_s2   <= 1'b0;
            acct_kill_s1 <= 1'b0; acct_kill_s2 <= 1'b0;
            acct_mqty_s1 <= 16'd0; acct_mqty_s2 <= 16'd0;
            acct_mcol_s1 <= 16'd0; acct_mcol_s2 <= 16'd0;
            acct_mrat_s1 <= 16'd0; acct_mrat_s2 <= 16'd0;
            acct_mnot_s1 <= 32'd0; acct_mnot_s2 <= 32'd0;
            q_we_s1      <= 1'b0;  q_we_s2 <= 1'b0; q_we_s3 <= 1'b0;
            q_slot_s1    <= 10'd0; q_slot_s2 <= 10'd0;
            q_en_s1      <= 1'b0;  q_en_s2   <= 1'b0;
            q_put_s1     <= 1'b0;  q_put_s2  <= 1'b0;
            q_delta_s1   <= 16'sd0; q_delta_s2 <= 16'sd0;
            q_gamma_s1   <= 16'sd0; q_gamma_s2 <= 16'sd0;
            q_rspot_s1   <= 16'sd0; q_rspot_s2 <= 16'sd0;
            q_rtheo_s1   <= 16'sd0; q_rtheo_s2 <= 16'sd0;
            q_hs_s1      <= 16'd0;  q_hs_s2    <= 16'd0;
            q_qty_s1     <= 16'd0;  q_qty_s2   <= 16'd0;
            h_we_s1      <= 1'b0;   h_we_s2 <= 1'b0; h_we_s3 <= 1'b0;
            h_grp_s1     <= 6'd0;   h_grp_s2   <= 6'd0;
            h_en_s1      <= 1'b0;   h_en_s2    <= 1'b0;
            h_sym_s1     <= 10'd0;  h_sym_s2   <= 10'd0;
            h_thr_s1     <= 16'd0;  h_thr_s2   <= 16'd0;
            h_mqty_s1    <= 16'd0;  h_mqty_s2  <= 16'd0;
        end else begin
            op_mode_s1   <= r_op_mode;           op_mode_s2   <= op_mode_s1;
            kill_s1      <= r_kill_switch;       kill_s2      <= kill_s1;
            fail_open_s1 <= r_fail_open_en;      fail_open_s2 <= fail_open_s1;
            wdog_en_s1   <= r_watchdog_en;       wdog_en_s2   <= wdog_en_s1;
            wdog_lim_s1  <= r_wdog_limit;        wdog_lim_s2  <= wdog_lim_s1;
            max_not_s1   <= r_max_notional;      max_not_s2   <= max_not_s1;
            max_pos_s1   <= r_max_pos;           max_pos_s2   <= max_pos_s1;
            max_col_s1   <= r_max_collar;        max_col_s2   <= max_col_s1;
            max_rate_s1  <= r_max_rate;          max_rate_s2  <= max_rate_s1;
            skew_s1      <= r_skew_shift;        skew_s2      <= skew_s1;
            t_sell_s1    <= r_toxic_sell_thresh; t_sell_s2    <= t_sell_s1;
            t_buy_s1     <= r_toxic_buy_thresh;  t_buy_s2     <= t_buy_s1;

            bank_sel_s1  <= r_bank_sel;     bank_sel_s2 <= bank_sel_s1;
            bank_crc_s1  <= r_bank_crc;     bank_crc_s2 <= bank_crc_s1;
            tree_idx_s1  <= r_tree_idx;     tree_idx_s2 <= tree_idx_s1;
            prof_s1      <= r_profile_id;   prof_s2     <= prof_s1;
            tidx_v2_s1   <= r_tree_idx_v2;  tidx_v2_s2  <= tidx_v2_s1;
            v2_is_s1     <= r_tree_is_v2;   v2_is_s2    <= v2_is_s1;
            for (int k = 0; k < 7; k++) begin
                v2_f_s1[k] <= r_v2_feat[k];   v2_f_s2[k] <= v2_f_s1[k];
                v2_t_s1[k] <= r_v2_thresh[k]; v2_t_s2[k] <= v2_t_s1[k];
            end
            for (int k = 0; k < 8; k++) begin
                v2_l_s1[k] <= r_v2_leaf[k];   v2_l_s2[k] <= v2_l_s1[k];
            end
            rf_s1        <= r_root_feat;    rf_s2       <= rf_s1;
            lf_s1        <= r_left_feat;    lf_s2       <= lf_s1;
            rtf_s1       <= r_right_feat;   rtf_s2      <= rtf_s1;
            rt_s1        <= r_root_thresh;  rt_s2       <= rt_s1;
            lt_s1        <= r_left_thresh;  lt_s2       <= lt_s1;
            rtt_s1       <= r_right_thresh; rtt_s2      <= rtt_s1;
            l0_s1        <= r_leaf0;        l0_s2       <= l0_s1;
            l1_s1        <= r_leaf1;        l1_s2       <= l1_s1;
            l2_s1        <= r_leaf2;        l2_s2       <= l2_s1;
            l3_s1        <= r_leaf3;        l3_s2       <= l3_s1;

            wdog_kick_s1 <= tog_wdog_kick;   wdog_kick_s2 <= wdog_kick_s1; wdog_kick_s3 <= wdog_kick_s2;
            commit_s1    <= tog_bank_commit; commit_s2    <= commit_s1;    commit_s3    <= commit_s2;
            swap_s1      <= tog_bank_swap;   swap_s2      <= swap_s1;      swap_s3      <= swap_s2;
            rb_s1        <= tog_hw_rollback; rb_s2        <= rb_s1;        rb_s3        <= rb_s2;
            twe_s1       <= tog_tree_we;     twe_s2       <= twe_s1;       twe_s3       <= twe_s2;
            sym_we_s1    <= tog_sym_we;      sym_we_s2    <= sym_we_s1;    sym_we_s3    <= sym_we_s2;
            sym_slot_s1  <= r_sym_slot;      sym_slot_s2  <= sym_slot_s1;
            sym_en_s1    <= r_sym_enabled;   sym_en_s2    <= sym_en_s1;
            sym_kill_s1  <= r_sym_kill;      sym_kill_s2  <= sym_kill_s1;
            sym_mode_s1  <= r_sym_mode;      sym_mode_s2  <= sym_mode_s1;
            sym_skew_s1  <= r_sym_skew_shift; sym_skew_s2 <= sym_skew_s1;
            sym_mpos_s1  <= r_sym_max_pos;   sym_mpos_s2  <= sym_mpos_s1;
            sym_sec_s1   <= r_sym_sec_id;    sym_sec_s2   <= sym_sec_s1;
            sym_grp_s1   <= r_sym_group_id;  sym_grp_s2   <= sym_grp_s1;
            sym_role_s1  <= r_sym_opt_role;  sym_role_s2  <= sym_role_s1;
            sym_delta_s1 <= r_sym_opt_delta; sym_delta_s2 <= sym_delta_s1;
            mcxl_s1      <= tog_mass_cxl;    mcxl_s2      <= mcxl_s1; mcxl_s3 <= mcxl_s2;
            mcxl_grp_s1  <= r_mass_cxl_group; mcxl_grp_s2 <= mcxl_grp_s1;
            mcxl_msk_s1  <= r_mass_cxl_mask;  mcxl_msk_s2 <= mcxl_msk_s1;
            mcxl_md_s1   <= r_mass_cxl_min_delta; mcxl_md_s2 <= mcxl_md_s1;
            fmask_s1     <= r_feature_mask;      fmask_s2     <= fmask_s1;
            acct_we_s1   <= tog_acct_we;         acct_we_s2   <= acct_we_s1; acct_we_s3 <= acct_we_s2;
            acct_id_s1   <= r_acct_id;           acct_id_s2   <= acct_id_s1;
            acct_en_s1   <= r_acct_enabled;      acct_en_s2   <= acct_en_s1;
            acct_kill_s1 <= r_acct_kill;         acct_kill_s2 <= acct_kill_s1;
            acct_mqty_s1 <= r_acct_max_qty;      acct_mqty_s2 <= acct_mqty_s1;
            acct_mcol_s1 <= r_acct_max_collar;   acct_mcol_s2 <= acct_mcol_s1;
            acct_mrat_s1 <= r_acct_max_rate;     acct_mrat_s2 <= acct_mrat_s1;
            acct_mnot_s1 <= r_acct_max_notional; acct_mnot_s2 <= acct_mnot_s1;
            q_we_s1      <= tog_q_we;        q_we_s2    <= q_we_s1; q_we_s3 <= q_we_s2;
            q_slot_s1    <= r_q_slot;        q_slot_s2  <= q_slot_s1;
            q_en_s1      <= r_q_enabled;     q_en_s2    <= q_en_s1;
            q_put_s1     <= r_q_is_put;      q_put_s2   <= q_put_s1;
            q_delta_s1   <= r_q_delta_q8;    q_delta_s2 <= q_delta_s1;
            q_gamma_s1   <= r_q_gamma_q8;    q_gamma_s2 <= q_gamma_s1;
            q_rspot_s1   <= r_q_ref_spot;    q_rspot_s2 <= q_rspot_s1;
            q_rtheo_s1   <= r_q_ref_theo;    q_rtheo_s2 <= q_rtheo_s1;
            q_hs_s1      <= r_q_half_spread; q_hs_s2    <= q_hs_s1;
            q_qty_s1     <= r_q_qty;         q_qty_s2   <= q_qty_s1;
            h_we_s1      <= tog_h_we;        h_we_s2    <= h_we_s1; h_we_s3 <= h_we_s2;
            h_grp_s1     <= r_h_group;       h_grp_s2   <= h_grp_s1;
            h_en_s1      <= r_h_enabled;     h_en_s2    <= h_en_s1;
            h_sym_s1     <= r_h_sym;         h_sym_s2   <= h_sym_s1;
            h_thr_s1     <= r_h_thresh_q8;   h_thr_s2   <= h_thr_s1;
            h_mqty_s1    <= r_h_max_qty;     h_mqty_s2  <= h_mqty_s1;
        end
    end

    assign cfg_op_mode           = op_mode_s2;
    assign cfg_kill_switch       = kill_s2;
    assign cfg_fail_open_en      = fail_open_s2;
    assign cfg_watchdog_en       = wdog_en_s2;
    assign cfg_wdog_limit        = wdog_lim_s2;
    assign cfg_max_notional      = max_not_s2;
    assign cfg_max_pos           = max_pos_s2;
    assign cfg_max_collar        = max_col_s2;
    assign cfg_max_rate          = max_rate_s2;
    assign cfg_skew_shift        = skew_s2;
    assign cfg_toxic_sell_thresh = t_sell_s2;
    assign cfg_toxic_buy_thresh  = t_buy_s2;

    assign cfg_bank_sel    = bank_sel_s2;
    assign cfg_bank_crc    = bank_crc_s2;
    assign cfg_tree_idx    = tree_idx_s2;
    assign cfg_profile_id  = prof_s2;
    assign cfg_tree_idx_v2 = tidx_v2_s2;
    assign cfg_tree_is_v2  = v2_is_s2;
    assign cfg_tree_data   = '{
        root_feat:    rf_s2,
        root_thresh:  rt_s2,
        left_feat:    lf_s2,
        left_thresh:  lt_s2,
        right_feat:   rtf_s2,
        right_thresh: rtt_s2,
        leaf0:        l0_s2,
        leaf1:        l1_s2,
        leaf2:        l2_s2,
        leaf3:        l3_s2
    };
    assign cfg_tree_v2_data = v2_is_s2 ? '{
        feat0:   v2_f_s2[0], feat1:   v2_f_s2[1], feat2:   v2_f_s2[2], feat3: v2_f_s2[3],
        feat4:   v2_f_s2[4], feat5:   v2_f_s2[5], feat6:   v2_f_s2[6],
        thresh0: v2_t_s2[0], thresh1: v2_t_s2[1], thresh2: v2_t_s2[2], thresh3: v2_t_s2[3],
        thresh4: v2_t_s2[4], thresh5: v2_t_s2[5], thresh6: v2_t_s2[6],
        leaf0:   v2_l_s2[0], leaf1:   v2_l_s2[1], leaf2:   v2_l_s2[2], leaf3:   v2_l_s2[3],
        leaf4:   v2_l_s2[4], leaf5:   v2_l_s2[5], leaf6:   v2_l_s2[6], leaf7:   v2_l_s2[7]
    } : '{
        feat0:   {1'b0, rf_s2}, feat1: {1'b0, lf_s2}, feat2: {1'b0, rtf_s2},
        feat3:   4'd0, feat4: 4'd0, feat5: 4'd0, feat6: 4'd0,
        thresh0: rt_s2, thresh1: lt_s2, thresh2: rtt_s2,
        thresh3: 16'sd32767, thresh4: 16'sd32767, thresh5: 16'sd32767, thresh6: 16'sd32767,
        leaf0:   l0_s2, leaf1: l0_s2, leaf2: l1_s2, leaf3: l1_s2,
        leaf4:   l2_s2, leaf5: l2_s2, leaf6: l3_s2, leaf7: l3_s2
    };

    assign watchdog_kick_pulse = (wdog_kick_s2 ^ wdog_kick_s3);
    assign cfg_bank_commit     = (commit_s2    ^ commit_s3);
    assign cfg_bank_swap       = (swap_s2      ^ swap_s3);
    assign hw_rollback_req     = (rb_s2        ^ rb_s3);
    assign cfg_tree_we         = (twe_s2       ^ twe_s3);
    assign cfg_sym_we          = (sym_we_s2    ^ sym_we_s3);
    assign cfg_sym_slot        = sym_slot_s2;
    assign cfg_sym_sec_id      = sym_sec_s2;
    assign cfg_sym_enabled     = sym_en_s2;
    assign cfg_sym_kill        = sym_kill_s2;
    assign cfg_sym_mode        = sym_mode_s2;
    assign cfg_sym_skew_shift  = sym_skew_s2;
    assign cfg_sym_max_pos     = sym_mpos_s2;
    assign cfg_sym_group_id    = sym_grp_s2;
    assign cfg_sym_opt_role    = sym_role_s2;
    assign cfg_sym_opt_delta   = sym_delta_s2;
    assign cfg_mass_cxl_req    = (mcxl_s2 ^ mcxl_s3);
    assign cfg_mass_cxl_group  = mcxl_grp_s2;
    assign cfg_mass_cxl_mask   = mcxl_msk_s2;
    assign cfg_mass_cxl_min_delta = mcxl_md_s2;
    assign cfg_feature_mask      = fmask_s2;
    assign cfg_acct_we           = (acct_we_s2 ^ acct_we_s3);
    assign cfg_acct_id           = acct_id_s2;
    assign cfg_acct_enabled      = acct_en_s2;
    assign cfg_acct_kill         = acct_kill_s2;
    assign cfg_acct_max_qty      = acct_mqty_s2;
    assign cfg_acct_max_collar   = acct_mcol_s2;
    assign cfg_acct_max_rate     = acct_mrat_s2;
    assign cfg_acct_max_notional = acct_mnot_s2;
    assign cfg_q_we              = (q_we_s2 ^ q_we_s3);
    assign cfg_q_slot            = q_slot_s2;
    assign cfg_q_enabled         = q_en_s2;
    assign cfg_q_is_put          = q_put_s2;
    assign cfg_q_delta_q8        = q_delta_s2;
    assign cfg_q_gamma_q8        = q_gamma_s2;
    assign cfg_q_ref_spot        = q_rspot_s2;
    assign cfg_q_ref_theo        = q_rtheo_s2;
    assign cfg_q_half_spread     = q_hs_s2;
    assign cfg_q_qty             = q_qty_s2;
    assign cfg_h_we              = (h_we_s2 ^ h_we_s3);
    assign cfg_h_group           = h_grp_s2;
    assign cfg_h_enabled         = h_en_s2;
    assign cfg_h_sym             = h_sym_s2;
    assign cfg_h_thresh_q8       = h_thr_s2;
    assign cfg_h_max_qty         = h_mqty_s2;

endmodule
