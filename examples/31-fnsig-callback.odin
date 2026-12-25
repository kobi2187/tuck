#+feature dynamic-literals
package main

import rt "./tuckrt"
import tuckˑmodˑsys "./mod_sys"

tuckˑfnsigˑAdder :: proc (a: int, b: int) -> int

tuckˑtypeˑCalc :: struct {
	add: tuckˑfnsigˑAdder,
}

tuckˑtypeˑCalc_drop :: proc(x: tuckˑtypeˑCalc) {
  rt.tuckDrop(x.add)
}

tuckˑtypeˑCalc_eq :: proc(a, b: tuckˑtypeˑCalc) -> bool {
  if !rt.tuckEqual(a.add, b.add) { return false }
  return true
}

tuckˑfnˑplus :: proc (a: int, b: int) -> int {
  return rt.tuckArith(a, b, .Add, .Trap, "int")
}

tuckˑfnˑmain :: proc () {
  tuckˑvˑc := tuckˑtypeˑCalc{add = tuckˑfnˑplus}
  defer rt.tuckDrop(tuckˑvˑc.add)
  tuckˑvˑr := tuckˑvˑc.add(40, 2)
  tuckˑmodˑsys.exit(tuckˑvˑr)
}

main :: proc() {
	context.allocator = rt.tuckTrackAllocator()
	tuckˑfnˑmain()
	rt.tuckTrackCheck()
}
