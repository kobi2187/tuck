# Nim impl module for std.net-tls' TLS without a socket. Twins: tlspipe_shim.c,
# .odin and .d. SSL pointers stay in these tables; Tuck holds handles.
import std/locks
{.passL: "-lssl -lcrypto".}

{.push importc, cdecl.}
proc BIO_new(m: pointer): pointer
proc BIO_s_mem(): pointer
proc BIO_new_mem_buf(buf: pointer, len: cint): pointer
proc BIO_free(b: pointer): cint
proc BIO_ctrl_pending(b: pointer): csize_t
proc BIO_read(b, data: pointer, n: cint): cint
proc BIO_write(b, data: pointer, n: cint): cint
proc PEM_read_bio_X509(bio, x, cb, u: pointer): pointer
proc PEM_read_bio_PrivateKey(bio, x, cb, u: pointer): pointer
proc PEM_write_bio_X509(bio, x: pointer): cint
proc PEM_write_bio_PrivateKey(bio, k, enc, kstr: pointer, klen: cint, cb, u: pointer): cint
proc EVP_PKEY_CTX_new_id(id: cint, e: pointer): pointer
proc EVP_PKEY_keygen_init(c: pointer): cint
proc EVP_PKEY_CTX_set_ec_paramgen_curve_nid(c: pointer, nid: cint): cint
proc EVP_PKEY_keygen(c: pointer, k: ptr pointer): cint
proc EVP_PKEY_CTX_free(c: pointer)
proc EVP_PKEY_free(k: pointer)
proc EVP_sha256(): pointer
proc X509_new(): pointer
proc X509_free(x: pointer)
proc X509_set_version(x: pointer, v: clong): cint
proc X509_get_serialNumber(x: pointer): pointer
proc ASN1_INTEGER_set(a: pointer, v: clong): cint
proc X509_getm_notBefore(x: pointer): pointer
proc X509_getm_notAfter(x: pointer): pointer
proc X509_time_adj_ex(t: pointer, days: cint, secs: clong, at: pointer): pointer
proc X509_get_subject_name(x: pointer): pointer
proc X509_NAME_add_entry_by_txt(n: pointer, field: cstring, kind: cint, data: pointer, len, loc, set: cint): cint
proc X509_set_issuer_name(x, n: pointer): cint
proc X509_set_pubkey(x, k: pointer): cint
proc X509_sign(x, k, md: pointer): cint
proc TLS_server_method(): pointer
proc TLS_client_method(): pointer
proc SSL_CTX_new(m: pointer): pointer
proc SSL_CTX_free(c: pointer)
proc SSL_CTX_ctrl(c: pointer, cmd: cint, larg: clong, parg: pointer): clong
proc SSL_CTX_use_certificate(c, x: pointer): cint
proc SSL_CTX_use_PrivateKey(c, k: pointer): cint
proc SSL_CTX_check_private_key(c: pointer): cint
proc SSL_new(c: pointer): pointer
proc SSL_free(s: pointer)
proc SSL_set_bio(s, r, w: pointer)
proc SSL_get_rbio(s: pointer): pointer
proc SSL_get_wbio(s: pointer): pointer
proc SSL_is_server(s: pointer): cint
proc SSL_set_accept_state(s: pointer)
proc SSL_set_connect_state(s: pointer)
proc SSL_is_init_finished(s: pointer): cint
proc SSL_do_handshake(s: pointer): cint
proc SSL_get_error(s: pointer, r: cint): cint
proc SSL_read(s, buf: pointer, n: cint): cint
proc SSL_write(s, buf: pointer, n: cint): cint
proc SSL_shutdown(s: pointer): cint
proc SSL_CTX_set_default_verify_paths(c: pointer): cint
proc SSL_CTX_set_purpose(c: pointer, purpose: cint): cint
proc SSL_CTX_set_session_id_context(c, id: pointer, len: cuint): cint
proc SSL_CTX_set_verify(c: pointer, mode: cint, cb: pointer)
proc SSL_get1_peer_certificate(s: pointer): pointer
proc SSL_get_verify_result(s: pointer): clong
proc i2d_X509(x: pointer, at: ptr pointer): cint
proc ERR_clear_error()
{.pop.}

type Pipe = object
  ssl: pointer          # nil: freed
  broken: bool

