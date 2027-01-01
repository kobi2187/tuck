/* sys.window's X11 backend: the C every backend calls (x11.tuck declares it).
 * The `Display*` and the window id stay in x11_shim.c; Tuck holds a handle
 * (>= 0). An input event comes back as its kind, and its code and position
 * are read after it, one number each. */
#ifndef TK_X11_SHIM_H
#define TK_X11_SHIM_H
#include <stdint.h>

/* A window handle, or -1 when there is no X server. */
int64_t tk_x_open(const uint8_t *title, uint64_t size, int64_t w, int64_t h);
/* The next input event's kind: 1 key down, 2 key up, 3 button down, 4 button
 * up, 5 pointer moved; 0 when none came within `timeoutMs`. */
int64_t tk_x_poll(int64_t h, int64_t timeoutMs);
/* The last polled event's key or button code (0), x (1) or y (2). */
int64_t tk_x_event(int64_t h, int64_t field);
/* A key event sent to our own window, the way a test or a script drives input. */
void tk_x_inject(int64_t h, int64_t code, int64_t down);
void tk_x_present(int64_t h);
void tk_x_close(int64_t h);
#endif
