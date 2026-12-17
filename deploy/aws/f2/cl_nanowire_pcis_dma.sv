// AWS EC2 F2 512-bit AXI4 PCIe DMA (PCIS) Ring Bridge for Nanowire
// - Host -> FPGA Write Bursts (512-bit beats): unpacks up to 4 x 128-bit (2-beat)
//   Nanowire wire frames per beat into a 256-entry 64-bit AXI-Stream RX FIFO.
// - FPGA -> Host Read Bursts  (512-bit beats): packs up to 4 x 128-bit (2-beat)
//   emitted OE cancel frames (0xC1 / 0xC2) per 512-bit beat, or returns status at araddr[12]=1.

module cl_nanowire_pcis_dma (
    input  logic         clk_main_a0,
    input  logic         rst_main_n,

    // AWS F2 512-bit AXI4 PCIS Slave Interface
    input  logic [15:0]  sh_cl_dma_pcis_awid,
    input  logic [63:0]  sh_cl_dma_pcis_awaddr,
    input  logic [7:0]   sh_cl_dma_pcis_awlen,
    input  logic [2:0]   sh_cl_dma_pcis_awsize,
    input  logic [1:0]   sh_cl_dma_pcis_awburst,
    input  logic         sh_cl_dma_pcis_awvalid,
    output logic         cl_sh_dma_pcis_awready,

    input  logic [511:0] sh_cl_dma_pcis_wdata,
    input  logic [63:0]  sh_cl_dma_pcis_wstrb,
    input  logic         sh_cl_dma_pcis_wlast,
    input  logic         sh_cl_dma_pcis_wvalid,
    output logic         cl_sh_dma_pcis_wready,

    output logic [15:0]  cl_sh_dma_pcis_bid,
    output logic [1:0]   cl_sh_dma_pcis_bresp,
    output logic         cl_sh_dma_pcis_bvalid,
    input  logic         sh_cl_dma_pcis_bready,

    input  logic [15:0]  sh_cl_dma_pcis_arid,
    input  logic [63:0]  sh_cl_dma_pcis_araddr,
    input  logic [7:0]   sh_cl_dma_pcis_arlen,
    input  logic [2:0]   sh_cl_dma_pcis_arsize,
    input  logic [1:0]   sh_cl_dma_pcis_arburst,
    input  logic         sh_cl_dma_pcis_arvalid,
    output logic         cl_sh_dma_pcis_arready,

    output logic [15:0]  cl_sh_dma_pcis_rid,
    output logic [511:0] cl_sh_dma_pcis_rdata,
    output logic [1:0]   cl_sh_dma_pcis_rresp,
    output logic         cl_sh_dma_pcis_rlast,
    output logic         cl_sh_dma_pcis_rvalid,
    input  logic         sh_cl_dma_pcis_rready,

    // 64-bit AXI-Stream RX Master -> Nanowire Appliance
    output logic [63:0]  m_axis_dma_rx_tdata,
    output logic         m_axis_dma_rx_tvalid,
    input  logic         m_axis_dma_rx_tready,
    output logic         m_axis_dma_rx_tlast,

    // 64-bit AXI-Stream OE Monitor <- Nanowire Appliance (2-beat frames)
    input  logic [63:0]  s_axis_oe_tdata,
    input  logic         s_axis_oe_tvalid,
    input  logic         s_axis_oe_tlast
);

    // -------------------------------------------------------------------------
    // 1. 192-bit (3-beat) Frame Ingress Ring (Host -> FPGA) & 64-bit AXI-Stream Unpacker
    //    Each 512-bit AXI4 write beat carries up to 2 x 256-bit padded slots:
    //      Slot 0 = wdata[191:0]   (active if wdata[7:0] != 0)
    //      Slot 1 = wdata[447:256] (active if wdata[263:256] != 0)
    // -------------------------------------------------------------------------
    logic [191:0] rx_frame_mem [128];
    logic [6:0]   rx_wr_ptr, rx_rd_ptr;
    logic [7:0]   rx_cnt;
    logic [1:0]   rx_emit_beat;

    // Staging register for 512-bit AXI4 write beat (up to 2 x 3-beat frames)
    logic [511:0] wbeat_r;
    logic [1:0]   wbeat_mask_r;
    logic         wbeat_busy_r;

    // -------------------------------------------------------------------------
    // 2. 128-bit OE Cancel Ring (FPGA -> Host)
    // -------------------------------------------------------------------------
    logic [127:0] oe_ring_mem [64];
    logic [5:0]   oe_wr_ptr, oe_rd_ptr;
    logic [6:0]   oe_cnt;
    logic         oe_cap_beat;
    logic [63:0]  oe_b0_r;
    logic [31:0]  dma_rx_frames_cnt;
    logic [31:0]  dma_oe_frames_cnt;

    initial begin
        for (int i = 0; i < 128; i++) rx_frame_mem[i] = 192'd0;
        for (int i = 0; i < 64; i++)  oe_ring_mem[i]  = 128'd0;
    end

    // AXI4 Write FSM
    logic        wr_active_r;
    logic [15:0] wr_id_r;
    logic        wr_resp_r;

    // AXI4 Read FSM
    logic        rd_active_r;
    logic [15:0] rd_id_r;
    logic [7:0]  rd_rem_r;
    logic        rd_status_mode_r;
    logic [511:0] rd_data_r;
    logic        rd_valid_r;
    logic        rd_last_r;

    // Pick lowest set bit in wbeat_mask_r to push 1 frame/cycle into rx_frame_mem
    logic         unpack_fire_w;
    logic         unpack_slot_w;
    logic [191:0] unpack_frame_w;
    always_comb begin
        unpack_fire_w  = wbeat_busy_r && (|wbeat_mask_r) && (rx_cnt < 8'd128);
        unpack_slot_w  = wbeat_mask_r[0] ? 1'b0 : 1'b1;
        unpack_frame_w = (unpack_slot_w == 1'b0) ? wbeat_r[191:0] : wbeat_r[447:256];
    end

    // 64-bit AXI-Stream RX Master output (3 beats per 192-bit frame)
    wire rx_stream_fire_w = m_axis_dma_rx_tvalid && m_axis_dma_rx_tready;
    assign m_axis_dma_rx_tvalid = (rx_cnt > 8'd0);
    assign m_axis_dma_rx_tdata  = (rx_emit_beat == 2'd0) ? rx_frame_mem[rx_rd_ptr][63:0] :
                                  (rx_emit_beat == 2'd1) ? rx_frame_mem[rx_rd_ptr][127:64] :
                                                           rx_frame_mem[rx_rd_ptr][191:128];
    assign m_axis_dma_rx_tlast  = (rx_emit_beat == 2'd2);

    // AXI4 Slave Ready/Output Assignments
    assign cl_sh_dma_pcis_awready = !wr_active_r && !wr_resp_r;
    assign cl_sh_dma_pcis_wready  = wr_active_r && !wbeat_busy_r;
    assign cl_sh_dma_pcis_bid     = wr_id_r;
    assign cl_sh_dma_pcis_bresp   = 2'b00;
    assign cl_sh_dma_pcis_bvalid  = wr_resp_r;

    assign cl_sh_dma_pcis_arready = !rd_active_r && !rd_valid_r;
    assign cl_sh_dma_pcis_rid     = rd_id_r;
    assign cl_sh_dma_pcis_rdata   = rd_data_r;
    assign cl_sh_dma_pcis_rresp   = 2'b00;
    assign cl_sh_dma_pcis_rlast   = rd_last_r;
    assign cl_sh_dma_pcis_rvalid  = rd_valid_r;

    // Detect active slots inside an incoming 512-bit AXI4 write beat (opcode[7:0] != 0)
    wire [1:0] incoming_mask_w = {
        (sh_cl_dma_pcis_wdata[263:256] != 8'h00) && sh_cl_dma_pcis_wstrb[32],
        (sh_cl_dma_pcis_wdata[7:0]     != 8'h00) && sh_cl_dma_pcis_wstrb[0]
    };

    // Combinational pack of up to 4 OE frames for a 512-bit AXI4 read beat
    logic [2:0]   rd_pop_cnt_w;
    logic [511:0] rd_pack_w;
    always_comb begin
        rd_pop_cnt_w = 3'd0;
        rd_pack_w    = 512'd0;
        if (rd_status_mode_r) begin
            rd_pack_w[31:0]   = 32'h4E57_444D; // "NWDM"
            rd_pack_w[63:32]  = {25'd0, oe_cnt};
            rd_pack_w[95:64]  = dma_rx_frames_cnt;
            rd_pack_w[127:96] = dma_oe_frames_cnt;
        end else begin
            if (oe_cnt >= 7'd1) begin
                rd_pack_w[127:0] = oe_ring_mem[oe_rd_ptr];
                rd_pop_cnt_w     = 3'd1;
            end
            if (oe_cnt >= 7'd2) begin
                rd_pack_w[255:128] = oe_ring_mem[oe_rd_ptr + 6'd1];
                rd_pop_cnt_w       = 3'd2;
            end
            if (oe_cnt >= 7'd3) begin
                rd_pack_w[383:256] = oe_ring_mem[oe_rd_ptr + 6'd2];
                rd_pop_cnt_w       = 3'd3;
            end
            if (oe_cnt >= 7'd4) begin
                rd_pack_w[511:384] = oe_ring_mem[oe_rd_ptr + 6'd3];
                rd_pop_cnt_w       = 3'd4;
            end
        end
    end

    wire oe_push_w = s_axis_oe_tvalid && (oe_cap_beat == 1'b1) && (oe_cnt < 7'd64);
    wire rd_step_w = rd_active_r && (!rd_valid_r || sh_cl_dma_pcis_rready);
    wire [6:0] oe_pop_now_w = (rd_step_w && !rd_status_mode_r) ? {4'd0, rd_pop_cnt_w} : 7'd0;

    always_ff @(posedge clk_main_a0) begin
        if (!rst_main_n) begin
            rx_wr_ptr         <= 7'd0;
            rx_rd_ptr         <= 7'd0;
            rx_cnt            <= 8'd0;
            rx_emit_beat      <= 2'd0;
            wbeat_r           <= 512'd0;
            wbeat_mask_r      <= 2'd0;
            wbeat_busy_r      <= 1'b0;

            oe_wr_ptr         <= 6'd0;
            oe_rd_ptr         <= 6'd0;
            oe_cnt            <= 7'd0;
            oe_cap_beat       <= 1'b0;
            oe_b0_r           <= 64'd0;
            dma_rx_frames_cnt <= 32'd0;
            dma_oe_frames_cnt <= 32'd0;

            wr_active_r       <= 1'b0;
            wr_id_r           <= 16'd0;
            wr_resp_r         <= 1'b0;

            rd_active_r       <= 1'b0;
            rd_id_r           <= 16'd0;
            rd_rem_r          <= 8'd0;
            rd_status_mode_r  <= 1'b0;
            rd_data_r         <= 512'd0;
            rd_valid_r        <= 1'b0;
            rd_last_r         <= 1'b0;
        end else begin
            // AXI4 Write Address & Data Accept
            if (sh_cl_dma_pcis_awvalid && cl_sh_dma_pcis_awready) begin
                wr_active_r <= 1'b1;
                wr_id_r     <= sh_cl_dma_pcis_awid;
            end
            if (sh_cl_dma_pcis_wvalid && cl_sh_dma_pcis_wready) begin
                wbeat_r      <= sh_cl_dma_pcis_wdata;
                wbeat_mask_r <= incoming_mask_w;
                wbeat_busy_r <= (|incoming_mask_w);
                if (sh_cl_dma_pcis_wlast) begin
                    wr_active_r <= 1'b0;
                    wr_resp_r   <= 1'b1;
                end
            end
            if (wr_resp_r && sh_cl_dma_pcis_bready) begin
                wr_resp_r <= 1'b0;
            end

            // Unpack 1 frame/cycle from wbeat_r -> rx_frame_mem
            if (unpack_fire_w) begin
                rx_frame_mem[rx_wr_ptr] <= unpack_frame_w;
                rx_wr_ptr               <= rx_wr_ptr + 7'd1;
                dma_rx_frames_cnt       <= dma_rx_frames_cnt + 32'd1;
                wbeat_mask_r[unpack_slot_w] <= 1'b0;
                if ((wbeat_mask_r & ~(2'b01 << unpack_slot_w)) == 2'd0) begin
                    wbeat_busy_r <= 1'b0;
                end
            end

            // Pop 64-bit AXI-Stream RX (3 beats per 192-bit frame)
            if (rx_stream_fire_w) begin
                if (rx_emit_beat != 2'd2) begin
                    rx_emit_beat <= rx_emit_beat + 2'd1;
                end else begin
                    rx_emit_beat <= 2'd0;
                    rx_rd_ptr    <= rx_rd_ptr + 7'd1;
                end
            end
            rx_cnt <= rx_cnt
                      + (unpack_fire_w ? 8'd1 : 8'd0)
                      - ((rx_stream_fire_w && (rx_emit_beat == 2'd2)) ? 8'd1 : 8'd0);

            // Capture 2-beat OE cancel frames -> oe_ring_mem
            if (s_axis_oe_tvalid) begin
                if (!oe_cap_beat) begin
                    oe_b0_r     <= s_axis_oe_tdata;
                    oe_cap_beat <= 1'b1;
                end else begin
                    oe_cap_beat <= 1'b0;
                    if (oe_cnt < 7'd64) begin
                        oe_ring_mem[oe_wr_ptr] <= {s_axis_oe_tdata, oe_b0_r};
                        oe_wr_ptr              <= oe_wr_ptr + 6'd1;
                        dma_oe_frames_cnt      <= dma_oe_frames_cnt + 32'd1;
                    end
                end
            end

            // AXI4 Read Address & Burst Response
            if (sh_cl_dma_pcis_arvalid && cl_sh_dma_pcis_arready) begin
                rd_active_r      <= 1'b1;
                rd_id_r          <= sh_cl_dma_pcis_arid;
                rd_rem_r         <= sh_cl_dma_pcis_arlen;
                rd_status_mode_r <= sh_cl_dma_pcis_araddr[12];
            end else if (rd_step_w) begin
                rd_data_r  <= rd_pack_w;
                rd_valid_r <= 1'b1;
                rd_last_r  <= (rd_rem_r == 8'd0);
                if (!rd_status_mode_r) begin
                    oe_rd_ptr <= oe_rd_ptr + {3'd0, rd_pop_cnt_w};
                end
                if (rd_rem_r == 8'd0) begin
                    rd_active_r <= 1'b0;
                end else begin
                    rd_rem_r <= rd_rem_r - 8'd1;
                end
            end else if (rd_valid_r && sh_cl_dma_pcis_rready) begin
                rd_valid_r <= 1'b0;
                rd_last_r  <= 1'b0;
            end

            oe_cnt <= oe_cnt + (oe_push_w ? 7'd1 : 7'd0) - oe_pop_now_w;
        end
    end

    logic _unused_pcis_ok;
    assign _unused_pcis_ok = &{1'b0,
        sh_cl_dma_pcis_awaddr, sh_cl_dma_pcis_awlen, sh_cl_dma_pcis_awsize, sh_cl_dma_pcis_awburst,
        sh_cl_dma_pcis_wstrb, sh_cl_dma_pcis_arsize, sh_cl_dma_pcis_arburst,
        sh_cl_dma_pcis_araddr[63:13], sh_cl_dma_pcis_araddr[11:0], s_axis_oe_tlast,
        wbeat_r[511:448], wbeat_r[255:192]
    };

endmodule
