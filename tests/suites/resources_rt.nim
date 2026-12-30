## The resource registry's semantics — spec §7.4 — as a program sees them, the
## same list on every backend: strict/lazy/exit, the inline watermark, the end
## of the program closing newest first, the handle that dies at `finish`.
##
## This suite used to drive each runtime's table in its own language, because
## there was no `acquire` in Tuck yet. Since the table holds objects and closes
## them (2026-12-29, #406) a program can observe every rule, on C as well.

import ../harness

const Kinds = """
import console str seq

type File:
  fd: int

fn closeFile({f: File}) -> void [io]:
  let n = f.fd toStr
  {text: "close " + n} printLine

fn say({n: int}) -> void [io]:
  let s = n toStr
  {text: "at " + s} printLine
"""

proc run*(t: var T) =
  ## Registers the registry's rules, each as one program on every backend.
  t.src Kinds & """
resources:
  file = File [cap: 8]

fn main() -> int [io]:
  let @a = acquire {fd: 100} File, file, :closeFile
  if a.ok:
    {n: a.value.fd} say
    finish @a.value, file
  {n: 1} say
  let @b = acquire {fd: 101} File, file, :closeFile
  if b.ok:
    finish @b.value, file
  return 0
"""
  t.hostRuns "strict: the object is reached by its handle, and closed at `finish`", 0,
             "at 100\nclose 100\nat 1\nclose 101\n"

  t.src """
import console str seq
type File:
  fd: int
  name: str
resources:
  file = File [cap: 4]
  net = File [policy: lazy]
fn closeFile({f: File}) -> void [io]:
  {text: "close " + f.name} printLine
fn say({h: FileHandle}) -> int [io]:
  match h:
    Open: {text: "open " + h.name} printLine
    Closed: {text: "closed"} printLine
  return match h:
    Closed: 0
    _: h.fd
fn endIt({h: NetHandle}) -> void [resource: net]:
  finish @h, net
fn main() -> int [io]:
  let word = "a" + "b"
  let @a = acquire {fd: 7, name: word} File, file, :closeFile
  if not a.ok:
    return 1
  var kept: Seq[FileHandle] = [a.value]
  let one = {h: kept[0]} say
  finish kept[0], file
  let two = {h: kept[0]} say
  let @b = acquire {fd: 9, name: word + "c"} File, file, :closeFile
  if not b.ok:
    return 2
  if kept[0] is Open:
    return 3
  let @c = b.value
  if c is Open:
    {text: "still " + c.name} printLine
    finish @c, file
  let @n = acquire {fd: 1, name: "n"} File, net, :closeFile
  if n.ok:
    let m = n.value
    {h: m} endIt
  let open3 = c is Open
  if open3:
    return 4
  return one + two
"""
  t.hostRuns "`match h:` and `h is Open` ask the table", 7,
             "open ab\nclose ab\nclosed\nstill abc\nclose abc\nclose n\n"

  t.src Kinds & """
resources:
  net = File [cap: 4, policy: lazy]

fn open({fd: int}) -> NetHandle? [resource: net]:
  return acquire {fd: fd} File, net, :closeFile

fn end({h: NetHandle}) -> void [resource: net]:
  finish @h, net

fn main() -> int [io]:
  var open4: Seq[NetHandle] = []
  for i in 0 .. 3:
    let h = {fd: i} open
    if h.ok:
      open4 ..push {value: h.value}
  let fifth = {fd: 9} open
  if fifth.ok:
    return 1
  {h: open4[0]} end
  {h: open4[1]} end
  {n: 2} say
  {h: open4[2]} end
  {n: 3} say
  let again = {fd: 10} open
  if again.ok:
    {h: open4[0]} end
    {n: again.value.fd} say
  return 0
"""
  t.hostRuns "lazy: a full table is absence, and the sweep runs inside the finish that reaches 3 of 4", 0,
             "at 2\nclose 0\nclose 1\nclose 2\nat 3\nat 10\n[\\s\\S]*close 10\nclose 3\n"

  t.src Kinds & """
resources:
  net = File [cap: 4, policy: lazy]

fn open({fd: int}) -> NetHandle? [resource: net]:
  return acquire {fd: fd} File, net, :closeFile

fn main() -> int [io]:
  let @a = {fd: 1} open
  let @b = {fd: 2} open
  let @c = {fd: 3} open
  let @d = {fd: 4} open
  let oks = [b.ok, c.ok, d.ok]
  discard @b                    # let go: the end closes these
  discard @c
  discard @d
  if a.ok:
    finish @a.value, net
  {n: 1} say
  let @e = {fd: 5} open
  let eOk = e.ok
  discard @e
  if not eOk:
    return 1
  {n: 2} say
  let @f = {fd: 6} open
  let fOk = f.ok
  discard @f
  if fOk:
    return 2
  if not oks[0]:
    return 3
  if not oks[1]:
    return 4
  if not oks[2]:
    return 5
  return 0
"""
  t.hostRuns "a full lazy table closes what is finished before it refuses, and never the refused object", 0,
             "at 1\nclose 1\nat 2\n[\\s\\S]*close 5\nclose 4\nclose 3\nclose 2\n"

  t.src Kinds & """
resources:
  net = File [cap: 4, policy: lazy, sweep_batch: 1]

fn main() -> int [io]:
  for i in 1 .. 4:
    let @h = acquire {fd: i} File, net, :closeFile
    if h.ok:
      finish @h.value, net
  {n: 0} say
  return 0
"""
  t.hostRuns "a sweep closes `sweep_batch` at a time", 0,
             "^close 1\nclose 4\nat 0\nclose 3\nclose 2\n"

  t.src Kinds & """
resources:
  sock = File [policy: exit]

fn main() -> int [io]:
  for i in 1 .. 20:
    let @h = acquire {fd: i} File, sock, :closeFile
    if h.ok:
      if h.value.fd == 7:
        {n: 7} say
    discard @h                  # let go: the table closes it at the end
  return 0
"""
  t.hostRuns "a table with no cap grows, and the end closes it newest first", 0,
             "at 7\n[\\s\\S]*close 20\nclose 19\n[\\s\\S]*close 2\nclose 1\n"

  t.src """
import console

resources:
  file = int [cap: 4, policy: exit]

fn closeIt({n: int}) -> void:
  return

fn main() -> int [io]:
  let @a = acquire 1, file, :closeIt
  let @b = acquire 2, file, :closeIt
  let @c = acquire 3, file, :closeIt
  if a.ok:
    finish @a.value, file
  let bOk = b.ok
  let cOk = c.ok
  discard @b                    # let go unfinished: the report names them
  discard @c
  if not bOk:
    return 1
  if not cOk:
    return 2
  return 0
"""
  t.hostRuns "the report lists only what was never finished, oldest first, with its site", 0,
             "OPEN RESOURCES \\[file\\] \\(2\\):\n  slot 1 acquired at t:11\n  slot 2 acquired at t:12\n"

  t.src Kinds & """
resources:
  sock = File [cap: 1]

fn end({h: SockHandle}) -> void [io, resource: sock]:
  finish @h, sock

fn main() -> int [io]:
  let @a = acquire {fd: 1} File, sock, :closeFile
  if not a.ok:
    return 1
  let old = [a.value]
  {h: a.value} end
  let @b = acquire {fd: 2} File, sock, :closeFile
  if b.ok:
    {h: old[0]} end
    {n: b.value.fd} say
    {n: old[0].fd} say
  return 0
"""
  t.hostRuns "a handle whose slot was given to another object reaches neither", 1,
             "close 1\nat 2\n"

  # Objects that own text: changed through the handle, closed at `finish` and at
  # the end, in rows used again, in a table that grows and in one that is full.
  t.src """
import console str
type File:
  fd: int
  unsaved: str
resources:
  file = File
  tiny = str [cap: 1]
fn closeFile({f: File}) -> void [io]:
  {text: "close " + f.unsaved} printLine
fn closeStr({s: str}) -> void [io]:
  {text: "str " + s} printLine
fn main() -> int [io]:
  for i in 1 .. 20:
    let @a = acquire {fd: i, unsaved: "n" + "y"} File, file, :closeFile
    if a.ok:
      a.value.unsaved = a.value.unsaved + "z"
      if i > 3:
        finish @a.value, file
      else:
        discard @a              # let go: the table closes it at the end
  let s = "a" + "b"
  let u = "c" + "d"
  let @one = acquire s, tiny, :closeStr
  let @two = acquire u, tiny, :closeStr
  if one.ok:
    finish @one.value, tiny
  if two.ok:
    finish @two.value, tiny
    return 1
  return 0
"""
  t.odinTracked "what a table's objects own is freed: when closed, and when refused by a full table", 0
  t.dTracked "...on D as well", 0

  # ONE TABLE FOR THE WHOLE PROGRAM (ruled 2026-12-30): main and an actor, each
  # on its own thread, acquire and finish in it at once. Before its lock, Nim,
  # Odin and D stopped ("already finished") or crashed.
  t.src """
import console str
type Item:
  n: int
resources:
  item = Item
fn shut({i: Item}) -> void:
  return
fn churn({rounds: int}) -> int [resource: item]:
  var sum = 0
  for r in 1 .. rounds:
    let @h = acquire {n: r} Item, item, :shut
    if h.ok:
      sum = sum + h.value.n
      finish @h.value, item
  return sum
actor Worker:
  total: int = 0
  done: bool = false
  on go({rounds: int}) [resource: item]:
    total = {rounds: rounds} churn
    done = true
fn finished() -> bool:
  return Worker.done
fn main() -> int [io]:
  Worker send go {rounds: 200000}
  let mine = {rounds: 200000} churn
  Worker.waitUntil {pred: :finished}
  if mine != Worker.total:
    return 1
  if mine != 20000100000:
    return 2
  return 0
"""
  t.hostRuns "main and an actor use one table at once", 0

  # ...while it grows: rows never move, so a read through a handle needs no lock.
  t.src """
import seq
type Item:
  n: int
  name: str
resources:
  item = Item
fn shut({i: Item}) -> void:
  return
fn hold({count: int}) -> Seq[ItemHandle] [resource: item]:
  var hs: Seq[ItemHandle] = []
  for r in 1 .. count:
    let @h = acquire {n: r, name: "x"} Item, item, :shut
    if h.ok:
      hs ..push {value: h.value}
  return hs
fn total({hs: Seq[ItemHandle]}) -> int [resource: item]:
  var sum = 0
  for h in hs:
    sum = sum + h.n
    finish @h, item
  return sum
fn churn({count: int}) -> int [resource: item]:
  let hs = {count: count} hold
  return {hs: hs} total
actor Worker:
  sum: int = 0
  done: bool = false
  on go({count: int}) [resource: item]:
    let a = {count: count} churn
    let b = {count: count} churn
    sum = a + b
    done = true
fn finished() -> bool:
  return Worker.done
fn main() -> int:
  Worker send go {count: 50000}
  let a = {count: 50000} churn
  let b = {count: 50000} churn
  Worker.waitUntil {pred: :finished}
  if a + b != Worker.sum:
    return 1
  if a != 1250025000:
    return 2
  return 0
"""
  t.hostRuns "...while it grows, with 50,000 open in each thread", 0
  t.odinTracked "...and its rows are freed at the end", 0
  t.dTracked "...on D as well", 0

  # A handle sent to an actor: the actor uses the object and finishes it.
  t.src """
import console str
type Conn:
  id: int
  log: str
resources:
  conn = Conn
fn hangUp({c: Conn}) -> void [io]:
  {text: "closed " + c.id.toStr + " " + c.log} printLine
actor Keeper:
  done: bool = false
  on take({h: ConnHandle}) [io, resource: conn]:
    h.log = h.log + " used by the actor"
    finish @h, conn
    done = true
fn finished() -> bool:
  return Keeper.done
fn main() -> int [io]:
  let @h = acquire {id: 7, log: "opened by main"} Conn, conn, :hangUp
  if not h.ok:
    return 1
  Keeper send take {h: @h.value}
  Keeper.waitUntil {pred: :finished}
  return 0
"""
  t.hostRuns "a handle sent to an actor is the actor's to use and finish", 0,
             "closed 7 opened by main used by the actor\n"

