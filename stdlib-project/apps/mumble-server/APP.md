# App: mumble-server (a port of Murmur, in stages)

The control protocol of the [Mumble](https://www.mumble.info) voice server, after its C++ source
(commits `d6a6f5e` and `445b97d`). Clients connect over TLS, log in, talk in text and by voice, and
move between channels. They make, link, move and remove channels, whisper, write each channel's
rules, register, and ban, as far as the rules let them. What lasts is kept in a file. All 27 message types and their bytes are here, the four states a connection can be in,
and which message does what in which state. It is the proving ground for state contracts
(`docs/audit/LEDGER.md`, S1 to S7): Mumble keeps these rules by hand, and here the compiler does.

```sh
tuck b murmurd.tuck --stdlib:stdlib-project && ./murmurd --rooms "Den,Music"
tuck b doorcheck.tuck --stdlib:stdlib-project && ./doorcheck
tuck b murmur.tuck --stdlib:stdlib-project && ./murmur
tuck b aclcheck.tuck --stdlib:stdlib-project && ./aclcheck
tuck b wirecheck.tuck --stdlib:stdlib-project && ./wirecheck
tuck b cryptcheck.tuck --stdlib:stdlib-project && ./cryptcheck
tuck protocol murmur.tuck --stdlib:stdlib-project --check:murmur.protocol
```

`murmurd` is the server. Its first start makes a key and a certificate (`murmurd.pem`), a store
(`murmurd.store`) and, unless `MURMUR_SUPERUSER` holds one, a password for the SuperUser, which it
prints. Later that variable sets a new one. `--rooms` are the rooms of a new store. `doorcheck` is the
same server with clients of its own inside the program, over real sockets and TLS.

The example client of [mumble-port-nim](https://github.com/kobi2187/mumble-port-nim), which shares no
code with this, checks the certificate, logs in, speaks, and hears itself back by UDP: 50 of 50
packets, from the server on each of the four backends. With a certificate it registers; the server is
killed and started again; and under another name it is let in as who it was.

`murmur` drives the server's core with scripted clients: alice and bob, and mallory, who is hostile. It
prints everything each one is sent. Each program's `.out` is its text, the same on Nim, Odin, D and C.

## The files

| File | What it holds |
|---|---|
| `mumblemsg` | the 27 messages |
| `mumbleframe` | whole messages out of a stream of bytes; `Reading` says what the next byte belongs to |
| `mumblewire` | a message as bytes and back, over `std.encoding`'s `protobuf` |
| `mumblelogin` | accounts and passwords; a login: asked, accepted or refused; only `check` accepts one |
| `mumbleban` | bans; a `Caller` at the door, whom only `vet` makes welcome |
| `mumblestore` | what lasts, as bytes and back |
| `mumbleconn` | `Conn`, the four states and the edges between them; only `finishAuth` lets anybody in |
| `mumblesession` | `admit`, the table that says which message gets in; the handlers; what each asks of the server |
| `mumbleacl` | the 17 rights, a channel's rules and groups, and `rights`: what somebody may do in a channel |
| `mumblehouse` | the channels and who is in them; the tree, the links, who hears whom |
| `mumblepermit` | an `Act` is what a client wants, a `Permit` whether it may; only `judge` approves |
| `mumblerulebook` | a channel's rules and groups as a message, and back |
| `mumblesecret` | the secret a client and the server share, a packet opened with it, and where the client is |
| `mumblevoice` | a packet of sound: where its sender wants it, and who the others hear |
| `mumbleserver` | carries out approved permits, and tells everybody; the mail |
| `mumblelink` | one client's socket: its secret, whole messages, and the rules of closing |
| `mumbledoor` | the actor that owns the server and every link, and the tasks that wait for the sockets and the file |
| `murmurd` | the program: its command line and its identity |
| `mumbleshow` | a message as one line to read |
| `murmur` | the scripted clients |
| `doorcheck` | clients that come in through the door |
| `aclcheck` | 1,916 questions of who may do what, against the answers of Mumble's own C++ |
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

## Who is who

A client makes its own certificate and shows it as it connects. Nobody has to have signed it: the
handshake proves that the client holds the key, so whoever shows it again is the same. The server knows
it by its SHA-1, as all of Mumble does.

`check` decides in Mumble's order. An account with a password is opened by the password alone. Any
other is opened by its certificate, whatever name was given, and the user gets the account's name. The
SuperUser is never known by a certificate. A name that has an account is nobody else's, and a guest may
take the name of another guest only from the same address or with the same certificate; then it is the
same user, whose connection was lost, and the old one goes.

Someone with a certificate can be registered, or do it themselves where the rules allow it. A password
is kept as a salt and what PBKDF2 makes of both.

## Who is kept out

The way in is a state of its own. `connect` takes a `Caller.Welcome`, only `vet` makes one, and `vet`
reads the bans: there is no way to a session that forgets them.

```
accept --> Caller.Unknown --> vet --> Caller.Welcome --> Server.connect
                                 \--> Caller.Banned  --> close
```

A ban is about a range of addresses, a certificate, or both, for good or for some seconds. The
certificate is seen only after the handshake, so it is asked about there (`Server.meet`). As in Mumble,
who is banned is not told so, and a new list does not touch those who are in.

## What lasts

`mumblestore` has no format of its own for a channel, its rules or the bans: it keeps the messages that
tell a client of them, with the accounts beside them. The house counts its `changes`. After whatever it
does, the door compares that count with the file's, in one place, and if they differ a task writes the
whole store beside the old one and then in its place. One writes at a time, and nobody waits for it.

A digest stands before it all. `murmur` changes and cuts a store at every byte, and none of them is
read; `murmurd` then refuses to start, since going on would write over it.

## Who may do what

In Mumble each handler checks a right and then acts, and one that forgets the check still acts. Here
the two are apart, and a value has to go from one to the other:

```
message --> Act --> Permit.Asked --> judge --> Permit.Approved --> Server.fulfil
                                          \--> Permit.Denied   --> PermissionDenied
                                          \--> Permit.Moot     --> nothing
```

`judge` alone makes an approved permit (TK-TR02). The act in it is the one that was asked (TK-TR04),
and `fulfil` takes no other permit (TK-SC02). `judge` wants a connection that is logged in, and looks
at the house without a way to change it. Each kind of act has one ruling, a list of conditions of
which the first that fails is the answer; the `match` over acts takes no `else`.

What somebody may do in a channel is worked out as in Mumble: the rules of every channel from the
root down are applied in order, unless a channel says it inherits none. A rule is about one account,
or about a group: a named one, `all`, `auth`, `in`, `out`, `sub` with its depths, a `#token`, each
`strong` (a certificate that somebody trusted signed), a `$hash`, each
turned around by `!` and asked elsewhere by `~`. `aclcheck` holds this to 120 random houses that
Mumble's own `ACL.cpp` and `Group.cpp` answered, compiled from its source.

A new store has one account, the SuperUser's. It may do anything, and by its rules hands out
rights to everybody, to those in a channel, or to those who know a word.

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
| does what nobody has judged, or what there was nothing to judge about | TK-SC02 |
| approves a permit anywhere but in `judge` | TK-TR02 |
| changes what an approved permit is for | TK-TR02, TK-TR04 |
| judges for a connection that is not logged in | TK-SC02 |
| adds a kind of act and no ruling on it | the `match`es that miss it |
| puts one session, or its connection, in another's place | TK-TR03 |
| gives a connection, a login or a permit another number on the way | TK-TR04 |
| connects somebody without a look at the bans | TK-SC02 |
| lets a banned caller in anywhere but in `vet` | TK-TR02 |
| vets one address and lets another in | TK-TR04 |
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

Positions in a game are left out, and only the packets of clients from 1.5 on are read. The
unencrypted ping of a client's server list gets no answer, and UDP is IPv4 only. Two messages are
routed and then only counted (`Effect.NotPorted`): context actions and blobs. There are no channel
listeners, no priority speaker, no comments or textures, no password for the whole server, and no limit
on how fast a client may ask.

A certificate that was renewed is a new one: Mumble also knows a user by the e-mail address in a
certificate that somebody trusted signed, and this does not. The store is not forced to the disk
(`fsync`), so a power cut can lose the last changes, though a crash of the program does not. A password
is checked in the actor itself, some 10 ms in which nobody else is served; Mumble does the same.

Where it differs from Mumble: a login is not followed by `SuggestConfig`; a kick has to name its target, where Mumble reads a missing one as the sender; and a
session id is never used twice, where Mumble hands them out again. So the server keeps one small
entry for every connection it ever had, about 1 KB.

Next: listeners, blobs and context actions.

**What to port them from.** [mumble-port-nim](https://github.com/kobi2187/mumble-port-nim) (read at
`201170c`) is a tested Nim port of libmumble, with test vectors: framing (`pack`), the messages
(`protowire`, `protocodec`, `message`), TLS (`tls`, `connection`, `peer`), voice encryption
(`voicecrypt`, `cryptocb2`) and a one-channel example server. Use it for the wire and voice. It has
no channels, ACLs, bans or registered users: for those, and for what the server allows, Mumble's own
C++ is still the source. States it keeps by hand, which become types here: a connection's
`csHandshake`, `csOpen`, `csEnded`; a `User` whose empty `name` means "not logged in"; a
`VoiceCrypt` that may not be ready; an address known only once a packet from it decrypts.

Mumble is BSD-licensed; its notice is in `LICENSE.mumble`.
