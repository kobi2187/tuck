# The M:N pool spike (#222): how actors should share N worker threads.
#
# Hand-written, outside the compiler, so the queue design can be measured
# before the runtime is built (README.md has the results). One binary per
# MODE, chosen at compile time as the real runtime does:
#
#   single   every actor on main's thread, a ready FIFO, no atomics
#   thread   one OS thread per actor: spin, then park on a condvar
#   poolA    N workers, ONE shared run queue under a lock
#   poolB    N workers, a queue per worker, an inject queue for main, stealing
#   poolBL   poolB plus a LIFO slot: the actor a turn just readied runs next
#            on the same worker, and the slot cannot be stolen
#
# THE ACTOR STATE MACHINE (pool modes), the thing the spike also checks:
#   send:        put the mail, fence, and if IDLE, CAS IDLE->QUEUED and push.
#   turn start:  QUEUED->RUNNING (only the popper holds QUEUED).
#   turn end:    mail left -> QUEUED and push again (fairness: at most K a turn);
#                none -> IDLE, fence, LOOK AGAIN, and if mail came, CAS
#                IDLE->QUEUED and push. The second look is EV-7's fix: a send
#                that read RUNNING relied on it.
# No NOTIFIED bit is needed: the look after IDLE covers a send that saw RUNNING.
import std/[atomics, locks, os, strutils, monotimes, times, cpuinfo]

const Mode {.strdefine.} = "poolA"
const TurnBudget {.intdefine.} = 64       ## messages per turn (TuckTurn's role)
const DelayNs {.intdefine.} = 0           ## S2: widen the end-of-turn window
const SpinMax = 4096
const SpinMin = 16

const IsPool = Mode in ["poolA", "poolB", "poolBL"]
const PerWorker = Mode in ["poolB", "poolBL"]
const Lifo = Mode == "poolBL"

{.passC: "-O2".}

proc fence() {.inline.} = atomicThreadFence(ATOMIC_SEQ_CST)

# --- a spinlock, as the runtime's mailbox has -----------------------------------
type SpinLock = object
  f: Atomic[bool]
proc lockIt(l: var SpinLock) {.inline.} =
  while l.f.exchange(true, moAcquire):
    while l.f.load(moRelaxed): cpuRelax()
proc unlockIt(l: var SpinLock) {.inline.} = l.f.store(false, moRelease)

# --- a mailbox: a growable ring of ints, MPSC under the spinlock ------------------
type Mailbox = object
  lock: SpinLock
  buf: ptr UncheckedArray[int]
  cap, head, len: int

proc put(m: var Mailbox, v: int) =
  when IsPool or Mode == "thread": m.lock.lockIt()
  if m.len == m.cap:
    let ncap = max(16, m.cap * 2)
    let nb = cast[ptr UncheckedArray[int]](allocShared(ncap * sizeof(int)))
    for i in 0 ..< m.len: nb[i] = m.buf[(m.head + i) and (m.cap - 1)]
    if m.buf != nil: deallocShared(m.buf)
    m.buf = nb; m.cap = ncap; m.head = 0
  m.buf[(m.head + m.len) and (m.cap - 1)] = v
  inc m.len
  when IsPool or Mode == "thread": m.lock.unlockIt()

proc take(m: var Mailbox, v: var int): bool =
  when IsPool or Mode == "thread": m.lock.lockIt()
  if m.len > 0:
    v = m.buf[m.head]
    m.head = (m.head + 1) and (m.cap - 1)
    dec m.len
    result = true
  when IsPool or Mode == "thread": m.lock.unlockIt()

proc hasMail(m: var Mailbox): bool =
  when IsPool or Mode == "thread": m.lock.lockIt()
  result = m.len > 0
  when IsPool or Mode == "thread": m.lock.unlockIt()

# --- actors ---------------------------------------------------------------------
const Idle = 0
const Queued = 1
const Running = 2

type
  Handler = proc (a: ptr Actor, msg: int) {.nimcall, gcsafe.}
  Actor = object
    mb: Mailbox
    state: Atomic[int]
    next: ptr Actor            ## intrusive link in whichever run queue holds it
    handler: Handler
    id: int
    queued: bool               ## single mode
    # thread mode
    parked: Atomic[int]
    lk: Lock
    cv: Cond
    pending: bool
    thr: Thread[ptr Actor]
    # what the benchmarks keep
    last, count, peer: int

