## The Mumble port (stdlib-project/apps/mumble-server) against careless code:
## every edit here would let a client do what it may not, and has to be refused
## by the compiler. Beside each one is the nearest edit that is fine, in the same
## place, so a refusal of everything does not pass for a refusal of the attack.
##
## The first seven are the attack list of the state-contracts spec.
import std/[os, sets, strutils, tables]
import ../harness

const
  Port = "stdlib-project/apps/mumble-server"
  Manifest = Port / "murmur.protocol"

type Attack = tuple
  ## `at` is replaced in `file`: by `wrong`, which must be refused with `code`,
  ## and by `right`, which must be accepted.
  name, file, at, wrong, code, right: string

const
  BeforeLogin = "              _: return nothing\n          _: return nothing\n"
  HangUp = "  fn hangUp({self: Self}) -> void:\n    self.c = Conn.Rejected\n"
  EndOfConn = "fn setTokens("
  Permit = "  let p = {p: asked, c: c, targetId: target.value.userId} checkKick\n" &
           "  match p:\n    Granted:\n"
  Gone = "    self.hangUp {session: link + 1}\n"
  PutBack = "    self.sessions[link] = s\n"
  Connect = "    let s = {link: link, random: random} openSession\n"
  Unseal = "        let got = self.secret.unseal {d: d}\n"
  Meet = "            self.path = {p: self.path, d: got, sender: sender} meetAt\n"
  Unopened = "    let nonce = {nonce: self.theirs, by: steps} moved\n"
  EndOfTable = "fn one({e: Effect})"

