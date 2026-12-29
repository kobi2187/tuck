## `on select` in a TASK — spec §9.3's race, and what a task's await costs.
##
## Nothing covered this. `examples/29-task-timeout` is compile-gated and
## run-gated on its exit code, and its two arms return 1 and 2 — which are also
## their positions, so the example passes whether the arm's VALUE or its index
## comes back. The assertions here use 7 and 90 for exactly that reason: a
## number that cannot be confused with an arm index.
##
## The source is `openSource {ms}` (compiler/tuck_async.nim): a one-shot timerfd
## armed for `ms`, returned at once. So the delay is a real async event, not a
## blocking call in the caller.

import ../harness

proc run*(t: var T) =
  ## Registers the task `on select` assertions: read and timeout arms, the
  ## one-arm awaits, and what a task's await costs.
  # The winning arm's VALUE comes back, not its index. Timeout wins here: a
  # 5ms deadline against a 3s source.
  t.src """
import time

extern:
  fn openSource({ms: int}) -> {fd: int} [io]

task race({fd: int}) -> {code: int} [io]:
  var code = 0
  on select:
    | read fd        -> {}: code = 70
    | timeout {5.ms} -> {}: code = 90
  return {code: code}

fn main() -> int [io]:
  let slow = {ms: 500} openSource
  let r = {fd: slow.fd} race
  return r.code
"""
  t.hostRuns "the winning timeout arm's value is returned, not its index", 90

  # ...and the other way: the read wins a 900ms deadline, and 7 is neither
  # arm's position.
  t.src """
import time

extern:
  fn openSource({ms: int}) -> {fd: int} [io]

task race({fd: int}) -> {code: int} [io]:
  var code = 0
  on select:
    | read fd          -> {}: code = 7
    | timeout {900.ms} -> {}: code = 3
  return {code: code}

fn main() -> int [io]:
  let fast = {ms: 10} openSource
  let r = {fd: fast.fd} race
  return r.code
"""
  t.hostRuns "the winning read arm's value is returned too", 7

  # A select with ONE arm is a plain await, not a race. Both single-arm forms
  # used to emit `discard` and throw the arm's body away, so the task answered
  # with a zero-valued record instead of what the arm returned (issue #56) —
  # the emitter required BOTH a read and a timeout arm and fell to a marker
  # otherwise. Each runtime already had tuckAwaitRead and tuckSleep.
  t.src """
extern:
  fn openSource({ms: int}) -> {fd: int} [io]

task readOne({fd: int}) -> {code: int} [io]:
  var code = 0
  on select:
    | read fd -> {}: code = 7
  return {code: code}

fn main() -> int [io]:
  let fast = {ms: 10} openSource
  let r = {fd: fast.fd} readOne
  return r.code
"""
  t.runs "a one-armed select returns its arm's value", 7
  t.hostRuns "...on every backend", 7
  t.bugFixed "a one-armed select returns its arm's value"

  # ...and the other single-arm form: a bare deadline, which is a sleep.
  t.src """
import time

task waitABit() -> {code: int} [io]:
  var code = 0
  on select:
    | timeout {20.ms} -> {}: code = 5
  return {code: code}

fn main() -> int [io]:
  let r = {} waitABit
  return r.code
"""
  t.hostRuns "a timeout-only select is a sleep, and returns its value", 5

  # A FIRED TIMEOUT BOUNDS LATENCY (A16, fixed 2026-10-12). The right arm won and
  # the value came back at once — a `{ms: 3000}` source answered 90 after ~9ms —
  # but the PROCESS then sat in the exit-time `tuckRun()` until the abandoned
  # source finished, because `openSource` was a pipe fed by a helper coroutine
  # sleeping `ms`. The await was never the cause. `openSource` is a one-shot
  # timerfd now: readable at `ms`, nothing for the scheduler to drain.
  #
  # Asserted through the harness's own `timeout 10` on a run: a 30 s source
  # that still held the program open would be killed and report 124. On all
  # three backends, which had each copied the same helper coroutine.
  t.src """
import time

extern:
  fn openSource({ms: int}) -> {fd: int} [io]

task race({fd: int}) -> {code: int} [io]:
  var code = 0
  on select:
    | read fd        -> {}: code = 70
    | timeout {5.ms} -> {}: code = 90
  return {code: code}

fn main() -> int [io]:
  let slow = {ms: 500} openSource
  let r = {fd: slow.fd} race
  return r.code
"""
  t.hostRuns "the winning timeout arm's value is returned, not its index", 90

  # ...and the other way: the read wins a 900ms deadline, and 7 is neither
  # arm's position.
  t.src """
import time

extern:
  fn openSource({ms: int}) -> {fd: int} [io]

task race({fd: int}) -> {code: int} [io]:
  var code = 0
  on select:
    | read fd          -> {}: code = 7
    | timeout {900.ms} -> {}: code = 3
  return {code: code}

fn main() -> int [io]:
  let fast = {ms: 10} openSource
  let r = {fd: fast.fd} race
  return r.code
"""
  t.hostRuns "the winning read arm's value is returned too", 7

  # A select with ONE arm is a plain await, not a race. Both single-arm forms
  # used to emit `discard` and throw the arm's body away, so the task answered
  # with a zero-valued record instead of what the arm returned (issue #56) —
  # the emitter required BOTH a read and a timeout arm and fell to a marker
  # otherwise. Each runtime already had tuckAwaitRead and tuckSleep.
  t.src """
extern:
  fn openSource({ms: int}) -> {fd: int} [io]

task readOne({fd: int}) -> {code: int} [io]:
  var code = 0
  on select:
    | read fd -> {}: code = 7
  return {code: code}

fn main() -> int [io]:
  let fast = {ms: 10} openSource
  let r = {fd: fast.fd} readOne
  return r.code
"""
  t.runs "a one-armed select returns its arm's value", 7
  t.hostRuns "...on every backend", 7
  t.bugFixed "a one-armed select returns its arm's value"

  # ...and the other single-arm form: a bare deadline, which is a sleep.
  t.src """
import time

task waitABit() -> {code: int} [io]:
  var code = 0
  on select:
    | timeout {20.ms} -> {}: code = 5
  return {code: code}

fn main() -> int [io]:
  let r = {} waitABit
  return r.code
"""
  t.hostRuns "a timeout-only select is a sleep, and returns its value", 5

  # A TIMEOUT DOES NOT BOUND LATENCY. The right arm wins and the right value
  # comes back — but not until the losing source has completed, because
  # awaiting a task drives the scheduler until ALL work finishes rather than
  # until THIS task does. Measured: a 5ms deadline against a 500ms source
  # returns 90 after 0.50s, and against a 3s source after 3.00s, on all three
  # backends. The delay scales with the source, which is what says it is the
  # await and not a fixed cost.
  #
  # Asserted through the harness's own `timeout 10` on a run: a source far
  # longer than that means a correct implementation returns ~immediately with
  # 90, and today's is killed at 10s and reports 124. Nim only — the other two
  # behave identically and three 10s runs is not worth the clock while this
  # is open.
  t.src """
import time

extern:
  fn openSource({ms: int}) -> {fd: int} [io]

task race({fd: int}) -> {code: int} [io]:
  var code = 0
  on select:
    | read fd        -> {}: code = 70
    | timeout {5.ms} -> {}: code = 90
  return {code: code}

fn main() -> int [io]:
  let slow = {ms: 30000} openSource
  let r = {fd: slow.fd} race
  return r.code
"""
  t.quietly: t.hostRuns("a fired timeout returns without waiting for the loser", 90)
  t.bugFixed "a fired timeout returns without waiting for the loser"

  # AN ARM IS ONE LINE OR ONE CALL, AND VOID (R10, ruled 2026-10-12). The
  # table of arms is what a reader scans to see what the task waits on; work
  # goes in a helper the arm calls, and a value out of the race is a local the
  # arm sets and the task returns AFTER the select. This replaces the earlier
  # ruling that an arm took a block (the web-downloader app's shape): the
  # decomposition it called "for the parser's convenience" is now the language.
  t.src """
import time

extern:
  fn openSource({ms: int}) -> {fd: int} [io]

task race({fd: int}) -> {code: int} [io]:
  var code = 0
  on select:
    | read fd -> {}:
      code = 42
    | timeout {900.ms} -> {}: code = 9
  return {code: code}

fn main() -> int [io]:
  let src = {ms: 10} openSource
  let r = {fd: src.fd} race
  return r.code
"""
  t.hostRuns "an arm may be one line, or one line under it", 42

  t.src """
import time

extern:
  fn openSource({ms: int}) -> {fd: int} [io]

task race({fd: int}) -> {code: int} [io]:
  var code = 0
  on select:
    | read fd -> {}:
      let a = 3
      code = a * 4
    | timeout {900.ms} -> {}: code = 9
  return {code: code}

fn main() -> int [io]:
  let src = {ms: 10} openSource
  let r = {fd: src.fd} race
  return r.code
"""
  t.badCheck "a task arm of two statements is refused (TK-AC11)", "TK-AC11"

  t.src """
import time

extern:
  fn openSource({ms: int}) -> {fd: int} [io]

task race({fd: int}) -> {code: int} [io]:
  on select:
    | read fd -> {}: return {code: 1}
    | timeout {900.ms} -> {}: return {code: 9}

fn main() -> int [io]:
  let src = {ms: 10} openSource
  let r = {fd: src.fd} race
  return r.code
"""
  t.badCheck "...and a task arm that returns is refused (TK-AC12)", "TK-AC12"

  # A442: the kernel tells epoll nothing when a socket is closed, so a task that
  # waited on one its own program closed waited for ever. `close` wakes it with
  # `Closed`; it leaves the number alone, which the next connection has by then.
  t.src """
import console net str time

fn say({what: str, e: u32}) -> void [io]:
  let why = match e:
    NetError.Closed: "Closed"
    _: "another error"
  {text: what + ": " + why} printLine

task reader({fd: int}) -> {n: int} [io]:
  let r = {fd: fd, max: 10} recv
  if r.ok:
    {text: "reader: data " + r.value.data} printLine
    return {n: 1}
  {what: "reader", e: r.err} say
  return {n: 0}

task server({fd: int}) -> {n: int} [io]:
  let a = {fd: fd} accept
  if a.ok:
    return {n: 1}
  {what: "server", e: a.err} say
  return {n: 0}

task writer({fd: int, data: str}) -> {n: int} [io]:
  let s = {fd: fd, data: data} send
  if s.ok:
    return {n: 1}
  {what: "writer", e: s.err} say
  return {n: 0}

# Closes `fd` while others wait on it; the number goes to the next connection,
# which has data waiting.
task swap({fd: int, to: int, port: int}) -> {n: int} [io]:
  {ms: 20} sleepMs
  {fd: fd} close
  let c = {host: "127.0.0.1", port: port} connect
  let a = {fd: to} accept
  if c.ok:
    if a.ok:
      if c.value.fd != fd:
        {text: "the number was not used again"} printLine
      let s = {fd: a.value.fd, data: "new"} send
      if not s.ok:
        return {n: 1}
      let got = {fd: c.value.fd, max: 10} recv
      if got.ok:
        {text: "the new one: " + got.value.data} printLine
  return {n: 0}

task closer({fd: int}) -> {n: int} [io]:
  {ms: 20} sleepMs
  {fd: fd} close
  return {n: 0}

fn main() -> int [io]:
  var port = 24873
  var lfd = -1
  for lfd < 0 and port < 25800:            # the first that is free
    port += 1
    let l = {port: port} listen
    if l.ok:
      lfd = l.value.fd
  let c = {host: "127.0.0.1", port: port} connect
  if not c.ok:
    return 2
  let a = {fd: lfd} accept
  if not a.ok:
    return 3
  {fd: a.value.fd, to: lfd, port: port} swap
  let r = {fd: a.value.fd} reader
  {ms: 40} sleepMs
  var big = "0123456789abcdef"
  for i in 1 .. 20:
    big = big + big
  let c2 = {host: "127.0.0.1", port: port} connect
  if not c2.ok:
    return 4
  {fd: c2.value.fd} closer
  let w = {fd: c2.value.fd, data: big} writer
  let c3 = {host: "127.0.0.1", port: port} connect
  if not c3.ok:
    return 5
  {fd: c3.value.fd} closer
  let m = {fd: c3.value.fd, max: 5} recv
  if not m.ok:
    {what: "main", e: m.err} say
  let u = {port: 0} bindUdp
  if not u.ok:
    return 6
  {fd: u.value.fd} closer
  let p = {fd: u.value.fd, max: 5} recvFrom
  if not p.ok:
    {what: "packet", e: p.err} say
  let l2 = {port: 0} listen
  if not l2.ok:
    return 7
  {fd: l2.value.fd} closer
  let z = {fd: l2.value.fd} server
  return r.n + w.n + z.n
"""
  t.hostRuns "a wait on a socket this program closes ends with `Closed`", 0,
             "reader: Closed\nthe new one: new\nwriter: Closed\n" &
             "main: Closed\npacket: Closed\nserver: Closed\n"

  t.src """
import console str sys time

task closer({fd: int}) -> {n: int} [io]:
  {ms: 20} sleepMs
  {fd: fd} fdClose
  return {n: 0}

fn reads({fd: int}) -> int [io]:
  let r = {fd: fd, max: 5} fdRead
  return r.data.len

task reader({fd: int}) -> {n: int} [io]:
  let k = {fd: fd} reads
  return {n: k}

fn main() -> int [io]:
  let c = {argv: "sleep\05"} spawnProcess
  {fd: c.output} closer
  let a = {fd: c.output} reader
  {text: "output"} printLine
  {fd: c.errors} closer
  let w = {fd: c.errors, max: 5, timeoutMs: 3000} fdReadWithin
  if w.ok:
    let k = w.value.data.len
    {text: "errors, at its end"} printLine
    return a.n + k
  return 9
"""
  t.hostRuns "...and one on a child's pipe is at its end", 0,
             "output\nerrors, at its end\n"

  t.finish()
