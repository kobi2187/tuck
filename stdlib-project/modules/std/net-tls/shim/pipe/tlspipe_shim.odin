// Odin impl module for std.net-tls' TLS without a socket, the twin of
// tlspipe_shim.nim. SSL pointers stay in these tables; Tuck holds handles.
package tlspipe_shim

import "core:c"
import "core:sync"

foreign import ssl "system:ssl"
foreign import crypto "system:crypto"

@(default_calling_convention = "c", private)
foreign crypto {
	BIO_new :: proc(m: rawptr) -> rawptr ---
	BIO_s_mem :: proc() -> rawptr ---
	BIO_new_mem_buf :: proc(buf: rawptr, len: c.int) -> rawptr ---
	BIO_free :: proc(b: rawptr) -> c.int ---
	BIO_ctrl_pending :: proc(b: rawptr) -> c.size_t ---
	BIO_read :: proc(b: rawptr, data: rawptr, n: c.int) -> c.int ---
	BIO_write :: proc(b: rawptr, data: rawptr, n: c.int) -> c.int ---
	PEM_read_bio_X509 :: proc(bio: rawptr, x: rawptr, cb: rawptr, u: rawptr) -> rawptr ---
	PEM_read_bio_PrivateKey :: proc(bio: rawptr, x: rawptr, cb: rawptr, u: rawptr) -> rawptr ---
	PEM_write_bio_X509 :: proc(bio: rawptr, x: rawptr) -> c.int ---
	PEM_write_bio_PrivateKey :: proc(bio: rawptr, k: rawptr, enc: rawptr, kstr: rawptr, klen: c.int, cb: rawptr, u: rawptr) -> c.int ---
	EVP_PKEY_CTX_new_id :: proc(id: c.int, e: rawptr) -> rawptr ---
	EVP_PKEY_keygen_init :: proc(cx: rawptr) -> c.int ---
	EVP_PKEY_CTX_set_ec_paramgen_curve_nid :: proc(cx: rawptr, nid: c.int) -> c.int ---
	EVP_PKEY_keygen :: proc(cx: rawptr, k: ^rawptr) -> c.int ---
	EVP_PKEY_CTX_free :: proc(cx: rawptr) ---
	EVP_PKEY_free :: proc(k: rawptr) ---
	EVP_sha256 :: proc() -> rawptr ---
	X509_new :: proc() -> rawptr ---
	X509_free :: proc(x: rawptr) ---
	X509_set_version :: proc(x: rawptr, v: c.long) -> c.int ---
	X509_get_serialNumber :: proc(x: rawptr) -> rawptr ---
	ASN1_INTEGER_set :: proc(a: rawptr, v: c.long) -> c.int ---
	X509_getm_notBefore :: proc(x: rawptr) -> rawptr ---
	X509_getm_notAfter :: proc(x: rawptr) -> rawptr ---
	X509_time_adj_ex :: proc(t: rawptr, days: c.int, secs: c.long, at: rawptr) -> rawptr ---
	X509_get_subject_name :: proc(x: rawptr) -> rawptr ---
	X509_NAME_add_entry_by_txt :: proc(n: rawptr, field: cstring, kind: c.int, data: rawptr, len: c.int, loc: c.int, set: c.int) -> c.int ---
	X509_set_issuer_name :: proc(x: rawptr, n: rawptr) -> c.int ---
	X509_set_pubkey :: proc(x: rawptr, k: rawptr) -> c.int ---
	X509_sign :: proc(x: rawptr, k: rawptr, md: rawptr) -> c.int ---
	i2d_X509 :: proc(x: rawptr, at: ^rawptr) -> c.int ---
	ERR_clear_error :: proc() ---
}

