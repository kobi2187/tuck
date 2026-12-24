/* Slabs, arenas, pools, resource tables: see tuck_store.h. The messages and
 * the exit codes are the other backends'. */
#define _POSIX_C_SOURCE 200809L
#include "tuck_store.h"
#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

static TK_COLD void stop(void) {
  fputc('\n', stderr);
  fflush(stderr);
  exit(1);
}
static void *grown(void *p, size_t had, size_t want) {
  char *q = tk_alloc(want);
  if (had) memcpy(q, p, had);
  memset(q + had, 0, want - had);
  if (p) tk_free(p);
  return q;
}

/* --- slabs --------------------------------------------------------------- */
void tk_slab_stale(const tk_slab *s, uint32_t slot) {
  fflush(stdout);
  fprintf(stderr, "TUCK SLAB [%s]: stale reference to cell %" PRIu32, s->name, slot);
  stop();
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
      fflush(stdout);
      fprintf(stderr, "TUCK SLAB [%s]: full (%" PRIu32 " cells)", s->name, s->len);
      stop();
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
  fflush(stdout);
  fprintf(stderr, "TUCK SLAB [%s]: %" PRId64 " cell(s) never freed\n", s->name, s->live);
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
static void check(const char *who, tk_ref h, int64_t n, bool held, uint32_t gen, const char *what) {
  int32_t i = (int32_t)h.slot;
  if (i >= 0 && i < n && held && gen == h.gen) return;
  fflush(stdout);
  if (i < 0 || i >= n)
    fprintf(stderr, "%s: %s of a handle that names no slot (%" PRId32 ")", who, what, i);
  else if (!held)
    fprintf(stderr, "%s: %s of slot %" PRId32 ", which nobody holds", who, what, i);
  else
    fprintf(stderr, "%s: %s of a stale handle for slot %" PRId32 ": tenancy %" PRIu32
            ", slot is on %" PRIu32, who, what, i, h.gen, gen);
  stop();
}
uint32_t tk_pool_cell(const tk_pool *p, tk_ref h, const char *what) {
  bool in = h.slot < (uint32_t)p->count;
  check("TUCK POOL", h, p->count, in && p->state[h.slot] != TK_CELL_FREE,
        in ? p->gen[h.slot] : 0, what);
  return h.slot;
}
uint32_t tk_pool_fill(tk_pool *p, tk_ref h, const char *what) {
  p->state[tk_pool_cell(p, h, what)] = TK_CELL_PRESENT;
  return h.slot;
}

/* --- resources ------------------------------------------------------------ */
void tk_res_flush(int64_t ref) { (void)fsync((int)ref); }
void tk_res_shutdown(int64_t ref) { (void)shutdown((int)ref, SHUT_RDWR); }

static void room(tk_resources *t, int32_t want) {
  if (t->room >= want) return;
  t->held = grown(t->held, (size_t)t->room * sizeof *t->held, (size_t)want * sizeof *t->held);
  t->order = grown(t->order, (size_t)t->room * sizeof *t->order, (size_t)want * sizeof *t->order);
  t->room = want;
}
bool tk_acquire(tk_resources *t, int64_t ref, const char *site, tk_ref *r) {
  int32_t i = 0;
  if (t->cap > 0) { room(t, t->cap); t->len = t->cap; }
  while (i < t->len && t->held[i].live) i++;
  if (i == t->len) {
    if (t->cap > 0) {
      if (!t->full_is_error) return false;
      fflush(stdout);
      fprintf(stderr, "TUCK RESOURCE [%s]: table is full and the kind declares `on_full: error`", t->kind);
      stop();
    }
    if (t->len == t->room) room(t, t->room ? t->room * 2 : 8);
    t->len++;
  }
  t->held[i].ref = ref;
  t->held[i].site = site;
  t->held[i].gen++;
  t->held[i].live = true;
  t->held[i].finished = false;
  t->order[t->orders++] = i;
  r->slot = (uint32_t)i;
  r->gen = t->held[i].gen;
  return true;
}
static void reclaim(tk_resources *t, int32_t i) {
  int32_t k = 0;
  t->held[i].live = false;
  t->finished--;
  while (t->order[k] != i) k++;
  memmove(t->order + k, t->order + k + 1, (size_t)(t->orders - k - 1) * sizeof *t->order);
  t->orders--;
}
static void sweep(tk_resources *t) {
  int32_t left = t->batch > 0 ? t->batch : t->len;
  for (int32_t i = 0; i < t->len && left > 0; i++)
    if (t->held[i].live && t->held[i].finished) { reclaim(t, i); left--; }
}
/* The mark: `on_finish` runs and the handle dies here, whatever the policy
 * says about when the entry is reclaimed. */
void tk_finish(tk_resources *t, tk_ref h) {
  char who[96];
  bool in = h.slot < (uint32_t)t->len;
  tk_held *e;
  snprintf(who, sizeof who, "TUCK RESOURCE [%s]", t->kind);
  check(who, h, t->len, in && t->held[h.slot].live, in ? t->held[h.slot].gen : 0, "finish");
  e = &t->held[h.slot];
  if (t->on_finish) t->on_finish(e->ref);
  e->finished = true;
  e->gen++;
  t->finished++;
  if (t->policy == TK_STRICT) reclaim(t, (int32_t)h.slot);
  else if (t->policy == TK_LAZY && t->cap > 0 && (int64_t)t->finished * 4 >= (int64_t)t->cap * 3)
    sweep(t);
}
/* At exit: say what is still open, then close it, last acquired first. */
void tk_resources_close(tk_resources *t) {
  int32_t k, open = 0;
  for (k = 0; k < t->orders; k++) open += !t->held[t->order[k]].finished;
#ifndef TUCK_RELEASE
  if (open) {
    fflush(stdout);
    fprintf(stderr, "OPEN RESOURCES [%s] (%" PRId32 "):\n", t->kind, open);
    for (k = 0; k < t->orders; k++)
      if (!t->held[t->order[k]].finished)
        fprintf(stderr, "  slot %" PRId32 " acquired at %s\n", t->order[k], t->held[t->order[k]].site);
  }
#endif
  for (k = t->orders; k-- > 0;)
    if (!t->held[t->order[k]].finished && t->on_finish) t->on_finish(t->held[t->order[k]].ref);
  t->orders = t->len = 0;
  if (t->room) { tk_free(t->held); tk_free(t->order); }
  t->held = 0; t->order = 0; t->room = 0;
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
