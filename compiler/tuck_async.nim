## The Tuck runtime — ONE cooperative runtime expressing Tuck's OWN model
## (actor singletons, tasks, waitUntil, scheduler helpers) over arsenal as the
## engine. Codegen targets THESE names only; arsenal (coroutines + reactor) is
## the swappable engine, never exposed. The Odin runtime mirrors this same API
## over its own minicoro binding (compiler/tuckrt/tuck_coro.odin).
##
## TASKS are always coroutines on main's thread. ACTORS depend on the build's
## `--actors:MODE` (compiler/actor_mode.nim), which arrives here as a define:
##
##   thread (default)  one OS thread per actor. Real parallelism; a send
##                     crosses a thread boundary, so the mailbox is locked and
##                     an idle actor parks on a condvar.
##   single            every actor a coroutine on this thread, exactly like a
##                     task. Nothing races, so the mailbox lock compiles away
##                     and no thread is ever created — but main is not a
##                     coroutine, so it must lend its thread to the scheduler
##                     at `waitUntil` and at exit, or nothing ever runs (#8).
##   batch             thread-per-actor, but a send fills a batch owned by
##                     the SENDING thread and the whole batch crosses at
##                     once. The lock and the wake are paid once per batch,
##                     so this keeps real parallelism at close to single
##                     mode's cost — at the price of a rule: every point
##                     where a thread stops making progress must flush first.
##
## Every exported entry point below carries both shapes under
## `when TuckActorsSingle`. Read them in pairs.
##
## Build note: async Tuck programs MUST compile with
##   --stackTrace:off --lineTrace:off
## (Nim's stack-walker corrupts the switched coroutine stack otherwise.)
## No --path is needed anymore: the engine is vendored in ./tuck_coro.

from std/posix import SocketHandle
import std/locks
import ./tuck_clock
import ./tuck_coro
import ./tuck_sl   # stackless frames (#216): their parking statements run here
import ./tuck_holders   # who is connected to a resource: an actor is, while it handles
when defined(tuckActorsPool):
  import ./tuck_pool   # `--actors:pool` (#222): the workers, and the frames they share
when defined(tuckLib):
  import ./tuck_gate, ./tuck_lib   # a library's: calls from any thread (#316)
  export tuckLibEnter, tuckLibLeave, tuckOnActor, tuckPerSide
  template tuckLibSide(): bool = not tuckOnActor()
    ## Does this thread share the library's scheduler? An actor on a thread of
    ## its own waits as it does in a program.
else:
  template tuckLibSide(): bool = false
import std/tables
import ./tuck_mem
import ./tuck_say   # tuckSay: stderr, logcat on Android, the console on metal

type
  TuckFd* = int | SocketHandle
    ## Anything the event loop can wait on: a raw fd or a socket handle.

proc threadLoop(): EventLoop =
  ## This thread's reactor, made on first use: an app calls a library from
  ## threads that never ran `tuckAsyncInit` (A351).
  getEventLoop()

const TuckStackSize* = 1024 * 1024
  ## Per-coroutine stack for tasks and actors. arsenal builds minicoro with
  ## MCO_USE_VMEM_ALLOCATOR (raw mmap), so this is a VIRTUAL reservation: only
  ## the pages a coroutine actually touches fault in (4KB at a time). A 1MB
  ## nominal stack therefore costs the same physical RAM as 128KB for shallow
  ## Tuck bodies — measured identical (40k coroutines: ~329MB RSS, 0.24M
  ## spawns/sec) — while removing the fixed-depth cap. Deep user recursion just
  ## faults more pages; it no longer overflows a small fixed stack.

proc tuckAsyncInit*() =
  ## Called once at the top of an async main, before spawning tasks.
  discard threadLoop()

proc tuckSpawn*(fn: proc() {.closure, gcsafe.}) =
  ## Launch a task as a coroutine on the scheduler.
  schedule(newCoroutine(fn, TuckStackSize))

proc tuckSpawnOwned*(fn: proc() {.closure, gcsafe.}) =
  ## `tuckSpawn` for a closure made by the CALLER'S OWN CALL of a helper, so
  ## its environment holds nothing but what that call captured: it is freed
  ## with the coroutine. (A closure written in a user's fn shares its frame's
  ## environment with every other closure there, and must never be freed.)
  let c = newCoroutine(fn, TuckStackSize)
  c.ownEntry()
  schedule(c)

proc inCoroutine*(): bool =
  ## Are we on a coroutine, or in the main context? Spelled as a predicate
  ## because --threads:on brings system.running(Thread) into scope, and a bare
  ## `running()` in a module that also sees `Thread` loses overload resolution
  ## to it — a confusing error far from the cause.
  running() != nil

proc tuckYield*() =
  ## Cooperative yield: reschedule this task and hand control back so other
  ## tasks make progress. The [io] yield point when there is no real fd yet.
  let self = running()
  if self != nil:
    schedule(self)
    coroYield()

proc tuckTurn*() =
  ## Ahead of a statement that may wait, in code on a stack of its own (`turns`).
  if inCoroutine() and takesTurn(): tuckYield()

# --- stackless: a statement that may park, on a helper stack (#216) ----------
# A stackless frame has no stack to park on, but the runtime's waiting calls
# (an fd read, a sleep, an offloaded file read, `on select`, a send into a
# full mailbox, `waitUntil`) park IN THE MIDDLE of their own code. So a stage
# hands such a statement to a WORKER: a pooled coroutine that runs it with
# the frame as its environment. The worker is resumed at once; a statement
# that never has to wait finishes there and the stage carries straight on,
# exactly as the stackful task would have. One that waits parks the worker
# through the ordinary reactor; the frame parks too, and the worker queues
# it when the statement is done. Same code as stackful runs, so the same
# semantics; a stack is only in use while a call actually waits.
type
  TuckSlWorker = object
    co: Coroutine
    body: proc (env: pointer) {.nimcall.}
    frame: ptr TuckFrameHdr
    done, parked: bool

when defined(tuckLib):
  tuckPerSide(slIdleWorkers, seq[ptr TuckSlWorker])        ## the library's, as the frames
else:
  var slIdleWorkers {.threadvar.}: seq[ptr TuckSlWorker]   ## per thread, as the frames

proc newSlWorker(): ptr TuckSlWorker =
  let w = create(TuckSlWorker)
  w.co = newCoroutine(proc () {.closure, gcsafe.} = ({.cast(gcsafe).}:
    while true:
      w.body(w.frame)
      w.done = true
      if w.parked: tuckSlReady(w.frame)   # the frame waited for this
      slIdleWorkers.add w
      coroYield()))                       # idle until the next statement
  w

proc tuckSlOnStack*(f: ptr TuckFrameHdr, next: TuckStageFn,
                    body: proc (env: pointer) {.nimcall.}): TuckHop =
  ## Run `body` (one statement of frame `f`) on a worker, then go on at
  ## `next`: at once if it finished, or once it is done waiting.
  f.stage = next
  let w = if slIdleWorkers.len > 0: slIdleWorkers.pop() else: newSlWorker()
  w.body = body
  w.frame = f
  w.done = false
  w.parked = false
  when defined(tuckLib):
    if tuckLibSide() and tuckGateOurs() == 0:    # a stack runs on the library's thread alone
      w.parked = true
      schedule(w.co)
      return tuckNoStep
  if takesTurn(): schedule(w.co)
  else:
    resume(w.co)
    if w.done: return TuckHop(fn: next, env: f)
  w.parked = true
  tuckNoStep

var gStopped = false
  ## `stop()` was called: tasks that still wait do not hold up the exit.

when defined(tuckActorsPool):
  var mainSpins {.threadvar.}: int

  proc mainLooksAgain(): bool =
    ## Main waits while its tasks run on the workers (tuckSpreadMain): true
    ## while one may still finish, running, queued or waiting on a worker's
    ## reactor. It spins a while, then sleeps a millisecond in its own reactor
    ## at a time, where its own waits are served meanwhile.
    ##
    ## The queues FIRST: a worker woken for a frame counts itself busy only
    ## once it is up, and one that took a frame already does.
    if not tuckSlAny() and tuckPoolIdle(gStopped): return false
    inc mainSpins
    if mainSpins < 256: cpuRelax()
    else:
      mainSpins = 0
      discard threadLoop().runOnce(1)
    true

  proc poolWaits(): bool =
    ## A wait under pool that is no deadlock: on a worker, the task is in
    ## flight on another (this one runs a turn meanwhile); on main, its tasks
    ## may be on the workers.
    if onPool():
      if not tuckPoolHelp(): cpuRelax()
      return true
    gMainSpreads and mainLooksAgain()

proc tuckSlAwaitMain*[T](s: ptr TuckSlot[T]): T =
  ## A fn that is not a frame (`main`) awaiting a stackless task: it lends
  ## its thread to the scheduler — frames, coroutines (the helper stacks of
  ## statements that wait) and the reactor — until the slot is done, the way
  ## awaitResult does for a coroutine task.
  while not tuckSlDoneYet(s):
    when defined(tuckLib):
      if tuckLibSide():
        tuckGiveWay()
        continue
    when defined(tuckActorsPool):
      # A pinned actor's handler, on its worker: the task may be on another
      # worker, or queued on this one, which runs it between this one's looks.
      if running() != nil:
        tuckYield()
        continue
    when not defined(tuckLib) or not defined(tuckActorsSingle):
      if runNext(): continue
      when defined(tuckActorsPool):
        if poolWaits(): continue
      if threadLoop().waiters.len == 0:
        if tuckSlDoneYet(s): break       # it ended while the workers were looked at
        quit "tuck: deadlock — an awaited task can never finish (stackless)"
      discard threadLoop().runOnce(1)
  tuckMove(s.value)

# --- waiting from main --------------------------------------------------------
# An [io] call may be made from ANY fn that declares the effect, not only from
# a task (ruled 2026-10-22). Main is not a coroutine, so it cannot park; it
# LENDS its thread to the scheduler instead — running ready tasks, the reactor
# and timers — until its own fd is ready, the way awaitResult already waits
# for a task's result. The other tasks keep running meanwhile: main accepting
# a connection that a task of the same program makes is the case that needs
# it. Before this, the wait raised "called outside coroutine".
import std/posix as tuckposix
import std/tables

when defined(tuckLib):
  proc waitOutside(p: var tuckposix.TPollfd, timeoutMs: int): bool =
    ## A caller waits on its own thread, outside the gate: the library's thread
    ## runs the tasks meanwhile.
    let start = tuckMonoNs()
    tuckLibLeave()
    while true:
      let spent = int((tuckMonoNs() - start) div 1_000_000)
      let left = if timeoutMs < 0: -1 else: max(0, timeoutMs - spent)
      let got = tuckposix.poll(addr p, 1, cint(left))
      if got >= 0 or errno != EINTR:      # a signal is no answer
        result = got > 0
        break
    tuckLibEnter()

# A WAIT ON A DESCRIPTOR, marked on the waiting stack. A close by this thread marks
# each wait on that number and wakes it: the kernel tells epoll nothing of a close.
# What was woken asks its own mark and leaves the number alone, which may be
# another connection's by then.
type FdWait = object
  fd: int
  closed: bool
  prev, next: ptr FdWait

var fdWaits {.threadvar.}: array[64, ptr FdWait]     ## by the number's low bits

proc beginWait(w: ptr FdWait, fd: int) =
  w.fd = fd
  w.next = fdWaits[fd and 63]
  if w.next != nil: w.next.prev = w
  fdWaits[fd and 63] = w

proc endWait(w: ptr FdWait) =
  if w.next != nil: w.next.prev = w.prev
  if w.prev != nil: w.prev.next = w.next
  else: fdWaits[w.fd and 63] = w.next

proc tuckCloseFd*(fd: int) =
  ## Closes `fd`, and wakes who waits on it in this thread.
  var w = fdWaits[fd and 63]
  while w != nil:
    if w.fd == fd: w.closed = true
    w = w.next
  wakeWaiter(globalEventLoop, fd)
  discard tuckposix.close(cint(fd))

