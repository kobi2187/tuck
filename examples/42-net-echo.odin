#+feature dynamic-literals using-stmt
package main

import "core:os"
import rt "./tuckrt"
import tuckˑmodˑnet "./mod_net"
import tuckˑmodˑscheduler "./mod_scheduler"
import tuckˑmodˑshapes_42_net_echo "./mod_shapes_42_net_echo"

tuckˑactorˑResultMsgKind :: enum { msgPut }
tuckˑactorˑResultMsg :: struct {
	tuckTag: tuckˑactorˑResultMsgKind,
	c: int,
}
tuckˑactorˑResult :: struct {
	code: int,
	ready: bool,
	mailbox: rt.Mailbox(tuckˑactorˑResultMsg, 8),
}

tuckˑactorˑResultSingleton: tuckˑactorˑResult

handleMsg_tuckˑactorˑResult :: proc(self: ^tuckˑactorˑResult, msg: tuckˑactorˑResultMsg) {
	switch msg.tuckTag {
	case .msgPut:
		c := msg.c
    rt.tuckPoke(&self.code, c)
    rt.tuckPoke(&self.ready, true)
	}
}

tuckˑactorˑResultSlot: rawptr

drain_tuckˑactorˑResult :: proc() -> bool {
	didWork := false
	batch, n := rt.takeBatch(&tuckˑactorˑResultSingleton.mailbox)
	for i in 0 ..< n {
		handleMsg_tuckˑactorˑResult(&tuckˑactorˑResultSingleton, batch[i])
		rt.tuckCheckWaiters()
		didWork = true
	}
	return didWork
}

sendPut_tuckˑactorˑResult :: proc(self: ^tuckˑactorˑResult, c: int) {
	rt.sendWaiting(&self.mailbox, tuckˑactorˑResultMsg{tuckTag = .msgPut, c = c}, tuckˑactorˑResultSlot, "Result")
	rt.tuckNotifySend(tuckˑactorˑResultSlot)
}

TuckFˑtuckˑtaskˑserve :: struct {
	tuckHdr: rt.TuckFrameHdr,
	tuckRes: ^rt.TuckSlot(bool),
	tuckDest: ^bool,
	lfd: int,
	tuckˑvˑc: rt.TuckResult(tuckˑmodˑshapes_42_net_echo.TRec_fd(int)),
	tuckOwnTmp1: rt.TuckResult(tuckˑmodˑshapes_42_net_echo.TRec_data(string)),
	tuckDefer0: bool,
}

TuckNewˑtuckˑtaskˑserve :: proc(tuckAt: ^TuckFˑtuckˑtaskˑserve, tuckRes: ^rt.TuckSlot(bool), tuckDest: ^bool, lfd: int) -> ^TuckFˑtuckˑtaskˑserve {
	f := tuckAt
	if f == nil { f = new(TuckFˑtuckˑtaskˑserve) } else { f^ = {}; f.tuckHdr.embedded = true }
	f.tuckHdr.stage = TuckSˑtuckˑtaskˑserveˑ0
	f.tuckRes = tuckRes
	f.tuckDest = tuckDest
	f.lfd = lfd
	return f
}

TuckRetˑtuckˑtaskˑserve :: proc(tuckF: ^TuckFˑtuckˑtaskˑserve) -> rt.TuckHop {
	slot := tuckF.tuckRes
	if slot != nil do slot.value = true
	TuckExitˑtuckˑtaskˑserve(tuckF)
	h := rt.tuckSlReturnHop(&tuckF.tuckHdr)
	if !tuckF.tuckHdr.embedded do free(tuckF)
	if slot != nil do rt.tuckSlSignal(slot)
	return h
}

TuckSˑtuckˑtaskˑserveˑ0 :: proc(env: rawptr) -> rt.TuckHop {
  tuckF := (^TuckFˑtuckˑtaskˑserve)(env)
  using tuckF
  return rt.tuckSlOnStack(&tuckF.tuckHdr, TuckSˑtuckˑtaskˑserveˑ1, TuckIOˑtuckˑtaskˑserveˑ0)
}

