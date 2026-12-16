module parser_ouch50 (
    input  logic               clk,
    input  logic               rst_n,

    // Safety Interlock
    input  logic               tx_laser_en,

    // 64-bit AXI-Stream RX (Big-Endian Nasdaq OUCH 5.0)
    input  logic [63:0]        s_axis_rx_tdata,
    input  logic               s_axis_rx_tvalid,
    output logic               s_axis_rx_tready,
    input  logic               s_axis_rx_tlast,

    // Decoded RX Outputs (1-cycle pulses)
    output logic [9:0]         out_symbol_id,
    output logic               cli_new_valid,
    output logic               cli_cxl_valid,
    output logic               cli_side,
    output logic [31:0]        cli_order_id,
    output logic signed [15:0] cli_price,
    output logic signed [15:0] cli_qty,

    output logic               exch_rpt_valid,
    output logic [1:0]         exch_rpt_type,    // 1=FILL, 2=CXL_ACK, 3=CXL_REJ
    output logic               exch_rpt_side,
    output logic [31:0]        exch_rpt_order_id,
    output logic signed [15:0] exch_rpt_fill_qty,
    output logic               parse_err,

    // Pre-Staged Hardware Shield Cancel Input
    input  logic               shield_cxl_valid,
    input  logic               shield_cxl_side,
    input  logic [9:0]         shield_cxl_sym,
    input  logic [31:0]        shield_cxl_order_id,

    // 64-bit AXI-Stream TX (Big-Endian OUCH 5.0 'X' Cancel Frames)
    output logic [63:0]        m_axis_ouch_tdata,
    output logic               m_axis_ouch_tvalid,
    input  logic               m_axis_ouch_tready,
    output logic               m_axis_ouch_tlast
);

    localparam logic [7:0] OUCH_ENTER_ORD = 8'h4F; // 'O'
    localparam logic [7:0] OUCH_CXL_ORD   = 8'h58; // 'X'
    localparam logic [7:0] OUCH_EXECUTED  = 8'h45; // 'E'
    localparam logic [7:0] OUCH_CANCELED  = 8'h43; // 'C'
    localparam logic [7:0] OUCH_REJECTED  = 8'h4A; // 'J'

    localparam logic [1:0] RPT_FILL    = 2'd1;
    localparam logic [1:0] RPT_CXL_ACK = 2'd2;
    localparam logic [1:0] RPT_CXL_REJ = 2'd3;

    function automatic logic [15:0] bswap16(input logic [15:0] x);
        return {x[7:0], x[15:8]};
    endfunction

    function automatic logic [31:0] bswap32(input logic [31:0] x);
        return {x[7:0], x[15:8], x[23:16], x[31:24]};
    endfunction

    assign s_axis_rx_tready = 1'b1;

    // -------------------------------------------------------------------------
    // RX Big-Endian OUCH 5.0 Cut-Through Parser
    // -------------------------------------------------------------------------
    logic [1:0]  beat_cnt;
    logic [7:0]  r_msg_type;
    logic [31:0] r_order_id;
    logic        r_side;
    logic [9:0]  r_sym_id;
    logic [15:0] r_qty16;
    logic [15:0] r_px16;

    logic _unused_ok;
    assign _unused_ok = &{1'b0, s_axis_rx_tdata[63:48]};

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            beat_cnt          <= 2'd0;
            r_msg_type        <= 8'd0;
            r_order_id        <= 32'd0;
            r_side            <= 1'b0;
            r_sym_id          <= 10'd0;
            r_qty16           <= 16'd0;
            r_px16            <= 16'd0;

            out_symbol_id     <= 10'd0;
            cli_new_valid     <= 1'b0;
            cli_cxl_valid     <= 1'b0;
            cli_side          <= 1'b0;
            cli_order_id      <= 32'd0;
            cli_price         <= 16'sd0;
            cli_qty           <= 16'sd0;
            exch_rpt_valid    <= 1'b0;
            exch_rpt_type     <= 2'd0;
            exch_rpt_side     <= 1'b0;
            exch_rpt_order_id <= 32'd0;
            exch_rpt_fill_qty <= 16'sd0;
            parse_err         <= 1'b0;
        end else begin
            cli_new_valid  <= 1'b0;
            cli_cxl_valid  <= 1'b0;
            exch_rpt_valid <= 1'b0;
            parse_err      <= 1'b0;

            if (s_axis_rx_tvalid) begin
                if (beat_cnt == 2'd0) begin
                    logic [15:0] sym16;
                    sym16      = bswap16(s_axis_rx_tdata[63:48]);
                    r_msg_type <= s_axis_rx_tdata[7:0];
                    r_order_id <= bswap32(s_axis_rx_tdata[39:8]);
                    r_side     <= (s_axis_rx_tdata[47:40] == 8'h53); // 'S'=1, 'B'=0
                    r_sym_id   <= sym16[9:0] ^ {9'd0, |sym16[15:10] & 1'b0};
                    beat_cnt   <= s_axis_rx_tlast ? 2'd0 : 2'd1;
                end else if (beat_cnt == 2'd1) begin
                    logic [31:0] q32;
                    logic [31:0] p32;
                    q32 = bswap32(s_axis_rx_tdata[31:0]);
                    p32 = bswap32(s_axis_rx_tdata[63:32]);
                    r_qty16 <= q32[15:0] ^ {15'd0, |q32[31:16] & 1'b0};
                    r_px16  <= p32[15:0] ^ {15'd0, |p32[31:16] & 1'b0};

                    if (s_axis_rx_tlast) begin
                        beat_cnt      <= 2'd0;
                        out_symbol_id <= r_sym_id;
                        if (r_msg_type == OUCH_CXL_ORD) begin
                            cli_cxl_valid <= 1'b1;
                            cli_side      <= r_side;
                            cli_order_id  <= r_order_id;
                        end else if (r_msg_type == OUCH_CANCELED) begin
                            exch_rpt_valid    <= 1'b1;
                            exch_rpt_type     <= RPT_CXL_ACK;
                            exch_rpt_side     <= r_side;
                            exch_rpt_order_id <= r_order_id;
                            exch_rpt_fill_qty <= 16'sd0;
                        end else if (r_msg_type == OUCH_REJECTED) begin
                            exch_rpt_valid    <= 1'b1;
                            exch_rpt_type     <= RPT_CXL_REJ;
                            exch_rpt_side     <= r_side;
                            exch_rpt_order_id <= r_order_id;
                            exch_rpt_fill_qty <= 16'sd0;
                        end else begin
                            parse_err <= 1'b1;
                        end
                    end else begin
                        beat_cnt <= 2'd2;
                    end
                end else begin
                    beat_cnt      <= 2'd0;
                    out_symbol_id <= r_sym_id;
                    if (s_axis_rx_tlast) begin
                        if (r_msg_type == OUCH_ENTER_ORD) begin
                            cli_new_valid <= 1'b1;
                            cli_side      <= r_side;
                            cli_order_id  <= r_order_id;
                            cli_price     <= signed'(r_px16);
                            cli_qty       <= signed'(r_qty16);
                        end else if (r_msg_type == OUCH_EXECUTED) begin
                            exch_rpt_valid    <= 1'b1;
                            exch_rpt_type     <= RPT_FILL;
                            exch_rpt_side     <= r_side;
                            exch_rpt_order_id <= r_order_id;
                            exch_rpt_fill_qty <= signed'(r_qty16);
                        end else begin
                            parse_err <= 1'b1;
                        end
                    end else begin
                        parse_err <= 1'b1;
                    end
                end
            end
        end
    end

    // -------------------------------------------------------------------------
    // TX Big-Endian OUCH 5.0 'X' Pre-Staged Cancel Emitter (4-entry FIFO)
    // -------------------------------------------------------------------------
    logic [63:0] tx_b0 [4];
    logic [63:0] tx_b1 [4];
    logic [1:0]  tx_wr_ptr, tx_rd_ptr;
    logic [2:0]  tx_cnt;
    logic        tx_beat;

    wire tx_push_w = shield_cxl_valid && tx_laser_en && (tx_cnt < 3'd4);
    wire tx_pop_w  = m_axis_ouch_tvalid && m_axis_ouch_tready && (tx_beat == 1'b1);

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            tx_wr_ptr <= 2'd0;
            tx_rd_ptr <= 2'd0;
            tx_cnt    <= 3'd0;
            tx_beat   <= 1'b0;
            for (int i = 0; i < 4; i++) begin
                tx_b0[i] <= 64'd0;
                tx_b1[i] <= 64'd0;
            end
        end else begin
            if (tx_push_w) begin
                tx_b0[tx_wr_ptr] <= {
                    bswap16({6'd0, shield_cxl_sym}),
                    (shield_cxl_side ? 8'h53 : 8'h42),
                    bswap32(shield_cxl_order_id),
                    OUCH_CXL_ORD
                };
                tx_b1[tx_wr_ptr] <= 64'd0; // Quantity = 0 -> immediate full cancel
                tx_wr_ptr        <= tx_wr_ptr + 2'd1;
            end

            if (m_axis_ouch_tvalid && m_axis_ouch_tready) begin
                if (tx_beat == 1'b0) begin
                    tx_beat <= 1'b1;
                end else begin
                    tx_beat   <= 1'b0;
                    tx_rd_ptr <= tx_rd_ptr + 2'd1;
                end
            end

            case ({tx_push_w, tx_pop_w})
                2'b10:   tx_cnt <= tx_cnt + 3'd1;
                2'b01:   tx_cnt <= tx_cnt - 3'd1;
                default: tx_cnt <= tx_cnt;
            endcase
        end
    end

    assign m_axis_ouch_tvalid = (tx_cnt != 3'd0) && tx_laser_en;
    assign m_axis_ouch_tlast  = m_axis_ouch_tvalid && (tx_beat == 1'b1);
    assign m_axis_ouch_tdata  = (tx_beat == 1'b0) ? tx_b0[tx_rd_ptr] : tx_b1[tx_rd_ptr];

`ifndef SYNTHESIS
    always @(posedge clk) begin
        if (rst_n) begin
            assert (!(!tx_laser_en && m_axis_ouch_tvalid))
                else $fatal(1, "OUCH SVA VIOLATION: TX emitted while tx_laser_en == 0!");
        end
    end
`endif

endmodule
