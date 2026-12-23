{.experimental: "codeReordering".}

proc tuckˑfnˑmain*(): int

proc tuckˑfnˑmain*(): int =
  var tuckˑvˑs = 0
  for tuckˑvˑi in (0 ..< 4):
    if true:
      tuckˑvˑs = tuckArith(tuckˑvˑs, tuckˑvˑi, ovAdd, ovTrap, "int")
  return tuckˑvˑs

