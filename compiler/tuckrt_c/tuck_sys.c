/* The Tuck runtime for the C backend: files, processes and signals (std/fs,
 * std/sys). Compiled only into a program that uses one of them.
 *
 * A function that can fail with an FsError answers TK_FS_*; one with several
 * results fills them through its last pointers. What waits does so through
 * tk_wait, and reading or writing a file through tk_offload, so that in a
 * program with tasks only the caller waits. */
#define _GNU_SOURCE 1
#include "tuck_rt.h"
#include <dirent.h>
#include <errno.h>
#include <poll.h>
#include <fcntl.h>
#include <signal.h>
#include <sys/signalfd.h>
#include <sys/timerfd.h>
#ifndef __ANDROID__
#include <spawn.h>
#endif
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

extern char **environ;

static tk_str owned(const char *p, size_t n) {
  return tk_str_copy((tk_str){(char *)p, (int64_t)n, 0});
}
/* `s` with the NUL a system call wants; the caller frees it. */
static char *zt(tk_str s) {
  char *z = tk_alloc((size_t)s.len + 1);
  if (s.len) memcpy(z, s.p, (size_t)s.len);
  z[s.len] = 0;
  return z;
}

/* --- files --------------------------------------------------------------- */
static int fs_error(int e) {
  if (e == ENOENT || e == ENOTDIR) return TK_FS_NOT_FOUND;
  if (e == EACCES || e == EPERM) return TK_FS_DENIED;
  if (e == ENOTEMPTY || e == EEXIST) return TK_FS_NOT_EMPTY;
  return TK_FS_FAILED;
}
/* A missing file is NotFound; what else went wrong depends on what was asked,
 * by the same rule as the other runtimes. */
