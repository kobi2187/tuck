{.experimental: "codeReordering".}

proc tuckˑfnˑmain*(): int

type tuckˑtypeˑSafeRPM* = distinct uint16
proc `+`*(a, b: tuckˑtypeˑSafeRPM): tuckˑtypeˑSafeRPM {.borrow.}
proc `-`*(a, b: tuckˑtypeˑSafeRPM): tuckˑtypeˑSafeRPM {.borrow.}
proc `*`*(a, b: tuckˑtypeˑSafeRPM): tuckˑtypeˑSafeRPM {.borrow.}
proc `div`*(a, b: tuckˑtypeˑSafeRPM): tuckˑtypeˑSafeRPM {.borrow.}
proc `mod`*(a, b: tuckˑtypeˑSafeRPM): tuckˑtypeˑSafeRPM {.borrow.}
proc `==`*(a, b: tuckˑtypeˑSafeRPM): bool {.borrow.}
proc `<`*(a, b: tuckˑtypeˑSafeRPM): bool {.borrow.}
proc `<=`*(a, b: tuckˑtypeˑSafeRPM): bool {.borrow.}
proc `$`*(a: tuckˑtypeˑSafeRPM): string {.borrow.}

proc tuckˑfnˑmain*(): int =
  var tuckˑvˑa = tuckˑtypeˑSafeRPM(60000)
  var tuckˑvˑb = tuckˑtypeˑSafeRPM(60000)
  var tuckˑvˑc = tuckˑtypeˑSafeRPM(60000)
  var tuckˑvˑr = tuckˑtypeˑSafeRPM(tuckClamp(uint16, tuckArith(tuckArith(int64(tuckˑvˑa), int64(tuckˑvˑb), ovAdd, ovSat, "i64"), int64(tuckˑvˑc), ovSub, ovSat, "i64"), "u16"))
  if (tuckˑvˑr == tuckˑtypeˑSafeRPM(60000)):
    if true:
      return 1
  return 2

