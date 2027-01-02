/// The STACKLESS runtime for D (#216, docs/stackless-concurrency.md): the
/// twin of compiler/tuck_sl.nim, which explains it. A frame fn is a frame (a
/// struct whose first field is TuckFrameHdr) plus stages,
/// `TuckHop function(void* env)`; a hop is "run this stage on this frame
/// next" and tuckSlDrive loops on it. Nothing switches stacks.
///
/// Frames are heap frames (malloc/free, outside the GC); stack and slab
/// frames are #219. Parking a frame on an fd or a timer is phase 4: until
/// then a frame that would wait stops with exit 70.
module tuck_sl;

import tuck_say : tuckSay;
import tuck_holders : tuckHolderCur;   // the holder a stage runs as
import tuck_gate : tuckLib, tuckOnActor, tuckInLibrary, TuckPerSide, tuck_gate_touch;
import core.stdc.stdlib : exit;

alias TuckStageFn = TuckHop function(void* env);

struct TuckHop
{
    TuckStageFn fn;
    void* env;
}

struct TuckFrameHdr
{
    TuckStageFn stage;
    TuckFrameHdr* caller;
    TuckFrameHdr* next;
    bool embedded;   /// built inside another frame or on main's stack (#219)
    uint holder;     /// who runs in it (tuck_holders): a task's own, or the caller's
}

/// A task's result. `waiter` is the awaiting frame, or tuckSlDone once the
/// task is done: one word, so the handover is one swap on either side, and
/// that swap is the task's last act (tuck_sl.nim's TuckSlot says why).
struct TuckSlot(T)
{
    T value;
    TuckFrameHdr* waiter;
}

enum TuckFrameHdr* tuckSlDone = cast(TuckFrameHdr*) 1;

version (TuckActorsPool)
{
    import core.atomic : atomicLoad, atomicExchange, cas, MemoryOrder;
    private TuckFrameHdr* slLoad(TuckFrameHdr** p)
    {
        return cast(TuckFrameHdr*) atomicLoad!(MemoryOrder.acq)(*cast(shared(TuckFrameHdr*)*) p);
    }
    private TuckFrameHdr* slSwap(TuckFrameHdr** p, TuckFrameHdr* v)
    {
        return cast(TuckFrameHdr*) atomicExchange(cast(shared(TuckFrameHdr*)*) p, cast(shared) v);
    }
    private bool slPark(TuckFrameHdr** p, TuckFrameHdr* f)
    {
        return cas(cast(shared(TuckFrameHdr*)*) p, cast(shared(TuckFrameHdr*)) null, cast(shared) f);
    }

    /// On a pool worker (#222): its ready frames go to queues every worker
    /// takes from, so the tasks a handler starts spread over the cores.
    /// Thread-local (D's default); null off the pool, where main keeps its list.
    void function(TuckFrameHdr*) tuckSlPut;
    TuckFrameHdr* function() tuckSlTake;
    bool function() tuckSlAny;
}
else
{
    private TuckFrameHdr* slLoad(TuckFrameHdr** p) { return *p; }
    private TuckFrameHdr* slSwap(TuckFrameHdr** p, TuckFrameHdr* v)
    {
        auto old = *p;
        *p = v;
        return old;
    }
    private bool slPark(TuckFrameHdr** p, TuckFrameHdr* f)
    {
        if (*p !is null) return false;
        *p = f;
        return true;
    }
}

/// Has the task behind `s` finished? What a fn that is not a frame polls.
bool tuckSlDoneYet(T)(TuckSlot!T* s) { return slLoad(&s.waiter) is tuckSlDone; }

/// Before a task is spawned into `s`: not done, nobody waiting.
void tuckSlArm(T)(TuckSlot!T* s) { s.waiter = null; }

// A library's are the whole library's, under its gate; a program's are
// thread-local (D's default), as tuck_sl.nim says.
mixin TuckPerSide!(TuckFrameHdr*, "slHead");
mixin TuckPerSide!(TuckFrameHdr*, "slTail");

