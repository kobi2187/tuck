// compiler/tuckrt/tuck_coro.odin
//
// The Odin backend's coroutine engine, mirroring compiler/tuck_coro.nim in
// the same four layers: minicoro bindings, coroutine wrapper, scheduler,
// eventloop/reactor. Both backends drive the SAME vendored C library
// (compiler/vendor/minicoro/minicoro.h), so performance characteristics
// should match — a large gap means a porting bug, not a language difference.
//
// This is materially SIMPLER than the Nim original, and deliberately so:
// Odin has no GC, so none of the `{.gcsafe.}` gymnastics or ARC
// accommodation carries over, and no stack-walker, so tuck_async.nim's
// mandatory `--stackTrace:off --lineTrace:off` has no analogue here.
//
// Linux/epoll only. The whole platform surface is six calls (epoll_create1,
// epoll_ctl, epoll_wait, timerfd_create, timerfd_settime, close) — the same
// set std/selectors gives the Nim side. kqueue/IOCP go behind this interface
// when a non-Linux target becomes real.
package tuckrt

import "core:c"
import "core:slice"
import "core:container/queue"
import "core:sys/linux"
import "core:thread"
import "core:time"
import "core:sync"
import "base:intrinsics"
import "base:runtime"

// ===========================================================================
// minicoro bindings  (mirrors tuck_coro.nim's libaco/minicoro layer)
// ===========================================================================

foreign import mco "minicoro.a"

McoCoro :: struct {} // opaque

McoDesc :: struct {
	func:           proc "c" (co: ^McoCoro),
	user_data:      rawptr,
	alloc_cb:       rawptr,
	dealloc_cb:     rawptr,
	allocator_data: rawptr,
	storage_size:   c.size_t,
	coro_size:      c.size_t,
	stack_size:     c.size_t,
}

MCO_SUCCESS :: 0
MCO_DEAD :: 0

@(default_calling_convention = "c")
foreign mco {
	mco_desc_init :: proc(func: proc "c" (co: ^McoCoro), stack_size: c.size_t) -> McoDesc ---
	mco_create :: proc(out_co: ^^McoCoro, desc: ^McoDesc) -> i32 ---
	mco_destroy :: proc(co: ^McoCoro) -> i32 ---
	mco_resume :: proc(co: ^McoCoro) -> i32 ---
	mco_yield :: proc(co: ^McoCoro) -> i32 ---
	mco_status :: proc(co: ^McoCoro) -> i32 ---
	mco_running :: proc() -> ^McoCoro ---
	mco_get_user_data :: proc(co: ^McoCoro) -> rawptr ---
}

// Per-coroutine stack. minicoro is built MCO_USE_VMEM_ALLOCATOR (raw mmap),
// so this is a VIRTUAL reservation: only touched pages fault in. A 1MB
// nominal stack costs the same physical RAM as 128KB for shallow Tuck
// bodies while removing the fixed-depth cap. Matches tuck_async.nim's
// TuckStackSize so both backends have the same recursion headroom.
TuckStackSize :: 1024 * 1024

// ===========================================================================
// Coroutine wrapper
// ===========================================================================

CoroutineState :: enum u8 {
	Ready, // created but never resumed
	Running,
	Suspended, // yielded, waiting to be resumed
	Finished,
}

Coroutine :: struct {
	handle:     ^McoCoro,
	entryPoint: proc(),
	state:      CoroutineState,
	ctx:        runtime.Context,
	nextIdle:   ^Coroutine, // a library's: the next one waiting for a condition
	owner:      rawptr,     // --actors:pool: the pinned actor whose handlers run
	                        // here, so code inside them knows whom it serves
	holder:     u32,        // who runs in it (tuck_resources.odin): its maker's
	                        // until its task enters a holder of its own
}

// PER THREAD, not per program. Each actor runs on its own OS thread with its
// own scheduler and reactor (spec 9.1), so the "currently running coroutine"
// is a property of the THREAD. Nim's twin has been a {.threadvar.} all along;
// these were plain globals, and sharing them across actor threads would have
// each one resuming another's coroutine.
@(private)
@(thread_local)
activeCoroutine: ^Coroutine // running coroutine, or nil in main context

running :: proc() -> ^Coroutine {
	return activeCoroutine
}

inCoroutine :: proc() -> bool {
	return activeCoroutine != nil
}

isFinished :: proc(c: ^Coroutine) -> bool {
	return c == nil || c.state == .Finished
}

// C -> Odin bridge. `proc "c"` has no Odin context of its own, so it
// restores the one captured when the coroutine was created.
@(private)
trampoline :: proc "c" (mc: ^McoCoro) {
	co := cast(^Coroutine)mco_get_user_data(mc)
	context = co.ctx
	// A library's may be made by a caller, whose own temporary memory goes with
	// its thread; it runs on the library's (tuck_lib.odin).
	when TUCK_LIB { context.temp_allocator = runtime.default_context().temp_allocator }
	if co.entryPoint != nil {
		co.entryPoint()
	}
	co.state = .Finished
}

newCoroutine :: proc(fn: proc(), stackSize: int = TuckStackSize) -> ^Coroutine {
	co := new(Coroutine)
	co.entryPoint = fn
	co.state = .Ready
	co.ctx = context
	co.holder = tuckHolderCur
	// mco_desc_init fills coro_size/alignment/allocator internals that
	// mco_create validates; a hand-zeroed desc fails with INVALID_ARGUMENTS.
	desc := mco_desc_init(trampoline, c.size_t(stackSize))
	desc.user_data = rawptr(co)
	if mco_create(&co.handle, &desc) != MCO_SUCCESS {
		panic("tuck: failed to create coroutine")
	}
	return co
}

resume :: proc(c: ^Coroutine) {
	if c == nil || c.state == .Finished do return
	prev := activeCoroutine
	activeCoroutine = c
	c.state = .Running
	holder := tuckHolderCur
	tuckHolderCur = c.holder
	mco_resume(c.handle)
	c.holder = tuckHolderCur
	tuckHolderCur = holder
	activeCoroutine = prev
	if mco_status(c.handle) == MCO_DEAD {
		c.state = .Finished
	} else if c.state == .Running {
		c.state = .Suspended
	}
}

@(private)
parkSuspend :: proc() {
	c := activeCoroutine
	if c == nil {
		panic("tuck: cannot yield outside a coroutine")
	}
	c.state = .Suspended
	mco_yield(mco_running())
	c.state = .Running
}

// Cooperative yield: re-schedule THIS coroutine, then suspend. Every plain-
// yield call site (actor drains, tuckYield, waitUntil, awaitResult) goes
// through this, so a resume always re-queues at exactly the yield point that
// asked for it — never a second-guess made by runNext after the fact by
// checking whether this suspension happened to be an I/O park. An I/O park
// (parkCurrent, tuckAwaitReadOrTimeout) must NOT self-requeue — the reactor
// re-queues those once the fd/timer actually fires — so those call
// parkSuspend directly instead of this.
coroYield :: proc() {
	c := activeCoroutine
	if c == nil {
		panic("tuck: cannot yield outside a coroutine")
	}
	ready(c)
	parkSuspend()
}

destroyCoroutine :: proc(c: ^Coroutine) {
	if c == nil || c.handle == nil do return
	mco_destroy(c.handle)
	c.handle = nil
	free(c)
}

// ===========================================================================
// Scheduler  (round-robin, mirrors arsenal/scheduler.nim)
// ===========================================================================

@(private)
Scheduler :: struct {
	readyQueue:  queue.Queue(^Coroutine),
	currentCoro: ^Coroutine,
	inited:      bool,
}

// What a program has once a thread (see activeCoroutine above). In a library all
// the threads that share the gate share one, and each actor's has its own
// (tuck_lib.odin).
@(private)
Side :: struct {
	scheduler:      Scheduler,
	slHead, slTail: ^TuckFrameHdr,   // the frames ready to run (tuck_sl.odin)
	calls:          int,             // since the scheduler ran this one
	idleWorkers:    [dynamic]^TuckSlWorker,
	flushHooks:     [dynamic]FlushHook,
}
@(private, thread_local) ownSide: Side

@(private)
side :: #force_inline proc "contextless" () -> ^Side {
	when TUCK_LIB && !TUCK_ACTORS_SINGLE {
		return &ownSide if onActor else &librarySide
	} else when TUCK_LIB {
		return &librarySide
	} else {
		return &ownSide
	}
}

@(private)
initScheduler :: proc() {
	context.allocator = tuckRuntimeAllocator()   // lives as long as the program
	if !side().scheduler.inited {
		queue.init(&side().scheduler.readyQueue)
		side().scheduler.inited = true
	}
}

// `ready` is PRIVATE: it is a plausible Tuck function name — 27-actor-select
// declares `fn ready` — and nothing outside this package needs it. The
// runtime lives in its own package so a clash is not an error either way,
// but keeping the surface small stops emitted code binding the wrong one.
@(private)
ready :: proc(coro: ^Coroutine) {
	if coro == nil || isFinished(coro) do return
	initScheduler()
	queue.push_back(&side().scheduler.readyQueue, coro)
}

schedule :: proc(coro: ^Coroutine) {
	ready(coro)
}

@(private)
spawn :: proc(fn: proc()) -> ^Coroutine {
	c := newCoroutine(fn)
	ready(c)
	return c
}

hasPending :: proc() -> bool {
	initScheduler()
	// Stackless frames (#216) are ready work too (tuck_coro.nim's runNext).
	return queue.len(side().scheduler.readyQueue) > 0 || tuckSlHasReady()
}