static int io_error(int other) { return errno == ENOENT ? TK_FS_NOT_FOUND : other; }
static int open_at(tk_str path, int flags) {
  char *z = zt(path);
  int fd = open(z, flags | O_CLOEXEC, 0644), e = errno;
  tk_free(z);
  errno = e;
  return fd;
}
/* All that is left to read from `fd`. False when a read fails. */
static bool drain(int fd, tk_str *out) {
  char buf[16384];
  *out = (tk_str){0};
  for (;;) {
    ssize_t n = read(fd, buf, sizeof buf);
    if (n == 0) return true;
    if (n < 0 && errno == EINTR) continue;
    if (n < 0) { tk_str_drop(out); return false; }
    tk_str_append(out, (tk_str){buf, n, 0});
  }
}
static int read_whole(tk_str path, tk_str *out) {
  int fd = open_at(path, O_RDONLY);
  if (fd < 0) return io_error(TK_FS_FAILED);
  bool ok = drain(fd, out);
  close(fd);
  return ok ? TK_FS_OK : TK_FS_FAILED;
}
static int put(tk_str path, tk_str text, int flags) {
  int fd = open_at(path, O_WRONLY | O_CREAT | flags);
  if (fd < 0) return TK_FS_DENIED;
  int64_t at = 0;
  while (at < text.len) {
    ssize_t n = write(fd, text.p + at, (size_t)(text.len - at));
    if (n < 0 && errno == EINTR) continue;
    if (n <= 0) break;
    at += n;
  }
  return close(fd) == 0 && at == text.len ? TK_FS_OK : TK_FS_DENIED;
}
/* A file has no readiness to wait for: its reads and writes are offloaded. */
typedef struct { tk_str path, text, *out; int flags, answer; } file_job;
static void do_file(void *arg) {
  file_job *j = arg;
  j->answer = j->out ? read_whole(j->path, j->out) : put(j->path, j->text, j->flags);
}
static int file(file_job j) {
  tk_offload(do_file, &j);
  return j.answer;
}
int tk_read_file(tk_str path, tk_str *out) { return file((file_job){.path = path, .out = out}); }
int tk_write_file(tk_str path, tk_str text) {
  return file((file_job){.path = path, .text = text, .flags = O_TRUNC});
}
int tk_append_file(tk_str path, tk_str text) {
  return file((file_job){.path = path, .text = text, .flags = O_APPEND});
}
bool tk_file_exists(tk_str path) {
  struct stat st;
  char *z = zt(path);
  bool there = stat(z, &st) == 0;
  tk_free(z);
  return there;
}
int tk_remove_file(tk_str path) {
  char *z = zt(path);
  int r = unlink(z) == 0 ? TK_FS_OK : io_error(TK_FS_DENIED);
  tk_free(z);
  return r;
}
int tk_remove_folder(tk_str path) {
  char *z = zt(path);
  int r = rmdir(z) == 0 ? TK_FS_OK : fs_error(errno);
  tk_free(z);
  return r;
}
/* mkdir -p: what is there already is no failure. */
int tk_make_dir(tk_str path) {
  char *z = zt(path);
  struct stat st;
  for (char *p = z + 1; path.len && *p; p++)
    if (*p == '/') { *p = 0; mkdir(z, 0777); *p = '/'; }
  if (path.len) mkdir(z, 0777);
  int r = stat(z, &st) == 0 ? TK_FS_OK : TK_FS_FAILED;
  tk_free(z);
  return r;
}
int tk_rename_path(tk_str path, tk_str to) {
  char *a = zt(path), *b = zt(to);
  int r = rename(a, b) == 0 ? TK_FS_OK : fs_error(errno);
  tk_free(a);
  tk_free(b);
  return r;
}
int tk_path_info(tk_str path, bool *folder, bool *link, int64_t *bytes, int64_t *modified) {
  struct stat st;
  char *z = zt(path);
  int r = lstat(z, &st) == 0 ? TK_FS_OK : fs_error(errno);
  tk_free(z);
  if (r != TK_FS_OK) return r;
  *folder = S_ISDIR(st.st_mode);
  *link = S_ISLNK(st.st_mode);
  *bytes = st.st_size;
  *modified = (int64_t)st.st_mtim.tv_sec * 1000 + st.st_mtim.tv_nsec / 1000000;
  return r;
}
static int by_name(const void *a, const void *b) {
  return tk_str_cmp(*(const tk_str *)a, *(const tk_str *)b);
}
tk_seq tk_list_dir(tk_str path) {
  tk_seq r = {0};
  char *z = zt(path);
  DIR *d = opendir(z);
  tk_free(z);
  if (!d) return r;
  for (struct dirent *e; (e = readdir(d));) {
    if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")) continue;
    *(tk_str *)tk_push(&r, sizeof(tk_str)) = owned(e->d_name, strlen(e->d_name));
  }
  closedir(d);
  if (r.len) qsort(r.p, (size_t)r.len, sizeof(tk_str), by_name);
  return r;
}

/* --- the shell and the process ------------------------------------------- */
static int64_t status_code(int st) {
  return (st & 0x7f) == 0 ? (st >> 8) & 0xff : 128 + (st & 0x7f);
}
int64_t tk_run_command(tk_str line) {
  char *z = zt(line);
  fflush(stdout);
  int st = system(z);
  tk_free(z);
  return st == -1 ? 127 : WIFSIGNALED(st) ? -(int64_t)WTERMSIG(st) : status_code(st);
}
void tk_capture(tk_str line, int64_t *code, tk_str *output) {
  char *z = zt(line);
  fflush(stdout);
  FILE *f = popen(z, "r");
  tk_free(z);
  *code = 127;
  if (!f) return;
  drain(fileno(f), output);
  *code = status_code(pclose(f));
}
int64_t tk_set_env(tk_str name, tk_str value) {
  char *n = zt(name), *v = zt(value);
  int r = setenv(n, v, 1);
  tk_free(n);
  tk_free(v);
  return r;
}
int64_t tk_unset_env(tk_str name) {
  char *n = zt(name);
  int r = unsetenv(n);
  tk_free(n);
  return r;
}
tk_str tk_current_dir(void) {
  char *d = getcwd(NULL, 0);
  tk_str r = d ? owned(d, strlen(d)) : (tk_str){0};
  free(d);
  return r;
}
int64_t tk_change_dir(tk_str path) {
  char *z = zt(path);
  int r = chdir(z);
  tk_free(z);
  return r == 0 ? 0 : -1;
}
tk_str tk_exe_path(void) {
  char buf[4096];
  ssize_t n = readlink("/proc/self/exe", buf, sizeof buf);
  return n < 0 ? (tk_str){0} : owned(buf, (size_t)n);
}
int64_t tk_cpu_count(void) {
  long n = sysconf(_SC_NPROCESSORS_ONLN);
  return n > 0 ? n : 1;
}
tk_str tk_host_name(void) {
  char buf[256] = {0};
  return gethostname(buf, sizeof buf - 1) == 0 ? owned(buf, strlen(buf)) : (tk_str){0};
}

