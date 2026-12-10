// Passive, optional simulation telemetry. Never drives a DUT signal.
module npu_live_monitor import cv32e40x_pkg::*; #(
  parameter int unsigned B_DEPTH = BANK_DEPTH
) (
  input logic clk, rst_n,
  input logic dma_busy, controller_busy, acc_busy, array_en, array_clear,
  input logic [2:0] controller_state,
  input logic [31:0] cpu_pc,
  input logic cpu_wb_valid, cpu_retired,
  input dataflow_e dataflow,
  input logic [BANK_NUM-1:0] wen [0:2], ren [0:2],
  input logic [$clog2(BANK_DEPTH)-1:0] a_waddr [0:BANK_NUM-1], c_waddr [0:BANK_NUM-1],
  input logic [$clog2(B_DEPTH)-1:0] b_waddr [0:BANK_NUM-1]
);
  localparam int MAX_DEPTH = B_DEPTH > BANK_DEPTH ? B_DEPTH : BANK_DEPTH;
  logic [$clog2(MAX_DEPTH)-1:0] waddr [0:2][0:BANK_NUM-1];
  always_comb for (int b=0;b<BANK_NUM;b++) begin
    waddr[0][b] = $clog2(MAX_DEPTH)'(a_waddr[b]);
    waddr[1][b] = $clog2(MAX_DEPTH)'(b_waddr[b]);
    waddr[2][b] = $clog2(MAX_DEPTH)'(c_waddr[b]);
  end
  function automatic int rows_per_bin(input int s);
    return ((s==1 ? B_DEPTH : BANK_DEPTH) + BINS - 1)/BINS;
  endfunction
  localparam int CELLS = BANK_NUM * BANK_NUM;
  localparam int BINS = (BANK_DEPTH < 16) ? BANK_DEPTH : 16;
  localparam int ROWS_PER_BIN = (BANK_DEPTH + BINS - 1) / BINS;
  wire [CELLS-1:0] mac;
  wire [CELLS-1:0] weights;
  // Compile-time hierarchical taps keep all instrumentation outside RTL.
  for (genvar r=0; r<BANK_NUM; r++) begin : rows
    for (genvar c=0; c<BANK_NUM; c++) begin : cols
      wire weight_valid =
        ($root.cv32e40x_verilator_top.systolic_array_i.gen_submodule[r].gen_submodule_col[c].pe_u.prop_mode_i == PROPAGATE)
        ? $root.cv32e40x_verilator_top.systolic_array_i.gen_submodule[r].gen_submodule_col[c].pe_u.c2_valid
        : $root.cv32e40x_verilator_top.systolic_array_i.gen_submodule[r].gen_submodule_col[c].pe_u.c1_valid;
      assign weights[r*BANK_NUM+c] = (dataflow == WEIGHT_STATIONARY) && weight_valid;
      assign mac[r*BANK_NUM+c] = array_en && !array_clear &&
        $root.cv32e40x_verilator_top.systolic_array_i.a_valid_i[r][c] &&
        ((dataflow == OUTPUT_STATIONARY)
          ? $root.cv32e40x_verilator_top.systolic_array_i.b_valid_i[r][c] : weight_valid);
    end
  end

  integer fd = 0;
  integer cycle_fd = 0;
  string path;
  string cycle_path;
  logic [31:0] cycle_flags;
  int unsigned interval_cycles = 1000;
  longint unsigned cycle = 0, window_cycles = 0;
  longint unsigned dma_cycles = 0, controller_cycles = 0, acc_cycles = 0, array_cycles = 0;
  longint unsigned pe_cycles [0:CELLS-1];
  bit [MAX_DEPTH-1:0] written [0:2][0:BANK_NUM-1];
  int unsigned used [0:2][0:BANK_NUM*BINS-1];
  longint unsigned reads [0:2][0:BANK_NUM-1], writes [0:2][0:BANK_NUM-1];

  task automatic reset_window;
    window_cycles=0; dma_cycles=0; controller_cycles=0; acc_cycles=0; array_cycles=0;
    foreach (pe_cycles[p]) pe_cycles[p]=0;
    foreach (reads[s,b]) begin reads[s][b]=0; writes[s][b]=0; end
  endtask

  task automatic emit_sample;
    if (fd && window_cycles != 0) begin
      $fwrite(fd,"{\"type\":\"sample\",\"cycle\":%0d,\"span\":%0d,\"dma\":%0d,\"controller\":%0d,\"acc\":%0d,\"array\":%0d,\"state\":%0d,\"ws\":%0d,\"dma_now\":%0d,\"pe\":[",
        cycle,window_cycles,dma_cycles,controller_cycles,acc_cycles,array_cycles,controller_state,
        int'(dataflow==WEIGHT_STATIONARY),int'(dma_busy));
      foreach (pe_cycles[p]) $fwrite(fd,"%s%0d",p==0?"":",",pe_cycles[p]);
      $fwrite(fd,"],\"weight\":[");
      for (int p=0;p<CELLS;p++) $fwrite(fd,"%s%0d",p==0?"":",",int'(weights[p]));
      $fwrite(fd,"],\"spm\":[");
      for (int s=0;s<3;s++) begin
        $fwrite(fd,"%s{\"used\":[",s==0?"":",");
        for (int b=0;b<BANK_NUM*BINS;b++) $fwrite(fd,"%s%0d",b==0?"":",",used[s][b]);
        $fwrite(fd,"],\"read\":[");
        for (int b=0;b<BANK_NUM;b++) $fwrite(fd,"%s%0d",b==0?"":",",reads[s][b]);
        $fwrite(fd,"],\"write\":[");
        for (int b=0;b<BANK_NUM;b++) $fwrite(fd,"%s%0d",b==0?"":",",writes[s][b]);
        $fwrite(fd,"]}");
      end
      $fwrite(fd,"]}\n");
      $fflush(fd);
      reset_window();
    end
  endtask

  initial begin
    reset_window();
    foreach (written[s,b]) written[s][b]='0;
    foreach (used[s,b]) used[s][b]=0;
    if ($value$plusargs("npu_monitor=%s",path)) begin
      if ($value$plusargs("npu_monitor_interval=%d",interval_cycles)) begin end
      if (interval_cycles == 0) $fatal(1,"npu_monitor_interval must be positive");
      fd=$fopen(path,"w");
      if (!fd) $fatal(1,"Cannot open npu_monitor output: %s",path);
      $fwrite(fd,"{\"type\":\"meta\",\"version\":2,\"dim\":%0d,\"depth\":%0d,\"depths\":[%0d,%0d,%0d],\"bins\":%0d,\"rows_per_bin\":%0d,\"interval\":%0d,\"cycle_bytes\":16,\"word_bytes\":[%0d,%0d,%0d]}\n",
        BANK_NUM,BANK_DEPTH,BANK_DEPTH,B_DEPTH,BANK_DEPTH,BINS,ROWS_PER_BIN,interval_cycles,
        $bits($root.cv32e40x_verilator_top.a_spm_wdata[0])/8,
        $bits($root.cv32e40x_verilator_top.b_spm_wdata[0])/8,
        $bits($root.cv32e40x_verilator_top.c_spm_wdata[0])/8);
      $fflush(fd);
      if ($value$plusargs("npu_monitor_cycles=%s",cycle_path)) begin
        if (CELLS != 64) $fatal(1,"Binary cycle trace currently requires 8x8 PEs");
        cycle_fd=$fopen(cycle_path,"wb");
        if (!cycle_fd) $fatal(1,"Cannot open cycle trace: %s",cycle_path);
      end
    end
  end

  // Blocking assignments intentionally sample pre-edge DUT values, matching
  // the valid/en conditions used by PE and scratchpad sequential logic.
  always @(posedge clk) begin
    if (fd) begin
      if (!rst_n) begin
        cycle=0; reset_window();
        foreach (written[s,b]) written[s][b]='0;
        foreach (used[s,b]) used[s][b]=0;
      end else begin
        cycle++; window_cycles++;
        if (cycle_fd) begin
          cycle_flags={21'b0,controller_state,1'b0,cpu_wb_valid,cpu_retired,
                       (dataflow==WEIGHT_STATIONARY),(array_en && !array_clear),
                       acc_busy,controller_busy,dma_busy};
          // Four little-endian 32-bit words: MAC mask low/high, WB PC, flags.
          // %u writes the raw four bytes (unformatted two-state data).
          $fwrite(cycle_fd,"%u%u%u%u",mac[31:0],mac[63:32],cpu_pc,cycle_flags);
          if (window_cycles >= interval_cycles) $fflush(cycle_fd);
        end
        dma_cycles+=int'(dma_busy); controller_cycles+=int'(controller_busy);
        acc_cycles+=int'(acc_busy); array_cycles+=int'(array_en && !array_clear);
        if (array_en && !array_clear)
          foreach (pe_cycles[p]) pe_cycles[p]+=int'(mac[p]);
        foreach (reads[s,b]) begin
          reads[s][b]+=int'(ren[s][b]);
          writes[s][b]+=int'(wen[s][b]);
          if (wen[s][b] && !written[s][b][waddr[s][b]]) begin
            written[s][b][waddr[s][b]]=1;
            used[s][b*BINS+int'(waddr[s][b])/rows_per_bin(s)]++;
          end
        end
        if (window_cycles >= interval_cycles) emit_sample();
      end
    end
  end
  final begin
    if (fd) begin
      emit_sample();
      $fwrite(fd,"{\"type\":\"end\",\"cycle\":%0d}\n",cycle);
      $fclose(fd);
    end
    if (cycle_fd) $fclose(cycle_fd);
  end
endmodule

bind cv32e40x_verilator_top npu_live_monitor #(.B_DEPTH(B_SPM_DEPTH)) live_monitor_i (
  .clk(clk_i), .rst_n(rst_ni), .dma_busy(dma_scheduler_busy),
  .controller_busy(systolic_controller_busy), .acc_busy(acc_adapter_busy),
  .array_en(array_en), .array_clear(array_clear), .dataflow(array_dataflow),
  .controller_state(systolic_scheduler_i.state),
  .cpu_pc(debug_pc_o), .cpu_retired(debug_pc_valid_o),
  .cpu_wb_valid(core.ex_wb_pipe.instr_valid),
  .wen('{a_spm_wen,b_spm_wen,c_spm_wen}),
  .ren('{a_spm_ren,b_spm_ren,c_spm_ren}),
  .a_waddr(a_spm_waddr), .b_waddr(b_spm_waddr), .c_waddr(c_spm_waddr)
);
