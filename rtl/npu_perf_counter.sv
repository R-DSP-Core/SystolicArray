// Copyright (c) 2026
// Passive NPU performance monitor with an AXI4-Lite register bank.
module npu_perf_counter #(
    parameter int unsigned AXI_DATA_WIDTH = 32,
    parameter int unsigned DMA_DATA_WIDTH = 32,
    parameter int unsigned CNT_WIDTH = 64
) (
    input logic clk, input logic rst_n,
    axi4_lite_if.slave s_axi4_lite_if,
    input logic npu_controller_busy_i, input logic array_en_i,
    input logic npu_cmd_fire_i, input logic npu_rsp_fire_i,
    input logic npu_rsp_error_i, input logic dma_busy_i,
    input logic dma_arvalid_i, input logic dma_arready_i,
    input logic [2:0] dma_arsize_i,
    input logic dma_rvalid_i, input logic dma_rready_i,
    input logic dma_rlast_i, input logic [1:0] dma_rresp_i,
    input logic dma_awvalid_i, input logic dma_awready_i,
    input logic dma_wvalid_i, input logic dma_wready_i,
    input logic [DMA_DATA_WIDTH/8-1:0] dma_wstrb_i,
    input logic dma_wlast_i, input logic dma_bvalid_i,
    input logic dma_bready_i, input logic [1:0] dma_bresp_i,
    input logic spm_req_valid_i, input logic spm_req_ready_i,
    input logic spm_rsp_pending_i, input logic spm_rsp_valid_i,
    input logic spm_rsp_ready_i, input logic c_result_write_i
);
    localparam int unsigned NUM_COUNTERS = 19;
    localparam int unsigned STRB_WIDTH = DMA_DATA_WIDTH / 8;
    localparam logic [7:0] PERF_CTRL=8'h00, PERF_STATUS=8'h04;
    localparam logic [7:0] PERF_TASK_CYCLES=8'h08, PERF_CTRL_CYCLES=8'h10;
    localparam logic [7:0] PERF_ARRAY_CYCLES=8'h18, PERF_DMA_CYCLES=8'h20;
    localparam logic [7:0] PERF_RD_BYTES=8'h28, PERF_WR_BYTES=8'h30;
    localparam logic [7:0] PERF_AR_STALL=8'h38, PERF_R_WAIT=8'h40;
    localparam logic [7:0] PERF_R_BACKPRESS=8'h48, PERF_AW_STALL=8'h50;
    localparam logic [7:0] PERF_W_STALL=8'h58, PERF_B_WAIT=8'h60;
    localparam logic [7:0] PERF_B_BACKPRESS=8'h68, PERF_SPM_REQ_STALL=8'h70;
    localparam logic [7:0] PERF_SPM_RSP_WAIT=8'h78, PERF_COMMANDS=8'h80;
    localparam logic [7:0] PERF_RESPONSES=8'h88, PERF_RESULT_WRITES=8'h90;
    localparam logic [7:0] PERF_AXI_ERRORS=8'h98;

    typedef enum int unsigned {
        C_TASK_CYCLES, C_CTRL_CYCLES, C_ARRAY_CYCLES, C_DMA_CYCLES,
        C_RD_BYTES, C_WR_BYTES, C_AR_STALL, C_R_WAIT, C_R_BACKPRESS,
        C_AW_STALL, C_W_STALL, C_B_WAIT, C_B_BACKPRESS, C_SPM_REQ_STALL,
        C_SPM_RSP_WAIT, C_COMMANDS, C_RESPONSES, C_RESULT_WRITES, C_AXI_ERRORS
    } counter_index_e;
    logic [CNT_WIDTH-1:0] counter_q[0:NUM_COUNTERS-1];
    logic [CNT_WIDTH-1:0] snapshot_q[0:NUM_COUNTERS-1];
    logic [CNT_WIDTH-1:0] increment[0:NUM_COUNTERS-1];
    logic active_q, snapshot_valid_q, overflow_q;
    logic read_active_q, write_response_pending_q;
    logic aw_pending_q, w_pending_q;
    logic [31:0] awaddr_q, wdata_q;
    logic start_cmd, stop_cmd, snapshot_cmd, clear_cmd;
    logic ar_fire, r_fire, w_fire, b_fire;
    logic [CNT_WIDTH-1:0] read_beat_bytes, write_beat_bytes;
    integer read_counter_index;

    function automatic logic [CNT_WIDTH-1:0] sat_add(
        input logic [CNT_WIDTH-1:0] value, input logic [CNT_WIDTH-1:0] amount);
        logic [CNT_WIDTH:0] sum;
        sum = {1'b0,value}+{1'b0,amount};
        return sum[CNT_WIDTH] ? {CNT_WIDTH{1'b1}} : sum[CNT_WIDTH-1:0];
    endfunction
    function automatic logic add_overflows(
        input logic [CNT_WIDTH-1:0] value, input logic [CNT_WIDTH-1:0] amount);
        logic [CNT_WIDTH:0] sum;
        sum = {1'b0,value}+{1'b0,amount};
        return sum[CNT_WIDTH];
    endfunction
    function automatic logic [CNT_WIDTH-1:0] strb_count(input logic [STRB_WIDTH-1:0] strb);
        logic [CNT_WIDTH-1:0] count;
        count='0;
        for (int unsigned i=0;i<STRB_WIDTH;i++) count=count+CNT_WIDTH'(strb[i]);
        return count;
    endfunction

    assign ar_fire=dma_arvalid_i&&dma_arready_i;
    assign r_fire=dma_rvalid_i&&dma_rready_i;
    assign w_fire=dma_wvalid_i&&dma_wready_i;
    assign b_fire=dma_bvalid_i&&dma_bready_i;
    always_comb begin
        read_beat_bytes='0;
        if (dma_arsize_i <= 3'($clog2(DMA_DATA_WIDTH/8)))
            read_beat_bytes=CNT_WIDTH'(1)<<dma_arsize_i;
        write_beat_bytes=strb_count(dma_wstrb_i);
    end
    always_comb begin
        for(int unsigned i=0;i<NUM_COUNTERS;i++) increment[i]='0;
        increment[C_TASK_CYCLES]=CNT_WIDTH'(1);
        increment[C_CTRL_CYCLES]=CNT_WIDTH'(npu_controller_busy_i);
        increment[C_ARRAY_CYCLES]=CNT_WIDTH'(array_en_i);
        increment[C_DMA_CYCLES]=CNT_WIDTH'(dma_busy_i);
        increment[C_RD_BYTES]=r_fire?read_beat_bytes:'0;
        increment[C_WR_BYTES]=w_fire?write_beat_bytes:'0;
        increment[C_AR_STALL]=CNT_WIDTH'(dma_arvalid_i&&!dma_arready_i);
        increment[C_R_WAIT]=CNT_WIDTH'((read_active_q||ar_fire)&&dma_rready_i&&!dma_rvalid_i);
        increment[C_R_BACKPRESS]=CNT_WIDTH'(dma_rvalid_i&&!dma_rready_i);
        increment[C_AW_STALL]=CNT_WIDTH'(dma_awvalid_i&&!dma_awready_i);
        increment[C_W_STALL]=CNT_WIDTH'(dma_wvalid_i&&!dma_wready_i);
        increment[C_B_WAIT]=CNT_WIDTH'((write_response_pending_q||(w_fire&&dma_wlast_i))&&dma_bready_i&&!dma_bvalid_i);
        increment[C_B_BACKPRESS]=CNT_WIDTH'(dma_bvalid_i&&!dma_bready_i);
        increment[C_SPM_REQ_STALL]=CNT_WIDTH'(spm_req_valid_i&&!spm_req_ready_i);
        increment[C_SPM_RSP_WAIT]=CNT_WIDTH'(spm_rsp_pending_i&&spm_rsp_ready_i&&!spm_rsp_valid_i);
        increment[C_COMMANDS]=CNT_WIDTH'(npu_cmd_fire_i);
        increment[C_RESPONSES]=CNT_WIDTH'(npu_rsp_fire_i);
        increment[C_RESULT_WRITES]=CNT_WIDTH'(c_result_write_i);
        increment[C_AXI_ERRORS]=CNT_WIDTH'((r_fire&&dma_rresp_i[1])||(b_fire&&dma_bresp_i[1]));
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if(!rst_n) begin read_active_q<=0; write_response_pending_q<=0; end
        else begin
            if(ar_fire) read_active_q<=1;
            if(r_fire&&dma_rlast_i) read_active_q<=0;
            if(w_fire&&dma_wlast_i) write_response_pending_q<=1;
            if(b_fire) write_response_pending_q<=0;
        end
    end

    assign s_axi4_lite_if.awready=!aw_pending_q&&!s_axi4_lite_if.bvalid;
    assign s_axi4_lite_if.wready=!w_pending_q&&!s_axi4_lite_if.bvalid;
    assign start_cmd=aw_pending_q&&w_pending_q&&(awaddr_q[7:0]==PERF_CTRL)&&wdata_q[0];
    assign stop_cmd=aw_pending_q&&w_pending_q&&(awaddr_q[7:0]==PERF_CTRL)&&wdata_q[1];
    assign snapshot_cmd=aw_pending_q&&w_pending_q&&(awaddr_q[7:0]==PERF_CTRL)&&wdata_q[2];
    assign clear_cmd=aw_pending_q&&w_pending_q&&(awaddr_q[7:0]==PERF_CTRL)&&wdata_q[3];
    always_ff @(posedge clk or negedge rst_n) begin
        if(!rst_n) begin
            aw_pending_q<=0; w_pending_q<=0; awaddr_q<='0; wdata_q<='0;
            s_axi4_lite_if.bvalid<=0; s_axi4_lite_if.bresp<=2'b00;
        end else begin
            if(s_axi4_lite_if.awvalid&&s_axi4_lite_if.awready) begin aw_pending_q<=1; awaddr_q<=s_axi4_lite_if.awaddr; end
            if(s_axi4_lite_if.wvalid&&s_axi4_lite_if.wready) begin w_pending_q<=1; wdata_q<=s_axi4_lite_if.wdata; end
            if(s_axi4_lite_if.bvalid&&s_axi4_lite_if.bready) s_axi4_lite_if.bvalid<=0;
            if(aw_pending_q&&w_pending_q) begin
                aw_pending_q<=0; w_pending_q<=0; s_axi4_lite_if.bvalid<=1;
                s_axi4_lite_if.bresp<=(awaddr_q[7:0]==PERF_CTRL)?2'b00:2'b11;
            end
        end
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if(!rst_n) begin
            active_q<=0; snapshot_valid_q<=0; overflow_q<=0;
            for(int unsigned i=0;i<NUM_COUNTERS;i++) begin counter_q[i]<='0; snapshot_q[i]<='0; end
        end else if(clear_cmd) begin
            active_q<=0; snapshot_valid_q<=0; overflow_q<=0;
            for(int unsigned i=0;i<NUM_COUNTERS;i++) begin counter_q[i]<='0; snapshot_q[i]<='0; end
        end else if(start_cmd) begin
            active_q<=1; snapshot_valid_q<=0; overflow_q<=0;
            for(int unsigned i=0;i<NUM_COUNTERS;i++) counter_q[i]<='0;
        end else begin
            if(active_q) for(int unsigned i=0;i<NUM_COUNTERS;i++) begin
                counter_q[i]<=sat_add(counter_q[i],increment[i]);
                if(add_overflows(counter_q[i],increment[i])) overflow_q<=1;
            end
            if(stop_cmd||snapshot_cmd) begin
                for(int unsigned i=0;i<NUM_COUNTERS;i++) snapshot_q[i]<=counter_q[i];
                snapshot_valid_q<=1;
                if(stop_cmd) active_q<=0;
            end
        end
    end

    function automatic int signed decode_counter(input logic [7:0] addr);
        case(addr&8'hf8)
            PERF_TASK_CYCLES:return C_TASK_CYCLES; PERF_CTRL_CYCLES:return C_CTRL_CYCLES;
            PERF_ARRAY_CYCLES:return C_ARRAY_CYCLES; PERF_DMA_CYCLES:return C_DMA_CYCLES;
            PERF_RD_BYTES:return C_RD_BYTES; PERF_WR_BYTES:return C_WR_BYTES;
            PERF_AR_STALL:return C_AR_STALL; PERF_R_WAIT:return C_R_WAIT;
            PERF_R_BACKPRESS:return C_R_BACKPRESS; PERF_AW_STALL:return C_AW_STALL;
            PERF_W_STALL:return C_W_STALL; PERF_B_WAIT:return C_B_WAIT;
            PERF_B_BACKPRESS:return C_B_BACKPRESS; PERF_SPM_REQ_STALL:return C_SPM_REQ_STALL;
            PERF_SPM_RSP_WAIT:return C_SPM_RSP_WAIT; PERF_COMMANDS:return C_COMMANDS;
            PERF_RESPONSES:return C_RESPONSES; PERF_RESULT_WRITES:return C_RESULT_WRITES;
            PERF_AXI_ERRORS:return C_AXI_ERRORS;
            default:return -1;
        endcase
    endfunction
    assign s_axi4_lite_if.arready=!s_axi4_lite_if.rvalid;
    always_comb read_counter_index=decode_counter(s_axi4_lite_if.araddr[7:0]);
    always_ff @(posedge clk or negedge rst_n) begin
        if(!rst_n) begin s_axi4_lite_if.rvalid<=0; s_axi4_lite_if.rdata<='0; s_axi4_lite_if.rresp<=2'b00; end
        else begin
            if(s_axi4_lite_if.rvalid&&s_axi4_lite_if.rready) s_axi4_lite_if.rvalid<=0;
            if(s_axi4_lite_if.arvalid&&s_axi4_lite_if.arready) begin
                s_axi4_lite_if.rvalid<=1; s_axi4_lite_if.rdata<='0; s_axi4_lite_if.rresp<=2'b00;
                if(s_axi4_lite_if.araddr[7:0]==PERF_CTRL) s_axi4_lite_if.rdata<={{(AXI_DATA_WIDTH-1){1'b0}},active_q};
                else if(s_axi4_lite_if.araddr[7:0]==PERF_STATUS)
                    s_axi4_lite_if.rdata<={{(AXI_DATA_WIDTH-4){1'b0}},npu_rsp_error_i,overflow_q,snapshot_valid_q,active_q};
                else if(read_counter_index>=0) begin
                    if(s_axi4_lite_if.araddr[2]) s_axi4_lite_if.rdata<=snapshot_q[read_counter_index][63:32];
                    else s_axi4_lite_if.rdata<=snapshot_q[read_counter_index][31:0];
                end else s_axi4_lite_if.rresp<=2'b11;
            end
        end
    end
    initial begin
        assert(AXI_DATA_WIDTH==32) else $error("npu_perf_counter requires 32-bit AXI4-Lite");
        assert(CNT_WIDTH==64) else $error("npu_perf_counter MMIO map requires 64-bit counters");
    end
endmodule
