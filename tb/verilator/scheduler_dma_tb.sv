// XIF前端、任务调度器与真实64位DMA联合验证；不依赖整机SPM适配器。
module scheduler_dma_tb;
  import cv32e40x_pkg::*;
  parameter int QUEUE_DEPTH=3;
  logic clk=0; always #5 clk=~clk;
  logic rst_n=0;
  cv32e40x_if_xif xif();
  axi4_full_if #(.DATA_WIDTH(64)) axi(.aclk(clk),.areset_n(rst_n));
  logic cmd_valid,cmd_ready,rsp_valid,rsp_ready,rsp_error;
  logic [2:0] opcode;
  logic [31:0] arg0,arg1,rsp_data;
  dma_task_t dma_task, running_task;
  logic dma_valid,dma_ready,dma_busy,compute_busy,allow_dma=0;
  logic [1:0] dma_status;
  logic acc_busy=0;
  logic req_valid,req_ready,req_we,spm_rsp_ready,spm_rsp_valid=0;
  logic [31:0] req_addr;
  logic [63:0] req_data,spm_rsp_data=0;
  logic [2:0] shift;
  logic signed [7:0] zero_ab[0:7]='{default:'0};
  logic signed [31:0] zero_result[0:7]='{default:'0};
  typedef struct {logic [31:0] addr; int due;} read_t;
  read_t reads[$];
  dma_task_t expected_tasks[$];
  int cycles=0, dispatched=0, commands=0, results=0, transfer_index=0, write_index=0;
  int expected_dispatches=0, spm_due=0, b_due=0, tests=0;
  int id_counter=0;
  bit spm_pending=0,b_pending=0,aw_pending=0;
  logic [31:0] aw_addr;

  accelerator_ctl front(.clk,.rst_n,.sa_issue(xif),.sa_commit(xif),.sa_mem(xif),
    .sa_mem_result(xif),.sa_result(xif),.npu_cmd_valid_o(cmd_valid),.npu_cmd_ready_i(cmd_ready),
    .npu_cmd_opcode_o(opcode),.npu_cmd_arg0_o(arg0),.npu_cmd_arg1_o(arg1),
    .npu_rsp_valid_i(rsp_valid),.npu_rsp_ready_o(rsp_ready),.npu_rsp_data_i(rsp_data),.npu_rsp_error_i(rsp_error));
  systolic_scheduler #(.DEPTH(QUEUE_DEPTH),.DMA_DEPTH(QUEUE_DEPTH)) sched(
    .clk,.rst_n,.cmd_valid_i(cmd_valid),.cmd_ready_o(cmd_ready),.cmd_opcode_i(opcode),
    .cmd_arg0_i(arg0),.cmd_arg1_i(arg1),.rsp_valid_o(rsp_valid),.rsp_ready_i(rsp_ready),
    .rsp_data_o(rsp_data),.rsp_error_o(rsp_error),.busy_o(compute_busy),.dma_busy_o(dma_busy),
    .dma_task_o(dma_task),.dma_task_valid_o(dma_valid),.dma_task_ready_i(dma_ready&&allow_dma),.dma_status_i(dma_status),
    .a_bank_ren(),.a_row_raddr(),.a_rdata(zero_ab),.b_bank_ren(),.b_row_raddr(),.b_rdata(zero_ab),
    .acc_req_valid(),.acc_req_row_addr(),.acc_mode(),.acc_req_we(),.acc_req_bank_wen(),.acc_bank_ren(),
    .acc_busy,.acc_fifo_full(1'b0),.acc_req_wdata(),.acc_req_ready(1'b1),
    .array_en_o(),.array_clear_o(),.array_dataflow_o(),.array_prop_mode_o(),
    .array_a_valid_o(),.array_b_valid_o(),.array_c_valid_o(),.array_weight_shift_o(),
    .array_a_input_o(),.array_b_input_o(),.array_d_input_o(),
    .array_result_data_i(zero_result),.array_result_valid_i(8'd0));
  dma #(.MAX_BEATS_PER_BURST(1)) engine(.clk,.rst_n,.dma_regs(dma_task),
    .dma_task_valid(dma_valid&&allow_dma),.dma_task_ready(dma_ready),.status(dma_status),
    .m_axi4_full_if(axi),.spm_req_valid(req_valid),.spm_req_ready(req_ready),
    .spm_req_addr(req_addr),.spm_req_we(req_we),.spm_req_wdata(req_data),.spm_row_shift(shift),
    .spm_rsp_ready,.spm_rsp_valid,.spm_rsp_rdata(spm_rsp_data));

  function automatic logic [63:0] pattern(input logic [31:0] addr);
    return 64'h1234567800000000 | {32'd0,addr};
  endfunction
  always @(negedge clk) begin
    axi.arready=reads.size()<8 && cycles%5!=0;
    axi.rvalid=reads.size()!=0 && reads[0].due<=cycles;
    axi.rdata=reads.size()!=0 ? pattern(reads[0].addr) : '0;
    axi.rresp=reads.size()!=0 && reads[0].addr[31:16]==16'hdead ? 2'b10 : 2'b00;
    axi.rid=0;axi.rlast=1;
    axi.awready=!aw_pending&&!b_pending;
    axi.wready=aw_pending&&cycles%3!=0;
    axi.bvalid=b_pending&&b_due<=cycles;
    axi.bresp=aw_addr[31:16]==16'hdead ? 2'b10 : 2'b00;axi.bid=0;
    req_ready=cycles%7>=3;
    spm_rsp_valid=spm_pending&&spm_due<=cycles;
  end
  always @(posedge clk) if(rst_n) begin
    cycles++;
    if(cmd_valid&&cmd_ready)commands++;
    if(xif.result_valid&&xif.result_ready)results++;
    if(dma_valid&&dma_ready&&allow_dma)begin
      dma_task_t expected;
      assert(expected_tasks.size()!=0)else $fatal(1,"多发描述符");
      expected=expected_tasks.pop_front();
      assert(dma_task===expected)else $fatal(1,"描述符快照/顺序错误 got=%h expected=%h",dma_task,expected);
      running_task=dma_task;transfer_index=0;write_index=0;dispatched++;
    end
    if(axi.rvalid&&axi.rready)void'(reads.pop_front());
    if(axi.arvalid&&axi.arready)begin
      read_t r;
      assert(axi.arlen==0&&axi.arsize==3)else $fatal(1,"AR属性错误");
      r.addr=axi.araddr;r.due=cycles+19;reads.push_back(r);
    end
    if(axi.awvalid&&axi.awready)begin aw_addr=axi.awaddr;aw_pending=1;end
    if(axi.wvalid&&axi.wready)begin
      assert(axi.wlast&&axi.wdata==pattern({12'd0,running_task.spm_addr}+32'(write_index*8)))
        else $fatal(1,"搬出数据错误");
      write_index++;aw_pending=0;b_pending=1;b_due=cycles+5;
    end
    if(axi.bvalid&&axi.bready)b_pending=0;
    if(spm_rsp_valid&&spm_rsp_ready)spm_pending=0;
    if(req_valid&&req_ready)begin
      int row_index;
      logic [31:0] expected_mem;
      row_index=transfer_index*8/int'(running_task.row_bytes);
      expected_mem=running_task.mem_addr+32'(row_index)*running_task.stride+
                   32'(transfer_index*8%int'(running_task.row_bytes));
      assert(req_addr==(({12'd0,running_task.spm_addr}+32'(transfer_index*8))&32'hfffff))else $fatal(1,"SPM地址错误");
      assert(shift==(running_task.transposed?3'(row_index):3'd0))else $fatal(1,"逐行移位错误");
      if(req_we)assert(req_data==pattern(expected_mem))else $fatal(1,"搬入数据错误");
      else begin
        assert(!spm_pending)else $fatal(1,"重复SPM读");
        spm_pending=1;spm_due=cycles+3;spm_rsp_data=pattern(req_addr);
      end
      transfer_index++;
    end
  end
  assert property(@(posedge clk)disable iff(!rst_n)
    dma_valid&&!(dma_ready&&allow_dma) |=> dma_valid&&$stable(dma_task));
  assert property(@(posedge clk)disable iff(!rst_n)
    rsp_valid&&!rsp_ready |=> rsp_valid&&$stable({rsp_data,rsp_error}));
  assert property(@(posedge clk)disable iff(!rst_n)
    xif.result_valid&&!xif.result_ready |=> xif.result_valid&&$stable(xif.result));
  initial begin #2000000;$fatal(1,"全局超时");end

  task automatic start_command(input int op,input logic[31:0] x=0,y=0,input bit kill=0,input int funct3=0);
    @(negedge clk);
    xif.issue_req='0;
    xif.issue_req.instr=(32'(op)<<25)|(32'd2<<20)|(32'd1<<15)|(32'(funct3)<<12)|(32'd3<<7)|32'h0b;
    xif.issue_req.id=4'(id_counter++);
    xif.issue_req.rs[0]=x;xif.issue_req.rs[1]=y;xif.issue_req.rs_valid=2'b11;
    xif.issue_valid=1;xif.result_ready=0;
    do @(posedge clk);while(!xif.issue_ready);
    assert(xif.issue_resp.accept)else $fatal(1,"指令未接受 op=%0d",op);
    @(negedge clk);xif.issue_valid=0;
    xif.commit_valid=1;xif.commit.id=xif.issue_req.id;xif.commit.commit_kill=kill;
    @(negedge clk);xif.commit_valid=0;
  endtask
  task automatic finish_command(input logic[31:0] expected=0,input int hold=0);
    while(!xif.result_valid)@(negedge clk);
    repeat(hold)begin
      assert(xif.result_valid&&xif.result.data==expected)else $fatal(1,"响应反压错误");
      @(negedge clk);
    end
    assert(xif.result.data==expected&&xif.result.rd==3&&xif.result.we==1)
      else $fatal(1,"返回错误 got=%h expected=%h",xif.result.data,expected);
    xif.result_ready=1;@(negedge clk);xif.result_ready=0;
  endtask
  task automatic command(input int op,input logic[31:0] x=0,y=0,input logic[31:0] expected=0,input int hold=0);
    start_command(op,x,y);finish_command(expected,hold);
  endtask
  task automatic configure(input logic[31:0] mem_addr,input int spm_addr,row_bytes,rows,stride,input bit store=0,transposed=0);
    command(4,mem_addr,(32'(store)<<31)|(32'(transposed)<<30)|32'(spm_addr));
    command(5,(32'(rows)<<16)|32'(row_bytes),32'(stride));
  endtask
  task automatic expect_submit;
    // 参考值由CPU配置指令构造，独立于调度器内部配置寄存器。
    dma_task_t expected;
    expected='0;
    expected.mem_addr=saved_mem;expected.spm_addr=20'(saved_spm);
    expected.row_bytes=16'(saved_bytes);expected.rows=16'(saved_rows);
    expected.stride=32'(saved_stride);expected.dir=saved_store;expected.transposed=saved_transpose;
    expected_tasks.push_back(expected);expected_dispatches++;
  endtask
  logic [31:0] saved_mem;
  int saved_spm,saved_bytes,saved_rows,saved_stride;
  bit saved_store,saved_transpose;
  task automatic setup(input logic[31:0] mem_addr,input int spm_addr,row_bytes,rows,stride,input bit store=0,transposed=0);
    saved_mem=mem_addr;saved_spm=spm_addr;saved_bytes=row_bytes;saved_rows=rows;
    saved_stride=stride;saved_store=store;saved_transpose=transposed;
    configure(mem_addr,spm_addr,row_bytes,rows,stride,store,transposed);
  endtask
  task automatic submit;
    expect_submit();command(6);
  endtask
  task automatic wait_dma(input logic[31:0] expected=0);
    command(7,0,0,expected,5);
    assert(!dma_busy&&expected_tasks.size()==0&&dispatched==expected_dispatches)else $fatal(1,"WAIT过早结束");
    tests++;
  endtask
  initial begin
    xif.issue_valid=0;xif.issue_req='0;xif.commit_valid=0;xif.commit='0;
    xif.result_ready=0;xif.mem_ready=0;xif.mem_resp='0;xif.mem_result_valid=0;xif.mem_result='0;
    repeat(4)@(negedge clk);rst_n=1;
    command(7,0,0,0,3); // 空队列WAIT
    setup(32'h1000,32'h50010000,32,19,64,0,1);submit();
    // DMA队列占用不影响NPU_WAIT，亦不影响后续配置。
    command(3);
    for(int i=1;i<QUEUE_DEPTH;i++)submit();
    setup(32'h2000,32'h20000,8,8,64,1,0);
    expect_submit();start_command(6);
    repeat(8)begin @(negedge clk);assert(!cmd_ready&&!xif.result_valid)else $fatal(1,"DMA满队列未反压");end
    allow_dma=1;finish_command();
    // WAIT必须等在途任务完成，不能只看FIFO是否为空；ACC忙不阻塞DMA_WAIT。
    acc_busy=1;wait_dma();acc_busy=0;

    // 空任务和非法任务不会经历BUSY；错误不能被随后成功任务覆盖。
    setup(32'h3000,0,0,8,64);submit();
    setup(32'h3001,0,8,8,64);submit();
    setup(32'h4000,32'h10000,8,3,32);submit();wait_dma(32'h80000001);
    wait_dma(); // 错误已由前一WAIT消费
    setup(32'hdead0000,0,8,16,64);submit();
    setup(32'h5000,0,8,2,32);submit();wait_dma(32'h80000001);
    setup(32'hdead0000,32'h20000,8,2,32,1);submit();wait_dma(32'h80000001);
    setup(32'h6000,32'h10000,8,8,64);submit();wait_dma();

    // commit_kill必须阻止DMA提交副作用。
    begin
      int before_count;
      before_count=commands;start_command(6,0,0,1);
      repeat(8)@(negedge clk);
      assert(commands==before_count&&!dma_busy&&!xif.result_valid)else $fatal(1,"kill留下副作用");
    end
    // 保留旧custom-add；拒绝funct7超出0..7的未知命令。
    start_command(2,17,25,0,1);finish_command(42);
    @(negedge clk);xif.issue_req.instr=(8<<25)|32'h0b;#1;
    assert(!xif.issue_resp.accept)else $fatal(1,"接受未知命令");

    // 计算FIFO满时仍允许DMA配置、提交和等待。
    command(0,0,0);command(1,(1<<16)|1,1);
    command(2,1,0);
    while(!sched.compute_fifo_full)command(2);
    assert(sched.compute_fifo_full)else $fatal(1,"计算FIFO未填满");
    setup(32'h7000,0,8,8,64);submit();wait_dma();
    assert(compute_busy)else $fatal(1,"DMA_WAIT错误地等待了计算任务");
    assert(commands+1==results)else $fatal(1,"命令响应次数不匹配 commands=%0d results=%0d",commands,results);
    $display("ALL PASS scheduler DMA depth=%0d batches=%0d tasks=%0d commands=%0d",QUEUE_DEPTH,tests,dispatched,commands);
    $finish;
  end
endmodule