proc tuckLendUntil(fd: int, events: cshort, timeoutMs: int,
                   w: ptr FdWait = nil): bool =
  ## Run the scheduler until `fd` has `events` (true) or `timeoutMs` passes
  ## (false; a negative timeout never passes).
  let start = tuckMonoNs()
  var p = tuckposix.TPollfd(fd: cint(fd), events: events)
  when defined(tuckLib):
    if tuckLibSide():
      if tuckSlDriving > 0: tuckSlCannotPark()
      return waitOutside(p, timeoutMs)
  while true:
    if w != nil and w.closed: return true
    p.revents = 0
    if tuckposix.poll(addr p, 1, 0) > 0: return true
    let spent = int((tuckMonoNs() - start) div 1_000_000)
    if timeoutMs >= 0 and spent >= timeoutMs: return false
    # A stackless frame cannot lend the thread: the frames that would make
    # this fd ready are queued behind it. Parking a frame on an fd is #216
    # phase 4; until then, stop and say so rather than hang.
    if tuckSlDriving > 0: tuckSlCannotPark()
    if runNext(): continue
    if threadLoop().waiters.len == 0:
      # Nothing else can make progress: just wait on the fd itself.
      p.revents = 0
      aboutToSleep()
      let left = if timeoutMs < 0: -1 else: timeoutMs - spent
      return tuckposix.poll(addr p, 1, cint(left)) > 0
    discard threadLoop().runOnce(1)

proc tuckReadyNow*(fd: TuckFd): bool =
  ## Would a read of `fd` find something, or its end, without waiting?
  var p = tuckposix.TPollfd(fd: cint(fd), events: tuckposix.POLLIN)
  tuckposix.poll(addr p, 1, 0) > 0

proc tuckAwaitRead*(fd: TuckFd): bool {.discardable.} =
  ## Suspend the current task until `fd` is readable (an [io] yield point).
  ## False: it was closed meanwhile.
  var w: FdWait
  beginWait(addr w, fd.int)
  if running() == nil: discard tuckLendUntil(fd.int, tuckposix.POLLIN, -1, addr w)
  else: threadLoop().waitForRead(fd)
  endWait(addr w)
  not w.closed

proc tuckAwaitWrite*(fd: TuckFd): bool {.discardable.} =
  ## Suspend the current task until `fd` is writable. False: it was closed.
  var w: FdWait
  beginWait(addr w, fd.int)
  if running() == nil: discard tuckLendUntil(fd.int, tuckposix.POLLOUT, -1, addr w)
  else: threadLoop().waitForWrite(fd)
  endWait(addr w)
  not w.closed

proc tuckAwaitReadWithin*(fd: TuckFd, timeoutMs: int, closed: var bool): bool =
  ## tuckAwaitReadOrTimeout, and whether `fd` was closed meanwhile, which ends
  ## the wait too.
  if tuckReadyNow(fd): return true
  var w: FdWait
  beginWait(addr w, fd.int)
  result = if running() == nil: tuckLendUntil(fd.int, tuckposix.POLLIN, timeoutMs, addr w)
           else: threadLoop().waitForReadOrTimeout(fd, timeoutMs)
  endWait(addr w)
  closed = w.closed

proc tuckAwaitReadOrTimeout*(fd: TuckFd, timeoutMs: int): bool =
  ## Suspend until `fd` is readable OR timeoutMs elapses. true = readable,
  ## false = timed out. The operation-timeout primitive (spec §9.3).
  var closed = false
  tuckAwaitReadWithin(fd, timeoutMs, closed)

proc tuckSleep*(ms: int) =
  ## Cooperative sleep: suspend this coroutine for `ms`, driven by the reactor.
  ## From main, the scheduler runs for the duration instead. None at all is no wait.
  if ms <= 0: return
  if running() == nil: discard tuckLendUntil(-1, 0, ms)
  else: threadLoop().waitTimer(ms)

import std/posix

# --- the offload seam -------------------------------------------------------
#
# ONE interface, three possible backings. A blocking operation cannot be made
# to yield: a regular file is always "ready" to epoll, so the reactor is
# structurally incapable of awaiting it. libuv answers this with a thread pool;
# this is the same answer at the smallest size that removes the hang.
#
#   inline      call straight through — freestanding/embedded, where there is
#               one bare-metal loop and no scheduler to starve
#   one thread  what this file implements — serialized, an honest ceiling
#   pool        later, when a benchmark shows serialization is the bottleneck
#
# The seam is deliberately expressible in C: a function pointer, an opaque
# argument, and a completion fd. Nothing in it is Nim-shaped. The long-run plan
# is one C implementation bound from both backends over the existing FFI, so
# the two backends share semantics by construction rather than by mirroring.
#
# THE CROSS-THREAD CONTRACT. Every runtime global here is a {.threadvar.}
# (globalEventLoop, globalScheduler, gActors) and tuck_coro's activeCoroutine is a raw
# ptr whose safety argument is single-threaded ownership. So the worker touches
# NONE of it:
#
#   The worker may touch only the request's own pointers, one libc/syscall,
#   and write() of one byte to the completion fd. It never calls running(),
#   schedule() or ready(), never allocates, and never dereferences a GC'd
#   string or seq.
#
# Everything crossing the boundary is caller-allocated and caller-freed. The
# parked coroutine's own stack keeps the request alive — it cannot proceed
# until the byte arrives, so there is no ownership question to resolve.

type
  BlockingFn* = proc(arg: pointer) {.nimcall, gcsafe.}
    ## The work itself. Runs on the blocking thread under the contract above.

  BlockingReq = object
    ## One unit of blocking work handed to the blocking thread: what to run, its
    ## argument, and the pipe to signal on completion. Caller-allocated.
    fn: BlockingFn
    arg: pointer
    doneFd: cint      ## write end of the caller's completion pipe

var
  gBlockingThread: Thread[void]
  gBlockingStarted = false
  gReqPipe: array[2, cint]   ## scheduler -> worker: one request at a time

proc blockingWorker() {.thread.} =
  ## Serve one request at a time, forever. Reads a whole BlockingReq off the
  ## request pipe (a pipe write of <= PIPE_BUF is atomic, so requests never
  ## interleave), runs it, then signals the caller's completion fd.
  while true:
    var req: BlockingReq
    let n = read(gReqPipe[0], addr req, sizeof(BlockingReq))
    if n != sizeof(BlockingReq): break   # pipe closed: the process is going down
    req.fn(req.arg)
    var b: byte = 1
    discard write(req.doneFd, addr b, 1)
    discard close(req.doneFd)

var signalsAwaited: bool

proc tuckAwaitSignals*() =
  ## The program takes signals as values (`sys::watchSignal`): emitted at the
  ## top of its entry, before any thread is started.
  signalsAwaited = true

template startedDeaf(start: untyped) =
  ## Run `start`, which starts a thread. The kernel gives a signal to any
  ## thread that does not block it, and there it would end the process: so in
  ## such a program the thread blocks them (A352), all but those a fault raises.
  ## It inherits the mask.
  if not signalsAwaited: start
  else:
    var all, had: tuckposix.Sigset
    discard tuckposix.sigemptyset(all)
    for n in 1.cint .. 31.cint:
      if n notin [tuckposix.SIGSEGV, tuckposix.SIGBUS, tuckposix.SIGFPE, tuckposix.SIGILL,
                  tuckposix.SIGTRAP, tuckposix.SIGABRT]:
        discard tuckposix.sigaddset(all, n)
    discard tuckposix.pthread_sigmask(tuckposix.SIG_BLOCK, all, had)
    start
    discard tuckposix.pthread_sigmask(tuckposix.SIG_SETMASK, had, all)

proc tuckSpreadMain*() =
  ## Before main runs, when none of its tasks reaches memory of main's thread:
  ## they spread over the workers, as a handler's do. Built without the pool,
  ## they take turns on main's thread, as before.
  when defined(tuckActorsPool):
    startedDeaf: tuckPoolStart()
    tuckPoolSpreadMain()

proc ensureBlockingThread() =
  ## Start the worker on first use. A program that never blocks never pays for
  ## a thread.
  if gBlockingStarted: return
  discard pipe(gReqPipe)
  startedDeaf: createThread(gBlockingThread, blockingWorker)
  gBlockingStarted = true

proc tuckSubmitBlocking*(fn: BlockingFn, arg: pointer) =
  ## Run `fn(arg)` off the scheduler thread and SUSPEND this coroutine until it
  ## finishes. The scheduler, the reactor, every other actor and every timer
  ## keep running meanwhile — which is the whole point.
  ##
  ## Called from the main context (no coroutine), this runs the work inline:
  ## there is nothing to yield to, and parking would deadlock.
  if not inCoroutine():
    when defined(tuckLib):
      if tuckLibSide(): tuckLibLeave()   # the caller's own thread blocks
    fn(arg)
    when defined(tuckLib):
      if tuckLibSide(): tuckLibEnter()
    return
  ensureBlockingThread()
  var done: array[2, cint]
  discard pipe(done)
  var req = BlockingReq(fn: fn, arg: arg, doneFd: done[1])
  discard write(gReqPipe[1], addr req, sizeof(BlockingReq))
  tuckAwaitRead(done[0].int)   # the reactor resumes us when the byte lands
  var b: byte = 0
  discard read(done[0], addr b, 1)
  discard close(done[0])

# --- a demo async source ----------------------------------------------------
# A REAL non-blocking source: a pipe whose write end is fed by a writer
# coroutine after `ms` (a reactor-driven sleep, no OS thread — that would fight
# the coroutine GC). So the read fd genuinely becomes readable at `ms`, and a
# task racing `read fd` against a `timeout N` sees the true winner: data if
# ms < N (read arm), timeout if ms > N. This exercises real suspend/resume:
# the coroutine parks on the fd, the reactor sees it ready, resumes it.

type TuckItimerspec {.importc: "struct itimerspec", header: "<sys/timerfd.h>".} = object
  it_interval, it_value: Timespec

proc timerfd_create(clock: cint, flags: cint): cint
  {.importc, header: "<sys/timerfd.h>".}
proc timerfd_settime(fd: cint, flags: cint, newValue, oldValue: ptr TuckItimerspec): cint
  {.importc, header: "<sys/timerfd.h>".}

proc openSource*(ms: int): tuple[fd: int] =
  ## A one-shot timerfd armed for `ms`: readable once the deadline passes, with
  ## nothing else running. Not a pipe fed by a helper coroutine — that helper
  ## held `tuckRun` open until it finished, so a program whose `timeout` had
  ## fired still did not exit until the abandoned source's deadline (A16).
  let tfd = timerfd_create(CLOCK_MONOTONIC.cint, 0)
  if tfd < 0: return (fd: -1)
  var spec: TuckItimerspec
  spec.it_value.tv_sec = posix.Time(ms div 1000)
  # an all-zero it_value DISARMS a timerfd; `ms: 0` means "ready now"
  spec.it_value.tv_nsec = clong(if ms <= 0: 1 else: (ms mod 1000) * 1_000_000)
  if timerfd_settime(tfd, 0, addr spec, nil) != 0:
    discard close(tfd)
    return (fd: -1)
  (fd: tfd.int)

proc tuckRun*() =
  ## Drive everything — scheduler + I/O reactor — until all tasks finish.
  ## Unifies arsenal's split scheduler/eventloop into one call.
  threadLoop().run()
  when defined(tuckActorsPool):
    # Main's tasks on the workers: theirs to finish, main's to wait for.
    while gMainSpreads:
      if runNext(): continue
      if not mainLooksAgain(): break
      if threadLoop().waiters.len > 0: threadLoop().run()


proc tuckStop*() =
  ## Ask the loop to return after the current pass, even if coroutines are
  ## still parked on fds.
  ##
  ## run() otherwise exits only when `waiters.len == 0`, so ONE coroutine
  ## parked on an fd that will never become readable keeps the process alive
  ## forever, spinning epoll_wait on an empty set. A server's accept loop is
  ## exactly that shape: it parks on the listening fd waiting for a client
  ## that may never arrive, and nothing else can end the program.
  ##
  ## Mirrors the Odin backend's tuckStop, which has always had this.
  gStopped = true
  threadLoop().stop()

# --- task results ---------------------------------------------------------
# A task returns a value. `let r = {args} fetch` schedules fetch with a result
# slot; reading r awaits that slot. A TuckResult holds the eventual value and
# a done flag; the spawned task writes it, the caller waits on it.

type
  TuckAsyncResult*[T] = ref object
    ## A task's eventual return value: the spawned task writes `value` and sets
    ## `done`; `awaitResult` waits for that.
    value*: T
    done*: bool

proc newAsyncResult*[T](): TuckAsyncResult[T] =
  ## An empty result slot, not yet done, for `spawnResult` to fill.
  TuckAsyncResult[T](done: false)

