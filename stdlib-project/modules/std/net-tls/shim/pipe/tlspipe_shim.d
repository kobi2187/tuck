// D impl module for std.net-tls' TLS without a socket, the twin of
// tlspipe_shim.nim. SSL pointers stay in these tables; Tuck holds handles.
module tlspipe_shim;

import core.stdc.config : c_long;
import core.sync.mutex : Mutex;

pragma(lib, "ssl");
pragma(lib, "crypto");

private extern (C) nothrow @nogc
{
    void* BIO_new(void* m);
    void* BIO_s_mem();
    void* BIO_new_mem_buf(void* buf, int len);
    int BIO_free(void* b);
    size_t BIO_ctrl_pending(void* b);
    int BIO_read(void* b, void* data, int n);
    int BIO_write(void* b, void* data, int n);
    void* PEM_read_bio_X509(void* bio, void* x, void* cb, void* u);
    void* PEM_read_bio_PrivateKey(void* bio, void* x, void* cb, void* u);
    int PEM_write_bio_X509(void* bio, void* x);
    int PEM_write_bio_PrivateKey(void* bio, void* k, void* enc, void* kstr, int klen, void* cb, void* u);
    void* EVP_PKEY_CTX_new_id(int id, void* e);
    int EVP_PKEY_keygen_init(void* c);
    int EVP_PKEY_CTX_set_ec_paramgen_curve_nid(void* c, int nid);
    int EVP_PKEY_keygen(void* c, void** k);
    void EVP_PKEY_CTX_free(void* c);
    void EVP_PKEY_free(void* k);
    void* EVP_sha256();
    void* X509_new();
    void X509_free(void* x);
    int X509_set_version(void* x, c_long v);
    void* X509_get_serialNumber(void* x);
    int ASN1_INTEGER_set(void* a, c_long v);
    void* X509_getm_notBefore(void* x);
    void* X509_getm_notAfter(void* x);
    void* X509_time_adj_ex(void* t, int days, c_long secs, void* at);
    void* X509_get_subject_name(void* x);
    int X509_NAME_add_entry_by_txt(void* n, const(char)* field, int kind, void* data, int len, int loc, int set);
    int X509_set_issuer_name(void* x, void* n);
    int X509_set_pubkey(void* x, void* k);
    int X509_sign(void* x, void* k, void* md);
    void* TLS_server_method();
    void* TLS_client_method();
    void* SSL_CTX_new(void* m);
    void SSL_CTX_free(void* c);
    c_long SSL_CTX_ctrl(void* c, int cmd, c_long larg, void* parg);
    int SSL_CTX_use_certificate(void* c, void* x);
    int SSL_CTX_use_PrivateKey(void* c, void* k);
    int SSL_CTX_check_private_key(void* c);
    void* SSL_new(void* c);
    void SSL_free(void* s);
    void SSL_set_bio(void* s, void* r, void* w);
    void* SSL_get_rbio(void* s);
    void* SSL_get_wbio(void* s);
    int SSL_is_server(void* s);
    void SSL_set_accept_state(void* s);
    void SSL_set_connect_state(void* s);
    int SSL_is_init_finished(void* s);
    int SSL_do_handshake(void* s);
    int SSL_get_error(void* s, int r);
    int SSL_read(void* s, void* buf, int n);
    int SSL_write(void* s, void* buf, int n);
    int SSL_shutdown(void* s);
    int SSL_CTX_set_default_verify_paths(void* c);
    int SSL_CTX_set_purpose(void* c, int purpose);
    int SSL_CTX_set_session_id_context(void* c, const(char)* id, uint len);
    void SSL_CTX_set_verify(void* c, int mode, void* cb);
    void* SSL_get1_peer_certificate(void* s);
    c_long SSL_get_verify_result(void* s);
    int i2d_X509(void* x, void** at);
    void ERR_clear_error();
}

private struct Pipe
{
    void* ssl; // null: freed
    bool broken;
}

// Two threads may open pipes at once, a server's actor and a client: the tables
// are locked while they are looked at, and a pipe stays where it was made, so
// growing moves none that is in use. One pipe is one thread's at a time.
private __gshared Mutex gate;
private __gshared void*[] gContexts;
private __gshared Pipe*[] gPipes;
shared static this() { gate = new Mutex; }

