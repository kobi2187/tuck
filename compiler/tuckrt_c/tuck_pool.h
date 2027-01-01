/* The M:N actor pool, `--actors:pool` (#222): part of tuck_task.c, through
 * tuck_threads.h, and the twin of compiler/tuck_pool.nim, which explains it.
 * N workers run actors in TURNS, one swap of a mailbox each: a pure actor's on
 * any worker, a pinned one's (its handlers can pause) only on its home, on a
 * stack of its own. This part knows nothing of actors; it moves tk_pool_nodes.
 *
 * A worker sleeps where every thread of this runtime does: in its reactor, on
 * its bell. So one ring wakes it whether a task of its waits on a descriptor
 * or not, and a nap for the tasks that look again is a sleep a push ends. */
#include <stddef.h>
#ifndef TUCK_WORKERS
#define TUCK_WORKERS 0                /* `--workers:N`; 0 is one per core */
#endif
enum { POOL_NEST_MAX = 16,            /* turns a waiting worker may run meanwhile */
       LIFO_MAX = 3,                  /* LIFO-slot runs in a row before the back... */
       INJECT_EVERY = 61,             /* ...and every 61st take reads the inject queue first */
       POOL_SPIN_MIN = 16, POOL_SPIN_MAX = 1024 };
enum { PS_IDLE, PS_QUEUED, PS_RUNNING };

typedef struct {                      /* intrusive, under a spinlock; `head` read unlocked */
  int lock;
  tk_pool_node *head, *tail;
} fifo;
typedef struct {                      /* the same, of tasks' ready frames */
  int lock;
  tk_frame *head, *tail;
} frame_fifo;
typedef struct {
  fifo local, pinned;                 /* pinned: nodes only this worker may run, never stolen */
  frame_fifo frames;                  /* tasks' ready frames, which any worker takes */
  tk_bell bell;
  bool asleep;                        /* under idle_lock */
  int waits;                          /* atomic: a task of its waits, or looks again */
  pthread_t thread;
} pool_worker;

static pool_worker *workers;
static int n_workers;
static fifo injected;                 /* sends from main, re-queued backlogs */
static pthread_mutex_t idle_lock = PTHREAD_MUTEX_INITIALIZER;
static int sleepers;                  /* atomic */
static int pool_busy;                 /* atomic: nodes not IDLE, plus workers awake */
static int next_home;                 /* atomic: the next pinned actor's home */
OWN int me_p1;                        /* this thread's worker, plus one; 0 off the pool */
OWN tk_pool_node *lifo_slot;
OWN int lifo_run, takes, depth;       /* depth: turns running here, nested ones too */

static void fence(void) { __atomic_thread_fence(__ATOMIC_SEQ_CST); }
/* One queue's code for both kinds: each has a lock, a head, a tail, a `next`. */
#define FIFO_PROCS(Q, T, PUSH, EMPTY, POP)                                       \
  static void PUSH(Q *q, T *n) {                                                \
    n->next = 0;                                                                \
    while (__atomic_exchange_n(&q->lock, 1, __ATOMIC_ACQUIRE))                  \
      while (__atomic_load_n(&q->lock, __ATOMIC_RELAXED)) PAUSE();             \
    if (q->tail) q->tail->next = n; else __atomic_store_n(&q->head, n, __ATOMIC_RELAXED); \
    q->tail = n;                                                                \
    __atomic_store_n(&q->lock, 0, __ATOMIC_RELEASE);                            \
  }                                                                             \
  static bool EMPTY(Q *q) { return !__atomic_load_n(&q->head, __ATOMIC_RELAXED); } \
  static T *POP(Q *q) {                                                         \
    if (EMPTY(q)) return 0;                                                     \
    while (__atomic_exchange_n(&q->lock, 1, __ATOMIC_ACQUIRE))                  \
      while (__atomic_load_n(&q->lock, __ATOMIC_RELAXED)) PAUSE();             \
    T *n = q->head;                                                             \
    if (n) {                                                                    \
      __atomic_store_n(&q->head, n->next, __ATOMIC_RELAXED);                    \
      if (!n->next) q->tail = 0;                                                \
    }                                                                           \
    __atomic_store_n(&q->lock, 0, __ATOMIC_RELEASE);                            \
    return n;                                                                   \
  }
