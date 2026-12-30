#include "../src/rgb_frame.h"
#include <assert.h>
#include <stdio.h>
#include <string.h>
static void put32(uint8_t *p, uint32_t n) { p[0]=n>>24; p[1]=n>>16; p[2]=n>>8; p[3]=n; }
int main(int argc, char **argv) {
    int w=0,h=0;
    if (argc==3) { // Decode real Swift-produced pixels for cross-language verification.
        FILE *f=fopen(argv[1],"rb"); assert(f); fseek(f,0,SEEK_END); long n=ftell(f); rewind(f);
        uint8_t *packet=malloc(n); assert(fread(packet,1,n,f)==(size_t)n); fclose(f);
        uint8_t *rgb=tb_rgb_decode(packet,n,&w,&h); assert(rgb);
        f=fopen(argv[2],"rb"); assert(f); uint8_t *expected=malloc((size_t)w*h*4);
        assert(fread(expected,1,(size_t)w*h*4,f)==(size_t)w*h*4); assert(fgetc(f)==EOF); fclose(f);
        assert(!memcmp(rgb,expected,(size_t)w*h*4)); free(expected); free(rgb); free(packet);
        printf("Swift capture -> zlib wire -> C receiver: %dx%d BGRA exact match\n",w,h); return 0;
    }
    uint8_t input[8*4*4]; for(size_t i=0;i<sizeof(input);i++) input[i]=(uint8_t)(i*71);
    uint8_t packet[1024]={2}; put32(packet+1,8); put32(packet+5,4); put32(packet+9,32); put32(packet+13,sizeof(input));
    uLongf size=sizeof(packet)-17; assert(compress2(packet+17,&size,input,sizeof(input),1)==Z_OK); size+=17;
    uint8_t *output=tb_rgb_decode(packet,size,&w,&h); assert(output && w==8 && h==4 && !memcmp(input,output,sizeof(input))); free(output);
    for(size_t n=0;n<size;n++) assert(!tb_rgb_decode(packet,n,&w,&h));
    assert(!tb_rgb_decode(packet,size+1,&w,&h));
    packet[size-1]^=1; assert(!tb_rgb_decode(packet,size,&w,&h)); packet[size-1]^=1;
    put32(packet+1,1921); assert(!tb_rgb_decode(packet,size,&w,&h)); put32(packet+1,8);
    put32(packet+5,1081); assert(!tb_rgb_decode(packet,size,&w,&h)); put32(packet+5,4);
    put32(packet+9,UINT32_MAX); assert(!tb_rgb_decode(packet,size,&w,&h)); put32(packet+9,32);
    put32(packet+13,sizeof(input)-4); assert(!tb_rgb_decode(packet,size,&w,&h));
    puts("RGB validation: lossless roundtrip, truncation, trailing bytes, corrupt stream, dimensions and overflow passed");
}
