/* C impl module for stdlib-project sys.mmap, the twin of mmap_shim.nim. The
 * mapping's address stays here and a HANDLE crosses; only `mapCopy` hands
 * bytes over, and only the window asked for. */
#define _DEFAULT_SOURCE 1
#include "tuck_shim.h"
#include <errno.h>
#include <fcntl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

typedef struct { uint8_t *base; int64_t size; bool live; } Mapping;
TUCK_TABLE(Mapping, maps)

static Mapping *map_of(int64_t h) {
  Mapping *m = maps_at(h);
  return m && m->live ? m : 0;
}
/* -1 not found, -2 access denied, -3 anything else. */
static int64_t why(void) {
  if (errno == ENOENT || errno == ENOTDIR) return -1;
  return errno == EACCES || errno == EPERM ? -2 : -3;
}
static int64_t map_fd(int fd) {
  Mapping m = {0, 0, true};
  struct stat st;
  if (fstat(fd, &st) != 0) return why();
  m.size = st.st_size;
  if (m.size > 0) {                    /* mmap refuses a length of zero */
    m.base = mmap(0, (size_t)m.size, PROT_READ, MAP_PRIVATE, fd, 0);
    if (m.base == MAP_FAILED) return why();
  }
  return maps_add(m);
}

/* A read-only, private mapping of the whole file: a handle, or a negative code. */
int64_t tuck_mapOpen(tk_str path) {
  char *name = tuck_cstr(path);
  int fd = open(name, O_RDONLY);
  int64_t r = fd < 0 ? why() : map_fd(fd);
  free(name);
  if (fd >= 0) close(fd);
  return r;
}
int64_t tuck_mapSize(int64_t handle) {
  Mapping *m = map_of(handle);
  return m ? m->size : -1;
}
void tuck_mapClose(int64_t handle) {
  Mapping *m = map_of(handle);
  if (!m) return;
  if (m->size > 0) munmap(m->base, (size_t)m->size);
  m->live = false;
}
/* The byte at `at`, or -1 outside the mapping. */
int64_t tuck_mapByte(int64_t handle, int64_t at) {
  Mapping *m = map_of(handle);
  return m && at >= 0 && at < m->size ? m->base[at] : -1;
}
/* The first offset >= `start` where `what` begins, or -1. */
int64_t tuck_mapFind(int64_t handle, tk_str what, int64_t start) {
  Mapping *m = map_of(handle);
  if (!m || what.len == 0) return -1;
  for (int64_t i = start < 0 ? 0 : start; i + what.len <= m->size; i++)
    if (memcmp(m->base + i, what.p, (size_t)what.len) == 0) return i;
  return -1;
}
/* [start, start + n), clamped to the mapping. */
static void clamp(const Mapping *m, int64_t start, int64_t n, int64_t *a, int64_t *b) {
  *a = start < 0 ? 0 : start;
  *b = start + n < m->size ? start + n : m->size;
}
int64_t tuck_mapCountRange(int64_t handle, int64_t value, int64_t start, int64_t n) {
  Mapping *m = map_of(handle);
  int64_t a, b, found = 0;
  if (!m) return 0;
  clamp(m, start, n, &a, &b);
  for (; a < b; a++) found += m->base[a] == value;
  return found;
}
int64_t tuck_mapCount(int64_t handle, int64_t value) {
  Mapping *m = map_of(handle);
  return m ? tuck_mapCountRange(handle, value, 0, m->size) : 0;
}
tk_seq tuck_mapCopy(int64_t handle, int64_t start, int64_t n) {
  Mapping *m = map_of(handle);
  int64_t a, b;
  if (!m) return tuck_none;
  clamp(m, start, n, &a, &b);
  return b > a ? tuck_bytes(m->base + a, b - a) : tuck_none;
}
