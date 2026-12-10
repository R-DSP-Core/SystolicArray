// 标准 ResNet-50 v1.5。所有卷积和分类矩阵乘使用 NPU；标量算子由 CV32E40X 执行。
#define main lenet_unused_main
#include "lenet5.c"
#undef main

enum { CONV, MAXPOOL, ADD, GLOBAL_AVG, CLASSIFIER };
typedef struct {
    unsigned op, src, skip, dst, width, channels, out_w, out_c;
    unsigned kernel, stride, pad, relu, weights, bias, mul;
    int skip_mul, src_mul;
} Layer;
#include "resnet_graph.h"

extern unsigned char arena[], rgb_input[];
extern const unsigned char model_bytes[];
static int8_t windows[8 * 4608] __attribute__((aligned(8)));
static const uint32_t zeros[8] __attribute__((aligned(8))) = {0};

// 只有首层的3通道像素不总是字对齐，其余层按连续的HWC通道复制。
static void copy_channels(int8_t *dst, const int8_t *src, unsigned count) {
    if (count % 4 == 0) {
        for (unsigned i = 0; i < count; i += 4) {
            uint32_t value = 0;
            if (src)
                __builtin_memcpy(&value, __builtin_assume_aligned(src + i, 4), 4);
            __builtin_memcpy(__builtin_assume_aligned(dst + i, 4), &value, 4);
        }
    } else {
        for (unsigned i = 0; i < count; ++i)
            dst[i] = src ? src[i] : 0;
    }
}

static int8_t saturate(int x, int relu) {
    int lo = relu ? 0 : -127;
    return x > 127 ? 127 : x < lo ? lo : x;
}

// floor(x+0.5)，与整型参考对负数和半整数的处理一致。
static int rounded_product(int value, int multiplier) {
    return (int)(((long long)value * multiplier + (1LL << 23)) >> 24);
}

static const int8_t *patches(const Layer *l, unsigned p, unsigned rows, unsigned kp) {
    const int8_t *in = (int8_t *)arena + l->src;
    if (l->kernel == 1 && l->stride == 1 && l->channels == kp)
        return in + p * kp;
    for (unsigned r = 0; r < rows; ++r) {
        int top = (int)(((p + r) / l->out_w) * l->stride) - (int)l->pad;
        int left = (int)(((p + r) % l->out_w) * l->stride) - (int)l->pad;
        int8_t *dst = windows + r * kp;
        for (unsigned y = 0; y < l->kernel; ++y) {
            for (unsigned x = 0; x < l->kernel; ++x) {
                int iy = top + (int)y, ix = left + (int)x;
                const int8_t *src = 0;
                if ((unsigned)iy < l->width && (unsigned)ix < l->width)
                    src = in + ((unsigned)iy * l->width + (unsigned)ix) * l->channels;
                copy_channels(dst, src, l->channels);
                dst += l->channels;
            }
        }
    }
    return windows;
}

static int matmul(const Layer *l) {
    const unsigned k = l->channels * l->kernel * l->kernel, kp = (k + 7) & ~7u;
    const unsigned groups = (l->out_c + 7) / 8;
    const int *bias = (const int *)(model_bytes + l->bias);
    const int *mul = (const int *)(model_bytes + l->mul);
    const int8_t *weights = (const int8_t *)model_bytes + l->weights;
    unsigned positions = l->out_w * l->out_w;
    unsigned slab = kp < 256 ? kp : 256;
    clear_next_task = 1;
    for (unsigned p = 0; p < positions; p += 8) {
        unsigned rows = positions - p < 8 ? positions - p : 8;
        const int8_t *a = patches(l, p, rows, kp);
        for (unsigned base = 0; base < groups;) {
            unsigned g = groups - base;
            if (g > 256 / rows)
                g = 256 / rows;
            if (g > LENET_B_SPM_ROWS / slab)
                g = LENET_B_SPM_ROWS / slab;
            if (queue_dma_2d((uint32_t)zeros, C_SPM_BASE, 32, g * rows, 0, 0, 0))
                return 1;
            for (unsigned k0 = 0; k0 < k; k0 += slab) {
                unsigned sk = k - k0 < slab ? k - k0 : slab, sp = (sk + 7) & ~7u;
                for (unsigned b = 0; b < sp; b += 8)
                    if (queue_dma_2d((uint32_t)(a + k0 + b), A_SPM_BASE + 8 * b, 8, rows, kp, 0, 1))
                        return 2;
                if (queue_dma_2d((uint32_t)(weights + base * kp * 8 + k0 * 8), B_SPM_BASE, sp * 8,
                                 g, kp * 8, 0, 0) ||
                    finish_dma())
                    return 3;
                for (unsigned j = 0; j < g; ++j) {
                    unsigned n = l->out_c - (base + j) * 8;
                    if (submit_tile(0, j * sp, j * rows, rows, n < 8 ? n : 8, sk, NPU_MODE_OS))
                        return 4;
                }
                if (finish_batch())
                    return 5;
            }
            if (dma_mvout(C_SPM_BASE, tile_c, g * rows * 32))
                return 6;
            for (unsigned j = 0; j < g; ++j) {
                for (unsigned r = 0; r < rows; ++r) {
                    for (unsigned lane = 0; lane < 8; ++lane) {
                        unsigned c = (base + j) * 8 + lane;
                        if (c >= l->out_c)
                            break;
                        int v =
                            rounded_product(tile_c[(j * rows + r) * 8 + lane] + bias[c], mul[c]);
                        if (l->op == CLASSIFIER)
                            ((int *)(arena + l->dst))[c] = v;
                        else
                            ((int8_t *)arena)[l->dst + (p + r) * l->out_c + c] =
                                saturate(v, l->relu);
                    }
                }
            }
            base += g;
        }
    }
    return 0;
}

