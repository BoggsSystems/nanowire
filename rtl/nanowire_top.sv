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

    // Out-of-Band Control / Ping-Pong SRAM Config
    input  logic               cfg_tree_we,
    input  logic               cfg_bank_sel,
    input  logic [1:0]         cfg_tree_idx,
    input  logic [1:0]         cfg_root_feat,
    input  logic signed [15:0] cfg_root_thresh,
    input  logic [1:0]         cfg_left_feat,
    input  logic signed [15:0] cfg_left_thresh,
    input  logic [1:0]         cfg_right_feat,
    input  logic signed [15:0] cfg_right_thresh,
    input  logic signed [15:0] cfg_leaf0,
    input  logic signed [15:0] cfg_leaf1,
    input  logic signed [15:0] cfg_leaf2,
    input  logic signed [15:0] cfg_leaf3,
    input  logic               cfg_bank_swap,

    input  logic signed [15:0] cfg_cancel_thresh,
    input  logic signed [15:0] cfg_fire_thresh,
    input  logic signed [31:0] cfg_max_notional,
    input  logic signed [15:0] cfg_max_pos,
    input  logic signed [15:0] cfg_max_collar,
    input  logic [4:0]         cfg_max_rate,

    // TX Egress
    output logic               tx_valid,
    output logic               tx_order_valid,
    output logic               tx_cancel_valid,
    output logic [1:0]         tx_action,
    output logic               tx_side,
    output logic signed [15:0] tx_price,
    output logic signed [15:0] tx_qty,
    output logic signed [15:0] tx_ml_score,
    output logic [4:0]         risk_reject_mask
);

    // Stage 1 -> Stage 2
    logic               s1_valid;
    logic signed [15:0] s1_bid_px, s1_bid_qty, s1_ask_px, s1_ask_qty;
    logic signed [15:0] s1_mid_px, s1_mid_delta, s1_trade_sq, s1_order_qty;
    logic               s1_kill_switch;

    // Stage 2 -> Stage 3
    logic               s2_valid;
    logic signed [15:0] s2_f0_spread, s2_f1_imbalance, s2_f2_ofi, s2_f3_vol;
    logic signed [15:0] s2_bid_px, s2_ask_px, s2_mid_px, s2_order_qty;
    logic               s2_kill_switch;

    // Stage 3 -> Stage 4
    logic               s3_valid;
    logic signed [15:0] s3_ml_score;
    action_e            s3_action;
    logic               s3_side;
    logic signed [15:0] s3_price, s3_qty, s3_mid_px;
    logic               s3_kill_switch;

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
        .s1_valid         (s1_valid),
        .s1_bid_px        (s1_bid_px),
        .s1_bid_qty       (s1_bid_qty),
        .s1_ask_px        (s1_ask_px),
        .s1_ask_qty       (s1_ask_qty),
        .s1_mid_px        (s1_mid_px),
        .s1_mid_delta     (s1_mid_delta),
        .s1_trade_sq      (s1_trade_sq),
        .s1_order_qty     (s1_order_qty),
        .s1_kill_switch   (s1_kill_switch)
    );

    feature_engine u_feat (
        .clk             (clk),
        .rst_n           (rst_n),
        .s1_valid        (s1_valid),
        .s1_bid_px       (s1_bid_px),
        .s1_bid_qty      (s1_bid_qty),
        .s1_ask_px       (s1_ask_px),
        .s1_ask_qty      (s1_ask_qty),
        .s1_mid_px       (s1_mid_px),
        .s1_mid_delta    (s1_mid_delta),
        .s1_trade_sq     (s1_trade_sq),
        .s1_order_qty    (s1_order_qty),
        .s1_kill_switch  (s1_kill_switch),
        .s2_valid        (s2_valid),
        .s2_f0_spread    (s2_f0_spread),
        .s2_f1_imbalance (s2_f1_imbalance),
        .s2_f2_ofi       (s2_f2_ofi),
        .s2_f3_vol       (s2_f3_vol),
        .s2_bid_px       (s2_bid_px),
        .s2_ask_px       (s2_ask_px),
        .s2_mid_px       (s2_mid_px),
        .s2_order_qty    (s2_order_qty),
        .s2_kill_switch  (s2_kill_switch)
    );

    gbdt_inference u_gbdt (
        .clk               (clk),
        .rst_n             (rst_n),
        .cfg_tree_we       (cfg_tree_we),
        .cfg_bank_sel      (cfg_bank_sel),
        .cfg_tree_idx      (cfg_tree_idx),
        .cfg_tree_data     (cfg_tree_packed),
        .cfg_bank_swap     (cfg_bank_swap),
        .cfg_cancel_thresh (cfg_cancel_thresh),
        .cfg_fire_thresh   (cfg_fire_thresh),
        .s2_valid          (s2_valid),
        .s2_f0_spread      (s2_f0_spread),
        .s2_f1_imbalance   (s2_f1_imbalance),
        .s2_f2_ofi         (s2_f2_ofi),
        .s2_f3_vol         (s2_f3_vol),
        .s2_bid_px         (s2_bid_px),
        .s2_ask_px         (s2_ask_px),
        .s2_mid_px         (s2_mid_px),
        .s2_order_qty      (s2_order_qty),
        .s2_kill_switch    (s2_kill_switch),
        .s3_valid          (s3_valid),
        .s3_ml_score       (s3_ml_score),
        .s3_action         (s3_action),
        .s3_side           (s3_side),
        .s3_price          (s3_price),
        .s3_qty            (s3_qty),
        .s3_mid_px         (s3_mid_px),
        .s3_kill_switch    (s3_kill_switch)
    );

    action_e tx_action_e;
    assign tx_action = tx_action_e;

    risk_gate u_risk (
        .clk              (clk),
        .rst_n            (rst_n),
        .cfg_max_notional (cfg_max_notional),
        .cfg_max_pos      (cfg_max_pos),
        .cfg_max_collar   (cfg_max_collar),
        .cfg_max_rate     (cfg_max_rate),
        .s3_valid         (s3_valid),
        .s3_ml_score      (s3_ml_score),
        .s3_action        (s3_action),
        .s3_side          (s3_side),
        .s3_price         (s3_price),
        .s3_qty           (s3_qty),
        .s3_mid_px        (s3_mid_px),
        .s3_kill_switch   (s3_kill_switch),
        .tx_valid         (tx_valid),
        .tx_order_valid   (tx_order_valid),
        .tx_cancel_valid  (tx_cancel_valid),
        .tx_action        (tx_action_e),
        .tx_side          (tx_side),
        .tx_price         (tx_price),
        .tx_qty           (tx_qty),
        .tx_ml_score      (tx_ml_score),
        .risk_reject_mask (risk_reject_mask)
    );

endmodule
