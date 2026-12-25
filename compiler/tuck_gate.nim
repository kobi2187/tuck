## A library's lock and its own thread (issue #316), for the Nim backend: the
## binding of compiler/tuckrt_c/tuck_gate.c, which says how it works. Compiled
## in by `tuck b --lib` when the library has tasks or actors (`-d:tuckLib`).
{.compile: "tuckrt_c/tuck_gate.c".}

const
  GateReady* = 1.cint     ## as `work`: something can run now
  GateLooking* = 2.cint   ## ...a task waits for what Tuck code may have changed

proc tuckGateOurs*(): cint {.importc: "tuck_gate_ours", cdecl.}
proc tuckGateTouch*() {.importc: "tuck_gate_touch", cdecl.}
proc tuckGateCrowded*(): cint {.importc: "tuck_gate_crowded", cdecl.}
proc tuckGateTake*() {.importc: "tuck_gate_take", cdecl.}
proc tuckGateGive*(work: cint) {.importc: "tuck_gate_give", cdecl.}
proc tuckGateWait*(ms: int64, work: cint) {.importc: "tuck_gate_wait", cdecl.}
proc tuckGateSleep*() {.importc: "tuck_gate_sleep", cdecl.}
proc tuckGateWoke*() {.importc: "tuck_gate_woke", cdecl.}
proc tuckGateBell*(): cint {.importc: "tuck_gate_bell", cdecl.}
proc tuckGateStart*(run: proc () {.cdecl.}, deaf: cint): cint {.
  importc: "tuck_gate_start", cdecl.}
proc tuckGateChanged*() {.importc: "tuck_gate_changed", cdecl, gcsafe.}
proc tuckGateServe*(): cint {.importc: "tuck_gate_serve", cdecl.}
proc tuckGateErrand*(run: proc (env: pointer) {.cdecl.}, env: pointer,
                     meanwhile: proc () {.cdecl.}) {.importc: "tuck_gate_errand", cdecl.}

when defined(tuckActorsSingle):
  template tuckOnActor*(): bool = false
else:
  var tuckActorThread* {.threadvar.}: bool
  template tuckOnActor*(): bool = tuckActorThread
    ## Is this an actor's own thread? It has a scheduler of its own and stays
    ## outside the gate; every other thread shares the library's.

template tuckPerSide*(name, T: untyped) =
  ## A runtime variable a program has once a thread: here, one for all the
  ## threads that share the gate, and one for each actor's.
  var libs {.gensym.}: T
  when defined(tuckActorsSingle):
    template name(): untyped = libs
  else:
    var own {.gensym, threadvar.}: T
    template name(): untyped = (if tuckOnActor(): addr own else: addr libs)[]
