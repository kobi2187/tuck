/* std.net-tls' OpenSSL driver: the C every backend calls (openssl.tuck
 * declares it). `X509*` and `SSL*` stay in openssl_shim.c's tables and Tuck
 * holds handles (>= 0); text crosses through guarded buffers. */
#ifndef TK_OPENSSL_SHIM_H
#define TK_OPENSSL_SHIM_H
#include <stdint.h>

/* A certificate handle, or -1 when the text is not a PEM certificate. */
int64_t tk_cert_from_pem(const uint8_t *pem, uint64_t size);
/* The subject's (0) or issuer's (1) CommonName, into `dst`; its length. */
int64_t tk_cert_name(int64_t h, int64_t which, uint8_t *dst, uint64_t cap);
/* notBefore (0) or notAfter (1), in milliseconds since the epoch. */
int64_t tk_cert_time_ms(int64_t h, int64_t which);
void tk_cert_free(int64_t h);
/* A connection handle; -1 no TCP, -2 handshake refused, -3 verification failed
 * (only when `verify` is 1). */
int64_t tk_tls_connect(const uint8_t *host, uint64_t size, int64_t port, int64_t verify);
int64_t tk_tls_chain_len(int64_t c);
/* A certificate handle for the i-th certificate the peer sent (leaf first), or -1. */
int64_t tk_tls_chain_cert(int64_t c, int64_t i);
/* How many bytes were sent; <= 0 when none could be. */
int64_t tk_tls_send(int64_t c, const uint8_t *data, uint64_t size);
/* How many bytes were received into `dst`; <= 0 at the end or on an error. */
int64_t tk_tls_recv(int64_t c, uint8_t *dst, uint64_t cap);
void tk_tls_close(int64_t c);
#endif
