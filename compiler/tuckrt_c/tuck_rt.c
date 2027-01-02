/* The Tuck runtime for the C backend: the half that is compiled once.
 * tuck_rt.h says what each of these is for; the texts, the exit codes and the
 * algorithms are the other backends' (tuck_rt.nim, tuck_rt.odin, tuck_rt.d),
 * so a program says and answers the same on all of them. */
#define _POSIX_C_SOURCE 200809L
#define _DEFAULT_SOURCE 1
#include "tuck_rt.h"
#ifndef TUCK_KERNEL
#include <math.h>
#endif
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#ifndef TUCK_METAL                 /* a board has none of these: tuck_metal.c */
#include <errno.h>
#include <poll.h>
#include <time.h>
#include <unistd.h>
#endif

/* --- stopping ----------------------------------------------------------- */
void tk_say_int(int64_t v) {
  char buf[24];
  size_t i = sizeof buf - 1;
  uint64_t u = v < 0 ? 0 - (uint64_t)v : (uint64_t)v;
  buf[i] = 0;
  do { buf[--i] = (char)('0' + u % 10); u /= 10; } while (u);
  if (v < 0) buf[--i] = '-';
  tk_say(buf + i);
}
#if defined __ANDROID__
/* An app's stdout and stderr go nowhere: a line is a logcat record, tagged
 * with the module's name. Its parts gather here, for each thread. */
#include <android/log.h>
#ifndef TUCK_LOG_TAG
#define TUCK_LOG_TAG "tuck"
#endif
typedef struct { size_t n; char at[1024]; } line_text;
static _Thread_local line_text said, printed;
static void log_line(line_text *l, int prio) {
  l->at[l->n] = 0;
  l->n = 0;
  __android_log_write(prio, TUCK_LOG_TAG, l->at);
}
/* A line longer than the buffer goes out as several records. */
static void gather(line_text *l, int prio, const char *p, size_t n) {
  while (n) {
    size_t room = sizeof l->at - 1 - l->n, k = n < room ? n : room;
    memcpy(l->at + l->n, p, k);
    l->n += k; p += k; n -= k;
    if (n) log_line(l, prio);
  }
}
void tk_say(const char *text) { gather(&said, ANDROID_LOG_ERROR, text, strlen(text)); }
void tk_say_str(tk_str s) { gather(&said, ANDROID_LOG_ERROR, s.p, (size_t)s.len); }
void tk_said(void) { log_line(&said, ANDROID_LOG_ERROR); }
void tk_stop_saying(void) { tk_said(); exit(1); }
void tk_print(tk_str s) { gather(&printed, ANDROID_LOG_INFO, s.p, (size_t)s.len); }
void tk_print_line(tk_str s) { tk_print(s); log_line(&printed, ANDROID_LOG_INFO); }
void tk_print_error(tk_str s) { tk_say_str(s); tk_said(); }
#elif !defined TUCK_METAL
/* What the program printed goes out before the reason it stopped. */
void tk_say(const char *text) { fflush(stdout); fputs(text, stderr); }
void tk_say_str(tk_str s) { fflush(stdout); if (s.len) fwrite(s.p, 1, (size_t)s.len, stderr); }
void tk_said(void) { fputc('\n', stderr); }
void tk_stop_saying(void) {
  fputc('\n', stderr);
  fflush(stderr);
  exit(1);
}
#endif
#ifndef TUCK_METAL
void tk_out_of_bounds(int64_t index, int64_t len, const char *op) {
  tk_say(op); tk_say(": index "); tk_say_int(index);
  tk_say(" out of bounds for seq of length "); tk_say_int(len);
  tk_stop_saying();
}
void tk_overflow(const char *type, const char *op) {
  tk_say("Arithmetic overflow on "); tk_say(type); tk_say(": "); tk_say(op);
  tk_stop_saying();
}
void tk_div_zero(const char *type, const char *op) {
  tk_say("Division by zero on "); tk_say(type); tk_say(": "); tk_say(op);
  tk_stop_saying();
}
void tk_invariant_failed(const char *cond, const char *type) {
  tk_say("Invariant violated on "); tk_say(type); tk_say(": "); tk_say(cond);
  tk_stop_saying();
}
void tk_depth_exceeded(const char *name, int64_t limit) {
  tk_say("Recursion depth exceeded in "); tk_say(name); tk_say(": limit "); tk_say_int(limit);
  tk_stop_saying();
}
void tk_unreachable(void) {
  tk_say("tuck: reached a place the checker proved unreachable");
  tk_stop_saying();
}
#endif
void (*tk_unhandled_hook)(uint32_t code, tk_str site);
void tk_report_unhandled(uint32_t code, tk_str site) {
  tk_say("TUCK UNHANDLED: error "); tk_say_int(code); tk_say(" at "); tk_say_str(site);
  tk_said();
}
void tk_route_unhandled(uint32_t code, tk_str site) {
  if (tk_unhandled_hook) tk_unhandled_hook(code, site);
  else tk_report_unhandled(code, site);
}
void tk_pending(tk_str name, bool route, bool stops) {
  tk_say("TUCK PENDING: "); tk_say_str(name); tk_say(" invoked (not implemented)");
  tk_said();
  if (route) tk_route_unhandled(0x29C502AAu /* NotImplemented */, name);
  if (stops) {
    tk_say("TUCK PENDING: stopped at "); tk_say_str(name);
    tk_stop_saying();
  }
}

