// compiler/tuckrt_d/tuck_coro.d
//
// The D backend's coroutine engine, mirroring compiler/tuck_coro.nim and
// compiler/tuckrt/tuck_coro.odin in the same layers: minicoro bindings,
// coroutine wrapper, scheduler.
//
// ALL THREE BACKENDS DRIVE THE SAME VENDORED C LIBRARY
// (compiler/vendor/minicoro/minicoro.h, prebuilt as minicoro.a). That is the
// portable-runtime rule in practice: a program's concurrency semantics AND
// its performance shape must not depend on which backend built it, so the
// engine is shared rather than reimplemented per target. A large behavioural
// gap between backends is a porting bug, not a language difference.
//
// Verified before this file existed: a probe drove create / resume / yield /
// status from D against this same archive, and a coroutine suspended
// mid-body and resumed correctly.
//
// Linux only, like the Odin runtime.
module tuck_coro;

import tuck_say : tuckSay;
import tuck_arena;
import tuck_sl;   // stackless frames are ready work too (#216)
import tuck_holders;   // who is connected to a resource: an actor is, while it handles
import tuck_gate;
public import tuck_gate : tuckOnActor;   // a library's calls into the app ask it
import core.stdc.stdlib : abort;
import core.sys.posix.unistd : read, write, close, pipe2, pipe;
import core.sys.posix.fcntl : fcntl, F_SETFL, O_NONBLOCK;
import core.thread : Thread;
import core.sync.mutex : Mutex;
import core.sync.condition : Condition;
import core.atomic : atomicOp, atomicLoad, atomicStore;
import core.sys.linux.epoll;
// druntime moved this module: older releases expose it as
// core.sys.linux.timerfd, newer ones as core.sys.linux.sys.timerfd. Pinning
// either spelling makes the D backend refuse to build on half the
// toolchains, and the failure reads as "unable to read module `timerfd`"
// with nothing to say which half you are on.
static if (__traits(compiles, { import core.sys.linux.sys.timerfd; }))
    import core.sys.linux.sys.timerfd;
else
    import core.sys.linux.timerfd;
import core.sys.posix.time : CLOCK_MONOTONIC, itimerspec;

// ===========================================================================
// minicoro bindings
// ===========================================================================

extern (C):

struct McoCoro;   // opaque — minicoro owns the layout

struct McoDesc
{
    void function(McoCoro*) func;
    void* user_data;
    void* alloc_cb;
    void* dealloc_cb;
    void* allocator_data;
    size_t storage_size;
    size_t coro_size;
    size_t stack_size;
}

McoDesc mco_desc_init(void function(McoCoro*) func, size_t stack_size);
int mco_create(McoCoro** out_co, McoDesc* desc);
int mco_destroy(McoCoro* co);
int mco_resume(McoCoro* co);
int mco_yield(McoCoro* co);
int mco_status(McoCoro* co);
McoCoro* mco_running();
void* mco_get_user_data(McoCoro* co);

enum MCO_SUCCESS = 0;
enum MCO_DEAD = 0;

extern (D):

/// Per-coroutine stack. minicoro is built with a raw-mmap allocator, so this
/// is a VIRTUAL reservation: only touched pages fault in. Matches
/// tuck_async.nim's TuckStackSize and the Odin runtime's, so all three have
/// the same recursion headroom.
enum TuckStackSize = 1024 * 1024;

// ===========================================================================
// Coroutine wrapper
// ===========================================================================

enum CoroutineState : ubyte
{
    Ready,      /// created but never resumed
    Running,
    Suspended,  /// yielded, waiting to be resumed
    Finished,
}

struct Coroutine
{
    McoCoro* handle;
    void delegate() entryPoint;
    CoroutineState state;
    bool ownsEntry;      /// the entry's closure frame is this coroutine's alone
    Coroutine* nextIdle; /// a library's: the next one waiting for a condition
    void* owner;         /// --actors:pool: the pinned actor whose handlers run
                         /// here, so code inside them knows whom it serves
    uint holder;         /// who runs in it (tuck_holders): its maker's, until
                         /// its task enters a holder of its own
}

// PER THREAD, not per program. Each actor runs on its own OS thread with its
// own scheduler and reactor (spec 9.1). D module-level variables are already
// thread-local BY DEFAULT — `__gshared` is what opts out — so removing it is
// what makes these per-thread. Sharing them would have each actor thread
// resuming another's coroutine.
private Coroutine* activeCoroutine;  /// null in the main context

Coroutine* running() { return activeCoroutine; }

bool inCoroutine() { return activeCoroutine !is null; }

bool isFinished(Coroutine* c)
{
    return c is null || c.state == CoroutineState.Finished;
}

private void tuckCoroFail(string what)
{
    tuckSay("tuck: ", what);
    abort();
}

/// C -> D bridge. An extern(C) function has no D context to restore (unlike
/// Odin, which must carry one), so this is simply the entry point plus the
/// finished marker.
private extern (C) void trampoline(McoCoro* mc)
{
    auto co = cast(Coroutine*) mco_get_user_data(mc);
    if (co.entryPoint !is null)
        co.entryPoint();
    co.state = CoroutineState.Finished;
}

Coroutine* newCoroutine(void delegate() fn, size_t stackSize = TuckStackSize)
{
    import core.stdc.stdlib : malloc;
    auto co = cast(Coroutine*) malloc(Coroutine.sizeof);
    if (co is null) tuckCoroFail("out of memory creating a coroutine");
    *co = Coroutine.init;
    co.entryPoint = fn;
    co.state = CoroutineState.Ready;
    co.holder = tuckHolderCur;
    // mco_desc_init fills coro_size/alignment/allocator internals that
    // mco_create validates; a hand-zeroed desc fails with INVALID_ARGUMENTS.
    auto desc = mco_desc_init(&trampoline, stackSize);
    desc.user_data = cast(void*) co;
    if (mco_create(&co.handle, &desc) != MCO_SUCCESS)
        tuckCoroFail("failed to create coroutine");
    return co;
}

/// Run a coroutine until it yields or finishes. Nested resumes are allowed:
/// the previous active coroutine is restored on the way out.
void resume(Coroutine* c)
{
    if (c is null || c.state == CoroutineState.Finished) return;
    auto prev = activeCoroutine;
    activeCoroutine = c;
    c.state = CoroutineState.Running;
    const holder = tuckHolderCur;
    tuckHolderCur = c.holder;
    mco_resume(c.handle);
    c.holder = tuckHolderCur;
    tuckHolderCur = holder;
    activeCoroutine = prev;
    if (mco_status(c.handle) == MCO_DEAD)
        c.state = CoroutineState.Finished;
    else
        c.state = CoroutineState.Suspended;
}

/// Suspend the running coroutine. Outside one this is a no-op rather than a
/// crash: `main` is not a coroutine, and a [io] call there simply proceeds.
void suspend()
{
    if (activeCoroutine is null) return;
    mco_yield(mco_running());
}

void destroyCoroutine(Coroutine* c)
{
    import core.stdc.stdlib : free;
    if (c is null) return;
    if (c.handle !is null) mco_destroy(c.handle);
    // A closure the runtime built for this coroutine alone: its frame goes
    // with it (no collector will). One a caller wrote may share a frame with
    // the rest of its function, and is not ours to free.
    if (c.ownsEntry) tuckFreeBlock(c.entryPoint.ptr);
    free(c);
}

// ===========================================================================
// Scheduler
// ===========================================================================
//
// One cooperative run queue on one thread (spec §9.4): no preemption, one
// resume per tick. Tasks and actors are both coroutines on this queue.

// The run queue is MALLOC'd, not GC memory, and this is load-bearing.
//
// D's GC scans thread stacks conservatively. A coroutine runs on a minicoro
// stack the GC was never told about, so a collection triggered from inside
// one walks a stack it does not know and crashes — observed as a segfault
// with a 0xdeaddeaddeaddead frame under gdb, at ~10k coroutines, which is
// exactly where an append reallocated and tripped a collection.
//
// Appending to a GC array from a coroutine is therefore unsafe by
// construction. A hand-managed ring avoids allocating on the coroutine
// stack path entirely. (Nim disables its stack-walker for the same reason —
// tuck_async.nim's mandatory --stackTrace:off; Odin has no GC and needs
// neither.)
private struct ReadyRing
{
    Coroutine** items;
    size_t head;   /// next to run
    size_t tail;   /// next free slot
    size_t cap;
}
mixin TuckPerSide!(ReadyRing, "ring");
private bool stopped;

private void growQueue()
{
    import core.stdc.stdlib : realloc;
    size_t newCap = ring.cap == 0 ? 64 : ring.cap * 2;
    auto p = cast(Coroutine**) realloc(ring.items,
                                       newCap * (Coroutine*).sizeof);
    if (p is null) tuckCoroFail("out of memory growing the run queue");
    ring.items = p;
    ring.cap = newCap;
}

/// Ready coroutines, plus one when stackless frames (#216) are ready: they
/// are ready work too, so every loop that waits by stepping the scheduler
/// runs them (tuck_coro.nim's runNext says why).
private size_t readyCount() { return coroCount + (tuckSlHasReady() ? 1 : 0); }
/// Ready COROUTINES alone: what the ring buffer holds.
private size_t coroCount() { return ring.tail - ring.head; }

/// Put a coroutine on the run queue.
void schedule(Coroutine* c)
{
    if (c is null || c.state == CoroutineState.Finished) return;
    if (ring.tail == ring.cap)
    {
        // Reclaim the consumed prefix before growing: a long-running program
        // would otherwise walk the buffer forever.
        if (ring.head > 0)
        {
            import core.stdc.string : memmove;
            memmove(ring.items, ring.items + ring.head,
                    coroCount * (Coroutine*).sizeof);
            ring.tail -= ring.head;
            ring.head = 0;
        }
        if (ring.tail == ring.cap) growQueue();
    }
    ring.items[ring.tail++] = c;
}

private Coroutine* takeReady()
{
    if (coroCount == 0) return null;
    return ring.items[ring.head++];
}

/// Create a coroutine for `fn` and queue it. The Tuck-facing spawn.
Coroutine* spawn(void delegate() fn)
{
    auto c = newCoroutine(fn);
    schedule(c);
    return c;
}

/// Yield to the scheduler: the current coroutine goes back on the queue and
/// suspends, so anything else ready makes progress.
void tuckYield()
{
    auto c = activeCoroutine;
    if (c is null) return;   // main context: nothing to yield to
    schedule(c);
    suspend();
}

