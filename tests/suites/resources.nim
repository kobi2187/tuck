## The resource registry — spec §7.4, issue #32. Build order and the settled
## design questions are in docs/resources.md.
##
## This suite covers the FRONT of the pipeline: the `resources:` declaration,
## the `[resource: k]` marker, and `defer`. Each is a construct the language
## simply did not have — `resources:` was TK-PA03 "does not start a
## declaration", `[io, resource: udp]` was "Unknown effect marker: resource",
## and `defer` was a host keyword Tuck reserved but never spelled.

import std/strutils
import ../harness

proc closingFns(t: var T) =
  ## The table holds the OBJECT, and `finish` closes it (#406, #392). Ruled
  ## 2026-12-29; docs/resources.md.
  const file = """
import console seq str

errors [policy: continue]:
  on unhandled({code: u32, site: str}):
    site printLine

type CloseError:
  | Disk

type File:
  fd: int
  unsaved: str

fn closeFile({f: File}) -> void! [io, error: CloseError]:
  let n = f.fd toStr
  {text: "close " + n + " [" + f.unsaved + "]"} printLine
  if f.fd == 2:
    err Disk
"""
  t.src file & """
resources:
  file = File [cap: 3]

fn open({fd: int}) -> FileHandle? [resource: file]:
  return acquire {fd: fd, unsaved: ""} File, file, :closeFile

fn note({h: FileHandle, s: str}) -> void:
  h.unsaved = h.unsaved + s

fn hangUp({h: FileHandle}) -> void [io, resource: file]:
  finish @h, file

fn main() -> int [io]:
  let @a = {fd: 1} open
  if not a.ok:
    return 1
  {h: a.value, s: "one"} note
  a.value.unsaved = a.value.unsaved + "!"
  {h: @a.value} hangUp
  let @b = {fd: 2} open
  if b.ok:
    finish @b.value, file
  "end" printLine
  return 0
"""
  t.hostRuns "finish closes the object as it is now, once", 0,
               "close 1 \\[one!\\]\\nclose 2 \\[\\]\\n(TUCK [^\\n]*\\n)*closeFile closing a file\\n(TUCK [^\\n]*\\n)*end\\n"

  t.src file & """
resources:
  file = File

fn open({fd: int}) -> FileHandle? [resource: file]:
  return acquire {fd: fd, unsaved: ""} File, file, :closeFile

fn main() -> int [io]:
  var @held: Seq[FileHandle] = []
  for i in 3 .. 5:
    let @h = {fd: i} open
    if h.ok:
      held ..push {value: @h.value}
  var sum = 0
  for @g in @held:              # the list is handed over, one element a round
    sum = sum + g.fd
    finish @g, file
  return sum
"""
  t.hostRuns "a loop's variable is a new handle each time round", 12, "close 3 .*\\nclose 4 .*\\nclose 5"

  t.src file & """
resources:
  file = File

fn endAll({held: Seq[FileHandle]}) -> int [resource: file]:
  var sum = 0
  for @h in @held:
    finish @h, file
    sum = sum + h.fd
  return sum

fn main() -> int:
  return 0
"""
  t.badCheck "...and one finished in its round is not read after", "TK-RS14"

  # `for @h in @hs:` hands each element over once a round, and the list with it.
  let loops = file & """
resources:
  file = File

fn open({fd: int}) -> FileHandle? [resource: file]:
  return acquire {fd: fd, unsaved: ""} File, file, :closeFile

fn fill({n: int}) -> Seq[FileHandle] [resource: file]:
  var @held: Seq[FileHandle] = []
  for i in 3 .. n:
    let @h = {fd: i} open
    if h.ok:
      held ..push {value: @h.value}
  return @held

"""
  t.src loops & "fn main() -> int [resource: file]:\n  let @held = {n: 5} fill\n" &
        "  for @h in @held:\n    if h.fd > 3:\n      finish @h, file\n  return 0\n"
  t.badCheck "a round that does not hand its element over loses it", "TK-TR06.*`h`.*would be lost"
  t.src loops & "fn main() -> int [resource: file]:\n  let @held = {n: 5} fill\n" &
        "  for @h in held:\n    finish @h, file\n  return 0\n"
  t.badCheck "`for @h` hands the list over too", "TK-TR06.*write `in @held`"
  t.src loops & "fn main() -> int [resource: file]:\n  let @held = {n: 5} fill\n" &
        "  for h in @held:\n    finish @h, file\n  return 0\n"
  t.badCheck "...and `@held` goes with `for @h`", "TK-TR06.*`for @x in @held:`"
  t.src loops & "fn main() -> int [resource: file]:\n  let @held = {n: 5} fill\n" &
        "  for @h in @held:\n    finish @h, file\n  return held.len\n"
  t.badCheck "...and the list is not looked at after", "TK-TR06.*`held` was handed over"
  t.src loops & "fn main() -> int [resource: file]:\n  let @held = {n: 5} fill\n" &
        "  for h in held:\n    finish @h, file\n  discard @held\n  return 0\n"
  t.badCheck "`for h in hs:` only looks", "TK-TR06.*nothing to hand over"

  t.src file & """
resources:
  file = File [cap: 4, policy: lazy]
  net = File [policy: exit]

fn main() -> int [io]:
  for i in 3 .. 6:
    let @h = acquire {fd: i, unsaved: ""} File, file, :closeFile
    if h.ok:
      finish @h.value, file
      "finished" printLine
  let @n = acquire {fd: 8, unsaved: ""} File, net, :closeFile
  let @m = acquire {fd: 9, unsaved: ""} File, net, :closeFile
  let mOk = m.ok
  discard @m                    # let go: the end closes it
  if n.ok:
    finish @n.value, net
  if not mOk:
    return 1
  "end" printLine
  return 0
"""
  t.hostRuns "lazy closes at the sweep, exit at the end, and the end closes the rest newest first", 0,
               "finished\\nfinished\\nclose 3 \\[\\]\\nclose 4 \\[\\]\\nclose 5 \\[\\]\\nfinished\\nfinished\\nend\\n(OPEN[^\\n]*\\n  slot[^\\n]*\\n)?close 9 \\[\\]\\nclose 8 \\[\\]\\n"

  # A TLS session holds the handle of the socket under it, in another module.
  t.srcNamed "t.tuck", """
import console lib

type Tls [handover]:
  under: SockHandle
  key: Seq[u8]

resources:
  sock [cap: 2]
  tls = Tls

fn closeTls({t: Tls}) -> void [io, resource: sock]:
  "tls" printLine
  let {under: @u} = @t          # taken apart: `key` is copied, left out
  finish @u, sock

fn main() -> int [io]:
  let @s = {fd: 4} dial
  if not s.ok:
    return 1
  s.value.sent = 7
  let @t = acquire {under: @s.value, key: [1, 2]} Tls, tls, :closeTls
  if t.ok:
    t.value.under.sent = t.value.under.sent + 1
    let k = t.value.key[1] ^int
    finish @t.value, tls
    return k
  return 3
"""
  t.addFile "lib.tuck", """
import console str

type Sock:
  fd: int
  sent: int

resources:
  sock = Sock [cap: 8]

fn closeSock({s: Sock}) -> void [io]:
  let n = s.sent toStr
  {text: "sent " + n} printLine

fn dial({fd: int}) -> SockHandle? [io, resource: sock]:
  return acquire {fd: fd, sent: 0} Sock, sock, :closeSock
"""
  t.hostRuns "a closing fn may finish another kind, a library's", 2, "tls\\nsent 8\\n"

  # A closing fn that waits, run by a task's `finish` (#216: on a helper).
  t.src """
import console time

resources:
  file = int [cap: 3]

fn closeFile({fd: int}) -> void [io]:
  "closing" printLine
  {ms: 5} sleepMs
  "closed" printLine

task work({fd: int}) -> int [io, resource: file]:
  let @a = acquire fd, file, :closeFile
  if a.ok:
    finish @a.value, file
    "after" printLine
    return fd
  return 0

fn main() -> int [io]:
  let t = {fd: 3} work
  return t
"""
  t.hostRuns "a closing fn may wait", 3, "closing\\nclosed\\nafter\\n"

  # What may close what.
  for (name, fnText, closer, says) in [
      ("a closing fn that takes something else", "fn c({n: int}) -> void:\n  return\n", ":c", "TK-RS16"),
      ("...or something more", "fn c({f: File, n: int}) -> void:\n  return\n", ":c", "TK-RS16"),
      ("...or gives something back", "fn c({f: File}) -> int:\n  return f.fd\n", ":c", "TK-RS16"),
      ("...or is not there", "", ":nope", "TK-RS16"),
      ("the closing fn is always named", "", "", "how the object is closed")]:
    t.src "type File:\n  fd: int\n\nresources:\n  file = File\n\n" & fnText &
          "\nfn main() -> int:\n  let @h = acquire {fd: 1} File, file" &
          (if closer == "": "" else: ", " & closer) & "\n  if h.ok:\n    finish @h.value, file\n  return 0\n"
    t.badCheck name, says
  t.src """
resources:
  file

fn c({n: int}) -> void:
  return

fn main() -> int:
  let @h = acquire 1, file, :c
  if h.ok:
    finish @h.value, file
  return 0
"""
  t.badCheck "a kind must say what it holds before it can hold one", "TK-RS15"

  t.srcNamed "t.tuck", """
import lib2

resources:
  file = int

fn main() -> int:
  return 0
"""
  t.addFile "lib2.tuck", """
resources:
  file = str
"""
  t.badCheck "what a kind holds is said once", "TK-RS02"

  # #408, ruled again 2026-12-30: ONE table for the whole program. An actor
  # acquires into it and finishes from it as main does; the runtime locks what
  # changes the table.
  t.src """
resources:
  file = int

fn c({n: int}) -> void:
  return

actor Worker:
  var n: int = 0
  on go({x: int}):
    let @a = acquire x, file, :c
    if a.ok:
      finish @a.value, file

fn main() -> int:
  Worker send go {x: 1}
  return 0
"""
  t.okCheck "an actor uses the program's one table, as main does (#408)"

  # A handle sent to an actor is the actor's: the sender gives it up.
  let keeper = """
type Conn:
  id: int
resources:
  conn = Conn
fn hangUp({c: Conn}) -> void:
  return
actor Keeper:
  n: int = 0
  on take({h: ConnHandle}) [resource: conn]:
    finish @h, conn
"""
  t.src keeper & """
fn main() -> int [resource: conn]:
  let @h = acquire {id: 7} Conn, conn, :hangUp
  if not h.ok:
    return 1
  let id = h.value.id
  Keeper send take {h: @h.value}
  return id
"""
  t.okCheck "a handle may be sent to an actor, which finishes it"

  # A handle is handed over, never copied (`[handover]`, TK-TR06): `@h` where
  # it is given away, once, on every path; the plain name only looks, and only
  # while it is yours. So the sender cannot use what it sent.
  t.src keeper & """
fn main() -> int [resource: conn]:
  let @h = acquire {id: 7} Conn, conn, :hangUp
  if not h.ok:
    return 1
  Keeper send take {h: h.value}
  return 0
"""
  t.badCheck "...given away by `@h`, not by its plain name", "TK-TR06.*Hand over `@h.value`"
  t.src keeper & """
fn main() -> int [resource: conn]:
  let h = acquire {id: 7} Conn, conn, :hangUp
  if not h.ok:
    return 1
  Keeper send take {h: @h.value}
  return 0
"""
  t.badCheck "...and bound with `@`", "TK-TR06.*mark it: `let @h = ...`"
  t.src keeper & """
fn main() -> int [resource: conn]:
  let @h = acquire {id: 7} Conn, conn, :hangUp
  if not h.ok:
    return 1
  Keeper send take {h: @h.value}
  return h.value.id
"""
  t.badCheck "...and the sender may not look at it after the send", "TK-TR06.*not yours to look at"
  t.src keeper & """
fn main() -> int [resource: conn]:
  let @h = acquire {id: 7} Conn, conn, :hangUp
  if not h.ok:
    return 1
  if h.value.id > 3:
    Keeper send take {h: @h.value}
  finish @h.value, conn
  return 0
"""
  t.badCheck "...nor finish it where it can have been sent", "TK-TR06.*already handed over, on one of the ways"
  t.src keeper & """
fn main() -> int [resource: conn]:
  let @h = acquire {id: 7} Conn, conn, :hangUp
  if not h.ok:
    return 1
  Keeper send take {h: @h.value}
  Keeper send take {h: @h.value}
  return 0
"""
  t.badCheck "...nor send it twice", "TK-TR06.*already handed over"
  t.src keeper & """
fn main() -> int [resource: conn]:
  let @h = acquire {id: 7} Conn, conn, :hangUp
  if not h.ok:
    return 1
  let a = h.value
  Keeper send take {h: @a}
  return 0
"""
  t.badCheck "...nor copy it to another name", "TK-TR06.*mark it: `let @a = ...`"
  t.src keeper & """
fn main() -> int [resource: conn]:
  let @h = acquire {id: 7} Conn, conn, :hangUp
  if not h.ok:
    return 1
  let @a = h.value
  Keeper send take {h: @a}
  return 0
"""
  t.badCheck "...not even marked: it moves by `@`", "TK-TR06.*Hand over `@h.value`"
  t.src keeper & """
fn main() -> int [resource: conn]:
  let @h = acquire {id: 7} Conn, conn, :hangUp
  if not h.ok:
    return 1
  let @a = @h.value
  Keeper send take {h: @a}
  return 0
"""
  t.okCheck "...which it does"
  t.src keeper & """
fn main() -> int [resource: conn]:
  let @h = acquire {id: 7} Conn, conn, :hangUp
  if not h.ok:
    return 1
  return h.value.id
"""
  t.badCheck "...and once on every path: one never given away would be lost", "TK-TR06.*would be lost"

  # A fn says by its body whether it keeps a handle (`@h` in it) or only looks,
  # and its caller writes the same.
  let helpers = keeper & """
fn number({h: ConnHandle}) -> int:
  return h.id
fn give({h: ConnHandle}) -> void [resource: conn]:
  Keeper send take {h: @h}
"""
  t.src helpers & """
fn main() -> int [resource: conn]:
  let @h = acquire {id: 7} Conn, conn, :hangUp
  if not h.ok:
    return 1
  let n = {h: h.value} number
  {h: @h.value} give
  return n
"""
  t.okCheck "a fn that keeps a handle is given `@h`, one that looks is given `h`"
  t.src helpers & """
fn main() -> int [resource: conn]:
  let @h = acquire {id: 7} Conn, conn, :hangUp
  if not h.ok:
    return 1
  {h: h.value} give
  return 0
"""
  t.badCheck "...not the plain name to a fn that keeps it", "TK-TR06.*`give` keeps what it is given"
  t.src helpers & """
fn main() -> int [resource: conn]:
  let @h = acquire {id: 7} Conn, conn, :hangUp
  if not h.ok:
    return 1
  let n = {h: @h.value} number
  finish @h.value, conn
  return n
"""
  t.badCheck "...nor `@h` to one that only looks", "TK-TR06.*`number` only looks"
  t.src helpers & """
fn main() -> int [resource: conn]:
  let @h = acquire {id: 7} Conn, conn, :hangUp
  if not h.ok:
    return 1
  {h: @h.value} give
  return h.value.id
"""
  t.badCheck "...and after a fn that sends it, it is not the caller's", "TK-TR06.*not yours to look at"

  # A type that holds one is handed over too, and says so where it is declared.
  t.src keeper & """
type Wrap:
  c: ConnHandle
fn main() -> int:
  return 0
"""
  t.badCheck "a type holding a handle is declared `[handover]`", "TK-TR07.*`type Wrap \\[handover\\]:`"
  t.src keeper & """
type Wrap [handover]:
  c: ConnHandle
  n: int
fn main() -> int [resource: conn]:
  let @h = acquire {id: 7} Conn, conn, :hangUp
  if not h.ok:
    return 1
  let @w = {c: @h.value, n: 2} Wrap
  let n = w.n + w.c.id
  Keeper send take {h: w.c}
  return n
"""
  t.badCheck "...and is handed over whole", "TK-TR06.*Hand over the whole of it, `@w`"
  t.src keeper & """
type Conn2 [handover]:
  id: int
fn main() -> int:
  let @c = {id: 1} Conn2
  let d = c
  return d.id
"""
  t.badCheck "a type of the program's own may be `[handover]`", "TK-TR06.*mark it: `let @d = ...`"

  # An actor's field that holds one is `?T`: `@waiting` hands it over and
  # leaves `none`, and it is stored again where it is known to be empty.
  let door = """
import console str
type Conn:
  id: int
resources:
  conn = Conn
fn hangUp({c: Conn}) -> void [io]:
  let n = c.id toStr
  {text: "hang up " + n} printLine
actor Keeper:
  done: int = 0
  on take({h: ConnHandle}) [io, resource: conn]:
    done = done + h.id
    finish @h, conn
actor Door:
  waiting: ?ConnHandle
  on arrive({h: ConnHandle}) [io, resource: conn]:
    if not waiting.ok:
      waiting = @h
      return
    let @old = @waiting
    waiting = @h
    if old.ok:
      Keeper send take {h: @old.value}
fn settled() -> bool:
  return Keeper.done == 3
fn main() -> int [io, resource: conn]:
  let @a = acquire {id: 1} Conn, conn, :hangUp
  let @b = acquire {id: 2} Conn, conn, :hangUp
  let @c = acquire {id: 3} Conn, conn, :hangUp
  if a.ok:
    Door send arrive {h: @a.value}
  if b.ok:
    Door send arrive {h: @b.value}
  if c.ok:
    Door send arrive {h: @c.value}
  Keeper.waitUntil {pred: :settled}
  return Keeper.done
"""
  t.src door
  t.hostRuns "an actor's `?T` field is handed over with `@`, and `none` is left", 3,
             "hang up 1[\\s\\S]*hang up 2[\\s\\S]*hang up 3"
  t.src door.replace("    let @old = @waiting\n    waiting = @h\n    if old.ok:\n" &
                     "      Keeper send take {h: @old.value}\n", "    waiting = @h\n")
  t.badCheck "...stored again only where it is known to be empty", "TK-TR06.*`waiting` still holds"
  t.src "type Tok [handover]:\n  n: int\nactor A:\n  t: Tok = {n: 1} Tok\n" &
        "fn main() -> int:\n  return 0\n"
  t.badCheck "...and such a field is `?T`", "TK-TR06.*Write `t: \\?Tok`"
  t.src door.replace("{h: @old.value}", "{h: waiting.value}\n      discard @old")
  t.badCheck "...and a plain name of it only looks", "TK-TR06.*Hand over `@waiting.value`"

  # `err` leaves the fn as `return` does (#433): a handle finished on a path
  # that ends in `err` is not finished on the paths after it.
  t.src """
type Sock:
  fd: int

type Oops:
  | Failed

resources:
  sock = Sock

fn closeSock({s: Sock}) -> void:
  return

fn use({fd: int}) -> !int [io, resource: sock, error: Oops]:
  let @h = acquire {fd: fd} Sock, sock, :closeSock
  if not h.ok:
    err Failed
  if fd > 3:
    finish @h.value, sock
    err Failed
  let n = h.value.fd
  finish @h.value, sock
  return n

fn main() -> int [io, resource: sock]:
  let r = {fd: 2} use
  if not r.ok:
    return 1
  return r.value
"""
  t.okCheck "a path that ends in `err` does not go on (#433)"

  # An object's `?T` field is the same as an actor's: `@self.conn` hands over
  # what it holds and leaves `none`, so the member changes `self` and the
  # object is `[handover]` too (TK-TR07), declared as a `type` is.
  let line = """
import console

type Socket:
  fd: int

resources:
  net = Socket [cap: 4]

fn closeSocket({s: Socket}) -> void [io]:
  {text: "close"} printLine

object Line [handover]:
  conn: ?NetHandle
  fn hangUp({self: Self}) -> int [resource: net]:
    let @c = @self.conn
    if c.ok:
      finish @c.value, net
      return 1
    return 0
  fn plug({self: Self, h: NetHandle}) -> void [resource: net]:
    if self.conn.ok:
      finish @h, net
      return
    self.conn = @h

fn main() -> int [io, resource: net]:
  let @h = acquire {fd: 3} Socket, net, :closeSocket
  if not h.ok:
    return 9
  var @l = {conn: none} Line
  l.plug {h: @h.value}
  let first = l.hangUp
  let second = l.hangUp
  discard @l
  return first * 10 + second
"""
  t.src line
  t.hostRuns "an object's `?T` field is handed over with `@self.conn`, and `none` is left",
             10, "^close\n$"
  t.src line.replace("object Line [handover]:", "object Line:")
  t.badCheck "...and the object says `[handover]`", "TK-TR07.*`object Line \\[handover\\]:`"
  t.src line.replace("    if self.conn.ok:\n      finish @h, net\n      return\n", "")
  t.badCheck "...stored again only where it is known to be empty",
             "TK-TR06.*`self.conn` can still hold"
  t.src line.replace("    let @c = @self.conn\n", "    let @c = @self.conn\n    discard @self.conn\n")
  t.badCheck "...handed over once", "TK-TR06.*`@self.conn` was already handed over"
  t.src line.replace("let @c = @self.conn", "let @c = self.conn")
  t.badCheck "...and a plain name of it only looks", "TK-TR06.*Hand over `@self.conn`"

  # A value that is handed over is taken apart by a `let {...} = @t`: each
  # part handed over is named with `@`, each copied part without (spec 4.4d).
  let tls = """
import console str
type Sock:
  fd: int
type Tls [handover]:
  under: SockHandle
  key: int
resources:
  sock = Sock
fn closeSock({s: Sock}) -> void [io]:
  let n = s.fd toStr
  {text: "close sock " + n} printLine
fn closeTls({t: Tls}) -> int [io, resource: sock]:
  let {under: @u, key: k} = @t
  finish @u, sock
  return k
fn main() -> int [io, resource: sock]:
  let @s = acquire {fd: 4} Sock, sock, :closeSock
  if not s.ok:
    return 1
  let @t = {under: @s.value, key: 7} Tls
  return {t: @t} closeTls
"""
  t.src tls
  t.hostRuns "`let {under: @u, key: k} = @t` takes a value apart", 7, "close sock 4"
  let fin = "  finish @u, sock\n"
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
  ## Registers the resource-registry checker assertions: `resources:` blocks,
  ## kinds, knobs, and `acquire`/`finish` checked against them.
  # --- the `resources:` declaration -----------------------------------------

  # The spec's own §7.4 block, verbatim. It is fenced ```tuck there rather than
  # ```tuck-rejected, so tools/doc_snippets asserts the same thing from the
  # other side: this parsing is what un-fenced it.
  t.src """
resources:
  net  [cap: 10_000, policy: lazy, on_full: error, sweep_batch: 100]
  file [cap: 8]
  udp

fn main() -> int:
  return 0
"""
  t.okCheck "the spec's resources block declares three kinds"

  # A kind with no attributes at all: unbounded, and the default policy.
  t.src """
resources:
  udp

fn main() -> int:
  return 0
"""
  t.okCheck "a bare kind name needs no attribute bracket"

  # `resources [policy: lazy]:` — the block default (docs/resources.md §0.1).
  t.src """
resources [policy: lazy]:
  net
  file [policy: strict]

fn main() -> int:
  return 0
"""
  t.okCheck "the block carries a default policy a kind may override"

  t.src """
resources [policy: eventually]:
  udp

fn main() -> int:
  return 0
"""
  t.badCheck "an unknown block policy names the three legal ones",
             "strict, lazy or exit"

  t.src """
resources:
  udp [policy: whenever]

fn main() -> int:
  return 0
"""
  t.badCheck "an unknown kind policy does too", "strict, lazy or exit"

  t.src """
resources:
  udp [timeout: 30]

fn main() -> int:
  return 0
"""
  t.badCheck "an unknown kind attribute lists the ones a kind takes",
             "cap, policy, on_full, sweep_batch and states"

  # The block bracket is the DEFAULT, not a per-kind knob — saying `cap` there
  # would silently apply to nothing, so it is refused with the reason.
  t.src """
resources [cap: 8]:
  udp

fn main() -> int:
  return 0
"""
  t.badCheck "the block bracket takes only a policy", "per-kind attribute"

  t.src """
resources:
  udp [cap: eight]

fn main() -> int:
  return 0
"""
  t.badCheck "a non-numeric cap is rejected", "whole number"

  # `resources` is CONTEXTUAL, gated on `:` or `[` like every other opener in
  # parser.contextualDecl. A variable of that name must still read as one.
  t.src """
fn main() -> int:
  let resources = 3
  return resources
"""
  t.okCheck "a variable named 'resources' is still a variable"

  # --- the `[resource: k]` marker -------------------------------------------

  t.src """
resources:
  udp

extern:
  fn openUdp({port: u16}) -> int [io, resource: udp]

fn main() -> int:
  return 0
"""
  t.okCheck "an acquire site marks its kind in the effects bracket"

  # The marker rides in the bracket beside the valueless effect markers, and
  # `resource:` was previously "Unknown effect marker: resource" — the parse
  # error issue #32 reports as the second half of the missing feature.
  t.src """
resources:
  udp

fn open({port: u16}) -> int [io, resource: udp]:
  return 0

fn main() -> int:
  return 0
"""
  t.okCheck "a plain fn may carry the marker too, not just an extern"

  # --- `defer` ---------------------------------------------------------------

  t.src """
fn work({n: int}) -> int:
  var total = 0
  defer:
    total = 0
  total = n + 1
  return total

fn main() -> int:
  return {n: 16} work
"""
  t.okCheck "a defer block checks"
  t.emits "Nim spells it `defer:`", "defer:"
  t.emitsOdin "Odin spells it `defer {`", "defer {"
  t.emitsD "D spells it `scope(exit)`", r"scope\(exit\)"
  # The defer runs AFTER the return value is evaluated, so zeroing `total`
  # there does not change what comes back. That is the whole point of the
  # construct, and it is the same in all three targets — which is why they
  # each get their own native defer rather than a lowering.
  t.runs "...and the deferred write lands after the value is taken", 17

  # A defer must not be silently mis-indented into the statement before it.
  t.src """
fn main() -> int:
  var n = 1
  defer:
    n = 0
  if n == 1:
    n = 17
  return n
"""
  t.runs "a defer beside an if keeps its own layout", 17

  t.src """
fn main() -> int:
  defer: discard
  return 0
"""
  t.badCheck "a one-line defer is refused, with the reason",
             "indented block"

  # `defer` is contextual for the same reason `resources` is.
  t.src """
fn main() -> int:
  let defer = 3
  return defer
"""
  t.okCheck "a variable named 'defer' is still a variable"

  # --- digit separators -----------------------------------------------------
  #
  # `cap: 10_000` is how §7.4 writes the number, so the lexer had to learn the
  # separator before the spec's own block could parse. Not resource-specific
  # once it exists, which is why it is tested as its own thing.

  t.src """
fn main() -> int:
  return 10_017 - 10_000
"""
  t.runs "a digit separator is a readability mark, not a digit", 17

  t.src """
fn main() -> int:
  let mask = 0xFF_FF
  return mask - 65_518
"""
  t.runs "...in hex too", 17

  t.src """
fn main() -> int:
  let x = 1__0
  return x
"""
  t.badCheck "a doubled separator is a typo, not a number", "between digits"

  t.src """
fn main() -> int:
  let x = 10_
  return x
"""
  t.badCheck "a trailing separator is too", "between digits"

  # --- the checker: kind validation -----------------------------------------
  #
  # §7.4: "An unknown kind in `[resource: k]` is a compile error, same as an
  # undeclared error enum." Kinds are program-wide, so every rule about them
  # is checked whole-program, beside checkRegistry and checkErrCodeCollisions.

  t.src """
resources:
  udp

fn open({port: u16}) -> int [io, resource: tcp]:
  return 0

fn main() -> int:
  return 0
"""
  t.badCheck "a marker naming no declared kind is refused", "TK-RS01"

  # A kind names ONE table, but its knobs may be set from more than one place:
  # a library ships a working default and whoever deploys it gets the last
  # word. Within a module that is plain reading order; across modules it is
  # the importer (see the two-owner cases at the end of this suite).
  t.src """
resources:
  udp = int [cap: 4]

resources:
  udp [cap: 99]

fn main() -> int:
  return 0
"""
  t.okCheck "a kind may be declared twice, the later setting winning"
  t.emits "...and the table carries the later value", "cap: 99"
  t.omits "...not the earlier one", "cap: 4,"

  # ...but two DIFFERENT kinds in two blocks is the open set §7.4 asks for.
  t.src """
resources:
  udp

resources:
  file

fn main() -> int:
  return 0
"""
  t.okCheck "two blocks declaring different kinds is the open set"

  # --- the checker: propagation ---------------------------------------------
  #
  # §3.7, explicit not inferred — the same rule effects follow, enforced by
  # the same walk (semantics.Demands carries both).

  t.src """
resources:
  udp

extern:
  fn openUdp({port: u16}) -> int [io, resource: udp]

fn listen({port: u16}) -> int [io]:
  return {port: port} openUdp

fn main() -> int:
  return 0
"""
  t.badCheck "a caller that does not declare the kind it acquires is refused",
             "TK-RS03"

  t.src """
resources:
  udp

extern:
  fn openUdp({port: u16}) -> int [io, resource: udp]

fn listen({port: u16}) -> int [io, resource: udp]:
  return {port: port} openUdp

fn main() -> int:
  return 0
"""
  t.okCheck "...and is accepted once it declares it"

  # `main` is the program's impure entry point for resource kinds exactly as
  # it is for effects: `fn main() -> int` has nowhere natural to carry the
  # marker, and opening a socket there is the ordinary case.
  t.src """
resources:
  udp

extern:
  fn openUdp({port: u16}) -> int [io, resource: udp]

fn main() -> int:
  return {port: 0} openUdp
"""
  t.okCheck "main needs no marker, as it needs none for [io]"

  # Across a module boundary. Left out, an imported acquirer looks
  # non-acquiring to its callers and the discipline stops at the file — the
  # bug effects themselves had before SigInfo carried them.
  t.srcNamed "t.tuck", """
import net

fn relay() -> int [io]:
  return {port: 0} listen

fn main() -> int:
  return 0
"""
  t.addFile "net.tuck", """
resources:
  udp

extern:
  fn openUdp({port: u16}) -> int [io, resource: udp]

fn listen({port: u16}) -> int [io, resource: udp]:
  return {port: port} openUdp
"""
  t.badCheck "an imported acquirer still propagates to its caller", "TK-RS03"

  # A spawned TASK's kinds do not propagate, and for a stronger reason than
  # its effects: the handle never reaches this caller's scope, so there is
  # nothing here to finish. The registry closes it (§7.4 — escape into the
  # registry is always sound).
  t.src """
resources:
  udp

extern:
  fn openUdp({port: u16}) -> int [io, resource: udp]

task serve({port: u16}) -> int [io, resource: udp]:
  return {port: port} openUdp

fn start() -> int:
  discard {port: 0} serve
  return 0

fn main() -> int:
  return 0
"""
  t.okCheck "spawning a task does not propagate its kinds to the spawner"

  # --- codegen: the tables ---------------------------------------------------
  #
  # A STATIC initializer in every backend, not a start-up call: the knobs ARE
  # the declaration. The table holds the objects, so a kind that does not say
  # what it holds has none.

  t.src """
resources [policy: lazy]:
  net = int [cap: 10_000, on_full: error, sweep_batch: 100]
  file = int [cap: 8, policy: strict]
  udp = int

fn work({n: int}) -> int:
  var total = n
  defer:
    total = 0
  return total + 1

fn main() -> int:
  return {n: 16} work
"""
  t.okCheck "a program declaring three kinds checks"
  t.emits "Nim: the capped kind carries its cap and its own policy",
          "tuckRes_file\\* = ResourceTable\\[int, 8\\]\\(kind: \"file\", cap: 8, policy: rtStrict"
  t.emits "Nim: the uncapped kind is cap 0 and takes the block default",
          "tuckRes_udp\\* = ResourceTable\\[int, 0\\]\\(kind: \"udp\", cap: 0, policy: rtLazy"
  t.emits "Nim: the sweep batch reaches the table", "sweepBatch: 100"
  t.emitsOdin "Odin: the same table, package-level",
              "tuckRes_file := rt.ResourceTable\\(int, 8\\)\\{kind = \"file\", cap = 8, policy = .Strict"
  t.emitsD "D: __gshared, because a registry is the PROCESS's handle table",
           "__gshared rt.ResourceTable!\\(long, 8\\) tuckRes_file = \\{kind: \"file\", cap: 8"

  # Each kind's handle type is its own, so finishing a file handle into the
  # socket registry is a type error — the rule a pool's handle already
  # follows. The alias is emitted rather than resolved away: it costs one
  # line and makes the emitted signature say what it holds.
  t.emits "Nim: each kind emits its handle alias", "type FileHandle\\* = SlabRef"
  t.emitsOdin "Odin: likewise", "FileHandle :: rt.SlabRef"
  t.emitsD "D: likewise", "alias FileHandle = rt.SlabRef;"
  t.runs "...and the program still builds and runs on every backend", 17

  # The handle type is real in the CHECKER too, which is what lets an extern
  # binding name it as a return type.
  t.src """
resources:
  udp

extern:
  fn openUdp({port: u16}) -> UdpHandle [io, resource: udp]

fn main() -> int:
  return 0
"""
  t.okCheck "a kind's handle type is usable in a signature"

  # Nominal, not structural: two empty records would otherwise match, and
  # handing a file handle to something expecting a socket would check clean.
  t.src """
resources:
  udp
  file

fn take({h: UdpHandle}) -> int:
  return 0

fn give({h: FileHandle}) -> int:
  return {h: h} take

fn main() -> int:
  return 0
"""
  t.badCheck "two kinds' handles are not interchangeable", "UdpHandle|FileHandle"

  # --- codegen: the shutdown -------------------------------------------------
  #
  # §7.4's close-all, plus the OPEN RESOURCES report that runs just before it.
  # In the ENTRY POINT in all three backends rather than an at-exit hook: Odin
  # cannot use one at all (its entry ends in os.exit, which is `_exit` and runs
  # no finalizer, so an @(fini) proc never fires — checked, not assumed), and
  # the entry point already owns the lifecycle at the other end, where it boots
  # the scheduler.

  t.src """
resources:
  net = int
  file = int

fn main() -> int:
  return 0
"""
  # Reverse DECLARATION order across kinds — the same LIFO reading the
  # within-table order follows. A kind declared later is likelier to sit on
  # top of an earlier one (a TLS session over its socket).
  t.emitsOdin "Odin: the same",
              "shutdownResources\\(&tuckRes_file\\)\\n\\trt.shutdownResources\\(&tuckRes_net\\)"
  t.emitsD "D: the same",
           "shutdownResources\\(tuckRes_file\\);\\n    rt.shutdownResources\\(tuckRes_net\\)"
  t.hostRuns "...and a program declaring kinds still runs and returns its code", 0

  t.src """
resources:
  net = int
  file = int

fn closeFd({fd: int}) -> void:
  return

fn socket({fd: int}) -> ?NetHandle [resource: net]:
  return acquire fd, net, :closeFd

fn log({fd: int}) -> ?FileHandle [resource: file]:
  return acquire fd, file, :closeFd

fn main() -> int:
  let @s = {fd: 7} socket
  let @f = {fd: 8} log
  let oks = [s.ok, f.ok]
  discard @s                    # let go unfinished: the end reports them
  discard @f
  if not oks[0]:
    return 1
  if not oks[1]:
    return 2
  return 0
"""
  t.hostRuns "...and what is open is reported and closed, the last kind declared first", 0,
             "file[\\s\\S]*net"

  # A program with no `resources:` block emits no table and
  # closes none — declaring nothing costs nothing.
  t.src """
fn main() -> int:
  return 0
"""
  t.omits "Nim: no kinds, no shutdown", "shutdownResources"
  t.omitsOdin "Odin: likewise", "shutdownResources"
  t.omitsD "D: likewise", "shutdownResources"

  # --- on_full ----------------------------------------------------------------
  #
  # A CLOSED vocabulary, and it reaches the emitted table.

  t.src """
resources [policy: lazy]:
  net = int [cap: 4, on_full: error]
  file = int [cap: 8, policy: strict]
  sock = int [cap: 2]
  udp = int

fn main() -> int:
  return 0
"""
  t.okCheck "on_full checks"
  t.emits "Nim: on_full reaches the table", "kind: \"net\".*onFull: rtoError"
  t.emits "Nim: a kind that does not name one gets the default",
          "kind: \"udp\".*onFull: rtoAbsent"
  t.runs "...and a program declaring all of them still runs", 0

  t.src """
resources:
  udp [cap: 4, on_full: retry]

fn main() -> int:
  return 0
"""
  t.badCheck "an unknown on_full names the legal ones", "absent or error"

  t.src """
resources:
  udp = int [on_finish: flush]

fn main() -> int:
  return 0
"""
  t.badCheck "`on_finish` is gone: the closing fn does it (#406)", "closing fn"

  # An unbounded table never fills, so `on_full` on one could never apply.
  # Checked after the whole bracket, since `cap` may be written after it.
  t.src """
resources:
  udp [on_full: error]

fn main() -> int:
  return 0
"""
  t.badCheck "on_full without a cap is refused, with the reason",
             "on_full needs a cap"

  # A kind's knobs CONSTRAIN EACH OTHER — the combination is the declaration,
  # not the individual words — so a pair that can never mean anything together
  # is named rather than left to quietly do nothing.
  t.src """
resources:
  net [cap: 10_000, on_full: error, sweep_batch: 100]

fn main() -> int:
  return 0
"""
  t.badCheck "sweep_batch outside `lazy` is refused: no other policy sweeps",
             "sweep_batch needs `policy: lazy`"

  t.src """
resources [policy: lazy]:
  net [cap: 10_000, on_full: error, sweep_batch: 100]

fn main() -> int:
  return 0
"""
  t.okCheck "...and the block default satisfies it, not just a per-kind policy"

  # The line is PERMANENTLY incoherent vs merely inert today, and only the
  # first gets a rule. `policy: lazy` without a cap never trips the watermark
  # in this implementation — but §7.4 names two other triggers for the same
  # sweep ("on memory pressure, or at cap"), and memory pressure needs no cap.
  # A trigger not yet built is a different thing from a combination that could
  # never work.
  t.src """
resources:
  udp [policy: lazy]

fn main() -> int:
  return 0
"""
  t.okCheck "lazy without a cap is inert today, not incoherent — so allowed"

  # --- `finish <handle>, <kind>` ---------------------------------------------
  #
  # §7.4's release INTENT. The kind is named even though the handle's TYPE
  # already decides the table, and that redundancy is the feature: a release
  # is read far more often than written, and the reader should not have to
  # find the declaration of `sock` to learn which registry is touched. The
  # checker verifies the two agree, so the second source of truth cannot
  # drift from the first.

  t.src """
resources:
  udp = int
  file [cap: 8, policy: strict]

pending:
  fn openUdp({port: u16}) -> UdpHandle [io, resource: udp]

fn serve({port: u16}) -> int [io, resource: udp]:
  let @sock = {port: port} openUdp
  defer:
    finish @sock, udp
  return 0

fn main() -> int:
  return 0
"""
  t.okCheck "a finish inside a defer checks"
  # The kind names the table directly, so the redundancy the source spells out
  # costs nothing at runtime — no dispatch, no table id on the handle.
  t.emits "Nim: the kind resolves to its table at compile time",
          "finishResource\\(tuckRes_udp, tuckˑvˑsock\\)"
  t.emitsOdin "Odin: likewise, by pointer",
              "rt.finishResource\\(&tuckRes_udp, tuckˑvˑsock\\)"
  t.emitsD "D: likewise, by ref",
           "rt.finishResource\\(tuckRes_udp, tuckˑvˑsock\\)"
  # Built, not run: the handle comes from a `pending:` stub, so there is no
  # real registry entry behind it and a run would (correctly) abort on the
  # stale-handle check. What matters here is that the emitted call LINKS.
  t.builds "...and the emitted call compiles and links"

  # THE point of the explicit form: a handle finished into the wrong registry
  # is caught, by name, at compile time.
  t.src """
resources:
  udp
  file = int [cap: 8]

pending:
  fn openUdp({port: u16}) -> UdpHandle [io, resource: udp]

fn serve({port: u16}) -> int [io, resource: udp]:
  let @sock = {port: port} openUdp
  finish @sock, file
  return 0

fn main() -> int:
  return 0
"""
  t.badCheck "finishing into the wrong registry is TK-RS04", "TK-RS04"

  # The kind must be DECLARED, the same rule the marker follows. Asked by the
  # whole-program pass rather than the module checker, because a module may
  # finish into a kind that a module it imports declared.
  t.src """
resources:
  udp

fn main() -> int:
  let @h = {} UdpHandle
  finish @h, tcp
  return 0
"""
  t.badCheck "finishing into an undeclared kind is TK-RS01", "TK-RS01"

  t.src """
resources:
  udp

fn main() -> int:
  let h = {} UdpHandle
  finish h
  return 0
"""
  t.badCheck "omitting the kind is refused, showing the form",
             "finish <handle>, <kind>"

  # `finish` is contextual, gated on a NAME following: Tuck calls are postfix,
  # so two bare identifiers in a row are not an expression in any other
  # construct — while an ordinary name spelled `finish` still reads as one.
  t.src """
fn main() -> int:
  let finish = 17
  return finish
"""
  t.runs "a variable named 'finish' is still a variable", 17

  # --- `acquire <object>, <kind>, :<closing fn>` -----------------------------------------------
  #
  # The mirror of `finish`, and one parser builds both: same keyword position,
  # same operand order, same trailing kind name. Acquire takes a RAW number in
  # and yields `?<Kind>Handle`; finish takes a typed handle and yields nothing.
  # The pair is what keeps the raw fd out of Tuck entirely — it exists between
  # the extern's return and the acquire, and nowhere else.

  t.src """
resources:
  slot = int [cap: 2]

fn closeFd({fd: int}) -> void:
  return

fn take({fd: int}) -> ?SlotHandle [resource: slot]:
  return acquire fd, slot, :closeFd

fn main() -> int:
  var n = 0
  let @a = {fd: 10} take
  if a.ok:
    n = n + 1
    let @b = {fd: 11} take
    if b.ok:
      n = n + 2
      let @c = {fd: 12} take
      if c.ok:
        n = n + 100
        finish @c.value, slot
      finish @a.value, slot
      let @d = {fd: 13} take
      if d.ok:
        n = n + 14
        finish @d.value, slot
      finish @b.value, slot
    else:
      finish @a.value, slot
  return n
"""
  t.okCheck "acquire and finish check together"
  # The acquire SITE is supplied by the compiler from the span — the author
  # never writes it, and a site an author had to supply is one that goes stale
  # the first time a line moves.
  t.emits "Nim: the kind resolves to its table, with the site attached",
          "acquireResource\\(tuckRes_slot, [^\n]*\"t:8\", [^\n]*closeFd"
  t.emitsOdin "Odin: likewise", "rt.acquireResource\\(&tuckRes_slot"
  t.emitsD "D: likewise", "rt.acquireResource\\(tuckRes_slot"
  # 1 + 2 + 14: the third acquire is ABSENT because the cap is 2 (not 100),
  # and the fourth succeeds only because the `finish` freed a slot. One exit
  # code pins the whole loop.
  t.runs "...and the cap, the absence and the re-acquire all hold", 17

  # `?T` is not special-cased for handles: the existing optional discipline
  # applies, so reading `.value` without a guard is the ordinary error.
  t.src """
resources:
  slot = int [cap: 2]

fn closeFd({fd: int}) -> void:
  return

fn take({fd: int}) -> ?SlotHandle [resource: slot]:
  return acquire fd, slot, :closeFd

fn main() -> int:
  let @a = {fd: 1} take
  finish @a.value, slot
  return 0
"""
  t.badCheck "an unguarded handle is the ordinary unhandled-optional error",
             "unhandled \\?SlotHandle"

  # acquire takes the RAW handle an extern produced. Handing it something
  # already registered would put one handle in the table twice.
  t.src """
resources:
  slot = int [cap: 2]

fn closeFd({fd: int}) -> void:
  return

fn bad({h: SlotHandle}) -> ?SlotHandle [resource: slot]:
  return acquire h, slot, :closeFd

fn main() -> int:
  return 0
"""
  t.badCheck "acquiring an already-registered handle is TK-RS05", "TK-RS05"

  t.src """
resources:
  slot

fn closeFd({fd: int}) -> void:
  return

fn take({fd: int}) -> ?SlotHandle [resource: slot]:
  return acquire fd, disk, :closeFd

fn main() -> int:
  return 0
"""
  t.badCheck "acquiring into an undeclared kind is TK-RS01", "TK-RS01"

  t.src """
resources:
  slot

fn take({fd: int}) -> ?SlotHandle [resource: slot]:
  return acquire fd

fn main() -> int:
  return 0
"""
  t.badCheck "omitting the kind shows acquire's own form", "acquire <object>, <kind>, :<closing fn>"

  t.src """
fn main() -> int:
  let acquire = 17
  return acquire
"""
  t.runs "a variable named 'acquire' is still a variable", 17

  # --- a kind's PROTOCOL ------------------------------------------------------
  #
  # A kind's protocol is a sealed sum type it NAMES, not one it restates:
  #
  #   type DbState: | Open | InTransaction | Closed  (+ transitions)
  #   resources: db [cap: 4096, states: DbState]
  #
  # The two halves have different OWNERS, which is the whole reason they are
  # decoupled. A `resources:` block is the APP's — it decides which tables
  # exist and how large they are, a deployment question no library can answer.
  # The protocol of an OS service is the LIBRARY's — it knows a connection
  # goes Open -> InTransaction -> Closed, which no app should have to restate
  # and none should be able to restate differently.
  #
  # The compiler still generates <Kind>Handle, so there is still no envelope:
  # the library writes an ordinary sum type, which is the one thing it
  # genuinely knows.

  t.src """
type DbState:
  | Open
  | Closed
  transitions:
    Open -> Closed

resources:
  file [cap: 8]
  db [cap: 32, states: DbState]

fn main() -> int:
  return 0
"""
  t.okCheck "a kind may name a protocol, and a kind beside it may not"
  # The protocol is a STATIC overlay: the emitted handle is unchanged, so a
  # kind gains states at zero runtime cost and no backend learns anything.
  t.emits "a kind with a protocol emits the same handle as one without",
          "DbHandle\\* = SlabRef"

  t.src """
resources:
  db [cap: 4, states: Nope]

fn main() -> int:
  return 0
"""
  t.badCheck "`states:` naming no sum type is refused", "TK-RS10"

  # A sum type with no edges says nothing about how the resource moves, so
  # naming one is a mistake rather than a protocol.
  t.src """
type DbState:
  | Open
  | Closed

resources:
  db [cap: 4, states: DbState]

fn main() -> int:
  return 0
"""
  t.badCheck "`states:` naming a sum type with no transitions is refused",
             "TK-RS10"

  t.src """
type DbState:
  | Open
  | Closed
  transitions:
    Open -> Clsoed

resources:
  db [cap: 4, states: DbState]

fn main() -> int:
  return 0
"""
  t.badCheck "a mistyped edge endpoint is refused, naming it", "TK-RS06"

  # The closing state is DERIVED (no outgoing edge), never declared, so it
  # cannot be declared wrong; what can be wrong is the edge set.
  t.src """
type DbState:
  | Open
  | InTransaction
  | Closed
  transitions:
    Open -> InTransaction
    Open -> Closed

resources:
  db [cap: 4, states: DbState]

fn main() -> int:
  return 0
"""
  t.badCheck "two states with no way out means no single closing state",
             "TK-RS07"

  # The rule that earns the feature: a live cycle with no exit is a handle
  # that cannot be closed from where it is.
  t.src """
type DbState:
  | Open
  | A
  | B
  | Closed
  transitions:
    Open -> A
    A    -> B
    B    -> A
    Open -> Closed

resources:
  db [cap: 4, states: DbState]

fn main() -> int:
  return 0
"""
  t.badCheck "a state the closing one cannot be reached from is a leak",
             "cannot be closed from where it is"

  # A kind with a protocol acquires and finishes exactly as one without — the
  # protocol adds a well-formedness check, not a new calling convention.
  t.src """
type DbState:
  | Open
  | Closed
  transitions:
    Open -> Closed

resources:
  db = int [cap: 4, states: DbState]

fn closeFd({fd: int}) -> void:
  return

fn take({fd: int}) -> ?DbHandle [resource: db]:
  return acquire fd, db, :closeFd

fn main() -> int:
  let @h = {fd: 3} take
  if h.ok:
    finish @h.value, db
    return 17
  return 0
"""
  t.runs "a kind with a protocol still acquires, finishes and runs", 17

  # An indented block may OPEN with a comment. A comment-only line lexes as a
  # bare newline, and `indentedBlock` expected the indent immediately — so
  # every construct except a fn body (which grew its own skip) rejected one.
  t.src """
type DbState:
  # what this connection can be
  | Open
  | Closed
  transitions:
    # ...and the only way out
    Open -> Closed

resources:
  db [cap: 4, states: DbState]

fn main() -> int:
  return 0
"""
  t.okCheck "a protocol's blocks may open with a comment"

  t.src """
type Light:
  # the states a signal shows
  | Red
  | Green
  transitions:
    # green follows red, and nothing follows green
    Red -> Green
"""
  t.okCheck "so may any other indented block — the skip is in the scaffolding"

  # A kind is declared ONCE, by the library that owns it, and every app that
  # imports it uses it. That is what makes a protocol worth writing: the edges
  # are the LIBRARY's knowledge, so an app that re-stated them could state them
  # differently — and a kind declared twice is refused anyway.
  #
  # The two halves this rests on were both broken, in a way only an import
  # showed: `main`'s blanket budget was the kinds of its OWN module, so an
  # imported kind was outside it, and main's explicit `[resource: k]` was
  # discarded rather than unioned in, so the one available workaround was a
  # no-op too.
  t.srcNamed "t.tuck", """
import dblib

fn main() -> int:
  let @h = {fd: 3} connect
  if h.ok:
    finish @h.value, db
    return 17
  return 0
"""
  t.addFile "dblib.tuck", """
type DbState:
  | Open
  | InTransaction
  | Closed
  transitions:
    Open          -> InTransaction
    InTransaction -> Open
    Open          -> Closed
    InTransaction -> Closed

resources:
  db = int [cap: 32, states: DbState]

fn closeFd({fd: int}) -> void:
  return

fn connect({fd: int}) -> ?DbHandle [resource: db]:
  return acquire fd, db, :closeFd
"""
  t.hostRuns "a library owns the kind and its protocol; the app just imports it", 17

  # ...and the marker an author writes on main is honoured rather than ignored.
  t.srcNamed "t.tuck", """
import dblib2

fn main() -> int [resource: db2]:
  let @h = {fd: 3} connect2
  if h.ok:
    finish @h.value, db2
    return 17
  return 0
"""
  t.addFile "dblib2.tuck", """
resources:
  db2 = int [cap: 4]

fn closeFd({fd: int}) -> void:
  return

fn connect2({fd: int}) -> ?Db2Handle [resource: db2]:
  return acquire fd, db2, :closeFd
"""
  t.hostRuns "main may state the imported kind it uses, and be believed", 17

  # --- who declares the KIND ---------------------------------------------------
  #
  # A kind's knobs have two owners. The library that wraps an OS service knows
  # its protocol and what closing it means; the app knows how many and under
  # which policy, which is a deployment question no library can answer. So a
  # kind may be declared by BOTH, and the rule is per KNOB — each set at most
  # once program-wide — rather than one declaration per kind. No
  # last-writer-wins and no dependence on import order.
  t.srcNamed "t.tuck", """
import dblib

resources:
  db [cap: 4096, policy: lazy, sweep_batch: 64]

fn main() -> int:
  let @h = {fd: 3} connect
  if h.ok:
    finish @h.value, db
    return 17
  return 0
"""
  t.addFile "dblib.tuck", """
type DbState:
  | Open
  | Closed
  transitions:
    Open -> Closed

resources:
  db = int [states: DbState]

fn closeFd({fd: int}) -> void:
  return

fn connect({fd: int}) -> ?DbHandle [resource: db]:
  return acquire fd, db, :closeFd
"""
  t.hostRuns "a library owns the protocol, the app owns the budget", 17

  # ONE table, carrying both sites' answers — emitted at the library, the
  # module every user of the kind can see. Where it lands is not a free choice:
  # `connect` calls acquire on this table, so a table in the app would leave
  # the library referencing a module that imports it. So the re-opening site
  # emits nothing at all, which is what keeps a re-open from becoming a second
  # table with half the knobs. (The merged VALUES are asserted by the run
  # above and by the single-module `emits` cases further up; this assertion is
  # about placement, which is the part a re-open could break.)
  t.omits "a re-opening site emits no table of its own", "ResourceTable\\("

  # A later site OVERRIDES an earlier one: a library ships a working default
  # and the app deploying it knows its own box. `mods` is dep-first, so
  # "later" means the importer — a real relationship rather than file order,
  # so the answer does not move when an unrelated import is added.
  t.srcNamed "t.tuck", """
import dblib

resources:
  db [cap: 4096, policy: lazy]

fn main() -> int:
  let @h = {fd: 3} connect
  if h.ok:
    finish @h.value, db
    return 17
  return 0
"""
  t.addFile "dblib.tuck", """
resources:
  db = int [cap: 32, policy: strict]

fn closeFd({fd: int}) -> void:
  return

fn connect({fd: int}) -> ?DbHandle [resource: db]:
  return acquire fd, db, :closeFd
"""
  t.hostRuns "the app's cap overrides the library's default", 17

  # `states` is the exception. A protocol is not a default an app could know
  # better — it is what the wrapped service DOES, and two sites naming
  # different state types is two answers to one question, which is exactly
  # what naming the type instead of inlining it was meant to prevent.
  t.srcNamed "t.tuck", """
import dblib

resources:
  db [states: AppState]

fn main() -> int:
  return 0
"""
  t.addFile "dblib.tuck", """
type LibState:
  | Open
  | Closed
  transitions:
    Open -> Closed

type AppState:
  | Up
  | Down
  transitions:
    Up -> Down

resources:
  db [states: LibState]
"""
  t.badCheck "a second `states` is refused — a protocol is not a default",
             "`states` is set twice"

  # Coherence is judged on what the override LEFT, not on what either site
  # wrote: a library's lazy sweep stops meaning anything the moment an app
  # overrides the policy it sized.
  t.srcNamed "t.tuck", """
import netlib

resources:
  q [policy: strict]

fn main() -> int:
  return 0
"""
  t.addFile "netlib.tuck", """
resources:
  q [cap: 64, policy: lazy, sweep_batch: 8]
"""
  t.badCheck "an override that strands another site's knob is still caught",
             "sweep_batch needs `policy: lazy`"

  # Coherence is checked on the MERGED kind, which is the reason it moved out
  # of the parser: no single site has the whole combination to judge, and an
  # app adding a cap is exactly what makes a library's on_full mean something.
  t.srcNamed "t.tuck", """
import netlib

fn main() -> int:
  return 0
"""
  t.addFile "netlib.tuck", """
resources:
  q [on_full: error]
"""
  t.badCheck "on_full with no cap at EITHER site is still refused",
             "on_full needs a cap"

  t.srcNamed "t.tuck", """
import netlib

resources:
  q [cap: 64]

fn main() -> int:
  return 0
"""
  t.addFile "netlib.tuck", """
resources:
  q [on_full: error]
"""
  t.okCheck "...and the app supplying the cap is what makes on_full coherent"

  # A stale handle is not tested from Tuck any more: a handle is `[handover]`,
  # so checked code holds no copy of one (ruled 2026-12-30). The runtime check
  # stays, as the backstop for C and --lib callers.

  t.closingFns()

  # --- a handle nobody releases (TK-TR06) -----------------------------------
  #
  # The build-time twin of OPEN RESOURCES. Once TK-RS12's warning about a
  # local whose only use is `.ok`; since 2026-12-30 a handle is handed over
  # exactly once on every path, so a path that never does is an error. The
  # three correct shapes below — `defer: finish`, handing it on, returning it
  # — check, and only `leaky` is refused.
  const handles = """
resources:
  slot = int [cap: 2]

fn closeFd({fd: int}) -> void:
  return

fn take({fd: int}) -> ?SlotHandle [resource: slot]:
  return acquire fd, slot, :closeFd

fn give({h: SlotHandle}) -> int [resource: slot]:
  finish @h, slot
  return 1

fn viaDefer({fd: int}) -> int [resource: slot]:
  let @h = {fd: fd} take
  if h.ok:
    defer:
      finish @h.value, slot
    return 1
  return 0

fn handedOn({fd: int}) -> int [resource: slot]:
  let @h = {fd: fd} take
  if h.ok:
    return {h: @h.value} give
  return 0

fn returned({fd: int}) -> ?SlotHandle [resource: slot]:
  let @h = acquire fd, slot, :closeFd
  return @h
"""
  t.src handles & """
fn leaky({fd: int}) -> int [resource: slot]:
  let @h = {fd: fd} take
  if h.ok:
    return 1
  return 0

fn main() -> int:
  return {fd: 4} leaky
"""
  t.badCheck "a handle only ever tested with .ok is refused",
             "TK-TR06.*`h` holds a value that is handed over.*would be lost"
  t.src handles & """
fn main() -> int:
  return {fd: 1} viaDefer + {fd: 2} handedOn
"""
  t.okCheck "a finished, handed-on or returned handle is not"

  const matched = """
type File:
  fd: int

resources:
  file = File [cap: 4]

fn closeFile({f: File}) -> void:
  return

"""
  t.src matched & """
fn a({h: FileHandle}) -> int:
  return match h:
    Open: h.fd
"""
  t.badCheck "a match on a handle covers `Open` and `Closed`", "TK-RS17"
  t.src matched & """
fn a({h: FileHandle}) -> int:
  return match h:
    Open: h.fd
    Shut: 0
"""
  t.badCheck "...and names nothing else", "TK-RS17"
  t.src matched & """
fn a({h: FileHandle}) -> int:
  return match h:
    Open: 1
    Closed: h.fd
"""
  t.badCheck "the `Closed:` arm cannot read the object", "TK-RS14"
  # Where `h is Open` is false the object is closed, not the handle finished:
  # it is still the holder's to let go of, and nothing says it was finished.
  t.src matched & """
fn a({h: FileHandle}) -> int [resource: file]:
  if h is Open:
    finish @h, file
    return 1
  discard @h
  return 0
"""
  t.okCheck "...but the handle is still the holder's to let go of"
  t.src matched & """
fn a({h: FileHandle}) -> int [resource: file]:
  if h is Open:
    finish @h, file
    return 1
  return h.fd
"""
  t.badCheck "...and there its object is not read", "TK-RS14.*closed here"
  t.src matched & """
fn main() -> int [resource: file]:
  let @h = acquire {fd: 3} File, file, :closeFile
  if not h.ok:
    return 1
  discard @h
  return 0
"""
  t.checkSilent "`discard @h` lets a handle go on purpose: nothing warns", "TK-RS12"
  t.src matched & """
fn a({h: FileHandle}) -> int:
  finish @h, file
  if h is Open:
    return h.fd
  return 0
"""
  t.badCheck "after `finish` the handle is not asked about: it is the table's again",
             "TK-TR06.*not yours to look at"
  for touch in ["finish @h, file\n  return 1", "return h.fd",
                "return match h:\n    Open: 1\n    Closed: 0"]:
    t.src matched & "\nfn a({h: FileHandle}) -> int [pure]:\n  " & touch & "\n"
    t.badCheck "a [pure] fn reaches no table: " & touch[0 .. 7], "TK-EF12"
