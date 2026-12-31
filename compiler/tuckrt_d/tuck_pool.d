// compiler/tuckrt_d/tuck_pool.d
//
// The M:N actor pool, `--actors:pool` (#222): the twin of compiler/tuck_pool.nim,
// which explains it. N worker threads run actors in TURNS, one swap of a
// mailbox each: a pure actor's on any worker, a pinned one's (its handlers can
// pause) only on its home, in a coroutine of its own. This module knows nothing
// of actors; it moves PoolNodes, and tuck_coro.d's ActorSlot holds one.
//
// One thing is D's alone, as tuckDrainActors explains for thread mode: the
// runtime's exit collects and unmaps the heap, which must not happen under a
// worker asleep on a condition. So exit retires the workers (tuckPoolRetire).
module tuck_pool;

import tuck_coro : tuckLoopWaits, tuckLoopPoll, tuckLoopAddBell, tuckHasReady,
                   tuckStepOne, tuckStartDeaf, tuckAsyncInit;
import tuck_workers : tuckWorkers;   // written beside the program (actor_mode)
import core.atomic;
import core.thread : Thread;
import core.sync.mutex : Mutex;
import core.sync.condition : Condition;
import core.sys.posix.unistd : read, write, pipe, sysconf, _SC_NPROCESSORS_ONLN;

/// How deep a worker that waits inside a turn may run other turns meanwhile.
enum PoolNestMax = 16;
private enum LifoMax = 3;       /// LIFO-slot runs in a row before it goes to the back...
private enum InjectEvery = 61;  /// ...and every 61st take reads the inject queue first
private enum SpinMin = 16;
private enum SpinMax = 1024;

private enum psIdle = 0;
private enum psQueued = 1;
private enum psRunning = 2;

struct PoolNode
{
    private PoolNode* next;
    int state;      /// ATOMIC: psIdle, psQueued or psRunning
    int pending;    /// ATOMIC: 1 once poked since the turn began
    int home;       /// a pinned node's worker, plus one; 0 for any worker
    bool function(PoolNode*) turn;  /// false: the turn ends itself, later
}

// Plain fields, atomic access: D's `shared` would leak into every reader.
private T ld(MemoryOrder mo = MemoryOrder.seq, T)(ref T x)
{
    return cast(T) atomicLoad!mo(*cast(shared(T)*) &x);
}
private void st(MemoryOrder mo = MemoryOrder.seq, T, V)(ref T x, V v)
{
    atomicStore!mo(*cast(shared(T)*) &x, cast(shared(T)) v);
}
private bool casInt(ref int x, int from, int to)
{
    return cas(cast(shared(int)*) &x, from, to);
}
private int addInt(ref int x, int by) { return atomicOp!"+="(*cast(shared(int)*) &x, by); }
private void fence() { atomicFence!(MemoryOrder.seq)(); }

/// Intrusive, under a spinlock. `head` is read unlocked, atomically, to skip
/// an empty queue.
private struct Fifo
{
    int lock;
    PoolNode* head, tail;
}

private void lockFifo(ref Fifo q)
{
    while (atomicExchange(cast(shared(int)*) &q.lock, 1) != 0)
        while (ld!(MemoryOrder.raw)(q.lock) != 0) pause();
}
private void unlockFifo(ref Fifo q) { st!(MemoryOrder.rel)(q.lock, 0); }

private void push(ref Fifo q, PoolNode* n)
{
    n.next = null;
    lockFifo(q);
    if (q.tail is null) st!(MemoryOrder.raw)(q.head, n);
    else q.tail.next = n;
    q.tail = n;
    unlockFifo(q);
}

private bool looksEmpty(ref Fifo q) { return ld!(MemoryOrder.raw)(q.head) is null; }

private PoolNode* pop(ref Fifo q)
{
    if (looksEmpty(q)) return null;
    lockFifo(q);
    auto n = q.head;
    if (n !is null)
    {
        st!(MemoryOrder.raw)(q.head, n.next);
        if (n.next is null) q.tail = null;
    }
    unlockFifo(q);
    return n;
}

private struct Worker
{
    Fifo local;
    Fifo pinned;        /// nodes only this worker may run; never stolen
    Condition cond;     /// sleeps here when it has no task waiting...
    int[2] bell;        /// ...or in its reactor, rung through this pipe
    bool asleep;        /// guarded by idleLk
    bool napping;       /// asleep in the reactor; idleLk
    bool waits;         /// ATOMIC: a task of this worker's waits on the reactor
    Thread thread;
}

private __gshared Worker*[] workers;
private __gshared Fifo injected;    /// sends from main, re-queued backlogs
private __gshared Mutex idleLk;
private __gshared int sleepers;     /// ATOMIC
private __gshared int gPoolBusy;    /// ATOMIC: actors not IDLE, plus workers awake
private __gshared int gPoolEpoch;   /// ATOMIC: turns begun, and nodes queued
private __gshared bool started;
private __gshared bool retiring;    /// ATOMIC: exit; the workers leave
private __gshared int nextHome;     /// ATOMIC: the next pinned actor's home

