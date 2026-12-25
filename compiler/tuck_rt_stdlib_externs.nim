type
  MailboxLock = object
    ## A spinlock, not a pthread Lock: the critical section it guards is a
    ## bounds check plus one array write and an index bump — a handful of
    ## instructions, never a syscall or an allocation. Measured against
    ## std/locks.Lock on this exact shape (one sender thread, one actor
    ## thread, both hammering the same mailbox): the spinlock won every
    ## interleaved trial, 20-90% ahead, because a busy actor never pays a
    ## futex syscall to find the lock free. Wrong tool if the section held it
    ## across anything blocking — it never does here.
    when MailboxNeedsLock:
      flag: Atomic[bool]

  Batch*[T; C: static int] = object
    ## A run of messages written by one thread and read by one actor. It
    ## crosses as a pointer, so neither side ever copies it.
    ##
    ## Ownership is positional, not a flag: a batch is either on its actor's
    ## free list, or held by exactly one sender, or on that actor's handover
    ## queue. Never two of those, so neither side needs a lock to read or
    ## write the messages themselves.
    msgs*: array[C, T]
    n*: int

  Mailbox*[T; Cap: static int] = object
    ## TWO buffers, not one ring. Senders fill `buf[cur]`; the actor flips
    ## `cur` and then owns the buffer it just took outright — so the whole
    ## drain runs with no lock held and nothing copied out. A handover is one
    ## integer write, whatever the batch size.
    ##
    ## The ring this replaced took the lock once PER MESSAGE and copied each
    ## envelope out under it. Both costs are gone; what is left on the hot
    ## path is the sender's own acquire, one array write, and a release.
    ##
    ## Costs `2 * Cap` elements rather than `Cap`. `[queue: N]` therefore
    ## means "N messages may be waiting to be picked up", and an actor can
    ## hold up to another N it has already taken.
    ##
    ## Zero-initialized is a valid empty mailbox — no init call, which is why
    ## there is no initMailbox to forget.
    when TuckActorsBatch:
      ## Batch mode swaps the SAME two-buffer structure one level up: the
      ## elements are batch pointers, so a handover moves a pointer and a
      ## drain takes every pending batch in one flip.
      ##
      ## The batches themselves live HERE, in one pool per actor sized from
      ## `[queue: N]` — so N still means "about N messages may be waiting",
      ## shared across every sender, and nothing is paid out of TLS.
      pool*: array[max(TuckMinBatches, Cap div TuckBatchCount),
                   Batch[T, TuckBatchCount]]
      freeList*: array[max(TuckMinBatches, Cap div TuckBatchCount),
                       ptr Batch[T, TuckBatchCount]]
      freeTop*: int          ## stack pointer into freeList
      freeReady*: bool       ## freeList has been seeded with pool addresses
      qbuf*: array[2, array[max(TuckMinBatches, Cap div TuckBatchCount),
                            ptr Batch[T, TuckBatchCount]]]
      qfill*: array[2, int]
      qcur*: int
      waiting*: int          ## messages handed over, not yet taken by a swap
      reserved*: int         ## room the senders' open runs hold back
        ## `[queue: N]` is enforced on these, per MESSAGE, as in message mode
        ## and in Odin's batch mode. The pool is counted in whole batches, so
        ## alone it let `queue: 2` take a full batch or more, and `on_full:
        ## drop` / `assert` never saw a full mailbox (audit C13).
    else:
      buf*: array[2, array[Cap, T]]
      pad*: array[CacheLine, byte]
        ## Keeps the control block off the last line of `buf`. Without it the
        ## two share a cache line — measured, at offsets 8192..8224 for a
        ## 128-slot mailbox — so the consumer streaming through `buf` and the
        ## senders hammering `lock` invalidate each other's line for no
        ## reason. Worth ~10% under contention.
      fill*: array[2, int] ## how many messages are in each buffer
      cur*: int            ## the one senders fill; the actor owns 1-cur
    lock*: MailboxLock     ## guards the queue's `cur` and `fill` — nothing
                           ## else, and never across a handler

  Staging*[T; Cap: static int] = object
    ## One thread's outbound batch for ONE actor. A threadvar inside a
    ## generic, so Nim gives each (T, Cap) its own — and every Tuck actor has
    ## its own nominal `<Actor>Msg`, so that means one per actor per thread,
    ## with no registry to keep. Nothing here is shared, hence no lock.
    ##
    ## It BORROWS its batch from the actor's pool rather than owning private
    ## storage, and that is not about how many threads there are — the set is
    ## small and known (main, plus one per actor). It is about WHERE private
    ## storage would have to live. Staging is a threadvar, so a private ring
    ## is paid out of every thread's TLS, which means its depth has to be
    ## capped by a constant rather than by `[queue: N]`. Measured: capped at
    ## 64 batches, a program with `[queue: 1048576]` silently began dropping
    ## after 4096 messages and its `waitUntil` never came true.
    ##
    ## Borrowing costs one lock acquire per BATCH at each end — a fraction of
    ## an atomic per message, and measured at parity with single mode, which
    ## has no locks at all.
    cur*: ptr Batch[T, TuckBatchCount]  ## the borrowed batch, or nil
    room*: int               ## messages this run may still take (reserved)
    sends*: int              ## counts down to the next deadline check
    opened*: int64           ## when the current batch took its first message
    mb*: ptr Mailbox[T, Cap] ## where to hand over
    registered*: bool        ## already on this thread's flush-hook list

