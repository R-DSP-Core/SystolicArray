// SPDX-License-Identifier: Apache-2.0

// V7：XIF控制64位2D DMA；V6分块布局、A双缓冲/批量搬运和OS长K。
// 每项任务对应一个N子矩阵，K方向部分和在C-SPM累加；复用缓冲区前等待读者完成。

#include "runtime.h"

typedef signed char int8_t;
#include "lenet5_weights.h"

#include "npu_dma_2d.h"

#define PERF_BASE      0x40000100u
#define PERF_CTRL      (*(volatile uint32_t *)(PERF_BASE + 0x00u))
#define PERF_START     0x1u
#define PERF_STOP      0x2u
#define PERF_TASK      0x08u
#define PERF_ARRAY     0x18u
#define PERF_DMA       0x20u
#define PERF_RD_BYTES  0x28u
#define PERF_WR_BYTES  0x30u
#define PERF_COMMANDS  0x80u
#define PERF_RESPONSES 0x88u
#define PERF_RESULT_WRITES 0x90u
#define PERF_AXI_ERRORS 0x98u

#define DMA_MEM_TO_SPM 0u
#define DMA_SPM_TO_MEM 1u

#define A_SPM_BASE     NPU_A_SPM_OFFSET
#define B_SPM_BASE     NPU_B_SPM_OFFSET
#define C_SPM_BASE     NPU_C_SPM_OFFSET
#define NPU_DIM        8u
#define SPM_ROWS       256u
#ifndef LENET_B_SPM_ROWS
#define LENET_B_SPM_ROWS 4096u
#endif
#define A_SLOT_ROWS    (SPM_ROWS/2u)
// ACC-full stalls now protect in-flight results. WS M is bounded by
// the contiguous A rows in one ping-pong half, rather than FIFO capacity.
#ifndef LENET_WS_MAX_M
#define LENET_WS_MAX_M A_SLOT_ROWS
#endif
#if LENET_WS_MAX_M == 0 || LENET_WS_MAX_M > A_SLOT_ROWS
#error "LENET_WS_MAX_M must fit one A-SPM ping-pong half"
#endif
// 独立构建可关闭各项软件优化，用于同一RTL上的分项对照。
#ifndef LENET_TASK_OVERLAP
#define LENET_TASK_OVERLAP 1
#endif
#ifndef LENET_FC_GROUPING
#define LENET_FC_GROUPING 1
#endif
#ifndef LENET_WS_BATCH_DMA
#define LENET_WS_BATCH_DMA 1
#endif
#ifndef LENET_CONV1_BATCH_DMA
#define LENET_CONV1_BATCH_DMA 0
#endif
#ifndef LENET_CONV2_BATCH_DMA
#define LENET_CONV2_BATCH_DMA LENET_WS_BATCH_DMA
#endif
#ifndef LENET_FAST_POSTPROCESS
#define LENET_FAST_POSTPROCESS 1
#endif

#define NPU_MODE_OS    0u
#define NPU_MODE_WS    1u
// Measured policy: convolution uses WS; fully connected uses OS long-K.
// A global override remains available for controlled OS/WS comparisons.
#ifdef LENET_DATAFLOW
#define LENET_DEFAULT_CONV_DATAFLOW LENET_DATAFLOW
#define LENET_DEFAULT_FC_DATAFLOW LENET_DATAFLOW
#else
#define LENET_DEFAULT_CONV_DATAFLOW NPU_MODE_WS
#define LENET_DEFAULT_FC_DATAFLOW NPU_MODE_OS
#endif
// Each operator can also override its own measured default independently.
#ifndef LENET_CONV1_DATAFLOW
#define LENET_CONV1_DATAFLOW LENET_DEFAULT_CONV_DATAFLOW
#endif
#ifndef LENET_CONV2_DATAFLOW
#define LENET_CONV2_DATAFLOW LENET_DEFAULT_CONV_DATAFLOW
#endif
#ifndef LENET_FC1_DATAFLOW
#define LENET_FC1_DATAFLOW LENET_DEFAULT_FC_DATAFLOW
#endif
#ifndef LENET_FC2_DATAFLOW
#define LENET_FC2_DATAFLOW LENET_DEFAULT_FC_DATAFLOW
#endif
#ifndef LENET_FC3_DATAFLOW
#define LENET_FC3_DATAFLOW LENET_DEFAULT_FC_DATAFLOW
#endif
#define LENET_VALID_DATAFLOW(f) ((f) == NPU_MODE_OS || (f) == NPU_MODE_WS)
#if !LENET_VALID_DATAFLOW(LENET_CONV1_DATAFLOW) || \
    !LENET_VALID_DATAFLOW(LENET_CONV2_DATAFLOW) || \
    !LENET_VALID_DATAFLOW(LENET_FC1_DATAFLOW) || \
    !LENET_VALID_DATAFLOW(LENET_FC2_DATAFLOW) || \
    !LENET_VALID_DATAFLOW(LENET_FC3_DATAFLOW)
