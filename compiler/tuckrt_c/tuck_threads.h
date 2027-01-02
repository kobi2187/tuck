/* The actors of `--actors:thread`: part of tuck_task.c, which says what a bell
 * is. tuck_task.h has the fields. */
enum { LOOK = 1, TELL = 2 };          /* tk_actor.asked */
static tk_actor *actors;              /* all of them, before main's first line */
static int wide_waits;
static bool ended;

struct waiting {                      /* on the stack of who waits */
  bool (*pred)(void);
  tk_bell *from;
  struct waiting *next;
  int done;
};

#ifdef TUCK_POOL
#include "tuck_pool.h"
/* An actor has no thread to ring: its turn is queued instead. */
static void wake_actor(tk_actor *a) { pool_poke(&a->node); }
#else
static void wake_actor(tk_actor *a) { ring(&a->bell); }
#endif
static void ask(tk_actor *a, int what) {
  __atomic_fetch_or(&a->asked, what, __ATOMIC_SEQ_CST);
  wake_actor(a);
}
static void ring_all(void) {
  ring(&main_bell);
#ifdef TUCK_POOL
  ring_workers();
#else
  for (tk_actor *a = actors; a; a = a->next) ring(&a->bell);
#endif
}

/* --- on the actor's thread --------------------------------------------------- */
static void answer_asks_of(tk_actor *a) {
  if (!a || !__atomic_load_n(&a->asks, __ATOMIC_RELAXED)) return;
  tk_ask *q = __atomic_exchange_n(&a->asks, 0, __ATOMIC_ACQUIRE), *next;
  for (; q; q = next) {               /* once `done` is set, `q` may be gone */
    tk_bell *from = q->from;
    next = q->next;
    q->run(q);
    __atomic_store_n(&q->done, 1, __ATOMIC_RELEASE);
    ring(from);
  }
}
#ifdef TUCK_POOL
/* The actors whose turns this thread is inside, the innermost last: a worker
 * that waits in one may have run others' meanwhile (pool_help), and each of
 * them is asked of as a thread-mode actor waiting is. */
OWN tk_actor *turn_actors[POOL_NEST_MAX + 1];
static void answer_asks(void) {
  for (int i = 0; i < depth; i++) if (turn_actors[i] != me) answer_asks_of(turn_actors[i]);
  answer_asks_of(me);
}
#else
static void answer_asks(void) { answer_asks_of(me); }
#endif
static void answer_ping(tk_actor *a) {
  int64_t p = __atomic_load_n(&a->probe, __ATOMIC_ACQUIRE);
  if (p == a->answered) return;
  __atomic_store_n(&a->answered_at, tk_mono_ns(), __ATOMIC_RELAXED);
  __atomic_store_n(&a->answered, p, __ATOMIC_RELEASE);
  ring_all();                         /* a client may have left: it is not named */
}
static void test_waits(tk_actor *a) {
  struct waiting **p = &a->testing, *w;
  while ((w = *p)) {
    if (!w->pred()) { p = &w->next; continue; }
    tk_bell *from = w->from;
    *p = w->next;
    __atomic_store_n(&w->done, 1, __ATOMIC_RELEASE);
    ring(from);
  }
}
static void take_waits(tk_actor *a) {
  struct waiting *w, *next;
  pthread_mutex_lock(&a->lock);
  w = a->waits;
  a->waits = 0;
  pthread_mutex_unlock(&a->lock);
  for (; w; w = next) {
    next = w->next;
    w->next = a->testing;
    a->testing = w;
  }
}
/* Look at what was asked. True: the actors whose waits read others are to hear
 * that this one has changed. */
