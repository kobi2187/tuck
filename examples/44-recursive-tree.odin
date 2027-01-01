#+feature dynamic-literals
package main

import "core:os"
import rt "./tuckrt"

tuckˑtypeˑExpr_Num :: struct {
	value: int,
}
tuckˑtypeˑExpr_Neg :: struct {
	operand: rt.TuckEdge(tuckˑtypeˑExpr),
}
tuckˑtypeˑExpr_Add :: struct {
	left: rt.TuckEdge(tuckˑtypeˑExpr),
	right: rt.TuckEdge(tuckˑtypeˑExpr),
}
tuckˑtypeˑExpr :: union {tuckˑtypeˑExpr_Num, tuckˑtypeˑExpr_Neg, tuckˑtypeˑExpr_Add}

tuckˑtypeˑExpr_eq :: proc(a, b: tuckˑtypeˑExpr) -> bool {
  if av, aok := a.(tuckˑtypeˑExpr_Num); aok {
    _ = av
    bv, bok := b.(tuckˑtypeˑExpr_Num)
    _ = bv
    if !bok { return false }
    if !(av.value == bv.value) { return false }
    return true
  }
  if av, aok := a.(tuckˑtypeˑExpr_Neg); aok {
    _ = av
    bv, bok := b.(tuckˑtypeˑExpr_Neg)
    _ = bv
    if !bok { return false }
    if !tuckˑtypeˑExpr_eq(av.operand.at^, bv.operand.at^) { return false }
    return true
  }
  if av, aok := a.(tuckˑtypeˑExpr_Add); aok {
    _ = av
    bv, bok := b.(tuckˑtypeˑExpr_Add)
    _ = bv
    if !bok { return false }
    if !tuckˑtypeˑExpr_eq(av.left.at^, bv.left.at^) { return false }
    if !tuckˑtypeˑExpr_eq(av.right.at^, bv.right.at^) { return false }
    return true
  }
  return false
}

tuckˑtypeˑExpr_is_Num :: proc(x: tuckˑtypeˑExpr) -> bool {
  _, ok := x.(tuckˑtypeˑExpr_Num)
  return ok
}

tuckˑtypeˑExpr_is_Neg :: proc(x: tuckˑtypeˑExpr) -> bool {
  _, ok := x.(tuckˑtypeˑExpr_Neg)
  return ok
}

tuckˑtypeˑExpr_is_Add :: proc(x: tuckˑtypeˑExpr) -> bool {
  _, ok := x.(tuckˑtypeˑExpr_Add)
  return ok
}

tuckˑtypeˑExpr_drop :: proc(x: tuckˑtypeˑExpr) {
  #partial switch v in x {
  case tuckˑtypeˑExpr_Neg:
    if v.operand.at != nil { tuckˑtypeˑExpr_drop(v.operand.at^); rt.tuckEdgeFree(v.operand.at) }
  case tuckˑtypeˑExpr_Add:
    if v.left.at != nil { tuckˑtypeˑExpr_drop(v.left.at^); rt.tuckEdgeFree(v.left.at) }
    if v.right.at != nil { tuckˑtypeˑExpr_drop(v.right.at^); rt.tuckEdgeFree(v.right.at) }
  }
}

tuckˑfnˑeval :: proc (e: tuckˑtypeˑExpr) -> int {
  switch tuckˑm0 in e
  {
  case tuckˑtypeˑExpr_Num: return tuckˑm0.value;
  case tuckˑtypeˑExpr_Neg: return rt.tuckArith(0, tuckˑfnˑeval(rt.tuckAt(tuckˑm0.operand, 0)), .Sub, .Trap, "int");
  case tuckˑtypeˑExpr_Add: return rt.tuckArith(tuckˑfnˑeval(rt.tuckAt(tuckˑm0.left, 0)), tuckˑfnˑeval(rt.tuckAt(tuckˑm0.right, 0)), .Add, .Trap, "int");
  }
  return {}
}

tuckˑfnˑdepth :: proc (e: tuckˑtypeˑExpr) -> int {
  switch tuckˑm0 in e
  {
  case tuckˑtypeˑExpr_Num: return 1;
  case tuckˑtypeˑExpr_Neg: return rt.tuckArith(1, tuckˑfnˑdepth(rt.tuckAt(tuckˑm0.operand, 0)), .Add, .Trap, "int");
  case tuckˑtypeˑExpr_Add:
      tuckˑvˑl := tuckˑfnˑdepth(rt.tuckAt(tuckˑm0.left, 0))
      tuckˑvˑr := tuckˑfnˑdepth(rt.tuckAt(tuckˑm0.right, 0))
      if (tuckˑvˑl > tuckˑvˑr) {
          return rt.tuckArith(1, tuckˑvˑl, .Add, .Trap, "int")
      }
      return rt.tuckArith(1, tuckˑvˑr, .Add, .Trap, "int")
  }
  return {}
}

tuckˑfnˑmain :: proc () -> int {
  tuckˑvˑthree: tuckˑtypeˑExpr = tuckˑtypeˑExpr_Num{value = 3}
  tuckˑvˑfour: tuckˑtypeˑExpr = tuckˑtypeˑExpr_Num{value = 4}
  tuckˑvˑsum: tuckˑtypeˑExpr = tuckˑtypeˑExpr_Add{left = rt.tuckEdge(tuckˑtypeˑExpr, tuckˑvˑthree), right = rt.tuckEdge(tuckˑtypeˑExpr, tuckˑvˑfour)}
  tuckˑvˑneg: tuckˑtypeˑExpr = tuckˑtypeˑExpr_Neg{operand = rt.tuckEdge(tuckˑtypeˑExpr, rt.tuckCopy(tuckˑvˑsum))}
  tuckˑvˑwhole: tuckˑtypeˑExpr = tuckˑtypeˑExpr_Add{left = rt.tuckEdge(tuckˑtypeˑExpr, tuckˑvˑsum), right = rt.tuckEdge(tuckˑtypeˑExpr, tuckˑvˑneg)}
  defer tuckˑtypeˑExpr_drop(tuckˑvˑwhole)
  return rt.tuckArith(rt.tuckArith(tuckˑfnˑeval(tuckˑvˑwhole), tuckˑfnˑdepth(tuckˑvˑwhole), .Add, .Trap, "int"), 4, .Sub, .Trap, "int")
}

main :: proc() {
	context.allocator = rt.tuckTrackAllocator()
	mainRc := tuckˑfnˑmain()
	rt.tuckTrackCheck()
	os.exit(mainRc)
}
