// SPDX-License-Identifier: Apache-2.0

#include "runtime.h"

typedef signed char int8_t;

#define DMA_BASE       0x40000000u
#define DMA_SRC        (*(volatile uint32_t *)(DMA_BASE + 0x00u))
#define DMA_DST        (*(volatile uint32_t *)(DMA_BASE + 0x04u))
#define DMA_LEN        (*(volatile uint32_t *)(DMA_BASE + 0x08u))
#define DMA_DIR        (*(volatile uint32_t *)(DMA_BASE + 0x0cu))
#define DMA_STATUS     (*(volatile uint32_t *)(DMA_BASE + 0x10u))
#define DMA_START      (*(volatile uint32_t *)(DMA_BASE + 0x14u))

#define PERF_BASE       0x40000100u
#define PERF_CTRL       (*(volatile uint32_t *)(PERF_BASE + 0x00u))
#define PERF_STATUS     (*(volatile uint32_t *)(PERF_BASE + 0x04u))
#define PERF_START      0x1u
#define PERF_STOP       0x2u
#define PERF_CLEAR      0x8u
#define PERF_TASK_CYCLES   0x08u
#define PERF_CTRL_CYCLES   0x10u
#define PERF_ARRAY_CYCLES  0x18u
#define PERF_DMA_CYCLES    0x20u
#define PERF_RD_BYTES      0x28u
#define PERF_WR_BYTES      0x30u
#define PERF_AR_STALL      0x38u
#define PERF_R_WAIT        0x40u
#define PERF_R_BACKPRESS   0x48u
#define PERF_AW_STALL      0x50u
#define PERF_W_STALL       0x58u
#define PERF_B_WAIT        0x60u
#define PERF_B_BACKPRESS   0x68u
#define PERF_SPM_REQ_STALL 0x70u
#define PERF_SPM_RSP_WAIT  0x78u
#define PERF_COMMANDS      0x80u
#define PERF_RESPONSES     0x88u
#define PERF_RESULT_WRITES 0x90u
#define PERF_AXI_ERRORS    0x98u

// 与rtl/dma.sv当前的status_reg编码保持一致。
#define DMA_IDLE       0u
#define DMA_BUSY       1u
#define DMA_DONE       2u
#define DMA_ERROR      4u

// 防止RTL状态机或状态寄存器出现问题时，裸机程序永久卡在轮询循环中。
#define DMA_TIMEOUT_CYCLES 2048u

#define DMA_MEM_TO_SPM 0u
#define DMA_SPM_TO_MEM 1u

#define A_SPM_BASE     0x50000000u
#define B_SPM_BASE     0x50010000u
#define C_SPM_BASE     0x50020000u

#define NPU_ARRAY_DIM  8u
// systolic_controller直接使用arg1[0:1]：
//   bit0: 0=OS, 1=WS；bit1: 0=PROPAGATE, 1=COMPUTE。
// 第一轮权重装载选择PROPAGATE缓冲，装载完成后RTL会自动切到COMPUTE。
#define NPU_MODE_WS    ((1u << 0) | (0u << 1))
#define NPU_MAX_ELEMENTS (NPU_ARRAY_DIM * NPU_ARRAY_DIM)

enum {
    NPU_MATMUL_OK                = 0,
    NPU_MATMUL_BAD_ARGUMENT      = -1,
    NPU_MATMUL_DMA_A_FAILED      = -2,
    NPU_MATMUL_DMA_B_FAILED      = -3,
    NPU_MATMUL_CONFIG_FAILED      = -4,
    NPU_MATMUL_LOAD_WEIGHT_FAILED = -5,
    NPU_MATMUL_COMPUTE_FAILED     = -6,
    NPU_MATMUL_DMA_C_FAILED       = -7
};

typedef struct {
    uint64_t cpu_reference_cycles;
    uint64_t dma_a_cycles;
    uint64_t dma_b_cycles;
    uint64_t config_cycles;
    uint64_t load_weight_cycles;
    uint64_t compute_cycles;
    uint64_t output_dma_cycles;
    uint64_t total_cycles;
} npu_matmul_perf_t;

typedef struct {
    uint64_t task_cycles, controller_cycles, array_cycles, dma_cycles;
    uint64_t read_bytes, write_bytes;
    uint64_t ar_stall, r_wait, r_backpressure;
    uint64_t aw_stall, w_stall, b_wait, b_backpressure;
    uint64_t spm_req_stall, spm_rsp_wait;
    uint64_t commands, responses, result_writes, axi_errors;
    uint32_t status;
} npu_hw_perf_t;

