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
public import tuck_holders;   // who is connected to a resource (tuckrt_d/tuck_holders.d)

extern (C) nothrow @nogc
{
    void tuck_board_puts(const(char)* s);
    noreturn tuck_fatal(const(char)* msg);
    noreturn tuck_board_exit(int rc);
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

/// `msg`, then its caller's place in the generated code on the next line;
/// with --debug-lines `tuck sim` reads the Tuck line the emitter wrote there.
noreturn tuckFatalAt(string file, size_t line, scope const(char)[] msg) nothrow @nogc
{
    char[12] d;
    size_t k = d.length;
    size_t v = line;
    do { d[--k] = cast(char)('0' + v % 10); v /= 10; } while (v != 0 && k > 0);
    tuckFatal(msg, "\n  at ", file, ":", d[k .. $]);
}

void tuckOutOfBounds(ptrdiff_t index, ptrdiff_t length, string op, string file = __FILE_FULL_PATH__, size_t line = __LINE__) nothrow @nogc
{
    tuckFatalAt(file, line, "index out of bounds");
}

void tuckSeqBounds(ptrdiff_t index, ptrdiff_t length, string op, string file = __FILE_FULL_PATH__, size_t line = __LINE__) nothrow @nogc
{
    if (index < 0 || index >= length) tuckOutOfBounds(index, length, op, file, line);
}

void tuckOverflowTrap(string ty, string op, string file = __FILE_FULL_PATH__, size_t line = __LINE__) nothrow @nogc
{
    tuckFatalAt(file, line, "arithmetic overflow on a [trapping] integer");
}

void tuckDivTrap(string ty, string op, string file = __FILE_FULL_PATH__, size_t line = __LINE__) nothrow @nogc
{
    tuckFatalAt(file, line, "division by zero");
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

void tuckDepthExceeded(string name, ptrdiff_t limit) nothrow @nogc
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
    uint err;
    T value;
}

bool ok(T)(TuckResult!T r) { return r.status == TuckStatus.Ok; }

TuckResult!T tok(T)(T v) { return TuckResult!T(TuckStatus.Ok, 0, v); }

TuckResult!TuckUnit tokVoid() { return TuckResult!TuckUnit(TuckStatus.Ok); }

TuckResult!T terr(T)(uint code)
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

TuckResult!T tfwd(T)(TuckStatus status, uint err)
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

/// A drop (rule D), as in tuckrt_d: free what `v` owns, deeply, and leave it
/// empty. A block this runtime did not make (a literal, a slice) stays.
void tuckDrop(T)(ref T v)
{
    import std.traits : isDynamicArray, isStaticArray, hasIndirections;
    static if (__traits(hasMember, T, "tuckFree")) v.tuckFree();
    else static if (isDynamicArray!T)
    {
        alias E = typeof(v[0]);
        static if (hasIndirections!E && !is(E == immutable))
            foreach (ref x; v) tuckDrop(x);
        seqFree(v.ptr);
        v = null;
    }
    else static if (isStaticArray!T) { foreach (ref x; v) tuckDrop(x); }
    else static if (is(T == struct)) { foreach (ref f; v.tupleof) tuckDrop(f); }
}

/// An overwrite: the new value is built, then the old one dropped (rule D).
void tuckReplace(T)(ref T place, T value) { tuckDrop(place); place = value; }

// --- checked arithmetic (twin of the hosted tuckArith) -------------------------

enum OvOp { Add, Sub, Mul }
enum OvPolicy { Trap, Wrap, Sat }

pragma(inline, true)
T tuckDivI(T)(T a, T b, string tn, string file = __FILE_FULL_PATH__, size_t line = __LINE__)
{
    if (b == 0) tuckDivTrap(tn, "/i", file, line);
    static if (!__traits(isUnsigned, T))
        if (b == -1 && a == T.min) tuckOverflowTrap(tn, "/i", file, line);
    return cast(T)(a / b);
}

pragma(inline, true)
T tuckModI(T)(T a, T b, string tn, string file = __FILE_FULL_PATH__, size_t line = __LINE__)
{
    if (b == 0) tuckDivTrap(tn, "%", file, line);
    static if (!__traits(isUnsigned, T))
        if (b == -1) return 0;
    return cast(T)(a % b);
}

T tuckArith(T, OvOp op, OvPolicy pol)(T a, T b, string tn, string file = __FILE_FULL_PATH__, size_t line = __LINE__)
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
            tuckOverflowTrap(tn, op == OvOp.Add ? "+" : op == OvOp.Sub ? "-" : "*", file, line);
        else static if (pol == OvPolicy.Sat)
            return high ? T.max : T.min;
    }
    return r;
}

pragma(inline, true)
T tuckFlt(T)(T v) { return v; }

/// A number on its way into a type that may not hold it
/// (compiler/lowering_conversions). Has `T` this one, a float's fraction dropped?
pragma(inline, true)
private bool holds(T, S)(S v) nothrow @nogc
{
    static if (__traits(isFloating, S))
    {
        const double f = v, lo = cast(double) T.min, hi = cast(double) T.max;
        return (f > lo - 1 || f == lo) && f < hi + 1;
    }
    else static if (__traits(isUnsigned, S)) return cast(ulong) v <= cast(ulong) T.max;
    else static if (__traits(isUnsigned, T)) return v >= 0 && cast(ulong) v <= T.max;
    else return cast(long) v >= T.min && cast(long) v <= T.max;
}

/// One it does not hold stops the program,
pragma(inline, true)
T tuckFit(T, S)(S v, string tn, string file = __FILE_FULL_PATH__, size_t line = __LINE__) nothrow @nogc
{
    if (!holds!T(v)) tuckOverflowTrap(tn, "conversion", file, line);
    return cast(T) v;
}

/// ...or becomes the nearest one: `[saturating]`.
pragma(inline, true)
T tuckClamp(T, S)(S v, string tn, string file = __FILE_FULL_PATH__, size_t line = __LINE__) nothrow @nogc
{
    if (holds!T(v)) return cast(T) v;
    static if (__traits(isFloating, S))
        if (v != v) tuckOverflowTrap(tn, "conversion", file, line);     // no number is near NaN
    return v < 0 ? T.min : T.max;
}

/// A type parameter's value: an integer's low bits, a float that must fit.
pragma(inline, true)
T tuckLow(T, S)(S v, string tn, string file = __FILE_FULL_PATH__, size_t line = __LINE__) nothrow @nogc
{
    static if (__traits(isFloating, S)) return tuckFit!T(v, tn, file, line);
    else return cast(T) v;
}

// --- bit operations (twin of the hosted ones; std/bits.tuck) --------------------
// Tuck has no bitwise operators: std/bits declares these as postfix calls. The
// drone's DShot and CRSF code is written against them, which is how their
// absence here was found (a footprint measurement could not build it on D).