/* --- memory ------------------------------------------------------------- */
/* -DTUCK_TRACK: count the blocks, and exit 90 when one was never freed. */
#ifdef TUCK_TRACK
static int64_t blocks;
#ifdef TUCK_THREADS
#define COUNT(n) ((void)__atomic_add_fetch(&blocks, (n), __ATOMIC_RELAXED))
#else
#define COUNT(n) (blocks += (n))
#endif
#else
#define COUNT(n) ((void)0)
#endif
static void *need(void *p) {
  if (p) return p;
#ifdef TUCK_METAL
  tk_say("tuck heap exhausted");
#else
  tk_say("tuck: out of memory");
#endif
  tk_stop_saying();
  return 0;
}
void *tk_alloc(size_t n) {
  COUNT(1);
  return need(malloc(n ? n : 1));
}
void tk_free(void *p) {
  COUNT(-1);
  free(p);
}
void tk_leak_mark(void) {      /* what the consts hold is not a leak */
#ifdef TUCK_TRACK
  blocks = 0;
#endif
}
int tk_leak_check(int rc) {
#ifdef TUCK_TRACK
  if (blocks != 0) {
    tk_say("TUCK-ALLOC: "); tk_say_int(blocks); tk_say(" blocks never freed");
    tk_said();
    return 90;
  }
#endif
  return rc;
}
bool tk_same_bytes(const void *a, const void *b, size_t n) { return n == 0 || memcmp(a, b, n) == 0; }

void tk_seq_room(tk_seq *s, int64_t extra, size_t elem) {
  if (extra <= 0 || s->cap - s->len >= extra) return;
  int64_t cap = s->cap < 4 ? 4 : s->cap * 2;
  if (cap < s->len + extra) cap = s->len + extra;
  if ((uint64_t)cap > SIZE_MAX / elem) need(0);
  if (s->cap) {
    s->p = need(realloc(s->p, (size_t)cap * elem));
  } else {                       /* not its own bytes: they stay where they are */
    void *p = tk_alloc((size_t)cap * elem);
    if (s->len) memcpy(p, s->p, (size_t)s->len * elem);
    s->p = p;
  }
  s->cap = cap;
}
void tk_seq_append(tk_seq *s, tk_seq more, size_t elem) {
  tk_seq_room(s, more.len, elem);
  if (more.len) memcpy((char *)s->p + (size_t)s->len * elem, more.p, (size_t)more.len * elem);
  s->len += more.len;
  if (more.cap) tk_free(more.p);
}
tk_seq tk_seq_of(const void *items, int64_t n, size_t elem) {
  tk_seq r = {0, n, n};
  if (n == 0) return r;
  r.p = tk_alloc((size_t)n * elem);
  memcpy(r.p, items, (size_t)n * elem);
  return r;
}
tk_seq tk_seq_dup(tk_seq s, size_t elem) { return tk_seq_of(s.p, s.len, elem); }

