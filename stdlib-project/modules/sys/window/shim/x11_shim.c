/* C impl module for sys.window's X11 backend, the twin of x11_shim.nim. */
#define _DEFAULT_SOURCE 1
#include "tuck_shim.h"
#include <X11/Xlib.h>
#pragma comment(lib, "X11")

typedef struct { Display *dpy; Window id, root; } Win;      /* no dpy: closed */
TUCK_TABLE(Win, wins)
static Win *win_of(int64_t h) { return wins_at(h) && wins_at(h)->dpy ? wins_at(h) : 0; }

/* A window handle >= 0, or -1 when there is no X server. */
int64_t tuck_xOpen(tk_str title, int64_t w, int64_t h) {
  Win v = {XOpenDisplay(0), 0, 0};
  char *name;
  if (!v.dpy) return -1;
  v.root = DefaultRootWindow(v.dpy);
  v.id = XCreateSimpleWindow(v.dpy, v.root, 0, 0, (unsigned)w, (unsigned)h, 0, 0,
                             BlackPixel(v.dpy, DefaultScreen(v.dpy)));
  name = tuck_cstr(title);
  XStoreName(v.dpy, v.id, name);
  free(name);
  XSelectInput(v.dpy, v.id, KeyPressMask | KeyReleaseMask | ButtonPressMask | ButtonReleaseMask |
                                PointerMotionMask);
  XMapWindow(v.dpy, v.id);
  XFlush(v.dpy);
  return wins_add(v);
}
/* An event as [kind, code, x, y]; false for one that is not input. */
static bool input(const XEvent *e, int64_t *r) {
  switch (e->type) {
  case KeyPress: case KeyRelease:
    r[0] = e->type == KeyPress ? 1 : 2;
    r[1] = e->xkey.keycode; r[2] = e->xkey.x; r[3] = e->xkey.y;
    return true;
  case ButtonPress: case ButtonRelease:
    r[0] = e->type == ButtonPress ? 3 : 4;
    r[1] = e->xbutton.button; r[2] = e->xbutton.x; r[3] = e->xbutton.y;
    return true;
  case MotionNotify:
    r[0] = 5; r[1] = 0; r[2] = e->xmotion.x; r[3] = e->xmotion.y;
    return true;
  default: return false;
  }
}
/* One input event, or empty after the timeout. */
tk_seq tuck_xPoll(int64_t h, int64_t timeoutMs) {
  Win *w = win_of(h);
  int64_t waited = 0, r[4];
  XEvent e;
  if (!w) return tuck_none;
  while (XPending(w->dpy) == 0) {
    if (waited++ >= timeoutMs) return tuck_none;
    tk_sleep_ms(1);
  }
  while (XPending(w->dpy) > 0) {
    XNextEvent(w->dpy, &e);
    if (input(&e, r)) return tk_seq_of(r, 4, sizeof *r);
  }
  return tuck_none;
}
/* Send a key event to our own window, the way a test or a script drives input. */
void tuck_xInject(int64_t h, int64_t code, bool down) {
  Win *w = win_of(h);
  XEvent e = {0};
  if (!w) return;
  e.xkey.type = down ? KeyPress : KeyRelease;
  e.xkey.display = w->dpy;
  e.xkey.window = w->id;
  e.xkey.root = w->root;
  e.xkey.keycode = (unsigned)code;
  e.xkey.same_screen = True;
  XSendEvent(w->dpy, w->id, False, down ? KeyPressMask : KeyReleaseMask, &e);
  XSync(w->dpy, False);
}
void tuck_xPresent(int64_t h) {
  if (win_of(h)) XFlush(win_of(h)->dpy);
}
void tuck_xClose(int64_t h) {
  Win *w = win_of(h);
  if (!w) return;
  XDestroyWindow(w->dpy, w->id);
  XCloseDisplay(w->dpy);
  w->dpy = 0;
}
