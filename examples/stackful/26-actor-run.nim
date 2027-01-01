{.experimental: "codeReordering".}
import "../../compiler/tuck_rt"
import scheduler as tuckˑmodˑscheduler

proc tuckˑfnˑsumReady*(): bool
proc tuckˑfnˑmain*(): int

type tuckˑactorˑCounterMsgKind* = enum msgAdd
type tuckˑactorˑCounterMsg* = object
  tuckTag*: tuckˑactorˑCounterMsgKind
  n*: int

type tuckˑactorˑCounter* = ptr tuckˑactorˑCounterState
type tuckˑactorˑCounterState* = object
  total*: int
  mailbox*: Mailbox[tuckˑactorˑCounterMsg, 128]

var tuckˑactorˑCounterStorage*: tuckˑactorˑCounterState
tuckˑactorˑCounterStorage.total = 0
let tuckˑactorˑCounterSingleton* = addr tuckˑactorˑCounterStorage

proc handleMsg*(self: tuckˑactorˑCounter, msg: tuckˑactorˑCounterMsg) =
  case msg.tuckTag
  of msgAdd:
    let n = msg.n
    if true:
      tuckPoke(self.total, tuckArith(self.total, n, ovAdd, ovTrap, "int"))

proc draintuckˑactorˑCounter(): bool {.gcsafe.} =
  {.cast(gcsafe).}:
    result = false
    for m in messages(tuckˑactorˑCounterSingleton.mailbox):
      handleMsg(tuckˑactorˑCounterSingleton, m)
      tuckCheckWaiters()
      result = true

var tuckˑactorˑCounterSlot*: pointer
proc registerActortuckˑactorˑCounter*() =
  tuckˑactorˑCounterSlot = tuckStartActor(draintuckˑactorˑCounter)

proc tuckˑfnˑsumReady*(): bool =
  return (tuckPeekAt(addr tuckˑactorˑCounterSingleton.total) == 55)

proc tuckˑfnˑmain*(): int =
  for tuckˑvˑi in (1 .. 10):
    if true:
      tuckTurn()
      sendWaiting(tuckˑactorˑCounterSingleton.mailbox, tuckˑactorˑCounterMsg(tuckTag: msgAdd, n: tuckˑvˑi), tuckˑactorˑCounterSlot, "Counter")
      tuckNotifySend(tuckˑactorˑCounterSlot)
  tuckTurn()
  tuckWaitOn(tuckˑactorˑCounterSlot, tuckˑfnˑsumReady)
  return tuckPeekAt(addr tuckˑactorˑCounterSingleton.total)

