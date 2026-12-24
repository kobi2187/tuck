/* The Tuck runtime for the C backend: the scheduler, the reactor and the
 * actors. tuck_task.h says how they fit together. */
#define _GNU_SOURCE 1
#include "tuck_task.h"
#include <poll.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/epoll.h>
#include <unistd.h>
#define MINICORO_IMPL
#define MCO_USE_VMEM_ALLOCATOR        /* a stack costs the pages it touches */
#include "minicoro.h"

enum { STACK_BYTES = 1024 * 1024 };

TK_COLD static void die(int code, const char *text) {
  fflush(stdout);
  fprintf(stderr, "%s\n", text);
  exit(code);
}

/* --- helper stacks ------------------------------------------------------------ */
typedef struct tk_co {
  mco_coro *mc;
  void (*fn)(void *arg);
  void *arg;
  struct tk_co *next;
} tk_co;
typedef struct { tk_co *head, *tail; } co_queue;

static tk_co *running;                /* null: main's own stack */
static co_queue ready_cos, idle_cos;  /* idle: asked to be run again, later */

static void co_put(co_queue *q, tk_co *c) {
  c->next = 0;
  if (q->tail) q->tail->next = c; else q->head = c;
  q->tail = c;
}
static tk_co *co_take(co_queue *q) {
  tk_co *c = q->head;
  if (c && !(q->head = c->next)) q->tail = 0;
  return c;
}
static void co_enter(mco_coro *mc) {
  tk_co *c = mco_get_user_data(mc);
  c->fn(c->arg);
}
/* A stack that runs `fn(arg)`, which never returns: they are kept and reused. */
static tk_co *co_new(void (*fn)(void *), void *arg) {
  tk_co *c = calloc(1, sizeof *c);
  mco_desc d = mco_desc_init(co_enter, STACK_BYTES);
  d.user_data = c;
  if (!c || mco_create(&c->mc, &d) != MCO_SUCCESS) die(70, "tuck: no room for another task's stack");
  c->fn = fn;
  c->arg = arg;
  return c;
}
static void co_resume(tk_co *c) {
  tk_co *outer = running;
  running = c;
  if (mco_resume(c->mc) != MCO_SUCCESS) die(70, "tuck: a task's stack could not be resumed");
  running = outer;
}
static void co_suspend(void) { mco_yield(running->mc); }

/* --- frames ----------------------------------------------------------------------- */
static tk_frame *first, *last;
static int driving;                   /* stages below on main's own stack */

void *tk_frame_new(void *at, size_t size, tk_stage stage) {
  tk_frame *f = at ? at : tk_alloc(size);
  memset(f, 0, size);
  f->stage = stage;
  f->embedded = at != 0;
  return f;
}
void tk_frame_free(tk_frame *f) { tk_free(f); }
void tk_ready(tk_frame *f) {
  f->next = 0;
  if (last) last->next = f; else first = f;
  last = f;
}
void tk_complete(tk_slot *s) {
  s->done = true;
  if (s->waiter) tk_ready(s->waiter);
  s->waiter = 0;
}
static bool run_frame(void) {
  tk_frame *f = first;
  tk_hop h;
  if (!f) return false;
  if (!(first = f->next)) last = 0;
  h = (tk_hop){f->stage, f};
  driving++;
  while (h.fn) h = h.fn(h.env);
  driving--;
  return true;
}
void tk_run_frames(void) { while (run_frame()) {} }

typedef struct worker {               /* a helper stack, and what it is to run */
  tk_co *co;
  void (*body)(void *);
  tk_frame *frame;
  bool done, parked;
  struct worker *next;
} worker;
static worker *idle_workers;

static void work(void *arg) {
  worker *w = arg;
  for (;;) {
    w->body(w->frame);
    w->done = true;
    if (w->parked) tk_ready(w->frame);
    w->next = idle_workers;
    idle_workers = w;
    co_suspend();
  }
}
tk_hop tk_on_stack(tk_frame *f, tk_stage next, void (*body)(void *)) {
  worker *w = idle_workers;
  f->stage = next;
  if (w) idle_workers = w->next;
  else {
    if (!(w = calloc(1, sizeof *w))) die(70, "tuck: out of memory");
    w->co = co_new(work, w);
  }
  w->body = body;
  w->frame = f;
  w->done = w->parked = false;
  co_resume(w->co);
  if (w->done) return (tk_hop){next, f};
  w->parked = true;
  return (tk_hop){0, 0};
}