FIFO_PROCS(fifo, tk_pool_node, fifo_push, looks_empty, fifo_pop)
FIFO_PROCS(frame_fifo, tk_frame, frames_push, frames_empty, frames_pop)

/* --- waking ------------------------------------------------------------------------ */
static void rouse(pool_worker *w) {   /* under idle_lock */
  w->asleep = false;
  __atomic_sub_fetch(&sleepers, 1, __ATOMIC_SEQ_CST);
  ring(&w->bell);
}
static void wake_one(void) {          /* something stealable was queued */
  fence();
  if (!__atomic_load_n(&sleepers, __ATOMIC_RELAXED)) return;
  pthread_mutex_lock(&idle_lock);
  for (int i = 0; i < n_workers; i++)
    if (workers[i].asleep) { rouse(&workers[i]); break; }
  pthread_mutex_unlock(&idle_lock);
}
static void wake_worker(int i) {      /* a node only `i` may run was queued */
  fence();
  if (!__atomic_load_n(&sleepers, __ATOMIC_RELAXED)) return;
  pthread_mutex_lock(&idle_lock);
  if (workers[i].asleep) rouse(&workers[i]);
  pthread_mutex_unlock(&idle_lock);
}

/* --- queuing ------------------------------------------------------------------------ */
static void queue_pinned(tk_pool_node *n) {
  fifo_push(&workers[n->home - 1].pinned, n);
  wake_worker(n->home - 1);
}
/* `n` holds QUEUED: put it where a worker finds it. A turn's own send goes to
 * the LIFO slot, so the actor it woke runs next on this warm core. */
static void pool_queue(tk_pool_node *n) {
  if (n->home) { queue_pinned(n); return; }
  if (!me_p1) fifo_push(&injected, n);
  else if (depth > 0) {
    tk_pool_node *old = lifo_slot;
    lifo_slot = n;
    if (!old) return;                 /* this worker runs it next: no one to wake */
    fifo_push(&workers[me_p1 - 1].local, old);
  } else fifo_push(&workers[me_p1 - 1].local, n);
  wake_one();
}
static void queue_back(tk_pool_node *n) {   /* behind main's sends: the `fair` spike */
  if (n->home) queue_pinned(n);
  else { fifo_push(&injected, n); wake_one(); }
}
/* There is mail for `n`, or something else a turn must look at: called AFTER
 * the mail is in the box. Poked already since its turn began, that turn sees
 * this mail too, so a flooded actor costs a sender one load. */
static void pool_poke(tk_pool_node *n) {
  if (__atomic_load_n(&n->pending, __ATOMIC_SEQ_CST)) return;
  __atomic_store_n(&n->pending, 1, __ATOMIC_SEQ_CST);
  int idle = PS_IDLE;
  if (__atomic_load_n(&n->state, __ATOMIC_SEQ_CST) == PS_IDLE &&
      __atomic_compare_exchange_n(&n->state, &idle, PS_QUEUED, false, __ATOMIC_ACQ_REL, __ATOMIC_RELAXED)) {
    __atomic_add_fetch(&pool_busy, 1, __ATOMIC_SEQ_CST);
    pool_queue(n);
  }
}
/* A new actor, queued for a first turn, unless a send has queued it already. */
static void pool_add(tk_pool_node *n) {
  int idle = PS_IDLE;
  if (!__atomic_compare_exchange_n(&n->state, &idle, PS_QUEUED, false, __ATOMIC_ACQ_REL, __ATOMIC_RELAXED)) return;
  __atomic_add_fetch(&pool_busy, 1, __ATOMIC_SEQ_CST);
  queue_back(n);
}
static int pool_home(void) {          /* a new pinned actor's worker, plus one: round robin */
  return __atomic_fetch_add(&next_home, 1, __ATOMIC_RELAXED) % n_workers + 1;
}
/* A turn is over. Poked again? To the back. Otherwise IDLE, and LOOK AGAIN: a
 * poke that read RUNNING left the waking to this turn (EV-7). */
