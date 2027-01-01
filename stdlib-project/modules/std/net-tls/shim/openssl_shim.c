/* std.net-tls' OpenSSL driver, the one C file every backend links
 * (openssl_shim.h says what each fn takes and gives). */
#define _DEFAULT_SOURCE 1
#include "openssl_shim.h"
#include "tuck_handles.h"
#include <netdb.h>
#include <openssl/pem.h>
#include <openssl/ssl.h>
#include <openssl/x509.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>
#pragma comment(lib, "ssl")
#pragma comment(lib, "crypto")

typedef struct { SSL *ssl; SSL_CTX *ctx; int fd; } conn;
static tuck_handles certs = TUCK_HANDLES, conns = TUCK_HANDLES;
#define CERT(h) ((X509 *)tuck_handle_at(&certs, h))
#define CONN(c) ((conn *)tuck_handle_at(&conns, c))

static int fits(uint64_t n) { return n <= 0x7fffffff; }

static char *cstr(const uint8_t *p, uint64_t size) {
  char *s = malloc((size_t)size + 1);
  if (!s) abort();
  memcpy(s, p, (size_t)size);
  s[size] = 0;
  return s;
}

int64_t tk_cert_from_pem(const uint8_t *pem, uint64_t size) {
  BIO *bio;
  X509 *x;
  if (!fits(size)) return -1;
  bio = BIO_new_mem_buf(size ? (const void *)pem : "", (int)size);
  x = bio ? PEM_read_bio_X509(bio, NULL, NULL, NULL) : NULL;
  BIO_free(bio);
  return x ? tuck_handle_add(&certs, x) : -1;
}

int64_t tk_cert_name(int64_t h, int64_t which, uint8_t *dst, uint64_t cap) {
  X509 *x = CERT(h);
  char buf[256];
  int n;
  if (!x) return -1;
  n = X509_NAME_get_text_by_NID(which ? X509_get_issuer_name(x) : X509_get_subject_name(x),
                                NID_commonName, buf, sizeof buf);
  if (n < 0 || (uint64_t)n > cap) return -1;
  memcpy(dst, buf, (size_t)n);
  return n;
}

int64_t tk_cert_time_ms(int64_t h, int64_t which) {
  X509 *x = CERT(h);
  ASN1_TIME *epoch;
  int days = 0, secs = 0, ok;
  if (!x) return 0;
  epoch = ASN1_TIME_set(NULL, 0);
  ok = ASN1_TIME_diff(&days, &secs, epoch, which ? X509_get0_notAfter(x) : X509_get0_notBefore(x));
  ASN1_TIME_free(epoch);
  return ok == 1 ? (int64_t)days * 86400000 + (int64_t)secs * 1000 : 0;
}

void tk_cert_free(int64_t h) {
  X509_free(tuck_handle_take(&certs, h));    /* X509_free(NULL) does nothing */
}

static int dial(const char *host, int64_t port) {
  struct addrinfo want, *all = NULL;
  char service[24];
  int fd = -1;
  memset(&want, 0, sizeof want);
  want.ai_family = AF_INET;
  want.ai_socktype = SOCK_STREAM;
  snprintf(service, sizeof service, "%d", (int)(uint16_t)port);
  if (getaddrinfo(host, service, &want, &all) != 0) return -1;
  for (struct addrinfo *a = all; a && fd < 0; a = a->ai_next) {
    fd = socket(a->ai_family, a->ai_socktype, a->ai_protocol);
    if (fd >= 0 && connect(fd, a->ai_addr, a->ai_addrlen) != 0) {
      close(fd);
      fd = -1;
    }
  }
  freeaddrinfo(all);
  return fd;
}

static int64_t handshake(conn *c, const char *host, int verify) {
  int named;
  int64_t bad;
  SSL_CTX_set_default_verify_paths(c->ctx);
  SSL_CTX_set_verify(c->ctx, verify ? SSL_VERIFY_PEER : SSL_VERIFY_NONE, NULL);
  c->ssl = SSL_new(c->ctx);
  SSL_set_fd(c->ssl, c->fd);
  SSL_set_tlsext_host_name(c->ssl, host);
  /* A trusted certificate is not enough: it must be this host's (or address's). */
  named = !verify || SSL_set1_host(c->ssl, host) == 1;
  if (named && SSL_connect(c->ssl) == 1) return tuck_handle_add(&conns, c);
  bad = !named || (verify && SSL_get_verify_result(c->ssl) != X509_V_OK) ? -3 : -2;
  SSL_free(c->ssl);
  return bad;
}

int64_t tk_tls_connect(const uint8_t *host, uint64_t size, int64_t port, int64_t verify) {
  char *name = cstr(host, size);
  conn *c = calloc(1, sizeof *c);
  int64_t r = -1;
  if (!c) abort();
  c->fd = dial(name, port);
  if (c->fd >= 0) {
    signal(SIGPIPE, SIG_IGN);  /* OpenSSL writes to the socket itself: a peer that left is an error, not a kill */
    c->ctx = SSL_CTX_new(TLS_client_method());
    r = c->ctx ? handshake(c, name, verify == 1) : -2;
    if (r < 0) {
      SSL_CTX_free(c->ctx);
      close(c->fd);
    }
  }
  if (r < 0) free(c);
  free(name);
  return r;
}

int64_t tk_tls_chain_len(int64_t c) {
  conn *at = CONN(c);
  STACK_OF(X509) *st = at ? SSL_get_peer_cert_chain(at->ssl) : NULL;
  return st ? sk_X509_num(st) : 0;
}

int64_t tk_tls_chain_cert(int64_t c, int64_t i) {
  X509 *x;
  if (i < 0 || i >= tk_tls_chain_len(c)) return -1;
  x = sk_X509_value(SSL_get_peer_cert_chain(CONN(c)->ssl), (int)i);
  X509_up_ref(x);    /* the handle's own reference, good after the connection closes */
  return tuck_handle_add(&certs, x);
}

int64_t tk_tls_send(int64_t c, const uint8_t *data, uint64_t size) {
  conn *at = CONN(c);
  return at && size && fits(size) ? SSL_write(at->ssl, data, (int)size) : 0;
}

int64_t tk_tls_recv(int64_t c, uint8_t *dst, uint64_t cap) {
  conn *at = CONN(c);
  return at && cap && fits(cap) ? SSL_read(at->ssl, dst, (int)cap) : 0;
}

void tk_tls_close(int64_t c) {
  conn *at = tuck_handle_take(&conns, c);
  if (!at) return;
  SSL_shutdown(at->ssl);
  SSL_free(at->ssl);
  SSL_CTX_free(at->ctx);
  close(at->fd);
  free(at);
}