const Attacks: seq[Attack] = @[
  ("a text message handled before the login", "mumblesession.tuck", BeforeLogin,
   "              _: return nothing\n" &
   "          TextMessage: return {c: self.c, sessions: m.sessions, channels: m.channels, trees: m.trees, message: m.message} sendText\n" &
   "          _: return nothing\n",
   "TK-SC02",
   "              _: return nothing\n" &
   "          TextMessage: return {what: \"text before login\"} later\n" &
   "          _: return nothing\n"),
  ("the user of a closed connection", "mumbleconn.tuck", EndOfConn,
   "fn whoLeft({c: Conn.Rejected}) -> str:\n  return c.name\n\nfn setTokens(",
   "TK-SC01",
   "fn whoLeft({c: Conn.Authenticated}) -> str:\n  return c.name\n\nfn setTokens("),
  ("authenticated without finishAuth", "mumbleconn.tuck", EndOfConn,
   "fn letIn({c: Conn.Authenticating, userId: int}) -> Conn.Authenticated:\n" &
   "  let t: Seq[str] = []\n" &
   "  return {link: c.link, session: c.session, name: c.name, userId: userId, admin: true, tokens: t} Conn.Authenticated\n\n" &
   "fn setTokens(",
   "TK-TR02",
   "fn letIn({c: Conn.Authenticating, l: Login.Accepted}) -> Conn.Authenticated | Conn.Rejected:\n" &
   "  return {c: c, l: l} finishAuth\n\n" &
   "fn setTokens("),
  ("a saved connection put back after a disconnect", "mumblesession.tuck", HangUp,
   "  fn hangUp({self: Self}) -> void:\n    let saved = self.c\n" &
   "    self.c = Conn.Rejected\n    self.c = saved\n",
   "TK-TR01",
   "  fn hangUp({self: Self}) -> void:\n    let saved = self.c\n" &
   "    match saved:\n      Authenticated: self.release = saved.name\n      _: discard\n" &
   "    self.c = Conn.Rejected\n"),
  ("one connection's login given to another", "mumblesession.tuck", HangUp,
   HangUp & "\n  fn become({self: Self, other: Session}) -> void:\n" &
   "    match self.c:\n      Connected: self.c = other.c\n      _: discard\n",
   "TK-TR01",
   HangUp & "\n  fn become({self: Self, other: Session}) -> void:\n" &
   "    match self.c:\n      Connected: self.release = other.release\n      _: discard\n"),
  ("another user on a connection that is logged in", "mumblesession.tuck", HangUp,
   HangUp & "\n  fn rename({self: Self, name: str}) -> void:\n" &
   "    match self.c:\n      Authenticated: self.c.name = name\n      _: discard\n",
   "TK-TR02",
   HangUp & "\n  fn retoken({self: Self, tokens: Seq[str]}) -> void:\n" &
   "    match self.c:\n      Authenticated: self.c = {c: self.c, tokens: tokens} setTokens\n      _: discard\n"),
  ("a handler that forgets the login check", "mumblesession.tuck", EndOfTable,
   "fn whisper({c: Conn, dest: int, text: str}) -> Effect:\n" &
   "  let nowhere: Seq[int] = []\n" &
   "  let m = {actorId: c.session, sessions: [dest], channels: nowhere, trees: nowhere, message: text} Msg.TextMessage\n" &
   "  return {dest: dest, m: m} Effect.Send\n\nfn one({e: Effect})",
   "TK-SC01",
   "fn whisper({c: Conn.Authenticated, dest: int, text: str}) -> Effect:\n" &
   "  let nowhere: Seq[int] = []\n" &
   "  let m = {actorId: c.session, sessions: [dest], channels: nowhere, trees: nowhere, message: text} Msg.TextMessage\n" &
   "  return {dest: dest, m: m} Effect.Send\n\nfn one({e: Effect})"),
  # Beyond the list: the other promises the port makes.
  ("a password accepted by someone other than check", "mumblelogin.tuck", "fn refuse(",
   "fn trust({l: Login.Asked}) -> Login.Accepted:\n" &
   "  return {session: l.session, name: l.name, userId: 0, admin: true} Login.Accepted\n\nfn refuse(",
   "TK-TR02",
   "fn distrust({l: Login.Asked}) -> Login.Refused:\n" &
   "  return {session: l.session, kind: RejectType.NoReason, reason: \"no\"} Login.Refused\n\nfn refuse("),
  ("a kick without asking for the permit", "mumblesession.tuck",
   "  let p = {p: asked, c: c, targetId: target.value.userId} checkKick\n",
   "  return {p: asked, reason: reason} kick\n", "TK-SC02",
   "  let who = target.value\n  let p = {p: asked, c: c, targetId: who.userId} checkKick\n"),
  ("a kick on a permit that was denied", "mumblesession.tuck",
   "    _: return {c: c, reason: \"kick\"} deny\n",
   "    _: return {p: p, reason: reason} kick\n", "TK-SC02",
   "    _: return {c: c, reason: \"no kick\"} deny\n"),
  ("a permit for one target used on another", "mumblesession.tuck", Permit,
   Permit.replace("let p =", "var p =") & "      p.target = 1\n", "TK-TR02",
   Permit.replace("let p =", "var p =") & "      let who = p.target\n"),
  ("a voice sent on under another's name", "mumblesession.tuck",
   "      let heard = {v: v, c: c} spokenBy\n",
   "      let heard = {sender: 1, frame: v.frame, sound: v.sound, last: v.last} Voice.Heard\n", "TK-TR02",
   "      let mine = c\n      let heard = {v: v, c: mine} spokenBy\n"),
  # A login belongs to its session (TK-TR03).
  ("one session put in the place of another", "mumbleserver.tuck", Gone,
   "    self.sessions[0] = self.sessions[1]\n" & Gone, "TK-TR03",
   "    self.sessions[0] = self.sessions[0]\n" & Gone),
  ("a session put back under another link", "mumbleserver.tuck", PutBack,
   PutBack.replace("sessions[link]", "sessions[0]"), "TK-TR03",
   "    let same = link\n" & PutBack),
  ("a new session with another's login", "mumbleserver.tuck", Connect,
   "    let old = self.sessions[0]\n    let s = {c: old.c, release: \"\", secret: old.secret, path: old.path} Session\n",
   "TK-TR03",
   "    let old = self.sessions[0]\n    var s = {link: link, random: random} openSession\n" &
   "    s.release = old.release\n"),
  ("a copy of a session added to the list", "mumbleserver.tuck", Connect,
   "    let s = self.sessions[0]\n", "TK-TR03",
   "    let first = {link: link, random: random} openSession\n    let s = first\n"),
  # Which connection, login or permit it is never changes (TK-TR04).
  ("a login that ends up on another connection", "mumbleconn.tuck",
   "return {link: c.link, session: c.session, name: c.name, userId: l.userId",
   "return {link: l.session, session: c.session, name: c.name, userId: l.userId", "TK-TR04",
   "let mine = c.link\n      return {link: mine, session: c.session, name: c.name, userId: l.userId"),
  ("a session number changed on the way", "mumbleconn.tuck",
   "return {link: c.link, session: c.session, name: c.name, userId: c.userId",
   "return {link: c.link, session: c.session + 1, name: c.name, userId: c.userId", "TK-TR04",
   "let same = c\n  return {link: c.link, session: same.session, name: c.name, userId: c.userId"),
  ("a connection told it is another", "mumblesession.tuck", HangUp,
   HangUp & "\n  fn relink({self: Self, to: int}) -> void:\n" &
   "    match self.c:\n      Connected: self.c.link = to\n      _: discard\n",
   "TK-TR04",
   HangUp & "\n  fn linkOf({self: Self}) -> int:\n" &
   "    match self.c:\n      Connected: return self.c.link\n      _: return 0\n"),
  ("a permit granted for someone else", "mumblesession.tuck",
   "return {target: p.target, by: c.session}", "return {target: targetId, by: c.session}",
   "TK-TR04", "let who = p.target\n  return {target: who, by: c.session}"),
  # Voice by UDP: anyone can send a packet, from any address.
  ("a packet read before it is opened", "mumblesession.tuck", Unseal,
   "        let early = d.packet\n" & Unseal, "TK-SC01",
   "        let early = d.bytes.len\n" & Unseal),
  ("a packet called opened by someone other than the cipher", "mumblesecret.tuck", Unopened,
   Unopened & "    if steps > 100:\n      return {packet: d.bytes} Datagram.Opened\n", "TK-TR02",
   Unopened & "    if steps > 100:\n      return Datagram.Foreign\n"),
  ("voice sent to an address nothing was proven of", "mumblesession.tuck", Meet,
   "            self.path = {address: sender} Path.Direct\n", "TK-TR02",
   "            let there = sender\n" & Meet.replace("sender: sender", "sender: there")),
  ("a client met by a packet that is not its own", "mumblesession.tuck", Meet,
   Meet.replace("d: got", "d: d"), "TK-SC02",
   "            let proof = got.packet.len\n" & Meet),
  ("a new message nobody decided on", "mumblemsg.tuck", "type Msg:\n",
   "type Msg:\n  | ServerRestart({by: int})\n", "ServerRestart",
   "# The control channel's messages.\ntype Msg:\n"),
]

