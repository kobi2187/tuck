{.experimental: "codeReordering".}
import "../compiler/tuck_rt"
import net as tuckˑmodˑnet
import scheduler as tuckˑmodˑscheduler

proc tuckˑfnˑdone*(): bool
proc tuckˑfnˑmain*(): int

type tuckˑactorˑResultMsgKind* = enum msgPut
type tuckˑactorˑResultMsg* = object
  tuckTag*: tuckˑactorˑResultMsgKind
  c*: int

type tuckˑactorˑResult* = ptr tuckˑactorˑResultState
type tuckˑactorˑResultState* = object
  code*: int
  ready*: bool
  mailbox*: Mailbox[tuckˑactorˑResultMsg, 8]

var tuckˑactorˑResultStorage*: tuckˑactorˑResultState
tuckˑactorˑResultStorage.code = 0
tuckˑactorˑResultStorage.ready = false
let tuckˑactorˑResultSingleton* = addr tuckˑactorˑResultStorage

proc handleMsg*(self: tuckˑactorˑResult, msg: tuckˑactorˑResultMsg) =
  case msg.tuckTag
  of msgPut:
    let c = msg.c
    if true:
      tuckPoke(self.code, c)
      tuckPoke(self.ready, true)

proc draintuckˑactorˑResult(): bool {.gcsafe.} =
  {.cast(gcsafe).}:
    result = false
    for m in messages(tuckˑactorˑResultSingleton.mailbox):
      handleMsg(tuckˑactorˑResultSingleton, m)
      tuckCheckWaiters()
      result = true

var tuckˑactorˑResultSlot*: pointer
proc registerActortuckˑactorˑResult*() =
  tuckˑactorˑResultSlot = tuckStartActorFrame(draintuckˑactorˑResult)

type TuckFˑtuckˑtaskˑserve* = object
    tuckHdr*: TuckFrameHdr
    tuckRes*: ptr TuckSlot[bool]
    tuckDest*: ptr bool
    lfd: int
    tuckˑvˑc: TuckResult[tuple[fd: int]]
    tuckOwnTmp1: TuckResult[tuple[data: string]]
    tuckDefer0: bool

proc TuckSˑtuckˑtaskˑserveˑ0*(env: pointer): TuckHop {.nimcall.}
proc TuckIOˑtuckˑtaskˑserveˑ0*(env: pointer) {.nimcall.}
proc TuckSˑtuckˑtaskˑserveˑ1*(env: pointer): TuckHop {.nimcall.}
proc TuckSˑtuckˑtaskˑserveˑ2*(env: pointer): TuckHop {.nimcall.}
proc TuckSˑtuckˑtaskˑserveˑ3*(env: pointer): TuckHop {.nimcall.}
proc TuckIOˑtuckˑtaskˑserveˑ1*(env: pointer) {.nimcall.}
proc TuckSˑtuckˑtaskˑserveˑ4*(env: pointer): TuckHop {.nimcall.}
proc TuckIOˑtuckˑtaskˑserveˑ2*(env: pointer) {.nimcall.}
proc TuckSˑtuckˑtaskˑserveˑ5*(env: pointer): TuckHop {.nimcall.}
proc TuckIOˑtuckˑtaskˑserveˑ3*(env: pointer) {.nimcall.}
proc TuckSˑtuckˑtaskˑserveˑ6*(env: pointer): TuckHop {.nimcall.}
proc TuckSˑtuckˑtaskˑserveˑ7*(env: pointer): TuckHop {.nimcall.}
proc tuckSlExit(tuckF: ptr TuckFˑtuckˑtaskˑserve)
proc TuckXˑtuckˑtaskˑserveˑ1(tuckF: ptr TuckFˑtuckˑtaskˑserve)
proc TuckNewˑtuckˑtaskˑserve*(tuckAt: ptr TuckFˑtuckˑtaskˑserve, tuckRes: ptr TuckSlot[bool], tuckDest: ptr bool, lfd: int): ptr TuckFˑtuckˑtaskˑserve =
  if tuckAt == nil: result = tuckSlAlloc(TuckFˑtuckˑtaskˑserve)
  else:
    zeroMem(tuckAt, sizeof(TuckFˑtuckˑtaskˑserve))
    result = tuckAt
    result.tuckHdr.embedded = true
  result.tuckHdr.stage = TuckSˑtuckˑtaskˑserveˑ0
  result.tuckRes = tuckRes
  result.tuckDest = tuckDest
  tuckStore(result.lfd, lfd)

