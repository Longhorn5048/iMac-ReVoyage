#ifndef TB_HYBRID_TILES_H
#define TB_HYBRID_TILES_H
#include <stdint.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>
#include <zlib.h>
#define TB_HYBRID_EDGE 256
#define TB_HYBRID_MAX_TILES 40
struct tb_hybrid_frame {
    unsigned width, height, count;
    uint64_t sequence, versions[TB_HYBRID_MAX_TILES];
};
struct tb_hybrid_state {
    struct tb_hybrid_frame frame;
    uint8_t valid[TB_HYBRID_MAX_TILES];
};
static inline unsigned tb_hybrid_u16(const uint8_t *p) { return ((unsigned)p[0] << 8) | p[1]; }
static inline uint64_t tb_hybrid_u64(const uint8_t *p) {
    uint64_t v = 0; for (unsigned i = 0; i < 8; i++) v = (v << 8) | p[i]; return v;
}
/* Full per-frame revisions make dropped video frames self-contained. */
static inline size_t tb_hybrid_parse_frame(const uint8_t *p, size_t len, struct tb_hybrid_frame *f) {
    if (!p || !f || len < 16 || p[0] != 1) return 0;
    unsigned w = tb_hybrid_u16(p+1), h = tb_hybrid_u16(p+3), count = tb_hybrid_u16(p+5);
    uint64_t sequence = tb_hybrid_u64(p+7);
    if (!w || !h || w > 1920 || h > 1080 || !sequence || sequence > INT64_MAX ||
        count != ((w+255)/256)*((h+255)/256) || count > TB_HYBRID_MAX_TILES || len <= 15 + count*8) return 0;
    struct tb_hybrid_frame parsed = {.width=w, .height=h, .count=count, .sequence=sequence};
    for (unsigned i = 0; i < count; i++) {
        parsed.versions[i] = tb_hybrid_u64(p+15+i*8);
        if (!parsed.versions[i]) return 0;
    }
    *f = parsed; return 15 + count*8;
}
static inline void tb_hybrid_present(struct tb_hybrid_state *s, const struct tb_hybrid_frame *f) {
    int resized = s->frame.width != f->width || s->frame.height != f->height;
    for (unsigned i = 0; i < TB_HYBRID_MAX_TILES; i++)
        if (resized || i >= f->count || s->frame.versions[i] != f->versions[i]) s->valid[i] = 0;
    s->frame = *f;
}
/* Patch: version byte, BE16 tile, BE64 revision, BE16 w/h, exact zlib BGRA. */
static inline uint8_t *tb_hybrid_decode_patch(const struct tb_hybrid_state *s, const uint8_t *p, size_t len,
    unsigned *index, unsigned *width, unsigned *height) {
    if (!s || !p || !index || !width || !height || len <= 15 || len > 270000 || p[0] != 1) return NULL;
    unsigned i = tb_hybrid_u16(p+1), w = tb_hybrid_u16(p+11), h = tb_hybrid_u16(p+13);
    if (i >= s->frame.count || !s->frame.width || s->valid[i] || tb_hybrid_u64(p+3) != s->frame.versions[i]) return NULL;
    unsigned columns = (s->frame.width+255)/256;
    unsigned expected_w = s->frame.width - (i%columns)*256;
    unsigned expected_h = s->frame.height - (i/columns)*256;
    if (expected_w > 256) expected_w = 256;
    if (expected_h > 256) expected_h = 256;
    if (w != expected_w || h != expected_h) return NULL;
    size_t size = (size_t)w*h*4;
    uint8_t *pixels = malloc(size); if (!pixels) return NULL;
    z_stream z = {0}; z.next_in = (Bytef *)(p+15); z.avail_in = (uInt)(len-15);
    z.next_out = pixels; z.avail_out = (uInt)size;
    if (inflateInit(&z) != Z_OK) { free(pixels); return NULL; }
    int ok = inflate(&z, Z_FINISH) == Z_STREAM_END && !z.avail_in && z.total_out == size;
    inflateEnd(&z);
    if (!ok) { free(pixels); return NULL; }
    /* Ignore capture alpha: the remote desktop must remain opaque. */
    for (size_t a = 3; a < size; a += 4) pixels[a] = 255;
    *index = i; *width = w; *height = h; return pixels;
}
#endif
