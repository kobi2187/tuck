## A state stays with the object it is in (spec 4.4b, TK-TR03; ruled
## 2026-12-22): what is stored where a type with `transitions:` is kept must
## come from that same place, or be newly made.
##
## Every edge of `Conn` is listed, so nothing here is refused for the move
## itself (TK-TR01). Each refusal has an accepted neighbour.

import std/strutils
import ../harness

const Types = """
import seq

type Conn:
  | Open({link: int})
  | Authed({link: int, user: str})
  transitions:
    Open -> Authed
    Authed -> Open

type Sess:
  c: Conn
  id: int

type Plain:
  | On({n: int})
  | Off

type Lamp:
  p: Plain
  id: int

fn login({c: Conn}) -> Conn:
  match c:
    Open: return {link: c.link, user: "ann"} Conn.Authed
    Authed: return c

fn fresh({link: int}) -> Conn:
  return {link: link} Conn.Open

fn userOf({c: Conn}) -> str:
  match c:
    Open: return ""
    Authed: return c.user

"""

proc yes(t: var T, name, code: string) =
  t.src Types & code
  t.okCheck name

proc no(t: var T, name, code: string, says = "TK-TR03\\]") =
  t.src Types & code
  t.badCheck name, says

proc uses(params, body: string): string =
  "fn f({" & params & "}) -> int:\n" & body.strip(leading = false).indent(2) &
    "\n  return 0\n"

const
  Two = "a0: Sess, b: Sess"
  Many = "all0: Seq[Sess]"
  A = "var a = a0\n"
  Xs = "var xs = all0\n"

proc fields(t: var T) =
  t.no "a field does not take another object's state", uses(Two, A & "a.c = b.c"),
    "TK-TR03\\]: This gives the Conn of `b\\.c` to `a\\.c`"
  t.yes "...it takes its own, changed", uses(Two, A & "a.c = {c: a.c} login")
  t.yes "...or a new one", uses(Two, A & "a.c = {link: 5} Conn.Open")
  t.yes "...or one a fn made", uses(Two, A & "a.c = {link: 5} fresh")
  t.no "...nor another's through a fn that hands it back",
    uses(Two, A & "a.c = {c: b.c} login")
  t.no "...nor through a local", uses(Two, A & "let c = b.c\na.c = c")
  t.yes "its own goes back through a local",
    uses(Two, A & "let c = a.c\na.c = {c: c} login")
  t.no "...nor by `..c {v}`", uses(Two, A & "a..c {b.c}")
  t.yes "...whose neighbour gives its own", uses(Two, A & "a..c {a.c}")
  t.yes "the id of another object is only data", uses(Two, A & "a.id = b.id")
  t.yes "...and so is what is in its state",
    uses(Two, A & "let u = {c: b.c} userOf\na.c = {link: b.id, user: u} Conn.Authed")

proc building(t: var T) =
  t.no "a new object does not take another's state",
    "fn f({a: Sess}) -> Sess:\n  let s = {c: a.c, id: 99} Sess\n  return {s: s} g\n\n" &
    "fn g({s: Sess}) -> Sess:\n  return s\n\n" &
    "fn h({all0: Seq[Sess]}) -> Seq[Sess]:\n  var xs = all0\n" &
    "  let n = {a: xs[0]} f\n  xs[1] = n\n  return xs\n"
  t.no "...nor when it goes nowhere",
    uses("a: Sess", "let s = {c: a.c, id: 99} Sess\nlet n = s.id")
  t.yes "...a new one is fine",
    uses("a: Sess", "let c = {link: 1} Conn.Open\nlet s = {c: c, id: 99} Sess\nlet n = s.id")
  t.yes "...and so is the same object, rebuilt and put back",
    uses(Many, Xs & "let o = xs[0]\nlet s = {c: o.c, id: 99} Sess\nxs[0] = s")
  t.no "...but not put back somewhere else",
    uses(Many, Xs & "let o = xs[0]\nlet s = {c: o.c, id: 99} Sess\nxs[1] = s")
  t.no "one new state is not given to two objects",
    uses(Many, Xs & "let c = {link: 1} Conn.Open\nlet s = {c: c, id: 1} Sess\n" &
         "let r = {c: c, id: 2} Sess\nxs[0] = s\nxs[1] = r")
  t.no "the place is named, an element on the way too",
    uses(Many, Xs & "xs[1].c = xs[0].c"), "to `xs\\[1\\]\\.c`"
  t.yes "a new object is changed, then kept",
    uses(Many, Xs & "let c = {link: 1} Conn.Open\nvar s = {c: c, id: 1} Sess\n" &
         "s.c = {c: s.c} login\nxs = {items: xs, value: s} push")
  t.no "...once",
    uses(Many, Xs & "let c = {link: 1} Conn.Open\nvar s = {c: c, id: 1} Sess\n" &
         "s.c = {c: s.c} login\nxs[0] = s\nxs[1] = s")
  t.yes "...one each is fine",
    uses(Many, Xs & "let c = {link: 1} Conn.Open\nlet d = {link: 2} Conn.Open\n" &
         "let s = {c: c, id: 1} Sess\nlet r = {c: d, id: 2} Sess\nxs[0] = s\nxs[1] = r")

