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
	embedded: bool, // built inside another frame or on main's stack (#219): never freed
	holder:   u32, // who runs in it (tuck_resources.odin): a task's own, or the caller's
}

// A task's result. `waiter` is the awaiting frame, or tuckSlDone() once the
// task is done: one word, so the handover is one swap on either side, and
// that swap is the task's last act (tuck_sl.nim's TuckSlot says why).
TuckSlot :: struct($T: typeid) {
	value:  T,
	waiter: ^TuckFrameHdr,
}

tuckSlDone :: #force_inline proc "contextless" () -> ^TuckFrameHdr {
	return (^TuckFrameHdr)(uintptr(1))
}

// Has the task behind `s` finished? What a fn that is not a frame polls.
tuckSlDoneYet :: #force_inline proc "contextless" (s: ^TuckSlot($T)) -> bool {
	when TUCK_ACTORS_POOL {
		return intrinsics.atomic_load_explicit(&s.waiter, .Acquire) == tuckSlDone()
	} else {
		return s.waiter == tuckSlDone()
	}
}

// Before a task is spawned into `s`: not done, nobody waiting.
tuckSlArm :: #force_inline proc "contextless" (s: ^TuckSlot($T)) { s.waiter = nil }

// How many drivers are running stages on this thread: a blocking wait made
// inside a stage (tuckLendUntil) checks it, see tuckSlCannotPark.
@(thread_local) tuckSlDriving: int

tuckSlCannotPark :: proc() -> ! {
	tuckErrln("tuck: a stackless stage waited inside the runtime outside a helper stack (#216); build with --concurrency:stackful and report it")
	os.exit(70)
}

tuckSlReady :: proc(f: ^TuckFrameHdr) {
	// On a pool worker, where every worker takes from (#222).
	when TUCK_ACTORS_POOL { if sharesFrames() { poolPutFrame(f); return } }
	f.next = nil
	s := side()
	if s.slTail == nil {s.slHead = f} else {s.slTail.next = f}
	s.slTail = f
}

// --- whose turn it is ---------------------------------------------------------
// A statement that may wait runs at once. Every one is counted, and the one after
// TUCK_TURN of them in a row goes to the back of the queue first: a task whose
// calls never have to wait would otherwise keep the thread (tuck_sl.nim).
TUCK_TURN :: #config(TUCK_TURN, 16)

tuckTurnOver :: proc() -> bool {
	s := side()
	s.calls += 1
	return s.calls > TUCK_TURN
}

// Ahead of a call into the user's own foreign code, which may take any time.
tuckTurnEnds :: proc() {side().calls = TUCK_TURN}

tuckSlHasReady :: proc() -> bool {
	when TUCK_ACTORS_POOL { if sharesFrames() && poolAnyFrame() do return true }
	return side().slHead != nil
}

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
	s := side()
	f := s.slHead
	if f != nil {
		s.slHead = f.next
		if s.slHead == nil do s.slTail = nil
	}
	when TUCK_ACTORS_POOL { if f == nil && sharesFrames() do f = poolTakeFrame() }
	if f == nil do return false
	when TUCK_LIB { if inLibrary() do tuck_gate_touch() }
	s.calls = 0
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

// The task is done: the one swap that says so, and its awaiter wakes. The
// task touches nothing of `s`, or of its own frame, after this.
tuckSlSignal :: proc(s: ^TuckSlot($T)) {
	when TUCK_ACTORS_POOL {
		w := intrinsics.atomic_exchange_explicit(&s.waiter, tuckSlDone(), .Acq_Rel)
	} else {
		w := s.waiter
		s.waiter = tuckSlDone()
	}
	if w != nil do tuckSlReady(w)
}

// The task is done: its value lands in the slot and its awaiter wakes.
tuckSlComplete :: proc(s: ^TuckSlot($T), v: T) {
	s.value = v
	tuckSlSignal(s)
}

// Where a frame's return value goes: its task slot, its caller's
// destination, or nowhere (a spawned task nobody awaits). The slot is not
// signalled: the frame's finish does that last.
tuckSlFinish :: proc(slot: ^TuckSlot($T), dest: ^T, v: T) {
	if slot != nil {
		slot.value = v
	} else if dest != nil {
		dest^ = v
	} else {
		tuckDrop(v) // a task nobody awaits: its result has no other owner
	}
}

// Continue at `next` once the task behind `s` is done: at once if it is.
tuckSlAwait :: proc(f: ^TuckFrameHdr, s: ^TuckSlot($T), next: TuckStageFn) -> TuckHop {
	f.stage = next
	when TUCK_ACTORS_POOL {
		if _, parked := intrinsics.atomic_compare_exchange_strong_explicit(&s.waiter, nil, f, .Acq_Rel, .Acquire); parked {
			return TuckHop{} // its end readies `f`
		}
		return TuckHop{next, f} // done already
	} else {
		if s.waiter == tuckSlDone() do return TuckHop{next, f}
		s.waiter = f
		return TuckHop{}
	}
}

// A fn that is not a frame (main) awaiting a stackless task: lend the thread
// to the scheduler — frames, coroutines (the helper stacks of statements that
// wait) and the reactor — until the slot is done, as awaitResult does.
tuckSlAwaitMain :: proc(s: ^TuckSlot($T)) -> T {
	when TUCK_LIB {
		if inLibrary() {
			for !tuckSlDoneYet(s) do tuckGiveWay()
			return s.value
		}
	}
	initLoop()
	for !tuckSlDoneYet(s) {
		when TUCK_ACTORS_POOL {
			// A pinned actor's handler: its worker runs the task between its
			// looks. On a worker, a task in flight elsewhere is no deadlock.
			if running() != nil { tuckYield(); continue }
		}
		if runNext() do continue
		when TUCK_ACTORS_POOL {
			if onPool() {
				if !tuckPoolHelp() do intrinsics.cpu_relax()
				continue
			}
			if gMainSpreads && mainLooksAgain() do continue
		}
		if len(gLoop.waiters) == 0 {
			if tuckSlDoneYet(s) do break   // it ended while the workers were looked at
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