proc TuckSˑtuckˑtaskˑserveˑ0*(env: pointer): TuckHop {.nimcall.} =
  let tuckF = cast[ptr TuckFˑtuckˑtaskˑserve](env)
  template lfd: untyped = tuckF.lfd
  template tuckˑvˑc: untyped = tuckF.tuckˑvˑc
  template tuckOwnTmp1: untyped = tuckF.tuckOwnTmp1
  return tuckSlOnStack(addr tuckF.tuckHdr, TuckSˑtuckˑtaskˑserveˑ1, TuckIOˑtuckˑtaskˑserveˑ0)

proc TuckSˑtuckˑtaskˑserveˑ1*(env: pointer): TuckHop {.nimcall.} =
  let tuckF = cast[ptr TuckFˑtuckˑtaskˑserve](env)
  template lfd: untyped = tuckF.lfd
  template tuckˑvˑc: untyped = tuckF.tuckˑvˑc
  template tuckOwnTmp1: untyped = tuckF.tuckOwnTmp1
  if tuckˑvˑc.ok: return TuckSˑtuckˑtaskˑserveˑ3(env)
  else: return TuckSˑtuckˑtaskˑserveˑ7(env)

proc TuckSˑtuckˑtaskˑserveˑ2*(env: pointer): TuckHop {.nimcall.} =
  let tuckF = cast[ptr TuckFˑtuckˑtaskˑserve](env)
  template lfd: untyped = tuckF.lfd
  template tuckˑvˑc: untyped = tuckF.tuckˑvˑc
  template tuckOwnTmp1: untyped = tuckF.tuckOwnTmp1
  return tuckSlRetVoid(tuckF, tuckSlExit)

proc TuckSˑtuckˑtaskˑserveˑ3*(env: pointer): TuckHop {.nimcall.} =
  let tuckF = cast[ptr TuckFˑtuckˑtaskˑserve](env)
  template lfd: untyped = tuckF.lfd
  template tuckˑvˑc: untyped = tuckF.tuckˑvˑc
  template tuckOwnTmp1: untyped = tuckF.tuckOwnTmp1
  return tuckSlOnStack(addr tuckF.tuckHdr, TuckSˑtuckˑtaskˑserveˑ4, TuckIOˑtuckˑtaskˑserveˑ1)

proc TuckSˑtuckˑtaskˑserveˑ4*(env: pointer): TuckHop {.nimcall.} =
  let tuckF = cast[ptr TuckFˑtuckˑtaskˑserve](env)
  template lfd: untyped = tuckF.lfd
  template tuckˑvˑc: untyped = tuckF.tuckˑvˑc
  template tuckOwnTmp1: untyped = tuckF.tuckOwnTmp1
  tuckF.tuckDefer0 = true
  discard tuckOwnTmp1
  return tuckSlOnStack(addr tuckF.tuckHdr, TuckSˑtuckˑtaskˑserveˑ5, TuckIOˑtuckˑtaskˑserveˑ2)

proc TuckSˑtuckˑtaskˑserveˑ5*(env: pointer): TuckHop {.nimcall.} =
  let tuckF = cast[ptr TuckFˑtuckˑtaskˑserve](env)
  template lfd: untyped = tuckF.lfd
  template tuckˑvˑc: untyped = tuckF.tuckˑvˑc
  template tuckOwnTmp1: untyped = tuckF.tuckOwnTmp1
  return tuckSlOnStack(addr tuckF.tuckHdr, TuckSˑtuckˑtaskˑserveˑ6, TuckIOˑtuckˑtaskˑserveˑ3)

