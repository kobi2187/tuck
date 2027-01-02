/* What a program declares and refers into: slabs, arenas, pools, resource
 * tables, the system layer's shares. Included by the programs that use one.
 *
 * Every reference into any of them is a `tk_ref`: WHICH cell, and WHICH
 * TENANCY of it, so that one kept past its cell's life is caught, not
 * followed. The storage is type-erased, as a Seq is: the program passes the
 * size of its cell and casts what comes back. */
#ifndef TUCK_STORE_H
#define TUCK_STORE_H
#include "tuck_rt.h"

typedef struct { uint32_t slot, gen; } tk_ref;

/* --- slabs --------------------------------------------------------------- */
/* What each cell starts with; its value follows. `link` is TK_CELL_LIVE while
 * it holds one, else the next free cell's number + 1 (0: the last). */
typedef struct { uint32_t gen; int32_t link; } tk_cell;
enum { TK_CELL_LIVE = -1 };

/* A chunked slab's cells never move: they come in chunks, the number of cells
 * in one a power of two. A chunk is up to 64 KB, on a board 256 bytes. A flat
 * slab is a single block, the program's own array when its count is fixed. */
#ifdef TUCK_METAL
#define TK_CHUNK_SHIFT(z) ((z) > 128 ? 0 : (z) > 64 ? 1 : (z) > 32 ? 2 : (z) > 16 ? 3 : 4)
enum { TK_CHUNKS_MAX = 512 };
#else
#define TK_CHUNK_SHIFT(z) ((z) > 32768 ? 0 : (z) > 16384 ? 1 : (z) > 8192 ? 2 \
  : (z) > 4096 ? 3 : (z) > 2048 ? 4 : (z) > 1024 ? 5 : (z) > 512 ? 6          \
  : (z) > 256 ? 7 : (z) > 128 ? 8 : (z) > 64 ? 9 : (z) > 32 ? 10              \
  : (z) > 16 ? 11 : 12)
enum { TK_CHUNKS_MAX = 65536 };
#endif

typedef struct {
  const char *name;
  char *base;            /* flat */
  char **chunks;         /* chunked */
  uint32_t len, cap;     /* cells ever used, and the room there is */
  int32_t free;          /* the first free cell's number + 1 */
  bool fixed;
  int64_t live;
} tk_slab;

TK_COLD void tk_slab_stale(const tk_slab *s, uint32_t slot);
/* A free cell, now live, and the reference to it; NULL when a fixed slab has
 * none. `z`: the size of a cell. */
void *tk_slab_new(tk_slab *s, size_t z, bool flat, tk_ref *r);
void tk_slab_free(tk_slab *s, tk_ref r, tk_cell *c);
void tk_slab_reset(tk_slab *s);
void tk_slab_report(const tk_slab *s);
void tk_slab_release(tk_slab *s, size_t z);

static inline tk_cell *tk_slab_at(const tk_slab *s, uint32_t i, size_t z, bool flat) {
  return (tk_cell *)(flat ? s->base + (size_t)i * z
                          : s->chunks[i >> TK_CHUNK_SHIFT(z)] +
                                (size_t)(i & ((1u << TK_CHUNK_SHIFT(z)) - 1)) * z);
}
static inline bool tk_slab_live(const tk_slab *s, tk_ref r, size_t z, bool flat) {
  tk_cell *c;
  if (r.slot >= s->len) return false;
  c = tk_slab_at(s, r.slot, z, flat);
  return c->link == TK_CELL_LIVE && c->gen == r.gen;
}
/* The cell `r` names, if it still holds what `r` was made for. */
static inline void *tk_slab_cell(const tk_slab *s, tk_ref r, size_t z, bool flat) {
  if (!TK_LIKELY(tk_slab_live(s, r, z, flat))) tk_slab_stale(s, r.slot);
  return tk_slab_at(s, r.slot, z, flat);
}

/* An arena's `[size: N]`: the bytes its slabs may hold between resets. */
typedef struct { int64_t size, used; } tk_budget;
static inline bool tk_charge(tk_budget *b, int64_t cost) {
  if (b->used + cost > b->size) return false;
  b->used += cost;
  return true;
}

/* --- pools --------------------------------------------------------------- */
/* A held cell is ABSENT until something writes it. */
enum { TK_CELL_FREE, TK_CELL_ABSENT, TK_CELL_PRESENT };
typedef struct { int32_t count; uint32_t *gen; uint8_t *state; } tk_pool;
bool tk_pool_acquire(tk_pool *p, tk_ref *r);
uint32_t tk_pool_cell(const tk_pool *p, tk_ref h, const char *what);
/* The same for a cell that holds a value from here on. */
uint32_t tk_pool_fill(tk_pool *p, tk_ref h, const char *what);

