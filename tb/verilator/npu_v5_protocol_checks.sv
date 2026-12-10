// V5被动检查：命令应答、计算启动及任务输出完成分别跟踪。
module npu_v5_protocol_checks import cv32e40x_pkg::*; (
  input logic clk,rst_n,
  input logic cmd_valid,cmd_ready,
  input logic [2:0] cmd_opcode,
  input logic rsp_valid,rsp_ready,rsp_error,
  input logic [31:0] rsp_data,
  input logic launch,complete,
  input logic [15:0] launch_m, launch_n,
  input dataflow_e launch_flow,
  input logic [$clog2(BANK_DEPTH)-1:0] launch_acc,
  input logic engine_idle,queue_empty,busy,adapter_busy,
  input logic c_dma_valid,c_dma_ready,
  input logic req_valid,req_ready,req_we,req_mode,
  input logic [BANK_NUM-1:0] req_wen,req_ren,
  input logic [$clog2(BANK_DEPTH)-1:0] req_addr[0:BANK_NUM-1],
  input logic [31:0] req_data[0:BANK_NUM-1],
  input logic [BANK_NUM-1:0] acc_mem_wen,acc_mem_ren,dma_mem_wen,dma_mem_ren
);
  typedef struct packed {int m,n,base; dataflow_e flow;} expected_task_t;
  expected_task_t expected_tasks[$];
  expected_task_t retired_task;
  int outstanding_commands,pending_writes,issued_rows;
  longint total_expected_rows,total_enqueued_rows,total_written_rows;
  logic waiting;
  wire command_fire=cmd_valid&&cmd_ready;
  wire response_fire=rsp_valid&&rsp_ready;
  wire request_fire=req_valid&&req_ready;
  wire memory_write=|acc_mem_wen;
  assert property(@(posedge clk)disable iff(!rst_n)
    rsp_valid&&!rsp_ready |=> rsp_valid&&$stable({rsp_data,rsp_error}))
    else $fatal(1,"V5 command response lost under backpressure");
  assert property(@(posedge clk)disable iff(!rst_n)
    req_valid&&!req_ready |=> req_valid&&$stable({req_we,req_mode,req_wen,req_ren}))
    else $fatal(1,"V5 ACC control changed under backpressure");
  for(genvar b=0;b<BANK_NUM;b++)begin:gen_stability
    assert property(@(posedge clk)disable iff(!rst_n)
      req_valid&&!req_ready |=> $stable(req_addr[b])&&$stable(req_data[b]))
      else $fatal(1,"V5 ACC data changed under backpressure bank=%0d",b);
  end
  always @(posedge clk)begin
    if(!rst_n)begin
      outstanding_commands<=0;pending_writes<=0;issued_rows=0;waiting<=0;expected_tasks.delete();
      total_expected_rows<=0;total_enqueued_rows<=0;total_written_rows<=0;
    end else begin
      if(command_fire)begin
        assert(outstanding_commands==0&&!waiting)else $fatal(1,"V5 accepted command before prior response");
        if(cmd_opcode==3)waiting<=1;
      end
      if(response_fire)begin
        assert(outstanding_commands==1)else $fatal(1,"V5 unsolicited command response");
        if(waiting)waiting<=0;
      end
      outstanding_commands<=outstanding_commands+int'(command_fire)-int'(response_fire);
      if(waiting&&rsp_valid)
        assert(engine_idle&&queue_empty&&!adapter_busy&&pending_writes==0&&expected_tasks.size()==0&&
          total_enqueued_rows==total_expected_rows&&total_written_rows==total_expected_rows)
          else $fatal(1,"V5 WAIT responded before all tasks and ACC writes completed");
      // 参考队列独立记录执行顺序，允许新计算启动时，旧任务仍在输出。
      if(launch)begin
        expected_tasks.push_back('{int'(launch_m),int'(launch_n),int'(launch_acc),launch_flow});
        total_expected_rows<=total_expected_rows+int'(launch_m);
      end
      if(request_fire)begin
        assert(expected_tasks.size()>0)else $fatal(1,"V5 ACC request without result task");
        assert(issued_rows<expected_tasks[0].m)else $fatal(1,"V5 too many result rows");
        for(int bank=0;bank<BANK_NUM;bank++)begin
          assert(req_wen[bank]==(bank<expected_tasks[0].n))
            else $fatal(1,"V5 result column mask bank=%0d",bank);
          if(req_wen[bank])
            assert(int'(req_addr[bank])==expected_tasks[0].base+
              (expected_tasks[0].flow==OUTPUT_STATIONARY ? expected_tasks[0].m-1-issued_rows : issued_rows))
              else $fatal(1,"V5 result address belongs to wrong task bank=%0d",bank);
        end
        issued_rows=issued_rows+1;
        total_enqueued_rows<=total_enqueued_rows+1;
      end
      if(memory_write)begin
        assert(pending_writes>0)else $fatal(1,"V5 write without pending request");
        total_written_rows<=total_written_rows+1;
      end
      if(complete)begin
        assert(request_fire&&expected_tasks.size()>0&&issued_rows==expected_tasks[0].m)
          else $fatal(1,"V5 output task completed before all rows entered ACC rows=%0d",issued_rows);
        retired_task=expected_tasks.pop_front();
        issued_rows=0;
      end
      pending_writes<=pending_writes+int'(request_fire)-int'(memory_write);
      if(req_valid)assert(req_we&&req_mode&&|req_wen&&!(|req_ren))else $fatal(1,"V5 invalid ACC operation");
      if(req_valid||adapter_busy||!req_ready|| |acc_mem_ren||memory_write)
        assert(busy||adapter_busy)else $fatal(1,"V5 both engines idle with pending ACC activity");
      if(c_dma_valid&&(busy||adapter_busy))
        assert(!c_dma_ready)else $fatal(1,"C-SPM DMA accepted while scheduler/ACC owns port");
      assert(!((|dma_mem_wen)&&memory_write))else $fatal(1,"V5 conflicting C-SPM writes");
      assert(!((|dma_mem_ren)&&(|acc_mem_ren)))else $fatal(1,"V5 conflicting C-SPM reads");
  end end
