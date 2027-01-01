/* std.net-tls' TLS without a socket, the one C file every backend links
 * (tlspipe_shim.h says what each fn takes and gives). */
#include "tlspipe_shim.h"
#include "tuck_handles.h"
#include <string.h>
#include <openssl/err.h>
#include <openssl/pem.h>
#include <openssl/ssl.h>
#include <openssl/x509.h>
#include <openssl/x509v3.h>
#pragma comment(lib, "ssl")
#pragma comment(lib, "crypto")

typedef struct { SSL *ssl; int broken; } pipe_t;
static tuck_handles contexts = TUCK_HANDLES, pipes = TUCK_HANDLES;
#define CTX(h) ((SSL_CTX *)tuck_handle_at(&contexts, h))
#define PIPE(h) ((pipe_t *)tuck_handle_at(&pipes, h))

static int fits(uint64_t n) { return n <= 0x7fffffff; }

/* `r` is what an SSL call answered; whether it only waits for more bytes. The
 * errors of the thread are cleared before each such call: they are shared by
 * every connection. */
static int waits(pipe_t *at, int r) {
  int why = SSL_get_error(at->ssl, r);
  int more = why == SSL_ERROR_WANT_READ || why == SSL_ERROR_WANT_WRITE;
  if (!more) at->broken = 1;
  return more;
}

static EVP_PKEY *new_key(void) {
  EVP_PKEY_CTX *c = EVP_PKEY_CTX_new_id(EVP_PKEY_EC, NULL);
  EVP_PKEY *k = NULL;
  if (c && EVP_PKEY_keygen_init(c) == 1 &&
      EVP_PKEY_CTX_set_ec_paramgen_curve_nid(c, NID_X9_62_prime256v1) == 1)
    EVP_PKEY_keygen(c, &k);
  EVP_PKEY_CTX_free(c);
  return k;
}

int64_t tk_new_identity(const uint8_t *name, uint64_t size, int64_t days, uint8_t *dst, uint64_t cap) {
  EVP_PKEY *k = new_key();
  X509 *x = X509_new();
  X509_NAME *n = X509_get_subject_name(x);
  BIO *b = BIO_new(BIO_s_mem());
  int64_t r = 0;
  X509_set_version(x, 2);
  ASN1_INTEGER_set(X509_get_serialNumber(x), 1);
  X509_time_adj_ex(X509_getm_notBefore(x), 0, 0, NULL);
  X509_time_adj_ex(X509_getm_notAfter(x), (int)days, 0, NULL);
  X509_NAME_add_entry_by_txt(n, "CN", MBSTRING_UTF8, name, fits(size) ? (int)size : 0, -1, 0);
  X509_set_issuer_name(x, n);
  if (k && b && X509_set_pubkey(x, k) == 1 && X509_sign(x, k, EVP_sha256()) > 0 &&
      PEM_write_bio_PrivateKey(b, k, NULL, NULL, 0, NULL, NULL) == 1 && PEM_write_bio_X509(b, x) == 1) {
    int64_t have = (int64_t)BIO_ctrl_pending(b);
    r = (uint64_t)have > cap ? -have : BIO_read(b, dst, (int)have);
  }
  BIO_free(b);
  X509_free(x);
  EVP_PKEY_free(k);
  return r;
}

static int use_identity(SSL_CTX *c, const uint8_t *pem, uint64_t size) {
  BIO *b = BIO_new_mem_buf(size ? (const void *)pem : "", (int)size);
  EVP_PKEY *k = PEM_read_bio_PrivateKey(b, NULL, NULL, NULL);
  X509 *x;
  int ok;
  BIO_free(b);
  b = BIO_new_mem_buf(size ? (const void *)pem : "", (int)size);
  x = PEM_read_bio_X509(b, NULL, NULL, NULL);
  ok = k && x && SSL_CTX_use_certificate(c, x) == 1 && SSL_CTX_use_PrivateKey(c, k) == 1 &&
       SSL_CTX_check_private_key(c) == 1;
  while (ok) {                                /* the rest of the chain, if any */
    X509 *up = PEM_read_bio_X509(b, NULL, NULL, NULL);
    if (!up) break;
    SSL_CTX_add_extra_chain_cert(c, up);
  }
  ERR_clear_error();                          /* the read past the last one */
  X509_free(x);
  EVP_PKEY_free(k);
  BIO_free(b);
  return ok;
}

