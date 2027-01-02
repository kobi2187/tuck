## compiler/tuck_coro.nim
##
## Coroutine engine for tuck_async: a flattened, minimal vendoring of the five
## arsenal modules Tuck actually uses (minicoro coroutines, scheduler,
## eventloop), taken from /home/kl/prog/arsenal2 (the tree Tuck was built and
## benchmarked against). Arsenal is no longer an external dependency: the
## installed nimble package lagged this tree and lacked waitTimer/VMEM stacks.
##
## Bundled C lives in compiler/vendor/minicoro (MIT, Eduardo Bart), built with
## MCO_USE_VMEM_ALLOCATOR so a coroutine stack is an mmap reservation and only
## touched pages cost RAM — what tuck_async's 1MB TuckStackSize relies on.
## Arsenal's dispatcher also carried a libaco backend. It was never vendored
## or selected here, and its dead branches were removed 2026-09-28.
##
## Upstream: github.com/kobi2187/arsenal — keep edits minimal so this stays
## diffable against it.

from std/posix import SocketHandle
import ./tuck_poll
import std/tables
import ./tuck_mem
import ./tuck_say   # tuckSay: stderr, logcat on Android, the console on metal
import ./tuck_sl   # stackless frames are ready work too (#216)
import ./tuck_holders   # who runs in a coroutine, as a holder of resources
when defined(tuckLib): import ./tuck_gate

# ===========================================================================
# from arsenal/minicoro.nim
# ===========================================================================
## minicoro Backend - Portable Coroutine Library
## ==============================================
##
## Bindings to minicoro - a single-header, portable coroutine library.
## Works on all platforms including Windows.
##
## Features:
## - Single header library (easy to integrate)
## - Cross-platform (Windows, Linux, macOS, ARM, RISC-V, WebAssembly)
## - Good performance (~20-50ns context switches)
## - Supports custom allocators
## - Storage system for passing values
##
## Usage:
## - On Unix: uses assembly (x86_64, ARM64, RISC-V) or ucontext fallback
## - On Windows: uses assembly (x86_64) or Windows fibers


# =============================================================================
# Compile minicoro (header-only, needs MINICORO_IMPL defined once)
# =============================================================================

const minicoroPath = block:
  let here = currentSourcePath()
  here[0 ..< here.len - "tuck_coro.nim".len] & "vendor/minicoro"

# minicoro is header-only: one C file holds its code. A file of its own, not an
# `{.emit.}`: Nim's incremental mode puts an emitted text in several objects.
#
# MCO_USE_VMEM_ALLOCATOR: allocate coroutine stacks with raw mmap (POSIX) /
# VirtualAlloc (Windows) instead of calloc. The stack is a virtual reservation
# — physical pages fault in only as the stack is used — so a large nominal
# stack (e.g. 1MB) costs only the RAM a coroutine actually touches. Lets many
# coroutines each reserve a generous stack without committing the memory, and
# removes the small-fixed-stack overflow risk for deep recursion.
{.compile: "tuck_minicoro.c".}

{.passC: "-I" & minicoroPath.}

# =============================================================================
# minicoro Types
# =============================================================================

type
  McoState* {.importc: "mco_state", header: "minicoro.h".} = enum
    ## Coroutine states
    MCO_DEAD = 0      ## Finished or uninitialized
    MCO_NORMAL = 1    ## Active but not running (resumed another)
    MCO_RUNNING = 2   ## Currently executing
    MCO_SUSPENDED = 3 ## Suspended (yielded or not started)

  McoResult* {.importc: "mco_result", header: "minicoro.h".} = enum
    ## Result codes from minicoro operations
    MCO_SUCCESS = 0
    MCO_GENERIC_ERROR
    MCO_INVALID_POINTER
    MCO_INVALID_COROUTINE
    MCO_NOT_SUSPENDED
    MCO_NOT_RUNNING
    MCO_MAKE_CONTEXT_ERROR
    MCO_SWITCH_CONTEXT_ERROR
    MCO_NOT_ENOUGH_SPACE
    MCO_OUT_OF_MEMORY
    MCO_INVALID_ARGUMENTS
    MCO_INVALID_OPERATION
    MCO_STACK_OVERFLOW

  McoFunc* = proc(co: ptr McoCoro) {.cdecl.}
    ## Coroutine entry function type

  McoCoro* {.importc: "mco_coro", header: "minicoro.h", incompleteStruct.} = object
    ## Opaque coroutine handle

  McoDesc* {.importc: "mco_desc", header: "minicoro.h".} = object
    ## Coroutine creation descriptor
    `func`*: McoFunc       ## Entry point function
    user_data*: pointer    ## User data pointer
    alloc_cb*: pointer     ## Custom allocator (optional)
    dealloc_cb*: pointer   ## Custom deallocator (optional)
    allocator_data*: pointer
    storage_size*: csize_t ## Storage buffer size
    coro_size*: csize_t    ## Internal
    stack_size*: csize_t   ## Stack size in bytes

# =============================================================================
# minicoro Functions
# =============================================================================

proc mco_desc_init*(fn: McoFunc, stack_size: csize_t): McoDesc {.cdecl, importc, header: "minicoro.h".}
  ## Initialize a coroutine descriptor.
  ## stack_size: 0 for default (56KB), or custom size

