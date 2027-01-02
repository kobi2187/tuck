/* Slabs, arenas, pools, resource tables: see tuck_store.h. The messages and
 * the exit codes are the other backends'. */
#define _POSIX_C_SOURCE 200809L
#include "tuck_store.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void *grown(void *p, size_t had, size_t want) {
  char *q = tk_alloc(want);
  if (had) memcpy(q, p, had);
  memset(q + had, 0, want - had);
  if (p) tk_free(p);
  return q;
}

/* --- slabs --------------------------------------------------------------- */
static void say_slab(const tk_slab *s) { tk_say("TUCK SLAB ["); tk_say(s->name); tk_say("]: "); }
void tk_slab_stale(const tk_slab *s, uint32_t slot) {
  say_slab(s); tk_say("stale reference to cell "); tk_say_int(slot);
  tk_stop_saying();
}
static bool grow(tk_slab *s, size_t z, bool flat) {
  if (s->fixed) return false;
  if (flat) {
    uint32_t cap = s->cap ? s->cap * 2 : 8;
    s->base = grown(s->base, (size_t)s->cap * z, (size_t)cap * z);
    s->cap = cap;
  } else {
    uint32_t shift = TK_CHUNK_SHIFT(z), n = s->cap >> shift;
    if (n >= TK_CHUNKS_MAX) {
      say_slab(s); tk_say("full ("); tk_say_int(s->len); tk_say(" cells)");
      tk_stop_saying();
    }
    if ((n & (n - 1)) == 0)      /* the list is full at each power of two */
      s->chunks = grown(s->chunks, n * sizeof(char *), (n ? n * 2 : 1) * sizeof(char *));
    s->chunks[n] = grown(0, 0, z << shift);
    s->cap += 1u << shift;
  }
  return true;
}
void *tk_slab_new(tk_slab *s, size_t z, bool flat, tk_ref *r) {
  tk_cell *c;
  uint32_t i;
  if (s->free) {
    i = (uint32_t)s->free - 1;
    c = tk_slab_at(s, i, z, flat);
    s->free = c->link;
  } else {
    if (s->len == s->cap && !grow(s, z, flat)) return 0;
    i = s->len++;
    c = tk_slab_at(s, i, z, flat);
  }
  c->gen++;
  c->link = TK_CELL_LIVE;
  s->live++;
  r->slot = i;
  r->gen = c->gen;
  return c;
}
void tk_slab_free(tk_slab *s, tk_ref r, tk_cell *c) {
  c->link = s->free;
  s->free = (int32_t)r.slot + 1;
  s->live--;
}
/* A cell keeps its tenancy, so what referred to it stays stale. */
void tk_slab_reset(tk_slab *s) { s->len = 0; s->free = 0; s->live = 0; }
void tk_slab_report(const tk_slab *s) {
  if (s->live <= 0) return;
  say_slab(s); tk_say_int(s->live); tk_say(" cell(s) never freed");
  tk_said();
}
/* Its storage, handed back at exit so that a tracked build reports only what
 * the program leaked. */
void tk_slab_release(tk_slab *s, size_t z) {
  uint32_t n = s->cap >> TK_CHUNK_SHIFT(z);
  if (s->chunks) {
    while (n-- > 0) tk_free(s->chunks[n]);
    tk_free(s->chunks);
  } else if (s->base && !s->fixed) tk_free(s->base);
  s->chunks = 0; s->base = s->fixed ? s->base : 0;
  s->cap = s->fixed ? s->cap : 0;
}

