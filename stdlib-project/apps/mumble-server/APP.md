# App: mumble-server (a port of Murmur, in stages)

The control protocol of the [Mumble](https://www.mumble.info) voice server, after its C++ source
at commit `d6a6f5e`, with no network yet: all 27 message types and their bytes, the four states a
connection can be in, and which message does what in which state. It is the proving ground for state contracts
(`docs/audit/LEDGER.md`, S1 to S7): Mumble keeps these rules by hand, and here the compiler does.

```sh
tuck b murmur.tuck --stdlib:stdlib-project && ./murmur
tuck b wirecheck.tuck --stdlib:stdlib-project && ./wirecheck
tuck protocol murmur.tuck --stdlib:stdlib-project --check:murmur.protocol
```

`murmur` drives the server with scripted clients: alice and bob, and mallory, who is hostile. It
prints everything each one is sent (`murmur.out` is that text, the same on Nim, Odin and D).

## The files

| File | What it holds |
|---|---|
| `mumblemsg` | the 27 messages |
| `mumbleframe` | whole messages out of a stream of bytes; `Reading` says what the next byte belongs to |
| `mumblewire` | a message as bytes and back, over `std.encoding`'s `protobuf` |
| `mumblelogin` | a login: asked, accepted or refused; only `check` accepts one |
| `mumbleconn` | `Conn`, the four states and the edges between them; only `finishAuth` lets anybody in |
| `mumblesession` | `admit`, the table that says which message gets in; the handlers; the permit to kick |
| `mumbleserver` | the clients together: roster, rooms, mail |
| `murmur` | the scripted clients |
| `wirecheck` | the 27 messages against bytes that Google's Protocol Buffers wrote |
| `murmur.protocol` | the manifest: every state, edge, table row and fn that takes a state |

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
| kicks without a permit, or on a denied one | TK-SC02 |
| turns a permit for one target on another | TK-TR02 |
| puts one session, or its connection, in another's place | TK-TR03 |
| gives a connection, a login or a permit another number on the way | TK-TR04 |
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

Eleven messages are routed and then only counted (`Effect.NotPorted`): channel edits, ACLs, bans,
context actions, the user list, blobs, permission queries, the encryption setup and voice targets,
and tunnelled voice; a kick with a ban is counted too. Passwords are compared as text. Changing
another user's state is refused to everyone, admins included. A text to a whole tree of channels is
counted, not sent.

Where it differs from Mumble: a login is not followed by `CryptSetup` and
`SuggestConfig`; a kick has to name its target, where Mumble reads a missing one as the sender; and a
session id is never used twice, where Mumble hands them out again.

Next: a TLS server, then voice, then channels and permissions.

**What to port them from.** [mumble-port-nim](https://github.com/kobi2187/mumble-port-nim) (read at
`201170c`) is a tested Nim port of libmumble, with test vectors: framing (`pack`), the messages
(`protowire`, `protocodec`, `message`), TLS (`tls`, `connection`, `peer`), voice encryption
(`voicecrypt`, `cryptocb2`) and a one-channel example server. Use it for the wire and voice. It has
no channels, ACLs, bans or registered users: for those, and for what the server allows, Mumble's own
C++ is still the source. States it keeps by hand, which become types here: a connection's
`csHandshake`, `csOpen`, `csEnded`; a `User` whose empty `name` means "not logged in"; a
`VoiceCrypt` that may not be ready; an address known only once a packet from it decrypts.

Mumble is BSD-licensed; its notice is in `LICENSE.mumble`.