/* --- str ---------------------------------------------------------------- */
static tk_str fresh(int64_t n) {
  tk_str r = {0, n, n};
  if (n) r.p = tk_alloc((size_t)n);
  return r;
}
static tk_str text_of(const char *p, size_t n) {
  tk_str r = fresh((int64_t)n);
  if (n) memcpy(r.p, p, n);
  return r;
}
tk_str tk_str_copy(tk_str s) { return text_of(s.p, (size_t)s.len); }
tk_str tk_str_cat(tk_str a, tk_str b) {
  tk_str r = fresh(a.len + b.len);
  if (a.len) memcpy(r.p, a.p, (size_t)a.len);
  if (b.len) memcpy(r.p + a.len, b.p, (size_t)b.len);
  return r;
}
void tk_str_append(tk_str *s, tk_str t) {
  if (t.len == 0) return;
  int64_t n = s->len + t.len;
  if (n > s->cap) {
    int64_t cap = s->cap * 2 > n ? s->cap * 2 : n < 16 ? 16 : n;
    char *p = tk_alloc((size_t)cap);    /* `t` may be part of `s`: not realloc */
    if (s->len) memcpy(p, s->p, (size_t)s->len);
    memcpy(p + s->len, t.p, (size_t)t.len);
    if (s->cap) tk_free(s->p);
    s->p = p;
    s->cap = cap;
  } else {
    memmove(s->p + s->len, t.p, (size_t)t.len);
  }
  s->len = n;
}
void tk_put_own(tk_str *o, tk_str t) {
  tk_str_append(o, t);
  tk_str_drop(&t);
}
void tk_put_quoted(tk_str *o, tk_str t) {
  tk_str_append(o, TK_LIT("\""));
  for (int64_t i = 0; i < t.len; i++) switch (t.p[i]) {
    case '\\': tk_str_append(o, TK_LIT("\\\\")); break;
    case '"':  tk_str_append(o, TK_LIT("\\\"")); break;
    case '\n': tk_str_append(o, TK_LIT("\\n")); break;
    case '\t': tk_str_append(o, TK_LIT("\\t")); break;
    case '\r': tk_str_append(o, TK_LIT("\\r")); break;
    case '\0': tk_str_append(o, TK_LIT("\\0")); break;
    default:   tk_str_append(o, (tk_str){t.p + i, 1, 0});
  }
  tk_str_append(o, TK_LIT("\""));
}
int tk_str_cmp(tk_str a, tk_str b) {
  int64_t n = a.len < b.len ? a.len : b.len;
  int c = n ? memcmp(a.p, b.p, (size_t)n) : 0;
  return c ? c : (a.len > b.len) - (a.len < b.len);
}
static tk_str digits(bool neg, uint64_t u) {
  char buf[24];
  size_t i = sizeof buf;
  do { buf[--i] = (char)('0' + u % 10); u /= 10; } while (u);
  if (neg) buf[--i] = '-';
  return text_of(buf + i, sizeof buf - i);
}
tk_str tk_int_text(int64_t v) { return digits(v < 0, v < 0 ? 0 - (uint64_t)v : (uint64_t)v); }
tk_str tk_uint_text(uint64_t v) { return digits(false, v); }
tk_str tk_bool_text(bool v) { return v ? text_of("true", 4) : text_of("false", 5); }
#ifndef TUCK_KERNEL                /* no floats: a kernel does not save their registers */
/* One rule on every backend (A67): the fewest digits that read back as the
 * same number, laid out as Python's `repr` lays them out. */