/// `f64ToBits` and its twins (std/bits): the same bits read as `T`.
T tuckBits(T, S)(S v) nothrow @nogc if (T.sizeof == S.sizeof) { return *cast(T*) &v; }
ulong bitAnd(ulong a, ulong b) nothrow @nogc { return a & b; }
ulong bitOr(ulong a, ulong b) nothrow @nogc { return a | b; }
ulong bitXor(ulong a, ulong b) nothrow @nogc { return a ^ b; }
ulong bitNot(ulong a) nothrow @nogc { return ~a; }

ptrdiff_t popCount(ulong a) nothrow @nogc { import core.bitop : popcnt; return popcnt(a); }
ptrdiff_t leadingZeros(ulong a) nothrow @nogc { import core.bitop : bsr; return a == 0 ? 64 : 63 - bsr(a); }
ptrdiff_t trailingZeros(ulong a) nothrow @nogc { import core.bitop : bsf; return a == 0 ? 64 : bsf(a); }
ulong rotateLeft(ulong a, ptrdiff_t by) nothrow @nogc
{
    immutable n = cast(uint)(by & 63);
    return n == 0 ? a : (a << n) | (a >> (64 - n));
}
ulong rotateRight(ulong a, ptrdiff_t by) nothrow @nogc
{
    immutable n = cast(uint)(by & 63);
    return n == 0 ? a : (a >> n) | (a << (64 - n));
}
ulong byteSwap(ulong a) nothrow @nogc { import core.bitop : bswap; return bswap(a); }

/// A shift at or past the width is 0, not undefined (as hosted).
ulong shiftLeft(ulong a, ptrdiff_t by) nothrow @nogc
{
    if (by >= 64 || by < 0) return 0;
    return a << by;
}

ulong shiftRight(ulong a, ptrdiff_t by) nothrow @nogc
{
    if (by >= 64 || by < 0) return 0;
    return a >> by;
}

// --- Seq and Array access -------------------------------------------------------

ref T tuckAt(T)(T[] items, ptrdiff_t index, string file = __FILE_FULL_PATH__, size_t line = __LINE__)
{
    tuckSeqBounds(index, cast(ptrdiff_t) items.length, "at", file, line);
    return items[cast(size_t) index];
}

T at(T)(T[] items, ptrdiff_t index, string file = __FILE_FULL_PATH__, size_t line = __LINE__) { return tuckAt(items, index, file, line); }

void tuckSetAt(T)(ref T[] items, ptrdiff_t index, T value, string file = __FILE_FULL_PATH__, size_t line = __LINE__)
{
    tuckSeqBounds(index, cast(ptrdiff_t) items.length, "setAt", file, line);
    items[cast(size_t) index] = value;
}

/// The edge of a recursive sum (#205), as in tuckrt_d: one pointer to a block
/// of its own, to every rule a Seq of exactly one.
struct TuckEdge(T)
{
    T* at;
    enum tuckEdgeOf = true;
    ref inout(T) opIndex(ptrdiff_t index) inout
    {
        tuckSeqBounds(index, 1, "at");
        return *at;
    }
    @property ptrdiff_t length() const { return 1; }
    void tuckFree()
    {
        if (at is null) return;
        tuckDrop(*at);
        free(cast(void*) at);
        at = null;
    }
    TuckEdge tuckDup() { return at is null ? this : tuckEdge!T(tuckCopy(*at)); }
    bool opEquals(const TuckEdge o) const
    {
        if (at is o.at) return true;
        if (at is null || o.at is null) return false;
        return *at == *o.at;
    }
}

TuckEdge!T tuckEdge(T)(auto ref T v)
{
    auto p = cast(T*) malloc(T.sizeof);
    if (p is null) tuckFatal("tuck heap exhausted");
    (cast(ubyte*) p)[0 .. T.sizeof] = (cast(ubyte*) &v)[0 .. T.sizeof];
    return TuckEdge!T(p);
}

ref T tuckAt(T)(TuckEdge!T e, ptrdiff_t index, string file = __FILE_FULL_PATH__, size_t line = __LINE__)
{
    tuckSeqBounds(index, 1, "at", file, line);
    return *e.at;
}

void tuckSetAt(T)(ref TuckEdge!T e, ptrdiff_t index, T value, string file = __FILE_FULL_PATH__, size_t line = __LINE__)
{
    tuckSeqBounds(index, 1, "setAt", file, line);
    tuckDrop(*e.at);
    *e.at = value;
}

void setAt(T)(ref T[] items, ptrdiff_t index, T value, string file = __FILE_FULL_PATH__, size_t line = __LINE__) { tuckSetAt(items, index, value, file, line); }

/// std/seq's `takeOut`: the element at `index`, moved out; `none` is left.
TuckResult!T takeOut(T)(TuckResult!T[] items, ptrdiff_t index, string file = __FILE_FULL_PATH__, size_t line = __LINE__)
{
    tuckSeqBounds(index, cast(ptrdiff_t) items.length, "takeOut", file, line);
    TuckResult!T value = items[cast(size_t) index];
    items[cast(size_t) index] = tnone!T();
    return value;
}

/// std/seq's `swap`: two elements trade places; nothing is copied.
void swap(T)(T[] items, ptrdiff_t a, ptrdiff_t b, string file = __FILE_FULL_PATH__, size_t line = __LINE__)
{
    tuckSeqBounds(a, cast(ptrdiff_t) items.length, "swap", file, line);
    tuckSeqBounds(b, cast(ptrdiff_t) items.length, "swap", file, line);
    T t = items[cast(size_t) a];
    items[cast(size_t) a] = items[cast(size_t) b];
    items[cast(size_t) b] = t;
}

T tuckArrayAt(T, size_t N)(T[N] items, ptrdiff_t index, string file = __FILE_FULL_PATH__, size_t line = __LINE__)
{
    tuckSeqBounds(index, cast(ptrdiff_t) N, "at", file, line);
    return items[cast(size_t) index];
}

void tuckArraySetAt(T, size_t N)(ref T[N] items, ptrdiff_t index, T value, string file = __FILE_FULL_PATH__, size_t line = __LINE__)
{
    tuckSeqBounds(index, cast(ptrdiff_t) N, "setAt", file, line);
    items[cast(size_t) index] = value;
}

ptrdiff_t getLength(T)(T x) { return cast(ptrdiff_t) x.length; }

ptrdiff_t count(T)(T[] items) { return cast(ptrdiff_t) items.length; }

/// A new seq of `items` then `value`: nothing shared with `items`.
T[] push(T)(T[] items, T value)
{
    auto r = tuckCopy(items);
    tuckPush(r, value);
    return r;
}

