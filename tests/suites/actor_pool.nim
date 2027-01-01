## `--actors:pool` (#222): actors run in turns on N worker threads.
##
## Each program is built under pool, on every backend, with the default
## workers and with ONE worker. One worker is the hard case: an actor that waits inside its turn
## (for room in a mailbox, for another actor's text) has no other worker to run
## the actor it waits for, so the worker runs that actor's turn itself
## (tuckPoolHelp). Every run is under `timeout`, so a lost wakeup fails.
##
## An actor whose handlers can pause is PINNED to one worker, in a coroutine
## of its own: `asleep` holds one in a 300 ms sleep and needs the other's turn
## to come meanwhile, on the same worker.
##
## `TUCK_ACTORS=pool ./tests/run` runs every other suite under pool too.

import std/[os, strutils]
import ../harness

proc fanOut(actors, msgs: int): string =
  ## `actors` actors, each checking that its mail arrives in order; main sends
  ## them `msgs` messages each, round robin, and waits on a predicate that
  ## reads them all (#221).
  result = "import scheduler\n\n"
  for i in 0 ..< actors:
    result.add "actor W" & $i & " [queue: 64]:\n  last: int = 0\n  bad: int = 0\n" &
      "  on n({k: int}):\n    if k != last + 1:\n      bad += 1\n    last = k\n\n"
  result.add "fn allIn() -> bool:\n  return "
  for i in 0 ..< actors:
    if i > 0: result.add " and "
    result.add "W" & $i & ".last == " & $msgs
  result.add "\n\nfn main() -> int:\n  for k in 1 .. " & $msgs & ":\n"
  for i in 0 ..< actors: result.add "    W" & $i & " send n {k: k}\n"
  result.add "  W0.waitUntil {pred: :allIn}\n  var bad = 0\n"
  for i in 0 ..< actors: result.add "  bad += W" & $i & ".bad\n"
  result.add "  if bad == 0:\n    return 7\n  return 1\n"

const ring = """
import scheduler

actor A [queue: 8]:
  hops: int = 0
  on token({left: int}):
    hops += 1
    if left > 0:
      B send token {left: left - 1}

actor B [queue: 8]:
  hops: int = 0
  on token({left: int}):
    hops += 1
    if left > 0:
      C send token {left: left - 1}

actor C [queue: 8]:
  hops: int = 0
  on token({left: int}):
    hops += 1
    if left > 0:
      A send token {left: left - 1}

fn done() -> bool:
  return A.hops + B.hops + C.hops == 30001

fn main() -> int:
  A send token {left: 30000}
  A.waitUntil {pred: :done}
  return 5
"""

const reads = """
import scheduler

actor Name [queue: 8]:
  text: str = "pool"
  on set({s: str}):
    text = s

actor Reader [queue: 8]:
  len: int = 0
  on look():
    len = Name.text.len

fn named() -> bool:
  return Name.text == "workers"

fn seen() -> bool:
  return Reader.len > 0

fn main() -> int:
  Name send set {s: "workers"}
  Name.waitUntil {pred: :named}
  Reader send look
  Reader.waitUntil {pred: :seen}
  return Reader.len
"""

const full = """
import scheduler

actor Slow [queue: 2]:
  n: int = 0
  on add():
    n += 1

actor Fast [queue: 2]:
  sent: int = 0
  on go():
    for i in 0 ..< 200:
      Slow send add
    sent = 1

fn allIn() -> bool:
  return Slow.n == 200 and Fast.sent == 1

fn main() -> int:
  Fast send go
  Slow.waitUntil {pred: :allIn}
  return 9
"""

const pinged = """
import scheduler

actor Counter [queue: 16]:
  total: int = 0
  on add({n: int}):
    total += n

fn sumReady() -> bool:
  return Counter.total == 3

fn main() -> int:
  Counter send add {n: 1}
  Counter send add {n: 2}
  Counter.waitUntil {pred: :sumReady}
  if not Counter.alive {withinMs: 500}:
    return 1
  let p = Counter.pingUs {withinMs: 500}
  if not p.ok:
    return 2
  return 6
"""