proc TuckSˑtuckˑtaskˑserveˑ6*(env: pointer): TuckHop {.nimcall.} =
  let tuckF = cast[ptr TuckFˑtuckˑtaskˑserve](env)
  template lfd: untyped = tuckF.lfd
  template tuckˑvˑc: untyped = tuckF.tuckˑvˑc
  template tuckOwnTmp1: untyped = tuckF.tuckOwnTmp1
  TuckXˑtuckˑtaskˑserveˑ1(tuckF)
  return TuckSˑtuckˑtaskˑserveˑ2(env)

proc TuckSˑtuckˑtaskˑserveˑ7*(env: pointer): TuckHop {.nimcall.} =
  let tuckF = cast[ptr TuckFˑtuckˑtaskˑserve](env)
  template lfd: untyped = tuckF.lfd
  template tuckˑvˑc: untyped = tuckF.tuckˑvˑc
  template tuckOwnTmp1: untyped = tuckF.tuckOwnTmp1
  return TuckSˑtuckˑtaskˑserveˑ2(env)

proc TuckIOˑtuckˑtaskˑserveˑ0*(env: pointer) {.nimcall.} =
  let tuckF = cast[ptr TuckFˑtuckˑtaskˑserve](env)
  template lfd: untyped = tuckF.lfd
  template tuckˑvˑc: untyped = tuckF.tuckˑvˑc
  template tuckOwnTmp1: untyped = tuckF.tuckOwnTmp1
  tuckˑvˑc = tuckˑmodˑnet.accept(lfd)
  discard

proc TuckIOˑtuckˑtaskˑserveˑ1*(env: pointer) {.nimcall.} =
  let tuckF = cast[ptr TuckFˑtuckˑtaskˑserve](env)
  template lfd: untyped = tuckF.lfd
  template tuckˑvˑc: untyped = tuckF.tuckˑvˑc
  template tuckOwnTmp1: untyped = tuckF.tuckOwnTmp1
  tuckStore(tuckOwnTmp1, tuckˑmodˑnet.recv(tuckˑvˑc.value.fd, 256))
  discard

proc TuckIOˑtuckˑtaskˑserveˑ2*(env: pointer) {.nimcall.} =
  let tuckF = cast[ptr TuckFˑtuckˑtaskˑserve](env)
  template lfd: untyped = tuckF.lfd
  template tuckˑvˑc: untyped = tuckF.tuckˑvˑc
  template tuckOwnTmp1: untyped = tuckF.tuckOwnTmp1
  discard tuckˑmodˑnet.send(tuckˑvˑc.value.fd, "pong")
  discard

proc TuckIOˑtuckˑtaskˑserveˑ3*(env: pointer) {.nimcall.} =
  let tuckF = cast[ptr TuckFˑtuckˑtaskˑserve](env)
  template lfd: untyped = tuckF.lfd
  template tuckˑvˑc: untyped = tuckF.tuckˑvˑc
  template tuckOwnTmp1: untyped = tuckF.tuckOwnTmp1
  tuckˑmodˑnet.close(tuckˑvˑc.value.fd)
  discard

proc tuckSlExit(tuckF: ptr TuckFˑtuckˑtaskˑserve) =
  template lfd: untyped = tuckF.lfd
  template tuckˑvˑc: untyped = tuckF.tuckˑvˑc
  template tuckOwnTmp1: untyped = tuckF.tuckOwnTmp1
  if tuckF.tuckDefer0:
    tuckDrop(tuckOwnTmp1)
    tuckF.tuckDefer0 = false
  discard

