/* sys.window's X11 backend, the one C file every backend links (x11_shim.h
 * says what each fn takes and gives). */
#define _DEFAULT_SOURCE 1
#include "x11_shim.h"
#include "tuck_handles.h"
#include <poll.h>
#include <string.h>
#include <time.h>
#include <X11/Xlib.h>
#pragma comment(lib, "X11")

typedef struct { Display *dpy; Window id, root; int64_t last[3]; } win;
static tuck_handles wins = TUCK_HANDLES;
#define WIN(h) ((win *)tuck_handle_at(&wins, h))

int64_t tk_x_open(const uint8_t *title, uint64_t size, int64_t w, int64_t h) {
  Display *dpy = XOpenDisplay(NULL);
  win *v;
  char *name;
  if (!dpy) return -1;
  v = calloc(1, sizeof *v);
  name = malloc((size_t)size + 1);
  if (!v || !name) abort();
  v->dpy = dpy;
  v->root = DefaultRootWindow(dpy);
  v->id = XCreateSimpleWindow(dpy, v->root, 0, 0, (unsigned)w, (unsigned)h, 0, 0,
                              BlackPixel(dpy, DefaultScreen(dpy)));
  memcpy(name, title, (size_t)size);
  name[size] = 0;
  XStoreName(dpy, v->id, name);
  free(name);
  XSelectInput(dpy, v->id, KeyPressMask | KeyReleaseMask | ButtonPressMask |
                               ButtonReleaseMask | PointerMotionMask);
  XMapWindow(dpy, v->id);
  XFlush(dpy);
  return tuck_handle_add(&wins, v);
}

/* An input event's kind, its code and position into `r`; 0 for any other. */
static int64_t input(const XEvent *e, int64_t *r) {
  switch (e->type) {
  case KeyPress: case KeyRelease:
    r[0] = e->xkey.keycode; r[1] = e->xkey.x; r[2] = e->xkey.y;
    return e->type == KeyPress ? 1 : 2;
  case ButtonPress: case ButtonRelease:
    r[0] = e->xbutton.button; r[1] = e->xbutton.x; r[2] = e->xbutton.y;
    return e->type == ButtonPress ? 3 : 4;
  case MotionNotify:
    r[0] = 0; r[1] = e->xmotion.x; r[2] = e->xmotion.y;
    return 5;
  default: return 0;
  }
}

static int64_t now_ms(void) {
  struct timespec t;
  clock_gettime(CLOCK_MONOTONIC, &t);
  return (int64_t)t.tv_sec * 1000 + t.tv_nsec / 1000000;
}

int64_t tk_x_poll(int64_t h, int64_t timeoutMs) {
  win *w = WIN(h);
  int64_t until = now_ms() + timeoutMs, kind;
  XEvent e;
  if (!w) return 0;
  for (;;) {
    while (XPending(w->dpy) > 0) {
      XNextEvent(w->dpy, &e);
      if ((kind = input(&e, w->last)) != 0) return kind;
    }
    int64_t left = until - now_ms();
    struct pollfd p = {ConnectionNumber(w->dpy), POLLIN, 0};
    if (left <= 0 || poll(&p, 1, (int)left) <= 0) return 0;
  }
}

int64_t tk_x_event(int64_t h, int64_t field) {
  win *w = WIN(h);
  return w && field >= 0 && field < 3 ? w->last[field] : 0;
}

void tk_x_inject(int64_t h, int64_t code, int64_t down) {
  win *w = WIN(h);
  XEvent e;
  if (!w) return;
  memset(&e, 0, sizeof e);
  e.xkey.type = down ? KeyPress : KeyRelease;
  e.xkey.display = w->dpy;
  e.xkey.window = w->id;
  e.xkey.root = w->root;
  e.xkey.keycode = (unsigned)code;
  e.xkey.same_screen = True;
  XSendEvent(w->dpy, w->id, False, down ? KeyPressMask : KeyReleaseMask, &e);
  XSync(w->dpy, False);
}

void tk_x_present(int64_t h) {
  win *w = WIN(h);
  if (w) XFlush(w->dpy);
}

void tk_x_close(int64_t h) {
  win *w = tuck_handle_take(&wins, h);
  if (!w) return;
  XDestroyWindow(w->dpy, w->id);
  XCloseDisplay(w->dpy);
  free(w);
}
