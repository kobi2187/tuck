/* core.mem's secret buffers, the one C file every backend links
 * (secret_shim.h says what each fn takes and gives). */
#define _DEFAULT_SOURCE 1
#include "secret_shim.h"
#include "tuck_handles.h"
#include <string.h>
#include <sys/mman.h>

typedef struct { uint8_t *data; int64_t len; } secret;
static tuck_handles secrets = TUCK_HANDLES;

static size_t room(int64_t n) { return n > 1 ? (size_t)n : 1; }

/* A locked copy of `size` bytes; its handle. */
int64_t tk_secret_new(const uint8_t *bytes, uint64_t size) {
  secret *s = malloc(sizeof *s);
  if (!s) abort();
  s->len = (int64_t)size;
  s->data = calloc(room(s->len), 1);
  if (!s->data) abort();
  mlock(s->data, room(s->len));
  if (size) memcpy(s->data, bytes, (size_t)size);
  return tuck_handle_add(&secrets, s);
}

int64_t tk_secret_len(int64_t h) {
  secret *s = tuck_handle_at(&secrets, h);
  return s ? s->len : 0;
}

/* Byte `i`, or 0 past the end or after a wipe. */
int64_t tk_secret_byte(int64_t h, int64_t i) {
  secret *s = tuck_handle_at(&secrets, h);
  return s && i >= 0 && i < s->len ? s->data[i] : 0;
}

/* Overwrite (unremovably), unlock, free. The handle names nothing afterwards. */
void tk_secret_wipe(int64_t h) {
  secret *s = tuck_handle_take(&secrets, h);
  if (!s) return;
  explicit_bzero(s->data, room(s->len));
  munlock(s->data, room(s->len));
  free(s->data);
  free(s);
}
