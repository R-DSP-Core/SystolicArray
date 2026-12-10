// 直接测试CPU写回级：完成响应只有在该指令能够前进时才允许被消费。
module xif_result_backpressure_tb;
  import cv32e40x_pkg::*;
  logic clk=0;
  always #5 clk=~clk;
  logic rst_n=0, lsu_ready=1;
  ex_wb_pipe_t pipe='0;
  ctrl_fsm_t control='0;
  cv32e40x_if_xif xif();
  logic wb_ready, wb_valid, rf_we;
  rf_addr_t rf_addr;
  logic [31:0] rf_data;
  int accepted=0, cases=0;

  cv32e40x_wb_stage dut (
    .clk, .rst_n, .ex_wb_pipe_i(pipe), .ctrl_fsm_i(control),
    .lsu_rdata_i('0), .lsu_mpu_status_i(MPU_OK), .lsu_wpt_match_i('0),
    .lsu_align_status_i(ALIGN_OK), .rf_we_wb_o(rf_we),
    .rf_waddr_wb_o(rf_addr), .rf_wdata_wb_o(rf_data),
    .lsu_valid_i(1'b0), .lsu_ready_o(), .lsu_valid_o(), .lsu_ready_i(lsu_ready),
    .data_stall_o(), .wb_ready_o(wb_ready), .wb_valid_o(wb_valid),
    .xif_result_if(xif), .wpt_match_wb_o(), .mpu_status_wb_o(),
    .align_status_wb_o(), .clic_pa_i('0), .clic_pa_valid_i(1'b0),
    .last_op_o(), .abort_op_o()
  );
  always @(posedge clk) if(rst_n && xif.result_valid && xif.result_ready) begin
    assert(wb_ready && pipe.instr_valid && !control.kill_wb)
      else $fatal(1,"Response consumed without WB advancement");
    accepted++;
  end

  task automatic run_case(input int blocker, input bit exception_response);
    int before_count;
    @(negedge clk);
    cases++; before_count=accepted;
    pipe='0; control='0; lsu_ready=1;
    pipe.instr_valid=1; pipe.xif_en=1; pipe.rf_we=1; pipe.rf_waddr=11;
    xif.result='0; xif.result.data=32'h98765432; xif.result.exc=exception_response;
    xif.result_valid=1;
    case(blocker)
      0: lsu_ready=0;
      1: control.halt_wb=1;
      2: control.halt_limited_wb=1;
      3: control.kill_wb=1;
      4: pipe.instr_valid=0;
      5: pipe.xif_en=0;
    endcase
    repeat(5) begin
      #1; assert(!xif.result_ready) else $fatal(1,"Premature ready blocker=%0d",blocker);
      @(posedge clk); @(negedge clk);
    end
    assert(accepted==before_count) else $fatal(1,"Blocked response lost");
    control='0; lsu_ready=1; pipe.instr_valid=1; pipe.xif_en=1;
    #1;
    assert(xif.result_ready && wb_ready && wb_valid) else $fatal(1,"Result did not resume");
    assert(rf_we==!exception_response) else $fatal(1,"Exception writeback mismatch");
    assert(rf_addr==11 && rf_data==32'h98765432) else $fatal(1,"Result data corrupted");
    @(posedge clk); @(negedge clk);
    xif.result_valid=0; pipe='0;
    assert(accepted==before_count+1) else $fatal(1,"Expected exactly one result");
    @(posedge clk); @(negedge clk);
    assert(accepted==before_count+1) else $fatal(1,"Duplicate result");
  endtask
  initial begin
    xif.result_valid=0; xif.result='0;
    repeat(3) @(negedge clk);
    rst_n=1;
    for(int i=0;i<6;i++) run_case(i,0);
    run_case(0,1);
    @(negedge clk); pipe.instr_valid=1;pipe.xif_en=1;xif.result_valid=0;
    #1; assert(!wb_ready && !wb_valid && !rf_we) else $fatal(1,"Missing result did not stall");
    $display("XIF RESULT BACKPRESSURE PASS cases=%0d accepted=%0d",cases,accepted);
    $finish;
  end
  initial begin #10000; $fatal(1,"Timeout"); end
endmodule