/* --- resources (spec 7.4) ------------------------------------------------- */
/* A kind's table holds its objects, a row each: the program's own struct, of a
 * tk_row and the object. A handle is a plain value, the row's number and which
 * tenancy of the row it was handed out for, so one kept past its object's life
 * is caught, not followed.
 *
 * ONE TABLE FOR THE WHOLE PROGRAM (ruled 2026-12-30): main, actors and library
 * code acquire into it and finish from it, each on its own thread. What changes
 * the table is done under its lock, and only that: a closing fn runs with the
 * lock let go, since it may wait, and may itself acquire and finish. Reading an
 * object through a handle takes no lock: the handle has one owner, and a row
 * never moves. */
enum { TK_CHUNKS = 28 };   /* a growing table's: 8 << 27 rows in the last */
/* TinyCC builds only programs with one thread (c_build.cBuildCommand), and a
 * board has one: neither needs the table's lock, nor an atomic `len`. */
#if defined __TINYC__ || defined TUCK_METAL
#define TK_ONE_THREAD 1
#define TK_LEN(t) ((t)->len)
#else
#define TK_LEN(t) __atomic_load_n(&(t)->len, __ATOMIC_SEQ_CST)
#endif
enum { TK_STRICT, TK_LAZY, TK_AT_EXIT };        /* when the closing fn runs */
enum { TK_ROW_FREE, TK_ROW_OPEN, TK_ROW_FINISHED };   /* finished: not closed yet */
typedef void (*tk_closer)(tk_ref h);   /* closes the object in row `h` */
typedef struct {
  uint32_t gen;          /* moves on at `finish` and at each new tenancy */
  int32_t prev, next;    /* acquired before and after it, plus one; a free row's
                          * `next` is the next free one */
  uint8_t state;
  tk_closer close;
  const char *site;      /* where it was acquired */
  uint32_t *holders;     /* who is connected to it (tuck_rt.h's holders) */
  int32_t n_holders, cap_holders;
  int32_t pending;       /* handles passed on and not yet received */
} tk_row;
typedef struct {
  const char *kind;
  int32_t cap;           /* 0: it grows */
  uint8_t policy;
  bool full_is_error;
  int32_t batch;         /* a sweep's; 0: all it finds */
  size_t z;              /* the size of a row */
  void (*drop)(void *row);   /* frees what the object owns; 0: it owns nothing */
  char *fixed;           /* a capped kind's rows, the program's own array */
  char *chunks[TK_CHUNKS];   /* another's: chunk k holds 8 << k rows, and a row
                              * never moves */
  int32_t lock;          /* ATOMIC: 1 while a thread changes the table */
  int32_t len;           /* ATOMIC: rows used so far */
  int32_t free, last, count, finished;
} tk_resources;
/* A row to put the object in, and its handle; NULL when the table is full. */
void *tk_acquire(tk_resources *t, const char *site, tk_closer close, tk_ref *h);
/* `h` is given to a task or an actor: the row stays open until it is received,
 * and given at the giver's last use (`last`), the giver's connection goes. */
void tk_resource_pass(tk_resources *t, tk_ref h, bool last);
/* A task or an actor receives `h`: the running holder is connected to it. */
void tk_resource_claim(tk_resources *t, tk_ref h);
static inline int tk_chunk_of(uint32_t i) {   /* which chunk row `i` is in */
#if defined(__GNUC__) && !defined(__TINYC__)
  return 31 - __builtin_clz((i >> 3) + 1);
#else
  int k = 0;
  for (uint32_t j = (i >> 3) + 1; j > 1; j >>= 1) k++;
  return k;
#endif
}
static inline tk_row *tk_row_at(const tk_resources *t, int32_t i) {
  int k;
  if (t->fixed) return (tk_row *)(t->fixed + (size_t)i * t->z);
  k = tk_chunk_of((uint32_t)i);
  return (tk_row *)(t->chunks[k] + (size_t)(i - 8 * ((1 << k) - 1)) * t->z);
}
/* Is the object `h` was handed out for still there to be used? */
static inline bool tk_resource_open(const tk_resources *t, tk_ref h) {
  tk_row *r;
  if (h.slot >= (uint32_t)TK_LEN(t)) return false;
  r = tk_row_at(t, (int32_t)h.slot);
  return r->state != TK_ROW_FREE && r->gen == h.gen;
}
void tk_resource_finished(const tk_resources *t, tk_ref h);   /* says so, and stops */
/* The row `h` names, if its object has not been finished. */
static inline void *tk_resource_row(const tk_resources *t, tk_ref h) {
  if (!TK_LIKELY(tk_resource_open(t, h))) tk_resource_finished(t, h);
  return tk_row_at(t, (int32_t)h.slot);
}
/* Every copy of `h` is dead from here on. One finished already is left alone. */
void tk_finish(tk_resources *t, tk_ref h);
void tk_resources_close(tk_resources *t);

/* --- `fn memo` with no size: every result so far, by its arguments --------- */
typedef struct { uint64_t *rows; int64_t len, cap; } tk_memo;
void *tk_memo_find(const tk_memo *m, const uint64_t *key, int n);   /* NULL: not there */
void *tk_memo_add(tk_memo *m, const uint64_t *key, int n);          /* where its result goes */

/* --- the system layer ----------------------------------------------------- */
extern int64_t tk_shares[64];
extern volatile uint8_t tk_parts[64];
void tk_fence(void);

#endif