proc acquire(l: var MailboxLock) {.inline.} =
  ## Takes the mailbox spin lock (a no-op in single-thread mode).
  when MailboxNeedsLock:
    while l.flag.exchange(true, moAcquire):
      while l.flag.load(moRelaxed): cpuRelax()

proc release(l: var MailboxLock) {.inline.} =
  ## Releases the mailbox spin lock (a no-op in single-thread mode).
  when MailboxNeedsLock:
    l.flag.store(false, moRelease)

when TuckActorsBatch:
  proc seedFree[T; Cap: static int](mb: var Mailbox[T, Cap]) =
    ## Fill the free list with the pool's own addresses. Lazy, because a
    ## zero-initialized mailbox has to be a valid empty one — the same
    ## property the message-mode mailbox has, kept for the same reason.
    ## Called with the lock held.
    if mb.freeReady: return
    mb.freeReady = true
    for i in 0 ..< mb.pool.len:
      mb.freeList[i] = addr mb.pool[i]
    mb.freeTop = mb.pool.len

  proc takeFree[T; Cap: static int](mb: var Mailbox[T, Cap]): ptr Batch[T, TuckBatchCount] =
    ## Borrow a batch, or nil when the actor is that far behind. Once per
    ## BATCH, so a fraction of an atomic per message.
    acquire(mb.lock)
    seedFree(mb)
    if mb.freeTop == 0:
      release(mb.lock)
      return nil
    dec mb.freeTop
    result = mb.freeList[mb.freeTop]
    release(mb.lock)
    result.n = 0

  proc handOver[T; Cap: static int](st: var Staging[T, Cap]): bool
      {.discardable.} =
    ## Give the borrowed batch to the actor. A no-op when this thread holds
    ## nothing, so it is safe at every flush point whether or not anything
    ## was sent. Returns whether anything actually crossed — tuckFlushStaged
    ## needs that to decide whether a wake is owed.
    if st.cur == nil or st.cur.n == 0: return false
    let mb = st.mb
    acquire(mb.lock)
    let c = mb.qcur
    # Cannot overflow: the queue is as deep as the pool, and every batch on
    # it came out of that pool.
    mb.qbuf[c][mb.qfill[c]] = st.cur
    inc mb.qfill[c]
    mb.waiting += st.cur.n
    mb.reserved -= st.room
    release(mb.lock)
    st.cur = nil
    st.room = 0
    true

  proc flushHook[T; Cap: static int](p: pointer): bool {.nimcall, gcsafe.} =
    ## The flush entry registered for one thread's staging buffer: hands over
    ## whatever batch it holds.
    handOver(cast[ptr Staging[T, Cap]](p)[])

  proc flushDueHook[T; Cap: static int](p: pointer): bool {.nimcall, gcsafe.} =
    ## The same, but only once the batch has been open longer than
    ## `--batch-timeout`. Returns early without reading the clock when this
    ## thread is holding nothing for this actor, which is the common case on
    ## the send path.
    when TuckBatchTimeoutMs <= 0:
      false
    else:
      let st = cast[ptr Staging[T, Cap]](p)
      if st.cur == nil or st.cur.n == 0: return false
      if (tuckMonoNs() - st.opened) div 1_000_000 < TuckBatchTimeoutMs:
        return false
      handOver(st[])

  proc stagingFor[T; Cap: static int](mb: var Mailbox[T, Cap]): ptr Staging[T, Cap] =
    ## This thread's staging buffer for mailbox `mb`, created (and registered
    ## for flushing) on first use.
    ##
    ## Keyed by the MAILBOX, not by its type. It was one threadvar per
    ## `[T, Cap]`, which was one per actor only while every mailbox had a
    ## message type of its own; an actor's `[urgent]` mailbox shares its
    ## ordinary one's type, and their sends landed in one staging buffer,
    ## handed to whichever mailbox registered first.
    var all {.threadvar.}: seq[ptr Staging[T, Cap]]
    for st in all:
      if st.mb == addr mb: return st
    # One per (thread, mailbox), for the thread's life: never freed.
    let st = create(Staging[T, Cap])
    st.registered = true
    st.mb = addr mb
    # So the thread can flush everything it holds without naming any of it
    # — see tuck_async.tuckFlushStaged.
    tuckRegisterFlush(flushHook[T, Cap], flushDueHook[T, Cap], st)
    all.add st
    st



