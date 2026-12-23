## Edges that name who may take them (spec 4.4b, ruling S5):
## `Authing -> Authed: finishAuth, resume` (TK-TR02).
##
## Each refusal has an accepted neighbour. Four parts: building a guarded state,
## writing its fields, moving a value into it, and what may be named.

import std/strutils
import ../harness

const Types = """
type User:
  id: int

type Conn:
  | Connected({fd: int})
  | Authing({fd: int})
  | Authed({fd: int, user: User, tags: Seq[int]})
  | Closed
  transitions:
    Connected -> Authing
    Authing -> Authed: finishAuth, resume
    Authed -> Authed: retag
    Connected -> Closed
    Authing -> Closed
    Authed -> Closed

type Box:
  c: Conn
  n: int

fn finishAuth({c: Conn.Authing, ok: bool}) -> Conn.Authed | Conn.Closed:
  if ok:
    let u = {id: 7} User
    return {fd: c.fd, user: u, tags: [1]} Conn.Authed
  return Conn.Closed

fn resume({c: Conn.Authing, id: int}) -> Conn.Authed:
  let u = {id: id} User
  return {fd: c.fd, user: u, tags: [1]} Conn.Authed

fn retag({c0: Conn.Authed, tag: int}) -> Conn.Authed:
  var c = c0
  c.user = {id: tag} User
  return c

"""

proc yes(t: var T, name, code: string) =
  t.src Types & code
  t.okCheck name

proc no(t: var T, name, code: string, says = "TK-TR02\\]") =
  t.src Types & code
  t.badCheck name, says

proc uses(params, body: string): string =
  "fn f({" & params & "}) -> int:\n" & body.strip(leading = false).indent(2) &
    "\n  return 0\n"

const live = "{fd: 1, user: u, tags: [1]} Conn.Authed"

proc building(t: var T) =
  t.yes "the fns an edge names make its state", ""
  t.no "another fn does not, though the move is listed",
    "fn oops({c: Conn.Authing, u: User}) -> Conn.Authed:\n  return " & live & "\n",
    "TK-TR02\\]: Only `finishAuth`, `resume` or `retag` may make a Conn\\.Authed"
  t.no "...nor from nothing", "fn oops({u: User}) -> Conn:\n  return " & live & "\n"
  t.no "...nor by assignment",
    uses("c0: Conn.Authing, u: User", "var c = c0\nc = " & live)
  t.no "...nor in a payload", uses("u: User", "let c = " & live & "\nlet b = {c: c, n: 1} Box")
  t.no "...nor a handler",
    "actor Srv:\n  c: Conn = Conn.Closed\n  on say({u: User}):\n    match self.c:\n" &
    "      Authing: self.c = " & live & "\n      _: discard\n"
  t.no "...nor a member that shares a name with one of them",
    "object Out:\n  n: int\n  fn resume({self: Self, u: User}) -> Conn:\n    return " & live & "\n"
  t.yes "`[unsafe]` is outside the rule", uses("u: User", "let c = " & live & " [unsafe]")
  t.yes "the other states are anyone's",
    "fn begin({c: Conn.Connected}) -> Conn.Authing:\n  return {fd: c.fd} Conn.Authing\n"

proc writing(t: var T) =
  t.no "a guarded state's field is written by its makers only",
    uses("c0: Conn.Authed, u: User", "var c = c0\nc.user = u"),
    "TK-TR02\\].*may write a field of a Conn\\.Authed, and `c` can be one here"
  t.no "...at any depth", uses("c0: Conn.Authed", "var c = c0\nc.user.id = 9")
  t.no "...by a `..` step", uses("c0: Conn.Authed, u: User", "var c = c0\nc ..user {u}")
  t.no "...or one under it", uses("c0: Conn.Authed", "var c = c0\nc.user ..id {9}")
  t.no "...or in an element", uses("c0: Conn.Authed", "var c = c0\nc.tags[0] = 9")
  t.no "...or grown", uses("c0: Conn.Authed", "var c = c0\nc.tags ..push {4}")
  t.no "...in a record", uses("b0: Box, u: User",
    "var b = b0\nmatch b.c:\n  Authed: b.c.user = u\n  _: discard")
  t.no "...when it can be one of several", uses("c0: Conn.Authing | Conn.Authed",
    "var c = c0\nc.fd = 9")
  t.no "...in `defer:`", uses("c0: Conn.Authed, u: User", "var c = c0\ndefer:\n  c.user = u")
  t.yes "another state's is anyone's", uses("c0: Conn.Authing", "var c = c0\nc.fd = 9")
  t.yes "a copied field is anyone's", uses("c0: Conn.Authed", "var u = c0.user\nu.id = 9")

