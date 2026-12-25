#+feature dynamic-literals
package main

import rt "./tuckrt"

TRec_value :: struct ($T_value: typeid) {
	value: T_value,
}

tuckˑtypeˑEthernetFrame :: struct {
	dst: [6]u8,
	src: [6]u8,
	ethertype: u16,
}

tuckˑtypeˑEthernetFrame_drop :: proc(x: tuckˑtypeˑEthernetFrame) {
  rt.tuckDrop(x.dst)
  rt.tuckDrop(x.src)
}

tuckˑtypeˑEthernetFrame_eq :: proc(a, b: tuckˑtypeˑEthernetFrame) -> bool {
  if !rt.tuckEqual(a.dst, b.dst) { return false }
  if !rt.tuckEqual(a.src, b.src) { return false }
  if !(a.ethertype == b.ethertype) { return false }
  return true
}

tuckˑtypeˑTemperature :: struct {
	celsius: f32,
}
validate_tuckˑtypeˑTemperature :: proc(self: tuckˑtypeˑTemperature) {
	when !#config(tuckNoInvariants, false) {
		if !((self.celsius >= -f32(273.15))) {
			rt.tuckInvariantFailed("celsius >= -273.15", "Temperature")
		}
	}
}
__validated_tuckˑtypeˑTemperature :: proc(v: tuckˑtypeˑTemperature) -> tuckˑtypeˑTemperature {
	validate_tuckˑtypeˑTemperature(v)
	return v
}

tuckˑactorˑUartDriver :: struct {
}

tuckˑactorˑUartDriverSingleton: tuckˑactorˑUartDriver

drain_tuckˑactorˑUartDriver :: proc() -> bool { return false }

tuckˑfnˑreadSensor :: proc(p0: $T0) -> rt.TuckResult(TRec_value(u16)) {
	rt.tuckPending("readSensor", false, true)
	return {status = .Err, err = 0x29C502AA /* NotImplemented */}
}

main :: proc() {
	context.allocator = rt.tuckTrackAllocator()
	rt.tuckTrackCheck()
}
