// The D runtime on a board (bare-metal roadmap Phase 8): the module `tuck_rt`
// a `--board:NAME --dlang` build compiles, through LDC in betterC, in place of
// the hosted compiler/tuckrt_d. Twin of the Nim metal runtime (tuck_sl.nim,
// tuck_actors_metal.nim, tuck_rt.nim's freestanding branches) and of the Odin
// one (compiler/tuckrt_metal), which explain each piece.
//
// betterC: no GC, no druntime, no exceptions. Output and exit are the
// board's (boards/common/), a failed check stops through `tuck_fatal` (a
// PANIC line, then a trap the fault recorder reports), interrupts are masked
// by boards/common/startup_cortex_m.c, memory is picolibc's heap, and task
// frames come from a fixed frame block. Every signature matches the hosted
// runtime's, so the emitted program is the same text.
module tuck_rt;

import core.volatile : volatileLoad, volatileStore;

extern (C) nothrow @nogc
{
    void tuck_board_puts(const(char)* s);
    noreturn tuck_fatal(const(char)* msg);
    void tuck_bind_init();
    uint tuck_irq_save();
    void tuck_irq_restore(uint saved);
    uint tuck_basepri_raise(uint level);
    void tuck_basepri_restore(uint saved);
    void tuck_dmb();
    void tuck_wfi();
    void* malloc(size_t n);
    void* realloc(void* p, size_t n);
    void free(void* p);
    extern __gshared int tuck_bind_count;
    extern __gshared const int tuck_prio_bits;
}

// --- stopping ---------------------------------------------------------------

private __gshared char[256] fatalBuf;

/// The one way a metal runtime check stops: `PANIC: msg`, then a trap.
noreturn tuckFatal(scope const(char)[][] parts...) nothrow @nogc
{
    size_t n = 0;
    foreach (p; parts)
        foreach (c; p)
            if (n < fatalBuf.length - 1) fatalBuf[n++] = c;
    fatalBuf[n] = 0;
    tuck_fatal(fatalBuf.ptr);
}

void tuckOutOfBounds(long index, long length, string op) nothrow @nogc
{
    tuckFatal("index out of bounds");
}

void tuckSeqBounds(long index, long length, string op) nothrow @nogc
{
    if (index < 0 || index >= length) tuckOutOfBounds(index, length, op);
}

void tuckOverflowTrap(string ty, string op) nothrow @nogc
{
    tuckFatal("arithmetic overflow on a [trapping] integer");
}

void tuckDivTrap(string ty, string op) nothrow @nogc
{
    tuckFatal("division by zero");
}

void tuckPoolMisuse(scope const(char)[] what) nothrow @nogc
{
    tuckFatal("TUCK POOL: ", what);
}

void tuckSlabMisuse(string name, scope const(char)[] what) nothrow @nogc
{
    tuckFatal("TUCK SLAB [", name, "]: ", what);
}

void tuckInvariantFailed(string cond, string typeName) nothrow @nogc
{
    tuckFatal("Invariant violated on ", typeName, ": ", cond);
}

void tuckDepthExceeded(string name, long limit) nothrow @nogc
{
    tuckFatal("Recursion depth exceeded in ", name);
}

// A message of words and numbers, without std.format: a fixed buffer, as a
// board has no heap to spare for a message it is about to stop with.
private __gshared char[160] wordsBuf;

private struct Words
{
    size_t n;
    void put(scope const(char)[] s) nothrow @nogc
    {
        foreach (c; s) if (n < wordsBuf.length) wordsBuf[n++] = c;
    }
    void put(long v) nothrow @nogc
    {
        char[24] d;
        size_t k = 0;
        bool neg = v < 0;
        ulong u = neg ? cast(ulong) -v : cast(ulong) v;
        do { d[k++] = cast(char)('0' + u % 10); u /= 10; } while (u != 0);
        if (neg) put("-");
        while (k > 0) { char[1] c = d[--k]; put(c[]); }
    }
    const(char)[] text() nothrow @nogc { return wordsBuf[0 .. n]; }
}

// --- results ------------------------------------------------------------------

enum TuckStatus : ubyte { Ok, Err, Absent }

struct TuckUnit {}

struct TuckResult(T)
{
    TuckStatus status;
    ushort err;
    T value;
}

