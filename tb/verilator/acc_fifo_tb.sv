// Ordered request/response checks against a software memory model, using the
// real accumulator and scratchpad. Only the scratchpad write ports seed memory.
module acc_fifo_tb;
  timeunit 1ns;
  timeprecision 1ps;
  import cv32e40x_pkg::*;
  parameter int unsigned FIFO_DEPTH = BANK_NUM;
  localparam int BANKS = BANK_NUM, ROWS = BANK_DEPTH, AW = $clog2(ROWS);
  logic clk = 0, rst_n = 0;
  logic req_valid = 0, req_ready, req_we = 0, mode = 1, busy;
  logic rsp_ready = 1, rsp_valid;
  logic [BANKS-1:0] req_wen = '0, req_ren = '0, wen, ren;
  logic [AW-1:0] req_addr [0:BANKS-1], waddr [0:BANKS-1], raddr [0:BANKS-1];
  logic [31:0] req_data [0:BANKS-1], rsp_data [0:BANKS-1];
  logic [31:0] wdata [0:BANKS-1], rdata [0:BANKS-1];
  logic initializing = 1;
  logic [AW-1:0] init_addr [0:BANKS-1], memory_waddr [0:BANKS-1];
  logic [31:0] init_data [0:BANKS-1], memory_wdata [0:BANKS-1];
  logic [BANKS-1:0] memory_wen;
  logic [31:0] reference_mem [0:BANKS-1][0:ROWS-1];
  int accepted = 0, writes = 0, responses = 0, stalls = 0, full_swaps = 0;
  string test_name = "burst";

  typedef struct packed {
    logic [BANKS-1:0] mask;
    logic [BANKS-1:0][AW-1:0] addr;
    logic [BANKS-1:0][31:0] data;
  } write_check_t;
  typedef struct packed {
    logic is_read;
    logic [BANKS-1:0] mask;
    logic [BANKS-1:0][31:0] data;
  } response_check_t;
  write_check_t expected_writes[$];
  response_check_t expected_responses[$];

  acc_adapter #(.DATA_WIDTH(32), .FIFO_DEPTH(FIFO_DEPTH)) dut (
    .clk, .rst_n, .acc_req_valid(req_valid), .acc_req_ready(req_ready),
    .acc_req_addr(req_addr), .acc_mode(mode), .acc_req_we(req_we),
    .acc_wen(req_wen), .acc_ren(req_ren), .acc_req_wdata(req_data),
    .acc_busy_o(busy), .acc_rsp_ready(rsp_ready), .acc_rsp_valid(rsp_valid),
    .acc_rsp_rdata(rsp_data), .wen, .waddr, .wdata, .ren, .raddr, .rdata
  );
  always_comb begin
    memory_wen = initializing ? '1 : wen;
    memory_waddr = initializing ? init_addr : waddr;
    memory_wdata = initializing ? init_data : wdata;
  end
  scratchpad #(.DATA_WIDTH(32)) memory (
    .clk, .rst_n, .bank_wen(memory_wen), .row_waddr(memory_waddr),
    .wdata(memory_wdata), .bank_ren(ren), .row_raddr(raddr), .rdata
  );

  // Check commits, not just requests. Accepted operations update the model in
  // order; read expectations are snapshotted before later queued writes.
  assert property(@(posedge clk) disable iff(!rst_n)
    rsp_valid && !rsp_ready |=> rsp_valid && !(|wen) && !(|ren))
    else $fatal(1,"Held response repeated a memory operation or disappeared");
  always @(posedge clk) begin : scoreboard
    write_check_t wr;
    response_check_t response;
    if (!rst_n) begin
      expected_writes.delete(); expected_responses.delete();
      accepted = 0; writes = 0; responses = 0; stalls = 0; full_swaps = 0;
    end else if (!initializing) begin
      if (req_valid && !req_ready) stalls++;
      if (req_valid && req_ready) begin
        accepted++;
        if (dut.fifo_count == FIFO_DEPTH && dut.dequeue) full_swaps++;
        if (req_we) begin
          wr = '0; wr.mask = req_wen;
          for (int bank = 0; bank < BANKS; bank++) begin
            wr.addr[bank] = req_addr[bank];
            if (req_wen[bank]) begin
              reference_mem[bank][req_addr[bank]] = mode
                ? reference_mem[bank][req_addr[bank]] + req_data[bank]
                : req_data[bank];
              wr.data[bank] = reference_mem[bank][req_addr[bank]];
            end
          end
          expected_writes.push_back(wr);
        end
        // Every operation produces one completion; writes may respond on the write edge.
        begin
          response = '0; response.is_read = !req_we; response.mask = req_ren;
          for (int bank = 0; bank < BANKS; bank++)
            response.data[bank] = reference_mem[bank][req_addr[bank]];
          expected_responses.push_back(response);
        end
      end
      if (|wen) begin
        if (expected_writes.size() == 0) $fatal(1, "Unexpected/duplicate ACC write");
        wr = expected_writes.pop_front();
        if (wen !== wr.mask) $fatal(1, "Write mask changed: got=%h expected=%h", wen, wr.mask);
        for (int bank = 0; bank < BANKS; bank++) begin
          if (wen[bank] && (waddr[bank] !== wr.addr[bank] || wdata[bank] !== wr.data[bank]))
            $fatal(1, "Out-of-order/incorrect write bank=%0d address=%0d expected_addr=%0d data=%h expected=%h",
                   bank, waddr[bank], wr.addr[bank], wdata[bank], wr.data[bank]);
        end
        writes++;
      end
      if (rsp_valid) begin
        if (expected_responses.size() == 0) $fatal(1, "Unexpected ACC response");
        response = expected_responses[0];
        if (!busy || |ren) $fatal(1, "Read/idle indication while responding");
        for (int bank = 0; bank < BANKS; bank++)
          if (response.is_read && response.mask[bank] && rsp_data[bank] !== response.data[bank])
            $fatal(1, "Read response order/data mismatch bank=%0d got=%h expected=%h",
                   bank, rsp_data[bank], response.data[bank]);
        if (rsp_ready) begin
          response = expected_responses.pop_front(); responses++;
        end
      end
      // At the enqueue edge busy still describes the pre-edge empty FIFO.
      if (!busy && !(req_valid && req_ready) &&
          (expected_writes.size() != 0 || expected_responses.size() != 0))
        $fatal(1, "busy cleared before all queued work committed/responded");
    end
  end

  task automatic tick;
    #5; clk = 1; #5; clk = 0;
  endtask
  task automatic seed_memory;
    initializing = 1;
    for (int row = 0; row < ROWS; row++) begin
      for (int bank = 0; bank < BANKS; bank++) begin
        init_addr[bank] = AW'(row);
        init_data[bank] = 32'(7*row + bank - 17);
        reference_mem[bank][row] = init_data[bank];
      end
      tick();
    end
    initializing = 0;
  endtask
  task automatic prepare_request(input bit write_op, accumulate,
                                input int sequence_id, row_index,
                                input logic [BANKS-1:0] mask);
    req_we = write_op; mode = accumulate;
    req_wen = write_op ? mask : '0; req_ren = write_op ? '0 : mask;
    for (int bank = 0; bank < BANKS; bank++) begin
      req_addr[bank] = AW'(16 + row_index + bank%2);
      req_data[bank] = sequence_id%2
        ? 32'h7fffffff + 32'(sequence_id+bank)
        : 32'(-sequence_id-bank-1);
    end
    req_valid = 1;
  endtask
  task automatic poison_request;
    req_valid = 0; req_addr = '{default: '1};
    req_data = '{default: 32'hdeadbeef};
    req_we = 0; mode = 0; req_wen = '0; req_ren = '1;
  endtask
  task automatic send_request(input bit write_op, accumulate,
                             input int sequence_id, row_index,
                             input logic [BANKS-1:0] mask,
                             input bit must_accept_now = 0);
    prepare_request(write_op, accumulate, sequence_id, row_index, mask); #1;
    if (must_accept_now && !req_ready) $fatal(1, "Default tile burst was backpressured");
    for (int cycle = 0; cycle < 100 && !req_ready; cycle++) tick();
    if (!req_ready) $fatal(1, "FIFO request acceptance timeout");
    tick(); poison_request();
  endtask
  task automatic drain;
    for (int cycle = 0; cycle < 100 && busy; cycle++) tick();
    if (busy || expected_writes.size() || expected_responses.size())
      $fatal(1, "ACC FIFO drain timeout");
    repeat (3) tick(); // Detect a stale entry producing an extra write/response.
  endtask
  task automatic readback;
    for (int row_index = 0; row_index < 3; row_index++)
      send_request(0, 0, 0, row_index, '1);
    drain();
  endtask

  initial begin
    if ($value$plusargs("test=%s", test_name)) begin end
    req_addr = '{default: '0}; req_data = '{default: '0};
    init_addr = '{default: '0}; init_data = '{default: '0};
    repeat (2) tick(); rst_n = 1; seed_memory();
    if (test_name == "burst") begin
      // One complete tile must be accepted on consecutive clocks at default depth.
      for (int i = 0; i < BANKS; i++)
        send_request(1, 1, i, i%3, BANKS'(8'h81 | ((i*13)&8'h7e)), FIFO_DEPTH >= BANKS);
      drain();
      // Longer stream fills and wraps the FIFO; producer holds payload while full.
      for (int i = 0; i < 40; i++)
        send_request(1, 1, i+20, i%3, BANKS'(8'h81 | ((i*7)&8'h7e)));
      drain(); readback();
      if (writes != BANKS+40) $fatal(1, "Missing burst write");
    end else if (test_name == "mixed") begin
      send_request(1, 0, 1, 0, '1);
      send_request(1, 1, 2, 0, BANKS'(8'h55));
      send_request(0, 0, 0, 0, '1);
      send_request(1, 0, 3, 0, BANKS'(8'h5a));
      send_request(1, 1, 4, 0, BANKS'(8'ha5));
      send_request(0, 0, 0, 0, '1);
      drain(); readback();
      if (writes != 4 || responses != 9) $fatal(1, "Missing mixed request/response");
    end else if (test_name == "full") begin
      // Hold a read response so the worker cannot dequeue, then fill all slots.
      rsp_ready = 0; send_request(0, 0, 0, 0, '1);
      for (int cycle = 0; cycle < 10 && !rsp_valid; cycle++) tick();
      if (!rsp_valid) $fatal(1, "No response to hold");
      for (int i = 0; i < FIFO_DEPTH; i++) send_request(1, 1, i, 0, '1, 1);
      prepare_request(1, 1, 99, 0, '1); #1;
      repeat (3) begin
        if (req_ready || !rsp_valid || |wen || |ren) $fatal(1, "Full FIFO/held response not respected");
        tick();
      end
      rsp_ready = 1; tick(); #1;
      if (!req_ready) $fatal(1, "Full FIFO must allow simultaneous dequeue/enqueue");
      tick(); poison_request(); drain(); readback();
      if (full_swaps == 0 || writes != FIFO_DEPTH+1) $fatal(1, "Full replacement/write count not exercised");
    end else if (test_name == "write_hold") begin
      // Commit once even if the simultaneous completion is backpressured.
      for (int accumulate=0; accumulate<2; accumulate++) begin
        rsp_ready=0;
        send_request(1, accumulate, 17+accumulate, 0, '1);
        for(int cycle=0;cycle<12 && !rsp_valid;cycle++) tick();
        if(!rsp_valid) $fatal(1,"Missing write completion");
        tick(); // First response cycle performs the one permitted write.
        repeat(4) begin
          if(!rsp_valid || |wen || |ren) $fatal(1,"Write repeated while completion stalled");
          tick();
        end
        rsp_ready=1; tick(); drain();
      end
      readback();
      if(writes!=2) $fatal(1,"Write hold duplicated/dropped an operation");
    end else if (test_name == "reset") begin
      for (int i = 0; i < 3; i++) send_request(1, 1, i, 0, '1);
      // With depth one, earlier writes may already commit; reset must cancel
      // every still queued/active operation and clear all response state.
      rst_n = 0; poison_request(); #1;
      if (busy || req_ready || rsp_valid || |wen || |ren) $fatal(1, "ACC did not reset cleanly");
      repeat (2) tick(); rst_n = 1; repeat (5) tick();
      seed_memory();
      for (int i = 0; i < BANKS; i++) send_request(1, 1, i+10, i%3, '1);
      drain(); readback();
      if (writes != BANKS) $fatal(1, "Reset left stale FIFO entries");
    end else $fatal(1, "Unknown FIFO test");
    if (responses != accepted) $fatal(1, "Missing per-request completion response");
    $display("ACC FIFO PASS test=%s depth=%0d accepted=%0d writes=%0d responses=%0d stalls=%0d full_swaps=%0d",
             test_name, FIFO_DEPTH, accepted, writes, responses, stalls, full_swaps);
    $finish;
  end
  initial begin
    #200000; $fatal(1, "ACC FIFO global timeout");
  end
endmodule