proc awaitResult*[T](slot: TuckAsyncResult[T]): T =
  ## Get a task's result. Inside a coroutine: yield until done. In the main
  ## (non-coroutine) context: drive the scheduler until done, then return.
  ## The slot was this await's alone: its value moves out and it is freed.
  when defined(tuckLib):
    if tuckLibSide():
      while not slot.done: tuckGiveWay()
  if running() != nil:
    while not slot.done: tuckYield()
  else:
    # The reactor is polled on EVERY step, not only when nothing is ready: a
    # task awaiting its own child yields in a loop, so something was always
    # ready, the timers never ran, and a child that slept was never woken
    # (audit C14: stackful hung; stackless parks the frame instead).
    while not slot.done:
      let ran = runNext()
      discard threadLoop().runOnce(if ran: 0 else: 1)
  result = tuckMove(slot.value)
  dealloc(cast[pointer](slot))

# A task is spawned with its arguments EVALUATED NOW and handed over: the
# rules moved or copied each one, so the job owns them, and the task's fn
# (which owns its parameters) drops them. One job record per spawn, freed when
# the task ends; the closure that runs it is made inside this proc, so its
# environment is this call's alone (`tuckSpawnOwned`). One overload per
# arity (0..6).

type
  TuckJob0 = object
    fn: proc() {.nimcall.}
  TuckResJob0[R] = object
    fn: proc(): R {.nimcall.}
    slot: TuckAsyncResult[R]     ## nil: nobody awaits; the value is dropped

proc tuckSpawnJob*(fn: proc() {.nimcall.}) =
  ## Spawn `fn` on its arguments.
  let job = create(TuckJob0)
  job.fn = fn
  tuckSpawnOwned(proc() {.closure, gcsafe.} = ({.cast(gcsafe).}:
    job.fn()
    dealloc(job)))

proc tuckSpawnResultJob*[R](slot: TuckAsyncResult[R], fn: proc(): R {.nimcall.}) =
  ## Spawn `fn` on its arguments, its return value landing in `slot` (nil: the
  ## value, which nobody awaits, is dropped).
  let job = create(TuckResJob0[R])
  job.fn = fn
  job.slot = slot
  tuckSpawnOwned(proc() {.closure, gcsafe.} = ({.cast(gcsafe).}:
    var r = job.fn()
    if job.slot == nil:
      tuckDrop(r)
    else:
      tuckStore(job.slot.value, r)
      job.slot.done = true
    dealloc(job)))

proc tuckSpawnJobDrop*[R](fn: proc(): R {.nimcall.}) =
  ## Spawn `fn` on its arguments; the value it returns is dropped.
  tuckSpawnResultJob(TuckAsyncResult[R](nil), fn)

type
  TuckJob1[A0] = object
    fn: proc(a0: A0) {.nimcall.}
    a0: A0
  TuckResJob1[R, A0] = object
    fn: proc(a0: A0): R {.nimcall.}
    slot: TuckAsyncResult[R]     ## nil: nobody awaits; the value is dropped
    a0: A0

proc tuckSpawnJob*[A0](fn: proc(a0: A0) {.nimcall.}, a0: A0) =
  ## Spawn `fn` on its arguments.
  let job = create(TuckJob1[A0])
  job.fn = fn
  copyMem(addr job.a0, unsafeAddr a0, sizeof(A0))
  tuckSpawnOwned(proc() {.closure, gcsafe.} = ({.cast(gcsafe).}:
    job.fn(job.a0)
    dealloc(job)))

proc tuckSpawnResultJob*[R, A0](slot: TuckAsyncResult[R], fn: proc(a0: A0): R {.nimcall.}, a0: A0) =
  ## Spawn `fn` on its arguments, its return value landing in `slot` (nil: the
  ## value, which nobody awaits, is dropped).
  let job = create(TuckResJob1[R, A0])
  job.fn = fn
  job.slot = slot
  copyMem(addr job.a0, unsafeAddr a0, sizeof(A0))
  tuckSpawnOwned(proc() {.closure, gcsafe.} = ({.cast(gcsafe).}:
    var r = job.fn(job.a0)
    if job.slot == nil:
      tuckDrop(r)
    else:
      tuckStore(job.slot.value, r)
      job.slot.done = true
    dealloc(job)))

proc tuckSpawnJobDrop*[R, A0](fn: proc(a0: A0): R {.nimcall.}, a0: A0) =
  ## Spawn `fn` on its arguments; the value it returns is dropped.
  tuckSpawnResultJob(TuckAsyncResult[R](nil), fn, a0)

type
  TuckJob2[A0, A1] = object
    fn: proc(a0: A0, a1: A1) {.nimcall.}
    a0: A0
    a1: A1
  TuckResJob2[R, A0, A1] = object
    fn: proc(a0: A0, a1: A1): R {.nimcall.}
    slot: TuckAsyncResult[R]     ## nil: nobody awaits; the value is dropped
    a0: A0
    a1: A1

proc tuckSpawnJob*[A0, A1](fn: proc(a0: A0, a1: A1) {.nimcall.}, a0: A0, a1: A1) =
  ## Spawn `fn` on its arguments.
  let job = create(TuckJob2[A0, A1])
  job.fn = fn
  copyMem(addr job.a0, unsafeAddr a0, sizeof(A0))
  copyMem(addr job.a1, unsafeAddr a1, sizeof(A1))
  tuckSpawnOwned(proc() {.closure, gcsafe.} = ({.cast(gcsafe).}:
    job.fn(job.a0, job.a1)
    dealloc(job)))

proc tuckSpawnResultJob*[R, A0, A1](slot: TuckAsyncResult[R], fn: proc(a0: A0, a1: A1): R {.nimcall.}, a0: A0, a1: A1) =
  ## Spawn `fn` on its arguments, its return value landing in `slot` (nil: the
  ## value, which nobody awaits, is dropped).
  let job = create(TuckResJob2[R, A0, A1])
  job.fn = fn
  job.slot = slot
  copyMem(addr job.a0, unsafeAddr a0, sizeof(A0))
  copyMem(addr job.a1, unsafeAddr a1, sizeof(A1))
  tuckSpawnOwned(proc() {.closure, gcsafe.} = ({.cast(gcsafe).}:
    var r = job.fn(job.a0, job.a1)
    if job.slot == nil:
      tuckDrop(r)
    else:
      tuckStore(job.slot.value, r)
      job.slot.done = true
    dealloc(job)))

proc tuckSpawnJobDrop*[R, A0, A1](fn: proc(a0: A0, a1: A1): R {.nimcall.}, a0: A0, a1: A1) =
  ## Spawn `fn` on its arguments; the value it returns is dropped.
  tuckSpawnResultJob(TuckAsyncResult[R](nil), fn, a0, a1)

type
  TuckJob3[A0, A1, A2] = object
    fn: proc(a0: A0, a1: A1, a2: A2) {.nimcall.}
    a0: A0
    a1: A1
    a2: A2
  TuckResJob3[R, A0, A1, A2] = object
    fn: proc(a0: A0, a1: A1, a2: A2): R {.nimcall.}
    slot: TuckAsyncResult[R]     ## nil: nobody awaits; the value is dropped
    a0: A0
    a1: A1
    a2: A2

proc tuckSpawnJob*[A0, A1, A2](fn: proc(a0: A0, a1: A1, a2: A2) {.nimcall.}, a0: A0, a1: A1, a2: A2) =
  ## Spawn `fn` on its arguments.
  let job = create(TuckJob3[A0, A1, A2])
  job.fn = fn
  copyMem(addr job.a0, unsafeAddr a0, sizeof(A0))
  copyMem(addr job.a1, unsafeAddr a1, sizeof(A1))
  copyMem(addr job.a2, unsafeAddr a2, sizeof(A2))
  tuckSpawnOwned(proc() {.closure, gcsafe.} = ({.cast(gcsafe).}:
    job.fn(job.a0, job.a1, job.a2)
    dealloc(job)))

proc tuckSpawnResultJob*[R, A0, A1, A2](slot: TuckAsyncResult[R], fn: proc(a0: A0, a1: A1, a2: A2): R {.nimcall.}, a0: A0, a1: A1, a2: A2) =
  ## Spawn `fn` on its arguments, its return value landing in `slot` (nil: the
  ## value, which nobody awaits, is dropped).
  let job = create(TuckResJob3[R, A0, A1, A2])
  job.fn = fn
  job.slot = slot
  copyMem(addr job.a0, unsafeAddr a0, sizeof(A0))
  copyMem(addr job.a1, unsafeAddr a1, sizeof(A1))
  copyMem(addr job.a2, unsafeAddr a2, sizeof(A2))
  tuckSpawnOwned(proc() {.closure, gcsafe.} = ({.cast(gcsafe).}:
    var r = job.fn(job.a0, job.a1, job.a2)
    if job.slot == nil:
      tuckDrop(r)
    else:
      tuckStore(job.slot.value, r)
      job.slot.done = true
    dealloc(job)))

proc tuckSpawnJobDrop*[R, A0, A1, A2](fn: proc(a0: A0, a1: A1, a2: A2): R {.nimcall.}, a0: A0, a1: A1, a2: A2) =
  ## Spawn `fn` on its arguments; the value it returns is dropped.
  tuckSpawnResultJob(TuckAsyncResult[R](nil), fn, a0, a1, a2)

type
  TuckJob4[A0, A1, A2, A3] = object
    fn: proc(a0: A0, a1: A1, a2: A2, a3: A3) {.nimcall.}
    a0: A0
    a1: A1
    a2: A2
    a3: A3
  TuckResJob4[R, A0, A1, A2, A3] = object
    fn: proc(a0: A0, a1: A1, a2: A2, a3: A3): R {.nimcall.}
    slot: TuckAsyncResult[R]     ## nil: nobody awaits; the value is dropped
    a0: A0
    a1: A1
    a2: A2
    a3: A3

proc tuckSpawnJob*[A0, A1, A2, A3](fn: proc(a0: A0, a1: A1, a2: A2, a3: A3) {.nimcall.}, a0: A0, a1: A1, a2: A2, a3: A3) =
  ## Spawn `fn` on its arguments.
  let job = create(TuckJob4[A0, A1, A2, A3])
  job.fn = fn
  copyMem(addr job.a0, unsafeAddr a0, sizeof(A0))
  copyMem(addr job.a1, unsafeAddr a1, sizeof(A1))
  copyMem(addr job.a2, unsafeAddr a2, sizeof(A2))
  copyMem(addr job.a3, unsafeAddr a3, sizeof(A3))
  tuckSpawnOwned(proc() {.closure, gcsafe.} = ({.cast(gcsafe).}:
    job.fn(job.a0, job.a1, job.a2, job.a3)
    dealloc(job)))

proc tuckSpawnResultJob*[R, A0, A1, A2, A3](slot: TuckAsyncResult[R], fn: proc(a0: A0, a1: A1, a2: A2, a3: A3): R {.nimcall.}, a0: A0, a1: A1, a2: A2, a3: A3) =
  ## Spawn `fn` on its arguments, its return value landing in `slot` (nil: the
  ## value, which nobody awaits, is dropped).
  let job = create(TuckResJob4[R, A0, A1, A2, A3])
  job.fn = fn
  job.slot = slot
  copyMem(addr job.a0, unsafeAddr a0, sizeof(A0))
  copyMem(addr job.a1, unsafeAddr a1, sizeof(A1))
  copyMem(addr job.a2, unsafeAddr a2, sizeof(A2))
  copyMem(addr job.a3, unsafeAddr a3, sizeof(A3))
  tuckSpawnOwned(proc() {.closure, gcsafe.} = ({.cast(gcsafe).}:
    var r = job.fn(job.a0, job.a1, job.a2, job.a3)
    if job.slot == nil:
      tuckDrop(r)
    else:
      tuckStore(job.slot.value, r)
      job.slot.done = true
    dealloc(job)))

proc tuckSpawnJobDrop*[R, A0, A1, A2, A3](fn: proc(a0: A0, a1: A1, a2: A2, a3: A3): R {.nimcall.}, a0: A0, a1: A1, a2: A2, a3: A3) =
  ## Spawn `fn` on its arguments; the value it returns is dropped.
  tuckSpawnResultJob(TuckAsyncResult[R](nil), fn, a0, a1, a2, a3)

type
  TuckJob5[A0, A1, A2, A3, A4] = object
    fn: proc(a0: A0, a1: A1, a2: A2, a3: A3, a4: A4) {.nimcall.}
    a0: A0
    a1: A1
    a2: A2
    a3: A3
    a4: A4
  TuckResJob5[R, A0, A1, A2, A3, A4] = object
    fn: proc(a0: A0, a1: A1, a2: A2, a3: A3, a4: A4): R {.nimcall.}
    slot: TuckAsyncResult[R]     ## nil: nobody awaits; the value is dropped
    a0: A0
    a1: A1
    a2: A2
    a3: A3
    a4: A4

