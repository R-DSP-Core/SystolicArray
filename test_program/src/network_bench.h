// 缩减整数网络基准：先完整CPU执行，再完整NPU执行，校验和打印在计时外。
#ifndef NETWORK_BENCH_H
#define NETWORK_BENCH_H
#include "runtime.h"
typedef signed char int8_t;
typedef struct {uint32_t h,w,c,offset;} tensor_t;
typedef struct {
    uint32_t kind,src,other,dst,k,stride,pad,groups,relu,shift,kp;
    const int8_t *weights;
    const int *bias;
} operation_t;
#include NETWORK_MODEL_HEADER
#ifndef BENCH_B_ROWS
#define BENCH_B_ROWS 4096u
#endif
#ifndef BENCH_PROFILE
#define BENCH_PROFILE 0
#endif
#ifndef BENCH_FAST_PACK
#define BENCH_FAST_PACK 1
#endif
#ifndef BENCH_A_RESIDENT
#define BENCH_A_RESIDENT 1
#endif
#ifndef BENCH_DEPTHWISE_CPU
#define BENCH_DEPTHWISE_CPU 0
#endif
#ifndef BENCH_FORCE_FLOW
#define BENCH_FORCE_FLOW -1
#endif
#define MMIO(a) (*(volatile uint32_t *)(a))
#define DMA_BASE 0x40000000u
#define A_BASE 0x50000000u
#define B_BASE 0x50010000u
#define C_BASE 0x50020000u
#define PERF_BASE 0x40000100u
static int8_t cpu_arena[NET_ARENA_BYTES] __attribute__((aligned(64)));
static int8_t npu_arena[NET_ARENA_BYTES] __attribute__((aligned(64)));
static int8_t packed_input[128u*NET_MAX_K] __attribute__((aligned(64)));
static int bias_buffer[256u*8u] __attribute__((aligned(64)));
static int result_buffer[256u*8u] __attribute__((aligned(64)));
static uint32_t cpu_layer_cycles[NET_OPS], npu_layer_cycles[NET_OPS];
static uint64_t cpu_cycles,npu_cycles;
static uint32_t diagnostic[NET_OPS][6]; // 打包、DMA等待、命令、NPU等待、后处理、权重DMA等待
static uint32_t dma_count, dma_read_bytes, dma_write_bytes, task_count;
static uint32_t command_addr,command_mode,command_size,command_k,config_valid;
static uint32_t first_task;
static uint32_t current_op;
#if BENCH_PROFILE
#define MEASURE(part,statement) do {uint64_t t=tb_read_mcycle(); statement; diagnostic[current_op][part]+=(uint32_t)(tb_read_mcycle()-t);}while(0)
#else
#define MEASURE(part,statement) do {statement;}while(0)
#endif
static uint32_t smaller(uint32_t a,uint32_t b){return a<b?a:b;}
static int8_t quantize(int x,uint32_t shift,uint32_t relu)
{
    x >>= shift;
    if(x>127)x=127;
    if(x<(relu?0:-128))x=relu?0:-128;
    return (int8_t)x;
}
static void die(const char *text){tb_puts(text);tb_print_dec((int)current_op);tb_putchar('\n');tb_exit(1);}
static void dma_start(uint32_t dir,const void *src,uint32_t dst,uint32_t bytes)
{
    if(!bytes || (((uint32_t)src|dst|bytes)&3u))die("invalid DMA");
    MMIO(DMA_BASE+12)=dir;MMIO(DMA_BASE)=(uint32_t)src;MMIO(DMA_BASE+4)=dst;
    MMIO(DMA_BASE+8)=bytes;MMIO(DMA_BASE+24)=0;
    __asm__ volatile("fence iorw,iorw":::"memory");MMIO(DMA_BASE+20)=1;
    dma_count++;if(dir)dma_write_bytes+=bytes;else dma_read_bytes+=bytes;
}
static void dma_wait(void)
{
    uint64_t start=tb_read_mcycle();
    while(MMIO(DMA_BASE+16)!=2){if(MMIO(DMA_BASE+16)==4 || tb_read_mcycle()-start>1000000)die("DMA failed");}
    __asm__ volatile("fence iorw,iorw":::"memory");
}
static void copy_to_spm(const void *src,uint32_t dst,uint32_t bytes){dma_start(0,src,dst,bytes);dma_wait();}
static void copy_from_spm(uint32_t src,void *dst,uint32_t bytes){dma_start(1,(void *)src,(uint32_t)dst,bytes);dma_wait();}
static inline uint32_t npu_command(uint32_t op,uint32_t x,uint32_t y)
{
    uint32_t out;
    switch(op){
    case 0:__asm__ volatile(".insn r CUSTOM_0,0,0,%0,%1,%2":"=r"(out):"r"(x),"r"(y):"memory");break;
    case 1:__asm__ volatile(".insn r CUSTOM_0,0,1,%0,%1,%2":"=r"(out):"r"(x),"r"(y):"memory");break;
    case 2:__asm__ volatile(".insn r CUSTOM_0,0,2,%0,%1,x0":"=r"(out):"r"(x):"memory");break;
    default:__asm__ volatile(".insn r CUSTOM_0,0,3,%0,x0,x0":"=r"(out)::"memory");break;
    }
    return out;
}
static void submit(uint32_t ar,uint32_t br,uint32_t cr,uint32_t m,uint32_t n,uint32_t k,uint32_t ws)
{
    uint32_t ab=((br*8u)<<16)|(ar*8u),mode=(ws<<31)|cr,mn=m|(n<<16);
    if(!config_valid || ab!=command_addr || mode!=command_mode){if(npu_command(0,ab,mode))die("ADDR failed");command_addr=ab;command_mode=mode;}
    if(!config_valid || mn!=command_size || k!=command_k){if(npu_command(1,mn,k))die("SIZE failed");command_size=mn;command_k=k;}
    config_valid=1;
    if(npu_command(2,first_task,0))die("SUBMIT failed");first_task=0;task_count++;
}
static void wait_npu(void){if(npu_command(3,0,0))die("WAIT failed");}

