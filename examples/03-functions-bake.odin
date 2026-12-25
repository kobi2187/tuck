#+feature dynamic-literals
package main

import rt "./tuckrt"

TRec_a_b_op :: struct ($T_a: typeid, $T_b: typeid, $T_op: typeid) {
	a: T_a,
	b: T_b,
	op: T_op,
}

tuckˑfnsigˑBinOp :: proc (a: int, b: int) -> int

tuckˑtypeˑCtx :: struct {
	a: int,
	b: int,
	op: tuckˑfnsigˑBinOp,
}

tuckˑtypeˑCtx_drop :: proc(x: tuckˑtypeˑCtx) {
  rt.tuckDrop(x.op)
}

tuckˑtypeˑCtx_eq :: proc(a, b: tuckˑtypeˑCtx) -> bool {
  if !(a.a == b.a) { return false }
  if !(a.b == b.b) { return false }
  if !rt.tuckEqual(a.op, b.op) { return false }
  return true
}

tuckˑfnˑplus :: proc (a: int, b: int) -> int {
  return rt.tuckArith(a, b, .Add, .Trap, "int")
}

tuckˑfnˑapplyOperation :: proc (a: int, b: int, op: tuckˑfnsigˑBinOp) -> int {
  return op(a, b)
}

tuckˑfnˑmain :: proc () {
  tuckˑvˑx := tuckˑtypeˑCtx{a = 5, b = 10}
  defer rt.tuckDrop(tuckˑvˑx.op)
  tuckˑvˑwithOp := TRec_a_b_op(int, int, tuckˑfnsigˑBinOp){a = tuckˑvˑx.a, b = tuckˑvˑx.b, op = tuckˑfnˑplus}
  tuckˑvˑsmaller := TRec_a_b_op(int, int, tuckˑfnsigˑBinOp){a = tuckˑvˑwithOp.a, b = 2, op = tuckˑvˑwithOp.op}
  defer rt.tuckDrop(tuckˑvˑsmaller.op)
  tuckˑvˑr := tuckˑfnˑapplyOperation(tuckˑvˑsmaller.a, tuckˑvˑsmaller.b, tuckˑvˑsmaller.op)
  _ = tuckˑvˑr
  return
}

main :: proc() {
	context.allocator = rt.tuckTrackAllocator()
	tuckˑfnˑmain()
	rt.tuckTrackCheck()
}
