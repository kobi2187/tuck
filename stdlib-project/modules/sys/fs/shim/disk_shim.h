/* sys.fs (module `disk`): the C every backend calls (disk.tuck declares it).
 *
 * Paths come in as guarded `BufRead`s; what comes back is written into a
 * guarded `BufWrite` and its length returned. A result below zero says what
 * went wrong, as its negation: 1 not found, 2 access denied, 3 in the way,
 * 4 anything else. A folder being read stays here; Tuck holds its handle. */
#ifndef TK_DISK_SHIM_H
#define TK_DISK_SHIM_H
#include <stdint.h>

int64_t tk_dir_open(const uint8_t *path, uint64_t size);
int64_t tk_dir_next(int64_t h, uint8_t *dst, uint64_t cap);
void tk_dir_close(int64_t h);
int64_t tk_disk_unique(const uint8_t *start, uint64_t size, uint8_t *dst, uint64_t cap);
int64_t tk_disk_like(const uint8_t *src, uint64_t srcSize, const uint8_t *dst, uint64_t dstSize);
int64_t tk_disk_link(const uint8_t *src, uint64_t srcSize, const uint8_t *dst, uint64_t dstSize);
#endif
