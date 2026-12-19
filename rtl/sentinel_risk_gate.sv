// Nanowire™ Sentinel — SEC Rule 15c3-5 / MiFID II Pre-Trade Risk Firewall
// Enforces 6 parallel hardware risk invariants across 1,024 client sub-accounts
// using packed synchronous Block RAM (2-stage pipeline, 8 ns @ 250 MHz)
// and emits 0xC3 hardware VETO audit frames.

module sentinel_risk_gate #(
    parameter int MAX_ACCTS = 1024,
    parameter int MAX_SYMS  = 1024
) (
    input  logic               clk,
    input  logic               rst_n,
    input  logic               session_reset,

    // Master Feature Gate & Global Kill
    input  logic               sentinel_en,
    input  logic               global_kill_switch,

    // Account Risk Provisioning (from axi_lite_csr)
    input  logic               cfg_acct_we,
    input  logic [9:0]         cfg_acct_id,
    input  logic               cfg_acct_enabled,
    input  logic               cfg_acct_kill,
    input  logic [15:0]        cfg_acct_max_qty,
    input  logic [15:0]        cfg_acct_max_collar,
    input  logic [15:0]        cfg_acct_max_rate,
    input  logic [31:0]        cfg_acct_max_notional,

    // Live Market Mid-Price Reference Update
    input  logic               md_valid,
    input  logic [9:0]         md_sym_id,
    input  logic signed [15:0] md_bid_px,
    input  logic signed [15:0] md_ask_px,

    // Inbound Client New-Order Stream (from wire_parser)
    input  logic               in_cli_new_valid,
    input  logic [9:0]         in_sym_id,
    input  logic               in_cli_side,
    input  logic [31:0]        in_cli_order_id,
    input  logic signed [15:0] in_cli_price,
    input  logic signed [15:0] in_cli_qty,

    // Exchange Report (for notional release)
    input  logic               exch_rpt_valid,
    input  logic [31:0]        exch_rpt_order_id,
    input  logic signed [15:0] exch_rpt_fill_px,
    input  logic signed [15:0] exch_rpt_fill_qty,

    // Gated Outbound Client Order Stream (-> nanowire_bram_core)
    output logic               out_cli_new_valid,
    output logic [9:0]         out_sym_id,
    output logic               out_cli_side,
    output logic [31:0]        out_cli_order_id,
    output logic signed [15:0] out_cli_price,
    output logic signed [15:0] out_cli_qty,

    // Hardware 0xC3 Veto Telemetry (-> cancel_emitter + CSR counter)
    output logic               veto_valid,
    output logic [9:0]         veto_acct,
    output logic [9:0]         veto_sym,
    output logic [31:0]        veto_oid,
    output logic [5:0]         veto_reason,
    output logic [31:0]        cnt_sentinel_vetos
);

    // Packed Synchronous BRAMs (1 read + 1 write port each)
    // acct_cfg_mem[81:0]   = {max_notional[31:0], max_rate[15:0], max_collar[15:0], max_qty[15:0], kill, enabled}
    // acct_state_mem[47:0] = {rate_cnt[15:0], used_notional[31:0]}
    // sym_mid_mem[16:0]    = {mid_valid, mid_px[15:0]}
    (* ram_style = "block" *) logic [81:0] acct_cfg_mem   [MAX_ACCTS];
    (* ram_style = "block" *) logic [47:0] acct_state_mem [MAX_ACCTS];
    (* ram_style = "block" *) logic [16:0] sym_mid_mem    [MAX_SYMS];

    initial begin
        for (int i = 0; i < MAX_ACCTS; i++) begin
            acct_cfg_mem[i]   = 82'd0;
            acct_state_mem[i] = 48'd0;
        end
        for (int j = 0; j < MAX_SYMS; j++) begin
            sym_mid_mem[j] = 17'd0;
        end
    end

    // Stage 0 Combinational Pre-Compute
    wire [9:0]  acct_id_w   = in_cli_order_id[25:16];
    wire [9:0]  rpt_acct_w  = exch_rpt_order_id[25:16];
    wire [9:0]  st_raddr_w  = in_cli_new_valid ? acct_id_w : rpt_acct_w;

    wire [15:0] ord_qty_u_w = (in_cli_qty   > 16'sd0) ? unsigned'(in_cli_qty)   : 16'd0;
    wire [15:0] ord_px_u_w  = (in_cli_price > 16'sd0) ? unsigned'(in_cli_price) : 16'd0;
    wire [31:0] ord_not_w   = {16'd0, ord_px_u_w} * {16'd0, ord_qty_u_w};

    wire [15:0] rpt_qty_u_w = (exch_rpt_fill_qty > 16'sd0) ? unsigned'(exch_rpt_fill_qty) : 16'd0;
    wire [15:0] rpt_px_u_w  = (exch_rpt_fill_px  > 16'sd0) ? unsigned'(exch_rpt_fill_px)  : 16'd0;
    wire [31:0] rpt_not_w   = {16'd0, rpt_px_u_w} * {16'd0, rpt_qty_u_w};

    wire signed [16:0] md_sum_w = {md_bid_px[15], md_bid_px} + {md_ask_px[15], md_ask_px};
    wire signed [15:0] md_mid_w = md_sum_w[16:1];

    logic _unused_sentinel_ok;
    assign _unused_sentinel_ok = &{1'b0, exch_rpt_order_id[31:26], exch_rpt_order_id[15:0], md_sum_w[0]};

    // Stage 1 Pipeline & BRAM Read Registers
    logic               s1_cli_valid;
    logic [9:0]         s1_sym_id, s1_acct;
    logic               s1_cli_side;
    logic [31:0]        s1_cli_oid;
    logic signed [15:0] s1_cli_price, s1_cli_qty;
    logic [15:0]        s1_ord_qty_u;
    logic [31:0]        s1_ord_not;

    logic               s1_rpt_valid;
    logic [9:0]         s1_rpt_acct;
    logic [31:0]        s1_rpt_not;

    logic [81:0]        s1_cfg_rd;
    logic [47:0]        s1_st_rd;
    logic [16:0]        s1_mid_rd;

    // 1-Entry Write-to-Read Forwarding Bypass for Back-to-Back Cycles
    logic               fwd_st_valid;
    logic [9:0]         fwd_st_acct;
    logic [47:0]        fwd_st_data;

    wire [47:0] eff_cli_st_w = (fwd_st_valid && (fwd_st_acct == s1_acct))     ? fwd_st_data : s1_st_rd;
    wire [47:0] eff_rpt_st_w = (fwd_st_valid && (fwd_st_acct == s1_rpt_acct)) ? fwd_st_data : s1_st_rd;

    wire        s1_enabled_w      = s1_cfg_rd[0];
    wire        s1_kill_w         = s1_cfg_rd[1];
    wire [15:0] s1_max_qty_w      = s1_cfg_rd[17:2];
    wire [15:0] s1_max_collar_w   = s1_cfg_rd[33:18];
    wire [15:0] s1_max_rate_w     = s1_cfg_rd[49:34];
    wire [31:0] s1_max_notional_w = s1_cfg_rd[81:50];

    wire [31:0] s1_used_notional_w = eff_cli_st_w[31:0];
    wire [15:0] s1_rate_cnt_w      = eff_cli_st_w[47:32];

    wire [31:0] s1_rpt_used_w      = eff_rpt_st_w[31:0];
    wire [15:0] s1_rpt_rate_w      = eff_rpt_st_w[47:32];
    wire [31:0] rpt_next_not_w     = (s1_rpt_used_w > s1_rpt_not) ? (s1_rpt_used_w - s1_rpt_not) : 32'd0;

    wire signed [15:0] s1_mid_px_w    = signed'(s1_mid_rd[15:0]);
    wire               s1_mid_valid_w = s1_mid_rd[16];

    wire signed [16:0] px_diff_w = {s1_cli_price[15], s1_cli_price} - {s1_mid_px_w[15], s1_mid_px_w};
    wire [15:0]        px_abs_w  = (px_diff_w < 17'sd0) ? unsigned'(-px_diff_w[15:0]) : unsigned'(px_diff_w[15:0]);

    wire [32:0] next_notional_w = {1'b0, s1_used_notional_w} + {1'b0, s1_ord_not};

    // 6 Parallel SEC 15c3-5 / MiFID II Risk Invariants (evaluated in Stage 1)
    wire veto_kill_w     = global_kill_switch || s1_kill_w;
    wire veto_notional_w = (s1_max_notional_w != 32'd0) && (next_notional_w > {1'b0, s1_max_notional_w});
    wire veto_qty_w      = (s1_max_qty_w != 16'd0)      && (s1_ord_qty_u > s1_max_qty_w);
    wire veto_collar_w   = (s1_max_collar_w != 16'd0)   && s1_mid_valid_w && (px_abs_w > s1_max_collar_w);
    wire veto_rate_w     = (s1_max_rate_w != 16'd0)     && (s1_rate_cnt_w >= s1_max_rate_w);
    wire veto_disabled_w = !s1_enabled_w;

    wire [5:0] reason_w = {
        veto_disabled_w,
        veto_rate_w,
        veto_collar_w,
        veto_qty_w,
        veto_notional_w,
        veto_kill_w
    };
    wire any_veto_w  = sentinel_en && s1_cli_valid && (|reason_w);
    wire cli_pass_w  = sentinel_en && s1_cli_valid && !(|reason_w);

    always_ff @(posedge clk) begin
        if (!rst_n || session_reset) begin
            s1_cli_valid      <= 1'b0;
            s1_sym_id         <= 10'd0;
            s1_acct           <= 10'd0;
            s1_cli_side       <= 1'b0;
            s1_cli_oid        <= 32'd0;
            s1_cli_price      <= 16'sd0;
            s1_cli_qty        <= 16'sd0;
            s1_ord_qty_u      <= 16'd0;
            s1_ord_not        <= 32'd0;
            s1_rpt_valid      <= 1'b0;
            s1_rpt_acct       <= 10'd0;
            s1_rpt_not        <= 32'd0;
            s1_cfg_rd         <= 82'd0;
            s1_st_rd          <= 48'd0;
            s1_mid_rd         <= 17'd0;
            fwd_st_valid      <= 1'b0;
            fwd_st_acct       <= 10'd0;
            fwd_st_data       <= 48'd0;
            out_cli_new_valid <= 1'b0;
            out_sym_id        <= 10'd0;
            out_cli_side      <= 1'b0;
            out_cli_order_id  <= 32'd0;
            out_cli_price     <= 16'sd0;
            out_cli_qty       <= 16'sd0;
            veto_valid        <= 1'b0;
            veto_acct         <= 10'd0;
            veto_sym          <= 10'd0;
            veto_oid          <= 32'd0;
            veto_reason       <= 6'd0;
            if (!rst_n) begin
                cnt_sentinel_vetos <= 32'd0;
            end
        end else begin
            out_cli_new_valid <= 1'b0;
            veto_valid        <= 1'b0;

            // Stage 0: Synchronous BRAM Reads + Pipeline Latch
            s1_cfg_rd     <= acct_cfg_mem[acct_id_w];
            s1_st_rd      <= acct_state_mem[st_raddr_w];
            s1_mid_rd     <= sym_mid_mem[in_sym_id];

            s1_cli_valid  <= in_cli_new_valid;
            s1_sym_id     <= in_sym_id;
            s1_acct       <= acct_id_w;
            s1_cli_side   <= in_cli_side;
            s1_cli_oid    <= in_cli_order_id;
            s1_cli_price  <= in_cli_price;
            s1_cli_qty    <= in_cli_qty;
            s1_ord_qty_u  <= ord_qty_u_w;
            s1_ord_not    <= ord_not_w;

            s1_rpt_valid  <= exch_rpt_valid && !in_cli_new_valid;
            s1_rpt_acct   <= rpt_acct_w;
            s1_rpt_not    <= rpt_not_w;

            // Single Write Port per BRAM
            if (cfg_acct_we) begin
                acct_cfg_mem[cfg_acct_id] <= {
                    cfg_acct_max_notional, cfg_acct_max_rate, cfg_acct_max_collar,
                    cfg_acct_max_qty, cfg_acct_kill, cfg_acct_enabled
                };
            end

            if (md_valid) begin
                sym_mid_mem[md_sym_id] <= {1'b1, unsigned'(md_mid_w)};
            end

            // Muxed Single Write Port for acct_state_mem + Forwarding Bypass
            if (cfg_acct_we) begin
                acct_state_mem[cfg_acct_id] <= 48'd0;
                fwd_st_valid                <= 1'b1;
                fwd_st_acct                 <= cfg_acct_id;
                fwd_st_data                 <= 48'd0;
            end else if (cli_pass_w) begin
                acct_state_mem[s1_acct] <= {s1_rate_cnt_w + 16'd1, next_notional_w[31:0]};
                fwd_st_valid            <= 1'b1;
                fwd_st_acct             <= s1_acct;
                fwd_st_data             <= {s1_rate_cnt_w + 16'd1, next_notional_w[31:0]};
            end else if (s1_rpt_valid) begin
                acct_state_mem[s1_rpt_acct] <= {s1_rpt_rate_w, rpt_next_not_w};
                fwd_st_valid                <= 1'b1;
                fwd_st_acct                 <= s1_rpt_acct;
                fwd_st_data                 <= {s1_rpt_rate_w, rpt_next_not_w};
            end

            // Stage 1: Atomic Gate Decision
            if (s1_cli_valid) begin
                if (any_veto_w) begin
                    veto_valid         <= 1'b1;
                    veto_acct          <= s1_acct;
                    veto_sym           <= s1_sym_id;
                    veto_oid           <= s1_cli_oid;
                    veto_reason        <= reason_w;
                    cnt_sentinel_vetos <= cnt_sentinel_vetos + 32'd1;
                end else begin
                    out_cli_new_valid <= 1'b1;
                    out_sym_id        <= s1_sym_id;
                    out_cli_side      <= s1_cli_side;
                    out_cli_order_id  <= s1_cli_oid;
                    out_cli_price     <= s1_cli_price;
                    out_cli_qty       <= s1_cli_qty;
                end
            end
        end
    end

endmodule