bool ok(T)(TuckResult!T r) { return r.status == TuckStatus.Ok; }

TuckResult!T tok(T)(T v) { return TuckResult!T(TuckStatus.Ok, 0, v); }

TuckResult!TuckUnit tokVoid() { return TuckResult!TuckUnit(TuckStatus.Ok); }

TuckResult!T terr(T)(ushort code)
{
    TuckResult!T r;
    r.status = TuckStatus.Err;
    r.err = code;
    return r;
}

TuckResult!T tnone(T)()
{
    TuckResult!T r;
    r.status = TuckStatus.Absent;
    return r;
}

TuckResult!T tfwd(T)(TuckStatus status, ushort err)
{
    TuckResult!T r;
    r.status = status;
    r.err = err;
    return r;
}

T[N] tuckFill(T, size_t N)(T v)
{
    T[N] r = v;
    return r;
}

// Nothing on a board owns storage a drop must free: frames go back to their
// block and a value of a plain type owns none.
void tuckDrop(T)(ref T v) {}

void tuckReplace(T)(ref T place, T value) { place = value; }

// --- checked arithmetic (twin of the hosted tuckArith) -------------------------

enum OvOp { Add, Sub, Mul }
enum OvPolicy { Trap, Wrap, Sat }

pragma(inline, true)
T tuckDivI(T)(T a, T b, string tn)
{
    if (b == 0) tuckDivTrap(tn, "/i");
    static if (!__traits(isUnsigned, T))
        if (b == -1 && a == T.min) tuckOverflowTrap(tn, "/i");
    return cast(T)(a / b);
}

pragma(inline, true)
T tuckModI(T)(T a, T b, string tn)
{
    if (b == 0) tuckDivTrap(tn, "%");
    static if (!__traits(isUnsigned, T))
        if (b == -1) return 0;
    return cast(T)(a % b);
}

T tuckArith(T, OvOp op, OvPolicy pol)(T a, T b, string tn)
{
    bool over = false;
    bool high = false;
    T r;
    static if (T.sizeof < 8)
    {
        long w;
        static if (op == OvOp.Add) w = cast(long) a + cast(long) b;
        else static if (op == OvOp.Sub) w = cast(long) a - cast(long) b;
        else w = cast(long) a * cast(long) b;
        r = cast(T) w;
        over = w < cast(long) T.min || w > cast(long) T.max;
        high = w > 0;
    }
    else
    {
        // 64-bit: the exact result's sign tells which end it is past.
        static if (op == OvOp.Add) r = cast(T)(a + b);
        else static if (op == OvOp.Sub) r = cast(T)(a - b);
        else r = cast(T)(a * b);
        static if (__traits(isUnsigned, T))
        {
            static if (op == OvOp.Add) { over = r < a; high = true; }
            else static if (op == OvOp.Sub) { over = b > a; high = false; }
            else { over = a != 0 && r / a != b; high = true; }
        }
        else
        {
            static if (op == OvOp.Add) { over = (b > 0 && r < a) || (b < 0 && r > a); high = b > 0; }
            else static if (op == OvOp.Sub) { over = (b < 0 && r < a) || (b > 0 && r > a); high = b < 0; }
            else { over = a != 0 && (r / a != b || (a == -1 && b == T.min)); high = (a < 0) == (b < 0); }
        }
    }
    if (over)
    {
        static if (pol == OvPolicy.Trap)
            tuckOverflowTrap(tn, op == OvOp.Add ? "+" : op == OvOp.Sub ? "-" : "*");
        else static if (pol == OvPolicy.Sat)
            return high ? T.max : T.min;
    }
    return r;
}

pragma(inline, true)
T tuckFlt(T)(T v) { return v; }

T tuckSatI(T)(long v)
{
    if (v > cast(long) T.max) return T.max;
    if (v < cast(long) T.min) return T.min;
    return cast(T) v;
}

// --- Seq and Array access -------------------------------------------------------

ref T tuckAt(T)(T[] items, long index)
{
    tuckSeqBounds(index, cast(long) items.length, "at");
    return items[cast(size_t) index];
}

T at(T)(T[] items, long index) { return tuckAt(items, index); }

void tuckSetAt(T)(ref T[] items, long index, T value)
{
    tuckSeqBounds(index, cast(long) items.length, "setAt");
    items[cast(size_t) index] = value;
}

