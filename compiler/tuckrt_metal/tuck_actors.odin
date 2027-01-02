// Actors on a board: twin of compiler/tuck_actors_metal.nim, which explains
// it. A mailbox is a ring of `[queue: N]` messages; each actor is a frame on
// the stackless scheduler, queued once per burst of sends; every mailbox
// access is under `critical:`, so an interrupt may send.
package tuckrt

// A ring of `Cap` messages, plus room to take a batch out: the emitted Odin
// drain walks a slice (`batch[:n]`), so the messages waiting when the drain
// began are copied there, and a handler may send to this same mailbox.
Mailbox :: struct($T: typeid, $Cap: int) {
	buf:   [Cap]T,
	head:  int,
	count: int,
	batch: [Cap]T,
}

DrainProc :: proc() -> bool

@(private)
ActorSlot :: struct {
	frame:  TuckFrameHdr, // first: the scheduler runs this header
	drain:  DrainProc,
	queued: bool,
	holder: u32,          // the actor as a holder of resources, once it has one
}

TUCK_MAX_ACTORS :: #config(TUCK_MAX_ACTORS, 16)

@(private)
actorSlots: [TUCK_MAX_ACTORS]ActorSlot
@(private)
actorSlotCount: int

// False when the mailbox is full and the message was not taken; the actor's
// `on_full` decides what then.
enqueue :: proc(mb: ^Mailbox($T, $Cap), msg: T) -> bool {
	saved := tuck_irq_save()
	defer tuck_irq_restore(saved)
	if mb.count >= Cap do return false
	mb.buf[(mb.head + mb.count) % Cap] = msg
	mb.count += 1
	return true
}

// The messages waiting now, oldest first, copied out of the ring.
takeBatch :: proc(mb: ^Mailbox($T, $Cap)) -> (batch: []T, n: int) {
	saved := tuck_irq_save()
	n = mb.count
	for i in 0 ..< n {
		mb.batch[i] = mb.buf[(mb.head + i) % Cap]
	}
	mb.head = (mb.head + n) % Cap
	mb.count = 0
	tuck_irq_restore(saved)
	return mb.batch[:], n
}

hasRoom :: proc(mb: ^Mailbox($T, $Cap)) -> bool { return mb.count < Cap }

// Every send is handed over as it is made: nothing is staged.
flushNow :: proc(mb: ^Mailbox($T, $Cap)) {}

// A waiter here is main itself, re-testing between scheduler passes.
tuckCheckWaiters :: proc() {}

@(private)
actorFrameStage :: proc(env: rawptr) -> TuckHop {
	// One pass: un-queue FIRST, then drain until empty, so a send landing
	// mid-drain (a handler's, or an interrupt's) re-queues the frame.
	slot := (^ActorSlot)(env)
	saved := tuck_irq_save()
	slot.queued = false
	tuck_irq_restore(saved)
	// run as the actor: one lasting holder of what its handlers use
	if slot.holder == 0 do slot.holder = tuckHolderNew()
	tuckHolderCur = slot.holder
	for slot.drain() {}
	return TuckHop{}
}

// Called once per actor, before main. Every actor is a frame on a board.
tuckStartActorFrame :: proc(drain: DrainProc, name := "") -> rawptr {
	if actorSlotCount >= TUCK_MAX_ACTORS do tuckFatal("more actors than TUCK_MAX_ACTORS")
	slot := &actorSlots[actorSlotCount]
	actorSlotCount += 1
	slot.drain = drain
	slot.frame.stage = actorFrameStage
	slot.queued = true
	tuckSlReady(&slot.frame)
	return slot
}

tuckStartActor :: proc(drain: DrainProc, name := "") -> rawptr { return tuckStartActorFrame(drain) }

// A read of another actor's field: one thread, so nothing can be changing it.
tuckAsk :: proc {tuckAskPlain, tuckAskAt}
tuckAskPlain :: proc(handle: rawptr, read: proc() -> $T) -> T { return read() }
tuckAskAt :: proc(handle: rawptr, read: proc(at: $A) -> $T, at: A) -> T { return read(at) }

