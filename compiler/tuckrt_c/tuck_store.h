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
/* When the closing fn runs: at `finish`, at a sweep, at the program's end. The
 * objects are a slab's cells, and a handle is a reference to one
 * (compiler/resource_cells.nim); the table says who is open, in what order,
 * acquired where, and which fn closes each. */
enum { TK_STRICT, TK_LAZY, TK_AT_EXIT };
typedef void (*tk_closer)(tk_ref h);   /* closes the object, frees its cell */
typedef struct {
  tk_ref h;              /* reaches the object: the handle, until `finish` */
  tk_closer close;
  const char *site;      /* where it was acquired */
  int32_t prev, next;    /* acquired before and after it, plus one */
  bool finished;         /* and not closed yet */
} tk_held;
typedef struct {
  const char *kind;
  int32_t cap;           /* 0: it grows */
  uint8_t policy;
  bool full_is_error;
  int32_t batch;         /* a sweep's; 0: all it finds */
  tk_held *held;         /* one per cell */
  int32_t room, last, count, finished;
} tk_resources;
bool tk_resource_room(const tk_resources *t);
void tk_hold(tk_resources *t, tk_ref h, const char *site, tk_closer close);
/* Every copy of `h` is stale from here on. */
void tk_finish(tk_resources *t, tk_ref h, tk_cell *c);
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
