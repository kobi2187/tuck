## The M:N actor pool, `--actors:pool` (#222).
##
## N worker threads run every actor none of whose handlers can pause (a pure
## actor, compiler/frames.nim). A worker takes an actor, runs ONE TURN of it
## (one swap of its mailbox, compiler/tuck_rt `messages`) and takes the next.
## The design and its numbers are research/pool/README.md: a queue per worker,
## an inject queue for sends from outside the pool, stealing, and a LIFO slot.
##
## This module knows nothing of actors. It moves `PoolNode`s, each the first
## thing a turn needs: an atomic state word, a pending word, the proc that runs
## the turn. tuck_async's ActorSlot holds one.
##
## THE STATE WORD, one per actor: IDLE, QUEUED or RUNNING.
##   poke (a send, a ping, an ask, a waiter): pending := 1, then if IDLE,
##        CAS IDLE -> QUEUED and push. Two pokes queue it once.
##   turn: pending := 0, run, then: pending again? back to the SHARED queue.
##        Otherwise IDLE, and LOOK AGAIN: a poke that read RUNNING left the
##        waking to this turn (EV-7, the same race thread mode's park closes).
## Only the worker that popped a QUEUED node runs it, so an actor never runs on
## two workers at once: one message at a time holds.
##
## A PINNED node (`home` set) is an actor whose handlers can pause. Its turn
## resumes a coroutine of its own, which may park mid-handler on its worker's
## reactor and end the turn later, from inside (tuckPoolEndTurn). A coroutine
## never moves between threads, so a pinned node is queued only on its home
## worker's `pinned` queue, which nobody steals from.
import std/[locks, posix, tables]
import ./tuck_coro
import ./tuck_sl

const
  TuckWorkers* {.intdefine.} = 0
    ## `--workers:N`; 0 is one per core.
  PoolNestMax* = 16
    ## How deep a worker that waits inside a turn (for room in a mailbox, an
    ## answer from another actor) may run other actors' turns meanwhile.
  LifoMax = 3     ## LIFO-slot runs in a row before it goes to the back...
  InjectEvery = 61  ## ...and every 61st take reads the inject queue first.
                    ## Both numbers are Tokio's; the `fair` spike found why.
  SpinMin = 16
  SpinMax = 1024

  psIdle* = 0
  psQueued* = 1
  psRunning* = 2

type
  PoolNode* = object
    next: ptr PoolNode
    state*: int       ## ATOMIC: psIdle, psQueued or psRunning
    pending*: int     ## ATOMIC: 1 once poked since the turn began
    home*: int        ## a pinned node's worker, plus one; 0 for any worker
    turn*: proc(n: ptr PoolNode): bool {.nimcall, gcsafe.}
      ## false: the turn goes on, and will end itself (a pinned node's)

  Fifo[T] = object
    ## Intrusive, under a spinlock: a push or a pop is a few stores. `head` is
    ## read unlocked, with an atomic load, to skip an empty queue. Of actors'
    ## nodes, or of tasks' ready frames: anything with a `next`.
    lock: int
    head, tail: ptr T

  Worker = object
    local: Fifo[PoolNode]
    pinned: Fifo[PoolNode]  ## nodes only this worker may run; never stolen
    frames: Fifo[TuckFrameHdr]  ## tasks' ready frames, which any worker takes
    bell: array[2, cint]  ## it sleeps in its reactor, rung through this pipe
    asleep: bool        ## guarded by idleLk
    waits: bool         ## ATOMIC: a task of this worker's waits on the reactor
    thr: Thread[int]

var
  workers: ptr UncheckedArray[ptr Worker]
  nWorkers: int
  shared: Fifo[PoolNode]  ## the inject queue: sends from main, re-queued backlogs
  idleLk: Lock
  sleepers: int         ## ATOMIC
  gPoolBusy: int        ## ATOMIC: actors not IDLE, plus workers awake
  gPoolEpoch: int       ## ATOMIC: turns begun, and nodes queued
  started = false
  nextHome: int         ## ATOMIC: the next pinned actor's home, round robin

var
  meP1 {.threadvar.}: int     ## this thread's worker, plus one; 0 off the pool
  lifoSlot {.threadvar.}: ptr PoolNode
  lifoRun {.threadvar.}: int
  takes {.threadvar.}: int
  depth {.threadvar.}: int    ## turns running on this thread, nested ones too

template fence() = atomicThreadFence(ATOMIC_SEQ_CST)

proc lockFifo[T](q: var Fifo[T]) {.inline.} =
  while atomicExchangeN(addr q.lock, 1, ATOMIC_ACQUIRE) != 0:
    while atomicLoadN(addr q.lock, ATOMIC_RELAXED) != 0: cpuRelax()

