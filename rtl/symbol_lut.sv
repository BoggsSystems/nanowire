module symbol_lut (
    input  logic        clk,
    input  logic        rst_n,

    // Out-of-Band Provisioning Write Port (clk domain)
    input  logic        cfg_sym_we,
    input  logic [9:0]  cfg_sym_slot,
    input  logic [31:0] cfg_sym_sec_id,
    input  logic        cfg_sym_enabled,
    input  logic        cfg_sym_kill,
    input  logic [1:0]  cfg_sym_mode,
    input  logic [3:0]  cfg_sym_skew_shift,
    input  logic [15:0] cfg_sym_max_pos,
    input  logic [5:0]  cfg_sym_group_id,
    input  logic [1:0]  cfg_sym_opt_role,
    input  logic [7:0]  cfg_sym_opt_delta,

    // 1-Cycle SecurityID -> symbol_id Lookup Port
    input  logic        lookup_req,
    input  logic [31:0] lookup_sec_id,
    output logic        lookup_hit,
    output logic [9:0]  lookup_sym_id,

    // Per-Symbol Config Read Port (combinational BRAM/LUTRAM read)
    input  logic [9:0]  rd_sym_id,
    output logic        rd_sym_enabled,
    output logic        rd_sym_kill,
    output logic [1:0]  rd_sym_mode,
    output logic [3:0]  rd_sym_skew_shift,
    output logic [15:0] rd_sym_max_pos,
    output logic [5:0]  rd_sym_group_id,
    output logic [1:0]  rd_sym_opt_role,
    output logic [7:0]  rd_sym_opt_delta
);

    localparam int MAX_SYMS = 1024;

    // 4-Way Set-Associative SecurityID -> slot hash table (1,024 sets x 4 ways = 4,096 entries)
    logic        lut_valid0  [MAX_SYMS];
    logic [31:0] lut_sec_id0 [MAX_SYMS];
    logic [9:0]  lut_slot0   [MAX_SYMS];
    logic        lut_valid1  [MAX_SYMS];
    logic [31:0] lut_sec_id1 [MAX_SYMS];
    logic [9:0]  lut_slot1   [MAX_SYMS];
    logic        lut_valid2  [MAX_SYMS];
    logic [31:0] lut_sec_id2 [MAX_SYMS];
    logic [9:0]  lut_slot2   [MAX_SYMS];
    logic        lut_valid3  [MAX_SYMS];
    logic [31:0] lut_sec_id3 [MAX_SYMS];
    logic [9:0]  lut_slot3   [MAX_SYMS];

    // Per-symbol provisioning config table
    logic        sym_enabled    [MAX_SYMS];
    logic        sym_kill       [MAX_SYMS];
    logic [1:0]  sym_mode       [MAX_SYMS];
    logic [3:0]  sym_skew_shift [MAX_SYMS];
    logic [15:0] sym_max_pos    [MAX_SYMS];
    logic [5:0]  sym_group_id   [MAX_SYMS];
    logic [1:0]  sym_opt_role   [MAX_SYMS];
    logic [7:0]  sym_opt_delta  [MAX_SYMS];

    function automatic logic [9:0] hash_sec_id(input logic [31:0] sid);
        return sid[9:0] ^ sid[19:10] ^ sid[29:20] ^ {8'd0, sid[31:30]};
    endfunction

    initial begin
        for (int i = 0; i < MAX_SYMS; i++) begin
            lut_valid0[i]     = (i < 8) ? 1'b1 : 1'b0;
            lut_sec_id0[i]    = 32'(i);
            lut_slot0[i]      = 10'(i);
            lut_valid1[i]     = 1'b0;
            lut_sec_id1[i]    = 32'd0;
            lut_slot1[i]      = 10'd0;
            lut_valid2[i]     = 1'b0;
            lut_sec_id2[i]    = 32'd0;
            lut_slot2[i]      = 10'd0;
            lut_valid3[i]     = 1'b0;
            lut_sec_id3[i]    = 32'd0;
            lut_slot3[i]      = 10'd0;
            sym_enabled[i]    = (i < 8) ? 1'b1 : 1'b0;
            sym_kill[i]       = 1'b0;
            sym_mode[i]       = 2'd2;
            sym_skew_shift[i] = 4'd0;
            sym_max_pos[i]    = 16'd0;
            sym_group_id[i]   = 6'd0;
            sym_opt_role[i]   = 2'd0;
            sym_opt_delta[i]  = 8'd0;
        end
    end

    wire [9:0] wr_hash_w = hash_sec_id(cfg_sym_sec_id);
    wire [9:0] rd_hash_w = hash_sec_id(lookup_sec_id);

    // Combinational 4-way write-way selector (update in-place if sec_id exists, else first free way)
    logic [1:0] wr_way_w;
    always_comb begin
        if (lut_valid0[wr_hash_w] && (lut_sec_id0[wr_hash_w] == cfg_sym_sec_id))      wr_way_w = 2'd0;
        else if (lut_valid1[wr_hash_w] && (lut_sec_id1[wr_hash_w] == cfg_sym_sec_id)) wr_way_w = 2'd1;
        else if (lut_valid2[wr_hash_w] && (lut_sec_id2[wr_hash_w] == cfg_sym_sec_id)) wr_way_w = 2'd2;
        else if (lut_valid3[wr_hash_w] && (lut_sec_id3[wr_hash_w] == cfg_sym_sec_id)) wr_way_w = 2'd3;
        else if (!lut_valid0[wr_hash_w]) wr_way_w = 2'd0;
        else if (!lut_valid1[wr_hash_w]) wr_way_w = 2'd1;
        else if (!lut_valid2[wr_hash_w]) wr_way_w = 2'd2;
        else                             wr_way_w = 2'd3;
    end

    // Combinational 4-way parallel read match
    wire rd_hit0_w = lut_valid0[rd_hash_w] && (lut_sec_id0[rd_hash_w] == lookup_sec_id);
    wire rd_hit1_w = lut_valid1[rd_hash_w] && (lut_sec_id1[rd_hash_w] == lookup_sec_id);
    wire rd_hit2_w = lut_valid2[rd_hash_w] && (lut_sec_id2[rd_hash_w] == lookup_sec_id);
    wire rd_hit3_w = lut_valid3[rd_hash_w] && (lut_sec_id3[rd_hash_w] == lookup_sec_id);

    always_ff @(posedge clk) begin
        if (!rst_n) begin
`ifndef SYNTHESIS
            /* verilator lint_off BLKSEQ */
            for (int i = 0; i < MAX_SYMS; i++) begin
                lut_valid0[i]     = (i < 8) ? 1'b1 : 1'b0;
                lut_sec_id0[i]    = 32'(i);
                lut_slot0[i]      = 10'(i);
                lut_valid1[i]     = 1'b0;
                lut_sec_id1[i]    = 32'd0;
                lut_slot1[i]      = 10'd0;
                lut_valid2[i]     = 1'b0;
                lut_sec_id2[i]    = 32'd0;
                lut_slot2[i]      = 10'd0;
                lut_valid3[i]     = 1'b0;
                lut_sec_id3[i]    = 32'd0;
                lut_slot3[i]      = 10'd0;
                sym_enabled[i]    = (i < 8) ? 1'b1 : 1'b0;
                sym_kill[i]       = 1'b0;
                sym_mode[i]       = 2'd2;
                sym_skew_shift[i] = 4'd0; // 0 = defer to global cfg_skew_shift
                sym_max_pos[i]    = 16'd0; // 0 = defer to global cfg_max_pos
                sym_group_id[i]   = 6'd0;
                sym_opt_role[i]   = 2'd0;
                sym_opt_delta[i]  = 8'd0;
            end
            /* verilator lint_on BLKSEQ */
`endif
            lookup_hit    <= 1'b0;
            lookup_sym_id <= 10'd0;
        end else begin
            if (cfg_sym_we) begin
                if (cfg_sym_sec_id != 32'd0) begin
                    case (wr_way_w)
                        2'd0: begin
                            lut_valid0[wr_hash_w]  <= 1'b1;
                            lut_sec_id0[wr_hash_w] <= cfg_sym_sec_id;
                            lut_slot0[wr_hash_w]   <= cfg_sym_slot;
                        end
                        2'd1: begin
                            lut_valid1[wr_hash_w]  <= 1'b1;
                            lut_sec_id1[wr_hash_w] <= cfg_sym_sec_id;
                            lut_slot1[wr_hash_w]   <= cfg_sym_slot;
                        end
                        2'd2: begin
                            lut_valid2[wr_hash_w]  <= 1'b1;
                            lut_sec_id2[wr_hash_w] <= cfg_sym_sec_id;
                            lut_slot2[wr_hash_w]   <= cfg_sym_slot;
                        end
                        default: begin
                            lut_valid3[wr_hash_w]  <= 1'b1;
                            lut_sec_id3[wr_hash_w] <= cfg_sym_sec_id;
                            lut_slot3[wr_hash_w]   <= cfg_sym_slot;
                        end
                    endcase
                end
                sym_enabled[cfg_sym_slot]    <= cfg_sym_enabled;
                sym_kill[cfg_sym_slot]       <= cfg_sym_kill;
                sym_mode[cfg_sym_slot]       <= cfg_sym_mode;
                sym_skew_shift[cfg_sym_slot] <= cfg_sym_skew_shift;
                sym_max_pos[cfg_sym_slot]    <= cfg_sym_max_pos;
                sym_group_id[cfg_sym_slot]   <= cfg_sym_group_id;
                sym_opt_role[cfg_sym_slot]   <= cfg_sym_opt_role;
                sym_opt_delta[cfg_sym_slot]  <= cfg_sym_opt_delta;
            end

            if (lookup_req && (rd_hit0_w || rd_hit1_w || rd_hit2_w || rd_hit3_w)) begin
                lookup_hit <= 1'b1;
                if (rd_hit0_w)      lookup_sym_id <= lut_slot0[rd_hash_w];
                else if (rd_hit1_w) lookup_sym_id <= lut_slot1[rd_hash_w];
                else if (rd_hit2_w) lookup_sym_id <= lut_slot2[rd_hash_w];
                else                lookup_sym_id <= lut_slot3[rd_hash_w];
            end else begin
                lookup_hit    <= 1'b0;
                lookup_sym_id <= 10'd0;
            end
        end
    end

    assign rd_sym_enabled    = sym_enabled[rd_sym_id];
    assign rd_sym_kill       = sym_kill[rd_sym_id];
    assign rd_sym_mode       = sym_mode[rd_sym_id];
    assign rd_sym_skew_shift = sym_skew_shift[rd_sym_id];
    assign rd_sym_max_pos    = sym_max_pos[rd_sym_id];
    assign rd_sym_group_id   = sym_group_id[rd_sym_id];
    assign rd_sym_opt_role   = sym_opt_role[rd_sym_id];
    assign rd_sym_opt_delta  = sym_opt_delta[rd_sym_id];

endmodule
