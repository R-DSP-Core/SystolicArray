// Copyright (c) 2026
//
// Single-outstanding bridge from the CV32E40X compressed OBI data interface
// to an AXI4-Lite master port.  It is intended for non-bufferable MMIO
// accesses such as the DMA control/status register window.

module obi_to_axi4_lite import cv32e40x_pkg::*;
(
    input logic clk,
    input logic rst_n,

    cv32e40x_if_c_obi.slave s_obi_if,
    axi4_lite_if.master     m_axi4_lite_if
);

    typedef enum logic [1:0] {
        BRIDGE_IDLE,
        BRIDGE_AXI_WRITE,
        BRIDGE_AXI_READ,
        BRIDGE_OBI_ERROR
    } bridge_state_e;

    bridge_state_e state_q;

    logic [31:0] req_addr_q;
    logic [31:0] req_wdata_q;
    logic        aw_pending_q;
    logic        w_pending_q;
    logic        ar_pending_q;

    logic obi_accept;
    logic axi_aw_fire;
    logic axi_w_fire;
    logic axi_b_fire;
    logic axi_ar_fire;
    logic axi_r_fire;

    assign obi_accept = s_obi_if.s_req.req && s_obi_if.s_gnt.gnt;
    assign axi_aw_fire = m_axi4_lite_if.awvalid && m_axi4_lite_if.awready;
    assign axi_w_fire  = m_axi4_lite_if.wvalid  && m_axi4_lite_if.wready;
    assign axi_b_fire  = m_axi4_lite_if.bvalid  && m_axi4_lite_if.bready;
    assign axi_ar_fire = m_axi4_lite_if.arvalid && m_axi4_lite_if.arready;
    assign axi_r_fire  = m_axi4_lite_if.rvalid  && m_axi4_lite_if.rready;

    // OBI has one request channel.  Grant only when the bridge has room to
    // retain the complete request until all corresponding AXI channels finish.
    assign s_obi_if.s_gnt.gnt = (state_q == BRIDGE_IDLE);

    // AXI write address and data are independent.  Their payloads are held in
    // registers and each VALID remains asserted until its own READY handshake.
    assign m_axi4_lite_if.awaddr  = req_addr_q;
    assign m_axi4_lite_if.awvalid = (state_q == BRIDGE_AXI_WRITE) && aw_pending_q;
    assign m_axi4_lite_if.wdata   = req_wdata_q;
    assign m_axi4_lite_if.wvalid  = (state_q == BRIDGE_AXI_WRITE) && w_pending_q;
    assign m_axi4_lite_if.bready  = (state_q == BRIDGE_AXI_WRITE);

    assign m_axi4_lite_if.araddr  = req_addr_q;
    assign m_axi4_lite_if.arvalid = (state_q == BRIDGE_AXI_READ) && ar_pending_q;
    assign m_axi4_lite_if.rready  = (state_q == BRIDGE_AXI_READ);

    // OBI responses have no READY.  Forward the AXI response for exactly the
    // cycle in which it is accepted.  AXI SLVERR/DECERR both map to OBI err[0].
    always_comb begin
        s_obi_if.s_rvalid.rvalid = 1'b0;
        s_obi_if.resp_payload    = '0;

        unique case (state_q)
            BRIDGE_AXI_WRITE: begin
                s_obi_if.s_rvalid.rvalid   = m_axi4_lite_if.bvalid;
                s_obi_if.resp_payload.err  = {1'b0, m_axi4_lite_if.bresp[1]};
                s_obi_if.resp_payload.rdata = '0;
            end

            BRIDGE_AXI_READ: begin
                s_obi_if.s_rvalid.rvalid   = m_axi4_lite_if.rvalid;
                s_obi_if.resp_payload.rdata = m_axi4_lite_if.rdata;
                s_obi_if.resp_payload.err  = {1'b0, m_axi4_lite_if.rresp[1]};
            end

            // The reduced AXI4-Lite interface has neither ATOP nor WSTRB.
            // Complete unsupported atomic/partial writes locally with an error.
            BRIDGE_OBI_ERROR: begin
                s_obi_if.s_rvalid.rvalid = 1'b1;
                s_obi_if.resp_payload.err = 2'b01;
            end

            default: begin
            end
        endcase
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state_q      <= BRIDGE_IDLE;
            req_addr_q   <= '0;
            req_wdata_q  <= '0;
            aw_pending_q <= 1'b0;
            w_pending_q  <= 1'b0;
            ar_pending_q <= 1'b0;
        end else begin
            unique case (state_q)
                BRIDGE_IDLE: begin
                    aw_pending_q <= 1'b0;
                    w_pending_q  <= 1'b0;
                    ar_pending_q <= 1'b0;

                    if (obi_accept) begin
                        req_addr_q  <= s_obi_if.req_payload.addr;
                        req_wdata_q <= s_obi_if.req_payload.wdata;
                        if (s_obi_if.req_payload.atop != 6'b0) begin
                            state_q <= BRIDGE_OBI_ERROR;
                        end else if (s_obi_if.req_payload.we &&
                                     s_obi_if.req_payload.be != 4'b1111) begin
                            state_q <= BRIDGE_OBI_ERROR;
                        end else if (s_obi_if.req_payload.we) begin
                            state_q      <= BRIDGE_AXI_WRITE;
                            aw_pending_q <= 1'b1;
                            w_pending_q  <= 1'b1;
                        end else begin
                            state_q      <= BRIDGE_AXI_READ;
                            ar_pending_q <= 1'b1;
                        end
                    end
                end

                BRIDGE_AXI_WRITE: begin
                    if (axi_aw_fire)
                        aw_pending_q <= 1'b0;
                    if (axi_w_fire)
                        w_pending_q <= 1'b0;
                    if (axi_b_fire)
                        state_q <= BRIDGE_IDLE;
                end

                BRIDGE_AXI_READ: begin
                    if (axi_ar_fire)
                        ar_pending_q <= 1'b0;
                    if (axi_r_fire)
                        state_q <= BRIDGE_IDLE;
                end

                BRIDGE_OBI_ERROR: begin
                    state_q <= BRIDGE_IDLE;
                end

                default: begin
                    state_q <= BRIDGE_IDLE;
                end
            endcase
        end
    end

endmodule
