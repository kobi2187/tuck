/* The Tuck runtime for the C backend: tasks and actors. Linked only into a
 * program that has some.
 *
 * ONE THREAD. A task, and a fn that can pause, is a FRAME: a struct starting
 * with tk_frame, and stages, C fns that take it and answer the next one to run
 * (compiler/stages.nim cuts them). A statement that waits inside the runtime
 * runs on a pooled helper stack (minicoro), and only that stack is parked.
 * Every actor runs on the same thread, as `--actors:single` does elsewhere, so
 * no field of one is ever read half written.
 *
 * A THREAD PER ACTOR (TUCK_THREADS, `--actors:thread`). Each has all of the
 * above to itself: what a handler starts runs on its actor's thread. Threads
 * share a mailbox, under its actor's lock, and a word of what is asked of an
 * actor. Whoever changes something another thread waits for rings that thread's
 * bell, and every wait is one loop: look, and sleep until the bell.
 * With TUCK_BATCH as well (`--actors:batch`) a thread keeps the messages it sends
 * in a run per mailbox, and one lock and one ring hand over the whole run: when
 * it is full, when it is old, and whenever the thread is about to sleep.
 *
 * IN A LIBRARY (TUCK_LIB) any thread of the app's may call in. One lock is held
 * wherever Tuck code runs, so what is above stays true: it is given up only
 * where a thread waits and while it is in a fn of the app's. A thread of the
 * runtime's own runs the actors, the stacks and the timers between calls (with
 * TUCK_THREADS each actor has its own thread, outside the lock, and hands its
 * calls of the app's fns to that one: `tk_to_app`); a
 * caller that waits runs ready frames itself, and never a stack: one that moved
 * to another thread could keep the first one's `errno`.
 *
 * TWO IMPLEMENTATIONS. tuck_task.c is a host's. tuck_metal.c is a board's: no
 * helper stack, frames from a fixed block, and every queue an interrupt can
 * touch changed with interrupts masked. */
#ifndef TUCK_TASK_H
#define TUCK_TASK_H
#include "tuck_rt.h"

/* What a stage answers: run `fn(env)` next, or nothing when it is null. */
typedef struct tk_hop { struct tk_hop (*fn)(void *env); void *env; } tk_hop;
typedef tk_hop (*tk_stage)(void *env);

typedef struct tk_frame {
  tk_stage stage;                  /* where it goes on */
  struct tk_frame *caller, *next;
  bool embedded;                   /* inside another frame, or on a stack */
  uint32_t holder;                 /* who runs in it (tuck_rt.h's holders): a
                                    * task's own, or its maker's */
} tk_frame;
/* A task somebody awaits: the awaiting frame, or TK_DONE once the task is done.
 * One word, so the handover is one swap on either side, and that swap is the
 * task's last act: its frame may live in its awaiter's (#219), which under
 * `--actors:pool` may go on, on another worker, the moment it sees it. */
typedef struct { tk_frame *waiter; } tk_slot;
#define TK_DONE ((tk_frame *)1)
#ifdef TUCK_POOL
#define tk_slot_done(s) (__atomic_load_n(&(s)->waiter, __ATOMIC_ACQUIRE) == TK_DONE)
#else
#define tk_slot_done(s) ((s)->waiter == TK_DONE)
#endif

/* A zeroed frame: at `at`, storage the caller has, or on the heap. */
void *tk_frame_new(void *at, size_t size, tk_stage first);
void tk_frame_free(tk_frame *f);
void tk_ready(tk_frame *f);
void tk_complete(tk_slot *s);
void tk_await_main(tk_slot *s);    /* from a fn that is no frame */
/* `f` is over: free it, and go on in whoever called it; its awaiter, if any,
 * is told last. */
