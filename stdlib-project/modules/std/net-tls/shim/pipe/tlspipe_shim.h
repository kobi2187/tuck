/* std.net-tls' TLS without a socket: the C every backend calls (tlspipe.tuck
 * declares it). `SSL_CTX*` and `SSL*` stay in tlspipe_shim.c's tables and Tuck
 * holds handles (>= 0). Bytes cross through guarded buffers: in as a
 * `BufRead`, out through a `BufWrite`, the length returned. A result that
 * does not fit its room comes back as minus the room it needs. */
#ifndef TK_TLSPIPE_SHIM_H
#define TK_TLSPIPE_SHIM_H
#include <stdint.h>

/* A new key and a certificate it signs itself, in one PEM text: its length,
 * -needed when `cap` is short, or 0 when libcrypto refuses. */
int64_t tk_new_identity(const uint8_t *name, uint64_t size, int64_t days, uint8_t *dst, uint64_t cap);
/* What a server's connections share, from such a text (a chain may follow);
 * -1 when it holds no key and certificate that belong together. */
int64_t tk_tls_server(const uint8_t *pem, uint64_t size);
/* A client that checks no certificate: for a peer that is known already. */
int64_t tk_tls_any_client(void);
/* ...and one that shows this certificate when it is asked for one. */
int64_t tk_tls_client_as(const uint8_t *pem, uint64_t size);
/* From now on a client is asked for a certificate, whoever signed it, and let
 * in without one too. */
void tk_ask_certificate(int64_t ctx);

int64_t tk_pipe_open(int64_t ctx);
/* What the socket read, in. */
void tk_pipe_feed(int64_t p, const uint8_t *data, uint64_t size);
/* What the socket has to send, up to `cap` of it; 0 when nothing waits. */
int64_t tk_pipe_take(int64_t p, uint8_t *dst, uint64_t cap);
/* 0: the handshake goes on; 1: open; 2: it failed, or the peer ended it. */
int64_t tk_pipe_state(int64_t p);
/* The next of the peer's bytes, up to `cap`; 0 when there are none (yet). */
int64_t tk_pipe_read(int64_t p, uint8_t *dst, uint64_t cap);
void tk_pipe_write(int64_t p, const uint8_t *data, uint64_t size);
/* The certificate the peer has shown, as DER: its length, 0 when none, or
 * -needed when `cap` is short. */
int64_t tk_pipe_peer(int64_t p, uint8_t *dst, uint64_t cap);
/* 1 when somebody whom this system trusts has signed it. */
int64_t tk_pipe_trusted(int64_t p);
void tk_pipe_end(int64_t p);
void tk_pipe_free(int64_t p);
#endif
