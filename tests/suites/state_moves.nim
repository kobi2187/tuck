## Every move is checked, wherever the state lives (TK-TR01, spec 4.4b, ruling
## S2): a variable, a record's field, an actor's or object's own field. And one
## state at a time: `c = {c: c} step` is followed from each state `c` can be
## in, not from all of them to everything `step` can return.
##
## As in state_fields, each refusal has an accepted neighbour one step away.

import std/strutils
import ../harness

const Prelude = """
type Conn:
  | Fresh
  | Login({session: int})
  | Live({session: int, user: int})
  | Closed
  transitions:
    Fresh -> Login
    Login -> Live
    Fresh -> Closed
    Login -> Closed
    Live -> Closed

type Box:
  c: Conn
  n: int

fn step({c: Conn}) -> Conn:
  match c:
    Fresh: return {session: 1} Conn.Login
    Login: return {session: c.session, user: 7} Conn.Live
    _: return c

fn shut({c: Conn}) -> Conn:
  return Conn.Closed

fn jump({c: Conn}) -> Conn:
  match c:
    Fresh: return {session: 0, user: 0} Conn.Live
    rest: return rest

"""

proc yes(t: var T, name, code: string) =
  t.src Prelude & code
  t.okCheck name

proc no(t: var T, name, code: string, says: string) =
  t.src Prelude & code
  t.badCheck name, says

proc inside(code: string, by: int): string =
  if code == "": "" else: code.strip(leading = false).indent(by) & "\n"

proc onVar(body: string): string =
  "fn f({c0: Conn, d: Conn, n: int}) -> int:\n  var c = c0\n" & body.inside(2) &
    "  return 0\n"

proc onBox(body: string): string =
  "fn f({b0: Box, other: Box, n: int}) -> int:\n  var b = b0\n" & body.inside(2) &
    "  return 0\n"

proc onActor(body: string, member = ""): string =
  "actor Srv:\n  c: Conn = Conn.Fresh\n  t: int = 0\n" & member.inside(2) &
    "  on say({n: int}):\n" & body.inside(4)

const live = "{session: 1, user: 2} Conn.Live"

proc fields(t: var T) =
  t.no "an actor cannot skip a state", onActor("self.c = " & live & "\n"),
    "TK-TR01\\]: Conn cannot go Fresh -> Live .*Fix: `match self\\.c` and make " &
    "this move in the Login or Live arm"
  t.yes "...it moves in the arm of the state before", onActor(
    "match self.c:\n  Login: self.c = " & live & "\n  _: discard\n")
  t.no "...nor under the bare spelling", onActor("c = " & live & "\n"), "Fresh -> Live"
  t.no "...nor in another arm", onActor(
    "match self.c:\n  Closed: self.c = " & live & "\n  _: discard\n"),
    "Closed -> Live .*Only Login can go to Live"
  t.yes "a move every state has", onActor("self.c = Conn.Closed\n")
  t.no "a saved connection is not put back", onActor(
    "match self.c:\n  Live:\n    let saved = self.c\n    self.c = Conn.Closed\n" &
    "    self.c = saved\n  _: discard\n"), "Closed -> Live"
  t.no "a record's field", onBox("b.c = " & live & "\n"), "Fresh -> Live"
  t.yes "...in the arm of the state before", onBox(
    "match b.c:\n  Login: b.c = " & live & "\n  _: discard\n")
  t.yes "...and on from the state just given", onBox(
    "match b.c:\n  Fresh:\n    b.c = {session: 1} Conn.Login\n    b.c = " & live &
    "\n  _: discard\n")
  t.no "...not after the record was replaced", onBox(
    "match b.c:\n  Login:\n    b = other\n    b.c = " & live & "\n  _: discard\n"),
    "Fresh -> Live"
  t.no "`..c {v}` is the same move", onBox("b ..c {" & live & "}\n"), "Fresh -> Live|TK-PA13"
  t.no "...with a named value", onBox("let v = " & live & "\nb ..c {v}\n"), "Fresh -> Live"
  t.yes "...and is let through where the move is", onBox(
    "let v = " & live & "\nmatch b.c:\n  Login:\n    b ..c {v}\n    b.n = 1\n  _: discard\n")
  t.no "an object's own field",
    "object Peer:\n  c: Conn\n  fn go():\n    self.c = " & live & "\n", "Fresh -> Live"
  t.yes "a field's first value is no move",
    "fn f() -> int:\n  var b = {n: 1} Box\n  b.c = Conn.Closed\n  return b.n\n"
  t.no "...its second is",
    "fn f() -> int:\n  var b = {n: 1} Box\n  b.c = Conn.Closed\n  b.c = Conn.Fresh\n" &
    "  return b.n\n", "Closed -> Fresh"