tk_str tk_float_text(double x, bool single) {
  if (isnan(x)) return text_of("nan", 3);
  if (isinf(x)) return x > 0 ? text_of("inf", 3) : text_of("-inf", 4);
  bool neg = signbit(x) != 0;
  if (x == 0) return neg ? text_of("-0.0", 4) : text_of("0.0", 3);
  char buf[64], d[32], out[64];
  for (int p = 0; p < 18; p++) {
    snprintf(buf, sizeof buf, "%.*e", p, x);
    double back = strtod(buf, 0);
    if (single ? (float)back == (float)x : back == x) break;
  }
  int n = 0, o = 0;
  const char *c = buf;
  if (*c == '-') c++;
  for (; *c && *c != 'e'; c++)
    if (*c >= '0' && *c <= '9') d[n++] = *c;
  int e = *c ? atoi(c + 1) : 0;
  while (n > 1 && d[n - 1] == '0') n--;
  if (neg) out[o++] = '-';
  if (e >= -4 && e < 16) {
    if (e >= 0) {
      for (int i = 0; i <= e; i++) out[o++] = i < n ? d[i] : '0';
      out[o++] = '.';
      if (n <= e + 1) out[o++] = '0';
      for (int i = e + 1; i < n; i++) out[o++] = d[i];
    } else {
      out[o++] = '0';
      out[o++] = '.';
      for (int i = 0; i < -e - 1; i++) out[o++] = '0';
      for (int i = 0; i < n; i++) out[o++] = d[i];
    }
  } else {
    out[o++] = d[0];
    if (n > 1) out[o++] = '.';
    for (int i = 1; i < n; i++) out[o++] = d[i];
    o += snprintf(out + o, sizeof out - (size_t)o, "e%c%02d", e < 0 ? '-' : '+', e < 0 ? -e : e);
  }
  return text_of(out, (size_t)o);
}
#endif
tk_str tk_char_at(tk_str s, int64_t i) { return text_of(s.p + tk_index(i, s.len, "charAt"), 1); }
bool tk_contains(tk_str s, tk_str part) {
  for (int64_t i = 0; i + part.len <= s.len; i++)
    if (tk_same_bytes(s.p + i, part.p, (size_t)part.len)) return true;
  return false;
}
int64_t tk_ord(tk_str s) { return (uint8_t)s.p[tk_index(0, s.len, "ord")]; }
/* A line ends at \n, \r or \r\n; a last one with no end still counts. */
tk_seq tk_split_lines(tk_str s) {
  tk_seq r = {0, 0, 0};
  int64_t from = 0;
  for (int64_t i = 0; i <= s.len; i++) {
    bool end = i == s.len;
    if (end ? from == s.len : s.p[i] != '\n' && s.p[i] != '\r') continue;
    tk_seq_room(&r, 1, sizeof(tk_str));
    ((tk_str *)r.p)[r.len++] = text_of(s.p + from, (size_t)(i - from));
    if (!end && s.p[i] == '\r' && i + 1 < s.len && s.p[i + 1] == '\n') i++;
    from = i + 1;
  }
  return r;
}
tk_str tk_join(tk_seq parts, tk_str sep) {
  const tk_str *p = parts.p;
  int64_t n = parts.len > 1 ? sep.len * (parts.len - 1) : 0;
  for (int64_t i = 0; i < parts.len; i++) n += p[i].len;
  tk_str r = fresh(n);
  char *at = r.p;
  for (int64_t i = 0; i < parts.len; i++) {
    if (i && sep.len) { memcpy(at, sep.p, (size_t)sep.len); at += sep.len; }
    if (p[i].len) { memcpy(at, p[i].p, (size_t)p[i].len); at += p[i].len; }
  }
  return r;
}
tk_str tk_from_bytes(tk_seq b) { return text_of(b.p, (size_t)b.len); }
#ifndef TUCK_KERNEL
/* The whole text must be the number; blanks around it are not. */
bool tk_parse_float(tk_str s, double *out) {
  char buf[64], *z = s.len < (int64_t)sizeof buf ? buf : tk_alloc((size_t)s.len + 1), *end;
  if (s.len) memcpy(z, s.p, (size_t)s.len);
  z[s.len] = 0;
  double v = strtod(z, &end);
  bool good = s.len > 0 && end == z + s.len && !strchr(" \t\n\r\v\f", z[0]) && !strpbrk(z, "xXpP");
  if (z != buf) tk_free(z);
  if (good) *out = v;
  return good;
}