proc TuckXˑtuckˑtaskˑserveˑ1(tuckF: ptr TuckFˑtuckˑtaskˑserve) =
  template lfd: untyped = tuckF.lfd
  template tuckˑvˑc: untyped = tuckF.tuckˑvˑc
  template tuckOwnTmp1: untyped = tuckF.tuckOwnTmp1
  if tuckF.tuckDefer0:
    tuckDrop(tuckOwnTmp1)
    tuckF.tuckDefer0 = false


type TuckFˑtuckˑtaskˑclient* = object
    tuckHdr*: TuckFrameHdr
    tuckRes*: ptr TuckSlot[bool]
    tuckDest*: ptr bool
    port: int
    tuckˑvˑc: TuckResult[tuple[fd: int]]
    tuckˑvˑr: TuckResult[tuple[data: string]]
    tuckDefer0: bool

proc TuckSˑtuckˑtaskˑclientˑ0*(env: pointer): TuckHop {.nimcall.}
proc TuckIOˑtuckˑtaskˑclientˑ0*(env: pointer) {.nimcall.}
proc TuckSˑtuckˑtaskˑclientˑ1*(env: pointer): TuckHop {.nimcall.}
proc TuckSˑtuckˑtaskˑclientˑ2*(env: pointer): TuckHop {.nimcall.}
proc TuckIOˑtuckˑtaskˑclientˑ6*(env: pointer) {.nimcall.}
proc TuckSˑtuckˑtaskˑclientˑ3*(env: pointer): TuckHop {.nimcall.}
proc TuckIOˑtuckˑtaskˑclientˑ1*(env: pointer) {.nimcall.}
proc TuckSˑtuckˑtaskˑclientˑ4*(env: pointer): TuckHop {.nimcall.}
proc TuckIOˑtuckˑtaskˑclientˑ2*(env: pointer) {.nimcall.}
proc TuckSˑtuckˑtaskˑclientˑ5*(env: pointer): TuckHop {.nimcall.}
proc TuckIOˑtuckˑtaskˑclientˑ3*(env: pointer) {.nimcall.}
proc TuckSˑtuckˑtaskˑclientˑ6*(env: pointer): TuckHop {.nimcall.}
proc TuckSˑtuckˑtaskˑclientˑ7*(env: pointer): TuckHop {.nimcall.}
proc TuckIOˑtuckˑtaskˑclientˑ5*(env: pointer) {.nimcall.}
proc TuckSˑtuckˑtaskˑclientˑ8*(env: pointer): TuckHop {.nimcall.}
proc TuckSˑtuckˑtaskˑclientˑ9*(env: pointer): TuckHop {.nimcall.}
proc TuckSˑtuckˑtaskˑclientˑ10*(env: pointer): TuckHop {.nimcall.}
proc TuckIOˑtuckˑtaskˑclientˑ4*(env: pointer) {.nimcall.}
proc TuckSˑtuckˑtaskˑclientˑ11*(env: pointer): TuckHop {.nimcall.}
proc TuckSˑtuckˑtaskˑclientˑ12*(env: pointer): TuckHop {.nimcall.}
proc TuckSˑtuckˑtaskˑclientˑ13*(env: pointer): TuckHop {.nimcall.}
proc TuckSˑtuckˑtaskˑclientˑ14*(env: pointer): TuckHop {.nimcall.}
proc TuckSˑtuckˑtaskˑclientˑ15*(env: pointer): TuckHop {.nimcall.}
proc TuckSˑtuckˑtaskˑclientˑ16*(env: pointer): TuckHop {.nimcall.}
proc tuckSlExit(tuckF: ptr TuckFˑtuckˑtaskˑclient)
proc TuckXˑtuckˑtaskˑclientˑ1(tuckF: ptr TuckFˑtuckˑtaskˑclient)
proc TuckNewˑtuckˑtaskˑclient*(tuckAt: ptr TuckFˑtuckˑtaskˑclient, tuckRes: ptr TuckSlot[bool], tuckDest: ptr bool, port: int): ptr TuckFˑtuckˑtaskˑclient =
  if tuckAt == nil: result = tuckSlAlloc(TuckFˑtuckˑtaskˑclient)
  else:
    zeroMem(tuckAt, sizeof(TuckFˑtuckˑtaskˑclient))
    result = tuckAt
    result.tuckHdr.embedded = true
  result.tuckHdr.stage = TuckSˑtuckˑtaskˑclientˑ0
  result.tuckRes = tuckRes
  result.tuckDest = tuckDest
  tuckStore(result.port, port)