const tasks = """
import str
import console
import time

task report({n: int}) -> void [io]:
  for round in 0 ..< 4:
    if n % 3 == 0:
      {ms: 2} sleepMs
    Hub send done0 {n: 1}
  Tally send add {n: n}

actor Tally [queue: 2]:
  sum: int = 0
  adds: int = 0

  on add({n: int}):
    sum += n
    adds += 1

actor Hub [queue: 2]:
  seen: int = 0
  mail: int = 0

  on ask({n: int}):
    {n: n} report

  on noise():
    mail += 1

  on done0({n: int}):
    seen += n

fn allIn() -> bool:
  return Tally.adds == 100 and Hub.seen == 400

fn main() -> int [io]:
  for n in 0 ..< 100:
    Hub send ask {n: n}
    for k in 0 ..< 20:
      Hub send noise {}
  Tally.waitUntil {pred: :allIn}
  let ok0 = Hub.seen == 400 and Hub.mail == 2000 and Tally.sum == 4950
  {text: Hub.seen.toStr + " " + Hub.mail.toStr + " " + Tally.sum.toStr} printLine
  if ok0:
    return 7
  return 1
"""

const mixed = """
import scheduler
import time

actor Clock [queue: 8]:
  ticks: int = 0
  on tick() [io]:
    {ms: 1} sleepMs
    ticks += 1
    Count send seen

actor Count [queue: 8]:
  n: int = 0
  on seen():
    n += 1
    if n < 20:
      Clock send tick

fn done() -> bool:
  return Count.n == 20

fn main() -> int [io]:
  Clock send tick
  Count.waitUntil {pred: :done}
  return Clock.ticks
"""

const asleep = """
import scheduler
import time

actor Sleeper [queue: 4]:
  done: int = 0
  on nap() [io]:
    {ms: 300} sleepMs
    done = 1

actor Awake [queue: 4]:
  n: int = 0
  on tick() [io]:
    {ms: 1} sleepMs
    n += 1

fn ticked() -> bool:
  return Awake.n == 1

fn main() -> int [io]:
  Sleeper send nap
  Awake send tick
  Awake.waitUntil {pred: :ticked}
  if Sleeper.done == 1:
    return 1
  return 4
"""

const exits = """
import console

actor Last [queue: 64]:
  n: int = 0
  on add():
    n += 1
    if n == 500:
      Say send line {n: n}

actor Say [queue: 4]:
  on line({n: int}) [io: console]:
    {text: "all 500"} printLine

fn main() -> int:
  for i in 0 ..< 500:
    Last send add
  return 0
"""

const mainTasks = """
actor Tally:
  sum: int = 0
  got: int = 0
  on add({n: int}):
    sum += n
    got += 1

task work({n: int}) -> void:
  var acc = 0
  var i = 0
  for i < n:
    acc = (acc * 31 + i) % 1000003
    i += 1
  Tally send add {n: acc % 7}

fn allIn() -> bool:
  return Tally.got == 16

fn main() -> int:
  for k in 0 ..< 16:
    {n: 20_000 + k} work
  Tally.waitUntil {pred: :allIn}
  return Tally.got
"""
  ## Tasks main starts and nobody awaits spread over the workers, as a
  ## handler's do, and main runs theirs while it waits for the actor.

const mainLate = """
import time
import console

task later({n: int}) -> void [io]:
  {ms: 30} sleepMs
  {text: "late"} printLine

fn main() -> int [io]:
  {n: 1} later
  {text: "main done"} printLine
  return 0
"""
  ## Main returns while its task sleeps on a worker's reactor: the program
  ## waits for it.

