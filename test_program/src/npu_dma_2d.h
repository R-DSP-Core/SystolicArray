// SPDX-License-Identifier: Apache-2.0
#ifndef NPU_DMA_2D_H
#define NPU_DMA_2D_H

#include "runtime.h"

/* NPU内部独立地址空间，不是CPU可直接解引用的指针。
 * 1MiB是地址窗口，实际容量仍由各SPM实现决定。
 * 旧MMIO DMA仍需完整0x500xxxxx地址，不能直接使用这些偏移。
 */
#define NPU_SPM_ADDRESS_BITS 20u
#define NPU_SPM_ADDRESS_SIZE 0x00100000u
#define NPU_SPM_ADDRESS_MASK 0x000fffffu
#define NPU_A_SPM_OFFSET     0x00000000u
#define NPU_B_SPM_OFFSET     0x00010000u
#define NPU_C_SPM_OFFSET     0x00020000u

/* dir=0搬入，dir=1搬出。SPM仅保留低20位，其余地址位为保留位。
 * CUSTOM_0/funct3=0，funct7=4..7；需要连接新DMA的硬件平台。
 */
static inline uint32_t npu_dma_addr_arg1(uint32_t spm_addr,
                                       uint32_t dir, uint32_t transposed)
{
    return (spm_addr & NPU_SPM_ADDRESS_MASK) |
           ((dir & 1u) << 31) | ((transposed & 1u) << 30);
}

/* 参数单位均为字节：row_bytes和rows为0..65535；越界须由调用者拒绝。
 * 非空任务要求主存/SPM地址、row_bytes、stride_bytes均8字节对齐。
 * stride_bytes通过rs2直接传入；边界tile由软件补齐至完整数据拍。
 * 逐行移位从0开始，每行结束加1，按8个bank循环；多拍同一行移位相同。
 * 搬出时下游读适配器也必须实现移位，才能恢复移位存储的数据。
 * 软件显式用dma_wait/npu_wait管理生产者、消费者和缓冲区复用依赖。
 */
static inline uint32_t npu_dma_size_arg0(uint32_t row_bytes, uint32_t rows)
{
    return (row_bytes & 0xffffu) | ((rows & 0xffffu) << 16);
}

/* 返回值：0成功；WAIT返回0x80000001表示该批次至少一项DMA失败。
 * 出错继续执行后续描述符；WAIT返回时清除累计错误，新批次重新统计。
 * 配置和提交响应只表示指令已处理，不能替代DMA_WAIT完成屏障。
 */
static inline uint32_t dma_addr(uint32_t mem_addr, uint32_t spm_addr,
                                uint32_t dir, uint32_t transposed)
{
    uint32_t result;
    uint32_t arg1 = npu_dma_addr_arg1(spm_addr, dir, transposed);
    __asm__ volatile (".insn r 0x0b, 0, 4, %0, %1, %2"
                      : "=r"(result) : "r"(mem_addr), "r"(arg1) : "memory");
    return result;
}

static inline uint32_t dma_size(uint32_t row_bytes, uint32_t rows,
                                uint32_t stride_bytes)
{
    uint32_t result;
    uint32_t arg0 = npu_dma_size_arg0(row_bytes, rows);
    __asm__ volatile (".insn r 0x0b, 0, 5, %0, %1, %2"
                      : "=r"(result) : "r"(arg0), "r"(stride_bytes) : "memory");
    return result;
}

static inline uint32_t dma_submit(void)
{
    uint32_t result;
    __asm__ volatile (".insn r 0x0b, 0, 6, %0, x0, x0"
                      : "=r"(result) : : "memory");
    return result;
}

static inline uint32_t dma_wait(void)
{
    uint32_t result;
    __asm__ volatile (".insn r 0x0b, 0, 7, %0, x0, x0"
                      : "=r"(result) : : "memory");
    return result;
}

#endif