proc TuckSˑtuckˑtaskˑclientˑ0*(env: pointer): TuckHop {.nimcall.} =
  let tuckF = cast[ptr TuckFˑtuckˑtaskˑclient](env)
  template port: untyped = tuckF.port
  template tuckˑvˑc: untyped = tuckF.tuckˑvˑc
  template tuckˑvˑr: untyped = tuckF.tuckˑvˑr
  return tuckSlOnStack(addr tuckF.tuckHdr, TuckSˑtuckˑtaskˑclientˑ1, TuckIOˑtuckˑtaskˑclientˑ0)

proc TuckSˑtuckˑtaskˑclientˑ1*(env: pointer): TuckHop {.nimcall.} =
  let tuckF = cast[ptr TuckFˑtuckˑtaskˑclient](env)
  template port: untyped = tuckF.port
  template tuckˑvˑc: untyped = tuckF.tuckˑvˑc
  template tuckˑvˑr: untyped = tuckF.tuckˑvˑr
  if tuckˑvˑc.ok: return TuckSˑtuckˑtaskˑclientˑ3(env)
  else: return TuckSˑtuckˑtaskˑclientˑ15(env)

proc TuckSˑtuckˑtaskˑclientˑ2*(env: pointer): TuckHop {.nimcall.} =
  let tuckF = cast[ptr TuckFˑtuckˑtaskˑclient](env)
  template port: untyped = tuckF.port
  template tuckˑvˑc: untyped = tuckF.tuckˑvˑc
  template tuckˑvˑr: untyped = tuckF.tuckˑvˑr
  return tuckSlOnStack(addr tuckF.tuckHdr, TuckSˑtuckˑtaskˑclientˑ16, TuckIOˑtuckˑtaskˑclientˑ6)

proc TuckSˑtuckˑtaskˑclientˑ3*(env: pointer): TuckHop {.nimcall.} =
  let tuckF = cast[ptr TuckFˑtuckˑtaskˑclient](env)
  template port: untyped = tuckF.port
  template tuckˑvˑc: untyped = tuckF.tuckˑvˑc
  template tuckˑvˑr: untyped = tuckF.tuckˑvˑr
  return tuckSlOnStack(addr tuckF.tuckHdr, TuckSˑtuckˑtaskˑclientˑ4, TuckIOˑtuckˑtaskˑclientˑ1)

proc TuckSˑtuckˑtaskˑclientˑ4*(env: pointer): TuckHop {.nimcall.} =
  let tuckF = cast[ptr TuckFˑtuckˑtaskˑclient](env)
  template port: untyped = tuckF.port
  template tuckˑvˑc: untyped = tuckF.tuckˑvˑc
  template tuckˑvˑr: untyped = tuckF.tuckˑvˑr
  return tuckSlOnStack(addr tuckF.tuckHdr, TuckSˑtuckˑtaskˑclientˑ5, TuckIOˑtuckˑtaskˑclientˑ2)

proc TuckSˑtuckˑtaskˑclientˑ5*(env: pointer): TuckHop {.nimcall.} =
  let tuckF = cast[ptr TuckFˑtuckˑtaskˑclient](env)
  template port: untyped = tuckF.port
  template tuckˑvˑc: untyped = tuckF.tuckˑvˑc
  template tuckˑvˑr: untyped = tuckF.tuckˑvˑr
  tuckF.tuckDefer0 = true
  return tuckSlOnStack(addr tuckF.tuckHdr, TuckSˑtuckˑtaskˑclientˑ6, TuckIOˑtuckˑtaskˑclientˑ3)

