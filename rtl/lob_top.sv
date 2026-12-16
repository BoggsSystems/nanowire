module lob_top
    import nanowire_pkg::*;
(
    input  logic               clk,
    input  logic               rst_n,

    // Tick Ingress (Local Venue + Optional Correlated Lead Venue Mid)
    input  logic               tick_valid,
    input  logic signed [15:0] bid_px,
    input  logic signed [15:0] bid_qty,
    input  logic signed [15:0] ask_px,
    input  logic signed [15:0] ask_qty,
    input  logic signed [15:0] trade_signed_qty,
    input  logic signed [15:0] order_qty_in,
    input  logic               kill_switch_in,
    input  logic [1:0]         sim_fill_in,
    input  logic signed [15:0] lead_mid_in,
    input  logic signed [15:0] liq_signed_in,

    // Stage 1 Registered Output
    output logic               s1_valid,
    output logic signed [15:0] s1_bid_px,
    output logic signed [15:0] s1_bid_qty,
    output logic signed [15:0] s1_ask_px,
    output logic signed [15:0] s1_ask_qty,
    output logic signed [15:0] s1_mid_px,
    output logic signed [15:0] s1_mid_delta,
    output logic signed [15:0] s1_trade_sq,
    output logic signed [15:0] s1_order_qty,
    output logic               s1_kill_switch,
    output logic [1:0]         s1_sim_fill,
    output logic signed [15:0] s1_lead_mid,
    output logic signed [15:0] s1_liq_signed
);

    logic signed [15:0] prev_mid_px;
    logic signed [31:0] mid_sum_w;
    logic signed [15:0] mid_next_w;
    logic signed [31:0] mid_diff_w;

    always_comb begin
        mid_sum_w  = 32'(bid_px) + 32'(ask_px);
        mid_next_w = clamp_s16(mid_sum_w >>> 1);
        mid_diff_w = abs_s32(32'(mid_next_w) - 32'(prev_mid_px));
    end

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            prev_mid_px    <= 16'sd0;
            s1_valid       <= 1'b0;
            s1_bid_px      <= 16'sd0;
            s1_bid_qty     <= 16'sd0;
            s1_ask_px      <= 16'sd0;
            s1_ask_qty     <= 16'sd0;
            s1_mid_px      <= 16'sd0;
            s1_mid_delta   <= 16'sd0;
            s1_trade_sq    <= 16'sd0;
            s1_order_qty   <= 16'sd0;
            s1_kill_switch <= 1'b0;
            s1_sim_fill    <= 2'd0;
            s1_lead_mid    <= 16'sd0;
            s1_liq_signed  <= 16'sd0;
        end else begin
            s1_valid       <= tick_valid;
            s1_bid_px      <= bid_px;
            s1_bid_qty     <= bid_qty;
            s1_ask_px      <= ask_px;
            s1_ask_qty     <= ask_qty;
            s1_mid_px      <= mid_next_w;
            s1_mid_delta   <= clamp_s16(mid_diff_w);
            s1_trade_sq    <= trade_signed_qty;
            s1_order_qty   <= order_qty_in;
            s1_kill_switch <= kill_switch_in;
            s1_sim_fill    <= sim_fill_in;
            s1_lead_mid    <= lead_mid_in;
            s1_liq_signed  <= liq_signed_in;
            if (tick_valid) begin
                prev_mid_px <= mid_next_w;
            end
        end
    end

endmodule