static npu_hw_perf_t last_hw_perf;

static uint64_t perf_read64(uint32_t offset)
{
    volatile uint32_t *reg = (volatile uint32_t *)(PERF_BASE + offset);
    uint32_t low = reg[0];
    uint32_t high = reg[1];
    return ((uint64_t)high << 32) | low;
}

static void perf_capture(npu_hw_perf_t *p)
{
    p->status=PERF_STATUS;
    p->task_cycles=perf_read64(PERF_TASK_CYCLES);
    p->controller_cycles=perf_read64(PERF_CTRL_CYCLES);
    p->array_cycles=perf_read64(PERF_ARRAY_CYCLES);
    p->dma_cycles=perf_read64(PERF_DMA_CYCLES);
    p->read_bytes=perf_read64(PERF_RD_BYTES);
    p->write_bytes=perf_read64(PERF_WR_BYTES);
    p->ar_stall=perf_read64(PERF_AR_STALL);
    p->r_wait=perf_read64(PERF_R_WAIT);
    p->r_backpressure=perf_read64(PERF_R_BACKPRESS);
    p->aw_stall=perf_read64(PERF_AW_STALL);
    p->w_stall=perf_read64(PERF_W_STALL);
    p->b_wait=perf_read64(PERF_B_WAIT);
    p->b_backpressure=perf_read64(PERF_B_BACKPRESS);
    p->spm_req_stall=perf_read64(PERF_SPM_REQ_STALL);
    p->spm_rsp_wait=perf_read64(PERF_SPM_RSP_WAIT);
    p->commands=perf_read64(PERF_COMMANDS);
    p->responses=perf_read64(PERF_RESPONSES);
    p->result_writes=perf_read64(PERF_RESULT_WRITES);
    p->axi_errors=perf_read64(PERF_AXI_ERRORS);
}

// 当前SPM有8个8-bit bank，因此一个矩阵逻辑行固定占8字节。
// 不足8列的部分必须由软件补零，确保下一矩阵行从下一个SPM row开始。
// A是3x5矩阵：
//   [1, 2, 4, 7, 9]
//   [3, 4, 6, 0, 1]
//   [8, 3, 5, 2, 9]
static const uint8_t matrix_a_spm_layout[24] __attribute__((aligned(4))) = {
    1, 2, 4, 7, 9, 0, 0, 0,
    3, 4, 6, 0, 1, 0, 0, 0,
    8, 3, 5 ,2, 9, 0, 0, 0
};

// B是5x3矩阵，每一行同样补零到8字节：
//   [5, 6, 9]
//   [7, 8, 2]
//   [1, 4, 6]
//   [8, 2, 4]
//   [7, 0, 6]
static const uint8_t matrix_b_spm_layout[40] __attribute__((aligned(4))) = {
    5, 6, 9, 0, 0, 0, 0, 0,
    7, 8, 2, 0, 0, 0, 0, 0,
    1, 4, 6, 0, 0, 0, 0, 0,
    8, 2, 4, 0, 0, 0, 0, 0,
    7, 0, 6, 0, 0, 0, 0, 0
};

// 双向DMA回读缓冲区。它们位于普通主存地址空间，由DMA的OBI master
// 写入，用于验证SPM->DMA FIFO->主存整条反向通路。
static uint8_t matrix_a_readback[24] __attribute__((aligned(4)));
static uint8_t matrix_b_readback[40] __attribute__((aligned(4)));
static const uint32_t c_spm_probe[16] __attribute__((aligned(4))) = {
    0x10203040u, 0x11223344u, 0x55667788u, 0x99aabbccu,
    0xdeadbeefu, 0x01020304u, 0x7fffffffu, 0x80000000u,
    0x13579bdfu, 0x2468ace0u, 0x00000000u, 0xffffffffu,
    0x31415926u, 0x27182818u, 0xa5a5a5a5u, 0x5a5a5a5au
};
static uint32_t c_spm_probe_readback[16] __attribute__((aligned(4)));
// 参数化回归使用的工作区。当前硬件尚未支持tiling，因此最大矩阵均为8x8。
// A/B仍采用“每个逻辑行固定8字节”的SPM布局，C每行固定8个32位结果。
static uint8_t regression_a[NPU_MAX_ELEMENTS] __attribute__((aligned(4)));
static uint8_t regression_b[NPU_MAX_ELEMENTS] __attribute__((aligned(4)));
static int regression_c_readback[NPU_MAX_ELEMENTS] __attribute__((aligned(4)));
static int regression_c_reference[NPU_MAX_ELEMENTS] __attribute__((aligned(4)));