static bool attend(tk_actor *a) {
  int what = __atomic_exchange_n(&a->asked, 0, __ATOMIC_SEQ_CST);
  answer_ping(a);
  answer_asks();
  take_waits(a);
  return what & TELL;
}
static void tell_others(tk_actor *a) {
  for (tk_actor *b = actors; b; b = b->next)
    if (b != a && __atomic_load_n(&b->wide, __ATOMIC_SEQ_CST)) ask(b, LOOK);
}
void tk_handled(tk_actor *a) {
  bool tell = __atomic_load_n(&wide_waits, __ATOMIC_RELAXED) != 0;
  if (__atomic_load_n(&a->asked, __ATOMIC_RELAXED)) tell |= attend(a);
  if (a->testing) test_waits(a);
  if (tell) tell_others(a);
}
int64_t tk_box_take(tk_box *box, void **batch, size_t size) {
  (void)size;
  pthread_mutex_lock(&me->lock);
  int64_t n = swap(box, batch);
  tk_bell *h = me->hungry;
  me->hungry = 0;
  me->mail = false;
  pthread_mutex_unlock(&me->lock);
  if (h == &me->bell) ring_all(); else if (h) ring(h);
  return n;
}
/* `a` has mail: under its lock. True: it is to be rung. */
static bool mailed(tk_actor *a) {
  bool first_one = !a->mail;
  a->mail = true;
  if (a->idle) {
    a->idle = false;
    __atomic_add_fetch(&busy, 1, __ATOMIC_SEQ_CST);
  }
  return first_one && a->drain;      /* under pool `idle` stays false: the pool counts */
}
/* No room in `a`'s mailbox: whoever makes some rings this thread. Under its lock. */
static void hungry(tk_actor *a) {
  if (!a->hungry) a->hungry = my_bell;
  else if (a->hungry != my_bell) a->hungry = &a->bell;   /* several: all */
}

#ifdef TUCK_BATCH
/* --- runs of messages (TUCK_BATCH) -----------------------------------------------
 * One per thread and mailbox. A run reserves its room when it opens, so it always
 * fits when it is handed over, and order is kept per sender. */
enum { SENDS_PER_SWEEP = 200 };
typedef struct run {
  struct run *next;
  tk_actor *to;
  tk_box *box;
  size_t size;
  int64_t n, room;                    /* room 0: not open */
  uint64_t opened;
  _Alignas(max_align_t) char msgs[];
} run;

static bool hand_over(run *r) {
  if (!r->n) return false;
  pthread_mutex_lock(&r->to->lock);
  int c = r->box->cur;
  memcpy((char *)r->box->buf[c] + (size_t)r->box->fill[c] * r->size, r->msgs, (size_t)r->n * r->size);
  r->box->fill[c] += r->n;
  r->box->reserved -= r->room;
  bool rung = mailed(r->to);
  pthread_mutex_unlock(&r->to->lock);
  r->n = r->room = 0;
  if (rung) wake_actor(r->to);
  return true;
}
static void hand_over_all(void) { for (run *r = my.runs; r; r = r->next) hand_over(r); }
/* A run is old whether or not anyone still sends to its actor. */
static void hand_over_old(void) {
  if (TUCK_BATCH_TIMEOUT_MS == 0) return;
  uint64_t now = tk_mono_ns();
  for (run *r = my.runs; r; r = r->next)
    if (r->n && now - r->opened >= (uint64_t)TUCK_BATCH_TIMEOUT_MS * 1000000u) hand_over(r);
}
void tk_peeked(void) { hand_over_old(); }
static int64_t run_length(tk_box *box) {
  return TUCK_BATCH_COUNT > 0 && TUCK_BATCH_COUNT < box->cap ? TUCK_BATCH_COUNT : box->cap;
}
static run *run_for(tk_actor *a, tk_box *box, size_t size) {
  for (run *r = my.runs; r; r = r->next) if (r->box == box) return r;
  run *r = calloc(1, sizeof *r + (size_t)run_length(box) * size);
  if (!r) die(70, "tuck: out of memory");
  r->to = a;
  r->box = box;
  r->size = size;
  r->next = my.runs;
  return my.runs = r;
}
static bool open_run(run *r, bool will_wait) {
  tk_box *b = r->box;
  pthread_mutex_lock(&r->to->lock);
  int64_t free = b->cap - b->fill[b->cur] - b->reserved, most = run_length(b);
  r->room = free < most ? free : most;
  b->reserved += r->room;
  if (!r->room && will_wait) hungry(r->to);
  pthread_mutex_unlock(&r->to->lock);
  if (r->room) r->opened = tk_mono_ns();
  return r->room != 0;
}
static bool keep(tk_actor *a, tk_box *box, const void *msg, size_t size, bool will_wait) {
  run *r = run_for(a, box, size);
  if (!r->n && !open_run(r, will_wait)) return false;
  memcpy(r->msgs + (size_t)r->n++ * size, msg, size);
  if (r->n == r->room) hand_over(r);
  if (++my.sends >= SENDS_PER_SWEEP) { my.sends = 0; hand_over_old(); }
  return true;
}
static void forget_runs(void) {       /* at the thread's end: all handed over */
  for (run *r = my.runs, *next; r; r = next) { next = r->next; free(r); }
  my.runs = 0;
}
#else
static void forget_runs(void) {}
#endif

