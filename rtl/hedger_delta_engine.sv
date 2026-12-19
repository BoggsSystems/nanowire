// Nanowire™ Hedger — Hardware Auto-Delta Hedger (0xC5)
// Tracks live net option delta per underlying group using synchronous BRAM
// (2-stage pipeline, 8 ns @ 250 MHz) and emits 0xC5 IOC futures/perp hedge orders.

module hedger_delta_engine #(
    parameter int MAX_GROUPS = 64,
    parameter int MAX_SYMS   = 1024
) (
    input  logic               clk,
    input  logic               rst_n,
    input  logic               session_reset,

    // Master Feature Gate & Global Kill
    input  logic               hedger_en,
    input  logic               global_kill_switch,

    // Snooped Strike Delta from CSR Quoter Provisioning
    input  logic               cfg_q_we,
    input  logic [9:0]         cfg_q_slot,
    input  logic signed [15:0] cfg_q_delta_q8, // Q8.8 signed

    // Group Hedge Provisioning (from axi_lite_csr)
    input  logic               cfg_h_we,
    input  logic [5:0]         cfg_h_group,
    input  logic               cfg_h_enabled,
    input  logic [9:0]         cfg_h_sym,
    input  logic [15:0]        cfg_h_thresh_q8, // Q8.8 unsigned
    input  logic [15:0]        cfg_h_max_qty,

    // Live Exchange Fill Report (from wire_parser)
    input  logic               exch_rpt_valid,
    input  logic [1:0]         exch_rpt_type,
    input  logic               exch_rpt_side,
    input  logic [9:0]         exch_rpt_sym_id,
    input  logic signed [15:0] exch_rpt_fill_qty,

    // Hardware 0xC5 Hedge Output (-> cancel_emitter + CSR counter)
    output logic               hedge_valid,
    output logic [9:0]         hedge_sym,
    output logic [5:0]         hedge_group,
    output logic               hedge_side, // 0 = BUY, 1 = SELL
    output logic [15:0]        hedge_qty,
    output logic [31:0]        cnt_hedges_emitted
);

    localparam logic [1:0] RPT_FILL = 2'd0;

    // 1,024-Strike Q8.8 Delta Synchronous BRAM (1 read + 1 write port)
    (* ram_style = "block" *) logic signed [15:0] h_delta_mem [MAX_SYMS];

    // 64-Group Hedge Config & Net Delta Accumulator
    logic               h_enabled        [MAX_GROUPS];
    logic [9:0]         h_hedge_sym      [MAX_GROUPS];
    logic [15:0]        h_thresh_q8      [MAX_GROUPS];
    logic [15:0]        h_max_qty        [MAX_GROUPS];
    logic signed [31:0] grp_net_delta_q8 [MAX_GROUPS];

    initial begin
        for (int s = 0; s < MAX_SYMS; s++) begin
            h_delta_mem[s] = 16'sd0;
        end
        for (int g = 0; g < MAX_GROUPS; g++) begin
            h_enabled[g]        = 1'b0;
            h_hedge_sym[g]      = 10'd0;
            h_thresh_q8[g]      = 16'd0;
            h_max_qty[g]        = 16'd0;
            grp_net_delta_q8[g] = 32'sd0;
        end
    end

    // Stage 1 Pipeline Registers (after 1-cycle BRAM read)
    logic               s1_valid;
    logic               s1_side;
    logic [5:0]         s1_grp;
    logic [15:0]        s1_qty;
    logic signed [15:0] s1_delta_q8;

    wire [15:0] fill_qty_u_w = (exch_rpt_fill_qty > 16'sd0) ? unsigned'(exch_rpt_fill_qty) : 16'd0;

    wire signed [31:0] delta_ext_w = {{16{s1_delta_q8[15]}}, s1_delta_q8};
    wire signed [31:0] qty_ext_w   = signed'({16'd0, s1_qty});
    wire signed [31:0] raw_chg_w   = delta_ext_w * qty_ext_w;
    wire signed [31:0] delta_chg_w = s1_side ? -raw_chg_w : raw_chg_w;

    wire signed [31:0] next_net_w  = grp_net_delta_q8[s1_grp] + delta_chg_w;
    wire [31:0]        abs_net_w   = (next_net_w < 32'sd0) ? unsigned'(-next_net_w) : unsigned'(next_net_w);

    wire        thresh_hit_w  = (h_thresh_q8[s1_grp] != 16'd0) && (abs_net_w >= {16'd0, h_thresh_q8[s1_grp]});
    wire [15:0] raw_hqty_w    = (abs_net_w[31:24] != 8'd0) ? 16'hFFFF : abs_net_w[23:8];
    wire [15:0] capped_hqty_w = (h_max_qty[s1_grp] != 16'd0 && raw_hqty_w > h_max_qty[s1_grp]) ? h_max_qty[s1_grp] : raw_hqty_w;
    wire        hedge_side_w  = (next_net_w > 32'sd0) ? 1'b1 : 1'b0;

    wire signed [31:0] hedge_delta_q8_w = signed'({8'd0, capped_hqty_w, 8'd0});
    wire signed [31:0] residual_net_w   = hedge_side_w ? (next_net_w - hedge_delta_q8_w) : (next_net_w + hedge_delta_q8_w);

    logic _unused_hedger_ok;
    assign _unused_hedger_ok = &{1'b0, abs_net_w[7:0]};

    always_ff @(posedge clk) begin
        if (!rst_n || session_reset) begin
            s1_valid    <= 1'b0;
            s1_side     <= 1'b0;
            s1_grp      <= 6'd0;
            s1_qty      <= 16'd0;
            s1_delta_q8 <= 16'sd0;
            hedge_valid <= 1'b0;
            hedge_sym   <= 10'd0;
            hedge_group <= 6'd0;
            hedge_side  <= 1'b0;
            hedge_qty   <= 16'd0;
            if (!rst_n) begin
                cnt_hedges_emitted <= 32'd0;
            end
        end else begin
            hedge_valid <= 1'b0;

            if (cfg_q_we) begin
                h_delta_mem[cfg_q_slot] <= cfg_q_delta_q8;
            end

            if (cfg_h_we) begin
                h_enabled[cfg_h_group]        <= cfg_h_enabled;
                h_hedge_sym[cfg_h_group]      <= cfg_h_sym;
                h_thresh_q8[cfg_h_group]      <= cfg_h_thresh_q8;
                h_max_qty[cfg_h_group]        <= cfg_h_max_qty;
                grp_net_delta_q8[cfg_h_group] <= 32'sd0;
            end

            // Stage 0: Synchronous BRAM Read
            s1_delta_q8 <= h_delta_mem[exch_rpt_sym_id];
            s1_valid    <= hedger_en && !global_kill_switch && exch_rpt_valid &&
                           (exch_rpt_type == RPT_FILL) && (fill_qty_u_w != 16'd0);
            s1_side     <= exch_rpt_side;
            s1_grp      <= exch_rpt_sym_id[9:4];
            s1_qty      <= fill_qty_u_w;

            // Stage 1: Group Net Delta Accumulation & 0xC5 Emission
            if (s1_valid && hedger_en && !global_kill_switch && h_enabled[s1_grp] &&
                !(cfg_h_we && (s1_grp == cfg_h_group))) begin
                if (thresh_hit_w && (capped_hqty_w != 16'd0)) begin
                    hedge_valid              <= 1'b1;
                    hedge_sym                <= h_hedge_sym[s1_grp];
                    hedge_group              <= s1_grp;
                    hedge_side               <= hedge_side_w;
                    hedge_qty                <= capped_hqty_w;
                    grp_net_delta_q8[s1_grp] <= residual_net_w;
                    cnt_hedges_emitted       <= cnt_hedges_emitted + 32'd1;
                end else begin
                    grp_net_delta_q8[s1_grp] <= next_net_w;
                end
            end
        end
    end

endmodule
