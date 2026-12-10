// SPDX-License-Identifier: Apache-2.0
// V5 integration regression: configuration snapshots, async submit, WAIT and ACC reuse.
#include "runtime.h"
typedef signed char int8_t;
#define REG(off) (*(volatile uint32_t *)(0x40000000u+(off)))
#define A_BASE 0x50000000u
#define B_BASE 0x50010000u
#define C_BASE 0x50020000u
static int8_t input[64] __attribute__((aligned(4)));
static int8_t weights[64] __attribute__((aligned(4)));
static int bias[64] __attribute__((aligned(4)));
static int output[64] __attribute__((aligned(4)));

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
static int run_case(uint32_t ws,uint32_t m,uint32_t n,uint32_t k)
{
    for(uint32_t r=0;r<8;r++)for(uint32_t c=0;c<8;c++){
        input[r*8+c]=(int8_t)((int)((r*3+c*2)%11)-5);
        weights[r*8+c]=(int)((r*5+c)%9)-4;
        bias[r*8+c]=c<n?(int)r-(int)c:0;
    }
    if(ws){if(transfer(0,(uint32_t)input,A_BASE+16u*8u,m*8u,0))return 1;}
    else for(uint32_t r=0;r<m;r++)
        if(transfer(0,(uint32_t)&input[r*8],A_BASE+(16u+r)*8u,8u,r))return 2;
    if(transfer(0,(uint32_t)weights,B_BASE+64u*8u,k*8u,0))return 3;
    if(transfer(0,(uint32_t)bias,C_BASE+16u*32u,m*32u,0))return 4;
    if(transfer(0,(uint32_t)bias,C_BASE+32u*32u,m*32u,0))return 5;
    if(npu_size(m,n,k)||npu_addr(16,64,16,ws)||npu_submit(1))return 6;
    // Reuse SIZE and input/weights; update destination while prior work can run.
    if(npu_addr(16,64,32,ws)||npu_submit(0)||npu_wait())return 7;
    for(uint32_t slot=0;slot<2;slot++){
        if(transfer(1,C_BASE+(slot?32u:16u)*32u,(uint32_t)output,m*32u,0))return 8;
        for(uint32_t r=0;r<m;r++)for(uint32_t c=0;c<8;c++){
            int expected=bias[r*8+c];
            if(c<n)for(uint32_t q=0;q<k;q++)expected+=input[r*8+q]*weights[q*8+c];
            if(output[r*8+c]!=expected)return 9;
        }
    }
    // Reuse all configuration: submit again to C row 32 and accumulate.
    if(npu_submit(0)||npu_wait()||npu_wait())return 10;
    if(transfer(1,C_BASE+32u*32u,(uint32_t)output,m*32u,0))return 11;
    for(uint32_t r=0;r<m;r++)for(uint32_t c=0;c<8;c++){
        int expected=bias[r*8+c];
        if(c<n)for(uint32_t q=0;q<k;q++)expected+=2*input[r*8+q]*weights[q*8+c];
        if(output[r*8+c]!=expected)return 12;
    }
    return 0;
}
int main(void)
{
    const uint32_t shapes[][4]={{1,3,5,7},{0,3,5,7},{1,8,8,8},{0,8,8,8},{1,1,6,1},{0,1,6,1}};
    if(npu_wait())return 1; // Empty WAIT.
    for(uint32_t i=0;i<sizeof(shapes)/sizeof(shapes[0]);i++){
        int status=run_case(shapes[i][0],shapes[i][1],shapes[i][2],shapes[i][3]);
        if(status){tb_puts("V5 scheduler FAIL case/status:");tb_print_dec((int)i);tb_print_dec(status);return 1;}
    }
    tb_puts("V5 scheduler PASS: 6 cases, 18 tasks, configuration reuse, WAIT and accumulation");
    return 0;
}
