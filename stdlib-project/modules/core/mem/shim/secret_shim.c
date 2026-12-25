/* C impl module for core.mem's secret buffers, the twin of secret_shim.nim. */
#define _DEFAULT_SOURCE 1
#include "tuck_shim.h"
#include <sys/mman.h>

typedef struct { uint8_t *data; int64_t len; } Secret;     /* no data: wiped */
TUCK_TABLE(Secret, secrets)

static size_t size_of(int64_t n) { return n > 1 ? (size_t)n : 1; }
static uint8_t *byte_of(int64_t h, int64_t i) {
  Secret *s = secrets_at(h);
  return s && s->data && i >= 0 && i < s->len ? s->data + i : 0;
}

/* A zeroed, locked buffer of n bytes; its handle. */
int64_t tuck_secretNew(int64_t n) {
  Secret s = {calloc(size_of(n), 1), n};
  if (!s.data) abort();
  mlock(s.data, size_of(n));
  return secrets_add(s);
}
int64_t tuck_secretLen(int64_t h) {
  Secret *s = secrets_at(h);
  return s ? s->len : 0;
}
void tuck_secretSet(int64_t h, int64_t i, int64_t v) {
  uint8_t *p = byte_of(h, i);
  if (p) *p = (uint8_t)(v & 255);
}
int64_t tuck_secretGet(int64_t h, int64_t i) {
  uint8_t *p = byte_of(h, i);
  return p ? *p : 0;
}
/* Overwrite (unremovably), unlock, free. The handle is dead afterwards. */
void tuck_secretWipe(int64_t h) {
  Secret *s = secrets_at(h);
  if (!s || !s->data) return;
  explicit_bzero(s->data, size_of(s->len));
  munlock(s->data, size_of(s->len));
  free(s->data);
  s->data = 0;
  s->len = 0;
}
