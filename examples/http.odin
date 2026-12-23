#+feature dynamic-literals
package main

import rt "./tuckrt"

TRec_body :: struct ($T_body: typeid) {
	body: T_body,
}

tuckˑtypeˑHttpError :: enum { Unreachable, BadStatus }

tuckˑfnˑget :: proc(p0: $T0) -> rt.TuckResult(TRec_body(string)) {
	rt.tuckPending("get", false, true)
	return {status = .Err, err = 0x29C502AA /* NotImplemented */}
}


main :: proc() {
	context.allocator = rt.tuckTrackAllocator()
	rt.tuckTrackCheck()
}
