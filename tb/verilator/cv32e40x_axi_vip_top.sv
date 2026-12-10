// Testbench-only wrapper that injects independent AXI-channel backpressure
// around the existing Verilator top without modifying its symbolic link.
module cv32e40x_axi_vip_top #(
  parameter logic [31:0] AXI_SEED = 32'h1,
  parameter int unsigned AW_STALL_PCT = 35,
  parameter int unsigned W_STALL_PCT  = 45,
  parameter int unsigned B_STALL_PCT  = 30,
  parameter int unsigned AR_STALL_PCT = 40,
  parameter int unsigned R_STALL_PCT  = 50
) (
  input logic clk_i, rst_ni, scan_cg_en_i,
  input logic [31:0] boot_addr_i, dm_exception_addr_i, dm_halt_addr_i,
  input logic [31:0] mhartid_i, input logic [3:0] mimpid_patch_i,
  input logic [31:0] mtvec_addr_i,
  output logic instr_req_o, input logic instr_gnt_i, instr_rvalid_i,
  output logic [31:0] instr_addr_o, output logic [1:0] instr_memtype_o,
  output logic [2:0] instr_prot_o, output logic instr_dbg_o,
  input logic [31:0] instr_rdata_i, input logic instr_err_i,
  output logic data_req_o, input logic data_gnt_i, data_rvalid_i,
  output logic [31:0] data_addr_o, output logic [3:0] data_be_o,
  output logic data_we_o, output logic [31:0] data_wdata_o,
  output logic [1:0] data_memtype_o, output logic [2:0] data_prot_o,
  output logic data_dbg_o, output logic [5:0] data_atop_o,
  input logic [31:0] data_rdata_i, input logic data_err_i, data_exokay_i,
  output logic [7:0] dma_awid_o, output logic [31:0] dma_awaddr_o,
  output logic [2:0] dma_awsize_o, output logic [7:0] dma_awlen_o,
  output logic [1:0] dma_awburst_o, output logic dma_awvalid_o,
  input logic dma_awready_i,
  output logic [63:0] dma_wdata_o, output logic [7:0] dma_wstrb_o,
  output logic dma_wlast_o, dma_wvalid_o, input logic dma_wready_i,
  input logic [7:0] dma_bid_i, input logic [1:0] dma_bresp_i,
  input logic dma_bvalid_i, output logic dma_bready_o,
  output logic [7:0] dma_arid_o, output logic [31:0] dma_araddr_o,
  output logic [2:0] dma_arsize_o, output logic [7:0] dma_arlen_o,
  output logic [1:0] dma_arburst_o, output logic dma_arvalid_o,
  input logic dma_arready_i,
  input logic [7:0] dma_rid_i, input logic [63:0] dma_rdata_i,
  input logic [1:0] dma_rresp_i, input logic dma_rlast_i, dma_rvalid_i,
  output logic dma_rready_o,
  output logic [63:0] mcycle_o, input logic [63:0] time_i,
  input logic [31:0] irq_i, input logic wu_wfe_i, clic_irq_i,
  input logic [4:0] clic_irq_id_i, input logic [7:0] clic_irq_level_i,
  input logic [1:0] clic_irq_priv_i, input logic clic_irq_shv_i,
  output logic fencei_flush_req_o, input logic fencei_flush_ack_i,
  input logic debug_req_i, output logic debug_havereset_o,
  output logic debug_running_o, debug_halted_o, debug_pc_valid_o,
  output logic [31:0] debug_pc_o, input logic fetch_enable_i,
  output logic core_sleep_o
);
  logic [31:0] lfsr_q;
  logic aw_allow, w_allow, ar_allow;
  logic b_release_q, r_release_q;
  logic d_awvalid, d_awready, d_wvalid, d_wready, d_bvalid, d_bready;
  logic d_arvalid, d_arready, d_rvalid, d_rready;

  function automatic logic channel_allow(input logic [7:0] sample,
                                          input int unsigned stall_pct);
    channel_allow = (sample % 100) >= stall_pct;
  endfunction

  assign aw_allow = channel_allow(lfsr_q[7:0], AW_STALL_PCT);
  assign w_allow  = channel_allow(lfsr_q[15:8], W_STALL_PCT);
  assign ar_allow = channel_allow(lfsr_q[23:16], AR_STALL_PCT);

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      lfsr_q      <= AXI_SEED != 0 ? AXI_SEED : 32'h1;
      b_release_q <= 1'b0;
      r_release_q <= 1'b0;
    end else begin
      lfsr_q <= {lfsr_q[30:0],
                 lfsr_q[31] ^ lfsr_q[21] ^ lfsr_q[1] ^ lfsr_q[0]};
      if (!dma_bvalid_i)
        b_release_q <= 1'b0;
      else if (!b_release_q && channel_allow(lfsr_q[27:20], B_STALL_PCT))
        b_release_q <= 1'b1;
      if (!dma_rvalid_i)
        r_release_q <= 1'b0;
      else if (!r_release_q && channel_allow(lfsr_q[31:24], R_STALL_PCT))
        r_release_q <= 1'b1;
    end
  end

  // Gate both sides visible to the C++ model so its handshake accounting is
  // identical to the handshake observed by the DUT.
  assign d_awready   = dma_awready_i && aw_allow;
  assign dma_awvalid_o = d_awvalid && aw_allow;
  assign d_wready    = dma_wready_i && w_allow;
  assign dma_wvalid_o = d_wvalid && w_allow;
  assign d_arready   = dma_arready_i && ar_allow;
  assign dma_arvalid_o = d_arvalid && ar_allow;
  assign d_bvalid    = dma_bvalid_i && b_release_q;
  assign dma_bready_o = d_bready && b_release_q;
  assign d_rvalid    = dma_rvalid_i && r_release_q;
  assign dma_rready_o = d_rready && r_release_q;

  cv32e40x_verilator_top dut (
    .dma_awvalid_o(d_awvalid), .dma_awready_i(d_awready),
    .dma_wvalid_o(d_wvalid), .dma_wready_i(d_wready),
    .dma_bvalid_i(d_bvalid), .dma_bready_o(d_bready),
    .dma_arvalid_o(d_arvalid), .dma_arready_i(d_arready),
    .dma_rvalid_i(d_rvalid), .dma_rready_o(d_rready), .*
  );

  axi4_dma_protocol_checker #(.DATA_WIDTH(64)) dma_protocol_checker_i (
    .clk_i, .rst_ni,
    .awid_i(dma_awid_o), .awaddr_i(dma_awaddr_o), .awsize_i(dma_awsize_o),
    .awlen_i(dma_awlen_o), .awburst_i(dma_awburst_o),
    .awvalid_i(d_awvalid), .awready_i(d_awready),
    .wdata_i(dma_wdata_o), .wstrb_i(dma_wstrb_o), .wlast_i(dma_wlast_o),
    .wvalid_i(d_wvalid), .wready_i(d_wready),
    .bid_i(dma_bid_i), .bresp_i(dma_bresp_i),
    .bvalid_i(d_bvalid), .bready_i(d_bready),
    .arid_i(dma_arid_o), .araddr_i(dma_araddr_o), .arsize_i(dma_arsize_o),
    .arlen_i(dma_arlen_o), .arburst_i(dma_arburst_o),
    .arvalid_i(d_arvalid), .arready_i(d_arready),
    .rid_i(dma_rid_i), .rdata_i(dma_rdata_i), .rresp_i(dma_rresp_i),
    .rlast_i(dma_rlast_i), .rvalid_i(d_rvalid), .rready_i(d_rready)
  );
endmodule