static int dma_wait_for_completion(void)
{
    uint64_t start_cycle = tb_read_mcycle();

    for (;;) {
        uint32_t status = DMA_STATUS;

        if (status == DMA_DONE)
            return 0;

        if (status == DMA_ERROR)
            return -1;

        if ((status != DMA_BUSY) && (status != DMA_IDLE)) {
            // 未定义的状态编码视为硬件错误。
            return -1;
        }

        if ((tb_read_mcycle() - start_cycle) > DMA_TIMEOUT_CYCLES)
            return -1;
    }
}

static int dma_copy_to_spm(const void *source, uint32_t destination,
                           uint32_t bytes)
{
    DMA_DIR   = DMA_MEM_TO_SPM;
    DMA_SRC   = (uint32_t)source;
    DMA_DST   = destination;
    DMA_LEN   = bytes;
    DMA_START = 1u;

    return dma_wait_for_completion();
}

static int dma_copy_from_spm(uint32_t source, void *destination,
                             uint32_t bytes)
{
    DMA_DIR   = DMA_SPM_TO_MEM;
    DMA_SRC   = source;
    DMA_DST   = (uint32_t)destination;
    DMA_LEN   = bytes;
    DMA_START = 1u;

    return dma_wait_for_completion();
}

static int bytes_equal(const uint8_t *lhs, const uint8_t *rhs,
                       uint32_t bytes)
{
    for (uint32_t i = 0; i < bytes; ++i) {
        if (lhs[i] != rhs[i])
            return 0;
    }
    return 1;
}

static int dma_bidirectional_self_test(void)
{
    if (dma_copy_to_spm(matrix_a_spm_layout, A_SPM_BASE,
                        sizeof(matrix_a_spm_layout)) != 0)
        return -1;
    if (dma_copy_from_spm(A_SPM_BASE, matrix_a_readback,
                          sizeof(matrix_a_readback)) != 0)
        return -2;
    if (!bytes_equal(matrix_a_spm_layout, matrix_a_readback,
                     sizeof(matrix_a_readback)))
        return -3;

    if (dma_copy_to_spm(matrix_b_spm_layout, B_SPM_BASE,
                        sizeof(matrix_b_spm_layout)) != 0)
        return -4;
    if (dma_copy_from_spm(B_SPM_BASE, matrix_b_readback,
                          sizeof(matrix_b_readback)) != 0)
        return -5;
    if (!bytes_equal(matrix_b_spm_layout, matrix_b_readback,
                     sizeof(matrix_b_readback)))
        return -6;

    if (dma_copy_to_spm(c_spm_probe, C_SPM_BASE,
                        sizeof(c_spm_probe)) != 0)
        return -7;
    if (dma_copy_from_spm(C_SPM_BASE, c_spm_probe_readback,
                          sizeof(c_spm_probe_readback)) != 0)
        return -8;
    for (uint32_t i = 0; i < 16u; ++i) {
        if (c_spm_probe[i] != c_spm_probe_readback[i]) {
            tb_puts("C_SPM probe mismatch index/write/read:");
            tb_print_dec((int)i);
            tb_putchar(' ');
            tb_print_hex(c_spm_probe[i]);
            tb_putchar(' ');
            tb_print_hex(c_spm_probe_readback[i]);
            tb_putchar('\n');
            return -9;
        }
    }

    return 0;
}

static inline uint32_t npu_config(uint32_t run_length, uint32_t mode_flags)
{
    uint32_t response;
    __asm__ volatile (
        ".insn r CUSTOM_0, 0, 0, %[rd], %[rs1], %[rs2]"
        : [rd] "=r" (response)
        : [rs1] "r" (run_length), [rs2] "r" (mode_flags)
        : "memory"
    );
    return response;
}

static inline uint32_t npu_load_weight(uint32_t b_spm_row,
                                       uint32_t row_count)
{
    uint32_t response;
    __asm__ volatile (
        ".insn r CUSTOM_0, 0, 1, %[rd], %[rs1], %[rs2]"
        : [rd] "=r" (response)
        : [rs1] "r" (b_spm_row), [rs2] "r" (row_count)
        : "memory"
    );
    return response;
}