@(default_calling_convention = "c", private)
foreign ssl {
	TLS_server_method :: proc() -> rawptr ---
	TLS_client_method :: proc() -> rawptr ---
	SSL_CTX_new :: proc(m: rawptr) -> rawptr ---
	SSL_CTX_free :: proc(cx: rawptr) ---
	SSL_CTX_ctrl :: proc(cx: rawptr, cmd: c.int, larg: c.long, parg: rawptr) -> c.long ---
	SSL_CTX_use_certificate :: proc(cx: rawptr, x: rawptr) -> c.int ---
	SSL_CTX_use_PrivateKey :: proc(cx: rawptr, k: rawptr) -> c.int ---
	SSL_CTX_check_private_key :: proc(cx: rawptr) -> c.int ---
	SSL_new :: proc(cx: rawptr) -> rawptr ---
	SSL_free :: proc(s: rawptr) ---
	SSL_set_bio :: proc(s: rawptr, r: rawptr, w: rawptr) ---
	SSL_get_rbio :: proc(s: rawptr) -> rawptr ---
	SSL_get_wbio :: proc(s: rawptr) -> rawptr ---
	SSL_is_server :: proc(s: rawptr) -> c.int ---
	SSL_set_accept_state :: proc(s: rawptr) ---
	SSL_set_connect_state :: proc(s: rawptr) ---
	SSL_is_init_finished :: proc(s: rawptr) -> c.int ---
	SSL_do_handshake :: proc(s: rawptr) -> c.int ---
	SSL_get_error :: proc(s: rawptr, r: c.int) -> c.int ---
	SSL_read :: proc(s: rawptr, buf: rawptr, n: c.int) -> c.int ---
	SSL_write :: proc(s: rawptr, buf: rawptr, n: c.int) -> c.int ---
	SSL_shutdown :: proc(s: rawptr) -> c.int ---
	SSL_CTX_set_default_verify_paths :: proc(cx: rawptr) -> c.int ---
	SSL_CTX_set_purpose :: proc(cx: rawptr, purpose: c.int) -> c.int ---
	SSL_CTX_set_session_id_context :: proc(cx: rawptr, id: rawptr, len: c.uint) -> c.int ---
	SSL_CTX_set_verify :: proc(cx: rawptr, mode: c.int, cb: rawptr) ---
	SSL_get1_peer_certificate :: proc(s: rawptr) -> rawptr ---
	SSL_get_verify_result :: proc(s: rawptr) -> c.long ---
}

@(private) Pipe :: struct {
	ssl:    rawptr, // nil: freed
	broken: bool,
}

// Two threads may open pipes at once, a server's actor and a client: the tables
// are locked while they are looked at, and a pipe stays where it was made, so
// growing moves none that is in use. One pipe is one thread's at a time.
@(private) gate: sync.Mutex
@(private) gContexts: [dynamic]rawptr
@(private) gPipes: [dynamic]^Pipe

@(private)
keepContext :: proc(cx: rawptr) -> int {
	sync.guard(&gate)
	append(&gContexts, cx)
	return len(gContexts) - 1
}

@(private)
contextOf :: proc(ctx: int) -> rawptr {
	sync.guard(&gate)
	return ctx >= 0 && ctx < len(gContexts) ? gContexts[ctx] : nil
}

@(private)
keepPipe :: proc(s: rawptr) -> int {
	made := new(Pipe)
	made.ssl = s
	sync.guard(&gate)
	append(&gPipes, made)
	return len(gPipes) - 1
}

@(private)
pipeAt :: proc(p: int) -> ^Pipe {
	sync.guard(&gate)
	return p >= 0 && p < len(gPipes) ? gPipes[p] : nil
}

@(private)
pipeOf :: proc(p: int) -> rawptr {
	it := pipeAt(p)
	return it != nil ? it.ssl : nil
}

// `r` is what an SSL call answered; whether it only waits for more bytes. The
// errors of the thread are cleared before each such call: they are shared by
// every connection.
@(private)
waits :: proc(p: int, r: c.int) -> bool {
	why := SSL_get_error(pipeOf(p), r)
	more := why == 2 || why == 3 // WANT_READ, WANT_WRITE
	if !more do pipeAt(p).broken = true
	return more
}

