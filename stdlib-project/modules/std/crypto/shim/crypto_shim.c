/* std.crypto's libcrypto algorithms, the one C file every backend links
 * (crypto_shim.h says what each fn takes and gives). */
#include "crypto_shim.h"
#include <string.h>
#include <openssl/crypto.h>
#include <openssl/evp.h>
#include <openssl/hmac.h>
#include <openssl/rand.h>
#pragma comment(lib, "crypto")

static const EVP_MD *digest_of(int64_t kind) {
  switch (kind) {
  case 1: return EVP_sha256();
  case 2: return EVP_sha512();
  case 3: return EVP_sha3_256();
  case 4: return EVP_blake2b512();
  case 5: return EVP_sha1();
  default: return NULL;
  }
}
static int fits(uint64_t n) { return n <= 0x7fffffff; }    /* libcrypto's ints */

int64_t tk_crypto_hash(int64_t kind, const uint8_t *data, uint64_t size, uint8_t *dst, uint64_t cap) {
  uint8_t md[EVP_MAX_MD_SIZE];
  unsigned n = 0;
  const EVP_MD *d = digest_of(kind);
  if (!d || EVP_Digest(data, (size_t)size, md, &n, d, NULL) != 1 || n > cap) return -1;
  memcpy(dst, md, n);
  return n;
}

int64_t tk_crypto_hmac(int64_t kind, const uint8_t *key, uint64_t keySize, const uint8_t *data,
                       uint64_t size, uint8_t *dst, uint64_t cap) {
  uint8_t md[EVP_MAX_MD_SIZE];
  unsigned n = 0;
  const EVP_MD *d = digest_of(kind);
  /* a NULL key means "the key of the last call", which there is none of */
  if (!d || !fits(keySize) ||
      !HMAC(d, keySize ? key : (const uint8_t *)"", (int)keySize, data, (size_t)size, md, &n) ||
      n > cap)
    return -1;
  memcpy(dst, md, n);
  return n;
}

int64_t tk_crypto_pbkdf2(int64_t kind, const uint8_t *pass, uint64_t passSize, const uint8_t *salt,
                         uint64_t saltSize, int64_t iterations, uint8_t *dst, uint64_t cap) {
  const EVP_MD *d = digest_of(kind);
  if (!d || cap == 0 || iterations <= 0 || iterations > 0x7fffffff || !fits(passSize) ||
      !fits(saltSize) || !fits(cap))
    return -1;
  return PKCS5_PBKDF2_HMAC((const char *)pass, (int)passSize, salt, (int)saltSize, (int)iterations,
                           d, (int)cap, dst) == 1 ? (int64_t)cap : -1;
}

int64_t tk_crypto_random(uint8_t *dst, uint64_t cap) {
  if (cap == 0 || !fits(cap)) return -1;
  return RAND_bytes(dst, (int)cap) == 1 ? (int64_t)cap : -1;
}

int64_t tk_crypto_same(const uint8_t *a, uint64_t aSize, const uint8_t *b, uint64_t bSize) {
  return aSize == bSize && (aSize == 0 || CRYPTO_memcmp(a, b, (size_t)aSize) == 0);
}

static int seal(EVP_CIPHER_CTX *c, const uint8_t *key, const uint8_t *nonce, const uint8_t *aad,
                uint64_t aadSize, const uint8_t *plain, uint64_t size, uint8_t *out) {
  int n;
  return EVP_EncryptInit_ex(c, EVP_chacha20_poly1305(), NULL, key, nonce) == 1 &&
         (!aadSize || EVP_EncryptUpdate(c, NULL, &n, aad, (int)aadSize) == 1) &&
         (!size || EVP_EncryptUpdate(c, out, &n, plain, (int)size) == 1) &&
         EVP_EncryptFinal_ex(c, out + size, &n) == 1 &&
         EVP_CIPHER_CTX_ctrl(c, EVP_CTRL_AEAD_GET_TAG, 16, out + size) == 1;
}

int64_t tk_crypto_seal(const uint8_t *key, uint64_t keySize, const uint8_t *nonce, uint64_t nonceSize,
                       const uint8_t *aad, uint64_t aadSize, const uint8_t *plain, uint64_t size,
                       uint8_t *dst, uint64_t cap) {
  EVP_CIPHER_CTX *c;
  int ok;
  if (keySize != 32 || nonceSize != 12 || !fits(aadSize) || !fits(size) || cap < size + 16)
    return -1;
  c = EVP_CIPHER_CTX_new();
  ok = c && seal(c, key, nonce, aad, aadSize, plain, size, dst);
  EVP_CIPHER_CTX_free(c);
  return ok ? (int64_t)(size + 16) : -1;
}

static int unseal(EVP_CIPHER_CTX *c, const uint8_t *key, const uint8_t *nonce, const uint8_t *aad,
                  uint64_t aadSize, const uint8_t *in, uint64_t len, uint8_t *out) {
  int n;
  uint8_t end[16], tag[16];
  memcpy(tag, in + len, 16);
  return EVP_DecryptInit_ex(c, EVP_chacha20_poly1305(), NULL, key, nonce) == 1 &&
         (!aadSize || EVP_DecryptUpdate(c, NULL, &n, aad, (int)aadSize) == 1) &&
         (!len || EVP_DecryptUpdate(c, out, &n, in, (int)len) == 1) &&
         EVP_CIPHER_CTX_ctrl(c, EVP_CTRL_AEAD_SET_TAG, 16, tag) == 1 &&
         EVP_DecryptFinal_ex(c, end, &n) == 1;
}

int64_t tk_crypto_open(const uint8_t *key, uint64_t keySize, const uint8_t *nonce, uint64_t nonceSize,
                       const uint8_t *aad, uint64_t aadSize, const uint8_t *boxed, uint64_t size,
                       uint8_t *dst, uint64_t cap) {
  EVP_CIPHER_CTX *c;
  int ok;
  if (keySize != 32 || nonceSize != 12 || size < 16 || !fits(aadSize) || !fits(size) ||
      cap < size - 16)
    return -1;
  c = EVP_CIPHER_CTX_new();
  ok = c && unseal(c, key, nonce, aad, aadSize, boxed, size - 16, dst);
  EVP_CIPHER_CTX_free(c);
  if (!ok) {
    memset(dst, 0, (size_t)(size - 16));  /* no unverified plaintext stays behind */
    return -1;
  }
  return (int64_t)(size - 16);
}

int64_t tk_crypto_aes(const uint8_t *key, uint64_t keySize, const uint8_t *data, uint64_t size,
                      int64_t undo, uint8_t *dst, uint64_t cap) {
  EVP_CIPHER_CTX *c;
  int n, ok;
  if (keySize != 16 || size == 0 || size % 16 != 0 || !fits(size) || cap < size) return -1;
  c = EVP_CIPHER_CTX_new();
  ok = c && EVP_CipherInit_ex(c, EVP_aes_128_ecb(), NULL, key, NULL, !undo) == 1 &&
       EVP_CIPHER_CTX_set_padding(c, 0) == 1 &&
       EVP_CipherUpdate(c, dst, &n, data, (int)size) == 1;
  EVP_CIPHER_CTX_free(c);
  return ok ? (int64_t)size : -1;
}