void setAt(T)(ref T[] items, long index, T value) { tuckSetAt(items, index, value); }

T tuckArrayAt(T, size_t N)(T[N] items, long index)
{
    tuckSeqBounds(index, cast(long) N, "at");
    return items[cast(size_t) index];
}

void tuckArraySetAt(T, size_t N)(ref T[N] items, long index, T value)
{
    tuckSeqBounds(index, cast(long) N, "setAt");
    items[cast(size_t) index] = value;
}

long getLength(T)(T x) { return cast(long) x.length; }

long count(T)(T[] items) { return cast(long) items.length; }

/// A new seq of `items` then `value`, on picolibc's heap.
T[] push(T)(T[] items, T value)
{
    auto p = cast(T*) malloc((items.length + 1) * T.sizeof);
    if (p is null) tuckFatal("tuck heap exhausted");
    foreach (i, x; items) p[i] = x;
    p[items.length] = value;
    return p[0 .. items.length + 1];
}

// --- frames ------------------------------------------------------------------
//
// Task frames come from one fixed block, as Nim's and Odin's do: bumped once,
// then reused through a free list per size. More live frames than the block
// holds is a PANIC, not a frame that silently never runs.

version (TuckFrameHeap4096) enum tuckFrameHeap = 4096;
else enum tuckFrameHeap = 2048;

private __gshared ulong[tuckFrameHeap / 8] frameHeap;
private __gshared size_t frameCursor;
private __gshared void*[16] frameFree;     // by size in 8-byte steps, up to 128 bytes
private __gshared void* frameFreeBig;      // larger: a list of FrameBig headers

private struct FrameBig { void* next; size_t size; }

private void* frameAlloc(size_t size) nothrow @nogc
{
    immutable need = (size + 7) & ~cast(size_t) 7;
    immutable cls = need / 8;
    if (cls < frameFree.length && frameFree[cls] !is null)
    {
        auto p = frameFree[cls];
        frameFree[cls] = *cast(void**) p;
        return p;
    }
    if (cls >= frameFree.length)
    {
        void** prev = &frameFreeBig;
        for (auto b = frameFreeBig; b !is null; b = (cast(FrameBig*) b).next)
        {
            if ((cast(FrameBig*) b).size == need)
            {
                *prev = (cast(FrameBig*) b).next;
                return b;
            }
            prev = &(cast(FrameBig*) b).next;
        }
    }
    immutable at = (frameCursor + 7) & ~cast(size_t) 7;
    if (at + need > tuckFrameHeap)
        tuckFatal("tuck frame heap exhausted: more live tasks than its 2048 bytes hold");
    frameCursor = at + need;
    return cast(void*)(cast(ubyte*) frameHeap.ptr + at);
}

private void frameRelease(void* p, size_t size) nothrow @nogc
{
    immutable need = (size + 7) & ~cast(size_t) 7;
    immutable cls = need / 8;
    if (cls < frameFree.length)
    {
        *cast(void**) p = frameFree[cls];
        frameFree[cls] = p;
    }
    else
    {
        *cast(FrameBig*) p = FrameBig(frameFreeBig, need);
        frameFreeBig = p;
    }
}

/// A frame of type T, initialised, from the frame block.
T* tuckNewFrame(T)()
{
    auto f = cast(T*) frameAlloc(T.sizeof);
    *f = T.init;
    return f;
}

void tuckFreeFrame(T)(T* f) { frameRelease(cast(void*) f, T.sizeof); }

// --- the stackless scheduler (twin of tuck_sl.nim's freestanding branches) ------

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
    bool embedded;
}

struct TuckSlot(T)
{
    T value;
    bool done;
    TuckFrameHdr* waiter;
}

private __gshared TuckFrameHdr* slHead;
private __gshared TuckFrameHdr* slTail;

void tuckSlReady(TuckFrameHdr* f)
{
    immutable saved = tuck_irq_save();
    f.next = null;
    if (slTail is null) slHead = f; else slTail.next = f;
    slTail = f;
    tuck_irq_restore(saved);
}

bool tuckSlHasReady() { return slHead !is null; }

void tuckSlDrive(TuckHop h)
{
    while (h.fn !is null) h = h.fn(h.env);
}

