## States in signatures (spec 4.4b, rulings S3 and S4): `c: Conn.Authed` takes
## only that state, `-> Conn.Authed | Conn.Closed` gives one of the two.
##
## As in state_fields, each refusal has an accepted neighbour one step away.
## Four parts: what a caller must show (TK-SC02), what a body must return
## (TK-SC03) and by which moves (TK-TR01), what a caller may count on after, and
## where states cannot be written (TK-SC04).

import std/strutils
import ../harness

const Types = """
type User:
  id: int

type Conn:
  | Connected({fd: int})
  | Authing({fd: int, session: int})
  | Authed({fd: int, user: User})
  | Closed
  transitions:
    Connected -> Authing
    Authing -> Authed
    Connected -> Closed
    Authing -> Closed
    Authed -> Closed

fn beginAuth({c: Conn.Connected, name: str}) -> Conn.Authing | Conn.Closed:
  if name == "":
    return Conn.Closed
  return {fd: c.fd, session: 5} Conn.Authing

fn finishAuth({c: Conn.Authing, ok: bool}) -> Conn.Authed | Conn.Closed:
  if ok:
    let u = {id: c.session} User
    return {fd: c.fd, user: u} Conn.Authed
  return Conn.Closed

fn sendText({c: Conn.Authed, text: str}) -> int:
  return c.user.id + c.fd

fn hangUp({c: Conn}) -> Conn.Closed:
  match c:
    Closed: return c
    _: return Conn.Closed

fn whoIs({c: Conn.Authed}) -> int:
  return c.user.id

"""

proc yes(t: var T, name, code: string) =
  t.src Types & code
  t.okCheck name

proc no(t: var T, name, code: string, says: string) =
  t.src Types & code
  t.badCheck name, says

proc uses(params, body: string): string =
  ## `body` in a fn that owes an int. Nothing may follow a `return` (TK-ST03),
  ## so the closing one is only there when `body` does not end in its own.
  let text = body.strip(leading = false)
  let ends = text.splitLines[^1].startsWith("return ")
  "fn f({" & params & "}) -> int:\n" & text.indent(2) &
    (if ends: "\n" else: "\n  return 0\n")

proc callers(t: var T) =
  t.no "a param refuses a value that can be in another state",
    uses("c: Conn", "return {c: c, text: \"hi\"} sendText"),
    "TK-SC02\\]: `sendText` takes `c` only as Conn\\.Authed, and here `c` can " &
    "also be Connected, Authing or Closed.*Fix: `match c` and call it in the Authed arm"
  t.yes "...the arm of the state accepts it", uses("c: Conn",
    "match c:\n  Authed: return {c: c, text: \"hi\"} sendText\n  _: return 1")
  t.no "...the arm of another does not", uses("c: Conn",
    "match c:\n  Authing: return {c: c, text: \"hi\"} sendText\n  _: return 1"),
    "TK-SC02\\].*here `c` is Authing"
  t.yes "a param in the same state passes on",
    uses("c: Conn.Authed", "return {c: c, text: \"hi\"} sendText")
  t.no "one that takes more does not",
    uses("c: Conn.Authed | Conn.Closed", "return {c: c, text: \"hi\"} sendText"),
    "TK-SC02\\].*can also be Closed"
  t.yes "a stated value goes where any is taken",
    uses("c: Conn.Authed", "let d = c.hangUp\nreturn 1")

  # every way to write the call
  t.no "the postfix form", uses("c: Conn", "return c.whoIs"), "TK-SC02\\]: `whoIs`"
  t.yes "...in its state", uses("c: Conn.Authed", "return c.whoIs")
  t.no "the bare form", uses("c: Conn", "return c whoIs"), "TK-SC02\\]: `whoIs`"
  t.yes "...in its state", uses("c: Conn.Authed", "return c whoIs")
  t.no "the method form", uses("c: Conn", "return c.sendText {text: \"a\"}"),
    "TK-SC02\\]: `sendText`"
  t.yes "...in its state", uses("c: Conn.Authed", "return c.sendText {text: \"a\"}")
  t.no "a record taken apart into the params",
    "type Ask:\n  c: Conn\n  text: str\n\n" & uses("a: Ask", "return a sendText"),
    "TK-SC02\\]: `sendText`"
  t.no "a field", "type Box:\n  c: Conn\n\n" &
    uses("b: Box", "return {c: b.c, text: \"a\"} sendText"), "TK-SC02\\].*`b\\.c`"
  t.yes "...in the arm of its state", "type Box:\n  c: Conn\n\n" &
    uses("b: Box", "match b.c:\n  Authed: return {c: b.c, text: \"a\"} sendText\n" &
         "  _: return 1")
  t.no "an actor's own field",
    "actor Srv:\n  c: Conn = Conn.Closed\n  t: int = 0\n  on say({n: int}):\n" &
    "    self.t = {c: self.c, text: \"a\"} sendText\n", "TK-SC02\\].*`self\\.c`"
  t.no "a value built in place",
    uses("n: int", "let c = {fd: n} Conn.Connected\nreturn c.whoIs"),
    "TK-SC02\\].*`c` is Connected.*has to become Authed first"