// ===========================================================================
// Event loop / reactor  (epoll + timerfd; mirrors tuckrt/tuck_coro.odin)
// ===========================================================================
//
// druntime ships real bindings for both syscalls (core.sys.linux.epoll,
// core.sys.linux.sys.timerfd) — no foreign-C declarations needed, unlike
// Odin which hand-declares the six calls itself.
//
// The ring-buffer scheduler above never auto-requeues a coroutine that
// suspends: `tuckYield` re-schedules itself before suspending, and
// `parkCurrent` below deliberately does not, leaving the reactor as the
// only thing that puts a parked coroutine back on the queue. Odin's
// scheduler runs on a generic `queue.Queue` whose runNext always requeues
// on the way out, so it needs an explicit `parked` set to suppress that for
// an I/O-waiting coroutine. This ring buffer needs no such set — the
// "don't requeue automatically" behaviour Odin has to opt into is simply
// how this scheduler already works.

private struct IoWaiter
{
    Coroutine* coro;
    bool isTimer;
}

/// fd -> who is parked on it. A malloc'd array indexed by fd (descriptors
/// are small), not an associative array: an AA's nodes are collector memory
/// that nothing can free one by one, and the reactor inserts and removes on
/// every wait.
private struct FdTable
{
    IoWaiter* data;
    size_t cap;
    size_t count;

    IoWaiter* find(int fd)
    {
        if (fd < 0 || cast(size_t) fd >= cap || data[fd].coro is null) return null;
        return data + fd;
    }

    void set(int fd, IoWaiter w)
    {
        import core.stdc.stdlib : realloc;
        if (cast(size_t) fd >= cap)
        {
            size_t n = cap == 0 ? 64 : cap;
            while (n <= cast(size_t) fd) n *= 2;
            auto p = cast(IoWaiter*) realloc(data, n * IoWaiter.sizeof);
            if (p is null) tuckCoroFail("out of memory growing the fd table");
            tuckBytesZero(p + cap, (n - cap) * IoWaiter.sizeof);
            data = p;
            cap = n;
        }
        if (data[fd].coro is null) count++;
        data[fd] = w;
    }

    void remove(int fd)
    {
        if (find(fd) is null) return;
        data[fd] = IoWaiter.init;
        count--;
    }

    size_t length() { return count; }
}

private struct EventLoop
{
    int epfd = -1;
    FdTable waiters;
    bool inited;
}

private EventLoop gLoop;

private void initLoop()
{
    if (gLoop.inited) return;
    gLoop.epfd = epoll_create1(0);
    if (gLoop.epfd < 0) tuckCoroFail("epoll_create1 failed");
    gLoop.inited = true;
}

private void parkCurrent(int fd, bool isTimer)
{
    auto c = activeCoroutine;
    if (c is null) tuckCoroFail("cannot await outside a coroutine");
    gLoop.waiters.set(fd, IoWaiter(c, isTimer));
    suspend();
}

/// Arm a one-shot timerfd for `ms` milliseconds and register it with epoll.
/// Returns false (leaving `tfd` unset) on any syscall failure.
private bool armTimer(out int tfd, long ms)
{
    tfd = timerfd_create(CLOCK_MONOTONIC, 0);
    if (tfd < 0) return false;
    itimerspec spec;
    spec.it_value.tv_sec = cast(typeof(spec.it_value.tv_sec))(ms / 1000);
    spec.it_value.tv_nsec =
        cast(typeof(spec.it_value.tv_nsec))((ms % 1000) * 1_000_000);
    if (timerfd_settime(tfd, 0, &spec, null) != 0)
    {
        close(tfd);
        return false;
    }
    epoll_event ev;
    ev.events = EPOLLIN;
    ev.data.fd = tfd;
    if (epoll_ctl(gLoop.epfd, EPOLL_CTL_ADD, tfd, &ev) != 0)
    {
        close(tfd);
        return false;
    }
    return true;
}

/// A one-shot timerfd armed for `ms`, NOT registered with epoll: the demo
/// source `openSource` hands out. Readable once the deadline passes, with no
/// helper coroutine to hold `tuckRun` open (A16). -1 on any syscall failure.
int tuckTimerSource(long ms)
{
    int tfd = timerfd_create(CLOCK_MONOTONIC, 0);
    if (tfd < 0) return -1;
    itimerspec spec;
    spec.it_value.tv_sec = cast(typeof(spec.it_value.tv_sec))(ms / 1000);
    // an all-zero it_value DISARMS a timerfd; `ms: 0` means "ready now"
    spec.it_value.tv_nsec = cast(typeof(spec.it_value.tv_nsec))(
        ms <= 0 ? 1 : (ms % 1000) * 1_000_000);
    if (timerfd_settime(tfd, 0, &spec, null) != 0)
    {
        close(tfd);
        return -1;
    }
    return tfd;
}

private bool watchFd(int fd, bool write_)
{
    epoll_event ev;
    ev.events = write_ ? EPOLLOUT : EPOLLIN;
    ev.data.fd = fd;
    return epoll_ctl(gLoop.epfd, EPOLL_CTL_ADD, fd, &ev) == 0;
}

private void unwatch(int fd, bool isTimer)
{
    epoll_ctl(gLoop.epfd, EPOLL_CTL_DEL, fd, null);
    gLoop.waiters.remove(fd);
    if (isTimer) close(fd);
}

/// A WAIT ON A DESCRIPTOR, marked on the waiting stack. A close by this thread marks
/// each wait on that number and wakes it: the kernel tells epoll nothing of a close.
/// What was woken asks its own mark and leaves the number alone, which may be
/// another connection's by then.
private struct FdWait
{
    int fd;
    bool closed;
    FdWait* prev, next;
}

private FdWait*[64] fdWaits;        // by the number's low bits

private void beginWait(FdWait* w, int fd)
{
    w.fd = fd;
    auto head = &fdWaits[fd & 63];
    w.next = *head;
    if (w.next !is null) w.next.prev = w;
    *head = w;
}

private void endWait(FdWait* w)
{
    if (w.next !is null) w.next.prev = w.prev;
    if (w.prev !is null) w.prev.next = w.next;
    else fdWaits[w.fd & 63] = w.next;
}

/// Closes `fd`, and wakes who waits on it in this thread.
void tuckCloseFd(long fd)
{
    immutable ifd = cast(int) fd;
    bool waited;
    for (auto w = fdWaits[ifd & 63]; w !is null; w = w.next)
        if (w.fd == ifd) w.closed = waited = true;
    if (waited && gLoop.inited)
    {
        auto parked = gLoop.waiters.find(ifd);
        auto c = parked is null ? null : parked.coro;
        unwatch(ifd, false);
        if (c !is null) schedule(c);
    }
    close(ifd);
}

/// An [io] call may be made from any fn that declares the effect, not only a
/// task (ruled 2026-10-22). Main is not a coroutine and cannot park, so it
/// LENDS its thread to the scheduler — ready tasks, the reactor, timers —
/// until its own `fd` is ready (true) or `timeoutMs` passes (false; negative:
/// never), the way awaitResult waits for a task. Written out the same in
/// tuck_async.nim, which explains it.
private bool tuckLendUntil(int fd, bool write, long timeoutMs, FdWait* w = null)
{
    import core.sys.posix.poll : pollfd, poll, POLLIN, POLLOUT;
    import core.time : MonoTime;
    static if (tuckLib)
    {
        if (tuckInLibrary)
        {
            if (tuckSlDriving > 0) tuckSlCannotPark();
            return waitOutside(fd, write, timeoutMs);
        }
    }
    initLoop();
    immutable start = MonoTime.currTime;
    pollfd pfd = pollfd(fd, write ? POLLOUT : POLLIN, 0);
    for (;;)
    {
        if (w !is null && w.closed) return true;
        pfd.revents = 0;
        if (poll(&pfd, 1, 0) > 0) return true;
        immutable spent = (MonoTime.currTime - start).total!"msecs";
        if (timeoutMs >= 0 && spent >= timeoutMs) return false;
        // A stackless frame cannot lend the thread (tuck_async.nim says why).
        if (tuckSlDriving > 0) tuckSlCannotPark();
        if (readyCount > 0) { stepOne(); continue; }
        if (gLoop.waiters.count == 0)
        {
            // Nothing else can make progress: just wait on the fd itself.
            pfd.revents = 0;
            aboutToSleep();
            immutable left = timeoutMs < 0 ? -1 : cast(int)(timeoutMs - spent);
            return poll(&pfd, 1, left) > 0;
        }
        runOnce(1);
    }
}

/// Would a read of `fd` find something, or its end, without waiting?
bool tuckReadyNow(long fd)
{
    import core.sys.posix.poll : poll, pollfd, POLLIN;
    auto p = pollfd(cast(int) fd, POLLIN);
    return poll(&p, 1, 0) > 0;
}

/// Suspend until `fd` is readable. False: it was closed meanwhile.
bool tuckAwaitRead(long fd) { return awaitFd(cast(int) fd, false); }

bool tuckAwaitWrite(long fd) { return awaitFd(cast(int) fd, true); }

private bool awaitFd(int fd, bool write)
{
    initLoop();
    FdWait w;
    beginWait(&w, fd);
    scope (exit) endWait(&w);
    if (activeCoroutine is null) tuckLendUntil(fd, write, -1, &w);
    else if (watchFd(fd, write))
    {
        parkCurrent(fd, false);
        if (!w.closed) unwatch(fd, false);
    }
    return !w.closed;
}

/// Cooperative sleep: suspend this coroutine for `ms`, driven by the reactor.
/// None at all is no wait.
void tuckSleep(long ms)
{
    if (ms <= 0) return;
    initLoop();
    if (activeCoroutine is null) { tuckLendUntil(-1, false, ms); return; }
    int tfd;
    if (!armTimer(tfd, ms)) return;
    parkCurrent(tfd, true);
    unwatch(tfd, true);
}

/// Suspend until `fd` is readable OR timeoutMs elapses. Returns true if
/// readable, false if it timed out — the operation-timeout primitive
/// (spec §9.3). Whichever side loses the race is torn down here; leaving it
/// registered would later wake a coroutine that has moved on.
bool tuckAwaitReadOrTimeout(long fd, long timeoutMs)
{
    bool closed;
    return tuckAwaitReadWithin(fd, timeoutMs, closed);
}

/// The same, and whether `fd` was closed meanwhile, which ends the wait too.
bool tuckAwaitReadWithin(long fd, long timeoutMs, out bool closed)
{
    if (tuckReadyNow(fd)) return true;
    initLoop();
    auto rfd = cast(int) fd;
    FdWait w;
    beginWait(&w, rfd);
    scope (exit) { endWait(&w); closed = w.closed; }
    if (activeCoroutine is null) return tuckLendUntil(rfd, false, timeoutMs, &w);
    if (!watchFd(rfd, false)) return false;
    int tfd;
    if (!armTimer(tfd, timeoutMs))
    {
        unwatch(rfd, false);
        return false;
    }

    auto c = activeCoroutine;
    if (c is null) tuckCoroFail("cannot await outside a coroutine");
    gLoop.waiters.set(rfd, IoWaiter(c, false));
    gLoop.waiters.set(tfd, IoWaiter(c, true));
    suspend();

    // Exactly one side fired and was removed by runOnce; whichever is still
    // registered lost the race.
    bool readable = w.closed || gLoop.waiters.find(rfd) is null;
    if (!w.closed) unwatch(rfd, false);
    unwatch(tfd, true);
    return readable;
}