/* --- pools --------------------------------------------------------------- */
bool tk_pool_acquire(tk_pool *p, tk_ref *r) {
  for (int32_t i = 0; i < p->count; i++)
    if (p->state[i] == TK_CELL_FREE) {
      p->state[i] = TK_CELL_ABSENT;
      r->slot = (uint32_t)i;
      r->gen = ++p->gen[i];
      return true;
    }
  return false;
}
/* A handle's way of being wrong, for a pool and a resource table alike. */
static void check(const char *who, const char *kind, tk_ref h, int64_t n, bool held, uint32_t gen, const char *what) {
  int32_t i = (int32_t)h.slot;
  if (i >= 0 && i < n && held && gen == h.gen) return;
  tk_say(who);
  if (kind) { tk_say(" ["); tk_say(kind); tk_say("]"); }
  tk_say(": "); tk_say(what);
  if (i < 0 || i >= n) {
    tk_say(" of a handle that names no slot ("); tk_say_int(i); tk_say(")");
  } else if (!held) {
    tk_say(" of slot "); tk_say_int(i); tk_say(", which nobody holds");
  } else {
    tk_say(" of a stale handle for slot "); tk_say_int(i); tk_say(": tenancy "); tk_say_int(h.gen);
    tk_say(", slot is on "); tk_say_int(gen);
  }
  tk_stop_saying();
}
uint32_t tk_pool_cell(const tk_pool *p, tk_ref h, const char *what) {
  bool in = h.slot < (uint32_t)p->count;
  check("TUCK POOL", 0, h, p->count, in && p->state[h.slot] != TK_CELL_FREE,
        in ? p->gen[h.slot] : 0, what);
  return h.slot;
}
uint32_t tk_pool_fill(tk_pool *p, tk_ref h, const char *what) {
  p->state[tk_pool_cell(p, h, what)] = TK_CELL_PRESENT;
  return h.slot;
}

/* --- resources ------------------------------------------------------------ */
static void sweep(tk_resources *t);
static void leave_as(tk_resources *t, tk_ref h, uint32_t who, bool listed);
static void leave_erased(void *t, uint32_t slot, uint32_t gen, uint32_t who) {
  leave_as(t, (tk_ref){slot, gen}, who, false);
}
/* `who` holds row `h` from here on, once. The table is locked. */
static void row_connect(tk_resources *t, tk_ref h, uint32_t who) {
  tk_row *r = tk_row_at(t, (int32_t)h.slot);
  for (int32_t i = 0; i < r->n_holders; i++) if (r->holders[i] == who) return;
  if (r->n_holders == r->cap_holders) {
    int32_t more = r->cap_holders ? 2 * r->cap_holders : 4;
    r->holders = grown(r->holders, (size_t)r->n_holders * sizeof *r->holders,
                       (size_t)more * sizeof *r->holders);
    r->cap_holders = more;
  }
  r->holders[r->n_holders++] = who;
  tk_holder_add(who, leave_erased, t, h.slot, h.gen);
}
/* `who` no longer holds row `h`; false if it did not. The table is locked. */
static bool row_disconnect(tk_resources *t, tk_ref h, uint32_t who) {
  tk_row *r = tk_row_at(t, (int32_t)h.slot);
  for (int32_t i = 0; i < r->n_holders; i++)
    if (r->holders[i] == who) { r->holders[i] = r->holders[--r->n_holders]; return true; }
  return false;
}
static void lock_table(tk_resources *t) {
#ifndef TK_ONE_THREAD
  while (__atomic_exchange_n(&t->lock, 1, __ATOMIC_SEQ_CST)) {
#if defined __x86_64__ || defined __i386__
    __asm__ __volatile__("pause");
#endif
  }
#else
  (void)t;
#endif
}
static void unlock_table(tk_resources *t) {
#ifndef TK_ONE_THREAD
  __atomic_store_n(&t->lock, 0, __ATOMIC_SEQ_CST);
#else
  (void)t;
#endif
}
/* A full table that sweeps lazily closes what is finished first. */
static bool has_room(tk_resources *t) {
  if (t->cap > 0 && t->count >= t->cap && t->policy == TK_LAZY) sweep(t);
  if (t->cap == 0 || t->count < t->cap) return true;
  if (t->full_is_error) {
    tk_say("TUCK RESOURCE ["); tk_say(t->kind);
    tk_say("]: table is full (cap "); tk_say_int(t->cap);
    tk_say(") and the kind declares `on_full: error`");
    tk_stop_saying();
  }
  return false;
}
void tk_resource_finished(const tk_resources *t, tk_ref h) {
  tk_say("TUCK RESOURCE ["); tk_say(t->kind);
  tk_say("]: this handle is already finished (slot "); tk_say_int(h.slot); tk_say(")");
  tk_stop_saying();
}
/* A row to fill: a freed one first, else one more. The table is locked. */
static int32_t take_row(tk_resources *t) {
  int32_t i = t->len;
  if (t->free) {
    i = t->free - 1;
    t->free = tk_row_at(t, i)->next;
    return i;
  }
  if (!t->fixed) {
    int k = tk_chunk_of((uint32_t)i);
    if (i == 8 * ((1 << k) - 1)) t->chunks[k] = grown(0, 0, ((size_t)8 << k) * t->z);
  }
#ifdef TK_ONE_THREAD
  t->len = i + 1;
#else
  __atomic_store_n(&t->len, i + 1, __ATOMIC_SEQ_CST);
#endif
  return i;
}
void *tk_acquire(tk_resources *t, const char *site, tk_closer close, tk_ref *h) {
  int32_t i;
  tk_row *r;
  lock_table(t);
  if (!has_room(t)) { unlock_table(t); return 0; }
  i = take_row(t);
  r = tk_row_at(t, i);
  *r = (tk_row){.gen = r->gen + 1, .prev = t->last, .state = TK_ROW_OPEN, .close = close, .site = site};
  if (t->last) tk_row_at(t, t->last - 1)->next = i + 1;
  t->last = i + 1;
  t->count++;
  *h = (tk_ref){(uint32_t)i, r->gen};
  row_connect(t, *h, tk_holder_cur);   /* whoever acquires it holds it */
  unlock_table(t);
  return r;
}
/* Close one object, then give up its row. Called with the table locked, and
 * returns with it locked; the closing fn runs with the lock let go. The row is
 * out of the open list first, so nobody else closes it meanwhile. */