// --- frames ------------------------------------------------------------------
//
// Task frames come from one fixed block, as Nim's and Odin's do: bumped once,
// then reused through a free list per size. More live frames than the block
// holds is a PANIC, not a frame that silently never runs.

// Sized from the program by the compiler (board_build.metalSizing), in a
// module written beside it: 0 when no fn is a frame.
import tuck_cfg : tuckFrameHeap;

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
        tuckFatal("tuck frame heap exhausted: more live tasks than its bytes hold");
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
    uint holder;     /// who runs in it (tuck_holders): a task's own, or the caller's
}

/// A task's result: `waiter` is the awaiting frame, or tuckSlDone once the
/// task is done (the hosted runtime's twin, tuckrt_d/tuck_sl.d).
struct TuckSlot(T)
{
    T value;
    TuckFrameHdr* waiter;
}

enum TuckFrameHdr* tuckSlDone = cast(TuckFrameHdr*) 1;
bool tuckSlDoneYet(T)(TuckSlot!T* s) { return s.waiter is tuckSlDone; }
void tuckSlArm(T)(TuckSlot!T* s) { s.waiter = null; }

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
    const holder = tuckHolderCur;   // each stage sets its own; the driver is itself after
    while (h.fn !is null) h = h.fn(h.env);
    tuckHolderCur = holder;
}

void tuckTurn() {}              // nothing here is on a stack of its own
void tuckTurnEnds() {}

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

void tuckSlSignal(T)(TuckSlot!T* s)
{
    auto w = s.waiter;
    s.waiter = tuckSlDone;
    if (w !is null) tuckSlReady(w);
}

void tuckSlComplete(T)(TuckSlot!T* s, T v)
{
    s.value = v;
    tuckSlSignal(s);
}

/// The slot is not signalled: the frame's finish does that last.
void tuckSlFinish(T)(TuckSlot!T* slot, T* dest, T v)
{
    if (slot !is null) slot.value = v;
    else if (dest !is null) *dest = v;
}

TuckHop tuckSlAwait(T)(TuckFrameHdr* f, TuckSlot!T* s, TuckStageFn next)
{
    f.stage = next;
    if (s.waiter is tuckSlDone) return TuckHop(next, cast(void*) f);
    s.waiter = f;
    return TuckHop.init;
}

/// Main awaiting a task: drive the ready frames until the slot is filled.
T tuckSlAwaitMain(T)(TuckSlot!T* s)
{
    while (!tuckSlDoneYet(s)) tuckSlRunAll();
    return s.value;
}

/// No helper stack on a board: a pausing statement runs inline.
TuckHop tuckSlOnStack(TuckFrameHdr* f, TuckStageFn next, void function(void*) body)
{
    f.stage = next;
    body(cast(void*) f);
    tuckSlReady(f);             // the others next: it may have taken any time
    return TuckHop.init;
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
    uint holder;          // the actor as a holder of resources, once it has one
}

import tuck_cfg : tuckMaxActors;   // exactly the program's running actors

private __gshared ActorSlot[tuckMaxActors] actorSlots;
private __gshared size_t actorSlotCount;

private TuckHop actorFrameStage(void* env)
{
    auto slot = cast(ActorSlot*) env;
    immutable saved = tuck_irq_save();
    slot.queued = false;
    tuck_irq_restore(saved);
    // run as the actor: one lasting holder of what its handlers use
    if (slot.holder == 0) slot.holder = tuckHolderNew();
    tuckHolderCur = slot.holder;
    while (slot.drain()) {}
    return TuckHop.init;
}

void* tuckStartActorFrame(DrainProc drain, string name = "")
{
    if (actorSlotCount >= tuckMaxActors) tuckFatal("more actors than the runtime's 16 slots");
    auto slot = &actorSlots[actorSlotCount++];
    slot.drain = drain;
    slot.frame.stage = &actorFrameStage;
    slot.queued = true;
    tuckSlReady(&slot.frame);
    return cast(void*) slot;
}

void* tuckStartActor(DrainProc drain, string name = "") { return tuckStartActorFrame(drain); }

/// A read of another actor's field: one thread, so nothing can be changing it.
T tuckAsk(T, A...)(void* handle, T function(A) read, A at) { return read(at); }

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

/// Nothing is ready: sleep until an interrupt, unless something became ready
/// or `pred` came true meanwhile.
/// The check and the sleep happen with interrupts masked: an interrupt that
/// lands between "nothing is ready" and WFI would otherwise run first, ready a
/// frame or make `pred` true, and the core would then sleep through it, waiting
/// for an interrupt that may never come (the last byte on a UART: uart_rx timed
/// out on Odin in CI). WFI still wakes on an interrupt pending while masked;
/// unmasking then runs it.
private void tuckIdleUnless(bool function() pred)
{
    immutable saved = tuck_irq_save();
    if (!tuckSlHasReady() && !pred()) tuck_wfi();
    tuck_irq_restore(saved);
}

