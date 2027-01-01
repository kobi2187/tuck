package tuckrt

// The M:N actor pool, `--actors:pool` (#222): the twin of compiler/tuck_pool.nim,
// which explains it. N worker threads run actors in TURNS, one swap of a
// mailbox each: a pure actor's on any worker, a pinned one's (its handlers can
// pause) only on its home, in a coroutine of its own. This file knows nothing
// of actors; it moves PoolNodes, and tuck_coro.odin's ActorSlot holds one.
import "core:os"
import "core:sync"
import "core:sys/linux"
import "core:thread"
import "base:intrinsics"

TUCK_ACTORS_POOL :: #config(TUCK_ACTORS_POOL, false)
TUCK_WORKERS :: #config(TUCK_WORKERS, 0) // `--workers:N`; 0 is one per core

// How deep a worker that waits inside a turn may run other turns meanwhile.
POOL_NEST_MAX :: 16
@(private) LIFO_MAX :: 3       // LIFO-slot runs in a row before it goes to the back...
@(private) INJECT_EVERY :: 61  // ...and every 61st take reads the inject queue first
@(private) POOL_SPIN_MIN :: 16
@(private) POOL_SPIN_MAX :: 1024

@(private) PS_IDLE :: 0
@(private) PS_QUEUED :: 1
@(private) PS_RUNNING :: 2

PoolNode :: struct {
	next:    ^PoolNode,
	state:   int, // ATOMIC: PS_IDLE, PS_QUEUED or PS_RUNNING
	pending: int, // ATOMIC: 1 once poked since the turn began
	home:    int, // a pinned node's worker, plus one; 0 for any worker
	turn:    proc(n: ^PoolNode) -> bool, // false: the turn ends itself, later
}

@(private)
Fifo :: struct($T: typeid) {
	// Intrusive, under a spinlock. `head` is read unlocked, atomically, to
	// skip an empty queue. Of actors' nodes, or of tasks' ready frames.
	lock:       int,
	head, tail: ^T,
}

@(private)
PoolWorker :: struct {
	local:   Fifo(PoolNode),
	pinned:  Fifo(PoolNode), // nodes only this worker may run; never stolen
	frames:  Fifo(TuckFrameHdr), // tasks' ready frames, which any worker takes
	bell:    [2]linux.Fd, // it sleeps in its reactor, rung through this pipe
	asleep:  bool,        // guarded by poolIdleLk
	waits:   bool,        // ATOMIC: a task of this worker's waits on the reactor
	thr:     ^thread.Thread,
}

@(private) poolWorkers: []^PoolWorker
@(private) poolShared: Fifo(PoolNode)   // the inject queue: sends from main, re-queued backlogs
@(private) poolIdleLk: sync.Mutex
@(private) poolSleepers: int  // ATOMIC
@(private) gPoolBusy: int     // ATOMIC: actors not IDLE, plus workers awake
@(private) gPoolEpoch: int    // ATOMIC: turns begun, and nodes queued
@(private) poolStarted: bool
@(private) poolNextHome: int  // ATOMIC: the next pinned actor's home

@(private, thread_local) meP1: int  // this thread's worker, plus one; 0 off the pool
@(private, thread_local) lifoSlot: ^PoolNode
@(private, thread_local) lifoRun: int
@(private, thread_local) takes: int
@(private, thread_local) poolDepth: int  // turns running on this thread, nested ones too

@(private)
fence :: #force_inline proc "contextless" () { intrinsics.atomic_thread_fence(.Seq_Cst) }

@(private)
fifoPush :: proc "contextless" (q: ^Fifo($T), n: ^T) {
	n.next = nil
	for intrinsics.atomic_exchange_explicit(&q.lock, 1, .Acquire) != 0 {
		for intrinsics.atomic_load_explicit(&q.lock, .Relaxed) != 0 do intrinsics.cpu_relax()
	}
	if q.tail == nil { intrinsics.atomic_store_explicit(&q.head, n, .Relaxed) } else { q.tail.next = n }
	q.tail = n
	intrinsics.atomic_store_explicit(&q.lock, 0, .Release)
}

@(private)
looksEmpty :: #force_inline proc "contextless" (q: ^Fifo($T)) -> bool {
	return intrinsics.atomic_load_explicit(&q.head, .Relaxed) == nil
}

