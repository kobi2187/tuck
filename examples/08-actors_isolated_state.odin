#+feature dynamic-literals
package main

import rt "./tuckrt"

tuckˑtypeˑLight :: enum { Red, Yellow, Green }

tuckˑactorˑTrafficLightMsgKind :: enum { msgNext }
tuckˑactorˑTrafficLightMsg :: struct {
	tuckTag: tuckˑactorˑTrafficLightMsgKind,
}
tuckˑactorˑTrafficLight :: struct {
	state: tuckˑtypeˑLight,
	mailbox: rt.Mailbox(tuckˑactorˑTrafficLightMsg, 4),
}

tuckˑactorˑTrafficLightSingleton: tuckˑactorˑTrafficLight

handleMsg_tuckˑactorˑTrafficLight :: proc(self: ^tuckˑactorˑTrafficLight, msg: tuckˑactorˑTrafficLightMsg) {
	switch msg.tuckTag {
	case .msgNext:
    self.state = ((self.state == tuckˑtypeˑLight.Red) ? tuckˑtypeˑLight.Green : ((self.state == tuckˑtypeˑLight.Green) ? tuckˑtypeˑLight.Yellow : tuckˑtypeˑLight.Red))
	}
}

tuckˑactorˑTrafficLightSlot: rawptr

drain_tuckˑactorˑTrafficLight :: proc() -> bool {
	didWork := false
	batch, n := rt.takeBatch(&tuckˑactorˑTrafficLightSingleton.mailbox)
	for i in 0 ..< n {
		handleMsg_tuckˑactorˑTrafficLight(&tuckˑactorˑTrafficLightSingleton, batch[i])
		rt.tuckCheckWaiters()
		didWork = true
	}
	return didWork
}

sendNext_tuckˑactorˑTrafficLight :: proc(self: ^tuckˑactorˑTrafficLight) {
	rt.sendWaiting(&self.mailbox, tuckˑactorˑTrafficLightMsg{tuckTag = .msgNext}, tuckˑactorˑTrafficLightSlot, "TrafficLight")
	rt.tuckNotifySend(tuckˑactorˑTrafficLightSlot)
}

main :: proc() {
	context.allocator = rt.tuckTrackAllocator()
	tuckˑactorˑTrafficLightSingleton.state = tuckˑtypeˑLight.Red
	rt.tuckAsyncInit()
	tuckˑactorˑTrafficLightSlot = rt.tuckStartActorFrame(drain_tuckˑactorˑTrafficLight)
	rt.tuckDrainActors()
	rt.tuckTrackCheck()
}