proc tuckSpawnJob*[A0, A1, A2, A3, A4](fn: proc(a0: A0, a1: A1, a2: A2, a3: A3, a4: A4) {.nimcall.}, a0: A0, a1: A1, a2: A2, a3: A3, a4: A4) =
  ## Spawn `fn` on its arguments.
  let job = create(TuckJob5[A0, A1, A2, A3, A4])
  job.fn = fn
  copyMem(addr job.a0, unsafeAddr a0, sizeof(A0))
  copyMem(addr job.a1, unsafeAddr a1, sizeof(A1))
  copyMem(addr job.a2, unsafeAddr a2, sizeof(A2))
  copyMem(addr job.a3, unsafeAddr a3, sizeof(A3))
  copyMem(addr job.a4, unsafeAddr a4, sizeof(A4))
  tuckSpawnOwned(proc() {.closure, gcsafe.} = ({.cast(gcsafe).}:
    job.fn(job.a0, job.a1, job.a2, job.a3, job.a4)
    dealloc(job)))

proc tuckSpawnResultJob*[R, A0, A1, A2, A3, A4](slot: TuckAsyncResult[R], fn: proc(a0: A0, a1: A1, a2: A2, a3: A3, a4: A4): R {.nimcall.}, a0: A0, a1: A1, a2: A2, a3: A3, a4: A4) =
  ## Spawn `fn` on its arguments, its return value landing in `slot` (nil: the
  ## value, which nobody awaits, is dropped).
  let job = create(TuckResJob5[R, A0, A1, A2, A3, A4])
  job.fn = fn
  job.slot = slot
  copyMem(addr job.a0, unsafeAddr a0, sizeof(A0))
  copyMem(addr job.a1, unsafeAddr a1, sizeof(A1))
  copyMem(addr job.a2, unsafeAddr a2, sizeof(A2))
  copyMem(addr job.a3, unsafeAddr a3, sizeof(A3))
  copyMem(addr job.a4, unsafeAddr a4, sizeof(A4))
  tuckSpawnOwned(proc() {.closure, gcsafe.} = ({.cast(gcsafe).}:
    var r = job.fn(job.a0, job.a1, job.a2, job.a3, job.a4)
    if job.slot == nil:
      tuckDrop(r)
    else:
      tuckStore(job.slot.value, r)
      job.slot.done = true
    dealloc(job)))

proc tuckSpawnJobDrop*[R, A0, A1, A2, A3, A4](fn: proc(a0: A0, a1: A1, a2: A2, a3: A3, a4: A4): R {.nimcall.}, a0: A0, a1: A1, a2: A2, a3: A3, a4: A4) =
  ## Spawn `fn` on its arguments; the value it returns is dropped.
  tuckSpawnResultJob(TuckAsyncResult[R](nil), fn, a0, a1, a2, a3, a4)

type
  TuckJob6[A0, A1, A2, A3, A4, A5] = object
    fn: proc(a0: A0, a1: A1, a2: A2, a3: A3, a4: A4, a5: A5) {.nimcall.}
    a0: A0
    a1: A1
    a2: A2
    a3: A3
    a4: A4
    a5: A5
  TuckResJob6[R, A0, A1, A2, A3, A4, A5] = object
    fn: proc(a0: A0, a1: A1, a2: A2, a3: A3, a4: A4, a5: A5): R {.nimcall.}
    slot: TuckAsyncResult[R]     ## nil: nobody awaits; the value is dropped
    a0: A0
    a1: A1
    a2: A2
    a3: A3
    a4: A4
    a5: A5

proc tuckSpawnJob*[A0, A1, A2, A3, A4, A5](fn: proc(a0: A0, a1: A1, a2: A2, a3: A3, a4: A4, a5: A5) {.nimcall.}, a0: A0, a1: A1, a2: A2, a3: A3, a4: A4, a5: A5) =
  ## Spawn `fn` on its arguments.
  let job = create(TuckJob6[A0, A1, A2, A3, A4, A5])
  job.fn = fn
  copyMem(addr job.a0, unsafeAddr a0, sizeof(A0))
  copyMem(addr job.a1, unsafeAddr a1, sizeof(A1))
  copyMem(addr job.a2, unsafeAddr a2, sizeof(A2))
  copyMem(addr job.a3, unsafeAddr a3, sizeof(A3))
  copyMem(addr job.a4, unsafeAddr a4, sizeof(A4))
  copyMem(addr job.a5, unsafeAddr a5, sizeof(A5))
  tuckSpawnOwned(proc() {.closure, gcsafe.} = ({.cast(gcsafe).}:
    job.fn(job.a0, job.a1, job.a2, job.a3, job.a4, job.a5)
    dealloc(job)))

proc tuckSpawnResultJob*[R, A0, A1, A2, A3, A4, A5](slot: TuckAsyncResult[R], fn: proc(a0: A0, a1: A1, a2: A2, a3: A3, a4: A4, a5: A5): R {.nimcall.}, a0: A0, a1: A1, a2: A2, a3: A3, a4: A4, a5: A5) =
  ## Spawn `fn` on its arguments, its return value landing in `slot` (nil: the
  ## value, which nobody awaits, is dropped).
  let job = create(TuckResJob6[R, A0, A1, A2, A3, A4, A5])
  job.fn = fn
  job.slot = slot
  copyMem(addr job.a0, unsafeAddr a0, sizeof(A0))
  copyMem(addr job.a1, unsafeAddr a1, sizeof(A1))
  copyMem(addr job.a2, unsafeAddr a2, sizeof(A2))
  copyMem(addr job.a3, unsafeAddr a3, sizeof(A3))
  copyMem(addr job.a4, unsafeAddr a4, sizeof(A4))
  copyMem(addr job.a5, unsafeAddr a5, sizeof(A5))
  tuckSpawnOwned(proc() {.closure, gcsafe.} = ({.cast(gcsafe).}:
    var r = job.fn(job.a0, job.a1, job.a2, job.a3, job.a4, job.a5)
    if job.slot == nil:
      tuckDrop(r)
    else:
      tuckStore(job.slot.value, r)
      job.slot.done = true
    dealloc(job)))

proc tuckSpawnJobDrop*[R, A0, A1, A2, A3, A4, A5](fn: proc(a0: A0, a1: A1, a2: A2, a3: A3, a4: A4, a5: A5): R {.nimcall.}, a0: A0, a1: A1, a2: A2, a3: A3, a4: A4, a5: A5) =
  ## Spawn `fn` on its arguments; the value it returns is dropped.
  tuckSpawnResultJob(TuckAsyncResult[R](nil), fn, a0, a1, a2, a3, a4, a5)

# --- actor runtime (spec §9) ----------------------------------------------
# An actor is a SINGLETON coroutine that loops: drain its mailbox, and when
# there is nothing to do, yield so other actors/tasks run. A send wakes the
# actor by rescheduling its coroutine. That is `--actors:single`: all
# cooperative on one thread, no locks, no OS thread. The default `thread` mode
# (and `batch`) give each actor an OS thread instead — see the mode table at
# the top of this file. `waitUntil` (main side) drives the scheduler until a
# predicate over public actor state holds.

type DrainProc* = proc(): bool {.gcsafe.}   # drain my mailbox; did I work?
  ## An actor's drain step, generated per actor: handle the messages waiting
  ## in its mailbox and report whether there were any.

const TuckActorsSingle* = defined(tuckActorsSingle)
  ## `--actors:single` (compiler/actor_mode.nim). Set by `tuck build` as
  ## `-d:tuckActorsSingle`, so the mode is a COMPILE-TIME fact for the whole
  ## program rather than a branch taken at run time. What that buys is the
  ## point of the mode: no thread is created, no condvar is waited on, and
  ## the mailbox's lock compiles to nothing (see tuck_rt.MailboxLock). A mode
  ## whose costs you still pay is not the mode you asked for.
  ##
  ## Every exported entry point below has both shapes. Read them in pairs:
  ## the `when TuckActorsSingle` arm is a coroutine on main's thread, the
  ## other is an OS thread of its own.

const TuckActorsPool* = defined(tuckActorsPool)
  ## `--actors:pool` (#222): a pure actor runs in turns on N worker threads
  ## (tuck_pool); an impure one is pinned to one of them, in a coroutine.

const TuckTestParkDelayMs* {.intdefine.} = 0
  ## See the test hook in actorMain. Never set in a real build.

const TuckActorsBatch* = defined(tuckActorsBatch)
  ## `--actors:batch`. Thread-per-actor as usual, but a `send` writes into a
  ## batch owned by the SENDING thread and the whole batch is handed over at
  ## once (tuck_rt). Everything below that concerns threads applies unchanged;
  ## what this adds is a rule.
  ##
  ## THE RULE: a message sitting in an unflushed batch is a deadlock, not a
  ## delay. So every point where this thread is about to stop making progress
  ## must flush first — before parking, before waiting on a predicate, and at
  ## exit. `tuckFlushStaged` below is that call, and the hook list under it is
  ## how a layer that cannot see the mailbox types reaches them anyway.

type
  FlushHook* = object
    ## One staging buffer's "hand over whatever you are holding". Registered
    ## by tuck_rt on first use, because the staging is a threadvar inside a
    ## generic and therefore has no name anything else can reach.
    ##
    ## Returns whether it actually handed anything over, which decides
    ## whether the wake below is needed at all.
    flush*: proc(p: pointer): bool {.nimcall, gcsafe.}
    flushDue*: proc(p: pointer): bool {.nimcall, gcsafe.}
      ## ...and the same, but only if the batch's DEADLINE has passed.
      ##
      ## `--batch-timeout` promises a batch crosses within N ms of opening.
      ## It was kept only for a mailbox that kept RECEIVING sends, because
      ## the deadline was tested inside `enqueue` for the mailbox being sent
      ## to — so a thread that staged for A and then only ever sent to B
      ## never tested A's deadline again. Exactly the mailbox that needs the
      ## timeout is the one that never got it. See tuckFlushDueStaged.
    data*: pointer

when defined(tuckLib): tuckPerSide(gFlushHooks, seq[FlushHook])
else:
  var gFlushHooks {.threadvar.}: seq[FlushHook]
# Per THREAD: each thread flushes only what it staged, which is why staging
# needs no lock of its own. (A library's callers share, under its gate.)

proc tuckRegisterFlush*(flush: proc(p: pointer): bool {.nimcall, gcsafe.},
                        flushDue: proc(p: pointer): bool {.nimcall, gcsafe.},
                        data: pointer) =
  ## Called once per (thread, actor) the first time that thread stages for
  ## that actor.
  gFlushHooks.add FlushHook(flush: flush, flushDue: flushDue, data: data)


const
  ActorSpinMax* {.intdefine.} = 4096
    ## The most an actor will re-check its mailbox before parking.
  ActorSpinMin* {.intdefine.} = 16
    ## The least. Not zero: the budget has to stay big enough to notice that
    ## spinning has started paying again, or an actor that once went quiet
    ## could never earn its budget back.

# THE SPIN IS ADAPTIVE, and it has to be. A fixed budget is two different
# bets on two different workloads, and it cannot win both:
#
#   saturated actor   spinning always pays — the next message is already on
#                     its way, and parking would buy a futex round trip.
#   idle actor        spinning never pays, and the cost is not small.
#                     Measured, 8 mostly-idle actors at a 200us send gap: a
#                     fixed 2000-iteration spin burned 1.38 cores against
#                     0.37 for parking immediately — 3.7x the CPU to save
#                     12% of wall time. That is the exact "hundreds of light
#                     actors cost more than they return" pathology.
#
# So the budget is earned: doubled whenever a spin finds work, halved
# whenever it does not. A busy actor reaches ActorSpinMax and keeps its
# throughput; a quiet one decays to ActorSpinMin within a few parks and costs
# what parking costs (measured back down to 0.37 cores). The saturated case
# pays 8-11% for this against a fixed budget, which is the right side of the
# trade for a runtime that does not know the workload in advance.

