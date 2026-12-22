## No state, no data (TK-SC01, spec 4.4b): a field of a sum type with
## `transitions:` may be used only where every state the value can be in has it.
##
## Each refusal has a program beside it that is one step away and accepted, so a
## check that refuses everything, or nothing, fails here. What the value can be
## is tracked for names AND for field paths (`self.c`, `b.c`): the second half
## of the refusals are the ways a path's state is lost.

import std/strutils
import ../harness

const Prelude = """
type User:
  id: int

type Conn:
  | Connected({link: int})
  | Authing({link: int, session: int})
  | Authed({link: int, session: int, user: User})
  | Closed
  transitions:
    Connected -> Authing
    Authing -> Authed
    Connected -> Closed
    Authing -> Closed
    Authed -> Closed

type Box:
  c: Conn
  n: int

fn authed() -> Conn:
  let u = {id: 7} User
  return {link: 1, session: 2, user: u} Conn.Authed

"""

proc yes(t: var T, name, code: string) =
  t.src Prelude & code
  t.okCheck name

proc no(t: var T, name, code: string, says = "TK-SC01") =
  t.src Prelude & code
  t.badCheck name, says

proc inside(code: string, by: int): string =
  ## `code` indented, its last newline left alone (`indent` would pad the
  ## empty line after it, and so the line that follows).
  if code == "": "" else: code.strip(leading = false).indent(by) & "\n"

proc onConn(body: string): string =
  ## A fn taking a connection in any state.
  "fn f({c: Conn}) -> int:\n" & body.inside(2)

proc onBox(body: string): string =
  ## A fn holding a changeable record with a connection in it.
  "fn f({b0: Box, other: Box, n: int}) -> int:\n  var b = b0\n" & body.inside(2)

proc onActor(body: string, member = ""): string =
  "actor Srv:\n  c: Conn = Conn.Closed\n  t: int = 0\n" &
    member.inside(2) & "  on say({n: int}):\n" & body.inside(4)

proc theRule(t: var T) =
  t.no "a parameter can be in any state", onConn("return c.user.id\n"),
    "TK-SC01\\]: `c\\.user` exists only in Conn\\.Authed, and here `c` can also " &
    "be Connected, Authing or Closed\\. Fix: `match c` and use `user` in the Authed arm"
  t.yes "the arm of the state that has it", onConn(
    "match c:\n  Authed: return c.user.id\n  _: return 0\n")
  t.no "a state known to lack it", "fn f() -> int:\n  let c = Conn.Closed\n  return c.link\n",
    "`c` is Conn\\.Closed"
  t.yes "a state known to have it",
    "fn f() -> int:\n  let c = {link: 1} Conn.Connected\n  return c.link\n"
  t.no "a `_` arm that still holds a state without it", onConn(
    "match c:\n  Closed: return 0\n  _: return c.session\n"), "can also be Connected"
  t.yes "a `_` arm left with states that all have it", onConn(
    "match c:\n  Closed: return 0\n  _: return c.link\n")
  t.yes "so does an arm that binds the rest", onConn(
    "match c:\n  Closed: return 0\n  rest: return rest.link\n")
  t.yes "after a match whose other arms left", onConn(
    "match c:\n  Authed: discard\n  _: return 0\nreturn c.user.id\n")
  t.no "after the value moved on", onBox(
    "var c = b.c\nmatch c:\n  Authed:\n    c = Conn.Closed\n    return c.user.id\n  _: return 0\n")
  t.no "writing a field is using it", onBox(
    "var c = b.c\nc.user = {id: 1} User\nreturn 0\n")
  const either = "fn either({n: int}) -> Conn:\n  if n > 0: return authed\n" &
    "  return Conn.Closed\n\n"
  t.no "a call's result", either & "fn f() -> int:\n  return ({n: 1} either).user.id\n",
    "bind the value to a name first"
  t.no "a call's result, matched and called again",
    either & "fn f() -> int:\n  match ({n: 1} either):\n" &
    "    Authed: return ({n: 1} either).user.id\n    _: return 0\n"
  t.yes "a call that only ever gives that state", "fn f() -> int:\n  return authed.user.id\n"
  t.no "an element", "fn f({cs: Seq[Conn]}) -> int:\n  return cs[0].user.id\n"
  t.no "a loop's element",
    "fn f({cs: Seq[Conn]}) -> int:\n  for c in cs:\n    return c.user.id\n  return 0\n"
  t.yes "a loop's element, matched",
    "fn f({cs: Seq[Conn]}) -> int:\n  for c in cs:\n    match c:\n" &
    "      Authed: return c.user.id\n      _: discard\n  return 0\n"
  t.yes "a fn of the field position is a call, not a field",
    "fn size({c: Conn}) -> int:\n  return 3\n\n" & onConn("return c.size\n")
  t.yes "an optional's value, matched",
    "fn g({n: int}) -> Conn?:\n  if n > 0: return authed\n  return none\n\n" &
    "fn f() -> int:\n  let r = {n: 1} g\n  if not r.ok:\n    return 0\n" &
    "  match r.value:\n    Authed: return r.value.user.id\n    _: return 1\n"
  t.src "type D:\n  | A({x: int})\n  | B({x: str})\n  transitions:\n    A -> B\n\n" &
        "fn f({d: D}) -> int:\n  let y = d.x\n  return 1\n"
  t.badCheck "a field at two types", "`d\\.x` is int in D\\.A and str in D\\.B"
  t.src "type Sh:\n  | Ci({r: int})\n  | Re({w: int})\n\nfn f({s: Sh}) -> int:\n  return s.r\n"
  t.okCheck "a sum without `transitions:` is not covered (ruling S1)"

