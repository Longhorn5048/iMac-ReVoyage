#ifndef TB_GESTURE_BRIDGE_H
#define TB_GESTURE_BRIDGE_H
#include <stddef.h>

typedef void (*tb_gesture_space_switch_callback)(int direction, void *context);

void tb_gesture_bridge_install(tb_gesture_space_switch_callback callback, void *context);
void tb_gesture_bridge_set_active(int active);

/* Returns 1 if the given SDL_Window's Cocoa window is on the active macOS
 * Space (or can't be determined), 0 if it is on a different Space. */
int tb_window_on_active_space(void *sdl_window);
void tb_window_order_out_if_visible(void *native_window);
void tb_receiver_install_lifecycle_menu(void);
/* Host system sleep is independent of Sender/display sleep. */
int tb_receiver_host_is_sleeping(void);


/* Strict JSON numeric validation; invalid input never changes backlight. */
int tb_receiver_parse_brightness(const unsigned char *bytes, size_t len, double *level);

#endif
