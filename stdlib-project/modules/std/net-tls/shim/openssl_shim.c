/* C impl module for std.net-tls' OpenSSL driver, the twin of openssl_shim.nim.
 * X509 and SSL pointers stay in these tables; Tuck holds handles. */
#define _DEFAULT_SOURCE 1
#include "tuck_shim.h"
#include <netdb.h>
#include <openssl/pem.h>
#include <openssl/ssl.h>
#include <openssl/x509.h>
#include <signal.h>
#include <stdio.h>
#include <sys/socket.h>
#include <unistd.h>
#pragma comment(lib, "ssl")
#pragma comment(lib, "crypto")

typedef struct { SSL *ssl; SSL_CTX *ctx; int fd; } Conn;    /* no ssl: closed */
TUCK_TABLE(X509 *, certs)
TUCK_TABLE(Conn, conns)

static X509 *cert_of(int64_t h) { return certs_at(h) ? *certs_at(h) : 0; }
static Conn *conn_of(int64_t c) { return conns_at(c) && conns_at(c)->ssl ? conns_at(c) : 0; }

/* A certificate handle >= 0, or -1 when the text is not a PEM certificate. */
int64_t tuck_certFromPem(tk_str pem) {
  BIO *bio = BIO_new_mem_buf(pem.len ? pem.p : "", (int)pem.len);
  X509 *x = bio ? PEM_read_bio_X509(bio, 0, 0, 0) : 0;
  BIO_free(bio);
  return x ? certs_add(x) : -1;
}
static tk_seq name_text(X509_NAME *n) {
  char buf[256];
  return tuck_bytes(buf, X509_NAME_get_text_by_NID(n, NID_commonName, buf, sizeof buf));
}
tk_seq tuck_certSubject(int64_t h) {
  return cert_of(h) ? name_text(X509_get_subject_name(cert_of(h))) : tuck_none;
}
tk_seq tuck_certIssuer(int64_t h) {
  return cert_of(h) ? name_text(X509_get_issuer_name(cert_of(h))) : tuck_none;
}
static int64_t epoch_ms(const ASN1_TIME *t) {
  ASN1_TIME *epoch = ASN1_TIME_set(0, 0);
  int days = 0, secs = 0;
  int ok = ASN1_TIME_diff(&days, &secs, epoch, t);
  ASN1_TIME_free(epoch);
  return ok == 1 ? (int64_t)days * 86400000 + (int64_t)secs * 1000 : 0;
}
int64_t tuck_certNotBeforeMs(int64_t h) {
  return cert_of(h) ? epoch_ms(X509_get0_notBefore(cert_of(h))) : 0;
}
int64_t tuck_certNotAfterMs(int64_t h) {
  return cert_of(h) ? epoch_ms(X509_get0_notAfter(cert_of(h))) : 0;
}

static int dial(const char *host, int64_t port) {
  struct addrinfo want = {0}, *all = 0;
  char service[24];
  int fd = -1;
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
static int64_t handshake(Conn c, const char *host, bool verify) {
  SSL_CTX_set_default_verify_paths(c.ctx);
  SSL_CTX_set_verify(c.ctx, verify ? SSL_VERIFY_PEER : SSL_VERIFY_NONE, 0);
  c.ssl = SSL_new(c.ctx);
  SSL_set_fd(c.ssl, c.fd);
  SSL_set_tlsext_host_name(c.ssl, host);
  /* A trusted certificate is not enough: it must be this host's (or address's). */
  bool named = !verify || SSL_set1_host(c.ssl, host) == 1;
  if (named && SSL_connect(c.ssl) == 1) return conns_add(c);
  int64_t bad = !named || (verify && SSL_get_verify_result(c.ssl) != X509_V_OK) ? -3 : -2;
  SSL_free(c.ssl);
  return bad;
}
/* A connection handle >= 0; -1 no TCP, -2 handshake refused, -3 verification
 * failed (only when `verify` is 1). */
int64_t tuck_tlsConnect(tk_str host, int64_t port, int64_t verify) {
  char *name = tuck_cstr(host);
  Conn c = {0, 0, dial(name, port)};
  int64_t r = -1;
  if (c.fd >= 0) {
    signal(SIGPIPE, SIG_IGN);  /* OpenSSL writes to the socket itself: a peer that left is an error, not a kill */
    c.ctx = SSL_CTX_new(TLS_client_method());
    r = c.ctx ? handshake(c, name, verify == 1) : -2;
    if (r < 0) {
      SSL_CTX_free(c.ctx);
      close(c.fd);
    }
  }
  free(name);
  return r;
}
int64_t tuck_tlsChainLen(int64_t c) {
  STACK_OF(X509) *st = conn_of(c) ? SSL_get_peer_cert_chain(conn_of(c)->ssl) : 0;
  return st ? sk_X509_num(st) : 0;
}
/* A handle for the i-th certificate the peer sent (leaf first), or -1. */
int64_t tuck_tlsChainCert(int64_t c, int64_t i) {
  if (i < 0 || i >= tuck_tlsChainLen(c)) return -1;
  return certs_add(sk_X509_value(SSL_get_peer_cert_chain(conn_of(c)->ssl), (int)i));
}
int64_t tuck_tlsSend(int64_t c, tk_str data) {
  return conn_of(c) && data.len ? SSL_write(conn_of(c)->ssl, data.p, (int)data.len) : 0;
}
tk_seq tuck_tlsRecv(int64_t c, int64_t max) {
  tk_seq r = {0, 0, 0};
  int n;
  if (!conn_of(c) || max <= 0) return r;
  tk_seq_room(&r, max, 1);
  n = SSL_read(conn_of(c)->ssl, r.p, (int)max);
  if (n <= 0) tk_seq_free(&r);
  else r.len = n;
  return r;
}
void tuck_tlsClose(int64_t c) {
  Conn *at = conn_of(c);
  if (!at) return;
  SSL_shutdown(at->ssl);
  SSL_free(at->ssl);
  SSL_CTX_free(at->ctx);
  close(at->fd);
  at->ssl = 0;
}
