/* THE NIM BACKEND'S SMALL-BLOCK ALLOCATOR.
 *
 * A Tuck program frees every block itself, so malloc/free are the hot path
 * of anything that builds trees, strings or Seqs (callgrind: 30-60% of
 * binary-trees, wordcount, k-nucleotide). glibc's malloc is general; this is
 * not. One reserved address range, a segment per size class: a block's class
 * is (p - base) / SEG, no header, "is this mine?" is a range check, and the
 * free lists are per thread (no lock). A thread holds two short lists of a
 * class at most: a full one goes to the depot, where any thread finds it, so
 * what an actor frees is what the sender allocates next (issue #334), and a
 * thread that ends leaves its lists there. Blocks over 4 KB, over-aligned
 * requests and anything allocated before this ran go to glibc, and free()
 * routes by address. Same design as compiler/tuckrt_d/tuck_arena.d and
 * tuckrt/tuck_arena.odin.
 *
 * Linked into release builds only (tuck_mem.nim). Linux; elsewhere the file
 * is empty and glibc/libc serves.
 */
#include <features.h>
#if defined(__linux__) && defined(__GLIBC__)
#define _GNU_SOURCE
#include <stddef.h>
#include <stdint.h>
#include <string.h>
#include <errno.h>
#include <pthread.h>
#include <sys/mman.h>

extern void *__libc_malloc(size_t);
extern void *__libc_calloc(size_t, size_t);
extern void *__libc_realloc(void *, size_t);
extern void __libc_free(void *);
extern void *__libc_memalign(size_t, size_t);

#define SEG ((size_t)256 << 20)
#define NCLASS 24
#define MAXSMALL 4096

static const unsigned short classBytes[NCLASS] = {
    16, 32, 48, 64, 80, 96, 112, 128, 160, 192, 224, 256,
    320, 384, 448, 512, 640, 768, 896, 1024, 1536, 2048, 3072, 4096};

static unsigned char classOf[MAXSMALL / 16 + 1];
static char *base;                    /* 0 until initialised, or if mmap failed */
static char *bump[NCLASS];
static volatile int lock[NCLASS];
static volatile int state;            /* 0 new, 1 initialising, 2 ready */
#define HELD ((size_t)64 << 10)       /* bytes in a full list, at least 2 blocks */
/* Lists link their blocks by the first word; the depot links lists by the second
 * word of each one's first block. */
static void *depot[NCLASS];
static __thread struct { void *list, *spare; unsigned room; } mine[NCLASS]; /* room: blocks until list is full */
static __thread int known;            /* its lists go to the depot when it ends */
static pthread_key_t ending;

static inline unsigned full(int c) {
    size_t n = HELD / classBytes[c];
    return n < 2 ? 2 : (unsigned)n;
}
static void acquire(int c) { while (__atomic_exchange_n(&lock[c], 1, __ATOMIC_ACQUIRE)) {} }
static void release(int c) { __atomic_store_n(&lock[c], 0, __ATOMIC_RELEASE); }
static void hand_in(int c, void *list) {
    if (!list) return;
    acquire(c);
    ((void **)list)[1] = depot[c];
    depot[c] = list;
    release(c);
}
static void at_end(void *unused) {
    (void)unused;
    known = 0;
    for (int c = 0; c < NCLASS; c++) {
        hand_in(c, mine[c].list);
        hand_in(c, mine[c].spare);
        mine[c].list = mine[c].spare = 0;
        mine[c].room = 0;
    }
}
static void meet(void) {
    if (known) return;
    known = 1;
    pthread_setspecific(ending, &known);
}

static void init(void) {
    int expected = 0;
    if (!__atomic_compare_exchange_n(&state, &expected, 1, 0, __ATOMIC_ACQUIRE, __ATOMIC_RELAXED)) {
        while (__atomic_load_n(&state, __ATOMIC_ACQUIRE) != 2) {}
        return;
    }
    int c = 0;
    for (size_t i = 0; i < sizeof classOf; i++) {
        while (classBytes[c] < i * 16) c++;
        classOf[i] = (unsigned char)c;
    }
    void *p = mmap(0, SEG * NCLASS, PROT_READ | PROT_WRITE,
                   MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
    if (p != MAP_FAILED) {
        for (int i = 0; i < NCLASS; i++) bump[i] = (char *)p + (size_t)i * SEG;
        base = (char *)p;
    }
    pthread_key_create(&ending, at_end);
    __atomic_store_n(&state, 2, __ATOMIC_RELEASE);
}

static inline int inArena(const void *p) {
    return (size_t)((const char *)p - base) < SEG * NCLASS && base != 0;
}

/* The list is empty: the spare one, a list of the depot's, or a new block. */
static __attribute__((noinline)) void *refill(int c) {
    void *p = mine[c].spare;
    meet();
    mine[c].spare = 0;
    mine[c].room = full(c);
    acquire(c);
    if (!p && (p = depot[c])) depot[c] = ((void **)p)[1];
    if (p) {
        mine[c].list = *(void **)p;
        mine[c].room = 1;
    } else if (bump[c] + classBytes[c] <= base + (size_t)(c + 1) * SEG) {
        p = bump[c];
        bump[c] += classBytes[c];
    }
    release(c);
    return p;
}
static inline void *take(size_t size) {
    int c = classOf[(size + 15) >> 4];
    void *p = mine[c].list;
    if (!p) return refill(c);
    mine[c].list = *(void **)p;
    mine[c].room++;
    return p;
}
/* The list is full (or this thread's first): it becomes the spare one, and that goes to the depot. */
static __attribute__((noinline)) void spill(int c) {
    meet();
    hand_in(c, mine[c].spare);
    mine[c].spare = mine[c].list;
    mine[c].list = 0;
    mine[c].room = full(c);
}

void *malloc(size_t n) {
    if (__builtin_expect(state != 2, 0)) init();
    if (n > 0 && n <= MAXSMALL && base) {
        void *p = take(n);
        if (p) return p;
    }
    return __libc_malloc(n);
}

void free(void *p) {
    if (!p) return;
    if (inArena(p)) {
        int c = (int)((size_t)((char *)p - base) / SEG);
        if (!mine[c].room) spill(c);
        *(void **)p = mine[c].list;
        mine[c].list = p;
        mine[c].room--;
        return;
    }
    __libc_free(p);
}

void *calloc(size_t a, size_t b) {
    size_t n;
    if (__builtin_mul_overflow(a, b, &n)) { errno = ENOMEM; return 0; }
    if (__builtin_expect(state != 2, 0)) init();
    if (n > 0 && n <= MAXSMALL && base) {
        void *p = take(n);
        if (p) { memset(p, 0, n); return p; }
    }
    return __libc_calloc(a, b);
}

void *realloc(void *p, size_t n) {
    if (!p) return malloc(n);
    if (n == 0) { free(p); return 0; }
    if (inArena(p)) {
        int c = (int)((size_t)((char *)p - base) / SEG);
        size_t cap = classBytes[c];
        if (n <= cap) return p;
        void *q = malloc(n);
        if (!q) return 0;
        memcpy(q, p, cap);
        free(p);
        return q;
    }
    return __libc_realloc(p, n);
}

/* Aligned requests are glibc's; free() routes them by address. */
void *memalign(size_t al, size_t n) { return __libc_memalign(al, n); }
int posix_memalign(void **out, size_t al, size_t n) {
    void *p = __libc_memalign(al, n);
    if (!p) return ENOMEM;
    *out = p;
    return 0;
}
void *aligned_alloc(size_t al, size_t n) { return __libc_memalign(al, n); }
#endif
