/* The actors of `--actors:thread`: part of tuck_task.c, which says what a bell
 * is. tuck_task.h has the fields. */
enum { LOOK = 1, TELL = 2 };          /* tk_actor.asked */
static tk_actor *actors;              /* all of them, before main's first line */
OWN tk_actor *me;                     /* null: main's thread */
static int wide_waits;
static bool ended;
bool tk_signals_awaited;

struct waiting {                      /* on the stack of who waits */
  bool (*pred)(void);
  tk_bell *from;
  struct waiting *next;
  int done;
};

static void ask(tk_actor *a, int what) {
  __atomic_fetch_or(&a->asked, what, __ATOMIC_SEQ_CST);
  ring(&a->bell);
}
static void ring_all(void) {
  ring(&main_bell);
  for (tk_actor *a = actors; a; a = a->next) ring(&a->bell);
}

/* --- on the actor's thread --------------------------------------------------- */
static void answer_asks(void) {
  if (!me || !__atomic_load_n(&me->asks, __ATOMIC_RELAXED)) return;
  tk_ask *q = __atomic_exchange_n(&me->asks, 0, __ATOMIC_ACQUIRE), *next;
  for (; q; q = next) {               /* once `done` is set, `q` may be gone */
    tk_bell *from = q->from;
    next = q->next;
    q->run(q);
    __atomic_store_n(&q->done, 1, __ATOMIC_RELEASE);
    ring(from);
  }
}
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
/* Nothing left to do here, unless mail came meanwhile. */
static void rest(tk_actor *a) {
  pthread_mutex_lock(&a->lock);
  bool now = !a->mail && !a->idle && !waiting;
  if (now) a->idle = true;
  pthread_mutex_unlock(&a->lock);
  if (now && __atomic_sub_fetch(&busy, 1, __ATOMIC_SEQ_CST) == 0) ring(&main_bell);
}
static void *actor_main(void *arg) {
  tk_actor *a = me = arg;
  hear(&a->bell);
  for (;;) {
    if (a->drain()) continue;
    if (__atomic_load_n(&a->asked, __ATOMIC_SEQ_CST)) {
      bool tell = attend(a);
      test_waits(a);
      if (tell) tell_others(a);
    }
    if (turn()) continue;             /* the tasks its handlers started */
    rest(a);
    if (__atomic_load_n(&a->leaving, __ATOMIC_ACQUIRE)) return 0;
    react(INT32_MAX);
  }
}

/* --- from any thread ----------------------------------------------------------- */
static void tk_threads_init(void) {
  bell_new(&main_bell);
  hear(&main_bell);
}
void tk_actor_start(tk_actor *a, bool (*drain)(void), bool pure) {
  sigset_t all, had;
  (void)pure;                         /* its thread's stack serves it either way */
  a->drain = drain;
  a->idle = true;
  bell_new(&a->bell);
  a->next = actors;
  actors = a;
  /* A signal that is awaited must be blocked on every thread. */
  sigfillset(&all);
  if (tk_signals_awaited) pthread_sigmask(SIG_SETMASK, &all, &had);
  if (pthread_create(&a->thread, 0, actor_main, a) != 0)
    die(70, "tuck: an actor's thread could not be started");
  if (tk_signals_awaited) pthread_sigmask(SIG_SETMASK, &had, 0);
}
/* False: the message was not taken (`on_full: drop`). */
bool tk_send(tk_actor *a, tk_box *box, const void *msg, size_t size, int on_full, const char *label) {
  for (;;) {
    pthread_mutex_lock(&a->lock);
    bool taken = put(box, msg, size), first_one = taken && !a->mail;
    if (taken) {
      a->mail = true;
      if (a->idle) {
        a->idle = false;
        __atomic_add_fetch(&busy, 1, __ATOMIC_SEQ_CST);
      }
    } else if (on_full == TK_WAIT && a->drain) {
      if (!a->hungry) a->hungry = my_bell;
      else if (a->hungry != my_bell) a->hungry = &a->bell;   /* several: all */
    }
    pthread_mutex_unlock(&a->lock);
    if (taken) {
      if (first_one && a->drain) ring(&a->bell);
      return true;
    }
    if (on_full == TK_DROP) return false;
    if (on_full == TK_ASSERT) full(label, asserted);
    if (!a->drain) full(label, never_started);
    if (me == a && !running) full(label, to_itself);
    give_way(-1);
  }
}
/* No thread is changing its fields, or this one is. */
static bool at_hand(tk_actor *a) { return me == a || !a->drain || ended; }

void tk_ask_of(tk_actor *a, tk_ask *q) {
  if (at_hand(a)) { q->run(q); return; }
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
  if (me == a && !running) return 0;  /* it asks, so it is */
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
  for (;;) {
    if (turn()) continue;
    if (!others_busy()) break;
    react(INT32_MAX);
  }
  for (tk_actor *a = actors; a; a = a->next) {
    __atomic_store_n(&a->leaving, true, __ATOMIC_RELEASE);
    ring(&a->bell);
  }
  for (tk_actor *a = actors; a; a = a->next) pthread_join(a->thread, 0);
  ended = true;
}
