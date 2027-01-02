/* The Tuck runtime for the C backend: what every emitted program includes.
 *
 * C99 and nothing else, so that TinyCC, gcc and clang all take it. It
 * includes no system header with a body in it: a development build is one
 * TinyCC run over this file and the program, and <stdio.h> alone would be
 * most of what it read.
 *
 * A `str` and a `Seq` are a pointer, a length and a capacity. Capacity 0
 * means the bytes are not owned (a literal, or nothing at all): a drop leaves
 * them alone. Who frees is decided by the ownership rules in the tree
 * (compiler/ownership_write.nim), never here. */
#ifndef TUCK_RT_H
#define TUCK_RT_H
#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>

#if defined(__GNUC__) && !defined(__TINYC__)
#define TK_COLD __attribute__((cold, noinline, noreturn))
#define TK_LIKELY(x) __builtin_expect(!!(x), 1)
#elif defined(__TINYC__)
#define TK_COLD __attribute__((noreturn))
#define TK_LIKELY(x) (x)
#else
#define TK_COLD
#define TK_LIKELY(x) (x)
#endif

typedef struct { char *p; int64_t len, cap; } tk_str;
/* Every Seq, whatever it holds: one C type, so that the runtime and the
 * program read it through the same one. The emitter casts `p`. */
typedef struct { void *p; int64_t len, cap; } tk_seq;

/* TUCK_METAL: no system layer below, a board's startup or a kernel's glue in
 * its place. TUCK_KERNEL with it: the kernel's, so 64-bit, without floats. */
/* Tuck's `int`: the machine's word. */
#if defined TUCK_METAL && !defined TUCK_KERNEL
typedef int32_t tk_int;
#else
typedef int64_t tk_int;
#endif

enum { TK_OK = 0, TK_ERR = 1, TK_ABSENT = 2 };

/* What can stop the program is written into its caller on a board, whatever
 * the optimiser thinks: `tuck_fatal` puts its caller's address in the fault
 * record, and that has to be the Tuck statement's. */
#ifdef TUCK_METAL
#define TK_INLINE static inline __attribute__((always_inline))
#else
#define TK_INLINE static inline
#endif

#define TK_LIT(s) ((tk_str){(char *)(s), (int64_t)sizeof(s) - 1, 0})
#define TK_LIT_INIT(s) {(char *)(s), (int64_t)sizeof(s) - 1, 0}

/* --- stopping ----------------------------------------------------------- */
/* A message is said in pieces: stderr on a host, one PANIC line on a board. */
void tk_say(const char *text);
void tk_say_str(tk_str text);
void tk_say_int(int64_t v);
void tk_said(void);                      /* that was all of it; go on */
TK_COLD void tk_stop_saying(void);       /* that was all of it; stop, status 1 */
#ifdef TUCK_METAL
/* The board's (boards/common/startup_cortex_m.c and the generated vectors). */
void tuck_fatal(const char *msg) __attribute__((noreturn));
void tuck_board_puts(const char *s);
void tuck_board_exit(int rc) __attribute__((noreturn));
unsigned tuck_irq_save(void);
void tuck_irq_restore(unsigned saved);
unsigned tuck_basepri_raise(unsigned level);
void tuck_basepri_restore(unsigned saved);
void tuck_dmb(void);
void tuck_wfi(void);
void tuck_mem_barrier(void);            /* these two a kernel's glue gives */
void tuck_idle(void);
void tuck_bind_init(void);
extern int tuck_bind_count;
extern const int tuck_prio_bits;
#define tk_out_of_bounds(index, len, op) tuck_fatal("index out of bounds")
#define tk_overflow(type, op) tuck_fatal("arithmetic overflow on a [trapping] integer")
#define tk_div_zero(type, op) tuck_fatal("division by zero")
#define tk_invariant_failed(cond, type) tuck_fatal("Invariant violated on " type ": " cond)
#define tk_depth_exceeded(name, limit) tuck_fatal("Recursion depth exceeded in " name)
#define tk_unreachable() tuck_fatal("reached a place the checker proved unreachable")
#else
TK_COLD void tk_out_of_bounds(int64_t index, int64_t len, const char *op);
TK_COLD void tk_overflow(const char *type, const char *op);
TK_COLD void tk_div_zero(const char *type, const char *op);
TK_COLD void tk_invariant_failed(const char *cond, const char *type);
TK_COLD void tk_depth_exceeded(const char *name, int64_t limit);
TK_COLD void tk_unreachable(void);
#endif
void tk_pending(tk_str name, bool route, bool stop);
void tk_report_unhandled(uint32_t code, tk_str site);
void tk_route_unhandled(uint32_t code, tk_str site);
extern void (*tk_unhandled_hook)(uint32_t code, tk_str site);