/* --- the reactor --------------------------------------------------------------------- */
typedef struct wait {                 /* one stack parked, on that stack */
  tk_co *co;
  int fd, at;                         /* at: its place among the timers, or -1 */
  uint32_t events;
  uint64_t until;
  bool ready;
  struct wait *next;                  /* the others on this fd */
} wait;
static int epfd = -1, fds_cap, timers_n, timers_cap, waiting;
static wait **fds, **timers;          /* by descriptor; a heap, the soonest first */

static void *grown(void *p, int *cap, int want, size_t each) {
  int n = *cap ? *cap : 64;
  while (n < want) n *= 2;
  if (!(p = realloc(p, (size_t)n * each))) die(70, "tuck: out of memory");
  memset((char *)p + (size_t)*cap * each, 0, (size_t)(n - *cap) * each);
  *cap = n;
  return p;
}
static void timer_at(int i, wait *w) { timers[i] = w; w->at = i; }
static void timer_place(int i, wait *w) {
  for (; i > 0 && timers[(i - 1) / 2]->until > w->until; i = (i - 1) / 2)
    timer_at(i, timers[(i - 1) / 2]);
  for (;;) {
    int c = 2 * i + 1;
    if (c + 1 < timers_n && timers[c + 1]->until < timers[c]->until) c++;
    if (c >= timers_n || timers[c]->until >= w->until) break;
    timer_at(i, timers[c]);
    i = c;
  }
  timer_at(i, w);
}
static void timer_add(wait *w) {
  if (timers_n == timers_cap) timers = grown(timers, &timers_cap, timers_n + 1, sizeof *timers);
  timers_n++;
  timer_place(timers_n - 1, w);
}
static void timer_remove(wait *w) {
  int i = w->at;
  wait *moved = timers[--timers_n];
  w->at = -1;
  if (moved != w) timer_place(i, moved);
}
/* The kernel's struct epoll_event, which is packed on x86-64 alone. Spelled
 * without the attribute, because glibc's headers take it away from TinyCC. */
#ifdef __x86_64__
typedef struct { uint32_t events; int32_t fd, unused; } event;
#else
typedef struct { uint32_t events, hole; int32_t fd, unused; } event;
#endif
/* Tell the kernel what is now wanted of `fd`. False: it cannot be watched. */
static bool watch(int fd, bool known) {
  event e = {0};
  for (wait *w = fds[fd]; w; w = w->next) e.events |= w->events;
  e.fd = fd;
  if (epfd < 0) epfd = epoll_create1(EPOLL_CLOEXEC);
  return epoll_ctl(epfd, !e.events ? EPOLL_CTL_DEL : known ? EPOLL_CTL_MOD : EPOLL_CTL_ADD, fd, (struct epoll_event *)&e) == 0;
}
static void unlink_fd(wait *w) {
  wait **p = &fds[w->fd];
  while (*p != w) p = &(*p)->next;
  *p = w->next;
}
static void fire(wait *w, bool ready) {
  if (w->fd >= 0) { unlink_fd(w); watch(w->fd, true); }
  if (w->at >= 0) timer_remove(w);
  w->ready = ready;
  waiting--;
  co_put(&ready_cos, w->co);
}
/* Park this stack until `fd` is ready or `ms` have passed. */
static bool park(int fd, bool write, int64_t ms) {
  wait w = {.co = running, .fd = fd, .at = -1, .events = write ? EPOLLOUT : EPOLLIN};
  if (fd >= 0) {
    if (fd >= fds_cap) fds = grown(fds, &fds_cap, fd + 1, sizeof *fds);
    w.next = fds[fd];
    fds[fd] = &w;
    if (!watch(fd, w.next != 0)) {    /* a plain file is always ready */
      unlink_fd(&w);
      return true;
    }
  }
  if (ms >= 0) {
    w.until = tk_mono_ns() + (uint64_t)ms * 1000000u;
    timer_add(&w);
  }
  waiting++;
  co_suspend();
  return w.ready;
}
/* Wait up to `ms` for something to happen, and wake whoever waited for it. */
static void react(int64_t ms) {
  event got[64];
  int n = 0;
  if (timers_n) {
    uint64_t now = tk_mono_ns(), until = timers[0]->until;
    int64_t left = until <= now ? 0 : (int64_t)((until - now + 999999u) / 1000000u);
    if (left < ms) ms = left;
  }
  if (epfd < 0) epfd = epoll_create1(EPOLL_CLOEXEC);
  if (ms > INT32_MAX) ms = INT32_MAX;
  n = epoll_wait(epfd, (struct epoll_event *)got, 64, (int)ms);
  for (int i = 0; i < n; i++)
    for (wait *w = fds[got[i].fd], *next; w; w = next) {
      next = w->next;
      if (got[i].events & (w->events | EPOLLHUP | EPOLLERR)) fire(w, true);
    }
  for (uint64_t now = timers_n ? tk_mono_ns() : 0; timers_n && timers[0]->until <= now;)
    fire(timers[0], false);
}