TuckIOˑtuckˑtaskˑserveˑ0 :: proc(env: rawptr) {
  tuckF := (^TuckFˑtuckˑtaskˑserve)(env)
  using tuckF
  tuckˑvˑc = tuckˑmodˑnet.accept(lfd)
  _ = tuckˑvˑc
}

TuckSˑtuckˑtaskˑserveˑ1 :: proc(env: rawptr) -> rt.TuckHop {
  tuckF := (^TuckFˑtuckˑtaskˑserve)(env)
  using tuckF
  if (tuckˑvˑc.status == .Ok) do return TuckSˑtuckˑtaskˑserveˑ3(env)
  return TuckSˑtuckˑtaskˑserveˑ7(env)
}

TuckSˑtuckˑtaskˑserveˑ2 :: proc(env: rawptr) -> rt.TuckHop {
  tuckF := (^TuckFˑtuckˑtaskˑserve)(env)
  using tuckF
  return TuckRetˑtuckˑtaskˑserve(tuckF)
}

TuckSˑtuckˑtaskˑserveˑ3 :: proc(env: rawptr) -> rt.TuckHop {
  tuckF := (^TuckFˑtuckˑtaskˑserve)(env)
  using tuckF
  return rt.tuckSlOnStack(&tuckF.tuckHdr, TuckSˑtuckˑtaskˑserveˑ4, TuckIOˑtuckˑtaskˑserveˑ1)
}

TuckIOˑtuckˑtaskˑserveˑ1 :: proc(env: rawptr) {
  tuckF := (^TuckFˑtuckˑtaskˑserve)(env)
  using tuckF
  tuckOwnTmp1 = tuckˑmodˑnet.recv(tuckˑvˑc.value.fd, 256)
  _ = tuckOwnTmp1
}

TuckSˑtuckˑtaskˑserveˑ4 :: proc(env: rawptr) -> rt.TuckHop {
  tuckF := (^TuckFˑtuckˑtaskˑserve)(env)
  using tuckF
  tuckDefer0 = true
  _ = tuckOwnTmp1
  return rt.tuckSlOnStack(&tuckF.tuckHdr, TuckSˑtuckˑtaskˑserveˑ5, TuckIOˑtuckˑtaskˑserveˑ2)
}

TuckIOˑtuckˑtaskˑserveˑ2 :: proc(env: rawptr) {
  tuckF := (^TuckFˑtuckˑtaskˑserve)(env)
  using tuckF
  _ = tuckˑmodˑnet.send(tuckˑvˑc.value.fd, "pong")
}

TuckSˑtuckˑtaskˑserveˑ5 :: proc(env: rawptr) -> rt.TuckHop {
  tuckF := (^TuckFˑtuckˑtaskˑserve)(env)
  using tuckF
  return rt.tuckSlOnStack(&tuckF.tuckHdr, TuckSˑtuckˑtaskˑserveˑ6, TuckIOˑtuckˑtaskˑserveˑ3)
}

TuckIOˑtuckˑtaskˑserveˑ3 :: proc(env: rawptr) {
  tuckF := (^TuckFˑtuckˑtaskˑserve)(env)
  using tuckF
  tuckˑmodˑnet.close(tuckˑvˑc.value.fd)
}

TuckSˑtuckˑtaskˑserveˑ6 :: proc(env: rawptr) -> rt.TuckHop {
  tuckF := (^TuckFˑtuckˑtaskˑserve)(env)
  using tuckF
  TuckXˑtuckˑtaskˑserveˑ1(tuckF)
  return TuckSˑtuckˑtaskˑserveˑ2(env)
}

TuckSˑtuckˑtaskˑserveˑ7 :: proc(env: rawptr) -> rt.TuckHop {
  tuckF := (^TuckFˑtuckˑtaskˑserve)(env)
  using tuckF
  return TuckSˑtuckˑtaskˑserveˑ2(env)
}

TuckExitˑtuckˑtaskˑserve :: proc(tuckF: ^TuckFˑtuckˑtaskˑserve) {
  using tuckF
  if tuckDefer0 {
    { rt.tuckStrFree(tuckOwnTmp1.value.data) }
    tuckDefer0 = false
  }
}
TuckXˑtuckˑtaskˑserveˑ1 :: proc(tuckF: ^TuckFˑtuckˑtaskˑserve) {
  using tuckF
  if tuckDefer0 {
    { rt.tuckStrFree(tuckOwnTmp1.value.data) }
    tuckDefer0 = false
  }
}

