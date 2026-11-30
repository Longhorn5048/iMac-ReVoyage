#include "../../../TargetBridge-Shared/ChromaDoubling.h"
#include <assert.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>

/* The receiver's SDL2 NV12 shader constants (SDL_shaders_gl.c). */
static void sdl_rgb(int full, double y, double cb, double cr, double *rgb) {
    if (full) {
        cb -= 128; cr -= 128;
        rgb[0] = y + 1.402 * cr; rgb[1] = y - 0.3441 * cb - 0.7141 * cr; rgb[2] = y + 1.772 * cb;
    } else {
        y = (y - 16) * 1.1644; cb -= 128; cr -= 128;
        rgb[0] = y + 1.7927 * cr; rgb[1] = y - 0.2132 * cb - 0.5329 * cr; rgb[2] = y + 2.1124 * cb;
    }
}

int main(void) {
    enum { W = 18, H = 18 * 18 };
    static uint8_t bgra[W * H * 4 + 64], luma[(W * 2 + 6) * H * 2], cbcr[(W * 2 + 10) * H];
    const size_t src_stride = W * 4 + 0, y_stride = W * 2 + 6, c_stride = W * 2 + 10;
    for (int i = 0; i < W * H; i++) {
        bgra[i * 4] = (uint8_t)((i % 18) * 15); bgra[i * 4 + 1] = (uint8_t)((i / 18 % 18) * 15);
        bgra[i * 4 + 2] = (uint8_t)((i / 324) * 15); bgra[i * 4 + 3] = 255;
    }
    for (int full = 0; full <= 1; full++) {
        assert(rv_chroma_doubled_nv12_from_bgra(bgra, src_stride, W, H, luma, y_stride, cbcr, c_stride, full));
        double worst = 0;
        for (int row = 0; row < H; row++) for (int col = 0; col < W; col++) {
            const uint8_t *y = luma + (size_t)row * 2 * y_stride + col * 2;
            assert(y[0] == y[1] && y[0] == y[y_stride] && y[0] == y[y_stride + 1]);
            const uint8_t *c = cbcr + (size_t)row * c_stride + col * 2;
            double rgb[3]; sdl_rgb(full, y[0], c[0], c[1], rgb);
            const uint8_t *s = bgra + (size_t)row * src_stride + col * 4;
            for (int k = 0; k < 3; k++) {
                double error = fabs(rgb[k] - s[2 - k]);
                if (error > worst) worst = error;
            }
        }
        printf("chroma doubling %s worst error %.2f\n", full ? "full601" : "video709", worst);
        assert(worst < (full ? 2.0 : 3.5));
    }
    /* Pure red text on white keeps full chroma at every pixel boundary. */
    uint8_t line[8] = { 0, 0, 255, 255, 255, 255, 255, 255 }, ly[8], lc[4];
    assert(rv_chroma_doubled_nv12_from_bgra(line, 8, 2, 1, ly, 4, lc, 4, 1));
    assert(lc[1] == 255 && lc[0] < 90 && lc[2] == 128 && lc[3] == 128 && ly[2] == 255);
    assert(!rv_chroma_doubled_nv12_from_bgra(line, 7, 2, 1, ly, 4, lc, 4, 1));
    assert(!rv_chroma_doubled_nv12_from_bgra(line, 8, 2, 1, ly, 3, lc, 4, 1));
    return 0;
}