#error "Dataflow must be OS=0 or WS=1"
#endif
#ifndef LENET_LAYER_PROFILE
#define LENET_LAYER_PROFILE 0
#endif
#if LENET_LAYER_PROFILE
static uint64_t layer_cycles[5];
#define LAYER_BEGIN() uint64_t layer_start=tb_read_mcycle(); PROFILE_LAYER_BEGIN()
#define LAYER_END(i) do { layer_cycles[i]=tb_read_mcycle()-layer_start; PROFILE_LAYER_END(i); } while (0)
#define LAYER_RESTART() do { layer_start=tb_read_mcycle(); PROFILE_LAYER_BEGIN(); } while (0)
#else
#define LAYER_BEGIN() ((void)0)
#define LAYER_END(i) ((void)0)
#define LAYER_RESTART() ((void)0)
#endif

// Validation builds may increase input amplitude; normal benchmark uses scale 1.
#ifndef LENET_INPUT_SCALE
#define LENET_INPUT_SCALE 1
#endif

// Enable only when detailed software profiling is explicitly needed.
#ifndef LENET_DIAGNOSTICS
#define LENET_DIAGNOSTICS 0
#endif
#if LENET_DIAGNOSTICS
#define PROFILE_BEGIN() uint64_t profile_start = tb_read_mcycle()
#define PROFILE_RESET() (profile_start = tb_read_mcycle())
#define PROFILE_ADD(counter) ((counter) += tb_read_mcycle() - profile_start)
#define PROFILE_COUNT(statement) do { statement; } while (0)
#else
#define PROFILE_BEGIN() ((void)0)
#define PROFILE_RESET() ((void)0)
#define PROFILE_ADD(counter) ((void)0)
#define PROFILE_COUNT(statement) ((void)0)
#endif

static int8_t input_image[28u * 28u] __attribute__((aligned(8)));
static int8_t conv1_cpu[24u * 24u * 6u];
static int8_t conv1_npu[24u * 24u * 6u];
static int8_t pool1_cpu[12u * 12u * 6u];
static int8_t pool1_npu[12u * 12u * 6u] __attribute__((aligned(8)));
static int8_t conv2_cpu[8u * 8u * 16u];
static int8_t conv2_npu[8u * 8u * 16u];
static int8_t pool2_cpu[4u * 4u * 16u];
static int8_t pool2_npu[4u * 4u * 16u] __attribute__((aligned(8)));
static int8_t fc1_cpu[120], fc1_npu[120] __attribute__((aligned(8)));
static int8_t fc2_cpu[84], fc2_npu[84] __attribute__((aligned(8)));
static int fc3_cpu[10], fc3_npu[10];

// 一个C区域的连续卷积窗口，供同一输入的多个输出通道组复用。
#define CONV_PACK_BYTES (64u * 152u)
static int8_t conv_windows[CONV_PACK_BYTES] __attribute__((aligned(64)));
// 历史独立算子测试也引用此工作区。
#define input_cache conv_windows
static uint32_t conv_offsets[150];
static int tile_c[SPM_ROWS * NPU_DIM] __attribute__((aligned(64)));
#if LENET_DIAGNOSTICS
static uint64_t tile_compute_cycles, tile_dma_cycles, tile_command_cycles;
static uint32_t tile_count, result_row_count;
static uint32_t bias_load_count, result_read_count, weight_load_count;
static uint64_t weight_prepare_cycles, input_pack_cycles, postprocess_cycles;
static uint32_t dma_transfers, dma_in_bytes, dma_out_bytes;

static uint64_t read_perf64(uint32_t offset)
{
    volatile uint32_t *p = (volatile uint32_t *)(PERF_BASE + offset);
    uint32_t lo = p[0];
    uint32_t hi = p[1];
    return ((uint64_t)hi << 32) | lo;
}

#endif

// 诊断构建按层记录互不嵌套的CPU耗时，正式基准不执行这些计时。
#if LENET_LAYER_PROFILE && LENET_DIAGNOSTICS
static uint64_t profile_before[6], layer_parts[5][6], pool_cycles[2];
static void profile_layer_begin(void)
{
    profile_before[0]=input_pack_cycles; profile_before[1]=tile_dma_cycles;
    profile_before[2]=tile_command_cycles; profile_before[3]=tile_compute_cycles;
    profile_before[4]=weight_prepare_cycles; profile_before[5]=postprocess_cycles;
}
static void profile_layer_end(uint32_t layer)
{
    layer_parts[layer][0]=input_pack_cycles-profile_before[0];
    layer_parts[layer][1]=tile_dma_cycles-profile_before[1];
    layer_parts[layer][2]=tile_command_cycles-profile_before[2];
    layer_parts[layer][3]=tile_compute_cycles-profile_before[3];
    layer_parts[layer][4]=weight_prepare_cycles-profile_before[4];
    layer_parts[layer][5]=postprocess_cycles-profile_before[5];
}
#define PROFILE_LAYER_BEGIN() profile_layer_begin()
#define PROFILE_LAYER_END(i) profile_layer_end(i)
#define PROFILE_POOL(i, statement) do { uint64_t t=tb_read_mcycle(); statement; pool_cycles[i]=tb_read_mcycle()-t; } while (0)
#else
#define PROFILE_LAYER_BEGIN() ((void)0)
#define PROFILE_LAYER_END(i) ((void)0)
#define PROFILE_POOL(i, statement) do { statement; } while (0)
#endif

