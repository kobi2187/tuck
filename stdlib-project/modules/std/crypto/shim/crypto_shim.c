/* C impl module for std.crypto, the twin of crypto_shim.nim. libcrypto's
 * algorithms; bytes in, bytes out, nothing outlives a call. */
#include "tuck_shim.h"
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
  default: return 0;
  }
}
static tk_seq room(int64_t n) {        /* owned, and n long */
  tk_seq s = {0, 0, 0};
  tk_seq_room(&s, n, 1);
  s.len = n;
  return s;
}

/* The digest, or empty for an unknown kind. */
tk_seq tuck_cryptoHash(int64_t kind, tk_seq data) {
  uint8_t md[EVP_MAX_MD_SIZE];
  unsigned n = 0;
  const EVP_MD *d = digest_of(kind);
  if (!d || EVP_Digest(data.p, (size_t)data.len, md, &n, d, 0) != 1) return tuck_none;
  return tuck_bytes(md, n);
}
tk_seq tuck_cryptoHmac(int64_t kind, tk_seq key, tk_seq data) {
  uint8_t md[EVP_MAX_MD_SIZE];
  unsigned n = 0;
  const EVP_MD *d = digest_of(kind);
  /* a NULL key means "the key of the last call", which there is none of */
  if (!d || !HMAC(d, key.len ? key.p : "", (int)key.len, data.p, (size_t)data.len, md, &n))
    return tuck_none;
  return tuck_bytes(md, n);
}
tk_seq tuck_cryptoPbkdf2(int64_t kind, tk_seq pass, tk_seq salt, int64_t iterations, int64_t outLen) {
  const EVP_MD *d = digest_of(kind);
  tk_seq key;
  if (!d || outLen <= 0 || iterations <= 0) return tuck_none;
  key = room(outLen);
  if (PKCS5_PBKDF2_HMAC(pass.p, (int)pass.len, salt.p, (int)salt.len, (int)iterations, d,
                        (int)outLen, key.p) != 1) tk_seq_free(&key);
  return key;
}
tk_seq tuck_cryptoRandom(int64_t n) {
  tk_seq r;
  if (n <= 0) return tuck_none;
  r = room(n);
  if (RAND_bytes(r.p, (int)n) != 1) tk_seq_free(&r);
  return r;
}
bool tuck_cryptoSame(tk_seq a, tk_seq b) {
  return a.len == b.len && (a.len == 0 || CRYPTO_memcmp(a.p, b.p, (size_t)a.len) == 0);
}

static bool seal(EVP_CIPHER_CTX *c, tk_seq key, tk_seq nonce, tk_seq aad, tk_seq plain, uint8_t *out) {
  int n;
  return EVP_EncryptInit_ex(c, EVP_chacha20_poly1305(), 0, key.p, nonce.p) == 1 &&
         (!aad.len || EVP_EncryptUpdate(c, 0, &n, aad.p, (int)aad.len) == 1) &&
         (!plain.len || EVP_EncryptUpdate(c, out, &n, plain.p, (int)plain.len) == 1) &&
         EVP_EncryptFinal_ex(c, out + plain.len, &n) == 1 &&
         EVP_CIPHER_CTX_ctrl(c, EVP_CTRL_AEAD_GET_TAG, 16, out + plain.len) == 1;
}
/* ChaCha20-Poly1305 (32-byte key, 12-byte nonce): ciphertext then the 16-byte
 * tag. Empty on a bad key or nonce size. */
tk_seq tuck_cryptoSeal(tk_seq key, tk_seq nonce, tk_seq aad, tk_seq plain) {
  EVP_CIPHER_CTX *c;
  tk_seq out;
  if (key.len != 32 || nonce.len != 12) return tuck_none;
  c = EVP_CIPHER_CTX_new();
  out = room(plain.len + 16);
  if (!seal(c, key, nonce, aad, plain, out.p)) tk_seq_free(&out);
  EVP_CIPHER_CTX_free(c);
  return out;
}
static bool unseal(EVP_CIPHER_CTX *c, tk_seq key, tk_seq nonce, tk_seq aad, const uint8_t *in,
                   int64_t len, uint8_t *out) {
  int n;
  uint8_t end[16], tag[16];
  memcpy(tag, in + len, 16);
  return EVP_DecryptInit_ex(c, EVP_chacha20_poly1305(), 0, key.p, nonce.p) == 1 &&
         (!aad.len || EVP_DecryptUpdate(c, 0, &n, aad.p, (int)aad.len) == 1) &&
         (!len || EVP_DecryptUpdate(c, out, &n, in, (int)len) == 1) &&
         EVP_CIPHER_CTX_ctrl(c, EVP_CTRL_AEAD_SET_TAG, 16, tag) == 1 &&
         EVP_DecryptFinal_ex(c, end, &n) == 1;
}
/* 1 then the plaintext when the tag verifies; a single 0 when it does not. */
tk_seq tuck_cryptoOpen(tk_seq key, tk_seq nonce, tk_seq aad, tk_seq boxed) {
  static const uint8_t failed[1] = {0};
  EVP_CIPHER_CTX *c;
  tk_seq out;
  bool ok;
  if (key.len != 32 || nonce.len != 12 || boxed.len < 16) return tuck_bytes(failed, 1);
  c = EVP_CIPHER_CTX_new();
  out = room(boxed.len - 16 + 1);
  ok = unseal(c, key, nonce, aad, boxed.p, boxed.len - 16, (uint8_t *)out.p + 1);
  EVP_CIPHER_CTX_free(c);
  if (!ok) {
    tk_seq_free(&out);
    return tuck_bytes(failed, 1);
  }
  ((uint8_t *)out.p)[0] = 1;
  return out;
}

/* Each 16-byte block of `data` by itself, under AES-128. Empty on a bad size. */
tk_seq tuck_cryptoAes(tk_seq key, tk_seq data, bool undo) {
  EVP_CIPHER_CTX *c;
  tk_seq out;
  int n;
  if (key.len != 16 || data.len == 0 || data.len % 16 != 0) return tuck_none;
  c = EVP_CIPHER_CTX_new();
  out = room(data.len);
  if (EVP_CipherInit_ex(c, EVP_aes_128_ecb(), 0, key.p, 0, !undo) != 1 ||
      EVP_CIPHER_CTX_set_padding(c, 0) != 1 ||
      EVP_CipherUpdate(c, out.p, &n, data.p, (int)data.len) != 1) tk_seq_free(&out);
  EVP_CIPHER_CTX_free(c);
  return out;
}