/* --- running --------------------------------------------------------------------------- */
static bool stopped, progress;

static bool step(void) {              /* one piece of ready work */
  tk_co *c;
  if (run_frame()) return progress = true;
  if (!(c = co_take(&ready_cos))) return false;
  co_resume(c);
  return progress = true;
}
/* One step, or a turn for those that asked to be run again. They look at
 * something another task or the kernel changes, so when nothing has moved
 * since they last looked, sleep a moment first. */
static bool turn(void) {
  if (step()) {
    static unsigned n;
    if (waiting && (++n & 63) == 0) react(0);
    return true;
  }
  if (!idle_cos.head) return false;
  if (waiting || !progress) react(progress ? 0 : 1);
  progress = false;
  while (idle_cos.head) co_put(&ready_cos, co_take(&idle_cos));
  return true;
}
/* Let the others run: how a caller that must wait for one of them does so. */
static void give_way(void) {
  if (running) {
    co_put(&idle_cos, running);
    co_suspend();
  } else if (!turn()) react(1);
}
void tk_stop(void) { stopped = true; }
void tk_run_tasks(void) {
  stopped = false;
  for (;;) {
    if (stopped ? step() : turn()) continue;
    if (stopped || !waiting) return;
    react(100);
  }
}
void tk_run_until(bool (*pred)(void)) {
  while (!pred()) {
    if (turn()) continue;
    if (!waiting) return;             /* nothing left that could change it */
    react(10);
  }
}
typedef struct { tk_frame frame; tk_co *co; } waker;
static tk_hop wake(void *env) {
  co_put(&ready_cos, ((waker *)env)->co);
  return (tk_hop){0, 0};
}
void tk_await_main(tk_slot *s) {
  if (running && !s->done) {          /* an actor's stack: park it */
    waker w = {{.stage = wake}, running};
    s->waiter = &w.frame;
    co_suspend();
  }
  while (!s->done) {
    if (turn()) continue;
    if (!waiting) die(134, "tuck: deadlock \xE2\x80\x94 an awaited task can never finish (stackless)");
    react(100);
  }
}

/* Main's stack cannot be parked, so it lends the thread: the others run until
 * its own descriptor is ready or its time is up. */
static bool lend(int fd, bool write, int64_t ms) {
  uint64_t end = tk_mono_ns() + (uint64_t)(ms < 0 ? 0 : ms) * 1000000u;
  if (driving) die(70, "tuck: a stage waited inside the runtime outside a helper stack; please report it");
  for (;;) {
    int64_t left = -1;
    if (ms >= 0) {
      uint64_t now = tk_mono_ns();
      left = now >= end ? 0 : (int64_t)((end - now + 999999u) / 1000000u);
    }
    bool alone = !first && !ready_cos.head && !idle_cos.head && !waiting;
    struct pollfd p = {fd, write ? POLLOUT : POLLIN, 0};
    if (poll(&p, 1, alone ? (int)(left > INT32_MAX ? INT32_MAX : left) : 0) > 0) return true;
    if (left == 0) return false;
    if (!alone && !turn()) react(1);
  }
}
static bool wait_here(int64_t fd, bool write, int64_t ms) {
  return running ? park((int)fd, write, ms) : lend((int)fd, write, ms);
}

/* --- blocking work, off the thread -------------------------------------------------------- */
typedef struct { void (*fn)(void *); void *arg; int done; } request;
static int requests[2] = {-1, -1};

static void *serve(void *arg) {
  request r;
  (void)arg;
  while (read(requests[0], &r, sizeof r) == (ssize_t)sizeof r) {
    r.fn(r.arg);
    if (write(r.done, "", 1) != 1) break;
    close(r.done);
  }
  return 0;
}
static bool serving(void) {
  pthread_t t;
  if (requests[0] >= 0) return true;
  if (pipe(requests) != 0) return false;
  if (pthread_create(&t, 0, serve, 0) != 0) return false;
  pthread_detach(t);
  return true;
}
/* `fn(arg)` may block in a system call (a file, a child): from a task it runs
 * on a thread of its own, and only the task waits. */
static void offload(void (*fn)(void *), void *arg) {
  int done[2];
  request r = {fn, arg, 0};
  char c;
  if (!running || !serving() || pipe(done) != 0) { fn(arg); return; }
  r.done = done[1];
  if (write(requests[1], &r, sizeof r) != (ssize_t)sizeof r) fn(arg);
  else {
    wait_here(done[0], false, -1);
    if (read(done[0], &c, 1) < 0) die(70, "tuck: a blocking call's answer was lost");
  }
  close(done[0]);
}