proc steps(t: var T) =
  t.no "a `..` step asks for its state too",
    uses("c0: Conn", "var c = c0\nc ..beginAuth {name: \"a\"}"), "TK-SC02\\]: `beginAuth`"
  t.yes "...and is taken in it",
    uses("fd: int", "var c = {fd: fd} Conn.Connected\nc ..beginAuth {name: \"a\"}")
  t.no "...and the next step sees what the last one gave",
    uses("fd: int", "var c = {fd: fd} Conn.Connected\nc ..beginAuth {name: \"a\"} " &
         "..finishAuth {ok: true}"), "TK-SC02\\]: `finishAuth`.*can also be Closed"

proc defers(t: var T) =
  let body = "var c = c0\ndefer:\n  let k = {c: c, text: \"a\"} sendText\n"
  t.no "a call in `defer:` asks where it runs",
    uses("c0: Conn.Authed", body & "c = c.hangUp"), "TK-SC02\\]: `sendText`.*is Closed"
  t.yes "...and is taken where the state still holds", uses("c0: Conn.Authed", body)

proc bodies(t: var T) =
  t.no "a return outside the stated states",
    "fn bad({c: Conn.Connected, name: str}) -> Conn.Authing:\n" &
    "  if name == \"\":\n    return Conn.Closed\n" &
    "  return {fd: c.fd, session: 1} Conn.Authing\n",
    "TK-SC03\\]: `bad` returns Conn\\.Authing, and here it can return Conn\\.Closed"
  t.yes "...is accepted once it is named",
    "fn good({c: Conn.Connected, name: str}) -> Conn.Authing | Conn.Closed:\n" &
    "  if name == \"\":\n    return Conn.Closed\n" &
    "  return {fd: c.fd, session: 1} Conn.Authing\n"
  t.no "the last value of a body is a return",
    "fn bad({c: Conn.Connected}) -> Conn.Authing:\n  Conn.Closed\n", "TK-SC03\\]"
  t.no "a return of a param that can be more",
    "fn bad({c: Conn}) -> Conn.Closed:\n  return c\n", "TK-SC03\\].*can return Conn"
  t.no "a return of another fn's result",
    "fn bad({c: Conn.Connected}) -> Conn.Authing:\n  return {c: c, name: \"a\"} beginAuth\n",
    "TK-SC03\\].*Conn\\.Closed"
  t.yes "...whose states are the same",
    "fn good({c: Conn.Connected}) -> Conn.Authing | Conn.Closed:\n" &
    "  return {c: c, name: \"a\"} beginAuth\n"
  t.no "a return is a move, and this edge is not in the table",
    "fn jump({c: Conn.Connected, u: User}) -> Conn.Authed:\n" &
    "  return {fd: c.fd, user: u} Conn.Authed\n",
    "TK-TR01\\]: Conn cannot go Connected -> Authed: `jump` takes `c` in Connected"
  t.no "...from any state the param takes",
    "fn jump({c: Conn.Connected | Conn.Authing, u: User}) -> Conn.Authed:\n" &
    "  return {fd: c.fd, user: u} Conn.Authed\n", "TK-TR01\\].*Connected -> Authed"
  t.no "...or from a param of any state",
    "fn jump({c: Conn, u: User}) -> Conn.Authed:\n" &
    "  return {fd: 1, user: u} Conn.Authed\n", "TK-TR01\\].*Connected -> Authed"
  t.yes "...each state is followed on its own",
    "fn onward({c: Conn.Connected | Conn.Authing, u: User}) -> Conn.Authing | Conn.Authed:\n" &
    "  match c:\n    Connected: return {fd: c.fd, session: 1} Conn.Authing\n" &
    "    _: return {fd: c.fd, user: u} Conn.Authed\n"
  t.yes "with no param of the type there is no move",
    "fn make({u: User}) -> Conn.Authed:\n  return {fd: 1, user: u} Conn.Authed\n"
  t.no "...but the states are held to",
    "fn make({u: User}) -> Conn.Authed:\n  return Conn.Closed\n", "TK-SC03\\]"
  t.yes "a param's field is there from the first line",
    "fn who({c: Conn.Connected | Conn.Authing}) -> int:\n  return c.fd\n"
  t.no "...and one of the other states is not",
    "fn who({c: Conn.Connected | Conn.Authing}) -> int:\n  return c.session\n", "TK-SC01\\]"

