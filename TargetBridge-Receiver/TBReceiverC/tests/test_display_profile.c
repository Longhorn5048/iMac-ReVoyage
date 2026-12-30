/* Real display implementation with all screen/backlight/SDL queries replaced.
 * No window, display configuration or physical brightness changes occur. */
#include <CoreGraphics/CoreGraphics.h>
#include <SDL.h>
#include <SDL_syswm.h>
#include <dlfcn.h>
#include <assert.h>
#include <math.h>
#include <string.h>
#include <stdio.h>
#include <stdlib.h>
#include <IOKit/graphics/IOGraphicsTypes.h>
struct fake_mode { size_t w, h, lw, lh; uint32_t flags; double hz; };
static struct fake_mode current, native, scaled;
static CGError fake_active(uint32_t count, CGDirectDisplayID *ids, uint32_t *found) {
    assert(count >= 2); ids[0] = 99; ids[1] = 2; *found = 2; return kCGErrorSuccess;
}
static CGDirectDisplayID fake_main(void) { return 99; }
static boolean_t fake_builtin(CGDirectDisplayID id) { return id == 2; }
static CGDisplayModeRef fake_current(CGDirectDisplayID id) { assert(id == 2); return (CGDisplayModeRef)&current; }
static CFArrayRef fake_modes(CGDirectDisplayID id, CFDictionaryRef options) {
    assert(id == 2); (void)options;
    const void *items[] = {&scaled, &native};
    return CFArrayCreate(NULL, items, 2, NULL);
}
static size_t fake_pw(CGDisplayModeRef m) { return ((struct fake_mode *)m)->w; }
static size_t fake_ph(CGDisplayModeRef m) { return ((struct fake_mode *)m)->h; }
static size_t fake_lw(CGDisplayModeRef m) { return ((struct fake_mode *)m)->lw; }
static size_t fake_lh(CGDisplayModeRef m) { return ((struct fake_mode *)m)->lh; }
static double fake_hz(CGDisplayModeRef m) { return ((struct fake_mode *)m)->hz; }
static uint32_t fake_flags(CGDisplayModeRef m) { return ((struct fake_mode *)m)->flags; }
static void fake_release(CGDisplayModeRef m) { (void)m; }
static CGSize fake_mm(CGDirectDisplayID id) { assert(id == 2); return CGSizeMake(477, 268); }
static uint32_t fake_identity(CGDirectDisplayID id) { assert(id == 2); return 123; }
static int fake_index(SDL_Window *w) { (void)w; return 1; }
static const char *fake_name(int index) { assert(index == 1); return "iMac built-in"; }
static void fake_window(SDL_Window *w, int *x, int *y) { (void)w; *x = 980; *y = 620; }
static int drawable_width = 980;
static int fake_drawable(SDL_Renderer *r, int *x, int *y) { (void)r; *x = drawable_width; *y = 1080; return 0; }
static SDL_Event queued_events[16];
static unsigned event_count, event_index, texture_creates, texture_copies;
static unsigned video_copies, scale_changes, rgb_updates;
static int hybrid_test;
static unsigned hybrid_updates, hybrid_copies;
static const uint8_t *expected_rgb;
static SDL_ScaleMode last_scale;
static int fake_poll(SDL_Event *event) {
    if (event_index == event_count) return 0;
    *event = queued_events[event_index++]; return 1;
}
static void queue_key(Uint32 type, SDL_Scancode code, SDL_Keycode sym, Uint16 mods, Uint8 repeat) {
    assert(event_count < 16);
    SDL_Event *event = &queued_events[event_count++]; memset(event, 0, sizeof(*event));
    event->type = type; event->key.repeat = repeat;
    event->key.keysym.scancode = code; event->key.keysym.sym = sym; event->key.keysym.mod = mods;
}
static SDL_Texture *fake_texture(SDL_Renderer *r, Uint32 format, int access, int w, int h) {
    (void)r; (void)access;
    if (format == SDL_PIXELFORMAT_NV12) { assert(w == 1920 && h == 1080); return (SDL_Texture *)72; }
    if (format == SDL_PIXELFORMAT_BGRA32 && w == 1920 && h == 1080) return (SDL_Texture *)(uintptr_t)(hybrid_test ? 73 : 72);
    assert(format == SDL_PIXELFORMAT_ARGB8888 && w == drawable_width && (h == 56 || h == 70));
    texture_creates++; return (SDL_Texture *)72;
}
static int fake_texture_blend(SDL_Texture *texture, SDL_BlendMode mode) { assert(mode == (texture == (SDL_Texture *)73 ? SDL_BLENDMODE_NONE : SDL_BLENDMODE_BLEND)); return 0; }
static int fake_texture_update(SDL_Texture *texture, const SDL_Rect *rect, const void *pixels, int pitch) {
    if (texture == (SDL_Texture *)73) {
        assert(rect && rect->x == 0 && rect->y == 0 && rect->w == 256 && rect->h == 256 && pitch == 1024);
        const uint8_t *p = pixels; assert(p[0] == 13 && p[3] == 255); hybrid_updates++; return 0;
    }
    (void)texture; assert(!rect && pixels && pitch == drawable_width * 4);
    if (expected_rgb) { assert(!memcmp(pixels, expected_rgb, 1920*1080*4)); rgb_updates++; return 0; }
    const unsigned char *data = pixels;
    assert(data[3] > 200); /* Opaque enough to read over video. */
    const char *preview = getenv("TB_DEBUG_PREVIEW_PATH");
    if (preview) {
        FILE *file = fopen(preview, "wb"); assert(file);
        int h = drawable_width >= 1600 ? 70 : 56;
        fprintf(file, "P6\n%d %d\n255\n", drawable_width, h);
        for (int i = 0; i < drawable_width * h; ++i) {
            unsigned char rgb[] = {data[i*4+2], data[i*4+1], data[i*4]};
            assert(fwrite(rgb, 1, 3, file) == 3);
        }
        fclose(file);
    }
    return 0;
}
static int fake_texture_copy(SDL_Renderer *r, SDL_Texture *texture, const SDL_Rect *src, const SDL_Rect *dst) {
    if (texture == (SDL_Texture *)73) {
        assert(src && dst && src->x == 0 && src->w == 256 && dst->w == 256);
        hybrid_copies++; return 0;
    }
    if (!dst) { assert(!src); video_copies++; return 0; }
    (void)r; (void)texture; assert(!src && dst && dst->x == 0 && dst->y == 0 && dst->w == drawable_width);
    texture_copies++; return 0;
}
static void fake_texture_destroy(SDL_Texture *texture) { assert(texture == (SDL_Texture *)72); }
static int fake_scale(SDL_Texture *texture, SDL_ScaleMode scale) {
    if (texture == (SDL_Texture *)73) return 0;
    assert(texture == (SDL_Texture *)72); last_scale = scale; scale_changes++; return 0;
}
static int fake_clear(SDL_Renderer *renderer) { (void)renderer; return 0; }
static unsigned presents;
static void fake_present(SDL_Renderer *renderer) { (void)renderer; presents++; }
static int get_calls, set_calls, read_error, set_error;
static float backlight = 0.4f;
static int fake_get(CGDirectDisplayID id, float *value) { assert(id == 2); get_calls++; *value = backlight; return read_error; }
static int fake_set(CGDirectDisplayID id, float value) { assert(id == 2); set_calls++; if (!set_error) backlight = value; return set_error; }
static void *fake_open(const char *path, int flags) { (void)path; (void)flags; return (void *)1; }
static void *fake_symbol(void *lib, const char *name) {
    (void)lib; return strcmp(name, "DisplayServicesSetBrightness") == 0 ? (void *)fake_set : (void *)fake_get;
}
static int fake_close(void *lib) { (void)lib; return 0; }
#define CGGetActiveDisplayList fake_active
#define CGMainDisplayID fake_main
#define CGDisplayIsBuiltin fake_builtin
#define CGDisplayCopyDisplayMode fake_current
#define CGDisplayCopyAllDisplayModes fake_modes
#define CGDisplayModeGetPixelWidth fake_pw
#define CGDisplayModeGetPixelHeight fake_ph
#define CGDisplayModeGetWidth fake_lw
#define CGDisplayModeGetHeight fake_lh
#define CGDisplayModeGetRefreshRate fake_hz
#define CGDisplayModeGetIOFlags fake_flags
#define CGDisplayModeRelease fake_release
#define CGDisplayScreenSize fake_mm
#define CGDisplayVendorNumber fake_identity
#define CGDisplayModelNumber fake_identity
#define CGDisplaySerialNumber fake_identity
#define SDL_GetWindowDisplayIndex fake_index
#define SDL_GetDisplayName fake_name
#define SDL_GetWindowSize fake_window
#define SDL_GetRendererOutputSize fake_drawable
#define SDL_PollEvent fake_poll
#define SDL_CreateTexture fake_texture
#define SDL_SetTextureBlendMode fake_texture_blend
#define SDL_UpdateTexture fake_texture_update
#define SDL_RenderCopy fake_texture_copy
#define SDL_DestroyTexture fake_texture_destroy
#define SDL_SetTextureScaleMode fake_scale
#define SDL_RenderClear fake_clear
#define SDL_RenderPresent fake_present
#define dlopen fake_open
#define dlsym fake_symbol
#define dlclose fake_close
static Uint32 window_flags = SDL_WINDOW_HIDDEN;
static unsigned fullscreen_calls, window_hides, window_shows, window_raises;
static Uint32 fake_window_flags(SDL_Window *w) { (void)w; return window_flags; }
static int fake_fullscreen(SDL_Window *w, Uint32 flags) { (void)w; fullscreen_calls++; window_flags = (window_flags & ~SDL_WINDOW_FULLSCREEN_DESKTOP) | flags; return 0; }
static void fake_hide(SDL_Window *w) { (void)w; window_hides++; window_flags |= SDL_WINDOW_HIDDEN; }
static void fake_show(SDL_Window *w) { (void)w; window_shows++; window_flags &= ~SDL_WINDOW_HIDDEN; }
static void fake_raise(SDL_Window *w) { (void)w; window_raises++; }
static void fake_size(SDL_Window *w, int x, int y) { (void)w; (void)x; (void)y; }
static int fake_cursor(int value) { return value; }
static CGError fake_display_cursor(CGDirectDisplayID id) { (void)id; return kCGErrorSuccess; }
static int native_visible;
static SDL_bool fake_wm_info(SDL_Window *w, SDL_SysWMinfo *info) {
    info->subsystem = SDL_SYSWM_COCOA;
    info->info.cocoa.window = (NSWindow *)w;
    return SDL_TRUE;
}
void fake_order_out(void *window) { assert(window == (void *)1); native_visible = 0; }
#define SDL_GetWindowWMInfo fake_wm_info
#define tb_window_order_out_if_visible fake_order_out
#define SDL_GetWindowFlags fake_window_flags
#define SDL_SetWindowFullscreen fake_fullscreen
#define SDL_HideWindow fake_hide
#define SDL_ShowWindow fake_show
#define SDL_RaiseWindow fake_raise
#define SDL_SetWindowSize fake_size
#define SDL_SetWindowPosition fake_size
#define SDL_ShowCursor fake_cursor
#define CGDisplayHideCursor fake_display_cursor
#define CGDisplayShowCursor fake_display_cursor
#include "../src/display.c"
static void test_sdr_color_contract(void) {
    /* Use the bundled SDL's real conversion, without a window/GPU. Check
     * black, white, mid-gray and RGB patches for limited-range BT.709. */
    const unsigned char yuv[][3] = {{16,128,128},{235,128,128},{126,128,128},
                                   {63,102,240},{173,42,26},{32,240,118}};
    const int rgb[][3] = {{0,0,0},{255,255,255},{128,128,128},
                          {255,0,0},{0,255,0},{0,0,255}};
    SDL_SetYUVConversionMode(SDL_YUV_CONVERSION_BT709);
    for (size_t i = 0; i < sizeof(yuv)/sizeof(yuv[0]); ++i) {
        unsigned char nv12[] = {yuv[i][0],yuv[i][0],yuv[i][0],yuv[i][0],yuv[i][1],yuv[i][2]};
        unsigned char pixels[16];
        assert(SDL_ConvertPixels(2, 2, SDL_PIXELFORMAT_NV12, nv12, 2,
                                SDL_PIXELFORMAT_RGBA32, pixels, 8) == 0);
        for (int p = 0; p < 4; ++p)
            for (int c = 0; c < 3; ++c) assert(abs((int)pixels[p*4+c] - rgb[i][c]) <= 3);
    }
    puts("SDR color contract: limited-range BT.709 black/white/gray/RGB conversion passed (no windows)");
}
int main(void) {
    struct tb_display focus = {.win=(SDL_Window *)1, .appliance=1, .preferred_fullscreen=1, .recovery_pending=1};
    tb_disp_refresh_window_mode(&focus);
    assert(window_flags & SDL_WINDOW_HIDDEN);
    focus.ren = (SDL_Renderer *)1;
    native_visible = 1; // Cocoa restored the window without updating SDL.
    tb_disp_render_status(&focus, NULL, NULL, NULL, NULL, NULL, NULL, NULL);
    tb_disp_poll_actions(&focus);
    assert(!native_visible && !presents && !window_raises);
    window_flags = SDL_WINDOW_SHOWN;
    native_visible = 1;
    tb_disp_render_connecting(&focus);
    tb_disp_poll_actions(&focus);
    assert(!native_visible && !presents && (window_flags & SDL_WINDOW_HIDDEN));
    focus.is_connecting = 0;
    focus.is_connected = 1; focus.recovery_pending = 0;
    tb_disp_refresh_window_mode(&focus);
    assert(!(window_flags & SDL_WINDOW_HIDDEN) && fullscreen_calls == 1);
    tb_disp_set_input_capture_active(&focus, 0);
    tb_disp_set_input_intercept_active(&focus, 0);
    assert(fullscreen_calls == 1 && window_shows == 1 && window_raises == 0);
    tb_disp_set_rescue_override(&focus, 1);
    assert((window_flags & SDL_WINDOW_HIDDEN) && !(window_flags & SDL_WINDOW_FULLSCREEN));
    assert(fullscreen_calls == 2);
    focus.recovery_pending = 1;
    tb_disp_set_rescue_override(&focus, 0);
    assert((window_flags & SDL_WINDOW_HIDDEN) && window_raises == 0);
    focus.recovery_pending = 0;
    tb_disp_refresh_window_mode(&focus);
    assert(!(window_flags & SDL_WINDOW_HIDDEN));
    native_visible = 1;
    tb_disp_poll_actions(&focus);
    assert(native_visible);
    test_sdr_color_contract();
    assert(tb_disp_choose_target() == 2); /* Main display is external. */
    struct tb_display d = {.target_display=2, .win=(SDL_Window *)1, .ren=(SDL_Renderer *)1};
    current = (struct fake_mode){1920,1080,960,540,0,60};
    scaled = (struct fake_mode){3200,1800,1600,900,0,60};
    native = (struct fake_mode){1920,1080,1920,1080,kDisplayModeNativeFlag,60};
    struct tb_display_info info;
    assert(tb_disp_get_info(&d, &info) == 0);
    assert(info.active_w == 1920 && info.active_h == 1080 && !info.hi_dpi && info.native_mode_known);
    assert(info.mode_w == 1920 && info.mode_h == 1080 && info.drawable_w == 980 && info.width_mm == 477);
    assert(strstr(info.identity, "internal"));
    current = (struct fake_mode){3840,2160,1920,1080,0,60};
    native = (struct fake_mode){5120,2880,2560,1440,kDisplayModeNativeFlag,60};
    assert(tb_disp_get_info(&d, &info) == 0 && info.active_w == 5120 && info.mode_w == 2560 && info.hi_dpi);
    native.flags = 0;
    assert(tb_disp_get_info(&d, &info) == 0 && !info.native_mode_known && info.active_w == 3840);
    double actual = 0;
    for (int i = 0; i < 4; ++i) {
        double values[] = {NAN, INFINITY, -0.1, 1.1};
        assert(tb_disp_set_brightness(&d, values[i], &actual) < 0 && set_calls == 0);
    }
    assert(tb_disp_set_brightness(&d, 0.5, &actual) == 0 && set_calls == 1 && get_calls == 1 && actual == 0.5);
    set_error = -1;
    assert(tb_disp_set_brightness(&d, 0.6, &actual) < 0 && actual == 0.5);
    set_error = 0; read_error = -1;
    assert(tb_disp_set_brightness(&d, 0.6, &actual) < 0);
    read_error = 0; backlight = NAN;
    assert(tb_disp_read_brightness(&d, &actual) < 0);
    d.target_display = 99; int previous = set_calls;
    assert(tb_disp_set_brightness(&d, 0.7, &actual) < 0 && set_calls == previous);
    d.input_capture_active = 1;
    queue_key(SDL_KEYDOWN, SDL_SCANCODE_D, SDLK_d, 0, 0);
    queue_key(SDL_KEYDOWN, SDL_SCANCODE_D, SDLK_d, 0, 1);
    queue_key(SDL_KEYUP, SDL_SCANCODE_D, SDLK_d, KMOD_GUI, 0);
    assert(tb_disp_poll_actions(&d) == TB_DISP_ACTION_TOGGLE_DEBUG);
    struct tb_input_event input;
    assert(!tb_disp_pop_input_event(&d, &input));
    queue_key(SDL_KEYDOWN, SDL_SCANCODE_R, SDLK_r, 0, 0);
    queue_key(SDL_KEYUP, SDL_SCANCODE_R, SDLK_r, 0, 0);
    assert(tb_disp_poll_actions(&d) == TB_DISP_ACTION_TOGGLE_RESCUE);
    assert(!tb_disp_pop_input_event(&d, &input));
    queue_key(SDL_KEYDOWN, SDL_SCANCODE_D, SDLK_d, KMOD_GUI, 0);
    queue_key(SDL_KEYUP, SDL_SCANCODE_D, SDLK_d, KMOD_GUI, 0);
    assert(!tb_disp_poll_actions(&d));
    assert(tb_disp_pop_input_event(&d, &input) && input.kind == TB_INPUT_EVENT_KEY_DOWN && input.key_code == 2);
    assert(tb_disp_pop_input_event(&d, &input) && input.kind == TB_INPUT_EVENT_KEY_UP && input.key_code == 2);
    drawable_width = 1920;
    tb_disp_set_debug_overlay(&d, 1,
        "串流中 | 1920 x 1080 | H.264 · NV12 8位 4:2:0 · HW | 面板 60.0 Hz | D: 信息  R: Rescue",
        "接收 60.0 / 提交 60.0 fps | 接收→提交 1.25 ms | 带宽 50.00 Mbps | 丢包率: 未测量 (TCP) | 合帧 0.0% | 解码错误 0");
    tb_disp_draw_debug(&d); tb_disp_draw_debug(&d);
    assert(texture_creates == 1 && texture_copies == 2); /* Cache per-frame drawing. */
    tb_disp_set_debug_overlay(&d, 0, "", "");
    tb_disp_draw_debug(&d);
    assert(texture_copies == 2 && !d.debug_tex);
    assert(tb_disp_debug_font_size("long diagnostic text", 17, 30) < 17);
    assert(tb_disp_ensure_texture(&d, 1920, 1080) == 0);
    assert(tb_disp_render_current(&d) == 1 && last_scale == SDL_ScaleModeNearest && scale_changes == 1);
    assert(tb_disp_render_current(&d) == 1 && scale_changes == 1);
    drawable_width = 980;
    assert(tb_disp_render_current(&d) == 1 && last_scale == SDL_ScaleModeLinear && scale_changes == 2);
    drawable_width = 1920;
    assert(tb_disp_render_current(&d) == 1 && last_scale == SDL_ScaleModeNearest && scale_changes == 3);
    assert(video_copies == 4);
    uint8_t *rgb = malloc(1920*1080*4); assert(rgb);
    for (int i=0;i<1920*1080*4;i++) rgb[i]=(uint8_t)(i*73);
    expected_rgb=rgb;
    assert(tb_disp_render_rgb(&d, rgb, 1920, 1080)==0);
    assert(d.tex_format==SDL_PIXELFORMAT_BGRA32 && rgb_updates==1);
    assert(tb_disp_ensure_texture(&d, 1920, 1080)==0 && d.tex_format==SDL_PIXELFORMAT_NV12);
    assert(tb_disp_render_rgb(&d, rgb, 1920, 1080)==0 && rgb_updates==2);
    expected_rgb=NULL; free(rgb);
    puts("RGB display: exact BGRA upload and NV12/RGB texture switching passed (no windows)");
    puts("video scaling: native 1:1 filtering and resized-window fallback passed (all SDL screen operations stubbed)");
    puts("display profile: internal target, native 1080p/5K, 1x/2x, debug size, brightness validation/failure/readback passed (all screen operations stubbed)");
    puts("debug overlay: real SDL shortcut routing, top placement, cached rasterization and text fitting passed (no windows)");
    hybrid_test = 1;
    assert(tb_disp_ensure_texture(&d, 1920, 1080) == 0);
    struct tb_hybrid_frame hf = {.width=1920,.height=1080,.count=40,.sequence=1};
    for (unsigned i=0;i<40;i++) hf.versions[i]=i+1;
    tb_disp_set_hybrid_frame(&d,&hf);
    uint8_t raw[256*256*4]; memset(raw,13,sizeof(raw));
    uLongf compressed_size=compressBound(sizeof(raw));
    uint8_t *patch=calloc(1,15+compressed_size); assert(patch);
    patch[0]=1;patch[10]=1;patch[11]=patch[13]=1;
    assert(compress2(patch+15,&compressed_size,raw,sizeof(raw),1)==Z_OK);
    tb_disp_begin_frame_batch(&d);
    assert(tb_disp_apply_hybrid_patch(&d,patch,15+compressed_size)==0 && hybrid_updates==1);
    assert(tb_disp_end_frame_batch(&d)==1 && hybrid_copies==1);
    assert(tb_disp_render_current(&d)==1 && hybrid_copies==2); /* Persists across base frames. */
    hf.sequence=7;hf.versions[0]=99;tb_disp_set_hybrid_frame(&d,&hf);
    assert(tb_disp_render_current(&d)==1 && hybrid_copies==2); /* Changed tile disappears. */
    assert(tb_disp_apply_hybrid_patch(&d,patch,15+compressed_size)<0 && hybrid_updates==1);
    hf.versions[0]=1;tb_disp_set_hybrid_frame(&d,&hf);
    assert(tb_disp_apply_hybrid_patch(&d,patch,15+compressed_size)==0 && hybrid_updates==2);
    assert(tb_disp_apply_hybrid_patch(&d,patch,15+compressed_size)==0 && hybrid_updates==2); /* ACK retry idempotence. */
    tb_disp_reset_hybrid(&d);
    assert(tb_disp_apply_hybrid_patch(&d,patch,15+compressed_size)<0);
    free(patch);
    puts("Hybrid SDL: bounded tile upload, persistent refinement, stale invalidation and reset passed (no windows)");
    return 0;
}