proc unlockFifo[T](q: var Fifo[T]) {.inline.} = atomicStoreN(addr q.lock, 0, ATOMIC_RELEASE)

proc push[T](q: var Fifo[T], n: ptr T) =
  n.next = nil
  lockFifo(q)
  if q.tail == nil: atomicStoreN(addr q.head, n, ATOMIC_RELAXED)
  else: q.tail.next = n
  q.tail = n
  unlockFifo(q)

proc looksEmpty[T](q: var Fifo[T]): bool {.inline.} =
  atomicLoadN(addr q.head, ATOMIC_RELAXED) == nil

proc pop[T](q: var Fifo[T]): ptr T =
  if q.looksEmpty: return nil
  lockFifo(q)
  result = q.head
  if result != nil:
    atomicStoreN(addr q.head, result.next, ATOMIC_RELAXED)
    if result.next == nil: q.tail = nil
  unlockFifo(q)

proc onPool*(): bool {.inline.} = meP1 > 0
  ## Is this thread one of the pool's workers?

proc rouse(w: ptr Worker) =
  ## Wake `w`, asleep in its reactor. Under idleLk.
  w.asleep = false
  discard atomicSubFetch(addr sleepers, 1, ATOMIC_SEQ_CST)
  var b: byte = 1
  discard write(w.bell[1], addr b, 1)

proc wakeOne() =
  ## Something stealable was queued: wake one sleeping worker, if any sleeps.
  fence()
  if atomicLoadN(addr sleepers, ATOMIC_RELAXED) == 0: return
  acquire(idleLk)
  for i in 0 ..< nWorkers:
    if workers[i].asleep:
      rouse(workers[i])
      break
  release(idleLk)

proc wakeWorker(i: int) =
  ## Wake worker `i` if it sleeps: a node only it may run was queued.
  fence()
  if atomicLoadN(addr sleepers, ATOMIC_RELAXED) == 0: return
  let w = workers[i]
  acquire(idleLk)
  if w.asleep: rouse(w)
  release(idleLk)

proc queuePinned(n: ptr PoolNode) =
  workers[n.home - 1].pinned.push(n)
  wakeWorker(n.home - 1)

proc queue(n: ptr PoolNode) =
  ## `n` holds QUEUED: put it where a worker finds it. A turn's own send goes
  ## to the LIFO slot, so the actor it woke runs next on this warm core; that
  ## is the whole latency result of the spike. Off the pool, the inject queue.
  discard atomicAddFetch(addr gPoolEpoch, 1, ATOMIC_RELAXED)
  if n.home > 0:
    queuePinned(n)
  elif meP1 == 0:
    shared.push(n)
  elif depth > 0:
    let old = lifoSlot
    lifoSlot = n
    if old == nil: return              # this worker runs it next: no one to wake
    workers[meP1 - 1].local.push(old)
  else:
    workers[meP1 - 1].local.push(n)
  wakeOne()

proc tuckPoolPoke*(n: ptr PoolNode) =
  ## There is mail for `n`, or something else a turn must look at. Called
  ## AFTER the mail is in the mailbox.
  ##
  ## Already poked since its turn began: that poke's turn will see this mail
  ## too, so a flooded actor costs a sender one load.
  if atomicLoadN(addr n.pending, ATOMIC_SEQ_CST) != 0: return
  atomicStoreN(addr n.pending, 1, ATOMIC_SEQ_CST)
  if atomicLoadN(addr n.state, ATOMIC_SEQ_CST) != psIdle: return
  var idle = psIdle
  if atomicCompareExchangeN(addr n.state, addr idle, psQueued, false,
                            ATOMIC_ACQ_REL, ATOMIC_RELAXED):
    discard atomicAddFetch(addr gPoolBusy, 1, ATOMIC_SEQ_CST)
    queue(n)

proc tuckPoolAdd*(n: ptr PoolNode) =
  ## A new actor, queued for a first turn: a send may already wait for it.
  n.state = psQueued
  discard atomicAddFetch(addr gPoolBusy, 1, ATOMIC_SEQ_CST)
  if n.home > 0: queuePinned(n)
  else:
    shared.push(n)
    wakeOne()

proc tuckPoolHome*(): int =
  ## The home worker for a new pinned actor, plus one: round robin.
  int(atomicAddFetch(addr nextHome, 1, ATOMIC_RELAXED) - 1) mod nWorkers + 1

