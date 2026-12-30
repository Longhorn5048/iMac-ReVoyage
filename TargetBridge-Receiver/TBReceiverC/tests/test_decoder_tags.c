/* Delayed software-decoder output must retain the source frame's tile tag.
 * Replace FFmpeg send/receive; no codec, GPU, window or device is opened. */
#include <libavcodec/avcodec.h>
#include <assert.h>
static int packet_count, emitted;
static int64_t tags[4];
static int fake_send(AVCodecContext *ctx, const AVPacket *packet) {
    (void)ctx; tags[packet_count++]=packet->pts; emitted=0; return 0;
}
static int fake_receive(AVCodecContext *ctx, AVFrame *frame) {
    (void)ctx;
    if(packet_count<2 || emitted++) return AVERROR(EAGAIN);
    static uint8_t y[4]={16,16,16,16},uv[2]={128,128};
    frame->format=AV_PIX_FMT_NV12;frame->width=2;frame->height=2;
    frame->pts=tags[packet_count-2];
    frame->data[0]=y;frame->data[1]=uv;frame->linesize[0]=frame->linesize[1]=2;
    return 0;
}
#define avcodec_send_packet fake_send
#define avcodec_receive_frame fake_receive
#include "../src/decoder.c"
static uint64_t observed[4];static unsigned count;
static void frame(const uint8_t *y,int ys,const uint8_t *uv,int us,int w,int h,void *context) {
    (void)y;(void)uv;assert(ys==2 && us==2 && w==2 && h==2);
    observed[count++]=tb_dec_frame_tag(context);
}
int main(void) {
    struct tb_decoder *d=tb_dec_create(frame,NULL);assert(d);d->ud=d;d->opened=1;
    uint8_t avcc[]={0,0,0,1,0x65};
    assert(tb_dec_feed_frame_tagged(d,avcc,sizeof(avcc),1)==0 && count==0);
    assert(tb_dec_feed_frame_tagged(d,avcc,sizeof(avcc),7)==0 && count==1 && observed[0]==1);
    assert(tb_dec_feed_frame_tagged(d,avcc,sizeof(avcc),12)==0 && count==2 && observed[1]==7);
    assert(tb_dec_feed_frame(d,avcc,sizeof(avcc))==0 && count==3 && observed[2]==12);
    tb_dec_destroy(d);
    puts("Delayed decoder tags preserve the original video/tile revision (no hardware)");
    return 0;
}
