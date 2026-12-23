## The protocol manifest (state contracts, step 6): `tuck protocol FILE` lists
## what a program's state machines allow, and `--check:PATH` exits 1 when that
## changed.
##
## tests/protocol/login.protocol pins the whole list for one program over two
## modules. Each other case changes that program in one way a review has to see
## (or, moved code, must not be told about) and reads what the check says.
import std/[os, strutils]
import ../harness

const
  Fixture = "tests/protocol"
  Golden = Fixture / "login.protocol"

type Change = tuple
  ## One edit to a file of the fixture and what `--check` has to print: every
  ## line that changed, so a line too many fails as one too few does.
  name, file, before, after: string
  said: seq[string]

const Changes: seq[Change] = @[
  ("a handler widened to any state", "login.tuck",
   "fn hangUp({p: Peer})", "fn hangUp({p: Conn})",
   @["- fn      login.hangUp  ({p: Peer})", "+ fn      login.hangUp  ({p: Conn})"]),
  ("a handler widened by one state", "login.tuck",
   "fn sendText({c: Conn.Authed, text: str}) -> int:\n  return c.link",
   "fn sendText({c: Conn.Authed | Conn.Closed, text: str}) -> int:\n  return 0",
   @["- fn      login.sendText  ({c: Conn.Authed})",
     "+ fn      login.sendText  ({c: Conn.Authed | Conn.Closed})"]),
  ("a new edge, in an imported module", "wire.tuck",
   "    Authed -> Closed\n", "    Authed -> Closed\n    Authed -> Connected\n",
   @["+ edge    wire.Conn  Authed -> Connected"]),
  ("one more fn on a named edge", "wire.tuck",
   "Authed: finishAuth, resume", "Authed: finishAuth, resume, backdoor",
   @["- edge    wire.Conn  Authing -> Authed: finishAuth, resume",
     "+ edge    wire.Conn  Authing -> Authed: backdoor, finishAuth, resume",
     "+ fn      wire.backdoor  ({c: Conn.Authing}) -> Conn.Authed"]),
  ("a pair that falls to the catch-all now", "login.tuck",
   "  | Connected Auth -> Act.Login\n", "",
   @["- row     login.route  Connected Auth -> Act.Login",
     "+ default login.route  Connected Auth -> Act.Drop"]),
  ("another state that can speak", "login.tuck",
   "  | Authed    Text -> Act.Say\n",
   "  | Authed    Text -> Act.Say\n  | Authing   Text -> Act.Say\n",
   @["- default login.route  Authing Text -> Act.Drop",
     "+ row     login.route  Authing Text -> Act.Say"]),
  ("a new message: what every state does with it", "wire.tuck",
   "  | Ping\n", "  | Ping\n  | Kick({who: int})\n",
   @["+ default login.route  Authed Kick -> Act.Drop",
     "+ default login.route  Authing Kick -> Act.Drop",
     "+ default login.route  Closed Kick -> Act.Drop",
     "+ default login.route  Connected Kick -> Act.Drop"]),
  ("a state that carries more", "wire.tuck",
   "  | Closed\n  transitions", "  | Closed({why: int})\n  transitions",
   @["- state   wire.Conn.Closed  {}", "+ state   wire.Conn.Closed  {why: int}"]),
  ("one more [unsafe] state", "login.tuck",
   "fn unrelated({n: int}) -> int:\n",
   "fn unrelated({n: int}) -> int:\n  let c = {link: n, user: \"x\"} Conn.Authed [unsafe]\n",
   @["+ unsafe  login.unrelated  Conn.Authed"]),
  ("a comment and a fn that takes no state", "login.tuck",
   "fn unrelated({n: int}) -> int:\n  return n",
   "# moved down\n\nfn other({m: str}) -> str:\n  return m\n\nfn unrelated({n: int}) -> int:\n  return n + 1",
   @[]),
]

proc edited(c: Change, file, text: string): string =
  ## `text` with the change applied, if it is to this file. A state that carries
  ## data is built with it, and a fn an edge names has to exist.
  result = text
  if c.file == file:
    doAssert text.count(c.before) == 1, c.name & ": the fixture no longer has its text once"
    result = text.replace(c.before, c.after)
  if "Closed({why: int})" in c.after:
    for at in ["return ", "= "]:
      result = result.replace(at & "Conn.Closed\n", at & "{why: 1} Conn.Closed\n")
  if "backdoor" in c.after and file == "wire.tuck":
    result.add "\n  fn backdoor({c: Conn.Authing}) -> Conn.Authed\n"

proc stage(i: int, c: Change): string =
  ## The changed program in a directory of its own; its main file.
  let dir = getTempDir() / "tuck-protocol-" & $getCurrentProcessId() / $i
  createDir(dir)
  for f in ["login.tuck", "wire.tuck"]:
    writeFile(dir / f, c.edited(f, readFile(Fixture / f)))
  dir / "login.tuck"

proc changedLines(output: string): seq[string] =
  ## What the check printed after its heading.
  for l in output.splitLines:
    if l.startsWith("  - ") or l.startsWith("  + "): result.add l[2 .. ^1]

proc judge(t: var T, c: Change, idx: int) =
  let (rc, outp) = t.resultOf(idx)
  let want = if c.said.len > 0: 1 else: 0
  if rc != want:
    t.no c.name, "exited " & $rc & ", wanted " & $want & ": " & outp
  elif outp.changedLines != c.said:
    t.no c.name, "it says:\n" & outp & "\nwanted:\n" & c.said.join("\n")
  else: t.ok c.name

proc run*(t: var T) =
  ## Registers the golden and one check per change.
  let main = Fixture / "login.tuck"
  let same = t.needCmd(@["./tuck", "protocol", main,
                         (if t.bless: "--write:" else: "--check:") & Golden])
  let none = t.needCmd(@["./tuck", "protocol", main, "--check:" & Fixture / "absent"])
  var idx: seq[int]
  for i, c in Changes:
    let file = if t.phase == pReport: getTempDir() / "tuck-protocol-" &
                 $getCurrentProcessId() / $i / "login.tuck"
               else: stage(i, c)
    idx.add t.needCmd(@["./tuck", "protocol", file, "--check:" & Golden])
  if t.phase != pReport: return
  let (rc, outp) = t.resultOf(same)
  if rc == 0: t.ok "the whole list, over two modules"
  else: t.no "the whole list, over two modules", outp
  let (rcNone, outNone) = t.resultOf(none)
  if rcNone != 0 and "no protocol manifest at" in outNone: t.ok "no file to check against"
  else: t.no "no file to check against", outNone
  for i, c in Changes: t.judge(c, idx[i])
  removeDir(getTempDir() / "tuck-protocol-" & $getCurrentProcessId())
