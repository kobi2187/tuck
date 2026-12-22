#+feature dynamic-literals
package main

import rt "./tuckrt"

TRec_value :: struct ($T_value: typeid) {
	value: T_value,
}

tuck_unhandled :: proc(code: u32, site: string) {
	rt.tuckReportUnhandled(code, site)
}
@(init)
tuck_register_unhandled :: proc "contextless" () {
	rt.tuckUnhandledHook = tuck_unhandled
}

tuckˑfnˑreadSensor :: proc (port: u8) -> rt.TuckResult(TRec_value(u16)) {
  if (port > u8(3)) {
      return rt.terr(TRec_value(u16), 0x4CFF6123 /* badPort */)
  }
  return rt.tok(TRec_value(u16){value = u16(u16(42))})
}

tuckˑfnˑpoll :: proc (port: u8) -> int {
	tuckDrop1 := tuckˑfnˑreadSensor(port)
	if tuckDrop1.status != .Ok { tuck_unhandled(tuckDrop1.err, "poll line 18") }
  return 0
}

main :: proc() {
	context.allocator = rt.tuckTrackAllocator()
	rt.tuckTrackCheck()
}
