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

/* A table of `T`s: `NAME_add(v)` answers the handle, `NAME_at(h)` the entry,
 * or NULL for a handle that was never given. */
#define TUCK_TABLE(T, NAME)                                                    \
  static T *NAME;                                                              \
  static int64_t NAME##_len, NAME##_cap;                                       \
  static int64_t NAME##_add(T v) {                                             \
    if (NAME##_len == NAME##_cap) {                                            \
      NAME##_cap = NAME##_cap ? NAME##_cap * 2 : 8;                            \
      NAME = realloc(NAME, (size_t)NAME##_cap * sizeof(T));                    \
      if (!NAME) abort();                                                      \
    }                                                                          \
    NAME[NAME##_len] = v;                                                      \
    return NAME##_len++;                                                       \
  }                                                                            \
  static T *NAME##_at(int64_t h) { return h >= 0 && h < NAME##_len ? &NAME[h] : 0; }

#endif