currentCoroutine :: proc() -> ^Coroutine {
	return side().scheduler.currentCoro
}

@(private) LOOK_EVERY :: 64
@(private, thread_local) sinceLook: int   // since this thread looked at its reactor
@(private, thread_local) framed: bool // the last step was a frame's

// Counts a statement that may wait. True: the one running has had its turn.
@(private)
takesTurn :: proc() -> bool {
	if !tuckTurnOver() do return false
	sinceLook = LOOK_EVERY // a long one: see what came meanwhile
	return true
}

// Ahead of a statement that may wait, in code on a stack of its own (turns.nim).
tuckTurn :: proc() {
	if activeCoroutine != nil && takesTurn() do tuckYield()
}

@(private)
lookAround :: proc() {
	sinceLook = 0
	if gLoop.inited && len(gLoop.waiters) > 0 do runOnce(0)
}

// Frames and coroutines go by turns, and the reactor is looked at now and then:
// work that is always ready kept the rest from ever running (#360).
runNext :: proc() -> bool {
	initScheduler()
	sinceLook += 1
	if sinceLook >= LOOK_EVERY do lookAround()
	// Stackless frames (#216) are ready work too: every loop that waits by
	// stepping the scheduler must run them (tuck_coro.nim's runNext).
	framed = !(framed && queue.len(side().scheduler.readyQueue) > 0) && tuckSlRunOne()
	if framed do return true
	if queue.len(side().scheduler.readyQueue) == 0 do return false

	coro := queue.pop_front(&side().scheduler.readyQueue)
	if isFinished(coro) {
		// Defensive: `ready` already refuses to queue a finished coroutine,
		// so this should not happen in practice. Destroy rather than leak
		// if it ever does.
		destroyCoroutine(coro)
		return queue.len(side().scheduler.readyQueue) > 0
	}

	side().scheduler.currentCoro = coro
	when TUCK_LIB { if inLibrary() do tuck_gate_touch() }
	side().calls = 0
	resume(coro)
	side().scheduler.currentCoro = nil

	// No re-queue decision made here: every suspend point already made it.
	// coroYield() re-schedules itself before suspending; parkCurrent and
	// tuckAwaitReadOrTimeout deliberately do not — the reactor re-queues
	// those once their fd/timer fires. A coroutine that finished is reaped
	// here, the one place that sees every coroutine exactly once per run.
	if isFinished(coro) {
		destroyCoroutine(coro)
	}
	return true
}

runAll :: proc() {
	for runNext() {}
}

// ===========================================================================
// Event loop / reactor  (epoll + timerfd; mirrors arsenal/io/eventloop.nim)
// ===========================================================================

@(private)
IoWaiter :: struct {
	coro:    ^Coroutine,
	isTimer: bool,
}

@(private)
EventLoop :: struct {
	epfd:    linux.Fd,
	waiters: map[linux.Fd]IoWaiter,
	stopped: bool,
	inited:  bool,
}

@(private)
@(thread_local)
gLoop: EventLoop             // per thread — see activeCoroutine above

@(private)
initLoop :: proc() {
	if gLoop.inited do return
	fd, err := linux.epoll_create1({})
	if err != nil {
		panic("tuck: epoll_create1 failed")
	}
	gLoop.epfd = fd
	// The table lives as long as the program; it keeps this allocator as it grows.
	gLoop.waiters = make(map[linux.Fd]IoWaiter, allocator = tuckRuntimeAllocator())
	gLoop.inited = true
}

@(private)
parkCurrent :: proc(fd: linux.Fd, isTimer: bool) {
	c := activeCoroutine
	if c == nil {
		panic("tuck: cannot await outside a coroutine")
	}
	gLoop.waiters[fd] = IoWaiter{coro = c, isTimer = isTimer}
	parkSuspend()
}

@(private)
armTimer :: proc(ms: int) -> (linux.Fd, bool) {
	tfd, terr := linux.timerfd_create(.MONOTONIC, {})
	if terr != nil do return 0, false
	spec := linux.ITimer_Spec {
		value = {
			time_sec = uint(ms / 1000),
			time_nsec = uint((ms % 1000) * 1_000_000),
		},
	}
	if linux.timerfd_settime(tfd, {}, &spec, nil) != nil {
		linux.close(tfd)
		return 0, false
	}
	ev := linux.EPoll_Event {
		events = {.IN},
		data = {fd = tfd},
	}
	if linux.epoll_ctl(gLoop.epfd, .ADD, tfd, &ev) != nil {
		linux.close(tfd)
		return 0, false
	}
	return tfd, true
}

@(private)
watchFd :: proc(fd: linux.Fd, write: bool) -> bool {
	ev := linux.EPoll_Event {
		data = {fd = fd},
	}
	ev.events = write ? {.OUT} : {.IN}
	return linux.epoll_ctl(gLoop.epfd, .ADD, fd, &ev) == nil
}

@(private)
unwatch :: proc(fd: linux.Fd, isTimer: bool) {
	linux.epoll_ctl(gLoop.epfd, .DEL, fd, nil)
	delete_key(&gLoop.waiters, fd)
	if isTimer do linux.close(fd)
}

// A WAIT ON A DESCRIPTOR, marked on the waiting stack. A close by this thread marks
// each wait on that number and wakes it: the kernel tells epoll nothing of a close.
// What was woken asks its own mark and leaves the number alone, which may be
// another connection's by then.
@(private)
FdWait :: struct {
	fd:         int,
	closed:     bool,
	prev, next: ^FdWait,
}

@(private, thread_local)
fdWaits: [64]^FdWait         // by the number's low bits

@(private)
beginWait :: proc(w: ^FdWait, fd: int) {
	w.fd = fd
	head := &fdWaits[fd & 63]
	w.next = head^
	if w.next != nil do w.next.prev = w
	head^ = w
}

@(private)
endWait :: proc(w: ^FdWait) {
	if w.next != nil do w.next.prev = w.prev
	if w.prev != nil do w.prev.next = w.next
	else do fdWaits[w.fd & 63] = w.next
}

// Closes `fd`, and wakes who waits on it in this thread.
tuckCloseFd :: proc(fd: int) {
	waited := false
	for w := fdWaits[fd & 63]; w != nil; w = w.next {
		if w.fd == fd {
			w.closed = true
			waited = true
		}
	}
	if waited && gLoop.inited {
		parked, found := gLoop.waiters[linux.Fd(fd)]
		unwatch(linux.Fd(fd), false)
		if found do ready(parked.coro)
	}
	linux.close(linux.Fd(fd))
}

// An [io] call may be made from any fn that declares the effect, not only a
// task (ruled 2026-10-22). Main is not a coroutine and cannot park, so it
// LENDS its thread to the scheduler — ready tasks, the reactor, timers —
// until its own `fd` is ready (true) or `timeoutMs` passes (false; negative:
// never), the way awaitResult waits for a task. Written out the same in
// tuck_async.nim, which explains it.
@(private)
tuckLendUntil :: proc(fd: int, write: bool, timeoutMs: int, w: ^FdWait = nil) -> bool {
	when TUCK_LIB {
		if inLibrary() {
			if tuckSlDriving > 0 do tuckSlCannotPark()
			return waitOutside(fd, write, timeoutMs)
		}
	}
	initLoop()
	start := time.tick_now()
	pfd := [1]linux.Poll_Fd{{fd = linux.Fd(fd), events = write ? {.OUT} : {.IN}}}
	for {
		if w != nil && w.closed do return true
		pfd[0].revents = {}
		if n, _ := linux.poll(pfd[:], 0); n > 0 do return true
		spent := int(time.duration_milliseconds(time.tick_since(start)))
		if timeoutMs >= 0 && spent >= timeoutMs do return false
		// A stackless frame cannot lend the thread (tuck_async.nim says why).
		if tuckSlDriving > 0 do tuckSlCannotPark()
		if runNext() do continue
		if len(gLoop.waiters) == 0 {
			// Nothing else can make progress: just wait on the fd itself.
			pfd[0].revents = {}
			aboutToSleep()
			left := timeoutMs < 0 ? -1 : timeoutMs - spent
			n, _ := linux.poll(pfd[:], i32(left))
			return n > 0
		}
		runOnce(1)
	}
}

// Would a read of `fd` find something, or its end, without waiting?
tuckReadyNow :: proc(fd: int) -> bool {
	pfd := [1]linux.Poll_Fd{{fd = linux.Fd(fd), events = {.IN}}}
	n, _ := linux.poll(pfd[:], 0)
	return n > 0
}

// Suspend until `fd` is readable. False: it was closed meanwhile.
tuckAwaitRead :: proc(fd: int) -> bool {
	return awaitFd(fd, false)
}

tuckAwaitWrite :: proc(fd: int) -> bool {
	return awaitFd(fd, true)
}

@(private)
awaitFd :: proc(fd: int, write: bool) -> bool {
	initLoop()
	w: FdWait
	beginWait(&w, fd)
	defer endWait(&w)
	if activeCoroutine == nil {
		tuckLendUntil(fd, write, -1, &w)
	} else if watchFd(linux.Fd(fd), write) {
		parkCurrent(linux.Fd(fd), false)
		if !w.closed do unwatch(linux.Fd(fd), false)
	}
	return !w.closed
}