// 配置、提交和等待分离；主存地址完整保留，SPM使用内部20位字节地址。
// 不隐式等待计算：调用方在使用输入、复用缓冲区及搬出结果时管理依赖。
static int queue_dma_2d(uint32_t mem_addr, uint32_t spm_addr,
                        uint32_t row_bytes, uint32_t rows, uint32_t stride_bytes,
                        uint32_t direction, uint32_t transposed)
{
    if (!row_bytes || !rows || row_bytes>65535u || rows>65535u ||
        ((mem_addr|spm_addr|row_bytes|stride_bytes)&7u)) return -1;
    if (dma_addr(mem_addr,spm_addr,direction,transposed) ||
        dma_size(row_bytes,rows,stride_bytes) || dma_submit()) return -1;
    PROFILE_COUNT(dma_transfers++);
    PROFILE_COUNT(if (direction==DMA_MEM_TO_SPM) dma_in_bytes+=row_bytes*rows;
                  else dma_out_bytes+=row_bytes*rows);
    return 0;
}

static int finish_dma(void)
{
    PROFILE_BEGIN();
    uint32_t status=dma_wait();
    PROFILE_ADD(tile_dma_cycles);
    return status ? -1 : 0;
}

// 连续块作为一行搬运；OS的A块按每行8字节自动旋转，无需CPU逐行移位。
static int dma_start(uint32_t direction, uint32_t source,
                     uint32_t destination, uint32_t bytes, uint32_t transposed)
{
    uint32_t mem_addr=direction==DMA_MEM_TO_SPM ? source : destination;
    uint32_t spm_addr=direction==DMA_MEM_TO_SPM ? destination : source;
    return queue_dma_2d(mem_addr,spm_addr,transposed ? 8u : bytes,
                        transposed ? bytes/8u : 1u,transposed ? 8u : bytes,
                        direction,transposed);
}

static int dma_mvin(const void *source, uint32_t destination, uint32_t bytes)
{
    if (dma_start(DMA_MEM_TO_SPM,(uint32_t)source,destination,bytes,0u)) return -1;
    return finish_dma();
}

static int dma_mvout(uint32_t source, void *destination, uint32_t bytes)
{
    if (dma_start(DMA_SPM_TO_MEM,source,(uint32_t)destination,bytes,0u)) return -1;
    return finish_dma();
}

// V5 operands: A byte offset, B INT8 element/byte offset, ACC row index.
// DMA使用独立SPM字节地址；计算指令的ACC仍使用row索引。
static inline uint32_t npu_addr(uint32_t packed_ab, uint32_t mode_acc)
{
    uint32_t response;
    __asm__ volatile (".insn r CUSTOM_0, 0, 0, %0, %1, %2"
        : "=r" (response) : "r" (packed_ab), "r" (mode_acc) : "memory");
    return response;
}

static inline uint32_t npu_size(uint32_t packed_mn, uint32_t k)
{
    uint32_t response;
    __asm__ volatile (".insn r CUSTOM_0, 0, 1, %0, %1, %2"
        : "=r" (response) : "r" (packed_mn), "r" (k) : "memory");
    return response;
}

static inline uint32_t npu_submit(uint32_t is_clear)
{
    uint32_t response;
    __asm__ volatile (".insn r CUSTOM_0, 0, 2, %0, %1, x0"
        : "=r" (response) : "r" (is_clear) : "memory");
    return response;
}

static inline uint32_t npu_wait(void)
{
    uint32_t response;
    // CPU写回级现已正确处理XIF反压，无需用额外访存屏障隔离WAIT。
    __asm__ volatile (".insn r CUSTOM_0, 0, 3, %0, x0, x0"
        : "=r" (response) : : "memory");
    return response;
}

static uint32_t cached_ab, cached_mode_acc, cached_mn, cached_k;
static uint32_t address_valid, size_valid, clear_next_task;

static int submit_tile(uint32_t a_row, uint32_t b_row, uint32_t c_row,
                       uint32_t m, uint32_t n, uint32_t k, uint32_t dataflow)
{
    if (!m || m > (dataflow == NPU_MODE_WS ? LENET_WS_MAX_M : 8u) ||
        !n || n > 8u || !k ||
        (dataflow == NPU_MODE_WS && k > 8u) ||
        a_row + (dataflow == NPU_MODE_OS ? ((k+7u)&~7u) : m) > SPM_ROWS ||
        b_row + k > LENET_B_SPM_ROWS || c_row + m > SPM_ROWS)
        return -1;
    uint32_t ab = ((b_row * 8u) << 16) | (a_row * 8u);
    uint32_t mode_acc = (dataflow << 31) | c_row;
    uint32_t mn = m | (n << 16);
    PROFILE_BEGIN();
    if (!address_valid || ab != cached_ab || mode_acc != cached_mode_acc) {
        if (npu_addr(ab, mode_acc)) return -2;
        cached_ab = ab; cached_mode_acc = mode_acc; address_valid = 1u;
    }
    if (!size_valid || mn != cached_mn || k != cached_k) {
        if (npu_size(mn, k)) return -3;
        cached_mn = mn; cached_k = k; size_valid = 1u;
    }
    // 每个算子首次提交清空，后续保留双缓冲状态；不清除ACC中的偏置和部分和。
    if (npu_submit(LENET_TASK_OVERLAP ? clear_next_task : 1u)) return -4;
    clear_next_task=0u;
    PROFILE_ADD(tile_command_cycles);
    PROFILE_COUNT(tile_count++);
    PROFILE_COUNT(result_row_count += m);
    return 0;
}

