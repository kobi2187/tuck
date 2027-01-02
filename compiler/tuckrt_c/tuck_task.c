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
#include <signal.h>
#ifdef TUCK_THREADS
#include <sys/eventfd.h>
#endif
#include <unistd.h>
#define MINICORO_IMPL
#define MCO_USE_VMEM_ALLOCATOR        /* a stack costs the pages it touches */
#include "minicoro.h"

#ifdef TUCK_THREADS
#define OWN static _Thread_local      /* each thread's */
#else
#define OWN static
#endif

enum { STACK_BYTES = 1024 * 1024 };

TK_COLD static void die(int code, const char *text) {
  tk_say(text);
  tk_said();
  exit(code);
}

/* A thread. The kernel gives a signal to any that does not block it, and there it
 * ends the process: so where signals are awaited it blocks them (A352), all but
 * those a fault raises. It inherits the mask. */
bool tk_signals_awaited;
static bool start_deaf(pthread_t *t, void *(*fn)(void *), void *arg) {
  static const int faults[] = {SIGSEGV, SIGBUS, SIGFPE, SIGILL, SIGTRAP, SIGABRT};
  sigset_t all, had;
  sigfillset(&all);
  for (size_t i = 0; i < sizeof faults / sizeof *faults; i++) sigdelset(&all, faults[i]);
  if (tk_signals_awaited) pthread_sigmask(SIG_BLOCK, &all, &had);
  bool ok = pthread_create(t, 0, fn, arg) == 0;
  if (tk_signals_awaited) pthread_sigmask(SIG_SETMASK, &had, 0);
  return ok;
}

/* --- helper stacks ------------------------------------------------------------ */
typedef struct tk_co {
  mco_coro *mc;
  void (*fn)(void *arg);
  void *arg;
  struct tk_co *next;
#ifdef TUCK_POOL
  tk_actor *owner;                    /* a pinned actor's: whose handlers run on it */
#endif
} tk_co;
typedef struct { tk_co *head, *tail; } co_queue;

OWN tk_co *running;                   /* null: the thread's own stack */
#ifdef TUCK_THREADS
OWN tk_actor *me;                     /* the actor this thread serves, or null */
#define OUTSIDE (me != 0)             /* a library's: not one of those the gate is for */
#else
static tk_actor *on_main;             /* the frame actor in its drain */
#define OUTSIDE false
#endif
#ifdef TUCK_LIB
#define GATE_FN static
#include "tuck_gate.c"                /* a library's lock and its own thread */
enum { LIB = 1, NAP = 10 };           /* NAP: ms between looks when nothing says when */
#define TOUCH() (OUTSIDE ? (void)0 : tuck_gate_touch())
#elif defined TUCK_THREADS
enum { LIB = 0, NAP = 10 };
#else
enum { LIB = 0, NAP = 1 };
#endif
#ifndef TOUCH
#define TOUCH() ((void)0)
#endif
/* What a scheduler has, which each thread that runs actors or tasks has one of.
 * The threads that share a library's gate share one. */
typedef struct {
  co_queue ready_cos, idle_cos;       /* idle: asked to be run again, later */
  tk_frame *first, *last;             /* the frames ready to run */
  int calls;                          /* since the scheduler ran this one */
  unsigned steps;                     /* since it looked at the kernel */
  struct worker *idle_workers;
  int epfd, fds_cap, timers_n, timers_cap, waiting;
  struct wait **fds, **timers;        /* by descriptor; a heap, the soonest first */
  bool stopped, progress, had_progress, framed;
  struct run *runs;                   /* messages kept to go together (TUCK_BATCH) */
  int sends;
} side;
OWN side own = {.epfd = -1};
#if defined TUCK_LIB && defined TUCK_THREADS
static side library = {.epfd = -1};
OWN side *here;
#define my (*here)
#else
#define my own
#endif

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
#ifdef __FTLC__                       /* its function pointers are no addresses to jump to */
  die(70, "tuck: this program waits on a stack of its own, which ftlc cannot switch to: build it without TUCK_CC=ftlc");
