// The STACKLESS runtime for Odin (#216, docs/stackless-concurrency.md): the
// twin of compiler/tuck_sl.nim, which explains it. A frame fn is a frame (a
// struct whose first field is TuckFrameHdr) plus stages, `proc(env: rawptr)
// -> TuckHop`; a hop is "run this stage on this frame next" and
// tuckSlDrive loops on it. Nothing switches stacks.
//
// Frames are heap frames (new/free, so the tracking allocator sees a leaked
// one); stack and slab frames are #219. Parking a frame on an fd or a timer
// is phase 4: until then a frame that would wait stops with exit 70.
package tuckrt

import "core:os"

TuckStageFn :: #type proc(env: rawptr) -> TuckHop

TuckHop :: struct {
	fn:  TuckStageFn,
	env: rawptr,
}

TuckFrameHdr :: struct {
	stage:    TuckStageFn,
	caller:   ^TuckFrameHdr,
	next:     ^TuckFrameHdr,
	embedded: bool, // built inside another frame or on main's stack (#219): never freed
}

TuckSlot :: struct($T: typeid) {
	value:  T,
	done:   bool,
	waiter: ^TuckFrameHdr,
}

when TUCK_LIB {
	@(private) slHead, slTail: ^TuckFrameHdr // the library's, under its gate (tuck_lib.odin)
} else {
	@(private, thread_local) slHead, slTail: ^TuckFrameHdr // per thread, as tuck_sl.nim says
}

// How many drivers are running stages on this thread: a blocking wait made
// inside a stage (tuckLendUntil) checks it, see tuckSlCannotPark.
@(thread_local) tuckSlDriving: int

tuckSlCannotPark :: proc() -> ! {
	tuckErrln("tuck: a stackless stage waited inside the runtime outside a helper stack (#216); build with --concurrency:stackful and report it")
	os.exit(70)
}

tuckSlReady :: proc(f: ^TuckFrameHdr) {
	f.next = nil
	if slTail == nil {slHead = f} else {slTail.next = f}
	slTail = f
}

// --- whose turn it is ---------------------------------------------------------
// A statement that may wait runs at once. Every one is counted, and the one after
// TUCK_TURN of them in a row goes to the back of the queue first: a task whose
// calls never have to wait would otherwise keep the thread (tuck_sl.nim).
TUCK_TURN :: #config(TUCK_TURN, 16)

when TUCK_LIB {
	tuckCalls: int
} else {
	@(thread_local) tuckCalls: int // since the scheduler ran this one
}

tuckTurnOver :: proc() -> bool {
	tuckCalls += 1
	return tuckCalls > TUCK_TURN
}

// Ahead of a call into the user's own foreign code, which may take any time.
tuckTurnEnds :: proc() {tuckCalls = TUCK_TURN}

tuckSlHasReady :: proc() -> bool {return slHead != nil}

tuckSlDrive :: proc(h: TuckHop) {
	h := h
	tuckSlDriving += 1
	for h.fn != nil {h = h.fn(h.env)}
	tuckSlDriving -= 1
}

// Run the first ready frame until it pauses or finishes; false when none.
tuckSlRunOne :: proc() -> bool {
	f := slHead
	if f == nil do return false
	slHead = f.next
	if slHead == nil do slTail = nil
	when TUCK_LIB { tuck_gate_touch() }
	tuckCalls = 0
	tuckSlDrive(TuckHop{f.stage, f})
	return true
}

// Run until nothing is ready: a spawned task nobody awaits still finishes.
tuckSlRunAll :: proc() {
	for tuckSlRunOne() {}
}

// The hop a finishing frame returns: its caller's next stage, or nothing.
tuckSlReturnHop :: proc(f: ^TuckFrameHdr) -> TuckHop {
	c := f.caller
	if c == nil do return TuckHop{}
	return TuckHop{c.stage, c}
}

// The task is done: its value lands in the slot and its awaiter wakes.
tuckSlComplete :: proc(s: ^TuckSlot($T), v: T) {
	s.value = v
	s.done = true
	if s.waiter != nil {
		tuckSlReady(s.waiter)
		s.waiter = nil
	}
}

// Where a frame's return value goes: its task slot, its caller's
// destination, or nowhere (a spawned task nobody awaits).
tuckSlFinish :: proc(slot: ^TuckSlot($T), dest: ^T, v: T) {
	if slot != nil {
		tuckSlComplete(slot, v)
	} else if dest != nil {
		dest^ = v
	} else {
		tuckDrop(v) // a task nobody awaits: its result has no other owner
	}
}

// Continue at `next` once the task behind `s` is done: at once if it is.
tuckSlAwait :: proc(f: ^TuckFrameHdr, s: ^TuckSlot($T), next: TuckStageFn) -> TuckHop {
	f.stage = next
	if s.done do return TuckHop{next, f}
	s.waiter = f
	return TuckHop{}
}

// A fn that is not a frame (main) awaiting a stackless task: lend the thread
// to the scheduler — frames, coroutines (the helper stacks of statements that
// wait) and the reactor — until the slot is done, as awaitResult does.
tuckSlAwaitMain :: proc(s: ^TuckSlot($T)) -> T {
	when TUCK_LIB {
		for !s.done do tuckGiveWay()
		return s.value
	}
	initLoop()
	for !s.done {
		if runNext() do continue
		if len(gLoop.waiters) == 0 {
			tuckErrln("tuck: deadlock — an awaited task can never finish (stackless)")
			os.exit(1)
		}
		runOnce(1)
	}
	return s.value
}

// A `critical:` block lowers to this pair: enter returns the mask state it
// found, exit restores it. No hosted ISR to exclude, so the state is 0.
tuckCriticalEnter :: proc() -> u32 { return 0 }
tuckCriticalExit :: proc(saved: u32) {}