static int finish_batch(void)
{
    PROFILE_BEGIN();
    uint32_t status = npu_wait();
    PROFILE_ADD(tile_compute_cycles);
    return status ? -5 : 0;
}

static int8_t quantize_relu(int value, uint32_t shift)
{
    if (value <= 0)
        return 0;
    value >>= shift;
    if (value > 127)
        value = 127;
    return (int8_t)value;
}



// 卷积常用6/8列展开，避免每个输出元素都执行短循环的地址和分支控制。
static inline void store_conv_output(int8_t *destination, const int *source,
                                     uint32_t n, uint32_t shift)
{
    if (LENET_FAST_POSTPROCESS && (n==6u || n==8u)) {
        destination[0]=quantize_relu(source[0],shift);
        destination[1]=quantize_relu(source[1],shift);
        destination[2]=quantize_relu(source[2],shift);
        destination[3]=quantize_relu(source[3],shift);
        destination[4]=quantize_relu(source[4],shift);
        destination[5]=quantize_relu(source[5],shift);
        if (n==8u) {
            destination[6]=quantize_relu(source[6],shift);
            destination[7]=quantize_relu(source[7],shift);
        }
    } else {
        for (uint32_t c=0; c<n; ++c) destination[c]=quantize_relu(source[c],shift);
    }
}

// CPU and NPU consume exactly the same offline, group-major INT8 constants.
// No weight generation or repacking occurs in either inference path.
static __attribute__((noinline)) void conv_cpu_cached(
    const int8_t *input, int8_t *output, uint32_t in_w, uint32_t in_c,
    uint32_t kernel, uint32_t out_c, uint32_t layer, uint32_t shift)
{
    uint32_t out_w=in_w-kernel+1u, k_total=kernel*kernel*in_c;
    for (uint32_t k=0;k<k_total;k++) {
        uint32_t q=k/in_c;
        conv_offsets[k]=((q/kernel)*in_w+q%kernel)*in_c+k%in_c;
    }
    for (uint32_t n0=0;n0<out_c;n0+=NPU_DIM) {
        uint32_t n=out_c-n0;
        if (n>NPU_DIM) n=NPU_DIM;
        const lenet_weights_t *model = &lenet_weights[layer-1u];
        const int8_t *group_weights = model->data+(n0/8u)*model->padded_k*8u;
        for (uint32_t y=0;y<out_w;y++)
            for (uint32_t x=0;x<out_w;x++) {
                const int8_t *pixel=input+(y*in_w+x)*in_c;
                for (uint32_t c=0;c<n;c++) {
                    int sum=model->bias[n0+c];
                    for (uint32_t k=0;k<k_total;k++)
                        sum+=pixel[conv_offsets[k]]*group_weights[k*NPU_DIM+c];
                    output[(y*out_w+x)*out_c+n0+c]=quantize_relu(sum,shift);
                }
            }
    }
}

static __attribute__((noinline)) void dense_cpu_cached(
    const int8_t *input, int8_t *output, int *logits, uint32_t in_n,
    uint32_t out_n, uint32_t layer, uint32_t shift, uint32_t final)
{
    for (uint32_t n0=0;n0<out_n;n0+=NPU_DIM) {
        uint32_t n=out_n-n0;
        if (n>NPU_DIM) n=NPU_DIM;
        const lenet_weights_t *model = &lenet_weights[layer-1u];
        const int8_t *group_weights = model->data+(n0/8u)*model->padded_k*8u;
        for (uint32_t c=0;c<n;c++) {
            int sum=model->bias[n0+c];
            for (uint32_t k=0;k<in_n;k++)
                sum+=input[k]*group_weights[k*NPU_DIM+c];
            if (final) logits[n0+c]=sum;
            else output[n0+c]=quantize_relu(sum,shift);
        }
    }
}

// 多个8通道权重组可共同驻留B-SPM，容量由LENET_B_SPM_ROWS决定。
static int cache_weight_groups(uint32_t layer, uint32_t n0, uint32_t out_n,
                               uint32_t groups, uint32_t k0, uint32_t count)
{
    uint32_t padded = (count+7u)&~7u;
    const lenet_weights_t *model = &lenet_weights[layer-1u];
    if (!count || groups*padded > LENET_B_SPM_ROWS || (n0&7u) ||
        k0+count > model->k || out_n != model->n ||
        n0+8u*(groups-1u) >= out_n) return -6;
    PROFILE_BEGIN();
    const int8_t *source = model->data+(n0/8u)*model->padded_k*8u+k0*8u;
    PROFILE_ADD(weight_prepare_cycles);
    if (!k0 && padded == model->padded_k) {
        // Full K groups are contiguous: DMA directly from the model region.
        if (dma_mvin(source, B_SPM_BASE, groups*padded*8u)) return -7;
    } else {
        // 各N组间保留原始K跨度，2D任务一次搬完，SPM中紧密存放。
        if (queue_dma_2d((uint32_t)source,B_SPM_BASE,padded*8u,groups,
                          model->padded_k*8u,DMA_MEM_TO_SPM,0u) || finish_dma()) return -7;
    }
    PROFILE_COUNT(weight_load_count++);
    return 0;
}

