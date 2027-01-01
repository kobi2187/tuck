/* core.mem's secret buffers: the C every backend calls (mem.tuck declares it).
 *
 * A secret lives in memory this file allocates, locks against swapping and
 * wipes with a write the optimiser may not remove; Tuck holds its handle
 * (>= 0). Its bytes come in once, as a guarded `BufRead`, and go out one at a
 * time, when the program asks.
 */
#ifndef TK_SECRET_SHIM_H
#define TK_SECRET_SHIM_H
#include <stdint.h>

int64_t tk_secret_new(const uint8_t *bytes, uint64_t size);
int64_t tk_secret_len(int64_t h);
int64_t tk_secret_byte(int64_t h, int64_t i);
void tk_secret_wipe(int64_t h);
#endif