TuckFˑtuckˑtaskˑclient :: struct {
	tuckHdr: rt.TuckFrameHdr,
	tuckRes: ^rt.TuckSlot(bool),
	tuckDest: ^bool,
	port: int,
	tuckˑvˑc: rt.TuckResult(tuckˑmodˑshapes_42_net_echo.TRec_fd(int)),
	tuckˑvˑr: rt.TuckResult(tuckˑmodˑshapes_42_net_echo.TRec_data(string)),
	tuckDefer0: bool,
}

TuckNewˑtuckˑtaskˑclient :: proc(tuckAt: ^TuckFˑtuckˑtaskˑclient, tuckRes: ^rt.TuckSlot(bool), tuckDest: ^bool, port: int) -> ^TuckFˑtuckˑtaskˑclient {
	f := tuckAt
	if f == nil { f = new(TuckFˑtuckˑtaskˑclient) } else { f^ = {}; f.tuckHdr.embedded = true }
	f.tuckHdr.stage = TuckSˑtuckˑtaskˑclientˑ0
	f.tuckRes = tuckRes
	f.tuckDest = tuckDest
	f.port = port
	return f
}

TuckRetˑtuckˑtaskˑclient :: proc(tuckF: ^TuckFˑtuckˑtaskˑclient) -> rt.TuckHop {
	slot := tuckF.tuckRes
	if slot != nil do slot.value = true
	TuckExitˑtuckˑtaskˑclient(tuckF)
	h := rt.tuckSlReturnHop(&tuckF.tuckHdr)
	if !tuckF.tuckHdr.embedded do free(tuckF)
	if slot != nil do rt.tuckSlSignal(slot)
	return h
}

TuckSˑtuckˑtaskˑclientˑ0 :: proc(env: rawptr) -> rt.TuckHop {
  tuckF := (^TuckFˑtuckˑtaskˑclient)(env)
  using tuckF
  return rt.tuckSlOnStack(&tuckF.tuckHdr, TuckSˑtuckˑtaskˑclientˑ1, TuckIOˑtuckˑtaskˑclientˑ0)
}

TuckIOˑtuckˑtaskˑclientˑ0 :: proc(env: rawptr) {
  tuckF := (^TuckFˑtuckˑtaskˑclient)(env)
  using tuckF
  tuckˑvˑc = tuckˑmodˑnet.connect("127.0.0.1", port)
  _ = tuckˑvˑc
}

TuckSˑtuckˑtaskˑclientˑ1 :: proc(env: rawptr) -> rt.TuckHop {
  tuckF := (^TuckFˑtuckˑtaskˑclient)(env)
  using tuckF
  if (tuckˑvˑc.status == .Ok) do return TuckSˑtuckˑtaskˑclientˑ3(env)
  return TuckSˑtuckˑtaskˑclientˑ15(env)
}

TuckSˑtuckˑtaskˑclientˑ2 :: proc(env: rawptr) -> rt.TuckHop {
  tuckF := (^TuckFˑtuckˑtaskˑclient)(env)
  using tuckF
  return rt.tuckSlOnStack(&tuckF.tuckHdr, TuckSˑtuckˑtaskˑclientˑ16, TuckIOˑtuckˑtaskˑclientˑ6)
}

TuckIOˑtuckˑtaskˑclientˑ6 :: proc(env: rawptr) {
  tuckF := (^TuckFˑtuckˑtaskˑclient)(env)
  using tuckF
  sendPut_tuckˑactorˑResult(&tuckˑactorˑResultSingleton, 4)
}

TuckSˑtuckˑtaskˑclientˑ3 :: proc(env: rawptr) -> rt.TuckHop {
  tuckF := (^TuckFˑtuckˑtaskˑclient)(env)
  using tuckF
  return rt.tuckSlOnStack(&tuckF.tuckHdr, TuckSˑtuckˑtaskˑclientˑ4, TuckIOˑtuckˑtaskˑclientˑ1)
}