// 每个窗口按原图顺序展开。每行是连续的HWC像素，DMA负责取K段和bank旋转。
static void prepare_windows(const int8_t *input, uint32_t in_w, uint32_t in_c,
                            uint32_t kernel, uint32_t position, uint32_t rows,
                            uint32_t stride)
{
    PROFILE_BEGIN();
    const uint32_t out_w=in_w-kernel+1u;
    const uint32_t width=kernel*in_c;
    uint32_t x=position%out_w;
    const int8_t *pixel=input+((position/out_w)*in_w+x)*in_c;
    for (uint32_t r=0; r<rows; ++r) {
        int8_t *window=conv_windows+r*stride;
        for (uint32_t y=0; y<kernel; ++y) {
            const int8_t *line=pixel+y*in_w*in_c;
            if (width==5u) __builtin_memcpy(window+y*width,line,5u);
            else if (width==30u && in_c==6u) {
                // Pool1 pixels and packed kernel rows both start on halfwords.
                int8_t *dst = __builtin_assume_aligned(window + y * 30u, 2);
                const int8_t *src = __builtin_assume_aligned(line, 2);
#if defined(__clang__)
                __builtin_memcpy_inline(dst, src, 30u);
#else
#pragma GCC unroll 15
                for (uint32_t offset = 0; offset < 30u; offset += 2u)
                    __builtin_memcpy(dst + offset, src + offset, 2u);
#endif
            } else for (uint32_t i=0;i<width;++i) window[y*width+i]=line[i];
        }
        pixel+=in_c;
        if (++x==out_w) {
            x=0;
            pixel+=(kernel-1u)*in_c;
        }
    }
    PROFILE_ADD(input_pack_cycles);
}

static int load_window_rows(uint32_t k, uint32_t m, uint32_t rows,
                            uint32_t stride, uint32_t spm_row, uint32_t rotate)
{
    return queue_dma_2d((uint32_t)(conv_windows+m*stride+k),
                        A_SPM_BASE+spm_row*8u,8u,rows,stride,DMA_MEM_TO_SPM,rotate);
}

// 一次搬满A-SPM，随后连续提交所有已就绪的小任务。
static int conv_ws_batch(uint32_t c_rows, uint32_t k_total, uint32_t n)
{
    uint32_t total=((k_total+7u)/8u)*c_rows;
    for (uint32_t base=0; base<total; ) {
        uint32_t batch=total-base;
        if (batch>SPM_ROWS) batch=SPM_ROWS;
        for (uint32_t offset=0; offset<batch; ) {
            uint32_t m=(base+offset)%c_rows;
            uint32_t k=(base+offset)/c_rows*8u;
            uint32_t rows=c_rows-m;
            if (rows>batch-offset) rows=batch-offset;
            if (load_window_rows(k,m,rows,(k_total+7u)&~7u,offset,0u)) return -9;
            offset+=rows;
        }
        if (finish_dma()) return -9;
        for (uint32_t offset=0; offset<batch; ) {
            uint32_t k=((base+offset)/c_rows)*8u;
            uint32_t m=(base+offset)%c_rows;
            uint32_t rows=c_rows-m;
            if (rows>LENET_WS_MAX_M) rows=LENET_WS_MAX_M;
            if (rows>batch-offset) rows=batch-offset;
            uint32_t count=k_total-k;
            if (count>8u) count=8u;
            int status=submit_tile(offset,k,m,rows,n,count,NPU_MODE_WS);
            if (status) return status;
            offset+=rows;
        }
        if (finish_batch()) return -10;
        base+=batch;
    }
    return 0;
}

// 主存已备好全部K块，只需维护两个SPM半区的读者生命周期。
static int conv_ws_cached(uint32_t c_rows, uint32_t k_total, uint32_t n, uint32_t window_stride)
{
    uint32_t k=0u, m=0u, slot=0u, pending[2]={0u,0u};
    uint32_t rows=c_rows<LENET_WS_MAX_M ? c_rows : LENET_WS_MAX_M;
    if (load_window_rows(0,0,rows,window_stride,0,0)) return -9;
    for (;;) {
        uint32_t next_m=m+rows, next_k=k, next_slot=slot^1u;
        if (next_m==c_rows) { next_m=0u; next_k+=8u; }
        uint32_t has_next=next_k<k_total;
        uint32_t next_rows=c_rows-next_m;
        if (next_rows>LENET_WS_MAX_M) next_rows=LENET_WS_MAX_M;
        if (finish_dma()) return -9;
        if (has_next && !pending[next_slot] &&
            load_window_rows(next_k,next_m,next_rows,window_stride,next_slot*A_SLOT_ROWS,0)) return -9;
        uint32_t count=k_total-k;
        if (count>8u) count=8u;
        int status=submit_tile(slot*A_SLOT_ROWS,k,m,rows,n,count,NPU_MODE_WS);
        if (status) return status;
        pending[slot]=1u;
        if (!has_next) return finish_batch();
        if (pending[next_slot]) {
            // 当前任务已经入队，再等待旧读者结束，随后才允许覆盖该SPM半区。
            if (finish_batch()) return -10;
            pending[0]=pending[1]=0u;
            if (load_window_rows(next_k,next_m,next_rows,window_stride,next_slot*A_SLOT_ROWS,0)) return -9;
        }
        k=next_k; m=next_m; slot=next_slot; rows=next_rows;
    }
}

