#+feature dynamic-literals
package main

import rt "./tuckrt"
import tuckˑmodˑsys "./mod_sys"

tuckˑfnˑdouble :: proc (value: int) -> int {
  return rt.tuckArith(value, 2, .Mul, .Trap, "int")
}

tuckˑfnˑaddTen :: proc (value: int) -> int {
  return rt.tuckArith(value, 10, .Add, .Trap, "int")
}

tuckˑfnˑmain :: proc () {
  tuckˑvˑa := tuckˑfnˑdouble(5)
  tuckˑvˑb := tuckˑfnˑaddTen(tuckˑfnˑdouble(10))
  tuckˑvˑtotal := rt.tuckArith(tuckˑvˑa, tuckˑvˑb, .Add, .Trap, "int")
  tuckˑmodˑsys.exit(tuckˑvˑtotal)
}

main :: proc() {
	context.allocator = rt.tuckTrackAllocator()
	tuckˑfnˑmain()
	rt.tuckTrackCheck()
}
