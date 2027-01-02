## `[handover]` types (spec 4.4d, ruled 2026-12-30): a value of one is bound
## with `@`, given away as `@x`, once, on every path; a plain name only looks.
##
## These rules were first proved on resource handles. Since 2027-01-02 a
## handle is a plain name for its table entry (docs/design/
## 2027-01-02-resources-as-connections.md), so they are proved here on a type
## of the program's own, `Ticket [handover]`, which nothing else marks.
import std/strutils
import ../harness

const ticket = """
import console seq str
type Ticket [handover]:
  id: int
fn spend({t: Ticket}) -> int [io]:
  let n = t.id toStr
  {text: "spend " + n} printLine
  let id = t.id
  discard @t
  return id
"""

proc loops(t: var T) =
  # `for @k in @held:` hands each element over once a round, and the list with it.
  let fill = ticket & """
fn fill({n: int}) -> Seq[Ticket]:
  var @held: Seq[Ticket] = []
  for i in 3 .. n:
    let @k = {id: i} Ticket
    held ..push {value: @k}
  return @held
fn main() -> int [io]:
  let @held = {n: 5} fill
"""
  t.src fill & "  var sum = 0\n  for @k in @held:\n    sum = sum + {t: @k} spend\n  return sum\n"
  t.hostRuns "a loop hands over one element a round", 12, "spend 3\nspend 4\nspend 5\n"
  t.src fill & "  for @k in @held:\n    if k.id > 3:\n      {t: @k} spend discard\n  return 0\n"
  t.badCheck "a round that does not hand its element over loses it", "TK-TR06.*`k`.*would be lost"
  t.src fill & "  for @k in held:\n    {t: @k} spend discard\n  return 0\n"
  t.badCheck "`for @k` hands the list over too", "TK-TR06.*write `in @held`"
  t.src fill & "  for k in @held:\n    {t: @k} spend discard\n  return 0\n"
  t.badCheck "...and `@held` goes with `for @k`", "TK-TR06.*`for @x in @held:`"
  t.src fill & "  for @k in @held:\n    {t: @k} spend discard\n  return held.len\n"
  t.badCheck "...and the list is not looked at after", "TK-TR06.*`held` was handed over"
  t.src fill & "  for k in held:\n    {t: @k} spend discard\n  discard @held\n  return 0\n"
  t.badCheck "`for k in ks:` only looks", "TK-TR06.*nothing to hand over"

