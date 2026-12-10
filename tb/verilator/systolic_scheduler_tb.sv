// 调度器回归：真实阵列、ACC和C-SPM，A/B采用同步读模型。
module systolic_scheduler_tb;
  import cv32e40x_pkg::*;
  parameter int QUEUE_DEPTH=3;
  parameter int ACC_DEPTH=64;
  parameter bit PREFETCH=1;
  parameter bit STALLS=1;
  logic clk=0; always #5 clk=~clk;
  logic rst_n=0,cmd_valid=0,cmd_ready,rsp_valid,rsp_ready=1;
  logic [2:0] opcode;
  logic [31:0] arg0,arg1,rsp_data;
  logic rsp_error,busy;
  logic [7:0] aren,bren,wen,acc_ren;
  logic [7:0] ar[0:7],br[0:7],ca[0:7];
  logic signed [7:0] ad[0:7],amem[0:7][0:255];
  logic signed [7:0] bd[0:7],bmem[0:7][0:255];
  logic signed [31:0] wd[0:7];
  logic req,ready,we,mode,accbusy,accfull,en,clear,weight_shift;
  dataflow_e flow;
  prop_mode_e prop;
  prop_mode_e [7:0] props;
  logic [7:0] av,bv,dv,result_valid;
  logic signed [7:0] ai[0:7];
  logic signed [31:0] bi[0:7],di[0:7],result[0:7];
  logic [7:0] cwen,cren,cwa[0:7],cra[0:7];
  logic [31:0] cwd[0:7],crd[0:7];
  int expected[0:7][0:255];
  int accepted=0,responses=0,launched=0,completed=0,waits=0,full_cycles=0;
  int simultaneous=0,write_requests=0;
  int full_advance_cycles=0, blocked_result_cycles=0, paused_prefetch_cycles=0;
  typedef struct packed {int m,n,k,base,b_seed; dataflow_e flow;} reference_task_t;
  reference_task_t reference_config, retired_task;
  reference_task_t expected_tasks[$];
  int received_rows=0, overlap_inputs=0, stall_tick=0;
  int ws_preload_cycles=0, ws_compute_overlap=0, ws_hold_cycles=0, ws_resume_count=0;
  logic raw_ready, inject_stall=0;
  assign ready=raw_ready&&!inject_stall;

  systolic_scheduler #(.DEPTH(QUEUE_DEPTH),.WS_PREFETCH(PREFETCH)) dut(
    .clk,.rst_n,.cmd_valid_i(cmd_valid),.cmd_ready_o(cmd_ready),.cmd_opcode_i(opcode),.cmd_arg0_i(arg0),.cmd_arg1_i(arg1),
    .dma_task_o(),.dma_task_valid_o(),.dma_task_ready_i(1'b0),.dma_status_i(2'd0),.dma_busy_o(),
    .rsp_valid_o(rsp_valid),.rsp_ready_i(rsp_ready),.rsp_data_o(rsp_data),.rsp_error_o(rsp_error),.busy_o(busy),
    .a_bank_ren(aren),.a_row_raddr(ar),.a_rdata(ad),.b_bank_ren(bren),.b_row_raddr(br),.b_rdata(bd),
    .acc_req_valid(req),.acc_req_row_addr(ca),.acc_mode(mode),.acc_req_we(we),.acc_req_bank_wen(wen),.acc_bank_ren(acc_ren),
    .acc_busy(accbusy),.acc_fifo_full(accfull),.acc_req_wdata(wd),.acc_req_ready(ready),.array_en_o(en),.array_clear_o(clear),.array_dataflow_o(flow),
    .array_prop_mode_o(prop),.array_a_valid_o(av),.array_b_valid_o(bv),.array_c_valid_o(dv),.array_weight_shift_o(weight_shift),.array_a_input_o(ai),.array_b_input_o(bi),.array_d_input_o(di),
    .array_result_data_i(result),.array_result_valid_i(result_valid));
  for(genvar c=0;c<8;c++)assign props[c]=prop;
  systolic_array array(.clk,.rst_n,.en,.clear,.weight_shift,.a_valid(av),.b_valid(bv),.c_valid(dv),.a_input(ai),.b_input(bi),.d_input(di),.prop_mode(props),.dataflow(flow),.result_data(result),.result_valid);
  acc_adapter #(.FIFO_DEPTH(ACC_DEPTH)) acc(.clk,.rst_n,.acc_req_valid(req),.acc_req_ready(raw_ready),.acc_busy_o(accbusy),.acc_fifo_full(accfull),.acc_req_addr(ca),.acc_mode(mode),
    .acc_req_we(we),.acc_wen(wen),.acc_ren,.acc_req_wdata(wd),.acc_rsp_ready(1'b1),.acc_rsp_valid(),.acc_rsp_rdata(),
    .wen(cwen),.waddr(cwa),.wdata(cwd),.ren(cren),.raddr(cra),.rdata(crd));
  scratchpad #(.DATA_WIDTH(32)) cspm(.clk,.rst_n,.bank_wen(cwen),.row_waddr(cwa),.wdata(cwd),.bank_ren(cren),.row_raddr(cra),.rdata(crd));

  // 周期性阻塞接收端，验证SPM返回数据及阵列出口在暂停时保持。
  always @(negedge clk) begin
    if(!rst_n)begin stall_tick=0;inject_stall=0;end
    else begin stall_tick++;inject_stall=STALLS&&(stall_tick%17>=13);end
  end

  function automatic int golden(input int row,col,k_size,seed=0);
    logic signed [7:0] a,b;
    int sum=0;
    for(int k=0;k<k_size;k++)begin
      a=8'((row+1)*2+k);
      b=8'(k*3+col+1-7*seed);
      sum+=int'(a)*int'(b);
    end
    return sum;
  endfunction

  // 参考任务来自CPU命令，独立保存原始M/N/K，不依赖执行中的RTL计数器。
  always @(posedge clk) begin
    for(int c=0;c<8;c++)begin
      if(aren[c])ad[c]<=amem[c][ar[c]];
      if(bren[c])bd[c]<=bmem[c][br[c]];
    end
    if(rst_n)begin
      if(clear)assert(!en&&av==0&&bv==0&&dv==0&&!req&&launched==completed)
        else $fatal(1,"清空破坏了尚未完成的任务");
      if(!dut.result_fifo_empty && result_valid[0] && !ready)begin
        assert(!en&&!req)else $fatal(1,"ACC不接收当前结果时仍推进或重复提交");
        blocked_result_cycles++;
      end
      if(accfull && en)begin
        assert(!result_valid[0] || dut.result_fifo_empty || ready)
          else $fatal(1,"ACC满且结果被阻塞时仍推进");
        full_advance_cycles++;
      end
      if(!en && (dut.read_issue || dut.weight_issue))paused_prefetch_cycles++;
      if(cmd_valid&&cmd_ready)begin
        accepted++;
        case(opcode)
          0:begin
            reference_config.base=int'(arg1[7:0]);reference_config.flow=dataflow_e'(arg1[31]);
            reference_config.b_seed=(int'(arg0[31:16])/8>=160) ? (int'(arg0[31:16])/8-160)/8+1 : 0;
          end
          1:begin reference_config.m=int'(arg0[15:0]);reference_config.n=int'(arg0[31:16]);reference_config.k=int'(arg1);end
          2:expected_tasks.push_back(reference_config);
          default:;
        endcase
      end
      if(rsp_valid&&rsp_ready)responses++;
      if(dut.task_start)begin
        launched++;
        if(dut.weight_loading&&dut.weight_task.seq==dut.task_head.seq)ws_resume_count++;
      end
      if(dut.compute_fifo_full)full_cycles++;
      if(dut.submit_fire&&dut.task_start)simultaneous++;
      if(dut.operand_fire&&dut.result_desc_head.seq!=dut.compute_task.seq)overlap_inputs++;
      if(dut.weight_fire&&dut.state==SCHED_WS_FEED)ws_preload_cycles++;
      if(dut.weight_fire&&dut.operand_fire&&dut.state==SCHED_WS_FEED)ws_compute_overlap++;
      if(dut.weight_ready&&dut.state==SCHED_WS_FEED&&en)ws_hold_cycles++;
      if(req&&ready)begin
        assert(expected_tasks.size()>0)else $fatal(1,"没有任务却产生结果");
        assert(received_rows<expected_tasks[0].m)else $fatal(1,"输出行数超出任务范围");
        for(int c=0;c<8;c++)begin
          int row,value;
          assert(wen[c]==(c<expected_tasks[0].n))else $fatal(1,"结果列掩码错误");
          if(wen[c])begin
            row=expected_tasks[0].flow==OUTPUT_STATIONARY ? expected_tasks[0].m-1-received_rows : received_rows;
            assert(int'(ca[c])==expected_tasks[0].base+row)else $fatal(1,"结果地址与任务不对应");
            value=golden(row,c,expected_tasks[0].k,expected_tasks[0].b_seed);
            assert($signed(wd[c])==value)else $fatal(1,"结果错误 行=%0d 列=%0d 实际=%0d 预期=%0d",row,c,$signed(wd[c]),value);
            expected[c][ca[c]]+=value;
          end
        end
        write_requests++;received_rows++;
      end
      if(dut.result_task_done)begin
        assert(req&&ready&&received_rows==expected_tasks[0].m)else $fatal(1,"输出描述符过早出队");
        retired_task=expected_tasks.pop_front();
        received_rows=0;completed++;
      end
    end
  end

  assert property(@(posedge clk)disable iff(!rst_n)rsp_valid&&!rsp_ready |=> rsp_valid&&$stable({rsp_data,rsp_error}))
    else $fatal(1,"反压时响应未保持");
  assert property(@(posedge clk)disable iff(!rst_n)
    dut.read_valid && !dut.operand_fire && !dut.task_start |=> dut.read_valid && $stable(dut.read_index))
    else $fatal(1,"未消费的A/B读token丢失或读地址提前推进");
  assert property(@(posedge clk)disable iff(!rst_n)
    dut.weight_valid && !dut.weight_fire && !dut.task_start |=> dut.weight_valid && $stable(dut.weight_read_index))
    else $fatal(1,"未消费的权重token丢失或读地址提前推进");
  for(genvar lane=0;lane<8;lane++)begin
    // 未消费的SPM返回值就是单项缓冲，不只valid和索引，实际数据也必须保持。
    assert property(@(posedge clk)disable iff(!rst_n)
      dut.read_valid && !dut.operand_fire && !dut.task_start |=> $stable(dut.a_rdata[lane]))
      else $fatal(1,"暂停时A操作数被覆盖");
    assert property(@(posedge clk)disable iff(!rst_n)
      dut.read_valid && !dut.operand_fire && !dut.task_start &&
      dut.compute_task.dataflow==OUTPUT_STATIONARY |=> $stable(dut.b_rdata[lane]))
      else $fatal(1,"暂停时OS权重被覆盖");
    assert property(@(posedge clk)disable iff(!rst_n)
      dut.weight_valid && !dut.weight_fire && !dut.task_start |=> $stable(dut.b_rdata[lane]))
      else $fatal(1,"暂停时WS权重被覆盖");
    assert property(@(posedge clk)disable iff(!rst_n) !en&&!clear |=> $stable(result[lane])&&$stable(result_valid[lane]))
      else $fatal(1,"暂停时阵列出口改变");
  end

  task automatic command(input logic[2:0] op,input logic[31:0] x,y,input int hold_response=0);
    @(negedge clk);opcode=op;arg0=x;arg1=y;cmd_valid=1;rsp_ready=0;
    do @(posedge clk);while(!cmd_ready);
    @(negedge clk);cmd_valid=0;
    while(!rsp_valid)begin
      if(op==3)assert(!cmd_ready)else $fatal(1,"WAIT期间接受了后续命令");
      @(negedge clk);
    end
    if(op==3)begin
      assert(!busy&&!accbusy&&expected_tasks.size()==0&&launched==completed)
        else $fatal(1,"WAIT过早完成");
      waits++;
    end
    repeat(hold_response)begin assert(rsp_valid&&!cmd_ready)else $fatal(1,"响应未保持");@(negedge clk);end
    assert(!rsp_error&&rsp_data==0)else $fatal(1,"命令返回错误");
    rsp_ready=1;@(posedge clk);@(negedge clk);
  endtask

  task automatic initialize_ws;
    for(int m=0;m<128;m++)for(int k=0;k<8;k++)amem[k][m]=8'((m+1)*2+k);
    for(int group_id=0;group_id<8;group_id++)for(int k=0;k<8;k++)for(int n=0;n<8;n++)
      bmem[n][160+group_id*8+k]=8'(k*3+n+1-7*(group_id+1));
  endtask

  task automatic check_memory;
    for(int c=0;c<8;c++)for(int r=0;r<256;r++)
      assert($signed(cspm.mem[c][r])==expected[c][r])else $fatal(1,"ACC最终值错误 bank=%0d row=%0d",c,r);
  endtask

  // 独立性能对照：两版本数据、任务数、接口及ACC时序均相同，只改变预装载开关。
  task automatic benchmark_ws;
    int tasks=16, rows=8, begin_cycle;
    if($value$plusargs("TASKS=%d",tasks))begin end
    if($value$plusargs("M=%d",rows))begin end
    assert(rows>0&&rows<=128&&tasks>1)else $fatal(1,"WS对照尺寸错误");
    initialize_ws();
    begin_cycle=stall_tick;
    for(int t=0;t<tasks;t++)begin
      command(0,32'(((160+(t%8)*8)*8)<<16),32'h80000000);
      if(t==0)command(1,(8<<16)|rows,8);
      command(2,32'(t==0),0);
    end
    command(3,0,0);
    check_memory();
    assert(completed==tasks&&write_requests==tasks*rows)else $fatal(1,"WS对照任务数量错误");
    $display("WS_BENCH_PASS enabled=%0d M=%0d tasks=%0d cycles=%0d preload=%0d compute_overlap=%0d hold=%0d",PREFETCH,rows,tasks,stall_tick-begin_cycle,ws_preload_cycles,ws_compute_overlap,ws_hold_cycles);
    $finish;
  endtask

  initial begin
    for(int c=0;c<8;c++)for(int r=0;r<256;r++)begin
      amem[c][r]=0;bmem[c][r]=0;expected[c][r]=7;cspm.mem[c][r]=7;
    end
    for(int m=0;m<8;m++)for(int k=0;k<8;k++)begin
      amem[k][16+m]=8'((m+1)*2+k);
      amem[(k+m)%8][32+m]=8'((m+1)*2+k);
    end
    for(int k=0;k<8;k++)for(int c=0;c<8;c++)bmem[c][48+k]=8'(k*3+c+1);
    repeat(3)@(negedge clk);rst_n=1;
    if($test$plusargs("WS_BENCH"))benchmark_ws();
    command(3,0,0,4);

    // 兼容回归：交替模式、尺寸变化、偏置保留、显式清空屏障。
    for(int t=0;t<24;t++)begin
      int f,m,n,k;
      f=t%2;m=(t%3==0)?1:8;n=(t%4==0)?6:8;k=(t%5==0)?1:8;
      command(0,(384<<16)|(f!=0?128:256),(32'(f)<<31)|(t*8),t%3);
      command(1,(n<<16)|m,k);
      command(2,1,0);
    end
    command(3,0,0,7);
    command(0,(384<<16)|128,32'h80000000|208);
    command(1,(2<<16)|2,2);
    command(2,1,0);command(2,0,0);command(3,0,0);
    command(3,0,0);

    // 连续短K任务：覆盖双缓冲槽复用、队列回绕与配置复用。
    command(0,(384<<16)|256,224);
    command(1,(8<<16)|8,1);
    command(2,1,0);
    repeat(19)command(2,0,0);
    command(3,0,0);

    // 同一批次改变M/N/K，结果接收必须继续使用各自描述符。
    for(int t=0;t<12;t++)begin
      command(1,((t%3==0?1:6)<<16)|(t%3==0?1:8),32'(t%8+1));
      command(2,0,0);
    end
    command(3,0,0);

    // OS跨K边界及最大SPM范围；覆盖尾块与负数的符号扩展。
    for(int test_case=0;test_case<6;test_case++)begin
      int sizes[6]='{9,17,25,64,128,256};
      int k_size=sizes[test_case];
      for(int m=0;m<8;m++)for(int k=0;k<k_size;k++)
        amem[(k%8+m)%8][(k/8)*8+m]=8'((m+1)*2+k);
      for(int k=0;k<k_size;k++)for(int n=0;n<8;n++)bmem[n][k]=8'(k*3+n+1);
      command(0,0,224);command(1,(6<<16)|8,32'(k_size));
      command(2,1,0);command(2,0,0);command(3,0,0);
    end

    // WS使用独立权重块，变化K/N/M，验证预装载与当前计算并行及装载后保持。
    initialize_ws();
    command(0,32'((160*8)<<16),32'h80000000);
    command(1,(8<<16)|128,8);command(2,1,0);
    for(int t=0;t<24;t++)begin
      int ms[6]='{128,128,1,2,16,64};
      int ks[6]='{8,1,7,2,4,8};
      int ns[6]='{8,1,6,8,3,8};
      command(0,32'(((160+(t%8)*8)*8)<<16),32'h80000000);
      command(1,(ns[t%6]<<16)|ms[t%6],32'(ks[t%6]));
      command(2,32'(t%7==6),0);
    end
    command(3,0,0);
    // 下一任务很晚才提交：旧结果接收结束时，权重还没装完，需要保留装载进度。
    command(0,32'((160*8)<<16),32'h80000000);
    command(1,(8<<16)|1,1);command(2,1,0);
    fork
      begin
        command(0,32'((168*8)<<16),32'h80000000);
        command(1,(8<<16)|8,8);
      end
      begin wait(array.b_valid_o[7][0]);end
    join
    command(2,0,0);command(3,0,0);

    // 从WS切回OS，确认模式屏障不会保留旧权重路径的有效位。
    for(int m=0;m<8;m++)amem[m][m]=8'((m+1)*2);
    command(0,0,224);command(1,(8<<16)|8,1);command(2,0,0);command(3,0,0);

    check_memory();
    assert(accepted==responses&&launched==98&&completed==98&&waits==15)
      else $fatal(1,"命令/任务数量错误 tasks=%0d waits=%0d",completed,waits);
    if(QUEUE_DEPTH>1)assert(overlap_inputs>0)else $fatal(1,"没有覆盖OS计算与传播重叠");
    if(PREFETCH)assert(ws_preload_cycles>0&&ws_compute_overlap>0&&ws_hold_cycles>0&&ws_resume_count>0)
      else $fatal(1,"没有覆盖WS预装载、保持及计算重叠");
    else assert(ws_preload_cycles==0)else $fatal(1,"关闭预装载后仍发生并行装载");
    if(STALLS)assert(full_advance_cycles>0&&blocked_result_cycles>0&&paused_prefetch_cycles>0)
      else $fatal(1,"没有覆盖满队列推进、出口反压和暂停预取");
    $display("ELASTIC_STATS full_advance=%0d blocked_results=%0d paused_prefetch=%0d",full_advance_cycles,blocked_result_cycles,paused_prefetch_cycles);
    $display("WS_PREFETCH_STATS enabled=%0d preload=%0d compute_overlap=%0d hold=%0d resume=%0d cycles=%0d",PREFETCH,ws_preload_cycles,ws_compute_overlap,ws_hold_cycles,ws_resume_count,stall_tick);
    $display("SCHEDULER PASS depth=%0d acc_depth=%0d tasks=%0d waits=%0d full_cycles=%0d simultaneous=%0d ACC_rows=%0d overlap_inputs=%0d",QUEUE_DEPTH,ACC_DEPTH,completed,waits,full_cycles,simultaneous,write_requests,overlap_inputs);
    $finish;
  end
  initial begin #1000000;$fatal(1,"调度器回归超时");end
endmodule