# ONE OS THREAD PER ACTOR (ruled 2026-09-18).
#
# An actor is a daemon, and a daemon that only runs when `main` happens to
# yield is not one. Under the previous design every actor was a coroutine on
# main's thread, and main is NOT a coroutine — the emitted entry is a plain
# `quit(tuck_main())` — so nothing ever resumed them. `send` enqueued into a
# mailbox nobody drained, and a program without `scheduler::waitUntil` did
# nothing at all (#8). `waitUntil` was never a wait: it is
# `while not pred(): pumpOnce()`, i.e. main lending its thread to the
# scheduler, which is a workaround for the missing thread wearing the clothes
# of a synchronisation primitive.
#
# The runtime was already built for this. Every runtime global here is a
# {.threadvar.} — see THE CROSS-THREAD CONTRACT above — so a thread that calls
# tuckAsyncInit() gets its OWN scheduler and reactor, and the Mailbox has
# carried a Lock from the start with the comment "sends come from other
# threads". Nothing was missing but the thread.
#
# Tasks are unchanged: they stay coroutines on main's thread, where `[io]`
# means a cooperative yield. So the two constructs now differ in more than
# lifetime, which is the point — an actor is a service, a task is a job.
type
  Waiter = object
    ## One client waiting on one condition of one actor.
    ##
    ## The predicate is evaluated ON THE ACTOR'S THREAD, where the state is
    ## settled and unshared — so there is no external read to synchronise and
    ## no snapshot to be stale. Ada's protected-object entry barriers are the
    ## same construct for the same reason.
    pred: proc(): bool {.gcsafe.}
    doneFd: cint        ## one byte written when the predicate holds

  ActorSlot = object
    ## One actor's scheduling state: its drain proc, the lock/condition it
    ## sleeps on (thread mode), its coroutine (single mode), and the predicates
    ## clients are waiting on.
    frame: TuckFrameHdr ## FIRST, so the slot IS the frame: single mode under
                        ## stackless runs a pure actor as one (#216), driven
                        ## by actorFrameStage with no coroutine and no stack
    holder: uint32      ## the actor as a holder of resources, once it has one
    pooled: bool        ## --actors:pool: it runs in turns on the workers, and
                        ## `node` is all of its scheduling state
    when TuckActorsPool:
      node: PoolNode
    drain: DrainProc
    lock: Lock
    cond: Cond
    pending: bool       ## a send arrived; guarded by `lock`
    working: bool       ## draining right now, or woken and about to; `lock`
    parked: int         ## 1 while this actor is asleep on `cond`. ATOMIC, and
                        ## read without the lock: it is the whole fast path of
                        ## a send, so it must not be a global anything —
                        ## per-actor, so senders to different actors never
                        ## share the line.
    waiters: seq[ptr Waiter]   ## predicates handed over; guarded by `lock`
    testing: seq[ptr Waiter]   ## those taken up; the actor's thread only
    # A predicate may read SEVERAL actors (#221). It runs on the one it was
    # handed to, so the others tell that one when they change.
    name: string        ## the actor's name, when some predicate reads it
    watchers: seq[ptr ActorSlot]  ## who to wake after each message, one entry
                        ## per wait; guarded by gSlotsLock
    watchNew: bool      ## a watcher came since the last pass; gSlotsLock
    # What its handlers started runs here too (#339), and while such a task
    # waits, so must the actor: for the reactor, where `bell` wakes it.
    napping: bool       ## asleep in the reactor, not on `cond`; `lock`
    hasTasks: bool      ## some task waits, as of the last park; `lock`
    bell: array[2, cint]  ## a pipe, made for the first nap
    thr: Thread[ptr ActorSlot]
    co: Coroutine       ## single mode only: this actor's coroutine. A raw
                        ## ptr, so it is safe in allocShared'd memory.
    queued: bool        ## single mode only: already in the ready queue, so a
                        ## send does not enqueue it a second time. One thread,
                        ## so no atomic.
    # The liveness channel (`Actor.pingUs` / `Actor.alive`). It is NOT a
    # message: a probe is a word in the slot, so it passes whatever waits in
    # the mailbox and runs no handler.
    probe: int          ## the last probe id handed out; ATOMIC, written by
                        ## clients (fetch-add), read by the actor
    answered: int       ## the actor's own copy of the last id it answered, so
                        ## the per-message check is one load of `probe` and one
                        ## compare against a plain field only the actor touches
    ackId: int          ## ATOMIC: `answered`, published for the clients
    ackAt: int64        ## ATOMIC: the ACTOR'S clock (ns) at that answer. Read
                        ## here and nowhere on the message path.
    asks: ptr ActorAsk  ## ATOMIC: the reads waiting for an answer (tuckAsk),
                        ## newest first. Clients push, the actor takes all.

  ActorAsk = object
    ## One read of an actor's field from outside it, on the reader's stack
    ## until `done`.
    next: ptr ActorAsk
    run: proc(ask: pointer) {.nimcall, gcsafe.}   ## make the copy
    done: bool          ## ATOMIC: the last thing the actor writes here

var gMySlot {.threadvar.}: ptr ActorSlot
  ## The slot this thread serves, so the emitted drain can reach its waiters
  ## without carrying the slot through every generated proc. A threadvar, so
  ## each actor thread sees only its own.

proc servedSlot(): ptr ActorSlot {.inline.} =
  ## The actor the running code serves. Under pool, a pinned actor's handlers
  ## run in a coroutine of its own, which its worker resumes between other
  ## actors' turns: the coroutine names its actor.
  when TuckActorsPool:
    let co = running()
    if co != nil and co.owner != nil: return cast[ptr ActorSlot](co.owner)
  gMySlot

var gActorSlots: seq[ptr ActorSlot]   ## SHARED, not a threadvar: tuckDrainActors
                                      ## has to reach every actor at exit
var gSlotsLock: Lock
var gSlotsReady = false

var gHandling {.threadvar.}: bool
  ## Is this thread's actor inside a handler? A task it started may wait for
  ## room in its mailbox; the handler, which would make the room, may not.

when defined(tuckLib) and not TuckActorsSingle:
  var gRoomWanted: bool
    ## ATOMIC: a sender inside the library waits for room in some mailbox.

  proc tellLibrary() {.inline.} = tuckGateChanged()
    ## What this actor just did, a thread inside the library may be waiting for.
  proc tellOfRoom() {.inline.} =
    if atomicLoadN(addr gRoomWanted, ATOMIC_RELAXED) and
        atomicExchangeN(addr gRoomWanted, false, ATOMIC_ACQ_REL): tellLibrary()
else:
  template tellLibrary() = discard
  template tellOfRoom() = discard

proc wakeHeld(slot: ptr ActorSlot) {.inline.} =
  ## Wake an actor whose lock the caller holds, from whichever sleep it is in.
  slot.pending = true
  if slot.napping:
    slot.napping = false          # one ring a nap
    var b: byte = 1
    discard write(slot.bell[1], addr b, 1)
  else: signal(slot.cond)

proc wakeSlot(slot: ptr ActorSlot) {.inline.} =
  ## Marks the actor pending and wakes it, so a parked actor drains. A pooled
  ## one is queued for a turn instead.
  when TuckActorsPool:
    if slot.pooled:
      tuckPoolPoke(addr slot.node)
      return
  acquire(slot.lock)
  wakeHeld(slot)
  release(slot.lock)

proc wakeAllParked() {.gcsafe.} = ({.cast(gcsafe).}:
  ## Wake every actor that is asleep. Used ONLY after a flush point handed
  ## something over — see tuckFlushStaged.
  ##
  ## Walks the list in place rather than copying it: this runs on an actor's
  ## own thread, where copying a shared seq is the GC-unsafe thing. Lock
  ## order is gSlotsLock then the slot's own, matching tuckDrainActors.
  acquire(gSlotsLock)
  for s in gActorSlots:
    if atomicLoadN(addr s.parked, ATOMIC_ACQUIRE) != 0: wakeSlot(s)
  release(gSlotsLock))

proc tuckFlushStaged*() {.gcsafe.} = ({.cast(gcsafe).}:
  ## Hand over every batch this thread is holding, then make sure someone is
  ## awake to drain them.
  ##
  ## THE WAKE IS THE WHOLE REASON THIS IS NOT JUST A LOOP. An ordinary send
  ## is followed by the `tuckNotifySend` codegen emits, so a handover
  ## triggered by the batch filling up is already announced. A handover
  ## triggered HERE has no send behind it — the sends happened earlier and
  ## their notifies found the mailbox empty — so without this the batch lands
  ## in a mailbox whose actor is asleep and stays there. Found the honest
  ## way: an actor forwarding to a second actor printed nothing at all.
  ##
  ## Broadcast rather than targeted because a staging buffer does not know
  ## its actor's slot, and this runs once per park, not once per send. It is
  ## skipped entirely when nothing was staged, which is the common case.
  var handedOver = false
  for h in gFlushHooks:
    if h.flush(h.data): handedOver = true
  if handedOver: wakeAllParked())

when TuckActorsBatch: beforeSleep = proc () {.nimcall, gcsafe.} = tuckFlushStaged()

proc tuckFlushDueStaged*() {.gcsafe.} = ({.cast(gcsafe).}:
  ## Hand over every batch of THIS THREAD'S whose deadline has passed.
  ##
  ## The deadline has to be swept across the thread rather than tested on
  ## the mailbox being sent to, because the batch that needs it is by
  ## definition the one nobody is sending to any more:
  ##
  ##     Shard0 send start {n: 0}    # staged, 1 message, then abandoned
  ##     ...
  ##     Gateway send edit {...}     # x100000, and only Gateway's deadline
  ##                                 # was ever tested
  ##
  ## Measured before this existed: 300 000 sends to a second actor, and a
  ## 1 ms batch sitting unflushed for every one of them. Thread mode
  ## delivered it during the loop; batch mode did not deliver it at all
  ## until the sender parked. In `world_server` that is four `start`
  ## messages arriving behind the edits they were meant to precede, and a
  ## shard indexing a record whose seqs were still empty.
  ##
  ## Cheap enough for the send path: the list holds one entry per (thread,
  ## actor), an entry with nothing staged returns without reading the clock,
  ## and `enqueue` only calls this once every TuckBatchCheckEvery sends.
  var handedOver = false
  for h in gFlushHooks:
    if h.flushDue(h.data): handedOver = true
  if handedOver: wakeAllParked())

proc tuckPeeked*() {.inline.} =
  ## Ahead of a look at a number of an actor's, which its thread may change at
  ## any time: the C compiler may keep no copy of it from one look to the next
  ## (#367). A loop that waits for one sends nothing meanwhile, so this looks
  ## at the deadline of what is staged.
  {.emit: "__asm__ volatile(\"\" ::: \"memory\");".}
  when TuckActorsBatch: tuckFlushDueStaged()

template tuckWordAs[T](p: ptr T, op: untyped): untyped =
  ## `op` on `p` as the integer of T's size: the atomics take no float or enum.
  when sizeof(T) == 8: op(cast[ptr int64](p))
  elif sizeof(T) == 4: op(cast[ptr int32](p))
  elif sizeof(T) == 2: op(cast[ptr int16](p))
  elif sizeof(T) == 1: op(cast[ptr int8](p))
  else: {.error: "tuck: an atomic look at a value wider than a word (#424)".}

proc tuckPeek*[T](x: T): T {.inline.} =
  ## A look at a length, which has no address of its own.
  tuckPeeked()
  x

proc tuckPeekAt*[T](p: ptr T): T {.inline.} =
  ## A look at a field: an atomic load, as the owner's store to it is atomic
  ## (tuckPoke), so the two are no data race (#424). Relaxed: on x86-64 and
  ## ARM64 the plain load it was.
  tuckPeeked()
  template load(q): untyped = cast[T](atomicLoadN(q, ATOMIC_RELAXED))
  tuckWordAs(p, load)

proc tuckPoke*[T](x: var T, v: T) {.inline.} =
  ## An actor's store to a field another thread reads directly (#424): atomic,
  ## as that read is, so the two are no data race. Relaxed: on x86-64 and ARM64
  ## the plain store it was.
  template store(q): untyped = atomicStoreN(q, cast[typeof(q[])](v), ATOMIC_RELAXED)
  tuckWordAs(addr x, store)

