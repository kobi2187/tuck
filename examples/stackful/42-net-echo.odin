#+feature dynamic-literals
package main

import "core:os"
import rt "./tuckrt"
import tuckˑmodˑnet "./mod_net"
import tuckˑmodˑscheduler "./mod_scheduler"

SpawnEnv_tuckˑtaskˑserve :: struct {
	lfd: int,
}

spawn_tuckˑtaskˑserve :: proc() {
	e := (^SpawnEnv_tuckˑtaskˑserve)(context.user_ptr)
	tuckˑtaskˑserve(e.lfd)
	free(e)
}

SpawnEnv_tuckˑtaskˑclient :: struct {
	port: int,
}

spawn_tuckˑtaskˑclient :: proc() {
	e := (^SpawnEnv_tuckˑtaskˑclient)(context.user_ptr)
	tuckˑtaskˑclient(e.port)
	free(e)
}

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

tuckˑtaskˑserve :: proc(lfd: int) {
  rt.tuckTurn()
  tuckˑvˑc := tuckˑmodˑnet.accept(lfd)
  if (tuckˑvˑc.status == .Ok) {
      rt.tuckTurn()
      tuckOwnTmp1 := tuckˑmodˑnet.recv(tuckˑvˑc.value.fd, 256)
      defer { rt.tuckStrFree(tuckOwnTmp1.value.data) }
      _ = tuckOwnTmp1
      rt.tuckTurn()
      _ = tuckˑmodˑnet.send(tuckˑvˑc.value.fd, "pong")
      rt.tuckTurn()
      tuckˑmodˑnet.close(tuckˑvˑc.value.fd)
  }
  return
}

tuckˑtaskˑclient :: proc(port: int) {
  rt.tuckTurn()
  tuckˑvˑc := tuckˑmodˑnet.connect("127.0.0.1", port)
  if (tuckˑvˑc.status == .Ok) {
      rt.tuckTurn()
      _ = tuckˑmodˑnet.send(tuckˑvˑc.value.fd, "ping")
      rt.tuckTurn()
      tuckˑvˑr := tuckˑmodˑnet.recv(tuckˑvˑc.value.fd, 256)
      defer { rt.tuckStrFree(tuckˑvˑr.value.data) }
      rt.tuckTurn()
      tuckˑmodˑnet.close(tuckˑvˑc.value.fd)
      if (tuckˑvˑr.status == .Ok) {
          if (tuckˑvˑr.value.data == "pong") {
              rt.tuckTurn()
              sendPut_tuckˑactorˑResult(&tuckˑactorˑResultSingleton, 42)
              return
          }
      }
      rt.tuckTurn()
      sendPut_tuckˑactorˑResult(&tuckˑactorˑResultSingleton, 3)
      return
  }
  rt.tuckTurn()
  sendPut_tuckˑactorˑResult(&tuckˑactorˑResultSingleton, 4)
  return
}

tuckˑfnˑdone :: proc () -> bool {
  return rt.tuckPeekAt(&tuckˑactorˑResultSingleton.ready)
}

tuckˑfnˑmain :: proc () -> int {
  rt.tuckTurn()
  tuckˑvˑl := tuckˑmodˑnet.listen(34593)
  if (tuckˑvˑl.status == .Ok) {
      env0 := new(SpawnEnv_tuckˑtaskˑserve)
      env0.lfd = tuckˑvˑl.value.fd
      savedCtx0 := context.user_ptr
      context.user_ptr = env0
      rt.tuckSpawn(spawn_tuckˑtaskˑserve)
      context.user_ptr = savedCtx0
      env1 := new(SpawnEnv_tuckˑtaskˑclient)
      env1.port = 34593
      savedCtx1 := context.user_ptr
      context.user_ptr = env1
      rt.tuckSpawn(spawn_tuckˑtaskˑclient)
      context.user_ptr = savedCtx1
      rt.tuckTurn()
      rt.tuckWaitOn(tuckˑactorˑResultSlot, tuckˑfnˑdone)
      rt.tuckTurn()
      tuckˑmodˑnet.close(tuckˑvˑl.value.fd)
      rt.tuckTurn()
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
	tuckˑactorˑResultSlot = rt.tuckStartActor(drain_tuckˑactorˑResult)
	mainRc := tuckˑfnˑmain()
	rt.tuckRun()
	rt.tuckDrainActors()
	rt.tuckTrackCheck()
	os.exit(mainRc)
}