@(private)
fifoPop :: proc "contextless" (q: ^Fifo($T)) -> ^T {
	if looksEmpty(q) do return nil
	for intrinsics.atomic_exchange_explicit(&q.lock, 1, .Acquire) != 0 {
		for intrinsics.atomic_load_explicit(&q.lock, .Relaxed) != 0 do intrinsics.cpu_relax()
	}
	n := q.head
	if n != nil {
		intrinsics.atomic_store_explicit(&q.head, n.next, .Relaxed)
		if n.next == nil do q.tail = nil
	}
	intrinsics.atomic_store_explicit(&q.lock, 0, .Release)
	return n
}

// Is this thread one of the pool's workers?
onPool :: #force_inline proc "contextless" () -> bool { return meP1 > 0 }

// The tasks main starts go to the workers' queues (tuckSpreadMain), and main
// runs theirs whenever it waits, as a worker does.
gMainSpreads: bool
@(private) gMainNext: int    // whose queue main's next ready frame goes to

// Do this thread's ready frames go where every worker takes from?
sharesFrames :: #force_inline proc "contextless" () -> bool { return meP1 > 0 || gMainSpreads }

// Before main runs, when none of its tasks reaches memory of main's thread.
// Built without the pool, they take turns on main's thread, as before.
tuckSpreadMain :: proc() {
	when TUCK_ACTORS_POOL {
		tuckPoolStart()
		gMainSpreads = true
	}
}

@(private)
rouse :: proc(w: ^PoolWorker) {
	// Wake `w`, asleep in its reactor. Under poolIdleLk.
	w.asleep = false
	intrinsics.atomic_sub(&poolSleepers, 1)
	b: byte = 1
	linux.write(w.bell[1], ([^]byte)(&b)[:1])
}

@(private)
wakeOne :: proc() {
	// Something stealable was queued: wake one sleeping worker, if any sleeps.
	fence()
	if intrinsics.atomic_load_explicit(&poolSleepers, .Relaxed) == 0 do return
	sync.lock(&poolIdleLk)
	for w in poolWorkers {
		if !w.asleep do continue
		rouse(w)
		break
	}
	sync.unlock(&poolIdleLk)
}

@(private)
wakeWorker :: proc(i: int) {
	// Wake worker `i` if it sleeps: a node only it may run was queued.
	fence()
	if intrinsics.atomic_load_explicit(&poolSleepers, .Relaxed) == 0 do return
	sync.lock(&poolIdleLk)
	if poolWorkers[i].asleep do rouse(poolWorkers[i])
	sync.unlock(&poolIdleLk)
}

@(private)
queuePinned :: proc(n: ^PoolNode) {
	fifoPush(&poolWorkers[n.home - 1].pinned, n)
	wakeWorker(n.home - 1)
}

@(private)
poolQueue :: proc(n: ^PoolNode) {
	// `n` holds QUEUED: put it where a worker finds it. A turn's own send goes
	// to the LIFO slot, so the actor it woke runs next on this warm core.
	intrinsics.atomic_add_explicit(&gPoolEpoch, 1, .Relaxed)
	if n.home > 0 {
		queuePinned(n)
		return
	}
	if meP1 == 0 {
		fifoPush(&poolShared, n)
	} else if poolDepth > 0 {
		old := lifoSlot
		lifoSlot = n
		if old == nil do return // this worker runs it next: no one to wake
		fifoPush(&poolWorkers[meP1 - 1].local, old)
	} else {
		fifoPush(&poolWorkers[meP1 - 1].local, n)
	}
	wakeOne()
}

// There is mail for `n`, or something else a turn must look at. Called AFTER
// the mail is in the mailbox. Already poked since its turn began: that turn
// sees this mail too, so a flooded actor costs a sender one load.
tuckPoolPoke :: proc(n: ^PoolNode) {
	if intrinsics.atomic_load_explicit(&n.pending, .Seq_Cst) != 0 do return
	intrinsics.atomic_store_explicit(&n.pending, 1, .Seq_Cst)
	if intrinsics.atomic_load_explicit(&n.state, .Seq_Cst) != PS_IDLE do return
	if _, ok := intrinsics.atomic_compare_exchange_strong_explicit(&n.state, PS_IDLE, PS_QUEUED, .Acq_Rel, .Relaxed); ok {
		intrinsics.atomic_add(&gPoolBusy, 1)
		poolQueue(n)
	}
}

// A new actor, queued for a first turn: a send may already wait for it.
tuckPoolAdd :: proc(n: ^PoolNode) {
	n.state = PS_QUEUED
	intrinsics.atomic_add(&gPoolBusy, 1)
	if n.home > 0 {
		queuePinned(n)
	} else {
		fifoPush(&poolShared, n)
		wakeOne()
	}
}