/* --- holders (docs/design/2027-01-02-resources-as-connections.md) -------- */
/* A holder is main (0), an actor, or a task: whoever runs now is
 * tk_holder_cur, set by a task's frame stages and an actor's drain. A resource
 * row lists the holders connected to it, and each holder its connections, so a
 * task's end ends every one. Both lists change under a lock: a row's under its
 * table's, a holder's under the registry's, in that order. TinyCC and a board
 * have one thread. */
#if defined __TINYC__ || defined TUCK_METAL
extern uint32_t tk_holder_cur;
#else
extern _Thread_local uint32_t tk_holder_cur;
#endif
/* Ends `who`'s connection to row (slot, gen) of table `t`. */
typedef void (*tk_holder_leave_fn)(void *t, uint32_t slot, uint32_t gen, uint32_t who);
uint32_t tk_holder_new(void);      /* a lasting holder, such as an actor's */
void tk_holder_enter(void);        /* a task begins: a holder of its own */
void tk_holder_leave(void);        /* ...and ends: each connection ends */
void tk_holder_add(uint32_t who, tk_holder_leave_fn leave, void *t, uint32_t slot, uint32_t gen);
void tk_holder_drop(uint32_t who, void *t, uint32_t slot, uint32_t gen);

/* --- memory ------------------------------------------------------------- */
void *tk_alloc(size_t n);
void tk_free(void *p);
void tk_seq_room(tk_seq *s, int64_t extra, size_t elem);   /* at least `extra` more */
tk_seq tk_seq_dup(tk_seq s, size_t elem);              /* plain elements only */
void tk_seq_append(tk_seq *s, tk_seq more, size_t elem); /* takes `more`'s elements */
tk_seq tk_seq_of(const void *items, int64_t n, size_t elem);
static inline void tk_seq_free(tk_seq *s) {              /* the block, not its elements */
  if (s->cap) tk_free(s->p);
  s->p = 0; s->len = 0; s->cap = 0;
}
void tk_set_args(int argc, char **argv);
void tk_leak_mark(void);
int tk_leak_check(int rc);
bool tk_same_bytes(const void *a, const void *b, size_t n);

TK_INLINE int64_t tk_index(int64_t i, int64_t n, const char *op) {
  if (!TK_LIKELY((uint64_t)i < (uint64_t)n)) tk_out_of_bounds(i, n, op);
  return i;
}

/* `xs[i]` as an address, checked. */
TK_INLINE void *tk_at(tk_seq s, int64_t i, size_t elem, const char *op) {
  return (char *)s.p + (size_t)tk_index(i, s.len, op) * elem;
}
/* Room for one more, counted: where the pushed value goes. */
static inline void *tk_push(tk_seq *s, size_t elem) {
  if (!TK_LIKELY(s->len < s->cap)) tk_seq_room(s, 1, elem);
  return (char *)s->p + (size_t)s->len++ * elem;
}