static inline tk_hop tk_return_from(tk_frame *f, tk_slot *res) {
  tk_hop h = f->caller ? (tk_hop){f->caller->stage, f->caller} : (tk_hop){0, 0};
  if (!f->embedded) tk_frame_free(f);
  if (res) tk_complete(res);
  return h;
}
static inline tk_hop tk_await(tk_frame *f, tk_slot *s, tk_stage next) {
  f->stage = next;
#ifdef TUCK_POOL
  tk_frame *none = 0;
  if (__atomic_compare_exchange_n(&s->waiter, &none, f, false, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE))
    return (tk_hop){0, 0};            /* its end readies `f` */
  return (tk_hop){next, f};           /* done already */
#else
  if (s->waiter == TK_DONE) return (tk_hop){next, f};
  s->waiter = f;
  return (tk_hop){0, 0};
#endif
}
#ifndef TK_TURN                     /* statements that may wait, in one turn */
#define TK_TURN 16
#endif
void tk_turn(void);                /* before one, in code on a stack of its own */
void tk_turn_ends(void);           /* before a call into foreign code */
/* Run `body(f)`, which may wait, on a helper stack; then go on at `next`. */
tk_hop tk_on_stack(tk_frame *f, tk_stage next, void (*body)(void *));

void tk_run_frames(void);          /* until none is ready */
void tk_run_tasks(void);           /* until none is ready and none waits */
void tk_spread_main(void);         /* under pool: main's tasks spread too */
void tk_stop(void);
void tk_run_until(bool (*pred)(void));

/* Waiting is tk_wait (tuck_rt.h), which this file takes over at tk_task_init:
 * only the caller waits, or main lends its thread meanwhile. */
void tk_task_init(void);
extern bool tk_signals_awaited;     /* the program takes signals as values */

/* --- actors ----------------------------------------------------------------- */
typedef struct {
  void *buf[2];                    /* senders fill one, the actor empties the other; */
  int64_t fill[2], cap;            /* on a board a ring, and the message it handles */
  int cur;
  int64_t reserved;                /* TUCK_BATCH: room the open runs hold */
} tk_box;
#ifdef TUCK_THREADS
#include <pthread.h>
typedef struct { int fd, rung, asleep; } tk_bell;
typedef struct tk_ask {             /* a read made on the actor's thread */
  void (*run)(struct tk_ask *);
  tk_bell *from;
  struct tk_ask *next;
  int done;
} tk_ask;
#ifdef TUCK_POOL
/* `--actors:pool` (#222): what the workers move. tuck_pool.h knows nothing of
 * actors; an actor holds one of these. */
typedef struct tk_pool_node {
  struct tk_pool_node *next;
  int state, pending;               /* atomic: IDLE, QUEUED or RUNNING; poked since */
  int home;                         /* a pinned one's worker, plus one; 0: any */
  bool (*turn)(struct tk_pool_node *);   /* false: the turn ends itself, later */
} tk_pool_node;
#endif
typedef struct tk_actor {           /* all zero is one not started yet */
  bool (*drain)(void);
  uint32_t holder;                  /* the actor as a holder of resources, once it has one */
#ifdef TUCK_POOL
  tk_pool_node node;                /* all its scheduling */
  struct tk_co *co;                 /* a pinned one's stack, on its home worker */
#endif
  pthread_t thread;
  tk_bell bell;
  pthread_mutex_t lock;             /* guards the boxes and the next five */
  bool mail, idle;                  /* idle: not counted in `busy` */
  tk_bell *hungry;                  /* who waits for room */
  struct waiting *waits;            /* conditions handed over, not yet tested */
  bool leaving;
  struct waiting *testing;          /* its own thread's */
  int asked, wide;                  /* what to look at; waits that read others too */
  tk_ask *asks;
  int64_t probe, answered;
  uint64_t answered_at;
  struct tk_actor *next;
} tk_actor;
/* A number of an actor's, which its thread may change at any time: the compiler
 * reads it anew each time (#367). A loop that waits for one sends nothing
 * meanwhile, so with TUCK_BATCH this looks at the deadline of what is kept. */