static inline uint32_t npu_compute(uint32_t a_spm_row,
                                   uint32_t c_spm_base_row)
{
    uint32_t response;
    __asm__ volatile (
        ".insn r CUSTOM_0, 0, 2, %[rd], %[rs1], %[rs2]"
        : [rd] "=r" (response)
        : [rs1] "r" (a_spm_row), [rs2] "r" (c_spm_base_row)
        : "memory"
    );
    return response;
}

// 根据与硬件相同的8字节row布局计算软件黄金校验和。
// COMPUTE响应仍返回有效阵列输出之和；与此同时，systolic_array内部完成
// 输出deskew，顶层把对齐后的结果直接逐行写入C_SPM。因此程序同时检查
// checksum和逐元素结果。
// noinline和volatile读取保证固定测试矩阵不会被-O2提前折叠成常数，
// 这里测到的周期确实来自CPU逐元素执行乘加循环。
static __attribute__((noinline))
uint32_t matmul_reference_matrix(const volatile uint8_t *a,
                                 const volatile uint8_t *b,
                                 uint32_t m,
                                 uint32_t n,
                                 uint32_t k,
                                 int *c)
{
    uint32_t checksum = 0u;

    for (uint32_t row = 0; row < m; ++row) {
        for (uint32_t col = 0; col < NPU_ARRAY_DIM; ++col) {
            int accumulator = 0;
            if (col < n) {
                for (uint32_t inner = 0; inner < k; ++inner) {
                    int a_value = (int)(signed char)
                        a[row * NPU_ARRAY_DIM + inner];
                    int b_value = (int)(signed char)
                        b[inner * NPU_ARRAY_DIM + col];
                    accumulator += a_value * b_value;
                }
            }
            c[row * NPU_ARRAY_DIM + col] = accumulator;
            if (col < n)
                checksum += (uint32_t)accumulator;
        }
    }

    return checksum;
}

// 封装当前硬件支持的WS矩阵乘完整流程。
//
// 数据布局：
//   A_SPM[row][bank] = A[row][bank]
//   B_SPM[row][bank] = B[row][bank]
// 每个逻辑行都必须padding到NPU_ARRAY_DIM字节。
//
// 当前限制：
//   1. 尚未实现tiling，因此M/N/K限制在8以内；
//   2. N还没有独立下发到RTL，未使用的B bank必须由软件补零；
//   3. C_SPM每个bank为32位，一行结果占8个word（32字节）。
static int npu_matmul_ws(const uint8_t *a_spm_layout,
                         const uint8_t *b_spm_layout,
                         uint32_t m,
                         uint32_t n,
                         uint32_t k,
                         uint32_t *checksum_o,
                         int *c_spm_layout_o,
                         npu_matmul_perf_t *perf_o)
{
    uint32_t response;
    uint64_t total_start;
    uint64_t phase_start;

    if ((a_spm_layout == 0) || (b_spm_layout == 0) ||
        (checksum_o == 0) || (c_spm_layout_o == 0) || (perf_o == 0) ||
        (m == 0u) || (m > NPU_ARRAY_DIM) ||
        (n == 0u) || (n > NPU_ARRAY_DIM) ||
        (k == 0u) || (k > NPU_ARRAY_DIM)) {
        return NPU_MATMUL_BAD_ARGUMENT;
    }

    perf_o->cpu_reference_cycles = 0u;
    perf_o->dma_a_cycles       = 0u;
    perf_o->dma_b_cycles       = 0u;
    perf_o->config_cycles      = 0u;
    perf_o->load_weight_cycles = 0u;
    perf_o->compute_cycles     = 0u;
    perf_o->output_dma_cycles  = 0u;
    perf_o->total_cycles       = 0u;
    PERF_CTRL = PERF_START;
    total_start = tb_read_mcycle();

    // 一个逻辑矩阵行固定占NPU_ARRAY_DIM字节，而不是只搬运有效列数。
    phase_start = tb_read_mcycle();
    if (dma_copy_to_spm(a_spm_layout, A_SPM_BASE,
                        m * NPU_ARRAY_DIM) != 0) {
        return NPU_MATMUL_DMA_A_FAILED;
    }
    perf_o->dma_a_cycles = tb_read_mcycle() - phase_start;

    phase_start = tb_read_mcycle();
    if (dma_copy_to_spm(b_spm_layout, B_SPM_BASE,
                        k * NPU_ARRAY_DIM) != 0) {
        return NPU_MATMUL_DMA_B_FAILED;
    }
    perf_o->dma_b_cycles = tb_read_mcycle() - phase_start;

    // 当前CONFIG的arg0表示需要读取的A_SPM row数，也就是M维运行长度。
    phase_start = tb_read_mcycle();
    response = npu_config(m, NPU_MODE_WS);
    perf_o->config_cycles = tb_read_mcycle() - phase_start;
    if (response != 0u) {
        return NPU_MATMUL_CONFIG_FAILED;
    }

    // B_SPM每个row对应B的一个K维切片，因此需要装载K个row。
    phase_start = tb_read_mcycle();
    response = npu_load_weight(0u, k);
    perf_o->load_weight_cycles = tb_read_mcycle() - phase_start;
    if (response != 1u) {
        return NPU_MATMUL_LOAD_WEIGHT_FAILED;
    }

    // arg0=0：从A_SPM第0行开始读取M行；
    // arg1=0：顶层C_SPM行计数器从第0行开始写结果。
    // 指令返回时，response是所有有效输出的校验和。
    phase_start = tb_read_mcycle();
    *checksum_o = npu_compute(0u, 0u);
    perf_o->compute_cycles = tb_read_mcycle() - phase_start;
    // accelerator_ctl当前把错误标志编码到返回值bit31，但合法的32位
    // checksum也可能使用bit31（尤其是包含负数的矩阵）。因此这里不能
    // 单独依据bit31判断COMPUTE失败；有效参数下改由checksum和C_SPM
    // 逐元素结果共同判定。该接口歧义记录在回归说明文档中。

    // C_SPM为8个32位bank，一个逻辑结果行占8个word。
    phase_start = tb_read_mcycle();
    if (dma_copy_from_spm(C_SPM_BASE, c_spm_layout_o,
                          m * NPU_ARRAY_DIM * sizeof(int)) != 0) {
        return NPU_MATMUL_DMA_C_FAILED;
    }
    perf_o->output_dma_cycles = tb_read_mcycle() - phase_start;
    perf_o->total_cycles = tb_read_mcycle() - total_start;
    PERF_CTRL = PERF_STOP;
    perf_capture(&last_hw_perf);
    return NPU_MATMUL_OK;
}

