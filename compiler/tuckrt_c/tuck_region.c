/* compiler/tuckrt_c/tuck_region.c — the pages a guarded buffer lives in.
 *
 * One file for every backend: the Nim runtime compiles it, the Odin and D
 * runtimes link it from their C archive, the C backend links it when used.
 * It is the only code that maps a guarded buffer (compiler/extern_bufs.nim).
 *
 * A region is the n bytes a C fn reads or writes, placed so that they END at
 * an unmapped page, with another unmapped page before them:
 *
 *     | guard | slack ... bytes | guard |
 *
 * So C's first byte past its room faults, as does a step back past the page
 * the bytes start in; the slack between that page's start and the bytes is
 * the region's own and holds nothing of Tuck's. What C only reads is a copy,
 * and its pages are read-only before the call, so a write to it faults too.
 *
 * After the call a region is not unmapped at once: its pages lose all access
 * and wait among the last QUARANTINE ones, so a pointer C kept faults when
 * it is used, rather than reaching pages the kernel has handed out again.
 * The oldest is unmapped when a new one arrives. Each thread keeps its own.
 *
 * No length crosses back without a check: tk_region_fits says whether the
 * length C reported fits the room it was given.
 */
#define _DEFAULT_SOURCE
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>
#ifdef __ANDROID__
#include <android/log.h>
#endif

typedef struct {
  uint8_t *base;   /* the mapping, guard pages included */
  uint8_t *start;  /* the bytes: size of them, ending at the last guard */
  int64_t size;
  int64_t mapped;
} tk_region;

enum { QUARANTINE = 16 };
#if defined(__TINYC__) && !defined(TUCK_THREADS)
#define TK_OWN static            /* tcc has no thread-local storage, and */
#else                            /* builds only programs with one thread */
#define TK_OWN static _Thread_local
#endif
TK_OWN tk_region held[QUARANTINE];
TK_OWN int next_held;

/* The one message: this file is linked into every backend's runtime, so it
   says it itself, to Android's log where stderr is dropped. */
static void no_pages(int64_t n) {
  char text[96];
  int len = snprintf(text, sizeof text, "tuck: no pages for a guarded buffer of %lld bytes\n",
                     (long long)n);
#ifdef __ANDROID__
  (void)len;
  __android_log_write(ANDROID_LOG_ERROR, "tuck", text);
#else
  if (len > 0 && write(2, text, (size_t)len) < 0) { /* nowhere left to say it */ }
#endif
  abort();
}

static tk_region map_region(int64_t n) {
  const int64_t page = (int64_t)sysconf(_SC_PAGESIZE);
  tk_region r;
  int64_t inner;
  if (n < 0 || n > ((int64_t)1 << 40)) no_pages(n);
  inner = (n + page - 1) / page * page;
  if (inner == 0) inner = page;
  r.mapped = inner + 2 * page;
  r.base = mmap(NULL, (size_t)r.mapped, PROT_NONE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
  if (r.base == MAP_FAILED) no_pages(n);
  if (mprotect(r.base + page, (size_t)inner, PROT_READ | PROT_WRITE) != 0) no_pages(n);
  r.size = n;
  r.start = r.base + page + inner - n;
  return r;
}

/* The n bytes at p, copied into read-only pages: what a C fn reads. */
tk_region tk_region_in(const uint8_t *p, int64_t n) {
  const int64_t page = (int64_t)sysconf(_SC_PAGESIZE);
  tk_region r = map_region(n);
  if (n > 0) memcpy(r.start, p, (size_t)n);
  if (mprotect(r.base + page, (size_t)(r.mapped - 2 * page), PROT_READ) != 0) no_pages(n);
  return r;
}

/* Room for n bytes, zeroed: what a C fn writes. */
tk_region tk_region_out(int64_t n) { return map_region(n); }

/* Does the length C reported fit the room? Only then are its bytes taken. */
int tk_region_fits(tk_region r, uint64_t length) { return length <= (uint64_t)r.size; }

/* The call is over: no access to the pages, then the quarantine. */
void tk_region_drop(tk_region r) {
  tk_region old;
  if (r.base == NULL) return;
  mprotect(r.base, (size_t)r.mapped, PROT_NONE);
  old = held[next_held];
  if (old.base != NULL) munmap(old.base, (size_t)old.mapped);
  held[next_held] = r;
  next_held = (next_held + 1) % QUARANTINE;
}
