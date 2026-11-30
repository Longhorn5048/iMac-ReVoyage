#ifndef REVOYAGE_CHROMA_DOUBLING_H
#define REVOYAGE_CHROMA_DOUBLING_H
#include <stddef.h>
#include <stdint.h>
#include <string.h>

/* Carries a full-chroma desktop inside ordinary 4:2:0 video. Every BGRA
 * source pixel becomes a 2x2 luma block and exactly one CbCr sample, so the
 * half-resolution chroma plane of the doubled frame holds one sample per
 * source pixel. A receiver that scales the frame back by two shows the
 * source at 4:4:4.
 *
 * full_range selects full-range BT.601 (SDL_YUV_CONVERSION_JPEG on the
 * receiver); otherwise limited-range BT.709 (SDL_YUV_CONVERSION_BT709). */
static inline uint8_t rv_chroma_clamp(int32_t value) {
    return (uint8_t)(value < 0 ? 0 : value > 255 ? 255 : value);
}

static inline int rv_chroma_doubled_nv12_from_bgra(const uint8_t *bgra, size_t bgra_stride,
                                                   size_t width, size_t height,
                                                   uint8_t *luma, size_t luma_stride,
                                                   uint8_t *cbcr, size_t cbcr_stride,
                                                   int full_range) {
    if (!bgra || !luma || !cbcr || width == 0 || height == 0 || width > 16384 || height > 16384 ||
        bgra_stride < width * 4 || luma_stride < width * 2 || cbcr_stride < width * 2) return 0;
    /* 16.16 fixed point rows for Y, Cb, Cr; columns R, G, B. */
    static const int32_t full601[3][3] = {
        { 19595, 38470, 7471 }, { -11059, -21709, 32768 }, { 32768, -27439, -5329 }
    };
    static const int32_t video709[3][3] = {
        { 11966, 40254, 4064 }, { -6596, -22189, 28785 }, { 28785, -26145, -2640 }
    };
    const int32_t (*m)[3] = full_range ? full601 : video709;
    const int32_t luma_bias = (full_range ? 0 : 16 << 16) + 32768;
    const int32_t chroma_bias = (128 << 16) + 32768;
    for (size_t row = 0; row < height; row++) {
        const uint8_t *src = bgra + row * bgra_stride;
        uint8_t *y = luma + row * 2 * luma_stride;
        uint8_t *c = cbcr + row * cbcr_stride;
        for (size_t col = 0; col < width; col++) {
            const int32_t b = src[col * 4], g = src[col * 4 + 1], r = src[col * 4 + 2];
            const uint8_t value = rv_chroma_clamp((m[0][0] * r + m[0][1] * g + m[0][2] * b + luma_bias) >> 16);
            y[col * 2] = value;
            y[col * 2 + 1] = value;
            c[col * 2] = rv_chroma_clamp((m[1][0] * r + m[1][1] * g + m[1][2] * b + chroma_bias) >> 16);
            c[col * 2 + 1] = rv_chroma_clamp((m[2][0] * r + m[2][1] * g + m[2][2] * b + chroma_bias) >> 16);
        }
        memcpy(y + luma_stride, y, width * 2);
    }
    return 1;
}

#endif