// After a send: put the actor on the ready list unless it already is.
tuckNotifySend :: proc "contextless" (handle: rawptr) {
	if handle == nil do return
	slot := (^ActorSlot)(handle)
	saved := tuck_irq_save()
	if !slot.queued {
		slot.queued = true
		tuckSlReady(&slot.frame)
	}
	tuck_irq_restore(saved)
}

tuckMailboxFull :: proc(actor: string, why: string) {
	tuckFatal("an actor's mailbox is full and it declares `on_full: assert`")
}

// `on_full: wait`: run the scheduler until the receiver has made room. A
// receiver that never runs is a deadlock, and stops the program loudly.
sendWaiting :: proc(mb: ^Mailbox($T, $Cap), msg: T, handle: rawptr, actor: string) {
	for !enqueue(mb, msg) {
		tuckNotifySend(handle)
		if !tuckSlRunOne() do tuckFatal("a send waits on a full mailbox that nothing will drain")
	}
}

sendAsserting :: proc(mb: ^Mailbox($T, $Cap), msg: T, actor: string) {
	if !enqueue(mb, msg) do tuckMailboxFull(actor, "")
}

// After main: let every actor finish what was sent to it.
tuckDrainActors :: proc() { tuckSlRunAll() }

// --- event delivery for `bind` (bare-metal roadmap 2.2) ----------------------
// A `[stream]`, `[signal]` or `[latest]` event raised on a board is posted to
// its store and its registry's delivery frame readied; the frame runs the
// handlers outside the interrupt, in raise order. One frame per registry.

TuckDelivery :: struct {
	frame:  TuckFrameHdr, // first: the scheduler runs this header
	drain:  DrainProc,
	queued: bool,
}

@(private)
deliveryStage :: proc(env: rawptr) -> TuckHop {
	d := (^TuckDelivery)(env)
	saved := tuck_irq_save()
	d.queued = false
	tuck_irq_restore(saved)
	for d.drain() {}
	return TuckHop{}
}

// After a post: ready the registry's delivery frame unless it already is.
// Safe from an interrupt.
tuckDeliveryPost :: proc "contextless" (d: ^TuckDelivery, drain: DrainProc) {
	saved := tuck_irq_save()
	if !d.queued {
		d.queued = true
		d.drain = drain
		d.frame.stage = deliveryStage
		tuckSlReady(&d.frame)
	}
	tuck_irq_restore(saved)
}

// Nothing is ready: sleep until an interrupt, unless something became ready
// or `pred` came true meanwhile.
// The check and the sleep happen with interrupts masked: an interrupt that
// lands between "nothing is ready" and WFI would otherwise run first, ready a
// frame or make `pred` true, and the core would then sleep through it, waiting
// for an interrupt that may never come (the last byte on a UART: uart_rx timed
// out on Odin in CI). WFI still wakes on an interrupt pending while masked;
// unmasking then runs it.
@(private)
tuckIdleUnless :: proc(pred: proc() -> bool) {
	saved := tuck_irq_save()
	if !tuckSlHasReady() && !pred() do tuck_wfi()
	tuck_irq_restore(saved)
}

// `Actor.waitUntil {pred: :p}`: main runs the scheduler until `p` holds,
// sleeping until an interrupt when nothing is ready and a line is bound.
// `reads`, the other actors `p` reads, matters only where actors have threads.
tuckWaitOn :: proc(handle: rawptr, pred: proc() -> bool, reads: ..string) {
	for !pred() {
		if !tuckSlRunOne() {
			if tuck_bind_count == 0 {
				tuckFatal("waitUntil: nothing left to run and the condition is still false")
			}
			tuckIdleUnless(pred)
		}
	}
}

// std/scheduler's `runTasksUntil`: the event loop. Run what is ready, sleep
// (WFI) until an interrupt when nothing is, until `pred` holds.
runTasksUntil :: proc(pred: proc() -> bool) {
	for !pred() {
		if !tuckSlRunOne() {
			if tuck_bind_count == 0 {
				tuckFatal("runTasksUntil: nothing left to run and the condition is still false")
			}
			tuckIdleUnless(pred)
		}
	}
}

// std/scheduler's `stop`: nothing to stop on a board (no reactor).
stop :: proc() {}