when TuckActorsBatch:
  proc openRun[T; Cap: static int](mb: var Mailbox[T, Cap],
                                   st: var Staging[T, Cap]): bool =
    ## Open a run: reserve up to a batch of the mailbox's ROOM in messages
    ## (`Cap` less what waits and what other runs hold), then borrow a batch
    ## to stage it in. False when there is no room, or no batch to lend.
    acquire(mb.lock)
    let room = min(TuckBatchCount, Cap - mb.waiting - mb.reserved)
    if room <= 0:
      release(mb.lock)
      return false
    mb.reserved += room
    release(mb.lock)
    st.cur = takeFree(mb)
    if st.cur == nil:
      acquire(mb.lock)
      mb.reserved -= room
      release(mb.lock)
      return false
    st.room = room
    true

proc flushNow*[T; Cap: static int](mb: var Mailbox[T, Cap]) =
  ## Hand over what this thread has staged for `mb` at once: an `[urgent]`
  ## send does not wait for its batch to fill. A no-op outside batch mode,
  ## where every send is already handed over as it is made.
  when TuckActorsBatch:
    handOver(stagingFor(mb)[])

proc enqueue*[T; Cap: static int](mb: var Mailbox[T, Cap], msg: T): bool =
  ## Sends `msg` to the mailbox; false when it is full and the message was
  ## not taken — the actor's `on_full` decides what then (R6: sendWaiting,
  ## sendAsserting, or `drop`'s bare enqueue). In batch mode the message is
  ## staged and handed over when the batch fills or its deadline passes.
  when TuckActorsBatch:
    let st = stagingFor(mb)
    if st.cur == nil:
      if not openRun(mb, st[]):
        return false          # full: `[queue: N]` messages already wait
      st.opened = tuckMonoNs()
    let b = st.cur
    tuckStore(b.msgs[b.n], msg)    # handed over: `=` copies its texts
    inc b.n
    inc st.sends
    if b.n >= st.room:
      handOver(st[])
    elif st.sends >= TuckBatchCheckEvery:
      # Sweep THIS THREAD'S batches, not just this one. The deadline used to
      # be tested here against `st` alone, which kept `--batch-timeout`'s
      # promise for every mailbox except the one that needed it — see
      # tuck_async.tuckFlushDueStaged.
      st.sends = 0
      tuckFlushDueStaged()
    return true
  else:
    acquire(mb.lock)
    let c = mb.cur
    if mb.fill[c] >= Cap:
      release(mb.lock)
      return false            # full: the actor's on_full decides (R6)
    tuckStore(mb.buf[c][mb.fill[c]], msg)    # handed over: `=` copies its texts
    inc mb.fill[c]
    release(mb.lock)
    return true

