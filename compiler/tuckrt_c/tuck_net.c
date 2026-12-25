/* The Tuck runtime for the C backend: std/net, TCP. Compiled only into a
 * program that uses it.
 *
 * Every socket is non-blocking, and what is not ready is waited for through
 * tk_wait, so in a program with tasks only the caller waits. A function
 * answers TK_NET_* and fills its result through its last pointer. */
#define _GNU_SOURCE 1
#include "tuck_rt.h"
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

static int failed(int e) {
  switch (e) {
  case ECONNREFUSED: return TK_NET_REFUSED;
  case EADDRINUSE: return TK_NET_IN_USE;
  case ENETUNREACH: case EHOSTUNREACH: return TK_NET_UNREACHABLE;
  case EPIPE: case ECONNRESET: return TK_NET_CLOSED;
  default: return TK_NET_FAILED;
  }
}
static int give_up(int fd, int e) {
  close(fd);
  return failed(e);
}
static bool not_ready(void) { return errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR; }
static void non_blocking(int fd) { fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) | O_NONBLOCK); }

int tk_net_listen(int64_t port, int64_t *out) {
  int fd = socket(AF_INET, SOCK_STREAM, 0), yes = 1;
  struct sockaddr_in at = {.sin_family = AF_INET, .sin_port = htons((uint16_t)port)};
  if (fd < 0) return failed(errno);
  /* a restarted server does not trip over its own closing connections */
  setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof yes);
  if (bind(fd, (struct sockaddr *)&at, sizeof at) < 0 || listen(fd, 64) < 0) return give_up(fd, errno);
  non_blocking(fd);
  *out = fd;
  return TK_NET_OK;
}
int tk_net_accept(int64_t fd, int64_t *out) {
  for (;;) {
    int c = accept((int)fd, 0, 0);
    if (c >= 0) {
      non_blocking(c);
      *out = c;
      return TK_NET_OK;
    }
    if (!not_ready()) return failed(errno);
    tk_wait(fd, false, -1);
  }
}
/* A dotted address only: looking a name up would block. */
int tk_net_connect(tk_str host, int64_t port, int64_t *out) {
  struct sockaddr_in at = {.sin_family = AF_INET, .sin_port = htons((uint16_t)port)};
  char name[64];
  int fd, e = 0;
  socklen_t n = sizeof e;
  if (host.len >= (int64_t)sizeof name) return TK_NET_UNREACHABLE;
  memcpy(name, host.p ? host.p : "", (size_t)host.len);
  name[host.len] = 0;
  if (inet_pton(AF_INET, name, &at.sin_addr) != 1) return TK_NET_UNREACHABLE;
  if ((fd = socket(AF_INET, SOCK_STREAM, 0)) < 0) return failed(errno);
  non_blocking(fd);
  if (connect(fd, (struct sockaddr *)&at, sizeof at) < 0) {
    if (errno != EINPROGRESS) return give_up(fd, errno);
    tk_wait(fd, true, -1);
    getsockopt(fd, SOL_SOCKET, SO_ERROR, &e, &n);   /* how it really went */
    if (e != 0) return give_up(fd, e);
  }
  *out = fd;
  return TK_NET_OK;
}
/* Up to `max` bytes; none means the peer closed. */
int tk_net_recv(int64_t fd, int64_t max, tk_str *out) {
  ssize_t n = 0;
  *out = (tk_str){0};
  if (max <= 0) return TK_NET_OK;
  char *buf = tk_alloc((size_t)max);
  for (;;) {
    n = recv((int)fd, buf, (size_t)max, MSG_DONTWAIT);
    if (n >= 0 || !not_ready()) break;
    tk_wait(fd, false, -1);
  }
  int e = errno;
  if (n > 0) *out = tk_str_copy((tk_str){buf, n, 0});
  tk_free(buf);
  return n < 0 ? failed(e) : TK_NET_OK;
}
int tk_net_send(int64_t fd, tk_str data, int64_t *sent) {
  while (*sent < data.len) {
    ssize_t n = send((int)fd, data.p + *sent, (size_t)(data.len - *sent), MSG_NOSIGNAL);
    if (n > 0) *sent += n;
    else if (not_ready()) tk_wait(fd, true, -1);
    else return failed(errno);
  }
  return TK_NET_OK;
}
/* Ends the conversation both ways: whoever waits to read gets no data. */
void tk_net_shutdown(int64_t fd) { shutdown((int)fd, SHUT_RDWR); }
void tk_net_close(int64_t fd) { close((int)fd); }
