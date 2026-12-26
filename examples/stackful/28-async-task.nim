{.experimental: "codeReordering".}
import "../../compiler/tuck_rt"

proc tuckˑfnˑstepIo*(n: int): tuple[v: int]
proc tuckˑfnˑmain*(): int

proc tuckˑfnˑstepIo*(n: int): tuple[v: int] =
  return (v: n)

proc tuckˑtaskˑcompute*(base: int): tuple[r: int] =
  var tuckˑvˑa = tuckˑfnˑstepIo(base)
  var tuckˑvˑb = tuckˑfnˑstepIo(base)
  return (r: tuckArith(tuckˑvˑa.v, tuckˑvˑb.v, ovAdd, ovTrap, "int"))

proc tuckˑfnˑmain*(): int =
  var tuckˑvˑres = (let tuckSlot0 = newAsyncResult[tuple[r: int]](); tuckSpawnResultJob(tuckSlot0, tuckˑtaskˑcompute, 21); awaitResult(tuckSlot0))
  return tuckˑvˑres.r