bool tuckSlRunOne()
{
    immutable saved = tuck_irq_save();
    auto f = slHead;
    if (f !is null)
    {
        slHead = f.next;
        if (slHead is null) slTail = null;
    }
    tuck_irq_restore(saved);
    if (f is null) return false;
    tuckSlDrive(TuckHop(f.stage, cast(void*) f));
    return true;
}

void tuckSlRunAll() { while (tuckSlRunOne()) {} }

TuckHop tuckSlReturnHop(TuckFrameHdr* f)
{
    auto c = f.caller;
    if (c is null) return TuckHop.init;
    return TuckHop(c.stage, cast(void*) c);
}

void tuckSlComplete(T)(TuckSlot!T* s, T v)
{
    s.value = v;
    s.done = true;
    if (s.waiter !is null)
    {
        tuckSlReady(s.waiter);
        s.waiter = null;
    }
}

void tuckSlFinish(T)(TuckSlot!T* slot, T* dest, T v)
{
    if (slot !is null) tuckSlComplete(slot, v);
    else if (dest !is null) *dest = v;
}

TuckHop tuckSlYield(TuckFrameHdr* f, TuckStageFn next)
{
    f.stage = next;
    tuckSlReady(f);
    return TuckHop.init;
}

TuckHop tuckSlAwait(T)(TuckFrameHdr* f, TuckSlot!T* s, TuckStageFn next)
{
    f.stage = next;
    if (s.done) return TuckHop(next, cast(void*) f);
    s.waiter = f;
    return TuckHop.init;
}

/// Main awaiting a task: drive the ready frames until the slot is filled.
T tuckSlAwaitMain(T)(TuckSlot!T* s)
{
    while (!s.done) tuckSlRunAll();
    return s.value;
}

/// No helper stack on a board: a pausing statement runs inline.
TuckHop tuckSlOnStack(TuckFrameHdr* f, TuckStageFn next, void function(void*) body)
{
    f.stage = next;
    body(cast(void*) f);
    return TuckHop(next, cast(void*) f);
}

void tuckAsyncInit() {}
void tuckRun() { tuckSlRunAll(); }

// --- interrupts ------------------------------------------------------------------

uint tuckCriticalEnter() { return tuck_irq_save(); }
void tuckCriticalExit(uint saved) { tuck_irq_restore(saved); }

/// `critical:` with a priority ceiling: BASEPRI at the ceiling, shifted into
/// the bits the chip implements.
uint tuckCriticalEnterAt(uint prio) { return tuck_basepri_raise(prio << (8 - tuck_prio_bits)); }
void tuckCriticalExitAt(uint saved) { tuck_basepri_restore(saved); }

void tuckBindInit() { tuck_bind_init(); }
void tuckBarrierNow() { tuck_dmb(); }
void tuckIdle() { tuck_wfi(); }

// --- actors (twin of tuck_actors_metal.nim) ---------------------------------------

alias DrainProc = bool function();

/// A ring of `Cap` messages. `foreach` walks the messages waiting when the
/// drain began, each copied out before its handler runs.
struct Mailbox(T, size_t Cap)
{
    T[Cap] buf;
    size_t head;
    size_t count;

    int opApply(scope int delegate(ref T) dg)
    {
        immutable saved = tuck_irq_save();
        immutable n = count;
        tuck_irq_restore(saved);
        foreach (i; 0 .. n)
        {
            T m;
            if (!takeOne(this, m)) break;
            if (auto r = dg(m)) return r;
        }
        return 0;
    }
}

private bool takeOne(T, size_t Cap)(ref Mailbox!(T, Cap) mb, ref T msg)
{
    immutable saved = tuck_irq_save();
    scope (exit) tuck_irq_restore(saved);
    if (mb.count == 0) return false;
    msg = mb.buf[mb.head];
    mb.head = (mb.head + 1) % Cap;
    mb.count -= 1;
    return true;
}

bool enqueue(T, size_t Cap)(ref Mailbox!(T, Cap) mb, T msg)
{
    immutable saved = tuck_irq_save();
    scope (exit) tuck_irq_restore(saved);
    if (mb.count >= Cap) return false;
    mb.buf[(mb.head + mb.count) % Cap] = msg;
    mb.count += 1;
    return true;
}