static void pool_end_turn(tk_pool_node *n) {
  if (__atomic_load_n(&n->pending, __ATOMIC_SEQ_CST)) {
    __atomic_store_n(&n->state, PS_QUEUED, __ATOMIC_RELEASE);
    queue_back(n);
    return;
  }
  __atomic_store_n(&n->state, PS_IDLE, __ATOMIC_SEQ_CST);
  fence();
  int idle = PS_IDLE;
  if (__atomic_load_n(&n->pending, __ATOMIC_SEQ_CST) &&
      __atomic_compare_exchange_n(&n->state, &idle, PS_QUEUED, false, __ATOMIC_ACQ_REL, __ATOMIC_RELAXED)) {
    pool_queue(n);                    /* keeps this turn's count */
    return;
  }
  __atomic_sub_fetch(&pool_busy, 1, __ATOMIC_SEQ_CST);
}

/* --- running ------------------------------------------------------------------------ */
static void run_turn(tk_pool_node *n) {
  __atomic_store_n(&n->state, PS_RUNNING, __ATOMIC_RELAXED);
  /* Before the mailbox is looked at: a send whose mail this turn's swap
   * misses finds `pending` cleared and sets it again (pool_poke). */
  __atomic_store_n(&n->pending, 0, __ATOMIC_SEQ_CST);
  depth++;
  bool over = n->turn(n);
  depth--;
  if (over) pool_end_turn(n);
}
static tk_pool_node *take_ready(pool_worker *w) {
  tk_pool_node *n;
  if (++takes % INJECT_EVERY == 0 && (n = fifo_pop(&injected))) return n;
  if (lifo_slot) {
    n = lifo_slot;
    lifo_slot = 0;
    if (++lifo_run <= LIFO_MAX) return n;
    fifo_push(&w->local, n);          /* to the back, behind the others */
  }
  lifo_run = 0;
  if ((n = fifo_pop(&w->pinned)) || (n = fifo_pop(&w->local)) || (n = fifo_pop(&injected))) return n;
  for (int k = 1; k < n_workers; k++)
    if ((n = fifo_pop(&workers[(me_p1 - 1 + k) % n_workers].local))) return n;
  return 0;
}
static bool any_frame(void) {         /* a task's frame ready on any worker */
  for (int i = 0; i < n_workers; i++) if (!frames_empty(&workers[i].frames)) return true;
  return false;
}
static bool any_queued(pool_worker *w) {
  if (!looks_empty(&injected) || !looks_empty(&w->pinned)) return true;
  for (int i = 0; i < n_workers; i++) if (!looks_empty(&workers[i].local)) return true;
  return any_frame();
}
/* On a worker, a task's ready frame goes where every worker takes from: tasks
 * spread (#222). Main's do too once it spreads (tk_spread_main), to the
 * workers' queues in turn; else they stay on its own list. */
static int main_next;                 /* ATOMIC: whose queue main's next frame goes to */
static bool pool_on(void) { return me_p1 != 0; }
static bool pool_put_frame(tk_frame *f) {
  int i;
  if (me_p1) i = me_p1 - 1;
  else if (main_spreads)
    i = (int)((unsigned)__atomic_fetch_add(&main_next, 1, __ATOMIC_RELAXED) % (unsigned)n_workers);
  else return false;
  frames_push(&workers[i].frames, f);
  wake_one();
  return true;
}
static tk_frame *pool_take_frame(void) {   /* this worker's own first, then the others' */
  tk_frame *f;
  if (!me_p1 && !main_spreads) return 0;
  int own = me_p1 ? me_p1 - 1 : 0;
  for (int k = 0; k < n_workers; k++)
    if ((f = frames_pop(&workers[(own + k) % n_workers].frames))) return f;
  return 0;
}
/* A worker that waits inside a turn runs another actor's turn meanwhile: with
 * one worker, the actor it waits for has no other. False off the pool, too
 * deep, or with nothing queued. */
static bool pool_help(void) {
  if (!me_p1 || depth >= POOL_NEST_MAX) return false;
  tk_pool_node *n = take_ready(&workers[me_p1 - 1]);
  if (!n) return false;
  run_turn(n);
  return true;
}
static void look_again(void) {        /* the tasks that asked to be run again */
  my.progress = false;
  while (my.idle_cos.head) co_put(&my.ready_cos, co_take(&my.idle_cos));
}
/* ARM, THEN LOOK AGAIN: a pusher fences and reads the sleepers, so either it
 * sees this one asleep, or this look sees what it pushed. A ring before the
 * reactor sleeps is heard by it (`awaited`). */