// 权重按N组驻留，主存窗口按M行连续保存，DMA根据数据流生成A-SPM布局。
static int conv_npu(const int8_t *input, int8_t *output,
                    uint32_t in_w, uint32_t in_c,
                    uint32_t kernel, uint32_t out_c,
                    uint32_t layer, uint32_t shift, uint32_t dataflow)
{
    clear_next_task=1u;
    uint32_t out_w = in_w-kernel+1u, positions = out_w*out_w;
    uint32_t k_total = kernel*kernel*in_c;
    if (!out_c || !k_total || k_total>150u) return -1;
    uint32_t stride=(k_total+7u)&~7u;
    uint32_t packed_position=~0u, packed_rows=0u;
    for (uint32_t n0 = 0; n0 < out_c; n0 += 8u) {
        uint32_t n = out_c-n0;
        if (n > 8u) n = 8u;

        // Keep the full one-N-tile B matrix resident. A is streamed one
        // K tile at a time, so adjacent M tiles occupy consecutive rows.
        {
            int status=cache_weight_groups(layer,n0,out_c,1u,0u,k_total);
            if (status) return status;
        }
        const int *bias_row = lenet_weights[layer-1u].bias + n0;
        for (uint32_t m_base = 0; m_base < positions; m_base += SPM_ROWS) {
            uint32_t c_rows = positions-m_base;
            if (c_rows > SPM_ROWS) c_rows = SPM_ROWS;
            if (queue_dma_2d((uint32_t)bias_row,C_SPM_BASE,32u,c_rows,0u,
                             DMA_MEM_TO_SPM,0u) || finish_dma()) return -8;
            PROFILE_COUNT(bias_load_count++);
            if (c_rows*stride>CONV_PACK_BYTES) return -9;
            if (packed_position!=m_base || packed_rows!=c_rows) {
                prepare_windows(input,in_w,in_c,kernel,m_base,c_rows,stride);
                packed_position=m_base;
                packed_rows=c_rows;
            }
            if (dataflow==NPU_MODE_WS) {
                uint32_t batch=layer==1u ? LENET_CONV1_BATCH_DMA : LENET_CONV2_BATCH_DMA;
                int status=batch ? conv_ws_batch(c_rows,k_total,n) :
                                   conv_ws_cached(c_rows,k_total,n,stride);
                if (status) return status;
            } else {
                // 一个OS任务处理完整K。每个K段取至多8个窗口，由DMA逐行旋转。
                for (uint32_t m=0; m<c_rows; m+=8u) {
                    uint32_t rows=c_rows-m<8u ? c_rows-m : 8u;
                    for (uint32_t k=0; k<k_total; k+=8u)
                        if (load_window_rows(k,m,rows,stride,k,1u)) return -9;
                    if (finish_dma() || submit_tile(0,0,m,rows,n,k_total,NPU_MODE_OS) ||
                        finish_batch()) return -10;
                }
            }
            if (dma_mvout(C_SPM_BASE,tile_c,c_rows*32u)) return -11;
            PROFILE_COUNT(result_read_count++);
            PROFILE_BEGIN();
            int8_t *destination=output+m_base*out_c+n0;
            for (uint32_t r=0; r<c_rows; ++r) {
                store_conv_output(destination,tile_c+r*8u,n,shift);
                destination+=out_c;
            }
            PROFILE_ADD(postprocess_cycles);
        }
    }
    return 0;
}

static void avg_pool(const int8_t *input, int8_t *output,
                     uint32_t in_w, uint32_t channels)
{
    uint32_t out_w = in_w / 2u;
    for (uint32_t y = 0; y < out_w; ++y)
        for (uint32_t x = 0; x < out_w; ++x)
            for (uint32_t c = 0; c < channels; ++c) {
                int sum = input[((2u*y) * in_w + 2u*x) * channels + c] +
                          input[((2u*y) * in_w + 2u*x + 1u) * channels + c] +
                          input[((2u*y + 1u) * in_w + 2u*x) * channels + c] +
                          input[((2u*y + 1u) * in_w + 2u*x + 1u) * channels + c];
                output[(y * out_w + x) * channels + c] = (int8_t)(sum / 4);
            }
}



// FC直接从上层的INT8输出读取。WS按8字节紧排；OS每个K块只用第0行。
static int load_dense_input(const int8_t *input, uint32_t size, uint32_t flow)
{
    uint32_t full=size&~7u;
    if (flow==NPU_MODE_WS && full && dma_mvin(input,A_SPM_BASE,full)) return -1;
    if (flow==NPU_MODE_OS)
        for (uint32_t k=0; k<full; k+=8u)
            if (dma_start(DMA_MEM_TO_SPM,(uint32_t)(input+k),A_SPM_BASE+k*8u,8u,0u)) return -1;
    if (full<size) {
        // DMA最小搬运8字节，避免读取源数组末尾以外的字节。
        int8_t tail[8] __attribute__((aligned(8)))={0};
        for (uint32_t i=full;i<size;++i) tail[i-full]=input[i];
        return dma_mvin(tail,A_SPM_BASE+(flow==NPU_MODE_OS ? full*8u : full),8u);
    }
    return flow==NPU_MODE_OS ? finish_dma() : 0;
}