/* --- numbers ------------------------------------------------------------ */
double tk_fmod(double a, double b) { return fmod(a, b); }
double tk_sqrt(double v) { return sqrt(v); }
double tk_pow(double b, double e) { return pow(b, e); }
double tk_sin(double v) { return sin(v); }
double tk_cos(double v) { return cos(v); }
double tk_ln(double v) { return log(v); }
#endif
int64_t tk_popcount(uint64_t a) { int64_t n = 0; for (; a; a &= a - 1) n++; return n; }
int64_t tk_clz(uint64_t a) { int64_t n = 64; for (; a; a >>= 1) n--; return n; }
int64_t tk_ctz(uint64_t a) { int64_t n = 0; if (!a) return 64; for (; !(a & 1); a >>= 1) n++; return n; }
uint64_t tk_bswap(uint64_t a) { uint64_t r = 0; for (int i = 0; i < 8; i++) { r = r << 8 | (a & 255); a >>= 8; } return r; }
uint64_t tk_hash(tk_str s) {
  uint64_t h = 14695981039346656037ULL;
  for (int64_t i = 0; i < s.len; i++) h = (h ^ (uint8_t)s.p[i]) * 1099511628211ULL;
  return h;
}
uint64_t tk_mix(uint64_t x) {
  uint64_t z = x + 0x9e3779b97f4a7c15ULL;
  z = (z ^ (z >> 30)) * 0xbf58476d1ce4e5b9ULL;
  z = (z ^ (z >> 27)) * 0x94d049bb133111ebULL;
  return z ^ (z >> 31);
}

/* What table keys are hashed under. A host makes it of this run alone, so
 * nobody outside can choose keys that collide (#395); a board has no entropy
 * to ask for. */
static uint64_t key_seed[2] = {0x736f6d6570736575ULL, 0x646f72616e646f6dULL};
#ifndef TUCK_METAL
__attribute__((constructor)) static void seed_keys(void) {
  key_seed[0] = tk_os_seed();
  key_seed[1] = tk_os_seed();
}
#endif
uint64_t tk_key_int(uint64_t x) { return tk_mix(x ^ key_seed[0]); }

static void sip_round(uint64_t *v) {
  v[0] += v[1]; v[2] += v[3];
  v[1] = tk_rotl(v[1], 13) ^ v[0]; v[3] = tk_rotl(v[3], 16) ^ v[2]; v[0] = tk_rotl(v[0], 32);
  v[2] += v[1]; v[0] += v[3];
  v[1] = tk_rotl(v[1], 17) ^ v[2]; v[3] = tk_rotl(v[3], 21) ^ v[0]; v[2] = tk_rotl(v[2], 32);
}
static void sip_mix(uint64_t *v, uint64_t word) { v[3] ^= word; sip_round(v); v[0] ^= word; }

/* SipHash-1-3 of `s` under the run's seed. */
uint64_t tk_key_str(tk_str s) {
  uint64_t v[4] = {key_seed[0] ^ 0x736f6d6570736575ULL, key_seed[1] ^ 0x646f72616e646f6dULL,
                   key_seed[0] ^ 0x6c7967656e657261ULL, key_seed[1] ^ 0x7465646279746573ULL};
  uint64_t word = 0;
  for (int64_t i = 0; i < s.len; i++) {
    word |= (uint64_t)(uint8_t)s.p[i] << ((i & 7) * 8);
    if ((i & 7) == 7) { sip_mix(v, word); word = 0; }
  }
  sip_mix(v, word | (uint64_t)s.len << 56);
  v[2] ^= 0xff;
  sip_round(v); sip_round(v); sip_round(v);
  return v[0] ^ v[1] ^ v[2] ^ v[3];
}