proc mco_create*(out_co: ptr ptr McoCoro, desc: ptr McoDesc): McoResult {.cdecl, importc, header: "minicoro.h".}
  ## Create a new coroutine.
  ## out_co: Output pointer for coroutine handle
  ## desc: Creation parameters
  ## Returns MCO_SUCCESS on success

proc mco_destroy*(co: ptr McoCoro): McoResult {.cdecl, importc, header: "minicoro.h".}
  ## Destroy a coroutine. Must be DEAD or SUSPENDED.

proc mco_resume*(co: ptr McoCoro): McoResult {.cdecl, importc, header: "minicoro.h".}
  ## Resume a suspended coroutine.

proc mco_yield*(co: ptr McoCoro): McoResult {.cdecl, importc, header: "minicoro.h".}
  ## Yield from current coroutine.

proc mco_status*(co: ptr McoCoro): McoState {.cdecl, importc, header: "minicoro.h".}
  ## Get coroutine state.

proc mco_get_user_data*(co: ptr McoCoro): pointer {.cdecl, importc, header: "minicoro.h".}
  ## Get user data set during creation.

proc mco_running*(): ptr McoCoro {.cdecl, importc, header: "minicoro.h".}
  ## Get the currently running coroutine, or nil.

proc mco_result_description*(res: McoResult): cstring {.cdecl, importc, header: "minicoro.h".}
  ## Get description string for a result code.

# Storage API for passing data between yield/resume
proc mco_push*(co: ptr McoCoro, src: pointer, len: csize_t): McoResult {.cdecl, importc, header: "minicoro.h".}
proc mco_pop*(co: ptr McoCoro, dest: pointer, len: csize_t): McoResult {.cdecl, importc, header: "minicoro.h".}
proc mco_peek*(co: ptr McoCoro, dest: pointer, len: csize_t): McoResult {.cdecl, importc, header: "minicoro.h".}
proc mco_get_bytes_stored*(co: ptr McoCoro): csize_t {.cdecl, importc, header: "minicoro.h".}

# =============================================================================
# Nim Helper Functions
# =============================================================================

proc isDead*(co: ptr McoCoro): bool {.inline.} =
  ## Has this minicoro coroutine returned from its entry function? A dead
  ## coroutine can never be resumed.
  mco_status(co) == MCO_DEAD

proc isSuspended*(co: ptr McoCoro): bool {.inline.} =
  ## Is this minicoro coroutine parked at a yield (or not yet started), and so
  ## resumable?
  mco_status(co) == MCO_SUSPENDED

proc isRunning*(co: ptr McoCoro): bool {.inline.} =
  ## Is this minicoro coroutine the one currently executing on this thread?
  mco_status(co) == MCO_RUNNING

proc checkResult*(res: McoResult) {.inline.} =
  ## Raise exception on error
  if res != MCO_SUCCESS:
    raise newException(CatchableError, "minicoro error: " & $mco_result_description(res))

template mcoYield*() =
  ## Yield from current coroutine (convenience)
  discard mco_yield(mco_running())

# ===========================================================================
# from arsenal/backend.nim
# ===========================================================================
## Coroutine Backend Dispatcher
## ============================



# =============================================================================
# Stack sizes
# =============================================================================

const
  # Stack sizes
  DefaultStackSize* = 256 * 1024  ## 256KB default stack
  MinStackSize* = 2 * 1024       ## 2KB minimum
  MaxStackSize* = 8 * 1024 * 1024  ## 8MB maximum

# =============================================================================
# Unified Backend Type
# =============================================================================

type
  UnifiedBackend* = object
    ## A minicoro coroutine: its handle and the descriptor it was made from.
    ## (Arsenal's dispatcher also had a libaco arm; it was never vendored or
    ## selected here, and was removed 2026-09-28.)
    handle*: ptr McoCoro
    desc*: McoDesc

# =============================================================================
# Global State
# =============================================================================

var
  backendInitialized {.threadvar.}: bool

# =============================================================================
# Backend Operations
# =============================================================================

proc initBackend*() =
  ## Initialize coroutine backend for current thread. minicoro needs no
  ## per-thread setup; this only records that it ran.
  if backendInitialized: return
  backendInitialized = true

proc switchesStacks(): cint {.cdecl, importc: "tuck_switches_stacks".}

proc createBackend*(fn: pointer, stackSize: int, userData: pointer): UnifiedBackend =
  ## Create a new coroutine backend
  if not backendInitialized:
    initBackend()
  if switchesStacks() == 0:
    quit("tuck: this program waits on a stack of its own, which ftlc cannot switch to: build it without TUCK_CC=ftlc", 70)
  var desc = mco_desc_init(cast[McoFunc](fn), stackSize.csize_t)
  desc.user_data = userData
  let res = mco_create(addr result.handle, addr desc)
  if res != MCO_SUCCESS:
    raise newException(ValueError, "Failed to create minicoro coroutine: " & $res)