proc elements(t: var T) =
  t.no "an element does not take another's place", uses(Many, Xs & "xs[0] = xs[1]")
  t.yes "...it goes back to its own", uses(Many, Xs & "xs[0] = xs[0]")
  t.yes "taken out, changed and put back",
    uses(Many & ", i: int", Xs & "var s = xs[i]\ns.c = {c: s.c} login\nxs[i] = s")
  t.no "...at another index",
    uses(Many & ", i: int, j: int", Xs & "var s = xs[i]\ns.c = {c: s.c} login\nxs[j] = s")
  t.no "...or when the index has moved on",
    uses(Many, Xs & "var i = 0\nlet s = xs[i]\ni = i + 1\nxs[i] = s")
  t.no "a copy of an element is not pushed",
    uses(Many, Xs & "xs = {items: xs, value: xs[0]} push")
  t.yes "...a new one is",
    uses(Many, Xs & "let c = {link: 1} Conn.Open\nlet s = {c: c, id: 1} Sess\n" &
         "xs = {items: xs, value: s} push")
  t.no "...once",
    uses(Many, Xs & "let c = {link: 1} Conn.Open\nlet s = {c: c, id: 1} Sess\n" &
         "xs = {items: xs, value: s} push\nxs = {items: xs, value: s} push")
  t.yes "...or one each time round a loop",
    uses(Many, Xs & "for i in 0 ..< 3:\n  let c = {link: i} Conn.Open\n" &
         "  let s = {c: c, id: i} Sess\n  xs = {items: xs, value: s} push")
  t.yes "each element of a loop is changed where it is",
    uses(Many, Xs & "for i in 0 ..< xs.len:\n  var s = xs[i]\n" &
         "  s.c = {c: s.c} login\n  xs[i] = s")
  t.no "...not put on top of the first",
    uses(Many, Xs & "for i in 0 ..< xs.len:\n  xs[0] = xs[i]")
  t.yes "a list is filtered into itself",
    uses(Many, Xs & "var stay: Seq[Sess] = []\nfor i in 0 ..< xs.len:\n" &
         "  if xs[i].id != 3:\n    stay = {items: stay, value: xs[i]} push\nxs = stay")

const Table = "object Table:\n  one: Sess\n  two: Sess\n  all: Seq[Sess]\n\n"

proc member(params, body: string): string =
  Table & "  fn go({self: Self" & params & "}) -> void:\n" & body.indent(4) & "\n"

proc objects(t: var T) =
  t.no "an object's field is not copied over its other one",
    member("", "self.one = self.two")
  t.yes "...it is changed in place", member("", "self.one.c = {c: self.one.c} login")
  t.no "...nor is a state in it", member("", "self.one.c = self.two.c")
  t.no "a member does not keep a part of what it is given",
    member(", s: Sess", "self.one.c = s.c")
  t.yes "...it may keep a whole one, and the caller is asked",
    member(", s: Sess", "self.one = s")

const Keep = Table & "  fn keepIt({self: Self, s: Sess}) -> void:\n    self.one = s\n\n" &
             "  fn viaIt({self: Self, s: Sess}) -> void:\n    self.keepIt {s: s}\n\n"

proc callers(t: var T) =
  t.no "...of another object's",
    Keep & "  fn go({self: Self}) -> void:\n    self.keepIt {s: self.two}\n"
  t.yes "...of the same place",
    Keep & "  fn go({self: Self}) -> void:\n    self.keepIt {s: self.one}\n"
  t.yes "...of a new one",
    Keep & "  fn go({self: Self}) -> void:\n    let c = {link: 1} Conn.Open\n" &
    "    let s = {c: c, id: 1} Sess\n    self.keepIt {s: s}\n"
  t.no "...and through another member",
    Keep & "  fn go({self: Self}) -> void:\n    self.viaIt {s: self.two}\n"

const Put = Table & "  fn put({self: Self, i: int, s: Sess}) -> void:\n    self.all[i] = s\n\n"

proc go(params, body: string): string =
  "  fn go({self: Self" & params & "}) -> void:\n" & body.indent(4) & "\n"

