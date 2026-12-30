/* No codec session, GPU or display: verify hardware rejection and the renderer's
 * fallback format/stride/range contract, including malformed layouts. */
#include <assert.h>
#include <string.h>
#include "../src/decoder.c"
static unsigned calls;
static uint8_t captured_y[8], captured_uv[4];
static void capture(const uint8_t *y, int ys, const uint8_t *uv, int uvs, int w, int h, void *ud) {
    (void)ud; assert(w == 4 && h == 2 && uvs == 4); calls++;
    memcpy(captured_y, y, 4); memcpy(captured_y + 4, y + ys, 4); memcpy(captured_uv, uv, 4);
}
int main(void) {
    hw_pix_fmt = AV_PIX_FMT_VIDEOTOOLBOX;
    enum AVPixelFormat hardware[] = {AV_PIX_FMT_VIDEOTOOLBOX, AV_PIX_FMT_YUV420P, AV_PIX_FMT_NONE};
    enum AVPixelFormat software[] = {AV_PIX_FMT_YUV420P, AV_PIX_FMT_NONE};
    enum AVPixelFormat unsupported[] = {AV_PIX_FMT_YUV420P10LE, AV_PIX_FMT_NONE};
    assert(get_hw_format(NULL, hardware) == AV_PIX_FMT_VIDEOTOOLBOX);
    assert(get_hw_format(NULL, software) == AV_PIX_FMT_YUV420P);
    assert(get_hw_format(NULL, unsupported) == AV_PIX_FMT_NONE);
    struct tb_decoder *d = tb_dec_create(capture, NULL); assert(d);
    AVFrame *f = av_frame_alloc(); assert(f);
    uint8_t y[] = {16,32,64,235,99,99, 64,80,96,200,99,99}, u[] = {40,80,99}, v[] = {120,160,99};
    f->format=AV_PIX_FMT_YUV420P;f->width=4;f->height=2;
    f->data[0]=y;f->data[1]=u;f->data[2]=v;f->linesize[0]=6;f->linesize[1]=f->linesize[2]=3;
    assert(output_software_frame(d,f)==0 && calls==1);
    uint8_t uv[] = {40,120,80,160};assert(!memcmp(captured_uv,uv,4) && captured_y[0]==16 && captured_y[7]==200);
    f->data[0]=y+6;f->linesize[0]=-6;
    assert(output_software_frame(d,f)==0 && captured_y[0]==64 && captured_y[7]==235);
    uint8_t full_y[]={0,255,128,64,0,255,128,64},full_u[]={0,128},full_v[]={255,128};
    f->data[0]=full_y;f->data[1]=full_u;f->data[2]=full_v;f->linesize[0]=4;f->linesize[1]=f->linesize[2]=2;f->color_range=AVCOL_RANGE_JPEG;
    assert(output_software_frame(d,f)==0 && captured_y[0]==16 && captured_y[1]==235);
    assert(captured_uv[0]==16 && captured_uv[1]==240 && captured_uv[2]==128 && captured_uv[3]==128);
    unsigned before=calls;f->width=3;assert(output_software_frame(d,f)<0 && calls==before);
    f->width=4;f->linesize[1]=1;assert(output_software_frame(d,f)<0 && calls==before);
    f->linesize[1]=2;f->data[2]=NULL;assert(output_software_frame(d,f)<0 && calls==before);
    av_frame_free(&f);tb_dec_destroy(d);
    puts("Decoder fallback: hardware retry, planar NV12, padded/negative strides, full range and invalid layouts passed");
}