TuckIOˑtuckˑtaskˑclientˑ1 :: proc(env: rawptr) {
  tuckF := (^TuckFˑtuckˑtaskˑclient)(env)
  using tuckF
  _ = tuckˑmodˑnet.send(tuckˑvˑc.value.fd, "ping")
}

TuckSˑtuckˑtaskˑclientˑ4 :: proc(env: rawptr) -> rt.TuckHop {
  tuckF := (^TuckFˑtuckˑtaskˑclient)(env)
  using tuckF
  return rt.tuckSlOnStack(&tuckF.tuckHdr, TuckSˑtuckˑtaskˑclientˑ5, TuckIOˑtuckˑtaskˑclientˑ2)
}

TuckIOˑtuckˑtaskˑclientˑ2 :: proc(env: rawptr) {
  tuckF := (^TuckFˑtuckˑtaskˑclient)(env)
  using tuckF
  tuckˑvˑr = tuckˑmodˑnet.recv(tuckˑvˑc.value.fd, 256)
  _ = tuckˑvˑr
}

TuckSˑtuckˑtaskˑclientˑ5 :: proc(env: rawptr) -> rt.TuckHop {
  tuckF := (^TuckFˑtuckˑtaskˑclient)(env)
  using tuckF
  tuckDefer0 = true
  return rt.tuckSlOnStack(&tuckF.tuckHdr, TuckSˑtuckˑtaskˑclientˑ6, TuckIOˑtuckˑtaskˑclientˑ3)
}

TuckIOˑtuckˑtaskˑclientˑ3 :: proc(env: rawptr) {
  tuckF := (^TuckFˑtuckˑtaskˑclient)(env)
  using tuckF
  tuckˑmodˑnet.close(tuckˑvˑc.value.fd)
}

TuckSˑtuckˑtaskˑclientˑ6 :: proc(env: rawptr) -> rt.TuckHop {
  tuckF := (^TuckFˑtuckˑtaskˑclient)(env)
  using tuckF
  if (tuckˑvˑr.status == .Ok) do return TuckSˑtuckˑtaskˑclientˑ8(env)
  return TuckSˑtuckˑtaskˑclientˑ13(env)
}

TuckSˑtuckˑtaskˑclientˑ7 :: proc(env: rawptr) -> rt.TuckHop {
  tuckF := (^TuckFˑtuckˑtaskˑclient)(env)
  using tuckF
  return rt.tuckSlOnStack(&tuckF.tuckHdr, TuckSˑtuckˑtaskˑclientˑ14, TuckIOˑtuckˑtaskˑclientˑ5)
}

TuckIOˑtuckˑtaskˑclientˑ5 :: proc(env: rawptr) {
  tuckF := (^TuckFˑtuckˑtaskˑclient)(env)
  using tuckF
  sendPut_tuckˑactorˑResult(&tuckˑactorˑResultSingleton, 3)
}

TuckSˑtuckˑtaskˑclientˑ8 :: proc(env: rawptr) -> rt.TuckHop {
  tuckF := (^TuckFˑtuckˑtaskˑclient)(env)
  using tuckF
  if (tuckˑvˑr.value.data == "pong") do return TuckSˑtuckˑtaskˑclientˑ10(env)
  return TuckSˑtuckˑtaskˑclientˑ12(env)
}

TuckSˑtuckˑtaskˑclientˑ9 :: proc(env: rawptr) -> rt.TuckHop {
  tuckF := (^TuckFˑtuckˑtaskˑclient)(env)
  using tuckF
  return TuckSˑtuckˑtaskˑclientˑ7(env)
}

TuckSˑtuckˑtaskˑclientˑ10 :: proc(env: rawptr) -> rt.TuckHop {
  tuckF := (^TuckFˑtuckˑtaskˑclient)(env)
  using tuckF
  return rt.tuckSlOnStack(&tuckF.tuckHdr, TuckSˑtuckˑtaskˑclientˑ11, TuckIOˑtuckˑtaskˑclientˑ4)
}

