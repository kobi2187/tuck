#+feature dynamic-literals
package main

import rt "./tuckrt"

TRec_value :: struct ($T_value: typeid) {
	value: T_value,
}

TRec_feed :: struct ($T_feed: typeid) {
	feed: T_feed,
}

tuckˑtypeˑFeed :: struct {
	title: string,
	episodeCount: int,
}

tuckˑtypeˑFeed_drop :: proc(x: tuckˑtypeˑFeed) {
  rt.tuckStrFree(x.title)
}

tuckˑtypeˑFeed_eq :: proc(a, b: tuckˑtypeˑFeed) -> bool {
  if !(a.title == b.title) { return false }
  if !(a.episodeCount == b.episodeCount) { return false }
  return true
}

tuckˑactorˑCounterMsgKind :: enum { msgIncrement, msgReset }
tuckˑactorˑCounterMsg :: struct {
	tuckTag: tuckˑactorˑCounterMsgKind,
	n: int,
}
tuckˑactorˑCounter :: struct {
	count: int,
	mailbox: rt.Mailbox(tuckˑactorˑCounterMsg, 8),
}

tuckˑactorˑCounterSingleton: tuckˑactorˑCounter

handleMsg_tuckˑactorˑCounter :: proc(self: ^tuckˑactorˑCounter, msg: tuckˑactorˑCounterMsg) {
	switch msg.tuckTag {
	case .msgIncrement:
		n := msg.n
    self.count = rt.tuckArith(self.count, n, .Add, .Trap, "int")
	case .msgReset:
    self.count = 0
	}
}

tuckˑactorˑCounterSlot: rawptr

drain_tuckˑactorˑCounter :: proc() -> bool {
	didWork := false
	batch, n := rt.takeBatch(&tuckˑactorˑCounterSingleton.mailbox)
	for i in 0 ..< n {
		handleMsg_tuckˑactorˑCounter(&tuckˑactorˑCounterSingleton, batch[i])
		rt.tuckCheckWaiters()
		didWork = true
	}
	return didWork
}

sendIncrement_tuckˑactorˑCounter :: proc(self: ^tuckˑactorˑCounter, n: int) {
	rt.sendWaiting(&self.mailbox, tuckˑactorˑCounterMsg{tuckTag = .msgIncrement, n = n}, tuckˑactorˑCounterSlot, "Counter")
	rt.tuckNotifySend(tuckˑactorˑCounterSlot)
}

sendReset_tuckˑactorˑCounter :: proc(self: ^tuckˑactorˑCounter) {
	rt.sendWaiting(&self.mailbox, tuckˑactorˑCounterMsg{tuckTag = .msgReset}, tuckˑactorˑCounterSlot, "Counter")
	rt.tuckNotifySend(tuckˑactorˑCounterSlot)
}

tuckˑfnˑreadSensor :: proc(p0: $T0) -> rt.TuckResult(TRec_value(u16)) {
	rt.tuckPending("readSensor", false, true)
	return {status = .Err, err = 0x29C502AA /* NotImplemented */}
}

tuckˑobjectˑPodcastApp :: struct {
}

fetchFeed :: proc(p0: $T0) -> rt.TuckResult(TRec_feed(tuckˑtypeˑFeed)) {
	rt.tuckPending("fetchFeed", false, true)
	return {status = .Err, err = 0x29C502AA /* NotImplemented */}
}



main :: proc() {
	context.allocator = rt.tuckTrackAllocator()
	tuckˑactorˑCounterSingleton.count = 0
	rt.tuckAsyncInit()
	tuckˑactorˑCounterSlot = rt.tuckStartActorFrame(drain_tuckˑactorˑCounter)
	rt.tuckDrainActors()
	rt.tuckTrackCheck()
}
