// Exercise the real ID stage across issue backpressure, EX stalls and cancellation.
module xif_issue_attributes_tb;
  import cv32e40x_pkg::*;
  logic clk=0; always #5 clk=~clk;
  logic rst_n=0,ex_ready=1;
  if_id_pipe_t if_id='0;
  id_ex_pipe_t id_ex;
  ctrl_byp_t bypass='0;
  ctrl_fsm_t control='0;
  rf_data_t rf_data[2]='{default:'0};
  logic id_valid,id_ready,offloading;
  cv32e40x_if_xif #(.X_NUM_RS(2),.X_ID_WIDTH(4)) xif();
  int cases=0;
  cv32e40x_id_stage #(.X_EXT(1)) dut(
    .clk,.rst_n,.if_id_pipe_i(if_id),.id_ex_pipe_o(id_ex),.ex_wb_pipe_i('0),
    .ctrl_byp_i(bypass),.ctrl_fsm_i(control),.mcause_i('0),.jvt_addr_i('0),
    .rf_wdata_wb_i('0),.rf_wdata_ex_i('0),.rf_rdata_i(rf_data),
    .ex_ready_i(ex_ready),.id_ready_o(id_ready),.id_valid_o(id_valid),
    .xif_issue_if(xif.cpu_issue),.xif_offloading_o(offloading),
    .jmp_target_o(),.alu_jmp_o(),.alu_jmpr_o(),.sys_mret_insn_o(),.csr_en_raw_o(),
    .alu_en_o(),.sys_en_o(),.first_op_o(),.last_op_o(),.abort_op_o(),.rf_re_o(),.rf_raddr_o());

  task automatic bubble;
    @(negedge clk);if_id='0;control='0;ex_ready=1;xif.issue_ready=0;xif.issue_resp='0;
    @(posedge clk);#1;
  endtask
  task automatic begin_instruction(input logic accepted,input logic[3:0] attrs);
    @(negedge clk);
    if_id='0;if_id.instr_valid=1;if_id.first_op=1;if_id.last_op=1;if_id.priv_lvl=PRIV_LVL_M;
    if_id.instr.bus_resp.rdata=32'h0600058b; // custom-0, rd=x11
    if_id.xif_id=cases;
    xif.issue_resp='0;xif.issue_resp.accept=accepted;
    {xif.issue_resp.writeback,xif.issue_resp.exc,xif.issue_resp.dualwrite,xif.issue_resp.loadstore}=attrs;
  endtask
  task automatic check_attributes(input logic[3:0] attrs);
    assert({dut.xif_we,dut.xif_exception,dut.xif_dualwrite,dut.xif_loadstore}==attrs)
      else $fatal(1,"Lost issue attributes case=%0d expected=%b actual=%b",cases,attrs,
        {dut.xif_we,dut.xif_exception,dut.xif_dualwrite,dut.xif_loadstore});
  endtask
  task automatic run_case(input logic accepted,input logic[3:0] attrs,input int stall_cycles,input int issue_delay);
    bubble();cases++;
    begin_instruction(accepted,attrs);ex_ready=(stall_cycles==0);xif.issue_ready=0;
    repeat(issue_delay)begin
      @(posedge clk);#1;assert(xif.issue_valid&&!id_valid)else $fatal(1,"Issue backpressure not observed");
      @(negedge clk);
    end
    xif.issue_ready=1;#1;check_attributes(attrs);
    @(posedge clk);#1;
    if(stall_cycles>0)begin
      assert(!xif.issue_valid&&offloading)else $fatal(1,"Accepted/rejected instruction reissued");
      @(negedge clk);xif.issue_resp='0;xif.issue_ready=0;
      repeat(stall_cycles)begin
        #1;check_attributes(attrs);
        @(posedge clk);#1;assert(id_valid)else $fatal(1,"Sticky decision was lost");
        @(negedge clk);
      end
      ex_ready=1;
      @(posedge clk);#1;
    end
    assert(id_ex.instr_valid&&id_ex.xif_en&&id_ex.xif_meta.accepted==accepted)
      else $fatal(1,"Decision did not reach ID/EX");
    assert({id_ex.rf_we,id_ex.xif_meta.exception,id_ex.xif_meta.dualwrite,id_ex.xif_meta.loadstore}==attrs)
      else $fatal(1,"Incorrect ID/EX attributes");
    if(attrs[3])assert(id_ex.rf_waddr==11)else $fatal(1,"Wrong writeback destination");
  endtask
  initial begin
    xif.issue_ready=0;xif.issue_resp='0;
    repeat(3)@(negedge clk);rst_n=1;
    run_case(1,4'b1000,3,0); // Original failing condition.
    run_case(1,4'b0000,3,0); // Accepted does not imply writeback.
    run_case(1,4'b1111,5,2); // All sampled properties must survive.
    run_case(1,4'b0101,2,1);
    run_case(1,4'b1010,0,0); // Same-cycle bypass.
    run_case(1,4'b0000,0,2);
    run_case(0,4'b0000,4,1); // Rejected instruction remains rejected.
    // Kill a previously accepted instruction, then issue a no-writeback task.
    bubble();begin_instruction(1,4'b1111);ex_ready=0;xif.issue_ready=1;
    @(posedge clk);#1;
    @(negedge clk);xif.issue_resp='0;xif.issue_ready=0;control.kill_id=1;
    @(posedge clk);#1;
    assert(!dut.x_ext.xif_accepted_q&&!dut.x_ext.xif_rejected_q)else $fatal(1,"Kill retained issue decision");
    run_case(1,4'b0000,2,0);
    // Reset while a response is retained must not leak attributes to the next instruction.
    bubble();begin_instruction(1,4'b1111);ex_ready=0;xif.issue_ready=1;
    @(posedge clk);#1;
    @(negedge clk);rst_n=0;if_id='0;xif.issue_resp='0;xif.issue_ready=0;
    @(posedge clk);#1;
    @(negedge clk);rst_n=1;
    run_case(1,4'b0000,2,0);
    run_case(1,4'b1000,0,0);
    $display("XIF ISSUE ATTRIBUTES PASS cases=%0d: stalls, backpressure, no-writeback, bypass, reject, kill, reset",cases);
    $finish;
  end
  initial begin #10000;$fatal(1,"Timeout");end
endmodule
