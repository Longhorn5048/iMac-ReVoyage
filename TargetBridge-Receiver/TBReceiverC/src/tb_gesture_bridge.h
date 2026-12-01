#ifndef TB_GESTURE_BRIDGE_H
#define TB_GESTURE_BRIDGE_H
#include <stddef.h>

typedef void (*tb_gesture_space_switch_callback)(int direction, void *context);

void tb_gesture_bridge_install(tb_gesture_space_switch_callback callback, void *context);
void tb_gesture_bridge_set_active(int active);

/* Returns 1 if the given SDL_Window's Cocoa window is on the active macOS
 * Space (or can't be determined), 0 if it is on a different Space. */
int tb_window_on_active_space(void *sdl_window);
void tb_receiver_install_lifecycle_menu(void);
/* Declares the receiver windows as sRGB so macOS color-matches them to the panel. */
void tb_window_use_srgb(void);


/* Strict JSON numeric validation; invalid input never changes backlight. */
int tb_receiver_parse_brightness(const unsigned char *bytes, size_t len, double *level);

/* Changes whenever the iMac clipboard does; cheap enough to poll. */
long tb_pasteboard_change_count(void);

#endif
