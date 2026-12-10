// Standalone verification: acc_adapter + real scratchpad.
// datapath allows optional write responses to isolate address/data correctness.
// accumulate_noack is a negative test: accumulate writes now require rsp ack.
// overwrite_noack is a negative test for an unacknowledged overwrite response.
module acc_adapter_tb;
  import cv32e40x_pkg::*;
  localparam int BANKS = BANK_NUM;
  localparam int DEPTH = BANK_DEPTH;
  localparam int AW = $clog2(DEPTH);
  logic clk = 0, rst_n = 0;
  logic req_valid = 0, req_ready, req_we = 0, mode = 0;
  logic rsp_ready = 0, rsp_valid;
  logic busy;
  logic [BANKS-1:0] req_wen = '0, req_ren = '0, wen, ren;
  logic [AW-1:0] req_addr [0:BANKS-1];
  logic [AW-1:0] waddr [0:BANKS-1], raddr [0:BANKS-1];
  logic [31:0] req_data [0:BANKS-1], rsp_data [0:BANKS-1];
  logic [31:0] wdata [0:BANKS-1], rdata [0:BANKS-1];
  logic [AW-1:0] test_addr [0:BANKS-1];
  logic [31:0] expected [0:BANKS-1];
  string test_name;
  int checks = 0;

  acc_adapter #(.DATA_WIDTH(32)) dut (
    .clk, .rst_n, .acc_req_valid(req_valid), .acc_req_ready(req_ready),
    .acc_req_addr(req_addr), .acc_mode(mode), .acc_req_we(req_we), .acc_busy_o(busy),
    .acc_wen(req_wen), .acc_req_wdata(req_data), .acc_rsp_ready(rsp_ready),
    .acc_ren(req_ren), .acc_rsp_rdata(rsp_data), .acc_rsp_valid(rsp_valid),
    .wen, .waddr, .wdata, .ren, .raddr, .rdata
  );
  scratchpad #(.DATA_WIDTH(32)) memory (
    .clk, .rst_n, .bank_wen(wen), .row_waddr(waddr), .wdata,
    .bank_ren(ren), .row_raddr(raddr), .rdata
  );

  task automatic tick;
    #5; clk = 1;
    #5; clk = 0;
  endtask

  task automatic wait_idle;
    for (int cycle = 0; cycle < 64; cycle++) begin
      #1;
      if (!busy) return;
      tick();
    end
    $fatal(1, "ACC drain timeout: busy did not clear; rsp_valid=%0b rsp_ready=%0b",
           rsp_valid, rsp_ready);
  endtask

  task automatic write_request(input bit accumulate,
                               input logic [BANKS-1:0] mask,
                               input bit accept_optional_response);
    rsp_ready = accept_optional_response;
    wait_idle();
    req_addr = test_addr;
    req_we = 1;
    mode = accumulate;
    req_wen = mask;
    req_ren = '0;
    req_valid = 1;
    #1;
    tick();
    for (int bank = 0; bank < BANKS; bank++) begin
      if (mask[bank])
        expected[bank] = accumulate ? expected[bank] + req_data[bank] : req_data[bank];
    end
    // A producer may change its payload immediately after the handshake.
    req_valid = 0;
    req_wen = '0;
    req_addr = '{default: '0};
    req_data = '{default: 32'hdeadbeef};
    wait_idle();
  endtask

  task automatic read_check(input logic [BANKS-1:0] mask,
                            input int stall_cycles);
    logic [31:0] held [0:BANKS-1];
    bit got_response;
    rsp_ready = 0;
    wait_idle();
    req_addr = test_addr;
    req_we = 0;
    mode = 0;
    req_wen = '0;
    req_ren = mask;
    req_valid = 1;
    #1;
    tick();
    req_valid = 0;
    req_ren = '0;
    req_addr = '{default: '0};
    got_response = 0;
    for (int cycle = 0; cycle < 12; cycle++) begin
      #1;
      if (rsp_valid) begin
        got_response = 1;
        break;
      end
      tick();
    end
    if (!got_response) $fatal(1, "ACC read response timeout");
    for (int bank = 0; bank < BANKS; bank++) begin
      held[bank] = rsp_data[bank];
      if (mask[bank] && rsp_data[bank] !== expected[bank])
        $fatal(1, "ACC mismatch bank=%0d row=%0d expected=%08x actual=%08x",
               bank, test_addr[bank], expected[bank], rsp_data[bank]);
    end
    repeat (stall_cycles) begin
      if (|wen || |ren)
        $fatal(1, "ACC performs a memory access while holding response");
      tick();
      if (!rsp_valid) $fatal(1, "ACC dropped response under backpressure");
      for (int bank = 0; bank < BANKS; bank++)
        if (mask[bank] && rsp_data[bank] !== held[bank])
          $fatal(1, "ACC response data changed under backpressure");
    end
    rsp_ready = 1;
    tick();
    rsp_ready = 0;
    wait_idle();
    checks++;
  endtask

  initial begin
    req_addr = '{default: '0};
    req_data = '{default: '0};
    expected = '{default: '0};
    test_name = "datapath";
    if ($value$plusargs("test=%s", test_name)) begin end
    repeat (3) tick();
    rst_n = 1;
    tick();
    for (int bank = 0; bank < BANKS; bank++) begin
      test_addr[bank] = AW'(5 + 7 * bank);
      req_data[bank] = 32'h10203040 + 32'(bank * 257);
    end

    if (test_name == "accumulate_noack") begin
      // Initialize memory via the adapter's response-producing overwrite path.
      write_request(0, '1, 1);
      for (int bank = 0; bank < BANKS; bank++) req_data[bank] = 32'(-17 + bank);
      write_request(1, '1, 0);
      for (int bank = 0; bank < BANKS; bank++) req_data[bank] = 32'(100 + bank);
      write_request(1, 8'h5a, 0);
      read_check('1, 4);
    end else if (test_name == "overwrite_noack") begin
      // This is intentionally not tied high: DMA never acknowledges writes.
      write_request(0, '1, 0);
      read_check('1, 3);
    end else if (test_name == "datapath") begin
      write_request(0, '1, 1);
      read_check('1, 4);
      for (int bank = 0; bank < BANKS; bank++)
        req_data[bank] = 32'(-17 + bank);
      write_request(1, 8'ha5, 1);
      read_check('1, 0);
      for (int bank = 0; bank < BANKS; bank++)
        req_data[bank] = 32'h87654321 + 32'(bank);
      write_request(0, 8'h5a, 1);
      read_check('1, 2);
      read_check(8'h81, 2);

      // Last rows, signed values, and modulo-2^32 accumulation.
      for (int bank = 0; bank < BANKS; bank++) begin
        test_addr[bank] = AW'(DEPTH - 1 - bank);
        req_data[bank] = bank[0] ? 32'h80000000 : 32'hffffffff;
      end
      write_request(0, '1, 1);
      for (int bank = 0; bank < BANKS; bank++) req_data[bank] = 1;
      write_request(1, '1, 1);
      read_check('1, 4);
      write_request(1, '0, 1);
      read_check('1, 1);
    end else begin
      $fatal(1, "Unknown test=%s", test_name);
    end
    $display("ACC TEST PASS: %s (%0d read checks)", test_name, checks);
    $finish;
  end

  initial begin
    #100000;
    $fatal(1, "ACC test global timeout");
  end
endmodule