/* --- str ---------------------------------------------------------------- */
tk_str tk_str_copy(tk_str s);
tk_str tk_str_cat(tk_str a, tk_str b);
void tk_str_append(tk_str *s, tk_str t);
void tk_put_own(tk_str *o, tk_str t);     /* appends `t` and frees it */
void tk_put_quoted(tk_str *o, tk_str t);  /* as Tuck writes a text: "a\n" */
int tk_str_cmp(tk_str a, tk_str b);
static inline bool tk_str_eq(tk_str a, tk_str b) {
  return a.len == b.len && (a.p == b.p || tk_same_bytes(a.p, b.p, (size_t)a.len));
}
static inline void tk_str_drop(tk_str *s) {
  if (s->cap) tk_free(s->p);
  s->p = 0; s->len = 0; s->cap = 0;
}
tk_str tk_int_text(int64_t v);
tk_str tk_uint_text(uint64_t v);
#ifndef TUCK_KERNEL
tk_str tk_float_text(double v, bool single);
#endif
tk_str tk_bool_text(bool v);
tk_str tk_char_at(tk_str s, int64_t i);
bool tk_contains(tk_str s, tk_str part);
int64_t tk_ord(tk_str s);
tk_seq tk_split_lines(tk_str s);
tk_str tk_join(tk_seq parts, tk_str sep);
tk_str tk_from_bytes(tk_seq bytes);
#ifndef TUCK_KERNEL
bool tk_parse_float(tk_str s, double *out);
#endif
TK_INLINE uint8_t tk_byte_at(tk_str s, int64_t i) {
  return (uint8_t)s.p[tk_index(i, s.len, "byteAt")];
}

/* --- numbers ------------------------------------------------------------ */
/* `+ - *` per width and policy (codegen_common.arithPlan): T traps, W wraps,
 * S saturates. The type's Tuck name is passed for the trap's message. */
#define TK_NARROW(N, T, LO, HI)                                                \
  TK_INLINE T tk_##N##_T(int64_t w, const char *t, const char *op) {       \
    if (!TK_LIKELY(w >= (LO) && w <= (HI))) tk_overflow(t, op);                \
    return (T)w;                                                               \
  }                                                                            \
  static inline T tk_##N##_S(int64_t w) {                                      \
    return (T)(w < (LO) ? (LO) : w > (HI) ? (HI) : w);                         \
  }                                                                            \
  TK_INLINE T tk_addT_##N(T a, T b, const char *t) { return tk_##N##_T((int64_t)a + b, t, "+"); } \
  TK_INLINE T tk_subT_##N(T a, T b, const char *t) { return tk_##N##_T((int64_t)a - b, t, "-"); } \
  TK_INLINE T tk_mulT_##N(T a, T b, const char *t) { return tk_##N##_T((int64_t)a * b, t, "*"); } \
  static inline T tk_addW_##N(T a, T b) { return (T)((uint64_t)a + (uint64_t)b); } \
  static inline T tk_subW_##N(T a, T b) { return (T)((uint64_t)a - (uint64_t)b); } \
  static inline T tk_mulW_##N(T a, T b) { return (T)((uint64_t)a * (uint64_t)b); } \
  static inline T tk_addS_##N(T a, T b) { return tk_##N##_S((int64_t)a + b); } \
  static inline T tk_subS_##N(T a, T b) { return tk_##N##_S((int64_t)a - b); } \
  static inline T tk_mulS_##N(T a, T b) { return tk_##N##_S((int64_t)a * b); }
TK_NARROW(i8, int8_t, -128, 127)
TK_NARROW(i16, int16_t, -32768, 32767)
TK_NARROW(i32, int32_t, (-2147483647 - 1), 2147483647)
TK_NARROW(u8, uint8_t, 0, 255)
TK_NARROW(u16, uint16_t, 0, 65535)

