/* The Tuck runtime for the C backend on a board (`--board:NAME`) and in a
 * kernel module (`--target:linux-kmod`, `windows-kmd`): what
 * tuck_rt.c leaves to the system, and the scheduler and the actors of
 * tuck_task.h. Twin of the other backends' metal runtimes (tuckrt_metal,
 * tuckrt_d_metal); linked instead of tuck_task.c and tuck_sys.c.
 *
 * Output, the exit and the interrupt mask are the board's (boards/common),
 * memory is picolibc's heap, and a program that uses none of a part pays for
 * none of it: the link drops what nothing names. */
#include "tuck_task.h"
#include <string.h>

/* --- saying and stopping ------------------------------------------------- */
static char words[160];
static volatile size_t words_n;

static void put(const char *p, size_t n) {
  /* Its own copy of the place: one that lands in the middle (an interrupt,
   * another processor) may spoil the text, never write past it. */
  size_t at = words_n;
  if (n > sizeof words - 2 - at) n = sizeof words - 2 - at;
  memcpy(words + at, p, n);
  words[at + n] = 0;
  words_n = at + n;
}
void tk_say(const char *text) { put(text, strlen(text)); }
void tk_say_str(tk_str s) { if (s.len) put(s.p, (size_t)s.len); }
void tk_said(void) {
  size_t at = words_n;
  words[at] = '\n';
  words[at + 1] = 0;
  words_n = 0;
  tuck_board_puts(words);
}
void tk_stop_saying(void) { tuck_fatal(words); }

/* --- std/console: the board has one channel ------------------------------ */
/* The line's end goes with its last piece: a kernel's log keeps each call as
 * a record of its own. */
static void print(tk_str s, bool line) {
  char piece[64];
  int64_t at = 0;
  do {
    size_t n = 0;
    while (n < sizeof piece - 2 && at < s.len) piece[n++] = s.p[at++];
    if (line && at >= s.len) piece[n++] = '\n';
    piece[n] = 0;
    if (n) tuck_board_puts(piece);
  } while (at < s.len);
}
void tk_print(tk_str s) { print(s, false); }
void tk_print_line(tk_str s) { print(s, true); }
void tk_print_error(tk_str s) { tk_print_line(s); }
#ifdef TUCK_KERNEL
void exit(int code) __attribute__((noreturn));
void tk_exit(int64_t code) { exit((int)code); }
#else
void tk_exit(int64_t code) { tuck_board_exit((int)(code & 0xFF)); }
#endif

/* --- frames --------------------------------------------------------------- */
#ifdef TUCK_KERNEL
#include <stdlib.h>
static void *frame_room(size_t size) { return tk_alloc(size); }
void tk_frame_free(tk_frame *f) { tk_free(f); }
#else
/* From one fixed block, sized from the program (board_build.metalSizing). A
 * frame given back goes on a list, and the next of its size takes it. */
#ifndef TUCK_FRAME_HEAP
#define TUCK_FRAME_HEAP 0
#endif
typedef struct room { uint32_t size, pad; struct room *next; } room;
enum { HEAD = 8 };                     /* `size` stays while the frame lives */
static uint64_t frames[TUCK_FRAME_HEAP / 8 + 1];
static size_t frames_used;
static room *rooms;

static void *frame_room(size_t size) {
  size_t need = (size + HEAD + 7) & ~(size_t)7;
  for (room **p = &rooms; *p; p = &(*p)->next)
    if ((*p)->size == need) {
      room *r = *p;
      *p = r->next;
      return (char *)r + HEAD;
    }
  if (frames_used + need > TUCK_FRAME_HEAP)
    tuck_fatal("tuck frame heap exhausted: more live tasks than its bytes hold");
  room *r = (room *)((char *)frames + frames_used);
  frames_used += need;
  r->size = (uint32_t)need;
  return (char *)r + HEAD;
}
void tk_frame_free(tk_frame *f) {
  room *r = (room *)((char *)f - HEAD);
  r->next = rooms;
  rooms = r;
}
#endif
void *tk_frame_new(void *at, size_t size, tk_stage stage) {
  tk_frame *f = at ? at : frame_room(size);
  memset(f, 0, size);
  f->stage = stage;
  f->embedded = at != 0;
  f->holder = tk_holder_cur;
  return f;
}

/* --- the scheduler ---------------------------------------------------------- */
/* An interrupt may make a frame ready at any point. */
static tk_frame *volatile first;
static tk_frame *last;

void tk_ready(tk_frame *f) {
  unsigned saved = tuck_irq_save();
  f->next = 0;
  if (first) last->next = f; else first = f;
  last = f;
  tuck_irq_restore(saved);
}
void tk_complete(tk_slot *s) {
  tk_frame *w = s->waiter;
  s->waiter = TK_DONE;
  if (w) tk_ready(w);
}
void tk_turn(void) {}
void tk_turn_ends(void) {}
static bool run_frame(void) {
  unsigned saved = tuck_irq_save();
  tk_frame *f = first;
  if (f) first = f->next;
  tuck_irq_restore(saved);
  if (!f) return false;
  tk_hop h = {f->stage, f};
  uint32_t holder = tk_holder_cur;   /* each stage sets its own; the driver is itself after */
  while (h.fn) h = h.fn(h.env);
  tk_holder_cur = holder;
  return true;
}
void tk_run_frames(void) { while (run_frame()) {} }
void tk_run_tasks(void) { tk_run_frames(); }
void tk_stop(void) {}
void tk_task_init(void) {}
/* No helper stack: what waits inside the runtime runs where it stands. */
tk_hop tk_on_stack(tk_frame *f, tk_stage next, void (*body)(void *)) {
  f->stage = next;
  body(f);
  tk_ready(f);                             /* it may have taken any time */
  return (tk_hop){0, 0};
}
void tk_await_main(tk_slot *s) {
  while (!tk_slot_done(s))
    if (!run_frame()) tuck_fatal("deadlock: an awaited task can never finish");
}
/* Nothing is ready: sleep until an interrupt. The test and the sleep happen
 * masked, so one that lands between them is not slept through; WFI wakes on it
 * and unmasking runs it. */
