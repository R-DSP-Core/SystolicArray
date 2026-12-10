// 64位2D DMA：主存带行跨度，SPM紧密存放；所有地址和长度均以字节计。
module dma import cv32e40x_pkg::*;
#(
    parameter int unsigned DEPTH = 64,
    parameter int unsigned MAX_BEATS_PER_BURST = 16,
    parameter int unsigned MAX_READ_OUTSTANDING = 8
)(
    input  logic clk,
    input  logic rst_n,
    input  dma_task_t dma_regs,
    input  logic dma_task_valid,
    output logic dma_task_ready,
    output logic [1:0] status,
    axi4_full_if.master m_axi4_full_if,
    output logic spm_req_valid,
    output logic [31:0] spm_req_addr,
    output logic [2:0] spm_row_shift,
    output logic spm_req_we,
    output logic [63:0] spm_req_wdata,
    input  logic spm_req_ready,
    output logic spm_rsp_ready,
    input  logic [63:0] spm_rsp_rdata,
    input  logic spm_rsp_valid
);
    localparam logic [1:0] DMA_STATUS_IDLE = 2'd0, DMA_STATUS_BUSY = 2'd1,
                           DMA_STATUS_DONE = 2'd2, DMA_STATUS_ERROR = 2'd3;
    localparam int COUNT_WIDTH = $clog2(DEPTH + 1);
    localparam int SLOT_WIDTH = $clog2(MAX_READ_OUTSTANDING + 1);
    typedef enum logic [1:0] {TASK_IDLE, TASK_RUN, TASK_ABORT, TASK_FLUSH} task_state_t;
    task_state_t task_state;
    mem_access_state_t mem_state, next_mem_state;
    spm_access_state_t spm_state, next_spm_state;
    logic [1:0] terminal_status;
    logic [31:0] current_mem_addr, mem_row_addr, mem_row_bytes_left, mem_rows_left;
    logic [19:0] current_spm_addr;
    logic [31:0] spm_row_bytes_left, spm_rows_left;
    logic [31:0] row_bytes, mem_stride;
    logic transposed;
    logic [2:0] spm_row_index;
    logic [8:0] burst_beats, write_beats_left;
    logic [63:0] data_out;
    logic fifo_empty, fifo_full, enq_fire, deq_fire;
    logic [COUNT_WIDTH-1:0] fifo_usage, reserved_read_beats;
    // read_slots包含已提交的burst和正在保持ARVALID的一个burst。
    // 这样AR被阻塞时，也不会超过8个请求或重复使用其预留容量。
    logic [SLOT_WIDTH-1:0] read_slots;
    logic read_ar_valid;
    logic [31:0] read_ar_addr;
    logic [7:0] read_ar_len;
    logic launch_task, invalid_task, empty_task;
    logic read_error, write_error, abort_task, issue_read, spm_req_held;
    logic [31:0] burst_bytes;

    // 每个burst不跨矩阵行、4KB边界或配置上限。
    // 限制到FIFO深度，使读通道能够在发请求前预留整个burst的容量。
    function automatic logic [8:0] get_burst_beats(
        input logic [11:0] page_offset,
        input logic [31:0] remaining
    );
        logic [31:0] count;
        count = remaining >> 3;
        if (count > MAX_BEATS_PER_BURST) count = MAX_BEATS_PER_BURST;
        if (count > DEPTH) count = DEPTH;
        if (count > ((32'd4096 - {20'b0, page_offset}) >> 3))
            count = (32'd4096 - {20'b0, page_offset}) >> 3;
        return 9'(count);
    endfunction

    assign dma_task_ready = rst_n && task_state == TASK_IDLE;
    // row_bytes=每行字节数，rows=行数，stride=主存侧相邻两行起始地址之差。
    // 空矩形不访问总线；非空任务仅支持8字节对齐的完整数据拍。
    assign empty_task = dma_regs.row_bytes == 0 || dma_regs.rows == 0;
    assign invalid_task = |dma_regs.mem_addr[2:0] || |dma_regs.spm_addr[2:0] ||
                          |dma_regs.row_bytes[2:0] || |dma_regs.stride[2:0];
    assign launch_task = dma_task_valid && dma_task_ready && !empty_task && !invalid_task;
    assign status = task_state == TASK_IDLE ? terminal_status : DMA_STATUS_BUSY;
    assign burst_beats = get_burst_beats(current_mem_addr[11:0], mem_row_bytes_left);
    assign burst_bytes = {20'b0, burst_beats, 3'b0};
    assign read_error = mem_state == READ_MEM_DATA &&
                        m_axi4_full_if.rvalid && m_axi4_full_if.rready &&
                        m_axi4_full_if.rresp != 2'b00;
    assign write_error = mem_state == WRITE_MEM_RESP &&
                         m_axi4_full_if.bvalid && m_axi4_full_if.bready &&
                         m_axi4_full_if.bresp != 2'b00;
    assign abort_task = task_state == TASK_ABORT || read_error || write_error;

    // AR寄存器可在握手当拍装入下一请求，实现连续地址发射。
    // 同一个ID保证响应按发射顺序返回，不需要重排缓冲。
    assign issue_read = mem_state == READ_MEM_DATA && !abort_task && mem_rows_left != 0 &&
                        (!read_ar_valid || m_axi4_full_if.arready) &&
                        32'(read_slots) < MAX_READ_OUTSTANDING &&
                        32'(fifo_usage) + 32'(reserved_read_beats) + 32'(burst_beats) <= DEPTH;
    assign enq_fire = !abort_task &&
        ((mem_state == READ_MEM_DATA && m_axi4_full_if.rvalid && m_axi4_full_if.rready) ||
         (spm_state == READ_SPM_WAIT && spm_rsp_valid && spm_rsp_ready));
    assign deq_fire = (m_axi4_full_if.wvalid && m_axi4_full_if.wready) ||
                      (spm_req_valid && spm_req_ready && spm_req_we) ||
                      (task_state == TASK_FLUSH && !fifo_empty);
    sync_fifo #(.DATA_WIDTH(64), .DEPTH(DEPTH)) task_fifo_i (
        .clk, .rst_n, .push_i(enq_fire),
        .data_i(spm_state == READ_SPM_WAIT ? spm_rsp_rdata : m_axi4_full_if.rdata),
        .pop_i(deq_fire),
        .data_o(data_out), .empty_o(fifo_empty), .full_o(fifo_full), .usage_o(fifo_usage)
    );

    // 失败后先排空全部在途读事务和SPM请求，再清FIFO；终态保持到下一任务。
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            task_state <= TASK_IDLE;
            terminal_status <= DMA_STATUS_IDLE;
        end else begin
            case (task_state)
                TASK_IDLE: if (dma_task_valid && dma_task_ready) begin
                    if (empty_task) terminal_status <= DMA_STATUS_DONE;
                    else if (invalid_task) terminal_status <= DMA_STATUS_ERROR;
                    else task_state <= TASK_RUN;
                end
                TASK_RUN: begin
                    if (read_error || write_error) task_state <= TASK_ABORT;
                    else if (mem_state == MEM_IDLE && spm_state == SPM_IDLE && fifo_empty) begin
                        task_state <= TASK_IDLE;
                        terminal_status <= DMA_STATUS_DONE;
                    end
                end
                TASK_ABORT: if (mem_state == MEM_IDLE && spm_state == SPM_IDLE)
                    task_state <= TASK_FLUSH;
                TASK_FLUSH: if (fifo_empty) begin
                    task_state <= TASK_IDLE;
                    terminal_status <= DMA_STATUS_ERROR;
                end
                default: task_state <= TASK_IDLE;
            endcase
        end
    end

    // 读侧地址与数据独立推进。错误后仍保持已拉高的ARVALID，收完其响应。
    // 写侧仍是单burst在途：AW -> W -> B，下一burst可以属于下一矩阵行。
    always_comb begin
        next_mem_state = mem_state;
        case (mem_state)
            MEM_IDLE: if (launch_task)
                next_mem_state = dma_regs.dir ? WRITE_MEM_ADDR : READ_MEM_DATA;
            READ_MEM_DATA: begin
                if (read_error) next_mem_state = READ_MEM_FAIL;
                else if (mem_rows_left == 0 && read_slots == 0) next_mem_state = MEM_IDLE;
            end
            READ_MEM_FAIL: if (read_slots == 0) next_mem_state = MEM_IDLE;
            WRITE_MEM_ADDR: if (m_axi4_full_if.awvalid && m_axi4_full_if.awready)
                next_mem_state = WRITE_MEM_DATA;
            WRITE_MEM_DATA: if (m_axi4_full_if.wvalid && m_axi4_full_if.wready && m_axi4_full_if.wlast)
                next_mem_state = WRITE_MEM_RESP;
            WRITE_MEM_RESP: if (m_axi4_full_if.bvalid && m_axi4_full_if.bready)
                next_mem_state = write_error || mem_rows_left == 0 ? MEM_IDLE : WRITE_MEM_ADDR;
            default: next_mem_state = MEM_IDLE;
        endcase
    end

    always_comb begin
        m_axi4_full_if.arid = '0;
        m_axi4_full_if.araddr = read_ar_addr;
        m_axi4_full_if.arlen = read_ar_len;
        m_axi4_full_if.arsize = 3'd3;
        m_axi4_full_if.arburst = 2'b01;
        m_axi4_full_if.arvalid = read_ar_valid;
        m_axi4_full_if.rready = read_slots != 0 &&
            (mem_state == READ_MEM_FAIL || (mem_state == READ_MEM_DATA && !fifo_full));
        m_axi4_full_if.awid = '0;
        m_axi4_full_if.awaddr = current_mem_addr;
        m_axi4_full_if.awlen = 8'(burst_beats - 9'd1);
        m_axi4_full_if.awsize = 3'd3;
        m_axi4_full_if.awburst = 2'b01;
        m_axi4_full_if.awvalid = mem_state == WRITE_MEM_ADDR;
        m_axi4_full_if.wdata = data_out;
        m_axi4_full_if.wstrb = 8'hFF;
        m_axi4_full_if.wlast = write_beats_left == 1;
        m_axi4_full_if.wvalid = mem_state == WRITE_MEM_DATA && !fifo_empty;
        m_axi4_full_if.bready = mem_state == WRITE_MEM_RESP;
    end

    // SPM最多一个读请求在途；错误时只完成已承诺的握手，不再发起新请求。
    always_comb begin
        next_spm_state = spm_state;
        case (spm_state)
            SPM_IDLE: if (launch_task)
                next_spm_state = dma_regs.dir ? READ_SPM_REQ : WRITE_SPM_ACTIVE;
            WRITE_SPM_ACTIVE: begin
                if (abort_task && !spm_req_held) next_spm_state = SPM_IDLE;
                else if (spm_req_valid && spm_req_ready && (abort_task || (spm_rows_left == 1 && spm_row_bytes_left == 8)))
                    next_spm_state = SPM_IDLE;
            end
            READ_SPM_REQ: begin
                if (spm_req_valid && spm_req_ready) next_spm_state = READ_SPM_WAIT;
                else if (abort_task && !spm_req_held) next_spm_state = SPM_IDLE;
            end
            READ_SPM_WAIT: if (spm_rsp_valid && spm_rsp_ready)
                next_spm_state = abort_task || spm_rows_left == 0 ? SPM_IDLE : READ_SPM_REQ;
            default: next_spm_state = SPM_IDLE;
        endcase
    end

    always_comb begin
        spm_req_valid = 1'b0;
        spm_req_addr = {12'b0, current_spm_addr};
        spm_row_shift = transposed ? spm_row_index : 3'd0;
        spm_req_we = spm_state == WRITE_SPM_ACTIVE;
        spm_req_wdata = spm_req_we ? data_out : '0;
        spm_rsp_ready = spm_state == READ_SPM_WAIT && (abort_task || !fifo_full);
        case (spm_state)
            WRITE_SPM_ACTIVE: spm_req_valid = !fifo_empty && spm_rows_left != 0 &&
                                               (!abort_task || spm_req_held);
            READ_SPM_REQ: spm_req_valid = !fifo_full && spm_rows_left != 0 &&
                                          (!abort_task || spm_req_held);
            default: ;
        endcase
    end

    // 在AR进入保持寄存器时预留全部返回拍数；R握手才释放预留。
    // 错误路径也必须收完数据，不能提前释放请求槽或撤销阻塞的ARVALID。
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            read_ar_valid <= 1'b0;
            read_ar_addr <= '0;
            read_ar_len <= '0;
            read_slots <= '0;
            reserved_read_beats <= '0;
        end else begin
            if (m_axi4_full_if.arvalid && m_axi4_full_if.arready) read_ar_valid <= 1'b0;
            if (issue_read) begin
                read_ar_valid <= 1'b1;
                read_ar_addr <= current_mem_addr;
                read_ar_len <= 8'(burst_beats - 9'd1);
            end
            case ({issue_read, m_axi4_full_if.rvalid && m_axi4_full_if.rready && m_axi4_full_if.rlast})
                2'b10: read_slots <= read_slots + SLOT_WIDTH'(1);
                2'b01: read_slots <= read_slots - SLOT_WIDTH'(1);
                default: ;
            endcase
            if (issue_read || (m_axi4_full_if.rvalid && m_axi4_full_if.rready))
                reserved_read_beats <= reserved_read_beats +
                    (issue_read ? COUNT_WIDTH'(burst_beats) : COUNT_WIDTH'(0)) -
                    COUNT_WIDTH'(m_axi4_full_if.rvalid && m_axi4_full_if.rready);
        end
    end

    // 主存行地址按stride增长；SPM地址始终连续增长，不需要计算row_bytes*rows；SPM地址只保留低20位。
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            mem_state <= MEM_IDLE;
            spm_state <= SPM_IDLE;
            current_mem_addr <= '0;
            mem_row_addr <= '0;
            mem_row_bytes_left <= '0;
            mem_rows_left <= '0;
            current_spm_addr <= '0;
            spm_row_bytes_left <= '0;
            spm_rows_left <= '0;
            row_bytes <= '0;
            mem_stride <= '0;
            transposed <= 1'b0;
            spm_row_index <= '0;
            write_beats_left <= '0;
            spm_req_held <= 1'b0;
        end else begin
            mem_state <= next_mem_state;
            spm_state <= next_spm_state;
            spm_req_held <= spm_req_valid && !spm_req_ready;
            if (launch_task) begin
                current_mem_addr <= dma_regs.mem_addr;
                mem_row_addr <= dma_regs.mem_addr;
                current_spm_addr <= dma_regs.spm_addr;
                row_bytes <= {16'b0, dma_regs.row_bytes};
                mem_stride <= dma_regs.stride;
                mem_row_bytes_left <= {16'b0, dma_regs.row_bytes};
                spm_row_bytes_left <= {16'b0, dma_regs.row_bytes};
                mem_rows_left <= {16'b0, dma_regs.rows};
                spm_rows_left <= {16'b0, dma_regs.rows};
                transposed <= dma_regs.transposed;
                spm_row_index <= '0;
            end else begin
                // 读侧在预备AR时推进地址，写侧在W握手时推进地址。
                if (issue_read || (m_axi4_full_if.wvalid && m_axi4_full_if.wready)) begin
                    if (mem_row_bytes_left == (issue_read ? burst_bytes : 32'd8)) begin
                        mem_rows_left <= mem_rows_left - 32'd1;
                        mem_row_bytes_left <= row_bytes;
                        mem_row_addr <= mem_row_addr + mem_stride;
                        current_mem_addr <= mem_row_addr + mem_stride;
                    end else begin
                        mem_row_bytes_left <= mem_row_bytes_left - (issue_read ? burst_bytes : 32'd8);
                        current_mem_addr <= current_mem_addr + (issue_read ? burst_bytes : 32'd8);
                    end
                end
                if (spm_req_valid && spm_req_ready) begin
                    current_spm_addr <= current_spm_addr + 20'd8;
                    // 仅在本行最后一拍被SPM接收后推进移位，暂停时保持不变。
                    if (spm_row_bytes_left == 8) begin
                        spm_row_index <= spm_row_index + 3'd1;
                        spm_rows_left <= spm_rows_left - 32'd1;
                        spm_row_bytes_left <= row_bytes;
                    end else spm_row_bytes_left <= spm_row_bytes_left - 32'd8;
                end
            end
            if (m_axi4_full_if.awvalid && m_axi4_full_if.awready)
                write_beats_left <= {1'b0, m_axi4_full_if.awlen} + 9'd1;
            else if (m_axi4_full_if.wvalid && m_axi4_full_if.wready) write_beats_left <= write_beats_left - 9'd1;
        end
    end

    initial begin
        assert (DEPTH > 0 && MAX_BEATS_PER_BURST >= 1 && MAX_BEATS_PER_BURST <= 256 &&
                MAX_READ_OUTSTANDING >= 1 && MAX_READ_OUTSTANDING <= 8)
            else $fatal(1, "DMA requires DEPTH>0, burst=1..256, read outstanding=1..8");
        assert ($bits(m_axi4_full_if.rdata) == 64 && $bits(m_axi4_full_if.wdata) == 64)
            else $fatal(1, "DMA requires a 64-bit AXI interface");
    end
endmodule