const Sealed = """
type Door [sealed]:
  | Shut
  | Open({by: int})
  | Broken
  transitions:
    Shut -> Open
    Open -> Shut
    Open -> Broken

"""

proc sealed(t: var T) =
  t.src Sealed & "fn open({d: Door.Shut, by: int}) -> Door.Open:\n  return {by: by} Door.Open\n"
  t.okCheck "a sealed state is returned by a checked move"
  t.src Sealed & "fn open({d: Door.Shut, by: int}) -> Door:\n  return {by: by} Door.Open\n"
  t.badCheck "...and not where the signature states nothing", "Sealed Error"
  t.src Sealed & "fn open({by: int}) -> Door.Open:\n  return {by: by} Door.Open\n"
  t.badCheck "...nor with no param it moves from", "Sealed Error"
  t.src Sealed & "fn smash({d: Door.Shut}) -> Door.Broken:\n  return Door.Broken\n"
  t.badCheck "...nor by an edge that is not there", "TK-TR01\\].*Shut -> Broken"
  t.src Sealed & "fn open({d: Door.Shut, by: int}) -> Door.Open:\n" &
    "  let x = {by: 9} Door.Open\n  return {by: by} Door.Open\n"
  t.badCheck "...nor anywhere else in that body", "Sealed Error"

proc results(t: var T) =
  t.yes "a caller counts on the stated result", uses("c: Conn.Authing",
    "let d = {c: c, ok: true} finishAuth\n" &
    "match d:\n  Authed: return d.whoIs\n  _: return 1")
  t.no "...and on no more", uses("c: Conn.Authing",
    "let d = {c: c, ok: true} finishAuth\nreturn d.whoIs"), "TK-SC02\\].*can also be Closed"
  t.yes "a move by a stated fn is checked by its result",
    uses("n: int", "var c = {fd: n} Conn.Connected\nc = {c: c, name: \"a\"} beginAuth")
  t.yes "an extern's result is what it states",
    "extern:\n  fn accept({port: int}) -> Conn.Connected\n\n" &
    uses("n: int", "let c = {port: n} accept\nlet d = {c: c, name: \"a\"} beginAuth")

proc modules(t: var T) =
  for (form, call) in [("the bare name", "sendText"), ("the qualified name", "conn::sendText")]:
    t.src "import conn\n\n" & uses("c: Conn", "return {c: c, text: \"a\"} " & call)
    t.addFile "conn.tuck", Types
    t.badCheck "another module's fn refuses by " & form,
      "TK-SC02\\]: `sendText` takes `c` only as Conn\\.Authed"
    t.src "import conn\n\n" & uses("c: Conn",
      "match c:\n  Authed: return {c: c, text: \"a\"} " & call & "\n  _: return 1")
    t.addFile "conn.tuck", Types
    t.okCheck "...and takes it in the state, by " & form
  t.src "import conn\n\n" & uses("c: Conn.Connected",
    "let d = {c: c, name: \"a\"} beginAuth\n" &
    "match d:\n  Authing: return {c: d, ok: true} idle\n  _: return 1") &
    "\nfn idle({c: Conn.Authing, ok: bool}) -> int:\n  return c.session\n"
  t.addFile "conn.tuck", Types
  t.okCheck "another module's result is followed by its signature"
  t.src "import conn\n\n" & uses("c: Conn.Connected",
    "let d = {c: c, name: \"a\"} beginAuth\nreturn {c: d, ok: true} idle") &
    "\nfn idle({c: Conn.Authing, ok: bool}) -> int:\n  return c.session\n"
  t.addFile "conn.tuck", Types
  t.badCheck "...and no further", "TK-SC02\\]: `idle`.*can also be Closed"