#endif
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
#ifdef TUCK_POOL
  tk_actor *served = me;
  if (c->owner) me = c->owner;
#endif
  TOUCH();
  uint32_t holder = tk_holder_cur;      /* a stack's code sets its own holder */
  running = c;
  if (mco_resume(c->mc) != MCO_SUCCESS) die(70, "tuck: a task's stack could not be resumed");
  running = outer;
  tk_holder_cur = holder;
#ifdef TUCK_POOL
  me = served;
#endif
}
static void co_suspend(void) { mco_yield(running->mc); }

/* --- frames ----------------------------------------------------------------------- */
OWN int driving;                      /* stages below on main's own stack */

/* --- whose turn it is ---------------------------------------------------------------
 * A statement that may wait runs at once. Every one is counted, and the one after
 * TK_TURN of them in a row goes to the back of the queue first: a task whose calls
 * never have to wait would otherwise keep the thread. */
enum { LOOK_EVERY = 64 };
static bool over(void) {
  if (++my.calls <= TK_TURN) return false;
  my.steps = LOOK_EVERY;                 /* a long turn: see what came meanwhile */
  return true;
}
/* Ahead of a call into the user's own foreign code, which may take any time. */
void tk_turn_ends(void) { my.calls = TK_TURN; }
void tk_turn(void) {
  if (!running || !over()) return;
  co_put(&my.ready_cos, running);
  co_suspend();
}