proc sendWaiting*[T; Cap: static int](mb: var Mailbox[T, Cap], msg: T,
                                       handle: pointer, actor: string) {.inline.} =
  ## A send to an actor declaring `on_full: wait`, the default (R6): when the
  ## mailbox is full, wait for room. `msg` is built once, by the caller.
  while not enqueue(mb, msg): tuckAwaitRoom(handle, actor)

proc sendAsserting*[T; Cap: static int](mb: var Mailbox[T, Cap], msg: T,
                                         actor: string) {.inline.} =
  ## A send to an actor declaring `on_full: assert` (R6): a full mailbox stops
  ## the program.
  if not enqueue(mb, msg):
    tuckMailboxFull(actor, "the actor declares `on_full: assert` (queue: " &
                    $Cap & ")")

iterator messages*[T; Cap: static int](mb: var Mailbox[T, Cap]): var T =
  ## Take everything waiting and yield it IN PLACE. The swap happens once, up
  ## front, under the lock; every yield after that touches a buffer no sender
  ## can reach, so a handler runs with no lock held and no message copied.
  ##
  ## `fill` is cleared before the first yield rather than after the last, so
  ## an early exit from the loop body leaves the mailbox consistent instead of
  ## re-delivering a batch.
  when TuckActorsBatch:
    # The same swap, one level up: take every pending BATCH in one flip, then
    # walk each batch's messages in place. A batch is returned to its sender
    # only after its last message has been handled, which is what makes
    # `inFlight` a complete ownership protocol rather than a hint.
    acquire(mb.lock)
    let c = mb.qcur
    let n = mb.qfill[c]
    if n > 0:
      mb.qcur = 1 - c
      mb.qfill[c] = 0
      for i in 0 ..< n: mb.waiting -= mb.qbuf[c][i].n   # taken: no longer waiting
    release(mb.lock)
    for i in 0 ..< n:
      let b = mb.qbuf[c][i]
      for j in 0 ..< b.n:
        yield b.msgs[j]
      b.n = 0
      # Returned only after its LAST message has been handled, so a sender
      # cannot be writing into it while a handler reads.
      acquire(mb.lock)
      mb.freeList[mb.freeTop] = b
      inc mb.freeTop
      release(mb.lock)
  else:
    acquire(mb.lock)
    let c = mb.cur
    let n = mb.fill[c]
    if n > 0:
      mb.cur = 1 - c          # THE SWAP: the actor now owns buf[c]
      mb.fill[c] = 0
    release(mb.lock)
    for i in 0 ..< n:
      yield mb.buf[c][i]

proc hasRoom*[T; Cap: static int](mb: var Mailbox[T, Cap]): bool =
  ## Sender's opt-in backpressure check. sendX drops silently on a full
  ## mailbox (fast, non-blocking, spec §9.1) — the sender may check first if
  ## it cares. Answers for the buffer senders are filling now; the actor's
  ## own half is not a sender's business.
  when TuckActorsBatch:
    # Room means "this thread holds a batch, or the pool can lend it one" —
    # the two ways the next send can succeed.
    let st = stagingFor(mb)
    if st.cur != nil and st.cur.n < st.room: return true
    acquire(mb.lock)
    seedFree(mb)
    result = mb.freeTop > 0 and Cap - mb.waiting - mb.reserved > 0
    release(mb.lock)
  else:
    acquire(mb.lock)
    result = mb.fill[mb.cur] < Cap
    release(mb.lock)