proc resume*(backend: UnifiedBackend) {.raises: [].} =
  ## Switches into the coroutine until it yields or finishes. A failed switch
  ## means a corrupt coroutine or stack and quits the process.
  let res = mco_resume(backend.handle)
  if res != MCO_SUCCESS:
    # A failed switch means the coroutine or its stack is corrupt; there is
    # nothing to recover to. Trapping keeps this proc non-raising, which is
    # what stops Nim threading an error flag through every switch.
    quit("tuck: failed to resume coroutine (minicoro error " & $res & ")")

proc yieldBackend*() =
  ## Switches from the running coroutine back to whoever resumed it.
  mcoYield()

proc exitBackend*() =
  ## Exit the current coroutine. minicoro needs nothing: the entry function
  ## returning is the exit.
  discard

proc destroy*(backend: var UnifiedBackend) =
  ## Frees the backend coroutine and clears the handle, so a second destroy
  ## is a no-op.
  if backend.handle != nil:
    discard mco_destroy(backend.handle)
    backend.handle = nil

proc isFinished*(backend: UnifiedBackend): bool {.inline.} =
  ## Has the backend coroutine run to the end of its entry function?
  isDead(backend.handle)

proc getUserData*(backend: UnifiedBackend): pointer {.inline.} =
  ## The pointer given to the backend coroutine at creation — the `Coroutine`
  ## object it belongs to.
  mco_get_user_data(backend.handle)

# ===========================================================================
# from arsenal/coroutine.nim
# ===========================================================================
## Coroutine - Lightweight Cooperative Threading
## =============================================
##
## Coroutines are lightweight, cooperatively-scheduled execution contexts.
## Unlike OS threads, coroutines:
## - Have tiny stacks (2-64KB vs 1-8MB for threads)
## - Switch in ~10-50ns (vs ~1-10µs for threads)
## - Don't require kernel involvement
## - Must explicitly yield control
##
## The context switch is minicoro's (vendored; see the top of this file).
##
## Usage:
## ```nim
## # Create a coroutine
## let coro = newCoroutine(proc() =
##   echo "Hello from coroutine!"
##   coroYield()  # Suspend execution
##   echo "Resumed!"
## )
##
## coro.resume()  # Prints "Hello from coroutine!"
## coro.resume()  # Prints "Resumed!"
## # Coroutine is now finished
## ```


{.push stackTrace: off.}

type
  CoroutineState* = enum
    ## Current state of a coroutine.
    csReady       ## Created but never resumed
    csRunning     ## Currently executing
    csSuspended   ## Yielded, waiting to be resumed
    csFinished    ## Execution completed

  CoroutineError* = object of CatchableError
    ## Error raised when coroutine operations fail.

  CoroutineProc* = proc() {.closure, gcsafe.}
    ## The type of procedure a coroutine executes.
    ## Must be a closure (captures environment) and GC-safe.

  CoroutineObj = object
    ## Internal coroutine object
    state*: CoroutineState
    entryPoint: CoroutineProc
    ownsEntry: bool      ## the closure's environment is this coroutine's alone
    backend: UnifiedBackend
    nextIdle*: ptr CoroutineObj   ## a library's: the next one waiting for a
                                  ## condition (tuck_lib.nim)
    owner*: pointer     ## --actors:pool: the pinned actor whose handlers run
                        ## here, so code inside them knows whom it serves
    holder: uint32      ## who runs in it (tuck_holders.nim): its spawner's
                        ## until a task in it enters

type
  Coroutine* = ptr CoroutineObj
    ## High-level coroutine wrapper providing a safe interface.
    ##
    ## A RAW POINTER, manually allocated — not `ref CoroutineObj`, and that is
    ## a deliberate ARC decision, not the default. Under `ref`, the ready
    ## queue (a Deque[Coroutine]) inserted a genuine incref/decref pair on
    ## every push/pop — measured (benches/SCORES.md, 2026-07-28) at 1.55x the
    ## cost of a pointer deque, and it is exactly the same class of cost
    ## `activeCoroutine` being a `ptr` instead of `ref` already removed from
    ## the switch itself. `alloc0`/`dealloc` replace `new`/ARC's automatic
    ## `=destroy`; `destroyCoroutine` below is now the explicit reap step
    ## that `=destroy` used to run implicitly.
    ##
    ## Safe for the SAME reason D's and Odin's raw-pointer coroutines are
    ## safe: `--mm:arc` is pure deterministic refcounting, never a tracing
    ## collector — there is no "scan the stack for live roots" step for ARC
    ## to fail at the way a tracing GC's would on an unregistered minicoro
    ## stack. The one thing manual allocation loses that `=destroy` gave for
    ## free is running field destructors on free: `dealloc` does not do that,
    ## so `destroyCoroutine` resets `entryPoint` to nil first (decref-ing its
    ## captured closure environment, if any) before freeing the block.

proc destroyCoroutine*(c: Coroutine) =
  ## Explicit reap step, mirroring tuckrt/tuck_coro.odin's/tuck_coro.d's
  ## destroyCoroutine — the code `ref CoroutineObj`'s `=destroy` used to run
  ## automatically. Call exactly once, when a coroutine is observed finished
  ## and is about to be dropped (see runNext).
  if c == nil: return
  if c.backend.handle != nil:
    destroy(c.backend)
  # An environment made for this coroutine alone (`tuckSpawnOwned`) is freed
  # with it; one shared with other closures of the same frame never is.
  if c.ownsEntry and c.entryPoint != nil: dealloc(rawEnv(c.entryPoint))
  c.entryPoint = nil
  dealloc(c)