#ifndef TUCK_METAL
/* --- the system --------------------------------------------------------- */
#ifndef __ANDROID__
void tk_print(tk_str s) { if (s.len) fwrite(s.p, 1, (size_t)s.len, stdout); fflush(stdout); }
/* A line goes out whole, whatever another thread prints meanwhile (#426). */
void tk_print_line(tk_str s) {
  flockfile(stdout);
  if (s.len) fwrite(s.p, 1, (size_t)s.len, stdout);
  putc_unlocked('\n', stdout);
  funlockfile(stdout);
}
void tk_print_error(tk_str s) { if (s.len) fwrite(s.p, 1, (size_t)s.len, stderr); fputc('\n', stderr); }
#endif
bool tk_read_line(tk_str *out) {
  tk_str r = {0, 0, 0};
  int c, any = 0;
  while ((c = getchar()) != EOF) {
    char b = (char)c;
    any = 1;
    if (b == '\n') break;
    tk_str one = {&b, 1, 0};
    tk_str_append(&r, one);
  }
  while (r.len && r.p[r.len - 1] == '\r') r.len--;
  *out = r;
  return any;
}
void tk_exit(int64_t code) { fflush(stdout); exit((int)code); }
static int args_n;
static char **args;
void tk_set_args(int argc, char **argv) { args_n = argc; args = argv; }
int64_t tk_arg_count(void) { return args_n > 0 ? args_n - 1 : 0; }
tk_str tk_arg_at(int64_t i) {
  if (i < 0 || i >= args_n) return text_of("", 0);
  return text_of(args[i], strlen(args[i]));
}
bool tk_get_env(tk_str name, tk_str *out) {
  char *z = tk_alloc((size_t)name.len + 1);
  if (name.len) memcpy(z, name.p, (size_t)name.len);
  z[name.len] = 0;
  const char *v = getenv(z);
  tk_free(z);
  if (!v) return false;
  *out = text_of(v, strlen(v));
  return true;
}
static uint64_t clock_ns(clockid_t which) {
  struct timespec t;
  clock_gettime(which, &t);
  return (uint64_t)t.tv_sec * 1000000000u + (uint64_t)t.tv_nsec;
}
uint64_t tk_now_ms(void) { return clock_ns(CLOCK_REALTIME) / 1000000u; }
uint64_t tk_mono_ns(void) { return clock_ns(CLOCK_MONOTONIC); }
bool (*tk_wait_hook)(int64_t fd, bool write, int64_t ms);
void (*tk_offload_hook)(void (*fn)(void *), void *arg);
bool tk_wait(int64_t fd, bool write, int64_t ms) {
  struct pollfd p = {(int)fd, write ? POLLOUT : POLLIN, 0};
  uint64_t end = tk_mono_ns() + (uint64_t)(ms < 0 ? 0 : ms) * 1000000u;
  if (tk_wait_hook) return tk_wait_hook(fd, write, ms);
  for (;;) {
    int n = poll(&p, 1, ms < 0 ? -1 : ms > INT32_MAX ? INT32_MAX : (int)ms);
    if (n > 0) return true;
    if (n < 0 && errno != EINTR) return true;   /* what comes next says why */
    if (ms < 0) continue;
    uint64_t now = tk_mono_ns();                /* a signal, or a very long wait */
    if (now >= end) return false;
    ms = (int64_t)((end - now + 999999u) / 1000000u);
  }
}
#ifdef TUCK_THREADS
static _Thread_local tk_fd_wait *fd_waits[64];   /* by the number's low bits */
#else
static tk_fd_wait *fd_waits[64];
#endif
void (*tk_wake_hook)(int64_t fd);
void tk_begin_wait(tk_fd_wait *w, int64_t fd) {
  tk_fd_wait **head = &fd_waits[fd & 63];
  *w = (tk_fd_wait){.fd = fd, .next = *head};
  if (w->next) w->next->prev = w;
  *head = w;
}
void tk_end_wait(tk_fd_wait *w) {
  if (w->next) w->next->prev = w->prev;
  if (w->prev) w->prev->next = w->next; else fd_waits[w->fd & 63] = w->next;
}
bool tk_wait_open(int64_t fd, bool write) {
  tk_fd_wait w;
  tk_begin_wait(&w, fd);
  tk_wait(fd, write, -1);
  tk_end_wait(&w);
  return !w.closed;
}
void tk_close_fd(int64_t fd) {
  for (tk_fd_wait *w = fd_waits[fd & 63]; w; w = w->next)
    if (w->fd == fd) w->closed = true;
  if (tk_wake_hook) tk_wake_hook(fd);
  close((int)fd);
}
void tk_offload(void (*fn)(void *), void *arg) {
  if (tk_offload_hook) tk_offload_hook(fn, arg); else fn(arg);
}
void tk_sleep_ms(uint32_t ms) {
  fflush(stdout);
  if (ms == 0) return;                /* no time is no wait */
  tk_wait(-1, false, ms);
}
uint64_t tk_os_seed(void) {
  uint64_t v = 0;
  FILE *f = fopen("/dev/urandom", "rb");
  if (!f || fread(&v, sizeof v, 1, f) != 1) v = tk_mix(tk_mono_ns() ^ tk_now_ms());
  if (f) fclose(f);
  return v;
}
#endif

/* --- holders (tuck_rt.h) ------------------------------------------------- */
/* The registry lives as long as the program, so it is not counted as a leak:
 * malloc, as tk_alloc's is, but uncounted. */
