## Resources as connections (docs/design/2027-01-02-resources-as-connections.md):
## each holder that uses a resource (main, an actor, a task) is connected to
## it; `finish` ends the caller's own connection, and the last one out closes
## it. A task's connections end when the task does. So one fn, one task or one
## actor cannot close a resource under the others that still use it.
import ../harness

const kind = """
import console str
type Conn:
  id: int
resources:
  conn = Conn
fn hangUp({c: Conn}) -> void [io]:
  let n = c.id toStr
  {text: "close " + n} printLine
"""

proc run*(t: var T) =
  ## Registers the connection assertions.
  # #415's case: main keeps a copy of what it sent. The actor's `finish` ends
  # the actor's connection; main's goes on, and the end of main closes it.
  t.src kind & """
type Pair:
  a: ConnHandle
  b: ConnHandle
actor Keeper:
  n: int = 0
  on take({h: ConnHandle}) [io, resource: conn]:
    n = n + h.id
    finish h, conn
    "keeper done" printLine
fn settled() -> bool:
  return Keeper.n == 7
fn main() -> int [io, resource: conn]:
  let h = acquire {id: 7} Conn, conn, :hangUp
  if not h.ok:
    return 1
  let p = {a: h.value, b: h.value} Pair
  Keeper send take {h: p.a}
  Keeper.waitUntil {pred: :settled}
  let id = p.b.id
  finish p.b, conn
  "main done" printLine
  return id
"""
  t.hostRuns "a handle shared with an actor stays open for the one still using it",
             7, "keeper done\nclose 7\nmain done\n"

  # The server's case: main gives a task the handle at its last use, so the
  # task holds the only connection, and its `finish` closes it.
  t.src kind & """
task serve({c: ConnHandle}) -> int [io, resource: conn]:
  let id = c.id
  finish c, conn
  "served" printLine
  return id
fn main() -> int [io, resource: conn]:
  let h = acquire {id: 3} Conn, conn, :hangUp
  if not h.ok:
    return 1
  let r = {c: h.value} serve
  "main done" printLine
  return r
"""
  t.hostRuns "a handle given to a task at the giver's last use is the task's", 3,
             "close 3\nserved\nmain done\n"

  # ...and a task's connections end with it, finished or not.
  t.src kind & """
task serve({c: ConnHandle}) -> int [io, resource: conn]:
  return c.id
fn main() -> int [io, resource: conn]:
  let h = acquire {id: 4} Conn, conn, :hangUp
  if not h.ok:
    return 1
  let r = {c: h.value} serve
  "main done" printLine
  return r
"""
  t.hostRuns "a task's connections end when it does", 4, "close 4\nmain done\n"
  # Neither end is a leak: main handed the handle on, and the task's end
  # left it. TK-RS12 once said "never finishes and never hands on" of both.
  t.checkSilent "a handle given to a task is handed on, and a task leaves what it holds",
                "TK-RS12"

  # A task that returns a handle passes its connection with it: the task's
  # end does not close what the one awaiting it now holds.
  t.src kind & """
task open({n: int}) -> ?ConnHandle [io, resource: conn]:
  return acquire {id: n} Conn, conn, :hangUp
fn opened() -> ?ConnHandle [io, resource: conn]:
  return {n: 6} open
fn main() -> int [io, resource: conn]:
  let h = {} opened
  if not h.ok:
    return 1
  let id = h.value.id
  "got it" printLine
  finish h.value, conn
  "main done" printLine
  return id
"""
  t.hostRuns "a handle a task returns is the awaiting one's", 6,
             "got it\nclose 6\nmain done\n"

  # Two tasks share one handle: the first `finish` ends its own connection,
  # and the handle closes when the last holder is done.
  t.src kind & """
task use({c: ConnHandle, tag: str}) -> int [io, resource: conn]:
  let id = c.id
  finish c, conn
  {text: tag} printLine
  return id
fn main() -> int [io, resource: conn]:
  let h = acquire {id: 5} Conn, conn, :hangUp
  if not h.ok:
    return 1
  let a = {c: h.value, tag: "a"} use
  let b = {c: h.value, tag: "b"} use
  let n = a + b
  "main done" printLine
  return n
"""
  t.hostRuns "a handle shared by two tasks closes after the last", 10,
             "^a\nclose 5\nb\nmain done\n$|^b\nclose 5\na\nmain done\n$"
