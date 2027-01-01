{.experimental: "codeReordering".}
import "../../compiler/tuck_rt"
import scheduler as tuckˑmodˑscheduler

proc tuckˑfnˑready*(): bool
proc tuckˑfnˑmain*(): int

type tuckˑactorˑAccumulatorMsgKind* = enum msgAdd, msgFinish
type tuckˑactorˑAccumulatorMsg* = object
  tuckTag*: tuckˑactorˑAccumulatorMsgKind
  n*: int

type tuckˑactorˑAccumulator* = ptr tuckˑactorˑAccumulatorState
type tuckˑactorˑAccumulatorState* = object
  total*: int
  done*: bool
  mailbox*: Mailbox[tuckˑactorˑAccumulatorMsg, 64]

var tuckˑactorˑAccumulatorStorage*: tuckˑactorˑAccumulatorState
tuckˑactorˑAccumulatorStorage.total = 0
tuckˑactorˑAccumulatorStorage.done = false
let tuckˑactorˑAccumulatorSingleton* = addr tuckˑactorˑAccumulatorStorage

proc handleMsg*(self: tuckˑactorˑAccumulator, msg: tuckˑactorˑAccumulatorMsg) =
  case msg.tuckTag
  of msgAdd:
    let n = msg.n
    tuckPoke(self.total, tuckArith(self.total, n, ovAdd, ovTrap, "int"))
  of msgFinish:
    tuckPoke(self.done, true)

proc draintuckˑactorˑAccumulator(): bool {.gcsafe.} =
  {.cast(gcsafe).}:
    result = false
    for m in messages(tuckˑactorˑAccumulatorSingleton.mailbox):
      handleMsg(tuckˑactorˑAccumulatorSingleton, m)
      tuckCheckWaiters()
      result = true

var tuckˑactorˑAccumulatorSlot*: pointer
proc registerActortuckˑactorˑAccumulator*() =
  tuckˑactorˑAccumulatorSlot = tuckStartActor(draintuckˑactorˑAccumulator)

proc tuckˑfnˑready*(): bool =
  return tuckPeekAt(addr tuckˑactorˑAccumulatorSingleton.done)

proc tuckˑfnˑmain*(): int =
  for tuckˑvˑi in (1 .. 10):
    if true:
      tuckTurn()
      sendWaiting(tuckˑactorˑAccumulatorSingleton.mailbox, tuckˑactorˑAccumulatorMsg(tuckTag: msgAdd, n: tuckˑvˑi), tuckˑactorˑAccumulatorSlot, "Accumulator")
      tuckNotifySend(tuckˑactorˑAccumulatorSlot)
  tuckTurn()
  sendWaiting(tuckˑactorˑAccumulatorSingleton.mailbox, tuckˑactorˑAccumulatorMsg(tuckTag: msgFinish), tuckˑactorˑAccumulatorSlot, "Accumulator")
  tuckNotifySend(tuckˑactorˑAccumulatorSlot)
  tuckTurn()
  tuckWaitOn(tuckˑactorˑAccumulatorSlot, tuckˑfnˑready)
  return tuckPeekAt(addr tuckˑactorˑAccumulatorSingleton.total)

