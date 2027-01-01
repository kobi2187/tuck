/* sys.mmap: the C every backend calls (mmap.tuck declares it).
 *
 * A mapping's address stays in mmap_shim.c and Tuck holds its handle (>= 0);
 * the scans run here, over the mapped pages, and what crosses is an offset or
 * a count. Only `tk_map_copy` hands bytes over, the window asked for, through
 * a guarded `BufWrite`. Paths and patterns come in as guarded `BufRead`s. */
#ifndef TK_MMAP_SHIM_H
#define TK_MMAP_SHIM_H
#include <stdint.h>

/* A read-only, private mapping of the whole file: a handle, or -1 not found,
 * -2 access denied, -3 anything else. */
int64_t tk_map_open(const uint8_t *path, uint64_t size);
int64_t tk_map_size(int64_t h);
void tk_map_close(int64_t h);
/* The byte at `at`, or -1 outside the mapping. */
int64_t tk_map_byte(int64_t h, int64_t at);
/* The first offset >= `start` where `what` begins, or -1. */
int64_t tk_map_find(int64_t h, const uint8_t *what, uint64_t size, int64_t start);
/* How many bytes in [start, start + n) equal `value`. */
int64_t tk_map_count(int64_t h, int64_t value, int64_t start, int64_t n);
/* Bytes [start, start + n), clamped to the mapping, into `dst`; how many. */
int64_t tk_map_copy(int64_t h, int64_t start, int64_t n, uint8_t *dst, uint64_t cap);
#endif