# A COROUTINE NEVER MIGRATES BETWEEN THREADS, and that is now load-bearing.
#
# minicoro is multithread-safe (`mco_current_co` is MCO_THREAD_LOCAL and we do
# not define MCO_NO_MULTITHREAD), so two actor threads cannot stomp each
# other's current-coroutine. But minicoro's own documentation warns that a
# compiler may cache the ADDRESS of a thread-local, which goes stale if a
# coroutine resumes on a different thread — and this runtime reads threadvars
# (globalEventLoop, globalScheduler, activeCoroutine) inside coroutine code constantly.
#
# Nothing migrates today: an actor's coroutines are created and resumed only on
# that actor's thread, main's tasks only on main's. There is no work stealing
# and no coroutine hand-off. If either is ever added, this is what breaks, and
# it will break as corruption rather than as a compile error.
proc checkWaiters(slot: ptr ActorSlot) =
  ## Evaluate every registered predicate and wake whoever is satisfied.
  ## ALWAYS called on the actor's own thread.
  ##
  ## The length check first is the "free when unused" property: an actor that
  ## nobody waits on pays one comparison per message, not a predicate call.
  ##
  ## The predicates run with no lock held: one may read another actor's
  ## text and wait for it (tuckAsk), and that actor may be taking this lock to
  ## say that it changed (wakeWatchers).
  if slot.waiters.len > 0:
    acquire(slot.lock)
    for w in slot.waiters: tuckPush(slot.testing, w)
    slot.waiters.setLen 0
    release(slot.lock)
  if slot.testing.len == 0: return
  var woken: seq[ptr Waiter]
  var kept = 0
  for i in 0 ..< slot.testing.len:
    let w = slot.testing[i]
    if w.pred(): tuckPush(woken, w)
    else:
      slot.testing[kept] = w
      inc kept
  if woken.len == 0: return
  slot.testing.setLen kept
  # Written OUTSIDE the lock: the waiter wakes immediately and must not
  # contend with the actor for a lock it is about to stop caring about.
  for w in woken:
    var b: byte = 1
    # The fd first: the waiter frees `w` the moment the byte lands.
    let fd = w.doneFd
    discard write(fd, addr b, 1)
    discard close(fd)
  tellLibrary()
  tuckDrop(woken)

proc wakeWatchers(slot: ptr ActorSlot) =
  ## This actor's state changed, and a predicate handed to another actor reads
  ## it: have that actor test the predicate again. The lock taken here is what
  ## makes the change visible to it, so whichever actor changes last, a test
  ## that sees every change follows. Nobody watching costs one compare.
  if slot.watchers.len == 0: return
  acquire(gSlotsLock)
  slot.watchNew = false
  for home in slot.watchers: wakeSlot(home)
  release(gSlotsLock)

proc isWatched(slot: ptr ActorSlot, names: openArray[string]): bool =
  ## Does a predicate reading the actors `names` read this one? `*` is a
  ## predicate the compiler could not see into: it may read any.
  names.len > 0 and (names[0] == "*" or slot.name in names)

proc watchOthers(home: ptr ActorSlot, names: openArray[string]) =
  ## Register `home` with every other actor its new predicate reads. Each then
  ## makes one pass, so a change it made while this was happening counts.
  if names.len == 0: return
  acquire(gSlotsLock)
  for s in gActorSlots:
    if s == home or not s.isWatched(names): continue
    tuckPush(s.watchers, home)
    s.watchNew = true
    wakeSlot(s)
  release(gSlotsLock)

proc unwatchOthers(home: ptr ActorSlot, names: openArray[string]) =
  ## The wait is over: take back the entries `watchOthers` made, one each.
  if names.len == 0: return
  acquire(gSlotsLock)
  for s in gActorSlots:
    if s == home or not s.isWatched(names): continue
    let i = s.watchers.find(home)
    if i >= 0: s.watchers.del(i)
  release(gSlotsLock)

proc nowNs(): int64 {.inline.} = tuckMonoNs()

proc answerProbe(slot: ptr ActorSlot) {.inline.} =
  ## Reply to a pending ping, on the actor's own thread, at a message
  ## boundary. The cost when nobody is pinging is one relaxed load and one
  ## compare; the clock is read only to answer.
  let p = atomicLoadN(addr slot.probe, ATOMIC_RELAXED)
  if p == slot.answered: return
  slot.answered = p
  atomicStoreN(addr slot.ackAt, nowNs(), ATOMIC_RELAXED)
  atomicStoreN(addr slot.ackId, p, ATOMIC_RELEASE)
  tellLibrary()

proc answerAsks(slot: ptr ActorSlot) {.inline.} =
  ## Make the copies other threads wait for (tuckAsk), on the actor's own
  ## thread, where no handler can be half-way through a change. Nobody asking
  ## costs one relaxed load.
  if atomicLoadN(addr slot.asks, ATOMIC_RELAXED) == nil: return
  var ask = atomicExchangeN(addr slot.asks, nil, ATOMIC_ACQUIRE)
  while ask != nil:
    let next = ask.next           # the reader may be gone once `done` is set
    ask.run(ask)
    atomicStoreN(addr ask.done, true, ATOMIC_RELEASE)
    ask = next
  tellLibrary()

when TuckActorsPool:
  var gTurnSlots {.threadvar.}: array[PoolNestMax + 1, ptr ActorSlot]
    ## The actors whose turns run on this worker, outermost first: one that
    ## waits may have run others' turns meanwhile (tuckPoolHelp).

proc answerWhileWaiting() {.inline.} =
  ## An actor that waits for another one still answers reads of its own fields,
  ## so two actors that read each other both finish. On a worker, so does
  ## every actor whose turn it is in the middle of.
  when TuckActorsPool:
    for i in 0 ..< tuckPoolDepth(): answerAsks(gTurnSlots[i])
  when not TuckActorsSingle:
    let mine = servedSlot()
    if mine != nil: answerAsks(mine)

proc helpOnPool(): bool {.inline.} =
  ## A wait on a worker: run another actor's turn meanwhile. False elsewhere.
  when TuckActorsPool: tuckPoolHelp() else: false

proc drainHeld(slot: ptr ActorSlot): bool {.inline.} =
  ## One drain of the mailbox, run as the actor: its handlers hold what they
  ## use as one lasting holder (tuck_holders.nim).
  if slot.holder == 0: slot.holder = tuckHolderNew()
  let prev = tuckHolderCur
  tuckHolderCur = slot.holder
  result = slot.drain()
  tuckHolderCur = prev

proc tuckCheckWaiters*() =
  ## Emitted in the drain loop after each handled message, so a predicate sees
  ## the EXACT moment it becomes true. Checking only once per drain pass would
  ## miss a condition that went true and false again inside one batch. A
  ## pending ping is answered at the same boundary.
  ##
  ## Nothing to do in single mode: a waiter there is main, on this same
  ## thread, re-testing its own predicate between scheduler passes — there is
  ## no other thread to hand the answer to.
  when not TuckActorsSingle:
    let mine = servedSlot()
    if mine != nil:
      answerProbe(mine)
      answerAsks(mine)
      checkWaiters(mine)
      wakeWatchers(mine)
      tellOfRoom()

proc handleMail(slot: ptr ActorSlot): bool {.inline.} =
  ## Handle what is in the mailbox; false when it was empty.
  gHandling = true
  result = slot.drainHeld()
  gHandling = false

proc runTask(steps: var uint32): bool {.gcsafe.} =
  ## One step of what this actor's handlers started; false when nothing can
  ## run now. The reactor gets a look in even if something always can.
  ## Everything it runs is this thread's own.
  {.cast(gcsafe).}:
    let loop = threadLoop()
    if loop.waiters.len > 0:
      inc steps
      if (steps and 63) == 0: discard loop.runOnce(0)
    result = hasPending() and runNext()

proc napInReactor(slot: ptr ActorSlot) {.gcsafe.} =
  ## Sleep until a socket or timer that a task waits for, or the bell. Called
  ## and left with the slot's lock held.
  let loop = threadLoop()
  if slot.bell[1] == 0:
    discard pipe(slot.bell)
    loop.addBell(slot.bell[0].int)
  slot.napping = true
  release(slot.lock)
  {.cast(gcsafe).}: discard loop.runOnce(-1)
  acquire(slot.lock)
  if slot.napping: slot.napping = false
  else:
    var b: byte
    discard read(slot.bell[0], addr b, 1)

proc park(slot: ptr ActorSlot) {.gcsafe.} =
  ## Sleep until there is mail, or something a task can go on with.
  ##
  ## ARM, THEN LOOK AGAIN (EV-7). Publishing `parked` and then sleeping is
  ## not enough: a sender that enqueued just before this store reads
  ## `parked` as 0, returns without signalling, and its message sits in a
  ## mailbox nobody will ever be woken for. Reproduced with
  ## -d:TuckTestParkDelayMs widening the window — 1 send lost in 120.
  ##
  ## The recheck closes it from THIS side alone, leaving the sender's fast
  ## path untouched. `drain` takes the mailbox spinlock, whose exchange is a
  ## full barrier, so the arming store is globally visible before any send
  ## that could follow it: either this drain sees that sender's message, or
  ## that sender sees `parked` and signals.
  acquire(slot.lock)
  slot.working = false          # nothing left to do: visible to tuckDrainActors
  slot.hasTasks = threadLoop().waiters.len > 0
  let mustPark = not slot.pending
  if mustPark:
    atomicStoreN(addr slot.parked, 1, ATOMIC_SEQ_CST)
  release(slot.lock)
  if mustPark and slot.handleMail():
    atomicStoreN(addr slot.parked, 0, ATOMIC_RELEASE)
    acquire(slot.lock)
    slot.working = true
    release(slot.lock)
    return
  acquire(slot.lock)
  if slot.hasTasks:
    if not slot.pending: napInReactor(slot)
  else:
    while not slot.pending: wait(slot.cond, slot.lock)
  atomicStoreN(addr slot.parked, 0, ATOMIC_RELEASE)
  slot.pending = false
  slot.working = true
  release(slot.lock)

proc actorMain(slot: ptr ActorSlot) {.thread.} =
  ## One actor, forever. Its own scheduler and reactor, so an `[io]` call in a
  ## handler suspends THIS actor and nothing else.
  ##
  ## Spins when the mailbox comes up empty — for as long as spinning has been
  ## paying — then blocks on a condvar. An actor alone on its thread has no
  ## peer to yield to, so the cooperative `coroYield` this replaced would have
  ## been an unbounded busy loop, while going straight to the condvar pays a
  ## futex round trip for a lull that usually ends in nanoseconds. The budget
  ## is what keeps both from being wrong for the other's workload.
  when defined(tuckLib) and not TuckActorsSingle: tuckActorThread = true
  tuckAsyncInit()
  gMySlot = slot
  var spinBudget = ActorSpinMin   ## local: each actor earns its own
  var steps: uint32
  while true:
    if slot.handleMail():
      discard runTask(steps)  # a flood of mail does not starve them
      continue
    answerProbe(slot)         # a ping that found the actor idle or spinning
    answerAsks(slot)
    checkWaiters(slot)        # also after a pass that did nothing: a predicate
                              # registered while idle must be answered
    if slot.watchNew: wakeWatchers(slot)
    if runTask(steps): continue
    # Spin before committing to the park, for as long as spinning has been
    # paying (see ActorSpinMax above). A producer that is still running hands
    # over more work within a few hundred nanoseconds, while a park costs a
    # futex sleep here and a full wake path at the next sender — microseconds
    # against nanoseconds. Measured: an actor draining faster than one sender
    # refills runs dry ~168k times per million messages, and paying a futex
    # round trip for each is what made a "faster" mailbox 3x slower.
    #
    # `working` stays true throughout: a spinning actor has not given up, and
    # tuckDrainActors must not read it as quiescent while a message may still
    # be in flight.
    var gotWork = false
    for _ in 1 .. spinBudget:
      cpuRelax()
      if slot.handleMail():
        gotWork = true
        break
    if gotWork:
      spinBudget = min(spinBudget * 2, ActorSpinMax)
      continue
    spinBudget = max(spinBudget div 2, ActorSpinMin)
    # TEST HOOK, zero and inert unless -d:TuckTestParkDelayMs is given. It
    # widens the window between "this actor last looked and saw nothing" and
    # "this actor is marked parked", which is the race EV-7 lives in and is
    # a few instructions wide in a real build. A race you cannot make fail
    # on demand is a fix nobody can review.
    when TuckTestParkDelayMs > 0:
      discard tuckposix.usleep(Useconds(TuckTestParkDelayMs * 1000))
    # About to stop making progress, so hand over anything this actor staged
    # for OTHER actors first. Without this a handler that sends and then goes
    # quiet holds its messages until the program next happens to run it, and
    # at exit `tuckDrainActors` would see a parked thread it cannot reach
    # into. Flushing before every park is what makes "a parked thread holds
    # nothing" true, and that is what lets exit be a local check.
    when TuckActorsBatch: tuckFlushStaged()
    slot.park()