static void sleep_worker(pool_worker *w, int64_t ms) {
  pthread_mutex_lock(&idle_lock);
  w->asleep = true;
  __atomic_add_fetch(&sleepers, 1, __ATOMIC_SEQ_CST);
  fence();
  if (any_queued(w) || my.first || my.ready_cos.head) {
    w->asleep = false;
    __atomic_sub_fetch(&sleepers, 1, __ATOMIC_SEQ_CST);
    pthread_mutex_unlock(&idle_lock);
    return;
  }
  __atomic_store_n(&w->waits, my.waiting || my.idle_cos.head, __ATOMIC_RELEASE);
  pthread_mutex_unlock(&idle_lock);
  if (__atomic_sub_fetch(&pool_busy, 1, __ATOMIC_SEQ_CST) == 0) ring(&main_bell);
  react(ms);                          /* its bell, or a task's descriptor or timer */
  pthread_mutex_lock(&idle_lock);
  if (w->asleep) {                    /* the reactor woke it, not a pusher */
    w->asleep = false;
    __atomic_sub_fetch(&sleepers, 1, __ATOMIC_SEQ_CST);
  }
  pthread_mutex_unlock(&idle_lock);
  __atomic_add_fetch(&pool_busy, 1, __ATOMIC_SEQ_CST);
}
static bool spun(pool_worker *w, int *spin) {
  for (int i = 0; i < *spin; i++) {
    PAUSE();
    if (any_queued(w)) {
      if (*spin < POOL_SPIN_MAX) *spin *= 2;
      return true;
    }
  }
  if (*spin > POOL_SPIN_MIN) *spin /= 2;
  return false;
}
/* One worker, forever: turns, then the tasks its handlers started, the reactor
 * now and then, a short spin, then sleep. */
static void *worker_main(void *arg) {
  pool_worker *w = arg;
  me_p1 = (int)(w - workers) + 1;
  hear(&w->bell);
  int spin = POOL_SPIN_MIN;
  for (unsigned steps = 1;; steps++) {
    if (!(steps & 63) && my.waiting) react(0);
    tk_pool_node *n = take_ready(w);
    if (n) { run_turn(n); continue; }
    if (step()) continue;
    if (my.idle_cos.head && my.progress) { look_again(); continue; }
    if (spun(w, &spin)) continue;
    sleep_worker(w, my.idle_cos.head ? NAP : INT32_MAX);
    if (my.idle_cos.head) look_again();
  }
  return 0;
}
/* The workers, once, before the first actor is queued. Each counts as busy
 * until it first sleeps. */
static void pool_start(void) {
  if (workers) return;
  long cores = sysconf(_SC_NPROCESSORS_ONLN);
  n_workers = TUCK_WORKERS > 0 ? TUCK_WORKERS : cores > 0 ? (int)cores : 1;
  if (!(workers = calloc((size_t)n_workers, sizeof *workers))) die(70, "tuck: out of memory");
  __atomic_add_fetch(&pool_busy, n_workers, __ATOMIC_SEQ_CST);
  for (int i = 0; i < n_workers; i++) bell_new(&workers[i].bell);
  for (int i = 0; i < n_workers; i++)
    if (!start_deaf(&workers[i].thread, worker_main, &workers[i]))
      die(70, "tuck: a worker's thread could not be started");
}
/* Nothing queued or running, every worker asleep, and none with a task that
 * waits. One look is enough: every actor's state is in the count, and what
 * wakes a worker is a push, which counts first, or a task, which its flag
 * already says. */
static bool pool_idle(bool stopped) {  /* after stop(), a task that waits holds nothing up */
  if (!workers) return true;
  if (__atomic_load_n(&pool_busy, __ATOMIC_SEQ_CST)) return false;
  if (stopped) return true;
  for (int i = 0; i < n_workers; i++)
    if (__atomic_load_n(&workers[i].waits, __ATOMIC_ACQUIRE)) return false;
  return true;
}
static bool pool_quiet(void) { return pool_idle(false); }
/* Before main runs, when none of its tasks reaches memory of main's thread:
 * they spread over the workers, and main runs theirs whenever it waits. */
void tk_spread_main(void) {
  pool_start();
  main_spreads = true;
}
static void ring_workers(void) {
  for (int i = 0; i < n_workers; i++) ring(&workers[i].bell);
}