// Module variables are per thread in D.
private int meP1;                   /// this thread's worker, plus one; 0 off the pool
private PoolNode* lifoSlot;
private int lifoRun;
private int takes;
private int depth;                  /// turns running on this thread, nested ones too

/// Is this thread one of the pool's workers?
bool tuckOnPool() { return meP1 > 0; }

/// Wake `w`, asleep, the way it sleeps. Under idleLk.
private void ringOrSignal(Worker* w)
{
    w.asleep = false;
    addInt(sleepers, -1);
    if (w.napping)
    {
        ubyte b = 1;
        write(w.bell[1], &b, 1);
    }
    else w.cond.notify();
}

/// Something stealable was queued: wake one sleeping worker, if any sleeps.
private void wakeOne()
{
    fence();
    if (ld!(MemoryOrder.raw)(sleepers) == 0) return;
    idleLk.lock();
    foreach (w; workers)
        if (w.asleep) { ringOrSignal(w); break; }
    idleLk.unlock();
}

/// Wake worker `i` if it sleeps: a node only it may run was queued.
private void wakeWorker(size_t i)
{
    fence();
    if (ld!(MemoryOrder.raw)(sleepers) == 0) return;
    idleLk.lock();
    if (workers[i].asleep) ringOrSignal(workers[i]);
    idleLk.unlock();
}

private void queuePinned(PoolNode* n)
{
    push(workers[n.home - 1].pinned, n);
    wakeWorker(n.home - 1);
}

/// `n` holds QUEUED: put it where a worker finds it. A turn's own send goes to
/// the LIFO slot, so the actor it woke runs next on this warm core.
private void queue(PoolNode* n)
{
    addInt(gPoolEpoch, 1);
    if (n.home > 0) { queuePinned(n); return; }
    if (meP1 == 0) push(injected, n);
    else if (depth > 0)
    {
        auto old = lifoSlot;
        lifoSlot = n;
        if (old is null) return;        // this worker runs it next: no one to wake
        push(workers[meP1 - 1].local, old);
    }
    else push(workers[meP1 - 1].local, n);
    wakeOne();
}

/// There is mail for `n`, or something else a turn must look at. Called AFTER
/// the mail is in the mailbox. Already poked since its turn began: that turn
/// sees this mail too, so a flooded actor costs a sender one load.
void tuckPoolPoke(PoolNode* n)
{
    if (ld(n.pending) != 0) return;
    st(n.pending, 1);
    if (ld(n.state) != psIdle) return;
    if (casInt(n.state, psIdle, psQueued))
    {
        addInt(gPoolBusy, 1);
        queue(n);
    }
}

/// A new actor, queued for a first turn: a send may already wait for it.
void tuckPoolAdd(PoolNode* n)
{
    n.state = psQueued;
    addInt(gPoolBusy, 1);
    if (n.home > 0) queuePinned(n);
    else
    {
        push(injected, n);
        wakeOne();
    }
}

/// The home worker for a new pinned actor, plus one: round robin.
int tuckPoolHome()
{
    return (addInt(nextHome, 1) - 1) % cast(int) workers.length + 1;
}

/// A turn is over. Pending again? Back of the queue: the shared one (behind
/// main's sends, the `fair` spike), or a pinned node's home. Otherwise IDLE,
/// and LOOK AGAIN: a poke that read RUNNING left the waking to this turn (EV-7).
void tuckPoolEndTurn(PoolNode* n)
{
    if (ld(n.pending) != 0)
    {
        st!(MemoryOrder.rel)(n.state, psQueued);
        addInt(gPoolEpoch, 1);
        if (n.home > 0) queuePinned(n);
        else
        {
            push(injected, n);
            wakeOne();
        }
        return;
    }
    st(n.state, psIdle);
    fence();
    if (ld(n.pending) != 0 && casInt(n.state, psIdle, psQueued))
    {
        queue(n);                       // keeps this turn's count
        return;
    }
    addInt(gPoolBusy, -1);
}

private void runTurn(PoolNode* n)
{
    addInt(gPoolEpoch, 1);
    st!(MemoryOrder.raw)(n.state, psRunning);
    // Before the mailbox is looked at: a send whose mail this turn's swap
    // misses finds `pending` cleared and sets it again (tuckPoolPoke).
    st(n.pending, 0);
    ++depth;
    immutable over = n.turn(n);
    --depth;
    if (over) tuckPoolEndTurn(n);
}

private PoolNode* takeReady()
{
    auto w = workers[meP1 - 1];
    if (++takes % InjectEvery == 0)
        if (auto n = pop(injected)) return n;
    if (lifoSlot !is null)
    {
        if (++lifoRun <= LifoMax)
        {
            auto n = lifoSlot;
            lifoSlot = null;
            return n;
        }
        push(w.local, lifoSlot);        // to the back, behind the others
        lifoSlot = null;
    }
    lifoRun = 0;
    if (auto n = pop(w.pinned)) return n;
    if (auto n = pop(w.local)) return n;
    if (auto n = pop(injected)) return n;
    foreach (k; 1 .. workers.length)
        if (auto n = pop(workers[(meP1 - 1 + k) % workers.length].local)) return n;
    return null;
}