var actors: seq[ptr Actor]
var act: ptr UncheckedArray[ptr Actor]   ## `actors`, for handlers on any thread
var stopAll: Atomic[bool]
var finished: Atomic[int]      ## what each benchmark counts towards "done"

proc newActor(h: Handler): ptr Actor =
  result = cast[ptr Actor](allocShared0(sizeof(Actor)))
  result.handler = h
  result.id = actors.len
  initLock(result.lk); initCond(result.cv)
  actors.add result

# --- run queues -------------------------------------------------------------------
type Fifo = object
  lock: SpinLock
  head, tail: ptr Actor
  n: int
proc push(q: var Fifo, a: ptr Actor) {.inline.} =
  q.lock.lockIt()
  a.next = nil
  if q.tail == nil: atomicStoreN(addr q.head, a, ATOMIC_RELAXED)
  else: q.tail.next = a
  q.tail = a
  inc q.n
  q.lock.unlockIt()
proc pop(q: var Fifo): ptr Actor {.inline.} =
  # Peek without the lock: a miss is only a later look. Atomic, because a plain
  # read racing the locked writes is a data race in C (ThreadSanitizer found it).
  if atomicLoadN(addr q.head, ATOMIC_RELAXED) == nil: return nil
  q.lock.lockIt()
  result = q.head
  if result != nil:
    atomicStoreN(addr q.head, result.next, ATOMIC_RELAXED)
    if q.head == nil: q.tail = nil
    dec q.n
  q.lock.unlockIt()

var workers = countProcessors()
var shared: Fifo                         ## poolA's one queue; poolB's inject queue
var locals: array[64, Fifo]              ## poolB: one per worker
var lifoSlot {.threadvar.}: ptr Actor
var me {.threadvar.}: int                ## worker index, -1 off the pool
var sleepers: Atomic[int]
var idleLk: Lock
var idleCv: Cond
var steals, wakes: Atomic[int]

proc wakeOne() {.inline.} =
  fence()
  if sleepers.load(moRelaxed) > 0:
    discard wakes.fetchAdd(1, moRelaxed)
    acquire(idleLk); signal(idleCv); release(idleLk)

proc pushReady(a: ptr Actor, fromTurn: bool) =
  ## `a` holds QUEUED: put it where a worker finds it.
  when PerWorker:
    if me >= 0:
      when Lifo:
        if fromTurn:
          let old = lifoSlot
          lifoSlot = a
          if old == nil: return          # nothing displaced: this worker runs it
          locals[me].push(old)
          wakeOne()
          return
      locals[me].push(a)
    else:
      shared.push(a)
  else:
    shared.push(a)
  wakeOne()

var takes {.threadvar.}: int
var lifoRun {.threadvar.}: int

proc takeReady(): ptr Actor =
  ## FAIRNESS, found by the `fair` run: a worker whose own queue never empties
  ## (an actor with a backlog goes back on it after every turn) would never
  ## read the inject queue, so what main sent waited for the backlog. Every
  ## 61st take reads the inject queue first, and the LIFO slot runs at most 3
  ## times in a row (two actors handing one message back and forth would keep
  ## it forever). Both numbers are Tokio's.
  inc takes
  when PerWorker:
    if takes mod 61 == 0:
      result = shared.pop()
      if result != nil: return
  when Lifo:
    if lifoSlot != nil:
      inc lifoRun
      if lifoRun <= 3:
        result = lifoSlot; lifoSlot = nil; return
      lifoRun = 0
      locals[me].push(lifoSlot)          # to the back, behind the others
      lifoSlot = nil
  when PerWorker:
    result = locals[me].pop()
    if result != nil: return
    result = shared.pop()
    if result != nil: return
    for k in 1 ..< workers:
      result = locals[(me + k) mod workers].pop()
      if result != nil:
        discard steals.fetchAdd(1, moRelaxed)
        return
  else:
    result = shared.pop()

