// Synthesis-only integration wrapper for the CPU data router, bidirectional
// DMA path, independent CPU OBI and DMA AXI main-memory ports, SPM router,
// and unified A/B/C adapters.
// The scratchpad macros stay outside and connect through the exposed bank ports.
module npu_infra_top import cv32e40x_pkg::*;
#(
  parameter int unsigned DATA_WIDTH = 8,
  parameter logic [31:0] DMA_MMIO_BASE = 32'h4000_0000,
  parameter logic [31:0] A_SPM_BASE    = 32'h5000_0000,
  parameter logic [31:0] B_SPM_BASE    = 32'h5001_0000,
  parameter logic [31:0] C_SPM_BASE    = 32'h5002_0000
) (
  input logic clk, input logic rst_n,
  input logic cpu_req_i, output logic cpu_gnt_o,
  input logic [31:0] cpu_addr_i, input logic [3:0] cpu_be_i,
  input logic cpu_we_i, input logic [31:0] cpu_wdata_i,
  input logic [1:0] cpu_memtype_i, input logic [2:0] cpu_prot_i,
  input logic cpu_dbg_i, input logic [5:0] cpu_atop_i,
  output logic cpu_rvalid_o, output logic [31:0] cpu_rdata_o,
  output logic cpu_err_o, output logic cpu_exokay_o,
  output logic mem_req_o, input logic mem_gnt_i,
  output obi_data_req_t mem_req_payload_o,
  input logic mem_rvalid_i, input obi_data_resp_t mem_resp_payload_i,
  axi4_full_if.master dma_mem_axi_if,

  output logic [BANK_NUM-1:0] a_wen_o,
  output logic [$clog2(BANK_DEPTH)-1:0] a_waddr_o,
  output logic [DATA_WIDTH-1:0] a_wdata_o [0:BANK_NUM-1],
  output logic [BANK_NUM-1:0] a_ren_o,
  output logic [$clog2(BANK_DEPTH)-1:0] a_raddr_o,
  input logic [DATA_WIDTH-1:0] a_rdata_i [0:BANK_NUM-1],

  output logic [BANK_NUM-1:0] b_wen_o,
  output logic [$clog2(BANK_DEPTH)-1:0] b_waddr_o,
  output logic [DATA_WIDTH-1:0] b_wdata_o [0:BANK_NUM-1],
  output logic [BANK_NUM-1:0] b_ren_o,
  output logic [$clog2(BANK_DEPTH)-1:0] b_raddr_o,
  input logic [DATA_WIDTH-1:0] b_rdata_i [0:BANK_NUM-1],

  output logic [BANK_NUM-1:0] c_wen_o,
  output logic [$clog2(BANK_DEPTH)-1:0] c_waddr_o,
  output logic [31:0] c_wdata_o [0:BANK_NUM-1],
  output logic [BANK_NUM-1:0] c_ren_o,
  output logic [$clog2(BANK_DEPTH)-1:0] c_raddr_o,
  input logic [31:0] c_rdata_i [0:BANK_NUM-1],
  output logic invalid_spm_addr_o
);
  localparam int unsigned SPM_SIZE_BYTES =
      BANK_NUM * BANK_DEPTH * (DATA_WIDTH / 8);

  cv32e40x_if_c_obi #(.REQ_TYPE(obi_data_req_t), .RESP_TYPE(obi_data_resp_t)) cpu_mem_if();
  cv32e40x_if_c_obi #(.REQ_TYPE(obi_data_req_t), .RESP_TYPE(obi_data_resp_t)) dma_cfg_if();
  axi4_lite_if dma_cfg_axi_if(.aclk(clk), .areset_n(rst_n));

  logic dma_spm_valid, dma_spm_ready, dma_spm_we;
  logic [31:0] dma_spm_addr, dma_spm_wdata;
  // Single DMA broadcasts the shift; router valid selects the target adapter.
  logic [2:0] dma_spm_row_shift;
  logic dma_spm_rsp_ready, dma_spm_rsp_valid;
  logic [31:0] dma_spm_rsp_rdata;
  logic a_valid, a_ready, a_we, a_rsp_ready, a_rsp_valid;
  logic b_valid, b_ready, b_we, b_rsp_ready, b_rsp_valid;
  logic c_valid, c_ready, c_we, c_rsp_ready, c_rsp_valid;
  logic [31:0] a_addr, a_wdata, a_rsp_rdata;
  logic [31:0] b_addr, b_wdata, b_rsp_rdata;
  logic [31:0] c_addr, c_wdata, c_rsp_rdata;

  assign mem_req_o = cpu_mem_if.s_req.req;
  assign mem_req_payload_o = cpu_mem_if.req_payload;
  assign cpu_mem_if.s_gnt.gnt = mem_gnt_i;
  assign cpu_mem_if.s_rvalid.rvalid = mem_rvalid_i;
  assign cpu_mem_if.resp_payload = mem_resp_payload_i;

  cpu_data_router #(.DMA_MMIO_BASE_ADDR(DMA_MMIO_BASE)) cpu_router_u (
    .clk, .rst_n, .cpu_req_i, .cpu_gnt_o, .cpu_addr_i, .cpu_be_i,
    .cpu_we_i, .cpu_wdata_i, .cpu_memtype_i, .cpu_prot_i, .cpu_dbg_i,
    .cpu_atop_i, .cpu_rvalid_o, .cpu_rdata_o, .cpu_err_o, .cpu_exokay_o,
    .m_cpu_mem_if(cpu_mem_if.master), .m_dma_cfg_if(dma_cfg_if.master)
  );

  obi_to_axi4_lite dma_cfg_bridge_u (
    .clk, .rst_n, .s_obi_if(dma_cfg_if.slave),
    .m_axi4_lite_if(dma_cfg_axi_if.master)
  );

  dma dma_u (
    .clk, .rst_n, .s_axi4_lite_if(dma_cfg_axi_if.slave),
    .m_axi4_full_if(dma_mem_axi_if),
    .spm_row_shift(dma_spm_row_shift),
    .spm_req_valid(dma_spm_valid), .spm_req_addr(dma_spm_addr),
    .spm_req_we(dma_spm_we), .spm_req_wdata(dma_spm_wdata),
    .spm_rsp_ready(dma_spm_rsp_ready), .spm_rsp_rdata(dma_spm_rsp_rdata),
    .spm_rsp_valid(dma_spm_rsp_valid), .spm_req_ready(dma_spm_ready)
  );

  spm_write_router #(
    .A_SPM_BASE(A_SPM_BASE), .B_SPM_BASE(B_SPM_BASE),
    .C_SPM_BASE(C_SPM_BASE), .SPM_SIZE_BYTES(SPM_SIZE_BYTES)
  ) spm_router_u (
    .clk, .rst_n, .dma_valid_i(dma_spm_valid), .dma_addr_i(dma_spm_addr),
    .dma_we_i(dma_spm_we), .dma_wdata_i(dma_spm_wdata),
    .dma_ready_o(dma_spm_ready), .dma_rsp_ready_i(dma_spm_rsp_ready),
    .dma_rsp_valid_o(dma_spm_rsp_valid), .dma_rsp_rdata_o(dma_spm_rsp_rdata),
    .invalid_addr_o(invalid_spm_addr_o),
    .a_valid_o(a_valid), .a_addr_o(a_addr), .a_we_o(a_we),
    .a_wdata_o(a_wdata), .a_ready_i(a_ready),
    .a_rsp_ready_o(a_rsp_ready), .a_rsp_valid_i(a_rsp_valid), .a_rsp_rdata_i(a_rsp_rdata),
    .b_valid_o(b_valid), .b_addr_o(b_addr), .b_we_o(b_we),
    .b_wdata_o(b_wdata), .b_ready_i(b_ready),
    .b_rsp_ready_o(b_rsp_ready), .b_rsp_valid_i(b_rsp_valid), .b_rsp_rdata_i(b_rsp_rdata),
    .c_valid_o(c_valid), .c_addr_o(c_addr), .c_we_o(c_we),
    .c_wdata_o(c_wdata), .c_ready_i(c_ready),
    .c_rsp_ready_o(c_rsp_ready), .c_rsp_valid_i(c_rsp_valid), .c_rsp_rdata_i(c_rsp_rdata)
  );

  spm_adapter #(.DATA_WIDTH(DATA_WIDTH))
  a_adapter_u (
    .spm_row_shift(dma_spm_row_shift),
    .clk, .rst_n, .spm_req_valid(a_valid), .spm_req_addr(a_addr),
    .spm_req_we(a_we), .spm_req_wdata(a_wdata), .spm_req_ready(a_ready),
    .spm_rsp_ready(a_rsp_ready), .spm_rsp_rdata(a_rsp_rdata), .spm_rsp_valid(a_rsp_valid),
    .wen(a_wen_o), .waddr(a_waddr_o), .wdata(a_wdata_o),
    .ren(a_ren_o), .raddr(a_raddr_o), .rdata(a_rdata_i)
  );

  spm_adapter #(.DATA_WIDTH(DATA_WIDTH))
  b_adapter_u (
    .spm_row_shift(dma_spm_row_shift),
    .clk, .rst_n, .spm_req_valid(b_valid), .spm_req_addr(b_addr),
    .spm_req_we(b_we), .spm_req_wdata(b_wdata), .spm_req_ready(b_ready),
    .spm_rsp_ready(b_rsp_ready), .spm_rsp_rdata(b_rsp_rdata), .spm_rsp_valid(b_rsp_valid),
    .wen(b_wen_o), .waddr(b_waddr_o), .wdata(b_wdata_o),
    .ren(b_ren_o), .raddr(b_raddr_o), .rdata(b_rdata_i)
  );

  // C SPM reuses spm_adapter; only the per-bank data width changes.
  spm_adapter #(.DATA_WIDTH(32))
  c_adapter_u (
    .spm_row_shift(dma_spm_row_shift),
    .clk, .rst_n, .spm_req_valid(c_valid), .spm_req_addr(c_addr),
    .spm_req_we(c_we), .spm_req_wdata(c_wdata), .spm_req_ready(c_ready),
    .spm_rsp_ready(c_rsp_ready), .spm_rsp_rdata(c_rsp_rdata), .spm_rsp_valid(c_rsp_valid),
    .wen(c_wen_o), .waddr(c_waddr_o), .wdata(c_wdata_o),
    .ren(c_ren_o), .raddr(c_raddr_o), .rdata(c_rdata_i)
  );

  initial begin
    assert (DATA_WIDTH == 8)
      else $error("npu_infra_top expects 8-bit A/B SPM banks");
  end
endmodule