proc ownEntry*(c: Coroutine) =
  ## The entry closure's environment belongs to `c` and goes with it.
  c.ownsEntry = true

# =============================================================================
# Error Helpers
# =============================================================================

proc raiseCoroutineError(msg: string) {.noinline, noreturn, stackTrace: off.} =
  ## Raises a `CoroutineError` with `msg`. Kept out of line (and without a
  ## stack-trace frame) so the hot switch paths stay small.
  var e: ref CoroutineError
  new(e)
  e.msg = msg
  raise e

# =============================================================================
# Current Coroutine (Thread Local)
# =============================================================================

var activeCoroutine {.threadvar.}: ptr CoroutineObj
  ## The currently running coroutine in this thread, or nil in main context.
  ## Renamed from arsenal's `currentCoroutine`: flattening put it in the same
  ## scope as scheduler.nim's exported `currentCoroutine()` proc, a different
  ## thing (the scheduler's own view) that must keep its name.
  ##
  ## A RAW POINTER, not a ref, and that is a deliberate ARC decision. As a ref
  ## every read compiled to an `eqcopy` CALL plus an error-flag branch in the
  ## generated C — twice per context switch, on the hottest path there is.
  ##
  ## `Coroutine` (below) is ALSO a raw pointer now, manually allocated —
  ## a coroutine is never garbage collected, only explicitly reaped by
  ## `destroyCoroutine` once `runNext` observes it finished. So this and
  ## `Coroutine` are the same representation; `running()` is a plain read.

proc running*(): Coroutine =
  ## Get the currently running coroutine, or nil if not in a coroutine.
  ## `Coroutine` and `activeCoroutine`'s own type are now the same raw
  ## pointer, so this is a plain read — no view-to-owner conversion needed.
  activeCoroutine

proc inCoroutine*(): bool =
  ## Check if currently executing within a coroutine.
  activeCoroutine != nil

# =============================================================================
# Trampoline (C -> Nim bridge)
# =============================================================================

proc trampoline(co: ptr McoCoro) {.cdecl, stackTrace: off.} =
  ## Trampoline for minicoro (takes coroutine pointer)
  let arg = mco_get_user_data(co)
  let coro = cast[ptr CoroutineObj](arg)
  
  try:
    coro[].entryPoint()
  except CatchableError as e:
    tuckSay("Error in coroutine: " & e.msg)
  finally:
    coro[].state = csFinished
    # minicoro just returns

# =============================================================================
# Coroutine Creation
# =============================================================================

proc newCoroutine*(fn: CoroutineProc, stackSize: int = DefaultStackSize): Coroutine =
  ## Create a new coroutine with the given entry point.
  ##
  ## Manually allocated (`alloc0`, not `new`) — see Coroutine's own doc
  ## comment. `alloc0` zero-inits the block, so `entryPoint` starts as a
  ## valid empty closure (nil funcptr, nil env) before the assignment below
  ## gives it a real one.
  result = cast[Coroutine](alloc0(sizeof(CoroutineObj)))
  result.state = csReady
  result.entryPoint = fn
  result.holder = tuckHolderCur
  
  # Create backend with trampoline
  # We pass `result` (the Coroutine object) as user data
  result.backend = createBackend(
    cast[pointer](trampoline), 
    stackSize, 
    cast[pointer](result)
  )

proc newCoroutine*(fn: proc() {.nimcall, gcsafe.}, stackSize: int = DefaultStackSize): Coroutine =
  ## Overload for non-closure procedures.
  let closureFn: CoroutineProc = proc() = fn()
  newCoroutine(closureFn, stackSize)

# =============================================================================
# Coroutine Operations
# =============================================================================

proc resume*(c: Coroutine) {.raises: [].} =
  ## Resume execution of a suspended coroutine.
  ##
  ## `{.raises: [].}` for the same reason as coroYield: the error-flag
  ## machinery Nim emits around a possibly-raising proc costs more than the
  ## switch itself. Resuming a finished or already-running coroutine is a
  ## programmer error, so it traps.
  if c.state == csFinished:
    quit("tuck: cannot resume a finished coroutine")
  if c.state == csRunning:
    quit("tuck: coroutine is already running")

  c.state = csRunning

  # `c` and `activeCoroutine` are the same pointer type now (both raw,
  # manually allocated) — no view/owner distinction, no cast needed.
  let prevCoro = activeCoroutine
  activeCoroutine = c
  let prevHolder = tuckHolderCur
  tuckHolderCur = c.holder

  # No try/finally: with `raises: []` nothing here can unwind, so the
  # restore below always runs and the guard only costs code size.
  resume(c.backend)

  c.holder = tuckHolderCur
  tuckHolderCur = prevHolder
  activeCoroutine = prevCoro
  if isFinished(c.backend):
    c.state = csFinished
  else:
    c.state = csSuspended

proc isFinished*(c: Coroutine): bool {.inline.} =
  ## Has this coroutine's body returned?
  c.state == csFinished