/* --- child processes with pipes ------------------------------------------ */
static void parent_end(int fd) {
  fcntl(fd, F_SETFD, FD_CLOEXEC);
  fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK);
}
/* `argv`: the program, searched on PATH, and its arguments, NUL-separated. */
static char **split_args(char *z, int64_t len) {
  size_t n = 1, k = 0;
  for (int64_t i = 0; i < len; i++) n += z[i] == 0;
  char **argv = tk_alloc((n + 1) * sizeof *argv);
  argv[k++] = z;
  for (int64_t i = 0; i < len; i++)
    if (z[i] == 0) argv[k++] = z + i + 1;
  argv[k] = NULL;
  return argv;
}
/* Start argv[0] with the pipes `p` as its stdin, stdout and stderr. */
#ifdef __ANDROID__
/* posix_spawn is Android 9's; a library runs from 8 on. A failed exec says so
 * on a pipe that a successful one closes. */
static bool start_child(char **argv, const int p[6], pid_t *child) {
  int failed[2];
  if (pipe(failed) != 0) return false;
  fcntl(failed[0], F_SETFD, FD_CLOEXEC);
  fcntl(failed[1], F_SETFD, FD_CLOEXEC);
  pid_t pid = fork();
  if (pid == 0) {
    dup2(p[0], 0); dup2(p[3], 1); dup2(p[5], 2);
    for (int i = 0; i < 6; i++) close(p[i]);
    execvp(argv[0], argv);
    if (write(failed[1], "x", 1) < 0) _exit(126);
    _exit(127);
  }
  close(failed[1]);
  char c;
  ssize_t n = 0;
  if (pid > 0)
    do n = read(failed[0], &c, 1); while (n < 0 && errno == EINTR);
  close(failed[0]);
  if (pid > 0 && n > 0) waitpid(pid, NULL, 0);
  *child = pid;
  return pid > 0 && n <= 0;
}
#else
static bool start_child(char **argv, const int p[6], pid_t *child) {
  posix_spawn_file_actions_t fa;
  posix_spawn_file_actions_init(&fa);
  posix_spawn_file_actions_adddup2(&fa, p[0], 0);
  posix_spawn_file_actions_adddup2(&fa, p[3], 1);
  posix_spawn_file_actions_adddup2(&fa, p[5], 2);
  for (int i = 0; i < 6; i++) posix_spawn_file_actions_addclose(&fa, p[i]);
  bool ok = posix_spawnp(child, argv[0], &fa, NULL, argv, environ) == 0;
  posix_spawn_file_actions_destroy(&fa);
  return ok;
}
#endif
void tk_spawn(tk_str args, int64_t *pid, int64_t *input, int64_t *output, int64_t *errors) {
  int p[6];                  /* stdin's two ends, stdout's, stderr's */
  *pid = *input = *output = *errors = -1;
  if (args.len == 0 || args.p[0] == 0) return;
  signal(SIGPIPE, SIG_IGN);  /* a closed pipe is an error, not a kill */
  for (int i = 0; i < 6; i += 2)
    if (pipe(p + i) != 0) {
      while (i-- > 0) close(p[i]);
      return;
    }
  char *z = zt(args), **argv = split_args(z, args.len);
  pid_t child;
  bool ok = start_child(argv, p, &child);
  tk_free(argv);
  tk_free(z);
  close(p[0]); close(p[3]); close(p[5]);
  if (!ok) {
    close(p[1]); close(p[2]); close(p[4]);
    return;
  }
  parent_end(p[1]); parent_end(p[2]); parent_end(p[4]);
  *pid = child; *input = p[1]; *output = p[2]; *errors = p[4];
}
/* Up to `max` bytes; "" is the end. False when `ms` pass first (-1: never). */
bool tk_fd_read_within(int64_t fd, int64_t max, int64_t ms, tk_str *out) {
  *out = (tk_str){0};
  if (max <= 0) return true;
  char *buf = tk_alloc((size_t)max);
  ssize_t n;
  do {
    struct pollfd now = {(int)fd, POLLIN, 0};           /* a read here may block */
    if (poll(&now, 1, 0) <= 0) {
      tk_fd_wait w;
      tk_begin_wait(&w, fd);
      bool ready = tk_wait(fd, false, ms);
      tk_end_wait(&w);
      if (w.closed || !ready) { tk_free(buf); return w.closed; }   /* closed is the end */
    }
    n = read((int)fd, buf, (size_t)max);
  } while (n < 0 && (errno == EAGAIN || errno == EINTR));
  if (n > 0) *out = owned(buf, (size_t)n);
  tk_free(buf);
  return true;
}
tk_str tk_fd_read(int64_t fd, int64_t max) {
  tk_str r;
  tk_fd_read_within(fd, max, -1, &r);
  return r;
}
int64_t tk_fd_write(int64_t fd, tk_str data) {
  int64_t sent = 0;
  while (sent < data.len) {
    ssize_t n = write((int)fd, data.p + sent, (size_t)(data.len - sent));
    if (n > 0) sent += n;
    else if (n < 0 && (errno == EAGAIN || errno == EINTR)) { if (!tk_wait_open(fd, true)) break; }
    else break;
  }
  return sent;
}
void tk_fd_close(int64_t fd) { tk_close_fd(fd); }
int64_t tk_wait_process(int64_t pid) {
  int st;
  for (;;) {
    if (waitpid((pid_t)pid, &st, 0) >= 0) return status_code(st);
    if (errno != EINTR) return 127;
  }
}
bool tk_poll_process(int64_t pid, int64_t *code) {
  int st;
  pid_t w = waitpid((pid_t)pid, &st, WNOHANG);
  *code = w < 0 ? 127 : status_code(st);
  return w != 0;
}
int64_t tk_kill_process(int64_t pid, int64_t sig) {
  return kill((pid_t)pid, (int)sig) == 0 ? 0 : -1;
}

