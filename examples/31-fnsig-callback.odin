#+feature dynamic-literals
package main

import rt "./tuckrt"
import tuckˑmodˑsys "./mod_sys"

tuckˑfnsigˑAdder :: proc (a: int, b: int) -> int

tuckˑtypeˑCalc :: struct {
	add: tuckˑfnsigˑAdder,
}

tuckˑfnˑplus :: proc (a: int, b: int) -> int {
  return rt.tuckArith(a, b, .Add, .Trap, "int")
}

tuckˑfnˑmain :: proc () {
  tuckˑvˑc := tuckˑtypeˑCalc{add = tuckˑfnˑplus}
  tuckˑvˑr := tuckˑvˑc.add(40, 2)
  tuckˑmodˑsys.exit(tuckˑvˑr)
}

main :: proc() {
	context.allocator = rt.tuckTrackAllocator()
	tuckˑfnˑmain()
	rt.tuckTrackCheck()
}