when TuckActorsPool:
  proc poolTurn(n: ptr PoolNode): bool {.nimcall, gcsafe.} =
    ## One turn of a pooled actor, on whichever worker took it: one swap of
    ## its mailbox, then what a thread-mode actor does when it comes up empty.
    ## Nothing is left open on this worker when it returns: the actor's
    ## handlers cannot pause, which is what lets the next turn run elsewhere.
    let slot = cast[ptr ActorSlot](cast[uint](n) - uint(offsetOf(ActorSlot, node)))
    let outer = gMySlot
    let outerHandling = gHandling
    gTurnSlots[tuckPoolDepth() - 1] = slot
    gMySlot = slot
    discard slot.handleMail()
    answerProbe(slot)
    answerAsks(slot)
    checkWaiters(slot)
    if slot.watchNew: wakeWatchers(slot)
    gMySlot = outer
    gHandling = outerHandling
    true

  proc pinnedPass(slot: ptr ActorSlot) =
    ## A pinned actor's coroutine, forever: one swap of its mailbox, which may
    ## park mid-handler on this worker's reactor, then the end of the turn.
    while true:
      discard slot.handleMail()
      answerProbe(slot)
      answerAsks(slot)
      checkWaiters(slot)
      if slot.watchNew: wakeWatchers(slot)
      tuckPoolEndTurn(addr slot.node)
      coroYield()

  proc pinnedTurn(n: ptr PoolNode): bool {.nimcall, gcsafe.} =
    ## Resume a pinned actor's coroutine, on its home worker. It ends the turn
    ## itself, now or after a wait.
    let slot = cast[ptr ActorSlot](cast[uint](n) - uint(offsetOf(ActorSlot, node)))
    gTurnSlots[tuckPoolDepth() - 1] = slot
    {.cast(gcsafe).}:
      if slot.co == nil:              # made here, so it lives on this thread
        slot.co = newCoroutine(proc () {.closure, gcsafe.} = ({.cast(gcsafe).}:
          pinnedPass(slot)), TuckStackSize)
        slot.co.owner = slot
      tuckCalls = 0
      resume(slot.co)
    false

  proc startPooled(drain: DrainProc, name: string, pinned: bool): pointer =
    ## An actor the workers run: in turns on any of them, or pinned to one.
    if not gSlotsReady:
      initLock(gSlotsLock)
      gSlotsReady = true
    let slot = cast[ptr ActorSlot](allocShared0(sizeof(ActorSlot)))
    slot.drain = drain
    slot.name = name
    slot.pooled = true
    slot.node.turn = if pinned: pinnedTurn else: poolTurn
    initLock(slot.lock)
    acquire(gSlotsLock)
    tuckPush(gActorSlots, slot)
    release(gSlotsLock)
    startedDeaf: tuckPoolStart()
    if pinned: slot.node.home = tuckPoolHome()
    tuckPoolAdd(addr slot.node)
    cast[pointer](slot)

proc tuckStartActor*(drain: DrainProc, name = ""): pointer {.discardable.} =
  ## Register + start a declared actor (emitted once per actor, from the entry
  ## point before main runs).
  ##
  ## Returned as an OPAQUE pointer so the emitted registerActor<Name> can keep
  ## it without codegen needing the ActorSlot type: `Actor.waitUntil` and each
  ## `send` name the actor at the call site, so codegen needs a handle to pass
  ## and nothing more. Both modes return the same kind of handle, which is why
  ## neither the emitted code nor codegen knows which mode it is in.
  when TuckActorsPool:
    # Its handlers can pause, so it keeps one stack, on one worker.
    return startPooled(drain, name, pinned = true)
  if not gSlotsReady:
    initLock(gSlotsLock)
    gSlotsReady = true
  let slot = cast[ptr ActorSlot](allocShared0(sizeof(ActorSlot)))
  slot.drain = drain
  slot.name = name
  when TuckActorsSingle:
    # A coroutine on main's thread. It drains, and when there is nothing left
    # it marks itself un-queued and hands control back; a send puts it in the
    # ready queue again. Nothing here is shared with another thread, so there
    # is no lock, no condvar and no wake syscall anywhere in the mode.
    slot.co = newCoroutine(proc() {.gcsafe.} = ({.cast(gcsafe).}:
      while true:
        if not slot.drainHeld():
          answerProbe(slot)
          slot.queued = false
          coroYield()), TuckStackSize)
    slot.queued = true
    tuckPush(gActorSlots, slot)
    schedule(slot.co)
  else:
    # An OS thread of its own. The slot is allocShared'd and the Thread lives
    # INSIDE it: a `seq` of Thread objects would move its elements on
    # reallocation, and a running thread's handle may not move.
    #
    # Detached by design. Actors are daemons with no termination condition, so
    # there is nothing to join — `quit` ends them.
    initLock(slot.lock)
    initCond(slot.cond)
    slot.pending = true      # drain once before the first wait: a send may
                             # already be queued by the time we get here
    slot.working = true
    acquire(gSlotsLock)
    tuckPush(gActorSlots, slot)
    release(gSlotsLock)
    startedDeaf: createThread(slot.thr, actorMain, slot)
  cast[pointer](slot)

var gFrameActor {.threadvar.}: ptr ActorSlot
  ## The frame actor mid-pass on this thread, if any: a send it makes into its
  ## OWN full mailbox would wait forever, and tuckAwaitRoom says so.

proc actorFrameStage(env: pointer): TuckHop {.nimcall.} =
  ## A pure actor's one stage (stackless, --actors:single, #216): what its
  ## coroutine's loop body was — drain until empty, answer a ping, mark
  ## itself un-queued — with no stack switch. A send queues the frame again.
  ## Pure: its handlers wait only on mailboxes, and a send that finds one
  ## full pumps the scheduler from here, as `main`'s does, until the
  ## receiver has made room (tuckAwaitRoom). The actor stays queued
  ## meanwhile, so nothing runs it a second time.
  let slot = cast[ptr ActorSlot](env)
  let outer = gFrameActor
  gFrameActor = slot
  while slot.drainHeld(): discard
  gFrameActor = outer
  answerProbe(slot)
  slot.queued = false
  tuckNoStep

proc tuckStartActorFrame*(drain: DrainProc, name = ""): pointer {.discardable.} =
  ## Start an actor none of whose handlers can pause (the colouring decides,
  ## compiler/frames.nim). Under `--actors:single` it is a FRAME on main's
  ## scheduler; under pool, a node the workers run in turns; under thread and
  ## batch it is started as any actor, since a handler there runs on the
  ## actor's own thread, not on a stack of its own.
  when TuckActorsPool: startPooled(drain, name, pinned = false)
  elif TuckActorsSingle:
    if not gSlotsReady:
      initLock(gSlotsLock)
      gSlotsReady = true
    let slot = cast[ptr ActorSlot](allocShared0(sizeof(ActorSlot)))
    slot.drain = drain
    slot.frame.stage = actorFrameStage
    slot.queued = true
    tuckPush(gActorSlots, slot)
    tuckSlReady(addr slot.frame)
    cast[pointer](slot)
  else:
    tuckStartActor(drain, name)

proc tuckNotifySend*(handle: pointer) =
  ## Emitted by each send after enqueue, NAMING the actor it wrote to.
  ##
  ## THE FAST PATH IS THE POINT — this runs once per SEND. A busy actor comes
  ## back round its drain loop and finds the message by itself, so the common
  ## case must cost one relaxed read and nothing else. `parked` lives in that
  ## actor's own slot, so two senders to two different actors never touch the
  ## same line.
  ##
  ## It used to take no argument and therefore had to wake EVERY actor in the
  ## program behind a global lock, consulting a global counter to decide
  ## whether to bother: O(actors) per send, and the counter alone put a shared
  ## line in the path of every send in the program. The send site has always
  ## known which actor it was writing to; it just was not saying.
  if handle == nil: return       # not registered yet: nothing is parked
  let slot = cast[ptr ActorSlot](handle)
  when TuckActorsSingle:
    # Put the actor back in the ready queue, once. Without the guard a flood
    # of sends would queue the same coroutine a million times and the queue,
    # not the mailbox, would be what grew.
    if slot.queued: return
    slot.queued = true
    if slot.co != nil: schedule(slot.co)
    else: tuckSlReady(addr slot.frame)     # a pure actor's frame (#216)
  else:
    when TuckActorsPool:
      if slot.pooled:
        tuckPoolPoke(addr slot.node)
        return
    if atomicLoadN(addr slot.parked, ATOMIC_ACQUIRE) == 0: return
    wakeSlot(slot)

proc tuckMailboxFull*(actor, why: string) =
  ## The send that found `actor`'s mailbox full cannot go on (R6): the actor
  ## declares `on_full: assert`, or it waits and never could. Stops the way
  ## a registry misuse does, exit 1 on every backend.
  tuckSay("TUCK ACTOR [" & actor & "]: mailbox full — " & why)
  quit(1)

proc pumpOnce(): bool   # forward: tuckWaitOn drives main's own tasks

proc isHandlerWaiting(slot: ptr ActorSlot): bool =
  ## Is the caller a handler of the very actor it waits for? A task that the
  ## actor started is not: it steps aside, and the actor makes the room.
  when TuckActorsSingle:
    if inCoroutine(): running() == slot.co else: gFrameActor == slot
  elif TuckActorsPool:
    if inCoroutine(): running().owner == slot else: gMySlot == slot and gHandling
  else: gMySlot == slot and gHandling and not inCoroutine()

proc tuckAwaitRoom*(handle: pointer, actor: string) =
  ## One step of a send waiting for room in `actor`'s full mailbox — its
  ## `on_full: wait`, the default (R6). Reached only once a send has found
  ## the mailbox full, so the send that finds room pays nothing for it.
  ##
  ## Each step lets the receiver drain: wake it, then give up the CPU the way
  ## the caller can. A task or single-mode actor re-queues itself and yields
  ## (tuckYield); main runs something ready; a thread-mode actor or main with
  ## nothing to run yields its thread.
  ##
  ## An actor waiting on its OWN mailbox would wait forever — the one that
  ## would make room is the one waiting — so that send stops with a message
  ## rather than hanging. A cycle of full mailboxes can still hang: that is
  ## what `wait` means, and why `drop` and `assert` exist.
  if handle == nil:
    tuckMailboxFull(actor, "the actor was never started, so nothing drains it")
  let slot = cast[ptr ActorSlot](handle)
  if slot.isHandlerWaiting:
    tuckMailboxFull(actor, "it sent to itself, and the actor that would " &
                    "make room is the one waiting. Declare `on_full: drop` " &
                    "or a larger `queue`")
  when TuckActorsBatch: tuckFlushStaged()
  tuckNotifySend(handle)
  if tuckLibSide():
    when defined(tuckLib):
      when not TuckActorsSingle:
        atomicStoreN(addr gRoomWanted, true, ATOMIC_RELEASE)
      tuckGiveWay(when TuckActorsSingle: -1 else: 1)
    return
  when TuckActorsSingle:
    if inCoroutine(): tuckYield() else: discard pumpOnce()
  else:
    answerWhileWaiting()
    if inCoroutine(): tuckYield()
    elif gMySlot == slot: discard slot.handleMail()   # a frame it started
    elif helpOnPool(): discard
    elif hasPending(): discard runNext()
    else: discard posix.sched_yield()