/* A u32 product passes 63 bits, so it is taken unsigned. */
TK_INLINE uint32_t tk_u32_T(uint64_t w, const char *t, const char *op) {
  if (!TK_LIKELY(w <= UINT32_MAX)) tk_overflow(t, op);
  return (uint32_t)w;
}
static inline uint32_t tk_u32_S(int64_t w) {
  return w < 0 ? 0 : w > (int64_t)UINT32_MAX ? UINT32_MAX : (uint32_t)w;
}
TK_INLINE uint32_t tk_addT_u32(uint32_t a, uint32_t b, const char *t) { return tk_u32_T((uint64_t)a + b, t, "+"); }
TK_INLINE uint32_t tk_subT_u32(uint32_t a, uint32_t b, const char *t) { return tk_u32_T((uint64_t)a - b, t, "-"); }
TK_INLINE uint32_t tk_mulT_u32(uint32_t a, uint32_t b, const char *t) { return tk_u32_T((uint64_t)a * b, t, "*"); }
static inline uint32_t tk_addW_u32(uint32_t a, uint32_t b) { return a + b; }
static inline uint32_t tk_subW_u32(uint32_t a, uint32_t b) { return a - b; }
static inline uint32_t tk_mulW_u32(uint32_t a, uint32_t b) { return a * b; }
static inline uint32_t tk_addS_u32(uint32_t a, uint32_t b) { return tk_u32_S((int64_t)a + b); }
static inline uint32_t tk_subS_u32(uint32_t a, uint32_t b) { return tk_u32_S((int64_t)a - b); }
static inline uint32_t tk_mulS_u32(uint32_t a, uint32_t b) {
  uint64_t w = (uint64_t)a * b;
  return w > UINT32_MAX ? UINT32_MAX : (uint32_t)w;
}

/* A number on its way into a type that may not hold it (lowering_conversions):
 * `fit` stops the program, `clamp` takes the nearest. By the source's kind:
 * `i` signed, `u` unsigned, `f` a float, whose fraction is dropped. */
TK_INLINE int64_t tk_fit_i(int64_t v, int64_t lo, int64_t hi, const char *t) {
  if (!TK_LIKELY(v >= lo && v <= hi)) tk_overflow(t, "conversion");
  return v;
}
TK_INLINE uint64_t tk_fit_u(uint64_t v, uint64_t hi, const char *t) {
  if (!TK_LIKELY(v <= hi)) tk_overflow(t, "conversion");
  return v;
}
static inline int64_t tk_clamp_i(int64_t v, int64_t lo, int64_t hi, const char *t) {
  (void)t;
  return v < lo ? lo : v > hi ? hi : v;
}
static inline uint64_t tk_clamp_u(uint64_t v, uint64_t hi, const char *t) {
  (void)t;
  return v > hi ? hi : v;
}
#ifndef TUCK_KERNEL
TK_INLINE double tk_fit_f(double v, double lo, double hi, const char *t) {
  if (!TK_LIKELY((v > lo - 1 || v == lo) && v < hi + 1)) tk_overflow(t, "conversion");
  return v;
}
static inline int64_t tk_clamp_f(double v, int64_t lo, int64_t hi, const char *t) {
  if (v != v) tk_overflow(t, "conversion");       /* no number is near NaN */
  return v <= (double)lo ? lo : v >= (double)hi ? hi : (int64_t)v;
}
static inline uint64_t tk_clamp_fu(double v, uint64_t hi, const char *t) {
  if (v != v) tk_overflow(t, "conversion");
  return v <= 0 ? 0 : v >= (double)hi ? hi : (uint64_t)v;
}
#endif

