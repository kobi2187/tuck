{.experimental: "codeReordering".}
import scheduler as tuckˑmodˑscheduler

proc tuckˑfnˑdone*(): bool
proc tuckˑfnˑmain*(): int

type tuckˑactorˑSinkMsgKind* = enum msgPing
type tuckˑactorˑSinkMsg* = object
  tuckTag*: tuckˑactorˑSinkMsgKind
  n*: int

type tuckˑactorˑSink* = ptr tuckˑactorˑSinkState
type tuckˑactorˑSinkState* = object
  hits*: int
  mailbox*: Mailbox[tuckˑactorˑSinkMsg, 8]

var tuckˑactorˑSinkStorage*: tuckˑactorˑSinkState
tuckˑactorˑSinkStorage.hits = 0
let tuckˑactorˑSinkSingleton* = addr tuckˑactorˑSinkStorage

proc handleMsg*(self: tuckˑactorˑSink, msg: tuckˑactorˑSinkMsg) =
  case msg.tuckTag
  of msgPing:
    let n = msg.n
    if true:
      tuckPoke(self.hits, tuckArith(self.hits, n, ovAdd, ovTrap, "int"))

proc draintuckˑactorˑSink(): bool {.gcsafe.} =
  {.cast(gcsafe).}:
    result = false
    for m in messages(tuckˑactorˑSinkSingleton.mailbox):
      handleMsg(tuckˑactorˑSinkSingleton, m)
      tuckCheckWaiters()
      result = true

var tuckˑactorˑSinkSlot*: pointer
proc registerActortuckˑactorˑSink*() =
  tuckˑactorˑSinkSlot = tuckStartActor(draintuckˑactorˑSink)

proc tuckˑtaskˑfire*(): void =
  tuckTurn()
  sendWaiting(tuckˑactorˑSinkSingleton.mailbox, tuckˑactorˑSinkMsg(tuckTag: msgPing, n: 5), tuckˑactorˑSinkSlot, "Sink")
  tuckNotifySend(tuckˑactorˑSinkSlot)
  return

proc tuckˑfnˑdone*(): bool =
  return (tuckPeekAt(addr tuckˑactorˑSinkSingleton.hits) == 5)

proc tuckˑfnˑmain*(): int =
  tuckSpawnJob(tuckˑtaskˑfire)
  tuckTurn()
  tuckWaitOn(tuckˑactorˑSinkSlot, tuckˑfnˑdone)
  tuckTurn()
  tuckˑmodˑscheduler.stop()
  return tuckPeekAt(addr tuckˑactorˑSinkSingleton.hits)

