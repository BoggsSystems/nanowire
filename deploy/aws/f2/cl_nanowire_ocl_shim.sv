// AWS EC2 F2 Custom Logic (CL) OCL AXI4-Lite Shim for Nanowire Appliance
// Bridges AWS F2 Shell OCL BAR0 (32-bit AXI4-Lite @ clk_main_a0) to:
//   - 0x0000 - 0x0FFF: nanowire_appliance_top AXI4-Lite CSRs
//   - 0x1000 - 0x1030: 64-bit AXI-Stream RX injector & OE/TAP capture FIFOs

module cl_nanowire_ocl_shim (
    input  logic        clk_main_a0,
    input  logic        rst_main_n,

    // AWS F2 OCL 32-bit AXI4-Lite Slave Interface
    input  logic [31:0] s_axi_awaddr,
    input  logic        s_axi_awvalid,
    output logic        s_axi_awready,
    input  logic [31:0] s_axi_wdata,
    input  logic [3:0]  s_axi_wstrb,
    input  logic        s_axi_wvalid,
    output logic        s_axi_wready,
    output logic [1:0]  s_axi_bresp,
    output logic        s_axi_bvalid,
    input  logic        s_axi_bready,

    input  logic [31:0] s_axi_araddr,
    input  logic        s_axi_arvalid,
    output logic        s_axi_arready,
    output logic [31:0] s_axi_rdata,
    output logic [1:0]  s_axi_rresp,
    output logic        s_axi_rvalid,
    input  logic        s_axi_rready,

    // High-Throughput 512-bit PCIS DMA Ingress & OE Monitor Tap
    input  logic [63:0] s_axis_dma_rx_tdata,
    input  logic        s_axis_dma_rx_tvalid,
    output logic        s_axis_dma_rx_tready,
    input  logic        s_axis_dma_rx_tlast,

    output logic [63:0] m_axis_oe_tdata,
    output logic        m_axis_oe_tvalid,
    output logic        m_axis_oe_tlast,

    // Physical Hardware Safety & Status LEDs
    output logic        tx_laser_en,
    output logic        bypass_relay_en,
    output logic        active_bank_out,
    output logic [1:0]  effective_op_mode_out
);

    // -------------------------------------------------------------------------
    // Appliance AXI4-Lite <-> Shim AXI4-Lite Router (0x0000..0x0FFF vs >=0x1000)
    // -------------------------------------------------------------------------
    logic        app_awvalid, app_awready;
    logic        app_wvalid, app_wready;
    logic [1:0]  app_bresp;
    logic        app_bvalid, app_bready;
    logic        app_arvalid, app_arready;
    logic [31:0] app_rdata;
    logic [1:0]  app_rresp;
    logic        app_rvalid, app_rready;

    logic [63:0] rx_tdata;
    logic        rx_tvalid;
    logic        rx_tready;
    logic        rx_tlast;

    logic [63:0] oe_tdata;
    logic        oe_tvalid;
    logic        oe_tlast;

    logic [63:0] tap_tdata;
    logic        tap_tvalid;
    logic        tap_tlast;

    logic [31:0] rx_data_lo_r;
    logic [3:0]  rx_ctrl_r; // [0]=tlast, [1]=ptp_locked, [2]=hw_epo_kill_in, [3]=session_reset
    logic [63:0] ptp_ts_ns_r;
    logic        watchdog_expired_w;

    // 16-entry OE & TAP Capture FIFOs
    logic [63:0] oe_fifo_mem  [16];
    logic [3:0]  oe_wr_ptr, oe_rd_ptr;
    logic [4:0]  oe_cnt;

    logic [63:0] tap_fifo_mem [16];
    logic [3:0]  tap_wr_ptr, tap_rd_ptr;
    logic [4:0]  tap_cnt;

    // Local shim AXI4-Lite write & read latches (>= 0x1000)
    logic        shim_aw_lat, shim_w_lat;
    logic [31:0] shim_aw_addr_r, shim_w_data_r;
    logic        shim_bvalid_r;
    logic        shim_rvalid_r;
    logic [31:0] shim_rdata_r;

    // Track active write/read transaction target (0 = appliance, 1 = shim)
    logic        wr_pending_r, wr_target_shim_r;
    logic        rd_pending_r, rd_target_shim_r;

    wire is_shim_aw_w = (s_axi_awaddr[15:12] != 4'h0);
    wire is_shim_ar_w = (s_axi_araddr[15:12] != 4'h0);

    wire [63:0] app_rx_tdata_w  = s_axis_dma_rx_tvalid ? s_axis_dma_rx_tdata : rx_tdata;
    wire        app_rx_tvalid_w = s_axis_dma_rx_tvalid || rx_tvalid;
    wire        app_rx_tlast_w  = s_axis_dma_rx_tvalid ? s_axis_dma_rx_tlast : rx_tlast;
    assign s_axis_dma_rx_tready = rx_tready;

    assign m_axis_oe_tdata  = oe_tdata;
    assign m_axis_oe_tvalid = oe_tvalid;
    assign m_axis_oe_tlast  = oe_tlast;

    // -------------------------------------------------------------------------
    // Nanowire 1,024-Symbol Appliance Instance (Single-Clock @ clk_main_a0)
    // -------------------------------------------------------------------------
    nanowire_appliance_top u_nanowire_app (
        .clk                   (clk_main_a0),
        .rst_n                 (rst_main_n),
        .s_axi_aclk            (clk_main_a0),
        .s_axi_aresetn         (rst_main_n),

        .s_axi_awaddr          (s_axi_awaddr[11:0]),
        .s_axi_awvalid         (app_awvalid),
        .s_axi_awready         (app_awready),
        .s_axi_wdata           (s_axi_wdata),
        .s_axi_wstrb           (s_axi_wstrb),
        .s_axi_wvalid          (app_wvalid),
        .s_axi_wready          (app_wready),
        .s_axi_bresp           (app_bresp),
        .s_axi_bvalid          (app_bvalid),
        .s_axi_bready          (app_bready),

        .s_axi_araddr          (s_axi_araddr[11:0]),
        .s_axi_arvalid         (app_arvalid),
        .s_axi_arready         (app_arready),
        .s_axi_rdata           (app_rdata),
        .s_axi_rresp           (app_rresp),
        .s_axi_rvalid          (app_rvalid),
        .s_axi_rready          (app_rready),

        .s_axis_rx_tdata       (app_rx_tdata_w),
        .s_axis_rx_tvalid      (app_rx_tvalid_w),
        .s_axis_rx_tready      (rx_tready),
        .s_axis_rx_tlast       (app_rx_tlast_w),

        .m_axis_oe_tdata       (oe_tdata),
        .m_axis_oe_tvalid      (oe_tvalid),
        .m_axis_oe_tready      (1'b1),
        .m_axis_oe_tlast       (oe_tlast),

        .m_axis_tap_tdata      (tap_tdata),
        .m_axis_tap_tvalid     (tap_tvalid),
        .m_axis_tap_tready     (1'b1),
        .m_axis_tap_tlast      (tap_tlast),

        .ptp_ts_ns             (ptp_ts_ns_r),
        .ptp_locked            (rx_ctrl_r[1]),
        .hw_epo_kill_in        (rx_ctrl_r[2]),
        .session_reset         (rx_ctrl_r[3]),

        .tx_laser_en           (tx_laser_en),
        .bypass_relay_en       (bypass_relay_en),
        .active_bank_out       (active_bank_out),
        .effective_op_mode_out (effective_op_mode_out),
        .watchdog_expired_out  (watchdog_expired_w)
    );

    // -------------------------------------------------------------------------
    // AXI4-Lite Steering Mux (0x0000..0x0FFF -> Appliance, >=0x1000 -> Shim)
    // -------------------------------------------------------------------------
    wire shim_awready_w = !shim_aw_lat && !shim_bvalid_r;
    wire shim_wready_w  = !shim_w_lat  && !shim_bvalid_r;
    wire shim_arready_w = !shim_rvalid_r;

    assign app_awvalid = s_axi_awvalid && !wr_pending_r && !is_shim_aw_w;
    assign app_wvalid  = s_axi_wvalid  && !(wr_pending_r && wr_target_shim_r) && (!is_shim_aw_w || (wr_pending_r && !wr_target_shim_r));
    assign app_bready  = s_axi_bready  && wr_pending_r && !wr_target_shim_r;

    assign app_arvalid = s_axi_arvalid && !rd_pending_r && !is_shim_ar_w;
    assign app_rready  = s_axi_rready  && rd_pending_r && !rd_target_shim_r;

    assign s_axi_awready = is_shim_aw_w ? (!wr_pending_r && shim_awready_w) : (!wr_pending_r && app_awready);
    assign s_axi_wready  = (wr_pending_r ? wr_target_shim_r : is_shim_aw_w) ? shim_wready_w : app_wready;
    assign s_axi_bresp   = wr_target_shim_r ? 2'b00 : app_bresp;
    assign s_axi_bvalid  = wr_target_shim_r ? shim_bvalid_r : app_bvalid;

    assign s_axi_arready = is_shim_ar_w ? (!rd_pending_r && shim_arready_w) : (!rd_pending_r && app_arready);
    assign s_axi_rdata   = rd_target_shim_r ? shim_rdata_r : app_rdata;
    assign s_axi_rresp   = rd_target_shim_r ? 2'b00 : app_rresp;
    assign s_axi_rvalid  = rd_target_shim_r ? shim_rvalid_r : app_rvalid;

    wire shim_wr_fire_w = (shim_aw_lat || (s_axi_awvalid && is_shim_aw_w && !wr_pending_r)) &&
                          (shim_w_lat  || (s_axi_wvalid  && (wr_pending_r ? wr_target_shim_r : is_shim_aw_w))) &&
                          !shim_bvalid_r;
    wire [31:0] shim_wr_addr_w = shim_aw_lat ? shim_aw_addr_r : s_axi_awaddr;
    wire [31:0] shim_wr_data_w = shim_w_lat  ? shim_w_data_r  : s_axi_wdata;

    wire oe_push_w  = oe_tvalid  && (oe_cnt  < 5'd16);
    wire tap_push_w = tap_tvalid && (tap_cnt < 5'd16);
    wire oe_pop_w   = s_axi_arvalid && s_axi_arready && is_shim_ar_w && (s_axi_araddr[11:0] == 12'h014) && (oe_cnt  > 5'd0);
    wire tap_pop_w  = s_axi_arvalid && s_axi_arready && is_shim_ar_w && (s_axi_araddr[11:0] == 12'h024) && (tap_cnt > 5'd0);

    always_ff @(posedge clk_main_a0) begin
        if (!rst_main_n) begin
            shim_aw_lat      <= 1'b0;
            shim_w_lat       <= 1'b0;
            shim_aw_addr_r   <= 32'd0;
            shim_w_data_r    <= 32'd0;
            shim_bvalid_r    <= 1'b0;
            shim_rvalid_r    <= 1'b0;
            shim_rdata_r     <= 32'd0;
            wr_pending_r     <= 1'b0;
            wr_target_shim_r <= 1'b0;
            rd_pending_r     <= 1'b0;
            rd_target_shim_r <= 1'b0;

            rx_data_lo_r     <= 32'd0;
            rx_ctrl_r        <= 4'b0010; // ptp_locked=1 by default
            rx_tdata         <= 64'd0;
            rx_tvalid        <= 1'b0;
            rx_tlast         <= 1'b0;
            ptp_ts_ns_r      <= 64'd1700000000000000000;

            oe_wr_ptr        <= 4'd0;
            oe_rd_ptr        <= 4'd0;
            oe_cnt           <= 5'd0;
            tap_wr_ptr       <= 4'd0;
            tap_rd_ptr       <= 4'd0;
            tap_cnt          <= 5'd0;
        end else begin
            ptp_ts_ns_r <= ptp_ts_ns_r + 64'd8; // ~125 MHz 8 ns tick
            if (rx_tvalid && rx_tready) begin
                rx_tvalid <= 1'b0;
            end

            // Track AXI-Lite transaction routing
            if (!wr_pending_r && s_axi_awvalid && s_axi_awready) begin
                wr_pending_r     <= 1'b1;
                wr_target_shim_r <= is_shim_aw_w;
            end else if (wr_pending_r && s_axi_bvalid && s_axi_bready) begin
                wr_pending_r     <= 1'b0;
                wr_target_shim_r <= 1'b0;
            end

            if (!rd_pending_r && s_axi_arvalid && s_axi_arready) begin
                rd_pending_r     <= 1'b1;
                rd_target_shim_r <= is_shim_ar_w;
            end else if (rd_pending_r && s_axi_rvalid && s_axi_rready) begin
                rd_pending_r     <= 1'b0;
                rd_target_shim_r <= 1'b0;
            end

            // Shim AXI4-Lite Write Handshake
            if (s_axi_awvalid && is_shim_aw_w && !wr_pending_r && shim_awready_w && !shim_wr_fire_w) begin
                shim_aw_lat    <= 1'b1;
                shim_aw_addr_r <= s_axi_awaddr;
            end
            if (s_axi_wvalid && (wr_pending_r ? wr_target_shim_r : is_shim_aw_w) && shim_wready_w && !shim_wr_fire_w) begin
                shim_w_lat    <= 1'b1;
                shim_w_data_r <= s_axi_wdata;
            end
            if (shim_wr_fire_w) begin
                shim_aw_lat   <= 1'b0;
                shim_w_lat    <= 1'b0;
                shim_bvalid_r <= 1'b1;
                case (shim_wr_addr_w[11:0])
                    12'h000: rx_data_lo_r <= shim_wr_data_w;
                    12'h004: begin
                        rx_tdata  <= {shim_wr_data_w, rx_data_lo_r};
                        rx_tvalid <= 1'b1;
                        rx_tlast  <= rx_ctrl_r[0];
                    end
                    12'h008: rx_ctrl_r <= shim_wr_data_w[3:0];
                    default: ;
                endcase
            end else if (shim_bvalid_r && s_axi_bready) begin
                shim_bvalid_r <= 1'b0;
            end

            // Shim AXI4-Lite Read Handshake
            if (s_axi_arvalid && s_axi_arready && is_shim_ar_w) begin
                shim_rvalid_r <= 1'b1;
                case (s_axi_araddr[11:0])
                    12'h000: shim_rdata_r <= rx_data_lo_r;
                    12'h008: shim_rdata_r <= {28'd0, rx_ctrl_r};
                    12'h010: shim_rdata_r <= (oe_cnt  > 5'd0) ? oe_fifo_mem[oe_rd_ptr][31:0]   : 32'd0;
                    12'h014: shim_rdata_r <= (oe_cnt  > 5'd0) ? oe_fifo_mem[oe_rd_ptr][63:32]  : 32'd0;
                    12'h018: shim_rdata_r <= {27'd0, oe_cnt};
                    12'h020: shim_rdata_r <= (tap_cnt > 5'd0) ? tap_fifo_mem[tap_rd_ptr][31:0] : 32'd0;
                    12'h024: shim_rdata_r <= (tap_cnt > 5'd0) ? tap_fifo_mem[tap_rd_ptr][63:32]: 32'd0;
                    12'h028: shim_rdata_r <= {27'd0, tap_cnt};
                    12'h030: shim_rdata_r <= 32'h4E57_4632; // "NWF2"
                    default: shim_rdata_r <= 32'd0;
                endcase
            end else if (shim_rvalid_r && s_axi_rready) begin
                shim_rvalid_r <= 1'b0;
            end

            // OE & TAP Capture FIFOs
            if (oe_push_w) begin
                oe_fifo_mem[oe_wr_ptr] <= oe_tdata;
                oe_wr_ptr              <= oe_wr_ptr + 4'd1;
            end
            if (oe_pop_w) begin
                oe_rd_ptr <= oe_rd_ptr + 4'd1;
            end
            oe_cnt <= oe_cnt + (oe_push_w ? 5'd1 : 5'd0) - (oe_pop_w ? 5'd1 : 5'd0);

            if (tap_push_w) begin
                tap_fifo_mem[tap_wr_ptr] <= tap_tdata;
                tap_wr_ptr               <= tap_wr_ptr + 4'd1;
            end
            if (tap_pop_w) begin
                tap_rd_ptr <= tap_rd_ptr + 4'd1;
            end
            tap_cnt <= tap_cnt + (tap_push_w ? 5'd1 : 5'd0) - (tap_pop_w ? 5'd1 : 5'd0);
        end
    end

    logic _unused_shim_ok;
    assign _unused_shim_ok = &{1'b0, watchdog_expired_w, oe_tlast, tap_tlast, s_axi_awaddr[31:16], s_axi_araddr[31:16], shim_wr_addr_w[31:12]};

endmodule