/* 64 bits: did the exact result fit? `*r` is the wrapped one either way. */
#if defined(__GNUC__) && !defined(__TINYC__)
static inline bool tk_oadd_i64(int64_t a, int64_t b, int64_t *r) { return __builtin_add_overflow(a, b, r); }
static inline bool tk_osub_i64(int64_t a, int64_t b, int64_t *r) { return __builtin_sub_overflow(a, b, r); }
static inline bool tk_omul_i64(int64_t a, int64_t b, int64_t *r) { return __builtin_mul_overflow(a, b, r); }
static inline bool tk_omul_u64(uint64_t a, uint64_t b, uint64_t *r) { return __builtin_mul_overflow(a, b, r); }
#else
static inline bool tk_oadd_i64(int64_t a, int64_t b, int64_t *r) {
  *r = (int64_t)((uint64_t)a + (uint64_t)b);
  return ((a ^ *r) & (b ^ *r)) < 0;
}
static inline bool tk_osub_i64(int64_t a, int64_t b, int64_t *r) {
  *r = (int64_t)((uint64_t)a - (uint64_t)b);
  return ((a ^ b) & (a ^ *r)) < 0;
}
static inline bool tk_omul_u64(uint64_t a, uint64_t b, uint64_t *r) {
  *r = a * b;
  return ((a | b) >> 32) != 0 && a != 0 && *r / a != b;
}
static inline bool tk_omul_i64(int64_t a, int64_t b, int64_t *r) {
  uint64_t ua = a < 0 ? 0 - (uint64_t)a : (uint64_t)a;
  uint64_t ub = b < 0 ? 0 - (uint64_t)b : (uint64_t)b, m;
  bool neg = (a < 0) != (b < 0), over = tk_omul_u64(ua, ub, &m);
  *r = (int64_t)(neg ? 0 - m : m);
  return over || m > (uint64_t)INT64_MAX + (neg ? 1 : 0);
}
#endif
static inline bool tk_oadd_u64(uint64_t a, uint64_t b, uint64_t *r) { *r = a + b; return *r < a; }
static inline bool tk_osub_u64(uint64_t a, uint64_t b, uint64_t *r) { *r = a - b; return a < b; }

#define TK_WIDE(N, T, ADDEND, SUBEND, MULEND)                                  \
  TK_INLINE T tk_addT_##N(T a, T b, const char *t) { T r; if (!TK_LIKELY(!tk_oadd_##N(a, b, &r))) tk_overflow(t, "+"); return r; } \
  TK_INLINE T tk_subT_##N(T a, T b, const char *t) { T r; if (!TK_LIKELY(!tk_osub_##N(a, b, &r))) tk_overflow(t, "-"); return r; } \
  TK_INLINE T tk_mulT_##N(T a, T b, const char *t) { T r; if (!TK_LIKELY(!tk_omul_##N(a, b, &r))) tk_overflow(t, "*"); return r; } \
  static inline T tk_addW_##N(T a, T b) { return (T)((uint64_t)a + (uint64_t)b); } \
  static inline T tk_subW_##N(T a, T b) { return (T)((uint64_t)a - (uint64_t)b); } \
  static inline T tk_mulW_##N(T a, T b) { return (T)((uint64_t)a * (uint64_t)b); } \
  static inline T tk_addS_##N(T a, T b) { T r; return tk_oadd_##N(a, b, &r) ? (ADDEND) : r; } \
  static inline T tk_subS_##N(T a, T b) { T r; return tk_osub_##N(a, b, &r) ? (SUBEND) : r; } \
  static inline T tk_mulS_##N(T a, T b) { T r; return tk_omul_##N(a, b, &r) ? (MULEND) : r; }
TK_WIDE(i64, int64_t, (b > 0 ? INT64_MAX : INT64_MIN), (b < 0 ? INT64_MAX : INT64_MIN),
        ((a < 0) == (b < 0) ? INT64_MAX : INT64_MIN))
TK_WIDE(u64, uint64_t, UINT64_MAX, 0, UINT64_MAX)

/* `/i` and `%`: a zero divisor stops, the minimum over -1 overflows, and the
 * minimum mod -1 is 0 (the processor's divide faults on both). */
