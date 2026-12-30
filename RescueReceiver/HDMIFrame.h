#ifndef REVOYAGE_HDMI_FRAME_H
#define REVOYAGE_HDMI_FRAME_H

#include <CoreVideo/CoreVideo.h>
#include <stdbool.h>
#include <stdlib.h>

/* A powered UVC card can keep emitting neutral black with no HDMI input.
 * This is only evidence in conjunction with explicit Sender sleep. Never use
 * a static image or an unsupported capture format as a reason to power off. */
static bool RVIsBlackHDMIFrame(CVPixelBufferRef pixels) {
    const OSType format = CVPixelBufferGetPixelFormatType(pixels);
    const bool nv12 = format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
                      format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange;
    const bool bgra = format == kCVPixelFormatType_32BGRA;
    const bool uyvy = format == kCVPixelFormatType_422YpCbCr8;
    if (!nv12 && !bgra && !uyvy && format != kCVPixelFormatType_422YpCbCr8_yuvs) return false;
    const size_t width = CVPixelBufferGetWidth(pixels), height = CVPixelBufferGetHeight(pixels);
    if (!width || !height || width % 2 || height % 2 ||
        (nv12 && CVPixelBufferGetPlaneCount(pixels) != 2) ||
        CVPixelBufferLockBaseAddress(pixels, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) return false;

    const uint8_t *base = nv12 ? CVPixelBufferGetBaseAddressOfPlane(pixels, 0) : CVPixelBufferGetBaseAddress(pixels);
    const size_t stride = nv12 ? CVPixelBufferGetBytesPerRowOfPlane(pixels, 0) : CVPixelBufferGetBytesPerRow(pixels);
    const uint8_t *uv = nv12 ? CVPixelBufferGetBaseAddressOfPlane(pixels, 1) : NULL;
    const size_t uvStride = nv12 ? CVPixelBufferGetBytesPerRowOfPlane(pixels, 1) : 0;
    const int black = format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ? 0 : 16;
    bool blank = base && width <= stride / (nv12 ? 1 : bgra ? 4 : 2);
    if (nv12) blank = blank && uv && width <= uvStride &&
        height <= CVPixelBufferGetHeightOfPlane(pixels, 0) && height / 2 <= CVPixelBufferGetHeightOfPlane(pixels, 1);
    // Sample on the video delegate queue without copying the image to AppKit.
    for (size_t row = 0; blank && row < height; row += 8) {
        const uint8_t *line = base + row * stride;
        for (size_t x = 0; x < width; x += 8) {
            if (bgra) {
                const uint8_t *p = line + 4 * x;
                blank = p[0] <= 3 && p[1] <= 3 && p[2] <= 3;
            } else {
                const uint8_t *pair = nv12 ? uv + (row / 2) * uvStride + x : line + 2 * x;
                int y = nv12 ? line[x] : pair[uyvy ? 1 : 0];
                int u = pair[nv12 || uyvy ? 0 : 1];
                int v = pair[nv12 ? 1 : uyvy ? 2 : 3];
                blank = y <= black + 3 && abs(u - 128) <= 3 && abs(v - 128) <= 3;
            }
            if (!blank) break;
        }
    }
    CVPixelBufferUnlockBaseAddress(pixels, kCVPixelBufferLock_ReadOnly);
    return blank;
}

#endif
