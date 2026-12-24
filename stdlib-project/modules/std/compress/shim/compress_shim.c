/* C impl module for std.compress, the twin of compress_shim.nim. DEFLATE, zlib
 * and gzip are zlib's; Zstandard is libzstd's. What uncompresses answers a
 * leading 1 and the bytes, or a single 0. */
#include "tuck_shim.h"
#include <zlib.h>
#include <zstd.h>
#pragma comment(lib, "z")
#pragma comment(lib, "zstd")

static const uint8_t failed[1] = {0};
static int window_bits(int64_t format) { return format == 0 ? -15 : format == 1 ? 15 : 31; }
static tk_seq room(int64_t n) {        /* owned, and n long */
  tk_seq s = {0, 0, 0};
  tk_seq_room(&s, n, 1);
  s.len = n;
  return s;
}
static tk_seq fail(tk_seq *s) {
  tk_seq_free(s);
  return tuck_bytes(failed, 1);
}

tk_seq tuck_zCompress(int64_t format, int64_t level, tk_seq data) {
  z_stream s = {0};
  tk_seq out;
  int rc;
  if (deflateInit2(&s, (int)level, Z_DEFLATED, window_bits(format), 8, Z_DEFAULT_STRATEGY) != Z_OK)
    return tuck_none;
  out = room(data.len + data.len / 1000 + 64);
  s.next_in = data.p;
  s.avail_in = (uInt)data.len;
  s.next_out = out.p;
  s.avail_out = (uInt)out.len;
  rc = deflate(&s, Z_FINISH);
  out.len = (int64_t)s.total_out;
  deflateEnd(&s);
  if (rc != Z_STREAM_END) tk_seq_free(&out);
  return out;
}
tk_seq tuck_zUncompress(int64_t format, tk_seq data, int64_t limit) {
  z_stream s = {0};
  tk_seq out = {0, 0, 0};
  int64_t total = 0;
  int rc = Z_OK;
  if (inflateInit2(&s, window_bits(format)) != Z_OK) return fail(&out);
  s.next_in = data.p;
  s.avail_in = (uInt)data.len;
  out = room((data.len * 4 > 256 ? data.len * 4 : 256) + 1);
  for (;;) {
    if (total + 1 >= out.len) {
      if (out.len > limit + 1) { rc = Z_BUF_ERROR; break; }
      tk_seq_room(&out, out.len, 1);
      out.len *= 2;
    }
    s.next_out = (uint8_t *)out.p + 1 + total;
    s.avail_out = (uInt)(out.len - 1 - total);
    rc = inflate(&s, Z_NO_FLUSH);
    total = (int64_t)s.total_out;
    if (rc != Z_OK || (s.avail_in == 0 && s.avail_out != 0)) break;
  }
  inflateEnd(&s);
  if (rc != Z_STREAM_END || total > limit) return fail(&out);
  ((uint8_t *)out.p)[0] = 1;
  out.len = total + 1;
  return out;
}
tk_seq tuck_zstdCompress(int64_t level, tk_seq data) {
  size_t cap = ZSTD_compressBound((size_t)data.len), n;
  tk_seq out = room((int64_t)cap + 1);
  n = ZSTD_compress(out.p, cap, data.p, (size_t)data.len, (int)level);
  if (ZSTD_isError(n)) tk_seq_free(&out);
  else out.len = (int64_t)n;
  return out;
}
tk_seq tuck_zstdDecompress(tk_seq data, int64_t limit) {
  unsigned long long size = ZSTD_getFrameContentSize(data.p, (size_t)data.len);
  tk_seq out = {0, 0, 0};
  size_t n;
  if (size >= INT32_MAX || (int64_t)size > limit) return fail(&out);
  out = room((int64_t)size + 1);
  n = ZSTD_decompress((uint8_t *)out.p + 1, (size_t)size, data.p, (size_t)data.len);
  if (ZSTD_isError(n) || n != size) return fail(&out);
  ((uint8_t *)out.p)[0] = 1;
  return out;
}