const mainSlab = """
type Node = {v: int}
slab Nodes = Node [leaks: ok]

task keep({n: int}) -> void:
  let r = Nodes.new {v: n}

fn main() -> int:
  for k in 0 ..< 50:
    {n: k} keep
  return 4
"""
  ## A task that reaches a slab of main's thread, which has no lock: main's
  ## tasks keep its thread (slab_owner.markMainSharing).

const words = """
type Mode = {Idle, Busy}

actor Gauge:
  level: f64 = 0.0
  small: f32 = 0.0
  lit: bool = false
  mode: Mode = Idle
  count: i32 = 0
  on tick({by: f64}):
    level = level + by
    small = small + 1.0
    lit = true
    mode = Busy
    count = count + 1

fn settled() -> bool:
  return Gauge.count == 4 and Gauge.lit and Gauge.mode == Busy and Gauge.level > 1.5 and Gauge.small > 3.5

fn main() -> int:
  for i in 0 ..< 4:
    Gauge send tick {by: 0.5}
  Gauge.waitUntil {pred: :settled}
  return Gauge.count ^int
"""
  ## Another actor's words of each kind, read while their owner writes them:
  ## an atomic load beside an atomic store (#424). c_sanitizers' thread
  ## sanitizer run is what sees a race; this is that each kind builds and
  ## answers right on every backend.

const spread = """
import console

task square({n: int}) -> {v: int}:
  var acc = 0
  for i in 0 ..< 20000:
    acc = (acc + i * n) % 1000003
  return {v: acc}

task crunch({id: int}) -> void:
  var total = 0
  for round in 0 ..< 200:
    let r = {n: id + round} square
    total = (total + r.v) % 1000003
  Sink send got {id: id, total: total}

actor Sink:
  seen: int = 0
  sum: int = 0
  on got({id: int, total: int}):
    seen += 1
    sum = (sum + total) % 1000003

actor Boss:
  on go({k: int}):
    for i in 0 ..< k:
      {id: i} crunch

fn allSeen() -> bool:
  return Sink.seen == 8

fn main() -> int:
  Boss send go {k: 8}
  Sink.waitUntil {pred: :allSeen}
  if Sink.sum < 0:
    return 99
  return Sink.seen
"""
  ## Tasks a handler starts are no actor's: they spread over the workers
  ## (ruled 2026-12-31). Each awaits a task of its own 200 times, whose frame
  ## lives in its awaiter's (#219): the awaiter may go on, on another worker,
  ## the moment the task says it is done, so saying so is the task's last act.

const Pool = "--actors:pool --concurrency:stackless"
  ## Named, not inherited: CI also runs every suite under
  ## TUCK_CONCURRENCY=stackful, which pool refuses.

const Backends = [("", ""), ("--odin", " (Odin)"), ("--dlang", " (D)"), ("--c", " (C)")]
  ## Every backend, each with its runtime's pool, and how a test's name says it.

proc both(t: var T, name: string, code: int) =
  ## The program in t.src under pool, on every backend: the default workers,
  ## then one.
  for (backend, on) in Backends:
    t.builtRuns name & on, backend, code, Pool
    t.builtRuns name & ", on one worker" & on, backend, code, Pool & " --workers:1"

proc prints(t: var T, name, flags, want: string, backend = "") =
  ## Built with `flags`, run, exit 0 and `want` in what it printed: a program
  ## whose last word is said after main has returned.
  if backendMissing(backend):
    if t.phase == pReport: t.skip name
    return
  let (_, cmd) = t.buildThenRun(backend, flags)
  let r = t.needCmd(cmd, vRun)
  if t.phase != pReport: return
  if t.skippedCmd(r): t.skip name; return
  let (rc, output) = t.resultOf(r)
  if rc == 0 and want in output: t.ok name
  else: t.no name, "exited " & $rc & ", wanted 0 and '" & want & "': " & output