proc tuckWaitOn*(handle: pointer, pred: proc(): bool,
                 reads: varargs[string]) =
  ## `Actor.waitUntil {pred: :p}` — hand `pred` to that actor and block until it
  ## holds.
  ##
  ## Registration is a REGISTRATION, not a poll: the predicate goes into the
  ## actor's table and the actor evaluates it on its own thread after each
  ## message. The caller then does nothing at all until woken, so this costs no
  ## CPU, and the answer cannot be stale because it was computed where the
  ## state lives.
  ##
  ## `pending` is set so the actor wakes and evaluates ONCE IMMEDIATELY: the
  ## condition may already hold, and a waiter that registered against an
  ## already-true predicate must not sleep until the next unrelated message.
  ##
  ## `reads` names the OTHER actors the predicate reads (compiler/actor_watch):
  ## each wakes this one after every message until the wait is over (#221).
  ##
  ## SINGLE MODE answers the same question without any of that. The actor is a
  ## coroutine on this very thread, so there is no other thread to register
  ## with and nothing to synchronise: main drives the scheduler and re-tests
  ## the predicate between passes. It reads the actor's state directly because
  ## it IS the actor's thread. Note this drives rather than waits — if nothing
  ## on this thread can make the predicate true, nothing will.
  if handle == nil: return
  # EVERYTHING this thread staged, not just what it staged for `handle`: the
  # predicate may read another actor's state, and a message for that other
  # actor sitting in a batch here would make the condition unreachable.
  when TuckActorsBatch: tuckFlushStaged()
  when TuckActorsSingle:
    while not pred():
      when defined(tuckLib): tuckGiveWay() else: discard pumpOnce()
    return
  let slot = cast[ptr ActorSlot](handle)
  var w = cast[ptr Waiter](allocShared0(sizeof(Waiter)))
  var fds: array[2, cint]
  discard pipe(fds)
  # The emitted predicate is an ordinary top-level proc and carries no gcsafe
  # annotation; it runs on the actor's thread, where the only thing it touches
  # is that actor's own state. Cast rather than demanding the annotation from
  # generated code that would have to acquire it for every user predicate.
  w.pred = cast[proc(): bool {.gcsafe.}](pred)
  w.doneFd = fds[1]
  watchOthers(slot, reads)
  acquire(slot.lock)
  tuckPush(slot.waiters, w)
  if slot.pooled:
    release(slot.lock)
    wakeSlot(slot)
  else:
    wakeHeld(slot)
    release(slot.lock)
  # Two waiting modes, the same fd.
  #
  # From a TASK: park through the reactor, exactly as tuckSubmitBlocking does.
  # Blocking the thread would freeze every other task on it.
  #
  # From MAIN: keep driving main's own tasks while waiting. A plain blocking
  # read here DEADLOCKS whenever the condition depends on a task — main's
  # thread is the only thing that runs tasks, so blocking it stops the very
  # work that would make the predicate true. std/net's echo round trip is
  # exactly that shape: a task serves the socket and an actor records the
  # result. The old spinning `waitUntil` never hit this because pumping was
  # all it did.
  var b: byte = 0
  if inCoroutine():
    tuckAwaitRead(fds[0].int)
    discard read(fds[0], addr b, 1)
  else:
    discard fcntl(fds[0], F_SETFL, O_NONBLOCK)
    while read(fds[0], addr b, 1) != 1:
      when defined(tuckLib):
        if tuckLibSide():
          tuckGiveWay()
          continue
      answerWhileWaiting()
      if not helpOnPool():
        discard pumpOnce()   # runs a task, or polls the reactor for 1ms
  discard close(fds[0])
  deallocShared(w)
  unwatchOthers(slot, reads)

proc pingStep() =
  ## One step of a client waiting on a probe: let something else run, the way
  ## a send waiting for room does (tuckAwaitRoom).
  when defined(tuckLib):
    if tuckLibSide():
      tuckGiveWay(1)
      return
  answerWhileWaiting()
  if inCoroutine(): tuckYield()
  else:
    when TuckActorsSingle: discard pumpOnce()
    else:
      if helpOnPool(): discard
      elif hasPending(): discard runNext()
      else: discard posix.sched_yield()

proc tuckPingNs*(handle: pointer, withinMs: int): int64 =
  ## `Actor.pingUs` — the delay, in ns, from this call to the moment the actor
  ## answered, read from the ACTOR'S clock; -1 when no answer came in
  ## `withinMs`.
  ##
  ## The probe is a word in the actor's slot (see ActorSlot), not a message: it
  ## does not wait behind the mailbox and runs no handler, so a reply at all
  ## means the actor's loop is turning, and a late one means it was inside a
  ## handler. The wait is on the client, which supplies the deadline.
  ##
  ## A parked actor is woken the way a send wakes it. Probes need no lock:
  ## each client takes its own id and waits for `ackId` to reach it, so two
  ## clients at once are both answered by the next boundary.
  if handle == nil: return -1
  let slot = cast[ptr ActorSlot](handle)
  let t0 = nowNs()
  let deadline = t0 + int64(withinMs) * 1_000_000
  let id = atomicAddFetch(addr slot.probe, 1, ATOMIC_ACQ_REL)
  when TuckActorsSingle:
    tuckNotifySend(handle)
  else:
    wakeSlot(slot)
  while atomicLoadN(addr slot.ackId, ATOMIC_ACQUIRE) < id:
    if nowNs() >= deadline: return -1
    pingStep()
  # Judged by the ACTOR'S stamp, not by when this loop noticed: in single mode
  # the actor runs on this very thread, so a handler that blocks it also blocks
  # the deadline check, and the answer arrives "in time" only because nothing
  # could look sooner. A reply stamped after the deadline is no answer.
  let at = atomicLoadN(addr slot.ackAt, ATOMIC_RELAXED)
  if at > deadline: return -1
  max(0'i64, at - t0)

const
  AskSpins = 500    ## looks at an answer before a reader starts to sleep
  AskNapUs = 50     ## ...between two looks, in microseconds

proc askSlot(slot: ptr ActorSlot, ask: ptr ActorAsk) =
  ## Hand `ask` to the actor and wait until it has run it. What this thread
  ## staged goes first: the reader may be waiting for its own sends to show.
  when TuckActorsBatch: tuckFlushStaged()
  var head = atomicLoadN(addr slot.asks, ATOMIC_RELAXED)
  while true:
    ask.next = head
    if atomicCompareExchangeN(addr slot.asks, addr head, ask, true,
                              ATOMIC_RELEASE, ATOMIC_RELAXED): break
  wakeSlot(slot)
  var steps = 0
  while not atomicLoadN(addr ask.done, ATOMIC_ACQUIRE):
    pingStep()
    # The actor is inside a long handler: stop burning a core on it.
    inc steps
    if steps > AskSpins and not tuckLibSide() and not inCoroutine() and not hasPending():
      discard usleep(AskNapUs)

proc answersItself(handle: pointer): bool {.inline.} =
  ## Is the reader already where the actor's fields may be read: on its thread,
  ## in a program with one thread, or before the actor was started?
  when TuckActorsSingle: true
  else: handle == nil or servedSlot() == cast[ptr ActorSlot](handle)

proc tuckAsk*[T](handle: pointer, read: proc(): T {.nimcall.}): T =
  ## A read of a text, list or record of another actor (`Log.name`): `read`
  ## copies it, on the ACTOR'S thread, between two messages, so it never sees
  ## one the handler is replacing (issue #282). Like a ping it passes the
  ## mailbox, and it waits as one does: a task lets other tasks run.
  if answersItself(handle): return read()
  type Ask = object
    base: ActorAsk
    read: proc(): T {.nimcall, gcsafe.}
    value: T
  var ask: Ask
  ask.read = cast[proc(): T {.nimcall, gcsafe.}](read)
  ask.base.run = proc(p: pointer) {.nimcall, gcsafe.} =
    let a = cast[ptr Ask](p)
    a.value = a.read()
  askSlot(cast[ptr ActorSlot](handle), addr ask.base)
  move(ask.value)

proc tuckAsk*[T, A](handle: pointer, read: proc(at: A): T {.nimcall.}, at: A): T =
  ## The same for a read with an index (`Log.items[i]`), worked out by the reader.
  if answersItself(handle): return read(at)
  type Ask = object
    base: ActorAsk
    read: proc(at: A): T {.nimcall, gcsafe.}
    at: A
    value: T
  var ask: Ask
  ask.read = cast[proc(at: A): T {.nimcall, gcsafe.}](read)
  ask.at = at
  ask.base.run = proc(p: pointer) {.nimcall, gcsafe.} =
    let a = cast[ptr Ask](p)
    a.value = a.read(a.at)
  askSlot(cast[ptr ActorSlot](handle), addr ask.base)
  move(ask.value)

proc tuckAlive*(handle: pointer, withinMs: int): bool =
  ## `Actor.alive` — did the actor answer a probe within `withinMs`.
  tuckPingNs(handle, withinMs) >= 0

proc allActorsIdle(): bool =
  result = true
  acquire(gSlotsLock)
  for s in gActorSlots:
    acquire(s.lock)
    if s.pending or s.working or (s.hasTasks and not gStopped): result = false
    release(s.lock)
  release(gSlotsLock)

proc everyActorIdle(): bool =
  ## Under pool, the workers' count and the threads' flags are two looks, not
  ## one: an actor on one side can wake the other between them. So the pool is
  ## looked at on both sides of the threads, and no turn may begin meanwhile.
  when TuckActorsPool:
    let epoch = tuckPoolEpoch()
    tuckPoolIdle(gStopped) and allActorsIdle() and tuckPoolIdle(gStopped) and
      tuckPoolEpoch() == epoch
  else: allActorsIdle()

proc tuckDrainActors*() =
  ## Wait until every actor has emptied its mailbox. Emitted at the END of
  ## main, before the process exits.
  ##
  ## Without this, `send` is a coin flip: main enqueues and calls `quit`, and
  ## the actor's thread — detached, and possibly not yet scheduled by the OS —
  ## dies with the message still in the ring. A handler whose whole purpose is
  ## a side effect (printing, writing a file) then does nothing at all, which
  ## is the same observable bug thread-per-actor was meant to fix.
  ##
  ## This is NOT a join: actors are daemons and never finish. It waits for
  ## QUIESCENCE — no pending sends, nobody mid-handler, no task of an actor's
  ## still waiting (as for main's own, unless `stop()` was called) — which is the strongest
  ## thing that is true of a system whose services outlive the program.
  ##
  ## It does NOT make `send` followed by a read of the actor's state ordered.
  ## That read happens inside main, long before this runs; no exit-time wait
  ## can reach back and change what it saw. `scheduler::waitUntil` remains the
  ## way to order a send against a read.
  ##
  ## SINGLE MODE is where this call stops being a safety net and becomes the
  ## thing that makes the mode work at all. Main is not a coroutine, so
  ## nothing has resumed the actors while main ran; every send so far only
  ## queued them. Draining here is main finally lending its thread to the
  ## scheduler, which is why a `send` with no `waitUntil` after it is still
  ## delivered (issue #8).
  # Main's own staged sends, which nothing else will ever flush.
  when TuckActorsBatch: tuckFlushStaged()
  if not gSlotsReady: return
  when TuckActorsSingle:
    # Run until nothing is ready: every mailbox is empty and no actor is
    # mid-handler. WEAKER than the thread-mode wait below in one case — an
    # actor suspended inside an `[io]` handler is not "ready", so if its fd
    # stays quiet this returns and the process exits with that handler
    # unfinished. `tuckRun()` (emitted whenever the program has tasks) is the
    # call that drives I/O to completion.
    while pumpOnce(): discard
  else:
    var looks = 0
    while not everyActorIdle():
      inc looks
      if looks > AskSpins: discard usleep(AskNapUs) else: cpuRelax()

proc pumpOnce(): bool =
  ## Advance the runtime one step: run a ready coroutine, or poll I/O. Returns
  ## true if progress was made.
  if hasPending():
    return runNext()
  discard threadLoop().runOnce(1)
  hasPending()

proc nothingLeft(): bool =
  ## Nothing on this thread can run or wake, and no actor on a thread of its own
  ## is busy: no condition that does not hold by now ever will.
  if hasPending() or threadLoop().waiters.len > 0: return false
  when TuckActorsBatch: tuckFlushStaged()
  when TuckActorsSingle: true else: not gSlotsReady or everyActorIdle()

proc runTasksUntil*(pred: proc(): bool) =
  ## `scheduler::runTasksUntil` — run THIS thread's coroutines until `pred`
  ## holds, or nothing is left that could make it hold.
  ##
  ## It DRIVES; it does not wait. Every pumpOnce advances a task on this thread
  ## or polls this thread's reactor, so it can only make a condition true if
  ## something on this thread would make it true.
  ##
  ## It was called `waitUntil`, and once actors moved to their own threads that
  ## name was actively misleading: pumping main cannot advance an actor, so an
  ## actor predicate here degenerates into a busy-wait that merely LOOKS
  ## cooperative. `<Actor>.waitUntil` (tuckWaitOn) is the one that registers
  ## with the actor and blocks.
  while not pred():
    when defined(tuckLib):
      if tuckLibSide():
        tuckGiveWay(10)
        continue
    if nothingLeft():
      return
    discard pumpOnce()

when defined(tuckLib):
  proc tuckLibBegin*() =
    ## The end of `tuck_<m>_init`: start the library's own thread.
    tuckLibStart(signalsAwaited)

  proc answerInErrand() {.cdecl.} = answerWhileWaiting()
  proc tuckCallApp*(run: proc (env: pointer) {.cdecl.}, env: pointer) =
    ## A call of the app's own function, from an actor on a thread of its own:
    ## `run(env)` makes it on the library's thread.
    tuckOnLibrary(run, env, answerInErrand)

proc stop*() =
  ## `scheduler::stop` — the std name for tuckStop.
  tuckStop()
