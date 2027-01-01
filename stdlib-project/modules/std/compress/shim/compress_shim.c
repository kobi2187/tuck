/* std.compress's zlib formats, the one C file every backend links
 * (compress_shim.h says what each fn takes and gives). */
#include "compress_shim.h"
#include <zlib.h>
#pragma comment(lib, "z")

static int window_bits(int64_t format) { return format == 0 ? -15 : format == 1 ? 15 : 31; }
static int fits(uint64_t n) { return n <= (uint64_t)(uInt)-1; }

int64_t tk_z_compress(int64_t format, int64_t level, const uint8_t *src, uint64_t size,
                      uint8_t *dst, uint64_t cap) {
  z_stream s = {0};
  int rc;
  if (!fits(size) || !fits(cap)) return -1;
  if (deflateInit2(&s, (int)level, Z_DEFLATED, window_bits(format), 8, Z_DEFAULT_STRATEGY) != Z_OK)
    return -1;
  s.next_in = (Bytef *)src;
  s.avail_in = (uInt)size;
  s.next_out = dst;
  s.avail_out = (uInt)cap;
  rc = deflate(&s, Z_FINISH);
  deflateEnd(&s);
  return rc == Z_STREAM_END ? (int64_t)s.total_out : -1;
}

int64_t tk_z_uncompress(int64_t format, const uint8_t *src, uint64_t size,
                        uint8_t *dst, uint64_t cap) {
  z_stream s = {0};
  int rc;
  if (!fits(size) || !fits(cap)) return -1;
  if (inflateInit2(&s, window_bits(format)) != Z_OK) return -1;
  s.next_in = (Bytef *)src;
  s.avail_in = (uInt)size;
  s.next_out = dst;
  s.avail_out = (uInt)cap;
  rc = inflate(&s, Z_FINISH);
  inflateEnd(&s);
  if (rc == Z_STREAM_END) return (int64_t)s.total_out;
  /* out of room with input left, or mid-stream exactly at the end of it */
  if ((rc == Z_BUF_ERROR || rc == Z_OK) && s.avail_out == 0) return -2;
  return -1;
}