static int dense_npu(const int8_t *input, int8_t *output, int *logits,
                     uint32_t in_n, uint32_t out_n,
                     uint32_t layer, uint32_t shift, uint32_t final, uint32_t dataflow)
{
    clear_next_task=1u;
    uint32_t padded = (in_n+7u)&~7u;
    if (!in_n || padded > SPM_ROWS) return -1;
    if (load_dense_input(input,in_n,dataflow)) return -12;
    // Submit one N tile at a time: B's K tiles are then contiguous in V6.
    // 每项任务仍只计算一个N块；容量允许时让多个N块分别连续驻留B-SPM，
    // 可批量提交，且不要求硬件支持跨N步长。
    const uint32_t group_capacity = LENET_FC_GROUPING ? LENET_B_SPM_ROWS/padded : 1u;
    for (uint32_t n0 = 0; n0 < out_n; ) {
        uint32_t groups = (out_n-n0+7u)/8u;
        if (groups > group_capacity) groups = group_capacity;
        int status = cache_weight_groups(layer,n0,out_n,groups,0u,in_n);
        if (status) return status;
        const int *bias = lenet_weights[layer-1u].bias + n0;
        if (dma_mvin(bias,C_SPM_BASE,groups*32u)) return -13;
        PROFILE_COUNT(bias_load_count++);
        for (uint32_t g = 0; g < groups; ++g) {
            uint32_t n = out_n-n0-g*8u;
            if (n > 8u) n = 8u;
            if (dataflow == NPU_MODE_OS) {
                status=submit_tile(0u,g*padded,g,1u,n,in_n,dataflow);
                if (status) return status;
            } else {
                for (uint32_t k0=0; k0<in_n; k0+=8u) {
                    uint32_t k=in_n-k0;
                    if (k > 8u) k=8u;
                    status=submit_tile(k0/8u,g*padded+k0,g,1u,n,k,dataflow);
                    if (status) return status;
                }
            }
        }
        if (finish_batch()) return -14;
        if (dma_mvout(C_SPM_BASE,tile_c,groups*32u)) return -15;
        PROFILE_COUNT(result_read_count++);
        PROFILE_BEGIN();
        for (uint32_t g = 0; g < groups; ++g) {
            uint32_t n = out_n-n0-g*8u;
            if (n > 8u) n = 8u;
            for (uint32_t c = 0; c < n; ++c) {
                uint32_t out = n0+g*8u+c;
                if (final) logits[out] = tile_c[g*8u+c];
                else output[out] = quantize_relu(tile_c[g*8u+c],shift);
            }
        }
        PROFILE_ADD(postprocess_cycles);
        n0 += groups*8u;
    }
    return 0;
}

static void print_text(const char *text)
{
    while (*text != '\0')
        tb_putchar(*text++);
}

static __attribute__((noinline)) void print_u32_line(const char *label, uint32_t value)
{
    print_text(label);
    tb_putchar(' ');
    tb_print_dec((int)value);
    tb_putchar('\n');
}

static void print_speedup(uint64_t cpu, uint64_t npu)
{
    uint32_t cpu32 = (uint32_t)cpu;
    uint32_t npu32 = (uint32_t)npu;
    uint32_t ratio_milli = 0u;
    if (npu32 && npu32 <= 0x19999999u) {
        ratio_milli = cpu32 / npu32;
        uint32_t remainder = cpu32 % npu32;
        for (uint32_t digit = 0; digit < 3u; ++digit) {
            remainder *= 10u;
            ratio_milli = ratio_milli * 10u + remainder / npu32;
            remainder %= npu32;
        }
    }
    print_text("  CPU/NPU speedup (higher is better): ");
    tb_print_dec((int)(ratio_milli / 1000u));
    tb_putchar('.');
    if ((ratio_milli % 1000u) < 100u) tb_putchar('0');
    if ((ratio_milli % 1000u) < 10u) tb_putchar('0');
    tb_print_dec((int)(ratio_milli % 1000u));
    tb_putchar('x');
    tb_putchar('\n');
}

// Each entry executes its own full data dependency chain. No CPU/NPU
// interleaving, per-layer checks, timer reads or UART prints inside these calls.
static __attribute__((noinline)) void run_cpu_network(void)
{
    conv_cpu_cached(input_image, conv1_cpu, 28u, 1u, 5u, 6u, 1u, 4u);
    avg_pool(conv1_cpu, pool1_cpu, 24u, 6u);
    conv_cpu_cached(pool1_cpu, conv2_cpu, 12u, 6u, 5u, 16u, 2u, 7u);
    avg_pool(conv2_cpu, pool2_cpu, 8u, 16u);
    dense_cpu_cached(pool2_cpu, fc1_cpu, 0, 256u, 120u, 3u, 7u, 0u);
    dense_cpu_cached(fc1_cpu, fc2_cpu, 0, 120u, 84u, 4u, 7u, 0u);
    dense_cpu_cached(fc2_cpu, 0, fc3_cpu, 84u, 10u, 5u, 0u, 1u);
}