proc endTurn(n: ptr PoolNode) =
  if atomicLoadN(addr n.pending, ATOMIC_SEQ_CST) != 0:
    # Mail came meanwhile: to the back of the SHARED queue, behind what main
    # sent. On this worker's own queue a backlog came round again before the
    # inject queue was read, and main's sends waited for it (the `fair` spike).
    # A pinned node goes to the back of its home's.
    atomicStoreN(addr n.state, psQueued, ATOMIC_RELEASE)
    discard atomicAddFetch(addr gPoolEpoch, 1, ATOMIC_RELAXED)
    if n.home > 0: queuePinned(n)
    else:
      shared.push(n)
      wakeOne()
    return
  atomicStoreN(addr n.state, psIdle, ATOMIC_SEQ_CST)
  fence()
  if atomicLoadN(addr n.pending, ATOMIC_SEQ_CST) != 0:
    var idle = psIdle
    if atomicCompareExchangeN(addr n.state, addr idle, psQueued, false,
                              ATOMIC_ACQ_REL, ATOMIC_RELAXED):
      queue(n)                          # keeps this turn's count
      return
  discard atomicSubFetch(addr gPoolBusy, 1, ATOMIC_SEQ_CST)

proc tuckPoolEndTurn*(n: ptr PoolNode) {.inline.} = endTurn(n)
  ## A pinned node's turn is over: called from inside its coroutine, on its
  ## home worker, once the mailbox swap it took is handled.

proc runTurn(n: ptr PoolNode) =
  discard atomicAddFetch(addr gPoolEpoch, 1, ATOMIC_RELAXED)
  atomicStoreN(addr n.state, psRunning, ATOMIC_RELAXED)
  # Before the mailbox is looked at: a send whose mail this turn's swap misses
  # finds `pending` cleared and sets it again (tuckPoolPoke).
  atomicStoreN(addr n.pending, 0, ATOMIC_SEQ_CST)
  inc depth
  let over = n.turn(n)
  dec depth
  if over: endTurn(n)

proc takeReady(): ptr PoolNode =
  let w = workers[meP1 - 1]
  inc takes
  if takes mod InjectEvery == 0:
    result = shared.pop()
    if result != nil: return
  if lifoSlot != nil:
    inc lifoRun
    if lifoRun <= LifoMax:
      result = lifoSlot
      lifoSlot = nil
      return
    w.local.push(lifoSlot)              # to the back, behind the others
    lifoSlot = nil
  lifoRun = 0
  result = w.pinned.pop()
  if result != nil: return
  result = w.local.pop()
  if result != nil: return
  result = shared.pop()
  if result != nil: return
  for k in 1 ..< nWorkers:
    result = workers[(meP1 - 1 + k) mod nWorkers].local.pop()
    if result != nil: return

proc anyFrame(): bool {.nimcall, gcsafe.} =
  ## A task's frame ready on any worker: this one may take it.
  for i in 0 ..< nWorkers:
    if not workers[i].frames.looksEmpty: return true

proc anyQueued(w: ptr Worker): bool =
  if not shared.looksEmpty or not w.pinned.looksEmpty: return true
  for i in 0 ..< nWorkers:
    if not workers[i].local.looksEmpty: return true
  anyFrame()

proc putFrame(f: ptr TuckFrameHdr) {.nimcall, gcsafe.} =
  ## A task's frame is ready on this worker: queued where the others steal
  ## from, as an actor's node is.
  workers[meP1 - 1].frames.push(f)
  wakeOne()

proc takeFrame(): ptr TuckFrameHdr {.nimcall, gcsafe.} =
  ## This worker's own ready frames first, then the others'.
  for k in 0 ..< nWorkers:
    result = workers[(meP1 - 1 + k) mod nWorkers].frames.pop()
    if result != nil: return

var
  gMainSpreads*: bool
    ## The tasks main starts go to the workers' queues (tuckSpreadMain).
  gMainNext: int
    ## Whose queue main's next ready frame goes to, in turn.

proc putFromMain(f: ptr TuckFrameHdr) {.nimcall, gcsafe.} =
  ## Main has no queue on the pool: its ready frames go to the workers' in
  ## turn, where every worker takes from.
  let i = atomicFetchAdd(addr gMainNext, 1, ATOMIC_RELAXED) mod nWorkers
  workers[i].frames.push(f)
  wakeOne()

proc takeFromMain(): ptr TuckFrameHdr {.nimcall, gcsafe.} =
  ## Main lends its thread while it waits: any worker's ready frame.
  for i in 0 ..< nWorkers:
    result = workers[i].frames.pop()
    if result != nil: return

proc tuckPoolHelp*(): bool =
  ## A worker that waits inside a turn runs another actor's turn meanwhile:
  ## with one worker, the actor it waits for has no other. False off the pool,
  ## too deep, or with nothing queued.
  if meP1 == 0 or depth >= PoolNestMax: return false
  let n = takeReady()
  if n == nil: return false
  runTurn(n)
  true