proc refused(t: var T, name: string, flags: seq[string], wanted: string) =
  t.src "fn main() -> int:\n  return 0\n"
  let idx = t.needCmd(@["./tuck", "ch", t.curDir / "t.tuck", "--root:" & t.root] & flags)
  if t.phase == pCollect: return
  let (rc, outp) = t.resultOf(idx)
  if rc == 0: t.no name, "accepted; expected a refusal"
  elif wanted notin outp: t.no name, "refused without saying '" & wanted & "': " & outp
  else: t.ok name

proc run*(t: var T) =
  ## Registers the pool's programs, each under default workers and one, and
  ## the flag combinations pool refuses.
  t.src fanOut(16, 300)
  t.both "16 actors get their mail in order, and a wait reads them all", 7
  t.src ring
  t.both "a token goes round three actors 30,000 times", 5
  t.src reads
  t.both "an actor reads another's text inside its turn", 7
  t.src full
  t.both "an actor fills another's mailbox and waits for room", 9
  t.src pinged
  t.both "a pooled actor answers pings", 6
  t.src tasks
  t.both "tasks a handler started wait on timers, on the worker", 7
  t.src mixed
  t.both "an actor whose handler sleeps is pinned, and trades with a pooled one", 20
  t.src asleep
  t.both "a pinned actor asleep in its handler leaves its worker to the others", 4
  t.src mainTasks
  t.both "tasks main starts spread over the workers", 16
  if stacklessRun():     # pool is the default only for stackless
    t.emitsOdin "main's entry starts the spreading (Odin)", r"rt\.tuckSpreadMain\(\)"
    t.emitsD "main's entry starts the spreading (D)", r"rt\.tuckSpreadMain\(\);"
  t.src mainLate
  for (backend, on) in Backends:
    t.prints "a task of main still sleeping when main returns is waited for" & on,
             Pool, "late", backend
  t.src mainSlab
  t.both "tasks that reach a slab of main's keep main's thread", 4
  t.omitsOdin "...where the entry does not spread them (Odin)", r"tuckSpreadMain"
  t.omitsD "...nor on D", r"tuckSpreadMain"
  # A task that declares net IO keeps main's tasks on main's thread: a wait on
  # a descriptor sits in one thread's reactor, and a `close` on another thread
  # would not find it (task_select's `Closed` test hung when they spread).
  t.src """
import net

task listens({port: int}) -> int [io: net]:
  let l = {port: port} listen
  if l.ok:
    return 4
  return 4

fn main() -> int [io: net]:
  let n = {port: 0} listens
  return n
"""
  t.both "a task that waits on a descriptor keeps main's thread", 4
  t.omitsOdin "...so the entry does not spread (Odin)", r"tuckSpreadMain"
  t.omitsD "...nor on D", r"tuckSpreadMain"
  t.src words
  t.both "another actor's words of every kind, read while it writes them", 4
  t.emits "an actor's store to a word another reads is atomic (Nim)", r"tuckPoke\(self\.count, "
  t.emits "and the read is an atomic load (Nim)", r"tuckPeekAt\(addr tuckˑactorˑGaugeSingleton\.level\)"
  t.emitsOdin "the same on Odin", r"rt\.tuckPoke\(&self\.mode, "
  t.emitsD "the same on D", r"rt\.tuckPoke\(self\.lit, "
  t.src spread
  t.both "tasks a handler starts spread over the workers, each awaiting its own", 8
  t.src exits
  for (backend, on) in Backends:
    t.prints "exit waits for every message, and what the last one sent" & on, Pool, "all 500", backend
    t.prints "...on one worker too" & on, Pool & " --workers:1", "all 500", backend
  t.refused "--workers without --actors:pool is refused", @["--actors:thread", "--workers:2"],
            "only means something under --actors:pool"
  t.refused "--workers:0 is refused", @["--actors:pool", "--concurrency:stackless", "--workers:0"], "at least one worker"
  t.refused "pool under stackful is refused", @["--actors:pool", "--concurrency:stackful"],
            "needs --concurrency:stackless"
  t.refused "a library is not pooled", @["--actors:pool", "--concurrency:stackless", "--lib"], "a library"
