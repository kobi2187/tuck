#+feature dynamic-literals
package main

import rt "./tuckrt"

TRec_status :: struct ($T_status: typeid) {
	status: T_status,
}

TRec_url_timeout :: struct ($T_url: typeid, $T_timeout: typeid) {
	url: T_url,
	timeout: T_timeout,
}

tuck_unhandled :: proc(code: u32, site: string) {
	rt.tuckReportUnhandled(code, site)
}
@(init)
tuck_register_unhandled :: proc "contextless" () {
	rt.tuckUnhandledHook = tuck_unhandled
}

tuckˑfnˑfetch :: proc(p0: $T0) -> TRec_status(int) {
	rt.tuckPending("fetch", true, false)
	return {}
}


tuckˑfnˑmain :: proc () {
  tuckˑvˑconfig := TRec_url_timeout(string, int){url = rt.tuckStrOwned("https://api.example.com"), timeout = 100}
  defer rt.tuckStrFree(tuckˑvˑconfig.url)
  tuckˑvˑresult := tuckˑfnˑfetch(tuckˑvˑconfig.url)
  _ = tuckˑvˑresult
  return
}

tuckˑtypeˑLightState :: enum { Off, On }
canTransition_tuckˑtypeˑLightState :: proc(frm: tuckˑtypeˑLightState, to: tuckˑtypeˑLightState) -> bool {
	switch frm {
	case .Off: return to == .On
	case .On: return to == .Off
	}
	return false
}
transitionTo_tuckˑtypeˑLightState :: proc(self: ^tuckˑtypeˑLightState, target: tuckˑtypeˑLightState) {
	assert(canTransition_tuckˑtypeˑLightState(self^, target), "Invalid transition")
	self^ = target
}

main :: proc() {
	context.allocator = rt.tuckTrackAllocator()
	tuckˑfnˑmain()
	rt.tuckTrackCheck()
}
