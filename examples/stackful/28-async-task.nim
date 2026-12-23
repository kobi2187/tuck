{.experimental: "codeReordering".}
import "../../compiler/tuck_rt"

proc tuckˑfnˑstepIo*(n: int): tuple[v: int]
proc tuckˑfnˑmain*(): int

proc tuckˑfnˑstepIo*(n: int): tuple[v: int] =
  return (v: n)

proc tuckˑtaskˑcompute*(base: int): tuple[r: int] =
  tuckYield()
  var tuckˑvˑa = tuckˑfnˑstepIo(base)
  tuckYield()
  var tuckˑvˑb = tuckˑfnˑstepIo(base)
  return (r: tuckArith(tuckˑvˑa.v, tuckˑvˑb.v, ovAdd, ovTrap, "int"))

proc tuckˑfnˑmain*(): int =
  var tuckˑvˑres = (let tuckSlot0 = newAsyncResult[tuple[r: int]](); tuckSpawnResultJob(tuckSlot0, tuckˑtaskˑcompute, 21); awaitResult(tuckSlot0))
  return tuckˑvˑres.r