bool hasRoom(T, size_t Cap)(ref Mailbox!(T, Cap) mb) { return mb.count < Cap; }
void flushNow(T, size_t Cap)(ref Mailbox!(T, Cap) mb) {}
void initMailbox(T, size_t Cap)(ref Mailbox!(T, Cap) mb) {}
void tuckCheckWaiters() {}

private struct ActorSlot
{
    TuckFrameHdr frame;   // first: the scheduler runs this header
    DrainProc drain;
    bool queued;
}

version (TuckMaxActors64) enum tuckMaxActors = 64;
else enum tuckMaxActors = 16;

private __gshared ActorSlot[tuckMaxActors] actorSlots;
private __gshared size_t actorSlotCount;

private TuckHop actorFrameStage(void* env)
{
    auto slot = cast(ActorSlot*) env;
    immutable saved = tuck_irq_save();
    slot.queued = false;
    tuck_irq_restore(saved);
    while (slot.drain()) {}
    return TuckHop.init;
}

void* tuckStartActorFrame(DrainProc drain)
{
    if (actorSlotCount >= tuckMaxActors) tuckFatal("more actors than the runtime's 16 slots");
    auto slot = &actorSlots[actorSlotCount++];
    slot.drain = drain;
    slot.frame.stage = &actorFrameStage;
    slot.queued = true;
    tuckSlReady(&slot.frame);
    return cast(void*) slot;
}

void* tuckStartActor(DrainProc drain) { return tuckStartActorFrame(drain); }

void tuckNotifySend(void* handle)
{
    if (handle is null) return;
    auto slot = cast(ActorSlot*) handle;
    immutable saved = tuck_irq_save();
    if (!slot.queued)
    {
        slot.queued = true;
        tuckSlReady(&slot.frame);
    }
    tuck_irq_restore(saved);
}

void tuckMailboxFull(string actor, string why)
{
    tuckFatal("an actor's mailbox is full and it declares `on_full: assert`");
}

void sendWaiting(T, size_t Cap)(ref Mailbox!(T, Cap) mb, T msg, void* handle, string actor)
{
    while (!enqueue(mb, msg))
    {
        tuckNotifySend(handle);
        if (!tuckSlRunOne()) tuckFatal("a send waits on a full mailbox that nothing will drain");
    }
}

void sendAsserting(T, size_t Cap)(ref Mailbox!(T, Cap) mb, T msg, string actor)
{
    if (!enqueue(mb, msg)) tuckMailboxFull(actor, "");
}

void tuckDrainActors() { tuckSlRunAll(); }

// --- event delivery for `bind` --------------------------------------------------

struct TuckDelivery
{
    TuckFrameHdr frame;   // first: the scheduler runs this header
    DrainProc drain;
    bool queued;
}

private TuckHop deliveryStage(void* env)
{
    auto d = cast(TuckDelivery*) env;
    immutable saved = tuck_irq_save();
    d.queued = false;
    tuck_irq_restore(saved);
    while (d.drain()) {}
    return TuckHop.init;
}

void tuckDeliveryPost(ref TuckDelivery d, DrainProc drain)
{
    immutable saved = tuck_irq_save();
    if (!d.queued)
    {
        d.queued = true;
        d.drain = drain;
        d.frame.stage = &deliveryStage;
        tuckSlReady(&d.frame);
    }
    tuck_irq_restore(saved);
}

void tuckWaitOn(void* handle, bool function() pred)
{
    while (!pred())
    {
        if (!tuckSlRunOne())
        {
            if (tuck_bind_count == 0)
                tuckFatal("waitUntil: nothing left to run and the condition is still false");
            tuckIdle();
        }
    }
}

void runTasksUntil(bool function() pred)
{
    while (!pred())
    {
        if (!tuckSlRunOne())
        {
            if (tuck_bind_count == 0)
                tuckFatal("runTasksUntil: nothing left to run and the condition is still false");
            tuckIdle();
        }
    }
}

void stop() {}

// --- object pools (twin of the hosted ones; same words on misuse) -------------------

enum CellState : ubyte { free, absent, present }

struct ObjectPool(T, size_t Count)
{
    T[Count] storage;
    uint[Count] gen;
    CellState[Count] state;
}

struct PoolHandle
{
    int slot;
    uint gen;
}

