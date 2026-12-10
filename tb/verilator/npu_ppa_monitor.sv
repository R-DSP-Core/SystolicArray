// Optional passive PPA workload statistics. Excluded from synthesis and normal builds.
// No DUT inputs are driven; all counters sample pre-edge handshake values.
`define PPA_DUT $root.cv32e40x_verilator_top
module npu_ppa_monitor import cv32e40x_pkg::*; (input logic clk, rst_n);
  string output_path;
  bit enabled;
  longint unsigned read_bytes=0, write_bytes=0, read_bursts=0, write_bursts=0;
  longint unsigned ar_stalls=0, aw_stalls=0, r_backpressure=0, w_stalls=0;
  longint unsigned spm_req_stalls=0, spm_responses=0, axi_errors=0;
  longint unsigned queue_nonempty=0, queue_full=0, cmd_stalls=0;
  longint unsigned acc_queue_full=0, acc_backpressure=0, init_cycles=0, feed_cycles=0;
  longint unsigned queue_peak=0, acc_queue_peak=0;
  // 仅采样内部事件，区分真正发生的OS/WS重叠与软件仅减少WAIT。
  longint unsigned ws_preload=0, ws_compute_overlap=0, os_input_overlap=0, clear_submits=0;
  integer fd;
  initial enabled=$value$plusargs("ppa_stats=%s",output_path);
  always @(posedge clk) begin
    if(enabled && rst_n) begin
      if(`PPA_DUT.dma_rvalid_i && `PPA_DUT.dma_rready_o) begin
        read_bytes += $bits(`PPA_DUT.dma_rdata_i)/8;
        if(`PPA_DUT.dma_rresp_i[1]) axi_errors++;
      end
      if(`PPA_DUT.dma_wvalid_o && `PPA_DUT.dma_wready_i)
        write_bytes += $countones(`PPA_DUT.dma_wstrb_o);
      if(`PPA_DUT.dma_bvalid_i && `PPA_DUT.dma_bready_o && `PPA_DUT.dma_bresp_i[1]) axi_errors++;
      read_bursts += (`PPA_DUT.dma_arvalid_o && `PPA_DUT.dma_arready_i);
      write_bursts += (`PPA_DUT.dma_awvalid_o && `PPA_DUT.dma_awready_i);
      ar_stalls += (`PPA_DUT.dma_arvalid_o && !`PPA_DUT.dma_arready_i);
      aw_stalls += (`PPA_DUT.dma_awvalid_o && !`PPA_DUT.dma_awready_i);
      r_backpressure += (`PPA_DUT.dma_rvalid_i && !`PPA_DUT.dma_rready_o);
      w_stalls += (`PPA_DUT.dma_wvalid_o && !`PPA_DUT.dma_wready_i);
      spm_req_stalls += (`PPA_DUT.dma_i.spm_req_valid && !`PPA_DUT.dma_i.spm_req_ready);
      spm_responses += (`PPA_DUT.dma_i.spm_rsp_valid && `PPA_DUT.dma_i.spm_rsp_ready);
      ws_preload += (`PPA_DUT.systolic_scheduler_i.weight_fire &&
        `PPA_DUT.systolic_scheduler_i.state == SCHED_WS_FEED);
      ws_compute_overlap += (`PPA_DUT.systolic_scheduler_i.weight_fire &&
        `PPA_DUT.systolic_scheduler_i.operand_fire && `PPA_DUT.systolic_scheduler_i.state == SCHED_WS_FEED);
      os_input_overlap += (`PPA_DUT.systolic_scheduler_i.operand_fire &&
        `PPA_DUT.systolic_scheduler_i.compute_task.dataflow == OUTPUT_STATIONARY &&
        `PPA_DUT.systolic_scheduler_i.result_desc_head.seq != `PPA_DUT.systolic_scheduler_i.compute_task.seq);
      clear_submits += (`PPA_DUT.npu_cmd_valid && `PPA_DUT.npu_cmd_ready &&
        `PPA_DUT.npu_cmd_opcode == 2 && `PPA_DUT.npu_cmd_arg0[0]);
      queue_nonempty += !`PPA_DUT.systolic_scheduler_i.compute_fifo_empty;
      queue_full += `PPA_DUT.systolic_scheduler_i.compute_fifo_full;
      cmd_stalls += (`PPA_DUT.npu_cmd_valid && !`PPA_DUT.npu_cmd_ready);
      if(`PPA_DUT.systolic_scheduler_i.task_fifo_i.usage_o > queue_peak)
        queue_peak=`PPA_DUT.systolic_scheduler_i.task_fifo_i.usage_o;
      if(`PPA_DUT.acc_adapter_i.fifo_count > acc_queue_peak)
        acc_queue_peak=`PPA_DUT.acc_adapter_i.fifo_count;
      acc_queue_full += (`PPA_DUT.acc_adapter_i.fifo_count == `PPA_DUT.acc_adapter_i.FIFO_DEPTH);
      acc_backpressure += (`PPA_DUT.acc_adapter_i.acc_req_valid && !`PPA_DUT.acc_adapter_i.acc_req_ready);
      init_cycles += (`PPA_DUT.systolic_scheduler_i.state inside {SCHED_INIT,SCHED_WS_LOAD,SCHED_WS_SWAP});
      feed_cycles += (`PPA_DUT.systolic_scheduler_i.state inside {SCHED_FEED,SCHED_SWITCH,SCHED_WS_FEED});
    end
  end
  final begin
    if(enabled) begin
      fd=$fopen(output_path,"w");
      if(!fd) $fatal(1,"Cannot write PPA statistics: %s",output_path);
      $fwrite(fd,"{\n\"read_bytes\":%0d,\"write_bytes\":%0d,\"read_bursts\":%0d,\"write_bursts\":%0d,\n",read_bytes,write_bytes,read_bursts,write_bursts);
      $fwrite(fd,"\"ar_stalls\":%0d,\"aw_stalls\":%0d,\"r_backpressure\":%0d,\"w_stalls\":%0d,\n",ar_stalls,aw_stalls,r_backpressure,w_stalls);
      $fwrite(fd,"\"spm_req_stalls\":%0d,\"spm_responses\":%0d,\"axi_errors\":%0d,\n",spm_req_stalls,spm_responses,axi_errors);
      $fwrite(fd,"\"queue_nonempty_cycles\":%0d,\"queue_full_cycles\":%0d,\"command_stall_cycles\":%0d,\n",queue_nonempty,queue_full,cmd_stalls);
      $fwrite(fd,"\"task_queue_peak\":%0d,\"acc_queue_peak\":%0d,\"acc_queue_full_cycles\":%0d,\"acc_backpressure_cycles\":%0d,\n",queue_peak,acc_queue_peak,acc_queue_full,acc_backpressure);
      $fwrite(fd,"\"ws_preload_cycles\":%0d,\"ws_compute_overlap_cycles\":%0d,\"os_input_overlap_cycles\":%0d,\"clear_submits\":%0d,\n",ws_preload,ws_compute_overlap,os_input_overlap,clear_submits);
      $fwrite(fd,"\"scheduler_init_cycles\":%0d,\"scheduler_feed_cycles\":%0d\n}\n",init_cycles,feed_cycles);
      $fclose(fd);
    end
  end
endmodule
bind cv32e40x_verilator_top npu_ppa_monitor ppa_monitor_i (.clk(clk_i),.rst_n(rst_ni));
`undef PPA_DUT
