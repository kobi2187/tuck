package tuckrt

// The scheduler of a library with tasks or actors (issue #316): the twin of
// compiler/tuck_lib.nim, which explains it. A call runs on the thread that made
// it; what a call leaves behind runs on the library's own thread. The ready
// frames and coroutines are the whole library's, guarded by the gate
// (compiler/tuckrt_c/tuck_gate.c, built beside this file). A caller runs ready
// frames itself and never resumes a coroutine: a stack goes on where it
// started, so coroutines and the reactor are the library's thread's alone.
import "base:runtime"
import "core:os"
import "core:sys/linux"
import "core:time"

TUCK_LIB :: #config(TUCK_LIB, false)

when TUCK_LIB {

foreign import tuck_gate_o "tuck_gate.o"

@(default_calling_convention = "c")
foreign tuck_gate_o {
	tuck_gate_ours :: proc() -> i32 ---
	tuck_gate_touch :: proc() ---
	tuck_gate_crowded :: proc() -> i32 ---
	tuck_gate_take :: proc() ---
	tuck_gate_give :: proc(work: i32) ---
	tuck_gate_wait :: proc(ms: i64, work: i32) ---
	tuck_gate_sleep :: proc() ---
	tuck_gate_woke :: proc() ---
	tuck_gate_bell :: proc() -> i32 ---
	tuck_gate_changed :: proc() ---
	tuck_gate_serve :: proc() -> i32 ---
	tuck_gate_errand :: proc(run: proc "c" (env: rawptr), env: rawptr, meanwhile: proc "c" ()) ---
	tuck_gate_start :: proc(run: proc "c" (), deaf: i32) -> i32 ---
}

@(private) librarySide: Side // what the threads that share the gate share, under it
// Is this an actor's own thread? It has a scheduler of its own and stays outside
// the gate.
@(thread_local) onActor: bool

@(private) GATE_READY :: 1   // as `work`: something can run now
@(private) GATE_LOOKING :: 2 // ...a task waits for what Tuck code may have changed
@(private) NAP_MS :: 10      // between two looks, when nothing says to look

@(private) idleFirst, idleLast: ^Coroutine // waiting for a condition: to run again, later
@(private) progress: bool    // has anything moved since the idle ones last looked
@(private) hadProgress: bool // ...as it was before the coroutine now running
@(private) steps: u32

@(private)
workLeft :: proc() -> i32 {
	if hasPending() do return GATE_READY
	return GATE_LOOKING if idleFirst != nil else 0
}

// Tuck code follows: at the start of an export, and after the app's own code.
tuckLibEnter :: proc() { tuck_gate_take() }
// None does: at the end of an export, and before the app's own code.
tuckLibLeave :: proc() {
	aboutToSleep() // what was sent in here is on its way (--actors:batch)
	tuck_gate_give(workLeft())
}

// `run(env)` calls the app's own function. For an actor on a thread of its own it
// is made by the library's thread: the app's code is called from no other that
// the app did not start.
tuckCallApp :: proc(run: proc "c" (env: rawptr), env: rawptr) {
	aboutToSleep()
	tuck_gate_errand(run, env, proc "c" () {
		context = runtime.default_context()
		answerWhileWaiting()
	})
}

// Run one piece of ready work. A task that looks at its condition and finds it
// unchanged is no progress (tuckGiveWay puts `progress` back).
@(private)
step :: proc() -> bool {
	if tuckSlRunOne() {
		progress = true
		return true
	}
	hadProgress = progress
	progress = true
	if runNext() do return true
	progress = hadProgress
	return false
}

// One step, or a turn for the idle; false when there is neither.
@(private)
turn :: proc() -> bool {
	if tuck_gate_serve() != 0 {   // an actor's call into the app
		progress = true
		return true
	}
	if step() {
		steps += 1
		if len(gLoop.waiters) > 0 && steps & 63 == 0 do runOnce(0)
		return true
	}
	if idleFirst == nil do return false
	if len(gLoop.waiters) > 0 || !progress do runOnce(0 if progress else NAP_MS)
	progress = false
	for idleFirst != nil {
		c := idleFirst
		idleFirst = c.nextIdle
		ready(c)
	}
	idleLast = nil
	return true
}

// One step of waiting for something other Tuck code will do, for at most about
// `ms` (-1: until something moves). The caller then looks again.
tuckGiveWay :: proc(ms := -1) {
	if me := activeCoroutine; me != nil {
		progress = hadProgress
		me.nextIdle = nil
		if idleLast == nil { idleFirst = me } else { idleLast.nextIdle = me }
		idleLast = me
		parkSuspend()
	} else if tuck_gate_ours() == 0 {
		if !tuckSlRunOne() {
			aboutToSleep()
			tuck_gate_wait(i64(ms), workLeft())
		}
	} else if !turn() {
		runOnce(ms if ms > 0 && ms < NAP_MS else NAP_MS)
	}
}

// A caller waits for `fd` on its own thread, outside the gate: the library's
// thread runs the tasks meanwhile.
@(private)
waitOutside :: proc(fd: int, write: bool, timeoutMs: int) -> bool {
	start := time.tick_now()
	pfd := [1]linux.Poll_Fd{{fd = linux.Fd(fd), events = write ? {.OUT} : {.IN}}}
	tuckLibLeave()
	defer tuckLibEnter()
	for {
		spent := int(time.duration_milliseconds(time.tick_since(start)))
		n, err := linux.poll(pfd[:], i32(timeoutMs < 0 ? -1 : max(0, timeoutMs - spent)))
		if err != .EINTR do return n > 0 // a signal is no answer
	}
}

// The library's thread, entered with the gate taken.
@(private)
runForever :: proc "c" () {
	context = runtime.default_context()
	context.allocator = tuckTrackAllocator()
	context.assertion_failure_proc = tuckAssertionFailure
	initLoop()
	ev := linux.EPoll_Event{events = {.IN}, data = {fd = linux.Fd(tuck_gate_bell())}}
	linux.epoll_ctl(gLoop.epfd, .ADD, ev.data.fd, &ev)
	for {
		if !turn() {
			runOnce(-1)
		} else if tuck_gate_crowded() != 0 {
			tuckLibLeave()
			tuckLibEnter()
		}
	}
}

// Start the library's thread: the end of `tuck_<m>_init`.
tuckLibStart :: proc() {
	if tuck_gate_start(runForever, i32(gSignalsAwaited)) == 0 {
		tuckErrln("tuck: the library's own thread could not be started")
		os.exit(70)
	}
}

	// Does this thread share the library's scheduler? An actor on a thread of its
	// own waits as it does in a program.
	inLibrary :: proc() -> bool {
		when TUCK_ACTORS_SINGLE { return true } else { return !onActor }
	}
} else {
	inLibrary :: proc() -> bool { return false }
	// A program's calls are its own: nothing to guard.
	tuckGiveWay :: proc(ms := -1) {}
	@(private) waitOutside :: proc(fd: int, write: bool, timeoutMs: int) -> bool { return false }
}