/// A thread that sleeps holds no staged message: what it waits for may depend
/// on one of them, sent by a task it ran since it last looked (A354).
private void aboutToSleep()
{
    static if (tuckBatchMode) tuckFlushStaged();
}

/// Process one batch of events. Returns true if anything was resumed.
private bool runOnce(int timeoutMs = 100)
{
    initLoop();
    if (timeoutMs != 0) aboutToSleep();
    epoll_event[64] events;
    // A library's thread: the callers have the gate while it sleeps.
    static if (tuckLib) if (timeoutMs != 0 && tuckInLibrary) tuck_gate_sleep();
    int n = epoll_wait(gLoop.epfd, events.ptr, 64, timeoutMs);
    static if (tuckLib) if (timeoutMs != 0 && tuckInLibrary) tuck_gate_woke();
    if (n <= 0) return false;

    // A read racing a timeout can land BOTH sides in one batch, so a
    // coroutine already resumed in this pass must not be queued twice.
    Coroutine*[64] resumed;          // at most one per event in this batch
    size_t nresumed = 0;
    foreach (i; 0 .. n)
    {
        int fd = events[i].data.fd;
        auto wp = gLoop.waiters.find(fd);
        if (wp is null) continue;
        auto w = *wp;
        gLoop.waiters.remove(fd);
        bool seen = false;
        foreach (r; resumed[0 .. nresumed]) if (r is w.coro) seen = true;
        if (!seen)
        {
            resumed[nresumed++] = w.coro;
            schedule(w.coro);
        }
    }
    return true;
}

/// Run one coroutine off the ready queue, reaping it if it finished.
private enum LookEvery = 64;
private int sinceLook;              // since this thread looked at its reactor
private bool framed;            // the last step was a frame's

/// Counts a statement that may wait. True: the one running has had its turn.
private bool takesTurn()
{
    if (!tuckTurnOver()) return false;
    sinceLook = LookEvery;          // a long one: see what came meanwhile
    return true;
}

/// Ahead of a statement that may wait, in code on a stack of its own (turns.nim).
void tuckTurn()
{
    if (activeCoroutine !is null && takesTurn()) tuckYield();
}

/// Frames and coroutines go by turns, and the reactor is looked at now and then:
/// work that is always ready kept the rest from ever running (#360).
private void stepOne()
{
    if (++sinceLook >= LookEvery)
    {
        sinceLook = 0;
        if (gLoop.inited && gLoop.waiters.length > 0) runOnce(0);
    }
    framed = !(framed && coroCount > 0) && tuckSlRunOne();
    if (framed) return;
    // Another worker took the frame that made this one look ready (#222).
    if (coroCount == 0) return;
    auto c = takeReady();
    static if (tuckLib) if (tuckInLibrary) tuck_gate_touch();
    tuckCalls = 0;
    resume(c);
    if (c.state == CoroutineState.Finished) destroyCoroutine(c);
}

/// Run until nothing is ready AND nothing is waiting on the reactor.
void tuckRun()
{
    initLoop();
    for (;;)
    {
        runHere();
        // Main's tasks on the workers: theirs to finish, main's to wait for.
        static if (tuckPool) if (gMainSpreads && mainLooksAgain()) continue;
        // With no actor, nothing after this retires the workers, and exit
        // unmaps the heap they run in (A394): retire them now.
        static if (tuckPool) if (gMainSpreads && gSlotsLock is null) tuckPoolRetire();
        return;
    }
}

/// Before main runs, when none of its tasks reaches memory of main's thread:
/// they spread over the workers, as a handler's do. Built without the pool,
/// they take turns on main's thread, as before.
void tuckSpreadMain() { static if (tuckPool) tuckPoolSpreadMain(); }

static if (tuckPool)
{
    private int mainSpins;

    /// Main waits while its tasks run on the workers: true while one may
    /// still finish, running, queued or waiting on a worker's reactor. It
    /// spins a while, then sleeps a millisecond in its own reactor at a time,
    /// where its own waits are served meanwhile. The queues FIRST: a worker
    /// woken for a frame counts itself busy only once it is up, and one that
    /// took a frame already does.
    private bool mainLooksAgain()
    {
        if (!tuckSlAny() && tuckPoolIdle(gStopped)) return false;
        if (++mainSpins < 256) { import core.atomic : pause; pause(); }
        else { mainSpins = 0; runOnce(1); }
        return true;
    }
}

private void runHere()
{
    stopped = false;
    while (!stopped)
    {
        while (readyCount > 0) stepOne();
        // Checked AFTER the drain so a coroutine that called stop() in this
        // pass is honoured immediately, rather than after another 100ms
        // parked in epoll_wait.
        if (stopped) break;
        if (gLoop.waiters.length == 0 && readyCount == 0) break;
        runOnce(100);
    }
}

private __gshared bool gStopped;
    /// `stop()` was called: tasks that still wait do not hold up the exit

void tuckStop() { stopped = true; gStopped = true; }

private __gshared bool signalsAwaited;

/// The program takes signals as values (`sys::watchSignal`): emitted at the top
/// of its entry, before any thread is started.
void tuckAwaitSignals() { signalsAwaited = true; }

/// Start `t`. The kernel gives a signal to any thread that does not block it,
/// and there it would end the process: so in such a program `t` blocks them
/// (A352), all but those a fault raises. The real-time ones stay druntime's.
private void startDeaf(Thread t)
{
    import core.sys.posix.signal;
    if (!signalsAwaited) { t.start(); return; }
    sigset_t all, had;
    sigemptyset(&all);
    foreach (n; 1 .. 32)
        if (n != SIGSEGV && n != SIGBUS && n != SIGFPE && n != SIGILL && n != SIGTRAP && n != SIGABRT)
            sigaddset(&all, n);
    pthread_sigmask(SIG_BLOCK, &all, &had);
    t.start();
    pthread_sigmask(SIG_SETMASK, &had, null);
}

// What tuck_pool.d needs of this thread's scheduler and reactor.
bool tuckLoopWaits() { return gLoop.inited && gLoop.waiters.length > 0; }
bool tuckLoopPoll(int timeoutMs) { return runOnce(timeoutMs); }
bool tuckHasReady() { return readyCount > 0; }
void tuckStepOne() { stepOne(); }
void tuckStartDeaf(Thread t) { startDeaf(t); }
/// A bell: the reactor wakes on it, and passes over it, as it has no waiter.
void tuckLoopAddBell(int fd)
{
    initLoop();
    epoll_event ev;
    ev.events = EPOLLIN;
    ev.data.fd = fd;
    epoll_ctl(gLoop.epfd, EPOLL_CTL_ADD, fd, &ev);
}

void tuckAsyncInit()
{
    ring.head = 0;
    ring.tail = 0;
    stopped = false;
    initLoop();
}

/// Fire-and-forget: schedule a task, do not wait for it (spec §9.2).
void tuckSpawn(void delegate() fn) { cast(void) spawn(fn); }

/// Append to a runtime-owned array, freeing the block growth leaves behind.
private void tuckPushPtr(T)(ref T[] xs, T v)
{
    auto old = xs.ptr;
    xs ~= v;
    if (old !is null && xs.ptr !is old) tuckFreeBlock(cast(void*) old);
}

/// Spawn a closure THIS RUNTIME made, which nothing else shares: the frame
/// is freed when the coroutine is.
void tuckSpawnOwned(void delegate() fn) { spawn(fn).ownsEntry = true; }

/// Spawn `fn(args)`. The arguments are bound NOW, at the call (as on Odin),
/// into the one closure the runtime owns, rather than read later through a
/// frame shared with the caller's function.
void tuckSpawnJob(F, Args...)(F fn, Args args)
{
    tuckSpawnOwned({ cast(void) fn(args); });
}

// ===========================================================================
// The offload seam  (mirrors tuckrt/tuck_coro.odin's tuckSubmitBlocking)
// ===========================================================================
//
// A blocking operation cannot be made to yield: a regular file is always
// "ready" to epoll, so the reactor is structurally incapable of awaiting one.
// The work runs on a worker thread and signals completion by writing one byte
// to a pipe the reactor already watches, which resumes the parked coroutine.
//
// `fn`/`arg` are a raw C-style callback, not a delegate: `arg` is a caller-
// owned MALLOC'd request (see tuck_rt.d's FileReq), never a GC pointer whose
// only live reference sits on the calling coroutine's minicoro stack — that
// stack is not GC-scanned (same reason the ready queue above is malloc'd,
// not a GC array), so nothing here may hand the worker a bare `new`'d
// object and expect it to survive a collection while the coroutine is
// parked. The worker thread ITSELF is safe to allocate GC memory on (D's
// Thread registers with the collector), but the boundary crossing is not.
alias BlockingFn = void function(void*);

private struct BlockingReq
{
    BlockingFn fn;
    void* arg;
    int doneFd;
}

private __gshared bool gBlockingStarted;
private __gshared int[2] gReqPipe;

private void blockingWorker()
{
    while (true)
    {
        BlockingReq req;
        auto buf = (cast(ubyte*)&req)[0 .. BlockingReq.sizeof];
        auto n = read(gReqPipe[0], buf.ptr, buf.length);
        if (n != cast(ptrdiff_t) buf.length) break;
        req.fn(req.arg);
        ubyte[1] b = [1];
        write(req.doneFd, b.ptr, 1);
        close(req.doneFd);
    }
}

private void ensureBlockingThread()
{
    // Started on first use: a program that never blocks never pays for a
    // thread. One worker, process lifetime, never joined — it parks in
    // read() on the request pipe when idle. `isDaemon` so it never keeps
    // the process alive on its own.
    if (gBlockingStarted) return;
    int[2] fds;
    if (pipe2(fds, 0) != 0) return;
    gReqPipe = fds;
    import core.thread : Thread;
    auto th = new Thread(&blockingWorker);
    th.isDaemon = true;
    startDeaf(th);
    gBlockingStarted = true;
}

