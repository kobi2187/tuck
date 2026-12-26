# App: mumble-server (a port of Murmur, in stages)

The control protocol of the [Mumble](https://www.mumble.info) voice server, after its C++ source
at commit `d6a6f5e`. Clients connect over TLS, log in, talk in text and by voice, and move
between rooms. All 27 message types and their bytes are here, the four states a connection can be in,
and which message does what in which state. It is the proving ground for state contracts
(`docs/audit/LEDGER.md`, S1 to S7): Mumble keeps these rules by hand, and here the compiler does.

```sh
tuck b murmurd.tuck --stdlib:stdlib-project && ./murmurd --rooms "Den,Music"
tuck b doorcheck.tuck --stdlib:stdlib-project && ./doorcheck
tuck b murmur.tuck --stdlib:stdlib-project && ./murmur
tuck b wirecheck.tuck --stdlib:stdlib-project && ./wirecheck
tuck b cryptcheck.tuck --stdlib:stdlib-project && ./cryptcheck
tuck protocol murmur.tuck --stdlib:stdlib-project --check:murmur.protocol
```

`murmurd` is the server. Its first start makes a key and a certificate (`murmurd.pem`) and, unless
`MURMUR_SUPERUSER` holds one, prints a password for the SuperUser. `doorcheck` is the same server
with clients of its own inside the program, over real sockets and TLS.

The example client of [mumble-port-nim](https://github.com/kobi2187/mumble-port-nim), which shares no
code with this, checks the certificate, logs in, speaks, and hears itself back by UDP: 50 of 50
packets, from the server on each of the four backends.

`murmur` drives the server's core with scripted clients: alice and bob, and mallory, who is hostile. It
prints everything each one is sent. Each program's `.out` is its text, the same on Nim, Odin, D and C.

## The files

| File | What it holds |
|---|---|
| `mumblemsg` | the 27 messages |
| `mumbleframe` | whole messages out of a stream of bytes; `Reading` says what the next byte belongs to |
| `mumblewire` | a message as bytes and back, over `std.encoding`'s `protobuf` |
| `mumblelogin` | a login: asked, accepted or refused; only `check` accepts one |
| `mumbleconn` | `Conn`, the four states and the edges between them; only `finishAuth` lets anybody in |
| `mumblesession` | `admit`, the table that says which message gets in; the handlers; the permit to kick |
| `mumblesecret` | the secret a client and the server share, a packet opened with it, and where the client is |
| `mumblevoice` | a packet of sound: where its sender wants it, and who the others hear |
| `mumbleserver` | the clients together: roster, rooms, mail |
| `mumblelink` | one client's socket: its secret, whole messages, and the rules of closing |
| `mumbledoor` | the actor that owns the server and every link, and the tasks that wait for the sockets |
| `murmurd` | the program: its command line and its identity |
| `mumbleshow` | a message as one line to read |
| `murmur` | the scripted clients |
| `doorcheck` | clients that come in through the door |
| `cryptcheck` | two sides whose packets get lost, overtake each other, are repeated and forged |
| `wirecheck` | the 27 messages against bytes that Google's Protocol Buffers wrote |
| `murmur.protocol` | the manifest: every state, edge, table row and fn that takes a state |

## How a client is served

One actor, `Door`, owns the server and all links, so nothing is shared and there is no lock in the
program. The actor never waits. For each client one task reads, and while there is something to send
another one writes; both only send the actor messages.

```
socket --> reads --> Door.heard --> Link.hear --> decode --> Server.deliver
socket <-- writes <-- Link.next <-- Link.tell <-- encode <-- Server.takeMail
```

`Link` decides everything about a socket, without touching it. After any change the door asks
`next`, and the answer is a `Step`: write this, shut down, close, or rest. The `match` on it takes
no `else`, so a new step cannot be forgotten. Its life runs along the edges of `Life`, which is
why a file descriptor is closed once, and only after its reader and its writer are both done.

Voice by UDP has one socket for everyone. One task more waits at it, and sending never waits.

```
UDP --> listens --> Door.landed --> Server.receivePacket --> Session.receivePacket
UDP <-- sendPacket <-- Door <-- Server.takePackets
```

A packet does not say whose it is; only its cipher tells. The client that was at the address last is
asked first, then every other one, so a stray packet costs one try per user. Where a client is, is
known from its first packet that opens. Until then, and again after it speaks through TLS, it hears
through TLS. A client's `Ping` is answered with how many of its packets came, which is how it finds
out that UDP does not reach us.

The parts that are not Mumble's own are in the library: `datagram` (UDP), `ocb2` (the cipher) and
`replay` (which packets came already, as in IPsec, DTLS and SRTP).

A client that is silent for 30 seconds is let go, and so is one that leaves a megabyte unread.

## What the compiler refuses

`tests/suites/mumble_attacks.nim` makes each edit to this source and expects a refusal, with the
nearest honest edit beside it accepted.

| Careless code | Refused by |
|---|---|
| handles a text message before the login | TK-SC02 |
| reads the user of a closed connection | TK-SC01 |
| marks a connection authenticated without `finishAuth` | TK-TR02 |
| puts a saved connection back after a disconnect | TK-TR01 |
| gives one connection's login to another | TK-TR01 |
| swaps the user on a connection that is logged in | TK-TR02 |
| adds a handler that uses login data and forgets the login check | TK-SC01 |
| accepts a password anywhere but in `check` | TK-TR02 |
| sends a voice on under another's name | TK-TR02 |
| kicks without a permit, or on a denied one | TK-SC02 |
| turns a permit for one target on another | TK-TR02 |
| puts one session, or its connection, in another's place | TK-TR03 |
| gives a connection, a login or a permit another number on the way | TK-TR04 |
| reads a packet before it is opened | TK-SC01 |
| calls a packet opened without the cipher | TK-TR02 |
| sends voice to an address that no packet proved | TK-TR02 |
| takes a client to be where a stranger's packet came from | TK-SC02 |
| adds a message and decides nothing about it | the tables and `match`es that miss it |

It does **not** refuse a mistake inside `finishAuth` or `check` themselves.

## What the wire refuses

Bytes from a stranger never stop the server. A size over 8 MiB ends the connection before a byte of
the payload is waited for, a payload over 64 KiB is passed over and the next message still read, and
bytes that are no message are `none`. `wirecheck` cuts each message short at every byte and turns
every byte into another. The compiler had a say too: `Reading.Payload` can only be made by
`afterHeader`, from the connection's own header (TK-TR02), so nothing reads a payload whose size
was never looked at.

## What is left out so far

Whispers are counted and not sent, positions in a game are left out, and only the packets
of clients from 1.5 on are read. The unencrypted ping of a client's server list gets no answer, and
UDP is IPv4 only. Nine messages are routed and then only counted (`Effect.NotPorted`): channel edits, ACLs, bans,
context actions, the user list, blobs, permission queries and voice targets; a kick with a ban is counted too. Passwords are compared as text. Changing
another user's state is refused to everyone, admins included. A text to a whole tree of channels is
counted, not sent.

Where it differs from Mumble: a login is not followed by `SuggestConfig`; a kick has to name its target, where Mumble reads a missing one as the sender; and a
session id is never used twice, where Mumble hands them out again. So the server keeps one small
entry for every connection it ever had, about 1 KB.

Next: channels and permissions.

**What to port them from.** [mumble-port-nim](https://github.com/kobi2187/mumble-port-nim) (read at
`201170c`) is a tested Nim port of libmumble, with test vectors: framing (`pack`), the messages
(`protowire`, `protocodec`, `message`), TLS (`tls`, `connection`, `peer`), voice encryption
(`voicecrypt`, `cryptocb2`) and a one-channel example server. Use it for the wire and voice. It has
no channels, ACLs, bans or registered users: for those, and for what the server allows, Mumble's own
C++ is still the source. States it keeps by hand, which become types here: a connection's
`csHandshake`, `csOpen`, `csEnded`; a `User` whose empty `name` means "not logged in"; a
`VoiceCrypt` that may not be ready; an address known only once a packet from it decrypts.

Mumble is BSD-licensed; its notice is in `LICENSE.mumble`.