proc tuckPoolDepth*(): int {.inline.} = depth
  ## Turns running on this thread, the innermost last (tuck_async keeps the
  ## slots, to answer reads of every one of them while it waits).

proc sleepWorker(w: ptr Worker) =
  ## ARM, THEN LOOK AGAIN: a pusher fences and reads `sleepers`, so either it
  ## sees this one asleep, or this look sees what it pushed.
  let loop = getEventLoop()
  acquire(idleLk)
  w.asleep = true
  discard atomicAddFetch(addr sleepers, 1, ATOMIC_SEQ_CST)
  fence()
  if anyQueued(w) or hasPending():
    w.asleep = false
    discard atomicSubFetch(addr sleepers, 1, ATOMIC_SEQ_CST)
    release(idleLk)
    return
  atomicStoreN(addr w.waits, loop.waiters.len > 0, ATOMIC_RELEASE)
  discard atomicSubFetch(addr gPoolBusy, 1, ATOMIC_SEQ_CST)
  # In its reactor, one way whether a task of its waits on a socket or timer
  # or not: its bell or that task ends the sleep.
  release(idleLk)
  {.cast(gcsafe).}: discard loop.runOnce(-1)
  acquire(idleLk)
  if w.asleep:                          # the reactor woke it, not a pusher
    w.asleep = false
    discard atomicSubFetch(addr sleepers, 1, ATOMIC_SEQ_CST)
  else:
    var b: byte
    discard read(w.bell[0], addr b, 1)
  discard atomicAddFetch(addr gPoolBusy, 1, ATOMIC_SEQ_CST)
  release(idleLk)

proc workerMain(i: int) {.thread.} =
  ## One worker, forever: turns, then its own tasks (what handlers started),
  ## the reactor now and then, a short spin, then sleep.
  meP1 = i + 1
  let w = workers[i]
  let loop = getEventLoop()
  loop.addBell(w.bell[0].int)
  tuckSlPut = putFrame
  tuckSlTake = takeFrame
  tuckSlAny = anyFrame
  var spin = SpinMin
  var steps: uint32
  while true:
    inc steps
    if (steps and 63) == 0 and loop.waiters.len > 0:
      {.cast(gcsafe).}: discard loop.runOnce(0)
    let n = takeReady()
    if n != nil:
      runTurn(n)
      continue
    if hasPending():
      {.cast(gcsafe).}: discard runNext()
      continue
    var found = false
    for _ in 1 .. spin:
      cpuRelax()
      if anyQueued(w):
        found = true
        break
    if found:
      spin = min(spin * 2, SpinMax)
      continue
    spin = max(spin div 2, SpinMin)
    if loop.waiters.len > 0:
      {.cast(gcsafe).}:
        if loop.runOnce(0): continue
    sleepWorker(w)

proc workerCount(): int =
  when TuckWorkers > 0: TuckWorkers
  else: max(1, int(sysconf(SC_NPROCESSORS_ONLN)))

proc tuckPoolStart*() =
  ## Start the workers, once, before the first actor is queued. Each counts
  ## as busy until it first sleeps.
  if started: return
  started = true
  initLock(idleLk)
  nWorkers = workerCount()
  workers = cast[ptr UncheckedArray[ptr Worker]](allocShared0(nWorkers * sizeof(pointer)))
  for i in 0 ..< nWorkers:
    workers[i] = cast[ptr Worker](allocShared0(sizeof(Worker)))
    discard pipe(workers[i].bell)
  discard atomicAddFetch(addr gPoolBusy, nWorkers, ATOMIC_SEQ_CST)
  for i in 0 ..< nWorkers: createThread(workers[i].thr, workerMain, i)

proc tuckPoolSpreadMain*() =
  ## Once the workers are started: the tasks main starts spread over them, and
  ## main runs theirs whenever it waits (a slot, an actor, the end of the
  ## program), as a worker does.
  gMainSpreads = true
  tuckSlPut = putFromMain
  tuckSlTake = takeFromMain
  tuckSlAny = anyFrame

proc tuckPoolEpoch*(): int {.inline.} = atomicLoadN(addr gPoolEpoch, ATOMIC_ACQUIRE)

proc tuckPoolIdle*(stopped: bool): bool =
  ## Nothing queued or running, every worker asleep, and none with a task
  ## waiting on its reactor (unless `stop()` was called, as in thread mode).
  if not started: return true
  if atomicLoadN(addr gPoolBusy, ATOMIC_SEQ_CST) != 0: return false
  if stopped: return true
  for i in 0 ..< nWorkers:
    if atomicLoadN(addr workers[i].waits, ATOMIC_ACQUIRE): return false
  true