static int64_t context(const SSL_METHOD *m, const uint8_t *pem, uint64_t size, int needs) {
  SSL_CTX *c;
  if (needs && !fits(size)) return -1;
  c = SSL_CTX_new(m);
  if (!c) return -1;
  SSL_CTX_set_min_proto_version(c, TLS1_2_VERSION);
  if (needs && !use_identity(c, pem, size)) {
    SSL_CTX_free(c);
    return -1;
  }
  return tuck_handle_add(&contexts, c);
}

int64_t tk_tls_server(const uint8_t *pem, uint64_t size) { return context(TLS_server_method(), pem, size, 1); }
int64_t tk_tls_any_client(void) { return context(TLS_client_method(), NULL, 0, 0); }
int64_t tk_tls_client_as(const uint8_t *pem, uint64_t size) { return context(TLS_client_method(), pem, size, 1); }

static int let_in(int ok, X509_STORE_CTX *c) { (void)ok; (void)c; return 1; }

void tk_ask_certificate(int64_t ctx) {
  SSL_CTX *c = CTX(ctx);
  if (!c) return;
  SSL_CTX_set_default_verify_paths(c);
  SSL_CTX_set_purpose(c, X509_PURPOSE_ANY);
  SSL_CTX_set_session_id_context(c, (const unsigned char *)"tuck", 4);
  SSL_CTX_set_verify(c, SSL_VERIFY_PEER, let_in);
}

int64_t tk_pipe_open(int64_t ctx) {
  SSL_CTX *c = CTX(ctx);
  SSL *s = c ? SSL_new(c) : NULL;
  pipe_t *at;
  if (!s) return -1;
  SSL_set_bio(s, BIO_new(BIO_s_mem()), BIO_new(BIO_s_mem()));
  if (SSL_is_server(s)) SSL_set_accept_state(s);
  else SSL_set_connect_state(s);
  at = calloc(1, sizeof *at);
  if (!at) abort();
  at->ssl = s;
  return tuck_handle_add(&pipes, at);
}

void tk_pipe_feed(int64_t p, const uint8_t *data, uint64_t size) {
  pipe_t *at = PIPE(p);
  if (at && size && fits(size)) BIO_write(SSL_get_rbio(at->ssl), data, (int)size);
}

int64_t tk_pipe_take(int64_t p, uint8_t *dst, uint64_t cap) {
  pipe_t *at = PIPE(p);
  BIO *w = at ? SSL_get_wbio(at->ssl) : NULL;
  int n;
  if (!w || !cap || !fits(cap) || BIO_ctrl_pending(w) == 0) return 0;
  n = BIO_read(w, dst, (int)cap);
  return n > 0 ? n : 0;
}

int64_t tk_pipe_state(int64_t p) {
  pipe_t *at = PIPE(p);
  int r;
  if (!at || at->broken) return 2;
  if (SSL_is_init_finished(at->ssl)) return 1;
  ERR_clear_error();
  r = SSL_do_handshake(at->ssl);
  return r == 1 ? 1 : waits(at, r) ? 0 : 2;
}

int64_t tk_pipe_read(int64_t p, uint8_t *dst, uint64_t cap) {
  pipe_t *at = PIPE(p);
  int n;
  if (!at || at->broken || !cap || !fits(cap)) return 0;
  ERR_clear_error();
  n = SSL_read(at->ssl, dst, (int)cap);
  if (n > 0) return n;
  waits(at, n);              /* the peer said no more, or broke it: `broken` */
  return 0;
}

void tk_pipe_write(int64_t p, const uint8_t *data, uint64_t size) {
  pipe_t *at = PIPE(p);
  ERR_clear_error();
  if (at && size && fits(size)) SSL_write(at->ssl, data, (int)size);
}

int64_t tk_pipe_peer(int64_t p, uint8_t *dst, uint64_t cap) {
  pipe_t *at = PIPE(p);
  X509 *x = at ? SSL_get1_peer_certificate(at->ssl) : NULL;
  int64_t n;
  if (!x) return 0;
  n = i2d_X509(x, NULL);
  if (n > 0 && (uint64_t)n > cap) n = -n;
  else if (n > 0) {
    unsigned char *to = dst;
    n = i2d_X509(x, &to);
  } else n = 0;
  X509_free(x);
  return n;
}

int64_t tk_pipe_trusted(int64_t p) {
  pipe_t *at = PIPE(p);
  return at && SSL_get_verify_result(at->ssl) == X509_V_OK;
}

void tk_pipe_end(int64_t p) {
  pipe_t *at = PIPE(p);
  if (at && !at->broken) SSL_shutdown(at->ssl);
}

void tk_pipe_free(int64_t p) {
  pipe_t *at = tuck_handle_take(&pipes, p);
  if (!at) return;
  SSL_free(at->ssl);
  free(at);
}
