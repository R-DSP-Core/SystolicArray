module auto_tiler import cv32e40x_pkg::*;
// #(
//     // FIFO深度
//     parameter int unsigned DEPTH = 16,

//     parameter int unsigned ARRAY_DIM       = BANK_NUM,
//     parameter int unsigned INPUT_WIDTH     = 8,
//     parameter int unsigned ACC_WIDTH       = 32,

//     // 最后一组输入送入阵列以后继续推进多少周期。
//     // 这是基础版本的保守占位值；最终应由valid流水线/Result Writer给出
//     // 真正的计算完成条件，而不是只依靠固定周期。
//     parameter int unsigned DRAIN_CYCLES    = 2 * ARRAY_DIM
// )
(
    input  logic clk,
    input  logic rst_n,

    input compute_task_t task

);

endmodule