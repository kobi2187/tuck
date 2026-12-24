/* C impl module for examples/34-ffi-cstring, the twin of zlib_shim.nim, .odin
 * and .d. libz owns the text; a copy crosses into Tuck. */
#include "tuck_shim.h"
#include <zlib.h>
#pragma comment(lib, "z")

tk_str tuck_zlibVersion(void) {
  const char *v = zlibVersion();
  return tk_str_copy((tk_str){(char *)v, (int64_t)strlen(v), 0});
}
