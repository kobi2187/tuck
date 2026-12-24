{.experimental: "codeReordering".}
import "../compiler/tuck_rt"

proc tuckˑfnˑtriggerEvent*(): void
proc tuckˑfnˑAppEvents_SensorFailure*(port: uint8, reason: string): void
proc tuckˑfnˑAppEvents_LowMemory*(remaining: uint32): void

type tuckˑregistryˑAppEventsKind* = enum SensorFailure, LowMemory

var latesttuckˑregistryˑAppEvents*: tuckˑregistryˑAppEventsKind
var latestRaisedtuckˑregistryˑAppEvents*: bool

proc raise_tuckˑregistryˑAppEvents_SensorFailure*(port: uint8, reason: string) =
  (latesttuckˑregistryˑAppEvents, latestRaisedtuckˑregistryˑAppEvents) = (tuckˑregistryˑAppEventsKind.SensorFailure, true)
  tuckˑfnˑAppEvents_SensorFailure(port, reason)

proc raise_tuckˑregistryˑAppEvents_LowMemory*(remaining: uint32) =
  (latesttuckˑregistryˑAppEvents, latestRaisedtuckˑregistryˑAppEvents) = (tuckˑregistryˑAppEventsKind.LowMemory, true)
  tuckˑfnˑAppEvents_LowMemory(remaining)


proc tuckˑfnˑtriggerEvent*(): void =
  raise_tuckˑregistryˑAppEvents_SensorFailure(1'u8, "timeout")

proc tuckˑfnˑAppEvents_SensorFailure*(port: uint8, reason: string): void =
  var reason = tuckBits(reason)
  var tuckˑvˑx = port
  var tuckˑvˑy = tuckMove(reason)
  defer: tuckDrop(tuckˑvˑy)

proc tuckˑfnˑAppEvents_LowMemory*(remaining: uint32): void =
  var tuckˑvˑleft = remaining

static: assert((1 == 1))