TuckResult!PoolHandle tuckPoolAcquire(T, size_t Count)(ref ObjectPool!(T, Count) pool)
{
    foreach (i; 0 .. Count)
    {
        if (pool.state[i] == CellState.free)
        {
            pool.state[i] = CellState.absent;
            pool.gen[i] += 1;
            return tok(PoolHandle(cast(int) i, pool.gen[i]));
        }
    }
    return tnone!PoolHandle();
}

private size_t heldCell(T, size_t Count)(ref ObjectPool!(T, Count) pool,
                                        PoolHandle h, string what)
{
    const i = h.slot;
    Words w;
    if (i < 0 || i >= Count)
    {
        w.put(what); w.put(" of a handle that names no slot ("); w.put(i); w.put(")");
        tuckPoolMisuse(w.text);
    }
    else if (pool.state[i] == CellState.free)
    {
        w.put(what); w.put(" of slot "); w.put(i); w.put(", which nobody holds");
        tuckPoolMisuse(w.text);
    }
    else if (pool.gen[i] != h.gen)
    {
        w.put(what); w.put(" of a stale handle for slot "); w.put(i);
        w.put(": tenancy "); w.put(h.gen); w.put(", slot is on "); w.put(pool.gen[i]);
        tuckPoolMisuse(w.text);
    }
    return cast(size_t) i;
}

void tuckPoolRelease(T, size_t Count)(ref ObjectPool!(T, Count) pool, PoolHandle h)
{
    pool.state[heldCell(pool, h, "release")] = CellState.free;
}

TuckResult!T tuckPoolRead(T, size_t Count)(ref ObjectPool!(T, Count) pool, PoolHandle h)
{
    const i = heldCell(pool, h, "read");
    if (pool.state[i] == CellState.present) return tok(pool.storage[i]);
    return tnone!T();
}

void tuckPoolWrite(T, size_t Count)(ref ObjectPool!(T, Count) pool, PoolHandle h, T v)
{
    const i = heldCell(pool, h, "write");
    pool.storage[i] = v;
    pool.state[i] = CellState.present;
}

ubyte* tuckPoolAddr(T, size_t Count)(ref ObjectPool!(T, Count) pool, PoolHandle h)
{
    const i = heldCell(pool, h, "addr");
    pool.state[i] = CellState.present;
    return cast(ubyte*) &pool.storage[i];
}

uint tuckPoolAddress(T, size_t Count)(ref ObjectPool!(T, Count) pool, PoolHandle h)
{
    const i = heldCell(pool, h, "address");
    pool.state[i] = CellState.present;
    return cast(uint) cast(size_t) &pool.storage[i];
}

// --- the ISR-safe single-word handoff (twin of tuck_sl.nim's) ----------------------

private enum isrSlotCount = 16;
private __gshared uint[isrSlotCount] isrValue;     // core.volatile takes unsigned words
private __gshared uint[isrSlotCount] isrPending;
private __gshared uint[isrSlotCount] isrOverrun;

void tuckIsrPost(long slot, long value)
{
    if (slot < 0 || slot >= isrSlotCount) return;
    immutable i = cast(size_t) slot;
    if (volatileLoad(&isrPending[i]) != 0) { isrOverrun[i] += 1; return; }
    volatileStore(&isrValue[i], cast(uint) value);
    tuck_dmb();
    volatileStore(&isrPending[i], 1u);
}

long tuckIsrTake(long slot)
{
    if (slot < 0 || slot >= isrSlotCount) return 0;
    immutable i = cast(size_t) slot;
    if (volatileLoad(&isrPending[i]) == 0) return 0;
    auto v = cast(int) volatileLoad(&isrValue[i]);
    tuck_dmb();
    volatileStore(&isrPending[i], 0u);
    return v;
}

long tuckIsrOverruns(long slot)
{
    if (slot < 0 || slot >= isrSlotCount) return 0;
    return volatileLoad(&isrOverrun[cast(size_t) slot]);
}

/// Text to the board's console, NUL-terminated a piece at a time.
void tuckPuts(scope const(char)[] s) nothrow @nogc
{
    char[256] b;
    size_t i = 0;
    while (i < s.length)
    {
        size_t n = 0;
        while (n < b.length - 1 && i < s.length) b[n++] = s[i++];
        b[n] = 0;
        tuck_board_puts(b.ptr);
    }
}
