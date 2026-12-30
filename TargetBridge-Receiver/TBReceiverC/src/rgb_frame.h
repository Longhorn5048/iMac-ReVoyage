#ifndef TB_RGB_FRAME_H
#define TB_RGB_FRAME_H
#include <stdint.h>
#include <stdlib.h>
#include <zlib.h>
static uint32_t tb_rgb_u32(const uint8_t *p) {
    return (uint32_t)p[0]<<24 | (uint32_t)p[1]<<16 | (uint32_t)p[2]<<8 | p[3];
}
/* Returns an owned BGRA buffer only after validating exact input/output sizes.
 * No decode of peer-controlled dimensions is attempted beyond 1080p. */
static uint8_t *tb_rgb_decode(const uint8_t *p, size_t len, int *w, int *h) {
    if (!p || len <= 17 || len > 8400000 || p[0] != 2) return NULL;
    uint32_t width=tb_rgb_u32(p+1), height=tb_rgb_u32(p+5);
    uint32_t stride=tb_rgb_u32(p+9), size=tb_rgb_u32(p+13);
    if (!width || !height || width>1920 || height>1080 || stride!=width*4 || size!=stride*height) return NULL;
    uint8_t *pixels=malloc(size);
    if (!pixels) return NULL;
    z_stream stream={0};
    stream.next_in=(Bytef *)(p+17); stream.avail_in=(uInt)(len-17);
    stream.next_out=pixels; stream.avail_out=size;
    if (inflateInit(&stream)!=Z_OK) { free(pixels); return NULL; }
    int status=inflate(&stream, Z_FINISH);
    int valid=status==Z_STREAM_END && stream.total_in==len-17 && stream.total_out==size;
    inflateEnd(&stream);
    if (!valid) { free(pixels); return NULL; }
    *w=(int)width; *h=(int)height;
    return pixels;
}
#endif
