// Synthesis-only integration wrapper for the currently implemented NPU
// compute path. It does not change the production RTL hierarchy.
module npu_compute_top import cv32e40x_pkg::*;
#(
  parameter int unsigned ARRAY_DIM   = BANK_NUM,
  parameter int unsigned INPUT_WIDTH = 8,
  parameter int unsigned ACC_WIDTH   = 32
)(
  input  logic clk,
  input  logic rst_n,

  input  logic        cmd_valid_i,
  output logic        cmd_ready_o,
  input  logic [2:0]  cmd_opcode_i,
  input  logic [31:0] cmd_arg0_i,
  input  logic [31:0] cmd_arg1_i,
  output logic        rsp_valid_o,
  input  logic        rsp_ready_i,
  output logic [31:0] rsp_data_o,
  output logic        rsp_error_o,

  input logic [ARRAY_DIM-1:0]                 a_spm_wen_i,
  input logic [$clog2(BANK_DEPTH)-1:0]         a_spm_waddr_i,
  input logic [INPUT_WIDTH-1:0]               a_spm_wdata_i [0:ARRAY_DIM-1],
  input logic [ARRAY_DIM-1:0]                 b_spm_wen_i,
  input logic [$clog2(BANK_DEPTH)-1:0]         b_spm_waddr_i,
  input logic [INPUT_WIDTH-1:0]               b_spm_wdata_i [0:ARRAY_DIM-1],
  input logic [ARRAY_DIM-1:0]                 bias_spm_wen_i,
  input logic [$clog2(BANK_DEPTH)-1:0]         bias_spm_waddr_i,
  input logic [ACC_WIDTH-1:0]                 bias_spm_wdata_i [0:ARRAY_DIM-1],

  output logic                                busy_o,
  output logic                                done_o,
  output logic                                error_o,
  output logic signed [ACC_WIDTH-1:0]         result_data_o [0:ARRAY_DIM-1],
  output logic [ARRAY_DIM-1:0]                result_valid_o
);
  logic [ARRAY_DIM-1:0] a_ren;
  logic [ARRAY_DIM-1:0] b_ren;
  logic [$clog2(BANK_DEPTH)-1:0] a_raddr, b_raddr;
  logic [INPUT_WIDTH-1:0] a_rdata [0:ARRAY_DIM-1];
  logic [INPUT_WIDTH-1:0] b_rdata [0:ARRAY_DIM-1];
  logic [ARRAY_DIM-1:0] bias_ren;
  logic [$clog2(BANK_DEPTH)-1:0] bias_raddr;
  logic [ACC_WIDTH-1:0] bias_rdata_raw [0:ARRAY_DIM-1];
  logic signed [ACC_WIDTH-1:0] bias_rdata [0:ARRAY_DIM-1];

  logic array_en, array_clear;
  dataflow_e array_dataflow;
  prop_mode_e array_prop_mode;
  logic [ARRAY_DIM-1:0] array_a_valid, array_b_valid, array_c_valid;
  logic signed [INPUT_WIDTH-1:0] array_row_input [0:ARRAY_DIM-1];
  logic signed [ACC_WIDTH-1:0] array_b_input [0:ARRAY_DIM-1];
  logic signed [ACC_WIDTH-1:0] array_d_input [0:ARRAY_DIM-1];
  logic [$clog2(BANK_DEPTH)-1:0] unused_result_base;
  logic unused_result_start;

  for (genvar i = 0; i < ARRAY_DIM; i++) begin : gen_bias_signed_view
    assign bias_rdata[i] = $signed(bias_rdata_raw[i]);
  end

  scratchpad #(
    .DATA_WIDTH(INPUT_WIDTH)
  ) a_spm_u (
    .clk, .rst_n, .wen(a_spm_wen_i), .waddr(a_spm_waddr_i),
    .wdata(a_spm_wdata_i), .ren(a_ren), .raddr(a_raddr), .rdata(a_rdata)
  );

  scratchpad #(
    .DATA_WIDTH(ACC_WIDTH)
  ) bias_spm_u (
    .clk, .rst_n, .wen(bias_spm_wen_i), .waddr(bias_spm_waddr_i),
    .wdata(bias_spm_wdata_i), .ren(bias_ren), .raddr(bias_raddr), .rdata(bias_rdata_raw)
  );

  scratchpad #(
    .DATA_WIDTH(INPUT_WIDTH)
  ) b_spm_u (
    .clk, .rst_n, .wen(b_spm_wen_i), .waddr(b_spm_waddr_i),
    .wdata(b_spm_wdata_i), .ren(b_ren), .raddr(b_raddr), .rdata(b_rdata)
  );

  systolic_controller #(
    .ARRAY_DIM(ARRAY_DIM), .INPUT_WIDTH(INPUT_WIDTH),
    .ACC_WIDTH(ACC_WIDTH)
  ) controller_u (
    .clk, .rst_n,
    .cmd_valid_i, .cmd_ready_o, .cmd_opcode_i, .cmd_arg0_i, .cmd_arg1_i,
    .rsp_valid_o, .rsp_ready_i, .rsp_data_o, .rsp_error_o,
    .busy_o, .done_o, .error_o,
    .a_spm_ren_o(a_ren), .a_spm_raddr_o(a_raddr),
    .a_spm_rdata_i(a_rdata),
    .b_spm_ren_o(b_ren), .b_spm_raddr_o(b_raddr),
    .b_spm_rdata_i(b_rdata),
    .bias_spm_ren_o(bias_ren), .bias_spm_raddr_o(bias_raddr),
    .bias_spm_rdata_i(bias_rdata),
    .array_en_o(array_en), .array_clear_o(array_clear),
    .array_dataflow_o(array_dataflow), .array_prop_mode_o(array_prop_mode),
    .array_a_valid_o(array_a_valid), .array_b_valid_o(array_b_valid),
    .array_c_valid_o(array_c_valid), .array_row_input_o(array_row_input),
    .array_b_input_o(array_b_input), .array_d_input_o(array_d_input),
    .array_result_data_i(result_data_o),
    .array_result_valid_i(result_valid_o),
    .result_base_o(unused_result_base), .result_start_o(unused_result_start)
  );

  systolic_array #(
    .DIM(ARRAY_DIM), .INPUT_WIDTH(INPUT_WIDTH), .ACC_WIDTH(ACC_WIDTH)
  ) array_u (
    .clk, .rst_n, .en(array_en), .clear(array_clear),
    .a_valid(array_a_valid), .b_valid(array_b_valid),
    .c_valid(array_c_valid), .row_input(array_row_input),
    .col_input(array_b_input), .d_input(array_d_input),
    .prop_mode(array_prop_mode), .dataflow(array_dataflow),
    .result_data(result_data_o), .result_valid(result_valid_o)
  );
endmodule