endmodule

bind cv32e40x_verilator_top npu_v5_protocol_checks npu_v5_checks_i(
  .clk(clk_i),.rst_n(rst_ni),
  .cmd_valid(npu_cmd_valid),.cmd_ready(npu_cmd_ready),.cmd_opcode(npu_cmd_opcode),
  .rsp_valid(npu_rsp_valid),.rsp_ready(npu_rsp_ready),.rsp_error(npu_rsp_error),.rsp_data(npu_rsp_data),
  .launch(systolic_scheduler_i.task_start),
  .launch_m(systolic_scheduler_i.task_head.m),.launch_n(systolic_scheduler_i.task_head.n),
  .launch_acc(systolic_scheduler_i.task_head.acc_addr),.launch_flow(systolic_scheduler_i.task_head.dataflow),
  .complete(systolic_scheduler_i.result_task_done),
  .engine_idle(systolic_scheduler_i.state==SCHED_IDLE && systolic_scheduler_i.result_fifo_empty),
  .queue_empty(systolic_scheduler_i.compute_fifo_empty),
  .busy(systolic_controller_busy),.adapter_busy(acc_adapter_busy),
  .c_dma_valid(c_dma_valid),.c_dma_ready(c_dma_ready),
  .req_valid(acc_req_valid),.req_ready(acc_req_ready),.req_we(acc_req_we),.req_mode(acc_mode),
  .req_wen(acc_wen),.req_ren(acc_ren),.req_addr(acc_req_addr),.req_data(acc_req_wdata),
  .acc_mem_wen(c_result_wen),.acc_mem_ren(c_acc_ren),.dma_mem_wen(c_dma_wen),.dma_mem_ren(c_dma_ren)
);
