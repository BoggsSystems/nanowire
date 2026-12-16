module order_tracker
    import nanowire_pkg::*;
(
    input  logic               clk,
    input  logic               rst_n,
    input  logic               session_reset,

    // Client Order Ingress (Bid=0, Ask=1)
    input  logic               cli_new_valid,
    input  logic               cli_new_side,
    input  logic [31:0]        cli_new_order_id,
    input  logic signed [15:0] cli_new_price,
    input  logic signed [15:0] cli_new_qty,

    input  logic               cli_cxl_valid,
    input  logic               cli_cxl_side,
    input  logic [31:0]        cli_cxl_order_id,

    // Exchange Execution Report Ingress
    input  logic               exch_rpt_valid,
    input  logic [1:0]         exch_rpt_type,     // 1=FILL, 2=CXL_ACK, 3=CXL_REJ
    input  logic               exch_rpt_side,
    input  logic [31:0]        exch_rpt_order_id,
    input  logic signed [15:0] exch_rpt_fill_qty,

    // Nanowire AI Shield Triggers
    input  logic               shield_cancel_bid,
    input  logic               shield_cancel_ask,

    // Hardware Pre-Staged Cancel Egress & Host Sync Telemetry
    output logic               tx_hw_cxl_valid,
    output logic               tx_hw_cxl_side,
    output logic [63:0]        tx_hw_cxl_frame,
    output logic [31:0]        tx_hw_cxl_seq,
    output logic [31:0]        tcp_seq_offset,
    output logic               cli_notify_valid,
    output logic               absorb_cxl_rej,
    output logic               forward_to_client,
    output logic signed [15:0] cur_pos,
    output logic [1:0]         bid_state,
    output logic [1:0]         ask_state,
    output logic signed [15:0] bid_leaves_qty,
    output logic signed [15:0] ask_leaves_qty,
    output logic [15:0]        race_absorbed_cnt
);

    localparam logic [1:0] ORD_EMPTY       = 2'd0;
    localparam logic [1:0] ORD_LIVE        = 2'd1;
    localparam logic [1:0] ORD_PENDING_CXL = 2'd2;

    localparam logic [1:0] RPT_FILL    = 2'd1;
    localparam logic [1:0] RPT_CXL_ACK = 2'd2;
    localparam logic [1:0] RPT_CXL_REJ = 2'd3;

    // 2 Resting Slots: [0]=Bid, [1]=Ask
    logic [1:0]         slot_state [2];
    logic [31:0]        slot_order_id [2];
    logic signed [15:0] slot_leaves_qty [2];
    logic [63:0]        slot_cxl_frame [2];
    logic [31:0]        last_hw_cxl_id [2];

    logic               fire_bid_w, fire_ask_w;
    logic               rpt_matches_hw_cxl_w;
    logic               absorb_w, forward_w;

    assign bid_state      = slot_state[0];
    assign ask_state      = slot_state[1];
    assign bid_leaves_qty = slot_leaves_qty[0];
    assign ask_leaves_qty = slot_leaves_qty[1];

    always_comb begin
        // Only fire hardware cancel if slot is ORD_LIVE and not being filled/cleared on same cycle
        fire_bid_w = shield_cancel_bid && (slot_state[0] == ORD_LIVE) &&
                     !(exch_rpt_valid && exch_rpt_side == 1'b0 && exch_rpt_order_id == slot_order_id[0]);
        fire_ask_w = shield_cancel_ask && (slot_state[1] == ORD_LIVE) &&
                     !(exch_rpt_valid && exch_rpt_side == 1'b1 && exch_rpt_order_id == slot_order_id[1]);

        rpt_matches_hw_cxl_w = (exch_rpt_order_id == last_hw_cxl_id[exch_rpt_side]) &&
                               (exch_rpt_order_id != 32'd0);
        absorb_w  = exch_rpt_valid && (exch_rpt_type == RPT_CXL_REJ) && rpt_matches_hw_cxl_w;
        forward_w = exch_rpt_valid && !absorb_w;
    end

    always_ff @(posedge clk) begin
        if (!rst_n || session_reset) begin
            for (int s = 0; s < 2; s++) begin
                slot_state[s]      <= ORD_EMPTY;
                slot_order_id[s]   <= 32'd0;
                slot_leaves_qty[s] <= 16'sd0;
                slot_cxl_frame[s]  <= 64'd0;
                last_hw_cxl_id[s]  <= 32'd0;
            end
            tx_hw_cxl_valid   <= 1'b0;
            tx_hw_cxl_side    <= 1'b0;
            tx_hw_cxl_frame   <= 64'd0;
            tx_hw_cxl_seq     <= 32'd0;
            tcp_seq_offset    <= 32'd0;
            cli_notify_valid  <= 1'b0;
            absorb_cxl_rej    <= 1'b0;
            forward_to_client <= 1'b0;
            if (!rst_n) begin
                cur_pos           <= 16'sd0;
                race_absorbed_cnt <= 16'd0;
            end
        end else begin
            tx_hw_cxl_valid   <= 1'b0;
            cli_notify_valid  <= 1'b0;
            absorb_cxl_rej    <= absorb_w;
            forward_to_client <= forward_w;

            // 1. Client New Order: Chamber pre-staged cancel frame in BRAM slot
            if (cli_new_valid) begin
                slot_state[cli_new_side]      <= ORD_LIVE;
                slot_order_id[cli_new_side]   <= cli_new_order_id;
                slot_leaves_qty[cli_new_side] <= cli_new_qty;
                slot_cxl_frame[cli_new_side]  <= {15'h434E, cli_new_price, cli_new_side, cli_new_order_id};
            end

            // 2. Client-Initiated Cancel: Disarm slot
            if (cli_cxl_valid && (slot_state[cli_cxl_side] != ORD_EMPTY) &&
                (slot_order_id[cli_cxl_side] == cli_cxl_order_id)) begin
                slot_state[cli_cxl_side]      <= ORD_EMPTY;
                slot_leaves_qty[cli_cxl_side] <= 16'sd0;
            end

            // 3. Exchange Execution Reports (Fills, Cancel Acks, Race Cancel Rejects)
            if (exch_rpt_valid) begin
                if (exch_rpt_type == RPT_FILL && (slot_state[exch_rpt_side] != ORD_EMPTY) &&
                    (slot_order_id[exch_rpt_side] == exch_rpt_order_id)) begin
                    if (exch_rpt_side == 1'b0) begin
                        cur_pos <= clamp_s16(32'(cur_pos) + 32'(exch_rpt_fill_qty));
                    end else begin
                        cur_pos <= clamp_s16(32'(cur_pos) - 32'(exch_rpt_fill_qty));
                    end
                    if (exch_rpt_fill_qty >= slot_leaves_qty[exch_rpt_side]) begin
                        slot_state[exch_rpt_side]      <= ORD_EMPTY;
                        slot_leaves_qty[exch_rpt_side] <= 16'sd0;
                    end else begin
                        slot_leaves_qty[exch_rpt_side] <= slot_leaves_qty[exch_rpt_side] - exch_rpt_fill_qty;
                    end
                end else if (exch_rpt_type == RPT_CXL_ACK &&
                             (slot_order_id[exch_rpt_side] == exch_rpt_order_id)) begin
                    slot_state[exch_rpt_side]      <= ORD_EMPTY;
                    slot_leaves_qty[exch_rpt_side] <= 16'sd0;
                end else if (absorb_w) begin
                    race_absorbed_cnt <= race_absorbed_cnt + 16'd1;
                    if (slot_order_id[exch_rpt_side] == exch_rpt_order_id) begin
                        slot_state[exch_rpt_side] <= ORD_EMPTY;
                    end
                end
            end

            // 4. Nanowire AI Shield: Fire Pre-Staged Cancel in 1 Cycle
            if (fire_bid_w) begin
                slot_state[0]     <= ORD_PENDING_CXL;
                last_hw_cxl_id[0] <= slot_order_id[0];
                tx_hw_cxl_valid   <= 1'b1;
                tx_hw_cxl_side    <= 1'b0;
                tx_hw_cxl_frame   <= slot_cxl_frame[0];
                tx_hw_cxl_seq     <= tcp_seq_offset + 32'd1;
                tcp_seq_offset    <= tcp_seq_offset + 32'd1;
                cli_notify_valid  <= 1'b1;
            end else if (fire_ask_w) begin
                slot_state[1]     <= ORD_PENDING_CXL;
                last_hw_cxl_id[1] <= slot_order_id[1];
                tx_hw_cxl_valid   <= 1'b1;
                tx_hw_cxl_side    <= 1'b1;
                tx_hw_cxl_frame   <= slot_cxl_frame[1];
                tx_hw_cxl_seq     <= tcp_seq_offset + 32'd1;
                tcp_seq_offset    <= tcp_seq_offset + 32'd1;
                cli_notify_valid  <= 1'b1;
            end

            // Inline Formal / SVA Safety Invariants
`ifndef SYNTHESIS
            assert (!(fire_bid_w && (slot_state[0] != ORD_LIVE)))
                else $fatal(1, "SVA VIOLATION: Hardware cancel fired on non-LIVE Bid!");
            assert (!(fire_ask_w && (slot_state[1] != ORD_LIVE)))
                else $fatal(1, "SVA VIOLATION: Hardware cancel fired on non-LIVE Ask!");
            assert (!(absorb_w && forward_w))
                else $fatal(1, "SVA VIOLATION: Absorbed race CXL_REJ leaked to client!");
`endif
        end
    end

endmodule
