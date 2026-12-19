module cancel_emitter (
    input  logic               clk,
    input  logic               rst_n,

    // Safety Interlocks
    input  logic               tx_laser_en,
    input  logic               bypass_relay_en,

    // Live Hardware Cancel Trigger
    input  logic               hw_cxl_valid,
    input  logic [9:0]         hw_cxl_sym,
    input  logic               hw_cxl_side,
    input  logic [63:0]        hw_cxl_frame,
    input  logic [31:0]        hw_cxl_seq,
    input  logic [31:0]        tcp_seq_offset,

    // Options Mass-Cancel Trigger (0xC2)
    input  logic               mass_cxl_valid,
    input  logic [5:0]         mass_cxl_group,
    input  logic [1:0]         mass_cxl_mask,
    input  logic [7:0]         mass_cxl_min_delta,

    // Sentinel Pre-Trade Risk Veto Trigger (0xC3)
    input  logic               sentinel_veto_valid,
    input  logic [9:0]         sentinel_veto_acct,
    input  logic [9:0]         sentinel_veto_sym,
    input  logic [31:0]        sentinel_veto_oid,
    input  logic [5:0]         sentinel_veto_reason,

    // Quoter Options Auto-Quote Trigger (0xC4)
    input  logic               quoter_valid,
    input  logic [9:0]         quoter_slot,
    input  logic [5:0]         quoter_group,
    input  logic signed [15:0] quoter_bid,
    input  logic signed [15:0] quoter_ask,
    input  logic [15:0]        quoter_qty,

    // Hedger Auto-Delta Hedge Trigger (0xC5)
    input  logic               hedger_valid,
    input  logic [9:0]         hedger_sym,
    input  logic [5:0]         hedger_group,
    input  logic               hedger_side,
    input  logic [15:0]        hedger_qty,

    // Mirror TAP Event Trigger
    input  logic               tap_valid,
    input  logic [63:0]        tap_ptp_ts_ns,
    input  logic [9:0]         tap_sym_id,
    input  logic [3:0]         tap_event_flags, // [0]=live_cxl, [1]=shadow_cxl, [2]=rollback, [3]=race_absorbed
    input  logic               tap_bank_epoch,
    input  logic signed [15:0] tap_ml_score,
    input  logic signed [15:0] tap_cur_pos,

    // 64-bit AXI-Stream Order Entry Egress
    output logic [63:0]        m_axis_oe_tdata,
    output logic               m_axis_oe_tvalid,
    input  logic               m_axis_oe_tready,
    output logic               m_axis_oe_tlast,

    // 64-bit AXI-Stream Compliance Mirror TAP Egress
    output logic [63:0]        m_axis_tap_tdata,
    output logic               m_axis_tap_tvalid,
    input  logic               m_axis_tap_tready,
    output logic               m_axis_tap_tlast
);

    // -------------------------------------------------------------------------
    // OE Egress Queue (32-entry, 2-beat AXI-Stream packetizer)
    // -------------------------------------------------------------------------
    logic [63:0] oe_b0 [32];
    logic [63:0] oe_b1 [32];
    logic [4:0]  oe_wr_ptr, oe_rd_ptr;
    logic [5:0]  oe_cnt;
    logic        oe_beat;

    wire oe_push_w = (hw_cxl_valid || mass_cxl_valid || sentinel_veto_valid || hedger_valid || quoter_valid) && tx_laser_en && !bypass_relay_en && (oe_cnt < 6'd32);
    wire oe_pop_w  = m_axis_oe_tvalid && m_axis_oe_tready && (oe_beat == 1'b1);

    // Unused upper bits of tcp_seq_offset and hw_cxl_seq
    logic _unused_ok;
    assign _unused_ok = &{1'b0, tcp_seq_offset[31:16], hw_cxl_seq[31:29]};

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            oe_wr_ptr <= 5'd0;
            oe_rd_ptr <= 5'd0;
            oe_cnt    <= 6'd0;
            oe_beat   <= 1'b0;
            for (int i = 0; i < 32; i++) begin
                oe_b0[i] <= 64'd0;
                oe_b1[i] <= 64'd0;
            end
        end else begin
            if (oe_push_w) begin
                if (sentinel_veto_valid) begin
                    oe_b0[oe_wr_ptr] <= {sentinel_veto_oid, 2'd0, sentinel_veto_reason, sentinel_veto_sym, sentinel_veto_acct[5:0], 8'hC3};
                    oe_b1[oe_wr_ptr] <= {32'h5645544F, 22'd0, sentinel_veto_acct}; // "VETO" + acct_id
                end else if (mass_cxl_valid) begin
                    oe_b0[oe_wr_ptr] <= {tcp_seq_offset[15:0], 24'd0, mass_cxl_min_delta, mass_cxl_mask, mass_cxl_group, 8'hC2};
                    oe_b1[oe_wr_ptr] <= {32'h4D415353, 16'd0, mass_cxl_min_delta, mass_cxl_mask, mass_cxl_group};
                end else if (hw_cxl_valid) begin
                    oe_b0[oe_wr_ptr] <= {tcp_seq_offset[15:0], hw_cxl_seq[28:0], hw_cxl_sym[9:3], hw_cxl_side, hw_cxl_sym[2:0], 8'hC1};
                    oe_b1[oe_wr_ptr] <= hw_cxl_frame;
                end else if (hedger_valid) begin
                    oe_b0[oe_wr_ptr] <= {24'd0, hedger_qty, 5'd0, hedger_side, hedger_sym, 8'hC5};
                    oe_b1[oe_wr_ptr] <= {32'h48454447, 26'd0, hedger_group}; // "HEDG" + group
                end else begin
                    oe_b0[oe_wr_ptr] <= {unsigned'(quoter_ask), unsigned'(quoter_bid), quoter_qty, 8'd0, 8'hC4};
                    oe_b1[oe_wr_ptr] <= {32'h51554F54, 16'd0, quoter_group, quoter_slot}; // "QUOT" + group + slot
                end
                oe_wr_ptr        <= oe_wr_ptr + 5'd1;
            end

            if (m_axis_oe_tvalid && m_axis_oe_tready) begin
                if (oe_beat == 1'b0) begin
                    oe_beat <= 1'b1;
                end else begin
                    oe_beat   <= 1'b0;
                    oe_rd_ptr <= oe_rd_ptr + 5'd1;
                end
            end

            case ({oe_push_w, oe_pop_w})
                2'b10:   oe_cnt <= oe_cnt + 6'd1;
                2'b01:   oe_cnt <= oe_cnt - 6'd1;
                default: oe_cnt <= oe_cnt;
            endcase
        end
    end

    assign m_axis_oe_tvalid = (oe_cnt != 6'd0) && tx_laser_en && !bypass_relay_en;
    assign m_axis_oe_tlast  = m_axis_oe_tvalid && (oe_beat == 1'b1);
    assign m_axis_oe_tdata  = (oe_beat == 1'b0) ? oe_b0[oe_rd_ptr] : oe_b1[oe_rd_ptr];

    // -------------------------------------------------------------------------
    // Mirror TAP Egress Queue (4-entry, 2-beat AXI-Stream packetizer)
    // -------------------------------------------------------------------------
    logic [63:0] tap_b0 [4];
    logic [63:0] tap_b1 [4];
    logic [1:0]  tap_wr_ptr, tap_rd_ptr;
    logic [2:0]  tap_cnt;
    logic        tap_beat;

    wire tap_push_w = tap_valid && (tap_cnt < 3'd4);
    wire tap_pop_w  = (tap_cnt != 3'd0) && m_axis_tap_tready && (tap_beat == 1'b1);

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            tap_wr_ptr <= 2'd0;
            tap_rd_ptr <= 2'd0;
            tap_cnt    <= 3'd0;
            tap_beat   <= 1'b0;
            for (int i = 0; i < 4; i++) begin
                tap_b0[i] <= 64'd0;
                tap_b1[i] <= 64'd0;
            end
        end else begin
            if (tap_push_w) begin
                tap_b0[tap_wr_ptr] <= tap_ptp_ts_ns;
                tap_b1[tap_wr_ptr] <= {16'd0, unsigned'(tap_cur_pos), unsigned'(tap_ml_score), 1'b0,
                                       tap_sym_id[9:3], tap_bank_epoch, tap_event_flags, tap_sym_id[2:0]};
                tap_wr_ptr         <= tap_wr_ptr + 2'd1;
            end

            if (tap_cnt != 3'd0 && m_axis_tap_tready) begin
                if (tap_beat == 1'b0) begin
                    tap_beat <= 1'b1;
                end else begin
                    tap_beat   <= 1'b0;
                    tap_rd_ptr <= tap_rd_ptr + 2'd1;
                end
            end

            case ({tap_push_w, tap_pop_w})
                2'b10:   tap_cnt <= tap_cnt + 3'd1;
                2'b01:   tap_cnt <= tap_cnt - 3'd1;
                default: tap_cnt <= tap_cnt;
            endcase
        end
    end

    assign m_axis_tap_tvalid = (tap_cnt != 3'd0);
    assign m_axis_tap_tlast  = m_axis_tap_tvalid && (tap_beat == 1'b1);
    assign m_axis_tap_tdata  = (tap_beat == 1'b0) ? tap_b0[tap_rd_ptr] : tap_b1[tap_rd_ptr];

endmodule
