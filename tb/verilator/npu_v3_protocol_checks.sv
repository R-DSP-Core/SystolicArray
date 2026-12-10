// Passive simulation checks only. No signal is driven back into the DUT.
module npu_v3_protocol_checks import cv32e40x_pkg::*; (
  input logic clk, rst_n,
  input logic cmd_valid, cmd_ready,
  input logic [2:0] cmd_opcode,
  input logic [31:0] cmd_arg0, cmd_arg1,
  input logic rsp_valid, rsp_ready,
  input logic busy, adapter_busy,
  input logic req_valid, req_ready, req_we, req_mode,
  input logic [BANK_NUM-1:0] req_wen, req_ren,
  input logic [$clog2(BANK_DEPTH)-1:0] req_addr [0:BANK_NUM-1],
  input logic [31:0] req_data [0:BANK_NUM-1],
  input logic [BANK_NUM-1:0] acc_mem_wen, acc_mem_ren,
  input logic [BANK_NUM-1:0] dma_mem_wen, dma_mem_ren,
  input logic [2:0] controller_state, frontend_state,
  input logic [31:0] counter_k, counter_m,
  input logic array_en, array_prop,
  input logic [BANK_NUM-1:0] array_a_valid, array_b_valid, array_c_valid, array_result_valid,
  input logic signed [31:0] array_d0, array_result0
);
  logic computing;
  logic [15:0] configured_m;
  int unsigned written_rows;
  int pending_writes;
  wire request_fire = req_valid && req_ready;
  wire memory_write = |acc_mem_wen;

  // Optional bounded diagnostic log. All ports are observation-only; these
  // counters neither drive the DUT nor impose a new completion condition.
  bit trace_enabled;
  int unsigned trace_cycle, trace_age, trace_feeds, trace_results, trace_requests;
  bit trace_computing;
  initial trace_enabled = $test$plusargs("npu_progress");
  always @(posedge clk) begin
    if (!rst_n) begin
      trace_cycle = 0;
      trace_age = 0;
      trace_feeds = 0;
      trace_results = 0;
      trace_requests = 0;
      trace_computing = 0;
    end else if (trace_enabled) begin
      trace_cycle++;
      if (cmd_valid && cmd_ready) begin
        $display("[NPU TRACE] cycle=%0d CMD opcode=%0d arg0=%08x arg1=%08x",
                 trace_cycle, cmd_opcode, cmd_arg0, cmd_arg1);
        if (cmd_opcode == 3'd2) begin
          trace_age = 0;
          trace_feeds = 0;
          trace_results = 0;
          trace_requests = 0;
          trace_computing = 1;
        end
      end
      if (rsp_valid && rsp_ready)
        $display("[NPU TRACE] cycle=%0d RSP controller_state=%0d", trace_cycle, controller_state);
      if (trace_computing) begin
        if (array_en && |array_a_valid && |array_b_valid) trace_feeds++;
        if (array_en && |array_result_valid) trace_results++;
        if (request_fire) trace_requests++;
        if (trace_age < 40)
          $display("[NPU TRACE] age=%0d state=%0d k=%0d m=%0d en=%0b prop=%0b A=%02x B=%02x C_in=%02x D0=%0d result=%02x result0=%0d ACC=%0b/%0b",
                   trace_age, controller_state, counter_k, counter_m, array_en,
                   array_prop, array_a_valid, array_b_valid, array_c_valid, array_d0,
                   array_result_valid, array_result0,
                   req_valid, req_ready);
        trace_age++;
        if (rsp_valid && rsp_ready) trace_computing = 0;
      end
    end
  end
  final begin
    if (trace_enabled)
      $display("[NPU TRACE FINAL] cycle=%0d frontend_state=%0d controller_state=%0d computing=%0b age=%0d feeds=%0d result_steps=%0d ACC_accepted=%0d written_rows=%0d k=%0d m=%0d busy=%0b",
               trace_cycle, frontend_state, controller_state, trace_computing,
               trace_age, trace_feeds, trace_results, trace_requests, written_rows,
               counter_k, counter_m, busy);
  end

  // The producer must hold the complete request until acceptance, including
  // the bank-specific addresses and data, regardless of array advancement.
  assert property (@(posedge clk) disable iff (!rst_n)
    req_valid && !req_ready |=> req_valid &&
      $stable({req_we, req_mode, req_wen, req_ren}))
    else $fatal(1, "V3 ACC request/control changed under backpressure");
  for (genvar bank = 0; bank < BANK_NUM; bank++) begin : gen_stability
    assert property (@(posedge clk) disable iff (!rst_n)
      req_valid && !req_ready |=>
        $stable(req_addr[bank]) && $stable(req_data[bank]))
      else $fatal(1, "V3 ACC address/data changed under backpressure, bank=%0d", bank);
  end

  always @(posedge clk) begin
    if (!rst_n) begin
      computing <= 0;
      configured_m <= 0;
      written_rows <= 0;
      pending_writes <= 0;
    end else begin
      // V3 D initialization is DMA overwrite. This separate controller port
      // only submits accumulated result rows and has no read-response input.
      if (req_valid)
        assert (req_we && req_mode && |req_wen && !(|req_ren))
          else $fatal(1, "V3 controller submitted a non-accumulating or empty ACC request");
      if (req_valid || adapter_busy || !req_ready || |acc_mem_ren || memory_write)
        assert (busy)
          else $fatal(1, "V3 busy dropped before ACC activity finished");
      assert (!((|dma_mem_wen) && memory_write))
        else $fatal(1, "V3 DMA and ACC both drive C-SPM writes");
      assert (!((|dma_mem_ren) && (|acc_mem_ren)))
        else $fatal(1, "V3 DMA and ACC both drive C-SPM reads");

      if (cmd_valid && cmd_ready && cmd_opcode == 3'd1)
        configured_m <= cmd_arg0[15:0];
      if (cmd_valid && cmd_ready && cmd_opcode == 3'd2) begin
        assert (!computing && pending_writes == 0)
          else $fatal(1, "V3 new COMPUTE overlaps unfinished ACC work");
        computing <= 1;
        written_rows <= 0;
      end else if (memory_write) begin
        written_rows <= written_rows + 1;
      end

      pending_writes <= pending_writes + int'(request_fire) - int'(memory_write);
      if (memory_write)
        assert (computing && pending_writes > 0)
          else $fatal(1, "V3 ACC memory write without a pending COMPUTE request");

      // Count actual scratchpad writes, not adapter request acceptance. The
      // final write may commit on the same edge as the completion response.
      if (computing && rsp_valid && rsp_ready) begin
        assert (written_rows + int'(memory_write) == int'(configured_m) &&
                pending_writes + int'(request_fire) - int'(memory_write) == 0)
          else $fatal(1, "V3 COMPUTE completed before all ACC writes: rows=%0d M=%0d pending=%0d",
                      written_rows, configured_m, pending_writes);
        computing <= 0;
      end
    end
  end
endmodule

`ifndef NPU_V3_CHECKS_STANDALONE
bind cv32e40x_verilator_top npu_v3_protocol_checks npu_v3_checks_i (
  .clk(clk_i), .rst_n(rst_ni),
  .cmd_valid(npu_cmd_valid), .cmd_ready(npu_cmd_ready),
  .cmd_opcode(npu_cmd_opcode), .cmd_arg0(npu_cmd_arg0), .cmd_arg1(npu_cmd_arg1),
  .rsp_valid(npu_rsp_valid), .rsp_ready(npu_rsp_ready),
  .busy(systolic_controller_busy),
  .adapter_busy(acc_adapter_busy),
  .req_valid(acc_req_valid), .req_ready(acc_req_ready),
  .req_we(acc_req_we), .req_mode(acc_mode), .req_wen(acc_wen), .req_ren(acc_ren),
  .req_addr(acc_req_addr), .req_data(acc_req_wdata),
  .acc_mem_wen(c_result_wen), .acc_mem_ren(c_acc_ren),
  .dma_mem_wen(c_dma_wen), .dma_mem_ren(c_dma_ren),
  .controller_state(systolic_controller_i.state),
  .frontend_state(accelerator_ctl_i.state_q),
  // Trace the controller's read-request progress after the pipeline counter split.
  .counter_k(systolic_controller_i.current_counter_k), .counter_m(systolic_controller_i.counter_m),
  .array_en(array_en), .array_prop(controller_prop_mode),
  .array_a_valid(array_a_valid), .array_b_valid(array_b_valid),
  .array_c_valid(array_c_valid), .array_d0(array_d_input[0]),
  .array_result0(array_result_data[0]),
  .array_result_valid(array_result_valid)
);
`endif