static void scalar(const Layer *l) {
    const int8_t *a = (int8_t *)arena + l->src, *b = (int8_t *)arena + l->skip;
    int8_t *out = (int8_t *)arena + l->dst;
    if (l->op == ADD) {
        for (unsigned i = 0; i < l->width * l->width * l->channels; ++i)
            out[i] = saturate((a[i] * l->src_mul + b[i] * l->skip_mul + 32768) >> 16, l->relu);
    } else if (l->op == GLOBAL_AVG) {
        unsigned area = l->width * l->width;
        for (unsigned c = 0; c < l->channels; ++c) {
            int sum = 0;
            for (unsigned p = 0; p < area; ++p)
                sum += a[p * l->channels + c];
            out[c] = (sum + (int)area / 2) / (int)area; // 输入来自ReLU。
        }
    } else {
        for (unsigned y = 0; y < l->out_w; ++y)
            for (unsigned x = 0; x < l->out_w; ++x)
                for (unsigned c = 0; c < l->channels; ++c) {
                    int val = -127;
                    for (unsigned dy = 0; dy < l->kernel; ++dy)
                        for (unsigned dx = 0; dx < l->kernel; ++dx) {
                            int iy = (int)(y * l->stride + dy) - (int)l->pad,
                                ix = (int)(x * l->stride + dx) - (int)l->pad;
                            if ((unsigned)iy >= l->width || (unsigned)ix >= l->width)
                                continue;
                            int pix = a[(iy * l->width + ix) * l->channels + c];
                            if (pix > val)
                                val = pix;
                        }
                    out[(y * l->out_w + x) * l->channels + c] = val;
                }
    }
}

int main(void) {
    const uint64_t begin = tb_read_mcycle();
    for (unsigned i = 0; i < 224 * 224 * 3; i += 3)
        for (unsigned c = 0; c < 3; ++c)
            ((int8_t *)arena)[i + c] = input_lut[c][rgb_input[i + c]];
    for (unsigned n = 0; n < sizeof(layers) / sizeof(layers[0]); ++n) {
        const Layer *l = layers + n;
        uint64_t start = tb_read_mcycle();
        if (l->op == CONV || l->op == CLASSIFIER) {
            int err = matmul(l);
            if (err) {
                print_u32_line("NPU error:", err);
                return err;
            }
        } else
            scalar(l);
        uint32_t elapsed = (uint32_t)(tb_read_mcycle() - start);
        print_u32_line("Layer cycles:", elapsed);
    }
    const int *scores = (int *)(arena + LOGITS_OFFSET);
    unsigned best = 0;
    for (unsigned c = 1; c < 1001; ++c)
        if (scores[c] > scores[best])
            best = c;
    uint64_t cycles = tb_read_mcycle() - begin;
    print_u32_line("Network cycles hi:", (uint32_t)(cycles >> 32));
    print_u32_line("Network cycles lo:", (uint32_t)cycles);
    print_u32_line("ImageNet class:", best - 1);
    return 0;
}