/// Run `fn(arg)` off the scheduler thread and SUSPEND this coroutine until it
/// finishes. The scheduler, the reactor, every actor and every timer keep
/// running meanwhile.
///
/// Called outside a coroutine this runs inline: there is nothing to yield to,
/// and parking would deadlock.
void tuckSubmitBlocking(BlockingFn fn, void* arg)
{
    if (activeCoroutine is null)
    {
        static if (tuckLib) if (tuckInLibrary) tuckLibLeave();   // the caller's own thread blocks
        fn(arg);
        static if (tuckLib) if (tuckInLibrary) tuckLibEnter();
        return;
    }
    initLoop();
    ensureBlockingThread();
    if (!gBlockingStarted)
    {
        fn(arg);   // no worker: better inline than not at all
        return;
    }
    int[2] done;
    if (pipe2(done, 0) != 0)
    {
        fn(arg);
        return;
    }
    auto req = BlockingReq(fn, arg, done[1]);
    auto buf = (cast(ubyte*)&req)[0 .. BlockingReq.sizeof];
    write(gReqPipe[1], buf.ptr, buf.length);
    tuckAwaitRead(done[0]);   // the reactor resumes us when the byte lands
    ubyte[1] b;
    read(done[0], b.ptr, 1);
    close(done[0]);
}

// ===========================================================================
// Task results
// ===========================================================================
//
// Calling a task SCHEDULES it; binding its result AWAITS completion, and at
// the call site that reads exactly like a synchronous call (spec §9.2).

/// One task's result slot.
final class TuckAsyncResult(T)
{
    T value;
    bool done;
}

TuckAsyncResult!T newAsyncResult(T)()
{
    return new TuckAsyncResult!T();
}

/// Schedule `fn`, storing its result in `slot` when it finishes.
void spawnResult(T, F, Args...)(TuckAsyncResult!T slot, F fn, Args args)
{
    tuckSpawnOwned({
        slot.value = fn(args);
        slot.done = true;
    });
}

/// Wait for a task's result.
///
/// Inside a coroutine: yield until it lands, so everything else keeps
/// running. In the MAIN context there is nothing to yield to, so drive the
/// scheduler directly — `main` is a plain fn, not a coroutine, and this is
/// what lets a task's result be bound there at all. Mirrors
/// tuck_async.nim's awaitResult.
/// A fn that is not a frame (main) awaiting a stackless task (#216): lend
/// the thread to the scheduler — frames, coroutines (the helper stacks of
/// statements that wait) and the reactor — until the slot is done.
T tuckSlAwaitMain(T)(TuckSlot!T* s)
{
    initLoop();
    static if (tuckLib) if (tuckInLibrary) while (!tuckSlDoneYet(s)) tuckGiveWay();
    while (!tuckSlDoneYet(s))
    {
        static if (tuckPool)
        {
            // A pinned actor's handler: its worker runs the task between its
            // looks. On a worker, a task in flight elsewhere is no deadlock.
            if (inCoroutine()) { tuckYield(); continue; }
        }
        if (readyCount > 0) { stepOne(); continue; }
        static if (tuckPool)
        {
            if (tuckOnPool())
            {
                if (!tuckPoolHelp()) { import core.atomic : pause; pause(); }
                continue;
            }
            if (gMainSpreads && mainLooksAgain()) continue;
        }
        if (gLoop.waiters.count == 0)
        {
            if (tuckSlDoneYet(s)) break;   // it ended while the workers were looked at
            tuckSay("tuck: deadlock — an awaited task can never finish (stackless)");
            abort();
        }
        runOnce(1);
    }
    return s.value;
}

T awaitResult(T)(TuckAsyncResult!T slot)
{
    while (!slot.done)
    {
        if (tuckInLibrary) tuckGiveWay();
        else if (inCoroutine())
            tuckYield();
        else
        {
            // the reactor on every step: a task awaiting its child yields in
            // a loop, so something is always ready (audit C14)
            const ran = readyCount > 0;
            if (ran) stepOne();
            runOnce(ran ? 0 : 1);
        }
    }
    auto v = slot.value;
    tuckFreeBlock(cast(void*) slot);     // the slot was this await's alone
    return v;
}

// ===========================================================================
// Actors
// ===========================================================================
//
// An actor here is NOT an Erlang process. It is a SINGLETON SERVICE: one per
// declared type, no construction and no reference, registered automatically
// and alive for the whole program — it exits when the program does. It owns
// its state and drains a mailbox; `send` is fire-and-forget with no reply
// channel, and a caller that wants a value polls a public field through
// waitUntil.

/// Drain my mailbox; did I do any work?
///
/// A FUNCTION pointer, not a delegate: an actor is a singleton, so its drain
/// is a free function over the module-level instance and captures nothing.
/// D distinguishes the two types, and the emitted `&drain_X` is the former.
alias DrainProc = bool function();

// ONE OS THREAD PER ACTOR (ruled 2026-09-18) — the Nim twin carries the full
// reasoning. An actor is a daemon, and a daemon that only runs when main
// happens to yield is not one: a program with no wait never delivered a
// message at all (#8).

private struct Waiter
{
    bool function() pred;
    int doneFd;          /// one byte written when the predicate holds
}

/// `--actors:single` (`-version=TuckActorsSingle`; tuck_async.nim's
/// TuckActorsSingle explains the trade): every actor runs on main's thread —
/// a coroutine, or a FRAME when its handlers wait only on mailboxes (#216) —
/// so a send is a push and a wake is a queue append, with no thread, condvar
/// or futex anywhere.
version (TuckActorsSingle) private enum tuckSingle = true;
else private enum tuckSingle = false;

/// `--actors:pool` (`-version=TuckActorsPool`, #222): actors run in turns on
/// N worker threads (tuck_pool.d); one whose handlers can pause is pinned to
/// one of them, in a coroutine.
version (TuckActorsPool)
{
    private enum tuckPool = true;
    import tuck_pool;
}
else
{
    private enum tuckPool = false;
    private struct PoolNode {}
}

private struct ActorSlot
{
    TuckFrameHdr frame;   /// FIRST, so a frame actor's slot IS its frame
    uint holder;          /// the actor as a holder of resources, once it has one
    Coroutine* co;        /// single mode: the actor's coroutine (null: a frame)
    bool queued;          /// single mode: queued already, so a send does not queue it twice
    bool pooled;          /// --actors:pool: it runs in turns on the workers,
    PoolNode node;        /// and `node` is all of its scheduling state
    DrainProc drain;
    Mutex lock;
    Condition cond;
    bool pending;
    bool working;
    shared bool parked;   /// asleep on `cond`. Read WITHOUT the lock: it is
                          /// the whole fast path of a send, so it must be
                          /// per-actor rather than a global anything.
    bool retiring;        /// set once, at exit: leave the loop, do not park
    Thread thread;        /// kept so the exit drain can join it
    Waiter*[] waiters;    /// predicates handed over; guarded by `lock`
    Waiter*[] testing;    /// those taken up; the actor's thread only
    // A predicate may read SEVERAL actors (#221). It runs on the one it was
    // handed to, so the others tell that one when they change.
    string name;          /// when some predicate reads this actor
    ActorSlot*[] watchers;/// who to wake after each message, one entry per
                          /// wait; guarded by gSlotsLock
    bool watchNew;        /// one came since the last pass; gSlotsLock
    // What its handlers started runs here too (#339), and while such a task
    // waits, so must the actor: for the reactor, where `bell` wakes it.
    bool napping;         /// asleep in the reactor, not on `cond`; `lock`
    bool hasTasks;        /// some task waits, as of the last park; `lock`
    int[2] bell;          /// a pipe, made for the first nap
    // The liveness channel (`Actor.pingUs` / `Actor.alive`). NOT a message: a
    // probe is a word in the slot, so it passes whatever waits in the mailbox
    // and runs no handler.
    shared long probe;    /// last probe id handed out; clients fetch-add it
    long answered;        /// the actor's own copy of the last id it answered,
                          /// so the per-message check is one load, one compare
    shared long ackId;    /// `answered`, published for the clients
    shared long ackAt;    /// the ACTOR'S clock (ns) at that answer; read only
                          /// to answer, never on the message path
    shared(ActorAsk*) asks; /// the reads waiting for an answer (tuckAsk),
                          /// newest first. Clients push, the actor takes all.
}

/// One read of an actor's field from outside it, on the reader's stack until
/// `done`.
struct ActorAsk
{
    shared(ActorAsk)* next;
    void function(void* ask) run;   /// make the copy
    shared bool done;               /// the last thing the actor writes here
}

/// Free the block a slice owns. A small array keeps its length byte at the
/// END of its block, so the slice starts at the block; one over 2 KB keeps a
/// 16-byte header in FRONT, so the slice starts 16 bytes in, and freeing that
/// pointer is silently ignored (the allocator wants the base). Any other
/// pointer is an interior slice, a literal or the stack, and is left alone.
void tuckFreeBlock(void* p) {
    import core.memory : GC;
    if (p is null) return;
    if (tuckArenaFree(p)) return;
    auto info = GC.query(p);
    if (info.base is null) return;
    if (p is info.base || (info.size > 2048 && p is info.base + 16))
        GC.free(info.base);
}

private __gshared ActorSlot*[] gActorSlots;  /// SHARED: tuckDrainActors has
private __gshared Mutex gSlotsLock;          /// to reach every actor at exit

/// How far an idle actor re-checks its mailbox before parking. Adaptive,
/// because a fixed budget is two bets on two workloads and cannot win both:
/// spinning always pays for a saturated actor and never for an idle one.
/// Measured on the Nim runtime, 8 light actors: a fixed 2000-iteration spin
/// burned 1.38 cores against 0.37 for parking at once. Doubled on a hit,
/// halved on a park, floored low enough to be noise.
private enum ActorSpinMax = 4096;
private enum ActorSpinMin = 16;

private ActorSlot* gMySlot;                  /// per thread: the slot it serves
private bool gHandling;                      /// per thread: in one of its handlers?
    /// A task it started may wait for room in its mailbox; the handler, which
    /// would make the room, may not.

/// The actor the running code serves. Under pool, a pinned actor's handlers
/// run in a coroutine of its own, which its worker resumes between other
/// actors' turns: the coroutine names its actor.
private ActorSlot* servedSlot()
{
    static if (tuckPool)
        if (activeCoroutine !is null && activeCoroutine.owner !is null)
            return cast(ActorSlot*) activeCoroutine.owner;
    return gMySlot;
}

