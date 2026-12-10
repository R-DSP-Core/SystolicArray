// 任务管理、操作数流水和结果接收分别维护状态。
// OS允许计算与旧结果排出重叠；WS允许计算与下一任务权重预装载重叠。
// SPM接口约定：同步读延迟一拍，不发起新读时输出保持。
typedef enum logic [2:0] {
    SCHED_IDLE, SCHED_INIT, SCHED_FEED, SCHED_SWITCH,
    SCHED_WS_LOAD, SCHED_WS_SWAP, SCHED_WS_FEED
} compute_state_e;

module systolic_scheduler import cv32e40x_pkg::*;
#(
    // FIFO深度
    parameter int unsigned DEPTH = 16,
    parameter int unsigned DMA_DEPTH = DEPTH,
    parameter int unsigned B_BANK_DEPTH = BANK_DEPTH,
    // 置0可关闭WS预装载，用于相同硬件条件下的串行对照。
    parameter bit WS_PREFETCH = 1'b1,

    parameter int unsigned ARRAY_DIM       = BANK_NUM,
    parameter int unsigned INPUT_WIDTH     = 8,
    parameter int unsigned ACC_WIDTH       = 32,

    // 保留该参数以兼容现有例化；完成条件由结果接收决定，不依赖固定排空延时。
    parameter int unsigned DRAIN_CYCLES    = 2 * ARRAY_DIM
)(
    input  logic clk,
    input  logic rst_n,

    // ------------------------------------------------------------------
    // 上游命令接口，由XIF前端或独立测试平台驱动
    // ------------------------------------------------------------------
    input  logic        cmd_valid_i,
    output logic        cmd_ready_o,
    input  logic [2:0]  cmd_opcode_i,
    input  logic [31:0] cmd_arg0_i,
    input  logic [31:0] cmd_arg1_i,

    // 命令完成响应。rsp_valid置位后，在rsp_ready到来前保持响应稳定。
    output logic        rsp_valid_o,
    input  logic        rsp_ready_i,
    output logic [31:0] rsp_data_o,
    output logic        rsp_error_o,

    // busy_o只表示计算任务；DMA状态独立，软件负责跨队列依赖。
    output logic        busy_o,
    output logic        dma_busy_o,
    output dma_task_t   dma_task_o,
    output logic        dma_task_valid_o,
    input  logic        dma_task_ready_i,
    input  logic [1:0]  dma_status_i,

    // ------------------------------------------------------------------
    // A-SPM同步读口：OS按V6布局转置读取，WS按M方向连续读取。
    // ------------------------------------------------------------------
    output logic [BANK_NUM-1:0]                   a_bank_ren,
    output logic [$clog2(BANK_DEPTH)-1:0]         a_row_raddr [0:BANK_NUM-1],
    input  logic signed [INPUT_WIDTH-1:0]         a_rdata [0:ARRAY_DIM-1],

    // ------------------------------------------------------------------
    // B-SPM同步读口：OS沿K读取，WS按逆序读取并装载权重。
    // ------------------------------------------------------------------
    output logic [BANK_NUM-1:0]                   b_bank_ren,
    output logic [$clog2(B_BANK_DEPTH)-1:0]       b_row_raddr [0:BANK_NUM-1],
    input  logic signed [INPUT_WIDTH-1:0]         b_rdata [0:ARRAY_DIM-1],

    // C_SPM控制信号，接到acc_adapter的acc_*接口。acc_adapter负责把阵列计算结果写回C_SPM或者读取C_SPM。
    // 请求信号
    output logic acc_req_valid,
    output logic [$clog2(BANK_DEPTH)-1:0] acc_req_row_addr[0:BANK_NUM-1],
    output logic acc_mode,
    output logic acc_req_we,
    output logic [BANK_NUM - 1:0] acc_req_bank_wen,
    output logic [BANK_NUM - 1:0] acc_bank_ren,

    input logic acc_busy,
    input logic acc_fifo_full,

    output logic [ACC_WIDTH - 1:0] acc_req_wdata [0:BANK_NUM-1],
    input logic acc_req_ready,

    // ------------------------------------------------------------------
    // 阵列控制与边界输入
    // 这些端口直接连接systolic_array的enable、clear、valid和边界数据。
    // b_input和d_input分开，是因为WS下二者分别表示部分和与权重装载。
    // ------------------------------------------------------------------
    output logic                                  array_en_o,
    output logic                                  array_clear_o,
    output dataflow_e                             array_dataflow_o,
    output prop_mode_e                            array_prop_mode_o,
    output logic [ARRAY_DIM-1:0]                  array_a_valid_o,
    output logic [ARRAY_DIM-1:0]                  array_b_valid_o,
    output logic [ARRAY_DIM-1:0]                  array_c_valid_o,
    output logic                                  array_weight_shift_o,
    output logic signed [INPUT_WIDTH-1:0]         array_a_input_o [0:ARRAY_DIM-1],
    output logic signed [ACC_WIDTH-1:0]           array_b_input_o [0:ARRAY_DIM-1],
    output logic signed [ACC_WIDTH-1:0]           array_d_input_o [0:ARRAY_DIM-1],

    // 阵列输出已经完成列间对齐；ACC无法接收当前结果时，冻结整个阵列。
    input  logic signed [ACC_WIDTH-1:0]           array_result_data_i [0:ARRAY_DIM-1],
    input  logic [ARRAY_DIM-1:0]                  array_result_valid_i
);
    localparam int ROW_WIDTH = $clog2(BANK_DEPTH);
    localparam int SPM_ADDR_WIDTH = ROW_WIDTH + $clog2(BANK_NUM);
    localparam int B_ROW_WIDTH = $clog2(B_BANK_DEPTH);
    localparam int B_ADDR_WIDTH = B_ROW_WIDTH + $clog2(BANK_NUM);

    typedef struct packed {
        dataflow_e dataflow;
        logic [15:0] m, n;
        logic [31:0] k;
        logic [SPM_ADDR_WIDTH-1:0] a_addr;
        logic [B_ADDR_WIDTH-1:0] b_addr;
        logic [ROW_WIDTH-1:0] acc_addr;
        logic is_clear;
        logic [31:0] seq;
    } compute_task_t;

    typedef struct packed {
        dataflow_e dataflow;
        logic [15:0] m, n;
        logic [ROW_WIDTH-1:0] acc_addr;
        logic [31:0] seq;
    } result_desc_t;

    // 一、命令与任务管理：配置寄存器和执行期间不再修改的任务快照。
    dma_task_t dma_task;
    logic dma_fifo_empty, dma_fifo_full;
    logic dma_active, dma_wait_pending, dma_error_pending;
    compute_task_t configured_task, task_to_enqueue, task_head, compute_task;
    result_desc_t result_desc_in, result_desc_head;
    logic compute_fifo_empty, compute_fifo_full, result_fifo_empty, result_fifo_full;
    logic submit_fire, task_start, wait_pending;
    logic [31:0] submit_seq;
    compute_state_e state, next_state;

    // 二、操作数流水：SPM在暂停时保持输出；只有消费当前数据后才请求下一组，
    // 因此使用有效位跟踪返回数据，无需重复寄存整组SPM数据。
    logic [31:0] read_index, sent_count, input_total;
    logic read_valid, read_issue, operand_fire;
    logic [31:0] weight_read_index, weights_sent;
    logic weight_valid, weight_issue, weight_fire;
    // 队首任务在实际启动前保持不出队；只保存其预装载上下文。
    compute_task_t weight_task;
    logic weight_loading, weight_ready;
    prop_mode_e prop_mode;
    logic os_switch_fire;

    // 三、结果接收：独立保存输出描述符和行号，不依赖当前计算任务的参数。
    logic [31:0] result_row_index;
    logic result_accept, result_task_done;

    always_comb begin
        task_to_enqueue = configured_task;
        task_to_enqueue.is_clear = cmd_arg0_i[0];
        task_to_enqueue.seq = submit_seq;
        result_desc_in.dataflow = task_head.dataflow;
        result_desc_in.m = task_head.m;
        result_desc_in.n = task_head.n;
        result_desc_in.acc_addr = task_head.acc_addr;
        result_desc_in.seq = task_head.seq;
    end

    sync_fifo #(.DATA_WIDTH($bits(compute_task_t)), .DEPTH(DEPTH)) task_fifo_i (
        .clk, .rst_n, .push_i(submit_fire), .data_i(task_to_enqueue),
        .pop_i(task_start), .data_o(task_head), .empty_o(compute_fifo_empty),
        .full_o(compute_fifo_full), .usage_o()
    );
    sync_fifo #(.DATA_WIDTH($bits(result_desc_t)), .DEPTH(DEPTH)) result_fifo_i (
        .clk, .rst_n, .push_i(task_start), .data_i(result_desc_in),
        .pop_i(result_task_done), .data_o(result_desc_head), .empty_o(result_fifo_empty),
        .full_o(result_fifo_full), .usage_o()
    );

    // 描述符在提交时快照入队，在DMA接收时出队；出队不等于任务完成。
    sync_fifo #(.DATA_WIDTH($bits(dma_task_t)), .DEPTH(DMA_DEPTH)) dma_fifo_i (
        .clk, .rst_n,
        .push_i(cmd_valid_i && cmd_ready_o && cmd_opcode_i == CMD_DMA_SUBMIT),
        .data_i(dma_task),
        .pop_i(dma_task_valid_o && dma_task_ready_i), .data_o(dma_task_o),
        .empty_o(dma_fifo_empty), .full_o(dma_fifo_full), .usage_o()
    );
    assign dma_task_valid_o = rst_n && !dma_fifo_empty && !dma_active;
    assign dma_busy_o = !dma_fifo_empty || dma_active;
    assign submit_fire = cmd_valid_i && cmd_ready_o && cmd_opcode_i == CMD_NPU_SUBMIT;
    assign cmd_ready_o = rst_n && !rsp_valid_o && !wait_pending && !dma_wait_pending &&
        (cmd_opcode_i != CMD_NPU_SUBMIT || !compute_fifo_full) &&
        (cmd_opcode_i != CMD_DMA_SUBMIT || !dma_fifo_full);
    assign busy_o = state != SCHED_IDLE || !compute_fifo_empty || !result_fifo_empty;

    // DMA终态为保持电平。只对已发出的任务识别终态，避免误用上一任务DONE。
    // 空任务/参数错误可能不出现BUSY，不能要求先观察到BUSY再允许完成。
    // 出错继续执行队列，错误累计到下一次DMA_WAIT返回。
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            dma_active <= 1'b0;
            dma_error_pending <= 1'b0;
        end else begin
            if (dma_task_valid_o && dma_task_ready_i) dma_active <= 1'b1;
            if (dma_active && dma_task_ready_i && dma_status_i[1]) begin
                dma_active <= 1'b0;
                if (dma_status_i == 2'd3) dma_error_pending <= 1'b1;
            end
            if (dma_wait_pending && !dma_busy_o) dma_error_pending <= 1'b0;
        end
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            configured_task <= '0;
            dma_task <= '0;
            submit_seq <= '0;
            wait_pending <= 1'b0;
            dma_wait_pending <= 1'b0;
            rsp_valid_o <= 1'b0;
            rsp_data_o <= '0;
            rsp_error_o <= 1'b0;
        end else begin
            if (rsp_valid_o && rsp_ready_i) rsp_valid_o <= 1'b0;
            if (cmd_valid_i && cmd_ready_o) begin
                rsp_data_o <= '0;
                rsp_error_o <= 1'b0;
                case (cmd_opcode_i)
                    CMD_NPU_ADDR: begin
                        configured_task.a_addr <= SPM_ADDR_WIDTH'(cmd_arg0_i[15:0]);
                        configured_task.b_addr <= B_ADDR_WIDTH'(cmd_arg0_i[31:16]);
                        configured_task.dataflow <= dataflow_e'(cmd_arg1_i[31]);
                        configured_task.acc_addr <= ROW_WIDTH'(cmd_arg1_i[30:0]);
                        rsp_valid_o <= 1'b1;
                    end
                    CMD_NPU_SIZE: begin
                        configured_task.m <= cmd_arg0_i[15:0];
                        configured_task.n <= cmd_arg0_i[31:16];
                        configured_task.k <= cmd_arg1_i;
                        rsp_valid_o <= 1'b1;
                    end
                    CMD_NPU_SUBMIT: begin
                        submit_seq <= submit_seq + 1'b1;
                        rsp_valid_o <= 1'b1;
                    end
                    CMD_NPU_WAIT: wait_pending <= 1'b1;
                    CMD_DMA_ADDR: begin
                        // DMA读写地址配置
                        dma_task.mem_addr <= cmd_arg0_i;
                        dma_task.spm_addr <= cmd_arg1_i[19:0];
                        dma_task.dir <= cmd_arg1_i[31];
                        dma_task.transposed <= cmd_arg1_i[30];
                        rsp_valid_o <= 1'b1;

                    end
                    CMD_DMA_SIZE: begin
                        // DMA 2D尺寸参数配置
                        dma_task.row_bytes <= cmd_arg0_i[15:0];
                        dma_task.rows <= cmd_arg0_i[31:16];
                        dma_task.stride <= cmd_arg1_i;
                        rsp_valid_o <= 1'b1;
                    end
                    CMD_DMA_SUBMIT :begin
                        rsp_valid_o <= 1'b1;
                    end
                    CMD_DMA_WAIT: dma_wait_pending <= 1'b1;
                    default: ;
                endcase
            end
            if (dma_wait_pending && !dma_busy_o) begin
                dma_wait_pending <= 1'b0;
                rsp_valid_o <= 1'b1;
                rsp_error_o <= dma_error_pending;
                rsp_data_o <= {31'b0, dma_error_pending};
            end
            if (wait_pending && !busy_o && !acc_busy) begin
                wait_pending <= 1'b0;
                rsp_valid_o <= 1'b1;
            end
        end
    end

    // 显式清空及数据流切换均作为屏障；OS可交叠计算，WS待旧结果排完再启动。
    // WS提前装载不提前领取任务；模式切换时初始化PE，避免寄存器语义混用。
    assign task_start = state == SCHED_IDLE && !compute_fifo_empty &&
        !result_fifo_full && !acc_fifo_full &&
        (result_fifo_empty || (!task_head.is_clear &&
         task_head.dataflow == OUTPUT_STATIONARY && compute_task.dataflow == OUTPUT_STATIONARY));
    assign array_clear_o = task_start &&
        (task_head.is_clear || task_head.dataflow != compute_task.dataflow);

    // 任务启动时即保存输出描述符，早于任何计算输入。当前任务描述符到达队首，
    // 表示更早任务的结果已全部进入ACC，可以保守地认为传播槽已释放。
    // 短K任务送完输入后在切换状态等待，不提前切换，也不重复发送末尾操作数。
    assign input_total = compute_task.dataflow == OUTPUT_STATIONARY ? compute_task.k : 32'(compute_task.m);

    // 阵列推进与输入是否有效分开：只有当前待提交结果不能被ACC接收时才反压。
    // FIFO满但本拍可出队时，允许同步替换；尚无结果到出口时也可继续推进。
    // 输入/权重各保留一项SPM返回值，暂停时不消费，缓冲空时可提前读一项。
    always_comb begin
        array_en_o = 1'b0;
        if (!array_clear_o &&
            (result_fifo_empty || !array_result_valid_i[0] || acc_req_ready)) begin
            case (state)
                SCHED_WS_LOAD: array_en_o = weight_valid;
                SCHED_WS_SWAP: array_en_o = 1'b0;
                SCHED_FEED, SCHED_SWITCH, SCHED_WS_FEED: array_en_o = 1'b1;
                default: array_en_o = !result_fifo_empty;
            endcase
        end
    end
    assign os_switch_fire = state == SCHED_SWITCH && array_en_o &&
        !result_fifo_empty && result_desc_head.seq == compute_task.seq;
    assign array_dataflow_o = compute_task.dataflow;
    assign array_prop_mode_o = os_switch_fire ? prop_mode_e'(~prop_mode) : prop_mode;

    assign operand_fire = (state == SCHED_FEED || state == SCHED_WS_FEED) && read_valid && array_en_o;
    assign read_issue = read_index < input_total &&
        (state == SCHED_INIT || state == SCHED_WS_SWAP ||
         state == SCHED_FEED || state == SCHED_WS_FEED) &&
        (!read_valid || operand_fire);
    assign weight_fire = weight_loading && weight_valid && array_en_o;
    assign weight_issue = weight_loading && !task_start &&
        weight_read_index < weight_task.k && (!weight_valid || weight_fire);
    assign array_weight_shift_o = weight_fire;

    always_comb begin
        next_state = state;
        case (state)
            SCHED_IDLE: if (task_start) begin
                if (task_head.dataflow == OUTPUT_STATIONARY) next_state = SCHED_INIT;
                else next_state = weight_ready && weight_task.seq == task_head.seq && !array_clear_o ?
                    SCHED_WS_SWAP : SCHED_WS_LOAD;
            end
            SCHED_INIT: if (read_issue) next_state = SCHED_FEED;
            SCHED_FEED: if (operand_fire && sent_count == input_total - 1) next_state = SCHED_SWITCH;
            SCHED_SWITCH: if (os_switch_fire) next_state = SCHED_IDLE;
            SCHED_WS_LOAD: if (weight_fire && weights_sent == weight_task.k - 1) next_state = SCHED_WS_SWAP;
            SCHED_WS_SWAP: if (read_valid || read_issue) next_state = SCHED_WS_FEED;
            SCHED_WS_FEED: if (result_task_done) next_state = SCHED_IDLE;
            default: next_state = SCHED_IDLE;
        endcase
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state <= SCHED_IDLE;
            compute_task <= '0;
            read_index <= '0;
            sent_count <= '0;
            read_valid <= 1'b0;
            prop_mode <= PROPAGATE;
        end else begin
            state <= next_state;
            if (task_start) begin
                compute_task <= task_head;
                read_index <= '0;
                sent_count <= '0;
                read_valid <= 1'b0;
                if (array_clear_o) prop_mode <= PROPAGATE;
            end else begin
                if (read_issue) begin
                    read_index <= read_index + 1'b1;
                    read_valid <= 1'b1;
                end else if (operand_fire) read_valid <= 1'b0;
                if (operand_fire) sent_count <= sent_count + 1'b1;
                if (os_switch_fire || (state == SCHED_WS_SWAP && next_state == SCHED_WS_FEED)) prop_mode <= prop_mode_e'(~prop_mode);
            end
        end
    end

    // WS装载独立于A输入流水。计算期间预装下一任务，装完后备用槽保持。
    // 当前任务结束时若还没装完，转入WS_LOAD继续，不重新读取已经装入的部分。
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            weight_task <= '0;
            weight_loading <= 1'b0;
            weight_ready <= 1'b0;
            weight_read_index <= '0;
            weights_sent <= '0;
            weight_valid <= 1'b0;
        end else if (task_start) begin
            if (task_head.dataflow == WEIGHT_STATIONARY && !array_clear_o &&
                (weight_loading || weight_ready) && weight_task.seq == task_head.seq) begin
                // 此队首任务已经预装载，保留进度及尚未消费的SPM返回数据。
            end else begin
                weight_task <= task_head;
                weight_loading <= task_head.dataflow == WEIGHT_STATIONARY;
                weight_ready <= 1'b0;
                weight_read_index <= '0;
                weights_sent <= '0;
                weight_valid <= 1'b0;
            end
        end else if (WS_PREFETCH && state == SCHED_WS_FEED && !compute_fifo_empty &&
            !task_head.is_clear && task_head.dataflow == WEIGHT_STATIONARY &&
            !weight_loading && !weight_ready) begin
            weight_task <= task_head;
            weight_loading <= 1'b1;
            weight_read_index <= '0;
            weights_sent <= '0;
            weight_valid <= 1'b0;
        end else begin
            if (weight_issue) begin
                weight_read_index <= weight_read_index + 1'b1;
                weight_valid <= 1'b1;
            end else if (weight_fire) weight_valid <= 1'b0;
            if (weight_fire) begin
                weights_sent <= weights_sent + 1'b1;
                if (weights_sent == weight_task.k - 1) begin
                    weight_loading <= 1'b0;
                    weight_ready <= 1'b1;
                end
            end
            if (state == SCHED_WS_SWAP && next_state == SCHED_WS_FEED) weight_ready <= 1'b0;
        end
    end

    // 根据固定基地址和读索引计算SPM地址，不递减任务M/K或修改任务基地址。
    // OS的A遵循V6布局：每个K方向TILE占BANK_NUM个连续行。
    always_comb begin
        a_bank_ren = '0;
        b_bank_ren = '0;
        a_row_raddr = '{default:'0};
        b_row_raddr = '{default:'0};
        if (read_issue) begin
            for (int lane = 0; lane < BANK_NUM; lane++) begin
                if (compute_task.dataflow == OUTPUT_STATIONARY) begin
                    a_bank_ren[(lane + read_index % BANK_NUM) % BANK_NUM] = lane < compute_task.m;
                    a_row_raddr[(lane + read_index % BANK_NUM) % BANK_NUM] = ROW_WIDTH'(
                        (32'(compute_task.a_addr) / BANK_NUM) + (read_index / BANK_NUM)*BANK_NUM + 32'(lane));
                    b_bank_ren[lane] = lane < compute_task.n;
                    b_row_raddr[lane] = B_ROW_WIDTH'(32'(compute_task.b_addr) / BANK_NUM + read_index);
                end else begin
                    a_bank_ren[lane] = lane < compute_task.k;
                    a_row_raddr[lane] = ROW_WIDTH'(32'(compute_task.a_addr) / BANK_NUM + read_index);
                end
            end
        end
        if (weight_issue) begin
            for (int lane = 0; lane < BANK_NUM; lane++) begin
                b_bank_ren[lane] = lane < weight_task.n;
                b_row_raddr[lane] = B_ROW_WIDTH'(32'(weight_task.b_addr) / BANK_NUM +
                    weight_task.k - 1 - weight_read_index);
            end
        end
    end

    always_comb begin
        array_a_valid_o = '0;
        array_b_valid_o = '0;
        array_c_valid_o = '0;
        array_a_input_o = '{default:'0};
        array_b_input_o = '{default:'0};
        array_d_input_o = '{default:'0};
        for (int lane = 0; lane < ARRAY_DIM; lane++) begin
            // A/B数据选择独立于本拍是否消费；valid和enable仍约束计算与流水推进。
            // 无效周期允许数据存在，避免ACC/FIFO反压信号串入乘法器数据输入。
            if (compute_task.dataflow == OUTPUT_STATIONARY) begin
                array_a_input_o[lane] = a_rdata[(lane + sent_count % BANK_NUM) % BANK_NUM];
                array_b_input_o[lane] = ACC_WIDTH'($signed(b_rdata[lane]));
            end else begin
                array_a_input_o[lane] = a_rdata[lane];
            end
            if (operand_fire) begin
                if (compute_task.dataflow == OUTPUT_STATIONARY) begin
                    array_a_valid_o[lane] = lane < compute_task.m;
                    array_b_valid_o[lane] = lane < compute_task.n;
                end else begin
                    array_a_valid_o[lane] = lane < compute_task.k;
                end
            end
            // OS中D=0还用于清空备用累加槽，不能像A/B一样解除数据门控。
            if (weight_fire) begin
                array_c_valid_o[lane] = lane < weight_task.n;
                array_d_input_o[lane] = ACC_WIDTH'($signed(b_rdata[lane]));
            end
        end
    end

    // 将已经对齐的结果及完整地址、数据、模式送入ACC FIFO。最后一行握手时
    // 同时释放描述符；后续实际写回由ACC独立完成。
    always_comb begin
        acc_req_valid = array_en_o && !result_fifo_empty && array_result_valid_i[0];
        acc_req_we = 1'b1;
        acc_mode = 1'b1;
        acc_bank_ren = '0;
        acc_req_bank_wen = '0;
        acc_req_row_addr = '{default:'0};
        acc_req_wdata = '{default:'0};
        for (int lane = 0; lane < BANK_NUM; lane++) begin
            acc_req_bank_wen[lane] = array_result_valid_i[lane] && lane < result_desc_head.n;
            acc_req_row_addr[lane] = result_desc_head.dataflow == OUTPUT_STATIONARY ?
                ROW_WIDTH'(32'(result_desc_head.acc_addr) + 32'(result_desc_head.m) - 1 - result_row_index) :
                ROW_WIDTH'(32'(result_desc_head.acc_addr) + result_row_index);
            acc_req_wdata[lane] = array_result_data_i[lane];
        end
    end
    assign result_accept = acc_req_valid && acc_req_ready;
    assign result_task_done = result_accept && result_row_index == 32'(result_desc_head.m) - 1;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) result_row_index <= '0;
        else if (result_accept) begin
            if (result_task_done) result_row_index <= '0;
            else result_row_index <= result_row_index + 1'b1;
        end
    end
endmodule
