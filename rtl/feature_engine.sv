module feature_engine
    import nanowire_pkg::*;
(
    input  logic               clk,
    input  logic               rst_n,

    // From Stage 1 (LOB)
    input  logic               s1_valid,
    input  logic signed [15:0] s1_bid_px,
    input  logic signed [15:0] s1_bid_qty,
    input  logic signed [15:0] s1_ask_px,
    input  logic signed [15:0] s1_ask_qty,
    input  logic signed [15:0] s1_mid_px,
    input  logic signed [15:0] s1_mid_delta,
    input  logic signed [15:0] s1_trade_sq,
    input  logic signed [15:0] s1_order_qty,
    input  logic               s1_kill_switch,
    input  logic [1:0]         s1_sim_fill,
    input  logic signed [15:0] s1_lead_mid,
    input  logic signed [15:0] s1_liq_signed,

    // Stage 2 Registered Output (6 divider-free features)
    output logic               s2_valid,
    output logic signed [15:0] s2_f0_spread,
    output logic signed [15:0] s2_f1_imbalance,
    output logic signed [15:0] s2_f2_ofi,
    output logic signed [15:0] s2_f3_vol,
    output logic signed [15:0] s2_f4_lead_delta,
    output logic signed [15:0] s2_f5_liq_impulse,
    output logic signed [15:0] s2_bid_px,
    output logic signed [15:0] s2_ask_px,
    output logic signed [15:0] s2_mid_px,
    output logic signed [15:0] s2_order_qty,
    output logic               s2_kill_switch,
    output logic [1:0]         s2_sim_fill
);

    logic signed [31:0] ofi_acc, vol_acc, liq_acc;
    logic signed [31:0] ofi_next_w, vol_next_w, liq_next_w;
    logic signed [31:0] spread_w, imb_w, lead_delta_w;

    always_comb begin
        spread_w     = 32'(s1_ask_px) - 32'(s1_bid_px);
        imb_w        = 32'(s1_bid_qty) - 32'(s1_ask_qty);
        ofi_next_w   = ofi_acc - (ofi_acc >>> 2) + 32'(s1_trade_sq);
        vol_next_w   = vol_acc - (vol_acc >>> 2) + 32'(s1_mid_delta);
        liq_next_w   = liq_acc - (liq_acc >>> 2) + 32'(s1_liq_signed);
        lead_delta_w = (s1_lead_mid == 16'sd0) ? 32'sd0 : (32'(s1_lead_mid) - 32'(s1_mid_px));
    end

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            ofi_acc           <= 32'sd0;
            vol_acc           <= 32'sd0;
            liq_acc           <= 32'sd0;
            s2_valid          <= 1'b0;
            s2_f0_spread      <= 16'sd0;
            s2_f1_imbalance   <= 16'sd0;
            s2_f2_ofi         <= 16'sd0;
            s2_f3_vol         <= 16'sd0;
            s2_f4_lead_delta  <= 16'sd0;
            s2_f5_liq_impulse <= 16'sd0;
            s2_bid_px        <= 16'sd0;
            s2_ask_px        <= 16'sd0;
            s2_mid_px        <= 16'sd0;
            s2_order_qty     <= 16'sd0;
            s2_kill_switch   <= 1'b0;
            s2_sim_fill      <= 2'd0;
        end else begin
            s2_valid         <= s1_valid;
            s2_f0_spread     <= clamp_s16(spread_w);
            s2_f1_imbalance  <= clamp_s16(imb_w);
            s2_f2_ofi        <= clamp_s16(ofi_next_w);
            s2_f3_vol        <= clamp_s16(vol_next_w);
            s2_f4_lead_delta  <= clamp_s16(lead_delta_w);
            s2_f5_liq_impulse <= clamp_s16(liq_next_w);
            s2_bid_px         <= s1_bid_px;
            s2_ask_px         <= s1_ask_px;
            s2_mid_px         <= s1_mid_px;
            s2_order_qty      <= s1_order_qty;
            s2_kill_switch    <= s1_kill_switch;
            s2_sim_fill       <= s1_sim_fill;
            if (s1_valid) begin
                ofi_acc <= ofi_next_w;
                vol_acc <= vol_next_w;
                liq_acc <= liq_next_w;
            end
        end
    end

endmodule