void *tk_frame_new(void *at, size_t size, tk_stage stage) {
  tk_frame *f = at ? at : tk_alloc(size);
  memset(f, 0, size);
  f->stage = stage;
  f->embedded = at != 0;
  f->holder = tk_holder_cur;
  return f;
}
void tk_frame_free(tk_frame *f) { tk_free(f); }
#ifdef TUCK_POOL                      /* tasks spread over the workers (#222) */
static bool pool_put_frame(tk_frame *f), pool_on(void);
static tk_frame *pool_take_frame(void);
static bool main_spreads;             /* main's tasks too (tk_spread_main) */
#endif
void tk_ready(tk_frame *f) {
#ifdef TUCK_POOL
  if (pool_put_frame(f)) return;
#endif
  f->next = 0;
  if (my.last) my.last->next = f; else my.first = f;
  my.last = f;
}
void tk_complete(tk_slot *s) {        /* the one swap that says the task is done */
#ifdef TUCK_POOL
  tk_frame *w = __atomic_exchange_n(&s->waiter, TK_DONE, __ATOMIC_ACQ_REL);
#else
  tk_frame *w = s->waiter;
  s->waiter = TK_DONE;
#endif
  if (w) tk_ready(w);
}
static bool run_frame(void) {
  tk_frame *f = my.first;
  tk_hop h;
  uint32_t holder;
  if (f) { if (!(my.first = f->next)) my.last = 0; }
#ifdef TUCK_POOL
  else f = pool_take_frame();
#endif
  if (!f) return false;
  TOUCH();
  h = (tk_hop){f->stage, f};
  holder = tk_holder_cur;              /* each stage sets its own; the driver is itself after */
  driving++;
  while (h.fn) h = h.fn(h.env);
  driving--;
  tk_holder_cur = holder;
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

static void work(void *arg) {
  worker *w = arg;
  for (;;) {
    w->body(w->frame);
    w->done = true;
    if (w->parked) tk_ready(w->frame);
    w->next = my.idle_workers;
    my.idle_workers = w;
    co_suspend();
  }
}
tk_hop tk_on_stack(tk_frame *f, tk_stage next, void (*body)(void *)) {
  worker *w = my.idle_workers;
  f->stage = next;
  if (w) my.idle_workers = w->next;
  else {
    if (!(w = calloc(1, sizeof *w))) die(70, "tuck: out of memory");
    w->co = co_new(work, w);
  }
  w->body = body;
  w->frame = f;
  w->done = w->parked = false;
#ifdef TUCK_LIB
  if (!ours && !OUTSIDE) {            /* the runtime's thread starts it */
    w->parked = true;
    co_put(&my.ready_cos, w->co);
    return (tk_hop){0, 0};
  }
#endif
  if (over()) co_put(&my.ready_cos, w->co);
  else {
    co_resume(w->co);
    if (w->done) return (tk_hop){next, f};
  }
  w->parked = true;
  return (tk_hop){0, 0};
}

#ifdef TUCK_LIB
/* --- letting go of the gate ------------------------------------------------------------ */
static int work_left(void) {
  return (my.first || my.ready_cos.head ? GATE_READY : 0) | (my.idle_cos.head ? GATE_LOOKING : 0);
}
static tk_held set_down(void) {
  tk_held h = {.running = running, .driving = driving};
#ifndef TUCK_THREADS
  h.on_main = on_main;
  on_main = 0;
#endif
  running = 0;
  driving = 0;
  return h;
}
static void pick_up(tk_held h) {
  running = h.running;
#ifndef TUCK_THREADS
  on_main = h.on_main;
#endif
  driving = h.driving;
}
static void hand_over_all(void);
#ifdef TUCK_THREADS
static void step_in(void);
#else
static void step_in(void) {}
#endif
void tk_lib_take(void) { tuck_gate_take(); step_in(); }
tk_held tk_lib_let_go(void) {
  hand_over_all();                    /* what was sent in here is on its way */
  tk_held h = set_down();
  tuck_gate_give(work_left());
  return h;
}
void tk_lib_take_back(tk_held h) {
  tuck_gate_take();
  pick_up(h);
}
static void wait_change(int64_t ms) {
  hand_over_all();
  tk_held h = set_down();
  tuck_gate_wait(ms, work_left());
  pick_up(h);
}
#endif

/* --- the reactor --------------------------------------------------------------------- */
typedef struct wait {                 /* one stack parked, on that stack */
  tk_co *co;
  int fd, at;                         /* at: its place among the timers, or -1 */
  uint32_t events;
  uint64_t until;
  bool ready;
  struct wait *next;                  /* the others on this fd */
} wait;

#ifdef TUCK_THREADS
/* A thread's bell. Whoever rings has first made its change visible; whoever is
 * rung looks again after `heard`. So a change is seen by the look before the
 * sleep, or its ring ends the sleep. */
#define BELL_FD my_bell->fd
static tk_bell main_bell;
OWN tk_bell *my_bell;
enum { LEAST_LOOKS = 128, MOST_LOOKS = 4096 };
OWN int patience = LEAST_LOOKS;       /* looks before sleeping */
#if defined __x86_64__ || defined __i386__
#define PAUSE() __builtin_ia32_pause()
#elif defined __aarch64__ || defined __arm__
#define PAUSE() __asm__ volatile("yield")
#else
#define PAUSE() ((void)0)
#endif
static int busy;                      /* actors with something still to do */
#ifdef TUCK_POOL
static bool pool_quiet(void), pool_idle(bool stopped), pool_help(void);
#endif

static void ring(tk_bell *b) {
  uint64_t one = 1;
#ifdef TUCK_LIB                       /* those inside share one: they look again */
  if (b == &main_bell) { tuck_gate_changed(); return; }
#endif
  if (__atomic_exchange_n(&b->rung, 1, __ATOMIC_SEQ_CST)) return;
  if (__atomic_load_n(&b->asleep, __ATOMIC_SEQ_CST) && write(b->fd, &one, sizeof one) < 0)
    die(70, "tuck: a thread cannot be woken");
}
/* True: it has rung. A sleep and a wake cost more than the answer to most
 * messages takes, so it spins first: longer while that pays, never for nothing. */
static bool awaited(int64_t ms) {
  for (int i = 0; ms > 0 && i < patience; i++) {
    if (__atomic_load_n(&my_bell->rung, __ATOMIC_RELAXED)) {
      if (patience < MOST_LOOKS) patience *= 2;
      return true;
    }
    PAUSE();
  }
  if (patience > LEAST_LOOKS) patience /= 2;
  __atomic_store_n(&my_bell->asleep, 1, __ATOMIC_SEQ_CST);
  return __atomic_load_n(&my_bell->rung, __ATOMIC_SEQ_CST);
}
static void heard(void) {
  __atomic_store_n(&my_bell->asleep, 0, __ATOMIC_SEQ_CST);
  __atomic_exchange_n(&my_bell->rung, 0, __ATOMIC_SEQ_CST);
}
static void bell_new(tk_bell *b) {
  b->fd = eventfd(0, EFD_CLOEXEC | EFD_NONBLOCK);
  if (b->fd < 0) die(70, "tuck: no descriptor left for a thread's bell");
}
static void hear(tk_bell *b) {        /* this thread's reactor, with `b` in it */
  my_bell = b;
  my.epfd = epoll_create1(EPOLL_CLOEXEC);
  struct epoll_event e = {.events = EPOLLIN, .data.fd = b->fd};
  if (my.epfd < 0 || epoll_ctl(my.epfd, EPOLL_CTL_ADD, b->fd, &e) != 0)
    die(70, "tuck: no descriptor left for a thread's reactor");
}
#ifdef TUCK_POOL                      /* the pool counts actors, not `busy` */
static bool others_busy(void) { return !pool_quiet(); }
#else
static bool others_busy(void) { return __atomic_load_n(&busy, __ATOMIC_SEQ_CST) > 0; }
#endif
#else
static bool others_busy(void) { return false; }
#endif

static void *grown(void *p, int *cap, int want, size_t each) {
  int n = *cap ? *cap : 64;
  while (n < want) n *= 2;
  if (!(p = realloc(p, (size_t)n * each))) die(70, "tuck: out of memory");
  memset((char *)p + (size_t)*cap * each, 0, (size_t)(n - *cap) * each);
  *cap = n;
  return p;
}
static void timer_at(int i, wait *w) { my.timers[i] = w; w->at = i; }
static void timer_place(int i, wait *w) {
  for (; i > 0 && my.timers[(i - 1) / 2]->until > w->until; i = (i - 1) / 2)
    timer_at(i, my.timers[(i - 1) / 2]);
  for (;;) {
    int c = 2 * i + 1;
    if (c + 1 < my.timers_n && my.timers[c + 1]->until < my.timers[c]->until) c++;
    if (c >= my.timers_n || my.timers[c]->until >= w->until) break;
    timer_at(i, my.timers[c]);
    i = c;
  }
  timer_at(i, w);
}
static void timer_add(wait *w) {
  if (my.timers_n == my.timers_cap) my.timers = grown(my.timers, &my.timers_cap, my.timers_n + 1, sizeof *my.timers);
  my.timers_n++;
  timer_place(my.timers_n - 1, w);
}
static void timer_remove(wait *w) {
  int i = w->at;
  wait *moved = my.timers[--my.timers_n];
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
  for (wait *w = my.fds[fd]; w; w = w->next) e.events |= w->events;
  e.fd = fd;
  if (my.epfd < 0) my.epfd = epoll_create1(EPOLL_CLOEXEC);
  return epoll_ctl(my.epfd, !e.events ? EPOLL_CTL_DEL : known ? EPOLL_CTL_MOD : EPOLL_CTL_ADD, fd, (struct epoll_event *)&e) == 0;
}
static void unlink_fd(wait *w) {
  wait **p = &my.fds[w->fd];
  while (*p != w) p = &(*p)->next;
  *p = w->next;
}
static void fire(wait *w, bool ready) {
  if (w->fd >= 0) { unlink_fd(w); watch(w->fd, true); }
  if (w->at >= 0) timer_remove(w);
  w->ready = ready;
  my.waiting--;
  co_put(&my.ready_cos, w->co);
}
/* Park this stack until `fd` is ready or `ms` have passed. */
static bool park(int fd, bool write, int64_t ms) {
  wait w = {.co = running, .fd = fd, .at = -1, .events = write ? EPOLLOUT : EPOLLIN};
  if (fd >= 0) {
    if (fd >= my.fds_cap) my.fds = grown(my.fds, &my.fds_cap, fd + 1, sizeof *my.fds);
    w.next = my.fds[fd];
    my.fds[fd] = &w;
    if (!watch(fd, w.next != 0)) {    /* a plain file is always ready */
      unlink_fd(&w);
      return true;
    }
  }
  if (ms >= 0) {
    w.until = tk_mono_ns() + (uint64_t)ms * 1000000u;
    timer_add(&w);
  }
  my.waiting++;
  co_suspend();
  return w.ready;
}
/* Wait up to `ms` for something to happen, and wake whoever waited for it. */
#ifdef TUCK_BATCH
static void hand_over_all(void);
#else
static void hand_over_all(void) {}
#endif
/* The kernel's news for this thread, or a ring of its bell. */
static int look(event *got, int64_t ms) {
#ifdef TUCK_THREADS
  if (ms != 0 && awaited(ms)) ms = 0;
#endif
  int n = epoll_wait(my.epfd, (struct epoll_event *)got, 64, (int)ms);
#ifdef TUCK_THREADS
  heard();
#endif
  return n;
}
static void react(int64_t ms) {
  event got[64];
  int n = 0;
  if (my.timers_n) {
    uint64_t now = tk_mono_ns(), until = my.timers[0]->until;
    int64_t left = until <= now ? 0 : (int64_t)((until - now + 999999u) / 1000000u);
    if (left < ms) ms = left;
  }
  if (my.epfd < 0) my.epfd = epoll_create1(EPOLL_CLOEXEC);
  if (ms > INT32_MAX) ms = INT32_MAX;
  if (ms != 0) hand_over_all();       /* what is waited for may depend on it */
#ifdef TUCK_LIB
  if (OUTSIDE) n = look(got, ms);
  else if (ms != 0) {
    tk_held h = set_down();
    tuck_gate_sleep();
    n = epoll_wait(my.epfd, (struct epoll_event *)got, 64, (int)ms);
    tuck_gate_woke();
    pick_up(h);
  } else
    n = epoll_wait(my.epfd, (struct epoll_event *)got, 64, (int)ms);
#else
  n = look(got, ms);
#endif
  for (int i = 0; i < n; i++)
#ifdef TUCK_LIB
    if (got[i].fd == bell) continue;  /* its ring was heard already */
    else
#endif
#ifdef TUCK_THREADS
    if (got[i].fd == BELL_FD) {
      uint64_t times;
      if (read(BELL_FD, &times, sizeof times) < 0) continue;   /* already taken */
    } else
#endif
    for (wait *w = my.fds[got[i].fd], *next; w; w = next) {
      next = w->next;
      if (got[i].events & (w->events | EPOLLHUP | EPOLLERR)) fire(w, true);
    }
  for (uint64_t now = my.timers_n ? tk_mono_ns() : 0; my.timers_n && my.timers[0]->until <= now;)
    fire(my.timers[0], false);
}

/* --- running --------------------------------------------------------------------------- */

static bool step(void) {              /* one piece of ready work */
  tk_co *c;
  my.calls = 0;                          /* the frames and the stacks by turns */
  if ((my.framed = !(my.framed && my.ready_cos.head) && run_frame())) return my.progress = true;
  if (!(c = co_take(&my.ready_cos))) return false;
  my.had_progress = my.progress;            /* looking again and finding nothing is none */
  my.progress = true;
  co_resume(c);
  return true;
}
/* One step, or a turn for those that asked to be run again. They look at
 * something another task or the kernel changes, so when nothing has moved
 * since they last looked, sleep a moment first. */
static bool turn(void) {
#if defined TUCK_LIB && defined TUCK_THREADS
  if (ours && tuck_gate_serve()) return my.progress = true;   /* an actor's call into the app */
#endif
  if (step()) {
    if (my.waiting && ++my.steps >= LOOK_EVERY) { my.steps = 0; react(0); }
    return true;
  }
  if (!my.idle_cos.head) return false;
  if (my.waiting || !my.progress) react(my.progress ? 0 : NAP);
  my.progress = false;
  while (my.idle_cos.head) co_put(&my.ready_cos, co_take(&my.idle_cos));
  return true;
}
#ifdef TUCK_THREADS
static void answer_asks(void);
#endif
/* Let the others run: how a caller that must wait for one of them does so. */
static void give_way(int64_t ms) {
#ifdef TUCK_THREADS
  answer_asks();                      /* two actors that read each other both finish */
#endif
  if (running) {
    my.progress = my.had_progress;
    co_put(&my.idle_cos, running);
    co_suspend();
  }
#ifdef TUCK_LIB
  else if (!ours && !OUTSIDE) { if (!run_frame()) wait_change(ms); }
#endif
#ifdef TUCK_POOL
  else if (pool_help()) {}            /* the turn waited for may be queued here */
#endif
  else if (!turn()) react(ms < 0 || ms > NAP ? NAP : ms);
  (void)ms;
}
void tk_stop(void) { my.stopped = true; }
#ifndef TUCK_POOL
void tk_spread_main(void) {}          /* without the pool: main's tasks keep its thread */
#endif
#ifdef TUCK_POOL
/* Main waits while its tasks run on the workers (tk_spread_main): true while
 * one may still finish, running, queued or waiting on a worker's reactor. It
 * spins a while, then sleeps a millisecond in its own reactor at a time, where
 * its own waits are served meanwhile. */
static bool any_frame(void);
static bool main_looks_again(void) {  /* the queues first: see tuck_async.nim */
  static int spins;
  if (!main_spreads || (!any_frame() && pool_idle(my.stopped))) return false;
  if (++spins < 256) PAUSE();
  else { spins = 0; react(1); }
  return true;
}
#endif
void tk_run_tasks(void) {
  my.stopped = false;
  for (;;) {
    if (my.stopped ? step() : turn()) continue;
#ifdef TUCK_POOL
    if (main_looks_again()) continue;   /* its tasks on the workers: theirs to finish */
#endif
    if (my.stopped || !my.waiting) return;
    react(100);
  }
}
void tk_run_until(bool (*pred)(void)) {
  while (!pred()) {
#ifdef TUCK_LIB
    if (!ours && !OUTSIDE) {
      if (run_frame()) continue;
      if (asleep && !others_busy() && !my.ready_cos.head && !my.idle_cos.head && !my.waiting) return;
      wait_change(10);
      continue;
    }
#endif
    if (turn()) continue;
    if (!my.waiting && !others_busy()) return;   /* nothing left that could change it */
    react(10);
  }
}
typedef struct { tk_frame frame; tk_co *co; } waker;
static tk_hop wake(void *env) {
  co_put(&my.ready_cos, ((waker *)env)->co);
  return (tk_hop){0, 0};
}
void tk_await_main(tk_slot *s) {
#ifdef TUCK_POOL
  /* A pinned actor's stack is resumed on its own worker only, and the task may
   * end on any: it looks again by turns, as Nim's, Odin's and D's do. */
  while (running && !tk_slot_done(s)) { co_put(&my.ready_cos, running); co_suspend(); }
#else
  if (running && !tk_slot_done(s)) {  /* an actor's stack: park it */
    waker w = {{.stage = wake}, running};
    s->waiter = &w.frame;
    co_suspend();
  }
#endif
  while (!tk_slot_done(s)) {
#ifdef TUCK_LIB
    if (!ours && !OUTSIDE) { if (!run_frame()) wait_change(-1); continue; }
#endif
    if (turn()) continue;
#ifdef TUCK_POOL
    if (pool_on()) { if (!pool_help()) PAUSE(); continue; }   /* in flight elsewhere */
    if (main_looks_again()) continue;
#endif
    if (!my.waiting && !LIB && tk_slot_done(s)) break;   /* it ended meanwhile */
    if (!my.waiting && !LIB) die(134, "tuck: deadlock \xE2\x80\x94 an awaited task can never finish (stackless)");
    react(100);
  }
}

/* Main's stack cannot be parked, so it lends the thread: the others run until
 * its own descriptor is ready or its time is up. */
static bool lend_until(int fd, bool write, int64_t ms, const tk_fd_wait *w) {
  uint64_t end = tk_mono_ns() + (uint64_t)(ms < 0 ? 0 : ms) * 1000000u;
  if (driving) die(70, "tuck: a stage waited inside the runtime outside a helper stack; please report it");
#ifdef TUCK_LIB                       /* the runtime's thread runs the others */
  if (!OUTSIDE) {
    struct pollfd only = {fd, write ? POLLOUT : POLLIN, 0};
    tk_held h = tk_lib_let_go();
    int got;
    do {
      uint64_t now = tk_mono_ns();
      int64_t left = ms < 0 ? -1 : now >= end ? 0 : (int64_t)((end - now + 999999u) / 1000000u);
      got = poll(&only, 1, (int)(left > INT32_MAX ? INT32_MAX : left));
    } while (got < 0 && errno == EINTR);
    tk_lib_take_back(h);
    return got > 0;
  }
#endif
  for (;;) {
    int64_t left = -1;
    if (w->closed) return true;
    if (ms >= 0) {
      uint64_t now = tk_mono_ns();
      left = now >= end ? 0 : (int64_t)((end - now + 999999u) / 1000000u);
    }
    bool alone = !my.first && !my.ready_cos.head && !my.idle_cos.head && !my.waiting;
    struct pollfd p = {fd, write ? POLLOUT : POLLIN, 0};
    if (alone) hand_over_all();
    if (poll(&p, 1, alone ? (int)(left > INT32_MAX ? INT32_MAX : left) : 0) > 0) return true;
    if (left == 0) return false;
    if (!alone && !turn()) react(1);
  }
}
static bool lend(int fd, bool write, int64_t ms) {
  tk_fd_wait w;
  tk_begin_wait(&w, fd);
  bool ready = lend_until(fd, write, ms, &w);
  tk_end_wait(&w);
  return ready;
}
/* `fd` is about to be closed: who waits on it goes on now. */
static void wake_fd(int64_t fd) {
  while (fd >= 0 && fd < my.fds_cap && my.fds[fd]) fire(my.fds[fd], true);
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
static bool start_serving(void) {
  pthread_t t;
  if (requests[0] >= 0) return true;
  if (pipe(requests) != 0) return false;
  if (!start_deaf(&t, serve, 0)) return false;
  pthread_detach(t);
  return true;
}
static bool serving(void) {
  static pthread_mutex_t one = PTHREAD_MUTEX_INITIALIZER;
  pthread_mutex_lock(&one);
  bool ok = start_serving();
  pthread_mutex_unlock(&one);
  return ok;
}
/* `fn(arg)` may block in a system call (a file, a child): from a task it runs
 * on a thread of its own, and only the task waits. */
static void offload(void (*fn)(void *), void *arg) {
  int done[2];
  request r = {fn, arg, 0};
  char c;
#ifdef TUCK_LIB
  if (!running && !OUTSIDE) {
    tk_held h = tk_lib_let_go();
    fn(arg);
    tk_lib_take_back(h);
    return;
  }
#endif
  if (!running || !serving() || pipe(done) != 0) { hand_over_all(); fn(arg); return; }
  r.done = done[1];
  if (write(requests[1], &r, sizeof r) != (ssize_t)sizeof r) fn(arg);
  else {
    wait_here(done[0], false, -1);
    if (read(done[0], &c, 1) < 0) die(70, "tuck: a blocking call's answer was lost");
  }
  close(done[0]);
}

/* --- actors ----------------------------------------------------------------------------------- */
TK_COLD static void full(const char *label, const char *why) {
  tk_say("TUCK ACTOR ["); tk_say(label);
  tk_say("]: mailbox full \xE2\x80\x94 "); tk_say(why);
  tk_stop_saying();
}
static const char never_started[] = "the actor was never started, so nothing drains it",
  asserted[] = "the actor declares `on_full: assert`",
  to_itself[] = "it sent to itself, and the actor that would make room is the one waiting. "
                "Declare `on_full: drop` or a larger `queue`";
static bool put(tk_box *box, const void *msg, size_t size) {
  int c = box->cur;
  if (box->fill[c] >= box->cap) return false;
  memcpy((char *)box->buf[c] + (size_t)box->fill[c]++ * size, msg, size);
  return true;
}
static int64_t swap(tk_box *box, void **batch) {   /* the actor's side is empty */
  int c = box->cur;
  int64_t n = box->fill[c];
  if (n) { box->cur = 1 - c; box->fill[c] = 0; }
  *batch = box->buf[c];
  return n;
}

#ifdef TUCK_THREADS
#include "tuck_threads.h"
#else
typedef struct watcher { bool (*pred)(void); bool held; struct watcher *next; } watcher;
static tk_actor *actors;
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
  while (tk_drain_held(a)) {}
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
  if (a->co) co_put(&my.ready_cos, a->co); else tk_ready(&a->frame);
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
  return swap(box, batch);
}
/* False: the message was not taken (`on_full: drop`). */
bool tk_send(tk_actor *a, tk_box *box, const void *msg, size_t size, int on_full, const char *label) {
  while (!put(box, msg, size)) {
    if (on_full == TK_DROP) return false;
    if (on_full == TK_ASSERT) full(label, asserted);
    if (!a->drain) full(label, never_started);
    if (running ? running == a->co : on_main == a)
      full(label, to_itself);
    notify(a);
    give_way(-1);
  }
  if (a->drain) notify(a);
  return true;
}
/* Until `pred` holds. It is tested after every message, so a condition that
 * becomes true and false again is not missed. */
void tk_wait_until(bool (*pred)(void)) {
  watcher w = {pred, false, watchers}, **p = &watchers;
  watchers = &w;
  while (!w.held && !pred()) give_way(-1);
  while (*p != &w) p = &(*p)->next;
  *p = w.next;
}
int64_t tk_ping_ns(tk_actor *a, int64_t within_ms) {
  uint64_t t0 = tk_mono_ns(), end = t0 + (uint64_t)within_ms * 1000000u;
  int64_t id = ++a->probe;
  if (!a->drain) return -1;
  notify(a);
  while (a->answered < id) {
    uint64_t now = tk_mono_ns();
    if (now >= end) return -1;
    give_way((int64_t)((end - now + 999999u) / 1000000u));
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
    if (!my.first && !my.ready_cos.head && !my.idle_cos.head && any_working()) react(100);
}
#endif

void tk_task_init(void) {
#ifdef TUCK_THREADS
  tk_threads_init();
#endif
  tk_wait_hook = wait_here;
  tk_wake_hook = wake_fd;
#ifndef TUCK_TRACK                 // the count of blocks is one thread's
  tk_offload_hook = offload;
#endif
}

#ifdef TUCK_LIB
typedef struct { void (*run)(void *); void *env; } to_app;
static void made(void *arg) {
  to_app *t = arg;
  tk_held h = tk_lib_let_go();
  t->run(t->env);
  tk_lib_take_back(h);
}
/* `run(env)` calls the app's own fn. For an actor on a thread of its own it is
 * made by the runtime's: the app's code is called from no other that the app did
 * not start. */
void tk_to_app(void (*run)(void *), void *env) {
  to_app t = {run, env};
#ifdef TUCK_THREADS
  if (OUTSIDE) {
    hand_over_all();
    tuck_gate_errand(made, &t, answer_asks);
    return;
  }
#endif
  made(&t);
}
static void run_forever(void) {
  step_in();
  for (;;) {
    if (!turn()) react(INT32_MAX);
    else if (tuck_gate_crowded()) tk_lib_take_back(tk_lib_let_go());
  }
}
void tk_lib_start(void) {
  if (my.epfd < 0) my.epfd = epoll_create1(EPOLL_CLOEXEC);
  bool ok = tuck_gate_start(run_forever, tk_signals_awaited);
  event e = {.events = EPOLLIN, .fd = bell};
  if (!ok || epoll_ctl(my.epfd, EPOLL_CTL_ADD, bell, (struct epoll_event *)&e) != 0)
    die(70, "tuck: the library's own thread could not be started");
}
#endif
