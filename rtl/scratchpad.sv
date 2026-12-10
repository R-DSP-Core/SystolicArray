// SPM模块，用于systolic array内的数据高速读写
// SPM应为双端口，一端接到DMA一端接到systolic array的端口
// 同时，SPM为伪双端口，也即一个读口一个写口。
// 在systolic array中，A/B/C三个矩阵的读写方向不同。A B矩阵从SPM读数据，因此A/B SPM被DMA写入，被systolic array读出。C矩阵作为结果矩阵恰好相反
module scratchpad import cv32e40x_pkg::*;
#(
    // bank参数
    parameter int DATA_WIDTH = 8,
    parameter int unsigned DEPTH_ROWS = BANK_DEPTH
 )
(
    input logic clk,
    input logic rst_n,

    // 写端口
    // bank0在最右边
    input logic [BANK_NUM - 1:0] bank_wen,
    input logic [$clog2(DEPTH_ROWS) - 1:0] row_waddr [0:BANK_NUM-1],
    input logic [DATA_WIDTH - 1:0] wdata [0:BANK_NUM-1],

    // 读端口
    input logic [BANK_NUM - 1:0] bank_ren,
    input logic [$clog2(DEPTH_ROWS)-1:0] row_raddr [0:BANK_NUM-1],
    output logic [DATA_WIDTH - 1:0] rdata [0:BANK_NUM-1]
);

    // banked SPM
    logic [DATA_WIDTH-1:0] mem [0:BANK_NUM-1][0:DEPTH_ROWS-1];

    // 写SPM
    always_ff @(posedge clk) begin
        for (int bank = 0; bank < BANK_NUM; bank++) begin
            if(bank_wen[bank])
                mem[bank][row_waddr[bank]] <= wdata[bank];
        end
    end

    // 读SPM
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            for (int bank = 0; bank < BANK_NUM; bank++) begin
                rdata[bank] <= '0;
            end
        end else begin
            for (int bank = 0; bank < BANK_NUM; bank++) begin
                if (bank_ren[bank]) begin
                    if (bank_wen[bank] && row_waddr[bank] == row_raddr[bank])
                        rdata[bank] <= wdata[bank];
                    else
                        rdata[bank] <= mem[bank][row_raddr[bank]];
                end
            end
        end
    end

endmodule
