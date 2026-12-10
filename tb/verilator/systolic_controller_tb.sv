// Command/result protocol tests of the real controller. Inputs model a
// synchronous source and a controlled result producer/ACC sink; this does not
// validate GEMM arithmetic, memory contents, the array, or physical ACC commits.
// The layout case checks read addresses/masks against the specified shifted
// INT8 A / INT32 B placement, using the same byte-address COMPUTE operands
// as the C program.
module systolic_controller_tb;
  import cv32e40x_pkg::*;
  logic clk = 0, rst_n = 0;
  logic cmd_valid = 0, cmd_ready;
  logic [2:0] cmd_opcode = 0;
  logic [31:0] arg0 = 0, arg1 = 0;
  logic rsp_valid, rsp_ready = 0;
  logic req_valid, req_ready = 1, req_we, req_mode;
  logic [BANK_NUM-1:0] req_wen, req_ren;
  logic [$clog2(BANK_DEPTH)-1:0] req_addr [0:BANK_NUM-1];
  logic [31:0] req_data [0:BANK_NUM-1];
  logic [7:0] a_data [0:BANK_NUM-1];
  logic signed [31:0] b_data [0:BANK_NUM-1], result_data [0:BANK_NUM-1];
  logic [BANK_NUM-1:0] result_valid = '0, a_valid, b_valid;
  logic array_en;
  logic [BANK_NUM-1:0] a_ren, b_ren;
  logic [$clog2(BANK_DEPTH)-1:0] a_addr [0:BANK_NUM-1], b_addr [0:BANK_NUM-1];
  bit tracking = 0;
  int feeds = 0, requests = 0, responses = 0, failures = 0;
  string test_name;

  systolic_controller dut (
    .clk, .rst_n, .cmd_valid_i(cmd_valid), .cmd_ready_o(cmd_ready),
    .cmd_opcode_i(cmd_opcode), .cmd_arg0_i(arg0), .cmd_arg1_i(arg1),
    .rsp_valid_o(rsp_valid), .rsp_ready_i(rsp_ready), .rsp_data_o(), .rsp_error_o(),
    .busy_o(), .done_o(), .error_o(),
    .a_bank_ren(a_ren), .a_row_raddr(a_addr), .a_rdata(a_data),
    .b_bank_ren(b_ren), .b_row_raddr(b_addr), .b_rdata(b_data),
    .acc_req_valid(req_valid), .acc_req_ready(req_ready), .acc_req_row_addr(req_addr),
    .acc_busy(1'b0),
    .acc_mode(req_mode), .acc_req_we(req_we), .acc_req_bank_wen(req_wen), .acc_bank_ren(req_ren),
    .acc_req_wdata(req_data), .array_en_o(array_en), .array_clear_o(),
    .array_dataflow_o(), .array_prop_mode_o(),
    .array_a_valid_o(a_valid), .array_b_valid_o(b_valid), .array_c_valid_o(),
    .array_a_input_o(), .array_b_input_o(), .array_d_input_o(),
    .array_result_data_i(result_data), .array_result_valid_i(result_valid)
  );

  task automatic tick;
    #1;
    if (tracking) begin
      if (array_en && |a_valid && |b_valid) feeds++;
      if (req_valid && req_ready && req_we) requests++;
      if (rsp_valid && rsp_ready) responses++;
    end
    #4; clk = 1;
    #5; clk = 0;
  endtask

  task automatic check(input bit condition, input string description);
    if (!condition) begin
      failures++;
      $display("CHECK FAIL: %s", description);
    end
  endtask

  task automatic command(input logic [2:0] opcode,
                          input logic [31:0] operand0, operand1);
    cmd_valid = 1; cmd_opcode = opcode; arg0 = operand0; arg1 = operand1;
    #1;
    for (int cycle = 0; cycle < 16 && !cmd_ready; cycle++) tick();
    if (!cmd_ready) $fatal(1, "Controller command timeout: opcode=%0d", opcode);
    tick();
    cmd_valid = 0;
    #1;
  endtask

  task automatic configure(input int k);
    command(0, 0, 11); // OS, ACC row 11
    rsp_ready = 1;
    if (!rsp_valid) $fatal(1, "CONFIG response missing");
    tick(); rsp_ready = 0;
    command(1, 32'h00010001, 32'(k)); // M=N=1
    rsp_ready = 1;
    if (!rsp_valid) $fatal(1, "SIZE response missing");
    tick(); rsp_ready = 0;
    command(2, 5 * BANK_NUM, 9 * BANK_NUM * 4); // A8/B32 byte offsets
    tracking = 1; rsp_ready = 1;
  endtask

  initial begin
    logic [$clog2(BANK_DEPTH)-1:0] held_addr;
    logic [31:0] held_data;
    test_name = "drain";
    if ($value$plusargs("test=%s", test_name)) begin end
    a_data = '{default: 8'd2};
    b_data = '{default: 32'sd3};
    result_data = '{default: 32'sd12};
    repeat (3) tick(); rst_n = 1; tick();

    if (test_name == "drain" || test_name == "repeat") begin
      configure(2);
      // No result is available yet. Correct OS control must continue draining
      // and must not complete just because two input groups were delivered.
      repeat (8) tick();
      $display("After input: feeds=%0d requests=%0d responses=%0d array_en=%0b",
               feeds, requests, responses, array_en);
      check(feeds == 2, "K=2 must deliver exactly two valid input groups");
      check(responses == 0, "COMPUTE completed before any result was supplied");
      result_valid = 1;
      repeat (16) begin
        tick();
        if (requests != 0) result_valid = 0;
      end
      check(requests == 1, "Controller did not accept the delayed M=1 result exactly once");
      check(responses == 1, "COMPUTE must complete exactly once after the result");
      #1;
      for (int cycle = 0; cycle < 16 && !cmd_ready; cycle++) tick();
      check(cmd_ready, "Controller never became ready for the next CONFIG");
      $display("After result: feeds=%0d requests=%0d responses=%0d cmd_ready=%0b",
               feeds, requests, responses, cmd_ready);
      if (test_name == "repeat" && cmd_ready) begin
        tracking = 0; feeds = 0; requests = 0; responses = 0;
        configure(2);
        repeat (8) tick();
        $display("Second job before result: feeds=%0d requests=%0d responses=%0d",
                 feeds, requests, responses);
        check(responses == 0, "Second COMPUTE completed with no result supplied");
        check(feeds == 2, "Second K=2 job must deliver exactly two valid input groups");
      end
    end else if (test_name == "backpressure") begin
      configure(8);
      // Directed interface stimulus: exercise the FEED result-acceptance path.
      // This does not claim these synthetic results follow real OS timing.
      req_ready = 0;
      for (int cycle = 0; cycle < 16 && !array_en; cycle++) tick();
      if (!array_en) $fatal(1, "No input feeding observed");
      result_valid = 1;
      #1;
      if (!req_valid) $fatal(1, "No ACC request offered for the injected result");
      held_addr = req_addr[0]; held_data = req_data[0];
      tick();
      check(req_valid, "ACC valid withdrawn while ready=0");
      tick();
      check(req_valid && req_addr[0] == held_addr && req_data[0] == held_data,
            "Pending ACC address/data changed without request acceptance");
      $display("Backpressure: accepted=%0d old_addr=%0d new_addr=%0d",
               requests, held_addr, req_addr[0]);
    end else if (test_name == "acc_addresses") begin
      command(0, 0, 11);
      rsp_ready = 1; tick(); rsp_ready = 0;
      command(1, 32'h00010003, 2); // M=3, N=1, K=2
      rsp_ready = 1; tick(); rsp_ready = 0;
      command(2, 5 * BANK_NUM, 9 * BANK_NUM * 4);
      // The real OS array emits active rows M-1 ... 0. CONFIG specifies
      // the base of row-major C storage, so map those results to 13,12,11.
      // Synthetic valid isolates addressing; it does not model array latency.
      tracking = 1; rsp_ready = 1; result_valid = 1; req_ready = 1;
      for (int cycle = 0; cycle < 24 && requests < 3; cycle++) begin
        #1;
        if (req_valid && req_ready) begin
          $display("Accepted ACC row: index=%0d address=%0d expected=%0d",
                   requests, req_addr[0], 13 - requests);
          check(req_addr[0] == 13 - requests, "ACC addresses must follow OS result rows M-1 through 0");
        end
        tick();
      end
      result_valid = 0;
      check(requests == 3, "Expected three accepted ACC row writes");
    end else if (test_name == "layout") begin
      command(0, 0, 11);
      rsp_ready = 1; tick(); rsp_ready = 0;
      command(1, 32'h00020002, 3); // M=N=2, K=3
      rsp_ready = 1; tick(); rsp_ready = 0;
      // Deliberately give byte offsets, matching the new address comment in
      // the controller: A row 10 (INT8), B row 9 (INT32), eight banks each.
      // This diagnoses the hardware decoder independently of the C program.
      command(2, 10 * BANK_NUM, 9 * BANK_NUM * 4);
      for (int t = 0; t < 3; t++) begin
        logic [BANK_NUM-1:0] expected_mask;
        expected_mask = '0;
        for (int r = 0; r < 2; r++) expected_mask[(t+r)%BANK_NUM] = 1;
        #1;
        $display("Read t=%0d A_mask=%02x expected=%02x A_rows(bank%0d,bank%0d)=(%0d,%0d) expected=(10,11) B_row=%0d expected=%0d",
                 t, a_ren, expected_mask, t, t+1, a_addr[t], a_addr[t+1], b_addr[0], 9+t);
        check(a_ren == expected_mask, "A read banks do not match shifted column placement");
        for (int r = 0; r < 2; r++)
          check(a_addr[(t+r)%BANK_NUM] == 10+r, "A read row does not select the original matrix row");
        check(b_ren == 8'h03 && b_addr[0] == 9+t, "B must read the next INT32 row for each k");
        // COMPUTE primes the first read; FEED now reads the next group and
        // consumes the previous response on every rising edge.
        tick();
      end
    end else $fatal(1, "Unknown test=%s", test_name);

    if (failures != 0) $fatal(1, "Controller test %s: %0d failed checks", test_name, failures);
    $display("CONTROLLER TEST PASS: %s", test_name);
    $finish;
  end
  initial begin
    #100000;
    $fatal(1, "Controller test global timeout");
  end
endmodule