static void let_go(tk_resources *t, int32_t i) {
  tk_row *r = tk_row_at(t, i);
  if (r->prev) tk_row_at(t, r->prev - 1)->next = r->next;
  if (r->next) tk_row_at(t, r->next - 1)->prev = r->prev; else t->last = r->prev;
  if (r->state == TK_ROW_FINISHED) t->finished--;
  r->state = TK_ROW_OPEN;              /* for the closing fn, whose handle this is */
  unlock_table(t);
  r->close((tk_ref){(uint32_t)i, r->gen});
  if (t->drop) t->drop(r);
  lock_table(t);
  if (r->holders) tk_free(r->holders);
  r->holders = 0;
  r->n_holders = r->cap_holders = 0;
  r->state = TK_ROW_FREE;
  r->next = t->free;
  t->free = i + 1;
  t->count--;
}
static void sweep(tk_resources *t) {
  int32_t left = t->batch > 0 ? t->batch : t->len;
  for (int32_t i = 0; i < t->len && left > 0; i++)
    if (tk_row_at(t, i)->state == TK_ROW_FINISHED) { let_go(t, i); left--; }
}
/* The last connection is gone: every copy of `h` is dead from here on,
 * whatever the policy says about when the object is closed. Locked. */
static void close_row(tk_resources *t, tk_ref h) {
  int32_t i = (int32_t)h.slot;
  tk_row_at(t, i)->gen++;
  tk_row_at(t, i)->state = TK_ROW_FINISHED;
  t->finished++;
  if (t->policy == TK_STRICT) let_go(t, i);
  else if (t->policy == TK_LAZY && t->cap > 0 && (int64_t)t->finished * 4 >= (int64_t)t->cap * 3)
    sweep(t);
}
/* `who`'s connection to `h` ends; the last one out closes it. One that is not
 * connected (finished already, or never used it) changes nothing. */