// The home worker for a new pinned actor, plus one: round robin.
tuckPoolHome :: proc() -> int {
	return intrinsics.atomic_add_explicit(&poolNextHome, 1, .Relaxed) % len(poolWorkers) + 1
}

// A turn is over. Pending again? Back of the queue: the shared one (behind
// main's sends, the `fair` spike), or a pinned node's home. Otherwise IDLE,
// and LOOK AGAIN: a poke that read RUNNING left the waking to this turn (EV-7).
tuckPoolEndTurn :: proc(n: ^PoolNode) {
	if intrinsics.atomic_load_explicit(&n.pending, .Seq_Cst) != 0 {
		intrinsics.atomic_store_explicit(&n.state, PS_QUEUED, .Release)
		intrinsics.atomic_add_explicit(&gPoolEpoch, 1, .Relaxed)
		if n.home > 0 {
			queuePinned(n)
		} else {
			fifoPush(&poolShared, n)
			wakeOne()
		}
		return
	}
	intrinsics.atomic_store_explicit(&n.state, PS_IDLE, .Seq_Cst)
	fence()
	if intrinsics.atomic_load_explicit(&n.pending, .Seq_Cst) != 0 {
		if _, ok := intrinsics.atomic_compare_exchange_strong_explicit(&n.state, PS_IDLE, PS_QUEUED, .Acq_Rel, .Relaxed); ok {
			poolQueue(n) // keeps this turn's count
			return
		}
	}
	intrinsics.atomic_sub(&gPoolBusy, 1)
}

@(private)
runTurn :: proc(n: ^PoolNode) {
	intrinsics.atomic_add_explicit(&gPoolEpoch, 1, .Relaxed)
	intrinsics.atomic_store_explicit(&n.state, PS_RUNNING, .Relaxed)
	// Before the mailbox is looked at: a send whose mail this turn's swap
	// misses finds `pending` cleared and sets it again (tuckPoolPoke).
	intrinsics.atomic_store_explicit(&n.pending, 0, .Seq_Cst)
	poolDepth += 1
	over := n.turn(n)
	poolDepth -= 1
	if over do tuckPoolEndTurn(n)
}

@(private)
takeReady :: proc() -> ^PoolNode {
	w := poolWorkers[meP1 - 1]
	takes += 1
	if takes % INJECT_EVERY == 0 {
		if n := fifoPop(&poolShared); n != nil do return n
	}
	if lifoSlot != nil {
		lifoRun += 1
		if lifoRun <= LIFO_MAX {
			n := lifoSlot
			lifoSlot = nil
			return n
		}
		fifoPush(&w.local, lifoSlot) // to the back, behind the others
		lifoSlot = nil
	}
	lifoRun = 0
	if n := fifoPop(&w.pinned); n != nil do return n
	if n := fifoPop(&w.local); n != nil do return n
	if n := fifoPop(&poolShared); n != nil do return n
	for k in 1 ..< len(poolWorkers) {
		if n := fifoPop(&poolWorkers[(meP1 - 1 + k) % len(poolWorkers)].local); n != nil do return n
	}
	return nil
}

// A task's frame ready on any worker: this one may take it.
poolAnyFrame :: proc "contextless" () -> bool {
	for o in poolWorkers do if !looksEmpty(&o.frames) do return true
	return false
}

// A task's frame is ready on this worker: queued where the others steal
// from, as an actor's node is (tasks spread, #222).
poolPutFrame :: proc(f: ^TuckFrameHdr) {
	i := meP1 - 1
	if i < 0 do i = intrinsics.atomic_add(&gMainNext, 1) % len(poolWorkers)   // main: in turn
	fifoPush(&poolWorkers[i].frames, f)
	wakeOne()
}

// This worker's own ready frames first, then the others'.
poolTakeFrame :: proc "contextless" () -> ^TuckFrameHdr {
	n := len(poolWorkers)
	for k in 0 ..< n {
		if f := fifoPop(&poolWorkers[(max(meP1 - 1, 0) + k) % n].frames); f != nil do return f
	}
	return nil
}

@(private)
anyQueued :: proc(w: ^PoolWorker) -> bool {
	if !looksEmpty(&poolShared) || !looksEmpty(&w.pinned) do return true
	for o in poolWorkers do if !looksEmpty(&o.local) do return true
	return poolAnyFrame()
}

