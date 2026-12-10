typedef enum logic [2:0] {
    ACC_IDLE,
    // 累加写的读状态
    ACC_SUM_READ,
    // 累加写的写状态
    ACC_SUM_WRITE,
    // 覆盖写状态
    ACC_OVERWRITE,
    // 普通读状态
    ACC_READ
} acc_state_e;

module acc_adapter import cv32e40x_pkg::*;
#(
    parameter int DATA_WIDTH = 32,
    // One entry stores a complete banked request. Eight entries can hold
    // all result rows of the default tile while the RMW engine drains them.
    parameter int unsigned FIFO_DEPTH = 64
 )
(
    input logic clk,
    input logic rst_n,
    // DMA侧接口
    input logic acc_req_valid,
    output logic acc_req_ready,

    input logic [$clog2(BANK_DEPTH)-1:0] acc_req_addr[0:BANK_NUM-1],
    input logic acc_mode,
    input logic acc_req_we,
    input logic [BANK_NUM - 1:0] acc_wen,

    input logic [DATA_WIDTH - 1:0] acc_req_wdata [0:BANK_NUM-1],
    // Includes queued requests, the active memory operation and a held response.
    // req_ready only reports FIFO capacity; it is not a completion indication.
    output logic acc_busy_o,
    output logic acc_fifo_full,

    input logic acc_rsp_ready,
    input logic [BANK_NUM - 1:0] acc_ren,

    output logic [DATA_WIDTH - 1:0] acc_rsp_rdata [0:BANK_NUM-1],
    output logic acc_rsp_valid,

    // acc侧写接口
    output logic [BANK_NUM - 1:0] wen,
    output logic [$clog2(BANK_DEPTH)-1:0] waddr [0:BANK_NUM-1],
    output logic [DATA_WIDTH - 1:0] wdata [0:BANK_NUM-1],

    // acc侧读接口
    output logic [BANK_NUM - 1:0] ren,
    output logic [$clog2(BANK_DEPTH)-1:0] raddr [0:BANK_NUM-1],
    input logic [DATA_WIDTH - 1:0] rdata [0:BANK_NUM-1]
);
    localparam int unsigned ROW_ADDR_WIDTH = $clog2(BANK_DEPTH);
    localparam int unsigned PTR_WIDTH = (FIFO_DEPTH > 1) ? $clog2(FIFO_DEPTH) : 1;
    localparam int unsigned COUNT_WIDTH = $clog2(FIFO_DEPTH + 1);

    typedef struct packed {
        logic we;
        logic mode;
        logic [BANK_NUM-1:0] write_mask;
        logic [BANK_NUM-1:0] read_mask;
        logic [BANK_NUM-1:0][ROW_ADDR_WIDTH-1:0] addr;
        logic [BANK_NUM-1:0][DATA_WIDTH-1:0] data;
    } request_t;

    request_t request_fifo [0:FIFO_DEPTH-1];
    request_t incoming_request, head_request;
    logic [PTR_WIDTH-1:0] write_ptr, read_ptr;
    logic [COUNT_WIDTH-1:0] fifo_count;
    logic enqueue, dequeue;
    acc_state_e state, next_state;

    // TODO:地址长度需确认
    logic [$clog2(BANK_DEPTH)-1:0] addr_reg[0:BANK_NUM-1];
    logic [DATA_WIDTH - 1:0] wdata_reg [0:BANK_NUM-1];

    logic [BANK_NUM - 1:0] wen_reg;
    logic acc_mode_reg;
    // A write may finish before its completion response is accepted. Keep
    // the response asserted without writing the same request again.
    logic write_issued;
    logic [DATA_WIDTH-1:0] rsp_rdata_reg [0:BANK_NUM-1];

    function automatic logic [PTR_WIDTH-1:0] next_ptr(
        input logic [PTR_WIDTH-1:0] ptr
    );
        if (ptr == PTR_WIDTH'(FIFO_DEPTH-1))
            return '0;
        return ptr + PTR_WIDTH'(1);
    endfunction

    always_comb begin
        incoming_request = '0;
        incoming_request.we = acc_req_we;
        incoming_request.mode = acc_mode;
        incoming_request.write_mask = acc_wen;
        incoming_request.read_mask = acc_ren;
        for (int bank = 0; bank < BANK_NUM; bank++) begin
            incoming_request.addr[bank] = acc_req_addr[bank];
            incoming_request.data[bank] = acc_req_wdata[bank];
        end
    end

    assign head_request = request_fifo[read_ptr];
    assign dequeue = rst_n && (state == ACC_IDLE) && (fifo_count != '0);
    // A full FIFO can accept a replacement on the same edge its head is popped.
    assign acc_req_ready = rst_n &&
        ((fifo_count < COUNT_WIDTH'(FIFO_DEPTH)) || dequeue);
    assign enqueue = acc_req_valid && acc_req_ready;
    assign acc_busy_o = (fifo_count != '0) || (state != ACC_IDLE);
    assign acc_fifo_full = (fifo_count == COUNT_WIDTH'(FIFO_DEPTH));

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            write_ptr <= '0;
            read_ptr <= '0;
            fifo_count <= '0;
        end else begin
            if (enqueue) begin
                request_fifo[write_ptr] <= incoming_request;
                write_ptr <= next_ptr(write_ptr);
            end
            if (dequeue)
                read_ptr <= next_ptr(read_ptr);
            case ({enqueue, dequeue})
                2'b10: fifo_count <= fifo_count + COUNT_WIDTH'(1);
                2'b01: fifo_count <= fifo_count - COUNT_WIDTH'(1);
                default: ;
            endcase
        end
    end

    initial begin
        assert (FIFO_DEPTH > 0) else $fatal(1, "ACC FIFO_DEPTH must be positive");
    end
    
    always_ff @(posedge clk, negedge rst_n) begin
        if(rst_n == 1'b0) begin
            state <= ACC_IDLE;
        end
        else begin
            state <= next_state;
        end
    end

    always_comb begin
        next_state = state;
        unique case(state)
            ACC_IDLE: begin
                if(dequeue) begin
                    if(head_request.we) begin
                        // 累加写模式，读出-累加-写回
                        if(head_request.mode == 1'b1) begin
                            next_state = ACC_SUM_READ;
                        end
                        else begin
                            next_state = ACC_OVERWRITE;
                        end
                    end
                    else begin
                        next_state = ACC_READ;
                    end
                end
            end
            ACC_SUM_READ:begin
                // 如果是累加写模式，下一个状态为写状态
                next_state = ACC_SUM_WRITE;
            end
            ACC_SUM_WRITE, ACC_OVERWRITE, ACC_READ: begin
                if (acc_rsp_ready)
                    next_state = ACC_IDLE;
            end
        endcase
    end

    // 输出信号
    always_comb begin
        acc_rsp_valid = 1'b0;
        acc_rsp_rdata = rsp_rdata_reg;
        wen = '0;
        ren = '0;
        waddr = '{default: '0};
        wdata = '{default: '0};
        raddr = '{default: '0};

        unique case(state)
            ACC_IDLE:begin
                if(dequeue) begin
                    if(head_request.we) begin
                        // 累加和模式，读出-累加-写回
                        if(head_request.mode == 1'b1) begin
                            ren = head_request.write_mask;
                            for(int bank = 0; bank < BANK_NUM; bank++)
                                raddr[bank] = head_request.addr[bank];
                        end
                        else begin
                        end
                    end
                    else begin
                        // 普通读模式，直接透传SPM读口信号
                        ren = head_request.read_mask;
                        for (int bank = 0; bank < BANK_NUM; bank++)
                            raddr[bank] = head_request.addr[bank];
                    end
                end
            end
            ACC_SUM_READ:begin

            end
            ACC_SUM_WRITE:begin
                wen = write_issued ? '0 : wen_reg;
                acc_rsp_valid = 1'b1;
                for(int bank = 0; bank < BANK_NUM; bank++) begin
                    waddr[bank] = addr_reg[bank];
                    wdata[bank] = wdata_reg[bank];
                end
            end
            ACC_OVERWRITE:begin
                // 覆盖写和累加写，在写SPM的步骤上是相同的
                wen = write_issued ? '0 : wen_reg;
                acc_rsp_valid = 1'b1;
                for(int bank = 0; bank < BANK_NUM; bank++) begin
                    waddr[bank] = addr_reg[bank];
                    wdata[bank] = wdata_reg[bank];
                end 
            end
            ACC_READ:begin
                // The synchronous SPM read was launched on the dequeue edge.
                // No new read is issued while this response is held.
                acc_rsp_valid = 1'b1;
                acc_rsp_rdata = rdata;
            end
        endcase
    end

    always_ff @(posedge clk, negedge rst_n) begin
        if(rst_n == 1'b0) begin
            addr_reg <= '{default: '0};
            wdata_reg <= '{default: '0};
            wen_reg <= '0;
            acc_mode_reg <= 1'b0;
            rsp_rdata_reg <= '{default: '0};
            write_issued <= 1'b0;
        end 
        else begin
            unique case(state)
                ACC_IDLE:begin
                    if(dequeue) begin
                        write_issued <= 1'b0;
                        if(head_request.we) begin
                            // 无论是覆盖写还是累加写，都需要将请求数据寄存起来
                            // 数据寄存
                            for (int bank = 0; bank < BANK_NUM; bank++)
                                addr_reg[bank] <= head_request.addr[bank];
                            wen_reg <= head_request.write_mask;
                            // ren_reg <= acc_ren;
                            acc_mode_reg <= head_request.mode;

                            for(int bank = 0; bank < BANK_NUM; bank++)
                                wdata_reg[bank] <= head_request.data[bank];

                        end
                        else begin
                        end
                    end
                end
                ACC_SUM_READ:begin
                    // 覆盖写模式
                    // 读出并累加
                    if(acc_mode_reg == 1'b1) begin
                        for(int bank = 0; bank < BANK_NUM; bank++)
                            wdata_reg[bank] <= wdata_reg[bank] + rdata[bank];
                    end
                end
                ACC_SUM_WRITE, ACC_OVERWRITE:begin
                    write_issued <= 1'b1;
                end
                ACC_READ:begin
                    for(int bank = 0; bank < BANK_NUM; bank++)
                        rsp_rdata_reg[bank] <= rdata[bank];
                end
                default:begin
                end
            endcase
        end
    end
endmodule