proc isRunning*(c: Coroutine): bool {.inline.} =
  ## Is this coroutine the one executing now?
  c.state == csRunning
proc isSuspended*(c: Coroutine): bool {.inline.} =
  ## Is this coroutine parked at a yield, waiting to be resumed?
  c.state == csSuspended

# =============================================================================
# Yield
# =============================================================================

proc coroYield*() {.stackTrace: off, raises: [].} =
  ## Yield execution back to the caller of `resume()`.
  ##
  ## `{.raises: [].}` is load-bearing, not decoration: without it Nim threads
  ## an error flag through this proc, so the generated C fetches
  ## nimErrorFlag() and branches after every statement — twice per switch, on
  ## the hottest path in the runtime. Yielding outside a coroutine is a
  ## PROGRAMMER error, not a recoverable one, so it traps instead of raising.
  let c = activeCoroutine
  if c == nil:
    # not raiseCoroutineError: raising here is what forces the error-flag
    # machinery into the generated C
    quit("tuck: cannot yield outside a coroutine")

  c.state = csSuspended
  yieldBackend()
  c.state = csRunning

# =============================================================================
# Current Coroutine
# =============================================================================

# Moved to top of file


{.pop.}

# ===========================================================================
# from arsenal/scheduler.nim
# ===========================================================================
## Coroutine Scheduler
## ===================
##
## Simple round-robin scheduler for coroutines.
## Manages the ready queue and handles blocking/waking.


template dbg(args: varargs[untyped]) =
  ## Debug tracing, silent unless compiled with -d:arsenalDebug.
  when defined(arsenalDebug):
    echo args
    flushFile(stdout)

type
  Scheduler* = object
    ## Simple round-robin coroutine scheduler.
    ##
    ## The ready queue is a MANUALLY MANAGED ring buffer (realloc/moveMem),
    ## not `Deque[Coroutine]` — mirrors tuck_coro.d's readyQueue exactly, for
    ## the exact reason recorded there and in benches/SCORES.md (2026-07-28):
    ## a `Deque[Coroutine]` inserted a genuine incref/decref pair on every
    ## push/pop when `Coroutine` was `ref`, measured at 1.55x the cost of a
    ## pointer deque. `Coroutine` is a raw pointer now (see its own doc
    ## comment), so a GC-aware container buys nothing here and only pays the
    ## Deque's own generic overhead (bounds checks, wraparound arithmetic) on
    ## top. No `Coroutine` here is ever ARC-owned — none of this needs `=copy`
    ## or `=destroy` hooks, unlike Deque[ref T]'s storage.
    readyQueue: ptr UncheckedArray[Coroutine]
    readyHead, readyTail, readyCap: int   ## next-to-run, next-free-slot, capacity
    currentCoro: Coroutine

when defined(tuckLib):
  tuckPerSide(globalScheduler, Scheduler)
  # The whole library's, guarded by its gate (tuck_lib.nim).
else:
  var globalScheduler {.threadvar.}: Scheduler
    ## Thread-local scheduler instance

proc readyCount(s: Scheduler): int {.inline.} =
  ## How many coroutines are queued to run: the live span of the ring
  ## buffer, head to tail.
  s.readyTail - s.readyHead

proc growReadyQueue(s: var Scheduler) =
  ## Doubles the ready queue's capacity (64 to start). Raw `realloc`: the
  ## queue holds plain pointers, never ARC-owned values.
  let newCap = if s.readyCap == 0: 64 else: s.readyCap * 2
  let p = cast[ptr UncheckedArray[Coroutine]](
    realloc(s.readyQueue, newCap * sizeof(Coroutine)))
  s.readyQueue = p
  s.readyCap = newCap

proc ready*(coro: Coroutine) =
  ## Add a coroutine to the ready queue.
  if coro == nil or coro.isFinished(): return
  dbg "[Scheduler] Adding coroutine to readyQueue. New len: ", globalScheduler.readyCount + 1
  if globalScheduler.readyTail == globalScheduler.readyCap:
    # Reclaim the consumed prefix before growing: a long-running program
    # would otherwise walk the buffer forever.
    if globalScheduler.readyHead > 0:
      moveMem(addr globalScheduler.readyQueue[0],
              addr globalScheduler.readyQueue[globalScheduler.readyHead],
              globalScheduler.readyCount * sizeof(Coroutine))
      globalScheduler.readyTail -= globalScheduler.readyHead
      globalScheduler.readyHead = 0
    if globalScheduler.readyTail == globalScheduler.readyCap:
      growReadyQueue(globalScheduler)
  globalScheduler.readyQueue[globalScheduler.readyTail] = coro
  inc globalScheduler.readyTail

proc schedule*(coro: Coroutine) =
  ## Alias for ready - add coroutine to scheduler.
  ready(coro)

proc spawn*(fn: proc() {.closure, gcsafe.}): Coroutine =
  ## Create a new coroutine and add it to the ready queue.
  result = newCoroutine(fn)
  ready(result)

proc takeReady(): Coroutine =
  ## Pops the next coroutine to run in FIFO order, or nil when none is ready.
  if globalScheduler.readyCount == 0: return nil
  result = globalScheduler.readyQueue[globalScheduler.readyHead]
  inc globalScheduler.readyHead