// A worker that waits inside a turn runs another actor's turn meanwhile: with
// one worker, the actor it waits for has no other. False off the pool, too
// deep, or with nothing queued.
tuckPoolHelp :: proc() -> bool {
	if meP1 == 0 || poolDepth >= POOL_NEST_MAX do return false
	n := takeReady()
	if n == nil do return false
	runTurn(n)
	return true
}

tuckPoolDepth :: #force_inline proc "contextless" () -> int { return poolDepth }

@(private)
sleepWorker :: proc(w: ^PoolWorker) {
	// ARM, THEN LOOK AGAIN: a pusher fences and reads the sleepers, so either
	// it sees this one asleep, or this look sees what it pushed.
	sync.lock(&poolIdleLk)
	w.asleep = true
	intrinsics.atomic_add(&poolSleepers, 1)
	fence()
	if anyQueued(w) || hasPending() {
		w.asleep = false
		intrinsics.atomic_sub(&poolSleepers, 1)
		sync.unlock(&poolIdleLk)
		return
	}
	intrinsics.atomic_store_explicit(&w.waits, len(gLoop.waiters) > 0, .Release)
	intrinsics.atomic_sub(&gPoolBusy, 1)
	// In its reactor, one way whether a task of its waits on a socket or
	// timer or not: its bell or that task ends the sleep. runOnce passes over
	// the bell, which has no waiter.
	sync.unlock(&poolIdleLk)
	runOnce(-1)
	sync.lock(&poolIdleLk)
	if w.asleep { // the reactor woke it, not a pusher
		w.asleep = false
		intrinsics.atomic_sub(&poolSleepers, 1)
	} else {
		b: byte
		linux.read(w.bell[0], ([^]byte)(&b)[:1])
	}
	intrinsics.atomic_add(&gPoolBusy, 1)
	sync.unlock(&poolIdleLk)
}

@(private)
workerMain :: proc(t: ^thread.Thread) {
	// One worker, forever: turns, then its own tasks (what handlers started),
	// the reactor now and then, a short spin, then sleep. A fresh context, as
	// actorMain's: the handlers that run here allocate through the tracker.
	context.allocator = tuckTrackAllocator()
	meP1 = t.user_index + 1
	w := poolWorkers[t.user_index]
	tuckAsyncInit()
	watchFd(w.bell[0], false)
	spin := POOL_SPIN_MIN
	steps: u32
	for {
		steps += 1
		if steps & 63 == 0 && len(gLoop.waiters) > 0 do runOnce(0)
		if n := takeReady(); n != nil {
			runTurn(n)
			continue
		}
		if hasPending() {
			runNext()
			continue
		}
		found := false
		for _ in 0 ..< spin {
			intrinsics.cpu_relax()
			if anyQueued(w) {
				found = true
				break
			}
		}
		if found {
			spin = min(spin * 2, POOL_SPIN_MAX)
			continue
		}
		spin = max(spin / 2, POOL_SPIN_MIN)
		if len(gLoop.waiters) > 0 && runOnce(0) do continue
		sleepWorker(w)
	}
}

// Start the workers, once, before the first actor is queued. Each counts as
// busy until it first sleeps.
tuckPoolStart :: proc() {
	if poolStarted do return
	poolStarted = true
	context.allocator = tuckRuntimeAllocator()   // as long as the program
	n := TUCK_WORKERS if TUCK_WORKERS > 0 else max(1, os.get_processor_core_count())
	poolWorkers = make([]^PoolWorker, n)
	for i in 0 ..< n {
		poolWorkers[i] = new(PoolWorker)
		linux.pipe2(&poolWorkers[i].bell, {.CLOEXEC})
	}
	intrinsics.atomic_add(&gPoolBusy, n)
	for i in 0 ..< n {
		t := createDeaf(workerMain)
		t.user_index = i
		poolWorkers[i].thr = t
		thread.start(t)
	}
}

tuckPoolEpoch :: proc "contextless" () -> int {
	return intrinsics.atomic_load_explicit(&gPoolEpoch, .Acquire)
}

// Nothing queued or running, every worker asleep, and none with a task waiting
// on its reactor (unless `stop()` was called, as in thread mode).
tuckPoolIdle :: proc(stopped: bool) -> bool {
	if !poolStarted do return true
	if intrinsics.atomic_load(&gPoolBusy) != 0 do return false
	if stopped do return true
	for w in poolWorkers do if intrinsics.atomic_load_explicit(&w.waits, .Acquire) do return false
	return true
}