proc giving(t: var T) =
  let keeper = ticket & """
actor Keeper:
  n: int = 0
  on take({t: Ticket}) [io]:
    n = n + {t: @t} spend
"""
  let main = "fn main() -> int [io]:\n  let @t = {id: 7} Ticket\n"
  t.src keeper & main & "  let id = t.id\n  Keeper send take {t: @t}\n  return id\n"
  t.okCheck "a value handed over may be sent to an actor"
  t.src keeper & main & "  Keeper send take {t: t}\n  return 0\n"
  t.badCheck "...given away by `@t`, not by its plain name", "TK-TR06.*Hand over `@t`"
  t.src keeper & main.replace("let @t", "let t") & "  Keeper send take {t: @t}\n  return 0\n"
  t.badCheck "...and bound with `@`", "TK-TR06.*mark it: `let @t = ...`"
  t.src keeper & main & "  Keeper send take {t: @t}\n  return t.id\n"
  t.badCheck "...and the sender may not look at it after the send", "TK-TR06.*not yours to look at"
  t.src keeper & main & "  if t.id > 3:\n    Keeper send take {t: @t}\n  discard @t\n  return 0\n"
  t.badCheck "...nor give it where it can have been sent", "TK-TR06.*already handed over, on one of the ways"
  t.src keeper & main & "  Keeper send take {t: @t}\n  Keeper send take {t: @t}\n  return 0\n"
  t.badCheck "...nor send it twice", "TK-TR06.*already handed over"
  t.src keeper & main & "  let a = t\n  Keeper send take {t: @a}\n  return 0\n"
  t.badCheck "...nor copy it to another name", "TK-TR06.*mark it: `let @a = ...`"
  t.src keeper & main & "  let @a = t\n  Keeper send take {t: @a}\n  return 0\n"
  t.badCheck "...not even marked: it moves by `@`", "TK-TR06.*Hand over `@t`"
  t.src keeper & main & "  let @a = @t\n  Keeper send take {t: @a}\n  return 0\n"
  t.okCheck "...which it does"
  t.src keeper & main & "  return t.id\n"
  t.badCheck "...and once on every path: one never given away would be lost", "TK-TR06.*would be lost"

  # A fn says by its body whether it keeps what it is given (`@t` in it) or
  # only looks, and its caller writes the same.
  let helpers = keeper & """
fn number({t: Ticket}) -> int:
  return t.id
fn give({t: Ticket}) -> void:
  Keeper send take {t: @t}
"""
  t.src helpers & main & "  let n = {t: t} number\n  {t: @t} give\n  return n\n"
  t.okCheck "a fn that keeps one is given `@t`, one that looks is given `t`"
  t.src helpers & main & "  {t: t} give\n  return 0\n"
  t.badCheck "...not the plain name to a fn that keeps it", "TK-TR06.*`give` keeps what it is given"
  t.src helpers & main & "  let n = {t: @t} number\n  discard @t\n  return n\n"
  t.badCheck "...nor `@t` to one that only looks", "TK-TR06.*`number` only looks"
  t.src helpers & main & "  {t: @t} give\n  return t.id\n"
  t.badCheck "...and after a fn that sends it, it is not the caller's", "TK-TR06.*not yours to look at"

  # A type that holds one is handed over too, and says so where it is declared.
  t.src ticket & "type Wrap:\n  t: Ticket\nfn main() -> int:\n  return 0\n"
  t.badCheck "a type holding one is declared `[handover]`", "TK-TR07.*`type Wrap \\[handover\\]:`"
  t.src keeper & "type Wrap [handover]:\n  t: Ticket\n  n: int\n" & main &
        "  let @w = {t: @t, n: 2} Wrap\n  let n = w.n + w.t.id\n  Keeper send take {t: w.t}\n  return n\n"
  t.badCheck "...and is handed over whole", "TK-TR06.*Hand over the whole of it, `@w`"

