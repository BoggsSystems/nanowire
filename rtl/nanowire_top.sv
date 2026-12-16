module nanowire_top
    import nanowire_pkg::*;
(
    input  logic               clk,
    input  logic               rst_n,

    // Tick Ingress (Single Clock Domain)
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

    // Out-of-Band Control / Ping-Pong SRAM Config & Integrity
    input  logic               cfg_tree_we,
    input  logic               cfg_bank_sel,
    input  logic [1:0]         cfg_tree_idx,
    input  logic [2:0]         cfg_root_feat,
    input  logic signed [15:0] cfg_root_thresh,
    input  logic [2:0]         cfg_left_feat,
    input  logic signed [15:0] cfg_left_thresh,
    input  logic [2:0]         cfg_right_feat,
    input  logic signed [15:0] cfg_right_thresh,
    input  logic signed [15:0] cfg_leaf0,
    input  logic signed [15:0] cfg_leaf1,
    input  logic signed [15:0] cfg_leaf2,
    input  logic signed [15:0] cfg_leaf3,
    input  logic               cfg_bank_commit,
    input  logic [15:0]        cfg_bank_crc,
    input  logic               cfg_bank_swap,
    input  logic               hw_rollback_req,

    input  logic signed [31:0] cfg_max_notional,
    input  logic signed [15:0] cfg_max_pos,
    input  logic signed [15:0] cfg_max_collar,
    input  logic [4:0]         cfg_max_rate,
    input  logic [3:0]         cfg_skew_shift,
    input  logic signed [15:0] cfg_toxic_sell_thresh,
    input  logic signed [15:0] cfg_toxic_buy_thresh,
    input  logic [1:0]         cfg_op_mode,

    // TX Egress (Two-Sided Market Making + Epoch/Rollback Telemetry)
    output logic               tx_valid,
    output logic signed [15:0] tx_ml_score,
    output logic signed [15:0] bid_quote_px,
    output logic signed [15:0] ask_quote_px,
    output logic               bid_quote_valid,
    output logic               ask_quote_valid,
    output logic               cancel_bid,
    output logic               cancel_ask,
    output logic [4:0]         risk_reject_mask,
    output logic signed [15:0] cur_pos_out,
    output logic               tx_bank_epoch,
    output logic               tx_rollback_event,
    output logic               swap_rejected,
    output logic               tx_laser_en,
    output logic               shadow_cancel_bid,
    output logic               shadow_cancel_ask
);

    // Stage 1 -> Stage 2
    logic               s1_valid;
    logic signed [15:0] s1_bid_px, s1_bid_qty, s1_ask_px, s1_ask_qty;
    logic signed [15:0] s1_mid_px, s1_mid_delta, s1_trade_sq, s1_order_qty, s1_lead_mid, s1_liq_signed;
    logic               s1_kill_switch;
    logic [1:0]         s1_sim_fill;

    // Stage 2 -> Stage 3
    logic               s2_valid;
    logic signed [15:0] s2_f0_spread, s2_f1_imbalance, s2_f2_ofi, s2_f3_vol, s2_f4_lead_delta, s2_f5_liq_impulse;
    logic signed [15:0] s2_bid_px, s2_ask_px, s2_mid_px, s2_order_qty;
    logic               s2_kill_switch;
    logic [1:0]         s2_sim_fill;

    // Stage 3 -> Stage 4
    logic               s3_valid;
    logic signed [15:0] s3_ml_score;
    logic signed [15:0] s3_bid_px, s3_ask_px, s3_mid_px, s3_order_qty;
    logic               s3_kill_switch;
    logic [1:0]         s3_sim_fill;
    logic               s3_bank_epoch;
    logic               s3_rollback_event;

    gbdt_tree_t cfg_tree_packed;
    always_comb begin
        cfg_tree_packed.root_feat    = cfg_root_feat;
        cfg_tree_packed.root_thresh  = cfg_root_thresh;
        cfg_tree_packed.left_feat    = cfg_left_feat;
        cfg_tree_packed.left_thresh  = cfg_left_thresh;
        cfg_tree_packed.right_feat   = cfg_right_feat;
        cfg_tree_packed.right_thresh = cfg_right_thresh;
        cfg_tree_packed.leaf0        = cfg_leaf0;
        cfg_tree_packed.leaf1        = cfg_leaf1;
        cfg_tree_packed.leaf2        = cfg_leaf2;
        cfg_tree_packed.leaf3        = cfg_leaf3;
    end

    lob_top u_lob (
        .clk              (clk),
        .rst_n            (rst_n),
        .tick_valid       (tick_valid),
        .bid_px           (bid_px),
        .bid_qty          (bid_qty),
        .ask_px           (ask_px),
        .ask_qty          (ask_qty),
        .trade_signed_qty (trade_signed_qty),
        .order_qty_in     (order_qty_in),
        .kill_switch_in   (kill_switch_in),
        .sim_fill_in      (sim_fill_in),
        .lead_mid_in      (lead_mid_in),
        .liq_signed_in    (liq_signed_in),
        .s1_valid         (s1_valid),
        .s1_bid_px        (s1_bid_px),
        .s1_bid_qty       (s1_bid_qty),
        .s1_ask_px        (s1_ask_px),
        .s1_ask_qty       (s1_ask_qty),
        .s1_mid_px        (s1_mid_px),
        .s1_mid_delta     (s1_mid_delta),
        .s1_trade_sq      (s1_trade_sq),
        .s1_order_qty     (s1_order_qty),
        .s1_kill_switch   (s1_kill_switch),
        .s1_sim_fill      (s1_sim_fill),
        .s1_lead_mid      (s1_lead_mid),
        .s1_liq_signed    (s1_liq_signed)
    );

    feature_engine u_feat (
        .clk               (clk),
        .rst_n             (rst_n),
        .s1_valid          (s1_valid),
        .s1_bid_px         (s1_bid_px),
        .s1_bid_qty        (s1_bid_qty),
        .s1_ask_px         (s1_ask_px),
        .s1_ask_qty        (s1_ask_qty),
        .s1_mid_px         (s1_mid_px),
        .s1_mid_delta      (s1_mid_delta),
        .s1_trade_sq       (s1_trade_sq),
        .s1_order_qty      (s1_order_qty),
        .s1_kill_switch    (s1_kill_switch),
        .s1_sim_fill       (s1_sim_fill),
        .s1_lead_mid       (s1_lead_mid),
        .s1_liq_signed     (s1_liq_signed),
        .s2_valid          (s2_valid),
        .s2_f0_spread      (s2_f0_spread),
        .s2_f1_imbalance   (s2_f1_imbalance),
        .s2_f2_ofi         (s2_f2_ofi),
        .s2_f3_vol         (s2_f3_vol),
        .s2_f4_lead_delta  (s2_f4_lead_delta),
        .s2_f5_liq_impulse (s2_f5_liq_impulse),
        .s2_bid_px         (s2_bid_px),
        .s2_ask_px       (s2_ask_px),
        .s2_mid_px       (s2_mid_px),
        .s2_order_qty    (s2_order_qty),
        .s2_kill_switch  (s2_kill_switch),
        .s2_sim_fill     (s2_sim_fill)
    );

    gbdt_inference u_gbdt (
        .clk               (clk),
        .rst_n             (rst_n),
        .cfg_tree_we       (cfg_tree_we),
        .cfg_bank_sel      (cfg_bank_sel),
        .cfg_tree_idx      (cfg_tree_idx),
        .cfg_tree_data     (cfg_tree_packed),
        .cfg_bank_commit   (cfg_bank_commit),
        .cfg_bank_crc      (cfg_bank_crc),
        .cfg_bank_swap     (cfg_bank_swap),
        .hw_rollback_req   (hw_rollback_req),
        .s2_valid          (s2_valid),
        .s2_f0_spread      (s2_f0_spread),
        .s2_f1_imbalance   (s2_f1_imbalance),
        .s2_f2_ofi         (s2_f2_ofi),
        .s2_f3_vol         (s2_f3_vol),
        .s2_f4_lead_delta  (s2_f4_lead_delta),
        .s2_f5_liq_impulse (s2_f5_liq_impulse),
        .s2_bid_px         (s2_bid_px),
        .s2_ask_px         (s2_ask_px),
        .s2_mid_px         (s2_mid_px),
        .s2_order_qty      (s2_order_qty),
        .s2_kill_switch    (s2_kill_switch),
        .s2_sim_fill       (s2_sim_fill),
        .s3_valid          (s3_valid),
        .s3_ml_score       (s3_ml_score),
        .s3_bid_px         (s3_bid_px),
        .s3_ask_px         (s3_ask_px),
        .s3_mid_px         (s3_mid_px),
        .s3_order_qty      (s3_order_qty),
        .s3_kill_switch    (s3_kill_switch),
        .s3_sim_fill       (s3_sim_fill),
        .s3_bank_epoch     (s3_bank_epoch),
        .s3_rollback_event (s3_rollback_event),
        .swap_rejected     (swap_rejected)
    );

    risk_gate u_risk (
        .clk                   (clk),
        .rst_n                 (rst_n),
        .cfg_max_notional      (cfg_max_notional),
        .cfg_max_pos           (cfg_max_pos),
        .cfg_max_collar        (cfg_max_collar),
        .cfg_max_rate          (cfg_max_rate),
        .cfg_skew_shift        (cfg_skew_shift),
        .cfg_toxic_sell_thresh (cfg_toxic_sell_thresh),
        .cfg_toxic_buy_thresh  (cfg_toxic_buy_thresh),
        .cfg_op_mode           (cfg_op_mode),
        .s3_valid              (s3_valid),
        .s3_ml_score           (s3_ml_score),
        .s3_bid_px             (s3_bid_px),
        .s3_ask_px             (s3_ask_px),
        .s3_mid_px             (s3_mid_px),
        .s3_order_qty          (s3_order_qty),
        .s3_kill_switch        (s3_kill_switch),
        .s3_sim_fill           (s3_sim_fill),
        .s3_bank_epoch         (s3_bank_epoch),
        .s3_rollback_event     (s3_rollback_event),
        .ext_pos_in            (16'sd0),
        .tx_valid              (tx_valid),
        .tx_ml_score           (tx_ml_score),
        .bid_quote_px          (bid_quote_px),
        .ask_quote_px          (ask_quote_px),
        .bid_quote_valid       (bid_quote_valid),
        .ask_quote_valid       (ask_quote_valid),
        .cancel_bid            (cancel_bid),
        .cancel_ask            (cancel_ask),
        .risk_reject_mask      (risk_reject_mask),
        .cur_pos_out           (cur_pos_out),
        .tx_bank_epoch         (tx_bank_epoch),
        .tx_rollback_event     (tx_rollback_event),
        .tx_laser_en           (tx_laser_en),
        .shadow_cancel_bid     (shadow_cancel_bid),
        .shadow_cancel_ask     (shadow_cancel_ask)
    );

endmodule