private void checkWaiters(ActorSlot* slot)
{
    // Evaluate every registered predicate and wake whoever is satisfied.
    // ALWAYS on the actor's own thread, where the state is settled.
    // The length check first is the "free when unused" property.
    if (slot.waiters.length > 0)
    {
        slot.lock.lock();
        foreach (w; slot.waiters) tuckPushPtr(slot.testing, w);
        tuckFreeBlock(cast(void*) slot.waiters.ptr);
        slot.waiters = null;
        slot.lock.unlock();
    }
    if (slot.testing.length == 0) return;
    // Compacted IN PLACE, and `woken` allocated only when somebody wakes:
    // this runs after every message, and with no collector a fresh array
    // per call is a leak per message.
    //
    // The predicates run with no lock held: one may read another actor's
    // text and wait for it (tuckAsk), and that actor may be taking this lock
    // to say that it changed (wakeWatchers).
    Waiter*[] woken;
    size_t kept = 0;
    foreach (w; slot.testing)
    {
        if (w.pred()) woken ~= w;
        else slot.testing[kept++] = w;
    }
    if (woken.length == 0) return;
    if (kept == 0)
    {
        tuckFreeBlock(cast(void*) slot.testing.ptr);   // nobody left waiting
        slot.testing = null;
    }
    else slot.testing = slot.testing[0 .. kept];
    // Outside the lock: the waiter wakes at once and must not contend for a
    // lock it is about to stop caring about.
    foreach (w; woken)
    {
        ubyte b = 1;
        immutable fd = w.doneFd;       // the waiter frees `w` once it wakes
        write(fd, &b, 1);
        close(fd);
    }
    tellLibrary();
    tuckFreeBlock(cast(void*) woken.ptr);
}

/// What this actor just did, a thread inside the library may be waiting for.
private void tellLibrary()
{
    static if (tuckLib && !tuckSingle) tuck_gate_changed();
}
private shared bool gRoomWanted;   /// one there waits for room in some mailbox
private void tellOfRoom()
{
    import core.atomic : MemoryOrder, atomicExchange;
    static if (tuckLib && !tuckSingle)
        if (atomicLoad!(MemoryOrder.raw)(gRoomWanted) && atomicExchange(&gRoomWanted, false))
            tellLibrary();
}

/// Wake an actor whose lock the caller holds, from whichever sleep it is in.
private void wakeHeld(ActorSlot* slot)
{
    slot.pending = true;
    if (!slot.napping) { slot.cond.notify(); return; }
    slot.napping = false;        // one ring a nap
    ubyte b = 1;
    write(slot.bell[1], &b, 1);
}

private void wakeActor(ActorSlot* slot)
{
    static if (tuckPool) if (slot.pooled) { tuckPoolPoke(&slot.node); return; }
    slot.lock.lock();
    wakeHeld(slot);
    slot.lock.unlock();
}

/// This actor's state changed, and a predicate handed to another actor reads
/// it: have that actor test the predicate again. The lock taken here is what
/// makes the change visible to it, so whichever actor changes last, a test
/// that sees every change follows. Nobody watching costs one compare.
private void wakeWatchers(ActorSlot* slot)
{
    if (slot.watchers.length == 0) return;
    gSlotsLock.lock();
    slot.watchNew = false;
    foreach (home; slot.watchers) wakeActor(home);
    gSlotsLock.unlock();
}

/// Does a predicate reading the actors `names` read this one? `*` is a
/// predicate the compiler could not see into: it may read any.
private bool isWatched(ActorSlot* slot, scope const(string)[] names)
{
    foreach (n; names) if (n == "*" || n == slot.name) return true;
    return false;
}

/// Register `home` with every other actor its new predicate reads. Each then
/// makes one pass, so a change made meanwhile counts.
private void watchOthers(ActorSlot* home, scope const(string)[] names)
{
    if (names.length == 0) return;
    gSlotsLock.lock();
    foreach (s; gActorSlots)
    {
        if (s is home || !isWatched(s, names)) continue;
        tuckPushPtr(s.watchers, home);
        s.watchNew = true;
        wakeActor(s);
    }
    gSlotsLock.unlock();
}

/// The wait is over: take back the entries watchOthers made, one each.
private void unwatchOthers(ActorSlot* home, scope const(string)[] names)
{
    if (names.length == 0) return;
    gSlotsLock.lock();
    foreach (s; gActorSlots)
    {
        if (s is home || !isWatched(s, names)) continue;
        foreach (i, w; s.watchers)
        {
            if (w !is home) continue;
            s.watchers[i] = s.watchers[$ - 1];
            s.watchers = s.watchers[0 .. $ - 1];
            break;
        }
    }
    gSlotsLock.unlock();
}

private long nowNs()
{
    import core.time : MonoTime, convClockFreq;
    return convClockFreq(MonoTime.currTime.ticks, MonoTime.ticksPerSecond,
                         1_000_000_000L);
}

/// Reply to a pending ping on the actor's own thread, at a message boundary.
/// Nobody pinging costs one load and one compare; the clock is read only to
/// answer.
private void answerProbe(ActorSlot* slot)
{
    import core.atomic : MemoryOrder;
    immutable p = atomicLoad!(MemoryOrder.raw)(slot.probe);
    if (p == slot.answered) return;
    slot.answered = p;
    atomicStore!(MemoryOrder.raw)(slot.ackAt, nowNs());
    atomicStore!(MemoryOrder.rel)(slot.ackId, p);
    tellLibrary();
}

/// Make the copies other threads wait for (tuckAsk), on the actor's own thread,
/// where no handler can be half-way through a change. Nobody asking costs one
/// load.
private void answerAsks(ActorSlot* slot)
{
    import core.atomic : MemoryOrder, atomicExchange;
    if (atomicLoad!(MemoryOrder.raw)(slot.asks) is null) return;
    auto ask = cast(ActorAsk*) atomicExchange(&slot.asks, cast(shared(ActorAsk)*) null);
    while (ask !is null)
    {
        auto next = cast(ActorAsk*) ask.next;   // the reader may be gone once `done` is set
        ask.run(ask);
        atomicStore!(MemoryOrder.rel)(ask.done, true);
        ask = next;
    }
    tellLibrary();
}

static if (tuckPool)
    private ActorSlot*[PoolNestMax + 1] gTurnSlots;
        /// per thread: the actors whose turns run on this worker, outermost
        /// first: one that waits may have run others' meanwhile (tuckPoolHelp)

/// An actor that waits for another one still answers reads of its own fields,
/// so two actors that read each other both finish. On a worker, so does every
/// actor whose turn it is in the middle of.
private void answerWhileWaiting()
{
    static if (tuckPool)
        foreach (s; gTurnSlots[0 .. tuckPoolDepth()]) answerAsks(s);
    static if (!tuckSingle)
        if (auto mine = servedSlot()) answerAsks(mine);
}

/// A wait on a worker: run another actor's turn meanwhile. False elsewhere.
private bool helpOnPool()
{
    static if (tuckPool) return tuckPoolHelp();
    else return false;
}

/// Emitted in the drain loop after each handled message, so a predicate sees
/// the EXACT moment it becomes true rather than once per batch. A pending ping
/// is answered at the same boundary.
void tuckCheckWaiters()
{
    if (auto mine = servedSlot())
    {
        answerProbe(mine);
        answerAsks(mine);
        checkWaiters(mine);
        wakeWatchers(mine);
        tellOfRoom();
    }
}

/// Handle what is in the mailbox; false when it was empty.
private bool handleMail(ActorSlot* slot)
{
    gHandling = true;
    scope (exit) gHandling = false;
    return drainHeld(slot);
}

/// One drain of the mailbox, run as the actor: its handlers hold what they use
/// as one lasting holder (tuck_holders).
private bool drainHeld(ActorSlot* slot)
{
    if (slot.holder == 0) slot.holder = tuckHolderNew();
    const prev = tuckHolderCur;
    tuckHolderCur = slot.holder;
    scope (exit) tuckHolderCur = prev;
    return slot.drain();
}

/// One step of what this actor's handlers started; false when nothing can run
/// now. The reactor gets a look in even if something always can.
private bool runTask(ref uint steps)
{
    if (gLoop.waiters.length > 0 && (++steps & 63) == 0) runOnce(0);
    if (readyCount == 0) return false;
    stepOne();
    return true;
}

/// Sleep until a socket or timer that a task waits for, or the bell. Called and
/// left with the slot's lock held.
private void napInReactor(ActorSlot* slot)
{
    if (slot.bell[1] == 0)
    {
        pipe(slot.bell);
        epoll_event ev;
        ev.events = EPOLLIN;
        ev.data.fd = slot.bell[0];
        epoll_ctl(gLoop.epfd, EPOLL_CTL_ADD, slot.bell[0], &ev);
    }
    slot.napping = true;
    slot.lock.unlock();
    runOnce(-1);
    slot.lock.lock();
    if (slot.napping) { slot.napping = false; return; }
    ubyte b;
    read(slot.bell[0], &b, 1);
}

private void actorMain(ActorSlot* slot)
{
    static if (tuckLib && !tuckSingle) tuckOnActor = true;
    tuckAsyncInit();          // this thread's own scheduler and reactor
    gMySlot = slot;
    int spinBudget = ActorSpinMin;   // each actor earns its own
    uint steps;
    while (true)
    {
        if (handleMail(slot))
        {
            runTask(steps);  // a flood of mail does not starve them
            continue;
        }
        answerProbe(slot);   // a ping that found the actor idle or spinning
        answerAsks(slot);
        checkWaiters(slot);
        if (slot.watchNew) wakeWatchers(slot);
        if (runTask(steps)) continue;
        // Spin for as long as spinning has been paying. A producer that is
        // still running hands over more work within nanoseconds, while a
        // park costs a futex sleep here and a wake at the next sender.
        // `working` stays true throughout: a spinning actor has not given
        // up, and tuckDrainActors must not read it as quiescent.
        bool gotWork = false;
        foreach (_; 0 .. spinBudget)
        {
            if (handleMail(slot)) { gotWork = true; break; }
        }
        if (gotWork)
        {
            spinBudget = spinBudget * 2 > ActorSpinMax ? ActorSpinMax
                                                       : spinBudget * 2;
            continue;
        }
        spinBudget = spinBudget / 2 < ActorSpinMin ? ActorSpinMin
                                                   : spinBudget / 2;
        // About to stop: hand over what this actor staged for others, so a
        // parked thread holds nothing and exit can be a local check.
        static if (tuckBatchMode) tuckFlushStaged();
        // ARM, THEN LOOK AGAIN (EV-7). Publishing `parked` and then sleeping
        // is not enough: a sender that enqueued just before that store reads
        // `parked` as false, returns without signalling, and its message sits
        // in a mailbox nobody will be woken for. Reproduced on the Nim twin
        // with the window widened — 1 send lost in 120. The recheck closes it
        // from THIS side alone, leaving the sender's fast path untouched: the
        // drain takes the mailbox spinlock, whose exchange is a full barrier,
        // so the arming store is visible before any send that could follow.
        slot.lock.lock();
        slot.working = false;
        slot.hasTasks = gLoop.waiters.length > 0;
        immutable mustPark = !slot.pending;
        if (mustPark) atomicStore(slot.parked, true);
        slot.lock.unlock();
        if (mustPark && handleMail(slot))
        {
            atomicStore(slot.parked, false);
            slot.lock.lock();
            slot.working = true;
            slot.lock.unlock();
            continue;
        }
        slot.lock.lock();
        if (!slot.hasTasks) while (!slot.pending && !slot.retiring) slot.cond.wait();
        else if (!slot.pending && !slot.retiring) napInReactor(slot);
        if (slot.retiring)
        {
            slot.lock.unlock();
            return;
        }
        atomicStore(slot.parked, false);
        slot.pending = false;
        slot.working = true;
        slot.lock.unlock();
    }
}

