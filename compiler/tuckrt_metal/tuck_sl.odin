// The stackless scheduler on a board: twin of compiler/tuck_sl.nim's
// freestanding branches and of the hosted compiler/tuckrt/tuck_sl.odin. One
// thread, so no thread-locals; an interrupt may ready a frame (a `bind`'s
// event delivery), so the ready list is changed with interrupts masked.
package tuckrt

import "base:intrinsics"

TuckStageFn :: #type proc(env: rawptr) -> TuckHop

TuckHop :: struct {
	fn:  TuckStageFn,
	env: rawptr,
}

TuckFrameHdr :: struct {
	stage:    TuckStageFn,
	caller:   ^TuckFrameHdr,
	next:     ^TuckFrameHdr,
	embedded: bool, // built inside another frame or on main's stack: never freed
	holder:   u32, // who runs in it (tuck_resources.odin): a task's own, or the caller's
}

// A task's result: `waiter` is the awaiting frame, or tuckSlDone() once the
// task is done (the hosted runtime's twin, tuckrt/tuck_sl.odin).
TuckSlot :: struct($T: typeid) {
	value:  T,
	waiter: ^TuckFrameHdr,
}

tuckSlDone :: #force_inline proc "contextless" () -> ^TuckFrameHdr {
	return (^TuckFrameHdr)(uintptr(1))
}
tuckSlDoneYet :: #force_inline proc "contextless" (s: ^TuckSlot($T)) -> bool { return s.waiter == tuckSlDone() }
tuckSlArm :: #force_inline proc "contextless" (s: ^TuckSlot($T)) { s.waiter = nil }

@(private)
slHead, slTail: ^TuckFrameHdr

tuckSlDriving: int

tuckTurn :: proc() {} // nothing here is on a stack of its own
tuckTurnEnds :: proc() {}

tuckSlReady :: proc "contextless" (f: ^TuckFrameHdr) {
	saved := tuck_irq_save()
	f.next = nil
	if slTail == nil {slHead = f} else {slTail.next = f}
	slTail = f
	tuck_irq_restore(saved)
}

tuckSlHasReady :: proc "contextless" () -> bool {return slHead != nil}

tuckSlDrive :: proc(h: TuckHop) {
	h := h
	holder := tuckHolderCur // each stage sets its own; the driver is itself after
	tuckSlDriving += 1
	for h.fn != nil {h = h.fn(h.env)}
	tuckSlDriving -= 1
	tuckHolderCur = holder
}

// Run the first ready frame until it pauses or finishes; false when none.
tuckSlRunOne :: proc() -> bool {
	saved := tuck_irq_save()
	f := slHead
	if f != nil {
		slHead = f.next
		if slHead == nil do slTail = nil
	}
	tuck_irq_restore(saved)
	if f == nil do return false
	tuckSlDrive(TuckHop{f.stage, f})
	return true
}

// Run until nothing is ready: a spawned task nobody awaits still finishes.
tuckSlRunAll :: proc() {
	for tuckSlRunOne() {}
}

tuckSlReturnHop :: proc "contextless" (f: ^TuckFrameHdr) -> TuckHop {
	c := f.caller
	if c == nil do return TuckHop{}
	return TuckHop{c.stage, c}
}

tuckSlSignal :: proc(s: ^TuckSlot($T)) {
	w := s.waiter
	s.waiter = tuckSlDone()
	if w != nil do tuckSlReady(w)
}

tuckSlComplete :: proc(s: ^TuckSlot($T), v: T) {
	s.value = v
	tuckSlSignal(s)
}

// The slot is not signalled: the frame's finish does that last.
tuckSlFinish :: proc(slot: ^TuckSlot($T), dest: ^T, v: T) {
	if slot != nil {
		slot.value = v
	} else if dest != nil {
		dest^ = v
	} else {
		tuckDrop(v)
	}
}

tuckSlAwait :: proc(f: ^TuckFrameHdr, s: ^TuckSlot($T), next: TuckStageFn) -> TuckHop {
	f.stage = next
	if s.waiter == tuckSlDone() do return TuckHop{next, f}
	s.waiter = f
	return TuckHop{}
}

// Main awaiting a task: no reactor on a board, just drive the ready frames
// until the slot is filled (as the Nim metal runtime).
tuckSlAwaitMain :: proc(s: ^TuckSlot($T)) -> T {
	for !tuckSlDoneYet(s) {
		tuckSlRunAll()
	}
	return s.value
}

// No helper stack on a board: a pausing statement runs inline on the
// caller's stack (its waits are polled externs, which complete).
tuckSlOnStack :: proc(f: ^TuckFrameHdr, next: TuckStageFn, body: proc(env: rawptr)) -> TuckHop {
	f.stage = next
	body(rawptr(f))
	tuckSlReady(f) // the others next: it may have taken any time
	return TuckHop{}
}

// The hosted entry boots a reactor and drives it after main; a board has
// only the ready list.
tuckAsyncInit :: proc() {}
tuckRun :: proc() { tuckSlRunAll() }

// --- ISR-safe single-word handoff (twin of tuck_sl.nim's) --------------------

@(private) ISR_SLOTS :: 16
@(private) isrValue: [ISR_SLOTS]int
@(private) isrPending: [ISR_SLOTS]bool
@(private) isrOverrun: [ISR_SLOTS]u32

tuckIsrPost :: proc "contextless" (slot: int, value: int) {
	if slot < 0 || slot >= ISR_SLOTS do return
	if intrinsics.volatile_load(&isrPending[slot]) {
		isrOverrun[slot] += 1
		return
	}
	intrinsics.volatile_store(&isrValue[slot], value)
	tuck_dmb()
	intrinsics.volatile_store(&isrPending[slot], true)
}

tuckIsrTake :: proc "contextless" (slot: int) -> int {
	if slot < 0 || slot >= ISR_SLOTS do return 0
	if !intrinsics.volatile_load(&isrPending[slot]) do return 0
	v := intrinsics.volatile_load(&isrValue[slot])
	tuck_dmb()
	intrinsics.volatile_store(&isrPending[slot], false)
	return v
}

tuckIsrOverruns :: proc "contextless" (slot: int) -> int {
	if slot < 0 || slot >= ISR_SLOTS do return 0
	return int(intrinsics.volatile_load(&isrOverrun[slot]))
}