/* Nothing left to do here, unless mail came meanwhile. */
static void rest(tk_actor *a) {
  hand_over_all();                    /* so an actor at rest holds no message */
  pthread_mutex_lock(&a->lock);
  bool now = !a->mail && !a->idle && !my.waiting;
  if (now) a->idle = true;
  pthread_mutex_unlock(&a->lock);
  if (now && __atomic_sub_fetch(&busy, 1, __ATOMIC_SEQ_CST) == 0) ring(&main_bell);
}
static void *actor_main(void *arg) {
  tk_actor *a = me = arg;
#ifdef TUCK_LIB
  here = &own;
#endif
  hear(&a->bell);
  for (;;) {
    if (tk_drain_held(a)) continue;
    if (__atomic_load_n(&a->asked, __ATOMIC_SEQ_CST)) {
      bool tell = attend(a);
      test_waits(a);
      if (tell) tell_others(a);
    }
    if (turn()) continue;             /* the tasks its handlers started */
    rest(a);
    if (__atomic_load_n(&a->leaving, __ATOMIC_ACQUIRE)) { forget_runs(); return 0; }
    react(INT32_MAX);
  }
}

#ifdef TUCK_POOL
/* --- an actor's turn, on a worker -------------------------------------------------
 * One swap of its mailbox, then what a thread-mode actor looks at between
 * messages. A pure actor's runs on the worker's own stack and ends with it; a
 * pinned one's on the actor's stack, which may park mid-handler on its home's
 * reactor, and ends the turn itself. */
static tk_actor *actor_of(tk_pool_node *n) { return (tk_actor *)((char *)n - offsetof(tk_actor, node)); }
static void pass(tk_actor *a) {
  tk_drain_held(a);
  if (__atomic_load_n(&a->asked, __ATOMIC_SEQ_CST)) {
    bool tell = attend(a);
    test_waits(a);
    if (tell) tell_others(a);
  }
}
static bool pure_turn(tk_pool_node *n) {
  tk_actor *a = actor_of(n), *outer = me;
  turn_actors[depth - 1] = me = a;
  pass(a);
  me = outer;
  return true;
}
static void pinned_loop(void *arg) {
  for (;;) {
    pass(arg);
    pool_end_turn(&((tk_actor *)arg)->node);
    co_suspend();                     /* the next turn resumes it; nothing else may */
  }
}
static bool pinned_turn(tk_pool_node *n) {
  tk_actor *a = actor_of(n);
  turn_actors[depth - 1] = a;
  if (!a->co) {                       /* made on its home, the only worker it runs on */
    a->co = co_new(pinned_loop, a);
    a->co->owner = a;
  }
  my.calls = 0;
  co_resume(a->co);                   /* `me` is its owner while it runs */
  return false;
}
#endif

/* --- from any thread ----------------------------------------------------------- */
#ifdef TUCK_LIB
static void step_in(void) { here = &library; my_bell = &main_bell; }
static void tk_threads_init(void) {}
#else
static void tk_threads_init(void) {
  bell_new(&main_bell);
  hear(&main_bell);
}
#endif
void tk_actor_start(tk_actor *a, bool (*drain)(void), bool pure) {
#ifdef TUCK_POOL
  a->node.turn = pure ? pure_turn : pinned_turn;
  a->next = actors;
  actors = a;
  pool_start();
  if (!pure) a->node.home = pool_home();
  __atomic_store_n(&a->drain, drain, __ATOMIC_RELEASE);   /* a send may now queue it */
  pool_add(&a->node);
  return;
#endif
  (void)pure;                         /* its thread's stack serves it either way */
  a->drain = drain;
  a->idle = true;
  bell_new(&a->bell);
  a->next = actors;
  actors = a;
  if (!start_deaf(&a->thread, actor_main, a)) die(70, "tuck: an actor's thread could not be started");
}
/* `a`'s own handler is what runs: no one else would make it progress. */
static bool by_itself(tk_actor *a) {
#ifdef TUCK_POOL
  if (running && running == a->co) return me == a;
#endif
  return me == a && !running;
}
static bool post(tk_actor *a, tk_box *box, const void *msg, size_t size, bool will_wait) {
  bool rung = false;
  pthread_mutex_lock(&a->lock);
  bool taken = put(box, msg, size);
  if (taken) rung = mailed(a);
  else if (will_wait) hungry(a);
  pthread_mutex_unlock(&a->lock);
  if (rung) wake_actor(a);
  return taken;
}
/* False: the message was not taken (`on_full: drop`). */
bool tk_send(tk_actor *a, tk_box *box, const void *msg, size_t size, int how, const char *label) {
  int on_full = how & ~TK_NOW;
  bool will_wait = on_full == TK_WAIT && a->drain;
  for (;;) {
#ifdef TUCK_BATCH
    if (how & TK_NOW ? post(a, box, msg, size, will_wait) : keep(a, box, msg, size, will_wait)) return true;
#else
    if (post(a, box, msg, size, will_wait)) return true;
#endif
    if (on_full == TK_DROP) return false;
    if (on_full == TK_ASSERT) full(label, asserted);
    if (!a->drain) full(label, never_started);
    if (by_itself(a)) full(label, to_itself);
    give_way(-1);
  }
}
/* No thread is changing its fields, or this one is. */
static bool at_hand(tk_actor *a) { return me == a || !a->drain || ended; }