/// Register and start a declared actor on its own OS thread.
///
/// Detached by design: actors are daemons with no termination condition, so
/// there is nothing to join. The process exits and they go with it.
version (TuckActorsBatch) private enum tuckBatchMode = true;
else private enum tuckBatchMode = false;

/// Batch mode's flush hooks: one per (thread, mailbox) this thread staged
/// for, registered by tuck_rt.d's stagingFor. Thread-local, as every D
/// module variable is: each thread flushes only what it staged.
private struct FlushHook
{
    bool function(void*) flush;
    bool function(void*) flushDue;   /// ...only once the run's deadline passed
    void* data;
    void* key;                       /// the mailbox
}

mixin TuckPerSide!(FlushHook[], "gFlushHooks");

void tuckRegisterFlush(bool function(void*) flush, bool function(void*) flushDue,
                       void* data, void* key)
{
    gFlushHooks ~= FlushHook(flush, flushDue, data, key);
}

void* tuckFindStaging(void* key)
{
    foreach (ref h; gFlushHooks) if (h.key is key) return h.data;
    return null;
}

/// A flush has no send behind it to notify, so it wakes whoever sleeps.
/// Broadcast: a run does not know its actor's slot, and this is per park.
private void wakeAllParked()
{
    if (gSlotsLock is null) return;
    gSlotsLock.lock();
    foreach (s; gActorSlots) if (atomicLoad(s.parked)) wakeActor(s);
    gSlotsLock.unlock();
}

/// Hand over every run this thread holds, then make sure someone drains it.
void tuckFlushStaged()
{
    bool handed = false;
    foreach (ref h; gFlushHooks) if (h.flush(h.data)) handed = true;
    if (handed) wakeAllParked();
}

/// The same, for the runs whose deadline has passed: swept across the
/// thread, because the run that needs it is the one nobody sends to any more.
void tuckFlushDueStaged()
{
    bool handed = false;
    foreach (ref h; gFlushHooks) if (h.flushDue(h.data)) handed = true;
    if (handed) wakeAllParked();
}

private ActorSlot* gFrameActor;   /// per thread: the frame actor mid-pass

/// A frame actor's one stage (single mode): drain until empty, answer a
/// ping, mark itself un-queued — the coroutine's loop body, with no stack
/// switch. A send into a full mailbox pumps from here (tuckAwaitRoom).
private TuckHop actorFrameStage(void* env)
{
    auto slot = cast(ActorSlot*) env;
    auto outer = gFrameActor;
    gFrameActor = slot;
    while (drainHeld(slot)) {}
    gFrameActor = outer;
    answerProbe(slot);
    slot.queued = false;
    return TuckHop.init;
}

/// One scheduler step for a single-mode wait outside any coroutine.
private void pumpOnce()
{
    if (readyCount > 0) stepOne();
    else runOnce(1);
}

private void* startSingle(DrainProc drain, bool asFrame)
{
    if (gSlotsLock is null) gSlotsLock = new Mutex();
    auto slot = new ActorSlot();
    slot.drain = drain;
    slot.queued = true;
    gActorSlots ~= slot;
    if (asFrame)
    {
        slot.frame.stage = &actorFrameStage;
        tuckSlReady(&slot.frame);
    }
    else
    {
        slot.co = newCoroutine(delegate() {
            for (;;)
            {
                while (drainHeld(slot)) {}
                answerProbe(slot);
                slot.queued = false;
                suspend();       // until a send queues it again
            }
        });
        schedule(slot.co);
    }
    return cast(void*) slot;
}

void* tuckStartActor(DrainProc drain, string name = "")
{
    static if (tuckSingle) return startSingle(drain, false);
    // Its handlers can pause, so it keeps one stack, on one worker.
    else static if (tuckPool) return startPooled(drain, name, true);
    else return startThread(drain, name);
}

static if (tuckPool)
{
    private ActorSlot* slotOf(PoolNode* n)
    {
        return cast(ActorSlot*) (cast(void*) n - ActorSlot.node.offsetof);
    }

    /// One turn of a pooled actor, on whichever worker took it: one swap of
    /// its mailbox, then what a thread-mode actor does when it comes up empty.
    /// Nothing is left open on this worker when it returns: its handlers
    /// cannot pause.
    private bool poolTurn(PoolNode* n)
    {
        auto slot = slotOf(n);
        auto outer = gMySlot;
        immutable outerHandling = gHandling;
        gTurnSlots[tuckPoolDepth() - 1] = slot;
        gMySlot = slot;
        handleMail(slot);
        answerProbe(slot);
        answerAsks(slot);
        checkWaiters(slot);
        if (slot.watchNew) wakeWatchers(slot);
        gMySlot = outer;
        gHandling = outerHandling;
        return true;
    }

    /// Resume a pinned actor's coroutine, on its home worker. It ends the turn
    /// itself, now or after a wait.
    private bool pinnedTurn(PoolNode* n)
    {
        auto slot = slotOf(n);
        gTurnSlots[tuckPoolDepth() - 1] = slot;
        if (slot.co is null)            // made here, so it lives on this thread
        {
            // A pinned actor's coroutine, forever: one swap of its mailbox,
            // which may park mid-handler on this worker's reactor, then the
            // end of the turn. Only the next turn resumes it.
            slot.co = newCoroutine(delegate() {
                for (;;)
                {
                    handleMail(slot);
                    answerProbe(slot);
                    answerAsks(slot);
                    checkWaiters(slot);
                    if (slot.watchNew) wakeWatchers(slot);
                    tuckPoolEndTurn(&slot.node);
                    suspend();
                }
            });
            slot.co.owner = slot;
        }
        tuckCalls = 0;
        resume(slot.co);
        return false;
    }

    /// An actor the workers run: in turns on any of them, or pinned to one.
    private void* startPooled(DrainProc drain, string name, bool pinned)
    {
        if (gSlotsLock is null) gSlotsLock = new Mutex();
        auto slot = new ActorSlot();
        slot.drain = drain;
        slot.name = name;
        slot.pooled = true;
        slot.lock = new Mutex();        // guards `waiters`, as for a thread's
        slot.node.turn = pinned ? &pinnedTurn : &poolTurn;
        gSlotsLock.lock();
        gActorSlots ~= slot;
        gSlotsLock.unlock();
        tuckPoolStart();
        if (pinned) slot.node.home = tuckPoolHome();
        tuckPoolAdd(&slot.node);
        return cast(void*) slot;
    }
}

private void* startThread(DrainProc drain, string name)
{
    if (gSlotsLock is null) gSlotsLock = new Mutex();
    auto slot = new ActorSlot();
    slot.drain = drain;
    slot.name = name;
    slot.lock = new Mutex();
    slot.cond = new Condition(slot.lock);
    slot.pending = true;      // drain once before the first wait: a send may
    slot.working = true;      // already be queued by the time we get here
    gSlotsLock.lock();
    gActorSlots ~= slot;
    gSlotsLock.unlock();
    auto t = new Thread({ actorMain(slot); });
    // Daemon still: an uncaught throw out of main tears the runtime down
    // without passing tuckDrainActors, and a non-daemon thread would hang
    // that exit forever instead.
    t.isDaemon = true;
    slot.thread = t;
    startDeaf(t);
    return cast(void*) slot;
}

/// `Actor.waitUntil {pred: :p}` — register with THAT actor and block. The
/// predicate is evaluated on the actor's thread, so the answer is neither
/// racy nor stale. `reads` names the OTHER actors it reads
/// (compiler/actor_watch): each wakes this one after every message until the
/// wait is over (#221).
void tuckWaitOn(void* handle, bool function() pred, scope string[] reads...)
{
    if (handle is null) return;
    // EVERYTHING this thread staged: the predicate may read another actor.
    static if (tuckBatchMode) tuckFlushStaged();
    static if (tuckSingle)
    {
        // One thread: re-test between scheduler passes, which run the actors.
        while (!pred())
        {
            static if (tuckLib) tuckGiveWay();
            else if (inCoroutine()) tuckYield();
            else pumpOnce();
        }
    }
    else waitOnThread(handle, pred, reads);
}

private void waitOnThread(void* handle, bool function() pred, scope string[] reads)
{
    auto slot = cast(ActorSlot*) handle;
    auto w = new Waiter();
    w.pred = pred;
    int[2] fds;
    pipe(fds);
    w.doneFd = fds[1];
    watchOthers(slot, reads);
    slot.lock.lock();
    tuckPushPtr(slot.waiters, w);
    if (slot.pooled)
    {
        slot.lock.unlock();
        wakeActor(slot);      // evaluate ONCE IMMEDIATELY: it may already hold
    }
    else
    {
        wakeHeld(slot);
        slot.lock.unlock();
    }
    // From a TASK: park through the reactor — blocking the thread would freeze
    // every other task on it.
    //
    // From MAIN: keep driving main's own tasks while waiting. A plain blocking
    // read DEADLOCKS whenever the condition depends on a task, because main's
    // thread is the only thing that runs tasks and blocking it stops the very
    // work that would make the predicate true.
    ubyte b = 0;
    if (inCoroutine())
    {
        tuckAwaitRead(fds[0]);
        read(fds[0], &b, 1);
    }
    else
    {
        fcntl(fds[0], F_SETFL, O_NONBLOCK);
        while (read(fds[0], &b, 1) != 1)
        {
            answerWhileWaiting();
            if (tuckInLibrary) tuckGiveWay();
            else if (helpOnPool()) {}
            else if (readyCount > 0) stepOne();
            else runOnce(1);
        }
    }
    close(fds[0]);
    tuckFreeBlock(cast(void*) w);      // it was only ever ours and the actor's
    unwatchOthers(slot, reads);
}

