// SPDX-License-Identifier: Apache-2.0
// Full-CPU regression: ACC-full stalls, queued WS tasks and C-SPM DMA drain protection.
#include "runtime.h"
typedef signed char int8_t;
#define REG(off) (*(volatile uint32_t *)(0x40000000u+(off)))
#define A_BASE 0x50000000u
#define B_BASE 0x50010000u
#define C_BASE 0x50020000u
static int8_t input[128u*8u] __attribute__((aligned(4)));
static int8_t weights[64] __attribute__((aligned(4)));
static int bias[128u*8u] __attribute__((aligned(4)));
static int output[128u*8u] __attribute__((aligned(4)));

static int transfer(uint32_t direction,uint32_t src,uint32_t dst,uint32_t bytes,uint32_t shift)
{
    REG(0x0c)=direction;REG(0)=src;REG(4)=dst;REG(8)=bytes;REG(0x18)=shift;
    __asm__ volatile("fence iorw, iorw" ::: "memory");
    REG(0x14)=1u;
    uint64_t start=tb_read_mcycle();
    for(;;){uint32_t status=REG(0x10);if(status==2u)return 0;if(status==4u||tb_read_mcycle()-start>100000u)return 1;}
}
// Scheduler operands are A byte offsets, B INT8 element/byte offsets and ACC rows.
// DMA uses full physical byte addresses. No address conversion is hidden in RTL.
static uint32_t npu_addr(uint32_t a_row,uint32_t b_row,uint32_t c_row,uint32_t ws)
{
    uint32_t response,ab=((b_row*8u)<<16)|(a_row*8u),mc=(ws<<31)|c_row;
    __asm__ volatile(".insn r CUSTOM_0, 0, 0, %0, %1, %2":"=r"(response):"r"(ab),"r"(mc):"memory");
    return response;
}
static uint32_t npu_size(uint32_t m,uint32_t n,uint32_t k)
{
    uint32_t response,mn=m|(n<<16);
    __asm__ volatile(".insn r CUSTOM_0, 0, 1, %0, %1, %2":"=r"(response):"r"(mn),"r"(k):"memory");
    return response;
}
static uint32_t npu_submit(uint32_t clear_array)
{
    uint32_t response;
    __asm__ volatile(".insn r CUSTOM_0, 0, 2, %0, %1, x0":"=r"(response):"r"(clear_array):"memory");
    return response;
}
static uint32_t npu_wait(void)
{
    uint32_t response;
    __asm__ volatile(".insn r CUSTOM_0, 0, 3, %0, x0, x0":"=r"(response)::"memory");
    return response;
}
int main(void)
{
    const uint32_t m=128u,n=8u,k=8u;
    for(uint32_t r=0;r<m;r++)for(uint32_t c=0;c<n;c++){
        input[r*8u+c]=(int8_t)((int)((r*3u+c*2u)%11u)-5);
        bias[r*8u+c]=(int)(r%7u)-(int)c;
    }
    for(uint32_t q=0;q<k;q++)for(uint32_t c=0;c<n;c++)
        weights[q*8u+c]=(int8_t)((int)((q*5u+c)%9u)-4);
    if(transfer(0,(uint32_t)input,A_BASE+16u*8u,m*8u,0)||
       transfer(0,(uint32_t)weights,B_BASE+64u*8u,k*8u,0)||
       transfer(0,(uint32_t)bias,C_BASE,m*32u,0)||
       transfer(0,(uint32_t)bias,C_BASE+128u*32u,m*32u,0))return 1;
    if(npu_size(m,n,k)||npu_addr(16,64,0,1)||npu_submit(1)||
       npu_addr(16,64,128,1)||npu_submit(0))return 2;
    // Deliberately request C before WAIT: integration must block it until
    // the scheduler AND every queued/active ACC operation release C-SPM.
    if(transfer(1,C_BASE+128u*32u,(uint32_t)output,m*32u,0)||npu_wait())return 3;
    for(uint32_t r=0;r<m;r++)for(uint32_t c=0;c<n;c++){
        int expected=bias[r*8u+c];
        for(uint32_t q=0;q<k;q++)expected+=input[r*8u+q]*weights[q*8u+c];
        if(output[r*8u+c]!=expected){tb_puts("ACC stall early DMA mismatch");return 4;}
    }
    if(npu_submit(0)||npu_wait()||
       transfer(1,C_BASE+128u*32u,(uint32_t)output,m*32u,0))return 5;
    for(uint32_t r=0;r<m;r++)for(uint32_t c=0;c<n;c++){
        int expected=bias[r*8u+c];
        for(uint32_t q=0;q<k;q++)expected+=2*input[r*8u+q]*weights[q*8u+c];
        if(output[r*8u+c]!=expected){tb_puts("ACC stall accumulation mismatch");return 6;}
    }
    if(transfer(1,C_BASE,(uint32_t)output,m*32u,0))return 7;
    for(uint32_t r=0;r<m;r++)for(uint32_t c=0;c<n;c++){
        int expected=bias[r*8u+c];
        for(uint32_t q=0;q<k;q++)expected+=input[r*8u+q]*weights[q*8u+c];
        if(output[r*8u+c]!=expected)return 8;
    }
    tb_puts("ACC STALL PASS: 3 WS M=128 tasks, 3072 result checks, queued writeback, early DMA, WAIT");
    return 0;
}