#define TK_DIVS(N, T, MIN)                                                     \
  TK_INLINE T tk_div_##N(T a, T b, const char *t) {                        \
    if (!TK_LIKELY(b != 0)) tk_div_zero(t, "/i");                              \
    if (b == -1 && a == (MIN)) tk_overflow(t, "/i");                           \
    return (T)(a / b);                                                         \
  }                                                                            \
  TK_INLINE T tk_mod_##N(T a, T b, const char *t) {                        \
    if (!TK_LIKELY(b != 0)) tk_div_zero(t, "%");                               \
    return b == -1 ? 0 : (T)(a % b);                                           \
  }
#define TK_DIVU(N, T)                                                          \
  TK_INLINE T tk_div_##N(T a, T b, const char *t) { if (!TK_LIKELY(b != 0)) tk_div_zero(t, "/i"); return (T)(a / b); } \
  TK_INLINE T tk_mod_##N(T a, T b, const char *t) { if (!TK_LIKELY(b != 0)) tk_div_zero(t, "%"); return (T)(a % b); }
TK_DIVS(i8, int8_t, INT8_MIN)
TK_DIVS(i16, int16_t, INT16_MIN)
TK_DIVS(i32, int32_t, INT32_MIN)
TK_DIVS(i64, int64_t, INT64_MIN)
TK_DIVU(u8, uint8_t)
TK_DIVU(u16, uint16_t)
TK_DIVU(u32, uint32_t)
TK_DIVU(u64, uint64_t)

/* std/math, std/bits, std/hash */
#ifndef TUCK_KERNEL
double tk_fmod(double a, double b);
double tk_sqrt(double v);
double tk_pow(double b, double e);
double tk_sin(double v);
double tk_cos(double v);
double tk_ln(double v);
#endif
static inline uint64_t tk_shl(uint64_t a, int64_t by) { return by >= 64 || by < 0 ? 0 : a << by; }
static inline uint64_t tk_shr(uint64_t a, int64_t by) { return by >= 64 || by < 0 ? 0 : a >> by; }
static inline uint64_t tk_rotl(uint64_t a, int64_t by) { by &= 63; return by == 0 ? a : (a << by) | (a >> (64 - by)); }
static inline uint64_t tk_rotr(uint64_t a, int64_t by) { by &= 63; return by == 0 ? a : (a >> by) | (a << (64 - by)); }
int64_t tk_popcount(uint64_t a);
int64_t tk_clz(uint64_t a);
int64_t tk_ctz(uint64_t a);
uint64_t tk_bswap(uint64_t a);
uint64_t tk_hash(tk_str s);
uint64_t tk_mix(uint64_t x);
uint64_t tk_key_int(uint64_t x);   /* a table key, under the run's seed */
uint64_t tk_key_str(tk_str s);

/* std/console, std/sys, std/time, std/random */
void tk_print(tk_str s);
void tk_print_line(tk_str s);
void tk_print_error(tk_str s);
bool tk_read_line(tk_str *out);
void tk_exit(int64_t code);
int64_t tk_arg_count(void);
tk_str tk_arg_at(int64_t i);
bool tk_get_env(tk_str name, tk_str *out);
uint64_t tk_now_ms(void);
uint64_t tk_mono_ns(void);
void tk_sleep_ms(uint32_t ms);

/* --- waiting ------------------------------------------------------------ */
/* Until `fd` can be read (or written), or `ms` have passed: true when it can.
 * `ms` < 0 is for ever, `fd` < 0 is no descriptor: a sleep. The scheduler
 * (tuck_task.c) takes both over, so that only the task that asked waits. */
bool tk_wait(int64_t fd, bool write, int64_t ms);
/* A WAIT ON A DESCRIPTOR, marked on the waiting stack. A close by this thread marks
 * each wait on that number and wakes it: the kernel tells epoll nothing of a close.
 * What was woken asks its own mark and leaves the number alone, which may be
 * another connection's by then. */