static void print_cycles(const char *name, uint64_t cycles)
{
    tb_puts(name);
    if ((cycles >> 32) != 0u) {
        tb_print_hex((uint32_t)(cycles >> 32));
        tb_print_hex((uint32_t)cycles);
    } else {
        tb_print_dec((int)(uint32_t)cycles);
    }
    tb_putchar('\n');
}

static void print_cycle_value(uint64_t cycles)
{
    if ((cycles >> 32) != 0u) {
        tb_print_hex((uint32_t)(cycles >> 32));
        tb_putchar(':');
        tb_print_hex((uint32_t)cycles);
    } else {
        tb_print_dec((int)(uint32_t)cycles);
    }
}

static uint64_t perf_accounted_cycles(const npu_matmul_perf_t *perf)
{
    return perf->dma_a_cycles + perf->dma_b_cycles +
           perf->config_cycles + perf->load_weight_cycles +
           perf->compute_cycles + perf->output_dma_cycles;
}

static void print_perf_breakdown(const char *heading,
                                 const npu_matmul_perf_t *perf)
{
    uint64_t accounted = perf_accounted_cycles(perf);
    uint64_t overhead = perf->total_cycles >= accounted ?
                        perf->total_cycles - accounted : 0u;

    tb_puts(heading);
    tb_puts("  dma_a dma_b config load_weight compute dma_c overhead total:");
    print_cycle_value(perf->dma_a_cycles);       tb_putchar(' ');
    print_cycle_value(perf->dma_b_cycles);       tb_putchar(' ');
    print_cycle_value(perf->config_cycles);      tb_putchar(' ');
    print_cycle_value(perf->load_weight_cycles); tb_putchar(' ');
    print_cycle_value(perf->compute_cycles);     tb_putchar(' ');
    print_cycle_value(perf->output_dma_cycles);  tb_putchar(' ');
    print_cycle_value(overhead);                 tb_putchar(' ');
    print_cycle_value(perf->total_cycles);       tb_putchar('\n');
}

static void print_speedup(const char *name, uint64_t cpu_cycles,
                          uint64_t npu_cycles)
{
    uint32_t scaled;

    tb_puts(name);
    if ((cpu_cycles >> 32) != 0u || (npu_cycles >> 32) != 0u ||
        npu_cycles == 0u || cpu_cycles > 0x00418937u) {
        tb_puts("n/a\n");
        return;
    }

    scaled = ((uint32_t)cpu_cycles * 1000u) / (uint32_t)npu_cycles;
    tb_print_dec((int)(scaled / 1000u));
    tb_putchar('.');
    tb_print_dec((int)((scaled / 100u) % 10u));
    tb_print_dec((int)((scaled / 10u) % 10u));
    tb_print_dec((int)(scaled % 10u));
    tb_puts("x\n");
}