const LookEvery = 64
var steps {.threadvar.}: int       ## since this thread looked at its reactor
var framed {.threadvar.}: bool     ## the last step was a frame's

proc lookAround()                  ## what became ready meanwhile, if anything waits

proc takesTurn*(): bool =
  ## Counts a statement that may wait. True: the one running has had its turn.
  result = tuckTurnOver()
  if result: steps = LookEvery     # a long one: see what came meanwhile

proc runNext*(): bool =
  ## Run the next coroutine in the ready queue.
  ## Returns false if no coroutines are ready.
  ##
  ## Frames and coroutines go by turns, and the reactor is looked at now and
  ## then: work that is always ready kept the rest from ever running (#360).
  ##
  ## Stackless frames (#216) are ready work too: every loop that waits by
  ## stepping the scheduler — `main` awaiting, lending its thread to an fd,
  ## waiting for an actor — must run them, or a frame nobody awaits by slot
  ## never runs at all. A build without frames has an empty list here.
  inc steps
  if steps >= LookEvery: lookAround()
  framed = not (framed and globalScheduler.readyCount > 0) and tuckSlRunOne()
  if framed: return true
  let coro = takeReady()
  if coro == nil:
    return false

  dbg "[Scheduler] Popped coroutine from readyQueue. Remaining len: ", globalScheduler.readyCount
  if coro.isFinished():
    # Defensive: `ready` already refuses to queue a finished coroutine, so
    # this should not happen in practice. Reap rather than leak if it does.
    destroyCoroutine(coro)
    return globalScheduler.readyCount > 0

  globalScheduler.currentCoro = coro
  when defined(tuckLib):
    if not tuckOnActor(): tuckGateTouch()
  tuckCalls = 0
  dbg "[Scheduler] Resuming coroutine..."
  coro.resume()
  dbg "[Scheduler] Coroutine returned/suspended."
  globalScheduler.currentCoro = nil

  # No re-queue decision made here: every yield point already made it.
  # tuckYield re-schedules itself before suspending; an I/O park (tuck_async's
  # gLoop.waitFor*) deliberately does not — the reactor re-queues those once
  # their fd/timer fires. A coroutine observed finished is reaped here, the
  # one place that sees every coroutine exactly once per run.
  if coro.isFinished():
    destroyCoroutine(coro)
  return true

proc runAll*() =
  ## Run all coroutines until none are ready.
  while runNext():
    discard

proc runUntilEmpty*() =
  ## Run scheduler until ready queue is empty.
  runAll()

proc hasPending*(): bool =
  ## Check if there are pending coroutines, or stackless frames (#216).
  globalScheduler.readyCount > 0 or tuckSlHasReady()

proc currentCoroutine*(): Coroutine =
  ## Get the currently running coroutine (scheduler context).
  globalScheduler.currentCoro

# ===========================================================================
# from arsenal/eventloop.nim
# ===========================================================================
## Event Loop Foundation
## =====================
##
## Asynchronous I/O event loop that integrates with coroutines.
## Supports epoll (Linux), kqueue (macOS/BSD), IOCP (Windows).
##
## The event loop runs in a dedicated coroutine and processes I/O events,
## resuming coroutines when their I/O operations complete.
##
## Usage:
## ```nim
## let loop = newEventLoop()
##
## # Register a socket for reading
## loop.addRead(socket, coro)
##
## # Run the event loop
## loop.run()
## ```


# `dbg` is already declared above (from arsenal/scheduler.nim); eventloop.nim's
# identical copy is dropped — flattening put both in one scope.

type
  Future*[T] = ref object
    ## Placeholder for async result (simplified for now).
    ## Full implementation would integrate with coroutine system.
    completed*: bool
    value*: T

  IoWaiter* = ref object
    ## A coroutine waiting for I/O.
    coro*: Coroutine
    kind*: EventKind
    isTimer*: bool           ## this waiter is the timeout side of a race
    pairFd*: int = -1         ## the other fd in a read-or-timeout race (-1 none)
    outcome*: ref bool       ## shared: set true if the TIMER won

  EventLoop* = ref object
    ## Central event loop for async I/O operations.
    ## Integrates with coroutine scheduler to resume coroutines
    ## when I/O operations complete.
    ## Uses std/selectors for cross-platform I/O multiplexing.
    stopped*: bool
    selector*: Selector[IoWaiter]  # Nim's selector (epoll/kqueue/IOCP wrapper)
    waiters*: Table[int, IoWaiter]  # fd -> waiting coroutine

  EventKind* = enum
    ## Types of I/O events we can wait for.
    ekRead        ## Readable (data available or connection ready)
    ekWrite       ## Writable (can send data)
    ekAccept      ## Incoming connection (server socket)
    ekConnect     ## Outgoing connection completed
    ekError       ## I/O error occurred

  IoRequest* = object
    ## An I/O operation request.
    ## When registered, the requesting coroutine is suspended
    ## until the operation completes or times out.
    fd*: int           ## File descriptor (socket, pipe, etc.)
    kind*: EventKind   ## What operation we want to monitor
    timeoutMs*: int    ## Timeout in milliseconds (0 = no timeout)

  IoResult* = object
    ## Result of an I/O operation.
    case kind*: EventKind
    of ekRead, ekWrite:
      bytesTransferred*: int  ## How many bytes were read/written
    of ekAccept:
      clientFd*: int          ## Accepted client socket
      clientAddr*: string     ## Client address
    of ekConnect:
      connected*: bool        ## Whether connection succeeded
    of ekError:
      errorCode*: int         ## System error code
      errorMsg*: string       ## Error description

