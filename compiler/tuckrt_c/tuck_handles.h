/* A table of pointers a C shim keeps, Tuck holding the handles: what a C file
 * named by `extern [c, lib: "shim/x.c"]` includes, on every backend (each
 * compiles such a file with this folder on its include path).
 *
 * A library's pointers stay on the C side; Tuck holds their index, an integer
 * >= 0, and -1 means none. An entry stays where it was made and is NULL once
 * taken, so a handle never names another thing. Tasks and actors may run on
 * other threads (#222), so every table is locked while it is looked at; an
 * entry is one thread's at a time, as the thing behind it is.
 *
 *   static tuck_handles conns = TUCK_HANDLES;
 *   int64_t h = tuck_handle_add(&conns, p);
 *   void *p = tuck_handle_at(&conns, h);      // NULL: no such handle
 *   void *p = tuck_handle_take(&conns, h);    // and the handle is dead
 */
#ifndef TUCK_HANDLES_H
#define TUCK_HANDLES_H
#include <stdint.h>
#include <stdlib.h>

#if defined(__has_include)
#if __has_include(<pthread.h>)
#define TUCK_HANDLES_LOCKED 1
#endif
#endif

#ifdef TUCK_HANDLES_LOCKED
#include <pthread.h>
typedef struct { void **at; int64_t len, cap; pthread_mutex_t lock; } tuck_handles;
#define TUCK_HANDLES {0, 0, 0, PTHREAD_MUTEX_INITIALIZER}
#define TUCK_HANDLES_LOCK(t) pthread_mutex_lock(&(t)->lock)
#define TUCK_HANDLES_UNLOCK(t) pthread_mutex_unlock(&(t)->lock)
#else /* a board: one thread */
typedef struct { void **at; int64_t len, cap; } tuck_handles;
#define TUCK_HANDLES {0, 0, 0}
#define TUCK_HANDLES_LOCK(t) ((void)0)
#define TUCK_HANDLES_UNLOCK(t) ((void)0)
#endif

/* `p`'s new handle. */
static inline int64_t tuck_handle_add(tuck_handles *t, void *p) {
  int64_t h;
  TUCK_HANDLES_LOCK(t);
  if (t->len == t->cap) {
    t->cap = t->cap ? t->cap * 2 : 8;
    t->at = (void **)realloc(t->at, (size_t)t->cap * sizeof *t->at);
    if (!t->at) abort();
  }
  h = t->len++;
  t->at[h] = p;
  TUCK_HANDLES_UNLOCK(t);
  return h;
}

/* What `h` names, or NULL. */
static inline void *tuck_handle_at(tuck_handles *t, int64_t h) {
  void *p;
  TUCK_HANDLES_LOCK(t);
  p = h >= 0 && h < t->len ? t->at[h] : NULL;
  TUCK_HANDLES_UNLOCK(t);
  return p;
}

/* What `h` names, or NULL; `h` names nothing afterwards. */
static inline void *tuck_handle_take(tuck_handles *t, int64_t h) {
  void *p = NULL;
  TUCK_HANDLES_LOCK(t);
  if (h >= 0 && h < t->len) {
    p = t->at[h];
    t->at[h] = NULL;
  }
  TUCK_HANDLES_UNLOCK(t);
  return p;
}
#endif
