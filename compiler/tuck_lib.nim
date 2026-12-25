## The scheduler of a library with tasks or actors (issue #316), for the Nim
## backend. A call runs on the thread that made it; what a call leaves behind
## runs on the library's own thread, which sleeps while there is nothing to do.
##
## The ready frames and coroutines are the whole library's, guarded by the gate
## (compiler/tuckrt_c/tuck_gate.c). A caller runs ready frames itself. It never
## resumes a coroutine: a stack that waits must go on where it started, so
## coroutines, and the reactor they wait on, are the library's thread's alone.
import std/tables
import ./tuck_coro
import ./tuck_gate
import ./tuck_poll
import ./tuck_say
import ./tuck_sl

const NapMs = 10
  ## How long a task waiting for a condition sleeps between two looks when
  ## nothing says that it may have changed.

var
  idleFirst, idleLast: Coroutine   ## waiting for a condition: to run again, later
  progress: bool      ## has anything moved since the idle ones last looked
  hadProgress: bool   ## ...as it was before the coroutine now running

proc workLeft(): cint =
  if hasPending(): GateReady elif idleFirst != nil: GateLooking else: 0

proc tuckLibEnter*() {.inline.} = tuckGateTake()
  ## Tuck code follows: at the start of an export, and after the app's own code.
proc tuckLibLeave*() {.inline.} =
  aboutToSleep()          # what was sent in here is on its way (--actors:batch)
  tuckGateGive(workLeft())
  ## None does: at the end of an export, and before the app's own code.

proc step(): bool =
  ## Run one piece of ready work. A task that looks at its condition and finds
  ## it unchanged is no progress (tuckGiveWay puts `progress` back).
  if tuckSlRunOne():
    progress = true
    return true
  hadProgress = progress
  progress = true
  result = runNext()
  if not result: progress = hadProgress

proc turn(): bool =
  ## One step, or a turn for the idle; false when there is neither.
  var steps {.global.}: uint32
  let loop = getEventLoop()
  if tuckGateServe() != 0:             # an actor's call into the app
    progress = true
    return true
  if step():
    inc steps
    if loop.waiters.len > 0 and (steps and 63) == 0: discard loop.runOnce(0)
    return true
  if idleFirst == nil: return false
  if loop.waiters.len > 0 or not progress:
    discard loop.runOnce(if progress: 0 else: NapMs)
  progress = false
  while idleFirst != nil:
    let c = idleFirst
    idleFirst = c.nextIdle
    ready(c)
  idleLast = nil
  true

proc tuckGiveWay*(ms = -1) =
  ## One step of waiting for something other Tuck code will do, for at most
  ## about `ms` (-1: until something moves). The caller then looks again.
  let me = running()
  if me != nil:
    progress = hadProgress
    me.nextIdle = nil
    if idleLast == nil: idleFirst = me else: idleLast.nextIdle = me
    idleLast = me
    coroYield()
  elif tuckGateOurs() == 0:
    if not tuckSlRunOne():
      aboutToSleep()
      tuckGateWait(ms, workLeft())
  elif not turn():
    discard getEventLoop().runOnce(if ms in 1 .. NapMs: ms else: NapMs)

proc runForever() {.cdecl.} =
  ## The library's thread, entered with the gate taken.
  let loop = getEventLoop()
  loop.addBell(tuckGateBell().int)
  while true:
    if not turn(): discard loop.runOnce(-1)
    elif tuckGateCrowded() != 0:
      tuckLibLeave()
      tuckLibEnter()

proc tuckOnLibrary*(run: proc (env: pointer) {.cdecl.}, env: pointer,
                    meanwhile: proc () {.cdecl.}) =
  ## `run(env)` for an actor on a thread of its own, made by the library's: the
  ## app's code is called from no other thread that the app did not start.
  aboutToSleep()
  tuckGateErrand(run, env, meanwhile)

proc tuckLibStart*(deaf: bool) =
  ## Start the library's thread: the end of `tuck_<m>_init`.
  if tuckGateStart(runForever, cint(deaf)) == 0:
    tuckSay "tuck: the library's own thread could not be started"
    quit 70
