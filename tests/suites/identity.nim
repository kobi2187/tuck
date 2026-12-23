## `identity:` names the fields that say which one a thing is (spec 4.4c; ruled
## 2026-12-23): they are set once and never change for the life of the object.
##
## Each refusal has an accepted neighbour.

import std/strutils
import ../harness

const Types = """
type Conn:
  identity: link, session
  | Open({link: int})
  | Authing({link: int, session: int, name: str})
  | Authed({link: int, session: int, user: str})
  | Closed
  transitions:
    Open -> Authing
    Authing -> Authed
    Authed -> Closed
    Open -> Closed
    Closed -> Open

type Sess:
  c: Conn
  n: int

type Member:
  identity: id
  id: int
  muted: bool

fn accept({c: Conn}) -> Conn:
  match c:
    Authing: return {link: c.link, session: c.session, user: c.name} Conn.Authed
    _: return c

fn swapped({c: Conn}) -> Conn:
  match c:
    Authing: return {link: 7, session: c.session, user: c.name} Conn.Authed
    _: return c

fn begin({c: Conn.Open, session: int}) -> Conn.Authing:
  let l = c.link
  return {link: l, session: session, name: "ann"} Conn.Authing

fn cycle({c: Conn}) -> Conn:
  match c:
    Closed: return {link: 9} Conn.Open
    Authing: return c accept
    Authed: return Conn.Closed
    Open: return Conn.Closed

fn make({link: int, session: int, user: str}) -> Conn:
  return {link: link, session: session, user: user} Conn.Authed

"""
const Changes = "TK-TR04\\]"

proc yes(t: var T, name, code: string) =
  t.src Types & code
  t.okCheck name

proc no(t: var T, name, code: string, says = Changes) =
  t.src Types & code
  t.badCheck name, says

proc uses(params, body: string): string =
  "fn f({" & params & "}) -> int:\n" & body.strip(leading = false).indent(2) &
    "\n  return 0\n"

proc inArm(state, code: string): string =
  ## `code` where `a.c` is in `state`.
  uses("a0: Sess, b: Conn.Authing", "var a = a0\nmatch a.c:\n  " & state & ":\n" &
       code.strip(leading = false).indent(4) & "\n  _: discard")

proc writes(t: var T) =
  t.no "an identity field is not written", inArm("Open", "a.c.link = 99"),
    "TK-TR04\\]: `link` says which Conn this is"
  t.yes "...another field of the same state is",
    inArm("Authing", "a.c.name = \"bo\"")
  t.no "...nor by a chain step", inArm("Open", "a.c ..link {99}")
  t.no "...nor in an element",
    "import seq\n" & uses("all0: Seq[Member]", "var xs = all0\nxs[0].id = 4")
  t.yes "...whose other fields are free",
    "import seq\n" & uses("all0: Seq[Member]", "var xs = all0\nxs[0].muted = true")

proc moves(t: var T) =
  const Name = ", user: \"x\"} Conn.Authed"
  t.yes "a transition carries it over",
    inArm("Authing", "a.c = {link: a.c.link, session: a.c.session" & Name)
  t.no "...and not a new value",
    inArm("Authing", "a.c = {link: 5, session: a.c.session" & Name),
    "TK-TR04\\]: `a\\.c` would become another Conn"
  t.no "...nor another object's",
    inArm("Authing", "a.c = {link: b.link, session: a.c.session" & Name)
  t.no "...nor its own under the other name",
    inArm("Authing", "a.c = {link: a.c.session, session: a.c.link" & Name)
  t.no "...nor one worked out from it",
    inArm("Authing", "a.c = {link: a.c.link + 1, session: a.c.session" & Name)
  t.yes "a `let` of it is still it",
    inArm("Authing", "let l = a.c.link\na.c = {link: l, session: a.c.session" & Name)
  t.no "...unless it is the other's",
    inArm("Authing", "let l = b.link\na.c = {link: l, session: a.c.session" & Name)
  t.no "...or was started over since", inArm("Open",
    "let l = a.c.link\na.c = Conn.Closed\na.c = {link: 9} Conn.Open\n" &
    "a.c = {link: l, session: 1, name: \"x\"} Conn.Authing")
  t.yes "...and is after a step that kept it", inArm("Open",
    "let l = a.c.link\na.c = {link: l, session: 1, name: \"x\"} Conn.Authing\n" &
    "a.c = {link: l, session: a.c.session" & Name)
  t.yes "a field may first appear in a later state",
    inArm("Open", "a.c = {link: a.c.link, session: 3, name: \"x\"} Conn.Authing")
  t.yes "a state without it ends that one, and a new one may start",
    inArm("Closed", "a.c = {link: 9} Conn.Open")
  t.no "the same state again is still the same one",
    inArm("Open", "a.c = {link: 9} Conn.Open")
  t.no "...and so is another object in that state",
    inArm("Authing", "a.c = b")
  t.yes "a new name may be any", inArm("Open", "var d = {link: 9} Conn.Open\nd = Conn.Closed")
  t.yes "`[unsafe]` is for data read back",
    inArm("Open", "a.c = {link: 9} Conn.Open [unsafe]")