proc tables(t: var T) =
  const Phase = "type Phase:\n  | Green\n  | Amber\n  | Red\n  transitions:\n" &
    "    Green -> Amber\n    Amber -> Red\n    Red -> Green\n\n"
  t.src Phase & "decision next({p: Phase, go: bool}) -> Phase.Amber | Phase.Red:\n" &
    "  | Green _ -> Phase.Amber\n  | Amber _ -> Phase.Red\n  | Red _ -> Phase.Red\n"
  t.okCheck "a table's rows are its returns"
  t.src Phase & "decision next({p: Phase, go: bool}) -> Phase.Amber | Phase.Red:\n" &
    "  | Green _ -> Phase.Amber\n  | Amber _ -> Phase.Red\n  | Red _ -> Phase.Green\n"
  t.badCheck "...each in a stated state", "TK-SC03\\].*Phase\\.Green"
  t.src Phase & "decision next({p: Phase, go: bool}) -> Phase.Amber | Phase.Red:\n" &
    "  | Green _ -> Phase.Red\n  | Amber _ -> Phase.Red\n  | Red _ -> Phase.Red\n"
  t.badCheck "...by an edge of the table", "TK-TR01\\].*Green -> Red"

proc places(t: var T) =
  t.no "a state that is not one", "fn f({c: Conn.Authned}) -> int:\n  return 1\n",
    "TK-SC04\\]: Conn has no state `Authned`"
  t.src "type Sz:\n  | Big\n  | Small\n\nfn f({s: Sz.Big}) -> int:\n  return 1\n"
  t.badCheck "a type with no transitions", "TK-SC04\\].*transitions:"
  t.src "type P:\n  x: int\n\nfn f({p: P.x}) -> int:\n  return 1\n"
  t.badCheck "a type that is no sum", "TK-SC04\\].*no sum type"
  t.no "states of two types", "type D:\n  | A\n  | B\n  transitions:\n    A -> B\n\n" &
    "fn f({c: Conn.Closed | D.A}) -> int:\n  return 1\n", "one of Conn's"
  t.no "a state written twice",
    "fn f({c: Conn.Closed | Conn.Closed}) -> int:\n  return 1\n", "written twice"
  t.no "a second state without its type",
    "fn f({c: Conn.Closed | Authed}) -> int:\n  return 1\n", "one of Conn's|names its type"
  t.no "inside an optional", "fn f({c: ?Conn.Authed}) -> int:\n  return 1\n",
    "whole param or result"
  t.no "...or a variable", uses("c: Conn", "var d: Conn.Authed = c"), "whole param or result"
  t.no "...or a field", "type Box:\n  c: Conn.Authed\n", "whole param or result"
  t.no "a fn used as a value hides what it asks for",
    "fnsig Ask = {c: Conn} -> int\n\n" &
    "fn each({g: Ask, c: Conn}) -> int:\n  return {c: c} g\n\n" &
    uses("c: Conn", "return {g: :whoIs, c: c} each"), "TK-SC04\\]: `whoIs`"
  t.yes "...and one that takes any does not",
    "fnsig Ask = {c: Conn} -> int\n\n" &
    "fn count({c: Conn}) -> int:\n  return 1\n\n" &
    "fn each({g: Ask, c: Conn}) -> int:\n  return {c: c} g\n\n" &
    uses("c: Conn", "return {g: :count, c: c} each")
  t.no "a handler",
    "actor Srv:\n  t: int = 0\n  on take({c: Conn.Authed}):\n    self.t = 1\n",
    "TK-SC04\\].*handler"
  t.no "a task's result", "task go({c: Conn}) -> Conn.Closed:\n  return Conn.Closed\n",
    "TK-SC04\\].*task"
  t.no "a fnsig", "fnsig Sender = {c: Conn.Authed} -> int\n", "whole param or result"
  t.no "an interface member",
    "interface Sink:\n  fn send({self: Self, c: Conn.Authed}) -> int\n",
    "TK-SC04\\].*interface member"

proc run*(t: var T) =
  t.callers
  t.steps
  t.defers
  t.bodies
  t.sealed
  t.results
  t.modules
  t.tables
  t.places
  t.src Types & """
fn talk({c0: Conn.Connected, name: str, ok: bool}) -> int:
  let c = {c: c0, name: name} beginAuth
  match c:
    Authing:
      let d = {c: c, ok: ok} finishAuth
      match d:
        Authed: return {c: d, text: "hi"} sendText
        _: return 1
    _: return 2

fn main() -> int:
  let c = {fd: 30} Conn.Connected
  let a = {c0: c, name: "ann", ok: true} talk
  let b = {c0: c, name: "ann", ok: false} talk
  let d = {c0: c, name: "", ok: true} talk
  return a + b + d + 4
"""
  t.hostRuns "a login by states, on every backend", 42
  t.finish()
