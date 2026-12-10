// DMA与同步读SPM之间的适配器；默认兼容32位，64位时每拍访问更多bank。
module spm_adapter import cv32e40x_pkg::*;
#(
    parameter int DATA_WIDTH = 8,
    parameter int unsigned DEPTH_ROWS = BANK_DEPTH,
    parameter int unsigned DMA_DATA_WIDTH = 32
)(
    input logic clk,
    input logic rst_n,
    input logic spm_req_valid,
    input logic [31:0] spm_req_addr,
    input logic [2:0] spm_row_shift,
    input logic spm_req_we,
    input logic [DMA_DATA_WIDTH-1:0] spm_req_wdata,
    output logic spm_req_ready,
    input logic spm_rsp_ready,
    output logic [DMA_DATA_WIDTH-1:0] spm_rsp_rdata,
    output logic spm_rsp_valid,
    output logic [BANK_NUM-1:0] bank_wen,
    output logic [$clog2(DEPTH_ROWS)-1:0] row_waddr [0:BANK_NUM-1],
    output logic [DATA_WIDTH-1:0] wdata [0:BANK_NUM-1],
    output logic [BANK_NUM-1:0] bank_ren,
    output logic [$clog2(DEPTH_ROWS)-1:0] bank_raddr [0:BANK_NUM-1],
    input logic [DATA_WIDTH-1:0] rdata [0:BANK_NUM-1]
);
    localparam int BANK_BITS=$clog2(BANK_NUM);
    localparam int ELEMENT_BYTE_BITS=$clog2(DATA_WIDTH/8);
    localparam int LANES=DMA_DATA_WIDTH/DATA_WIDTH;
    logic [BANK_BITS-1:0] bank_base, read_bank_base;
    logic response_held;
    logic [DMA_DATA_WIDTH-1:0] held_data;

    // 旋转只改变同一SPM行内的bank，越过最后一个bank时回到bank0。
    // 默认32位模式维持旧版读不旋转的约定；新64位路径支持旋转读回。
    assign bank_base=BANK_BITS'(spm_req_addr >> ELEMENT_BYTE_BITS) +
        ((spm_req_we || DMA_DATA_WIDTH==64) ? spm_row_shift : 3'd0);
    assign spm_req_ready=!spm_rsp_valid || spm_rsp_ready;
    always_comb begin
        bank_wen='0;
        bank_ren='0;
        for(int b=0;b<BANK_NUM;b++)begin
            row_waddr[b]=$clog2(DEPTH_ROWS)'(spm_req_addr >> (BANK_BITS+ELEMENT_BYTE_BITS));
            bank_raddr[b]=row_waddr[b];
            wdata[b]='0;
        end
        if(spm_req_valid && spm_req_ready)begin
            for(int lane=0;lane<LANES;lane++)begin
                if(spm_req_we)begin
                    bank_wen[(int'(bank_base)+lane)%BANK_NUM]=1'b1;
                    wdata[(int'(bank_base)+lane)%BANK_NUM]=spm_req_wdata[lane*DATA_WIDTH+:DATA_WIDTH];
                end else bank_ren[(int'(bank_base)+lane)%BANK_NUM]=1'b1;
            end
        end
        spm_rsp_rdata='0;
        if(spm_rsp_valid)begin
            for(int lane=0;lane<LANES;lane++)
                spm_rsp_rdata[lane*DATA_WIDTH+:DATA_WIDTH]=rdata[(int'(read_bank_base)+lane)%BANK_NUM];
            if(response_held)spm_rsp_rdata=held_data;
        end
    end
    always_ff @(posedge clk or negedge rst_n)begin
        if(!rst_n)begin
            spm_rsp_valid<=1'b0;
            read_bank_base<='0;
            response_held<=1'b0;
            held_data<='0;
        end else begin
            if(spm_rsp_valid && !spm_rsp_ready && !response_held)begin
                held_data<=spm_rsp_rdata;
                response_held<=1'b1;
            end
            if(spm_rsp_valid && spm_rsp_ready)begin
                spm_rsp_valid<=1'b0;
                response_held<=1'b0;
            end
            if(spm_req_valid && spm_req_ready && !spm_req_we)begin
                spm_rsp_valid<=1'b1;
                read_bank_base<=bank_base;
                response_held<=1'b0;
            end
        end
    end
    initial begin
        assert((DATA_WIDTH==8 || DATA_WIDTH==32) &&
               (DMA_DATA_WIDTH==32 || DMA_DATA_WIDTH==64) && LANES<=BANK_NUM)
            else $fatal(1,"Unsupported DMA/SPM widths");
    end
endmodule