typedef struct tk_fd_wait { int64_t fd; bool closed; struct tk_fd_wait *prev, *next; } tk_fd_wait;
void tk_begin_wait(tk_fd_wait *w, int64_t fd);
void tk_end_wait(tk_fd_wait *w);
/* tk_wait on a descriptor. False: it was closed meanwhile. */
bool tk_wait_open(int64_t fd, bool write);
void tk_close_fd(int64_t fd);   /* and wakes who waits on it in this thread */
extern void (*tk_wake_hook)(int64_t fd);
void tk_offload(void (*fn)(void *), void *arg);   /* `fn(arg)`, which may block */
extern bool (*tk_wait_hook)(int64_t fd, bool write, int64_t ms);
extern void (*tk_offload_hook)(void (*fn)(void *), void *arg);
uint64_t tk_os_seed(void);
/* --- files and processes: tuck_sys.c, linked when the program uses it ----- */
enum { TK_FS_OK, TK_FS_NOT_FOUND, TK_FS_DENIED, TK_FS_FAILED, TK_FS_NOT_EMPTY };
int tk_read_file(tk_str path, tk_str *out);
int tk_write_file(tk_str path, tk_str text);
int tk_append_file(tk_str path, tk_str text);
bool tk_file_exists(tk_str path);
int tk_remove_file(tk_str path);
int tk_remove_folder(tk_str path);
int tk_make_dir(tk_str path);
int tk_rename_path(tk_str path, tk_str to);
int tk_path_info(tk_str path, bool *folder, bool *link, int64_t *bytes, int64_t *modified);
tk_seq tk_list_dir(tk_str path);
int64_t tk_run_command(tk_str line);
void tk_capture(tk_str line, int64_t *code, tk_str *output);
int64_t tk_set_env(tk_str name, tk_str value);
int64_t tk_unset_env(tk_str name);
tk_str tk_current_dir(void);
int64_t tk_change_dir(tk_str path);
tk_str tk_exe_path(void);
int64_t tk_cpu_count(void);
tk_str tk_host_name(void);
void tk_spawn(tk_str args, int64_t *pid, int64_t *input, int64_t *output, int64_t *errors);
bool tk_fd_read_within(int64_t fd, int64_t max, int64_t ms, tk_str *out);
tk_str tk_fd_read(int64_t fd, int64_t max);
int64_t tk_fd_write(int64_t fd, tk_str data);
void tk_fd_close(int64_t fd);
int64_t tk_wait_process(int64_t pid);
bool tk_poll_process(int64_t pid, int64_t *code);
int64_t tk_kill_process(int64_t pid, int64_t sig);
void tk_watch_signal(int64_t number);
bool tk_next_signal(int64_t ms, int64_t *number);
void tk_raise_signal(int64_t number);
int64_t tk_open_source(int64_t ms);

/* --- std/net (tuck_net.c) ----------------------------------------------- */
enum { TK_NET_OK, TK_NET_REFUSED, TK_NET_IN_USE, TK_NET_UNREACHABLE, TK_NET_CLOSED, TK_NET_FAILED };
int tk_net_listen(int64_t port, int64_t *fd);
int tk_net_accept(int64_t fd, int64_t *client);
int tk_net_connect(tk_str host, int64_t port, int64_t *fd);
int tk_net_recv(int64_t fd, int64_t max, tk_str *data);
int tk_net_send(int64_t fd, tk_str data, int64_t *sent);
int tk_net_bind_udp(int64_t port, int64_t *fd);
int tk_net_peer_of(int64_t fd, tk_str *host, int64_t *port);
int tk_net_recv_from(int64_t fd, int64_t max, tk_str *data, tk_str *host, int64_t *port);
int tk_net_send_to(int64_t fd, tk_str host, int64_t port, tk_str data, int64_t *sent);
void tk_net_shutdown(int64_t fd);
void tk_net_close(int64_t fd);

#endif
