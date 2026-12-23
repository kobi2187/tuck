## Moving a whole object: `takeOut`, `swap` and `@` (spec 4.4d, TK-TR06; ruled
## 2026-12-23). `takeOut` leaves `none` in the element's place. `@` marks the
## thing itself on the move, a name without it only looks. Each refusal has an
## accepted neighbour.

import std/strutils
import ../harness

const Types = """
import seq

type Conn:
  | Open({link: int})
  | Authed({link: int, user: str})
  identity: link
  transitions:
    Open -> Authed

type Sess:
  c: Conn
  name: str
  id: int

type Room:
  waiting: Seq[Sess?]
  active: Seq[Sess]

object Hall:
  waiting: Seq[Sess?]
  active: Seq[Sess]

  fn admit({self: Self, i: int}) -> void:
@ADMIT@

  fn keep({self: Self, s: Sess}) -> void:
    self.active = {items: self.active, value: s} push

fn login({c: Conn}) -> Conn:
  match c:
    Open: return {link: c.link, user: "ann"} Conn.Authed
    Authed: return c

fn idOf({s: Sess}) -> int:
  return s.id

fn wrap({s: Sess}) -> Sess:
  return s

"""

const
  Take = "let @s = {items: self.waiting, index: i} takeOut\n"
  Put = "if s.ok:\n  self.active = {items: self.active, value: @s.value} push\n"
  Force = "self.active = {items: self.active, value: @s.value} push\n"  # `s.ok` is known
  Ok = "if not s.ok:\n  return\n"
  Ref = "TK-TR06\\]"

proc withAdmit(body, rest: string): string =
  Types.replace("@ADMIT@", body.strip(leading = false).indent(4)) & rest

proc yes(t: var T, name, body: string, rest = "") =
  t.src withAdmit(body, rest)
  t.okCheck name

proc no(t: var T, name, body: string, says = Ref, rest = "") =
  t.src withAdmit(body, rest)
  t.badCheck name, says

proc marks(t: var T) =
  t.yes "taken out with `@`, stored with `@`", Take & Put
  t.yes "...with an early return for an empty place", Take & Ok & Force
  t.no "`takeOut` needs the mark", Take.replace("@s", "s") & Put.replace("@s", "s"),
    "mark it: `let @s"
  t.yes "...`var @s` too", Take.replace("let", "var") & Put
  let change = Take.replace("let", "var") & Ok & "s.value.c = {c: s.value.c} login\n"
  t.yes "...`var @s` is changed in the hand, then stored", change & Force
  t.no "...and still needs the mark", change & Force.replace("@s", "s") & "discard @s",
    "`s` only looks"
  t.no "...it takes no other's state",
    Take.replace("let", "var") & Ok & "s.value.c = self.active[0].c\n" & Force, "TK-TR0[34]\\]"
  t.no "a plain name does not hand it over", Take & Put.replace("@s", "s"),
    "store `@s`"
  t.no "...and it does not when `@s` goes elsewhere",
    Take & Put.replace("@s", "s") & "discard @s",
    "TK-TR06\\]: `s` only looks at what you took out"
  t.no "...nor through a copy",
    Take & Ok & "let t = s.value\n" & Force.replace("@s.value", "t") & "discard @s",
    "`s` only looks"
  t.no "`@` is only for what was taken out",
    "let s = self.waiting[i]\n" & Put, "was not taken out"
  t.no "...at its binding too", "let @s = self.waiting[i]\n" & Put,
    "is for what `takeOut` gives"
  t.no "it is not taken into a second name", Take & "let t = @s\nif t.ok:\n  return", "in your hand already"
  t.no "what is taken out has a name",
    "let a = 1\nself.waiting[0] = {items: self.waiting, index: i} takeOut", "needs a name"
  t.yes "...unless it is let go at once",
    "{items: self.waiting, index: i} takeOut discard"
  t.no "the list must be able to hold `none`",
    "let @s = {items: self.active, index: i} takeOut\ndiscard @s",
    "leaves `none` in the place"

proc looking(t: var T) =
  t.yes "reading is free, before and after",
    Take & Ok & "let a = s.value.id\nlet b = {s: s.value} idOf\n" & Force &
    "let c = s.value.id + a + b + s.value.name.len"
  t.no "`@` is not for looking", Take & Ok & "let a = @s.value.id\n" & Force,
    "hands the whole"
  t.no "...nor for asking whether it is there", Take & "if @s.ok:\n  discard @s",
    "hands the whole"
  t.no "...nor for a fn that only looks",
    Take & Ok & "let a = {s: @s.value} idOf", "`idOf` only looks at `s`"
  t.yes "...a fn that keeps it is given it", Take & Ok & "self.keep {s: @s.value}"
  t.no "...with the mark", Take & Ok & "self.keep {s: s.value}\ndiscard @s", "`s` only looks"

