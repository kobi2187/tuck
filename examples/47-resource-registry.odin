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

NetHandle :: rt.ResourceHandle
tuckRes_net: rt.ResourceTable = {kind = "net", cap = 10000, policy = .Lazy, onFull = .Error, sweepBatch = 100}
FileHandle :: rt.ResourceHandle
tuckRes_file: rt.ResourceTable = {kind = "file", cap = 8, policy = .Strict, onFull = .Absent, sweepBatch = 0, onFinish = rt.tuckResFlush}
UdpHandle :: rt.ResourceHandle
tuckRes_udp: rt.ResourceTable = {kind = "udp", cap = 0, policy = .Lazy, onFull = .Absent, sweepBatch = 0}
tuckResourcesShutdown :: proc() {
	rt.shutdownResources(&tuckRes_udp)
	rt.shutdownResources(&tuckRes_file)
	rt.shutdownResources(&tuckRes_net)
}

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


tuckˑfnˑopenUdp :: proc (port: u16) -> rt.TuckResult(UdpHandle) {
  return rt.acquireResource(&tuckRes_udp, i64(tuckˑfnˑrawOpenUdp(port)), "47-resource-registry:78")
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
        rt.finishResource(&tuckRes_udp, tuckˑvˑsock.value)
      }
      return 1
  }
  return 0
}

tuckˑfnˑmain :: proc () -> int {
  return tuckˑfnˑwithScratch(16)
}

main :: proc() {
	context.allocator = rt.tuckTrackAllocator()
	mainRc := tuckˑfnˑmain()
	tuckResourcesShutdown()
	rt.tuckTrackCheck()
	os.exit(mainRc)
}
