{.experimental: "codeReordering".}
import "../compiler/tuck_rt"

type tuckˑtypeˑFeed* = object
  title*: string
  episodeCount*: int

type tuckˑobjectˑPodcastApp* = object
  discard

type tuckˑactorˑCounterMsgKind* = enum msgIncrement, msgReset
type tuckˑactorˑCounterMsg* = object
  tuckTag*: tuckˑactorˑCounterMsgKind
  n*: int

type tuckˑactorˑCounter* = ptr tuckˑactorˑCounterState
type tuckˑactorˑCounterState* = object
  count*: int
  mailbox*: Mailbox[tuckˑactorˑCounterMsg, 8]

var tuckˑactorˑCounterStorage*: tuckˑactorˑCounterState
tuckˑactorˑCounterStorage.count = 0
let tuckˑactorˑCounterSingleton* = addr tuckˑactorˑCounterStorage

proc handleMsg*(self: tuckˑactorˑCounter, msg: tuckˑactorˑCounterMsg) =
  case msg.tuckTag
  of msgIncrement:
    let n = msg.n
    if true:
      self.count = tuckArith(self.count, n, ovAdd, ovTrap, "int")
  of msgReset:
    if true:
      self.count = 0

proc draintuckˑactorˑCounter(): bool {.gcsafe.} =
  {.cast(gcsafe).}:
    result = false
    for m in messages(tuckˑactorˑCounterSingleton.mailbox):
      handleMsg(tuckˑactorˑCounterSingleton, m)
      tuckCheckWaiters()
      result = true

var tuckˑactorˑCounterSlot*: pointer
proc registerActortuckˑactorˑCounter*() =
  tuckˑactorˑCounterSlot = tuckStartActorFrame(draintuckˑactorˑCounter)

proc tuckˑfnˑreadSensor*[T0](p0: T0): TuckResult[tuple[value: uint16]] =
  tuckPending("readSensor", false, true)
  result.status = tsErr
  result.err = errCode("NotImplemented")

proc fetchFeed*[T0](p0: T0): TuckResult[tuple[feed: tuckˑtypeˑFeed]] =
  tuckPending("fetchFeed", false, true)
  result.status = tsErr
  result.err = errCode("NotImplemented")