/* --- signals as values: blocked, then taken one at a time ----------------- */
static sigset_t watched;
static int sigfd = -1;
void tk_watch_signal(int64_t number) {
  if (sigfd < 0) sigemptyset(&watched);
  sigaddset(&watched, (int)number);
  sigprocmask(SIG_BLOCK, &watched, NULL);
  sigfd = signalfd(sigfd, &watched, SFD_NONBLOCK | SFD_CLOEXEC);
}
bool tk_next_signal(int64_t ms, int64_t *number) {
  struct signalfd_siginfo got;
  if (sigfd < 0) return false;
  while (read(sigfd, &got, sizeof got) != (ssize_t)sizeof got)
    if (!tk_wait(sigfd, false, ms)) return false;
  *number = got.ssi_signo;
  return true;
}
/* A descriptor that becomes readable once, after `ms`. */
int64_t tk_open_source(int64_t ms) {
  struct itimerspec t = {{0, 0}, {ms / 1000, ms <= 0 ? 1 : (ms % 1000) * 1000000}};
  int fd = timerfd_create(CLOCK_MONOTONIC, TFD_CLOEXEC);
  if (fd >= 0) timerfd_settime(fd, 0, &t, NULL);
  return fd;
}
void tk_raise_signal(int64_t number) { raise((int)number); }