proc calls(t: var T) =
  t.yes "a fn that carries it over", uses("a0: Sess", "var a = a0\na.c = {c: a.c} accept")
  t.no "...and one that does not", uses("a0: Sess", "var a = a0\na.c = {c: a.c} swapped")
  t.no "...or is given another's",
    inArm("Authing", "a.c = {c: b} accept")
  t.yes "...whose states are followed one by one",
    uses("a0: Sess", "var a = a0\na.c = {c: a.c} cycle")
  t.yes "...through a `let`", uses("a0: Sess", "var a = a0\nlet d = {c: a.c} accept\na.c = d")
  t.yes "...by a chain", uses("a0: Conn", "var a = a0\na ..accept")
  t.no "...or not", uses("a0: Conn", "var a = a0\na ..swapped")
  t.yes "the field itself may be handed over", inArm("Authing",
    "a.c = {link: a.c.link, session: a.c.session, user: \"x\"} make")
  t.no "...but not another in its place", inArm("Authing",
    "a.c = {link: 5, session: a.c.session, user: \"x\"} make")
  t.yes "a fn that states its result", inArm("Open", "a.c = {c: a.c, session: 4} begin")
  t.no "...is held to it where it is declared",
    "fn bad({c: Conn.Open}) -> Conn.Authing:\n" &
    "  return {link: 4, session: 1, name: \"x\"} Conn.Authing\n"
  t.no "a record that holds one, replaced",
    inArm("Open", "let d = {link: 3} Conn.Open\na = {c: d, n: 1} Sess")
  t.yes "...by one with the same",
    inArm("Open", "let d = a.c\na = {c: d, n: 1} Sess")

proc objects(t: var T) =
  t.src Types & """
object Room:
  c: Conn

  fn go({self: Self}) -> void:
    match self.c:
      Authing: self.c = {link: self.c.link, session: LINK, user: "x"} Conn.Authed
      _: discard
""".replace("LINK", "self.c.session")
  t.okCheck "an object's own field"
  t.src Types & """
object Room:
  c: Conn

  fn go({self: Self}) -> void:
    match self.c:
      Authing: self.c = {link: self.c.link, session: 5, user: "x"} Conn.Authed
      _: discard
"""
  t.badCheck "...refused the same", Changes

proc records(t: var T) =
  t.yes "a field left out at first is set later",
    uses("n: int", "var m = {muted: true} Member\nm.id = n")
  t.no "...once", uses("n: int", "var m = {muted: true} Member\nm.id = n\nm.id = 4"),
    "which Member this is"
  t.no "a plain record's is not written", uses("m0: Member", "var m = m0\nm.id = 4")
  t.yes "...its other fields are", uses("m0: Member", "var m = m0\nm.muted = true")
  t.yes "...a copy is free", uses("m0: Member, k: Member", "var m = m0\nm = k")
  t.yes "...and may be of another one", uses("m0: Member", "let k = m0 with {id: 4}")
  t.no "...which it does not become itself",
    uses("m0: Member", "var m = m0\nm = m with {id: 4}")
  t.yes "...while the rest may change that way",
    uses("m0: Member", "var m = m0\nm = m with {muted: true}")

proc declarations(t: var T) =
  const Bad = "TK-TR05\\]"
  for (name, code) in [
      ("a misspelt name is refused", "type P:\n  identity: idd\n  id: int\n"),
      ("...in a sum type too", "type P:\n  identity: lnk\n  | A({link: int})\n  | B\n"),
      ("a name of two types is refused",
       "type P:\n  identity: link\n  | A({link: int})\n  | B({link: str})\n"),
      ("a name given twice is refused", "type P:\n  identity: id, id\n  id: int\n")]:
    t.src code
    t.badCheck name, Bad
  t.src "type P:\n  identity: id\n  identity: n\n  id: int\n  n: int\n"
  t.badCheck "one line only", "one `identity:` line"
  t.src "object P:\n  identity: id\n  id: int\n"
  t.badCheck "an object has none", "belongs to a `type`"
  t.src "type P:\n  id: int\n  n: int\n  identity: id, n\n"
  t.okCheck "it may stand below the fields"
  t.src "fn identity({x: int}) -> int:\n  return x\n\nfn main() -> int:\n  return {x: 4} identity\n"
  t.runs "`identity` is still a name for a fn", 4

proc modules(t: var T) =
  const Lib = Types & "fn unsaid({c: Conn}) -> Conn:\n  return c\n"
  for (name, code, ok) in [
      ("another module's fn that states its result", "a.c = {c: a.c, session: 4} begin", true),
      ("...given another's", "a.c = {c: {link: 4} Conn.Open, session: 4} begin", false),
      ("another module's type is held to as well", "a.c.link = 4", false)]:
    let body = if "{link: 4}" in code: "let o = {link: 4} Conn.Open\n" &
                 code.replace("{link: 4} Conn.Open", "o") else: code
    t.src "import lib\n\n" & uses("a0: Sess", "var a = a0\nmatch a.c:\n  Open:\n" &
          body.indent(4) & "\n  _: discard")
    t.addFile "lib.tuck", Lib
    if ok: t.okCheck name
    else: t.badCheck name, Changes

proc runs(t: var T) =
  t.src Types & """
fn main() -> int:
  var c = {link: 4} Conn.Open
  c = {c: c, session: 30} begin
  c = {c: c} accept
  match c:
    Authed: return c.link + c.session
    _: return 0
"""
  t.hostRuns "a whole life", 34

proc run*(t: var T) =
  t.writes()
  t.moves()
  t.calls()
  t.objects()
  t.records()
  t.declarations()
  t.modules()
  t.runs()
