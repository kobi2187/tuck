/* C impl module for std.net-tls' TLS without a socket, the twin of
 * tlspipe_shim.nim. SSL pointers stay in these tables; Tuck holds handles. */
#include "tuck_shim.h"
#include <openssl/err.h>
#include <openssl/pem.h>
#include <openssl/ssl.h>
#include <openssl/x509.h>
#include <openssl/x509v3.h>
#pragma comment(lib, "ssl")
#pragma comment(lib, "crypto")

TUCK_TABLE(SSL_CTX *, contexts)
typedef struct { SSL *ssl; bool broken; } Pipe;             /* no ssl: freed */
TUCK_TABLE(Pipe, pipes)

static SSL *pipe_of(int64_t p) { return pipes_at(p) ? pipes_at(p)->ssl : 0; }
/* `r` is what an SSL call answered; whether it only waits for more bytes. The
 * errors of the thread are cleared before each such call: they are shared by
 * every connection. */
static bool waits(int64_t p, int r) {
  int why = SSL_get_error(pipe_of(p), r);
  bool more = why == SSL_ERROR_WANT_READ || why == SSL_ERROR_WANT_WRITE;
  if (!more) pipes_at(p)->broken = true;
  return more;
}

/* All that waits in a memory BIO. */
static tk_seq drained(BIO *b) {
  tk_seq r = {0, 0, 0};
  int64_t n = (int64_t)BIO_ctrl_pending(b);
  if (n == 0) return r;
  tk_seq_room(&r, n, 1);
  r.len = BIO_read(b, r.p, (int)n);
  return r;
}

static EVP_PKEY *new_key(void) {
  EVP_PKEY_CTX *c = EVP_PKEY_CTX_new_id(EVP_PKEY_EC, 0);
  EVP_PKEY *k = 0;
  if (EVP_PKEY_keygen_init(c) == 1 &&
      EVP_PKEY_CTX_set_ec_paramgen_curve_nid(c, NID_X9_62_prime256v1) == 1)
    EVP_PKEY_keygen(c, &k);
  EVP_PKEY_CTX_free(c);
  return k;
}
/* A new key and a certificate it signs itself, both in one PEM text. */
tk_seq tuck_newIdentity(tk_str name, int64_t days) {
  EVP_PKEY *k = new_key();
  X509 *x = X509_new();
  X509_NAME *n = X509_get_subject_name(x);
  BIO *b = BIO_new(BIO_s_mem());
  tk_seq r = {0, 0, 0};
  X509_set_version(x, 2);
  ASN1_INTEGER_set(X509_get_serialNumber(x), 1);
  X509_time_adj_ex(X509_getm_notBefore(x), 0, 0, 0);
  X509_time_adj_ex(X509_getm_notAfter(x), (int)days, 0, 0);
  X509_NAME_add_entry_by_txt(n, "CN", MBSTRING_UTF8, (const unsigned char *)name.p, (int)name.len, -1, 0);
  X509_set_issuer_name(x, n);
  if (k && X509_set_pubkey(x, k) == 1 && X509_sign(x, k, EVP_sha256()) > 0 &&
      PEM_write_bio_PrivateKey(b, k, 0, 0, 0, 0, 0) == 1 && PEM_write_bio_X509(b, x) == 1)
    r = drained(b);
  BIO_free(b);
  X509_free(x);
  EVP_PKEY_free(k);
  return r;
}

static bool use_identity(SSL_CTX *c, tk_str pem) {
  BIO *b = BIO_new_mem_buf(pem.len ? pem.p : "", (int)pem.len);
  EVP_PKEY *k = PEM_read_bio_PrivateKey(b, 0, 0, 0);
  BIO_free(b);
  b = BIO_new_mem_buf(pem.len ? pem.p : "", (int)pem.len);
  X509 *x = PEM_read_bio_X509(b, 0, 0, 0);
  bool ok = k && x && SSL_CTX_use_certificate(c, x) == 1 && SSL_CTX_use_PrivateKey(c, k) == 1 &&
            SSL_CTX_check_private_key(c) == 1;
  while (ok) {                                /* the rest of the chain, if any */
    X509 *up = PEM_read_bio_X509(b, 0, 0, 0);
    if (!up) break;
    SSL_CTX_add_extra_chain_cert(c, up);
  }
  X509_free(x);
  EVP_PKEY_free(k);
  BIO_free(b);
  return ok;
}
static int64_t context(const SSL_METHOD *m, tk_str pem, bool needs) {
  SSL_CTX *c = SSL_CTX_new(m);
  if (!c) return -1;
  SSL_CTX_set_min_proto_version(c, TLS1_2_VERSION);
  if (needs && !use_identity(c, pem)) {
    SSL_CTX_free(c);
    return -1;
  }
  return contexts_add(c);
}
/* What a server's connections share, or -1 when the text holds no key and
 * certificate that belong together. */