// Cooperative sleep: suspend this coroutine for `ms`, driven by the reactor.
// None at all is no wait.
tuckSleep :: proc(ms: int) {
	if ms <= 0 do return
	initLoop()
	if activeCoroutine == nil {
		tuckLendUntil(-1, false, ms)
		return
	}
	tfd, okArm := armTimer(ms)
	if !okArm do return
	parkCurrent(tfd, true)
	unwatch(tfd, true)
}

// Suspend until `fd` is readable OR timeoutMs elapses.
// Returns true if readable, false if it timed out — the operation-timeout
// primitive (spec §9.3). Whichever side loses the race is torn down here;
// leaving it registered would later wake a coroutine that has moved on.
tuckAwaitReadOrTimeout :: proc(fd: int, timeoutMs: int) -> bool {
	readable, _ := awaitReadWithin(fd, timeoutMs)
	return readable
}

// The same, and whether `fd` was closed meanwhile, which ends the wait too.
@(private)
awaitReadWithin :: proc(fd: int, timeoutMs: int) -> (readable, closed: bool) {
	if tuckReadyNow(fd) do return true, false
	initLoop()
	w: FdWait
	beginWait(&w, fd)
	defer endWait(&w)
	if activeCoroutine == nil {
		readable = tuckLendUntil(fd, false, timeoutMs, &w)
		return readable, w.closed
	}
	rfd := linux.Fd(fd)
	if !watchFd(rfd, false) do return false, false
	tfd, okArm := armTimer(timeoutMs)
	if !okArm {
		unwatch(rfd, false)
		return false, false
	}

	c := activeCoroutine
	if c == nil {
		panic("tuck: cannot await outside a coroutine")
	}
	gLoop.waiters[rfd] = IoWaiter{coro = c, isTimer = false}
	gLoop.waiters[tfd] = IoWaiter{coro = c, isTimer = true}
	parkSuspend()

	// Exactly one side fired and was removed by runOnce; whichever is still
	// registered lost the race.
	readable = w.closed || !(rfd in gLoop.waiters)
	if !w.closed do unwatch(rfd, false)
	unwatch(tfd, true)
	return readable, w.closed
}

// A thread that sleeps holds no staged message: what it waits for may depend on
// one of them, sent by a task it ran since it last looked (A354).
@(private)
aboutToSleep :: proc() {
	when TUCK_ACTORS_BATCH { tuckFlushStaged() }
}

// Process one batch of events. Returns true if anything was resumed.
runOnce :: proc(timeoutMs: int = 100) -> bool {
	initLoop()
	if timeoutMs != 0 do aboutToSleep()
	events: [64]linux.EPoll_Event
	// A library's thread: the callers have the gate while it sleeps.
	when TUCK_LIB { if timeoutMs != 0 && inLibrary() do tuck_gate_sleep() }
	n, err := linux.epoll_wait(gLoop.epfd, &events[0], 64, i32(timeoutMs))
	when TUCK_LIB { if timeoutMs != 0 && inLibrary() do tuck_gate_woke() }
	if err != nil || n <= 0 do return false

	// A read racing a timeout can land BOTH sides in one batch, so a
	// coroutine already resumed in this pass must not be queued twice.
	resumed: [64]^Coroutine
	for i in 0 ..< int(n) {
		fd := linux.Fd(events[i].data.fd)
		w, found := gLoop.waiters[fd]
		if !found do continue
		delete_key(&gLoop.waiters, fd)
		if !slice.contains(resumed[:i], w.coro) do ready(w.coro)
		resumed[i] = w.coro
	}
	return true
}

// Run until no coroutine is ready and nothing is waiting on the reactor.
tuckRun :: proc() {
	initLoop()
	for {
		runHere()
		// Main's tasks on the workers: theirs to finish, main's to wait for.
		when TUCK_ACTORS_POOL { if gMainSpreads && mainLooksAgain() do continue }
		return
	}
}

@(private)
runHere :: proc() {
	gLoop.stopped = false
	for !gLoop.stopped {
		for hasPending() {
			if !runNext() do break
		}
		// Checked AFTER the drain so a coroutine that called stop() in this
		// pass is honoured immediately, rather than after another 100ms parked
		// in epoll_wait. Mirrors the Nim run().
		if gLoop.stopped do break
		if len(gLoop.waiters) == 0 && !hasPending() do break
		runOnce(100)
	}
}

// Main waits while its tasks run on the workers (tuckSpreadMain): true while
// one may still finish, running, queued or waiting on a worker's reactor. It
// spins a while, then sleeps a millisecond in its own reactor at a time, where
// its own waits are served meanwhile. The queues FIRST: a worker woken for a
// frame counts itself busy only once it is up, and one that took a frame
// already does.
@(private) mainSpins: int
mainLooksAgain :: proc() -> bool {
	if !poolAnyFrame() && tuckPoolIdle(gStopped) do return false
	mainSpins += 1
	if mainSpins < 256 {
		intrinsics.cpu_relax()
	} else {
		mainSpins = 0
		runOnce(1)
	}
	return true
}

@(private)
gStopped: bool // `stop()` was called: tasks that still wait do not hold up the exit

tuckStop :: proc() {
	gStopped = true
	gLoop.stopped = true
}

// ===========================================================================
// Tuck-facing API  (the 10 entry points codegen targets — tuck_async.nim)
// ===========================================================================

tuckAsyncInit :: proc() {
	initScheduler()
	initLoop()
}

// ---------------------------------------------------------------------------
// The offload seam — mirrors tuck_async.nim's tuckSubmitBlocking.
//
// A blocking operation cannot be made to yield: a regular file is always
// "ready" to epoll, so the reactor is structurally incapable of awaiting one.
// The work runs on a worker thread and signals completion by writing one byte
// to a pipe the reactor already watches, which resumes the parked coroutine.
//
// MEASURED (thoughts/async-endgame-measurements.md): one worker serializes, so
// N concurrent blocking calls cost N*work. A pool of K caps at exactly K and
// then goes linear again — it buys a constant, not asynchrony. Anything with
// real fd readiness (sockets, pipes, tty, timers) belongs on the reactor
// instead and should never reach this. Files, path metadata and DNS are the
// worker's permanent job.
//
// The contract is the same as the Nim side, and simpler to honour here because
// Odin has no GC: the worker touches only the request's own pointers, one
// syscall, and the completion write. It never schedules and never allocates.

BlockingFn :: proc(arg: rawptr)

@(private)
BlockingReq :: struct {
	fn:     BlockingFn,
	arg:    rawptr,
	doneFd: linux.Fd,
}

@(private)
gBlockingStarted: bool

@(private)
gReqPipe: [2]linux.Fd

@(private)
blockingWorker :: proc(t: ^thread.Thread) {
	when ODIN_PLATFORM_SUBTARGET == .Android { context.assertion_failure_proc = tuckAssertionFailure }
	for {
		req: BlockingReq
		n, rerr := linux.read(gReqPipe[0], ([^]u8)(&req)[:size_of(BlockingReq)])
		if rerr != nil || n != size_of(BlockingReq) do break
		req.fn(req.arg)
		b: [1]u8 = {1}
		_, _ = linux.write(req.doneFd, b[:])
		linux.close(req.doneFd)
	}
}

@(private) gSignalsAwaited: bool

// The program takes signals as values (`sys::watchSignal`): emitted at the top
// of its entry, before any thread is started.
tuckAwaitSignals :: proc() { gSignalsAwaited = true }

// A thread for `body`. The kernel gives a signal to any thread that does not
// block it, and there it would end the process: so in such a program the thread
// blocks them (A352), all but those a fault raises. It inherits the mask from
// `create`, which starts it waiting.
@(private)
createDeaf :: proc(body: thread.Thread_Proc) -> ^thread.Thread {
	if !gSignalsAwaited do return thread.create(body)
	FAULTS :: u64(1 << 3 | 1 << 4 | 1 << 5 | 1 << 6 | 1 << 7 | 1 << 10)   // ILL TRAP ABRT BUS FPE SEGV
	all: u64 = 0x7fffffff &~ FAULTS
	had: u64
	linux.syscall(linux.SYS_rt_sigprocmask, 0, &all, &had, 8)             // SIG_BLOCK
	t := thread.create(body)
	linux.syscall(linux.SYS_rt_sigprocmask, 2, &had, rawptr(nil), 8)      // SIG_SETMASK
	return t
}

@(private)
ensureBlockingThread :: proc() {
	// Started on first use: a program that never blocks never pays for a
	// thread. One worker, process lifetime, never joined — it parks in read()
	// on the request pipe when idle.
	if gBlockingStarted do return
	fds: [2]linux.Fd
	if linux.pipe2(&fds, {}) != nil do return
	gReqPipe = fds
	t := createDeaf(blockingWorker)
	if t == nil do return
	thread.start(t)
	gBlockingStarted = true
}

// Run `fn(arg)` off the scheduler thread and SUSPEND this coroutine until it
// finishes. The scheduler, the reactor, every actor and every timer keep
// running meanwhile.
//
// Called outside a coroutine this runs inline: there is nothing to yield to,
// and parking would deadlock.
tuckSubmitBlocking :: proc(fn: BlockingFn, arg: rawptr) {
	if activeCoroutine == nil {
		when TUCK_LIB { if inLibrary() do tuckLibLeave() }   // the caller's own thread blocks
		fn(arg)
		when TUCK_LIB { if inLibrary() do tuckLibEnter() }
		return
	}
	initLoop()
	ensureBlockingThread()
	if !gBlockingStarted {
		fn(arg)   // no worker: better inline than not at all
		return
	}
	done: [2]linux.Fd
	if linux.pipe2(&done, {}) != nil {
		fn(arg)
		return
	}
	req := BlockingReq{fn = fn, arg = arg, doneFd = done[1]}
	buf := ([^]u8)(&req)[:size_of(BlockingReq)]
	_, _ = linux.write(gReqPipe[1], buf)
	tuckAwaitRead(int(done[0]))   // the reactor resumes us when the byte lands
	b: [1]u8
	_, _ = linux.read(done[0], b[:])
	linux.close(done[0])
}