# Two threads may open pipes at once, a server's actor and a client: the tables
# are locked while they are looked at, and a pipe stays where it was made, so
# growing moves none that is in use. One pipe is one thread's at a time.
var gate: Lock
var gContexts {.guard: gate.}: seq[pointer]
var gPipes {.guard: gate.}: seq[ptr Pipe]
initLock gate

proc keepContext(c: pointer): int =
  withLock gate:
    gContexts.add c
    result = gContexts.len - 1

proc contextOf(ctx: int): pointer =
  withLock gate:
    if ctx >= 0 and ctx < gContexts.len: result = gContexts[ctx]

proc keepPipe(s: pointer): int =
  let made = createShared(Pipe)
  made.ssl = s
  withLock gate:
    gPipes.add made
    result = gPipes.len - 1

proc pipeAt(p: int): ptr Pipe =
  withLock gate:
    if p >= 0 and p < gPipes.len: result = gPipes[p]

proc pipeOf(p: int): pointer =
  let it = pipeAt(p)
  if it != nil: it.ssl else: nil

proc waits(p: int, r: cint): bool =
  ## `r` is what an SSL call answered; whether it only waits for more bytes.
  ## The errors of the thread are cleared before each such call: they are
  ## shared by every connection.
  result = SSL_get_error(pipeOf(p), r) in [2.cint, 3]      # WANT_READ, WANT_WRITE
  if not result: pipeAt(p).broken = true

proc drained(b: pointer): seq[uint8] =
  ## All that waits in a memory BIO.
  let n = int BIO_ctrl_pending(b)
  if n == 0: return @[]
  result = newSeq[uint8](n)
  discard BIO_read(b, addr result[0], cint(n))

proc memory(t: string): pointer = BIO_new_mem_buf(t.cstring, cint(t.len))

proc newKey(): pointer =
  let c = EVP_PKEY_CTX_new_id(408, nil)                    # EVP_PKEY_EC
  if EVP_PKEY_keygen_init(c) == 1 and
     EVP_PKEY_CTX_set_ec_paramgen_curve_nid(c, 415) == 1:  # prime256v1
    discard EVP_PKEY_keygen(c, addr result)
  EVP_PKEY_CTX_free(c)

proc newIdentity*(name: string, days: int): seq[uint8] =
  ## A new key and a certificate it signs itself, both in one PEM text.
  let k = newKey()
  let x = X509_new()
  let n = X509_get_subject_name(x)
  let b = BIO_new(BIO_s_mem())
  discard X509_set_version(x, 2)
  discard ASN1_INTEGER_set(X509_get_serialNumber(x), 1)
  discard X509_time_adj_ex(X509_getm_notBefore(x), 0, 0, nil)
  discard X509_time_adj_ex(X509_getm_notAfter(x), cint(days), 0, nil)
  discard X509_NAME_add_entry_by_txt(n, "CN", 0x1000, name.cstring, cint(name.len), -1, 0)
  discard X509_set_issuer_name(x, n)
  if k != nil and X509_set_pubkey(x, k) == 1 and X509_sign(x, k, EVP_sha256()) > 0 and
     PEM_write_bio_PrivateKey(b, k, nil, nil, 0, nil, nil) == 1 and PEM_write_bio_X509(b, x) == 1:
    result = drained(b)
  discard BIO_free(b)
  X509_free(x)
  EVP_PKEY_free(k)

proc useIdentity(c: pointer, pem: string): bool =
  var b = memory(pem)
  let k = PEM_read_bio_PrivateKey(b, nil, nil, nil)
  discard BIO_free(b)
  b = memory(pem)
  let x = PEM_read_bio_X509(b, nil, nil, nil)
  result = k != nil and x != nil and SSL_CTX_use_certificate(c, x) == 1 and
           SSL_CTX_use_PrivateKey(c, k) == 1 and SSL_CTX_check_private_key(c) == 1
  while result:                                # the rest of the chain, if any
    let up = PEM_read_bio_X509(b, nil, nil, nil)
    if up == nil: break
    discard SSL_CTX_ctrl(c, 14, 0, up)         # EXTRA_CHAIN_CERT
  X509_free(x)
  EVP_PKEY_free(k)
  discard BIO_free(b)

proc context(m: pointer): pointer =
  result = SSL_CTX_new(m)
  if result != nil: discard SSL_CTX_ctrl(result, 123, 0x0303, nil)   # at least TLS 1.2

