{.experimental: "codeReordering".}

proc tuckˑfnˑmain*(): int
proc tuckˑobjectˑObjˑtotal*(self: tuckˑobjectˑObj): int

type tuckˑtypeˑA* = object
  x*: int

type tuckˑtypeˑB* = object
  y*: int

type tuckˑobjectˑObj* = object
  x*: int
  y*: int

proc tuckˑobjectˑObjˑtotal*(self: tuckˑobjectˑObj): int =
  return tuckArith(self.x, self.y, ovAdd, ovTrap, "int")


proc tuckˑfnˑmain*(): int =
  return 0