# --- single mode ------------------------------------------------------------------
var ready: Fifo                          ## no lock is taken in single mode's use

# --- send -------------------------------------------------------------------------
proc wakeThread(a: ptr Actor)
proc send(a: ptr Actor, v: int) =
  a.mb.put(v)
  when IsPool:
    fence()
    if a.state.load(moRelaxed) == Idle:
      var expect = Idle
      if a.state.compareExchange(expect, Queued, moAcquireRelease, moRelaxed):
        pushReady(a, me >= 0)
  elif Mode == "single":
    if not a.queued:
      a.queued = true
      a.next = nil
      if ready.tail == nil: ready.head = a else: ready.tail.next = a
      ready.tail = a
  else:
    fence()
    if a.parked.load(moRelaxed) == 1: wakeThread(a)

# --- a turn (pool) ----------------------------------------------------------------
proc spinNs(ns: int) =
  let until = getMonoTime().ticks + ns
  while getMonoTime().ticks < until: cpuRelax()

proc runTurn(a: ptr Actor) =
  a.state.store(Running, moRelaxed)
  var n = 0
  var v: int
  while n < TurnBudget and a.mb.take(v):
    a.handler(a, v)
    inc n
  if a.mb.hasMail():
    a.state.store(Queued, moRelease)
    # To the back of the SHARED queue, behind whatever main sent: put on this
    # worker's own queue, a backlog would come round again before the inject
    # queue was ever read (the `fair` run, on one worker).
    shared.push(a)
    wakeOne()
    return
  # S2's hook widens THE window: between the last look at the mailbox and the
  # IDLE store, where a send reads RUNNING and leaves the waking to this turn.
  when DelayNs > 0: spinNs(DelayNs)
  a.state.store(Idle, moSequentiallyConsistent)
  fence()
  when defined(noRecheck): return       # the control: S2 must catch this
  if a.mb.hasMail():
    var expect = Idle
    if a.state.compareExchange(expect, Queued, moAcquireRelease, moRelaxed):
      pushReady(a, false)

proc worker(i: int) {.thread.} =
  me = i
  var budget = SpinMin
  while not stopAll.load(moRelaxed):
    var a = takeReady()
    if a == nil:
      for _ in 1 .. budget:
        cpuRelax()
        a = takeReady()
        if a != nil: break
      if a != nil: budget = min(budget * 2, SpinMax)
      else:
        budget = max(budget div 2, SpinMin)
        acquire(idleLk)
        discard sleepers.fetchAdd(1, moSequentiallyConsistent)
        fence()
        a = takeReady()                  # armed, then look again
        if a == nil and not stopAll.load(moRelaxed): wait(idleCv, idleLk)
        discard sleepers.fetchSub(1, moSequentiallyConsistent)
        release(idleLk)
        if a == nil: continue
    runTurn(a)

# --- thread mode --------------------------------------------------------------------
proc wakeThread(a: ptr Actor) =
  acquire(a.lk); a.pending = true; signal(a.cv); release(a.lk)

proc actorThread(a: ptr Actor) {.thread.} =
  var budget = SpinMin
  var v: int
  while not stopAll.load(moRelaxed):
    if a.mb.take(v):
      a.handler(a, v)
      continue
    var got = false
    for _ in 1 .. budget:
      cpuRelax()
      if a.mb.hasMail(): got = true; break
    if got: budget = min(budget * 2, SpinMax); continue
    budget = max(budget div 2, SpinMin)
    acquire(a.lk)
    a.parked.store(1, moSequentiallyConsistent)
    fence()
    if not a.mb.hasMail():
      while not a.pending and not stopAll.load(moRelaxed): wait(a.cv, a.lk)
    a.pending = false
    a.parked.store(0, moRelaxed)
    release(a.lk)

# --- starting, running, stopping ------------------------------------------------------
var pool: seq[Thread[int]]

proc start() =
  me = -1
  act = cast[ptr UncheckedArray[ptr Actor]](addr actors[0])
  stopAll.store(false)
  finished.store(0)
  when IsPool:
    initLock(idleLk); initCond(idleCv)
    pool.setLen(workers)
    for i in 0 ..< workers: createThread(pool[i], worker, i)
  elif Mode == "thread":
    for a in actors: createThread(a.thr, actorThread, a)