proc TuckSˑtuckˑtaskˑclientˑ6*(env: pointer): TuckHop {.nimcall.} =
  let tuckF = cast[ptr TuckFˑtuckˑtaskˑclient](env)
  template port: untyped = tuckF.port
  template tuckˑvˑc: untyped = tuckF.tuckˑvˑc
  template tuckˑvˑr: untyped = tuckF.tuckˑvˑr
  if tuckˑvˑr.ok: return TuckSˑtuckˑtaskˑclientˑ8(env)
  else: return TuckSˑtuckˑtaskˑclientˑ13(env)

proc TuckSˑtuckˑtaskˑclientˑ7*(env: pointer): TuckHop {.nimcall.} =
  let tuckF = cast[ptr TuckFˑtuckˑtaskˑclient](env)
  template port: untyped = tuckF.port
  template tuckˑvˑc: untyped = tuckF.tuckˑvˑc
  template tuckˑvˑr: untyped = tuckF.tuckˑvˑr
  return tuckSlOnStack(addr tuckF.tuckHdr, TuckSˑtuckˑtaskˑclientˑ14, TuckIOˑtuckˑtaskˑclientˑ5)

proc TuckSˑtuckˑtaskˑclientˑ8*(env: pointer): TuckHop {.nimcall.} =
  let tuckF = cast[ptr TuckFˑtuckˑtaskˑclient](env)
  template port: untyped = tuckF.port
  template tuckˑvˑc: untyped = tuckF.tuckˑvˑc
  template tuckˑvˑr: untyped = tuckF.tuckˑvˑr
  if (tuckˑvˑr.value.data == "pong"): return TuckSˑtuckˑtaskˑclientˑ10(env)
  else: return TuckSˑtuckˑtaskˑclientˑ12(env)

proc TuckSˑtuckˑtaskˑclientˑ9*(env: pointer): TuckHop {.nimcall.} =
  let tuckF = cast[ptr TuckFˑtuckˑtaskˑclient](env)
  template port: untyped = tuckF.port
  template tuckˑvˑc: untyped = tuckF.tuckˑvˑc
  template tuckˑvˑr: untyped = tuckF.tuckˑvˑr
  return TuckSˑtuckˑtaskˑclientˑ7(env)

proc TuckSˑtuckˑtaskˑclientˑ10*(env: pointer): TuckHop {.nimcall.} =
  let tuckF = cast[ptr TuckFˑtuckˑtaskˑclient](env)
  template port: untyped = tuckF.port
  template tuckˑvˑc: untyped = tuckF.tuckˑvˑc
  template tuckˑvˑr: untyped = tuckF.tuckˑvˑr
  return tuckSlOnStack(addr tuckF.tuckHdr, TuckSˑtuckˑtaskˑclientˑ11, TuckIOˑtuckˑtaskˑclientˑ4)

proc TuckSˑtuckˑtaskˑclientˑ11*(env: pointer): TuckHop {.nimcall.} =
  let tuckF = cast[ptr TuckFˑtuckˑtaskˑclient](env)
  template port: untyped = tuckF.port
  template tuckˑvˑc: untyped = tuckF.tuckˑvˑc
  template tuckˑvˑr: untyped = tuckF.tuckˑvˑr
  return tuckSlRetVoid(tuckF, tuckSlExit)

proc TuckSˑtuckˑtaskˑclientˑ12*(env: pointer): TuckHop {.nimcall.} =
  let tuckF = cast[ptr TuckFˑtuckˑtaskˑclient](env)
  template port: untyped = tuckF.port
  template tuckˑvˑc: untyped = tuckF.tuckˑvˑc
  template tuckˑvˑr: untyped = tuckF.tuckˑvˑr
  return TuckSˑtuckˑtaskˑclientˑ9(env)

