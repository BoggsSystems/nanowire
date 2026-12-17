module wire_parser (
    input  logic               clk,
    input  logic               rst_n,

    // 64-bit AXI-Stream Ingress
    input  logic [63:0]        s_axis_tdata,
    input  logic               s_axis_tvalid,
    output logic               s_axis_tready,
    input  logic               s_axis_tlast,

    // Hardware PTP Timestamp
    input  logic [63:0]        ptp_ts_ns,

    // Decoded 1-Cycle Pulses & Payload
    (* max_fanout = 32 *) output logic [9:0] out_symbol_id,
    output logic [63:0]        out_ptp_ts_ns,

    output logic               md_valid,
    output logic signed [15:0] md_bid_px,
    output logic signed [15:0] md_bid_qty,
    output logic signed [15:0] md_ask_px,
    output logic signed [15:0] md_ask_qty,
    output logic signed [15:0] md_trade_signed_qty,
    output logic signed [15:0] md_order_qty,
    output logic signed [15:0] md_lead_mid,
    output logic signed [15:0] md_liq_signed,

    output logic               cli_new_valid,
    output logic               cli_cxl_valid,
    output logic               cli_side,
    output logic [31:0]        cli_order_id,
    output logic signed [15:0] cli_price,
    output logic signed [15:0] cli_qty,

    output logic               exch_rpt_valid,
    output logic [1:0]         exch_rpt_type,
    output logic               exch_rpt_side,
    output logic [31:0]        exch_rpt_order_id,
    output logic signed [15:0] exch_rpt_fill_qty
);

    localparam logic [7:0] MSG_MD_TICK     = 8'h01;
    localparam logic [7:0] MSG_CLI_NEW_ORD = 8'h02;
    localparam logic [7:0] MSG_CLI_CXL_ORD = 8'h03;
    localparam logic [7:0] MSG_EXCH_RPT    = 8'h04;

    assign s_axis_tready = 1'b1;

    logic [1:0]         beat_cnt;
    logic [7:0]         r_msg_type;
    logic [2:0]         r_sym_id;
    logic [1:0]         r_sub_type;
    logic               r_side;
    logic [63:0]        r_ptp_ts;
    logic signed [15:0] r_f0, r_f1, r_f2, r_f3, r_f4, r_f5, r_f6;

    logic _unused_ok;
    assign _unused_ok = &{1'b0, s_axis_tdata[15:14]};

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            beat_cnt            <= 2'd0;
            r_msg_type          <= 8'd0;
            r_sym_id            <= 3'd0;
            r_sub_type          <= 2'd0;
            r_side              <= 1'b0;
            r_ptp_ts            <= 64'd0;
            r_f0                <= 16'sd0;
            r_f1                <= 16'sd0;
            r_f2                <= 16'sd0;
            r_f3                <= 16'sd0;
            r_f4                <= 16'sd0;
            r_f5                <= 16'sd0;
            r_f6                <= 16'sd0;

            out_symbol_id       <= 10'd0;
            out_ptp_ts_ns       <= 64'd0;
            md_valid            <= 1'b0;
            md_bid_px           <= 16'sd0;
            md_bid_qty          <= 16'sd0;
            md_ask_px           <= 16'sd0;
            md_ask_qty          <= 16'sd0;
            md_trade_signed_qty <= 16'sd0;
            md_order_qty        <= 16'sd0;
            md_lead_mid         <= 16'sd0;
            md_liq_signed       <= 16'sd0;

            cli_new_valid       <= 1'b0;
            cli_cxl_valid       <= 1'b0;
            cli_side            <= 1'b0;
            cli_order_id        <= 32'd0;
            cli_price           <= 16'sd0;
            cli_qty             <= 16'sd0;

            exch_rpt_valid      <= 1'b0;
            exch_rpt_type       <= 2'd0;
            exch_rpt_side       <= 1'b0;
            exch_rpt_order_id   <= 32'd0;
            exch_rpt_fill_qty   <= 16'sd0;
        end else begin
            // Default 1-cycle valid pulses low
            md_valid       <= 1'b0;
            cli_new_valid  <= 1'b0;
            cli_cxl_valid  <= 1'b0;
            exch_rpt_valid <= 1'b0;

            if (s_axis_tvalid) begin
                if (beat_cnt == 2'd0) begin
                    r_msg_type <= s_axis_tdata[7:0];
                    r_sym_id   <= s_axis_tdata[10:8];
                    r_sub_type <= s_axis_tdata[12:11];
                    r_side     <= s_axis_tdata[13];
                    r_f0       <= signed'(s_axis_tdata[31:16]);
                    r_f1       <= signed'(s_axis_tdata[47:32]);
                    r_f2       <= signed'(s_axis_tdata[63:48]);
                    r_ptp_ts   <= ptp_ts_ns;
                    beat_cnt   <= s_axis_tlast ? 2'd0 : 2'd1;
                end else if (beat_cnt == 2'd1) begin
                    r_f3     <= signed'(s_axis_tdata[15:0]);
                    r_f4     <= signed'(s_axis_tdata[31:16]);
                    r_f5     <= signed'(s_axis_tdata[47:32]);
                    r_f6     <= signed'(s_axis_tdata[63:48]);
                    beat_cnt <= s_axis_tlast ? 2'd0 : 2'd2;
                end else begin
                    // Beat 2: commit frame (assemble 10-bit symbol_id from {Beat2[22:16], Beat0[10:8]})
                    beat_cnt      <= 2'd0;
                    out_symbol_id <= {s_axis_tdata[22:16], r_sym_id};
                    out_ptp_ts_ns <= r_ptp_ts;

                    if (s_axis_tlast) begin
                        case (r_msg_type)
                            MSG_MD_TICK: begin
                                md_valid            <= 1'b1;
                                md_bid_px           <= r_f0;
                                md_bid_qty          <= r_f1;
                                md_ask_px           <= r_f2;
                                md_ask_qty          <= r_f3;
                                md_trade_signed_qty <= r_f4;
                                md_order_qty        <= r_f5;
                                md_lead_mid         <= r_f6;
                                md_liq_signed       <= signed'(s_axis_tdata[15:0]);
                            end
                            MSG_CLI_NEW_ORD: begin
                                cli_new_valid <= 1'b1;
                                cli_side      <= r_side;
                                cli_order_id  <= {unsigned'(r_f1), unsigned'(r_f0)};
                                cli_price     <= r_f2;
                                cli_qty       <= r_f3;
                            end
                            MSG_CLI_CXL_ORD: begin
                                cli_cxl_valid <= 1'b1;
                                cli_side      <= r_side;
                                cli_order_id  <= {unsigned'(r_f1), unsigned'(r_f0)};
                            end
                            MSG_EXCH_RPT: begin
                                exch_rpt_valid    <= 1'b1;
                                exch_rpt_type     <= r_sub_type;
                                exch_rpt_side     <= r_side;
                                exch_rpt_order_id <= {unsigned'(r_f1), unsigned'(r_f0)};
                                exch_rpt_fill_qty <= r_f3;
                            end
                            default: ;
                        endcase
                    end
                end
            end
        end
    end

endmodule