proc runUntil(target: int) =
  ## Main lends its thread (single) or waits (the others) until `finished`
  ## reaches `target`.
  when Mode == "single":
    while finished.load(moRelaxed) < target:
      let a = ready.head
      if a == nil: break
      ready.head = a.next
      if ready.head == nil: ready.tail = nil
      a.queued = false
      var n = 0
      var v: int
      while n < TurnBudget and a.mb.take(v):
        a.handler(a, v); inc n
      if a.mb.len > 0 and not a.queued:
        a.queued = true; a.next = nil
        if ready.tail == nil: ready.head = a else: ready.tail.next = a
        ready.tail = a
  else:
    var looks = 0
    while finished.load(moAcquire) < target:
      inc looks
      if looks > 1000: sleep(0) else: cpuRelax()

proc stop() =
  stopAll.store(true)
  when IsPool:
    acquire(idleLk); broadcast(idleCv); release(idleLk)
    joinThreads(pool)
    pool.setLen(0)
  elif Mode == "thread":
    for a in actors: wakeThread(a)
    for a in actors: joinThread(a.thr)
  for a in actors: deallocShared(a)
  actors.setLen(0)
  shared = Fifo()
  for i in 0 ..< locals.len: locals[i] = Fifo()
  ready = Fifo()

# --- work: what a handler computes, so a turn costs something -------------------------
var sink: Atomic[int]
proc work(n: int, seed: int): int {.inline.} =
  var x = uint64(seed) or 1
  for _ in 1 .. n:
    x = x xor (x shl 13); x = x xor (x shr 7); x = x xor (x shl 17)
  int(x and 0xffff)

# --- the benchmarks ---------------------------------------------------------------------
# PP: Savina ping-pong. One message in flight.
proc pingH(a: ptr Actor, n: int) {.nimcall, gcsafe.} =
  if n == 0: finished.store(1, moRelease) else: send(act[1], n)
proc pongH(a: ptr Actor, n: int) {.nimcall, gcsafe.} = send(act[0], n - 1)

proc pingpong(rounds: int): float =
  discard newActor(pingH); discard newActor(pongH)
  start()
  let t0 = getMonoTime()
  send(actors[0], rounds)
  runUntil(1)
  result = (getMonoTime() - t0).inMicroseconds.float / 1000
  stop()

# THR: Savina thread ring of 6. One message in flight, a hop per send.
proc ringH(a: ptr Actor, n: int) {.nimcall, gcsafe.} =
  if n == 0: finished.store(1, moRelease)
  else: send(act[(a.id + 1) mod 6], n - 1)

proc threadring(hops: int): float =
  for _ in 1 .. 6: discard newActor(ringH)
  start()
  let t0 = getMonoTime()
  send(actors[0], hops)
  runUntil(1)
  result = (getMonoTime() - t0).inMicroseconds.float / 1000
  stop()

# FAN: main sends M numbered messages round-robin to A actors, each a turn of
# CPU work. Checks per-actor order (each actor sees 1, 2, 3, ...) and that none
# is lost.
var orderBroken: Atomic[int]
var perActor: int
proc fanH(a: ptr Actor, n: int) {.nimcall, gcsafe.} =
  if n != a.last + 1: discard orderBroken.fetchAdd(1)
  a.last = n
  a.peer += work(400, n)                 # per actor: no line is shared
  inc a.count
  if a.count == perActor: discard finished.fetchAdd(1, moRelease)

proc fanout(nActors, perEach: int): float =
  perActor = perEach
  for _ in 1 .. nActors: discard newActor(fanH)
  start()
  let t0 = getMonoTime()
  for k in 1 .. perEach:
    for a in actors: send(a, k)
  runUntil(nActors)
  result = (getMonoTime() - t0).inMicroseconds.float / 1000
  stop()

