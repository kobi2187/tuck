{.experimental: "codeReordering".}

proc tuckˑfnˑmain*(): int
proc tuckˑobjectˑObjˑtotal*(self: tuckˑobjectˑObj): int

type tuckˑtypeˑA* = object
  x*: int

type tuckˑobjectˑObj* = object
  own*: int
  x*: int

proc tuckˑobjectˑObjˑtotal*(self: tuckˑobjectˑObj): int =
  return (self.own + self.x)


proc tuckˑfnˑmain*(): int =
  return 0