#ifdef TUCK_BATCH
void tk_peeked(void);
#else
#define tk_peeked() ((void)0)
#endif
/* The load is atomic, and so is the owner's store (tk_poke): a plain store
 * beside it is a data race by C11, though no word tears (#424). Relaxed:
 * on x86-64 and ARM64 each is the plain load or store it was. A float's
 * are the generic builtins, which __atomic_load_n does not take. */
#define tk_peek(x) (tk_peeked(), __atomic_load_n(&(x), __ATOMIC_RELAXED))
#define tk_look(x) (tk_peeked(), (x))     /* no place of its own: `.ok` */
#define tk_poke(x, v) __atomic_store_n(&(x), (v), __ATOMIC_RELAXED)
static inline double tk_peek_f64(double *p) {
  double v;
  tk_peeked();
  __atomic_load(p, &v, __ATOMIC_RELAXED);
  return v;
}
static inline float tk_peek_f32(float *p) {
  float v;
  tk_peeked();
  __atomic_load(p, &v, __ATOMIC_RELAXED);
  return v;
}
static inline void tk_poke_f64(double *p, double v) { __atomic_store(p, &v, __ATOMIC_RELAXED); }
static inline void tk_poke_f32(float *p, float v) { __atomic_store(p, &v, __ATOMIC_RELAXED); }
void tk_ask_of(tk_actor *a, tk_ask *ask);
/* Until `pred` holds: `a` tests it after each message. `wide`: it reads other
 * actors as well. */
void tk_wait_on(tk_actor *a, bool (*pred)(void), bool wide);
#else
typedef struct tk_actor {
  tk_frame frame;                  /* first: an actor that never waits is a frame */
  bool (*drain)(void);
  uint32_t holder;                 /* the actor as a holder of resources, once it has one */
  struct tk_co *co;                /* one that may wait has a stack */
  bool queued, working;
  int64_t probe, answered;
  uint64_t answered_at;
  struct tk_actor *next;
} tk_actor;
#endif
/* One drain of `a`'s mailbox, run as the actor: its handlers hold what they
 * use as one lasting holder. */
static inline bool tk_drain_held(tk_actor *a) {
  uint32_t prev = tk_holder_cur;
  bool more;
  if (!a->holder) a->holder = tk_holder_new();
  tk_holder_cur = a->holder;
  more = a->drain();
  tk_holder_cur = prev;
  return more;
}
enum { TK_WAIT, TK_ASSERT, TK_DROP,     /* a full mailbox: `on_full` */
       TK_NOW = 4 };                    /* and an urgent message: never kept in a run */

void tk_actor_start(tk_actor *a, bool (*drain)(void), bool pure);
bool tk_send(tk_actor *a, tk_box *box, const void *msg, size_t size, int on_full, const char *label);
int64_t tk_box_take(tk_box *box, void **batch, size_t size);
void tk_handled(tk_actor *a);      /* after each message: pings, and who waits */
void tk_wait_until(bool (*pred)(void));
int64_t tk_ping_ns(tk_actor *a, int64_t within_ms);
void tk_drain_actors(void);

#ifdef TUCK_LIB
typedef struct { struct tk_co *running; tk_actor *on_main; int driving; } tk_held;
void tk_lib_take(void);
tk_held tk_lib_let_go(void);       /* and what this thread was at */
void tk_lib_take_back(tk_held h);
void tk_lib_start(void);           /* the runtime's own thread; the lock is held */
#define TK_ENTER() tk_lib_take()
#define TK_LEAVE() ((void)tk_lib_let_go())
void tk_to_app(void (*run)(void *), void *env);   /* `run` calls a fn of the app's */
#endif

#ifdef TUCK_METAL
/* A registry's queued events: `drain` runs their handlers once the interrupt
 * that raised them is over. */
typedef struct { tk_frame frame; bool (*drain)(void); bool queued; } tk_delivery;
void tk_post(tk_delivery *d, bool (*drain)(void));
#endif

#endif
