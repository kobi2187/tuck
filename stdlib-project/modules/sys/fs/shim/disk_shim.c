/* sys.fs (module `disk`), the one C file every backend links (disk_shim.h
 * says what each fn takes and gives). Each is one step in the operating
 * system, so nothing can slip in between a question and its answer. */
#define _GNU_SOURCE 1
#include "disk_shim.h"
#include "tuck_handles.h"
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static tuck_handles dirs = TUCK_HANDLES;

/* What went wrong, negated (disk_shim.h). */
static int64_t failed(void) {
  switch (errno) {
  case ENOENT: case ENOTDIR: return -1;
  case EACCES: case EPERM: return -2;
  case EEXIST: case ENOTEMPTY: return -3;
  default: return -4;
  }
}

/* `size` bytes with the NUL C wants; free() it. */
static char *cpath(const uint8_t *p, uint64_t size) {
  char *s = malloc((size_t)size + 1);
  if (!s) abort();
  if (size) memcpy(s, p, (size_t)size);
  s[size] = 0;
  return s;
}

int64_t tk_dir_open(const uint8_t *path, uint64_t size) {
  char *name = cpath(path, size);
  DIR *d = opendir(name);
  free(name);
  return d ? tuck_handle_add(&dirs, d) : failed();
}

/* The next name, not `.` or `..`, into `dst`; 0 at the end. */
int64_t tk_dir_next(int64_t h, uint8_t *dst, uint64_t cap) {
  DIR *d = tuck_handle_at(&dirs, h);
  struct dirent *e;
  if (!d) return -4;
  for (errno = 0; (e = readdir(d)) != NULL; errno = 0) {
    size_t n = strlen(e->d_name);
    if (strcmp(e->d_name, ".") == 0 || strcmp(e->d_name, "..") == 0) continue;
    if (n > cap) return -4;
    memcpy(dst, e->d_name, n);
    return (int64_t)n;
  }
  return errno ? failed() : 0;
}

void tk_dir_close(int64_t h) {
  DIR *d = tuck_handle_take(&dirs, h);
  if (d) closedir(d);
}

/* A new folder named `start` and six random characters, only its user's. */
int64_t tk_disk_unique(const uint8_t *start, uint64_t size, uint8_t *dst, uint64_t cap) {
  char *path = malloc((size_t)size + 7);
  int64_t r;
  if (!path) abort();
  if (size) memcpy(path, start, (size_t)size);
  memcpy(path + size, "XXXXXX", 7);
  if (!mkdtemp(path)) r = failed();
  else if (size + 6 > cap) r = -4;
  else {
    memcpy(dst, path, (size_t)size + 6);
    r = (int64_t)size + 6;
  }
  free(path);
  return r;
}

/* An empty file at `dst`, with `src`'s permissions; 0, or what went wrong. */
int64_t tk_disk_like(const uint8_t *src, uint64_t srcSize, const uint8_t *dst, uint64_t dstSize) {
  char *from = cpath(src, srcSize), *to = cpath(dst, dstSize);
  struct stat st;
  int64_t r = 0;
  if (stat(from, &st) != 0) r = failed();
  else {
    /* closed to everyone else until it has the mode it is to keep */
    int fd = open(to, O_WRONLY | O_CREAT, 0600);
    if (fd < 0) r = failed();
    else {
      if (fchmod(fd, st.st_mode & 0777) != 0 || ftruncate(fd, 0) != 0) r = failed();
      close(fd);
    }
  }
  free(from);
  free(to);
  return r;
}

/* The symbolic link `src`, made again at `dst`; 0, or what went wrong. */
int64_t tk_disk_link(const uint8_t *src, uint64_t srcSize, const uint8_t *dst, uint64_t dstSize) {
  char *from = cpath(src, srcSize), *to = cpath(dst, dstSize);
  char target[4097];
  ssize_t n = readlink(from, target, sizeof target - 1);
  int64_t r = 0;
  if (n < 0) r = failed();
  else {
    target[n] = 0;
    if (symlink(target, to) != 0) r = failed();
  }
  free(from);
  free(to);
  return r;
}