proc oneStateAtATime(t: var T) =
  t.yes "a correct step, from any state", onVar("c = {c: c} step\n")
  t.no "a step that skips one state", onVar("c = {c: c} jump\n"), "Fresh -> Live"
  t.yes "...is fine where that state is ruled out", onVar(
    "match c:\n  Fresh: discard\n  _: c = {c: c} jump\n")
  t.no "a step of ANOTHER connection", onVar("c = {c: d} step\n"), "cannot go"
  t.yes "a step in a field", onActor("self.c = {c: self.c} step\n")
  t.yes "...and in a record's", onBox("b.c = {c: b.c} step\n")
  t.no "...given another record's", onBox("b.c = {c: other.c} step\n"), "cannot go"
  t.yes "bound to a name first", onActor("let next = {c: self.c} step\nself.c = next\n")
  t.yes "...and to two", onVar("let a = {c: c} step\nlet b = {c: a} shut\nc = b\n")
  t.no "...which must not skip a state between them", onVar(
    "let a = {c: c} step\nlet b = {c: a} step\nc = b\n"), "Fresh -> Live"
  t.no "...but not once the value moved", onVar(
    "let next = {c: c} step\nc = Conn.Closed\nc = next\n"), "Closed -> "
  t.no "...or moved on one branch", onVar(
    "let next = {c: c} step\nif n > 0:\n  c = Conn.Closed\nc = next\n"), "cannot go"
  t.no "...or went round a loop", onVar(
    "let next = {c: c} step\nfor i in 0 .. 3:\n  c = next\n  c = Conn.Closed\n"),
    "cannot go"
  t.no "a `var` can have changed since", onVar(
    "var next = {c: c} step\nnext = d\nc = next\n"), "cannot go"
  t.yes "as a mutator", onVar("c ..step\nc ..shut\n")
  t.no "...that skips a state", onVar("c ..jump\n"), "Fresh -> Live"
  t.yes "...and through a helper", "fn twice({c: Conn}) -> Conn:\n" &
    "  let a = {c: c} shut\n  return {c: a} step\n\n" & onVar("c = {c: c} twice\n")
  t.yes "a value `if`", onVar("c = if n > 0: Conn.Closed else: c\n")
  t.no "...one branch of which skips", onVar(
    "let v = " & live & "\nc = if n > 0: v else: c\n"), "Fresh -> Live"
  t.no "a callee's own name is not the caller's (A214)",
    "fn same({c: Conn}) -> Conn:\n  return c\n\nfn f({d: Conn}) -> int:\n" &
    "  var c = Conn.Closed\n  c = {c: d} same\n  return 0\n", "Closed -> Fresh"
  t.yes "a fn that calls itself (A215)",
    "fn down({n: int}) -> Conn:\n  if n > 0:\n    return {n: n - 1} down\n" &
    "  return Conn.Closed\n\n" & onVar("c = {n: 3} down\n")
  t.no "...is followed all the way",
    "fn down({n: int}) -> Conn:\n  if n > 0:\n    return {n: n - 1} down\n" &
    "  return Conn.Fresh\n\n" & onVar("c = {n: 3} down\n"), "Login -> Fresh"
  t.yes "two that call each other", "fn a({c: Conn, n: int}) -> Conn:\n" &
    "  if n > 0:\n    return {c: c, n: n - 1} b\n  return c\n\n" &
    "fn b({c: Conn, n: int}) -> Conn:\n  let x = {c: c} shut\n" &
    "  return {c: x, n: n} a\n\n" & onVar("c = {c: c, n: 4} a\n")

