module parser_sbe (
    input  logic               clk,
    input  logic               rst_n,

    // 64-bit AXI-Stream RX (Little-Endian SBE Wire Frame, 4 beats = 32 bytes)
    input  logic [63:0]        s_axis_tdata,
    input  logic               s_axis_tvalid,
    output logic               s_axis_tready,
    input  logic               s_axis_tlast,

    // Hardware PTP Timestamp
    input  logic [63:0]        ptp_ts_ns,

    // Decoded Cut-Through Outputs (1-cycle pulses)
    output logic               md_valid,
    output logic               parse_err,
    output logic [1:0]         venue_type,     // 1=CME_MDP3, 2=BINANCE_SBE, 3=BINANCE_LIQ
    output logic [9:0]         symbol_id_out,
    output logic [63:0]        ptp_ts_out,
    output logic [63:0]        exch_ts_out,
    output logic signed [15:0] bid_px,
    output logic signed [15:0] bid_qty,
    output logic signed [15:0] ask_px,
    output logic signed [15:0] ask_qty,
    output logic signed [15:0] trade_signed_qty,
    output logic signed [15:0] lead_mid,
    output logic signed [15:0] liq_signed
);

    localparam logic [15:0] TMPL_CME_MDP3_BOOK = 16'd46;
    localparam logic [15:0] TMPL_CME_MDP3_INC  = 16'd32;
    localparam logic [15:0] TMPL_BINANCE_BBA   = 16'd10001;
    localparam logic [15:0] TMPL_BINANCE_LIQ   = 16'd10002;

    assign s_axis_tready = 1'b1;

    logic [1:0]         beat_cnt;
    logic [1:0]         r_venue;
    logic               r_bad_tmpl;
    logic [63:0]        r_ptp_ts;
    logic [63:0]        r_exch_ts;
    logic [9:0]         r_sym_id;
    logic signed [15:0] r_bid_px, r_bid_qty, r_ask_px;

    logic _unused_ok;
    assign _unused_ok = &{1'b0, s_axis_tdata[15:10]};

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            beat_cnt         <= 2'd0;
            r_venue          <= 2'd0;
            r_bad_tmpl       <= 1'b0;
            r_ptp_ts         <= 64'd0;
            r_exch_ts        <= 64'd0;
            r_sym_id         <= 10'd0;
            r_bid_px         <= 16'sd0;
            r_bid_qty        <= 16'sd0;
            r_ask_px         <= 16'sd0;

            md_valid         <= 1'b0;
            parse_err        <= 1'b0;
            venue_type       <= 2'd0;
            symbol_id_out    <= 10'd0;
            ptp_ts_out       <= 64'd0;
            exch_ts_out      <= 64'd0;
            bid_px           <= 16'sd0;
            bid_qty          <= 16'sd0;
            ask_px           <= 16'sd0;
            ask_qty          <= 16'sd0;
            trade_signed_qty <= 16'sd0;
            lead_mid         <= 16'sd0;
            liq_signed       <= 16'sd0;
        end else begin
            md_valid  <= 1'b0;
            parse_err <= 1'b0;

            if (s_axis_tvalid) begin
                case (beat_cnt)
                    2'd0: begin
                        // SBE Header: [15:0]=blockLength, [31:16]=templateId, [47:32]=schemaId, [63:48]=version
                        logic [15:0] tmpl_id;
                        logic [15:0] blk_len;
                        tmpl_id  = s_axis_tdata[31:16];
                        blk_len  = s_axis_tdata[15:0];
                        r_ptp_ts <= ptp_ts_ns;

                        if (blk_len == 16'd0) begin
                            r_venue    <= 2'd0;
                            r_bad_tmpl <= 1'b1;
                        end else if (tmpl_id == TMPL_CME_MDP3_BOOK || tmpl_id == TMPL_CME_MDP3_INC) begin
                            r_venue    <= 2'd1;
                            r_bad_tmpl <= 1'b0;
                        end else if (tmpl_id == TMPL_BINANCE_BBA) begin
                            r_venue    <= 2'd2;
                            r_bad_tmpl <= 1'b0;
                        end else if (tmpl_id == TMPL_BINANCE_LIQ) begin
                            r_venue    <= 2'd3;
                            r_bad_tmpl <= 1'b0;
                        end else begin
                            r_venue    <= 2'd0;
                            r_bad_tmpl <= 1'b1;
                        end
                        beat_cnt <= s_axis_tlast ? 2'd0 : 2'd1;
                    end
                    2'd1: begin
                        r_exch_ts <= s_axis_tdata;
                        beat_cnt  <= s_axis_tlast ? 2'd0 : 2'd2;
                    end
                    2'd2: begin
                        r_sym_id  <= s_axis_tdata[9:0];
                        r_bid_px  <= signed'(s_axis_tdata[31:16]);
                        r_bid_qty <= signed'(s_axis_tdata[47:32]);
                        r_ask_px  <= signed'(s_axis_tdata[63:48]);
                        beat_cnt  <= s_axis_tlast ? 2'd0 : 2'd3;
                    end
                    2'd3: begin
                        beat_cnt <= 2'd0;
                        if (s_axis_tlast) begin
                            if (r_bad_tmpl) begin
                                parse_err <= 1'b1;
                            end else begin
                                md_valid         <= 1'b1;
                                venue_type       <= r_venue;
                                symbol_id_out    <= r_sym_id;
                                ptp_ts_out       <= r_ptp_ts;
                                exch_ts_out      <= r_exch_ts;
                                bid_px           <= r_bid_px;
                                bid_qty          <= r_bid_qty;
                                ask_px           <= r_ask_px;
                                ask_qty          <= signed'(s_axis_tdata[15:0]);
                                trade_signed_qty <= signed'(s_axis_tdata[31:16]);
                                lead_mid         <= signed'(s_axis_tdata[47:32]);
                                liq_signed       <= signed'(s_axis_tdata[63:48]);
                            end
                        end else begin
                            parse_err <= 1'b1;
                        end
                    end
                endcase
            end
        end
    end

endmodule
