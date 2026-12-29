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
/* A full table that sweeps lazily closes what is finished first. */
bool tk_resource_room(tk_resources *t) {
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
void tk_hold(tk_resources *t, tk_ref h, const char *site, tk_closer close) {
  int32_t i = (int32_t)h.slot;
  if (i >= t->room) {
    int32_t want = t->cap > 0 ? t->cap : t->room ? t->room * 2 : 8;
    t->held = grown(t->held, (size_t)t->room * sizeof *t->held, (size_t)want * sizeof *t->held);
    t->room = want;
  }
  t->held[i] = (tk_held){.h = h, .close = close, .site = site, .prev = t->last};
  if (t->last) t->held[t->last - 1].next = i + 1;
  t->last = i + 1;
  t->count++;
}
/* Close one object. It is out of the lists first: a closing fn may itself
 * acquire and finish. */
static void let_go(tk_resources *t, int32_t i) {
  tk_held e = t->held[i];
  if (e.prev) t->held[e.prev - 1].next = e.next;
  if (e.next) t->held[e.next - 1].prev = e.prev; else t->last = e.prev;
  if (e.finished) t->finished--;
  t->held[i].finished = false;
  e.close(e.h);
  t->count--;
}
static void sweep(tk_resources *t) {
  int32_t left = t->batch > 0 ? t->batch : t->room;
  for (int32_t i = 0; i < t->room && left > 0; i++)
    if (t->held[i].finished) { let_go(t, i); left--; }
}
void tk_finish(tk_resources *t, tk_ref h, tk_cell *c) {
  int32_t i = (int32_t)h.slot;
  t->held[i].h.gen = ++c->gen;
  t->held[i].finished = true;
  t->finished++;
  if (t->policy == TK_STRICT) let_go(t, i);
  else if (t->policy == TK_LAZY && t->cap > 0 && (int64_t)t->finished * 4 >= (int64_t)t->cap * 3)
    sweep(t);
}
/* The program's end, or a kernel module's: say what is still open, then close
 * everything, last acquired first. */
void tk_resources_close(tk_resources *t) {
#if !defined TUCK_RELEASE && !defined TUCK_METAL
  if (t->count > t->finished) {
    int32_t i = t->last;
    tk_say("OPEN RESOURCES ["); tk_say(t->kind); tk_say("] ("); tk_say_int(t->count - t->finished); tk_say("):");
    tk_said();
    while (t->held[i - 1].prev) i = t->held[i - 1].prev;
    for (; i; i = t->held[i - 1].next) {
      if (t->held[i - 1].finished) continue;
      tk_say("  slot "); tk_say_int(i - 1); tk_say(" acquired at "); tk_say(t->held[i - 1].site);
      tk_said();
    }
  }
#endif
  while (t->last) let_go(t, t->last - 1);
#ifndef TUCK_METAL
  if (t->held) tk_free(t->held);
  t->held = 0; t->room = 0;
#endif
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