# =============================================================================
# Event Loop Creation
# =============================================================================

proc newEventLoop*(): EventLoop =
  ## Create a new event loop using std/selectors.
  ## This provides cross-platform I/O multiplexing:
  ## - Linux: epoll
  ## - macOS/BSD: kqueue
  ## - Windows: IOCP/select
  result = EventLoop(
    stopped: false,
    selector: newSelector[IoWaiter](),
    waiters: initTable[int, IoWaiter]()
  )

proc destroy*(loop: EventLoop) =
  ## Clean up event loop resources.
  loop.selector.close()
  loop.waiters.clear()

# =============================================================================
# Event Registration
# =============================================================================

proc waitForRead*(loop: EventLoop, fd: int | SocketHandle) =
  ## Register interest in read events and yield current coroutine.
  ## The coroutine will be resumed when the fd is readable.
  let currentCoro = running()
  if currentCoro == nil:
    raise newException(IOError, "waitForRead called outside coroutine")

  # Create waiter
  let waiter = IoWaiter(coro: currentCoro, kind: ekRead)
  let fdInt = fd.int
  loop.waiters[fdInt] = waiter

  dbg "[EventLoop] Registering fd ", fdInt, " for READ..."
  # Register with selector (uses epoll/kqueue/IOCP under the hood)
  loop.selector.registerHandle(fdInt, {Event.Read}, waiter)

  # Yield until I/O is ready
  coroYield()

proc addBell*(loop: EventLoop, fd: int) =
  ## Bytes on `fd` end the loop's sleep. No coroutine waits for them: whoever
  ## runs the loop takes them out.
  loop.selector.registerHandle(fd, {Event.Read}, nil)

proc waitForWrite*(loop: EventLoop, fd: int | SocketHandle) =
  ## Register interest in write events and yield current coroutine.
  let currentCoro = running()
  if currentCoro == nil:
    raise newException(IOError, "waitForWrite called outside coroutine")

  let waiter = IoWaiter(coro: currentCoro, kind: ekWrite)
  let fdInt = fd.int
  loop.waiters[fdInt] = waiter

  dbg "[EventLoop] Registering fd ", fdInt, " for WRITE..."
  loop.selector.registerHandle(fdInt, {Event.Write}, waiter)

  coroYield()

proc removeWaiter*(loop: EventLoop, fd: int) =
  ## Remove a waiter for this fd.
  if loop.waiters.hasKey(fd):
    let w = loop.waiters[fd]
    try:
      loop.selector.unregister(fd)
    except:
      discard  # Already unregistered
    loop.waiters.del(fd)
    dealloc(cast[pointer](w))

# =============================================================================
# Event Loop Execution
# =============================================================================

proc waitForReadOrTimeout*(loop: EventLoop, fd: int | SocketHandle,
                           timeoutMs: int): bool =
  ## Suspend until `fd` is readable OR `timeoutMs` elapses, whichever first.
  ## Returns true if the fd became readable, false on timeout. Both the fd and
  ## a one-shot selector timer register the current coroutine; whichever fires
  ## resumes it, and runOnce unregisters the loser. All per-waiter state — no
  ## loop globals — so it is correct even if reused.
  let me = running()
  if me == nil:
    raise newException(IOError, "waitForReadOrTimeout called outside coroutine")
  let fdInt = fd.int
  let outcome = new(bool)   # set true by runOnce if the TIMER fired
  let ioWaiter = IoWaiter(coro: me, kind: ekRead, isTimer: false,
                          outcome: outcome)
  loop.waiters[fdInt] = ioWaiter
  loop.selector.registerHandle(fdInt, {Event.Read}, ioWaiter)
  let timerFd = loop.selector.registerTimer(timeoutMs, true, IoWaiter(
    coro: me, kind: ekError, isTimer: true, outcome: outcome))
  # pair them so whichever fires cancels the other
  loop.waiters[timerFd] = loop.selector.getData(timerFd)
  ioWaiter.pairFd = timerFd
  loop.waiters[timerFd].pairFd = fdInt
  coroYield()
  result = not outcome[]
  dealloc(cast[pointer](outcome))     # shared with the waiters; read and done

proc waitTimer*(loop: EventLoop, timeoutMs: int) =
  ## Suspend the current coroutine for `timeoutMs` (a cooperative sleep).
  ## A one-shot selector timer resumes it; runOnce unregisters the timer fd.
  let me = running()
  if me == nil:
    raise newException(IOError, "waitTimer called outside coroutine")
  let timerFd = loop.selector.registerTimer(timeoutMs, true,
                  IoWaiter(coro: me, kind: ekError, isTimer: true))
  loop.waiters[timerFd] = loop.selector.getData(timerFd)
  coroYield()

var beforeSleep*: proc () {.nimcall, gcsafe.}
  ## Run by a thread about to wait for the reactor or an fd: under
  ## `--actors:batch` it hands over the messages the thread has staged, or what
  ## it waits for may depend on one of them (A354).

