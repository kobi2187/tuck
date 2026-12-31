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
 *
 * A fault in a region's pages names the buffer. The first region mapped
 * installs a SIGSEGV/SIGBUS handler, which looks the address up among the
 * thread's live regions and its quarantine: found, it says which C fn did
 * what to which buffer, then lets the fault kill the program as it would
 * have (exit 139); not found, the fault goes to the handler that was there
 * before (Nim's, a sanitizer's), or to the default.
 */
#define _DEFAULT_SOURCE
#include <signal.h>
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
/* A region as the fault handler knows it: its pages, and whose they are. */
typedef struct {
  tk_region r;
  const char *fn;   /* the C fn, as Tuck declares it */
  const char *buf;  /* its parameter */
  int reads;        /* a BufRead: its pages are read-only */
} tk_known;

enum { LIVE = 16 };
TK_OWN tk_known live[LIVE];             /* mapped for a call under way */
TK_OWN tk_known held[QUARANTINE];       /* its call over: no access */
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

/* --- naming the buffer a fault is in ------------------------------------------ */
/* Only what a signal handler may call: write(2), no formatting library. */
typedef struct { char text[320]; size_t len; } said;

static void put(said *s, const char *t) {
  while (*t && s->len < sizeof s->text - 1) s->text[s->len++] = *t++;
}

static void put_int(said *s, int64_t v) {
  char digits[24];
  int i = 0;
  uint64_t u = v < 0 ? 0 - (uint64_t)v : (uint64_t)v;
  if (v < 0) put(s, "-");
  do { digits[i++] = (char)('0' + u % 10); u /= 10; } while (u > 0);
  while (i > 0 && s->len < sizeof s->text - 1) s->text[s->len++] = digits[--i];
}

static void say(said *s) {
  s->text[s->len] = 0;
#ifdef __ANDROID__
  __android_log_write(ANDROID_LOG_ERROR, "tuck", s->text);
#else
  if (write(2, s->text, s->len) < 0) { /* nowhere left to say it */ }
#endif
}

static const tk_known *find(const tk_known *in, int n, const uint8_t *at) {
  for (int i = 0; i < n; i++)
    if (in[i].r.base != NULL && at >= in[i].r.base && at < in[i].r.base + in[i].r.mapped)
      return &in[i];
  return NULL;
}

/* What happened at `at`, in k's pages; `over`: its call has returned. */
static void tell(const tk_known *k, const uint8_t *at, int over) {
  const int64_t page = (int64_t)sysconf(_SC_PAGESIZE);
  const int64_t byte = (int64_t)(at - k->r.start);
  said s = {{0}, 0};
  put(&s, "tuck: guarded buffer `");
  put(&s, k->buf);
  put(&s, "` of ");
  put(&s, k->fn);
  put(&s, " (");
  put_int(&s, k->r.size);
  put(&s, " bytes): ");
  if (over)
    put(&s, "used after the call returned, through a pointer C kept");
  else if (at >= k->r.base + k->r.mapped - page)
    put(&s, "C reached past its end");
  else if (at < k->r.base + page)
    put(&s, "C reached before its start");
  else if (k->reads)
    put(&s, "C wrote into it, and it only reads it");
  else
    put(&s, "C reached it in a way its pages do not allow");
  put(&s, ", at byte ");
  put_int(&s, byte);
  put(&s, "\n");
  say(&s);
}

static const int faults[] = {SIGSEGV, SIGBUS};
static struct sigaction before[2];
static volatile sig_atomic_t installed;

static void on_fault(int sig, siginfo_t *info, void *context) {
  const uint8_t *at = (const uint8_t *)info->si_addr;
  const tk_known *k = find(live, LIVE, at);
  const int over = k == NULL;
  const int i = sig == SIGBUS;
  (void)context;
  if (k == NULL) k = find(held, QUARANTINE, at);
  if (k != NULL) {
    tell(k, at, over);
    signal(sig, SIG_DFL);                 /* the fault happens again: the end */
  } else {
    sigaction(sig, &before[i], NULL);     /* not ours: as it would have been */
  }
}

static void install(void) {
  struct sigaction act, had;
  if (installed) return;
  installed = 1;
  memset(&act, 0, sizeof act);
  act.sa_sigaction = on_fault;
  act.sa_flags = SA_SIGINFO | SA_ONSTACK;
  sigemptyset(&act.sa_mask);
  for (int i = 0; i < 2; i++) {
    if (sigaction(faults[i], &act, &had) != 0) continue;
    if (had.sa_sigaction != on_fault) before[i] = had;   /* two threads at once */
  }
}

static tk_region known(tk_region r, const char *fn, const char *buf, int reads) {
  install();
  for (int i = 0; i < LIVE; i++)
    if (live[i].r.base == NULL) {
      live[i].r = r;
      live[i].fn = fn;
      live[i].buf = buf;
      live[i].reads = reads;
      break;
    }
  return r;
}

/* The n bytes at p, copied into read-only pages: what a C fn reads. `fn` and
   `buf` name them when C misuses them: static text, the wrapper's. */
tk_region tk_region_in(const uint8_t *p, int64_t n, const char *fn, const char *buf) {
  const int64_t page = (int64_t)sysconf(_SC_PAGESIZE);
  tk_region r = map_region(n);
  if (n > 0) memcpy(r.start, p, (size_t)n);
  if (mprotect(r.base + page, (size_t)(r.mapped - 2 * page), PROT_READ) != 0) no_pages(n);
  return known(r, fn, buf, 1);
}

/* Room for n bytes, zeroed: what a C fn writes. */
tk_region tk_region_out(int64_t n, const char *fn, const char *buf) {
  return known(map_region(n), fn, buf, 0);
}

/* Does the length C reported fit the room? Only then are its bytes taken. */
int tk_region_fits(tk_region r, uint64_t length) { return length <= (uint64_t)r.size; }

/* The call is over: no access to the pages, then the quarantine. */
void tk_region_drop(tk_region r) {
  tk_known k = {r, "a C fn", "?", 0};
  if (r.base == NULL) return;
  for (int i = 0; i < LIVE; i++)
    if (live[i].r.base == r.base) {
      k = live[i];
      live[i].r.base = NULL;
      break;
    }
  mprotect(r.base, (size_t)r.mapped, PROT_NONE);
  if (held[next_held].r.base != NULL)
    munmap(held[next_held].r.base, (size_t)held[next_held].r.mapped);
  held[next_held] = k;
  next_held = (next_held + 1) % QUARANTINE;
}