/// Wait for every actor to empty its mailbox, then retire its thread.
/// Emitted at the END of main: without it `send` races teardown, since the
/// actor thread is detached and may never have been scheduled.
///
/// THE RETIRE IS D'S ALONE. Returning from D's main runs rt_term, whose
/// gc_term collects — suspending every registered thread by signal — and
/// then unmaps the GC heap. A parked actor lives in that heap: its slot,
/// its Mutex and Condition, its Thread object. Unmapping them under a
/// thread still in pthread_cond_wait crashed about half of all two-actor
/// runs, as "The futex facility returned an unexpected error code" or a
/// segfault in thread_postSuspend. Nim and Odin exit without tearing down a
/// heap, so their twins wait for quiescence and stop there.
void tuckDrainActors()
{
    static if (tuckBatchMode) tuckFlushStaged();   // main's own staged sends
    if (gSlotsLock is null) return;
    static if (tuckSingle)
    {
        // Main lends its thread: run until nothing is ready. No thread to
        // retire — the actors are coroutines and frames on this one.
        while (readyCount > 0) stepOne();
        return;
    }
    import core.time : dur;
    for (uint looks = 0; !everyActorIdle(); ++looks)
        if (looks > askSpins) Thread.sleep(dur!"usecs"(50));   // a task of an actor's still waits
    retireActors();
    static if (tuckPool) tuckPoolRetire();
}

/// Nothing on this thread can run or wake, and no actor on a thread of its own
/// is busy: no condition that does not hold by now ever will.
private bool nothingLeft()
{
    if (readyCount > 0 || gLoop.waiters.length > 0) return false;
    static if (tuckBatchMode) tuckFlushStaged();
    static if (tuckSingle) return true;
    else return gSlotsLock is null || everyActorIdle();
}

/// Under pool, the workers' count and the threads' flags are two looks, not
/// one: an actor on one side can wake the other between them. So the pool is
/// looked at on both sides of the threads, and no turn may begin meanwhile.
private bool everyActorIdle()
{
    static if (tuckPool)
    {
        immutable epoch = tuckPoolEpoch();
        return tuckPoolIdle(gStopped) && allActorsIdle() && tuckPoolIdle(gStopped) &&
               tuckPoolEpoch() == epoch;
    }
    else return allActorsIdle();
}

private bool allActorsIdle()
{
    bool allIdle = true;
    gSlotsLock.lock();
    foreach (s; gActorSlots)
    {
        s.lock.lock();
        if (s.pending || s.working || (s.hasTasks && !gStopped)) allIdle = false;
        s.lock.unlock();
    }
    gSlotsLock.unlock();
    return allIdle;
}

/// Stop every actor thread and join it, so none outlives the runtime.
/// Only after quiescence: a retiring actor leaves at its next park, and
/// one that still had work would leave it undone.
private void retireActors()
{
    gSlotsLock.lock();
    auto slots = gActorSlots.dup;
    gSlotsLock.unlock();
    foreach (s; slots)
    {
        if (s.pooled) continue;           // the pool's workers retire apart
        s.lock.lock();
        s.retiring = true;
        wakeHeld(s);
        s.lock.unlock();
    }
    foreach (s; slots) if (!s.pooled) s.thread.join();
    tuckFreeBlock(cast(void*) slots.ptr);
}

/// Emitted by each send after enqueue: wake every actor so whichever owns that
/// mailbox drains it.
///
/// THE FAST PATH IS THE POINT: a busy actor comes back round its drain loop
/// and finds the message, so it needs no wake, and this runs once per SEND.
/// Measured on the Nim twin at 3x the cost of the rest of a send when it
/// unconditionally took two locks and signalled.
/// Emitted by each send after enqueue, NAMING the actor it wrote to.
///
/// THE FAST PATH IS THE POINT — this runs once per SEND. A busy actor comes
/// back round its drain loop and finds the message itself, so the common
/// case must cost one atomic read and nothing else. `parked` lives in that
/// actor's own slot, so two senders to two different actors never touch the
/// same line.
///
/// It used to take no argument and therefore woke EVERY actor in the
/// program behind a global lock, consulting a global counter to decide
/// whether to bother: O(actors) per send, with that counter in the path of
/// every send. The send site has always known which actor it meant.
void tuckNotifySend(void* handle)
{
    if (handle is null) return;      // not registered yet: nothing is parked
    auto slot = cast(ActorSlot*) handle;
    static if (tuckSingle)
    {
        // Queue the actor, once: a flood of sends must not queue it a million times.
        if (slot.queued) return;
        slot.queued = true;
        if (slot.co !is null) schedule(slot.co);
        else tuckSlReady(&slot.frame);
        return;
    }
    static if (tuckPool) if (slot.pooled) { tuckPoolPoke(&slot.node); return; }
    if (atomicLoad(slot.parked)) wakeActor(slot);
}

/// The send that found `actor`'s mailbox full cannot go on (R6): the actor
/// declares `on_full: assert`, or it waits and never could. exit(1), as
/// tuckResourceMisuse does, so the three backends end alike.
void tuckMailboxFull(string actor, string why)
{
    import core.stdc.stdlib : exit;
    tuckSay("TUCK ACTOR [", actor, "]: mailbox full — ", why);
    exit(1);
}

/// One step of a send waiting for room in `actor`'s full mailbox — its
/// `on_full: wait`, the default (R6). Reached only once a send has found the
/// mailbox full. The Nim twin (tuck_async.tuckAwaitRoom) carries the
/// reasoning: wake the receiver, give up the CPU the way the caller can, and
/// stop rather than hang when an actor waits on its OWN mailbox.
void tuckAwaitRoom(void* handle, string actor)
{
    if (handle is null)
        tuckMailboxFull(actor, "the actor was never started, so nothing drains it");
    auto slot = cast(ActorSlot*) handle;
    static if (tuckSingle)
        immutable selfSend = inCoroutine() ? running() is slot.co : gFrameActor is slot;
    else static if (tuckPool)
        immutable selfSend = inCoroutine() ? running().owner is cast(void*) slot
                                           : gMySlot is slot && gHandling;
    else
        immutable selfSend = gMySlot is slot && gHandling && !inCoroutine();
    if (selfSend)
        tuckMailboxFull(actor, "it sent to itself, and the actor that would " ~
                        "make room is the one waiting. Declare `on_full: drop` " ~
                        "or a larger `queue`");
    static if (tuckBatchMode) tuckFlushStaged();
    tuckNotifySend(handle);
    answerWhileWaiting();
    if (tuckInLibrary)
    {
        static if (!tuckSingle) atomicStore(gRoomWanted, true);
        tuckGiveWay(tuckSingle ? -1 : 1);
    }
    else if (inCoroutine()) tuckYield();     // re-queues the caller first
    else if (gMySlot is slot) handleMail(slot);   // a frame it started
    else if (helpOnPool()) {}
    else if (readyCount > 0) stepOne();
    else static if (tuckSingle) runOnce(1);
    else Thread.yield();
}

/// `Actor.pingUs` — the delay, in ns, from this call to the moment the actor
/// answered, read from the ACTOR'S clock; -1 when no answer came in
/// `withinMs`. The probe is a word in the actor's slot, not a message: it does
/// not wait behind the mailbox and runs no handler, so any answer means the
/// actor's loop is turning and a late one means it was inside a handler. Each
/// client takes its own id and waits for `ackId` to reach it, so no lock and
/// two clients at once are both answered.
long tuckPingNs(void* handle, long withinMs)
{
    import core.atomic : MemoryOrder;
    if (handle is null) return -1;
    auto slot = cast(ActorSlot*) handle;
    immutable t0 = nowNs();
    immutable deadline = t0 + withinMs * 1_000_000L;
    immutable id = atomicOp!"+="(slot.probe, 1);
    // Wake it the way a send does: the probe may be all there is to do.
    static if (tuckSingle) tuckNotifySend(handle);
    else wakeActor(slot);
    while (atomicLoad!(MemoryOrder.acq)(slot.ackId) < id)
    {
        if (nowNs() >= deadline) return -1;
        answerStep();
    }
    // Judged by the actor's stamp: a reply stamped after the deadline is no
    // answer, however soon this loop got to look at it.
    immutable at = atomicLoad!(MemoryOrder.raw)(slot.ackAt);
    if (at > deadline) return -1;
    return at > t0 ? at - t0 : 0;
}

/// One step of a client waiting on the actor: let something else run.
private void answerStep()
{
    answerWhileWaiting();
    if (tuckInLibrary) tuckGiveWay(1);
    else if (inCoroutine()) tuckYield();
    else if (helpOnPool()) {}
    else if (readyCount > 0) stepOne();
    else static if (tuckSingle) runOnce(1);
    else Thread.yield();
}

private enum askSpins = 500;   /// looks at an answer before a reader starts to sleep

/// Hand `ask` to the actor and wait until it has run it. What this thread
/// staged goes first: the reader may be waiting for its own sends to show.
void tuckAskSlot(void* handle, ActorAsk* ask)
{
    import core.atomic : MemoryOrder, cas;
    import core.time : dur;
    static if (tuckBatchMode) tuckFlushStaged();
    auto slot = cast(ActorSlot*) handle;
    auto node = cast(shared(ActorAsk)*) ask;
    do ask.next = atomicLoad(slot.asks);
    while (!cas(&slot.asks, ask.next, node));
    wakeActor(slot);
    for (int steps = 0; !atomicLoad!(MemoryOrder.acq)(ask.done); steps++)
    {
        answerStep();
        // The actor is inside a long handler: stop burning a core on it.
        if (steps > askSpins && !tuckInLibrary && !inCoroutine() && readyCount == 0)
            Thread.sleep(dur!"usecs"(50));
    }
}

/// Is the reader already where the actor's fields may be read: on its thread,
/// in a program with one thread, or before the actor was started?
bool tuckAnswersItself(void* handle)
{
    static if (tuckSingle) return true;
    else return handle is null || servedSlot() is cast(ActorSlot*) handle;
}

/// A number of an actor's, which its thread may change at any time: the compiler
/// may keep no copy of it from one look to the next (#367). A loop that waits for
/// one sends nothing meanwhile, so this looks at the deadline of what is staged.
T tuckPeek(T)(T x)
{
    lookAgain();
    static if (tuckBatchMode) tuckFlushDueStaged();
    return x;
}

/// The same of a field, which has an address: an atomic load, as the owner's
/// store to it is atomic (tuckPoke), so the two are no data race (#424).
/// Relaxed, at the word's size: on x86-64 and ARM64 the plain load it was.
T tuckPeekAt(T)(T* p)
{
    import core.atomic : atomicLoad, MemoryOrder;
    lookAgain();
    static if (tuckBatchMode) tuckFlushDueStaged();
    alias W = WordOf!T;
    W w = atomicLoad!(MemoryOrder.raw)(*cast(shared(W)*) p);
    return *cast(T*) &w;
}

/// An actor's store to a field another thread reads directly (#424).
void tuckPoke(T, V)(ref T x, V v)
{
    import core.atomic : atomicStore, MemoryOrder;
    T t = v;
    alias W = WordOf!T;
    atomicStore!(MemoryOrder.raw)(*cast(shared(W)*) &x, *cast(W*) &t);
}

