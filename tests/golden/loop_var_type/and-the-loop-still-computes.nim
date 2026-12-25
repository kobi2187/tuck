{.experimental: "codeReordering".}

proc tuckˑfnˑtotal*(xs: seq[tuckˑtypeˑP]): int
proc tuckˑfnˑmain*(): int

type tuckˑtypeˑP* = object
  n*: int

proc tuckˑfnˑtotal*(xs: seq[tuckˑtypeˑP]): int =
  var tuckˑvˑs = 0
  for tuckˑvˑx in tuckItems(xs):
    if true:
      tuckˑvˑs = tuckArith(tuckˑvˑs, tuckˑvˑx.n, ovAdd, ovTrap, "int")
  return tuckˑvˑs

proc tuckˑfnˑmain*(): int =
  var tuckOwnTmp1 = @[tuckˑtypeˑP(n: 3), tuckˑtypeˑP(n: 39)]
  defer: tuckDrop(tuckOwnTmp1)
  return tuckˑfnˑtotal(tuckOwnTmp1)