tuckSpawn :: proc(fn: proc()) {
	schedule(newCoroutine(fn, TuckStackSize))
}

tuckYield :: proc() {
	coroYield()
}

// ONE OS THREAD PER ACTOR (ruled 2026-09-18) — the Nim twin carries the full
// reasoning. An actor is a daemon, and a daemon that only runs when main
// happens to yield is not one: under the previous design a program with no
// `waitUntil` never delivered a message at all (#8).
//
// The drain now returns a bool ("did I work") and the RUNTIME owns the loop,
// matching Nim and D. Odin was the one backend where the emitted drain owned
// its own `for` and decided when to park, which is what made #28 possible.
DrainProc :: proc() -> bool

@(private)
Waiter :: struct {
	pred:      proc() -> bool,
	doneFd:    linux.Fd,     // one byte written when the predicate holds
}

@(private)
// `--actors:single` (tuck_async.nim's TuckActorsSingle explains the trade):
// every actor runs on main's thread — a coroutine, or a FRAME when its
// handlers wait only on mailboxes (#216) — so a send is a push and a wake is
// a queue append, with no thread, condvar or futex anywhere.
TUCK_ACTORS_SINGLE :: #config(TUCK_ACTORS_SINGLE, false)

ActorSlot :: struct {
	frame:   TuckFrameHdr, // FIRST, so a frame actor's slot IS its frame
	holder:  u32,          // the actor as a holder of resources, once it has one
	co:      ^Coroutine,   // single mode: the actor's coroutine (nil: a frame)
	queued:  bool,         // single mode: already queued, so a send does not queue it twice
	pooled:  bool,         // --actors:pool: it runs in turns on the workers, and
	node:    PoolNode,     // `node` is all of its scheduling state
	drain:   DrainProc,
	lock:    sync.Mutex,
	cond:    sync.Cond,
	pending: bool,
	working: bool,
	parked:  bool,   // asleep on `cond`. Read WITHOUT the lock: it is the
	                 // whole fast path of a send, so it must be per-actor
	                 // rather than a global anything.
	waiters: [dynamic]^Waiter, // predicates handed over; guarded by `lock`
	testing: [dynamic]^Waiter, // those taken up; the actor's thread only
	// A predicate may read SEVERAL actors (#221). It runs on the one it was
	// handed to, so the others tell that one when they change.
	name:     string,               // when some predicate reads this actor
	watchers: [dynamic]^ActorSlot,  // who to wake after each message, one
	                                // entry per wait; guarded by gSlotsLock
	watchNew: bool,                 // one came since the last pass; gSlotsLock
	// What its handlers started runs here too (#339), and while such a task
	// waits, so must the actor: for the reactor, where `bell` wakes it.
	napping:  bool,        // asleep in the reactor, not on `cond`; `lock`
	hasTasks: bool,        // some task waits, as of the last park; `lock`
	bell:     [2]linux.Fd, // a pipe, made for the first nap
	// The liveness channel (`Actor.pingUs` / `Actor.alive`). NOT a message: a
	// probe is a word in the slot, so it passes whatever waits in the mailbox
	// and runs no handler.
	probe:    int,   // last probe id handed out. ATOMIC: clients fetch-add it
	answered: int,   // the actor's own copy of the last id it answered, so the
	                 // per-message check is one load and one compare
	ackId:    int,   // ATOMIC: `answered`, published for the clients
	ackAt:    i64,   // ATOMIC: the ACTOR's clock (ns) at that answer; read only
	                 // to answer, never on the message path
	asks:     ^ActorAsk, // ATOMIC: the reads waiting for an answer (tuckAsk),
	                     // newest first. Clients push, the actor takes all.
}

// One read of an actor's field from outside it, on the reader's stack until
// `done`.
@(private)
ActorAsk :: struct {
	next: ^ActorAsk,
	run:  proc(ask: rawptr), // make the copy
	done: bool,              // ATOMIC: the last thing the actor writes here
}

// How far an idle actor re-checks its mailbox before parking. Adaptive,
// because a fixed budget is two bets on two workloads and cannot win both:
// spinning always pays for a saturated actor and never for an idle one.
// Measured on the Nim runtime, 8 light actors: a fixed 2000-iteration spin
// burned 1.38 cores against 0.37 for parking at once.
@(private)
ActorSpinMax :: 4096
@(private)
ActorSpinMin :: 16

@(private)
gActorSlots: [dynamic]^ActorSlot   // SHARED: tuckDrainActors has to reach
@(private)                         // every actor at exit
gSlotsLock: sync.Mutex

@(private)
@(thread_local)
gMySlot: ^ActorSlot                // the slot THIS thread serves
@(private, thread_local)
gHandling: bool // inside one of its handlers? A task it started may wait for
                // room in its mailbox; the handler, which would make the room,
                // may not

// The actor the running code serves. Under pool, a pinned actor's handlers run
// in a coroutine of its own, which its worker resumes between other actors'
// turns: the coroutine names its actor.
@(private)
servedSlot :: #force_inline proc() -> ^ActorSlot {
	when TUCK_ACTORS_POOL {
		if co := activeCoroutine; co != nil && co.owner != nil do return (^ActorSlot)(co.owner)
	}
	return gMySlot
}

@(private)
checkWaiters :: proc(slot: ^ActorSlot) {
	// Evaluate every registered predicate and wake whoever is satisfied.
	// ALWAYS on the actor's own thread, where the state is settled.
	// The length check first is the "free when unused" property.
	if len(slot.waiters) > 0 {
		sync.lock(&slot.lock)
		for w in slot.waiters do append(&slot.testing, w)
		delete(slot.waiters)
		slot.waiters = nil
		sync.unlock(&slot.lock)
	}
	if len(slot.testing) == 0 do return
	// The predicates run with no lock held: one may read another actor's
	// text and wait for it (tuckAsk), and that actor may be taking this lock
	// to say that it changed (wakeWatchers).
	woken: [dynamic]^Waiter
	defer delete(woken)
	kept := 0
	for i in 0 ..< len(slot.testing) {
		w := slot.testing[i]
		if w.pred() {
			append(&woken, w)
		} else {
			slot.testing[kept] = w
			kept += 1
		}
	}
	if len(woken) == 0 do return
	resize(&slot.testing, kept)
	if kept == 0 {
		delete(slot.testing) // nobody left waiting
		slot.testing = nil
	}
	// Outside the lock: the waiter wakes at once and must not contend for a
	// lock it is about to stop caring about.
	for w in woken {
		b: byte = 1
		linux.write(w.doneFd, ([^]byte)(&b)[:1])
		linux.close(w.doneFd)
		// Nothing holds it now: the waiter reads only its own end of the
		// pipe, and it left `slot.waiters` above. Kept, it was one leak per
		// `waitUntil`.
		free(w)
	}
	tellLibrary()
}

// What this actor just did, a thread inside the library may be waiting for.
@(private)
tellLibrary :: proc() {
	when TUCK_LIB && !TUCK_ACTORS_SINGLE { tuck_gate_changed() }
}
@(private) gRoomWanted: bool // ATOMIC: one there waits for room in some mailbox
@(private)
tellOfRoom :: proc() {
	when TUCK_LIB && !TUCK_ACTORS_SINGLE {
		if intrinsics.atomic_load_explicit(&gRoomWanted, .Relaxed) &&
		   intrinsics.atomic_exchange(&gRoomWanted, false) {
			tellLibrary()
		}
	}
}

@(private)
wakeHeld :: proc(slot: ^ActorSlot) {
	// Wake an actor whose lock the caller holds, from whichever sleep it is in.
	slot.pending = true
	if slot.napping {
		slot.napping = false // one ring a nap
		b: byte = 1
		linux.write(slot.bell[1], ([^]byte)(&b)[:1])
	} else {
		sync.cond_signal(&slot.cond)
	}
}

@(private)
wakeActor :: proc(slot: ^ActorSlot) {
	// A pooled actor is queued for a turn instead.
	when TUCK_ACTORS_POOL {
		if slot.pooled {
			tuckPoolPoke(&slot.node)
			return
		}
	}
	sync.lock(&slot.lock)
	wakeHeld(slot)
	sync.unlock(&slot.lock)
}

@(private)
wakeWatchers :: proc(slot: ^ActorSlot) {
	// This actor's state changed, and a predicate handed to another actor
	// reads it: have that actor test the predicate again. The lock taken here
	// is what makes the change visible to it, so whichever actor changes last,
	// a test that sees every change follows. Nobody watching: one compare.
	if len(slot.watchers) == 0 do return
	sync.lock(&gSlotsLock)
	slot.watchNew = false
	for home in slot.watchers do wakeActor(home)
	sync.unlock(&gSlotsLock)
}

@(private)
isWatched :: proc(slot: ^ActorSlot, names: []string) -> bool {
	// Does a predicate reading the actors `names` read this one? `*` is a
	// predicate the compiler could not see into: it may read any.
	for n in names do if n == "*" || n == slot.name do return true
	return false
}