private long keepContext(void* c)
{
    synchronized (gate)
    {
        gContexts ~= c;
        return cast(long) gContexts.length - 1;
    }
}

private void* contextOf(long ctx)
{
    synchronized (gate)
        return ctx >= 0 && ctx < gContexts.length ? gContexts[cast(size_t) ctx] : null;
}

private long keepPipe(void* s)
{
    auto made = new Pipe(s, false);
    synchronized (gate)
    {
        gPipes ~= made;
        return cast(long) gPipes.length - 1;
    }
}

private Pipe* pipeAt(long p)
{
    synchronized (gate)
        return p >= 0 && p < gPipes.length ? gPipes[cast(size_t) p] : null;
}

private void* pipeOf(long p)
{
    auto it = pipeAt(p);
    return it is null ? null : it.ssl;
}

/// `r` is what an SSL call answered; whether it only waits for more bytes. The
/// errors of the thread are cleared before each such call: they are shared by
/// every connection.
private bool waits(long p, int r)
{
    auto why = SSL_get_error(pipeOf(p), r);
    bool more = why == 2 || why == 3; // WANT_READ, WANT_WRITE
    if (!more) pipeAt(p).broken = true;
    return more;
}

/// All that waits in a memory BIO.
private ubyte[] drained(void* b)
{
    auto n = BIO_ctrl_pending(b);
    if (n == 0) return [];
    auto out_ = new ubyte[n];
    BIO_read(b, out_.ptr, cast(int) n);
    return out_;
}

private void* memory(string t) { return BIO_new_mem_buf(cast(void*) t.ptr, cast(int) t.length); }

private void* newKey()
{
    void* k = null;
    auto c = EVP_PKEY_CTX_new_id(408, null); // EVP_PKEY_EC
    if (EVP_PKEY_keygen_init(c) == 1 && EVP_PKEY_CTX_set_ec_paramgen_curve_nid(c, 415) == 1)
        EVP_PKEY_keygen(c, &k); // prime256v1
    EVP_PKEY_CTX_free(c);
    return k;
}

/// A new key and a certificate it signs itself, both in one PEM text.
ubyte[] newIdentity(string name, long days)
{
    auto k = newKey();
    auto x = X509_new();
    auto n = X509_get_subject_name(x);
    auto b = BIO_new(BIO_s_mem());
    X509_set_version(x, 2);
    ASN1_INTEGER_set(X509_get_serialNumber(x), 1);
    X509_time_adj_ex(X509_getm_notBefore(x), 0, 0, null);
    X509_time_adj_ex(X509_getm_notAfter(x), cast(int) days, 0, null);
    X509_NAME_add_entry_by_txt(n, "CN", 0x1000, cast(void*) name.ptr, cast(int) name.length, -1, 0);
    X509_set_issuer_name(x, n);
    ubyte[] out_;
    if (k !is null && X509_set_pubkey(x, k) == 1 && X509_sign(x, k, EVP_sha256()) > 0
            && PEM_write_bio_PrivateKey(b, k, null, null, 0, null, null) == 1 && PEM_write_bio_X509(b, x) == 1)
        out_ = drained(b);
    BIO_free(b);
    X509_free(x);
    EVP_PKEY_free(k);
    return out_;
}

private bool useIdentity(void* c, string pem)
{
    auto b = memory(pem);
    auto k = PEM_read_bio_PrivateKey(b, null, null, null);
    BIO_free(b);
    b = memory(pem);
    auto x = PEM_read_bio_X509(b, null, null, null);
    bool ok = k !is null && x !is null && SSL_CTX_use_certificate(c, x) == 1
        && SSL_CTX_use_PrivateKey(c, k) == 1 && SSL_CTX_check_private_key(c) == 1;
    while (ok) // the rest of the chain, if any
    {
        auto up = PEM_read_bio_X509(b, null, null, null);
        if (up is null) break;
        SSL_CTX_ctrl(c, 14, 0, up); // EXTRA_CHAIN_CERT
    }
    X509_free(x);
    EVP_PKEY_free(k);
    BIO_free(b);
    return ok;
}

private void* context(void* m)
{
    auto c = SSL_CTX_new(m);
    if (c !is null) SSL_CTX_ctrl(c, 123, 0x0303, null); // at least TLS 1.2
    return c;
}

