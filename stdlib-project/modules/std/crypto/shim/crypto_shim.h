/* std.crypto's libcrypto algorithms: the C every backend calls (crypto.tuck
 * declares it). Bytes in through guarded `BufRead`s, bytes out through a
 * guarded `BufWrite`; each fn returns how many it wrote, or -1 when libcrypto
 * refuses or a size is wrong. Nothing outlives a call.
 *
 * kind: 1 SHA-256, 2 SHA-512, 3 SHA3-256, 4 BLAKE2b-512, 5 SHA-1. */
#ifndef TK_CRYPTO_SHIM_H
#define TK_CRYPTO_SHIM_H
#include <stdint.h>

int64_t tk_crypto_hash(int64_t kind, const uint8_t *data, uint64_t size, uint8_t *dst, uint64_t cap);
int64_t tk_crypto_hmac(int64_t kind, const uint8_t *key, uint64_t keySize, const uint8_t *data,
                       uint64_t size, uint8_t *dst, uint64_t cap);
/* PBKDF2-HMAC: `cap` key bytes. */
int64_t tk_crypto_pbkdf2(int64_t kind, const uint8_t *pass, uint64_t passSize, const uint8_t *salt,
                         uint64_t saltSize, int64_t iterations, uint8_t *dst, uint64_t cap);
/* `cap` bytes from the OS's secure source. */
int64_t tk_crypto_random(uint8_t *dst, uint64_t cap);
/* 1 when equal, compared in constant time; 0 otherwise. */
int64_t tk_crypto_same(const uint8_t *a, uint64_t aSize, const uint8_t *b, uint64_t bSize);
/* ChaCha20-Poly1305 (32-byte key, 12-byte nonce): ciphertext then the tag. */
int64_t tk_crypto_seal(const uint8_t *key, uint64_t keySize, const uint8_t *nonce, uint64_t nonceSize,
                       const uint8_t *aad, uint64_t aadSize, const uint8_t *plain, uint64_t size,
                       uint8_t *dst, uint64_t cap);
/* The plaintext when the tag verifies. */
int64_t tk_crypto_open(const uint8_t *key, uint64_t keySize, const uint8_t *nonce, uint64_t nonceSize,
                       const uint8_t *aad, uint64_t aadSize, const uint8_t *boxed, uint64_t size,
                       uint8_t *dst, uint64_t cap);
/* Each 16-byte block by itself under AES-128; `undo` decrypts. */
int64_t tk_crypto_aes(const uint8_t *key, uint64_t keySize, const uint8_t *data, uint64_t size,
                      int64_t undo, uint8_t *dst, uint64_t cap);
#endif
