"""Peers that misbehave, for `hostile` (argv[1]) to deal with. Prints what it made
of each. Every port is one the system chose, so runs do not meet."""
import os, socket, ssl, subprocess, sys, tempfile, threading, time

program = os.path.abspath(sys.argv[1])
OK = b"HTTP/1.1 200 OK\r\n"
CHUNKED = OK + b"Transfer-Encoding: chunked\r\n\r\n"
ANSWERS = [
    ("cut short of its length", OK + b"Content-Length: 5000\r\n\r\nhello"),
    ("a chunk size past an int", CHUNKED + b"FFFFFFFFFFFFFFFFFFFF\r\nabc\r\n0\r\n\r\n"),
    ("the largest chunk size", CHUNKED + b"7FFFFFFFFFFFFFFF\r\nabc\r\n0\r\n\r\n"),
    ("a body over the limit", OK + b"\r\n" + b"x" * 2000000),
    ("a status past an int", b"HTTP/1.1 99999999999999999999 OK\r\n\r\n"),
    ("a head without end", OK + b"X: y\r\n" * 9000),
    ("chunks, one with an extension", CHUNKED + b"4;x=1\r\nWiki\r\n0\r\n\r\n"),
    ("a stated length", OK + b"Content-Length: 5\r\n\r\nhello"),
    ("silence", None),
]


def listener():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    s.listen(8)
    return s, s.getsockname()[1]


def in_background(work, *args):
    threading.Thread(target=work, args=args, daemon=True).start()


def serve(s, answer):
    held = []
    while True:
        c, _ = s.accept()
        held.append(c)
        if answer is None:
            continue
        try:
            c.recv(4096)
            c.sendall(answer)
            c.shutdown(socket.SHUT_WR)
        except OSError:
            pass          # the client hung up on us, as it should


def run(*args, **env):
    done = subprocess.run([program, *args], capture_output=True, text=True, timeout=60,
                          env={**os.environ, **env})
    return done.stdout.splitlines() + ([] if done.returncode == 0 else [f"exit {done.returncode} {done.stderr}"])


def http_client():
    urls = []
    for _, answer in ANSWERS:
        s, port = listener()
        in_background(serve, s, answer)
        urls.append(f"http://127.0.0.1:{port}/")
    lines = run("get", *urls, "http://127.0.0.1:1/\r\nX: y")
    for (what, _), line in zip(ANSWERS + [("a url with a line break", 0)], lines):
        print(f"{what}: {line}")


def http_server():
    s, port = listener()
    s.close()
    server = subprocess.Popen([program, "serve", str(port)])
    first = b"HTTP/1.1 "
    for what, request in [
        ("a body over the server's limit", b"POST / HTTP/1.1\r\nContent-Length: 16\r\n\r\n0123456789ABCDEF"),
        ("a head without end", b"GET / HTTP/1.1\r\nX: " + b"a" * 60000),
        ("no request at all", b"\x00\x01\x02\r\n\r\n"),
        ("a request", b"GET / HTTP/1.1\r\n\r\n"),
    ]:
        for _ in range(100):
            try:
                c = socket.create_connection(("127.0.0.1", port), timeout=20)
                break
            except OSError:
                time.sleep(0.05)
        c.sendall(request)
        print(f"{what}: {c.recv(4096).removeprefix(first)[:3].decode()}")
        c.close()
    print(f"the server ended: {server.wait(20)}")


def tls_client():
    with tempfile.TemporaryDirectory() as d:
        cert, key = f"{d}/cert.pem", f"{d}/key.pem"
        subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2",
                        "-subj", "/CN=localhost", "-addext", "subjectAltName=DNS:localhost",
                        "-keyout", key, "-out", cert], check=True, capture_output=True)
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.load_cert_chain(cert, key)
        s, port = listener()

        def handshakes():
            while True:
                c, _ = s.accept()
                try:
                    ctx.wrap_socket(c, server_side=True)
                except (ssl.SSLError, OSError):
                    pass

        in_background(handshakes)
        # One certificate, trusted, for localhost: at the same machine by
        # another name it is someone else's.
        for line in run("tls", str(port), "localhost", "127.0.0.1", SSL_CERT_FILE=cert):
            print(f"localhost's certificate at {line}")


http_client()
http_server()
tls_client()
