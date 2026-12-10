// SPDX-License-Identifier: Apache-2.0
// Isolate A-SPM prefetch from the complete LeNet workload. Same V5 API and
// per-batch submit/WAIT pattern as lenet5.c; no CPU packing in the timed window.
#include "runtime.h"
typedef signed char int8_t;
#ifndef CASE_PINGPONG
#define CASE_PINGPONG 0
#endif
#define ROWS 128u
#define CHUNKS 8u
#define A_BASE 0x50000000u
#define B_BASE 0x50010000u
#define C_BASE 0x50020000u
#define DMA(off) (*(volatile uint32_t *)(0x40000000u+(off)))
static int8_t inputs[CHUNKS][ROWS*8u] __attribute__((aligned(64)));
static int8_t weights[64] __attribute__((aligned(64)));
static int bias[ROWS*8u] __attribute__((aligned(64)));
static int result[ROWS*8u] __attribute__((aligned(64)));

// Single DMA in flight. Call only after the previous transfer has completed.
static void dma_start(uint32_t direction,uint32_t src,uint32_t dst,uint32_t bytes)
{
    DMA(0x0c)=direction; DMA(0)=src; DMA(4)=dst;
    DMA(8)=bytes; DMA(0x18)=0;
    __asm__ volatile("fence iorw, iorw" ::: "memory");
    DMA(0x14)=1;
}
static int dma_wait(void)
{
    uint64_t begin=tb_read_mcycle();
    for (;;) {
        uint32_t status=DMA(0x10);
        if (status==2u) {
            __asm__ volatile("fence iorw, iorw" ::: "memory");
            return 0;
        }
        if (status==4u || tb_read_mcycle()-begin>100000u) return 1;
    }
}
static int dma_sync(uint32_t direction,uint32_t src,uint32_t dst,uint32_t bytes)
{
    dma_start(direction,src,dst,bytes);
    return dma_wait();
}
static uint32_t npu_size(void)
{
    uint32_t rsp;
    __asm__ volatile(".insn r CUSTOM_0, 0, 1, %0, %1, %2"
        :"=r"(rsp):"r"(8u|(8u<<16)),"r"(8u):"memory");
    return rsp;
}
static uint32_t npu_wait(void)
{
    uint32_t rsp;
    __asm__ volatile(".insn r CUSTOM_0, 0, 3, %0, x0, x0"
        :"=r"(rsp)::"memory");
    return rsp;
}
static int submit_batch(uint32_t slot)
{
    for (uint32_t row=0;row<ROWS;row+=8u) {
        uint32_t rsp,ab=(slot*ROWS+row)*8u,mode_acc=(1u<<31)|row;
        __asm__ volatile(".insn r CUSTOM_0, 0, 0, %0, %1, %2"
            :"=r"(rsp):"r"(ab),"r"(mode_acc):"memory");
        if (rsp) return 1;
        // Clear PE/skew state for each task, while retaining ACC sums.
        __asm__ volatile(".insn r CUSTOM_0, 0, 2, %0, %1, x0"
            :"=r"(rsp):"r"(1u):"memory");
        if (rsp) return 2;
    }
    return 0;
}
static void print_value(const char *label,uint32_t value)
{
    tb_puts(label);tb_print_dec((int)value);tb_putchar('\n');
}
int main(void)
{
    for (uint32_t t=0;t<CHUNKS;t++)
        for (uint32_t i=0;i<ROWS*8u;i++)
            inputs[t][i]=(int8_t)((int)((i*3u+t*7u)%17u)-8);
    for (uint32_t i=0;i<64u;i++) weights[i]=(int8_t)((int)((i*5u)%11u)-5);
    for (uint32_t i=0;i<ROWS*8u;i++) bias[i]=(int)(i%7u)-3;
    if (npu_wait() || npu_size() ||
        dma_sync(0,(uint32_t)weights,B_BASE,sizeof(weights)) ||
        dma_sync(0,(uint32_t)bias,C_BASE,sizeof(bias))) return 1;

    // Global PC markers let the passive observer select exactly this window.
    // Both versions include first input load, final drain and result DMA.
    __asm__ volatile(".global pingpong_measure_begin\npingpong_measure_begin:\nnop" ::: "memory");
    uint64_t begin=tb_read_mcycle();
    if (CASE_PINGPONG && dma_sync(0,(uint32_t)inputs[0],A_BASE,ROWS*8u)) return 2;
    for (uint32_t t=0;t<CHUNKS;t++) {
        uint32_t slot=t&1u;
        if (CASE_PINGPONG) {
            // Current input is ready. Previous batch has drained, so the
            // opposite slot is free. Prefetch before submitting current work.
            if (t+1u<CHUNKS)
                dma_start(0,(uint32_t)inputs[t+1u],A_BASE+(slot^1u)*ROWS*8u,ROWS*8u);
        } else {
            if (dma_sync(0,(uint32_t)inputs[t],A_BASE+slot*ROWS*8u,ROWS*8u)) return 3;
        }
        if (submit_batch(slot)) return 4;
        if (CASE_PINGPONG && t+1u<CHUNKS && dma_wait()) return 5;
        // Drain every queued reader before reusing its A slot; ACC sums stay.
        if (npu_wait()) return 6;
    }
    if (dma_sync(1,C_BASE,(uint32_t)result,sizeof(result))) return 7;
    uint32_t elapsed=(uint32_t)(tb_read_mcycle()-begin);
    __asm__ volatile(".global pingpong_measure_end\npingpong_measure_end:\nnop" ::: "memory");

    // C = bias + sum_t A_t * B, identical in both strategies. Test each element
    // against a scalar reference after timing; include positive/negative data.
    for (uint32_t r=0;r<ROWS;r++) for (uint32_t c=0;c<8u;c++) {
        int expected=bias[r*8u+c];
        for (uint32_t t=0;t<CHUNKS;t++) for (uint32_t k=0;k<8u;k++)
            expected+=inputs[t][r*8u+k]*weights[k*8u+c];
        if (result[r*8u+c]!=expected) {
            print_value("FAIL index: ",r*8u+c);return 8;
        }
    }
    print_value("PINGPONG mode: ",CASE_PINGPONG);
    print_value("BENCH cycles: ",elapsed);
    tb_puts("PINGPONG PASS: 1024 results, 128 tasks, 65536 MACs\n");
    return 0;
}