# ---------- stdlib externs (std/*.tuck) ----------
# Nim's portable stdlib IS Tuck's OS layer. Exceptions never escape: every
# fallible fn catches and returns terr(errCode("Enum.Variant")) — matching
# the error enums declared in the std/*.tuck signatures.
#
# Imported HERE rather than at the facade below because the blocking externs
# route through tuck_async.tuckSubmitBlocking — see readLine.
when not defined(freestanding):
  import std/syncio
  from std/posix import nil
import ./tuck_async

# spec 7.4's `on_finish` vocabulary, as real syscalls on the entry's reference.
#
# Defined HERE rather than beside the registry above because both need posix,
# which this file only reaches at this point. The declaration picks one of
# these by name and the emitted table binds it, so there is ONE mechanism —
# `setResourceHooks` still overrides, which is the escape hatch for a kind
# whose reference is not an fd at all.
#
# A failed syscall is deliberately not reported: `on_finish` runs at the MARK,
# where the program has already said it is done with the handle, and there is
# nothing left to do about an error nobody asked for. The close-all path and
# the OPEN RESOURCES report are where an unfinished resource surfaces.
proc tuckResFlush*(reference: int64) {.nimcall.} =
  ## `file: flush` — the durability half of finishing, which is exactly why
  ## §7.4 splits marking from reclamation: a write-heavy loop under `lazy` has
  ## already hit the disk by the time anything is evicted.
  discard posix.fsync(cint(reference))

proc tuckResShutdown*(reference: int64) {.nimcall.} =
  ## the net case — both directions, so a peer sees the close immediately
  ## rather than when the fd is finally reclaimed.
  discard posix.shutdown(posix.SocketHandle(reference), cint(posix.SHUT_RDWR))

template posixRead(fd: cint, buf: pointer, n: int): int =
  ## stdin's raw read, spelled explicitly so it cannot be confused with
  ## syncio's buffered readLine (which must never run on the worker).
  posix.read(fd, buf, n)

# C's allocator, not Nim's. The worker may not allocate through the collector
# (see the cross-thread contract in tuck_async), so a result buffer it fills
# has to come from here and be freed by the scheduler thread after the copy.
proc cMalloc(size: csize_t): pointer {.importc: "malloc", header: "<stdlib.h>".}
proc cRealloc(p: pointer, size: csize_t): pointer
  {.importc: "realloc", header: "<stdlib.h>".}
proc cFree(p: pointer) {.importc: "free", header: "<stdlib.h>".}

type IoStatus = enum
  ## What the blocking worker concluded. An enum rather than a coded int so a
  ## `case` over it is exhaustive-checked and a new outcome cannot be silently
  ## unhandled at a call site.
  iosOk
  iosNotFound
  iosIoFailed
  iosAccessDenied
  iosEndOfInput

when defined(android):
  # Logcat takes whole lines: `print` gathers a line until `printLine` ends it.
  var tuckLogPending {.threadvar.}: string

proc print*(text: string) =
  ## Writes `text` to stdout with no newline.
  when defined(android): tuckLogPending.add text
  else: stdout.write(text)
proc printLine*(text: string) =
  ## Writes `text` and a newline to stdout. Two plain writes: `writeLine` takes
  ## a varargs of `$` conversions, which copies every string it is given.
  when defined(android):
    tuckLog(tuckLogInfo, tuckLogPending & text)
    tuckLogPending.setLen(0)
  else:
    stdout.write(text)
    stdout.write("\n")