// All that waits in a memory BIO.
@(private)
drained :: proc(b: rawptr) -> [dynamic]u8 {
	n := int(BIO_ctrl_pending(b))
	out := make([dynamic]u8, n)
	if n > 0 do BIO_read(b, raw_data(out), c.int(n))
	return out
}

@(private)
memory :: proc(t: string) -> rawptr { return BIO_new_mem_buf(raw_data(t), c.int(len(t))) }

@(private)
newKey :: proc() -> rawptr {
	k: rawptr
	cx := EVP_PKEY_CTX_new_id(408, nil) // EVP_PKEY_EC
	if EVP_PKEY_keygen_init(cx) == 1 && EVP_PKEY_CTX_set_ec_paramgen_curve_nid(cx, 415) == 1 {
		EVP_PKEY_keygen(cx, &k) // prime256v1
	}
	EVP_PKEY_CTX_free(cx)
	return k
}

// A new key and a certificate it signs itself, both in one PEM text.
newIdentity :: proc(name: string, days: int) -> [dynamic]u8 {
	k := newKey()
	x := X509_new()
	n := X509_get_subject_name(x)
	b := BIO_new(BIO_s_mem())
	X509_set_version(x, 2)
	ASN1_INTEGER_set(X509_get_serialNumber(x), 1)
	X509_time_adj_ex(X509_getm_notBefore(x), 0, 0, nil)
	X509_time_adj_ex(X509_getm_notAfter(x), c.int(days), 0, nil)
	X509_NAME_add_entry_by_txt(n, "CN", 0x1000, raw_data(name), c.int(len(name)), -1, 0)
	X509_set_issuer_name(x, n)
	made := k != nil && X509_set_pubkey(x, k) == 1 && X509_sign(x, k, EVP_sha256()) > 0 &&
		PEM_write_bio_PrivateKey(b, k, nil, nil, 0, nil, nil) == 1 && PEM_write_bio_X509(b, x) == 1
	out := made ? drained(b) : make([dynamic]u8)
	BIO_free(b)
	X509_free(x)
	EVP_PKEY_free(k)
	return out
}

@(private)
useIdentity :: proc(cx: rawptr, pem: string) -> bool {
	b := memory(pem)
	k := PEM_read_bio_PrivateKey(b, nil, nil, nil)
	BIO_free(b)
	b = memory(pem)
	x := PEM_read_bio_X509(b, nil, nil, nil)
	ok := k != nil && x != nil && SSL_CTX_use_certificate(cx, x) == 1 &&
		SSL_CTX_use_PrivateKey(cx, k) == 1 && SSL_CTX_check_private_key(cx) == 1
	for ok { // the rest of the chain, if any
		up := PEM_read_bio_X509(b, nil, nil, nil)
		if up == nil do break
		SSL_CTX_ctrl(cx, 14, 0, up) // EXTRA_CHAIN_CERT
	}
	X509_free(x)
	EVP_PKEY_free(k)
	BIO_free(b)
	return ok
}

@(private)
newContext :: proc(m: rawptr) -> rawptr {
	cx := SSL_CTX_new(m)
	if cx != nil do SSL_CTX_ctrl(cx, 123, 0x0303, nil) // at least TLS 1.2
	return cx
}

// What a server's connections share, or -1 when the text holds no key and
// certificate that belong together.
tlsServer :: proc(pem: string) -> int {
	cx := newContext(TLS_server_method())
	if cx == nil do return -1
	if !useIdentity(cx, pem) {
		SSL_CTX_free(cx)
		return -1
	}
	return keepContext(cx)
}

// A client that checks no certificate: for a peer that is known already.
tlsAnyClient :: proc() -> int {
	cx := newContext(TLS_client_method())
	if cx == nil do return -1
	return keepContext(cx)
}

