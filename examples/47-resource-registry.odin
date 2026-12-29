#+feature dynamic-literals
package main

import "core:os"
import rt "./tuckrt"

tuckˑtypeˑNetState :: enum { Connecting, Ready, Closed }
canTransition_tuckˑtypeˑNetState :: proc(frm: tuckˑtypeˑNetState, to: tuckˑtypeˑNetState) -> bool {
	switch frm {
	case .Connecting: return to == .Ready || to == .Closed
	case .Ready: return to == .Closed
	case .Closed: return false
	}
	return false
}
transitionTo_tuckˑtypeˑNetState :: proc(self: ^tuckˑtypeˑNetState, target: tuckˑtypeˑNetState) {
	assert(canTransition_tuckˑtypeˑNetState(self^, target), "Invalid transition")
	self^ = target
}

tuckˑtypeˑSocket :: struct {
	fd: int,
	sent: int,
}

NetHandle :: rt.SlabRef
tuckRes_net: rt.ResourceTable = {kind = "net", cap = 10000, policy = .Lazy, onFull = .Error, sweepBatch = 100}
FileHandle :: rt.SlabRef
tuckRes_file: rt.ResourceTable = {kind = "file", cap = 8, policy = .Strict, onFull = .Absent, sweepBatch = 0}
UdpHandle :: rt.SlabRef
tuckRes_udp: rt.ResourceTable = {kind = "udp", cap = 0, policy = .Lazy, onFull = .Absent, sweepBatch = 0}

tuckˑslabˑNetHandleCells := rt.SlabFixed(tuckˑtypeˑSocket, 10000){name = "net handle"}

tuckˑslabˑFileHandleCells := rt.SlabFixed(int, 8){name = "file handle"}

tuckˑslabˑUdpHandleCells := rt.SlabChunked(tuckˑtypeˑSocket){name = "udp handle"}

tuck_unhandled :: proc(code: u32, site: string) {
	rt.tuckReportUnhandled(code, site)
}
@(init)
tuck_register_unhandled :: proc "contextless" () {
	rt.tuckUnhandledHook = tuck_unhandled
}

tuckˑfnˑrawOpenUdp :: proc(p0: $T0) -> int {
	rt.tuckPending("rawOpenUdp", true, false)
	return {}
}

tuckˑfnˑrawClose :: proc(p0: $T0) {
	rt.tuckPending("rawClose", true, false)
}


tuckˑfnˑcloseSocket :: proc (s: tuckˑtypeˑSocket) {
  tuckˑfnˑrawClose(s.fd)
}

tuckˑfnˑopenUdp :: proc (port: u16) -> rt.TuckResult(rt.SlabRef) {
  tuckˑvˑfd := tuckˑfnˑrawOpenUdp(port)
  return rt.acquireResource(&tuckRes_udp, &tuckˑslabˑUdpHandleCells, tuckˑtypeˑSocket{fd = tuckˑvˑfd, sent = 0}, "47-resource-registry:94", tuckˑfnˑcloseSocket_closes_udp)
}

tuckˑfnˑcount :: proc (sock: rt.SlabRef, bytes: int) {
  rt.tuckSlabCell(&tuckˑslabˑUdpHandleCells, sock).value.sent = rt.tuckArith(rt.tuckSlabCell(&tuckˑslabˑUdpHandleCells, sock).value.sent, bytes, .Add, .Trap, "int")
}

tuckˑfnˑwithScratch :: proc (n: int) -> int {
  tuckˑvˑscratch := n
  defer {
    tuckˑvˑscratch = 0
  }
  return rt.tuckArith(tuckˑvˑscratch, 1, .Add, .Trap, "int")
}

tuckˑfnˑserve :: proc (port: u16) -> int {
  tuckˑvˑsock := tuckˑfnˑopenUdp(port)
  if (tuckˑvˑsock.status == .Ok) {
      defer {
        rt.finishResource(&tuckRes_udp, &tuckˑslabˑUdpHandleCells, tuckˑvˑsock.value)
      }
      tuckˑfnˑcount(tuckˑvˑsock.value, 1)
      return rt.tuckSlabCell(&tuckˑslabˑUdpHandleCells, tuckˑvˑsock.value).value.sent
  }
  return 0
}

tuckˑfnˑmain :: proc () -> int {
  return tuckˑfnˑwithScratch(16)
}

tuckˑfnˑcloseSocket_closes_udp :: proc (h: rt.SlabRef) {
  tuckˑfnˑcloseSocket(rt.tuckSlabCell(&tuckˑslabˑUdpHandleCells, h).value)
  rt.tuckSlabFree(&tuckˑslabˑUdpHandleCells, h)
}

tuckSlabsRelease :: proc() {
	when rt.TUCK_TRACK {
		rt.tuckSlabRelease(&tuckˑslabˑNetHandleCells)
		rt.tuckSlabRelease(&tuckˑslabˑFileHandleCells)
		rt.tuckSlabRelease(&tuckˑslabˑUdpHandleCells)
	}
}

main :: proc() {
	context.allocator = rt.tuckTrackAllocator()
	mainRc := tuckˑfnˑmain()
	rt.shutdownResources(&tuckRes_udp)
	rt.shutdownResources(&tuckRes_file)
	rt.shutdownResources(&tuckRes_net)
	tuckSlabsRelease()
	rt.tuckTrackCheck()
	os.exit(mainRc)
}
