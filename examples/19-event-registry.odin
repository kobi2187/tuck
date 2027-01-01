#+feature dynamic-literals
package main

import rt "./tuckrt"

tuckˑregistryˑAppEventsKind :: enum { SensorFailure, LowMemory }

latesttuckˑregistryˑAppEvents: tuckˑregistryˑAppEventsKind
latestRaisedtuckˑregistryˑAppEvents: bool

raise_tuckˑregistryˑAppEvents_SensorFailure :: proc(port: u8, reason: string) {
	latesttuckˑregistryˑAppEvents = .SensorFailure
	latestRaisedtuckˑregistryˑAppEvents = true
	tuckˑfnˑAppEvents_SensorFailure(port, reason)
}

raise_tuckˑregistryˑAppEvents_LowMemory :: proc(remaining: u32) {
	latesttuckˑregistryˑAppEvents = .LowMemory
	latestRaisedtuckˑregistryˑAppEvents = true
	tuckˑfnˑAppEvents_LowMemory(remaining)
}


tuckˑfnˑtriggerEvent :: proc () {
  raise_tuckˑregistryˑAppEvents_SensorFailure(u8(1), "timeout")
}

tuckˑfnˑAppEvents_SensorFailure :: proc (port: u8, reason: string) {
  tuckˑvˑx := port
  _ = tuckˑvˑx
  tuckˑvˑy := reason
  defer rt.tuckStrFree(tuckˑvˑy)
}

tuckˑfnˑAppEvents_LowMemory :: proc (remaining: u32) {
  tuckˑvˑleft := remaining
  _ = tuckˑvˑleft
}

main :: proc() {
	context.allocator = rt.tuckTrackAllocator()
	assert((1 == 1))
	rt.tuckTrackCheck()
}