static void conv_cpu(const operation_t *o,const int8_t *input,int8_t *output)
{
    const tensor_t *in=&tensors[o->src],*out=&tensors[o->dst];
    uint32_t cg=in->c/o->groups,ng=out->c/o->groups,tiles=(ng+7u)/8u;
    // 内层沿通道和窗口顺序推进，不逐元素计算除法坐标。
    for(uint32_t y=0;y<out->h;y++)for(uint32_t x=0;x<out->w;x++)
      for(uint32_t group=0;group<o->groups;group++)for(uint32_t n0=0;n0<ng;n0+=8u){
        int sums[8];uint32_t n=smaller(8u,ng-n0);
        const int8_t *w=o->weights+(group*tiles+n0/8u)*o->kp*8u;
        for(uint32_t c=0;c<n;c++)sums[c]=o->bias[group*ng+n0+c];
        for(uint32_t dy=0;dy<o->k;dy++)for(uint32_t dx=0;dx<o->k;dx++){
            int iy=(int)(y*o->stride+dy)-(int)o->pad,ix=(int)(x*o->stride+dx)-(int)o->pad;
            if(iy<0||ix<0||iy>=(int)in->h||ix>=(int)in->w){w+=cg*8u;continue;}
            const int8_t *pixel=input+((uint32_t)iy*in->w+(uint32_t)ix)*in->c+group*cg;
            for(uint32_t k=0;k<cg;k++){
                int value=pixel[k];
                if(n==8u){
                    sums[0]+=value*w[0];sums[1]+=value*w[1];sums[2]+=value*w[2];sums[3]+=value*w[3];
                    sums[4]+=value*w[4];sums[5]+=value*w[5];sums[6]+=value*w[6];sums[7]+=value*w[7];
                }else for(uint32_t c=0;c<n;c++)sums[c]+=value*w[c];
                w+=8;
            }
        }
        for(uint32_t c=0;c<n;c++)output[(y*out->w+x)*out->c+group*ng+n0+c]=quantize(sums[c],o->shift,o->relu);
      }
}
static void other_cpu(const operation_t *o,const int8_t *input,const int8_t *other,int8_t *output)
{
    const tensor_t *in=&tensors[o->src],*out=&tensors[o->dst];
    if(o->kind==3){for(uint32_t i=0;i<out->h*out->w*out->c;i++)output[i]=quantize(input[i]+other[i],1,1);}
    else if(o->kind==2){
        for(uint32_t c=0;c<in->c;c++){int sum=0;for(uint32_t i=0;i<in->h*in->w;i++)sum+=input[i*in->c+c];output[c]=(int8_t)(sum/(int)(in->h*in->w));}
    }else for(uint32_t y=0;y<out->h;y++)for(uint32_t x=0;x<out->w;x++)for(uint32_t c=0;c<out->c;c++){
        int maximum=-128;
        for(uint32_t dy=0;dy<o->k;dy++)for(uint32_t dx=0;dx<o->k;dx++){
            int iy=(int)(y*o->stride+dy)-(int)o->pad,ix=(int)(x*o->stride+dx)-(int)o->pad;
            if(iy>=0&&ix>=0&&iy<(int)in->h&&ix<(int)in->w){int v=input[((uint32_t)iy*in->w+(uint32_t)ix)*in->c+c];if(v>maximum)maximum=v;}
        }
        output[(y*out->w+x)*out->c+c]=(int8_t)maximum;
    }
}
#if BENCH_FAST_PACK
// RV32按对齐LW拼出非对齐字，不依赖CPU支持非对齐访存。
static uint32_t packed_word(const int8_t *p)
{
    const uint32_t *aligned=(const uint32_t *)((uint32_t)p&~3u);
    uint32_t bits=((uint32_t)p&3u)*8u,value,next;
    __builtin_memcpy(&value,aligned,4u);
    if(!bits)return value;
    __builtin_memcpy(&next,aligned+1,4u);
    return (value>>bits)|(next<<(32u-bits));
}
static void pack_contiguous_rows(const operation_t *o,const int8_t *input,uint32_t base,uint32_t m,uint32_t ws)
{
    const tensor_t *in=&tensors[o->src],*out=&tensors[o->dst];uint32_t mp=(m+7u)&~7u;
    for(uint32_t r=0;r<m;r++){
        int x=(int)(((base+r)%out->w)*o->stride)-(int)o->pad;
        int y=(int)(((base+r)/out->w)*o->stride)-(int)o->pad;
        int left=x<0?-x:0,right=(int)o->k;
        if(x+right>(int)in->w)right=(int)in->w-x;
        if(left>=right)continue;
        for(uint32_t dy=0;dy<o->k;dy++){
            int iy=y+(int)dy;if(iy<0||iy>=(int)in->h)continue;
            uint32_t k=(dy*o->k+(uint32_t)left)*in->c,bytes=(uint32_t)(right-left)*in->c;
            const int8_t *src=input+((uint32_t)iy*in->w+(uint32_t)(x+left))*in->c;
            while(bytes){
                if(!(k&7u)&&bytes>=8u){
                    uint32_t lo=packed_word(src),hi=packed_word(src+4u);
                    uint32_t off=ws?(k/8u)*mp*8u+r*8u:(k/8u)*64u+r*8u;
                    if(!ws){
                        uint32_t bits=(r&3u)*8u;
                        if(bits){uint32_t old=lo;lo=(lo<<bits)|(hi>>(32u-bits));hi=(hi<<bits)|(old>>(32u-bits));}
                        if(r&4u){uint32_t t=lo;lo=hi;hi=t;}
                    }
                    __builtin_memcpy(__builtin_assume_aligned(packed_input+off,8),&lo,4u);
                    __builtin_memcpy(__builtin_assume_aligned(packed_input+off+4u,4),&hi,4u);
                    k+=8u;src+=8u;bytes-=8u;
                }else{
                    uint32_t off=ws?(k/8u)*mp*8u+r*8u+k%8u:(k/8u)*64u+r*8u+(k+r)%8u;
                    packed_input[off]=*src++;k++;bytes--;
                }
            }
        }
    }
}
#endif
static void pack_inputs(const operation_t *o,const int8_t *input,uint32_t base,uint32_t m,uint32_t group,uint32_t ws)
{
    const tensor_t *in=&tensors[o->src],*out=&tensors[o->dst];
    uint32_t mp=(m+7u)&~7u,cg=in->c/o->groups;
    uint32_t bytes=ws?mp*o->kp:8u*o->kp;
    // 对齐的零填充按32位写，避免按字节产生大量LSU事务。
    uint32_t *zero=(uint32_t *)packed_input;
    for(uint32_t i=0;i<bytes/4u;i++)zero[i]=0;
#if BENCH_FAST_PACK
    if(o->groups==1){pack_contiguous_rows(o,input,base,m,ws);return;}
#endif
    for(uint32_t r=0;r<m;r++){
        uint32_t y=(base+r)/out->w,x=(base+r)%out->w,k=0;
        for(uint32_t dy=0;dy<o->k;dy++)for(uint32_t dx=0;dx<o->k;dx++){
            int iy=(int)(y*o->stride+dy)-(int)o->pad,ix=(int)(x*o->stride+dx)-(int)o->pad;
            if(iy<0||ix<0||iy>=(int)in->h||ix>=(int)in->w){k+=cg;continue;}
            const int8_t *pixel=input+((uint32_t)iy*in->w+(uint32_t)ix)*in->c+group*cg;
            for(uint32_t c=0;c<cg;c++,k++){
                uint32_t offset=ws?(k/8u)*mp*8u+r*8u+k%8u:(k/8u)*64u+r*8u+(k+r)%8u;
                packed_input[offset]=pixel[c];
            }
        }
    }
}
static void conv_npu(const operation_t *o,const int8_t *input,int8_t *output)
{
    const tensor_t *out=&tensors[o->dst];uint32_t ng=out->c/o->groups,nt=(ng+7u)/8u;
    uint32_t positions=out->h*out->w;
    // 较大的空间维使用WS跨M，短M/FC使用OS跨K；可编译强制流做对照。
    uint32_t ws=BENCH_FORCE_FLOW<0 ? (positions>8u) : (uint32_t)BENCH_FORCE_FLOW;
    uint32_t step=ws?128u:8u;
    first_task=1;
    for(uint32_t group=0;group<o->groups;group++)for(uint32_t base=0;base<positions;base+=step){
        uint32_t m=smaller(step,positions-base),mp=(m+7u)&~7u;
        MEASURE(0,pack_inputs(o,input,base,m,group,ws));
        uint32_t input_bytes=(ws?mp:8u)*o->kp;
        uint32_t resident=BENCH_A_RESIDENT && input_bytes<=2048u;
        if(resident){MEASURE(1,copy_to_spm(packed_input,A_BASE,input_bytes));}
        uint32_t ks=smaller(o->kp,BENCH_B_ROWS);
        uint32_t capacity=smaller(BENCH_B_ROWS/ks,256u/m);
        for(uint32_t n0=0;n0<nt;){
            uint32_t groups=smaller(capacity,nt-n0);
            for(uint32_t g=0;g<groups;g++)for(uint32_t r=0;r<m;r++)for(uint32_t c=0;c<8u;c++){
                uint32_t n=(n0+g)*8u+c;
                bias_buffer[(g*m+r)*8u+c]=n<ng?o->bias[group*ng+n]:0;
            }
            MEASURE(1,copy_to_spm(bias_buffer,C_BASE,groups*m*32u));
            for(uint32_t kbase=0;kbase<o->kp;kbase+=ks){
                uint32_t count=smaller(ks,o->kp-kbase);
                const int8_t *weights=o->weights+(group*nt+n0)*o->kp*8u+kbase*8u;
                if(count==o->kp) {MEASURE(5,copy_to_spm(weights,B_BASE,groups*count*8u));}
                else for(uint32_t g=0;g<groups;g++){MEASURE(5,copy_to_spm(weights+g*o->kp*8u,B_BASE+g*count*8u,count*8u));}
                for(uint32_t g=0;g<groups;g++){
                    uint32_t n=smaller(8u,ng-(n0+g)*8u);
                    if(resident){
                        if(ws){
                            for(uint32_t k=0;k<count;k+=8u){MEASURE(2,submit(((kbase+k)/8u)*mp,g*count+k,g*m,m,n,8u,1u));}
                        }else{MEASURE(2,submit(kbase,g*count,g*m,m,n,count,0u));}
                    }else if(ws){
                        MEASURE(1,copy_to_spm(packed_input+(kbase/8u)*mp*8u,A_BASE,mp*8u));
                        for(uint32_t k=0;k<count;k+=8u){
                            uint32_t slot=(k/8u)&1u,next=k+8u;
                            // 下一K块搬入另一半A，与当前任务执行重叠。
                            MEASURE(2,submit(slot*128u,g*count+k,g*m,m,n,8u,1u));
                            if(next<count){dma_start(0,packed_input+((kbase+next)/8u)*mp*8u,A_BASE+(slot^1u)*1024u,mp*8u);}
                            MEASURE(3,wait_npu());
                            if(next<count){MEASURE(1,dma_wait());}
                        }
                    }else for(uint32_t k=0;k<count;k+=256u){
                        uint32_t chunk=smaller(256u,count-k);
                        MEASURE(1,copy_to_spm(packed_input+(kbase+k)*8u,A_BASE,chunk*8u));
                        MEASURE(2,submit(0u,g*count+k,g*m,m,n,chunk,0u));
                        MEASURE(3,wait_npu());
                    }
                }
                // A全驻留时可批量提交多个任务；覆盖B或读取C前再统一等待。
                if(resident){MEASURE(3,wait_npu());}
            }
            MEASURE(1,copy_from_spm(C_BASE,result_buffer,groups*m*32u));
            MEASURE(4,for(uint32_t g=0;g<groups;g++)for(uint32_t r=0;r<m;r++)for(uint32_t c=0;c<8u&&((n0+g)*8u+c)<ng;c++)
                output[(base+r)*out->c+group*ng+(n0+g)*8u+c]=quantize(result_buffer[(g*m+r)*8u+c],o->shift,o->relu));
            n0+=groups;
        }
    }
}
static void print_num(const char *label,uint32_t value){tb_puts(label);tb_print_dec((int)value);tb_putchar('\n');}
int main(void)
{
    uint32_t input_size=tensors[0].h*tensors[0].w*tensors[0].c;
    for(uint32_t i=0;i<input_size;i++)cpu_arena[i]=npu_arena[i]=(int8_t)((int)((i*13u+7u)%17u)-8);
    uint64_t begin=tb_read_mcycle();
    for(uint32_t i=0;i<NET_OPS;i++){
        const operation_t *o=&operations[i];uint64_t t=tb_read_mcycle();
        if(o->kind==0)conv_cpu(o,cpu_arena+tensors[o->src].offset,cpu_arena+tensors[o->dst].offset);
        else other_cpu(o,cpu_arena+tensors[o->src].offset,cpu_arena+tensors[o->other].offset,cpu_arena+tensors[o->dst].offset);
        cpu_layer_cycles[i]=(uint32_t)(tb_read_mcycle()-t);
    }
    cpu_cycles=tb_read_mcycle()-begin;
    MMIO(PERF_BASE)=1;
    begin=tb_read_mcycle();
    for(uint32_t i=0;i<NET_OPS;i++){
        const operation_t *o=&operations[i];uint64_t t=tb_read_mcycle();current_op=i;
        if(o->kind==0 && BENCH_DEPTHWISE_CPU && o->groups>1)conv_cpu(o,npu_arena+tensors[o->src].offset,npu_arena+tensors[o->dst].offset);
        else if(o->kind==0)conv_npu(o,npu_arena+tensors[o->src].offset,npu_arena+tensors[o->dst].offset);
        else other_cpu(o,npu_arena+tensors[o->src].offset,npu_arena+tensors[o->other].offset,npu_arena+tensors[o->dst].offset);
        npu_layer_cycles[i]=(uint32_t)(tb_read_mcycle()-t);
    }
    npu_cycles=tb_read_mcycle()-begin;
    MMIO(PERF_BASE)=2;
    uint32_t mismatches=0;
    for(uint32_t t=1;t<NET_TENSORS;t++)for(uint32_t i=0;i<tensors[t].h*tensors[t].w*tensors[t].c;i++)
        if(cpu_arena[tensors[t].offset+i]!=npu_arena[tensors[t].offset+i])mismatches++;
    tb_puts(NET_NAME);
    print_num("CPU inference cycles:",(uint32_t)cpu_cycles);
    print_num("NPU inference cycles:",(uint32_t)npu_cycles);
    print_num("Tensor mismatches:",mismatches);
    print_num("DMA transfers:",dma_count);print_num("DMA input bytes:",dma_read_bytes);
    print_num("DMA output bytes:",dma_write_bytes);print_num("NPU tasks:",task_count);
    for(uint32_t i=0;i<NET_OPS;i++){
        tb_puts("LAYER");tb_print_dec((int)i);tb_putchar(' ');tb_print_dec((int)cpu_layer_cycles[i]);tb_putchar(' ');tb_print_dec((int)npu_layer_cycles[i]);
        for(uint32_t p=0;p<6;p++){tb_putchar(' ');tb_print_dec((int)diagnostic[i][p]);}tb_putchar('\n');
    }
    if(mismatches){tb_puts("NETWORK FAIL");return 1;}
    tb_puts("NETWORK PASS");return 0;
}
#endif