/// How many drivers are running stages on this thread: a blocking wait made
/// inside a stage (tuckLendUntil) checks it, see tuckSlCannotPark.
int tuckSlDriving;

void tuckSlCannotPark()
{
    tuckSay("tuck: a stackless stage waited inside the runtime outside a helper stack (#216); build with --concurrency:stackful and report it");
    exit(70);
}

void tuckSlReady(TuckFrameHdr* f)
{
    version (TuckActorsPool) if (tuckSlPut !is null) { tuckSlPut(f); return; }
    f.next = null;
    if (slTail is null) slHead = f; else slTail.next = f;
    slTail = f;
}

bool tuckSlHasReady()
{
    version (TuckActorsPool) if (tuckSlAny !is null && tuckSlAny()) return true;
    return slHead !is null;
}

void tuckSlDrive(TuckHop h)
{
    const holder = tuckHolderCur;   // each stage sets its own; the driver is itself after
    ++tuckSlDriving;
    while (h.fn !is null) h = h.fn(h.env);
    --tuckSlDriving;
    tuckHolderCur = holder;
}

/// Run the first ready frame until it pauses or finishes; false when none.
// --- whose turn it is ---------------------------------------------------------
// A statement that may wait runs at once. Every one is counted, and the one after
// TuckTurn of them in a row goes to the back of the queue first: a task whose
// calls never have to wait would otherwise keep the thread (tuck_sl.nim).
enum TuckTurn = 16;
mixin TuckPerSide!(int, "tuckCalls");     /// since the scheduler ran this one

/// Ahead of a call into the user's own foreign code, which may take any time.
void tuckTurnEnds() { tuckCalls = TuckTurn; }

bool tuckTurnOver() { return ++tuckCalls > TuckTurn; }

bool tuckSlRunOne()
{
    auto f = slHead;
    if (f !is null)
    {
        slHead = f.next;
        if (slHead is null) slTail = null;
    }
    version (TuckActorsPool) if (f is null && tuckSlTake !is null) f = tuckSlTake();
    if (f is null) return false;
    static if (tuckLib) if (tuckInLibrary) tuck_gate_touch();
    tuckCalls = 0;
    tuckSlDrive(TuckHop(f.stage, f));
    return true;
}

/// Run until nothing is ready: a spawned task nobody awaits still finishes.
void tuckSlRunAll() { while (tuckSlRunOne()) {} }

/// The hop a finishing frame returns: its caller's next stage, or nothing.
TuckHop tuckSlReturnHop(TuckFrameHdr* f)
{
    auto c = f.caller;
    if (c is null) return TuckHop.init;
    return TuckHop(c.stage, c);
}

/// The task is done: the one swap that says so, and its awaiter wakes. The
/// task touches nothing of `s`, or of its own frame, after this.
void tuckSlSignal(T)(TuckSlot!T* s)
{
    auto w = slSwap(&s.waiter, tuckSlDone);
    if (w !is null) tuckSlReady(w);
}

/// The task is done: its value lands in the slot and its awaiter wakes.
void tuckSlComplete(T)(TuckSlot!T* s, T v)
{
    s.value = v;
    tuckSlSignal(s);
}

/// Where a frame's return value goes: its task slot, its caller's
/// destination, or nowhere (a spawned task nobody awaits). The slot is not
/// signalled: the frame's finish does that last.
void tuckSlFinish(T)(TuckSlot!T* slot, T* dest, T v)
{
    if (slot !is null) slot.value = v;
    else if (dest !is null) *dest = v;
}

/// Continue at `next` once the task behind `s` is done: at once if it is.
TuckHop tuckSlAwait(T)(TuckFrameHdr* f, TuckSlot!T* s, TuckStageFn next)
{
    f.stage = next;
    if (slPark(&s.waiter, f)) return TuckHop.init;   // its end readies `f`
    return TuckHop(next, f);                          // done already
}

// A `critical:` block lowers to this pair: enter returns the mask state it
// found, exit restores it. No hosted ISR to exclude, so the state is 0.
uint tuckCriticalEnter() { return 0; }
void tuckCriticalExit(uint saved) {}