@(private)
watchOthers :: proc(home: ^ActorSlot, names: []string) {
	// Register `home` with every other actor its new predicate reads. Each
	// then makes one pass, so a change made meanwhile counts.
	if len(names) == 0 do return
	context.allocator = tuckRuntimeAllocator()
	sync.lock(&gSlotsLock)
	for s in gActorSlots {
		if s == home || !isWatched(s, names) do continue
		append(&s.watchers, home)
		s.watchNew = true
		wakeActor(s)
	}
	sync.unlock(&gSlotsLock)
}

@(private)
unwatchOthers :: proc(home: ^ActorSlot, names: []string) {
	// The wait is over: take back the entries watchOthers made, one each.
	if len(names) == 0 do return
	sync.lock(&gSlotsLock)
	for s in gActorSlots {
		if s == home || !isWatched(s, names) do continue
		for w, i in s.watchers {
			if w != home do continue
			unordered_remove(&s.watchers, i)
			break
		}
	}
	sync.unlock(&gSlotsLock)
}

@(private)
nowNs :: proc() -> i64 {
	return time.tick_now()._nsec
}

@(private)
answerProbe :: proc(slot: ^ActorSlot) {
	// Reply to a pending ping on the actor's own thread, at a message
	// boundary. Nobody pinging costs one relaxed load and one compare; the
	// clock is read only to answer.
	p := intrinsics.atomic_load_explicit(&slot.probe, .Relaxed)
	if p == slot.answered do return
	slot.answered = p
	intrinsics.atomic_store_explicit(&slot.ackAt, nowNs(), .Relaxed)
	intrinsics.atomic_store_explicit(&slot.ackId, p, .Release)
	tellLibrary()
}

// Make the copies other threads wait for (tuckAsk), on the actor's own thread,
// where no handler can be half-way through a change. Nobody asking costs one
// relaxed load.
@(private)
answerAsks :: proc(slot: ^ActorSlot) {
	if intrinsics.atomic_load_explicit(&slot.asks, .Relaxed) == nil do return
	ask := intrinsics.atomic_exchange_explicit(&slot.asks, nil, .Acquire)
	for ask != nil {
		next := ask.next // the reader may be gone once `done` is set
		ask.run(ask)
		intrinsics.atomic_store_explicit(&ask.done, true, .Release)
		ask = next
	}
	tellLibrary()
}

// The actors whose turns run on this worker, outermost first: one that waits
// may have run others' turns meanwhile (tuckPoolHelp).
@(private, thread_local)
gTurnSlots: [POOL_NEST_MAX + 1]^ActorSlot

// An actor that waits for another one still answers reads of its own fields,
// so two actors that read each other both finish. On a worker, so does every
// actor whose turn it is in the middle of.
@(private)
answerWhileWaiting :: proc() {
	when TUCK_ACTORS_POOL {
		for i in 0 ..< tuckPoolDepth() do answerAsks(gTurnSlots[i])
	}
	when !TUCK_ACTORS_SINGLE {
		if mine := servedSlot(); mine != nil do answerAsks(mine)
	}
}

// A wait on a worker: run another actor's turn meanwhile. False elsewhere.
@(private)
helpOnPool :: #force_inline proc() -> bool {
	when TUCK_ACTORS_POOL { return tuckPoolHelp() } else { return false }
}

// Emitted in the drain loop after each handled message, so a predicate sees the
// EXACT moment it becomes true rather than once per batch. A pending ping is
// answered at the same boundary.
tuckCheckWaiters :: proc() {
	if mine := servedSlot(); mine != nil {
		answerProbe(mine)
		answerAsks(mine)
		checkWaiters(mine)
		wakeWatchers(mine)
		tellOfRoom()
	}
}

@(private)
handleMail :: proc(slot: ^ActorSlot) -> bool {
	// Handle what is in the mailbox; false when it was empty.
	gHandling = true
	defer gHandling = false
	return drain_held(slot)
}

// One drain of the mailbox, run as the actor: its handlers hold what they use
// as one lasting holder (tuck_resources.odin).
@(private)
drain_held :: proc(slot: ^ActorSlot) -> bool {
	if slot.holder == 0 do slot.holder = tuckHolderNew()
	prev := tuckHolderCur
	tuckHolderCur = slot.holder
	more := slot.drain()
	tuckHolderCur = prev
	return more
}

@(private)
runTask :: proc(steps: ^u32) -> bool {
	// One step of what this actor's handlers started; false when nothing can
	// run now. The reactor gets a look in even if something always can.
	if len(gLoop.waiters) > 0 {
		steps^ += 1
		if steps^ & 63 == 0 do runOnce(0)
	}
	return hasPending() && runNext()
}

@(private)
napInReactor :: proc(slot: ^ActorSlot) {
	// Sleep until a socket or timer that a task waits for, or the bell. Called
	// and left with the slot's lock held.
	if slot.bell[1] == 0 {
		linux.pipe2(&slot.bell, {.CLOEXEC})
		watchFd(slot.bell[0], false)
	}
	slot.napping = true
	sync.unlock(&slot.lock)
	runOnce(-1)
	sync.lock(&slot.lock)
	if slot.napping {
		slot.napping = false
	} else {
		b: byte
		linux.read(slot.bell[0], ([^]byte)(&b)[:1])
	}
}

@(private)
actorMain :: proc(t: ^thread.Thread) {
	// This thread gets a FRESH context, so the entry point's allocator does
	// not reach it. In an actor program the handlers are where almost every
	// allocation happens, so without this line the tracking build reports a
	// clean run over the code that allocates most.
	when ODIN_PLATFORM_SUBTARGET == .Android { context.assertion_failure_proc = tuckAssertionFailure }
	context.allocator = tuckTrackAllocator()
	slot := (^ActorSlot)(t.data)
	when TUCK_LIB && !TUCK_ACTORS_SINGLE { onActor = true }
	tuckAsyncInit()          // this thread's own scheduler and reactor
	gMySlot = slot
	spinBudget := ActorSpinMin   // each actor earns its own
	steps: u32
	for {
		if handleMail(slot) {
			runTask(&steps) // a flood of mail does not starve them
			continue
		}
		answerProbe(slot)   // a ping that found the actor idle or spinning
		answerAsks(slot)
		checkWaiters(slot)
		if slot.watchNew do wakeWatchers(slot)
		if runTask(&steps) do continue
		// Spin for as long as spinning has been paying. A producer still
		// running hands over more work within nanoseconds, while a park costs
		// a futex sleep here and a wake at the next sender. `working` stays
		// true throughout: a spinning actor has not given up, and
		// tuckDrainActors must not read it as quiescent.
		gotWork := false
		for _ in 0 ..< spinBudget {
			if handleMail(slot) {
				gotWork = true
				break
			}
		}
		if gotWork {
			spinBudget = min(spinBudget * 2, ActorSpinMax)
			continue
		}
		spinBudget = max(spinBudget / 2, ActorSpinMin)
		// About to stop: hand over what this actor staged for others, so a
		// parked thread holds nothing and exit can be a local check.
		when TUCK_ACTORS_BATCH { tuckFlushStaged() }
		// ARM, THEN LOOK AGAIN (EV-7). Publishing `parked` and then sleeping
		// is not enough: a sender that enqueued just before that store reads
		// `parked` as false, returns without signalling, and its message sits
		// in a mailbox nobody will be woken for. The recheck closes it from
		// THIS side alone, leaving the sender's fast path untouched — the
		// drain takes the mailbox spinlock, whose exchange is a full barrier,
		// so the arming store is visible before any send that could follow.
		sync.lock(&slot.lock)
		slot.working = false
		slot.hasTasks = len(gLoop.waiters) > 0
		mustPark := !slot.pending
		if mustPark do intrinsics.atomic_store(&slot.parked, true)
		sync.unlock(&slot.lock)
		if mustPark && handleMail(slot) {
			intrinsics.atomic_store(&slot.parked, false)
			sync.lock(&slot.lock)
			slot.working = true
			sync.unlock(&slot.lock)
			continue
		}
		sync.lock(&slot.lock)
		if slot.hasTasks {
			if !slot.pending do napInReactor(slot)
		} else {
			for !slot.pending do sync.cond_wait(&slot.cond, &slot.lock)
		}
		intrinsics.atomic_store(&slot.parked, false)
		slot.pending = false
		slot.working = true
		sync.unlock(&slot.lock)
	}
}

@(private)
actorCoMain :: proc() {
	// A single-mode actor's coroutine: drain until empty, answer a ping,
	// mark itself un-queued, sleep until a send queues it again.
	slot := (^ActorSlot)(context.user_ptr)
	for {
		for drain_held(slot) {}
		answerProbe(slot)
		slot.queued = false
		parkSuspend()
	}
}

// Batch mode's flush hooks: one per (thread, mailbox) this thread staged for,
// registered by tuck_rt.odin's stagingFor. Per THREAD: each thread flushes
// only what it staged.
@(private)
FlushHook :: struct {
	flush:    proc(p: rawptr) -> bool,
	flushDue: proc(p: rawptr) -> bool, // ...only once the run's deadline passed
	data:     rawptr,
	key:      rawptr, // the mailbox
}

tuckRegisterFlush :: proc(flush, flushDue: proc(p: rawptr) -> bool, data, key: rawptr) {
	context.allocator = tuckRuntimeAllocator()
	append(&side().flushHooks, FlushHook{flush, flushDue, data, key})
}

tuckFindStaging :: proc(key: rawptr) -> rawptr {
	for h in side().flushHooks do if h.key == key do return h.data
	return nil
}

