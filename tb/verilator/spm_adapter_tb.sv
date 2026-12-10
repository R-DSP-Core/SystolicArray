// Exercise real adapters/memories independently of the controller and ACC.
// Like the current DMA, keep at most one read outstanding; do not assume
// that the adapter implements an independent request queue.
module spm_adapter_tb;
  import cv32e40x_pkg::*;
  parameter int DATA_WIDTH = 8;
  parameter int DMA_DATA_WIDTH = 32;
  localparam int BEAT_BYTES=DMA_DATA_WIDTH/8;
  parameter int DEPTH_ROWS = BANK_DEPTH;
  localparam int ROW_BYTES = BANK_NUM * DATA_WIDTH / 8;
  localparam int BYTES = DEPTH_ROWS * ROW_BYTES;
  logic clk = 0, rst_n = 0;
  logic req_valid = 0, req_ready, req_we = 0;
  logic [31:0] req_addr = 0;
  logic [DMA_DATA_WIDTH-1:0] req_data=0;
  logic [2:0] shift = 0;
  logic rsp_valid, rsp_ready = 0;
  logic [DMA_DATA_WIDTH-1:0] rsp_data;
  logic [BANK_NUM-1:0] wen, ren;
  logic [$clog2(DEPTH_ROWS)-1:0] waddr [0:BANK_NUM-1], raddr [0:BANK_NUM-1];
  logic [DATA_WIDTH-1:0] wdata [0:BANK_NUM-1], rdata [0:BANK_NUM-1];
  byte unsigned expected [0:BYTES-1];
  int checks = 0;

  spm_adapter #(.DATA_WIDTH(DATA_WIDTH), .DEPTH_ROWS(DEPTH_ROWS),.DMA_DATA_WIDTH(DMA_DATA_WIDTH)) dut (
    .clk, .rst_n, .spm_req_valid(req_valid), .spm_req_ready(req_ready),
    .spm_req_addr(req_addr), .spm_req_we(req_we), .spm_req_wdata(req_data),
    .spm_row_shift(shift), .spm_rsp_ready(rsp_ready),
    .spm_rsp_valid(rsp_valid), .spm_rsp_rdata(rsp_data),
    .bank_wen(wen), .row_waddr(waddr), .wdata,
    .bank_ren(ren), .bank_raddr(raddr), .rdata
  );
  scratchpad #(.DATA_WIDTH(DATA_WIDTH), .DEPTH_ROWS(DEPTH_ROWS)) memory (
    .clk, .rst_n, .bank_wen(wen), .row_waddr(waddr), .wdata,
    .bank_ren(ren), .row_raddr(raddr), .rdata
  );

  task automatic tick;
    #5; clk = 1;
    #5; clk = 0;
  endtask

  task automatic write_word(input int address, input logic [DMA_DATA_WIDTH-1:0] data,
                            input int row_shift);
    int base;
    req_valid = 1;
    req_we = 1;
    req_addr = 32'(address);
    req_data = data;
    shift = 3'(row_shift);
    #1;
    if (!req_ready) $fatal(1, "SPM write not ready");
    tick();
    req_valid = 0;
    if (rsp_valid) $fatal(1, "SPM unexpectedly responds to a write");
    // Reference is the specified circular placement within a physical row,
    // indexed in bytes independently of the DUT's bank/address signals.
    base = address / ROW_BYTES * ROW_BYTES;
    for (int b = 0; b < BEAT_BYTES; b++)
      expected[base + (address % ROW_BYTES + b + row_shift * DATA_WIDTH / 8)
               % ROW_BYTES] = data[8*b +: 8];
  endtask

  task automatic read_check(input int address, input int stall_cycles,input int row_shift=0);
    logic [DMA_DATA_WIDTH-1:0] wanted;
    for (int b = 0; b < BEAT_BYTES; b++) wanted[8*b +: 8] = expected[(address/ROW_BYTES)*ROW_BYTES+
      (address%ROW_BYTES+b+row_shift*(DATA_WIDTH/8))%ROW_BYTES];
    req_valid = 1;
    req_we = 0;
    req_addr = 32'(address);
    shift = 3'(row_shift);
    rsp_ready = 0;
    #1;
    if (!req_ready) $fatal(1, "SPM read not ready");
    tick();
    req_valid = 0;
    // The response must retain the accepted bank selector, not the live addr.
    req_addr = 32'(BYTES - BEAT_BYTES - address);
    #1;
    if (!rsp_valid || rsp_data !== wanted)
      $fatal(1, "SPM width=%0d addr=%0d expected=%08x actual=%08x valid=%b",
             DATA_WIDTH, address, wanted, rsp_data, rsp_valid);
    repeat (stall_cycles) begin
      tick();
      if (!rsp_valid || rsp_data !== wanted || |ren || |wen)
        $fatal(1, "SPM response changed during backpressure");
    end
    rsp_ready = 1;
    tick();
    rsp_ready = 0;
    if (rsp_valid) $fatal(1, "SPM response not retired");
    checks++;
  endtask

  initial begin
    if (BANK_NUM != 8 || (DATA_WIDTH != 8 && DATA_WIDTH != 32))
      $fatal(1, "This V3 test requires eight banks of INT8 or INT32");
    repeat (3) tick();
    rst_n = 1;
    tick();
    // Initialize every row through the adapter so untouched bytes/rows have
    // known sentinels. Includes first/last row and ping/pong separation.
    for (int address = 0; address < BYTES; address += BEAT_BYTES)
      write_word(address, DMA_DATA_WIDTH'(64'h5a19c3d2a5317e09 ^ 64'(address)), 0);

    for (int tile = 0; tile < 2; tile++) begin
      for (int row = 0; row < 8; row++) begin
        for (int offset = 0; offset < ROW_BYTES; offset += BEAT_BYTES) begin
          // Include a partial row, with the rest left as initialized guards.
          if (row != 3 || offset < ROW_BYTES / 2)
            write_word((5 + tile * 128 + row) * ROW_BYTES + offset,
                       DMA_DATA_WIDTH'(64'h55aa33cc807f01fe ^ 64'(tile * 65537 + row * 271 + offset)),
                       (DATA_WIDTH == 8 || DMA_DATA_WIDTH==64) ? row : 0);
        end
      end
    end
    // Explicitly return to an ordinary, unshifted write after shifted traffic.
    write_word(20 * ROW_BYTES, DMA_DATA_WIDTH'(64'h12345678deadbeef), 0);
    write_word(BYTES - BEAT_BYTES, DMA_DATA_WIDTH'(64'h9988776680000001), 0);
    for (int address = 0; address < BYTES; address += BEAT_BYTES)
      read_check(address, (address / BEAT_BYTES) % 4,
                 DMA_DATA_WIDTH==64 ? (address/BEAT_BYTES)%8 : 0);
    $display("SPM TEST PASS: DATA_WIDTH=%0d DMA_DATA_WIDTH=%0d (%0d beat checks)", DATA_WIDTH,DMA_DATA_WIDTH, checks);
    $finish;
  end

  initial begin
    #1000000;
    $fatal(1, "SPM test timeout");
  end
endmodule