/// `reads`, the other actors `pred` reads, matters only where actors have
/// threads: here `pred` is tested between any two steps.
void tuckWaitOn(void* handle, bool function() pred, scope string[] reads...)
{
    while (!pred())
    {
        if (!tuckSlRunOne())
        {
            if (tuck_bind_count == 0)
                tuckFatal("waitUntil: nothing left to run and the condition is still false");
            tuckIdleUnless(pred);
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
            tuckIdleUnless(pred);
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

void tuckIsrPost(ptrdiff_t slot, ptrdiff_t value)
{
    if (slot < 0 || slot >= isrSlotCount) return;
    immutable i = cast(size_t) slot;
    if (volatileLoad(&isrPending[i]) != 0) { isrOverrun[i] += 1; return; }
    volatileStore(&isrValue[i], cast(uint) value);
    tuck_dmb();
    volatileStore(&isrPending[i], 1u);
}

ptrdiff_t tuckIsrTake(ptrdiff_t slot)
{
    if (slot < 0 || slot >= isrSlotCount) return 0;
    immutable i = cast(size_t) slot;
    if (volatileLoad(&isrPending[i]) == 0) return 0;
    auto v = cast(int) volatileLoad(&isrValue[i]);
    tuck_dmb();
    volatileStore(&isrPending[i], 0u);
    return v;
}

ptrdiff_t tuckIsrOverruns(ptrdiff_t slot)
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

void print(string s) { tuckPuts(s); }
void printLine(string s) { tuckPuts(s); tuckPuts("\n"); }
void printError(string s) { printLine(s); }     // a board has one log
void tuckEcho(T)(T x)
{
    auto text = toStr(x);
    printLine(text);
    free(cast(void*) text.ptr);
}
noreturn exit(long code) { tuck_board_exit(cast(int)(code & 0xFF)); }

// --- std/math, by picolibc's libm --------------------------------------------

private extern (C) nothrow @nogc
{
    pragma(mangle, "sqrt") double c_sqrt(double x);
    pragma(mangle, "pow") double c_pow(double x, double y);
    pragma(mangle, "sin") double c_sin(double x);
    pragma(mangle, "cos") double c_cos(double x);
    pragma(mangle, "log") double c_log(double x);
}
double sqrt(double value) { return c_sqrt(value); }
double pow(double base, double exp) { return c_pow(base, exp); }
double sin(double value) { return c_sin(value); }
double cos(double value) { return c_cos(value); }
double ln(double value) { return c_log(value); }

// std/hash — FNV-1a, 64-bit. Same algorithm as errCode above (32-bit);
// this is the runtime, arbitrary-length variant.
ulong hash(string data)
{
    ulong h = 14695981039346656037UL;
    foreach (char c; data)
        h = (h ^ cast(ulong) c) * 1099511628211UL;
    return h;
}

// splitmix64's finalizer: spreads an integer's bits so the low ones, which a
// table indexes by, depend on all of them. The same on every backend.
ulong tuckMix(ulong x)
{
    ulong z = x + 0x9e3779b97f4a7c15UL;
    z = (z ^ (z >> 30)) * 0xbf58476d1ce4e5b9UL;
    z = (z ^ (z >> 27)) * 0x94d049bb133111ebUL;
    return z ^ (z >> 31);
}

// What table keys are hashed under. A board has no entropy to make its own of.
private enum ulong[2] tuckKeySeed = [0x736f6d6570736575UL, 0x646f72616e646f6dUL];

// SipHash-1-3 of `data` under the run's seed.
ulong tuckSip(string data)
{
    ulong v0 = tuckKeySeed[0] ^ 0x736f6d6570736575UL, v1 = tuckKeySeed[1] ^ 0x646f72616e646f6dUL;
    ulong v2 = tuckKeySeed[0] ^ 0x6c7967656e657261UL, v3 = tuckKeySeed[1] ^ 0x7465646279746573UL;
    void round()
    {
        v0 += v1; v2 += v3;
        v1 = (v1 << 13 | v1 >> 51) ^ v0;
        v3 = (v3 << 16 | v3 >> 48) ^ v2;
        v0 = v0 << 32 | v0 >> 32;
        v2 += v1; v0 += v3;
        v1 = (v1 << 17 | v1 >> 47) ^ v2;
        v3 = (v3 << 21 | v3 >> 43) ^ v0;
        v2 = v2 << 32 | v2 >> 32;
    }
    void mix(ulong word) { v3 ^= word; round(); v0 ^= word; }
    ulong word = 0;
    foreach (i, char c; data)
    {
        word |= cast(ulong) c << ((i & 7) * 8);
        if ((i & 7) == 7) { mix(word); word = 0; }
    }
    mix(word | cast(ulong) data.length << 56);
    v2 ^= 0xff;
    round(); round(); round();
    return v0 ^ v1 ^ v2 ^ v3;
}

// The hash of any key a table can hold, under the run's seed: a string by its
// bytes, an integer, bool or enum by value, anything else by its text.
ulong hashKey(T)(T key)
{
    static if (is(T == string)) return tuckSip(key);
    else static if (__traits(isIntegral, T) || is(T == bool) || is(T == enum))
        return tuckMix(cast(ulong) key ^ tuckKeySeed[0]);
    else return tuckSip(toStr(key));
}

// --- the error policy and stubs (twins of tuckrt_d/tuck_rt.d's) ------------------

void tuckReportUnhandled(uint code, string site)
{
    Words w;
    w.put("TUCK UNHANDLED: error ");
    w.put(cast(long) code);
    w.put(" at ");
    w.put(site);
    w.put("\n");
    tuckPuts(w.text());
}

__gshared void function(uint, string) tuckUnhandledHook;

void tuckRouteUnhandled(uint code, string site)
{
    if (tuckUnhandledHook !is null) tuckUnhandledHook(code, site);
    else tuckReportUnhandled(code, site);
}

/// A stub (`pending:` or `...`) was reached: tuck_rt.nim's tuckPending.
void tuckPending(string name, bool route, bool stop)
{
    tuckPuts("TUCK PENDING: ");
    tuckPuts(name);
    tuckPuts(" invoked (not implemented)\n");
    if (route) tuckRouteUnhandled(0x29C502AA /* NotImplemented */, name);
    if (stop) tuckFatal("TUCK PENDING: stopped at ", name);
}

// --- slabs and arenas (twin of the hosted ones; board-sized) ---------------------
//
// The hosted slab's cells come from the GC; here from picolibc's heap. A
// page is 8 chunk pointers and a chunk 256 bytes, as on Nim and Odin: a
// host's 64 KiB chunk would not fit a board's RAM.

struct SlabRef { uint slot; uint gen; }

struct SlabCell(T)
{
    uint gen;
    int link;      // SLAB_LIVE while it holds a value; else next free + 1 (0 = end)
    T value;
}

enum int SLAB_LIVE = -1;
enum uint SLAB_PAGE_SHIFT = 3;
enum uint SLAB_PAGE_N = 1u << SLAB_PAGE_SHIFT;
enum uint SLAB_TOP_N = 64;
enum size_t SLAB_CHUNK_BYTES = 256;

template slabChunkShift(T)
{
    enum uint slabChunkShift = () {
        uint s = 0;
        while ((2u << s) * SlabCell!T.sizeof <= SLAB_CHUNK_BYTES) s++;
        return s;
    }();
}

private void* slabZeroed(size_t n)
{
    auto p = cast(ubyte*) malloc(n);
    if (p is null) tuckFatal("tuck heap exhausted");
    foreach (i; 0 .. n) p[i] = 0;
    return p;
}

private void slabStale(string name, uint slot)
{
    Words w;
    w.put("stale reference to cell "); w.put(slot);
    tuckSlabMisuse(name, w.text);
}

struct SlabChunked(T)
{
    alias Chunk = SlabCell!T*;
    alias Page = Chunk[SLAB_PAGE_N];
    string name;
    Page*[SLAB_TOP_N] top;
    uint len;
    int freeHead;
    ptrdiff_t live;

    private enum uint cs = slabChunkShift!T;

    SlabCell!T* cellAt(uint i)
    {
        auto pg = top.ptr[i >> (cs + SLAB_PAGE_SHIFT)];
        return (*pg).ptr[(i >> cs) & (SLAB_PAGE_N - 1)] + (i & ((1u << cs) - 1));
    }

    uint grow()
    {
        immutable i = len;
        if ((i & ((1u << cs) - 1)) == 0)
        {
            immutable pi = i >> (cs + SLAB_PAGE_SHIFT);
            if (pi >= SLAB_TOP_N)
            {
                Words w;
                w.put("full ("); w.put(i); w.put(" cells)");
                tuckSlabMisuse(name, w.text);
            }
            if (top[pi] is null) top[pi] = cast(Page*) slabZeroed(Page.sizeof);
            immutable ci = (i >> cs) & (SLAB_PAGE_N - 1);
            if ((*top[pi])[ci] is null)
                (*top[pi])[ci] = cast(SlabCell!T*) slabZeroed(SlabCell!T.sizeof << cs);
        }
        len++;
        return i;
    }
}

struct SlabFixed(T, size_t N)
{
    string name;
    SlabCell!T[N] cells;
    uint len;
    int freeHead;
    ptrdiff_t live;

    SlabCell!T* cellAt(uint i) { return cells.ptr + i; }
    uint grow() { return len++; }
}

struct SlabSeq(T)
{
    string name;
    SlabCell!T* cells;
    size_t cap;
    uint len;
    int freeHead;
    ptrdiff_t live;

    SlabCell!T* cellAt(uint i) { return cells + i; }
    uint grow()
    {
        if (len == cap)
        {
            immutable n = cap == 0 ? 8 : cap * 2;
            auto p = cast(SlabCell!T*) realloc(cells, n * SlabCell!T.sizeof);
            if (p is null) tuckFatal("tuck heap exhausted");
            foreach (k; cap .. n) p[k] = SlabCell!T.init;
            cells = p;
            cap = n;
        }
        return len++;
    }
}

private uint slabTake(S)(ref S s)
{
    if (s.freeHead != 0)
    {
        immutable i = cast(uint)(s.freeHead - 1);
        s.freeHead = s.cellAt(i).link;
        return i;
    }
    return s.grow();
}

private SlabRef slabFill(S, T)(ref S s, uint i, T v)
{
    auto c = s.cellAt(i);
    c.gen++;
    c.link = SLAB_LIVE;
    c.value = v;
    s.live++;
    return SlabRef(i, c.gen);
}

SlabRef tuckSlabNew(T)(ref SlabChunked!T s, T v) { return slabFill(s, slabTake(s), v); }
SlabRef tuckSlabNew(T)(ref SlabSeq!T s, T v) { return slabFill(s, slabTake(s), v); }

TuckResult!SlabRef tuckSlabNew(T, size_t N)(ref SlabFixed!(T, N) s, T v)
{
    if (s.freeHead == 0 && s.len >= N) return tnone!SlabRef();
    return tok(slabFill(s, slabTake(s), v));
}

auto tuckSlabCell(S)(ref S s, SlabRef r)
{
    if (r.slot >= s.len) slabStale(s.name, r.slot);
    auto c = s.cellAt(r.slot);
    if (c.link != SLAB_LIVE || c.gen != r.gen) slabStale(s.name, r.slot);
    return c;
}

bool tuckSlabLive(S)(ref S s, SlabRef r)
{
    if (r.slot >= s.len) return false;
    auto c = s.cellAt(r.slot);
    return c.link == SLAB_LIVE && c.gen == r.gen;
}

void tuckSlabFree(S)(ref S s, SlabRef r)
{
    auto c = tuckSlabCell(s, r);
    c.link = s.freeHead;
    s.freeHead = cast(int) r.slot + 1;
    s.live--;
}

void tuckSlabReset(S)(ref S s) { s.len = 0; s.freeHead = 0; s.live = 0; }

void tuckSlabRelease(S)(ref S s) {}

ptrdiff_t tuckSlabCount(S)(ref S s) { return s.live; }

struct ArenaBudget { ptrdiff_t size; ptrdiff_t used; }

TuckResult!SlabRef tuckArenaNew(T)(ref SlabChunked!T s, ref ArenaBudget b, ptrdiff_t cost, T v)
{
    if (b.used + cost > b.size) return tnone!SlabRef();
    b.used += cost;
    return tok(tuckSlabNew(s, v));
}

/// Never-freed cells are not reported on a board.
void tuckSlabReport(S)(ref S s) {}

// --- the system layer (twin of the hosted runtime's) -----------------------------

/// `lease.release`: the buffer is the CPU's again; a barrier.
void tuckLeaseRelease(uint lease) { tuck_dmb(); }

/// The run-time shadow of each part's protocol state; zero is `start`.
__gshared ubyte[64] tuckPartStates;

void tuckPartEnter(ptrdiff_t slot, ptrdiff_t code) {
    volatileStore(&tuckPartStates[cast(size_t) slot], cast(ubyte) code);
}

bool tuckPartIs(ptrdiff_t slot, ptrdiff_t code) {
    return volatileLoad(&tuckPartStates[cast(size_t) slot]) == code;
}

/// `lend B to X` / `take B from X`: a buffer changes hands; a barrier.
void tuckHandover() { tuck_dmb(); }

/// The system layer's shares: a slot each, typed at use, inside its `lock`.
__gshared long[64] tuckShares;

// --- Seq storage on picolibc's heap ---------------------------------------------
//
// A block this runtime made carries a header before its first element: a
// magic word and its capacity in elements, so a push grows it in place and
// a block it did not make (a literal in flash, a slice of an array) is
// copied rather than resized.

private enum ulong seqMagic = 0x5455434B53455131UL;   // "TUCKSEQ1"

private struct SeqHead { ulong magic; size_t cap; size_t pad; }

private T* seqAlloc(T)(size_t cap)
{
    auto h = cast(SeqHead*) malloc(SeqHead.sizeof + cap * T.sizeof);
    if (h is null) tuckFatal("tuck heap exhausted");
    h.magic = seqMagic;
    h.cap = cap;
    return cast(T*)(h + 1);
}

private SeqHead* seqHeadOf(T)(T* p)
{
    // A block's elements start on 8 bytes; a slice of a str may start anywhere,
    // and a board traps on an unaligned read.
    if (p is null || (cast(size_t) p & 7) != 0) return null;
    auto h = (cast(SeqHead*) p) - 1;
    return h.magic == seqMagic ? h : null;
}

private void seqFree(T)(T* p)
{
    auto h = seqHeadOf(p);
    if (h is null) return;
    h.magic = 0;
    free(h);
}

/// A Seq built from its elements.
T[] tuckSeqOf(T, size_t N)(auto ref T[N] a)
{
    auto p = seqAlloc!T(N < 4 ? 4 : N);
    foreach (i; 0 .. N) p[i] = a[i];
    return p[0 .. N];
}

/// A `str`'s own bytes, in a block of its own (tuckrt_d's twin; druntime's
/// `idup` is not there under -betterC).
string tuckStrOwned(string s) { return cast(string) tuckDupSeq!char(s); }

/// A Seq of plain values, copied.
T[] tuckDupSeq(T)(const(T)[] v)
{
    auto p = seqAlloc!T(v.length < 4 ? 4 : v.length);
    foreach (i; 0 .. v.length) p[i] = cast(T) v[i];
    return p[0 .. v.length];
}

/// Room for `want` elements in `xs`'s own block.
private void seqGrow(T)(ref T[] xs, size_t want)
{
    auto h = seqHeadOf(xs.ptr);
    if (h !is null && h.cap >= want) return;
    immutable n = xs.length;
    immutable cap = want < 4 ? 4 : want;
    if (h !is null)
    {
        auto nh = cast(SeqHead*) realloc(h, SeqHead.sizeof + cap * T.sizeof);
        if (nh is null) tuckFatal("tuck heap exhausted");
        nh.cap = cap;
        xs = (cast(T*)(nh + 1))[0 .. n];
        return;
    }
    auto p = seqAlloc!T(cap);
    foreach (i; 0 .. n) p[i] = xs[i];
    xs = p[0 .. n];
}

void tuckPush(T)(ref T[] xs, T v)
{
    immutable n = xs.length;
    seqGrow(xs, n < 2 ? 4 : (n + 1 > n * 2 ? n + 1 : n * 2));
    xs = xs.ptr[0 .. n + 1];
    xs[n] = v;
}

void tuckReserve(T)(ref T[] xs, ptrdiff_t extra)
{
    if (extra > 0) seqGrow(xs, xs.length + cast(size_t) extra);
}

void tuckPushFilled(T)(ref T[] xs, T v)
{
    xs = xs.ptr[0 .. xs.length + 1];
    xs[$ - 1] = v;
}

/// A copy that shares no storage with `v` (rule G), as in tuckrt_d.
T tuckCopy(T)(T v)
{
    import std.traits : isDynamicArray, isStaticArray;
    static if (__traits(hasMember, T, "tuckDup")) return v.tuckDup();
    else static if (isDynamicArray!T)
    {
        alias E = typeof(v[0]);
        static if (is(E == immutable)) return tuckStrOwned(v);
        else
        {
            auto p = seqAlloc!E(v.length < 4 ? 4 : v.length);
            foreach (i, ref x; v) p[i] = tuckCopy(x);
            return p[0 .. v.length];
        }
    }
    else static if (isStaticArray!T || is(T == struct))
    {
        T r = v;
        static if (isStaticArray!T) foreach (i; 0 .. T.length) r[i] = tuckCopy(v[i]);
        else foreach (i, _; v.tupleof) r.tupleof[i] = tuckCopy(v.tupleof[i]);
        return r;
    }
    else return v;
}

/// `a ~ b` for str, on the heap.
string tuckCat(string a, string b)
{
    immutable n = a.length + b.length;
    if (n == 0) return "";
    auto p = seqAlloc!char(n);
    foreach (i; 0 .. a.length) p[i] = a[i];
    foreach (i; 0 .. b.length) p[a.length + i] = b[i];
    return cast(string) p[0 .. n];
}

void tuckStrAppend(ref string s, string t)
{
    if (t.length == 0) return;
    char[] m = cast(char[]) s;
    immutable n = m.length;
    seqGrow(m, n + t.length < 32 ? 32 : (n + t.length) * 2);
    m = m.ptr[0 .. n + t.length];
    foreach (i; 0 .. t.length) m[n + i] = t[i];
    s = cast(string) m;
}

// --- std/str (twin of tuckrt_d's, in tuckrt_c's words: no Phobos here) ------------

private extern (C) nothrow @nogc
{
    int snprintf(char* s, size_t n, const(char)* fmt, ...);
    double strtod(const(char)* s, char** end);
    int atoi(const(char)* s);
}

private string textOf(scope const(char)[] s) { return tuckStrOwned(cast(string) s); }

string tuckIntText(bool neg, ulong u)
{
    char[24] buf = void;
    size_t i = buf.length;
    do { buf[--i] = cast(char)('0' + u % 10); u /= 10; } while (u > 0);
    if (neg) buf[--i] = '-';
    return textOf(buf[i .. $]);
}

/// One rule on every backend (A67): the fewest digits that read back as the
/// same number, laid out as Python's `repr` lays them out.
string tuckFloatText(double x, bool single)
{
    if (x != x) return textOf("nan");
    if (x == double.infinity) return textOf("inf");
    if (x == -double.infinity) return textOf("-inf");
    immutable neg = x < 0 || (x == 0 && 1 / x < 0);
    if (x == 0) return textOf(neg ? "-0.0" : "0.0");
    char[64] buf = 0;
    foreach (p; 0 .. 18)
    {
        snprintf(buf.ptr, buf.length, "%.*e", cast(int) p, x);
        immutable back = strtod(buf.ptr, null);
        if (single ? cast(float) back == cast(float) x : back == x) break;
    }
    char[32] d = void;
    char[64] o = void;
    int n = 0, len = 0;
    size_t c = 0;
    for (; buf[c] != 0 && buf[c] != 'e'; c++) if (buf[c] >= '0' && buf[c] <= '9') d[n++] = buf[c];
    immutable int e = buf[c] != 0 ? atoi(buf.ptr + c + 1) : 0;
    while (n > 1 && d[n - 1] == '0') n--;
    void put(char ch) { o[len++] = ch; }
    if (neg) put('-');
    if (e >= -4 && e < 16)
    {
        if (e >= 0)
        {
            foreach (i; 0 .. e + 1) put(i < n ? d[i] : '0');
            put('.');
            if (n <= e + 1) put('0');
            foreach (i; e + 1 .. n) put(d[i]);
        }
        else
        {
            put('0'); put('.');
            foreach (i; 0 .. -e - 1) put('0');
            foreach (i; 0 .. n) put(d[i]);
        }
    }
    else
    {
        put(d[0]);
        if (n > 1) put('.');
        foreach (i; 1 .. n) put(d[i]);
        put('e'); put(e < 0 ? '-' : '+');
        immutable a = e < 0 ? -e : e;
        if (a >= 100) put(cast(char)('0' + a / 100));
        put(cast(char)('0' + a / 10 % 10)); put(cast(char)('0' + a % 10));
    }
    return textOf(o[0 .. len]);
}

string toStr(T)(T value)
{
    static if (is(T == enum))
    {
        static foreach (m; __traits(allMembers, T))
            if (value == __traits(getMember, T, m)) return textOf(m);
        return textOf("?");
    }
    else static if (is(T == bool)) return textOf(value ? "true" : "false");
    else static if (is(T == double)) return tuckFloatText(value, false);
    else static if (is(T == float)) return tuckFloatText(value, true);
    else static if (is(T : const(char)[])) return textOf(value);
    else static if (is(T : long) || is(T : ulong))
        return tuckIntText(value < 0, value < 0 ? -cast(ulong) value : cast(ulong) value);
    else
    {
        import tuck_text : tuckValueText;
        return tuckValueText(value);
    }
}

ptrdiff_t byteCount(string t) { return cast(ptrdiff_t) t.length; }
string fromBytes(ubyte[] bytes) { return textOf(cast(const(char)[]) bytes); }

ubyte byteAt(string t, ptrdiff_t index, string file = __FILE_FULL_PATH__, size_t line = __LINE__)
{
    tuckSeqBounds(index, cast(ptrdiff_t) t.length, "byteAt", file, line);
    return cast(ubyte) t[cast(size_t) index];
}

string charAt(string s, ptrdiff_t index, string file = __FILE_FULL_PATH__, size_t line = __LINE__)
{
    tuckSeqBounds(index, cast(ptrdiff_t) s.length, "charAt", file, line);
    return textOf(s[cast(size_t) index .. cast(size_t) index + 1]);
}

int ord(string ch, string file = __FILE_FULL_PATH__, size_t line = __LINE__)
{
    tuckSeqBounds(0, cast(ptrdiff_t) ch.length, "ord", file, line);
    return cast(int) ch[0];
}

bool containsChar(string s, string ch)
{
    for (size_t i = 0; i + ch.length <= s.length; i++) if (s[i .. i + ch.length] == ch) return true;
    return false;
}

/// A line ends at \n, \r or \r\n; a last one with no end still counts.
string[] splitLines(string s)
{
    string[] r;
    size_t from = 0;
    for (size_t i = 0; i < s.length; i++)
    {
        if (s[i] != '\n' && s[i] != '\r') continue;
        tuckPush(r, textOf(s[from .. i]));
        if (s[i] == '\r' && i + 1 < s.length && s[i + 1] == '\n') i++;
        from = i + 1;
    }
    if (from < s.length) tuckPush(r, textOf(s[from .. $]));
    return r;
}

string joinStr(string[] parts, string sep)
{
    size_t n = parts.length > 1 ? sep.length * (parts.length - 1) : 0;
    foreach (p; parts) n += p.length;
    if (n == 0) return "";
    auto o = seqAlloc!char(n);
    size_t at = 0;
    foreach (i, p; parts)
    {
        if (i > 0) foreach (c; sep) o[at++] = c;
        foreach (c; p) o[at++] = c;
    }
    return cast(string) o[0 .. n];
}

/// The whole text must be the number; blanks around it are not.
TuckResult!double parseFloat(string t)
{
    if (t.length == 0) return tnone!double();
    foreach (c; t) if (c == ' ' || (c >= '\t' && c <= '\r') || c == 'x' || c == 'X' || c == 'p' || c == 'P')
        return tnone!double();
    auto z = tuckCat(t, "\0");
    char* end;
    immutable v = strtod(z.ptr, &end);
    immutable whole = end == z.ptr + t.length;
    tuckDrop(z);
    return whole ? tok(cast(double) v) : tnone!double();
}

// --- resource tables (twin of tuckrt_d's, without the collector's `~=`) ----------

/// When the closing fn runs. The handle dies at `finish` whichever is in force,
/// so buggy code behaves the same way in every mode.
enum RtResourcePolicy : ubyte
{
    Strict, /// at `finish`. Deterministic; the embedded/debug default
    Lazy,   /// at the inline watermark sweep
    Exit,   /// at the program's end
}

/// What a CAPPED table does when it fills.
enum RtOnFull : ubyte
{
    Absent, /// report absence; the caller decides (the default)
    Error,  /// stop, naming the kind and its cap
}

/// Closes the object in row `h`.
alias ResourceCloser = void function(SlabRef h);

enum RowState : ubyte
{
    Free,
    Open,
    Finished, /// `finish`ed, not closed yet
}

struct ResourceRow(T)
{
    RowState state;
    uint gen;        /// moves on at `finish` and at each new tenancy
    int prev, next;  /// the rows acquired before and after it, plus one; a free
                     /// row's `next` is the next free one
    ResourceCloser close;
    string site;     /// where it was acquired: the report's whole value
    uint* holders;   /// who is connected to it (tuck_holders)
    int nHolders, capHolders;
    int pending;     /// handles passed on and not yet received
    T value;         /// the object
}

/// The registry for one resource kind, and its objects, a row each. A handle is
/// a plain value, the row's number and which tenancy of the row it was handed
/// out for, so one kept past its object's life is caught, not followed.
struct ResourceTable(T, size_t N)
{
    string kind;
    int cap;         /// 0 = it grows; >0 = the bound, and `N`
    RtResourcePolicy policy;
    RtOnFull onFull; /// only consulted when `cap` > 0
    int sweepBatch;  /// 0 = close every finished one; >0 = that many
    static if (N > 0) ResourceRow!T[N] fixed;
    else ResourceRow!T*[] grown;   /// a row never moves
    int len;         /// rows used so far
    int free;        /// the first free one, plus one
    int last;        /// the newest open one, plus one; closed first at the end
    int count, finishedCount;

    ResourceRow!T* rowAt(size_t i) @trusted
    {
        static if (N > 0) return fixed.ptr + i;
        else return grown.ptr[i];
    }
}

/// A row to fill: a freed one first, else one more.
private int takeRow(T, size_t N)(ref ResourceTable!(T, N) t)
{
    if (t.free != 0)
    {
        const i = t.free - 1;
        t.free = t.rowAt(i).next;
        return i;
    }
    static if (N == 0) tuckPush(t.grown, cast(ResourceRow!T*) slabZeroed((ResourceRow!T).sizeof));
    return t.len++;
}

/// Is the object `h` was handed out for still there to be used?
bool resourceOpen(T, size_t N)(ref ResourceTable!(T, N) t, SlabRef h)
{
    if (h.slot >= t.len) return false;
    auto r = t.rowAt(h.slot);
    return r.state != RowState.Free && r.gen == h.gen;
}

/// The row `h` names, if its object has not been finished.
ResourceRow!T* resourceRow(T, size_t N)(ref ResourceTable!(T, N) t, SlabRef h)
{
    if (!resourceOpen(t, h))
    {
        Words w;
        w.put("this handle is already finished (slot "); w.put(h.slot); w.put(")");
        tuckFatal("TUCK RESOURCE [", t.kind, "]: ", w.text);
    }
    return t.rowAt(h.slot);
}

/// The cap is the leak alarm as much as the budget: a table that FILLS is a bug
/// surfacing early. Shed load or stop is the kind's own `on_full`.
private bool resourceRoom(T, size_t N)(ref ResourceTable!(T, N) t)
{
    // A full table that sweeps lazily closes what is finished first.
    if (t.cap > 0 && t.count >= t.cap && t.policy == RtResourcePolicy.Lazy) resourceSweep(t);
    if (t.cap == 0 || t.count < t.cap) return true;
    if (t.onFull == RtOnFull.Error)
    {
        Words w;
        w.put("table is full (cap "); w.put(t.cap);
        w.put(") and the kind declares `on_full: error`");
        tuckFatal("TUCK RESOURCE [", t.kind, "]: ", w.text);
    }
    return false;
}

/// `v`, held until it is finished; absent when the table is full.
TuckResult!SlabRef acquireResource(T, size_t N)(ref ResourceTable!(T, N) t, T v,
                                                string site, ResourceCloser close)
{
    if (!resourceRoom(t)) { tuckDrop(v); return tnone!SlabRef(); }
    const i = takeRow(t);
    auto r = t.rowAt(i);
    r.state = RowState.Open;
    r.gen++;
    r.prev = t.last;
    r.next = 0;
    r.close = close;
    r.site = site;
    r.value = v;
    r.nHolders = 0;
    r.pending = 0;
    if (t.last != 0) t.rowAt(t.last - 1).next = i + 1;
    t.last = i + 1;
    t.count++;
    auto h = SlabRef(i, r.gen);
    rowConnect(t, h, tuckHolderCur);   // whoever acquires it holds it
    return tok(h);
}

/// `who` holds row `h` from here on, once.
private void rowConnect(T, size_t N)(ref ResourceTable!(T, N) t, SlabRef h, uint who)
{
    auto r = t.rowAt(h.slot);
    foreach (i; 0 .. r.nHolders) if (r.holders[i] == who) return;
    r.holders = grown(r.holders, r.nHolders, r.capHolders);
    r.holders[r.nHolders++] = who;
    holderAdd(who, &leaveErased!(T, N), cast(void*) &t, h.slot, h.gen);
}

/// `who` no longer holds row `h`; false if it did not.
private bool rowDisconnect(T, size_t N)(ref ResourceTable!(T, N) t, SlabRef h, uint who)
{
    auto r = t.rowAt(h.slot);
    foreach (i; 0 .. r.nHolders)
        if (r.holders[i] == who)
        {
            r.holders[i] = r.holders[--r.nHolders];
            return true;
        }
    return false;
}

private void leaveErased(T, size_t N)(void* t, uint slot, uint gen, uint who)
{
    leaveAs(*cast(ResourceTable!(T, N)*) t, SlabRef(slot, gen), who, false);
}

/// Close one object, then give up its row. It is out of the open list first: a
/// closing fn may itself acquire and finish.
private void resourceLetGo(T, size_t N)(ref ResourceTable!(T, N) t, int i)
{
    auto r = t.rowAt(i);
    if (r.prev != 0) t.rowAt(r.prev - 1).next = r.next;
    if (r.next != 0) t.rowAt(r.next - 1).prev = r.prev; else t.last = r.prev;
    if (r.state == RowState.Finished) t.finishedCount--;
    r.state = RowState.Open;           // for the closing fn, whose handle this is
    r.close(SlabRef(i, r.gen));
    tuckDrop(r.value);
    grownFree(r.holders);
    r.capHolders = 0;
    r.state = RowState.Free;
    r.next = t.free;
    t.free = i + 1;
    t.count--;
}

/// Close finished objects, up to `sweepBatch` of them (0 = all).
private void resourceSweep(T, size_t N)(ref ResourceTable!(T, N) t)
{
    int left = t.sweepBatch > 0 ? t.sweepBatch : t.len;
    for (int i = 0; i < t.len && left > 0; i++)
        if (t.rowAt(i).state == RowState.Finished) { resourceLetGo(t, i); left--; }
}

/// The last connection is gone: every copy of `h` is dead from here on,
/// whatever the policy says about when the object is closed.
private void closeRow(T, size_t N)(ref ResourceTable!(T, N) t, SlabRef h)
{
    t.rowAt(h.slot).gen++;
    t.rowAt(h.slot).state = RowState.Finished;
    t.finishedCount++;
    final switch (t.policy)
    {
        case RtResourcePolicy.Strict: resourceLetGo(t, cast(int) h.slot); break;
        // Swept inline, once ~75% of the cap is finished: no thread, no actor.
        case RtResourcePolicy.Lazy:
            if (t.cap > 0 && t.finishedCount * 4 >= t.cap * 3) resourceSweep(t);
            break;
        case RtResourcePolicy.Exit: break;
    }
}

/// `who`'s connection to `h` ends; the last one out closes it.
private void leaveAs(T, size_t N)(ref ResourceTable!(T, N) t, SlabRef h, uint who, bool listed)
{
    if (!resourceOpen(t, h) || !rowDisconnect(t, h, who)) return;
    if (listed) holderDrop(who, cast(void*) &t, h.slot, h.gen);
    auto r = t.rowAt(h.slot);
    if (r.nHolders == 0 && r.pending == 0) closeRow(t, h);
}

/// `finish h, kind`: the running holder's connection ends.
void finishResource(T, size_t N)(ref ResourceTable!(T, N) t, SlabRef h)
{
    leaveAs(t, h, tuckHolderCur, true);
}

/// `h` is given to a task or an actor (the hosted runtime's twin).
void resourcePass(T, size_t N)(ref ResourceTable!(T, N) t, SlabRef h, bool last)
{
    if (!resourceOpen(t, h)) return;
    t.rowAt(h.slot).pending++;
    if (last && rowDisconnect(t, h, tuckHolderCur))
        holderDrop(tuckHolderCur, cast(void*) &t, h.slot, h.gen);
}

void resourcePass(T, size_t N)(ref ResourceTable!(T, N) t, TuckResult!SlabRef h, bool last)
{
    if (h.status == TuckStatus.Ok) resourcePass(t, h.value, last);
}

/// A task or an actor receives `h`: the running holder is connected to it.
void resourceClaim(T, size_t N)(ref ResourceTable!(T, N) t, SlabRef h)
{
    if (!resourceOpen(t, h)) return;
    auto r = t.rowAt(h.slot);
    if (r.pending > 0) r.pending--;
    rowConnect(t, h, tuckHolderCur);
}

void resourceClaim(T, size_t N)(ref ResourceTable!(T, N) t, TuckResult!SlabRef h)
{
    if (h.status == TuckStatus.Ok) resourceClaim(t, h.value);
}

/// The program's end: say what is still open, then close everything, last
/// acquired first (a TLS session before the socket under it).
void shutdownResources(T, size_t N)(ref ResourceTable!(T, N) t)
{
    while (t.last != 0) resourceLetGo(t, t.last - 1);
}