proc aboutToSleep*() =
  if beforeSleep != nil: beforeSleep()

proc selectReady(loop: EventLoop, timeoutMs: int): seq[ReadyKey] =
  ## Wait for I/O events (std/selectors, cross-platform). In a library this is
  ## its own thread: the callers have the gate while it sleeps.
  if timeoutMs == 0: return loop.selector.select(0)
  aboutToSleep()
  when defined(tuckLib):
    if tuckOnActor(): return loop.selector.select(timeoutMs)
    tuckGateSleep()
  result = loop.selector.select(timeoutMs)
  when defined(tuckLib): tuckGateWoke()

proc endWaiter(loop: EventLoop, fd: int, waiter: IoWaiter): Coroutine =
  ## The wait on `fd` is over; the coroutine that waited, to be resumed.
  # read-or-timeout race: whichever side fires cancels the other, and the
  # timer side records that it won (outcome=true → the caller sees a timeout)
  let pair = waiter.pairFd
  if waiter.outcome != nil:
    waiter.outcome[] = waiter.isTimer
  result = waiter.coro
  # unregister this fd and its pair (the loser), and free their waiters:
  # nothing refers to one once it is out of the table and the selector
  for f in [fd, pair]:
    if f >= 0 and loop.waiters.hasKey(f):
      let w = loop.waiters[f]
      loop.waiters.del(f)
      try: loop.selector.unregister(f)
      except: discard
      dealloc(cast[pointer](w))

proc wakeWaiter*(loop: EventLoop, fd: int) =
  ## `fd` is about to be closed: who waits on it goes on now.
  if loop != nil and loop.waiters.hasKey(fd):
    ready(loop.endWaiter(fd, loop.waiters[fd]))

proc runOnce*(loop: EventLoop, timeoutMs: int = 100): bool =
  ## Process one batch of I/O events. Returns true if any events were processed.
  ## timeoutMs: How long to wait for events (default 100ms)

  var readyKeys = loop.selectReady(timeoutMs)
  defer: tuckDrop(readyKeys)         # `select` hands back a fresh seq each time

  if readyKeys.len == 0:
    return false

  # Resume coroutines that have I/O ready
  var resumed: seq[int]              # coros already woken this pass (by fd)
  defer: tuckDrop(resumed)
  for key in readyKeys:
    let waiter = loop.selector.getData(key.fd)
    let fd = key.fd.int
    dbg "[EventLoop] Event triggered on fd ", fd, " (Events: ", key.events, ")!"

    if waiter == nil:
      dbg "[EventLoop] Warning: Waiter for fd ", fd, " is nil!"
      continue

    let coro = loop.endWaiter(fd, waiter)
    let coroId = cast[int](coro)

    # resume the coroutine exactly once
    if coroId notin resumed:
      tuckPush(resumed, coroId)
      ready(coro)

  return readyKeys.len > 0

proc run*(loop: EventLoop) =
  ## Run the event loop. Processes I/O events and resumes coroutines.
  ## This runs until stop() is called or there are no more waiters.

  loop.stopped = false
  while not loop.stopped:
    # Drain the ready queue FIRST. Blocking in epoll before running work that
    # is already runnable costs the whole timeout on every pass: a spawned
    # coroutine with no pending I/O waited up to 100ms to start, and a program
    # doing N sequential offloads paid it N times (measured: a constant ~100ms
    # on top of every blocking call, independent of how many were queued).
    # The Odin tuckRun always had this order.
    while hasPending():
      discard runNext()

    # Exit before parking if nothing can wake us — otherwise a finished
    # program sits in epoll for the timeout on its way out. Checked AFTER the
    # drain, so a coroutine that called stop() in this pass is honoured
    # immediately rather than after another 100ms in epoll_wait.
    if loop.stopped or (loop.waiters.len == 0 and not hasPending()):
      break

    # Now park for I/O, which is the only thing that can produce more work.
    discard loop.runOnce(timeoutMs = 100)

proc stop*(loop: EventLoop) =
  ## Stop the event loop. Causes run() to return.
  loop.stopped = true

# =============================================================================
# Global Event Loop Instance
# =============================================================================

var globalEventLoop* {.threadvar.}: EventLoop
  ## Thread-local global event loop instance.

proc getEventLoop*(): EventLoop =
  ## Get or create the thread-local event loop.
  if globalEventLoop.isNil:
    globalEventLoop = newEventLoop()
  globalEventLoop

proc lookAround() =
  steps = 0
  if not globalEventLoop.isNil and globalEventLoop.waiters.len > 0:
    discard globalEventLoop.runOnce(0)

# =============================================================================
# Note on Backend Implementation
# =============================================================================

## This event loop uses std/selectors which provides cross-platform I/O
## multiplexing with the best backend for each platform:
##
## - Linux: epoll (O(1) event retrieval)
## - macOS/BSD: kqueue (high-performance kernel event notification)
## - Windows: IOCP or select fallback
##
## The backends in backends/ directory are kept for reference and
## potential future custom implementations, but we leverage Nim's
## stdlib for production use (high quality, well-tested, cross-platform).