#if defined __TINYC__ || defined TUCK_METAL
#define TK_HOLDERS_ONE_THREAD 1
uint32_t tk_holder_cur;
#else
_Thread_local uint32_t tk_holder_cur;
#endif
typedef struct { tk_holder_leave_fn leave; void *t; uint32_t slot, gen; } holder_conn;
typedef struct {
  uint32_t prev;       /* the holder that ran before it entered */
  uint32_t next_free;  /* plus one */
  bool leaves;         /* a task's: it lists its connections, to end them. Main
                        * and actors never leave (the end closes what they hold) */
  holder_conn *conns;
  int32_t n, cap;
} holder_rec;
static holder_rec *holder_recs;
static int32_t holder_len, holder_cap;
static uint32_t holder_free;
static int32_t holder_lock;
static void lock_holders(void) {
#ifndef TK_HOLDERS_ONE_THREAD
  while (__atomic_exchange_n(&holder_lock, 1, __ATOMIC_SEQ_CST)) {}
#endif
}
static void unlock_holders(void) {
#ifndef TK_HOLDERS_ONE_THREAD
  __atomic_store_n(&holder_lock, 0, __ATOMIC_SEQ_CST);
#endif
}
/* `p` with room for one more than `n` elements of `z` bytes. */
static void *holders_grown(void *p, int32_t n, int32_t *cap, size_t z) {
  char *q;
  int32_t more;
  if (n < *cap) return p;
  more = *cap < 4 ? 4 : 2 * *cap;
  q = need(malloc((size_t)more * z));
  memset(q, 0, (size_t)more * z);
  if (p) { memcpy(q, p, (size_t)n * z); free(p); }
  *cap = more;
  return q;
}
/* A free record; record 0 is main's. Holders locked. */
static uint32_t holder_take(void) {
  uint32_t id;
  if (holder_len == 0) {
    holder_recs = holders_grown(holder_recs, 0, &holder_cap, sizeof *holder_recs);
    holder_len = 1;
  }
  if (holder_free) {
    id = holder_free - 1;
    holder_free = holder_recs[id].next_free;
  } else {
    holder_recs = holders_grown(holder_recs, holder_len, &holder_cap, sizeof *holder_recs);
    id = (uint32_t)holder_len++;
  }
  holder_recs[id].n = 0;
  holder_recs[id].leaves = false;
  return id;
}
uint32_t tk_holder_new(void) {
  uint32_t id;
  lock_holders();
  id = holder_take();
  unlock_holders();
  return id;
}
void tk_holder_enter(void) {
  uint32_t id;
  lock_holders();
  id = holder_take();
  holder_recs[id].prev = tk_holder_cur;
  holder_recs[id].leaves = true;
  unlock_holders();
  tk_holder_cur = id;
}
void tk_holder_add(uint32_t who, tk_holder_leave_fn leave, void *t, uint32_t slot, uint32_t gen) {
  holder_rec *r;
  lock_holders();
  if ((int32_t)who >= holder_len || !holder_recs[who].leaves) { unlock_holders(); return; }
  r = &holder_recs[who];
  r->conns = holders_grown(r->conns, r->n, &r->cap, sizeof *r->conns);
  r->conns[r->n++] = (holder_conn){leave, t, slot, gen};
  unlock_holders();
}
void tk_holder_drop(uint32_t who, void *t, uint32_t slot, uint32_t gen) {
  lock_holders();
  if ((int32_t)who < holder_len && holder_recs[who].leaves) {
    holder_rec *r = &holder_recs[who];
    for (int32_t i = 0; i < r->n; i++) {
      holder_conn *c = &r->conns[i];
      if (c->t == t && c->slot == slot && c->gen == gen) { *c = r->conns[--r->n]; break; }
    }
  }
  unlock_holders();
}
/* A closing fn runs here, in the task, as any `finish`'s does. */
void tk_holder_leave(void) {
  uint32_t who = tk_holder_cur;
  for (;;) {
    holder_rec *r;
    holder_conn c;
    lock_holders();
    r = &holder_recs[who];
    if (r->n == 0) {
      tk_holder_cur = r->prev;
      r->next_free = holder_free;
      holder_free = who + 1;
      unlock_holders();
      return;
    }
    c = r->conns[--r->n];
    unlock_holders();
    c.leave(c.t, c.slot, c.gen, who);
  }
}