static void idle(bool (*pred)(void)) {
#ifdef TUCK_KERNEL
  if (!first && !pred()) tuck_idle();      /* it sleeps: never with interrupts off */
#else
  unsigned saved = tuck_irq_save();
  if (!first && !pred()) tuck_wfi();
  tuck_irq_restore(saved);
#endif
}
void tk_run_until(bool (*pred)(void)) {
  while (!pred()) {
    if (run_frame()) continue;
    if (tuck_bind_count == 0)
      tuck_fatal("runTasksUntil: nothing left to run and the condition is still false");
    idle(pred);
  }
}

/* --- actors ------------------------------------------------------------------- */
/* A mailbox is a ring of `cap` messages: `cur` is its oldest, fill[0] how many
 * wait. One is copied out to buf[1] and handled there. */
int64_t tk_box_take(tk_box *box, void **batch, size_t size) {
  unsigned saved = tuck_irq_save();
  bool any = box->fill[0] > 0;
  if (any) {
    memcpy(box->buf[1], (char *)box->buf[0] + (size_t)box->cur * size, size);
    box->cur = box->cur + 1 == (int)box->cap ? 0 : box->cur + 1;
    box->fill[0]--;
  }
  tuck_irq_restore(saved);
  *batch = box->buf[1];
  return any;
}
static bool give(tk_box *box, const void *msg, size_t size) {
  unsigned saved = tuck_irq_save();
  bool room = box->fill[0] < box->cap;
  if (room) {
    int at = box->cur + (int)box->fill[0];
    if (at >= (int)box->cap) at -= (int)box->cap;
    memcpy((char *)box->buf[0] + (size_t)at * size, msg, size);
    box->fill[0]++;
  }
  tuck_irq_restore(saved);
  return room;
}
/* It stays `queued` while it works, so that a handler which waits to send
 * never runs it a second time. `probe` counts the messages it was told of: one
 * that came after its last look is looked for. */
static tk_hop actor_stage(void *env) {
  tk_actor *a = env;
  int64_t told = -1;
  for (;;) {
    unsigned saved = tuck_irq_save();
    bool quiet = told == a->probe;
    told = a->probe;
    if (quiet) a->queued = false;
    tuck_irq_restore(saved);
    if (quiet) return (tk_hop){0, 0};
    while (tk_drain_held(a)) {}
  }
}
static void notify(tk_actor *a) {
  unsigned saved = tuck_irq_save();
  a->probe++;
  if (!a->queued && a->drain) {
    a->queued = true;
    tk_ready(&a->frame);
  }
  tuck_irq_restore(saved);
}
void tk_actor_start(tk_actor *a, bool (*drain)(void), bool pure) {
  (void)pure;
  a->drain = drain;
  a->frame.stage = actor_stage;
  notify(a);
}
bool tk_send(tk_actor *a, tk_box *box, const void *msg, size_t size, int on_full, const char *label) {
  (void)label;
  while (!give(box, msg, size)) {
    if (on_full == TK_DROP) return false;
    if (on_full == TK_ASSERT)
      tuck_fatal("an actor's mailbox is full and it declares `on_full: assert`");
    notify(a);
    if (!run_frame()) tuck_fatal("a send waits on a full mailbox that nothing will drain");
  }
  notify(a);
  return true;
}
typedef struct watcher { bool (*pred)(void); bool held; struct watcher *next; } watcher;
static watcher *watchers;
void tk_handled(tk_actor *a) {
  (void)a;
  for (watcher *w = watchers; w; w = w->next)
    if (!w->held && w->pred()) w->held = true;
}
void tk_wait_until(bool (*pred)(void)) {
  watcher w = {pred, false, watchers}, **p = &watchers;
  watchers = &w;
  while (!w.held && !pred()) {
    if (run_frame()) continue;
    if (tuck_bind_count == 0)
      tuck_fatal("waitUntil: nothing left to run and the condition is still false");
    idle(pred);
  }
  while (*p != &w) p = &(*p)->next;
  *p = w.next;
}
void tk_drain_actors(void) { tk_run_frames(); }

/* --- events raised in an interrupt ----------------------------------------------- */
static tk_hop deliver(void *env) {
  tk_delivery *d = env;
  unsigned saved = tuck_irq_save();
  d->queued = false;
  tuck_irq_restore(saved);
  while (d->drain()) {}
  return (tk_hop){0, 0};
}
void tk_post(tk_delivery *d, bool (*drain)(void)) {
  unsigned saved = tuck_irq_save();
  if (!d->queued) {
    d->queued = true;
    d->drain = drain;
    d->frame.stage = deliver;
    tk_ready(&d->frame);
  }
  tuck_irq_restore(saved);
}