proc paths(t: var T) =
  t.no "never put anywhere is lost", Take & "let a = s.ok", "never put it anywhere"
  t.yes "...`discard @s` lets it go", Take & "discard @s"
  t.yes "...and so does `@s discard`", Take & "@s discard"
  t.no "lost where it is there", Take & "if not s.ok:\n  " & "discard @s",
    "there is nothing to hand over"
  t.no "...and never asked again", Take & "if s.ok:\n  let a = s.value.id",
    "on one of the ways|never put it"
  t.no "lost on one way through", Take & Ok & "if i > 3:\n  " & Force, "on one of the ways"
  t.yes "...each way has its own end",
    Take & Ok & "if i > 3:\n  " & Force & "else:\n  discard @s"
  t.no "lost at an early return", Take & Ok & "if i > 3:\n  return\n" & Force
  t.yes "...`return` before it is taken", "if i > 3:\n  return\n" & Take & Put
  t.no "handed over twice", Take & Ok & Force & Force, "already handed over"
  t.no "...or perhaps twice", Take & Ok & "if i > 3:\n  " & Force & Force,
    "one of the ways to here"
  t.no "...or once a lap", Take & Ok & "for n in 0 ..< 2:\n  " & Force, "already handed over"
  t.yes "one each lap is one each",
    "for n in 0 ..< 2:\n" & (Take & Put).indent(2)
  t.no "`continue` with it in hand loses it",
    "for n in 0 ..< 2:\n" & (Take & "if n == 1:\n  continue\n" & Put).indent(2),
    "never put it anywhere"
  t.no "...`break` too",
    "for n in 0 ..< 2:\n" & (Take & "if n == 1:\n  break\n" & Put).indent(2),
    "never put it anywhere"
  t.yes "...an empty place may be skipped",
    "for n in 0 ..< 2:\n" & (Take & "if not s.ok:\n  continue\n" & Force).indent(2)

proc places(t: var T) =
  # Outside an object: `r` is a working copy of the room, given back whole.
  let head = "\nfn f({room: Room, i: int}) -> Room:\n  var r = room\n" &
             "  let @s = {items: r.waiting, index: i} takeOut\n"
  let fine = "discard"
  let keep = "  if s.ok:\n    r.active = {items: r.active, value: @s.value} push\n"
  t.yes "within a working copy it moves from list to list", fine, head & keep & "  return r\n"
  t.yes "...and back to the list it left", fine, head &
    "  r.waiting[i] = @s\n  return r\n"
  t.yes "...at another index", fine, head & "  r.waiting[0] = @s\n  return r\n"
  t.yes "...two of them", fine, head & keep &
    "  let @q = {items: r.waiting, index: 0} takeOut\n" & keep.replace("s.", "q.") &
    "  return r\n"
  t.no "a copy does not take from the original", fine, "TK-TR03\\]",
    "\nfn f({room: Room}) -> Room:\n  var r = room\n  var q = room\n" &
    "  let @s = {items: r.waiting, index: 0} takeOut\n  if s.ok:\n" &
    "    q.active = {items: q.active, value: @s.value} push\n  return q\n" &
    "\nobject Keep:\n  room: Room\n\n  fn go({self: Self}) -> void:\n" &
    "    self.room = {room: self.room} f\n"
  let whole = head & keep & "  return r\n" &
    "\nobject Keep:\n  room: Room\n  other: Room\n\n  fn go({self: Self}) -> void:\n"
  t.yes "the whole goes back where it came from", fine,
    whole & "    self.room = {room: self.room, i: 0} f\n"
  t.no "...not somewhere else", fine, "TK-TR03\\]",
    whole & "    self.other = {room: self.room, i: 0} f\n"
  t.no "...and not one list without the other", fine, "TK-TR03\\]",
    whole & "    let r = {room: self.room, i: 0} f\n    self.room.active = r.active\n"
  t.no "taken from a copy, the original still has it",
    "var xs = self.waiting\nlet @s = {items: xs, index: i} takeOut\n" & Put, "TK-TR03\\]"
  t.yes "a list taken from and put back whole",
    "var xs = self.waiting\nlet @s = {items: xs, index: i} takeOut\n" &
    "xs = {items: xs, value: @s} push\nself.waiting = xs"
  t.no "an older copy of it is another's",
    "let old = self.waiting[i]\n" & Take & Put & "self.waiting[i] = old", "TK-TR03\\]"
  t.yes "a list without its empty places",
    "var kept: Seq[Sess?] = []\nfor s in self.waiting:\n  if s.ok:\n" &
    "    kept = {items: kept, value: s} push\nself.waiting = kept"
  t.yes "a fn may give what it took to its caller", fine,
    "\nobject Q:\n  items: Seq[Sess?]\n  done: Seq[Sess]\n\n" &
    "  fn next({self: Self}) -> Sess?:\n" &
    "    let @s = {items: self.items, index: 0} takeOut\n    return @s\n\n" &
    "  fn go({self: Self}) -> void:\n    let s = self.next\n    if s.ok:\n" &
    "      self.done = {items: self.done, value: s.value} push\n"

