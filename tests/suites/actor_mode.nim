## `--actors:MODE` and its batch knobs — the CLI surface of
## compiler/actor_mode.nim.
##
## Two kinds of assertion. Most are about what the COMPILER does with the
## flag — a mode nobody implemented cannot be built silently, a knob that
## would do nothing is refused rather than ignored. The rest BUILD AND RUN the
## same actor program under each mode and demand the same answer, because the
## flag's whole claim is that the modes differ in cost and not in meaning.
##
## Needs needCmd/resultOf rather than okCheck: those hardcode their `./tuck`
## argv with no way to pass a flag through (same reason as when_target).

import std/[os, strutils]
import ../harness

const src = """
actor Counter:
  total: int = 0
  on add(n: int):
    self.total = self.total + n

fn main() -> int:
  Counter send add {n: 1}
  return 0
"""

proc checkWith(t: var T, flags: seq[string]): int =
  ## Register `tuck ch` with extra flags; returns the work index.
  t.src src
  t.needCmd(@["./tuck", "ch", t.curDir / "t.tuck", "--root:" & t.root] & flags)

proc assertRejects(t: var T, name: string, idx: int, wanted: string) =
  ## The flag must be refused with a non-zero exit AND say why. Exit code
  ## alone is not enough: a build script stops either way, but a person has
  ## to know which flag to fix.
  if t.phase == pCollect: return
  let (rc, outp) = t.resultOf(idx)
  if rc == 0:
    t.no name, "accepted, exit 0 — expected a refusal. Output: " & outp
  elif wanted notin outp:
    t.no name, "refused, but the message never says '" & wanted & "': " & outp
  else:
    t.ok name

proc assertAccepts(t: var T, name: string, idx: int) =
  ## Asserts the raw command at `idx` exited 0 — the mode or knob was
  ## accepted. Reports its output when it was refused instead.
  if t.phase == pCollect: return
  let (rc, outp) = t.resultOf(idx)
  if rc == 0: t.ok name
  else: t.no name, "rejected (exit " & $rc & "): " & outp

proc assertRunsAs(t: var T, name: string, buildIdx, runIdx, wantExit: int) =
  ## Build-and-run assertions report SKIP in the cheap modes rather than
  ## reading a result the pool never produced.
  if t.phase == pCollect: return
  if t.skippedCmd(buildIdx) or t.skippedCmd(runIdx):
    t.skip name
    return
  let (brc, bout) = t.resultOf(buildIdx)
  if brc != 0:
    t.no name, "build failed: " & bout
    return
  let (rc, outp) = t.resultOf(runIdx)
  if rc == wantExit: t.ok name
  else: t.no name, "exit " & $rc & " (want " & $wantExit &
                   ", the sum the actor accumulated): " & outp

const Meet = """
actor Left:
  here: int = 0
  done: int = 0
  on go():
    here = 1
    for Right.here == 0:
      done = 0
    done = 1

actor Right:
  here: int = 0
  done: int = 0
  on go():
    here = 1
    for Left.here == 0:
      done = 0
    done = 1

fn met() -> bool:
  return Left.done == 1

fn main() -> int [io]:
  Left send go
  Right send go
  Left.waitUntil {pred: :met}
  return 3
"""

const Looks = """
import seq
type Tally = {times: int, total: int}
type Phase:
  | Idle
  | Busy

actor Work [queue: 4]:
  tally: Tally = {times: 0, total: 0}
  items: Seq[int] = []
  grid: Array[4, int] = [0; 4]
  phase: Phase = Idle
  share: f64 = 0.0

  on step({n: int}):
    var i = 0
    for i < 3000000:
      i += 1
    tally.total += i
    if n == 1:
      tally.times = 1
    elif n == 2:
      items = {items: items, value: n} push
    elif n == 3:
      grid[2] = 7
    elif n == 4:
      phase = Busy
    else:
      share = 1.5

fn main() -> int [io]:
  var looks = 0
  Work send step {n: 1}
  for Work.tally.times == 0:
    looks += 1
  Work send step {n: 2}
  for Work.items.len == 0:
    looks += 1
  Work send step {n: 3}
  for Work.grid[2] == 0:
    looks += 1
  Work send step {n: 4}
  for Work.phase == Idle:
    looks += 1
  Work send step {n: 5}
  for Work.share < 1.0:
    looks += 1
  return 4
"""