@(private)
wakeAllParked :: proc() {
	// A flush has no send behind it to notify, so it wakes whoever sleeps.
	// Broadcast: a run does not know its actor's slot, and this is per park.
	sync.lock(&gSlotsLock)
	for s in gActorSlots {
		if intrinsics.atomic_load(&s.parked) do wakeActor(s)
	}
	sync.unlock(&gSlotsLock)
}

// Hand over every run this thread holds, then make sure someone drains it.
tuckFlushStaged :: proc() {
	handed := false
	for h in side().flushHooks do if h.flush(h.data) do handed = true
	if handed do wakeAllParked()
}

// The same, for the runs whose deadline has passed: swept across the thread,
// because the run that needs it is the one nobody is sending to any more.
tuckFlushDueStaged :: proc() {
	handed := false
	for h in side().flushHooks do if h.flushDue(h.data) do handed = true
	if handed do wakeAllParked()
}

@(private, thread_local)
gFrameActor: ^ActorSlot // the frame actor mid-pass: a send into its OWN full mailbox

@(private)
actorFrameStage :: proc(env: rawptr) -> TuckHop {
	// A frame actor's one stage (single mode): what actorCoMain's loop body
	// is, with no stack switch. A send into a full mailbox pumps from here.
	slot := (^ActorSlot)(env)
	outer := gFrameActor
	gFrameActor = slot
	for drain_held(slot) {}
	gFrameActor = outer
	answerProbe(slot)
	slot.queued = false
	return TuckHop{}
}

@(private)
pumpOnce :: proc() {
	if hasPending() { runNext() } else { runOnce(1) }
}

@(private)
startSingle :: proc(drain: DrainProc, asFrame: bool) -> rawptr {
	context.allocator = tuckRuntimeAllocator()
	slot := new(ActorSlot)
	slot.drain = drain
	slot.queued = true
	append(&gActorSlots, slot)
	if asFrame {
		slot.frame.stage = actorFrameStage
		tuckSlReady(&slot.frame)
	} else {
		// The coroutine copies this context: its slot, and the tracking
		// allocator its handlers allocate through, as actorMain's thread does.
		context.user_ptr = slot
		context.allocator = tuckTrackAllocator()
		slot.co = newCoroutine(actorCoMain)
		ready(slot.co)
	}
	return rawptr(slot)
}

// One turn of a pooled actor, on whichever worker took it: one swap of its
// mailbox, then what a thread-mode actor does when it comes up empty. Nothing
// is left open on this worker when it returns: its handlers cannot pause.
@(private)
poolTurn :: proc(n: ^PoolNode) -> bool {
	slot := container_of(n, ActorSlot, "node")
	outer, outerHandling := gMySlot, gHandling
	gTurnSlots[tuckPoolDepth() - 1] = slot
	gMySlot = slot
	handleMail(slot)
	answerProbe(slot)
	answerAsks(slot)
	checkWaiters(slot)
	if slot.watchNew do wakeWatchers(slot)
	gMySlot, gHandling = outer, outerHandling
	return true
}

// A pinned actor's coroutine, forever: one swap of its mailbox, which may park
// mid-handler on this worker's reactor, then the end of the turn.
@(private)
pinnedPass :: proc() {
	slot := (^ActorSlot)(context.user_ptr)
	for {
		handleMail(slot)
		answerProbe(slot)
		answerAsks(slot)
		checkWaiters(slot)
		if slot.watchNew do wakeWatchers(slot)
		tuckPoolEndTurn(&slot.node)
		parkSuspend() // the next turn resumes it; nothing else may
	}
}

// Resume a pinned actor's coroutine, on its home worker. It ends the turn
// itself, now or after a wait.
@(private)
pinnedTurn :: proc(n: ^PoolNode) -> bool {
	slot := container_of(n, ActorSlot, "node")
	gTurnSlots[tuckPoolDepth() - 1] = slot
	if slot.co == nil { // made here, so it lives on this thread
		context.user_ptr = slot
		slot.co = newCoroutine(pinnedPass)
		slot.co.owner = slot
	}
	side().calls = 0
	resume(slot.co)
	return false
}

// An actor the workers run: in turns on any of them, or pinned to one.
@(private)
startPooled :: proc(drain: DrainProc, name: string, pinned: bool) -> rawptr {
	context.allocator = tuckRuntimeAllocator()
	slot := new(ActorSlot)
	slot.drain = drain
	slot.name = name
	slot.pooled = true
	slot.node.turn = pinnedTurn if pinned else poolTurn
	sync.lock(&gSlotsLock)
	append(&gActorSlots, slot)
	sync.unlock(&gSlotsLock)
	tuckPoolStart()
	if pinned do slot.node.home = tuckPoolHome()
	tuckPoolAdd(&slot.node)
	return rawptr(slot)
}

tuckStartActor :: proc(drain: DrainProc, name := "") -> rawptr {
	when TUCK_ACTORS_SINGLE { return startSingle(drain, false) }
	// Its handlers can pause, so it keeps one stack, on one worker.
	when TUCK_ACTORS_POOL { return startPooled(drain, name, true) }
	// Detached by design: actors are daemons with no termination condition, so
	// there is nothing to join. The process exits and they go with it — and
	// so do their slot and thread, which is why they are the runtime's.
	context.allocator = tuckRuntimeAllocator()
	slot := new(ActorSlot)
	slot.drain = drain
	slot.name = name
	slot.pending = true      // drain once before the first wait: a send may
	slot.working = true      // already be queued by the time we get here
	sync.lock(&gSlotsLock)
	append(&gActorSlots, slot)
	sync.unlock(&gSlotsLock)
	t := createDeaf(actorMain)
	t.data = rawptr(slot)
	thread.start(t)
	return rawptr(slot)
}

tuckWaitOn :: proc(handle: rawptr, pred: proc() -> bool, reads: ..string) {
	// `Actor.waitUntil {pred: :p}` — register with THAT actor and block.
	// The predicate is evaluated on the actor's thread, so the answer is
	// neither racy nor stale. `reads` names the OTHER actors it reads
	// (compiler/actor_watch): each wakes this one after every message until
	// the wait is over (#221).
	if handle == nil do return
	// EVERYTHING this thread staged: the predicate may read another actor.
	when TUCK_ACTORS_BATCH { tuckFlushStaged() }
	when TUCK_ACTORS_SINGLE {
		// One thread: re-test between scheduler passes, which run the actors.
		for !pred() {
			when TUCK_LIB { tuckGiveWay() } else { if inCoroutine() { coroYield() } else { pumpOnce() } }
		}
		return
	}
	slot := (^ActorSlot)(handle)
	w := new(Waiter)
	w.pred = pred
	fds: [2]linux.Fd
	// NONBLOCK at creation rather than fcntl after: main polls this fd while
	// still driving its own tasks (see below), so a blocking read would be the
	// deadlock this branch exists to avoid.
	linux.pipe2(&fds, {.NONBLOCK})
	w.doneFd = fds[1]
	watchOthers(slot, reads)
	sync.lock(&slot.lock)
	append(&slot.waiters, w)
	if slot.pooled {
		sync.unlock(&slot.lock)
		wakeActor(slot)      // evaluate ONCE IMMEDIATELY: it may already hold
	} else {
		wakeHeld(slot)
		sync.unlock(&slot.lock)
	}
	// From a TASK: park through the reactor — blocking the thread would freeze
	// every other task on it.
	//
	// From MAIN: keep driving main's own tasks while waiting. A plain blocking
	// read DEADLOCKS whenever the condition depends on a task, because main's
	// thread is the only thing that runs tasks and blocking it stops the very
	// work that would make the predicate true.
	b: byte = 0
	if inCoroutine() {
		tuckAwaitRead(int(fds[0]))
		linux.read(fds[0], ([^]byte)(&b)[:1])
	} else {
		for {
			n, _ := linux.read(fds[0], ([^]byte)(&b)[:1])
			if n == 1 do break
			when TUCK_LIB {
				if inLibrary() {
					tuckGiveWay()
					continue
				}
			}
			answerWhileWaiting()
			if helpOnPool() do continue
			if hasPending() { runNext() } else { runOnce(1) }
		}
	}
	linux.close(fds[0])
	unwatchOthers(slot, reads)
}

@(private)
answerStep :: proc() {
	// One step of a client waiting on the actor: let something else run.
	when TUCK_LIB {
		if inLibrary() {
			tuckGiveWay(1)
			return
		}
	}
	answerWhileWaiting()
	if inCoroutine() {
		coroYield()
	} else if helpOnPool() {
	} else if hasPending() {
		runNext()
	} else {
		intrinsics.cpu_relax()
	}
}

@(private)
ASK_SPINS :: 500 // looks at an answer before a reader starts to sleep
@(private)
ASK_NAP :: 50 * time.Microsecond // ...between two looks

@(private)
askSlot :: proc(slot: ^ActorSlot, ask: ^ActorAsk) {
	// Hand `ask` to the actor and wait until it has run it. What this thread
	// staged goes first: the reader may be waiting for its own sends to show.
	when TUCK_ACTORS_BATCH { tuckFlushStaged() }
	head := intrinsics.atomic_load_explicit(&slot.asks, .Relaxed)
	for {
		ask.next = head
		old, ok := intrinsics.atomic_compare_exchange_weak_explicit(&slot.asks, head, ask, .Release, .Relaxed)
		if ok do break
		head = old
	}
	wakeActor(slot)
	for steps := 0; !intrinsics.atomic_load_explicit(&ask.done, .Acquire); steps += 1 {
		answerStep()
		// The actor is inside a long handler: stop burning a core on it.
		if steps > ASK_SPINS && !inLibrary() && !inCoroutine() && !hasPending() do time.sleep(ASK_NAP)
	}
}

