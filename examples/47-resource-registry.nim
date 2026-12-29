{.experimental: "codeReordering".}
import "../compiler/tuck_rt"

proc tuckˑfnˑcloseSocket*(s: tuckˑtypeˑSocket): void
proc tuckˑfnˑopenUdp*(port: uint16): TuckResult[SlabRef]
proc tuckˑfnˑcount*(sock: SlabRef, bytes: int): void
proc tuckˑfnˑwithScratch*(n: int): int
proc tuckˑfnˑserve*(port: uint16): int
proc tuckˑfnˑmain*(): int
proc tuckˑfnˑcloseSocket_closes_udp*(h: SlabRef): void

type tuckˑtypeˑNetState* = enum Connecting, Ready, Closed
proc canTransition*(frm, to: tuckˑtypeˑNetState): bool =
  case frm
  of Connecting: to in {Ready, Closed}
  of Ready: to in {Closed}
  of Closed: false
proc transitionTo*(self: var tuckˑtypeˑNetState, target: tuckˑtypeˑNetState) =
  if not canTransition(self, target):
    raise newException(ValueError, "Invalid transition " & $self & " -> " & $target)
  self = target

type tuckˑtypeˑSocket* = object
  fd*: int
  sent*: int

type NetHandle* = SlabRef
var tuckRes_net* = ResourceTable(kind: "net", cap: 10000, policy: rtLazy, onFull: rtoError, sweepBatch: 100)
type FileHandle* = SlabRef
var tuckRes_file* = ResourceTable(kind: "file", cap: 8, policy: rtStrict, onFull: rtoAbsent, sweepBatch: 0)
type UdpHandle* = SlabRef
var tuckRes_udp* = ResourceTable(kind: "udp", cap: 0, policy: rtLazy, onFull: rtoAbsent, sweepBatch: 0)

var tuckˑslabˑNetHandleCells* = SlabFixed[tuckˑtypeˑSocket, 10000](name: "net handle")
var tuckˑslabˑFileHandleCells* = SlabFixed[int, 8](name: "file handle")
var tuckˑslabˑUdpHandleCells* = SlabChunked[tuckˑtypeˑSocket](name: "udp handle")
proc tuckErrName*(code: uint32): string =
  case code
  of errCode("47-resource-registry/NetState.Connecting"): "47-resource-registry/NetState.Connecting"
  of errCode("47-resource-registry/NetState.Ready"): "47-resource-registry/NetState.Ready"
  of errCode("47-resource-registry/NetState.Closed"): "47-resource-registry/NetState.Closed"
  of errCode("NotImplemented"): "NotImplemented"
  else: "code " & $code
proc tuck_unhandled*(code: uint32, site: string) =
  tuckReportUnhandled(code, site)
  stderr.writeLine("TUCK ERROR NAME: " & tuckErrName(code))
tuckUnhandledHook = cast[TuckUnhandledProc](tuck_unhandled)

proc tuckˑfnˑrawOpenUdp*[T0](p0: T0): int =
  tuckPending("rawOpenUdp", true, false)

proc tuckˑfnˑrawClose*[T0](p0: T0): void =
  tuckPending("rawClose", true, false)


proc tuckˑfnˑcloseSocket*(s: tuckˑtypeˑSocket): void =
  tuckˑfnˑrawClose(s.fd)

proc tuckˑfnˑopenUdp*(port: uint16): TuckResult[SlabRef] =
  var tuckˑvˑfd = tuckˑfnˑrawOpenUdp(port)
  return acquireResource(tuckRes_udp, tuckˑslabˑUdpHandleCells, tuckˑtypeˑSocket(fd: tuckˑvˑfd, sent: 0), "47-resource-registry:94", tuckˑfnˑcloseSocket_closes_udp)

proc tuckˑfnˑcount*(sock: SlabRef, bytes: int): void =
  tuckSlabCell(tuckˑslabˑUdpHandleCells, sock).value.sent = tuckArith(tuckSlabCell(tuckˑslabˑUdpHandleCells, sock).value.sent, bytes, ovAdd, ovTrap, "int")

proc tuckˑfnˑwithScratch*(n: int): int =
  var tuckˑvˑscratch = n
  defer:
    tuckˑvˑscratch = 0
  return tuckArith(tuckˑvˑscratch, 1, ovAdd, ovTrap, "int")

proc tuckˑfnˑserve*(port: uint16): int =
  var tuckˑvˑsock = tuckˑfnˑopenUdp(port)
  if tuckˑvˑsock.ok:
    if true:
      defer:
        finishResource(tuckRes_udp, tuckˑslabˑUdpHandleCells, tuckˑvˑsock.value)
      tuckˑfnˑcount(tuckˑvˑsock.value, 1)
      return tuckSlabCell(tuckˑslabˑUdpHandleCells, tuckˑvˑsock.value).value.sent
  return 0

proc tuckˑfnˑmain*(): int =
  return tuckˑfnˑwithScratch(16)

proc tuckˑfnˑcloseSocket_closes_udp*(h: SlabRef): void =
  tuckˑfnˑcloseSocket(tuckSlabCell(tuckˑslabˑUdpHandleCells, h).value)
  tuckSlabFree(tuckˑslabˑUdpHandleCells, h)