static void print_cpu_comparison(const npu_matmul_perf_t *perf)
{
    tb_puts("[CPU vs NPU] cpu_reference npu_compute npu_end_to_end:");
    print_cycle_value(perf->cpu_reference_cycles); tb_putchar(' ');
    print_cycle_value(perf->compute_cycles);       tb_putchar(' ');
    print_cycle_value(perf->total_cycles);         tb_putchar('\n');
    print_speedup("  compute-only speedup: ", perf->cpu_reference_cycles,
                  perf->compute_cycles);
    print_speedup("  end-to-end speedup: ", perf->cpu_reference_cycles,
                  perf->total_cycles);
}

static void print_hw_perf(const npu_hw_perf_t *p)
{
    tb_puts("[RTL PERF] task ctrl array dma rd_bytes wr_bytes:");
    print_cycle_value(p->task_cycles); tb_putchar(' ');
    print_cycle_value(p->controller_cycles); tb_putchar(' ');
    print_cycle_value(p->array_cycles); tb_putchar(' ');
    print_cycle_value(p->dma_cycles); tb_putchar(' ');
    print_cycle_value(p->read_bytes); tb_putchar(' ');
    print_cycle_value(p->write_bytes); tb_putchar('\n');
    tb_puts("[RTL AXI] ar_stall r_wait r_bp aw_stall w_stall b_wait b_bp errors:");
    print_cycle_value(p->ar_stall); tb_putchar(' ');
    print_cycle_value(p->r_wait); tb_putchar(' ');
    print_cycle_value(p->r_backpressure); tb_putchar(' ');
    print_cycle_value(p->aw_stall); tb_putchar(' ');
    print_cycle_value(p->w_stall); tb_putchar(' ');
    print_cycle_value(p->b_wait); tb_putchar(' ');
    print_cycle_value(p->b_backpressure); tb_putchar(' ');
    print_cycle_value(p->axi_errors); tb_putchar('\n');
    tb_puts("[RTL EVENTS] spm_req_stall spm_rsp_wait commands responses result_rows status:");
    print_cycle_value(p->spm_req_stall); tb_putchar(' ');
    print_cycle_value(p->spm_rsp_wait); tb_putchar(' ');
    print_cycle_value(p->commands); tb_putchar(' ');
    print_cycle_value(p->responses); tb_putchar(' ');
    print_cycle_value(p->result_writes); tb_putchar(' ');
    tb_print_hex(p->status); tb_putchar('\n');
}

static void accumulate_perf(npu_matmul_perf_t *total,
                            const npu_matmul_perf_t *sample)
{
    total->cpu_reference_cycles += sample->cpu_reference_cycles;
    total->dma_a_cycles       += sample->dma_a_cycles;
    total->dma_b_cycles       += sample->dma_b_cycles;
    total->config_cycles      += sample->config_cycles;
    total->load_weight_cycles += sample->load_weight_cycles;
    total->compute_cycles     += sample->compute_cycles;
    total->output_dma_cycles  += sample->output_dma_cycles;
    total->total_cycles       += sample->total_cycles;
}

typedef enum {
    PATTERN_ZERO,
    PATTERN_ONE,
    PATTERN_IDENTITY,
    PATTERN_POSITIVE_RAMP,
    PATTERN_SIGNED_RAMP,
    PATTERN_IMPULSE,
    PATTERN_RANDOM_SMALL
} matrix_pattern_e;

typedef struct {
    uint8_t m;
    uint8_t n;
    uint8_t k;
    uint8_t pattern;
    uint32_t seed;
} gemm_case_t;

// 固定seed的xorshift32，使每次仿真以及不同编译器下生成相同矩阵。
static uint32_t regression_prng(uint32_t *state)
{
    uint32_t value = *state;

    if (value == 0u)
        value = 0x6d2b79f5u;
    value ^= value << 13;
    value ^= value >> 17;
    value ^= value << 5;
    *state = value;
    return value;
}