void tk_ask_of(tk_actor *a, tk_ask *q) {
  if (at_hand(a)) { q->run(q); return; }
  hand_over_all();                    /* a reader's own sends come first */
  q->from = my_bell;
  q->done = 0;
  q->next = __atomic_load_n(&a->asks, __ATOMIC_RELAXED);
  while (!__atomic_compare_exchange_n(&a->asks, &q->next, q, true, __ATOMIC_RELEASE, __ATOMIC_RELAXED)) {}
  ask(a, LOOK);
  while (!__atomic_load_n(&q->done, __ATOMIC_ACQUIRE)) give_way(-1);
}
void tk_wait_until(bool (*pred)(void)) { while (!pred()) give_way(-1); }
void tk_wait_on(tk_actor *a, bool (*pred)(void), bool wide) {
  struct waiting w = {pred, my_bell, 0, 0};
  if (at_hand(a)) { tk_wait_until(pred); return; }
  hand_over_all();
  if (wide) {
    __atomic_add_fetch(&a->wide, 1, __ATOMIC_SEQ_CST);
    __atomic_add_fetch(&wide_waits, 1, __ATOMIC_SEQ_CST);
  }
  pthread_mutex_lock(&a->lock);
  w.next = a->waits;
  a->waits = &w;
  pthread_mutex_unlock(&a->lock);
  ask(a, LOOK);
  if (wide)                           /* a change made just before counts too */
    for (tk_actor *b = actors; b; b = b->next) if (b != a) ask(b, TELL);
  while (!__atomic_load_n(&w.done, __ATOMIC_ACQUIRE)) give_way(-1);
  if (wide) {
    __atomic_sub_fetch(&wide_waits, 1, __ATOMIC_SEQ_CST);
    __atomic_sub_fetch(&a->wide, 1, __ATOMIC_SEQ_CST);
  }
}
int64_t tk_ping_ns(tk_actor *a, int64_t within_ms) {
  uint64_t t0 = tk_mono_ns(), end = t0 + (uint64_t)within_ms * 1000000u, now;
  if (!a->drain) return -1;
  if (by_itself(a)) return 0;         /* it asks, so it is */
  int64_t id = __atomic_add_fetch(&a->probe, 1, __ATOMIC_ACQ_REL);
  ask(a, LOOK);
  while (__atomic_load_n(&a->answered, __ATOMIC_ACQUIRE) < id) {
    if ((now = tk_mono_ns()) >= end) return -1;
    give_way((int64_t)((end - now + 999999u) / 1000000u));
  }
  uint64_t at = __atomic_load_n(&a->answered_at, __ATOMIC_RELAXED);
  return at > end ? -1 : at > t0 ? (int64_t)(at - t0) : 0;
}
/* At the end of main: every message sent is handled, and what its handlers
 * started is over. An actor counts as busy while it sends, so none is left
 * once the count is zero. Then the threads end, and the fields are main's. */
void tk_drain_actors(void) {
#ifdef TUCK_POOL                      /* the last worker to sleep rings main */
  for (;;) {
    if (turn()) continue;
    if (pool_quiet()) break;
    react(INT32_MAX);
  }
  ended = true;
  return;
#endif
  for (;;) {
    if (turn()) continue;
    hand_over_all();
    if (!others_busy()) break;
    react(INT32_MAX);
  }
  for (tk_actor *a = actors; a; a = a->next) {
    __atomic_store_n(&a->leaving, true, __ATOMIC_RELEASE);
    ring(&a->bell);
  }
  for (tk_actor *a = actors; a; a = a->next) pthread_join(a->thread, 0);
  forget_runs();
  ended = true;
}
