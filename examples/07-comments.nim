{.experimental: "codeReordering".}
import "../compiler/tuck_rt"

proc tuckˑfnˑmain*(): void

type tuckˑtypeˑLightState* = enum Off, On
proc canTransition*(frm, to: tuckˑtypeˑLightState): bool =
  case frm
  of Off: to in {On}
  of On: to in {Off}
proc transitionTo*(self: var tuckˑtypeˑLightState, target: tuckˑtypeˑLightState) =
  if not canTransition(self, target):
    raise newException(ValueError, "Invalid transition " & $self & " -> " & $target)
  self = target

proc tuckErrName*(code: uint32): string =
  case code
  of errCode("07-comments/LightState.Off"): "07-comments/LightState.Off"
  of errCode("07-comments/LightState.On"): "07-comments/LightState.On"
  of errCode("NotImplemented"): "NotImplemented"
  else: "code " & $code
proc tuck_unhandled*(code: uint32, site: string) =
  tuckReportUnhandled(code, site)
  stderr.writeLine("TUCK ERROR NAME: " & tuckErrName(code))
tuckUnhandledHook = cast[TuckUnhandledProc](tuck_unhandled)

proc tuckˑfnˑfetch*[T0](p0: T0): tuple[status: int] =
  tuckPending("fetch", true, false)


proc tuckˑfnˑmain*(): void =
  var tuckˑvˑconfig = (url: tuckCopy("https://api.example.com"), timeout: 100)
  defer: tuckDrop(tuckˑvˑconfig.url)
  var tuckˑvˑresult = tuckˑfnˑfetch(tuckˑvˑconfig.url)
  return