static void leave_as(tk_resources *t, tk_ref h, uint32_t who, bool listed) {
  tk_row *r;
  lock_table(t);
  if (!tk_resource_open(t, h) || !row_disconnect(t, h, who)) { unlock_table(t); return; }
  if (listed) tk_holder_drop(who, t, h.slot, h.gen);
  r = tk_row_at(t, (int32_t)h.slot);
  if (r->n_holders == 0 && r->pending == 0) close_row(t, h);
  unlock_table(t);
}
/* `finish h, kind`: the running holder's connection ends. */
void tk_finish(tk_resources *t, tk_ref h) { leave_as(t, h, tk_holder_cur, true); }
void tk_resource_pass(tk_resources *t, tk_ref h, bool last) {
  lock_table(t);
  if (tk_resource_open(t, h)) {
    tk_row_at(t, (int32_t)h.slot)->pending++;
    if (last && row_disconnect(t, h, tk_holder_cur)) tk_holder_drop(tk_holder_cur, t, h.slot, h.gen);
  }
  unlock_table(t);
}
void tk_resource_claim(tk_resources *t, tk_ref h) {
  lock_table(t);
  if (tk_resource_open(t, h)) {
    tk_row *r = tk_row_at(t, (int32_t)h.slot);
    if (r->pending > 0) r->pending--;
    row_connect(t, h, tk_holder_cur);
  }
  unlock_table(t);
}
/* The program's end, or a kernel module's: say what is still open, then close
 * everything, last acquired first. */
void tk_resources_close(tk_resources *t) {
  lock_table(t);
#if !defined TUCK_RELEASE && !defined TUCK_METAL
  if (t->count > t->finished) {
    int32_t i = t->last;
    tk_say("OPEN RESOURCES ["); tk_say(t->kind); tk_say("] ("); tk_say_int(t->count - t->finished); tk_say("):");
    tk_said();
    while (tk_row_at(t, i - 1)->prev) i = tk_row_at(t, i - 1)->prev;
    for (; i; i = tk_row_at(t, i - 1)->next) {
      if (tk_row_at(t, i - 1)->state != TK_ROW_OPEN) continue;
      tk_say("  slot "); tk_say_int(i - 1); tk_say(" acquired at "); tk_say(tk_row_at(t, i - 1)->site);
      tk_said();
    }
  }
#endif
  while (t->last) let_go(t, t->last - 1);
  if (!t->fixed) {
    for (int k = 0; k < TK_CHUNKS; k++) {
      if (t->chunks[k]) tk_free(t->chunks[k]);
      t->chunks[k] = 0;
    }
    t->len = 0; t->free = 0;
  }
  unlock_table(t);
}

/* --- memo ---------------------------------------------------------------- */
/* A row is {used, the key, the result}; rows are probed in turn. The table is
 * the program's until it exits, so it is not counted as a leak. */
static uint64_t *row(const tk_memo *m, const uint64_t *key, int n) {
  uint64_t h = 1469598103934665603u, *r;
  int64_t i;
  for (int k = 0; k < n; k++) h = tk_mix(h ^ key[k]);
  for (i = (int64_t)(h & (uint64_t)(m->cap - 1));; i = (i + 1) & (m->cap - 1)) {
    r = m->rows + i * (n + 2);
    if (!r[0] || memcmp(r + 1, key, (size_t)n * sizeof *key) == 0) return r;
  }
}
void *tk_memo_find(const tk_memo *m, const uint64_t *key, int n) {
  uint64_t *r = m->cap ? row(m, key, n) : 0;
  return r && r[0] ? r + n + 1 : 0;
}
void *tk_memo_add(tk_memo *m, const uint64_t *key, int n) {
  uint64_t *r;
  if (m->len * 2 >= m->cap) {
    tk_memo old = *m;
    m->cap = old.cap ? old.cap * 2 : 64;
    m->rows = calloc((size_t)m->cap * (size_t)(n + 2), sizeof *m->rows);
    if (!m->rows) abort();
    for (int64_t i = 0; i < old.cap; i++) {
      uint64_t *from = old.rows + i * (n + 2);
      if (from[0]) memcpy(row(m, from + 1, n), from, (size_t)(n + 2) * sizeof *from);
    }
    free(old.rows);
  }
  r = row(m, key, n);
  if (!r[0]) m->len++;
  r[0] = 1;
  memcpy(r + 1, key, (size_t)n * sizeof *key);
  return r + n + 1;
}

/* --- the system layer ----------------------------------------------------- */
int64_t tk_shares[64];
volatile uint8_t tk_parts[64];
void tk_fence(void) {
#if defined(__GNUC__) && !defined(__TINYC__)
  __sync_synchronize();
#endif
}