@(private)
answersItself :: proc(handle: rawptr) -> bool {
	// Is the reader already where the actor's fields may be read: on its
	// thread, in a program with one thread, or before the actor was started?
	when TUCK_ACTORS_SINGLE { return true } else { return handle == nil || servedSlot() == (^ActorSlot)(handle) }
}

// A number of an actor's, which its thread may change at any time: the compiler may
// keep no copy of it from one look to the next (#367). A loop that waits for one
// sends nothing meanwhile, so this looks at the deadline of what is staged.
tuckPeek :: #force_inline proc(x: $T) -> T {
	intrinsics.atomic_signal_fence(.Seq_Cst)
	when TUCK_ACTORS_BATCH { tuckFlushDueStaged() }
	return x
}

// The same of a field, which has an address: an atomic load, as the owner's
// store to it is atomic (tuckPoke), so the two are no data race (#424).
// Relaxed, at the word's size: on x86-64 and ARM64 the plain load it was.
tuckPeekAt :: #force_inline proc(p: ^$T) -> T {
	intrinsics.atomic_signal_fence(.Seq_Cst)
	when TUCK_ACTORS_BATCH { tuckFlushDueStaged() }
	when size_of(T) == 8 {
		return transmute(T)intrinsics.atomic_load_explicit((^u64)(p), .Relaxed)
	} else when size_of(T) == 4 {
		return transmute(T)intrinsics.atomic_load_explicit((^u32)(p), .Relaxed)
	} else when size_of(T) == 2 {
		return transmute(T)intrinsics.atomic_load_explicit((^u16)(p), .Relaxed)
	} else {
		#assert(size_of(T) == 1, "tuck: an atomic look at a value wider than a word (#424)")
		return transmute(T)intrinsics.atomic_load_explicit((^u8)(p), .Relaxed)
	}
}

// An actor's store to a field another thread reads directly (#424).
tuckPoke :: #force_inline proc(p: ^$T, v: T) {
	when size_of(T) == 8 {
		intrinsics.atomic_store_explicit((^u64)(p), transmute(u64)v, .Relaxed)
	} else when size_of(T) == 4 {
		intrinsics.atomic_store_explicit((^u32)(p), transmute(u32)v, .Relaxed)
	} else when size_of(T) == 2 {
		intrinsics.atomic_store_explicit((^u16)(p), transmute(u16)v, .Relaxed)
	} else {
		#assert(size_of(T) == 1, "tuck: an atomic store of a value wider than a word (#424)")
		intrinsics.atomic_store_explicit((^u8)(p), transmute(u8)v, .Relaxed)
	}
}

// A read of a text, list or record of another actor (`Log.name`): `read` copies
// it, on the ACTOR's thread, between two messages, so it never sees one the
// handler is replacing (issue #282). Like a ping it passes the mailbox, and it
// waits as one does: a task lets other tasks run. The second form carries an
// index (`Log.items[i]`), worked out by the reader.
tuckAsk :: proc {tuckAskPlain, tuckAskAt}

tuckAskPlain :: proc(handle: rawptr, read: proc() -> $T) -> T {
	if answersItself(handle) do return read()
	Ask :: struct {
		using base: ActorAsk,
		read:       proc() -> T,
		value:      T,
	}
	ask: Ask
	ask.read = read
	ask.run = proc(p: rawptr) {
		a := (^Ask)(p)
		a.value = a.read()
	}
	askSlot((^ActorSlot)(handle), &ask.base)
	return ask.value
}

tuckAskAt :: proc(handle: rawptr, read: proc(at: $A) -> $T, at: A) -> T {
	if answersItself(handle) do return read(at)
	Ask :: struct {
		using base: ActorAsk,
		read:       proc(at: A) -> T,
		at:         A,
		value:      T,
	}
	ask: Ask
	ask.read = read
	ask.at = at
	ask.run = proc(p: rawptr) {
		a := (^Ask)(p)
		a.value = a.read(a.at)
	}
	askSlot((^ActorSlot)(handle), &ask.base)
	return ask.value
}

// `Actor.pingUs {withinMs: n}` — the delay from this call to the moment the
// actor answered, in microseconds, read from the ACTOR's clock; absent when no
// answer came in `withinMs`. The probe is a word in the actor's slot (see
// ActorSlot), not a message: it does not wait behind the mailbox and runs no
// handler, so any answer means the actor's loop is turning and a late one means
// it was inside a handler. Each client takes its own id and waits for `ackId`
// to reach it, so no lock and two clients at once are both answered.
tuckPingUs :: proc(handle: rawptr, withinMs: int) -> TuckResult(int) {
	if handle == nil do return tnone(int)
	slot := (^ActorSlot)(handle)
	t0 := nowNs()
	deadline := t0 + i64(withinMs) * 1_000_000
	id := intrinsics.atomic_add(&slot.probe, 1) + 1
	// Wake it the way a send does: the probe may be all there is to do.
	when TUCK_ACTORS_SINGLE {
		tuckNotifySend(handle)
	} else {
		wakeActor(slot)
	}
	for intrinsics.atomic_load_explicit(&slot.ackId, .Acquire) < id {
		if nowNs() >= deadline do return tnone(int)
		answerStep()
	}
	// Judged by the actor's stamp: a reply stamped after the deadline is no
	// answer, however soon this loop got to look at it.
	at := intrinsics.atomic_load_explicit(&slot.ackAt, .Relaxed)
	if at > deadline do return tnone(int)
	return tok(int(max(i64(0), at - t0) / 1000))
}

// `Actor.alive {withinMs: n}` — did the actor answer a probe in time.
tuckAlive :: proc(handle: rawptr, withinMs: int) -> bool {
	return ok(tuckPingUs(handle, withinMs))
}

tuckDrainActors :: proc() {
	// Wait for every actor to empty its mailbox. Emitted at the END of main.
	// Without it `send` races `quit`: the message is in the ring and the
	// detached thread may never have been scheduled.
	when TUCK_ACTORS_BATCH { tuckFlushStaged() } // main's own staged sends
	when TUCK_ACTORS_SINGLE {
		// Main lends its thread: run until nothing is ready (the Nim twin
		// says what this is weaker than in thread mode, and why it is enough).
		for hasPending() { runNext() }
		return
	}
	for looks := 0; ; looks += 1 {
		if everyActorIdle() do return
		if looks > ASK_SPINS do time.sleep(ASK_NAP) // a task of an actor's still waits
	}
}

@(private)
allActorsIdle :: proc() -> bool {
	allIdle := true
	sync.lock(&gSlotsLock)
	for s in gActorSlots {
		sync.lock(&s.lock)
		if s.pending || s.working || (s.hasTasks && !gStopped) do allIdle = false
		sync.unlock(&s.lock)
	}
	sync.unlock(&gSlotsLock)
	return allIdle
}

// Under pool, the workers' count and the threads' flags are two looks, not one:
// an actor on one side can wake the other between them. So the pool is looked
// at on both sides of the threads, and no turn may begin meanwhile.
@(private)
everyActorIdle :: proc() -> bool {
	when TUCK_ACTORS_POOL {
		epoch := tuckPoolEpoch()
		return tuckPoolIdle(gStopped) && allActorsIdle() && tuckPoolIdle(gStopped) &&
		       tuckPoolEpoch() == epoch
	} else {
		return allActorsIdle()
	}
}

// Nothing on this thread can run or wake, and no actor on a thread of its own is
// busy: no condition that does not hold by now ever will.
@(private)
nothingLeft :: proc() -> bool {
	if hasPending() || len(gLoop.waiters) > 0 do return false
	when TUCK_ACTORS_BATCH { tuckFlushStaged() }
	when TUCK_ACTORS_SINGLE { return true } else { return everyActorIdle() }
}

// Emitted by each send after enqueue, NAMING the actor it wrote to.
//
// It was not emitted AT ALL until 2026-09-20: genSender enqueued and stopped,
// so a send to an actor parked on its condvar was a lost wakeup and the
// message sat in the ring forever (KNOWN-BUGS-EVENTS.md EV-5).
//
// THE FAST PATH IS THE POINT — this runs once per SEND. A busy actor comes
// back round its drain loop and finds the message itself, so the common case
// must cost one atomic read and nothing else. `parked` lives in that actor's
// own slot, so two senders to two different actors never touch the same line.
tuckNotifySend :: proc(handle: rawptr) {
	if handle == nil do return   // not registered yet: nothing is parked
	slot := (^ActorSlot)(handle)
	when TUCK_ACTORS_SINGLE {
		// Queue the actor, once: a flood of sends must not queue it a million times.
		if slot.queued do return
		slot.queued = true
		if slot.co != nil { ready(slot.co) } else { tuckSlReady(&slot.frame) }
		return
	}
	when TUCK_ACTORS_POOL {
		if slot.pooled {
			tuckPoolPoke(&slot.node)
			return
		}
	}
	if intrinsics.atomic_load(&slot.parked) do wakeActor(slot)
}

