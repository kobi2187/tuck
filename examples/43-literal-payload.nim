{.experimental: "codeReordering".}
import "../compiler/tuck_rt"
import sys as tuckˑmodˑsys

proc tuckˑfnˑdouble*(value: int): int
proc tuckˑfnˑaddTen*(value: int): int
proc tuckˑfnˑmain*(): void

proc tuckˑfnˑdouble*(value: int): int =
  return tuckArith(value, 2, ovMul, ovTrap, "int")

proc tuckˑfnˑaddTen*(value: int): int =
  return tuckArith(value, 10, ovAdd, ovTrap, "int")

proc tuckˑfnˑmain*(): void =
  var tuckˑvˑa = tuckˑfnˑdouble(5)
  var tuckˑvˑb = tuckˑfnˑaddTen(tuckˑfnˑdouble(10))
  var tuckˑvˑtotal = tuckArith(tuckˑvˑa, tuckˑvˑb, ovAdd, ovTrap, "int")
  tuckˑmodˑsys.exit(tuckˑvˑtotal)

