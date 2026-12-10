
// npu的DMA模块
module dma import cv32e40x_pkg::*;
#(
    // FIFO深度
    parameter int unsigned DEPTH = 256,

    // 每个burst最多传输16拍数据
    parameter int unsigned MAX_BEATS_PER_BURST = 16
)
(
    input logic clk,
    input logic rst_n,
    // // slave接口，与CPU侧地址仲裁器连接，用于接受CPU侧读写DMA MMIO寄存器的请求
    // cv32e40x_if_c_obi.slave s_c_obi_cfg_if,
    // MMIO寄存器读写，使用AXI4-LITE协议即可
    axi4_lite_if.slave s_axi4_lite_if,

    // master接口，连接主存，用于从主存读写数据
    // cv32e40x_if_c_obi.master m_c_obi_mem_if,
    // 主存接口，使用AXI4 FULL
    axi4_full_if.master m_axi4_full_if,

    // master接口，连接SPM，用于从SPM读写数据
    output logic spm_req_valid,

    // 尽管SPM容量较小，为了参数传递的方便仍然用32位地址，在后续实际访问SPM被裁剪成对应位宽的地址
    output logic [31:0] spm_req_addr,
    output logic [2:0] spm_row_shift,
    output logic spm_req_we,

    // 一次写32位数据
    output logic [31:0] spm_req_wdata,
    input logic spm_req_ready,

    // 响应握手
    output logic spm_rsp_ready,
    input logic [31:0] spm_rsp_rdata,
    input logic spm_rsp_valid

);
    // 4个DMA状态
    localparam logic [31:0] DMA_STATUS_IDLE  = 32'd0;
    localparam logic [31:0] DMA_STATUS_BUSY  = 32'd1;
    localparam logic [31:0] DMA_STATUS_DONE  = 32'd2;

    localparam logic [31:0] DMA_STATUS_ERROR = 32'd4;

    // 32位AXI数据总线，每拍传输2^2个字节
    localparam logic [2:0] AXI_SIZE_32BIT = 3'd2;

    // 固定size
    // 要求DMA搬运数据量必须为4的倍数
    assign m_axi4_full_if.awsize = AXI_SIZE_32BIT;
    assign m_axi4_full_if.arsize = AXI_SIZE_32BIT;


    assign m_axi4_full_if.arid = '0;

    // INCR
    assign m_axi4_full_if.awburst = 2'b01;
    assign m_axi4_full_if.arburst = 2'b01;
    // assign m_axi4_full_if.awlen   = MAX_BEATS_PER_BURST - 1;

    logic [31:0] src_reg,dst_reg,len_reg,dir_reg,status_reg, shift_reg;

    // 写地址和写数据寄存器
    logic [31:0] dma_wdata, dma_waddr;

    // 读地址和读数据寄存器
    logic [31:0] dma_rdata, dma_raddr;
    
    mem_access_state_t mem_state, next_mem_state;
    spm_access_state_t spm_state, next_spm_state;
    logic [31:0] current_spm_addr;
    logic [31:0] remain_spm_reg;
    
    logic cfg_valid;
    // 目前只支持4字节对齐访问，源地址和目的地址都必须是4字节对齐，寄存器长度也必须是4字节对齐且不为零
    assign cfg_valid = src_reg[1:0] == 2'b00 && dst_reg[1:0] == 2'b00 && len_reg[1:0] == 2'b00 && len_reg != 0;
    
    logic aw_pending, w_pending;
    // aw和w通道的ready不能依赖于DMA的状态。否则在DMA忙的时候CPU侧无法完成写事务，更无法收到任何形式的响应，导致软件层面的处理很麻烦
    assign s_axi4_lite_if.awready = !aw_pending && !s_axi4_lite_if.bvalid;
    assign s_axi4_lite_if.wready = !w_pending && !s_axi4_lite_if.bvalid;

    logic dma_idle;
    assign dma_idle = (mem_state == MEM_IDLE) && (spm_state == SPM_IDLE);

    // 启动脉冲包含了dma idle状态的检测，这也是连接AXI接口请求和DMA实际事务的信号
    logic start_pulse;
    // 组合逻辑产生start_pulse，避免浪费额外周期启动DMA
    assign start_pulse = dma_idle && aw_pending && w_pending && dma_waddr[4:0] == 5'h14 && dma_wdata[0] && cfg_valid;

    // 写地址/写数据同步信号
    always_ff @(posedge clk, negedge rst_n) begin
        if(rst_n == 1'b0) begin
            dma_waddr <= '0;
            dma_wdata <= '0;

            aw_pending <= '0;
            w_pending <= '0;

            s_axi4_lite_if.bvalid <= '0;
            s_axi4_lite_if.bresp <= 2'b00;

            src_reg <= '0;
            dst_reg <= '0;
            len_reg <= '0;
            // start寄存器没有必要存在，因为start是一个事件，通过组合逻辑检测即可，不需要寄存
            // start_reg <= '0;
            dir_reg <= '0;
            shift_reg <= '0;
        end
        else begin

            // 地址通道和数据通道独立握手并寄存
            // 地址通道
            if(s_axi4_lite_if.awvalid && s_axi4_lite_if.awready) begin
                dma_waddr <= s_axi4_lite_if.awaddr;
                aw_pending <= 1'b1;
            end

            // 数据通道
            if(s_axi4_lite_if.wvalid && s_axi4_lite_if.wready) begin
                dma_wdata <= s_axi4_lite_if.wdata;
                w_pending <= 1'b1;
            end

            if(s_axi4_lite_if.bvalid && s_axi4_lite_if.bready) begin
                dma_waddr <= '0;
                dma_wdata <= '0;
                s_axi4_lite_if.bvalid <= '0;
            end

            if(aw_pending && w_pending) begin
                // 同步后清零
                aw_pending <= '0;
                w_pending <= '0;
                s_axi4_lite_if.bvalid <= 1'b1;
                unique case(dma_waddr[4:0])
                    5'h00: begin 
                        if(dma_idle) begin
                            src_reg <= dma_wdata;
                            // OKAY
                            s_axi4_lite_if.bresp <= 2'b00;
                        end
                        else begin
                            // SLVERR
                            s_axi4_lite_if.bresp <= 2'b10;
                        end
                    end
                    5'h04: begin
                        if(dma_idle) begin
                            dst_reg <= dma_wdata;
                            // OKAY
                            s_axi4_lite_if.bresp <= 2'b00;
                        end
                        else begin
                            // SLVERR
                            s_axi4_lite_if.bresp <= 2'b10;
                        end
                    end
                    5'h08: begin
                        if(dma_idle) begin
                            len_reg <= dma_wdata;
                            // OKAY
                            s_axi4_lite_if.bresp <= 2'b00;
                        end
                        else begin
                            // SLVERR
                            s_axi4_lite_if.bresp <= 2'b10;
                        end
                    end
                    // DMA方向寄存器，0:读主存写SPM 1.读SPM写主存
                    5'h0c: begin
                        if(dma_idle) begin
                            dir_reg <= dma_wdata;
                            // OKAY
                            s_axi4_lite_if.bresp <= 2'b00;
                        end
                        else begin
                            // SLVERR
                            s_axi4_lite_if.bresp <= 2'b10;
                        end
                    end
                    5'h14:begin 
                        if(dma_idle) begin
                            // start寄存器写入的必须是1，同时需要检查其他寄存器是否为合法值（4字节对齐等）
                            if(dma_wdata[0] && cfg_valid)
                                s_axi4_lite_if.bresp <= 2'b00;
                            else
                                s_axi4_lite_if.bresp <= 2'b11;
                        end
                        else begin
                            s_axi4_lite_if.bresp <= 2'b10;
                        end 
                    end
                    // 移位量寄存器，用于将行数据移位写入SPM
                    5'h18:begin 
                        if(dma_idle) begin
                            shift_reg <= dma_wdata;
                            // OKAY
                            s_axi4_lite_if.bresp <= 2'b00;
                        end
                        else begin
                            // SLVERR
                            s_axi4_lite_if.bresp <= 2'b10;
                        end
                    end
                    default: begin
                        // DECERR
                        s_axi4_lite_if.bresp <= 2'b11;
                    end
                endcase
            end
        end
    end

    // 当前传输的burst数
    logic [3:0] remain_bursts;

    // 剩余字节数寄存器
    logic [31:0] remain_mem_bytes;

    logic fifo_empty;
    logic fifo_full;

    assign s_axi4_lite_if.arready = s_axi4_lite_if.rvalid? 1'b0:1'b1;
    // 读MMIO寄存器逻辑
    always_ff @(posedge clk, negedge rst_n) begin
        if(rst_n == 1'b0) begin
            s_axi4_lite_if.rvalid <= '0;
            s_axi4_lite_if.rdata <= '0;
            s_axi4_lite_if.rresp <= 2'b00;

            status_reg <= DMA_STATUS_IDLE;

            dma_raddr <= '0;
            remain_bursts <= '0;
        end
        else begin
            // 地址通道和数据通道独立握手并寄存
            // 地址通道
            if(s_axi4_lite_if.arvalid && s_axi4_lite_if.arready) begin
                dma_raddr <= s_axi4_lite_if.araddr;
                // rvalid和rdata在ar握手成功后一起生效
                s_axi4_lite_if.rvalid <= 1'b1;
                if(s_axi4_lite_if.araddr[4:0] == 5'h10) begin
                    s_axi4_lite_if.rdata <= status_reg;
                    s_axi4_lite_if.rresp <= 2'b00;
                end
                else begin
                    s_axi4_lite_if.rresp <= 2'b10;
                end
            end

            if(s_axi4_lite_if.rvalid && s_axi4_lite_if.rready) begin
                // 读数据通道握手后清零
                s_axi4_lite_if.rvalid <= 1'b0;
            end

            // 状态寄存器逻辑
            if (start_pulse) begin
                if ((status_reg == DMA_STATUS_BUSY) ||
                    (mem_state != MEM_IDLE) ||
                    (spm_state != SPM_IDLE)) begin
                    status_reg <= DMA_STATUS_ERROR;
                end
                else if (!cfg_valid) begin
                    status_reg <= DMA_STATUS_ERROR;
                end
                else begin
                    // 新启动同时清除旧DONE/ERROR。
                    status_reg <= DMA_STATUS_BUSY;
                end
            end
            else if (status_reg == DMA_STATUS_BUSY) begin
                if ((mem_state == MEM_FAIL) ||
                    (spm_state == SPM_FAIL)) begin
                    status_reg <= DMA_STATUS_ERROR;
                end
                else if ((mem_state == MEM_IDLE) &&
                        (spm_state == SPM_IDLE) &&
                        fifo_empty &&
                        (remain_mem_bytes == 0) &&
                        (remain_spm_reg == 0)) begin
                    status_reg <= DMA_STATUS_DONE;
                end
            end
        end
    end

    // FIFO部分
    logic [31:0] dma_buffer [0:DEPTH-1];

    // 计数器范围0-16，指针范围0-15
    localparam int unsigned PTR_WIDTH   = (DEPTH <= 1) ? 1 : $clog2(DEPTH);
    localparam int unsigned COUNT_WIDTH = $clog2(DEPTH + 1);
    localparam logic [PTR_WIDTH-1:0] PTR_LAST = PTR_WIDTH'(DEPTH - 1);
    localparam logic [COUNT_WIDTH-1:0] DEPTH_COUNT = COUNT_WIDTH'(DEPTH);
    logic [PTR_WIDTH-1:0] wr_ptr;
    logic [PTR_WIDTH-1:0] rd_ptr;
    logic [COUNT_WIDTH-1:0] counter;

    logic enq_fire;
    logic deq_fire;

    assign fifo_empty = (counter == '0);
    assign fifo_full  = (counter == DEPTH_COUNT);

    // 入队：读主存/读SPM握手成功
    // 出队：写主存/写SPM握手成功
    assign enq_fire = (m_axi4_full_if.rvalid && m_axi4_full_if.rready) || (spm_rsp_valid && spm_rsp_ready);
    assign deq_fire = (m_axi4_full_if.wvalid && m_axi4_full_if.wready) || (spm_req_valid && spm_req_ready && spm_req_we);

    logic [COUNT_WIDTH-1:0]remain_fifo_counts;

    function automatic logic [PTR_WIDTH-1:0] ptr_next(input logic [PTR_WIDTH-1:0] ptr);
        if (ptr == PTR_LAST) begin
            return '0;
        end
        return ptr + 1'b1;
    endfunction

    logic [7:0] beats_per_burst;
    // 当前地址寄存器
    logic [31:0] current_mem_addr;

    // 当前地址离4KB边界的字节数
    logic [12:0] bytes_to_4k;
    assign bytes_to_4k = 13'h1000 - {1'b0, current_mem_addr[11:0]};
    // DMA读主存中间寄存器更新逻辑
    always_ff @(posedge clk, negedge rst_n) begin
        if (rst_n == 1'b0) begin
            wr_ptr  <= '0;
            rd_ptr  <= '0;
            counter <= '0;
            current_mem_addr <= '0;
            beats_per_burst <= '0;
            remain_mem_bytes <= '0;
        end else begin
            unique case(spm_state)
                WRITE_SPM_ACTIVE: begin
                    // 写SPM请求握手成功，数据出队
                    if(spm_req_valid && spm_req_ready && spm_req_we) begin
                        rd_ptr <= ptr_next(rd_ptr);
                    end
                end
                READ_SPM_WAIT:begin
                    if(spm_rsp_valid && spm_rsp_ready) begin
                        dma_buffer[wr_ptr] <= spm_rsp_rdata;
                        wr_ptr <= ptr_next(wr_ptr);
                    end
                end
                default:begin
                end
            endcase

            // 状态寄存器更新逻辑
            unique case(mem_state)
                MEM_IDLE:begin
                    if(start_pulse) begin
                        // CPU拉高DMA start寄存器后，根据DMA读写方向设置当前起始地址
                        current_mem_addr <= dir_reg[0]? dst_reg : src_reg;
                        remain_mem_bytes <= len_reg;
                    end
                end
                READ_MEM_DATA:begin
                    if(m_axi4_full_if.rvalid && m_axi4_full_if.rready) begin
                        // 每次数据通道握手成功时，剩余字节数递减
                        remain_mem_bytes <= remain_mem_bytes - 4;
                        current_mem_addr <= current_mem_addr + 4;

                        // 读数据通道握手成功后，数据入队
                        dma_buffer[wr_ptr] <= m_axi4_full_if.rdata;
                        wr_ptr <= ptr_next(wr_ptr);
                    end
                end
                WRITE_MEM_ADDR:begin
                    if(m_axi4_full_if.awvalid && m_axi4_full_if.awready) begin
                        beats_per_burst <= m_axi4_full_if.awlen+1 ;
                    end
                end
                WRITE_MEM_DATA:begin
                    // 每次写通道握手成功，则地址递增4字节，剩余字节数减少4字节
                    if(m_axi4_full_if.wvalid && m_axi4_full_if.wready) begin
                        current_mem_addr <= current_mem_addr + 4;
                        remain_mem_bytes <= remain_mem_bytes - 4;
                        beats_per_burst <= beats_per_burst - 1;
                        rd_ptr <= ptr_next(rd_ptr);
                    end
                end

                MEM_FAIL:begin
                    // 错误时清空FIFO
                    wr_ptr  <= '0;
                    rd_ptr  <= '0;
                end
                default:begin
                end
            endcase
            
            if(mem_state == MEM_FAIL) begin
                counter <= '0;
            end
            else begin
                unique case ({enq_fire, deq_fire})
                    2'b10: counter <= counter + 1'b1;
                    2'b01: counter <= counter - 1'b1;
                    default: counter <= counter;
                endcase
            end
        end
    end

    // DMA访问主存的状态更新时序逻辑
    always_ff @(posedge clk, negedge rst_n) begin
        if(rst_n == 1'b0)
            mem_state <= MEM_IDLE;
        else
            mem_state <= next_mem_state;
    end

    // DMA访问主存的状态转移逻辑
    always_comb begin
        next_mem_state = mem_state;
        unique case(mem_state) 
            MEM_IDLE: begin
                // 尽量不要用start_reg来作为状态转移的条件，否则会浪费一个时钟周期
                if(start_pulse)
                    next_mem_state = dir_reg[0] ? WRITE_MEM_ADDR : READ_MEM_ADDR;
            end
            READ_MEM_ADDR: begin
                // 读地址通道，每个burst仅握手一次
                // 读地址和读数据，通道间有依赖关系，用状态机的先后顺序表示
                if(remain_mem_bytes == 0) 
                    next_mem_state = MEM_IDLE;
                else if(m_axi4_full_if.arvalid && m_axi4_full_if.arready)
                    next_mem_state = READ_MEM_DATA;
            end
            READ_MEM_DATA: begin
                // 收到last信号，当前burst结束
                if(m_axi4_full_if.rvalid && m_axi4_full_if.rready) begin
                    // 若所有burst发送完毕，则跳转到IDLE状态，否则跳到ADDR状态重新进行下一次地址握手
                    if(m_axi4_full_if.rresp != 2'b00)
                        next_mem_state = MEM_FAIL;
                    else if(m_axi4_full_if.rlast) 
                        next_mem_state = READ_MEM_ADDR;
                end
            end

            // 这里强制规定先写地址握手，再写数据握手
            WRITE_MEM_ADDR: begin
                if(m_axi4_full_if.awvalid && m_axi4_full_if.awready)
                    next_mem_state = WRITE_MEM_DATA;
            end

            WRITE_MEM_DATA: begin
                // burst内最后一个beat握手成功则等待响应
                if(m_axi4_full_if.wvalid && m_axi4_full_if.wready && m_axi4_full_if.wlast)
                    next_mem_state = WRITE_MEM_RESP;
            end

            WRITE_MEM_RESP:begin
                 if(m_axi4_full_if.bvalid && m_axi4_full_if.bready) begin
                    if(m_axi4_full_if.bresp != 2'b00)
                        next_mem_state = MEM_FAIL;
                    else if(remain_mem_bytes == 0) 
                        next_mem_state = MEM_IDLE;
                    else
                        next_mem_state = WRITE_MEM_ADDR;
                end
            end

            MEM_FAIL: begin
                // TODO:暂时没想好失败怎么处理，暂定直接跳转回初始状态
                next_mem_state = MEM_IDLE;
            end

            default: begin

            end
        endcase
    end

    // 握手信号，通过组合逻辑输出
    always_comb begin
        // m_c_obi_mem_if.s_req.req = 1'b0;
        // m_c_obi_mem_if.req_payload = '0;
        m_axi4_full_if.arvalid = '0;
        m_axi4_full_if.araddr = '0;
        m_axi4_full_if.arlen = '0;
        m_axi4_full_if.rready = '0;

        m_axi4_full_if.awid = '0;
        m_axi4_full_if.awaddr = '0;
        m_axi4_full_if.awlen = '0;
        m_axi4_full_if.awvalid = '0;
        m_axi4_full_if.wdata = '0;
        m_axi4_full_if.wstrb = '0;
        m_axi4_full_if.wlast = '0;
        m_axi4_full_if.wvalid = '0;
        m_axi4_full_if.bready = '0;
        unique case(mem_state)
            READ_MEM_ADDR:begin
                m_axi4_full_if.araddr = current_mem_addr;
                
                if(remain_mem_bytes != 0) begin
                    m_axi4_full_if.arvalid = 1'b1;
                    m_axi4_full_if.arlen = (remain_mem_bytes >> 2) > MAX_BEATS_PER_BURST? MAX_BEATS_PER_BURST - 1: (remain_mem_bytes >> 2) - 1;
                end
            end

            READ_MEM_DATA:begin
                // rready的拉高才需要进行相关状态的检查，比如FIFO空间是否足够等，这样才满足AXI握手的语义
                // 理论上，只要fifo未满，就可以接收数据
                m_axi4_full_if.rready = ~fifo_full;
            end

            WRITE_MEM_ADDR:begin
                // 写地址和写数据通道同时使能
                m_axi4_full_if.awvalid = 1;
                m_axi4_full_if.awaddr = current_mem_addr;
                
                // awlen选择逻辑：单次burst不跨越4KB地址边界、不超过剩余字节数、不超过最大字节数
                unique case({(remain_mem_bytes >> 2) > MAX_BEATS_PER_BURST, (bytes_to_4k >> 2) > MAX_BEATS_PER_BURST})
                    2'b00: m_axi4_full_if.awlen = (remain_mem_bytes > bytes_to_4k)? (bytes_to_4k >> 2) - 1 :(remain_mem_bytes >> 2) - 1;
                    2'b01: m_axi4_full_if.awlen = (remain_mem_bytes >> 2) - 1;
                    2'b10: m_axi4_full_if.awlen = (bytes_to_4k >> 2) - 1;
                    2'b11: m_axi4_full_if.awlen = MAX_BEATS_PER_BURST - 1;
                endcase
            end

            WRITE_MEM_DATA:begin

                m_axi4_full_if.wlast = (beats_per_burst == 1)? 1:0;

                m_axi4_full_if.wstrb = 4'b1111;
                // 强制wvalid在awvalid之后
                // TODO：一定要搞清楚写通道aw_mem_pending_q和w_mem_pending_q的真实含义
                // m_axi4_full_if.wvalid = aw_mem_pending_q && !w_mem_pending_q && !fifo_empty;
                m_axi4_full_if.wvalid = !fifo_empty;
                m_axi4_full_if.wdata = dma_buffer[rd_ptr];
            end

            WRITE_MEM_RESP:begin
                m_axi4_full_if.bready = 1'b1;
            end
            default: begin
            end
        endcase
    end

    // DMA写SPM的状态机
    always_ff @(posedge clk, negedge rst_n) begin
        if(rst_n == 1'b0)
            spm_state <= SPM_IDLE;
        else 
            spm_state <= next_spm_state;
    end

    // 写SPM握手
    logic spm_accept;
    assign spm_accept = spm_req_valid && spm_req_ready;

    // 状态转移状态机
    always_comb begin
        next_spm_state = spm_state;
        unique case(spm_state)
            SPM_IDLE:begin
                // 同读主存一样，只有start寄存器拉高且目的地址对齐才开启SPM写
                if(start_pulse) begin
                    next_spm_state = dir_reg[0] ? READ_SPM_REQ : WRITE_SPM_ACTIVE;
                end
            end
            WRITE_SPM_ACTIVE:begin
                // 握手成功后回到初始IDLE状态
                // 这里检查条件为剩余字节数等于4，这是因为该状态下仍然发起了一次SPM请求和寄存器递减的操作
                if(spm_accept && remain_spm_reg == 32'd4) begin
                    next_spm_state = SPM_IDLE;
                end
            end
            READ_SPM_REQ:begin
                if(spm_accept)
                    next_spm_state = READ_SPM_WAIT;
            end
            READ_SPM_WAIT:begin
                if(spm_rsp_valid && spm_rsp_ready) begin
                    // 响应生效且正确时，应当检查地址生成器给出的访存地址，如果访存地址达到目的地址边界，才能跳转下一状态
                    next_spm_state = remain_spm_reg == 0 ? SPM_IDLE : READ_SPM_REQ;
                end
            end
            SPM_FAIL:begin
                // TODO:暂时没想好失败怎么处理，暂定直接跳转回初始状态
                next_spm_state = SPM_IDLE;
            end
            default:begin
            end
        endcase
    end

    // 组合逻辑输出
    always_comb begin
        spm_req_valid = '0;
        spm_req_addr = '0;
        spm_req_we = '0;
        spm_req_wdata = '0;
        spm_rsp_ready = '0;
        spm_row_shift = '0;
        unique case(spm_state)
            WRITE_SPM_ACTIVE:begin
                // FIFO非空情况下，DMA发起握手
                if(!fifo_empty && remain_spm_reg != 0) begin
                    spm_req_valid = 1'b1;
                    spm_req_we = 1'b1;
                    spm_req_addr = current_spm_addr;
                    spm_row_shift = shift_reg[2:0];
                    spm_req_wdata = dma_buffer[rd_ptr];
                end
            end
            READ_SPM_REQ:begin
                if(!fifo_full && remain_spm_reg != 0) begin
                    spm_req_valid = 1'b1;
                    spm_req_we = 1'b0;
                    spm_req_addr = current_spm_addr;
                end
            end
            READ_SPM_WAIT:begin
                // 请求被adapter接收后才进入WAIT。响应可能被adapter保持，
                // 因而ready必须在WAIT状态拉高，不能只在REQ状态打一拍。
                // 目前的DMA只支持读响应，写数据暂时不需要响应，master也不需要处理写数据响应
                spm_rsp_ready = !fifo_full;
            end
            default:begin
            end
        endcase
    end

    always_ff @(posedge clk, negedge rst_n) begin
        if(rst_n == 1'b0) begin
            current_spm_addr <= '0;
            remain_spm_reg <= '0;
        end
        else begin
            unique case(spm_state)
                SPM_IDLE:begin
                    if(start_pulse) begin
                        // TODO:可能需要一个地址检查，判断是否属于SPM地址空间
                        current_spm_addr <= dir_reg[0] ? src_reg : dst_reg;
                        remain_spm_reg <= len_reg;
                    end
                end
                READ_SPM_REQ:begin
                    if(spm_accept) begin
                        remain_spm_reg <= remain_spm_reg - 32'd4;
                        current_spm_addr <= current_spm_addr + 32'd4;
                    end
                end
                WRITE_SPM_ACTIVE:begin
                    if(spm_accept) begin
                        remain_spm_reg <= remain_spm_reg - 32'd4;
                        current_spm_addr <= current_spm_addr + 32'd4;
                    end
                end
                default:begin
                end
            endcase
        end
    end

endmodule
