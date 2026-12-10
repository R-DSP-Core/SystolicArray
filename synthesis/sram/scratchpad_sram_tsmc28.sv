// 真实TSMC28 1R1W SRAM实现：保留同步读一拍、输出保持、异步输出复位、同址写优先。
// A/C：每bank一颗256深度宏；B：每bank两颗2048x8宏，拼成4096深度。
// SRAM内容不复位；同址读写时关闭宏读，并寄存写数据旁路，避免未定义的宏碰撞语义。
module scratchpad_sram_tsmc28 import cv32e40x_pkg::*;
#(
    parameter int DATA_WIDTH=8,
    parameter int unsigned DEPTH_ROWS=BANK_DEPTH
)(
    input logic clk,rst_n,
    input logic [BANK_NUM-1:0] bank_wen,
    input logic [$clog2(DEPTH_ROWS)-1:0] row_waddr [0:BANK_NUM-1],
    input logic [DATA_WIDTH-1:0] wdata [0:BANK_NUM-1],
    input logic [BANK_NUM-1:0] bank_ren,
    input logic [$clog2(DEPTH_ROWS)-1:0] row_raddr [0:BANK_NUM-1],
    output logic [DATA_WIDTH-1:0] rdata [0:BANK_NUM-1]
);
    localparam int SEG_DEPTH=DEPTH_ROWS==4096 ? 2048 : 256;
    localparam int SEGMENTS=DEPTH_ROWS/SEG_DEPTH;
    localparam int SEG_BITS=SEGMENTS>1 ? $clog2(SEGMENTS) : 1;
    for(genvar bank=0;bank<BANK_NUM;bank++)begin : banks
        wire collision=bank_wen[bank] && row_waddr[bank]==row_raddr[bank];
        wire read_enable=bank_ren[bank] && !collision;
        wire [DATA_WIDTH-1:0] macro_q, segment_q[0:SEGMENTS-1];
        logic seen_read,forwarded;
        logic [DATA_WIDTH-1:0] forwarded_data;
        logic [SEG_BITS-1:0] read_segment;
        for(genvar segment=0;segment<SEGMENTS;segment++)begin : segments
            wire write_enable=bank_wen[bank] && (int'(row_waddr[bank])/SEG_DEPTH)==segment;
            wire selected_read=read_enable && (int'(row_raddr[bank])/SEG_DEPTH)==segment;
            if(DEPTH_ROWS==256 && DATA_WIDTH==8)begin : w8
                TS6N28HPCPSVTA256X8M4S mem(
                    .CLKW(clk),.CLKR(clk),.WEB(~write_enable),.REB(~selected_read),
                    .AA(8'(row_waddr[bank])),.AB(8'(row_raddr[bank])),.D(wdata[bank]),.Q(segment_q[segment]));
            end else if(DEPTH_ROWS==256 && DATA_WIDTH==32)begin : w32
                TS6N28HPCPSVTA256X32M4S mem(
                    .CLKW(clk),.CLKR(clk),.WEB(~write_enable),.REB(~selected_read),
                    .AA(8'(row_waddr[bank])),.AB(8'(row_raddr[bank])),.D(wdata[bank]),.Q(segment_q[segment]));
            end else if(DEPTH_ROWS==4096 && DATA_WIDTH==8)begin : b8
                TS6N28HPCPSVTA2048X8M8S mem(
                    .CLKW(clk),.CLKR(clk),.WEB(~write_enable),.REB(~selected_read),
                    .AA(11'(row_waddr[bank])),.AB(11'(row_raddr[bank])),.D(wdata[bank]),.Q(segment_q[segment]));
            end
        end
        if(SEGMENTS==1)assign macro_q=segment_q[0];
        else assign macro_q=segment_q[read_segment];
        always_ff @(posedge clk or negedge rst_n)begin
            if(!rst_n)begin
                seen_read<=1'b0;
                forwarded<=1'b0;
                forwarded_data<='0;
                read_segment<='0;
            end else if(bank_ren[bank])begin
                seen_read<=1'b1;
                forwarded<=collision;
                read_segment<=SEG_BITS'(int'(row_raddr[bank])/SEG_DEPTH);
                if(collision)forwarded_data<=wdata[bank];
            end
        end
        assign rdata[bank]=!seen_read ? '0 : forwarded ? forwarded_data : macro_q;
    end
    initial begin
        assert((DEPTH_ROWS==256 && (DATA_WIDTH==8 || DATA_WIDTH==32)) ||
               (DEPTH_ROWS==4096 && DATA_WIDTH==8))
            else $fatal(1,"Supported SRAM geometries: 256x8, 256x32, 4096x8");
    end
endmodule