proc tuckEcho*[T](x: T) =
  ## `x echo`. Nim's `echo` builds a text of whatever it is given, a string
  ## too, and leaves it: nothing collects under `--mm:none`. The line goes out
  ## in one write, so two threads' lines do not mix.
  mixin `$`
  when T is string:
    when defined(android): printLine(x)
    else:
      var line = newStringOfCap(x.len + 1)
      line.add x
      line.add '\n'
      stdout.write(line)
      flushFile(stdout)
      tuckDrop(line)
  else:
    var text = $x
    tuckEcho(text)
    tuckDrop(text)

proc printError*(text: string) =
  ## Writes `text` and a newline to stderr, at once.
  when defined(android): tuckLog(tuckLogError, text)
  else:
    stderr.write(text)   # host only: Android logs above
    stderr.write("\n")   # host only
    stderr.flushFile()

type
  ReadLineReq = object
    ## Caller-allocated, caller-freed, and reachable only from the parked
    ## coroutine's stack — see the cross-thread contract in tuck_async. The
    ## buffer is a fixed array rather than a string precisely because the
    ## worker may not touch GC memory.
    buf: array[4096, char]
    len: int
    status: IoStatus

proc readLineWorker(arg: pointer) {.nimcall, gcsafe.} =
  ## Runs on the blocking thread. Raw read(2) on stdin — no Nim I/O, no
  ## allocation, nothing that could reach the collector.
  let r = cast[ptr ReadLineReq](arg)
  var i = 0
  while i < r.buf.len:
    var c: char
    let n = posixRead(cint(0), addr c, 1)
    if n < 0:
      r.status = iosIoFailed
      return
    if n == 0:                      # EOF
      if i == 0: r.status = iosEndOfInput
      break
    if c == '\n': break
    r.buf[i] = c
    i.inc
  r.len = i

proc readLine*(): TuckResult[tuple[line: string]] =
  ## Blocks on user input, so it runs on the blocking thread: stdin has no
  ## readiness the reactor could await, and waiting for it inline would stop
  ## every timer and actor in the process until someone hits enter.
  var req = ReadLineReq(len: 0, status: iosOk)
  tuckSubmitBlocking(readLineWorker, addr req)
  case req.status
  of iosEndOfInput:
    terr[tuple[line: string]](errCode("console/IoError.EndOfInput"))
  of iosOk:
    var line = newString(req.len)
    for i in 0 ..< req.len: line[i] = req.buf[i]
    tok((line: tuckMove(line)))
  of iosIoFailed, iosNotFound, iosAccessDenied:
    terr[tuple[line: string]](errCode("console/IoError.IoFailed"))

# The command line is not in the OS half: every tool reads it, and most open
# nothing else.
from std/cmdline import paramCount, paramStr

proc argCount*(): tuple[total: int] =
  ## How many command-line arguments were passed, not counting the program.
  ## `total`, not `count`: std/seq's fn `count` would make a `count` field
  ## unreadable in any module importing both (A83).
  (total: paramCount())
proc argAt*(index: int): tuple[arg: string] =
  ## Command-line argument `index` (1-based; 0 is the program); "" outside
  ## 0 .. argCount, as on Odin and D (A85) — paramStr raises instead.
  if index < 0 or index > paramCount(): return (arg: "")
  (arg: paramStr(index))

when not defined(tuckNoOs):
  include "tuck_rt_os"

proc exit*(code: int) {.noreturn.} =
  ## Ends the process with `code` at once.
  quit(code)

proc monoNs*(): tuple[ns: uint64] =
  ## Monotonic nanoseconds: never steps back, unlike the wall clock.
  (ns: uint64(tuckMonoNs()))

proc nowMs*(): tuple[epochMs: uint64] =
  ## Wall-clock time in milliseconds since the Unix epoch.
  (epochMs: uint64(tuckWallMs()))