private template WordOf(T)
{
    static if (T.sizeof == 8) alias WordOf = ulong;
    else static if (T.sizeof == 4) alias WordOf = uint;
    else static if (T.sizeof == 2) alias WordOf = ushort;
    else static if (T.sizeof == 1) alias WordOf = ubyte;
    else static assert(0, "tuck: an atomic look at a value wider than a word (#424)");
}
version (LDC) private void lookAgain()
{
    import ldc.llvmasm : __asm;
    pragma(inline, true);
    __asm("", "~{memory}");
}
else private void lookAgain()          // dmd keeps nothing across a call
{
    pragma(inline, false);
    asm { nop; }
}

/// A read of a text, list or record of another actor (`Log.name`): `read`
/// copies it, on the ACTOR'S thread, between two messages, so it never sees one
/// the handler is replacing (issue #282). Like a ping it passes the mailbox,
/// and it waits as one does: a task lets other tasks run. `at` is the index of
/// `Log.items[i]`, worked out by the reader.
T tuckAsk(T, A...)(void* handle, T function(A) read, A at)
{
    if (tuckAnswersItself(handle)) return read(at);
    static struct Ask
    {
        ActorAsk base;    // first: the actor hands back its address
        T function(A) read;
        A at;
        T value;
    }
    Ask ask;
    ask.read = read;
    ask.at = at;
    ask.base.run = function(void* p)
    {
        auto a = cast(Ask*) p;
        a.value = a.read(a.at);
    };
    tuckAskSlot(handle, &ask.base);
    return ask.value;
}

/// `Actor.alive` — did the actor answer a probe within `withinMs`.
bool tuckAlive(void* handle, long withinMs)
{
    return tuckPingNs(handle, withinMs) >= 0;
}

/// Main blocks until a predicate over public actor state holds, driving the
/// runtime cooperatively meanwhile — main is not a coroutine, so there is
/// nothing to yield to and it must pump the queue itself.
///
/// NOTE: if the predicate can never hold, this spins forever. A full mailbox
/// once made that easy to reach, by silently dropping the messages it was
/// waiting on; since R6 (2026-09-28) a send waits for room unless its actor
/// declares `on_full: drop`.
void runTasksUntil(bool function() pred)
{
    while (!pred())
    {
        if (tuckInLibrary) { tuckGiveWay(10); continue; }
        if (nothingLeft()) break;
        if (readyCount > 0) stepOne();
        else runOnce(10);
    }
}

/// `scheduler::stop` — the std name for tuckStop.
void stop() { tuckStop(); }

// ---------------------------------------------------------------------------
// stackless: a statement that may park, on a helper stack (#216)
// ---------------------------------------------------------------------------
// tuck_async.nim's tuckSlOnStack explains it: a stage hands a statement that
// may wait inside the runtime (an fd, a timer, `on select`, a send, an actor
// wait) to a pooled WORKER coroutine, resumed at once. A statement that never
// waits finishes there and the stage carries on; one that waits parks the
// worker through the reactor, and the worker queues the frame when done.
private struct TuckSlWorker
{
    Coroutine* co;
    void function(void*) body;
    TuckFrameHdr* frame;
    bool done, parked;
    TuckSlWorker* nextIdle;
}

// The idle ones, linked through themselves: a D array that is popped and then
// appended to is allocated again each time (it guards the elements it dropped),
// and every wait does both.
mixin TuckPerSide!(TuckSlWorker*, "slIdleWorkers");

/// Apart from `tuckSlOnStack`, as D makes room for what a delegate captures
/// whenever the fn around it is entered: there, at every wait.
private TuckSlWorker* newWorker()
{
    auto self = new TuckSlWorker;
    self.co = newCoroutine(delegate() {
        for (;;)
        {
            self.body(self.frame);
            self.done = true;
            if (self.parked) tuckSlReady(self.frame);   // the frame waited for this
            self.nextIdle = slIdleWorkers;
            slIdleWorkers = self;
            suspend();                                  // idle until the next statement
        }
    });
    return self;
}

TuckHop tuckSlOnStack(TuckFrameHdr* f, TuckStageFn next, void function(void*) body)
{
    f.stage = next;
    TuckSlWorker* w;
    if (slIdleWorkers !is null)
    {
        w = slIdleWorkers;
        slIdleWorkers = w.nextIdle;
    }
    else w = newWorker();
    w.body = body;
    w.frame = f;
    w.done = false;
    w.parked = false;
    static if (tuckLib) if (tuckInLibrary && tuck_gate_ours() == 0)   // a stack runs on the library's thread alone
    {
        w.parked = true;
        schedule(w.co);
        return TuckHop.init;
    }
    if (takesTurn()) schedule(w.co);
    else
    {
        resume(w.co);
        if (w.done) return TuckHop(next, f);
    }
    w.parked = true;
    return TuckHop.init;
}

/// A pure actor (no handler can pause, #216): under --actors:single it runs
/// as a frame — the slot IS the frame. Thread mode starts it as any actor: a
/// handler runs on the actor's own thread there.
void* tuckStartActorFrame(DrainProc drain, string name = "")
{
    static if (tuckSingle) return startSingle(drain, true);
    else static if (tuckPool) return startPooled(drain, name, false);
    else return tuckStartActor(drain, name);
}

// ---------------------------------------------------------------------------
// a library with tasks or actors (issue #316)
// ---------------------------------------------------------------------------
// The twin of compiler/tuck_lib.nim, which explains it. A call runs on the
// thread that made it; what a call leaves behind runs on the library's own
// thread. The ready frames and coroutines are the whole library's, guarded by
// the gate (compiler/tuckrt_c/tuck_gate.c). A caller runs ready frames itself
// and never resumes a coroutine: a stack goes on where it started, so
// coroutines and the reactor are the library's thread's alone.
static if (!tuckLib) void tuckGiveWay(int ms = -1) {}   // a program's calls are its own
static if (tuckLib)
{
    private enum napMs = 10;                    /// between two looks, when nothing says to look
    private __gshared Coroutine* idleFirst, idleLast;   /// waiting for a condition
    private __gshared bool progress;            /// has anything moved since they last looked
    private __gshared bool hadProgress;         /// ...as it was before the coroutine now running
    private __gshared uint steps;

    private int workLeft()
    {
        if (readyCount > 0) return gateReady;
        return idleFirst !is null ? gateLooking : 0;
    }

    /// Tuck code follows: at the start of an export, and after the app's own code.
    void tuckLibEnter() { tuck_gate_take(); }
    /// None does: at the end of an export, and before the app's own code.
    void tuckLibLeave()
    {
        aboutToSleep();     // what was sent in here is on its way (--actors:batch)
        tuck_gate_give(workLeft());
    }

    /// `run(env)` calls the app's own function. For an actor on a thread of its
    /// own it is made by the library's thread: the app's code is called from no
    /// other that the app did not start.
    void tuckCallApp(void function(void*) run, void* env)
    {
        static extern (C) void meanwhile() { answerWhileWaiting(); }
        static struct Errand { void function(void*) run; void* env; }
        static extern (C) void made(void* at) { auto e = cast(Errand*) at; e.run(e.env); }
        auto e = Errand(run, env);
        aboutToSleep();
        tuck_gate_errand(&made, &e, &meanwhile);
    }

    /// Run one piece of ready work. A task that looks at its condition and finds
    /// it unchanged is no progress (tuckGiveWay puts `progress` back).
    private bool step()
    {
        if (tuckSlRunOne()) return progress = true;
        if (coroCount == 0) return false;
        hadProgress = progress;
        progress = true;
        stepOne();
        return true;
    }

    /// One step, or a turn for the idle; false when there is neither.
    private bool turn()
    {
        if (tuck_gate_serve()) return progress = true;   // an actor's call into the app
        if (step())
        {
            if (gLoop.waiters.count > 0 && (++steps & 63) == 0) runOnce(0);
            return true;
        }
        if (idleFirst is null) return false;
        if (gLoop.waiters.count > 0 || !progress) runOnce(progress ? 0 : napMs);
        progress = false;
        while (idleFirst !is null)
        {
            auto c = idleFirst;
            idleFirst = c.nextIdle;
            schedule(c);
        }
        idleLast = null;
        return true;
    }

    /// One step of waiting for something other Tuck code will do, for at most
    /// about `ms` (-1: until something moves). The caller then looks again.
    void tuckGiveWay(int ms = -1)
    {
        if (auto me = activeCoroutine)
        {
            progress = hadProgress;
            me.nextIdle = null;
            if (idleLast is null) idleFirst = me; else idleLast.nextIdle = me;
            idleLast = me;
            suspend();
        }
        else if (tuck_gate_ours() == 0) 
        {
            if (tuckSlRunOne()) return;
            aboutToSleep();
            tuck_gate_wait(ms, workLeft());
        }
        else if (!turn()) runOnce(ms > 0 && ms < napMs ? ms : napMs);
    }

    /// A caller waits for `fd` on its own thread, outside the gate: the
    /// library's thread runs the tasks meanwhile.
    private bool waitOutside(int fd, bool write, long timeoutMs)
    {
        import core.stdc.errno : errno, EINTR;
        import core.sys.posix.poll : pollfd, poll, POLLIN, POLLOUT;
        import core.time : MonoTime;
        immutable start = MonoTime.currTime;
        auto pfd = pollfd(fd, write ? POLLOUT : POLLIN, 0);
        tuckLibLeave();
        scope (exit) tuckLibEnter();
        for (;;)
        {
            immutable spent = (MonoTime.currTime - start).total!"msecs";
            immutable left = timeoutMs < 0 ? -1 : spent >= timeoutMs ? 0 : timeoutMs - spent;
            immutable got = poll(&pfd, 1, cast(int) left);
            if (got >= 0 || errno != EINTR) return got > 0;   // a signal is no answer
        }
    }

    /// The library's thread, entered with the gate taken.
    private extern (C) void runForever()
    {
        initLoop();
        epoll_event ev;
        ev.events = EPOLLIN;
        ev.data.fd = tuck_gate_bell();
        epoll_ctl(gLoop.epfd, EPOLL_CTL_ADD, ev.data.fd, &ev);
        for (;;)
        {
            if (!turn()) runOnce(-1);
            else if (tuck_gate_crowded())
            {
                tuckLibLeave();
                tuckLibEnter();
            }
        }
    }

    /// Start the library's thread: the end of `tuck_<m>_init`.
    void tuckLibStart()
    {
        if (tuck_gate_start(&runForever, signalsAwaited) == 0)
            tuckCoroFail("the library's own thread could not be started");
    }
}
