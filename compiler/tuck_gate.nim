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