proc fields(t: var T) =
  # An actor's field that holds one is `?T`: `@waiting` hands it over and
  # leaves `none`, and it is stored again where it is known to be empty.
  let door = ticket & """
actor Keeper:
  done: int = 0
  on take({t: Ticket}) [io]:
    done = done + {t: @t} spend
actor Door:
  waiting: ?Ticket
  on arrive({t: Ticket}):
    if not waiting.ok:
      waiting = @t
      return
    let @old = @waiting
    waiting = @t
    if old.ok:
      Keeper send take {t: @old.value}
fn settled() -> bool:
  return Keeper.done == 3
fn main() -> int [io]:
  let @a = {id: 1} Ticket
  let @b = {id: 2} Ticket
  let @c = {id: 3} Ticket
  Door send arrive {t: @a}
  Door send arrive {t: @b}
  Door send arrive {t: @c}
  Keeper.waitUntil {pred: :settled}
  return Keeper.done
"""
  t.src door
  t.hostRuns "an actor's `?T` field is handed over with `@`, and `none` is left", 3,
             "spend 1\nspend 2\n"
  t.src door.replace("    let @old = @waiting\n    waiting = @t\n    if old.ok:\n" &
                     "      Keeper send take {t: @old.value}\n", "    waiting = @t\n")
  t.badCheck "...stored again only where it is known to be empty", "TK-TR06.*`waiting` still holds"
  t.src "type Tok [handover]:\n  n: int\nactor A:\n  t: Tok = {n: 1} Tok\n" &
        "fn main() -> int:\n  return 0\n"
  t.badCheck "...and such a field is `?T`", "TK-TR06.*Write `t: \\?Tok`"
  t.src door.replace("{t: @old.value}", "{t: waiting.value}\n      discard @old")
  t.badCheck "...and a plain name of it only looks", "TK-TR06.*Hand over `@waiting.value`"

  # An object's `?T` field is the same: `@self.conn` hands over what it holds
  # and leaves `none`, so the member changes `self`, and the object is
  # `[handover]` too (TK-TR07), declared as a `type` is.
  let line = ticket & """
object Line [handover]:
  conn: ?Ticket
  fn hangUp({self: Self}) -> int [io]:
    let @c = @self.conn
    if c.ok:
      {t: @c.value} spend discard
      return 1
    return 0
  fn plug({self: Self, t: Ticket}) -> void [io]:
    if self.conn.ok:
      {t: @t} spend discard
      return
    self.conn = @t
fn main() -> int [io]:
  let @t = {id: 3} Ticket
  var @l = {conn: none} Line
  l.plug {t: @t}
  let first = l.hangUp
  let second = l.hangUp
  discard @l
  return first * 10 + second
"""
  t.src line
  t.hostRuns "an object's `?T` field is handed over with `@self.conn`, and `none` is left",
             10, "^spend 3\n$"
  t.src line.replace("object Line [handover]:", "object Line:")
  t.badCheck "...and the object says `[handover]`", "TK-TR07.*`object Line \\[handover\\]:`"
  t.src line.replace("    if self.conn.ok:\n      {t: @t} spend discard\n      return\n", "")
  t.badCheck "...stored again only where it is known to be empty",
             "TK-TR06.*`self.conn` can still hold"
  t.src line.replace("    let @c = @self.conn\n", "    let @c = @self.conn\n    discard @self.conn\n")
  t.badCheck "...handed over once", "TK-TR06.*`@self.conn` was already handed over"
  t.src line.replace("let @c = @self.conn", "let @c = self.conn")
  t.badCheck "...and a plain name of it only looks", "TK-TR06.*Hand over `@self.conn`"

proc parts(t: var T) =
  # A value that is handed over is taken apart by a `let {...} = @t`: each
  # part handed over is named with `@`, each copied part without (spec 4.4d).
  let tls = ticket & """
type Tls [handover]:
  under: Ticket
  key: int
fn closeTls({t: Tls}) -> int [io]:
  let {under: @u, key: k} = @t
  {t: @u} spend discard
  return k
fn main() -> int [io]:
  let @s = {id: 4} Ticket
  let @t = {under: @s, key: 7} Tls
  return {t: @t} closeTls
"""
  t.src tls
  t.hostRuns "`let {under: @u, key: k} = @t` takes a value apart", 7, "spend 4"
  let fin = "  {t: @u} spend discard\n"
  t.src tls.replace("{under: @u, key: k}", "{key: k}").replace(fin, "")
  t.badCheck "...naming every part that is handed over", "TK-TR06.*`under` is handed over: name it"
  t.src tls.replace("{under: @u, key: k}", "{under: u, key: k}")
  t.badCheck "...with `@`", "TK-TR06.*write `\\{under: @u\\}`"
  t.src tls.replace("{under: @u, key: k}", "{under: @u, key: @k}")
  t.badCheck "...and a copied part without it", "TK-TR06.*`key` is copied"
  t.src tls.replace("{under: @u, key: k} = @t", "{under: @u, key: k} = t")
  t.badCheck "...and the whole is handed over", "TK-TR06.*`t` is handed over, never copied"
  t.src tls.replace(fin, "")
  t.badCheck "...and each part handed over goes on", "TK-TR06.*`u` holds a value.*would be lost"

proc run*(t: var T) =
  ## Registers the `[handover]` assertions.
  t.loops
  t.giving
  t.fields
  t.parts
