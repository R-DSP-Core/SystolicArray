`timescale 1ns/1ps
// VCS：真实CPU、2D DMA、阵列与厂商SRAM模型的整机功能验证。
module sram_system_tb;
  logic clk_i;
  logic rst_ni;
  logic scan_cg_en_i;
  logic [31:0] boot_addr_i;
  logic [31:0] dm_exception_addr_i;
  logic [31:0] dm_halt_addr_i;
  logic [31:0] mhartid_i;
  logic [3:0] mimpid_patch_i;
  logic [31:0] mtvec_addr_i;
  logic instr_req_o;
  logic instr_gnt_i;
  logic instr_rvalid_i;
  logic [31:0] instr_addr_o;
  logic [1:0] instr_memtype_o;
  logic [2:0] instr_prot_o;
  logic instr_dbg_o;
  logic [31:0] instr_rdata_i;
  logic instr_err_i;
  logic data_req_o;
  logic data_gnt_i;
  logic data_rvalid_i;
  logic [31:0] data_addr_o;
  logic [3:0] data_be_o;
  logic data_we_o;
  logic [31:0] data_wdata_o;
  logic [1:0] data_memtype_o;
  logic [2:0] data_prot_o;
  logic data_dbg_o;
  logic [5:0] data_atop_o;
  logic [31:0] data_rdata_i;
  logic data_err_i;
  logic data_exokay_i;
  logic [7:0] dma_awid_o;
  logic [31:0] dma_awaddr_o;
  logic [2:0] dma_awsize_o;
  logic [7:0] dma_awlen_o;
  logic [1:0] dma_awburst_o;
  logic dma_awvalid_o;
  logic dma_awready_i;
  logic [63:0] dma_wdata_o;
  logic [7:0] dma_wstrb_o;
  logic dma_wlast_o;
  logic dma_wvalid_o;
  logic dma_wready_i;
  logic [7:0] dma_bid_i;
  logic [1:0] dma_bresp_i;
  logic dma_bvalid_i;
  logic dma_bready_o;
  logic [7:0] dma_arid_o;
  logic [31:0] dma_araddr_o;
  logic [2:0] dma_arsize_o;
  logic [7:0] dma_arlen_o;
  logic [1:0] dma_arburst_o;
  logic dma_arvalid_o;
  logic dma_arready_i;
  logic [7:0] dma_rid_i;
  logic [63:0] dma_rdata_i;
  logic [1:0] dma_rresp_i;
  logic dma_rlast_i;
  logic dma_rvalid_i;
  logic dma_rready_o;
  logic [63:0] mcycle_o;
  logic [63:0] time_i;
  logic [31:0] irq_i;
  logic wu_wfe_i;
  logic clic_irq_i;
  logic [4:0] clic_irq_id_i;
  logic [7:0] clic_irq_level_i;
  logic [1:0] clic_irq_priv_i;
  logic clic_irq_shv_i;
  logic fencei_flush_req_o;
  logic fencei_flush_ack_i;
  logic debug_req_i;
  logic debug_havereset_o;
  logic debug_running_o;
  logic debug_halted_o;
  logic debug_pc_valid_o;
  logic [31:0] debug_pc_o;
  logic fetch_enable_i;
  logic core_sleep_o;

  logic [31:0] memory[0:524287];
  typedef struct {logic[31:0] addr;int left;logic[7:0] id;} read_t;
  read_t reads[$];
  bit write_active=0,b_pending=0;
  logic[31:0] write_addr;
  logic[7:0] write_id;
  int write_left=0,cycle=0,limit=500000;
  string firmware,dump;
  cv32e40x_verilator_top dut(.*);
  always #2.5 clk_i=~clk_i;
  assign instr_gnt_i=instr_req_o;
  assign data_gnt_i=data_req_o;
  initial begin
    scan_cg_en_i='0;
    boot_addr_i='0;
    dm_exception_addr_i='0;
    dm_halt_addr_i='0;
    mhartid_i='0;
    mimpid_patch_i='0;
    mtvec_addr_i='0;
    data_exokay_i='0;
    time_i='0;
    irq_i='0;
    wu_wfe_i='0;
    clic_irq_i='0;
    clic_irq_id_i='0;
    clic_irq_level_i='0;
    clic_irq_priv_i='0;
    clic_irq_shv_i='0;
    debug_req_i='0;
    clk_i=0;rst_ni=0;fetch_enable_i=0;fencei_flush_ack_i=1;
    if(!$value$plusargs("firmware=%s",firmware))$fatal(1,"Need +firmware");
    if($value$plusargs("timeout_cycles=%d",limit))begin end
    for(int i=0;i<524288;i++)memory[i]=32'h13;
    $readmemh(firmware,memory);
    repeat(8)@(negedge clk_i);rst_ni=1;fetch_enable_i=1;
  end
  always @(posedge clk_i)begin
    if(!rst_ni)begin
      instr_rvalid_i<=0;instr_rdata_i<=0;instr_err_i<=0;
      data_rvalid_i<=0;data_rdata_i<=0;data_err_i<=0;
    end else begin
      cycle++;
      if(cycle>limit)$fatal(1,"CPU SRAM test timeout");
      instr_rvalid_i<=instr_req_o;
      instr_err_i<=instr_req_o&&instr_addr_o>=2097152;
      if(instr_req_o&&instr_addr_o<2097152)instr_rdata_i<=memory[instr_addr_o>>2];
      data_rvalid_i<=data_req_o;data_err_i<=0;
      if(data_req_o)begin
        if(data_addr_o<2097152)begin
          data_rdata_i<=memory[data_addr_o>>2];
          if(data_we_o)for(int b=0;b<4;b++)if(data_be_o[b])memory[data_addr_o>>2][b*8+:8]=data_wdata_o[b*8+:8];
        end else if(data_addr_o==32'h10000000&&data_we_o)$write("%c",data_wdata_o[7:0]);
        else if(data_addr_o==32'h10000004&&data_we_o)begin
          if(data_wdata_o!=1)$fatal(1,"Firmware failed code=%h",data_wdata_o);
          if($value$plusargs("memory_dump=%s",dump))begin
            int fd;fd=$fopen(dump,"wb");
            for(int i=0;i<524288;i++)$fwrite(fd,"%c%c%c%c",memory[i][7:0],memory[i][15:8],memory[i][23:16],memory[i][31:24]);
            $fclose(fd);
          end
          $display("VCS SRAM SYSTEM PASS cycles=%0d",cycle);$finish;
        end else data_err_i<=1;
      end
      if(dma_rvalid_i&&dma_rready_o)begin
        reads[0].left--;reads[0].addr+=8;
        if(reads[0].left==0)void'(reads.pop_front());
      end
      if(dma_arvalid_o&&dma_arready_i)begin
        read_t request;
        assert(dma_arsize_o==3&&dma_arburst_o==1)else $fatal(1,"AR protocol");
        request.addr=dma_araddr_o;request.left=int'(dma_arlen_o)+1;request.id=dma_arid_o;
        reads.push_back(request);
      end
      if(dma_awvalid_o&&dma_awready_i)begin
        assert(dma_awsize_o==3&&dma_awburst_o==1)else $fatal(1,"AW protocol");
        write_active=1;write_addr=dma_awaddr_o;write_left=int'(dma_awlen_o)+1;write_id=dma_awid_o;
      end
      if(dma_wvalid_o&&dma_wready_i)begin
        assert(write_active&&dma_wlast_o==(write_left==1))else $fatal(1,"W protocol");
        assert(write_addr<=2097144)else $fatal(1,"W range");
        for(int b=0;b<8;b++)if(dma_wstrb_o[b])memory[(write_addr+b)>>2][((write_addr+b)%4)*8+:8]=dma_wdata_o[b*8+:8];
        write_addr+=8;write_left--;
        if(write_left==0)begin write_active=0;b_pending=1;end
      end
      if(dma_bvalid_i&&dma_bready_o)b_pending=0;
    end
  end
  always @(negedge clk_i)begin
    dma_arready_i=rst_ni&&reads.size()<8;
    dma_rvalid_i=rst_ni&&reads.size()!=0;
    dma_rid_i=reads.size()!=0?reads[0].id:0;
    dma_rlast_i=reads.size()!=0&&reads[0].left==1;
    dma_rdata_i=reads.size()!=0?{memory[(reads[0].addr>>2)+1],memory[reads[0].addr>>2]}:0;
    dma_rresp_i=0;
    dma_awready_i=rst_ni&&!write_active&&!b_pending;
    dma_wready_i=rst_ni&&write_active;
    dma_bvalid_i=rst_ni&&b_pending;dma_bid_i=write_id;dma_bresp_i=0;
  end
endmodule
