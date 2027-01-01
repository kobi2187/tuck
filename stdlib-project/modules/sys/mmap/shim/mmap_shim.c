/* sys.mmap, the one C file every backend links (mmap_shim.h says what each fn
 * takes and gives). */
#define _DEFAULT_SOURCE 1
#include "mmap_shim.h"
#include "tuck_handles.h"
#include <errno.h>
#include <fcntl.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

typedef struct { uint8_t *base; int64_t size; } mapping;
static tuck_handles maps = TUCK_HANDLES;
#define MAP(h) ((mapping *)tuck_handle_at(&maps, h))

static int64_t why(void) {
  if (errno == ENOENT || errno == ENOTDIR) return -1;
  return errno == EACCES || errno == EPERM ? -2 : -3;
}

static int64_t map_fd(int fd) {
  struct stat st;
  mapping *m;
  if (fstat(fd, &st) != 0) return why();
  m = calloc(1, sizeof *m);
  if (!m) abort();
  m->size = st.st_size;
  if (m->size > 0) {                    /* mmap refuses a length of zero */
    m->base = mmap(NULL, (size_t)m->size, PROT_READ, MAP_PRIVATE, fd, 0);
    if (m->base == MAP_FAILED) {
      int64_t r = why();
      free(m);
      return r;
    }
  }
  return tuck_handle_add(&maps, m);
}

int64_t tk_map_open(const uint8_t *path, uint64_t size) {
  char *name = malloc((size_t)size + 1);
  int fd;
  int64_t r;
  if (!name) abort();
  memcpy(name, path, (size_t)size);
  name[size] = 0;
  fd = open(name, O_RDONLY);
  r = fd < 0 ? why() : map_fd(fd);
  free(name);
  if (fd >= 0) close(fd);
  return r;
}

int64_t tk_map_size(int64_t h) {
  mapping *m = MAP(h);
  return m ? m->size : -1;
}

void tk_map_close(int64_t h) {
  mapping *m = tuck_handle_take(&maps, h);
  if (!m) return;
  if (m->size > 0) munmap(m->base, (size_t)m->size);
  free(m);
}

int64_t tk_map_byte(int64_t h, int64_t at) {
  mapping *m = MAP(h);
  return m && at >= 0 && at < m->size ? m->base[at] : -1;
}

int64_t tk_map_find(int64_t h, const uint8_t *what, uint64_t size, int64_t start) {
  mapping *m = MAP(h);
  int64_t n = (int64_t)size;
  if (!m || n == 0) return -1;
  for (int64_t i = start < 0 ? 0 : start; i + n <= m->size; i++)
    if (memcmp(m->base + i, what, (size_t)n) == 0) return i;
  return -1;
}

/* [start, start + n), clamped to the mapping. */
static void clamp(const mapping *m, int64_t start, int64_t n, int64_t *a, int64_t *b) {
  *a = start < 0 ? 0 : start;
  *b = start + n < m->size ? start + n : m->size;
}

int64_t tk_map_count(int64_t h, int64_t value, int64_t start, int64_t n) {
  mapping *m = MAP(h);
  int64_t a, b, found = 0;
  if (!m) return 0;
  clamp(m, start, n, &a, &b);
  for (; a < b; a++) found += m->base[a] == value;
  return found;
}

int64_t tk_map_copy(int64_t h, int64_t start, int64_t n, uint8_t *dst, uint64_t cap) {
  mapping *m = MAP(h);
  int64_t a, b;
  if (!m) return 0;
  clamp(m, start, n, &a, &b);
  if (b <= a) return 0;
  if ((uint64_t)(b - a) > cap) b = a + (int64_t)cap;
  memcpy(dst, m->base + a, (size_t)(b - a));
  return b - a;
}