int64_t tuck_tlsServer(tk_str pem) { return context(TLS_server_method(), pem, true); }
/* A client that checks no certificate: for a peer that is known already. */
int64_t tuck_tlsAnyClient(void) { return context(TLS_client_method(), (tk_str){0}, false); }

/* A client that shows this certificate when it is asked for one. */
int64_t tuck_tlsClientAs(tk_str pem) { return context(TLS_client_method(), pem, true); }

static int let_in(int ok, X509_STORE_CTX *c) { (void)ok; (void)c; return 1; }
/* From now on a client is asked for a certificate, whoever signed it, and let in
 * without one too. */
void tuck_askCertificate(int64_t ctx) {
  if (!contexts_at(ctx)) return;
  SSL_CTX *c = *contexts_at(ctx);
  SSL_CTX_set_default_verify_paths(c);
  SSL_CTX_set_purpose(c, X509_PURPOSE_ANY);
  SSL_CTX_set_session_id_context(c, (const unsigned char *)"tuck", 4);
  SSL_CTX_set_verify(c, SSL_VERIFY_PEER, let_in);
}
/* The certificate the peer has shown, as DER; none when it has none. */
tk_seq tuck_pipePeer(int64_t p) {
  tk_seq r = {0, 0, 0};
  X509 *x = pipe_of(p) ? SSL_get1_peer_certificate(pipe_of(p)) : 0;
  if (!x) return r;
  int n = i2d_X509(x, 0);
  if (n > 0) {
    tk_seq_room(&r, n, 1);
    unsigned char *at = r.p;
    r.len = i2d_X509(x, &at);
  }
  X509_free(x);
  return r;
}
/* Whether somebody whom this system trusts has signed it. */
bool tuck_pipeTrusted(int64_t p) { return pipe_of(p) && SSL_get_verify_result(pipe_of(p)) == X509_V_OK; }

int64_t tuck_pipeOpen(int64_t ctx) {
  SSL *s = contexts_at(ctx) ? SSL_new(*contexts_at(ctx)) : 0;
  if (!s) return -1;
  SSL_set_bio(s, BIO_new(BIO_s_mem()), BIO_new(BIO_s_mem()));
  if (SSL_is_server(s)) SSL_set_accept_state(s);
  else SSL_set_connect_state(s);
  return pipes_add((Pipe){s, false});
}
void tuck_pipeFeed(int64_t p, tk_str data) {
  if (pipe_of(p) && data.len) BIO_write(SSL_get_rbio(pipe_of(p)), data.p, (int)data.len);
}
tk_seq tuck_pipeTake(int64_t p) {
  return pipe_of(p) ? drained(SSL_get_wbio(pipe_of(p))) : tuck_none;
}
/* 0: the handshake goes on; 1: open; 2: it failed, or the peer ended it. */
int64_t tuck_pipeState(int64_t p) {
  SSL *s = pipe_of(p);
  if (!s || pipes_at(p)->broken) return 2;
  if (SSL_is_init_finished(s)) return 1;
  ERR_clear_error();
  int r = SSL_do_handshake(s);
  return r == 1 ? 1 : waits(p, r) ? 0 : 2;
}
/* The next of the peer's bytes, none when it said no more (see the Nim twin). */
tk_seq tuck_pipeRead(int64_t p) {
  char buf[4096];
  if (!pipe_of(p) || pipes_at(p)->broken) return tuck_none;
  ERR_clear_error();
  int n = SSL_read(pipe_of(p), buf, sizeof buf);
  if (n > 0) return tuck_bytes(buf, n);
  waits(p, n);
  return tuck_none;
}
void tuck_pipeWrite(int64_t p, tk_seq data) {
  ERR_clear_error();
  if (pipe_of(p) && data.len) SSL_write(pipe_of(p), data.p, (int)data.len);
}
void tuck_pipeEnd(int64_t p) {
  if (pipe_of(p) && !pipes_at(p)->broken) SSL_shutdown(pipe_of(p));
}
void tuck_pipeFree(int64_t p) {
  if (!pipe_of(p)) return;
  SSL_free(pipe_of(p));
  pipes_at(p)->ssl = 0;
}