/// What a server's connections share, or -1 when the text holds no key and
/// certificate that belong together.
long tlsServer(string pem)
{
    auto c = context(TLS_server_method());
    if (c is null) return -1;
    if (!useIdentity(c, pem))
    {
        SSL_CTX_free(c);
        return -1;
    }
    return keepContext(c);
}

/// A client that checks no certificate: for a peer that is known already.
long tlsAnyClient()
{
    auto c = context(TLS_client_method());
    if (c is null) return -1;
    return keepContext(c);
}

/// A client that shows this certificate when it is asked for one.
long tlsClientAs(string pem)
{
    auto c = context(TLS_client_method());
    if (c is null) return -1;
    if (!useIdentity(c, pem))
    {
        SSL_CTX_free(c);
        return -1;
    }
    return keepContext(c);
}

private extern (C) int letIn(int ok, void* store) nothrow @nogc { return 1; }

/// From now on a client is asked for a certificate, whoever signed it, and let in
/// without one too.
void askCertificate(long ctx)
{
    auto c = contextOf(ctx);
    if (c is null) return;
    SSL_CTX_set_default_verify_paths(c);
    SSL_CTX_set_purpose(c, 7); // X509_PURPOSE_ANY
    SSL_CTX_set_session_id_context(c, "tuck".ptr, 4);
    SSL_CTX_set_verify(c, 1, cast(void*) &letIn); // VERIFY_PEER
}

/// The certificate the peer has shown, as DER; none when it has none.
ubyte[] pipePeer(long p)
{
    auto x = pipeOf(p) is null ? null : SSL_get1_peer_certificate(pipeOf(p));
    if (x is null) return [];
    ubyte[] out_;
    auto n = i2d_X509(x, null);
    if (n > 0)
    {
        out_ = new ubyte[n];
        void* at = out_.ptr;
        i2d_X509(x, &at);
    }
    X509_free(x);
    return out_;
}

/// Whether somebody whom this system trusts has signed it.
bool pipeTrusted(long p) { return pipeOf(p) !is null && SSL_get_verify_result(pipeOf(p)) == 0; }

long pipeOpen(long ctx)
{
    auto c = contextOf(ctx);
    if (c is null) return -1;
    auto s = SSL_new(c);
    if (s is null) return -1;
    SSL_set_bio(s, BIO_new(BIO_s_mem()), BIO_new(BIO_s_mem()));
    if (SSL_is_server(s) == 1) SSL_set_accept_state(s);
    else SSL_set_connect_state(s);
    return keepPipe(s);
}

void pipeFeed(long p, string data)
{
    if (pipeOf(p) !is null && data.length > 0)
        BIO_write(SSL_get_rbio(pipeOf(p)), cast(void*) data.ptr, cast(int) data.length);
}

ubyte[] pipeTake(long p)
{
    if (pipeOf(p) is null) return [];
    return drained(SSL_get_wbio(pipeOf(p)));
}

/// 0: the handshake goes on; 1: open; 2: it failed, or the peer ended it.
long pipeState(long p)
{
    auto s = pipeOf(p);
    if (s is null || pipeAt(p).broken) return 2;
    if (SSL_is_init_finished(s) == 1) return 1;
    ERR_clear_error();
    auto r = SSL_do_handshake(s);
    return r == 1 ? 1 : waits(p, r) ? 0 : 2;
}

/// The next of the peer's bytes, none when it said no more (see the Nim twin).
ubyte[] pipeRead(long p)
{
    if (pipeOf(p) is null || pipeAt(p).broken) return [];
    ubyte[4096] buf;
    ERR_clear_error();
    auto n = SSL_read(pipeOf(p), buf.ptr, cast(int) buf.length);
    if (n > 0) return buf[0 .. n].dup;
    waits(p, n);
    return [];
}

void pipeWrite(long p, ubyte[] data)
{
    if (pipeOf(p) is null || data.length == 0) return;
    ERR_clear_error();
    SSL_write(pipeOf(p), data.ptr, cast(int) data.length);
}

void pipeEnd(long p)
{
    if (pipeOf(p) !is null && !pipeAt(p).broken) SSL_shutdown(pipeOf(p));
}

void pipeFree(long p)
{
    if (pipeOf(p) is null) return;
    SSL_free(pipeOf(p));
    pipeAt(p).ssl = null;
}