proc byIndex(t: var T) =
  t.yes "an element handed to a member goes back to its index",
    Put & go(", k: int", "var s = self.all[k]\ns.c = {c: s.c} login\nself.put {i: k, s: s}")
  t.no "...and to no other",
    Put & go(", k: int, j: int", "let s = self.all[k]\nself.put {i: j, s: s}")
  t.yes "a list taken out, changed inside and put back",
    Table & go("", "var xs = self.all\nvar s = xs[0]\ns.c = {c: s.c} login\n" &
               "xs[0] = s\nxs[0] = s\nself.all = xs")
  t.no "a list is not given to another object",
    Table & go(", o: Table", "self.all = o.all")
  t.yes "a list is filtered into itself in an object",
    Table & go("", "var stay: Seq[Sess] = []\nfor i in 0 ..< self.all.len:\n" &
               "  if self.all[i].id != 3:\n    stay = {items: stay, value: self.all[i]} push\n" &
               "self.all = stay")
  t.no "...with no element twice",
    Table & go("", "var ys: Seq[Sess] = []\nfor s in self.all:\n" &
               "  ys = {items: ys, value: s} push\n  ys = {items: ys, value: s} push\nself.all = ys")
  t.no "...with nothing of another's in it",
    Table & go("", "var stay = self.all\nstay = {items: stay, value: self.one} push\nself.all = stay")

proc others(t: var T) =
  t.no "either arm of an `if` counts",
    uses(Two & ", y: bool", A & "a.c = if y: a.c else: b.c")
  t.yes "...when both are its own or new",
    uses(Two & ", y: bool", A & "let n = {link: 1} Conn.Open\na.c = if y: a.c else: n")
  t.no "`with` does not bring another's in", uses(Many & ", b: Sess", Xs & "xs[0] = b with {c: xs[1].c}")
  t.yes "...it changes the rest", uses(Many, Xs & "let o = xs[0]\nxs[0] = o with {id: 4}")
  t.no "swapping two is two copies",
    uses(Many, Xs & "let t = xs[0]\nxs[0] = xs[1]\nxs[1] = t")
  t.no "a list literal does not hold one twice",
    uses("", "let c = {link: 1} Conn.Open\nlet s = {c: c, id: 1} Sess\nlet xs = [s, s]")

proc reading(t: var T) =
  t.yes "looking is free: match, a fn that reads, a local copy",
    uses(Two, "var n = 0\nmatch b.c:\n  Open: n = b.c.link\n  Authed: n = 2\n" &
         "let u = {c: b.c} userOf\nlet s = b\nlet m = s.id")
  t.yes "a type without `transitions:` is copied freely",
    "fn f({a0: Lamp, b: Lamp, all0: Seq[Lamp]}) -> Seq[Lamp]:\n  var a = a0\n" &
    "  var xs = all0\n  a.p = b.p\n  xs[0] = xs[1]\n  xs[1] = a\n  return xs\n"

proc actor(fields, handler: string): string =
  "import scheduler\n\nactor Desk:\n" & fields.indent(2) & "\n" & handler.indent(2) & "\n"

const Desk = "cur: Conn = {link: 0} Conn.Open\nold: Conn = {link: 0} Conn.Open"

proc actors(t: var T) =
  const Take = "on Take({c: Conn}):\n  cur = c"
  t.no "an actor's field is not copied over its other one",
    actor(Desk, "on Tick({n: int}):\n  old = cur")
  t.yes "...it is changed in place",
    actor(Desk, "on Tick({n: int}):\n  cur = {c: cur} login")
  t.yes "what comes with a message is kept", actor(Desk, Take)
  t.no "...once", actor(Desk, Take & "\n  old = c")
  t.no "a state that is kept is not sent",
    actor(Desk, Take) & Table & go("", "Desk send Take {c: self.one.c}")
  t.yes "...a new one is",
    actor(Desk, Take) & uses("", "let c = {link: 1} Conn.Open\nDesk send Take {c: c}")

proc modules(t: var T) =
  const Lib = "import seq\n" & Types.replace("import seq\n", "") &
    "fn swapIn({all0: Seq[Sess], s: Sess}) -> Seq[Sess]:\n" &
    "  var xs = all0\n  xs[0] = s\n  return xs\n"
  for (name, at, ok) in [("a helper in another module is followed", "1", false),
                         ("...and what it gives back to its own place is fine", "0", true)]:
    t.src "import lib\n\nfn f({all0: Seq[Sess]}) -> Seq[Sess]:\n  var xs = all0\n" &
          "  xs = {all0: xs, s: xs[" & at & "]} swapIn\n  return xs\n"
    t.addFile "lib.tuck", Lib
    if ok: t.okCheck name
    else: t.badCheck name, "TK-TR03\\]"

proc run*(t: var T) =
  t.fields()
  t.building()
  t.elements()
  t.objects()
  t.callers()
  t.byIndex()
  t.others()
  t.reading()
  t.actors()
  t.modules()