proc root(): string = getTempDir() / "tuck-mumble-" & $getCurrentProcessId()

proc stage(a: Attack, text, dir: string) =
  ## The port with one edit, in a folder of its own.
  createDir(dir)
  for f in walkFiles(Port / "*.tuck"):
    var body = readFile(f)
    if extractFilename(f) == a.file:
      doAssert body.count(a.at) == 1, a.name & ": the text to edit is not once in " & a.file
      body = body.replace(a.at, text)
    writeFile(dir / extractFilename(f), body)

proc checked(t: var T, a: Attack, text, dir: string): int =
  if t.phase != pReport: stage(a, text, dir)
  t.needCmd(@["./tuck", "ch", dir / "murmur.tuck", "--stdlib:stdlib-project"])

proc judge(t: var T, a: Attack, bad, good: int) =
  let refused = "refused: " & a.name
  let (badRc, badOut) = t.resultOf(bad)
  if badRc == 0: t.no refused, "it compiles"
  elif a.code notin badOut: t.no refused, "but not by " & a.code & ": " & badOut
  else: t.ok refused
  let accepted = "...and beside it, accepted: " & a.name
  let (goodRc, goodOut) = t.resultOf(good)
  if goodRc == 0: t.ok accepted else: t.no accepted, goodOut

proc routedMessages(manifest: string): HashSet[string] =
  ## The messages `admit` has a row for in every mode and state, by name.
  var seen: CountTable[string]
  for l in manifest.splitLines:
    let w = l.splitWhitespace
    if w.len > 4 and w[0] == "row" and w[1] == "mumblesession.admit": seen.inc w[4]
  for name, n in seen:
    if n == 2 * 4: result.incl name          # two modes, four states

proc judgeManifest(t: var T, same: int) =
  ## What the port allows is what murmur.protocol says, and that is all of it.
  let (rc, outp) = t.resultOf(same)
  if rc == 0: t.ok "murmur.protocol is what the port allows"
  else: t.no "murmur.protocol is what the port allows", outp
  let text = readFile(Manifest)
  let n = routedMessages(text).len
  if n == 27 and "\ndefault " notin text:
    t.ok "all 27 messages are routed, in every state and mode, none by default"
  else: t.no "all 27 messages are routed, in every state and mode, none by default", $n & " are"

proc run*(t: var T) =
  ## Registers two checks per attack: the edit, and its honest neighbour.
  let same = t.needCmd(@["./tuck", "protocol", Port / "murmur.tuck",
                         "--stdlib:stdlib-project",
                         (if t.bless: "--write:" else: "--check:") & Manifest])
  var idx: seq[(int, int)]
  for i, a in Attacks:
    let dir = root() / $i
    idx.add (t.checked(a, a.wrong, dir / "wrong"), t.checked(a, a.right, dir / "right"))
  if t.phase != pReport: return
  for i, a in Attacks: t.judge(a, idx[i][0], idx[i][1])
  t.judgeManifest(same)
  removeDir(root())