static int8_t pattern_value(matrix_pattern_e pattern,
                            uint32_t row, uint32_t col,
                            uint32_t *random_state,
                            int is_matrix_b)
{
    uint32_t linear = row * NPU_ARRAY_DIM + col;

    switch (pattern) {
        case PATTERN_ZERO:
            return 0;
        case PATTERN_ONE:
            return 1;
        case PATTERN_IDENTITY:
            return row == col ? 1 : 0;
        case PATTERN_POSITIVE_RAMP:
            return (int8_t)(1u + ((linear + (is_matrix_b ? 3u : 0u)) % 7u));
        case PATTERN_SIGNED_RAMP:
            return (int8_t)((int)((linear * 5u +
                (is_matrix_b ? 2u : 0u)) %  9u) - 4);
        case PATTERN_IMPULSE:
            if (is_matrix_b)
                return (row == 0u || col == 0u) ? (int8_t)(col + 1u) : 0;
            return (row == 0u || col == 0u) ? (int8_t)(row + 1u) : 0;
        case PATTERN_RANDOM_SMALL:
        default:
            return (int8_t)((int)(regression_prng(random_state) %  9u) - 4);
    }
}

static void prepare_case(const gemm_case_t *test_case)
{
    uint32_t random_state = test_case->seed;

    for (uint32_t i = 0; i < NPU_MAX_ELEMENTS; ++i) {
        regression_a[i] = 0u;
        regression_b[i] = 0u;
        regression_c_readback[i] = (int)0x5a5a5a5a;
        regression_c_reference[i] = 0;
    }

    for (uint32_t row = 0; row < test_case->m; ++row) {
        for (uint32_t inner = 0; inner < test_case->k; ++inner) {
            int8_t value = pattern_value((matrix_pattern_e)test_case->pattern,
                                         row, inner, &random_state, 0);
            regression_a[row * NPU_ARRAY_DIM + inner] = (uint8_t)value;
        }
    }

    for (uint32_t inner = 0; inner < test_case->k; ++inner) {
        for (uint32_t col = 0; col < test_case->n; ++col) {
            int8_t value = pattern_value((matrix_pattern_e)test_case->pattern,
                                         inner, col, &random_state, 1);
            regression_b[inner * NPU_ARRAY_DIM + col] = (uint8_t)value;
        }
    }
}

static void print_case_header(uint32_t index, const gemm_case_t *test_case)
{
    tb_puts("[GEMM CASE] index M N K pattern seed:");
    tb_print_dec((int)index);
    tb_putchar(' ');
    tb_print_dec((int)test_case->m);
    tb_putchar(' ');
    tb_print_dec((int)test_case->n);
    tb_putchar(' ');
    tb_print_dec((int)test_case->k);
    tb_putchar(' ');
    tb_print_dec((int)test_case->pattern);
    tb_putchar(' ');
    tb_print_hex(test_case->seed);
    tb_putchar('\n');
}

static int run_gemm_case(uint32_t index, const gemm_case_t *test_case,
                         npu_matmul_perf_t *perf_o)
{
    uint32_t hardware_checksum;
    uint32_t reference_checksum;
    uint64_t cpu_start;
    uint64_t cpu_cycles;
    int status;

    print_case_header(index, test_case);
    prepare_case(test_case);

    cpu_start = tb_read_mcycle();
    reference_checksum = matmul_reference_matrix(
        regression_a, regression_b, test_case->m, test_case->n, test_case->k,
        regression_c_reference);
    cpu_cycles = tb_read_mcycle() - cpu_start;

    status = npu_matmul_ws(regression_a, regression_b,
                           test_case->m, test_case->n, test_case->k,
                           &hardware_checksum, regression_c_readback, perf_o);
    if (status != NPU_MATMUL_OK) {
        tb_puts("[FAIL] NPU command/DMA status:");
        tb_print_dec(status);
        tb_putchar('\n');
        return -1;
    }
    perf_o->cpu_reference_cycles = cpu_cycles;

    if (hardware_checksum != reference_checksum) {
        tb_puts("[FAIL] checksum hardware/reference:");
        tb_print_hex(hardware_checksum);
        tb_putchar(' ');
        tb_print_hex(reference_checksum);
        tb_putchar('\n');
        return -2;
    }

    // 比较完整的8-bank输出行，包括N之外本应为0的padding列。
    for (uint32_t row = 0; row < test_case->m; ++row) {
        for (uint32_t col = 0; col < NPU_ARRAY_DIM; ++col) {
            uint32_t position = row * NPU_ARRAY_DIM + col;
            if (regression_c_readback[position] !=
                regression_c_reference[position]) {
                tb_puts("[FAIL] row col hardware reference:");
                tb_print_dec((int)row);
                tb_putchar(' ');
                tb_print_dec((int)col);
                tb_putchar(' ');
                tb_print_dec(regression_c_readback[position]);
                tb_putchar(' ');
                tb_print_dec(regression_c_reference[position]);
                tb_putchar('\n');
                return -3;
            }
        }
    }

    tb_puts("[PASS] checksum / end-to-end cycles:");
    tb_print_hex(hardware_checksum);
    tb_putchar(' ');
    if (perf_o->total_cycles <= 0x7fffffffu)
        tb_print_dec((int)perf_o->total_cycles);
    else
        tb_print_hex((uint32_t)perf_o->total_cycles);
    tb_putchar('\n');
    print_perf_breakdown("[PERF]", perf_o);
    print_hw_perf(&last_hw_perf);
    print_cpu_comparison(perf_o);
    return 0;
}

