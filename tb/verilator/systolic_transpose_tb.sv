// Verify the first K groups of A inputs using the real write adapter, memory
// and controller. This does not test GEMM, B reads, draining or ACC writes.
module systolic_transpose_tb;
  import cv32e40x_pkg::*;
  logic clk = 0, rst_n = 0;
  logic write_valid = 0, write_ready;
  logic [31:0] write_addr = 0, write_data = 0;
  logic [2:0] shift = 0;
  logic [BANK_NUM-1:0] mem_wen, mem_ren, a_valid;
  logic [$clog2(BANK_DEPTH)-1:0] mem_waddr [0:BANK_NUM-1];
  logic [$clog2(BANK_DEPTH)-1:0] mem_raddr [0:BANK_NUM-1];
  logic [7:0] mem_wdata [0:BANK_NUM-1], mem_rdata [0:BANK_NUM-1];
  logic signed [7:0] a_input [0:BANK_NUM-1];
  logic signed [31:0] b_data [0:BANK_NUM-1], result_data [0:BANK_NUM-1];
  logic cmd_valid = 0, cmd_ready, array_en;
  logic [2:0] opcode = 0;
  logic [31:0] arg0 = 0, arg1 = 0;
  int rows, cols, base_row, groups, checks;
  string test_name;

  spm_adapter #(.DATA_WIDTH(8)) writer (
    .clk, .rst_n, .spm_req_valid(write_valid), .spm_req_ready(write_ready),
    .spm_req_addr(write_addr), .spm_req_we(1'b1), .spm_req_wdata(write_data),
    .spm_row_shift(shift), .spm_rsp_ready(1'b1),
    .spm_rsp_valid(), .spm_rsp_rdata(),
    .bank_wen(mem_wen), .row_waddr(mem_waddr), .wdata(mem_wdata),
    .bank_ren(), .bank_raddr(), .rdata(mem_rdata)
  );
  scratchpad #(.DATA_WIDTH(8)) memory (
    .clk, .rst_n, .bank_wen(mem_wen), .row_waddr(mem_waddr), .wdata(mem_wdata),
    .bank_ren(mem_ren), .row_raddr(mem_raddr), .rdata(mem_rdata)
  );
  systolic_controller dut (
    .clk, .rst_n, .cmd_valid_i(cmd_valid), .cmd_ready_o(cmd_ready),
    .cmd_opcode_i(opcode), .cmd_arg0_i(arg0), .cmd_arg1_i(arg1),
    .rsp_valid_o(), .rsp_ready_i(1'b1), .rsp_data_o(), .rsp_error_o(),
    .busy_o(), .done_o(), .error_o(),
    .a_bank_ren(mem_ren), .a_row_raddr(mem_raddr), .a_rdata(mem_rdata),
    .b_bank_ren(), .b_row_raddr(), .b_rdata(b_data),
    .acc_req_valid(), .acc_req_ready(1'b1), .acc_req_row_addr(),
    .acc_busy(1'b0),
    .acc_mode(), .acc_req_we(), .acc_req_bank_wen(), .acc_bank_ren(), .acc_req_wdata(),
    .array_en_o(array_en), .array_clear_o(), .array_dataflow_o(), .array_prop_mode_o(),
    .array_a_valid_o(a_valid), .array_b_valid_o(), .array_c_valid_o(),
    .array_a_input_o(a_input), .array_b_input_o(), .array_d_input_o(),
    .array_result_data_i(result_data), .array_result_valid_i('0)
  );

  function automatic logic signed [7:0] element(input int row, col);
    return 8'((row * 17 + col * 11) % 127 - 63);
  endfunction

  task automatic tick;
    #5; clk = 1;
    #5; clk = 0;
  endtask

  task automatic command(input logic [2:0] op,
                          input logic [31:0] operand0, operand1);
    cmd_valid = 1; opcode = op; arg0 = operand0; arg1 = operand1;
    #1;
    if (!cmd_ready) $fatal(1, "Command not ready: opcode=%0d", op);
    tick(); cmd_valid = 0; #1;
  endtask

  initial begin
    test_name = "rect";
    if ($value$plusargs("test=%s", test_name)) begin end
    case (test_name)
      "rect": begin rows = 2; cols = 3; base_row = 10; end
      "wrap": begin rows = 2; cols = 8; base_row = 10; end
      "full": begin rows = 8; cols = 8; base_row = 133; end
      "last": begin rows = 1; cols = 1; base_row = 255; end
      default: $fatal(1, "Unknown test=%s", test_name);
    endcase
    if (BANK_NUM != 8 || BANK_DEPTH != 256)
      $fatal(1, "These directed cases require eight banks with 256 rows");
    b_data = '{default: 32'sd1};
    result_data = '{default: '0};
    groups = 0; checks = 0;
    repeat (3) tick(); rst_n = 1; tick();

    // Load padded logical rows exactly as the V3 DMA helper does: each row
    // uses its own shift and two 32-bit word writes to the INT8 adapter.
    for (int row = 0; row < rows; row++) begin
      for (int word_index = 0; word_index < 2; word_index++) begin
        write_addr = 32'((base_row + row) * 8 + word_index * 4);
        shift = 3'(row);
        for (int byte_index = 0; byte_index < 4; byte_index++)
          write_data[byte_index*8 +: 8] = element(row, word_index*4 + byte_index);
        write_valid = 1; #1;
        if (!write_ready) $fatal(1, "Write adapter not ready");
        tick();
      end
    end
    write_valid = 0; #1;
    command(0, 0, 11); // OS, ACC row 11; no result producer in this test
    tick();
    command(1, 32'(rows | (1 << 16)), 32'(cols));
    tick();
    command(2, 32'(base_row * 8), 0); // explicit byte offsets

    // Compare logical A[row][k] directly at the array boundary. The expected
    // values do not depend on the DUT's bank selector or read addresses.
    for (int cycle = 0; cycle < 2 * cols + 4 && groups < cols; cycle++) begin
      #1;
      if (array_en) begin
        for (int row = 0; row < BANK_NUM; row++) begin
          if (a_valid[row] !== (row < rows))
            $fatal(1, "A valid mismatch: row=%0d k=%0d", row, groups);
          if (row < rows) begin
            if (a_input[row] !== element(row, groups))
              $fatal(1, "A mismatch: row=%0d k=%0d expected=%0d actual=%0d",
                     row, groups, element(row, groups), a_input[row]);
            checks++;
          end
        end
        groups++;
      end
      tick();
    end
    if (groups != cols) $fatal(1, "Too few A input groups: %0d/%0d", groups, cols);
    $display("TRANSPOSE PASS: %s M=%0d K=%0d base_row=%0d (%0d values, first K groups only)",
             test_name, rows, cols, base_row, checks);
    $finish;
  end
  initial begin
    #100000;
    $fatal(1, "Transpose test timeout");
  end
endmodule