// A client that shows this certificate when it is asked for one.
tlsClientAs :: proc(pem: string) -> int {
	cx := newContext(TLS_client_method())
	if cx == nil do return -1
	if !useIdentity(cx, pem) {
		SSL_CTX_free(cx)
		return -1
	}
	return keepContext(cx)
}

@(private)
letIn :: proc "c" (ok: c.int, store: rawptr) -> c.int { return 1 }

// From now on a client is asked for a certificate, whoever signed it, and let in
// without one too.
askCertificate :: proc(ctx: int) {
	cx := contextOf(ctx)
	if cx == nil do return
	id := [4]u8{'t', 'u', 'c', 'k'}
	SSL_CTX_set_default_verify_paths(cx)
	SSL_CTX_set_purpose(cx, 7) // X509_PURPOSE_ANY
	SSL_CTX_set_session_id_context(cx, &id[0], 4)
	SSL_CTX_set_verify(cx, 1, rawptr(letIn)) // VERIFY_PEER
}

// The certificate the peer has shown, as DER; none when it has none.
pipePeer :: proc(p: int) -> [dynamic]u8 {
	x := pipeOf(p) == nil ? nil : SSL_get1_peer_certificate(pipeOf(p))
	n := x == nil ? 0 : i2d_X509(x, nil)
	out := make([dynamic]u8, max(n, 0))
	if n > 0 {
		at := rawptr(raw_data(out))
		i2d_X509(x, &at)
	}
	X509_free(x)
	return out
}

// Whether somebody whom this system trusts has signed it.
pipeTrusted :: proc(p: int) -> bool {
	return pipeOf(p) != nil && SSL_get_verify_result(pipeOf(p)) == 0
}

pipeOpen :: proc(ctx: int) -> int {
	cx := contextOf(ctx)
	if cx == nil do return -1
	s := SSL_new(cx)
	if s == nil do return -1
	SSL_set_bio(s, BIO_new(BIO_s_mem()), BIO_new(BIO_s_mem()))
	if SSL_is_server(s) == 1 do SSL_set_accept_state(s)
	else do SSL_set_connect_state(s)
	return keepPipe(s)
}

pipeFeed :: proc(p: int, data: string) {
	if pipeOf(p) != nil && len(data) > 0 {
		BIO_write(SSL_get_rbio(pipeOf(p)), raw_data(data), c.int(len(data)))
	}
}

pipeTake :: proc(p: int) -> [dynamic]u8 {
	if pipeOf(p) == nil do return make([dynamic]u8)
	return drained(SSL_get_wbio(pipeOf(p)))
}

// 0: the handshake goes on; 1: open; 2: it failed, or the peer ended it.
pipeState :: proc(p: int) -> int {
	s := pipeOf(p)
	if s == nil || pipeAt(p).broken do return 2
	if SSL_is_init_finished(s) == 1 do return 1
	ERR_clear_error()
	r := SSL_do_handshake(s)
	if r == 1 do return 1
	return waits(p, r) ? 0 : 2
}

pipeRead :: proc(p: int) -> [dynamic]u8 {
	buf: [4096]u8
	n: c.int
	if pipeOf(p) != nil && !pipeAt(p).broken {
		ERR_clear_error()
		n = SSL_read(pipeOf(p), &buf[0], c.int(len(buf)))
		if n <= 0 do waits(p, n)
	}
	out := make([dynamic]u8, max(n, 0))
	copy(out[:], buf[:])
	return out
}

pipeWrite :: proc(p: int, data: [dynamic]u8) {
	if pipeOf(p) == nil || len(data) == 0 do return
	ERR_clear_error()
	SSL_write(pipeOf(p), raw_data(data), c.int(len(data)))
}

pipeEnd :: proc(p: int) {
	if pipeOf(p) != nil && !pipeAt(p).broken do SSL_shutdown(pipeOf(p))
}

pipeFree :: proc(p: int) {
	if pipeOf(p) == nil do return
	SSL_free(pipeOf(p))
	pipeAt(p).ssl = nil
}