int main(void)
{
    // 前半部分覆盖边界尺寸和特殊数据；最后多个固定seed随机case同时
    // 验证连续执行时clear、valid、C_SPM覆盖和DMA状态能否正确复位。
    static const gemm_case_t cases[] = {
        {1u, 1u, 1u, PATTERN_ZERO,          0x00000001u},
        {1u, 1u, 1u, PATTERN_ONE,           0x00000002u},
        {1u, 8u, 1u, PATTERN_POSITIVE_RAMP, 0x00000003u},
        {8u, 1u, 1u, PATTERN_IMPULSE,       0x00000004u},
        {1u, 1u, 8u, PATTERN_SIGNED_RAMP,   0x00000005u},
        {3u, 3u, 5u, PATTERN_POSITIVE_RAMP, 0x00000006u},
        {7u, 6u, 8u, PATTERN_SIGNED_RAMP,   0x00000007u},
        {8u, 8u, 8u, PATTERN_ZERO,          0x00000008u},
        {8u, 8u, 8u, PATTERN_ONE,           0x00000009u},
        {8u, 8u, 8u, PATTERN_IDENTITY,      0x0000000au},
        {2u, 7u, 3u, PATTERN_RANDOM_SMALL,  0x13579bdfu},
        {6u, 2u, 7u, PATTERN_RANDOM_SMALL,  0x2468ace1u},
        {5u, 5u, 5u, PATTERN_RANDOM_SMALL,  0xdeadbeefu},
        {8u, 8u, 8u, PATTERN_RANDOM_SMALL,  0x31415926u},
        {3u, 5u, 2u, PATTERN_RANDOM_SMALL,  0x27182818u},
        {3u, 5u, 2u, PATTERN_RANDOM_SMALL,  0x27182818u}
    };
    npu_matmul_perf_t npu_perf;
    npu_matmul_perf_t total_perf;
    uint64_t regression_start;
    int status;

    tb_puts("CV32E40X + DMA + NPU end-to-end test");

    total_perf.dma_a_cycles       = 0u;
    total_perf.cpu_reference_cycles = 0u;
    total_perf.dma_b_cycles       = 0u;
    total_perf.config_cycles      = 0u;
    total_perf.load_weight_cycles = 0u;
    total_perf.compute_cycles     = 0u;
    total_perf.output_dma_cycles  = 0u;
    total_perf.total_cycles       = 0u;

    status = dma_bidirectional_self_test();
    if (status != 0) {
        tb_puts("DMA main-memory/SPM bidirectional self-test failed");
        tb_print_dec(status);
        tb_putchar('\n');
        return 3;
    }
    tb_puts("DMA main-memory/SPM bidirectional self-test PASS");

    regression_start = tb_read_mcycle();
    for (uint32_t case_index = 0;
         case_index < sizeof(cases) / sizeof(cases[0]);
         ++case_index) {
        status = run_gemm_case(case_index, &cases[case_index], &npu_perf);
        if (status != 0) {
            tb_puts("GEMM regression stopped at case:");
            tb_print_dec((int)case_index);
            tb_putchar('\n');
            return 10 + (int)case_index;
        }
        accumulate_perf(&total_perf, &npu_perf);
    }

    tb_puts("GEMM regression PASS case-count / cycles:");
    tb_print_dec((int)(sizeof(cases) / sizeof(cases[0])));
    tb_putchar(' ');
    print_cycles("", tb_read_mcycle() - regression_start);
    print_perf_breakdown("GEMM phase-cycle totals", &total_perf);
    print_cpu_comparison(&total_perf);

    tb_puts("CV32E40X + DMA + NPU end-to-end test PASS");
    return 0;
}