proc moving(t: var T) =
  t.yes "anyone moves by calling one", uses("c0: Conn.Authing",
    "var c = c0\nc = {c: c, ok: true} finishAuth")
  t.yes "...as a step", uses("c0: Conn.Authing", "var c = c0\nc ..finishAuth {ok: true}")
  t.yes "...through a `let`", uses("c0: Conn.Authing",
    "var c = c0\nlet d = {c: c, ok: true} finishAuth\nc = d")
  t.no "one connection's login does not land in another",
    uses("c0: Conn.Authing, o: Conn.Authing",
         "var c = c0\nc = {c: o, ok: true} finishAuth"),
    "TK-TR02\\]: Only `finishAuth` or `resume` may take Conn from Authing to Authed.*" &
    "hand `c` itself to `finishAuth`"
  t.no "...nor through a `let`", uses("c0: Conn.Authing, o: Conn.Authing",
    "var c = c0\nlet d = {c: o, ok: true} finishAuth\nc = d")
  t.no "...nor one logged in already", uses("c0: Conn.Authing, o: Conn.Authed",
    "var c = c0\nc = o")
  t.yes "a value in the same state may take its place",
    uses("c0: Conn.Authed, o: Conn.Authed", "var c = c0\nc = o")
  t.yes "a record's field", uses("b0: Box",
    "var b = b0\nmatch b.c:\n  Authing: b.c = {c: b.c, ok: true} finishAuth\n  _: discard")
  t.no "...from another record", uses("b0: Box, o: Box",
    "var b = b0\nmatch b.c:\n  Authing:\n    match o.c:\n" &
    "      Authing: b.c = {c: o.c, ok: true} finishAuth\n      _: discard\n  _: discard")
  t.yes "an actor's own field",
    "actor Srv:\n  c: Conn = Conn.Closed\n  on say({n: int}):\n    match self.c:\n" &
    "      Authing: self.c = {c: self.c, id: n} resume\n      _: discard\n"
  t.yes "a whole record", uses("b0: Box",
    "var b = b0\nmatch b.c:\n  Authing:\n    let d = {c: b.c, id: 1} resume\n" &
    "    b = {c: d, n: 2} Box\n  _: discard")

  t.no "a `let` from before the place was written is another connection's",
    uses("c0: Conn.Authing, o: Conn.Authing", "var c = c0\n" &
         "let d = {c: c, ok: true} finishAuth\nc = o\nc = d")
  t.no "in `defer:` too", uses("c0: Conn.Authing, o: Conn.Authing",
    "var c = c0\ndefer:\n  c = {c: o, ok: true} finishAuth")
  t.yes "...where its own is taken", uses("c0: Conn.Authing",
    "var c = c0\ndefer:\n  c = {c: c, ok: true} finishAuth")
  t.no "a named fn keeps to the edges that name it",
    "fn wrong({c: Conn.Closed}) -> Conn.Authed:\n  return {c: c, id: 1} resume\n", "TK-SC02"

proc wrappers(t: var T) =
  t.yes "a wrapper passes on what it was given",
    "fn logged({c: Conn.Authing}) -> Conn.Authed | Conn.Closed:\n" &
    "  let d = {c: c, ok: true} finishAuth\n  let n = 1\n  return d\n\n" &
    uses("c0: Conn.Authing", "var c = c0\nc = {c: c} logged")
  t.yes "...that states no result", 
    "fn step({c: Conn}) -> Conn:\n  match c:\n" &
    "    Authing: return {c: c, ok: true} finishAuth\n    _: return c\n\n" &
    uses("c0: Conn", "var c = c0\nc = {c: c} step")
  t.yes "...or keeps it in a `var`",
    "fn step({c0: Conn.Authing}) -> Conn.Authed | Conn.Closed:\n" &
    "  var c = c0\n  c = {c: c, ok: true} finishAuth\n  return c\n"
  t.no "one that gives back another",
    "extern:\n  fn fresh({port: int}) -> Conn.Authed\n\n" &
    "fn swap({c: Conn.Authing}) -> Conn.Authed:\n  return {port: 1} fresh\n"
  t.no "...or hides another in a record",
    "fn swap({c: Conn, b: Box}) -> Conn:\n  match c:\n    Authing: return b.c\n    _: return c\n\n" &
    uses("c0: Conn.Authing, b: Box", "var c = c0\nmatch b.c:\n" &
      "  Authed: c = {c: c, b: b} swap\n  _: discard")

  t.yes "a record goes through a fn that moves it",
    "fn bump({b: Box}) -> Box:\n  match b.c:\n    Authing:\n" &
    "      let d = {c: b.c, ok: true} finishAuth\n      return b with {c: d}\n" &
    "    _: return b\n\n" & uses("b0: Box", "var b = b0\nb ..bump")