// One step of a send waiting for room in `actor`'s full mailbox — its
// `on_full: wait`, the default (R6). Reached only once a send has found the
// mailbox full. The Nim twin (tuck_async.tuckAwaitRoom) carries the reasoning:
// wake the receiver, give up the CPU the way the caller can, and stop rather
// than hang when an actor waits on its OWN mailbox.
tuckAwaitRoom :: proc(handle: rawptr, actor: string) {
	if handle == nil {
		tuckMailboxFull(actor, "the actor was never started, so nothing drains it")
	}
	slot := (^ActorSlot)(handle)
	selfSend := gMySlot == slot && gHandling && !inCoroutine()
	when TUCK_ACTORS_SINGLE {
		selfSend = activeCoroutine == slot.co if inCoroutine() else gFrameActor == slot
	} else when TUCK_ACTORS_POOL {
		if inCoroutine() { selfSend = activeCoroutine.owner == slot } else { selfSend = gMySlot == slot && gHandling }
	}
	if selfSend {
		tuckMailboxFull(actor, "it sent to itself, and the actor that would make room is the one waiting. Declare `on_full: drop` or a larger `queue`")
	}
	when TUCK_ACTORS_BATCH { tuckFlushStaged() }
	tuckNotifySend(handle)
	when TUCK_LIB {
		if inLibrary() {
			when !TUCK_ACTORS_SINGLE { intrinsics.atomic_store(&gRoomWanted, true) }
			tuckGiveWay(-1 when TUCK_ACTORS_SINGLE else 1)
			return
		}
	}
	answerWhileWaiting()
	if inCoroutine() {
		coroYield()   // re-queues the caller before it suspends
	} else if gMySlot == slot {
		handleMail(slot) // a frame it started
	} else if helpOnPool() {
	} else if hasPending() {
		runNext()
	} else {
		when TUCK_ACTORS_SINGLE { runOnce(1) } else { intrinsics.cpu_relax() }
	}
}

// Run THIS thread's coroutines until `pred` holds. Named to match
// std/scheduler.tuck's `runTasksUntil` extern, which the module forwarder
// emits as `rt.runTasksUntil`.
//
// It DRIVES rather than waits — see the Nim twin for why the old `waitUntil`
// name became misleading once actors got their own threads.
runTasksUntil :: proc(pred: proc() -> bool) {
	for !pred() {
		when TUCK_LIB {
			if inLibrary() {
				tuckGiveWay(10)
				continue
			}
		}
		if inCoroutine() {
			coroYield()
		} else {
			if nothingLeft() do return
			if !runNext() do runOnce(10)
		}
	}
}

// std/scheduler.tuck's `stop` extern. Ends the loop even while coroutines are
// still parked on fds — tuckRun otherwise returns only when NOTHING is
// waiting, so one coroutine parked on an fd that never becomes readable (a
// server's accept loop) would keep the program alive forever.
stop :: proc() {
	tuckStop()
}

// --- a demo async source ----------------------------------------------------
// A REAL non-blocking source: a task racing `read fd` against `timeout N` sees
// the true winner — data if ms < N (read arm), timeout if ms > N. Mirrors
// tuck_async.nim's openSource exactly — the runtimes must agree on what
// "async" means, or a program's behaviour would depend on which backend
// built it.
// A one-shot timerfd armed for `ms`: readable once the deadline passes, with
// nothing else running. Not a pipe fed by a helper coroutine — that helper
// held `tuckRun` open until it finished, so a program whose `timeout` had
// fired still did not exit until the abandoned source's deadline (A16).
//
// A plain record return, `{fd: int}` — the forwarder codegen emits
// (Odin's genRtForwarder/forwardRecord) reads a named field off whatever
// this returns, so a bare int (or Odin's named-return sugar, which is
// still just int underneath) does not satisfy it. NetFd is the SAME
// {fd: int} shape std/net's listen/accept already return; reused rather
// than declaring a second identical struct.
openSource :: proc(ms: int) -> NetFd {
	tfd, terr := linux.timerfd_create(.MONOTONIC, {})
	if terr != nil do return NetFd{fd = -1}
	// an all-zero value DISARMS a timerfd; `ms: 0` means "ready now"
	spec := linux.ITimer_Spec {
		value = {
			time_sec = uint(ms / 1000),
			time_nsec = ms <= 0 ? 1 : uint((ms % 1000) * 1_000_000),
		},
	}
	if linux.timerfd_settime(tfd, {}, &spec, nil) != nil {
		linux.close(tfd)
		return NetFd{fd = -1}
	}
	return NetFd{fd = int(tfd)}
}

// --- task results -----------------------------------------------------------
// A task returns a value: `let r = {args} fetch` schedules fetch with a
// result slot, and reading `r` awaits that slot. TuckAsyncResult/
// newAsyncResult/awaitResult mirror tuck_async.nim's trio, generic over T
// the same way Odin's parametric polymorphism allows.
//
// There is no spawnResult here, unlike Nim. Nim's version takes a `body:
// proc(): T {.closure.}` and lets the closure capture the task's real
// arguments for free. Odin has no closures (verified: a proc literal
// cannot read an outer local) — so args must travel through
// context.user_ptr instead, THE SAME SLOT spawnResult itself would need for
// `slot` and `body`. Two independent marshaling layers sharing one slot
// collide: an early version had spawnResult stash {slot, body} in
// context.user_ptr, tuckSpawn a wrapper that reads them back and calls
// body() — but body (the CALLER's own generated wrapper) ALSO reads
// context.user_ptr, expecting ITS OWN args struct, and instead got
// spawnResult's. It segfaulted inside the coroutine, on `e.slot.done =
// true`, in exactly the way "compiles and typechecks" cannot catch —
// found only by running it (two independent probes, one per race
// outcome, both traced with gdb to the exact write).
//
// The fix is one env, one wrapper, one context.user_ptr layer — matching
// openSource's already-proven shape exactly. There is nothing generic left
// for a runtime proc to do: the caller builds a per-call-site env carrying
// both its own arguments AND the result slot, and a per-call-site wrapper
// (which codegen generates, one per distinct task signature) reads it,
// calls the real task, and writes the slot itself. tuckSpawn needs no
// closure-shaped counterpart because the wrapper is already nullary.
TuckAsyncResult :: struct($T: typeid) {
	value: T,
	done:  bool,
}

newAsyncResult :: proc($T: typeid) -> ^TuckAsyncResult(T) {
	return new(TuckAsyncResult(T))
}

awaitResult :: proc(slot: ^TuckAsyncResult($T)) -> T {
	when TUCK_LIB { if inLibrary() do for !slot.done do tuckGiveWay() }
	for !slot.done {
		if inCoroutine() {
			coroYield()
		} else {
			// the reactor on every step: a task awaiting its child yields in
			// a loop, so something is always ready (audit C14)
			ran := runNext()
			runOnce(ran ? 0 : 1)
		}
	}
	// The task's last touch of the slot is `done = true` (its wrapper then
	// frees only its env and returns), and each slot is awaited once. Kept,
	// it was one leak per task call.
	value := slot.value
	free(slot)
	return value
}

// --- stackless: a statement that may park, on a helper stack (#216) ---------
// tuck_async.nim's tuckSlOnStack explains it: a stage hands a statement that
// may wait inside the runtime (an fd, a timer, `on select`, a send, an actor
// wait) to a pooled WORKER coroutine, resumed at once. A statement that never
// waits finishes there and the stage carries on; one that waits parks the
// worker through the reactor, and the worker queues the frame when done.
// Odin procs cannot capture, so a worker finds its record in its context.
@(private)
TuckSlWorker :: struct {
	co:     ^Coroutine,
	body:   proc(env: rawptr),
	frame:  ^TuckFrameHdr,
	done:   bool,
	parked: bool,
}

@(private)
slWorkerMain :: proc() {
	w := (^TuckSlWorker)(context.user_ptr)
	for {
		w.body(w.frame)
		w.done = true
		if w.parked do tuckSlReady(w.frame) // the frame waited for this
		append(&side().idleWorkers, w)
		parkSuspend() // idle (not requeued) until the next statement
	}
}

tuckSlOnStack :: proc(f: ^TuckFrameHdr, next: TuckStageFn, body: proc(env: rawptr)) -> TuckHop {
	f.stage = next
	w: ^TuckSlWorker
	if len(side().idleWorkers) > 0 {
		w = pop(&side().idleWorkers)
	} else {
		w = new(TuckSlWorker)
		context.user_ptr = w
		w.co = newCoroutine(slWorkerMain)
	}
	w.body = body
	w.frame = f
	w.done = false
	w.parked = false
	when TUCK_LIB {
		if inLibrary() && tuck_gate_ours() == 0 {   // a stack runs on the library's thread alone
			w.parked = true
			ready(w.co)
			return TuckHop{}
		}
	}
	if takesTurn() {
		ready(w.co)
	} else {
		resume(w.co)
		if w.done do return TuckHop{next, f}
	}
	w.parked = true
	return TuckHop{}
}

// The idle workers, freed: called before the exit-time leak report, which
// would otherwise count every pooled helper stack as a leak.
tuckSlReleaseWorkers :: proc() {
	for w in side().idleWorkers {
		destroyCoroutine(w.co)
		free(w)
	}
	delete(side().idleWorkers)
	side().idleWorkers = nil
}

// A pure actor (no handler can pause, #216): under --actors:single it runs as
// a frame — the slot IS the frame. Thread mode starts it as any actor: a
// handler runs on the actor's own thread there.
tuckStartActorFrame :: proc(drain: DrainProc, name := "") -> rawptr {
	when TUCK_ACTORS_SINGLE { return startSingle(drain, true) }
	when TUCK_ACTORS_POOL { return startPooled(drain, name, false) }
	return tuckStartActor(drain, name)
}
