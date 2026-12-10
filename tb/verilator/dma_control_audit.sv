// 只读监视器：记录DMA配置/完成与计算任务生命周期，不驱动任何DUT信号。
`define AUDIT_DUT $root.cv32e40x_verilator_top
module dma_control_audit(input logic clk, rst_n);
  integer fd=0;
  string output_path;
  bit enabled=0, pending=0, pending_write=0;
  logic [31:0] pending_addr;
  longint unsigned cycle=0, request_cycle=0;
  longint unsigned read_pending=0, write_pending=0, grant_wait=0;
  longint unsigned dma_busy_cycles=0, execution_cycles=0, overlap_cycles=0;
  logic [31:0] previous_status=0;
  logic [2:0] previous_engines=0, engines;
  initial begin
    enabled=$value$plusargs("dma_audit=%s",output_path);
    if(enabled) begin
      fd=$fopen(output_path,"w");
      if(!fd) $fatal(1,"Cannot open DMA audit output");
    end
  end
  always_comb begin
    engines={`AUDIT_DUT.dma_scheduler_busy,`AUDIT_DUT.systolic_scheduler_i.busy_o,`AUDIT_DUT.acc_adapter_busy};
  end
  always @(posedge clk) if(enabled) begin
    if(!rst_n) begin
      cycle=0; pending=0; previous_status=0; previous_engines=0;
    end else begin
      cycle++;
      dma_busy_cycles+=engines[2];
      execution_cycles+=|engines[1:0];
      overlap_cycles+=engines[2] && |engines[1:0];
      if(engines!=previous_engines)
        $fwrite(fd,"{\"type\":\"engines\",\"cycle\":%0d,\"mask\":%0d}\n",cycle,engines);
      previous_engines=engines;
      if(pending) begin
        if(pending_write) write_pending++; else read_pending++;
        if(`AUDIT_DUT.core_data_rvalid) begin
          $fwrite(fd,"{\"type\":\"mmio_response\",\"cycle\":%0d,\"request_cycle\":%0d,\"address\":%0d,\"write\":%0d,\"data\":%0d,\"error\":%0d}\n",
            cycle,request_cycle,pending_addr,pending_write,`AUDIT_DUT.core_data_rdata,`AUDIT_DUT.core_data_err);
          pending=0;
        end
      end
      if(`AUDIT_DUT.core_data_req && `AUDIT_DUT.core_data_addr[31:5]==27'h2000000) begin
        if(!`AUDIT_DUT.core_data_gnt) grant_wait++;
        if(`AUDIT_DUT.core_data_gnt) begin
          assert(!pending) else $fatal(1,"Audit assumes one outstanding MMIO transaction");
          pending=1; pending_write=`AUDIT_DUT.core_data_we;
          pending_addr=`AUDIT_DUT.core_data_addr; request_cycle=cycle;
          $fwrite(fd,"{\"type\":\"mmio_request\",\"cycle\":%0d,\"address\":%0d,\"write\":%0d,\"data\":%0d}\n",
            cycle,pending_addr,pending_write,`AUDIT_DUT.core_data_wdata);
        end
      end
      if(`AUDIT_DUT.dma_task_valid && `AUDIT_DUT.dma_task_ready)
        $fwrite(fd,"{\"type\":\"dma_start\",\"cycle\":%0d,\"mem_addr\":%0d,\"spm_addr\":%0d,\"row_bytes\":%0d,\"rows\":%0d,\"stride\":%0d,\"direction\":%0d,\"transposed\":%0d}\n",
          cycle,`AUDIT_DUT.dma_task.mem_addr,`AUDIT_DUT.dma_task.spm_addr,
          `AUDIT_DUT.dma_task.row_bytes,`AUDIT_DUT.dma_task.rows,`AUDIT_DUT.dma_task.stride,
          `AUDIT_DUT.dma_task.dir,`AUDIT_DUT.dma_task.transposed);
      if(`AUDIT_DUT.systolic_scheduler_i.dma_active && `AUDIT_DUT.dma_task_ready && `AUDIT_DUT.dma_status[1])
        $fwrite(fd,"{\"type\":\"dma_done\",\"cycle\":%0d,\"status\":%0d}\n",cycle,`AUDIT_DUT.dma_status);
      if(`AUDIT_DUT.npu_cmd_valid && `AUDIT_DUT.npu_cmd_ready)
        $fwrite(fd,"{\"type\":\"command\",\"cycle\":%0d,\"opcode\":%0d,\"arg0\":%0d,\"arg1\":%0d}\n",
          cycle,`AUDIT_DUT.npu_cmd_opcode,`AUDIT_DUT.npu_cmd_arg0,`AUDIT_DUT.npu_cmd_arg1);
      if(`AUDIT_DUT.systolic_scheduler_i.task_start)
        $fwrite(fd,"{\"type\":\"task_start\",\"cycle\":%0d,\"seq\":%0d,\"a\":%0d,\"b\":%0d,\"c\":%0d,\"m\":%0d,\"n\":%0d,\"k\":%0d}\n",
          cycle,`AUDIT_DUT.systolic_scheduler_i.task_head.seq,`AUDIT_DUT.systolic_scheduler_i.task_head.a_addr,
          `AUDIT_DUT.systolic_scheduler_i.task_head.b_addr,`AUDIT_DUT.systolic_scheduler_i.task_head.acc_addr,
          `AUDIT_DUT.systolic_scheduler_i.task_head.m,`AUDIT_DUT.systolic_scheduler_i.task_head.n,`AUDIT_DUT.systolic_scheduler_i.task_head.k);
      if(`AUDIT_DUT.systolic_scheduler_i.result_task_done)
        $fwrite(fd,"{\"type\":\"task_output_done\",\"cycle\":%0d,\"seq\":%0d}\n",cycle,`AUDIT_DUT.systolic_scheduler_i.result_desc_head.seq);
    end
  end
  final if(enabled) begin
    $fwrite(fd,"{\"type\":\"totals\",\"read_pending\":%0d,\"write_pending\":%0d,\"grant_wait\":%0d,\"dma_busy\":%0d,\"execution_busy\":%0d,\"overlap\":%0d}\n",
      read_pending,write_pending,grant_wait,dma_busy_cycles,execution_cycles,overlap_cycles);
    $fclose(fd);
  end
endmodule
bind cv32e40x_verilator_top dma_control_audit dma_control_audit_i(.clk(clk_i),.rst_n(rst_ni));
`undef AUDIT_DUT