proc TuckSˑtuckˑtaskˑclientˑ13*(env: pointer): TuckHop {.nimcall.} =
  let tuckF = cast[ptr TuckFˑtuckˑtaskˑclient](env)
  template port: untyped = tuckF.port
  template tuckˑvˑc: untyped = tuckF.tuckˑvˑc
  template tuckˑvˑr: untyped = tuckF.tuckˑvˑr
  return TuckSˑtuckˑtaskˑclientˑ7(env)

proc TuckSˑtuckˑtaskˑclientˑ14*(env: pointer): TuckHop {.nimcall.} =
  let tuckF = cast[ptr TuckFˑtuckˑtaskˑclient](env)
  template port: untyped = tuckF.port
  template tuckˑvˑc: untyped = tuckF.tuckˑvˑc
  template tuckˑvˑr: untyped = tuckF.tuckˑvˑr
  return tuckSlRetVoid(tuckF, tuckSlExit)

proc TuckSˑtuckˑtaskˑclientˑ15*(env: pointer): TuckHop {.nimcall.} =
  let tuckF = cast[ptr TuckFˑtuckˑtaskˑclient](env)
  template port: untyped = tuckF.port
  template tuckˑvˑc: untyped = tuckF.tuckˑvˑc
  template tuckˑvˑr: untyped = tuckF.tuckˑvˑr
  return TuckSˑtuckˑtaskˑclientˑ2(env)

proc TuckSˑtuckˑtaskˑclientˑ16*(env: pointer): TuckHop {.nimcall.} =
  let tuckF = cast[ptr TuckFˑtuckˑtaskˑclient](env)
  template port: untyped = tuckF.port
  template tuckˑvˑc: untyped = tuckF.tuckˑvˑc
  template tuckˑvˑr: untyped = tuckF.tuckˑvˑr
  return tuckSlRetVoid(tuckF, tuckSlExit)

proc TuckIOˑtuckˑtaskˑclientˑ0*(env: pointer) {.nimcall.} =
  let tuckF = cast[ptr TuckFˑtuckˑtaskˑclient](env)
  template port: untyped = tuckF.port
  template tuckˑvˑc: untyped = tuckF.tuckˑvˑc
  template tuckˑvˑr: untyped = tuckF.tuckˑvˑr
  tuckˑvˑc = tuckˑmodˑnet.connect("127.0.0.1", port)
  discard

proc TuckIOˑtuckˑtaskˑclientˑ6*(env: pointer) {.nimcall.} =
  let tuckF = cast[ptr TuckFˑtuckˑtaskˑclient](env)
  template port: untyped = tuckF.port
  template tuckˑvˑc: untyped = tuckF.tuckˑvˑc
  template tuckˑvˑr: untyped = tuckF.tuckˑvˑr
  sendWaiting(tuckˑactorˑResultSingleton.mailbox, tuckˑactorˑResultMsg(tuckTag: msgPut, c: 4), tuckˑactorˑResultSlot, "Result")
  tuckNotifySend(tuckˑactorˑResultSlot)
  discard

proc TuckIOˑtuckˑtaskˑclientˑ1*(env: pointer) {.nimcall.} =
  let tuckF = cast[ptr TuckFˑtuckˑtaskˑclient](env)
  template port: untyped = tuckF.port
  template tuckˑvˑc: untyped = tuckF.tuckˑvˑc
  template tuckˑvˑr: untyped = tuckF.tuckˑvˑr
  discard tuckˑmodˑnet.send(tuckˑvˑc.value.fd, "ping")
  discard

