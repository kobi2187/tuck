/* What a C file named by `extern [impl: c "./shim/x"]` includes.
 *
 * It defines `tuck_<name>` for each fn of the block, taking and returning what
 * Tuck does: ints, floats, bool, `tk_str`, `tk_seq`. A `str` or a `Seq` it is
 * given is the caller's, to read; one it returns is the caller's to free, so
 * it is a copy (tk_str_copy, tuck_bytes). Pointers stay in the file, in a
 * table, and Tuck holds the index. `#pragma comment(lib, "z")` names a library
 * to link. */
#ifndef TUCK_SHIM_H
#define TUCK_SHIM_H
#include "tuck_rt.h"
#include <stdlib.h>
#include <string.h>

/* `s` with the NUL C wants; free() it. */
static inline char *tuck_cstr(tk_str s) {
  char *p = malloc((size_t)s.len + 1);
  if (!p) abort();
  if (s.len) memcpy(p, s.p, (size_t)s.len);
  p[s.len] = 0;
  return p;
}
static inline tk_seq tuck_bytes(const void *p, int64_t n) { return tk_seq_of(p, n > 0 ? n : 0, 1); }
static const tk_seq tuck_none = {0, 0, 0};

/* A program has more than one thread with `--actors:thread` only. */
#ifdef TUCK_THREADS
#include <pthread.h>
static pthread_mutex_t tuck_tables = PTHREAD_MUTEX_INITIALIZER;
static inline void tuck_tables_lock(void) { pthread_mutex_lock(&tuck_tables); }
static inline void tuck_tables_unlock(void) { pthread_mutex_unlock(&tuck_tables); }
#else
static inline void tuck_tables_lock(void) {}
static inline void tuck_tables_unlock(void) {}
#endif

/* A table of `T`s: `NAME_add(v)` answers the handle, `NAME_at(h)` the entry,
 * or NULL for a handle that was never given. Any thread may ask: the table is
 * locked while it is looked at, and an entry stays where it was made, so what
 * `NAME_at` answers outlives the growing. An entry is changed through it too,
 * `*NAME_at(h) = 0`, never by way of the table. One entry is one thread's at a time,
 * as the thing behind it is. */
#define TUCK_TABLE(T, NAME)                                                    \
  static T **NAME;                                                             \
  static int64_t NAME##_len, NAME##_cap;                                       \
  static int64_t NAME##_add(T v) {                                             \
    T *entry = malloc(sizeof(T));                                              \
    if (!entry) abort();                                                       \
    *entry = v;                                                                \
    tuck_tables_lock();                                                        \
    if (NAME##_len == NAME##_cap) {                                            \
      NAME##_cap = NAME##_cap ? NAME##_cap * 2 : 8;                            \
      NAME = realloc(NAME, (size_t)NAME##_cap * sizeof(T *));                  \
      if (!NAME) abort();                                                      \
    }                                                                          \
    int64_t h = NAME##_len++;                                                  \
    NAME[h] = entry;                                                           \
    tuck_tables_unlock();                                                      \
    return h;                                                                  \
  }                                                                            \
  static T *NAME##_at(int64_t h) {                                             \
    tuck_tables_lock();                                                        \
    T *entry = h >= 0 && h < NAME##_len ? NAME[h] : 0;                         \
    tuck_tables_unlock();                                                      \
    return entry;                                                              \
  }

#endif
