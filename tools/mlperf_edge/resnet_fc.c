// ResNet-50 v1.5 classifier. The generated arrays use K-slab/group/K/lane order.
#define main lenet_reference_main
#include "lenet5.c"
#undef main
#include "resnet_fc_data.h"

int main(void) {
    enum { groups = 126, slab = 256, batch = 16 };
    clear_next_task = 1;
    // Exercise CPU reads of both ends of the external weight array.
    if (((const volatile int8_t*)weights)[0] != FIRST_WEIGHT ||
        ((const volatile int8_t*)weights)[sizeof(weights)-1] != LAST_WEIGHT) return 1;
    uint64_t start = tb_read_mcycle();
    if (dma_mvin(tile_bias,C_SPM_BASE,groups*32)) return 2;
    for (unsigned k = 0; k < 2048; k += slab) {
        if (load_dense_input(features+k,slab,NPU_MODE_OS)) return 3;
        for (unsigned g = 0; g < groups; g += batch) {
            unsigned count = groups-g < batch ? groups-g : batch;
            if (dma_mvin(weights+(k/slab*groups+g)*slab*8,B_SPM_BASE,count*slab*8)) return 4;
            for (unsigned j = 0; j < count; ++j) {
                unsigned n = g+j == groups-1 ? 1 : 8;
                if (submit_tile(0,j*slab,g+j,1,n,slab,NPU_MODE_OS)) return 5;
            }
            if (finish_batch()) return 6;
        }
    }
    if (dma_mvout(C_SPM_BASE,tile_c,groups*32)) return 7;
    print_u32_line("Classifier cycles:",tb_read_mcycle()-start);
    return 0;
}