private bool anyQueued(Worker* w)
{
    if (!looksEmpty(injected) || !looksEmpty(w.pinned)) return true;
    foreach (o; workers) if (!looksEmpty(o.local)) return true;
    return false;
}

/// A worker that waits inside a turn runs another actor's turn meanwhile:
/// with one worker, the actor it waits for has no other. False off the pool,
/// too deep, or with nothing queued.
bool tuckPoolHelp()
{
    if (meP1 == 0 || depth >= PoolNestMax) return false;
    auto n = takeReady();
    if (n is null) return false;
    runTurn(n);
    return true;
}

int tuckPoolDepth() { return depth; }

/// ARM, THEN LOOK AGAIN: a pusher fences and reads the sleepers, so either it
/// sees this one asleep, or this look sees what it pushed.
private void sleepWorker(Worker* w)
{
    idleLk.lock();
    w.asleep = true;
    addInt(sleepers, 1);
    fence();
    if (anyQueued(w) || tuckHasReady() || ld(retiring))
    {
        w.asleep = false;
        addInt(sleepers, -1);
        idleLk.unlock();
        return;
    }
    immutable waits = tuckLoopWaits();
    st!(MemoryOrder.rel)(w.waits, waits);
    addInt(gPoolBusy, -1);
    if (waits)
    {
        // A task waits on a socket or timer here: sleep where it can wake us.
        // The reactor passes over the bell, which has no waiter.
        if (w.bell[1] == 0)
        {
            pipe(w.bell);
            tuckLoopAddBell(w.bell[0]);
        }
        w.napping = true;
        idleLk.unlock();
        tuckLoopPoll(-1);
        idleLk.lock();
        w.napping = false;
        if (w.asleep)                   // the reactor woke it, not a pusher
        {
            w.asleep = false;
            addInt(sleepers, -1);
        }
        else
        {
            ubyte b;
            read(w.bell[0], &b, 1);
        }
    }
    else while (w.asleep) w.cond.wait();
    addInt(gPoolBusy, 1);
    idleLk.unlock();
}

/// One worker, until exit: turns, then its own tasks (what handlers started),
/// the reactor now and then, a short spin, then sleep.
private void workerMain(int i)
{
    meP1 = i + 1;
    auto w = workers[i];
    tuckAsyncInit();
    int spin = SpinMin;
    uint steps;
    while (!ld(retiring))
    {
        if ((++steps & 63) == 0 && tuckLoopWaits()) tuckLoopPoll(0);
        if (auto n = takeReady()) { runTurn(n); continue; }
        if (tuckHasReady()) { tuckStepOne(); continue; }
        bool found = false;
        foreach (_; 0 .. spin)
        {
            pause();
            if (anyQueued(w)) { found = true; break; }
        }
        if (found)
        {
            spin = spin * 2 > SpinMax ? SpinMax : spin * 2;
            continue;
        }
        spin = spin / 2 < SpinMin ? SpinMin : spin / 2;
        if (tuckLoopWaits() && tuckLoopPoll(0)) continue;
        sleepWorker(w);
    }
}

/// Start the workers, once, before the first actor is queued. Each counts as
/// busy until it first sleeps.
void tuckPoolStart()
{
    if (started) return;
    started = true;
    idleLk = new Mutex();
    immutable long cores = sysconf(_SC_NPROCESSORS_ONLN);
    immutable n = tuckWorkers > 0 ? tuckWorkers : (cores > 0 ? cast(int) cores : 1);
    workers = new Worker*[n];
    foreach (i; 0 .. n)
    {
        workers[i] = new Worker();
        workers[i].cond = new Condition(idleLk);
    }
    addInt(gPoolBusy, n);
    foreach (i; 0 .. n)
    {
        auto t = workerThread(i);
        t.isDaemon = true;
        workers[i].thread = t;
        tuckStartDeaf(t);
    }
}

/// Apart from the loop: a delegate made in a loop body shares the frame of the
/// fn around it, so every worker would see the last `i`.
private Thread workerThread(int i) { return new Thread({ workerMain(i); }); }

int tuckPoolEpoch() { return ld!(MemoryOrder.acq)(gPoolEpoch); }

/// Nothing queued or running, every worker asleep, and none with a task
/// waiting on its reactor (unless `stop()` was called, as in thread mode).
bool tuckPoolIdle(bool stopped)
{
    if (!started) return true;
    if (ld(gPoolBusy) != 0) return false;
    if (stopped) return true;
    foreach (w; workers) if (ld!(MemoryOrder.acq)(w.waits)) return false;
    return true;
}

/// Exit: every worker leaves its loop, and is joined, before the runtime
/// unmaps the heap its condition lives in. Only after quiescence.
void tuckPoolRetire()
{
    if (!started) return;
    st(retiring, true);
    idleLk.lock();
    foreach (w; workers) if (w.asleep) ringOrSignal(w);
    idleLk.unlock();
    foreach (w; workers) w.thread.join();
}