proc sleepMs*(ms: uint32) =
  ## The reactor's timer, NOT the worker and NOT os.sleep. A sleep is the one
  ## "blocking" op that was never blocking-by-nature: waiting for a deadline is
  ## exactly what a timerfd does, so tuckSleep suspends only this coroutine
  ## while everything else keeps running. Offloading it would burn a thread to
  ## reproduce what the reactor already does for free.
  ##
  ## os.sleep here used to halt the process: the scheduler, the reactor, every
  ## actor and every timer, for the full duration.
  ## inCoroutine rather than a bare `running()`: --threads:on puts
  ## system.running(Thread) in scope, which otherwise wins overload resolution.
  tuckSleep(int(ms))   # from main, the scheduler runs for the duration

# Memory-mapped registers (spec 8): every access is a volatile load or store, so
# the optimiser cannot cache a read across statements or drop a write.
proc tuckVolatileLoad*(p: ptr uint32): uint32 {.inline.} =
  {.emit: "`result` = *(volatile NU32*)`p`;".}

proc tuckVolatileStore*(p: ptr uint32, v: uint32) {.inline.} =
  {.emit: "*(volatile NU32*)`p` = `v`;".}

# std/math — elementary float functions, direct passthroughs to Nim's own.
proc sqrt*(value: float64): float64 =
  ## Square root.
  stdmath.sqrt(value)
proc pow*(base, exp: float64): float64 =
  ## `base` raised to `exp`.
  stdmath.pow(base, exp)
proc sin*(value: float64): float64 =
  ## Sine of an angle in radians.
  stdmath.sin(value)
proc cos*(value: float64): float64 =
  ## Cosine of an angle in radians.
  stdmath.cos(value)
proc ln*(value: float64): float64 =
  ## Natural logarithm; the caller has already ruled out zero and negatives.
  stdmath.ln(value)

# std/hash — FNV-1a, 64-bit. Same algorithm as errCode above (32-bit,
# compile-time only); this is the runtime, arbitrary-length variant.
proc hash*(data: string): uint64 =
  ## 64-bit FNV-1a of the string's bytes.
  result = 14695981039346656037'u64
  for c in data:
    result = (result xor uint64(ord(c))) * 1099511628211'u64

proc tuckMix(x: uint64): uint64 =
  ## splitmix64's finalizer: spreads an integer's bits so the low ones, which a
  ## table indexes by, depend on all of them. The same on every backend.
  var z = x + 0x9e3779b97f4a7c15'u64
  z = (z xor (z shr 30)) * 0xbf58476d1ce4e5b9'u64
  z = (z xor (z shr 27)) * 0x94d049bb133111eb'u64
  z xor (z shr 31)

proc hashKey*[T](key: T): uint64 =
  ## The hash of any key a table can hold: a string by its bytes (FNV-1a, as
  ## `hash`), an integer, bool or enum by value, anything else by its text.
  when T is string: hash(key)
  elif T is SomeUnsignedInt: tuckMix(uint64(key))
  elif T is SomeSignedInt: tuckMix(cast[uint64](int64(key)))
  elif T is bool or T is enum: tuckMix(uint64(ord(key)))
  else:
    var text = $key
    result = hash(text)
    tuckDrop(text)

# The single runtime facade: tuck_rt re-exports the async runtime so every
# emitted program imports ONLY tuck_rt and reaches rt AND async names
# (readFile, waitUntil, openSource, ...) uniformly. arsenal is bundled as the
# base runtime. A name defined in both modules is a Nim redefinition error at
# stdlib-compile time — the intended hard error, the stdlib author's to fix.
# (The import itself is up with the externs, which call into it.)
proc tuckPingUs*(handle: pointer, withinMs: int): TuckResult[int] =
  ## `Actor.pingUs {withinMs: n}` — the actor's answer delay in microseconds,
  ## or absent when it did not answer in time. The probe is tuck_async's; the
  ## result type is here because that module cannot see TuckResult.
  let ns = tuckPingNs(handle, withinMs)
  if ns < 0: tnone[int]() else: tok(int(ns div 1000))

export tuck_async