const Phases = """
type Phase:
  | Green
  | Amber
  | Red
  transitions:
    Green -> Amber
    Amber -> Red
    Red -> Green

decision next({p: Phase, go: bool}) -> Phase:
  | Green _     -> Phase.Amber
  | Amber _     -> Phase.@AMBER@
  | Red   true  -> Phase.Green
  | Red   false -> Phase.Red

actor Light:
  p: Phase = Phase.Red
  on tick({go: bool}):
    let want = {p: self.p, go: go} next
    self.p = want
"""

proc bodies(t: var T) =
  ## What a followed callee does with a state before it returns it.
  t.src Phases.replace("@AMBER@", "Red")
  t.okCheck "a decision table is followed row by row"
  t.src Phases.replace("@AMBER@", "Green")
  t.badCheck "...and a wrong row is found", "Phase cannot go Amber -> Green"
  t.yes "a local the callee moves", "fn go({c0: Conn}) -> Conn:\n  var c = c0\n" &
    "  match c:\n    Fresh: c = {session: 1} Conn.Login\n    _: discard\n  return c\n\n" &
    onVar("c = {c0: c} go\n")
  t.no "a name bound twice in the callee is not followed",
    "fn go({c0: Conn, n: int}) -> Conn:\n  let c = c0\n  if n > 0:\n    let c = Conn.Closed\n" &
    "    return c\n  return c\n\n" & onVar("c = {c0: c, n: 1} go\n"),
    "cannot go .*What is assigned can be in any state here"
  t.yes "a tail `match` as the value", "fn go({c: Conn}) -> Conn:\n  match c:\n" &
    "    Live: Conn.Closed\n    rest: rest\n\n" & onVar("c = {c: c} go\n")
  t.no "a state left by a `break` in the callee",
    "fn go({n: int}) -> Conn:\n  var c = {session: 1} Conn.Login\n" &
    "  for i in 0 .. n:\n    if i == 2:\n      c = Conn.Closed\n      break\n" &
    "  return c\n\nfn f() -> int:\n  var c = Conn.Closed\n  c = {n: 1} go\n  return 0\n",
    "Closed -> Login"

proc run*(t: var T) =
  ## Registers rule 2 of the state contracts, refusals beside their neighbours.
  t.fields()
  t.oneStateAtATime()
  t.bodies()

  t.src """
type S [sealed]:
  | Off
  | On({n: int})
  transitions:
    Off -> On
    On -> Off

actor A:
  s: S = S.Off
  on flip({k: int}):
    match self.s:
      Off: self.s = {n: k} S.On
      On: self.s = S.Off
"""
  t.okCheck "a sealed state is built by a field's checked move"

  t.src """
type Phase:
  | Green
  | Amber
  | Red
  transitions:
    Green -> Amber
    Amber -> Red
    Red -> Green

decision next({p: Phase, go: bool}) -> Phase:
  | Green _     -> Phase.Amber
  | Amber _     -> Phase.Red
  | Red   true  -> Phase.Green
  | Red   false -> Phase.Red

type Lamp:
  p: Phase
  turns: int

fn at({p: Phase}) -> int:
  match p:
    Green: return 1
    Amber: return 2
    Red: return 3

fn main() -> int:
  var l = {p: Phase.Red, turns: 0} Lamp
  for i in 0 ..< 5:
    l.p = {p: l.p, go: true} next
    l.turns = l.turns + 1
  return l.turns * 10 + ({p: l.p} at)
"""
  t.hostRuns "a state stepped in a field, on every backend", 52
  t.finish()