proc others(t: var T) =
  const f = "\nfn f({a: Seq[int?]}) -> int:\n  var xs = a\n"
  t.no "a list of numbers has the same marks", "discard",
    rest = f & "  let n = {items: xs, index: 0} takeOut\n  if n.ok:\n    return 1\n  return 0\n"
  t.yes "...and a number may still be copied", "discard",
    rest = f & "  let @n = {items: xs, index: 0} takeOut\n" &
           "  xs = {items: xs, value: n} push\n  xs = {items: xs, value: @n} push\n" &
           "  return xs.len\n"
  t.no "`takeOut` changes the list, so it is a `var`", "discard", "takeOut",
    f.replace("var", "let") & "  let @n = {items: xs, index: 0} takeOut\n" &
    "  discard @n\n  return 0\n"
  t.yes "`swap` keeps every one of them", "{items: self.waiting, a: 0, b: i} swap"
  t.no "`setAt` stores like `xs[i] = v`",
    "{items: self.waiting, index: 0, value: self.waiting[1]} setAt", "TK-TR03\\]"
  t.yes "...it takes its own", "{items: self.waiting, index: 0, value: self.waiting[0]} setAt"
  t.no "a loop's name is not the taken one's too",
    Take & Put & "for s in self.active:\n  let a = s.id", "another name"

const Runs = """
import seq

type S:
  name: str
  id: int

object Hall:
  waiting: Seq[S?]
  active: Seq[S]

  fn admit({self: Self, i: int}) -> int:
    let @s = {items: self.waiting, index: i} takeOut
    if not s.ok:
      return 7
    let before = s.value.id
    self.active = {items: self.active, value: @s.value} push
    return before + s.value.name.len

  fn order({self: Self}) -> int:
    var at = 0
    for s in self.waiting:
      if s.ok:
        at = at * 10 + s.value.id
      else:
        at = at * 10
    for s in self.active:
      at = at * 10 + s.id
    return at

fn mk({name: str, id: int}) -> S:
  return {name: name + "!", id: id} S

fn line({n: int}) -> Seq[S?]:
  var w: Seq[S?] = []
  for i in 1 .. n:
    let s = {name: "n", id: i} mk
    w = {items: w, value: s} push
  return w

fn main() -> int:
  let w = {n: 5} line
  var h = {waiting: w, active: []} Hall
  let a = h.admit {i: 1}
  let b = h.admit {i: 1}
  let c = h.admit {i: 0}
  {items: h.waiting, a: 0, b: 3} swap
  let @gone = {items: h.waiting, index: 4} takeOut
  discard @gone
  h.waiting[1] = {name: "z", id: 9} mk
  if h.order != 4930021:
    return 1
  return a * 10 + b + c + h.active[0].name.len
"""

proc running(t: var T) =
  # a = 2 + 2, b = 7 (an empty place), c = 1 + 2, then 40 + 7 + 3 + 2
  t.src Runs
  t.hostRuns "the place is left empty, the others stay, `swap` trades", 52
  # In one body: a member's `self.xs = .. push` leaked on Odin (A231).
  t.src """
import seq

type S:
  name: str
  id: int

fn mk({name: str, id: int}) -> S:
  return {name: name + "!", id: id} S

fn main() -> int:
  var w: Seq[S?] = []
  var active: Seq[S] = []
  for i in 1 .. 5:
    let s = {name: "n", id: i} mk
    w = {items: w, value: s} push
  for i in 0 ..< 4:
    let @s = {items: w, index: i} takeOut
    if i == 2:
      w[0] = @s
    elif s.ok:
      active = {items: active, value: @s.value} push
  let @gone = {items: w, index: 4} takeOut
  discard @gone
  {items: w, a: 0, b: 4} swap
  let last = w[4]
  if last.ok:
    return last.value.id * 10 + active.len + last.value.name.len
  return 1
"""
  t.hostRuns "stored, put back at another index, let go", 35
  t.odinTracked "...each text is freed once", 35
  t.src """
import seq

fn main() -> int:
  var xs: Seq[int?] = [1, none, 3]
  var sum = 0
  for i in 0 ..< xs.len:
    let @n = {items: xs, index: i} takeOut
    if n.ok:
      sum = sum * 10 + n.value
      discard @n
  for x in xs:
    if x.ok:
      return 99
  return sum + xs.len
"""
  t.hostRuns "a loop takes them all, and the length stays", 16
  t.src """
import seq

fn main() -> int:
  var xs: Seq[int?] = [1, 2]
  let @x = {items: xs, index: 2} takeOut
  discard @x
  return 0
"""
  t.hostRuns "an index past the end is a program error", 1

proc run*(t: var T) =
  t.marks
  t.looking
  t.paths
  t.places
  t.others
  t.running
