#define SIDECAR_NVENC_ALIGN_ONLY 1
#include "nvenc_encoder.h"

#include <assert.h>
#include <stdio.h>

int main(void) {
    int w = 0, h = 0;

    sidecar_align16_down(3180, 2384, &w, &h);
    assert(w == 3168 && h == 2384);

    sidecar_align16_down(3052, 2384, &w, &h);
    assert(w == 3040 && h == 2384);

    sidecar_align16_down(2736, 2048, &w, &h);
    assert(w == 2736 && h == 2048);

    sidecar_align16_down(1584, 1184, &w, &h);
    assert(w == 1584 && h == 1184);

    sidecar_align16_down(14, 15, &w, &h);
    assert(w == 14 && h == 14);

    sidecar_align16_down(0, -4, &w, &h);
    assert(w == 0 && h == 0);

    puts("PASS test_nvenc_align (6/6)");
    return 0;
}
