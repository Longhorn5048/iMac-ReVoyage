#include "../src/hybrid_tiles.h"
#include <assert.h>
#include <stdio.h>
static uint8_t *load(const char *root, const char *name, size_t *size) {
    char path[2048]; snprintf(path,sizeof(path),"%s/%s",root,name);
    FILE *f=fopen(path,"rb"); assert(f); fseek(f,0,SEEK_END); *size=(size_t)ftell(f); rewind(f);
    uint8_t *p=malloc(*size+1); assert(p); assert(fread(p,1,*size,f)==*size); fclose(f); return p;
}
int main(int argc,char **argv) {
    assert(argc==2); size_t size, expected_size;
    uint8_t *initial=load(argv[1],"frame.initial",&size);
    struct tb_hybrid_frame first, changed, malformed;
    size_t offset=tb_hybrid_parse_frame(initial,size,&first);
    assert(offset==335 && first.count==40 && first.sequence==1 && size-offset==5);
    for (size_t n=0;n<=offset;n++) assert(!tb_hybrid_parse_frame(initial,n,&malformed));
    uint8_t saved=initial[0];initial[0]=2;assert(!tb_hybrid_parse_frame(initial,size,&malformed));initial[0]=saved;
    uint8_t count=initial[6];initial[6]=41;assert(!tb_hybrid_parse_frame(initial,size,&malformed));initial[6]=count;
    uint8_t *expected=load(argv[1],"expected.bgra",&expected_size);
    assert(expected_size==1920*1080*4);
    struct tb_hybrid_state state={0};tb_hybrid_present(&state,&first);
    for(unsigned tile=0;tile<40;tile++) {
        char name[64];snprintf(name,sizeof(name),"patch.%u",tile);
        size_t patch_size;uint8_t *p=load(argv[1],name,&patch_size);
        unsigned i,w,h;uint8_t *pixels=tb_hybrid_decode_patch(&state,p,patch_size,&i,&w,&h);
        assert(pixels && i==tile);
        unsigned x=(tile%8)*256,y=(tile/8)*256;
        for(unsigned row=0;row<h;row++) assert(!memcmp(pixels+row*w*4,expected+((y+row)*1920+x)*4,w*4));
        free(pixels);
        for(size_t n=0;n<=15;n++) assert(!tb_hybrid_decode_patch(&state,p,n,&i,&w,&h));
        p[patch_size]=0;assert(!tb_hybrid_decode_patch(&state,p,patch_size+1,&i,&w,&h));
        p[patch_size-1]^=1;assert(!tb_hybrid_decode_patch(&state,p,patch_size,&i,&w,&h));p[patch_size-1]^=1;
        uint8_t pw=p[11];p[11]=2;assert(!tb_hybrid_decode_patch(&state,p,patch_size,&i,&w,&h));p[11]=pw;
        state.valid[tile]=1;
        assert(!tb_hybrid_decode_patch(&state,p,patch_size,&i,&w,&h));free(p);
    }
    tb_hybrid_present(&state,&first);for(unsigned i=0;i<40;i++)assert(state.valid[i]);
    size_t changed_size;uint8_t *second=load(argv[1],"frame.changed",&changed_size);
    assert(tb_hybrid_parse_frame(second,changed_size,&changed)==offset);
    tb_hybrid_present(&state,&changed);assert(!state.valid[0]);
    for(unsigned i=1;i<40;i++)assert(state.valid[i]);
    // Old patch after a jumped/dropped frame must never become an overlay.
    size_t old_size;uint8_t *old=load(argv[1],"patch.0",&old_size);
    unsigned i,w,h;assert(!tb_hybrid_decode_patch(&state,old,old_size,&i,&w,&h));
    size_t new_size;uint8_t *fresh=load(argv[1],"patch.changed",&new_size);
    uint8_t *pixels=tb_hybrid_decode_patch(&state,fresh,new_size,&i,&w,&h);assert(pixels && pixels[0]==99);free(pixels);
    memset(&state,0,sizeof(state));assert(!tb_hybrid_decode_patch(&state,fresh,new_size,&i,&w,&h));
    free(initial);free(expected);free(second);free(old);free(fresh);
    puts("Hybrid Catalina C: 1080p RGB exactness, edge tiles, invalidation, stale patches, malformed and truncated input passed");
    return 0;
}