proc TuckIOˑtuckˑtaskˑclientˑ2*(env: pointer) {.nimcall.} =
  let tuckF = cast[ptr TuckFˑtuckˑtaskˑclient](env)
  template port: untyped = tuckF.port
  template tuckˑvˑc: untyped = tuckF.tuckˑvˑc
  template tuckˑvˑr: untyped = tuckF.tuckˑvˑr
  tuckStore(tuckˑvˑr, tuckˑmodˑnet.recv(tuckˑvˑc.value.fd, 256))
  discard

proc TuckIOˑtuckˑtaskˑclientˑ3*(env: pointer) {.nimcall.} =
  let tuckF = cast[ptr TuckFˑtuckˑtaskˑclient](env)
  template port: untyped = tuckF.port
  template tuckˑvˑc: untyped = tuckF.tuckˑvˑc
  template tuckˑvˑr: untyped = tuckF.tuckˑvˑr
  tuckˑmodˑnet.close(tuckˑvˑc.value.fd)
  discard

proc TuckIOˑtuckˑtaskˑclientˑ5*(env: pointer) {.nimcall.} =
  let tuckF = cast[ptr TuckFˑtuckˑtaskˑclient](env)
  template port: untyped = tuckF.port
  template tuckˑvˑc: untyped = tuckF.tuckˑvˑc
  template tuckˑvˑr: untyped = tuckF.tuckˑvˑr
  sendWaiting(tuckˑactorˑResultSingleton.mailbox, tuckˑactorˑResultMsg(tuckTag: msgPut, c: 3), tuckˑactorˑResultSlot, "Result")
  tuckNotifySend(tuckˑactorˑResultSlot)
  discard

proc TuckIOˑtuckˑtaskˑclientˑ4*(env: pointer) {.nimcall.} =
  let tuckF = cast[ptr TuckFˑtuckˑtaskˑclient](env)
  template port: untyped = tuckF.port
  template tuckˑvˑc: untyped = tuckF.tuckˑvˑc
  template tuckˑvˑr: untyped = tuckF.tuckˑvˑr
  sendWaiting(tuckˑactorˑResultSingleton.mailbox, tuckˑactorˑResultMsg(tuckTag: msgPut, c: 42), tuckˑactorˑResultSlot, "Result")
  tuckNotifySend(tuckˑactorˑResultSlot)
  discard

proc tuckSlExit(tuckF: ptr TuckFˑtuckˑtaskˑclient) =
  template port: untyped = tuckF.port
  template tuckˑvˑc: untyped = tuckF.tuckˑvˑc
  template tuckˑvˑr: untyped = tuckF.tuckˑvˑr
  if tuckF.tuckDefer0:
    tuckDrop(tuckˑvˑr)
    tuckF.tuckDefer0 = false
  discard

proc TuckXˑtuckˑtaskˑclientˑ1(tuckF: ptr TuckFˑtuckˑtaskˑclient) =
  template port: untyped = tuckF.port
  template tuckˑvˑc: untyped = tuckF.tuckˑvˑc
  template tuckˑvˑr: untyped = tuckF.tuckˑvˑr
  if tuckF.tuckDefer0:
    tuckDrop(tuckˑvˑr)
    tuckF.tuckDefer0 = false


proc tuckˑfnˑdone*(): bool =
  return tuckPeekAt(addr tuckˑactorˑResultSingleton.ready)

proc tuckˑfnˑmain*(): int =
  var tuckˑvˑl = tuckˑmodˑnet.listen(34593)
  if tuckˑvˑl.ok:
    if true:
      tuckSlReady(addr TuckNewˑtuckˑtaskˑserve(nil, nil, nil, tuckˑvˑl.value.fd).tuckHdr)
      tuckSlReady(addr TuckNewˑtuckˑtaskˑclient(nil, nil, nil, 34593).tuckHdr)
      tuckWaitOn(tuckˑactorˑResultSlot, tuckˑfnˑdone)
      tuckˑmodˑnet.close(tuckˑvˑl.value.fd)
      tuckˑmodˑscheduler.stop()
      return tuckPeekAt(addr tuckˑactorˑResultSingleton.code)
  return 1

