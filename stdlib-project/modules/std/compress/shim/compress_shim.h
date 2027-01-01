/* std.compress's DEFLATE, zlib and gzip: the C every backend calls
 * (compress.tuck declares it). Each call does its whole job, so no zlib
 * stream, nor any pointer into a buffer, outlives it: what it reads is a
 * guarded `BufRead`, what it writes a guarded `BufWrite`, and it returns how
 * many bytes it wrote.
 *
 * format: 0 raw DEFLATE, 1 zlib, 2 gzip.
 */
#ifndef TK_COMPRESS_SHIM_H
#define TK_COMPRESS_SHIM_H
#include <stdint.h>

/* The compressed length; -1 when zlib refuses or `cap` is too small. */
int64_t tk_z_compress(int64_t format, int64_t level, const uint8_t *src, uint64_t size,
                      uint8_t *dst, uint64_t cap);
/* The uncompressed length; -1 for a corrupt or cut-short stream, -2 when it
 * is longer than `cap` (ask again with more room). */
int64_t tk_z_uncompress(int64_t format, const uint8_t *src, uint64_t size,
                        uint8_t *dst, uint64_t cap);
#endif