/* --- actors ----------------------------------------------------------------------------------- */
typedef struct watcher { bool (*pred)(void); bool held; struct watcher *next; } watcher;
static tk_actor *actors, *on_main;    /* on_main: the frame actor in its drain */
static watcher *watchers;

static void answer(tk_actor *a) {
  if (a->probe == a->answered) return;
  a->answered = a->probe;
  a->answered_at = tk_mono_ns();
}
void tk_handled(tk_actor *a) {
  answer(a);
  for (watcher *w = watchers; w; w = w->next)
    if (!w->held && w->pred()) w->held = true;
}
static void serve_mail(tk_actor *a) {
  a->working = true;
  while (a->drain()) {}
  a->working = false;
  answer(a);
  a->queued = false;
}
static tk_hop actor_stage(void *env) {
  tk_actor *outer = on_main;
  on_main = env;
  serve_mail(env);
  on_main = outer;
  return (tk_hop){0, 0};
}
static void actor_loop(void *arg) {
  for (;;) { serve_mail(arg); co_suspend(); }
}
static void notify(tk_actor *a) {     /* queued once, however many messages come */
  if (a->queued) return;
  a->queued = true;
  if (a->co) co_put(&ready_cos, a->co); else tk_ready(&a->frame);
}
void tk_actor_start(tk_actor *a, bool (*drain)(void), bool pure) {
  a->drain = drain;
  a->frame.stage = actor_stage;
  if (!pure) a->co = co_new(actor_loop, a);
  a->next = actors;
  actors = a;
  notify(a);
}

int64_t tk_box_take(tk_box *box, void **batch, size_t size) {
  (void)size;
  int c = box->cur;
  int64_t n = box->fill[c];
  if (n) { box->cur = 1 - c; box->fill[c] = 0; }
  *batch = box->buf[c];
  return n;
}
static bool put(tk_box *box, const void *msg, size_t size) {
  int c = box->cur;
  if (box->fill[c] >= box->cap) return false;
  memcpy((char *)box->buf[c] + (size_t)box->fill[c]++ * size, msg, size);
  return true;
}
TK_COLD static void full(const char *label, const char *why) {
  fflush(stdout);
  fprintf(stderr, "TUCK ACTOR [%s]: mailbox full \xE2\x80\x94 %s\n", label, why);
  exit(1);
}
/* False: the message was not taken (`on_full: drop`). */
bool tk_send(tk_actor *a, tk_box *box, const void *msg, size_t size, int on_full, const char *label) {
  while (!put(box, msg, size)) {
    if (on_full == TK_DROP) return false;
    if (on_full == TK_ASSERT) full(label, "the actor declares `on_full: assert`");
    if (!a->drain) full(label, "the actor was never started, so nothing drains it");
    if (running ? running == a->co : on_main == a)
      full(label, "it sent to itself, and the actor that would make room is the one waiting. "
                  "Declare `on_full: drop` or a larger `queue`");
    notify(a);
    give_way();
  }
  if (a->drain) notify(a);
  return true;
}
/* Until `pred` holds. It is tested after every message, so a condition that
 * becomes true and false again is not missed. */
void tk_wait_until(bool (*pred)(void)) {
  watcher w = {pred, false, watchers}, **p = &watchers;
  watchers = &w;
  while (!w.held && !pred()) give_way();
  while (*p != &w) p = &(*p)->next;
  *p = w.next;
}
int64_t tk_ping_ns(tk_actor *a, int64_t within_ms) {
  uint64_t t0 = tk_mono_ns(), end = t0 + (uint64_t)within_ms * 1000000u;
  int64_t id = ++a->probe;
  if (!a->drain) return -1;
  notify(a);
  while (a->answered < id) {
    if (tk_mono_ns() >= end) return -1;
    give_way();
  }
  if (a->answered_at > end) return -1;
  return a->answered_at > t0 ? (int64_t)(a->answered_at - t0) : 0;
}
static bool any_working(void) {
  for (tk_actor *a = actors; a; a = a->next)
    if (a->queued || a->working) return true;
  return false;
}
/* At the end of main: every message sent is handled before the program ends. */
void tk_drain_actors(void) {
  while (turn() || any_working())
    if (!first && !ready_cos.head && !idle_cos.head && any_working()) react(100);
}

void tk_task_init(void) {
  tk_wait_hook = wait_here;
#ifndef TUCK_TRACK                 // the count of blocks is one thread's
  tk_offload_hook = offload;
#endif
}
