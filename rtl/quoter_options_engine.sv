// Nanowire™ Quoter — Hardware Delta-Gamma Options Auto-Quoter
// Reprices up to 16 option strikes per underlying tick using packed synchronous
// Block RAM + 2-stage DSP pipeline (19 cycles / 76 ns @ 250 MHz) across 64 groups
// (1,024 strikes) and emits 0xC4 quote frames.

module quoter_options_engine #(
    parameter int MAX_GROUPS        = 64,
    parameter int STRIKES_PER_GROUP = 16,
    parameter int MAX_SYMS          = 1024
) (
    input  logic               clk,
    input  logic               rst_n,
    input  logic               session_reset,

    // Master Feature Gate, Global Kill & Shield Mass-Cancel Suppression
    input  logic               quoter_en,
    input  logic               global_kill_switch,
    input  logic               mass_cxl_suppress,

    // Symbol-to-Group Tracking (snooped from CSR symbol provisioning)
    input  logic               cfg_sym_we,
    input  logic [9:0]         cfg_sym_slot,
    input  logic [5:0]         cfg_sym_group_id,
    input  logic [1:0]         cfg_sym_opt_role, // 2'd1 = underlying

    // Quoter Strike Provisioning (from axi_lite_csr)
    input  logic               cfg_q_we,
    input  logic [9:0]         cfg_q_slot,       // {group_id[5:0], strike_idx[3:0]}
    input  logic               cfg_q_enabled,
    input  logic               cfg_q_is_put,
    input  logic signed [15:0] cfg_q_delta_q8,   // Q8.8 signed
    input  logic signed [15:0] cfg_q_gamma_q8,   // 0.5*Gamma in Q8.8 signed
    input  logic signed [15:0] cfg_q_ref_spot,
    input  logic signed [15:0] cfg_q_ref_theo,
    input  logic [15:0]        cfg_q_half_spread,
    input  logic [15:0]        cfg_q_qty,

    // Live Market Data Reference
    input  logic               md_valid,
    input  logic [9:0]         md_sym_id,
    input  logic signed [15:0] md_bid_px,
    input  logic signed [15:0] md_ask_px,

    // Hardware 0xC4 Quote Output (-> cancel_emitter + CSR counter)
    output logic               quote_valid,
    output logic [9:0]         quote_slot,
    output logic [5:0]         quote_group,
    output logic signed [15:0] quote_bid,
    output logic signed [15:0] quote_ask,
    output logic [15:0]        quote_qty,
    output logic [31:0]        cnt_quotes_emitted
);

    localparam int TOTAL_STRIKES = MAX_GROUPS * STRIKES_PER_GROUP;

    // Packed Synchronous BRAMs (1 read + 1 write port each)
    // sym_und_mem[6:0] = {is_und, grp[5:0]}
    // strike_mem[97:0] = {qty[15:0], half_spread[15:0], ref_theo[15:0], ref_spot[15:0], gamma_q8[15:0], delta_q8[15:0], is_put, enabled}
    (* ram_style = "block" *) logic [6:0]  sym_und_mem [MAX_SYMS];
    (* ram_style = "block" *) logic [97:0] strike_mem  [TOTAL_STRIKES];

    initial begin
        for (int s = 0; s < MAX_SYMS; s++) begin
            sym_und_mem[s] = 7'd0;
        end
        for (int k = 0; k < TOTAL_STRIKES; k++) begin
            strike_mem[k] = 98'd0;
        end
    end

    // Stage 0 MD Underlying Lookup
    logic               md_d1_valid;
    logic signed [15:0] md_d1_spot;
    logic [6:0]         md_d1_sym_rd;

    // Scan & Eval Pipeline State
    logic               scan_active;
    logic [5:0]         scan_group;
    logic [3:0]         scan_idx;
    logic signed [15:0] scan_spot;

    logic               eval_valid;
    logic [9:0]         eval_slot;
    logic [5:0]         eval_group;
    logic signed [15:0] eval_spot;
    logic [97:0]        eval_strike_rd;

    // Stage 2b Pipeline Registers (splits dS*dS from gamma_q8*dS_sq for 250 MHz closure)
    logic               p2_valid;
    logic [9:0]         p2_slot;
    logic [5:0]         p2_group;
    logic               p2_enabled;
    logic signed [15:0] p2_gamma_q8;
    logic signed [15:0] p2_ref_theo;
    logic [15:0]        p2_half_spread;
    logic [15:0]        p2_qty;
    logic signed [24:0] p2_delta_term;
    logic signed [33:0] p2_ds_sq;

    wire signed [16:0] md_sum_w = {md_bid_px[15], md_bid_px} + {md_ask_px[15], md_ask_px};
    wire signed [15:0] md_mid_w = md_sum_w[16:1];

    wire [9:0] scan_slot_w = {scan_group, scan_idx};

    // Unpack Registered BRAM Strike Entry in Stage 2a
    wire               ev_enabled_w     = eval_strike_rd[0];
    wire               ev_is_put_w      = eval_strike_rd[1];
    wire signed [15:0] ev_delta_q8_w    = signed'(eval_strike_rd[17:2]);
    wire signed [15:0] ev_gamma_q8_w    = signed'(eval_strike_rd[33:18]);
    wire signed [15:0] ev_ref_spot_w    = signed'(eval_strike_rd[49:34]);
    wire signed [15:0] ev_ref_theo_w    = signed'(eval_strike_rd[65:50]);
    wire [15:0]        ev_half_spread_w = eval_strike_rd[81:66];
    wire [15:0]        ev_qty_w         = eval_strike_rd[97:82];

    // Stage 2a: dS, delta_term, and dS^2
    wire signed [16:0] dS_w         = {eval_spot[15], eval_spot} - {ev_ref_spot_w[15], ev_ref_spot_w};
    wire signed [32:0] delta_ext_w  = {{17{ev_delta_q8_w[15]}}, ev_delta_q8_w};
    wire signed [32:0] ds_ext_w     = {{16{dS_w[16]}}, dS_w};
    wire signed [32:0] delta_prod_w = delta_ext_w * ds_ext_w;
    wire signed [24:0] delta_term_w = delta_prod_w[32:8];

    wire signed [33:0] ds_sq_in_w   = {{17{dS_w[16]}}, dS_w};
    wire signed [33:0] ds_sq_w      = ds_sq_in_w * ds_sq_in_w;

    // Stage 2b: gamma_q8 * dS^2, theo clamp, and bid/ask spread wrap
    wire signed [49:0] gamma_ext_w  = {{34{p2_gamma_q8[15]}}, p2_gamma_q8};
    wire signed [49:0] ds_sq_ext_w  = {{16{p2_ds_sq[33]}}, p2_ds_sq};
    wire signed [49:0] gamma_prod_w = gamma_ext_w * ds_sq_ext_w;
    wire signed [33:0] gamma_term_w = gamma_prod_w[49:16];

    wire signed [34:0] theo_raw_w =
        {{19{p2_ref_theo[15]}}, p2_ref_theo} +
        {{10{p2_delta_term[24]}}, p2_delta_term} +
        {gamma_term_w[33], gamma_term_w};

    wire signed [15:0] theo_clamped_w =
        (theo_raw_w < 35'sd1)     ? 16'sd1 :
        (theo_raw_w > 35'sd32767) ? 16'sd32767 :
                                    theo_raw_w[15:0];

    wire signed [16:0] hs_ext_w  = {1'b0, p2_half_spread};
    wire signed [16:0] bid_raw_w = {theo_clamped_w[15], theo_clamped_w} - hs_ext_w;
    wire signed [16:0] ask_raw_w = {theo_clamped_w[15], theo_clamped_w} + hs_ext_w;

    wire signed [15:0] bid_clamped_w = (bid_raw_w < 17'sd1)     ? 16'sd1     : bid_raw_w[15:0];
    wire signed [15:0] ask_clamped_w = (ask_raw_w > 17'sd32767) ? 16'sd32767 : ask_raw_w[15:0];

    logic _unused_quoter_ok;
    assign _unused_quoter_ok = &{1'b0, md_sum_w[0], delta_prod_w[7:0], gamma_prod_w[15:0], ev_is_put_w};

    always_ff @(posedge clk) begin
        if (!rst_n || session_reset) begin
            md_d1_valid    <= 1'b0;
            md_d1_spot     <= 16'sd0;
            md_d1_sym_rd   <= 7'd0;
            scan_active    <= 1'b0;
            scan_group     <= 6'd0;
            scan_idx       <= 4'd0;
            scan_spot      <= 16'sd0;
            eval_valid     <= 1'b0;
            eval_slot      <= 10'd0;
            eval_group     <= 6'd0;
            eval_spot      <= 16'sd0;
            eval_strike_rd <= 98'd0;
            p2_valid       <= 1'b0;
            p2_slot        <= 10'd0;
            p2_group       <= 6'd0;
            p2_enabled     <= 1'b0;
            p2_gamma_q8    <= 16'sd0;
            p2_ref_theo    <= 16'sd0;
            p2_half_spread <= 16'd0;
            p2_qty         <= 16'd0;
            p2_delta_term  <= 25'sd0;
            p2_ds_sq       <= 34'sd0;
            quote_valid    <= 1'b0;
            quote_slot     <= 10'd0;
            quote_group    <= 6'd0;
            quote_bid      <= 16'sd0;
            quote_ask      <= 16'sd0;
            quote_qty      <= 16'd0;
            if (!rst_n) begin
                cnt_quotes_emitted <= 32'd0;
            end
        end else begin
            quote_valid <= 1'b0;
            eval_valid  <= 1'b0;
            p2_valid    <= 1'b0;

            if (cfg_sym_we) begin
                sym_und_mem[cfg_sym_slot] <= {(cfg_sym_opt_role == 2'd1), cfg_sym_group_id};
            end

            if (cfg_q_we) begin
                strike_mem[cfg_q_slot] <= {
                    cfg_q_qty, cfg_q_half_spread,
                    unsigned'(cfg_q_ref_theo), unsigned'(cfg_q_ref_spot),
                    unsigned'(cfg_q_gamma_q8), unsigned'(cfg_q_delta_q8),
                    cfg_q_is_put, cfg_q_enabled
                };
            end

            // Stage 0: Sync read underlying table on md_valid
            md_d1_sym_rd <= sym_und_mem[md_sym_id];
            md_d1_valid  <= quoter_en && !global_kill_switch && md_valid && !scan_active;
            md_d1_spot   <= md_mid_w;

            // Stage 1: Scan 16 strikes (issue sync BRAM read)
            if (scan_active) begin
                eval_strike_rd <= strike_mem[scan_slot_w];
                eval_valid     <= 1'b1;
                eval_slot      <= scan_slot_w;
                eval_group     <= scan_group;
                eval_spot      <= scan_spot;

                if (scan_idx == 4'd15) begin
                    scan_active <= 1'b0;
                end else begin
                    scan_idx <= scan_idx + 4'd1;
                end
            end else if (md_d1_valid && md_d1_sym_rd[6]) begin
                scan_active <= 1'b1;
                scan_group  <= md_d1_sym_rd[5:0];
                scan_spot   <= md_d1_spot;
                scan_idx    <= 4'd0;
            end

            // Stage 2a: Register dS^2 & delta_term
            if (eval_valid) begin
                p2_valid       <= 1'b1;
                p2_slot        <= eval_slot;
                p2_group       <= eval_group;
                p2_enabled     <= ev_enabled_w;
                p2_gamma_q8    <= ev_gamma_q8_w;
                p2_ref_theo    <= ev_ref_theo_w;
                p2_half_spread <= ev_half_spread_w;
                p2_qty         <= ev_qty_w;
                p2_delta_term  <= delta_term_w;
                p2_ds_sq       <= ds_sq_w;
            end

            // Stage 2b: Multiply gamma_q8 * dS^2 & Emit 0xC4 Quote
            if (p2_valid && quoter_en && !global_kill_switch && !mass_cxl_suppress && p2_enabled) begin
                quote_valid        <= 1'b1;
                quote_slot         <= p2_slot;
                quote_group        <= p2_group;
                quote_bid          <= bid_clamped_w;
                quote_ask          <= ask_clamped_w;
                quote_qty          <= p2_qty;
                cnt_quotes_emitted <= cnt_quotes_emitted + 32'd1;
            end
        end
    end

endmodule