static __attribute__((noinline)) int run_npu_network(void)
{
    address_valid = 0u; size_valid = 0u;
    LAYER_BEGIN();
    int status = conv_npu(input_image, conv1_npu, 28u, 1u, 5u, 6u, 1u, 4u,
                          LENET_CONV1_DATAFLOW);
    LAYER_END(0);
    if (status) return status;
    PROFILE_POOL(0,avg_pool(conv1_npu, pool1_npu, 24u, 6u));
    LAYER_RESTART();
    status = conv_npu(pool1_npu, conv2_npu, 12u, 6u, 5u, 16u, 2u, 7u,
                     LENET_CONV2_DATAFLOW);
    LAYER_END(1);
    if (status) return status;
    PROFILE_POOL(1,avg_pool(conv2_npu, pool2_npu, 8u, 16u));
    LAYER_RESTART();
    status = dense_npu(pool2_npu, fc1_npu, 0, 256u, 120u, 3u, 7u, 0u,
                      LENET_FC1_DATAFLOW);
    LAYER_END(2);
    if (status) return status;
    LAYER_RESTART();
    status = dense_npu(fc1_npu, fc2_npu, 0, 120u, 84u, 4u, 7u, 0u,
                      LENET_FC2_DATAFLOW);
    LAYER_END(3);
    if (status) return status;
    LAYER_RESTART();
    status = dense_npu(fc2_npu, 0, fc3_npu, 84u, 10u, 5u, 0u, 1u,
                      LENET_FC3_DATAFLOW);
    LAYER_END(4);
    return status;
}

int main(void)
{
    for (uint32_t i = 0; i < 28u * 28u; ++i) {
        int value = ((int)((i * 13u + i / 7u) % 17u) - 8) * LENET_INPUT_SCALE;
        if (value > 127) value = 127;
        if (value < -128) value = -128;
        input_image[i] = (int8_t)value;
    }
    tb_puts("LeNet-5: full CPU network, then full NPU network");

    uint64_t start = tb_read_mcycle();
    run_cpu_network();
    uint64_t cpu_cycles = tb_read_mcycle() - start;

#if LENET_DIAGNOSTICS
    PERF_CTRL = PERF_START;
#endif
    start = tb_read_mcycle();
    int status = run_npu_network();
    uint64_t npu_cycles = tb_read_mcycle() - start;
#if LENET_DIAGNOSTICS
    PERF_CTRL = PERF_STOP;
#endif
    if (status) {
        print_u32_line("NPU error:", (uint32_t)status);
        return 1;
    }
    // Compare only final network outputs, after both inference intervals end.
    uint32_t errors = 0u;
    for (uint32_t i = 0; i < 10u; ++i)
        errors += fc3_cpu[i] != fc3_npu[i];
    print_u32_line("CPU inference cycles:", (uint32_t)cpu_cycles);
    print_u32_line("NPU inference cycles:", (uint32_t)npu_cycles);
    print_speedup(cpu_cycles, npu_cycles);
#if LENET_LAYER_PROFILE
    const char *labels[5]={"Conv1 cycles:","Conv2 cycles:","FC1 cycles:",
                           "FC2 cycles:","FC3 cycles:"};
    for (uint32_t i=0; i<5u; ++i)
        print_u32_line(labels[i],(uint32_t)layer_cycles[i]);
#endif
#if LENET_LAYER_PROFILE && LENET_DIAGNOSTICS
    const char *layer_names[5]={"Conv1", "Conv2", "FC1", "FC2", "FC3"};
    const char *part_names[6]={" input packing:", " DMA wait:", " commands:",
                               " task wait:", " weight preparation:", " postprocess:"};
    for (uint32_t i=0; i<5u; ++i)
        for (uint32_t j=0; j<6u; ++j) {
            print_text(layer_names[i]);
            print_u32_line(part_names[j],(uint32_t)layer_parts[i][j]);
        }
    print_u32_line("Pool1 cycles:",(uint32_t)pool_cycles[0]);
    print_u32_line("Pool2 cycles:",(uint32_t)pool_cycles[1]);
#endif
    print_u32_line("Final output mismatches:", errors);
#if LENET_DIAGNOSTICS
    // Detailed output is intentionally disabled in normal observation runs.
    print_u32_line("DMA/polling cycles:", (uint32_t)tile_dma_cycles);
    print_u32_line("ADDR/SIZE/SUBMIT cycles:", (uint32_t)tile_command_cycles);
    print_u32_line("WAIT cycles:", (uint32_t)tile_compute_cycles);
    print_u32_line("Weight preparation cycles:", (uint32_t)weight_prepare_cycles);
    print_u32_line("Input preparation cycles:", (uint32_t)input_pack_cycles);
    print_u32_line("Output quantization cycles:", (uint32_t)postprocess_cycles);
    print_u32_line("AXI errors:", (uint32_t)read_perf64(PERF_AXI_ERRORS));
    for (uint32_t i = 0; i < 10u; ++i) {
        print_u32_line("CPU logit:", (uint32_t)fc3_cpu[i]);
        print_u32_line("NPU logit:", (uint32_t)fc3_npu[i]);
    }
#endif
    tb_puts(errors ? "FINAL RESULT: LeNet-5 FAIL" : "FINAL RESULT: LeNet-5 PASS");
    return errors != 0u;
}
