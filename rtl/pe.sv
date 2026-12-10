

module pe import cv32e40x_pkg::*;
#(
    parameter int unsigned INPUT_WIDTH = 8,
    parameter int unsigned ACC_WIDTH = 32
)
(
    input logic clk,
    input logic rst_n,

    // 使能、清空、有效位
    input logic en_i,
    input logic clear_i,
    input logic a_valid_i,
    input logic b_valid_i,
    input logic c_valid_i,
    // WS备用权重槽的移位使能；为0时保持，不影响当前槽的乘累加。
    input logic weight_shift_i,
    output logic weight_shift_o,

    output logic a_valid_o,
    output logic b_valid_o,
    output logic c_valid_o,


    // 乘数a，横向传播
    input logic signed [INPUT_WIDTH - 1:0] a_i,

    // 乘数b，传播宽度设置为32为。在OS下纵向传播，在WS时作为部分和传播
    input logic signed [ACC_WIDTH - 1:0] b_i,

    // OS下作为部分和传递通道，WS下作为权重装载通道
    input logic signed [ACC_WIDTH - 1:0] d_i,

    // 数据流模式：WS/OS
    input dataflow_e dataflow_i,

    // 寄存器切换信号
    input prop_mode_e prop_mode_i,

    output prop_mode_e prop_mode_o,

    // 无论何种模式，a_o = a_i，即原样输出
    output logic signed [INPUT_WIDTH - 1:0] a_o,

    output logic signed [ACC_WIDTH - 1:0] b_o,
    output logic signed [ACC_WIDTH - 1:0] c_o

);
    // 双缓冲寄存器：OS保存部分和，WS保存权重。
    logic signed [ACC_WIDTH - 1:0] c1,c2;
    logic c1_valid,c2_valid;

    always_ff @(posedge clk, negedge rst_n) begin
        if (rst_n == 1'b0) begin
            c1 <= '0;
            c2 <= '0;
            a_o <= '0;
            b_o <= '0;
            c_o <= '0;
            a_valid_o <= 1'b0;
            b_valid_o <= 1'b0;
            c_valid_o <= 1'b0;

            c1_valid <= 1'b0;
            c2_valid <= 1'b0;

            prop_mode_o <= PROPAGATE;
            weight_shift_o <= 1'b0;
        end
        else if (clear_i == 1'b1) begin
            c1 <= '0;
            c2 <= '0;
            a_o <= '0;
            b_o <= '0;
            c_o <= '0;
            a_valid_o <= 1'b0;
            b_valid_o <= 1'b0;
            c_valid_o <= 1'b0;

            c1_valid <= 1'b0;
            c2_valid <= 1'b0;
            prop_mode_o <= PROPAGATE;
            weight_shift_o <= 1'b0;

        end
        else if(en_i)begin
            a_o <= a_i;
            
            a_valid_o <= a_valid_i;
            prop_mode_o <= prop_mode_i;
            weight_shift_o <= weight_shift_i;
            // OS模式下，计算结果驻留在PE内部寄存器，权重（b）纵向传播
            if(dataflow_i == OUTPUT_STATIONARY) begin     
                // OS模式下，b、bvalid沿PE往下传
                b_o <= b_i; 
                b_valid_o <= b_valid_i;
                         
                if(prop_mode_i == PROPAGATE) begin
                    // PROPAGATE模式下，c1寄存器用来传播偏置，c2寄存器用来存放乘加结果
                    // 只有行列同时有效的情况下才能进行乘加运算
                    if(a_valid_i && b_valid_i) begin
                        c2 <= c2 + a_i * $signed(b_i[INPUT_WIDTH - 1:0]);
                        c2_valid <= 1'b1;
                    end

                    c1 <= d_i;
                    // 双缓冲式valid传播
                    c1_valid <= c_valid_i;

                    c_o <= c1;
                    c_valid_o <= c1_valid;
                end
                else if(prop_mode_i == COMPUTE) begin
                    // COMPUTE模式下，c2寄存器用来传播偏置，c1寄存器用来存放乘加结果
                    if(a_valid_i && b_valid_i) begin
                        c1 <= c1 + a_i * $signed(b_i[INPUT_WIDTH - 1:0]);
                        c1_valid <= 1'b1;
                    end
                    c2 <= d_i;
                    c2_valid <= c_valid_i;

                    c_o <= c2;
                    c_valid_o <= c2_valid;
                end
            end
            else if(dataflow_i == WEIGHT_STATIONARY) begin
                // WS模式下，权重通过di/co装入PE，部分和沿着bi/bo通道移动
                if(prop_mode_i == PROPAGATE) begin
                    // c2中的权重用于当前计算，c1接收下一任务的权重。
                    // WS模式下，不同的数据valid应当有不同的处理方式
                    // a_valid_i和c1/c2_valid表示用于乘积计算的乘数是否有效，若无效，则部分和b在此PE不做乘加运算，原样排出
                    // b_valid_i表示当前输入的部分和是否有效，若无效，则该PE只做a和c1/c2的乘法运算，并把乘法结果作为有效部分和排出
                    if(a_valid_i && c2_valid) begin
                        b_valid_o <= 1'b1;
                        if(b_valid_i)
                            b_o <= b_i + a_i * $signed(c2[INPUT_WIDTH-1:0]);
                        else
                            b_o <= a_i * $signed(c2[INPUT_WIDTH-1:0]);
                    end
                    else begin
                        b_o <= b_i;
                        b_valid_o <= b_valid_i;
                    end
                    if(weight_shift_i) begin
                        c1 <= d_i;
                        c1_valid <= c_valid_i;
                        c_o <= c1;
                        c_valid_o <= c1_valid;
                    end
                end
                else if(prop_mode_i == COMPUTE) begin
                    // c1中的权重用于当前计算，c2接收下一任务的权重。
                    if(a_valid_i && c1_valid) begin
                        b_valid_o <= 1'b1;
                        if(b_valid_i)
                            b_o <= b_i + a_i * $signed(c1[INPUT_WIDTH-1:0]);
                        else
                            b_o <= a_i * $signed(c1[INPUT_WIDTH-1:0]);
                    end
                    else begin
                        b_o <= b_i;
                        b_valid_o <= b_valid_i;
                    end
                    if(weight_shift_i) begin
                        c2 <= d_i;
                        c2_valid <= c_valid_i;
                        c_o <= c2;
                        c_valid_o <= c2_valid;
                    end
                end
            end
        end
    end 

endmodule