proc loopsThatWait(t: var T) =
  ## A loop that waits for another actor's number reads it each time (#367).
  ## `Looks` waits for a number in a record, a length, an array's element, an
  ## enum and a float; under batch it also sends, and then only looks.
  for b in [("Nim", ""), ("Odin", "--odin"), ("D", "--dlang"), ("C", "--c")]:
    t.src Meet
    t.builtRuns "two actors wait for each other's number, --release [" & b[0] & "]", b[1], 3,
                "--release --actors:thread"
    t.src Looks
    t.builtRuns "main waits for an actor's numbers, --release [" & b[0] & "]", b[1], 4,
                "--release --actors:thread --max-fn-lines:0"
    t.builtRuns "...and what it sent is not kept back under batch [" & b[0] & "]", b[1], 4,
                "--actors:batch"

proc run*(t: var T) =
  ## Registers the `--actors:MODE` CLI assertions: accepted modes and batch
  ## knobs, the refused combinations, and each mode's build running.
  # --- the default and the one implemented mode -----------------------------

  let bare = t.checkWith(@[])
  let thread = t.checkWith(@["--actors:thread"])

  # --- both alternative modes are real now ----------------------------------

  let single = t.checkWith(@["--actors:single"])
  let batch = t.checkWith(@["--actors:batch", "--batch-count:8"])

  # --- single mode is not just accepted, it RUNS -----------------------------
  #
  # The program is 26-actor-run's shape: sends, then a waitUntil over the
  # actor's public state, returning the sum as the exit code. Under single
  # mode the actor is a coroutine on main's own thread, so `waitUntil` has to
  # drive the scheduler rather than block on it — get that wrong and this
  # hangs rather than failing, which is why it is an assertion and not a
  # hand-check.
  t.src """
import scheduler

actor Counter [queue: 128]:
  total: int = 0

  on add({n: int}):
    total += n

fn sumReady() -> bool:
  return Counter.total == 55

fn main() -> int:
  for i in 1 .. 10:
    Counter send add {n: i}
  Counter.waitUntil {pred: :sumReady}
  return Counter.total
"""
  let singleDir = t.curDir / "single_out"
  let singleBuild = t.needCmd(@["./tuck", "b", t.curDir / "t.tuck",
                                "--actors:single", "-o:" & singleDir,
                                "--root:" & t.root], vBuild)
  let singleRun = t.needCmdAfter(@[singleDir / "t"], singleBuild,
                                 proc (dir: string) = discard, singleDir, vRun)
  # The same program under batch, with a count BELOW the ten messages it
  # sends, so the run crosses at least one count-triggered handover and then
  # relies on waitUntil's flush for the remainder.
  let batchDir = t.curDir / "batch_out"
  let batchBuild = t.needCmd(@["./tuck", "b", t.curDir / "t.tuck",
                               "--actors:batch", "--batch-count:4",
                               "-o:" & batchDir, "--root:" & t.root], vBuild)
  let batchRun = t.needCmdAfter(@[batchDir / "t"], batchBuild,
                                proc (dir: string) = discard, batchDir, vRun)

  # --- a name that is not a mode ---------------------------------------------

  let bogus = t.checkWith(@["--actors:bogus"])

  # --- knobs that would do nothing ------------------------------------------

  let strayCount = t.checkWith(@["--batch-count:32"])
  let strayTimeout = t.checkWith(@["--actors:thread", "--batch-timeout:5"])

  # --- a batch that would never flush ---------------------------------------

  let noFlush = t.checkWith(@["--actors:batch", "--batch-count:0",
                              "--batch-timeout:0"])

  # --- knob values that are not numbers -------------------------------------

  let notNumber = t.checkWith(@["--actors:batch", "--batch-count:abc"])
  let negative = t.checkWith(@["--actors:batch", "--batch-timeout:-5"])

  t.assertAccepts("no --actors: builds, thread being the default", bare)
  t.assertAccepts("--actors:thread is accepted", thread)

  t.assertAccepts("--actors:single is accepted", single)
  t.assertAccepts("--actors:batch is accepted, with its knobs", batch)

  t.assertRunsAs("an actor program runs under --actors:single",
                 singleBuild, singleRun, 55)
  t.assertRunsAs("...and under --actors:batch, to the same answer",
                 batchBuild, batchRun, 55)
  t.assertRejects("an unknown mode names the ones that exist",
                  bogus, "thread, single, batch")

  t.assertRejects("--batch-count without --actors:batch is refused",
                  strayCount, "only mean something under --actors:batch")
  t.assertRejects("--batch-timeout without --actors:batch is refused",
                  strayTimeout, "only mean something under --actors:batch")

  t.assertRejects("a batch with both thresholds at 0 never flushes, so it is refused",
                  noFlush, "never flushes")

  t.assertRejects("a non-numeric --batch-count is refused, not read as 0",
                  notNumber, "needs a number")
  t.assertRejects("a negative --batch-timeout is refused",
                  negative, "cannot be negative")

  # --- --batch-timeout is kept for a batch NOBODY IS SENDING TO ANY MORE ----
  #
  # The deadline used to be tested inside `enqueue`, against the staging for
  # the mailbox being sent to. So a thread that staged one message for `Slow`
  # and then only ever sent to `Busy` never tested `Slow`'s deadline again:
  # the promise was kept for every mailbox except the one that needed it.
  #
  # `Slow` is primed once and then abandoned. `hit` reads whether it had
  # actually run by the 300 000th send to `Busy` — with a 1 ms deadline it
  # must have, long since; before the thread-wide sweep it had not, and the
  # batch sat until main parked.
  #
  # ASSERTED UNDER BATCH ONLY. Thread mode has no staging and passes
  # trivially; SINGLE mode correctly answers 0, because one thread cannot run
  # `Slow` while main is still looping, and that is the mode working as
  # designed rather than a flush bug. The margin is three orders of magnitude
  # — a 1 ms deadline against a loop of 300 000 sends — which is what keeps a
  # timing assertion honest on a loaded machine.
  t.src """
import scheduler
import console
import str

actor Slow [queue: 64]:
  got: bool = false
  on prime({n: int}):
    got = true

actor Busy [queue: 524288]:
  seen: int = 0
  on tick({n: int}):
    seen += 1

fn main() -> int [io]:
  Slow send prime {n: 1}
  var i = 0
  var hit = 0
  for i < 300000:
    Busy send tick {n: i}
    if i == 299999:
      hit = if Slow.got: 1 else: 0
    i = i + 1
  return hit
"""
  let staleDir = t.curDir / "stale_out"
  let staleBuild = t.needCmd(@["./tuck", "b", t.curDir / "t.tuck",
                               "--actors:batch", "-o:" & staleDir,
                               "--root:" & t.root], vBuild)
  let staleRun = t.needCmdAfter(@[staleDir / "t"], staleBuild,
                                proc (dir: string) = discard, staleDir, vRun)
  t.assertRunsAs("an abandoned batch still crosses on its --batch-timeout",
                 staleBuild, staleRun, 1)

  # --- `[queue: N]` holds under batch too (audit C13) ------------------------
  #
  # Batch mode counted the queue in whole BATCHES from a pool, so `queue: 2`
  # took ten sends and `on_full: assert` / `drop` never saw a full mailbox
  # on Nim, where every other mode and backend stopped or dropped. Room is
  # now reserved per message, as Odin's batch mode does.
  #
  # The handler holds its first message until every send is made, so none is
  # drained between them when main loses its core: the two it may have taken
  # and the two that wait are all that can arrive.
  t.src """
import scheduler
import time

actor Sent:
  all: bool = false
  on done():
    all = true

actor A [queue: 2, on_full: drop]:
  n: int = 0
  on go() [io: clock]:
    for not Sent.all:
      {ms: 1} time::sleepMs
    n += 1

fn got() -> bool:
  return A.n >= 2

fn main() -> int [io]:
  for i in 0 ..< 10:
    A send go {}
    {ms: 2} time::sleepMs
  Sent send done {}
  A.waitUntil {pred: :got}
  {ms: 30} time::sleepMs
  {} scheduler::stop
  return if A.n <= 4: 2 else: A.n
"""
  let dropDir = t.curDir / "drop_out"
  let dropBuild = t.needCmd(@["./tuck", "b", t.curDir / "t.tuck",
                              "--actors:batch", "-o:" & dropDir,
                              "--root:" & t.root], vBuild)
  let dropRun = t.needCmdAfter(@[dropDir / "t"], dropBuild,
                               proc (dir: string) = discard, dropDir, vRun)
  t.assertRunsAs("C13: on_full: drop keeps [queue: 2] under --actors:batch",
                 dropBuild, dropRun, 2)
  # A million sends, stopped at the first that finds it full: ten could each
  # be drained in time when main lost its core between them.
  t.src """
import scheduler

actor A [queue: 2, on_full: assert]:
  n: int = 0
  on go():
    n += 1

fn main() -> int [io]:
  for i in 0 ..< 1000000:
    A send go {}
  {} scheduler::stop
  return 0
"""
  let assertDir = t.curDir / "assert_out"
  let assertBuild = t.needCmd(@["./tuck", "b", t.curDir / "t.tuck",
                                "--actors:batch", "-o:" & assertDir,
                                "--root:" & t.root], vBuild)
  let assertRun = t.needCmdAfter(@[assertDir / "t"], assertBuild,
                                 proc (dir: string) = discard, assertDir, vRun)
  t.assertRunsAs("C13: on_full: assert stops a full mailbox under --actors:batch",
                 assertBuild, assertRun, 1)

  t.loopsThatWait()
  t.finish()