proc paths(t: var T) =
  t.no "a record's field can be in any state", onBox("return b.c.user.id\n")
  t.yes "a record's field, matched", onBox(
    "match b.c:\n  Authed: return b.c.user.id\n  _: return 0\n")
  t.yes "a copy keeps what is known", onBox(
    "match b.c:\n  Authed:\n    let k = b.c\n    return k.user.id\n  _: return 0\n")
  t.no "the field given another state", onBox(
    "match b.c:\n  Authed:\n    b.c = Conn.Closed\n    return b.c.user.id\n  _: return 0\n")
  t.no "the whole record replaced", onBox(
    "match other.c:\n  Closed:\n    match b.c:\n      Authed:\n        b = other\n" &
    "        return b.c.user.id\n      _: return 0\n  _: return 0\n"), "Closed"
  t.no "one branch moved it", onBox(
    "match b.c:\n  Authed: discard\n  _: return 0\nif n > 0:\n  b.c = Conn.Closed\n" &
    "return b.c.user.id\n"), "can also be Closed"
  t.no "one branch replaced the record", onBox(
    "match b.c:\n  Authed: discard\n  _: return 0\nmatch other.c:\n" &
    "  Closed: b = other\n  _: discard\nreturn b.c.user.id\n"), "can also be Closed"
  t.no "an inner record of the same name", onBox(
    "if n > 0:\n  let k = authed\n  let b = {c: k, n: 1} Box\n  match b.c:\n" &
    "    Authed: discard\n    _: return 1\nreturn b.c.user.id\n")
  t.no "an actor's field at the start of a handler", onActor("t = c.user.id\n")
  t.no "...spelled through self", onActor("t = self.c.user.id\n")
  t.yes "...matched, under either spelling", onActor(
    "match self.c:\n  Authed: t = self.c.user.id + c.user.id\n  _: discard\n")
  t.no "...written under the other spelling", onActor(
    "match c:\n  Authed:\n    self.c = Conn.Closed\n    t = c.user.id\n  _: discard\n")
  t.no "...after a member of the actor ran", onActor(
    "match c:\n  Authed:\n    drop\n    t = c.user.id\n  _: discard\n",
    "fn drop():\n  self.c = Conn.Closed\n")
  const peer = "object Peer:\n  c: Conn\n  t: int\n  fn drop():\n    self.c = Conn.Closed\n"
  t.no "an object's field after its member ran", peer &
    "  fn go():\n    match c:\n      Authed:\n        self.drop\n        t = c.user.id\n" &
    "      _: discard\n"
  t.no "...from outside the object", peer &
    "\nfn f({p0: Peer}) -> int:\n  var p = p0\n  match p.c:\n    Authed:\n      p.drop\n" &
    "      return p.c.user.id\n    _: return 0\n"

proc loopsAndDefers(t: var T) =
  const start = "fn f() -> int:\n  var c = {link: 1} Conn.Connected\n  var t = 0\n"
  t.no "a loop's condition is read again after the body", start &
    "  for c.link > 0:\n    t += 1\n    c = Conn.Closed\n  return t\n"
  t.no "a state left with a `break`", start &
    "  for i in 0 .. 3:\n    if i == 1:\n      c = Conn.Closed\n      break\n  return c.link\n",
    "can also be Closed"
  t.no "a state carried round by a `continue`", start &
    "  for i in 0 .. 3:\n    t += c.link\n    if i == 1:\n      c = Conn.Closed\n" &
    "      continue\n    t += 1\n  return t\n", "can also be Closed"
  t.yes "a loop that moves nothing", start &
    "  for i in 0 .. 3:\n    if i == 1: break\n    t += c.link\n  return c.link\n"
  const deferred = "fn show({n: int}):\n  discard n\n\nfn f():\n" &
    "  var c = {link: 1} Conn.Connected\n  defer:\n    {n: c.link} show\n"
  t.no "a `defer:` reads the state it runs in", deferred & "  c = Conn.Closed\n"
  t.yes "a `defer:` that runs in a state with the field", deferred & "  c.link = 4\n"

proc run*(t: var T) =
  ## Registers rule 1 of the state contracts, refusals beside their neighbours.
  t.theRule()
  t.paths()
  t.loopsAndDefers()

  t.src Prelude & """
fn f({c: Conn}) -> int:
  match c:
    Authed:
      return c.user.id
    _:
      return c.link
"""
  t.addFile "conns.tuck", ""
  t.badCheck "every arm is held to it", "`c\\.link` exists only in"

  t.src """
import conns

fn main() -> int:
  let c = {n: 4} opened
  return c.fd
"""
  t.addFile "conns.tuck", """
type Sess:
  | Open({fd: int})
  | Shut
  transitions:
    Open -> Shut

fn opened({n: int}) -> Sess:
  return {fd: n} Sess.Open
"""
  t.badCheck "a type from another module", "`c\\.fd` exists only in Sess\\.Open"
  t.finish()