TuckIOˑtuckˑtaskˑclientˑ4 :: proc(env: rawptr) {
  tuckF := (^TuckFˑtuckˑtaskˑclient)(env)
  using tuckF
  sendPut_tuckˑactorˑResult(&tuckˑactorˑResultSingleton, 42)
}

TuckSˑtuckˑtaskˑclientˑ11 :: proc(env: rawptr) -> rt.TuckHop {
  tuckF := (^TuckFˑtuckˑtaskˑclient)(env)
  using tuckF
  return TuckRetˑtuckˑtaskˑclient(tuckF)
}

TuckSˑtuckˑtaskˑclientˑ12 :: proc(env: rawptr) -> rt.TuckHop {
  tuckF := (^TuckFˑtuckˑtaskˑclient)(env)
  using tuckF
  return TuckSˑtuckˑtaskˑclientˑ9(env)
}

TuckSˑtuckˑtaskˑclientˑ13 :: proc(env: rawptr) -> rt.TuckHop {
  tuckF := (^TuckFˑtuckˑtaskˑclient)(env)
  using tuckF
  return TuckSˑtuckˑtaskˑclientˑ7(env)
}

TuckSˑtuckˑtaskˑclientˑ14 :: proc(env: rawptr) -> rt.TuckHop {
  tuckF := (^TuckFˑtuckˑtaskˑclient)(env)
  using tuckF
  return TuckRetˑtuckˑtaskˑclient(tuckF)
}

TuckSˑtuckˑtaskˑclientˑ15 :: proc(env: rawptr) -> rt.TuckHop {
  tuckF := (^TuckFˑtuckˑtaskˑclient)(env)
  using tuckF
  return TuckSˑtuckˑtaskˑclientˑ2(env)
}

TuckSˑtuckˑtaskˑclientˑ16 :: proc(env: rawptr) -> rt.TuckHop {
  tuckF := (^TuckFˑtuckˑtaskˑclient)(env)
  using tuckF
  return TuckRetˑtuckˑtaskˑclient(tuckF)
}

TuckExitˑtuckˑtaskˑclient :: proc(tuckF: ^TuckFˑtuckˑtaskˑclient) {
  using tuckF
  if tuckDefer0 {
    { rt.tuckStrFree(tuckˑvˑr.value.data) }
    tuckDefer0 = false
  }
}
TuckXˑtuckˑtaskˑclientˑ1 :: proc(tuckF: ^TuckFˑtuckˑtaskˑclient) {
  using tuckF
  if tuckDefer0 {
    { rt.tuckStrFree(tuckˑvˑr.value.data) }
    tuckDefer0 = false
  }
}

tuckˑfnˑdone :: proc () -> bool {
  return rt.tuckPeekAt(&tuckˑactorˑResultSingleton.ready)
}

tuckˑfnˑmain :: proc () -> int {
  tuckˑvˑl := tuckˑmodˑnet.listen(34593)
  if (tuckˑvˑl.status == .Ok) {
      rt.tuckSlReady(&TuckNewˑtuckˑtaskˑserve(nil, nil, nil, tuckˑvˑl.value.fd).tuckHdr)
      rt.tuckSlReady(&TuckNewˑtuckˑtaskˑclient(nil, nil, nil, 34593).tuckHdr)
      rt.tuckWaitOn(tuckˑactorˑResultSlot, tuckˑfnˑdone)
      tuckˑmodˑnet.close(tuckˑvˑl.value.fd)
      tuckˑmodˑscheduler.stop()
      return rt.tuckPeekAt(&tuckˑactorˑResultSingleton.code)
  }
  return 1
}

main :: proc() {
	context.allocator = rt.tuckTrackAllocator()
	tuckˑactorˑResultSingleton.code = 0
	tuckˑactorˑResultSingleton.ready = false
	rt.tuckAsyncInit()
	tuckˑactorˑResultSlot = rt.tuckStartActorFrame(drain_tuckˑactorˑResult)
	mainRc := tuckˑfnˑmain()
	rt.tuckSlRunAll()
	rt.tuckRun()
	rt.tuckDrainActors()
	rt.tuckTrackCheck()
	os.exit(mainRc)
}