proc tlsServer*(pem: string): int =
  ## What a server's connections share, or -1 when the text holds no key and
  ## certificate that belong together.
  let c = context(TLS_server_method())
  if c == nil: return -1
  if not useIdentity(c, pem):
    SSL_CTX_free(c)
    return -1
  keepContext c

proc tlsAnyClient*(): int =
  ## A client that checks no certificate: for a peer that is known already.
  let c = context(TLS_client_method())
  if c == nil: return -1
  keepContext c

proc tlsClientAs*(pem: string): int =
  ## A client that shows this certificate when it is asked for one.
  let c = context(TLS_client_method())
  if c == nil: return -1
  if not useIdentity(c, pem):
    SSL_CTX_free(c)
    return -1
  keepContext c

proc letIn(ok: cint, store: pointer): cint {.cdecl.} = 1

proc askCertificate*(ctx: int) =
  ## From now on a client is asked for a certificate, whoever signed it, and let
  ## in without one too.
  let c = contextOf(ctx)
  if c == nil: return
  discard SSL_CTX_set_default_verify_paths(c)
  discard SSL_CTX_set_purpose(c, 7)                        # X509_PURPOSE_ANY
  discard SSL_CTX_set_session_id_context(c, "tuck".cstring, 4)
  SSL_CTX_set_verify(c, 1, cast[pointer](letIn))           # VERIFY_PEER

proc pipePeer*(p: int): seq[uint8] =
  ## The certificate the peer has shown, as DER; none when it has none.
  if pipeOf(p) == nil: return @[]
  let x = SSL_get1_peer_certificate(pipeOf(p))
  if x == nil: return @[]
  let n = i2d_X509(x, nil)
  if n > 0:
    result = newSeq[uint8](n)
    var at: pointer = addr result[0]
    discard i2d_X509(x, addr at)
  X509_free(x)

proc pipeTrusted*(p: int): bool =
  ## Whether somebody whom this system trusts has signed it.
  pipeOf(p) != nil and SSL_get_verify_result(pipeOf(p)) == 0

proc pipeOpen*(ctx: int): int =
  let c = contextOf(ctx)
  if c == nil: return -1
  let s = SSL_new(c)
  if s == nil: return -1
  SSL_set_bio(s, BIO_new(BIO_s_mem()), BIO_new(BIO_s_mem()))
  if SSL_is_server(s) == 1: SSL_set_accept_state(s)
  else: SSL_set_connect_state(s)
  keepPipe s

proc pipeFeed*(p: int, data: string) =
  if pipeOf(p) != nil and data.len > 0:
    discard BIO_write(SSL_get_rbio(pipeOf(p)), data.cstring, cint(data.len))

proc pipeTake*(p: int): seq[uint8] =
  if pipeOf(p) == nil: return @[]
  drained(SSL_get_wbio(pipeOf(p)))

proc pipeState*(p: int): int =
  ## 0: the handshake goes on; 1: open; 2: it failed, or the peer ended it.
  let s = pipeOf(p)
  if s == nil or pipeAt(p).broken: return 2
  if SSL_is_init_finished(s) == 1: return 1
  ERR_clear_error()
  let r = SSL_do_handshake(s)
  if r == 1: 1 elif waits(p, r): 0 else: 2

proc pipeRead*(p: int): seq[uint8] =
  ## The next of the peer's bytes, none when it said no more. A piece at a time,
  ## at its own size: the caller puts them together, and frees them.
  if pipeOf(p) == nil or pipeAt(p).broken: return @[]
  var buf: array[4096, uint8]
  ERR_clear_error()
  let n = SSL_read(pipeOf(p), addr buf[0], cint(buf.len))
  if n <= 0:
    discard waits(p, n)
    return @[]
  result = newSeq[uint8](n)
  copyMem(addr result[0], addr buf[0], n)

proc pipeWrite*(p: int, data: seq[uint8]) =
  if pipeOf(p) == nil or data.len == 0: return
  ERR_clear_error()
  discard SSL_write(pipeOf(p), unsafeAddr data[0], cint(data.len))

proc pipeEnd*(p: int) =
  if pipeOf(p) != nil and not pipeAt(p).broken: discard SSL_shutdown(pipeOf(p))

proc pipeFree*(p: int) =
  if pipeOf(p) == nil: return
  SSL_free(pipeOf(p))
  pipeAt(p).ssl = nil