proc mixed(t: var T) =
  const Door = "type Door:\n  | Shut\n  | Ajar\n  | Open({by: int})\n  transitions:\n" &
    "    Ajar -> Open\n    Shut -> Open: unlock\n    Open -> Shut\n\n" &
    "fn unlock({d: Door.Shut, by: int}) -> Door.Open:\n  return {by: by} Door.Open\n\n"
  t.src Door & "fn push({d: Door.Ajar}) -> Door.Open:\n  return {by: 1} Door.Open\n"
  t.okCheck "an unnamed edge into the same state is anyone's"
  t.src Door & "fn kick({d: Door.Shut}) -> Door.Open:\n  return {by: 1} Door.Open\n"
  t.badCheck "...and the named one still is not", "TK-TR02\\]: Only `unlock`"
  t.src Door.replace("Ajar -> Open\n", "Ajar -> Open: push\n") &
    "fn push({d: Door.Shut}) -> Door.Open:\n  return {by: 1} Door.Open\n"
  t.badCheck "...nor is it for a fn another edge names", "TK-TR02\\]: Only `unlock` may take"
  t.src Door & "fn redo({d: Door.Open}) -> Door.Open:\n  return {by: 1} Door.Open\n"
  t.badCheck "...nor is making it over", "TK-TR02\\]"
  t.src Door & "fn make({n: int}) -> Door:\n  return {by: 1} Door.Open\n"
  t.badCheck "...nor from nothing", "TK-TR02\\]"

proc modules(t: var T) =
  t.src "import conn\n\n" & uses("c0: Conn.Authing", "var c = c0\nc = {c: c, ok: true} finishAuth")
  t.addFile "conn.tuck", Types
  t.okCheck "another module calls them"
  t.src "import conn\n\n" & uses("u: User", "let c = " & live)
  t.addFile "conn.tuck", Types
  t.badCheck "...and makes none itself", "TK-TR02\\]"
  t.src "import conn\n\nfn retag2({c: Conn.Authing, u: User}) -> Conn.Authed:\n" &
    "  return " & live & "\n"
  t.addFile "conn.tuck", Types.replace("Authed: retag", "Authed: retag, retag2") &
    "\nfn retag2({n: int}) -> int:\n  return n\n"
  t.badCheck "...not even by a fn of the same name", "TK-TR02\\]"

proc naming(t: var T) =
  const Two = "type S:\n  | A\n  | B\n  transitions:\n"
  t.src Two & "    A -> B: go\n"
  t.badCheck "a name must be a fn of the module", "TK-TR02\\].*names `go`, which is no fn"
  t.src Two & "    A -> B: go\n\npending:\n  fn go({s: S.A}) -> S.B\n\n" &
    "fn f({s0: S.A}) -> int:\n  var s = s0\n  s = {s: s} go\n  return 1\n"
  t.okCheck "...a stub will do until it is written"
  t.src Two & "    A -> B: go\n\nextern:\n  fn go({s: S.A}) -> S.B\n"
  t.okCheck "...or an extern"
  t.src Two & "    A -> B: go, go\n\nfn go({s: S.A}) -> S.B:\n  return S.B\n"
  t.badCheck "...named once", "named twice"
  t.src Two & "    A -> B: go\n    A -> B\n\nfn go({s: S.A}) -> S.B:\n  return S.B\n"
  t.badCheck "...on an edge written once", "written twice"
  t.src Two & "    A -> B: go\n\nfn go({s: S.A}) -> S.B:\n  return S.B\n\n" &
    "actor Srv:\n  s: S = S.B\n  on say({n: int}):\n    discard\n"
  t.badCheck "an actor's field does not start in a guarded state", "TK-TR02\\]"
  t.src Two & "    A -> B: next\n    B -> A\n\ndecision next({s: S.A, n: bool}) -> S.B:\n" &
    "  | A _ -> S.B\n  | _ _ -> S.B\n"
  t.okCheck "...a decision table is a fn"

proc run*(t: var T) =
  t.building
  t.writing
  t.moving
  t.wrappers
  t.mixed
  t.modules
  t.naming
  t.src Types & """
fn logged({c: Conn.Authing, ok: bool}) -> Conn.Authed | Conn.Closed:
  let d = {c: c, ok: ok} finishAuth
  return d

fn main() -> int:
  var c = {fd: 30} Conn.Connected
  c = {fd: 30} Conn.Authing
  c ..logged {ok: true}
  match c:
    Authed:
      c = {c0: c, tag: 12} retag
      return c.user.id + c.fd
    _: return 1
"""
  t.hostRuns "a login by named edges, on every backend", 42
  t.finish()
