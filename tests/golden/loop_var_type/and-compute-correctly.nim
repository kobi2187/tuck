{.experimental: "codeReordering".}

proc tuckˑfnˑboth*(ps: seq[tuckˑtypeˑP], qs: seq[tuckˑtypeˑQ]): int
proc tuckˑfnˑmain*(): int

type tuckˑtypeˑP* = object
  n*: int

type tuckˑtypeˑQ* = object
  m*: int

proc tuckˑfnˑboth*(ps: seq[tuckˑtypeˑP], qs: seq[tuckˑtypeˑQ]): int =
  var tuckˑvˑs = 0
  for tuckˑvˑp in tuckItems(ps):
    if true:
      for tuckˑvˑq in tuckItems(qs):
        if true:
          tuckˑvˑs = tuckArith(tuckArith(tuckˑvˑs, tuckˑvˑp.n, ovAdd, ovTrap, "int"), tuckˑvˑq.m, ovAdd, ovTrap, "int")
  return tuckˑvˑs

proc tuckˑfnˑmain*(): int =
  var tuckOwnTmp1 = @[tuckˑtypeˑP(n: 1)]
  defer: tuckDrop(tuckOwnTmp1)
  var tuckOwnTmp2 = @[tuckˑtypeˑQ(m: 41)]
  defer: tuckDrop(tuckOwnTmp2)
  return tuckˑfnˑboth(tuckOwnTmp1, tuckOwnTmp2)