# MESH: 64 actors, 256 tokens in flight, each hop a little work and a forward
# to another actor chosen from the token. Many messages, many readies, steals.
# A token carries its own hops left (high bits), so no counter is shared.
var meshWork = 0
proc meshH(a: ptr Actor, tok: int) {.nimcall, gcsafe.} =
  let left = tok shr 32
  let rnd = tok and 0xffffffff
  a.count += work(meshWork, rnd)        # kept: a.count is read by nothing, but stored
  if left == 0:
    discard finished.fetchAdd(1, moRelease); return
  let nxt = (rnd * 1103515245 + 12345) and 0x7fffffff
  send(act[nxt mod 64], ((left - 1) shl 32) or nxt)

proc mesh(totalHops: int): float =
  for _ in 1 .. 64: discard newActor(meshH)
  start()
  let t0 = getMonoTime()
  let each = totalHops div 256
  for t in 0 ..< 256: send(actors[t mod 64], (each shl 32) or (t * 7919 + 1))
  runUntil(256)
  result = (getMonoTime() - t0).inMicroseconds.float / 1000
  stop()

# FAIR: actor 0 holds a backlog of 10,000 heavy messages, sent first; then 100
# light actors get one message each. With turns of K messages, the light ones
# must finish long before the heavy one, even on ONE worker.
var heavyDoneAt, lightDoneAt: Atomic[int64]
var t0fair: int64
proc heavyH(a: ptr Actor, n: int) {.nimcall, gcsafe.} =
  a.peer += work(2000, n)
  inc a.count
  if a.count == 10_000:
    heavyDoneAt.store(getMonoTime().ticks - t0fair)
    discard finished.fetchAdd(1, moRelease)
var lightCount: Atomic[int]
proc lightH(a: ptr Actor, n: int) {.nimcall, gcsafe.} =
  if lightCount.fetchAdd(1, moAcquireRelease) == 99:
    lightDoneAt.store(getMonoTime().ticks - t0fair)
  discard finished.fetchAdd(1, moRelease)

proc fair() =
  discard newActor(heavyH)
  for _ in 1 .. 100: discard newActor(lightH)
  heavyDoneAt.store(0); lightDoneAt.store(0); lightCount.store(0)
  start()
  t0fair = getMonoTime().ticks
  for k in 1 .. 10_000: send(actors[0], k)
  for i in 1 .. 100: send(actors[i], i)
  runUntil(101)
  echo "fair: last light actor done at ", lightDoneAt.load div 1000, " us, heavy at ",
    heavyDoneAt.load div 1000, " us"
  stop()

proc median(xs: var seq[float]): float =
  for i in 0 ..< xs.len:
    for j in i + 1 ..< xs.len:
      if xs[j] < xs[i]: swap(xs[i], xs[j])
  xs[xs.len div 2]

proc bench(name: string, f: proc (): float) =
  var xs: seq[float]
  for _ in 1 .. 5: xs.add f()
  echo name, "\t", formatFloat(median(xs), ffDecimal, 1), " ms"

when isMainModule:
  let only = if paramCount() > 0: paramStr(1) else: ""
  if paramCount() > 1: workers = parseInt(paramStr(2))
  echo "# mode ", Mode, ", workers ", workers, ", turn ", TurnBudget
  if only in ["", "pp"]: bench("pp 40k", proc (): float = pingpong(40_000))
  if only in ["", "thr"]: bench("thr 60k", proc (): float = threadring(60_000))
  if only in ["", "fan16"]: bench("fan 16x2000", proc (): float = fanout(16, 2000))
  if only in ["", "fan256"]: bench("fan 256x125", proc (): float = fanout(256, 125))
  if only in ["", "mesh"]:
    meshWork = 0
    bench("mesh 64/256 200k, no work", proc (): float = mesh(200_000))
    meshWork = 400
    bench("mesh 64/256 200k, work", proc (): float = mesh(200_000))
  if only == "fair": fair()
  if only == "stress":
    # S2: many short turns racing many sends; a lost wakeup hangs `runUntil`.
    for round in 1 .. 200:
      discard fanout(32, 50)
    echo "stress: 200 rounds, order broken ", orderBroken.load
  if orderBroken.load != 0: echo "ORDER BROKEN: ", orderBroken.load
  when IsPool: echo "# steals ", steals.load, ", wakes ", wakes.load
