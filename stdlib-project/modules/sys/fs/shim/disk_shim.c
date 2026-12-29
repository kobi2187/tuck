/* C impl module for stdlib-project sys.fs, the twin of disk_shim.nim. */
#define _GNU_SOURCE 1
#include "tuck_shim.h"
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

/* 1 not found, 2 access denied, 3 in the way, 4 anything else. */
static int64_t why(void) {
  switch (errno) {
  case ENOENT: case ENOTDIR: return 1;
  case EACCES: case EPERM: return 2;
  case EEXIST: case ENOTEMPTY: return 3;
  default: return 4;
  }
}
static tk_seq failed(void) {
  char c = (char)('0' + why());
  return tuck_bytes(&c, 1);
}

/* "/a/b": every name in the folder. */
tk_seq tuck_diskNames(tk_str path) {
  char *name = tuck_cstr(path);
  DIR *d = opendir(name);
  free(name);
  if (!d) return failed();
  char *out = 0;
  size_t len = 0, cap = 0;
  struct dirent *e;
  for (errno = 0; (e = readdir(d)) != 0; errno = 0) {
    if (strcmp(e->d_name, ".") == 0 || strcmp(e->d_name, "..") == 0) continue;
    size_t n = strlen(e->d_name);
    if (len + n + 1 > cap) {
      cap = (len + n + 1) * 2;
      out = realloc(out, cap);
      if (!out) abort();
    }
    out[len] = '/';
    memcpy(out + len + 1, e->d_name, n);
    len += n + 1;
  }
  tk_seq r = errno != 0 ? failed() : tuck_bytes(out, (int64_t)len);
  free(out);
  closedir(d);
  return r;
}

tk_seq tuck_diskUnique(tk_str start) {
  char *path = malloc((size_t)start.len + 7);
  if (!path) abort();
  if (start.len) memcpy(path, start.p, (size_t)start.len);
  memcpy(path + start.len, "XXXXXX", 7);
  tk_seq r = mkdtemp(path) ? tuck_bytes(path, start.len + 6) : failed();
  free(path);
  return r;
}

int64_t tuck_diskLike(tk_str src, tk_str dst) {
  char *from = tuck_cstr(src), *to = tuck_cstr(dst);
  struct stat st;
  int64_t r = 0;
  if (stat(from, &st) != 0) r = why();
  else {
    /* closed to everyone else until it has the mode it is to keep */
    int fd = open(to, O_WRONLY | O_CREAT, 0600);
    if (fd < 0) r = why();
    else {
      if (fchmod(fd, st.st_mode & 0777) != 0 || ftruncate(fd, 0) != 0) r = why();
      close(fd);
    }
  }
  free(from);
  free(to);
  return r;
}

int64_t tuck_diskLink(tk_str src, tk_str dst) {
  char *from = tuck_cstr(src), *to = tuck_cstr(dst);
  char target[4097];
  ssize_t n = readlink(from, target, sizeof target - 1);
  int64_t r = 0;
  if (n < 0) r = why();
  else {
    target[n] = 0;
    if (symlink(target, to) != 0) r = why();
  }
  free(from);
  free(to);
  return r;
}
