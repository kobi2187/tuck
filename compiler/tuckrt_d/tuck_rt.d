// compiler/tuckrt_d/tuck_rt.d
//
// The Tuck runtime for the D backend — the counterpart of tuck_rt.nim (Nim)
// and tuckrt/tuck_rt.odin (Odin). Copied beside the emitted .d files by
// `tuck c --dlang`; emitted code reaches it as `import rt = tuck_rt;`.
//
// Grown lazily: a helper exists here only once emitted code actually calls
// it. Semantics must match tuck_rt.nim exactly — where D offers a native
// construct with identical behaviour (templates over $-stringification,
// writeln), it is used; where semantics would drift, the Nim shape is ported.
module tuck_rt;

import std.stdio : stdout;
import std.conv : text, to;
import std.array : join;
import core.sys.posix.unistd : pipe2, read, write, posixClose = close;
import core.atomic : cas, atomicLoad, atomicStore, atomicFence;

// The coroutine engine is a separate file but the SAME facade: emitted code
// reaches everything through `rt`, so tuck_rt re-exports it — mirroring
// tuck_rt.nim, which fronts tuck_async the same way.
public import tuck_coro;
public import tuck_sl;   // frames and stages: --concurrency:stackless (#216)
public import tuck_arena;
public import tuck_holders;   // who is connected to a resource (tuck_holders.d)
import tuck_say : tuckSay;

/// MEMORY IS THE PROGRAM'S. The ownership rules decide every copy, move and
/// drop (compiler/ownership_write.nim) and the emitted program carries them
/// out; the collector does not run. It stays the allocator, and it collects
/// only when an allocation would otherwise fail, which makes a missed drop
/// a cost and never a crash.
shared static this() {
    import core.memory : GC;
    GC.disable();
    tuckArenaInit();
}

/// Nor does it at the end of the program, where D would have it look once more.
/// It stops every thread for that, and goes on to take the heap away while a
/// worker is still waking up from the stop: the program crashed (#350).
extern (C) __gshared string[] rt_options = ["gcopt=cleanup:none"];

/// `-version=tuckTrack`: the bytes the program allocated and never freed,
/// reported at exit (the allocation tracker's counterpart on Odin). Zero
/// when the ownership rules' drops free everything. Without the version
/// both calls are nothing.
private ulong tuckLeakBase;
void tuckLeakMark() {
    version (tuckTrack) {
        import core.memory : GC;
        // The allocator keeps a little state the first time a size class is
        // used (measured: 16 bytes at a program's first array literal). That
        // is not the program's, so every size is used once, and freed, before
        // the baseline is taken.
        // Every size class there is, up to 2 KB (dmd 2.112's bins: 16 ... 816,
        // 1024, 1360, 2048), and one past it.
        foreach (n; [1, 2, 3, 4, 8, 16, 24, 48, 60, 100, 170, 300, 360, 500, 700,
                     1000, 1300, 2000, 4000]) {
            auto w = new ubyte[](n); tuckFreeBlock(cast(void*) w.ptr);
            auto v = new long[](n); tuckFreeBlock(cast(void*) v.ptr);
        }
        tuckLeakBase = GC.stats().usedSize;
    }
}
int tuckLeakCheck(int rc) {
    version (tuckTrack) {
        import core.memory : GC;
        auto used = GC.stats().usedSize;
        if (used > tuckLeakBase) {
            tuckSay("TUCK-ALLOC: ", cast(ulong) (used - tuckLeakBase), " bytes never freed");
            return 90;
        }
    }
    return rc;
}

/// A drop (rule D): free what a value of `T` owns, deeply, and leave it
/// empty. A slice's block, each element first when they own storage, a
/// struct's fields, a payload sum's live variant (the `tuckFree` the emitter
/// gives every one). `tuckFreeBlock` leaves what the collector did not
/// allocate (a literal) and a slice into the middle of a block alone.
void tuckDrop(T)(ref T v) {
    import core.memory : GC;
    import std.traits : isDynamicArray, isStaticArray, hasIndirections;
    static if (__traits(hasMember, T, "tuckFree")) {
        v.tuckFree();
    } else static if (isDynamicArray!T) {
        alias E = typeof(v[0]);
        static if (hasIndirections!E && !is(E == immutable))
            foreach (ref x; v) tuckDrop(x);
        tuckFreeBlock(cast(void*) v.ptr);
        v = null;
    } else static if (isStaticArray!T) {
        foreach (ref x; v) tuckDrop(x);
    } else static if (is(T == struct)) {
        foreach (ref f; v.tupleof) tuckDrop(f);
    }
}

/// An overwrite that drops the old value (rule D): the new one is built
/// first (it is the argument), then the old one is dropped, then stored.
void tuckReplace(T)(ref T place, T value) {
    tuckDrop(place);
    place = value;
}

/// Move `xs` into an arena block of room for `room` elements (when that is
/// small enough), freeing the block it left. False: too big, the caller grows
/// it the collector's way.
private bool tuckArenaMove(T)(ref T[] xs, size_t room) {
    immutable bytes = room * T.sizeof;
    auto q = tuckArenaAlloc(bytes);
    if (q is null) return false;
    auto n = xs.length;
    if (n) tuckBytesCopy(q, xs.ptr, n * T.sizeof);
    auto old = xs.ptr;
    xs = (cast(T*) q)[0 .. n];
    if (old !is null) tuckFreeBlock(cast(void*) old);
    return true;
}

/// A list literal `[a, b]` as a Seq: the elements are laid out on the stack
/// (a static array) and copied into one arena block. Big or compile-time
/// literals stay the collector's.
T[] tuckSeqOf(T, size_t N)(auto ref T[N] a) {
    if (!__ctfe && N * T.sizeof <= 4096) {
        auto q = tuckArenaAlloc(N * T.sizeof);
        if (q !is null) {
            tuckBytesCopy(q, a.ptr, N * T.sizeof);
            return (cast(T*) q)[0 .. N];
        }
    }
    return a[].dup;
}

/// A `str`'s own bytes: a literal's new owner frees them (rule G).
string tuckStrOwned(string s) { return s.idup; }

/// `.dup` of a Seq of plain values, into the arena when small.
T[] tuckDupSeq(T)(const(T)[] v) {
    if (v.length && v.length * T.sizeof <= 1048576) {
        auto q = tuckArenaAlloc(v.length * T.sizeof);
        if (q !is null) {
            tuckBytesCopy(q, v.ptr, v.length * T.sizeof);
            return (cast(T*) q)[0 .. v.length];
        }
    }
    return v.dup;
}

/// A guarded buffer's pages (compiler/tuckrt_c/tuck_region.c, linked from the
/// runtime's C archive). Only the wrapper a C fn taking a `BufRead` or a
/// `BufWrite` gets (compiler/extern_bufs.nim) calls these.
struct TuckRegion {
    void* base;
    ubyte* start;   // the bytes; the pages around them are unmapped
    long size;
    long mapped;
}

extern (C) private TuckRegion tk_region_in(const(ubyte)* p, long n, const(char)* fn, const(char)* buf);
extern (C) private TuckRegion tk_region_out(long n, const(char)* fn, const(char)* buf);
extern (C) private int tk_region_fits(TuckRegion r, ulong length);
extern (C) private void tk_region_drop(TuckRegion r);

/// A copy of `bytes`, in read-only pages: what C reads. `fn` and `buf`
/// (literals, so NUL-ended) name it in the message a fault in its pages gives.
TuckRegion tuckRegionIn(const(ubyte)[] bytes, const(char)* fn, const(char)* buf) {
    return tk_region_in(bytes.length ? bytes.ptr : null, cast(long) bytes.length, fn, buf);
}

/// Zeroed room for `room` bytes: what C writes.
TuckRegion tuckRegionOut(long room, const(char)* fn, const(char)* buf) {
    return tk_region_out(room, fn, buf);
}

/// The `length` bytes C wrote, copied out, or none when that length does not
/// fit the room it was given.
ubyte[] tuckRegionTake(TuckRegion r, ulong length) {
    if (tk_region_fits(r, length) == 0) return [];
    return tuckDupSeq!ubyte(r.start[0 .. cast(size_t) length]);
}

void tuckRegionDrop(TuckRegion r) { tk_region_drop(r); }

/// `xs += v` on a Seq: grown in place; when growth moved the block, the old
/// one is freed (it was only `xs`'s). Small blocks live in the arena.
void tuckPush(T)(ref T[] xs, T v) {
    immutable n = xs.length;
    if (xs.ptr !is null && tuckArenaCapacity(xs.ptr) >= (n + 1) * T.sizeof) {
        xs = xs.ptr[0 .. n + 1];
        xs[n] = v;
        return;
    }
    if ((n + 1) * T.sizeof <= 524288 && tuckArenaMove(xs, n < 2 ? 4 : n * 2)) {
        xs = xs.ptr[0 .. n + 1];
        xs[n] = v;
        return;
    }
    auto old = xs.ptr;
    if (tuckArenaContains(old)) {          // outgrew the arena: to the collector
        auto g = new T[](n);
        g[] = xs[];
        tuckFreeBlock(cast(void*) old);
        xs = g;
        old = null;
    }
    auto before = xs.ptr;
    xs ~= v;
    if (before !is null && xs.ptr !is before) tuckFreeBlock(cast(void*) before);
}

/// Room for `extra` more elements, so the pushes of a counted loop that is
/// about to make them need not ask (append_fill). A block that had to move
/// is freed, as `tuckPush` does.
void tuckReserve(T)(ref T[] xs, long extra) {
    if (extra <= 0) return;
    immutable want = xs.length + cast(size_t) extra;
    if (xs.ptr !is null && tuckArenaCapacity(xs.ptr) >= want * T.sizeof) return;
    if (want * T.sizeof <= 1048576 && tuckArenaMove(xs, want)) return;
    if (tuckArenaContains(xs.ptr)) {
        auto g = new T[](xs.length);
        g[] = xs[];
        tuckFreeBlock(cast(void*) xs.ptr);
        xs = g;
    }
    auto old = xs.ptr;
    xs.reserve(want);
    if (old !is null && xs.ptr !is old) tuckFreeBlock(cast(void*) old);
}

/// A push whose room `tuckReserve` made before the loop: the slice grows by
/// one and the element is stored, with no call into the runtime's append.
void tuckPushFilled(T)(ref T[] xs, T v) {
    xs = xs.ptr[0 .. xs.length + 1];
    xs[$ - 1] = v;
}

/// `a ~ b` on strs: the result is a fresh block, from the arena when it fits.
string tuckCat(string a, string b) {
    immutable n = a.length + b.length;
    if (n == 0) return "";
    if (n <= 1048576) {
        auto q = cast(char*) tuckArenaAlloc(n);
        if (q !is null) {
            if (a.length) tuckBytesCopy(q, a.ptr, a.length);
            if (b.length) tuckBytesCopy(q + a.length, b.ptr, b.length);
            return cast(string) q[0 .. n];
        }
    }
    return a ~ b;
}

/// `s += t` on a str the body owns: the same, for its bytes. In place while the
/// arena block has room; otherwise a block twice the size.
void tuckStrAppend(ref string s, string t) {
    if (t.length == 0) return;
    immutable n = s.length, need = n + t.length;
    if (s.ptr !is null && tuckArenaCapacity(s.ptr) >= need) {
        tuckBytesCopy(cast(char*) s.ptr + n, t.ptr, t.length);
        s = cast(string) s.ptr[0 .. need];
        return;
    }
    if (need <= 524288) {
        auto q = cast(char*) tuckArenaAlloc(need < 32 ? 32 : need * 2);
        if (q !is null) {
            if (n) tuckBytesCopy(q, s.ptr, n);
            tuckBytesCopy(q + n, t.ptr, t.length);
            auto old = s.ptr;
            s = cast(string) q[0 .. need];
            if (old !is null) tuckFreeBlock(cast(void*) old);
            return;
        }
    }
    auto before = s.ptr;
    s ~= t;
    if (before !is null && s.ptr !is before) tuckFreeBlock(cast(void*) before);
}

/// A deep copy (rule G): a value of `T` that shares no storage with `v`. A
/// slice gets a new buffer, a `str` its own bytes, a struct each field
/// copied, a payload sum its live variant (the `tuckDup` the emitter gives
/// every one). References (classes, pointers: slab refs, actors) are shared.
T tuckCopy(T)(T v) {
    import std.traits : isDynamicArray, isStaticArray, isPointer;
    static if (__traits(hasMember, T, "tuckDup")) {
        return v.tuckDup();
    } else static if (isDynamicArray!T) {
        alias E = typeof(v[0]);
        static if (is(E == immutable)) return tuckCat(v, "");   // a str: its own bytes
        else {
            E[] r;
            if (v.length && v.length * E.sizeof <= 4096) {
                auto q = tuckArenaAlloc(v.length * E.sizeof);
                if (q !is null) {
                    tuckBytesZero(q, v.length * E.sizeof);
                    r = (cast(E*) q)[0 .. v.length];
                }
            }
            if (r.length != v.length) r = new E[](v.length);
            foreach (i, ref x; v) r[i] = tuckCopy(x);
            return r;
        }
    } else static if (isStaticArray!T) {
        T r = v;
        foreach (i; 0 .. T.length) r[i] = tuckCopy(v[i]);
        return r;
    } else static if (is(T == struct)) {
        T r = v;
        foreach (i, _; v.tupleof) r.tupleof[i] = tuckCopy(v.tupleof[i]);
        return r;
    } else {
        return v;
    }
}

// std/console — terminal I/O (rt-implemented externs).
version (Android) {
    // An app's stdout goes nowhere on Android: output is logcat's, tagged
    // with the module's name (tuck_logtag.d, written by `tuck build
    // --target:android-*`), as the Nim and Odin runtimes do. `print`
    // gathers a line until `printLine` ends it.
    import tuck_say : tuckLog;
    private char[] tuckLogPending;   // per thread, as module variables are in D
    void print(string s) { tuckLogPending ~= s; }
    void printLine(string s) {
        if (tuckLogPending.length == 0) { tuckLog(4, s); return; }   // ANDROID_LOG_INFO
        tuckLogPending ~= s;
        tuckLog(4, tuckLogPending);
        tuckLogPending.length = 0;
    }
    void printError(string s) { tuckLog(6, s); }   // ANDROID_LOG_ERROR
} else {
    void print(string s) { stdout.write(s); stdout.flush(); }
    void printLine(string s) { stdout.writeln(s); }
    void printError(string s) {
        import std.stdio : stderr;
        stderr.writeln(s);   // host only: the Android branch logs
        stderr.flush();
    }
}

// `toStr` — the universal stringifier. tuck_rt.nim spells it `$value`; D's
// std.conv.text is the same "any value to its display form" operation.
// The text of a float: ONE rule on every backend (A67), written out the same
// in tuck_rt.nim, which explains it. Digits from C's snprintf and strtod;
// the layout is Python's `repr`.
private string tuckFloatLayout(bool neg, string digits, long exp) {
    while (digits.length > 1 && digits[$ - 1] == '0') digits = digits[0 .. $ - 1];
    immutable n = cast(long) digits.length;
    string body;
    if (exp >= -4 && exp < 16) {
        if (exp >= 0) {
            if (n <= exp + 1) {
                body = digits;
                foreach (_; 0 .. exp + 1 - n) body ~= '0';
                body ~= ".0";
            } else {
                body = digits[0 .. exp + 1] ~ "." ~ digits[exp + 1 .. $];
            }
        } else {
            body = "0.";
            foreach (_; 0 .. -exp - 1) body ~= '0';
            body ~= digits;
        }
    } else {
        body = digits[0 .. 1];
        if (n > 1) body ~= "." ~ digits[1 .. $];
        immutable e = exp < 0 ? -exp : exp;
        body ~= exp < 0 ? "e-" : "e+";
        if (e < 10) body ~= '0';
        body ~= text(e);
    }
    return neg ? "-" ~ body : body;
}

string tuckFloatText(double x, bool single) {
    import core.stdc.stdio : snprintf;
    import core.stdc.stdlib : strtod;
    import std.math : isNaN, isInfinity, signbit;
    import std.conv : to;
    if (isNaN(x)) return "nan";
    if (isInfinity(x)) return x > 0 ? "inf" : "-inf";
    immutable neg = signbit(x) != 0;
    if (x == 0) return neg ? "-0.0" : "0.0";
    char[64] buf;
    foreach (p; 0 .. 18) {
        snprintf(buf.ptr, buf.length, "%.*e", cast(int) p, x);
        immutable back = strtod(buf.ptr, null);
        if ((single && cast(float) back == cast(float) x) || (!single && back == x)) break;
    }
    import core.stdc.string : strlen;
    string t = buf[0 .. strlen(buf.ptr)].idup;
    string digits;
    size_t i = 0;
    if (t[i] == '-') i++;
    while (i < t.length && t[i] != 'e') {
        if (t[i] != '.') digits ~= t[i];
        i++;
    }
    long exp = to!long(t[i + 1 .. $][0] == '+' ? t[i + 2 .. $] : t[i + 1 .. $]);
    return tuckFloatLayout(neg, digits, exp);
}

string toStr(T)(T value) {
    import std.traits : isIntegral, isSigned;
    import tuck_text : tuckValueText;
    static if (is(T == double)) return tuckFloatText(value, false);
    else static if (is(T == float)) return tuckFloatText(value, true);
    else static if (isIntegral!T && !is(T == enum)) {
        static if (isSigned!T) return tuckIntText(value < 0, value < 0 ? -cast(ulong) value : cast(ulong) value);
        else return tuckIntText(false, cast(ulong) value);
    }
    else static if (is(T == enum) || is(T == bool) || is(T == char) || is(T : const(char)[])) return text(value);
    else return tuckValueText(value);
}

/// An integer as decimal text without std.conv's formatting machinery, into
/// an arena block when it fits (most integers' text does).
string tuckIntText(bool neg, ulong u) {
    char[24] buf = void;
    size_t i = buf.length;
    if (u == 0) buf[--i] = '0';
    while (u > 0) { buf[--i] = cast(char)('0' + u % 10); u /= 10; }
    if (neg) buf[--i] = '-';
    immutable n = buf.length - i;
    auto q = cast(char*) tuckArenaAlloc(n);
    char[] out_ = q !is null ? q[0 .. n] : new char[](n);
    out_[] = buf[i .. $];
    return cast(string) out_;
}

// !T is a result, ?T is an option: absence is a first-class state, not a
// reserved error code. !T uses Ok/Err, ?T uses Ok/Absent, !?T may be any.
//
// A VALUE carrier, deliberately — not a D exception. Tuck's `raise` returns
// a value and `expr?` inspects a status; exceptions unwind non-locally,
// which is a different semantic, so the identical-construct rule does not
// reach them here. Same three fields as tuck_rt.nim and tuck_rt.odin.
enum TuckStatus : ubyte
{
    Ok,
    Err,
    Absent,
}

/// Payload for a fn returning `!void` — a struct with no fields, matching
/// Odin's TuckUnit and Nim's `tuple[]`.
struct TuckUnit {}

struct TuckResult(T)
{
    TuckStatus status;
    uint err;     /// app-wide error code; meaningful only when status == Err
    T value;
}

bool ok(T)(TuckResult!T r) { return r.status == TuckStatus.Ok; }

TuckResult!T tok(T)(T v)
{
    return TuckResult!T(TuckStatus.Ok, 0, v);
}

TuckResult!TuckUnit tokVoid()
{
    return TuckResult!TuckUnit(TuckStatus.Ok);
}

TuckResult!T terr(T)(uint code)
{
    TuckResult!T r;
    r.status = TuckStatus.Err;
    r.err = code;
    return r;
}

/// `[v; N]` (R8): N copies of a scalar. `T[N] r = v` is D's block
/// initialisation — for a zero, the zeroed storage, not a loop.
T[N] tuckFill(T, size_t N)(T v)
{
    T[N] r = v;
    return r;
}

/// `Actor.pingUs {withinMs: n}` — the actor's answer delay in microseconds, or
/// absent when it did not answer in time. The probe is tuck_coro's; the result
/// type is here because that module cannot see TuckResult.
TuckResult!long tuckPingUs(void* handle, long withinMs)
{
    immutable ns = tuckPingNs(handle, withinMs);
    return ns < 0 ? tnone!long() : tok(ns / 1000);
}

TuckResult!T tnone(T)()
{
    TuckResult!T r;
    r.status = TuckStatus.Absent;
    return r;
}

/// `?` propagation: forward failure OR absence unchanged (status-preserving).
TuckResult!T tfwd(T)(TuckStatus status, uint err)
{
    TuckResult!T r;
    r.status = status;
    r.err = err;
    return r;
}

/// Checked arithmetic (issue #16, step 3; #246): `+ - *` with the
/// overflow policy the author's type chose — trap (the default), wrap or
/// saturate. Value semantics, never stripped in release.
enum OvOp { Add, Sub, Mul }
enum OvPolicy { Trap, Wrap, Sat }

void tuckOverflowTrap(string ty, string op)
{
    import core.stdc.stdlib : exit;
    import std.stdio : stdout;
    stdout.flush();
    tuckSay("Arithmetic overflow on ", ty, ": ", op);
    exit(1);
}

/// Integer `/i` or `%` by zero stops at the site with exit 1, as an overflow
/// trap does, on every backend (audit Y2: D died on SIGFPE, exit 136).
void tuckDivTrap(string ty, string op)
{
    import std.stdio : stdout;
    import core.stdc.stdlib : exit;
    stdout.flush();
    tuckSay("Division by zero on ", ty, ": ", op);
    exit(1);
}

/// `a /i b`, truncating; the minimum divided by -1 faults on the host, so it
/// stops as an overflow.
pragma(inline, true)
T tuckDivI(T)(T a, T b, string tn)
{
    import std.traits : isSigned;
    if (b == 0) tuckDivTrap(tn, "/i");
    static if (isSigned!T)
        if (b == -1 && a == T.min) tuckOverflowTrap(tn, "/i");
    return cast(T)(a / b);
}

/// `a % b`; the minimum mod -1 is 0, which the host's divide faults on.
pragma(inline, true)
T tuckModI(T)(T a, T b, string tn)
{
    import std.traits : isSigned;
    if (b == 0) tuckDivTrap(tn, "%");
    static if (isSigned!T)
        if (b == -1) return 0;
    return cast(T)(a % b);
}

T tuckArith(T, OvOp op, OvPolicy pol)(T a, T b, string tn)
{
    import core.checkedint : adds, addu, subs, subu, muls, mulu;
    bool over = false;
    bool high = false;      // on overflow, which end the exact result is past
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
    else static if (__traits(isUnsigned, T))
    {
        static if (op == OvOp.Add) { r = addu(a, b, over); high = true; }
        else static if (op == OvOp.Sub) { r = subu(a, b, over); high = false; }
        else { r = mulu(a, b, over); high = true; }
    }
    else
    {
        static if (op == OvOp.Add) { r = adds(a, b, over); high = b > 0; }
        else static if (op == OvOp.Sub) { r = subs(a, b, over); high = b < 0; }
        else { r = muls(a, b, over); high = (a < 0) == (b < 0); }
    }
    if (over)
    {
        static if (pol == OvPolicy.Trap)
            tuckOverflowTrap(tn,
                             op == OvOp.Add ? "+" : op == OvOp.Sub ? "-" : "*");
        else static if (pol == OvPolicy.Sat)
            return high ? T.max : T.min;
    }
    return r;
}

/// A float operand the front end must not fold. D may evaluate a constant
/// float expression in `real` precision, so `0.1 + 0.2` folded to 0.3 where
/// Nim and Odin compute the IEEE double 0.30000000000000004 (audit Y4/Y7).
/// Through this, the arithmetic is the back end's, in the operands' type.
pragma(inline, true)
T tuckFlt(T)(T v) { return v; }

/// A number on its way into a type that may not hold it
/// (compiler/lowering_conversions). Has `T` this one, a float's fraction dropped?
pragma(inline, true)
private bool holds(T, S)(S v)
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

/// `f64ToBits` and its twins (std/bits): the same bits read as `T`, a float
/// and the unsigned integer of its size. `v` is a parameter, so it has an
/// address; no pointer leaves here.
T tuckBits(T, S)(S v) if (T.sizeof == S.sizeof)
{
    return *cast(T*) &v;
}

/// One it does not hold stops the program,
pragma(inline, true)
T tuckFit(T, S)(S v, string tn)
{
    if (!holds!T(v)) tuckOverflowTrap(tn, "conversion");
    return cast(T) v;
}

/// ...or becomes the nearest one: `[saturating]`.
pragma(inline, true)
T tuckClamp(T, S)(S v, string tn)
{
    if (holds!T(v)) return cast(T) v;
    static if (__traits(isFloating, S))
        if (v != v) tuckOverflowTrap(tn, "conversion");     // no number is near NaN
    return v < 0 ? T.min : T.max;
}

/// A type parameter's value: an integer's low bits, a float that must fit.
pragma(inline, true)
T tuckLow(T, S)(S v, string tn)
{
    static if (__traits(isFloating, S)) return tuckFit!T(v, tn);
    else return cast(T) v;
}

/// An invariant violation (spec 4.7) — stop, naming the condition.
///
/// NOT `assert`: dmd's `-release` strips asserts outright, so a guard built
/// on one silently evaporates in exactly the build where a violated
/// invariant means corrupt data. ROADMAP's 2026-08-25 ruling 5 says
/// invariants stay on in release by default, opt-out only, so the check has
/// to be real code the optimiser keeps.
///
/// exit(1), NOT abort(): the same end as Nim's quit(1) and Odin's
/// os.exit(1), as tuckPoolMisuse and tuckResourceMisuse do (issue #54).
/// abort() raised SIGABRT (exit 134) where the other two exit 1 (#43).
/// A `[depth: N]` fn was entered more than N levels deep. Real code, not
/// `assert`; exit(1) like tuckInvariantFailed.
void tuckDepthExceeded(string name, long limit)
{
    import core.stdc.stdlib : exit;
    tuckSay("Recursion depth exceeded in ", name, ": limit ", limit);
    exit(1);
}

void tuckInvariantFailed(string cond, string typeName)
{
    import core.stdc.stdlib : exit;
    tuckSay("Invariant violated on ", typeName, ": ", cond);
    exit(1);
}

void tuckReportUnhandled(uint code, string site)
{
    tuckSay("TUCK UNHANDLED: error ", code, " at ", site);
}

/// The application's `on unhandled`, registered by its module constructor. A
/// partial library's shortcut sites reach it through tuckRouteUnhandled: the
/// library cannot import the application (ruling 2026-11-22).
__gshared void function(uint, string) tuckUnhandledHook;

void tuckRouteUnhandled(uint code, string site)
{
    if (tuckUnhandledHook !is null) tuckUnhandledHook(code, site);
    else tuckReportUnhandled(code, site);
}

/// A stub (`pending:` or `...`) was reached: tuck_rt.nim's tuckPending.
void tuckPending(string name, bool route, bool stop)
{
    import core.stdc.stdlib : exit;
    tuckSay("TUCK PENDING: ", name, " invoked (not implemented)");
    if (route) tuckRouteUnhandled(0x29C502AA /* NotImplemented */, name);
    if (stop)
    {
        tuckSay("TUCK PENDING: stopped at ", name);
        exit(1);
    }
}

/// Same FNV-1a fold as tuck_rt.nim's errCode, tuck_rt.odin's, and the
/// emitter's odinErrCode: stable across builds AND across backends.
uint errCode(string name)
{
    uint h = 2166136261;
    foreach (char c; name)
        h = (h ^ cast(uint) c) * 16777619;
    h &= 0x7FFF_FFFF;
    return h == 0 ? 1 : h;
}

// std/math — elementary float functions, direct passthroughs to std.math.
double sqrt(double value)
{
    import std.math : stdSqrt = sqrt;
    return stdSqrt(value);
}

double pow(double base, double exp)
{
    import std.math : stdPow = pow;
    return stdPow(base, exp);
}

double sin(double value)
{
    import std.math : stdSin = sin;
    return stdSin(value);
}

double cos(double value)
{
    import std.math : stdCos = cos;
    return stdCos(value);
}

double ln(double value)
{
    import std.math : stdLog = log;
    return stdLog(value);
}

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

// What table keys are hashed under: this run's own, so nobody outside can choose
// keys that collide (#395). Made before main, or as a library is loaded.
private __gshared ulong[2] tuckKeySeed;

shared static this()
{
    tuckEntropy(tuckKeySeed.ptr, tuckKeySeed.sizeof);
}

// `size` bytes of the operating system's entropy.
private void tuckEntropy(void* into, size_t size)
{
    import core.stdc.stdio : fclose, fopen, fread;
    import core.stdc.stdlib : exit;
    auto f = fopen("/dev/urandom", "rb");
    immutable got = f is null ? 0 : fread(into, 1, size, f);
    if (f !is null) fclose(f);
    if (got == size) return;
    tuckSay("the system gave no random bytes");
    exit(1);
}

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
    else return tuckSip(text(key));
}

// seq access. Bounds are a PRECONDITION: violating one is a program error
// that aborts with the site, not an error value (mirrors tuck_rt.nim's
// IndexDefect; D's own bounds check would say the same thing, but this
// keeps the message and the op name identical across backends).
// The failure is out of line and the check is forced inline: with the report
// in the same body, dmd would not inline it, and every `xs[i]` was a call (10%
// of fannkuch on D, by callgrind).
private noreturn tuckOutOfBounds(long index, long length, string op)
{
    // exit(1) with stdout flushed, as every Tuck trap stops (audit Y3: abort()
    // gave 134 and dropped what the program had already printed).
    import core.stdc.stdlib : exit;
    import std.stdio : stdout;
    stdout.flush();
    tuckSay(op, ": index ", index,
                   " out of bounds for seq of length ", length);
    exit(1);
}

pragma(inline, true)
private void tuckSeqBounds(long index, long length, string op)
{
    if (index < 0 || index >= length)
        tuckOutOfBounds(index, length, op);
}

/// `xs[i]` bracket sugar lowers to tuckAt/tuckSetAt, NOT to std/seq's
/// `at` — brackets are grammar, so they must work without `import seq`,
/// and the reserved `tuck` prefix keeps them clear of a user's own `at`.
/// std/seq.tuck's `at`/`setAt` stay as the explicit spelling, delegating.
/// A REFERENCE to the element, not a copy — Nim's `lent T`. By value, every
/// `xs[i].field` read copied the whole element: n-body's 56-byte record was
/// copied some 20 times per pair of planets (benches/game). A caller that
/// keeps the element (`T x = xs[i]`) still gets its own copy by assignment.
ref T tuckAt(T)(T[] items, long index)
{
    tuckSeqBounds(index, cast(long) items.length, "at");
    return items[index];
}

T at(T)(T[] items, long index)
{
    return tuckAt(items, index);
}

/// The edge of a recursive sum (`| Node({left: Tree})`, #205): to every rule
/// a Seq of exactly one, to the machine one pointer to a block of its own. A
/// slice was a header of two words and a block with a length to keep.
struct TuckEdge(T)
{
    T* at;
    enum tuckEdgeOf = true;
    ref inout(T) opIndex(long index) inout
    {
        tuckSeqBounds(index, 1, "at");
        return *at;
    }
    @property long length() const { return 1; }
    void tuckFree()                       // the drop (rule D): deep, then the block
    {
        if (at is null) return;
        tuckDrop(*at);
        if (!tuckArenaFreeStart(cast(void*) at)) tuckFreeBlock(cast(void*) at);
        at = null;
    }
    TuckEdge tuckDup()                    // the copy (rule G): its own block
    {
        return at is null ? this : tuckEdge!T(tuckCopy(*at));
    }
    bool opEquals(const TuckEdge o) const
    {
        if (at is o.at) return true;
        if (at is null || o.at is null) return false;
        return *at == *o.at;
    }
}

/// A block of the arena (the collector's when too big) holding `v`, moved in.
TuckEdge!T tuckEdge(T)(auto ref T v)
{
    auto p = cast(T*) tuckArenaAlloc(T.sizeof);
    if (p is null) p = cast(T*) (new ubyte[](T.sizeof)).ptr;
    tuckBytesCopy(p, &v, T.sizeof);
    return TuckEdge!T(p);
}

ref T tuckAt(T)(TuckEdge!T e, long index)
{
    tuckSeqBounds(index, 1, "at");
    return *e.at;
}

void tuckSetAt(T)(ref TuckEdge!T e, long index, T value)
{
    tuckSeqBounds(index, 1, "setAt");
    tuckDrop(*e.at);                      // the value it replaces is the edge's
    *e.at = value;
}

void tuckSetAt(T)(ref T[] items, long index, T value)
{
    tuckSeqBounds(index, cast(long) items.length, "setAt");
    tuckDrop(items[index]);        // the element it replaces is the Seq's
    items[index] = value;
}

void setAt(T)(ref T[] items, long index, T value)
{
    tuckSetAt(items, index, value);
}

/// std/seq's `takeOut`: the element at `index`, moved out; `none` is left.
TuckResult!T takeOut(T)(TuckResult!T[] items, long index)
{
    tuckSeqBounds(index, cast(long) items.length, "takeOut");
    TuckResult!T value = items[cast(size_t) index];
    items[cast(size_t) index] = tnone!T();
    return value;
}

/// std/seq's `swap`: two elements trade places; nothing is copied.
void swap(T)(T[] items, long a, long b)
{
    tuckSeqBounds(a, cast(long) items.length, "swap");
    tuckSeqBounds(b, cast(long) items.length, "swap");
    T t = items[cast(size_t) a];
    items[cast(size_t) a] = items[cast(size_t) b];
    items[cast(size_t) b] = t;
}

/// `Array[N, T]` needs its OWN pair, separate from tuckAt/tuckSetAt above.
/// core.array's `atFixed` cannot be a plain Tuck function using `items[i]`:
/// the bracket-index dispatch routes to whatever `fn at` is in scope, which —
/// inside `at`'s OWN body — is `at` itself, so a Tuck-body `at` for
/// `Array[N, T]` would self-recurse infinitely rather than indexing.
/// core.array's accessor calls THIS directly by name (an ordinary call, not
/// bracket sugar), so there is no body to recurse in.
T tuckArrayAt(T, size_t N)(T[N] items, long index)
{
    tuckSeqBounds(index, cast(long) N, "at");
    return items[index];
}

void tuckArraySetAt(T, size_t N)(ref T[N] items, long index, T value)
{
    tuckSeqBounds(index, cast(long) N, "setAt");
    tuckDrop(items[index]);
    items[index] = value;
}

/// Value semantics: `~` always allocates a fresh array rather than growing
/// `items` in place (unlike `~=`, which may reuse spare capacity from the
/// same backing GC block) — `items` is never mutated by this call.
long getLength(T)(T x) { return cast(long) x.length; }

long count(T)(T[] items) { return cast(long) items.length; }

long byteCount(string t) { return cast(long) t.length; }

string fromBytes(ubyte[] bytes)
{
    return cast(string) bytes.idup;
}

ubyte byteAt(string t, long index)
{
    tuckSeqBounds(index, cast(long) t.length, "byteAt");
    return cast(ubyte) t[index];
}

/// Absent, not an error: "that text is not a number" has a legitimate no.
TuckResult!double parseFloat(string t)
{
    try { return tok(to!double(t)); }
    catch (Exception) { return tnone!double(); }
}

/// One pass — `acc ~= part` on a string in a loop is O(n^2).
string joinStr(string[] parts, string sep)
{
    return parts.join(sep);
}

/// A new seq that shares nothing with `items` (its elements are copied too: a
/// str or nested seq element would otherwise be freed twice, once with each
/// seq), then `value`. `tuckPush` frees the block a growth leaves.
T[] push(T)(T[] items, T value)
{
    auto r = tuckCopy(items);
    tuckPush(r, value);
    return r;
}

/// Bit operations. Tuck has no bitwise OPERATORS — `|` is already sum-variant
/// syntax and a word operator is refused (TK-PA11) — so these are ordinary
/// postfix calls declared in std/bits.tuck, the same shape std/seq.tuck uses
/// for at/setAt. Everything that wants bits is written against them.
ulong bitAnd(ulong a, ulong b) { return a & b; }
ulong bitOr(ulong a, ulong b) { return a | b; }
ulong bitXor(ulong a, ulong b) { return a ^ b; }
ulong bitNot(ulong a) { return ~a; }

long popCount(ulong a) { import core.bitop : popcnt; return popcnt(a); }
long leadingZeros(ulong a) { import core.bitop : bsr; return a == 0 ? 64 : 63 - bsr(a); }
long trailingZeros(ulong a) { import core.bitop : bsf; return a == 0 ? 64 : bsf(a); }
ulong rotateLeft(ulong a, long by)
{
    immutable n = cast(uint)(by & 63);
    return n == 0 ? a : (a << n) | (a >> (64 - n));
}
ulong rotateRight(ulong a, long by)
{
    immutable n = cast(uint)(by & 63);
    return n == 0 ? a : (a >> n) | (a << (64 - n));
}
ulong byteSwap(ulong a) { import core.bitop : bswap; return bswap(a); }

/// A shift at or past the width is 0, not undefined — C leaves `x << 64`
/// undefined and each backend inherits that, so the guard lives here.
ulong shiftLeft(ulong a, long by)
{
    if (by >= 64 || by < 0) return 0;
    return a << by;
}

ulong shiftRight(ulong a, long by)
{
    if (by >= 64 || by < 0) return 0;
    return a >> by;
}

string charAt(string s, long index)
{
    tuckSeqBounds(index, cast(long) s.length, "charAt");
    // One allocation: `[s[index]].idup` builds the literal on the heap first,
    // and with the collector off nobody frees it.
    auto r = new char[](1);
    r[0] = s[index];
    return cast(string) r;
}

bool containsChar(string s, string ch)
{
    import std.algorithm : canFind;
    return s.canFind(ch);
}

/// A line ends at `\n`, `\r\n` or `\r`, and the last one needs no ending. Each
/// is its own copy, the caller's to free.
string[] splitLines(string s)
{
    string[] r;
    size_t from = 0;
    for (size_t i = 0; i <= s.length; i++)
    {
        immutable end = i == s.length;
        if (end ? from == s.length : s[i] != '\n' && s[i] != '\r') continue;
        tuckPush(r, s[from .. i].idup);
        if (!end && s[i] == '\r' && i + 1 < s.length && s[i + 1] == '\n') i++;
        from = i + 1;
    }
    return r;
}

/// `v echo`: a float in Tuck's one text for it, as `toStr`; the rest as D
/// prints it.
void tuckEcho(T)(T x)
{
    import std.traits : isIntegral;
    static if (is(T == enum) || is(T == bool) || isIntegral!T || is(T : const(char)[])) stdout.writeln(x);
    else
    {
        auto text = toStr(x);
        stdout.writeln(text);
        tuckDrop(text);
    }
}

int ord(string ch)
{
    tuckSeqBounds(0, cast(long) ch.length, "ord");
    return cast(int) ch[0];
}

/// Fill the CALLER's record shape from named values.
///
/// A record-returning extern (`fn argCount() -> {count: int}`) is declared in
/// Tuck, so the emitter names its own hoisted TRec struct for it — the
/// runtime cannot spell that name. Odin's runtime declares a parallel struct
/// per extern and relies on structural compatibility; D can take the shape as
/// a template parameter and assign by FIELD NAME instead, so one helper
/// serves every such extern and a field-order change cannot silently
/// mis-assign.
R tuckRec(R, names...)(typeof(mixin("R." ~ names[0])) value)
    if (names.length == 1)
{
    R r;
    mixin("r." ~ names[0] ~ " = value;");
    return r;
}

/// std/console — one line of stdin, without its newline. End of input is an
/// ERROR (IoError.EndOfInput), not absence: std/console declares it that
/// way, so a caller tells "nothing left" from "a blank line" by the status.
R readLine(R)()
{
    import std.stdio : stdin;
    alias P = typeof(R.value);
    auto line = stdin.readln();
    if (line.length == 0)
        return terr!P(errCode("console/IoError.EndOfInput"));
    while (line.length > 0 && (line[$ - 1] == '\n' || line[$ - 1] == '\r'))
        line = line[0 .. $ - 1];
    auto kept = line.idup;
    tuckFreeBlock(cast(void*) line.ptr);   // readln's buffer was only ours
    return tok(tuckRec!(P, "line")(kept));
}

/// A spinlock for the mailbox. NOT decoration: this runtime spawns one OS
/// thread per actor (tuck_coro.d's tuckStartActor), so a send from main and
/// a drain on the actor's thread genuinely race. The mailbox carried no
/// synchronisation at all until 2026-09-20 — the comment here still said
/// "cooperative on ONE thread", which stopped being true when actors got
/// their own threads and nobody updated it (KNOWN-BUGS-EVENTS.md EV-5).
///
/// A spinlock rather than a Mutex for the reason the Nim runtime measured:
/// the section is a bounds check, one array write and an index bump, and a
/// busy actor should find it free without paying a futex round trip.
struct MailboxLock
{
    private shared bool flag;

    void lock()
    {
        while (cas(&flag, false, true) == false)
            while (atomicLoad(flag)) { /* spin */ }
    }

    void unlock() { atomicStore(flag, false); }
}

/// An actor's mailbox: TWO buffers, not one ring. Senders fill `buf[cur]`;
/// the actor flips `cur` and then owns the buffer it took outright, so the
/// whole drain runs with no lock held and nothing copied out. A handover is
/// one integer write whatever the batch size.
///
/// Mirrors compiler/tuck_rt.nim. `[queue: N]` means "N messages may be
/// waiting to be picked up", and an actor may hold up to another N it has
/// already taken.
struct Mailbox(T, size_t Cap)
{
    T[2][Cap] bufStore;             // buf[which][index]
    ubyte[64] pad;                  // keeps the control block off the last
                                    // cache line of the buffers: the actor
                                    // streams one while senders hammer the
                                    // lock, and sharing a line makes them
                                    // invalidate each other for nothing
    size_t[2] fill;
    size_t cur;
    MailboxLock lock;
    size_t reserved;   /// batch mode: room held by staged runs, so a handover always fits

    /// Take everything waiting and hand it over IN PLACE. The swap happens
    /// once, up front, under the lock; every iteration after that touches a
    /// buffer no sender can reach.
    ///
    /// `fill` is cleared before the first element rather than after the
    /// last, so an early exit leaves the mailbox consistent instead of
    /// re-delivering a batch.
    int opApply(scope int delegate(ref T) dg)
    {
        lock.lock();
        immutable c = cur;
        immutable n = fill[c];
        if (n > 0)
        {
            cur = 1 - c;            // THE SWAP: the actor now owns buf[c]
            fill[c] = 0;
        }
        lock.unlock();
        foreach (i; 0 .. n)
        {
            int r = dg(bufStore[i][c]);
            if (r) return r;
        }
        return 0;
    }
}

/// Returns false when the mailbox is FULL, and the message is not taken.
///
/// What happens then is the actor's `on_full` (R6, ruled 2026-09-28), decided
/// by the send helper the compiler emits: `sendWaiting` waits for room (the
/// default), `sendAsserting` stops the program, and `drop` discards this
/// result — which is what every send did before the ruling, when a waitUntil
/// needing a dropped message spun forever.
bool enqueue(T, size_t Cap)(ref Mailbox!(T, Cap) mb, T msg)
{
    static if (tuckBatch) return enqueueStaged(mb, msg);
    else
    {
        mb.lock.lock();
        immutable c = mb.cur;
        if (mb.fill[c] >= Cap)
        {
            mb.lock.unlock();
            return false;
        }
        mb.bufStore[mb.fill[c]][c] = msg;
        mb.fill[c]++;
        mb.lock.unlock();
        return true;
    }
}

// `--actors:batch` (`-version=TuckActorsBatch`; tuck_rt.nim's TuckActorsBatch
// explains the trade). A send writes into a run STAGED by the sending thread
// for that one mailbox; the run crosses at once — one lock acquire and one
// wake for the lot — when it reaches the batch count, when it has been open
// the batch timeout (checked every tuckBatchCheckEvery sends, across every
// mailbox this thread stages for), and at every flush point: before an actor
// parks, a waitUntil, a send that found no room, and exit. The two knobs come
// from tuck_batch.d, which the driver writes beside the program: dmd's
// -version takes identifiers, not values.
//
// Nim's twin moves batch POINTERS through the mailbox, so a message is never
// copied; this copies a run into the double buffer at handover, which keeps
// the drain the emitted code already has. Order is per sender per actor,
// which is the only order Tuck promises.
version (TuckActorsBatch)
{
    import tuck_batch : tuckBatchCount, tuckBatchTimeoutMs;
    enum tuckBatch = true;
}
else
{
    enum tuckBatch = false;
    enum tuckBatchCount = 1;        // unused outside batch mode
    enum tuckBatchTimeoutMs = 0;
}
enum tuckBatchCheckEvery = 200;

/// One thread's outbound run for ONE mailbox, found through this thread's
/// flush hooks (tuck_coro.d), keyed by the mailbox. Nothing here is shared,
/// so it needs no lock of its own. On the GC heap, reached from the hooks in
/// TLS, so a message staged here keeps what it points at alive.
struct Staging(T, size_t Cap)
{
    import core.time : MonoTime;
    T[tuckBatchCount] msgs;
    size_t n;
    size_t room;        /// mailbox room this run reserved when it opened
    size_t sends;       /// counts up to the next deadline sweep
    MonoTime opened;    /// when the run took its first message
    Mailbox!(T, Cap)* mb;
}

/// Open a run: reserve up to a batch of the mailbox's room, under one lock
/// acquire. Room is `fill[cur] + reserved <= Cap`, and the actor's swap only
/// empties `cur`, so a reserved run always fits when it crosses — the
/// property Nim gets from lending batches out of a pool. False: full.
private bool openRun(T, size_t Cap)(Staging!(T, Cap)* st)
{
    import core.time : MonoTime;
    auto mb = st.mb;
    mb.lock.lock();
    immutable free = Cap - mb.fill[mb.cur] - mb.reserved;
    st.room = free < tuckBatchCount ? free : tuckBatchCount;
    mb.reserved += st.room;
    mb.lock.unlock();
    if (st.room == 0) return false;
    st.opened = MonoTime.currTime;
    return true;
}

/// Hand the staged run over whole, and give back the room it did not use.
/// True when anything crossed — whoever flushed then owes a wake.
private bool handOver(T, size_t Cap)(Staging!(T, Cap)* st)
{
    if (st.n == 0) return false;
    auto mb = st.mb;
    mb.lock.lock();
    immutable c = mb.cur;
    foreach (i; 0 .. st.n) mb.bufStore[mb.fill[c] + i][c] = st.msgs[i];
    mb.fill[c] += st.n;
    mb.reserved -= st.room;
    mb.lock.unlock();
    st.n = 0;
    st.room = 0;
    return true;
}

/// This thread's run for `mb`, made (and registered for flushing) on first use.
private Staging!(T, Cap)* stagingFor(T, size_t Cap)(ref Mailbox!(T, Cap) mb)
{
    auto key = cast(void*) &mb;
    if (auto p = tuckFindStaging(key)) return cast(Staging!(T, Cap)*) p;
    static bool flush(void* p) { return handOver(cast(Staging!(T, Cap)*) p); }
    static bool flushDue(void* p)
    {
        import core.time : MonoTime;
        static if (tuckBatchTimeoutMs <= 0) return false;
        else
        {
            auto st = cast(Staging!(T, Cap)*) p;
            if (st.n == 0) return false;
            if ((MonoTime.currTime - st.opened).total!"msecs" < tuckBatchTimeoutMs)
                return false;
            return handOver(st);
        }
    }
    auto st = new Staging!(T, Cap);
    st.mb = &mb;
    tuckRegisterFlush(&flush, &flushDue, cast(void*) st, key);
    return st;
}

private bool enqueueStaged(T, size_t Cap)(ref Mailbox!(T, Cap) mb, T msg)
{
    auto st = stagingFor(mb);
    if (st.n == 0 && !openRun(st)) return false;   // full: the actor's on_full decides
    st.msgs[st.n++] = msg;
    if (st.n == st.room) handOver(st);
    else if (++st.sends >= tuckBatchCheckEvery)
    {
        st.sends = 0;
        tuckFlushDueStaged();
    }
    return true;
}

/// Hand over what this thread staged for `mb` now: an `[urgent]` send does
/// not wait for its run to fill. A no-op outside batch mode.
void flushNow(T, size_t Cap)(ref Mailbox!(T, Cap) mb)
{
    static if (tuckBatch) handOver(stagingFor(mb));
}

/// A send to an actor declaring `on_full: wait`, the default (R6): when the
/// mailbox is full, wait for room. `msg` is built once, by the caller.
void sendWaiting(T, size_t Cap)(ref Mailbox!(T, Cap) mb, T msg, void* handle,
                                string actor)
{
    while (!enqueue(mb, msg)) tuckAwaitRoom(handle, actor);
}

/// A send to an actor declaring `on_full: assert` (R6): a full mailbox stops
/// the program.
void sendAsserting(T, size_t Cap)(ref Mailbox!(T, Cap) mb, T msg, string actor)
{
    if (!enqueue(mb, msg))
        tuckMailboxFull(actor, "the actor declares `on_full: assert` (queue: " ~
                        Cap.to!string ~ ")");
}

bool hasRoom(T, size_t Cap)(ref Mailbox!(T, Cap) mb)
{
    // Batch mode: room means this thread's run has space, or the mailbox does.
    static if (tuckBatch)
    {
        auto st = stagingFor(mb);
        if (st.n > 0 && st.n < st.room) return true;
    }
    mb.lock.lock();
    immutable r = mb.fill[mb.cur] + mb.reserved < Cap;
    mb.lock.unlock();
    return r;
}

void initMailbox(T, size_t Cap)(ref Mailbox!(T, Cap) mb) {}  // nothing to do

/// A fixed-count object pool (spec 7.2). N slots decided at compile time, so
/// the footprint is static — that is the whole point of the declaration.
///
/// `acquire` returns `?T`: exhaustion is ABSENCE, not an error. A count is a
/// real-world fact and running out is backpressure, so the caller matches on
/// it rather than handling a failure.
/// Where one cell stands. A cell STARTS ABSENT (#42): it reads absent until
/// something writes it, so zeroed storage is never read as a value of the
/// element type. Twin of tuck_rt.nim's CellState.
enum CellState : ubyte { free, absent, present }

struct ObjectPool(T, size_t Count)
{
    T[Count] storage;
    uint[Count] gen;          /// tenancy counter per cell; 0 = never handed out
    CellState[Count] state;   /// one per cell; was a ulong, capping a pool at 64
}

/// What `acquire` hands back: WHICH cell, and WHICH TENANCY of it. The value
/// used to be the cell's contents, so the cell's identity was gone by the time
/// `release` needed it — it matched by equality, every slot held the same zero
/// value, and every release freed slot 0. Same shape in all three runtimes.
struct PoolHandle
{
    int slot;
    uint gen;
}

// ---------------------------------------------------------------------------
// spec 7.4: the resource registry. The D twin of tuck_rt.nim's — same
// structure, same policies, same LIFO close-all. See the Nim copy for why
// each piece is shaped the way it is; this file states the D spelling.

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
///
/// ONE TABLE FOR THE WHOLE PROGRAM (ruled 2026-12-30): main, actors and library
/// code acquire into it and finish from it, each on its own thread. What
/// changes the table is done under its lock, and only that: a closing fn runs
/// with the lock let go, since it may wait, and may itself acquire and finish.
/// Reading an object through a handle takes no lock: the handle has one owner,
/// and a row never moves.
enum ResourceChunks = 28;   /// a growing table's: 8 << 27 rows in the last

struct ResourceTable(T, size_t N)
{
    string kind;
    int cap;         /// 0 = it grows; >0 = the bound, and `N`
    RtResourcePolicy policy;
    RtOnFull onFull; /// only consulted when `cap` > 0
    int sweepBatch;  /// 0 = close every finished one; >0 = that many
    static if (N > 0) ResourceRow!T[N] fixed;
    /// chunk k holds 8 << k rows. A row never moves, and nothing here is ever
    /// reallocated
    else ResourceRow!T*[ResourceChunks] chunks;
    int lock;        /// ATOMIC: 1 while a thread changes the table
    int len;         /// ATOMIC: rows used so far
    int free;        /// the first free one, plus one
    int last;        /// the newest open one, plus one; closed first at the end
    int count, finishedCount;

    ResourceRow!T* rowAt(size_t i) @trusted
    {
        static if (N > 0) return fixed.ptr + i;
        else
        {
            const k = chunkOf(i);
            return chunks[k] + (i - 8 * ((size_t(1) << k) - 1));
        }
    }

    void lockTable() @trusted
    {
        import core.atomic : cas, pause;
        while (!cas(cast(shared int*) &lock, 0, 1)) pause();
    }

    void unlockTable() @trusted
    {
        import core.atomic : atomicStore, MemoryOrder;
        atomicStore!(MemoryOrder.rel)(*cast(shared int*) &lock, 0);
    }
}

/// Which chunk row `i` of a growing table is in.
private size_t chunkOf(size_t i)
{
    import core.bitop : bsr;
    return bsr((i >> 3) + 1);
}

/// A row to fill: a freed one first, else one more. The table is locked.
private int takeRow(T, size_t N)(ref ResourceTable!(T, N) t)
{
    import core.atomic : atomicStore, MemoryOrder;
    if (t.free != 0)
    {
        const i = t.free - 1;
        t.free = t.rowAt(i).next;
        return i;
    }
    const i = t.len;
    static if (N == 0)
    {
        const k = chunkOf(i);
        if (i == 8 * ((1 << k) - 1)) t.chunks[k] = (new ResourceRow!T[](8 << k)).ptr;
    }
    atomicStore!(MemoryOrder.rel)(*cast(shared int*) &t.len, i + 1);
    return i;
}

/// Is the object `h` was handed out for still there to be used?
bool resourceOpen(T, size_t N)(ref ResourceTable!(T, N) t, SlabRef h)
{
    import core.atomic : atomicLoad, MemoryOrder;
    if (h.slot >= atomicLoad!(MemoryOrder.acq)(*cast(shared int*) &t.len)) return false;
    auto r = t.rowAt(h.slot);
    return r.state != RowState.Free && r.gen == h.gen;
}

/// The row `h` names, if its object has not been finished.
ResourceRow!T* resourceRow(T, size_t N)(ref ResourceTable!(T, N) t, SlabRef h)
{
    if (!resourceOpen(t, h))
    {
        import core.stdc.stdlib : exit;
        tuckSay("TUCK RESOURCE [", t.kind, "]: this handle is already finished (slot ", h.slot, ")");
        exit(1);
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
        import core.stdc.stdlib : exit;
        tuckSay("TUCK RESOURCE [", t.kind, "]: table is full (cap ", t.cap,
                ") and the kind declares `on_full: error`");
        exit(1);
    }
    return false;
}

/// `v`, held until it is finished; absent when the table is full.
TuckResult!SlabRef acquireResource(T, size_t N)(ref ResourceTable!(T, N) t, T v,
                                                string site, ResourceCloser close)
{
    t.lockTable();
    scope (exit) t.unlockTable();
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

/// `who` holds row `h` from here on, once. The table is locked.
private void rowConnect(T, size_t N)(ref ResourceTable!(T, N) t, SlabRef h, uint who)
{
    auto r = t.rowAt(h.slot);
    foreach (i; 0 .. r.nHolders) if (r.holders[i] == who) return;
    r.holders = grown(r.holders, r.nHolders, r.capHolders);
    r.holders[r.nHolders++] = who;
    holderAdd(who, &leaveErased!(T, N), cast(void*) &t, h.slot, h.gen);
}

/// `who` no longer holds row `h`; false if it did not. The table is locked.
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

/// Close one object, then give up its row. Called with the table locked, and
/// returns with it locked; the closing fn runs with the lock let go. The row is
/// out of the open list first, so nobody else closes it meanwhile.
private void resourceLetGo(T, size_t N)(ref ResourceTable!(T, N) t, int i)
{
    auto r = t.rowAt(i);
    if (r.prev != 0) t.rowAt(r.prev - 1).next = r.next;
    if (r.next != 0) t.rowAt(r.next - 1).prev = r.prev; else t.last = r.prev;
    if (r.state == RowState.Finished) t.finishedCount--;
    r.state = RowState.Open;           // for the closing fn, whose handle this is
    t.unlockTable();
    r.close(SlabRef(i, r.gen));
    tuckDrop(r.value);
    t.lockTable();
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
/// whatever the policy says about when the object is closed. Locked.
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

/// `who`'s connection to `h` ends; the last one out closes it. One that is not
/// connected (finished already, or never used it) changes nothing.
private void leaveAs(T, size_t N)(ref ResourceTable!(T, N) t, SlabRef h, uint who, bool listed)
{
    t.lockTable();
    scope (exit) t.unlockTable();
    if (!resourceOpen(t, h) || !rowDisconnect(t, h, who)) return;
    if (listed) holderDrop(who, cast(void*) &t, h.slot, h.gen);
    auto r = t.rowAt(h.slot);
    if (r.nHolders == 0 && r.pending == 0) closeRow(t, h);
}

/// `finish h, kind`: the running holder's connection ends. A handle whose
/// object was closed already is left alone.
void finishResource(T, size_t N)(ref ResourceTable!(T, N) t, SlabRef h)
{
    leaveAs(t, h, tuckHolderCur, true);
}

/// `h` is given to a task or an actor. Until it takes it, the row stays open;
/// given at the giver's last use of it, the giver's connection goes with it.
void resourcePass(T, size_t N)(ref ResourceTable!(T, N) t, SlabRef h, bool last)
{
    t.lockTable();
    scope (exit) t.unlockTable();
    if (!resourceOpen(t, h)) return;
    t.rowAt(h.slot).pending++;
    if (last && rowDisconnect(t, h, tuckHolderCur))
        holderDrop(tuckHolderCur, cast(void*) &t, h.slot, h.gen);
}

/// A `?H` is passed on only when it holds a handle.
void resourcePass(T, size_t N)(ref ResourceTable!(T, N) t, TuckResult!SlabRef h, bool last)
{
    if (h.status == TuckStatus.Ok) resourcePass(t, h.value, last);
}

/// A task or an actor receives `h`: the running holder is connected to it.
void resourceClaim(T, size_t N)(ref ResourceTable!(T, N) t, SlabRef h)
{
    t.lockTable();
    scope (exit) t.unlockTable();
    if (!resourceOpen(t, h)) return;
    auto r = t.rowAt(h.slot);
    if (r.pending > 0) r.pending--;
    rowConnect(t, h, tuckHolderCur);
}

void resourceClaim(T, size_t N)(ref ResourceTable!(T, N) t, TuckResult!SlabRef h)
{
    if (h.status == TuckStatus.Ok) resourceClaim(t, h.value);
}

/// 7.4's OPEN RESOURCES: what is unfinished and WHERE it was acquired, oldest
/// first. Debug builds only (`version(assert)`), and silent when there is
/// nothing to say.
private void reportOpenResources(T, size_t N)(ref ResourceTable!(T, N) t)
{
    version (assert)
    {
        const n = t.count - t.finishedCount;
        if (n == 0) return;
        tuckSay("OPEN RESOURCES [", t.kind, "] (", n, "):");
        int i = t.last;
        while (t.rowAt(i - 1).prev != 0) i = t.rowAt(i - 1).prev;
        for (; i != 0; i = t.rowAt(i - 1).next)
            if (t.rowAt(i - 1).state == RowState.Open)
                tuckSay("  slot ", i - 1, " acquired at ", t.rowAt(i - 1).site);
    }
}

/// The program's end: say what is still open, then close everything, last
/// acquired first (a TLS session before the socket under it).
void shutdownResources(T, size_t N)(ref ResourceTable!(T, N) t)
{
    t.lockTable();
    scope (exit) t.unlockTable();
    reportOpenResources(t);
    while (t.last != 0) resourceLetGo(t, t.last - 1);
    static if (N == 0)
    {
        foreach (ref c; t.chunks)
        {
            if (c !is null) tuckFreeBlock(cast(void*) c);
            c = null;
        }
        t.len = 0;
        t.free = 0;
    }
}

void tuckPoolMisuse(string what)
{
    // Stops rather than returning: the alternative is the silent corruption
    // this replaced. exit(1), NOT abort() — the same end as Nim's quit(1) and
    // Odin's os.exit(1), for the reason tuckResourceMisuse gives (issue #54):
    // abort() raised SIGABRT and dumped core where the others exited quietly.
    import core.stdc.stdlib : exit;
    tuckSay("TUCK POOL: ", what);
    exit(1);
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

/// The cell a handle names, if its holder still holds it. Every way of being
/// wrong is caught rather than absorbed; the messages match the Nim and Odin
/// runtimes word for word.
private size_t heldCell(T, size_t Count)(ref ObjectPool!(T, Count) pool,
                                        PoolHandle h, string what)
{
    import std.format : format;
    const i = h.slot;
    if (i < 0 || i >= Count)
        tuckPoolMisuse(format("%s of a handle that names no slot (%d)", what, i));
    else if (pool.state[i] == CellState.free)
        tuckPoolMisuse(format("%s of slot %d, which nobody holds", what, i));
    else if (pool.gen[i] != h.gen)
        tuckPoolMisuse(format("%s of a stale handle for slot %d: tenancy %d, slot is on %d",
                              what, i, h.gen, pool.gen[i]));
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

/// The cell's bytes, for an extern to fill (DMA). Present from here on: it
/// was handed out to be filled, and the checker allows addr only on a pool
/// whose element carries no invariant (TK-TY31).
ubyte* tuckPoolAddr(T, size_t Count)(ref ObjectPool!(T, Count) pool, PoolHandle h)
{
    const i = heldCell(pool, h, "addr");
    pool.state[i] = CellState.present;
    return cast(ubyte*) &pool.storage[i];
}

/// Pool.address {h} (owner ruling 2026-11-24): the cell's address as a
/// NUMBER for a DMA register, never a pointer. Present from here on, as
/// after addr.
uint tuckPoolAddress(T, size_t Count)(ref ObjectPool!(T, Count) pool, PoolHandle h)
{
    const i = heldCell(pool, h, "address");
    pool.state[i] = CellState.present;
    return cast(uint) cast(size_t) &pool.storage[i];
}

// ---------------------------------------------------------------------------
// The slab (thoughts/shared/plans/2026-09-29-slab-proposal.md). The Nim twin
// (compiler/tuck_rt.nim) carries the reasoning; this mirrors it — three
// storages under one set of operations, a cell of {tenancy, link, value}, the
// free list in the dead cells, and every slab zero at the start apart from
// its name. Cells are GC-allocated, so the collector sees what they hold.

struct SlabRef { uint slot; uint gen; }

struct SlabCell(T)
{
    uint gen;
    int link;      // SLAB_LIVE while it holds a value; else next free + 1 (0 = end)
    T value;
}

enum int SLAB_LIVE = -1;
enum uint SLAB_PAGE_SHIFT = 10;
enum uint SLAB_PAGE_N = 1u << SLAB_PAGE_SHIFT;
enum uint SLAB_TOP_N = 64;
enum size_t SLAB_CHUNK_BYTES = 65536;

/// log2 of the cells per chunk: the most that fit in SLAB_CHUNK_BYTES, >= 1.
template slabChunkShift(T)
{
    enum uint slabChunkShift = () {
        uint s = 0;
        while ((2u << s) * SlabCell!T.sizeof <= SLAB_CHUNK_BYTES) s++;
        return s;
    }();
}

void tuckSlabMisuse(string name, string what)
{
    import core.stdc.stdlib : exit;
    tuckSay("TUCK SLAB [", name, "]: ", what);
    exit(1);
}

struct SlabChunked(T)
{
    alias Chunk = SlabCell!T*;           // the first cell of a chunk
    alias Page = Chunk[SLAB_PAGE_N];     // a directory page of chunks
    string name;
    Page*[SLAB_TOP_N] top;
    uint len;
    int freeHead;
    long live;

    private enum uint cs = slabChunkShift!T;

    SlabCell!T* cellAt(uint i) @trusted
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
            if (pi >= SLAB_TOP_N) tuckSlabMisuse(name, "full (" ~ i.to!string ~ " cells)");
            if (top[pi] is null) top[pi] = (new Page[1]).ptr;
            immutable ci = (i >> cs) & (SLAB_PAGE_N - 1);
            if ((*top[pi])[ci] is null) (*top[pi])[ci] = (new SlabCell!T[1u << cs]).ptr;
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
    long live;

    SlabCell!T* cellAt(uint i) @trusted { return cells.ptr + i; }
    uint grow() { return len++; }
}

struct SlabSeq(T)
{
    string name;
    SlabCell!T[] cells;
    uint len;
    int freeHead;
    long live;

    SlabCell!T* cellAt(uint i) @trusted { return cells.ptr + i; }
    uint grow()
    {
        if (len == cells.length) cells ~= SlabCell!T.init;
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

/// A cell holding `v`. A growable slab never runs out.
SlabRef tuckSlabNew(T)(ref SlabChunked!T s, T v) { return slabFill(s, slabTake(s), v); }
/// ditto
SlabRef tuckSlabNew(T)(ref SlabSeq!T s, T v) { return slabFill(s, slabTake(s), v); }

/// `[count: N]`: absent when every cell holds a value.
TuckResult!SlabRef tuckSlabNew(T, size_t N)(ref SlabFixed!(T, N) s, T v)
{
    if (s.freeHead == 0 && s.len >= N) return tnone!SlabRef();
    return tok(slabFill(s, slabTake(s), v));
}

/// The cell `r` names, if it still holds the value `r` was made for.
auto tuckSlabCell(S)(ref S s, SlabRef r)
{
    if (r.slot >= s.len) tuckSlabMisuse(s.name, "stale reference to cell " ~ r.slot.to!string);
    auto c = s.cellAt(r.slot);
    if (c.link != SLAB_LIVE || c.gen != r.gen)
        tuckSlabMisuse(s.name, "stale reference to cell " ~ r.slot.to!string);
    return c;
}

/// Does `r` still name a live cell? The question to ask before using one.
bool tuckSlabLive(S)(ref S s, SlabRef r)
{
    if (r.slot >= s.len) return false;
    auto c = s.cellAt(r.slot);
    return c.link == SLAB_LIVE && c.gen == r.gen;
}

/// The cell is free; every reference to it is stale from here on.
void tuckSlabFree(S)(ref S s, SlabRef r)
{
    auto c = tuckSlabCell(s, r);
    tuckDrop(c.value);        // what it owns goes now, not at reuse
    c.link = s.freeHead;
    s.freeHead = cast(int) r.slot + 1;
    s.live--;
}

/// Every cell free and every reference stale: O(1) when the cells own no
/// storage, else each live cell's value is dropped first (rule D).
void tuckSlabReset(S)(ref S s)
{
    import std.traits : hasIndirections;
    static if (hasIndirections!(typeof(s.cellAt(0).value)))
        foreach (i; 0 .. s.len)
        {
            auto c = s.cellAt(i);
            if (c.link == SLAB_LIVE) tuckDrop(c.value);
        }
    s.len = 0; s.freeHead = 0; s.live = 0;
}

/// At exit under `-version=tuckTrack`: hand the slab's own storage back, so
/// the report names what the PROGRAM leaked rather than the slab, which
/// lives until exit by design.
void tuckSlabRelease(S)(ref S s)
{
    version (tuckTrack)
    {
        tuckSlabReset(s);
        static if (__traits(hasMember, S, "top"))
        {
            foreach (pg; s.top)
            {
                if (pg is null) continue;
                foreach (ch; *pg) if (ch !is null) tuckFreeBlock(cast(void*) ch);
                tuckFreeBlock(cast(void*) pg);
            }
        }
        else static if (__traits(hasMember, S, "cells") && is(typeof(s.cells) == U[], U))
        {
            tuckFreeBlock(cast(void*) s.cells.ptr);
            s.cells = null;
        }
    }
}

long tuckSlabCount(S)(ref S s) { return s.live; }

/// An arena's `[size: N]` (slab proposal §9): the bytes its slabs may hold
/// between resets, charged per `new` by a size the COMPILER computed from
/// the Tuck type, so a budget runs out at the same `new` on every backend.
struct ArenaBudget { long size; long used; }

/// A cell of an arena's slab holding `v`, or absent when the budget cannot
/// cover it. The arena's reset gives the whole budget back.
TuckResult!SlabRef tuckArenaNew(T)(ref SlabChunked!T s, ref ArenaBudget b, long cost, T v)
{
    if (b.used + cost > b.size) return tnone!SlabRef();
    b.used += cost;
    return tok(tuckSlabNew(s, v));
}

/// At exit: say how many cells were never freed (slab proposal Q3).
void tuckSlabReport(S)(ref S s)
{
    if (s.live > 0) tuckSay("TUCK SLAB [", s.name, "]: ", s.live, " cell(s) never freed");
}

// std/fs — the filesystem. The error codes are the FsError variants the
// Tuck declaration names, hashed the same way every backend hashes them.
//
// These all block: a regular file is always "ready" to epoll, so the
// reactor cannot await one. They run on the worker via tuckSubmitBlocking
// (tuck_coro.d), which parks the calling coroutine on a completion pipe —
// mirrors tuck_rt.nim and tuckrt/tuck_rt.odin, now that the coroutine
// runtime is here to offload onto (portable runtime CHARACTERISTICS, not
// just semantics: a program must not behave as if every other coroutine,
// actor and timer froze for the duration of a file read, regardless of
// which backend built it).
//
// Raw C calls, not std.file: the worker's request crosses the
// tuckSubmitBlocking boundary as a MALLOC'd struct (see tuckSubmitBlocking's
// own comment) — a GC-managed std.file result reachable only from the
// calling coroutine's unscanned minicoro stack while it is parked is not
// safe to hold onto. Growing the read buffer with malloc/realloc mirrors
// tuck_rt.nim's fileWorker exactly, for the identical reason.

private enum FileOp : ubyte { Read, Write, Append, Remove }
private enum FsIoStatus : ubyte { Ok, NotFound, IoFailed, AccessDenied }

private struct FileReq
{
    FileOp op;
    const(char)* path;    // NUL-terminated; alive for the whole call
    const(void)* data;    // write/append payload; alive for the whole call
    size_t dataLen;
    void* outBuf;         // Read: malloc'd by the worker, freed by the caller
    size_t outLen;
    FsIoStatus status = FsIoStatus.Ok;
}

private void fileWorker(void* arg)
{
    import core.stdc.stdlib : malloc, realloc, free;
    import core.stdc.errno : errno, ENOENT;
    import core.sys.posix.fcntl : open, O_RDONLY, O_WRONLY, O_CREAT, O_TRUNC,
        O_APPEND;
    import core.sys.posix.unistd : unlink;

    auto r = cast(FileReq*) arg;
    final switch (r.op)
    {
    case FileOp.Remove:
        if (unlink(r.path) != 0)
            r.status = errno == ENOENT ? FsIoStatus.NotFound
                                        : FsIoStatus.AccessDenied;
        break;
    case FileOp.Write, FileOp.Append:
        int flags = O_WRONLY | O_CREAT |
                    (r.op == FileOp.Append ? O_APPEND : O_TRUNC);
        int fd = open(r.path, flags, 0x1A4);   // 0o644
        if (fd < 0) { r.status = FsIoStatus.AccessDenied; break; }
        size_t off = 0;
        auto p = cast(const(ubyte)*) r.data;
        while (off < r.dataLen)
        {
            auto n = write(fd, p + off, r.dataLen - off);
            if (n <= 0) { r.status = FsIoStatus.AccessDenied; break; }
            off += n;
        }
        posixClose(fd);
        break;
    case FileOp.Read:
        int fd = open(r.path, O_RDONLY, 0);
        if (fd < 0)
        {
            r.status = errno == ENOENT ? FsIoStatus.NotFound
                                        : FsIoStatus.IoFailed;
            break;
        }
        // Grow-on-demand with malloc, not a GC array: the worker's result
        // must survive a collection triggered while the calling coroutine
        // (the only thing that will ever reference it) is parked on an
        // unscanned stack. Starts at 64K and doubles, so an ordinary file
        // is one allocation.
        size_t cap = 65536;
        auto buf = malloc(cap);
        size_t len = 0;
        while (true)
        {
            if (len == cap)
            {
                cap *= 2;
                auto bigger = realloc(buf, cap);
                if (bigger is null)
                {
                    free(buf);
                    posixClose(fd);
                    r.status = FsIoStatus.IoFailed;
                    return;
                }
                buf = bigger;
            }
            auto n = read(fd, cast(ubyte*) buf + len, cap - len);
            if (n < 0)
            {
                free(buf);
                posixClose(fd);
                r.status = FsIoStatus.IoFailed;
                return;
            }
            if (n == 0) break;
            len += n;
        }
        posixClose(fd);
        r.outBuf = buf;
        r.outLen = len;
        break;
    }
}

/// Set up the request on the SCHEDULER thread, hand it to the worker, park.
/// `path`/`data` are copied into malloc'd, NUL-terminated buffers that stay
/// alive for the whole call — the coroutine cannot proceed until the worker
/// signals, so the worker's view of them is always valid.
private FileReq runFileOp(FileOp op, string path, string data = "")
{
    import core.stdc.stdlib : malloc, free;

    auto pathBuf = cast(char*) malloc(path.length + 1);
    tuckBytesCopy(pathBuf, path.ptr, path.length);
    pathBuf[path.length] = 0;
    char* dataBuf;
    if (data.length > 0)
    {
        dataBuf = cast(char*) malloc(data.length);
        tuckBytesCopy(dataBuf, data.ptr, data.length);
    }

    FileReq req;
    req.op = op;
    req.path = pathBuf;
    req.data = dataBuf;
    req.dataLen = data.length;
    tuckSubmitBlocking(&fileWorker, &req);

    free(pathBuf);
    if (dataBuf !is null) free(dataBuf);
    return req;
}

/// One place mapping a worker outcome onto the FsError variants declared in
/// std/fs.tuck. Exhaustive, so a new FsIoStatus is a compile error here
/// rather than a silently wrong error code at four call sites.
private uint fsErrCode(FsIoStatus s)
{
    final switch (s)
    {
    case FsIoStatus.NotFound:     return errCode("fs/FsError.NotFound");
    case FsIoStatus.AccessDenied: return errCode("fs/FsError.AccessDenied");
    case FsIoStatus.Ok, FsIoStatus.IoFailed:
        return errCode("fs/FsError.IoFailed");
    }
}

R readFile(R)(string path)
{
    import core.stdc.stdlib : free;
    alias P = typeof(R.value);
    auto r = runFileOp(FileOp.Read, path);
    if (r.status != FsIoStatus.Ok) return terr!P(fsErrCode(r.status));
    auto content = (cast(char*) r.outBuf)[0 .. r.outLen].idup;
    if (r.outBuf !is null) free(r.outBuf);
    return tok(tuckRec!(P, "content")(content));
}

TuckResult!TuckUnit writeFile(string path, string content)
{
    auto r = runFileOp(FileOp.Write, path, content);
    if (r.status != FsIoStatus.Ok) return terr!TuckUnit(fsErrCode(r.status));
    return tokVoid();
}

/// NOT a result: a stat that says "no" is an answer, not a failure — the
/// Tuck declaration returns a plain bool and the Nim runtime agrees. NOT
/// offloaded either: a stat is a metadata lookup, microseconds on any live
/// filesystem, and paying a thread handoff plus a pipe round-trip would
/// cost more than the call — mirrors the Nim and Odin runtimes.
string[] listDir(string path)
{
    import std.file : dirEntries, isDir, exists, SpanMode;
    import std.path : baseName;
    import std.algorithm : sort;
    string[] names;
    if (!exists(path) || !isDir(path)) return names;
    foreach (e; dirEntries(path, SpanMode.shallow)) names ~= baseName(e.name);
    sort(names);
    return names;
}

/// Runs `line` through the shell, output going where the program's own goes;
/// returns its exit code.
long runCommand(string line)
{
    import std.process : spawnShell, wait;
    return wait(spawnShell(line));
}

/// Runs `line` through the shell (popen) and answers its stdout and exit
/// status: the code it exited with, or 128 + N when signal N ended it. stderr
/// is not captured. The same in tuck_rt.nim and tuckrt/tuck_rt.odin.
R captureCommand(R)(string line)
{
    import core.stdc.stdio : FILE, fread;
    import core.sys.posix.stdio : popen, pclose;
    import std.string : toStringz;
    R r;
    FILE* f = popen(toStringz(line), "r");
    if (f is null) { r.code = 127; r.output = ""; return r; }
    char[4096] buf;
    string out_;
    for (;;)
    {
        auto n = fread(buf.ptr, 1, buf.length, f);
        if (n == 0) break;
        out_ ~= buf[0 .. n].idup;
    }
    immutable status = pclose(f);
    r.code = (status & 0x7f) == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f);
    r.output = out_;
    return r;
}

bool fileExists(string path)
{
    import std.file : exists;
    return exists(path);
}

/// Idempotent by an explicit existence check, same as the Nim and Odin
/// runtimes, so all three backends agree on the same contract rather than
/// relying on each platform's own already-exists behavior for mkdir -p.
/// errno from a metadata call (stat, rename, rmdir) onto the FsError variants,
/// the same buckets in all three runtimes.
private uint fsErrnoCode(int e)
{
    import core.stdc.errno : ENOENT, ENOTDIR, EACCES, EPERM, ENOTEMPTY, EEXIST;
    if (e == ENOENT || e == ENOTDIR) return errCode("fs/FsError.NotFound");
    if (e == EACCES || e == EPERM) return errCode("fs/FsError.AccessDenied");
    if (e == ENOTEMPTY || e == EEXIST) return errCode("fs/FsError.NotEmpty");
    return errCode("fs/FsError.IoFailed");
}

/// lstat: a final symbolic link is reported as a link, not followed. NOT
/// offloaded, same rationale as fileExists.
R pathInfo(R)(string path)
{
    import core.sys.posix.sys.stat : stat_t, lstat, S_ISDIR, S_ISLNK;
    import core.stdc.errno : errno;
    import std.string : toStringz;
    alias P = typeof(R.value);
    stat_t st;
    if (lstat(toStringz(path), &st) != 0) return terr!P(fsErrnoCode(errno));
    P p;
    p.isFolder = S_ISDIR(st.st_mode);
    p.isLink = S_ISLNK(st.st_mode);
    p.bytes = cast(long) st.st_size;
    p.modifiedMs = cast(long) st.st_mtim.tv_sec * 1000 + cast(long) st.st_mtim.tv_nsec / 1_000_000;
    return tok(p);
}

TuckResult!TuckUnit renamePath(string path, string to)
{
    import core.stdc.stdio : rename;
    import core.stdc.errno : errno;
    import std.string : toStringz;
    if (rename(toStringz(path), toStringz(to)) != 0)
        return terr!TuckUnit(fsErrnoCode(errno));
    return tokVoid();
}

TuckResult!TuckUnit removeFolder(string path)
{
    import core.sys.posix.unistd : rmdir;
    import core.stdc.errno : errno;
    import std.string : toStringz;
    if (rmdir(toStringz(path)) != 0) return terr!TuckUnit(fsErrnoCode(errno));
    return tokVoid();
}

TuckResult!TuckUnit makeDir(string path)
{
    import std.file : exists, mkdirRecurse, FileException;
    if (exists(path)) return tokVoid();
    try
    {
        mkdirRecurse(path);
        return tokVoid();
    }
    catch (FileException e)
    {
        return terr!TuckUnit(errCode("fs/FsError.IoFailed"));
    }
}

TuckResult!TuckUnit removeFile(string path)
{
    auto r = runFileOp(FileOp.Remove, path);
    if (r.status != FsIoStatus.Ok) return terr!TuckUnit(fsErrCode(r.status));
    return tokVoid();
}

TuckResult!TuckUnit appendFile(string path, string content)
{
    auto r = runFileOp(FileOp.Append, path, content);
    if (r.status != FsIoStatus.Ok) return terr!TuckUnit(fsErrCode(r.status));
    return tokVoid();
}

// std/sys — process control and the command line. argCount/argAt exclude
// argv[0], matching Nim's paramCount/paramStr and the Odin runtime.
private string[] tuckArgs;

void tuckSetArgs(string[] args) { tuckArgs = args; }

// --- child processes with pipes (std/sys) ---
// posix_spawnp and three pipes. The PARENT ends are plain descriptors
// (non-blocking, close-on-exec) that Tuck holds as ints and reads and writes
// through fdRead / fdWrite, which suspend only the calling task on the reactor,
// as a socket does.
private struct SpawnFileActions { ulong[10] pad; }

private extern (C) nothrow @nogc
{
    int posix_spawnp(int* pid, const(char)* file, SpawnFileActions* fa, void* attr,
                     const(char)** argv, const(char)** envp);
    int posix_spawn_file_actions_init(SpawnFileActions* fa);
    int posix_spawn_file_actions_destroy(SpawnFileActions* fa);
    int posix_spawn_file_actions_adddup2(SpawnFileActions* fa, int fd, int newfd);
    int posix_spawn_file_actions_addclose(SpawnFileActions* fa, int fd);
    extern __gshared const(char)** environ;
}

private __gshared bool gSpawnedOnce = false;

/// Starts the program (searched on PATH) named by the first of the
/// NUL-separated `argv`. pid < 0: it could not be started.
R spawnProcess(R)(string argv)
{
    import core.sys.posix.unistd : pipe, close;
    import core.sys.posix.fcntl : fcntl, F_SETFD, F_GETFL, F_SETFL, FD_CLOEXEC, O_NONBLOCK;
    import core.sys.posix.signal : signal, SIGPIPE, SIG_IGN;
    import std.string : toStringz, split;
    R failed;
    failed.pid = -1; failed.input = -1; failed.output = -1; failed.errors = -1;
    if (!gSpawnedOnce)
    {
        signal(SIGPIPE, SIG_IGN);   // a closed pipe is an error, not a kill
        gSpawnedOnce = true;
    }
    auto parts = argv.split('\0');
    if (parts.length == 0 || parts[0].length == 0) return failed;
    auto cargs = new const(char)*[parts.length + 1];
    foreach (i, p; parts) cargs[i] = toStringz(p);
    cargs[parts.length] = null;
    int[2] inP, outP, errP;
    if (pipe(inP) != 0 || pipe(outP) != 0 || pipe(errP) != 0) return failed;
    SpawnFileActions fa;
    posix_spawn_file_actions_init(&fa);
    posix_spawn_file_actions_adddup2(&fa, inP[0], 0);
    posix_spawn_file_actions_adddup2(&fa, outP[1], 1);
    posix_spawn_file_actions_adddup2(&fa, errP[1], 2);
    foreach (fd; [inP[0], inP[1], outP[0], outP[1], errP[0], errP[1]])
        posix_spawn_file_actions_addclose(&fa, fd);
    int pid;
    auto rc = posix_spawnp(&pid, cargs[0], &fa, null, cargs.ptr, environ);
    posix_spawn_file_actions_destroy(&fa);
    close(inP[0]); close(outP[1]); close(errP[1]);
    if (rc != 0)
    {
        close(inP[1]); close(outP[0]); close(errP[0]);
        return failed;
    }
    foreach (fd; [inP[1], outP[0], errP[0]])
    {
        fcntl(fd, F_SETFD, FD_CLOEXEC);
        fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK);
    }
    R r;
    r.pid = pid; r.input = inP[1]; r.output = outP[0]; r.errors = errP[0];
    return r;
}

/// Up to `max` bytes from a pipe, suspending the calling task until some are
/// there. "" is the end of the stream (every writer has closed it).
R fdRead(R)(long fd, long max)
{
    import core.sys.posix.unistd : read;
    import core.stdc.errno : errno, EAGAIN, EWOULDBLOCK;
    R r;
    if (max <= 0) { r.data = ""; return r; }
    for (;;)
    {
        // a read here may block
        if (!tuckReadyNow(fd) && !tuckAwaitRead(fd)) { r.data = ""; return r; }
        auto buf = roomToRead(cast(size_t) max);
        auto n = read(cast(int) fd, buf.ptr, buf.length);
        if (n > 0) { r.data = buf[0 .. n].idup; return r; }
        if (n == 0) { r.data = ""; return r; }
        if (errno != EAGAIN && errno != EWOULDBLOCK) { r.data = ""; return r; }
    }
}

/// As fdRead, but none when `timeoutMs` passes first. "" is still end of stream.
R fdReadWithin(R)(long fd, long max, long timeoutMs)
{
    import core.sys.posix.unistd : read;
    import core.stdc.errno : errno, EAGAIN, EWOULDBLOCK;
    alias P = typeof(R.value);
    if (max <= 0) return tok(tuckRec!(P, "data")(""));
    for (;;)
    {
        bool closed;
        if (!tuckAwaitReadWithin(fd, timeoutMs, closed)) return tnone!P();
        if (closed) return tok(tuckRec!(P, "data")(""));
        auto buf = roomToRead(cast(size_t) max);
        auto n = read(cast(int) fd, buf.ptr, buf.length);
        if (n > 0) return tok(tuckRec!(P, "data")(buf[0 .. n].idup));
        if (n == 0) return tok(tuckRec!(P, "data")(""));
        if (errno != EAGAIN && errno != EWOULDBLOCK) return tok(tuckRec!(P, "data")(""));
    }
}

/// Writes ALL of `data`, suspending on write-readiness while the pipe is full.
/// Fewer than data.length is reported when the reader has gone.
R fdWrite(R)(long fd, string data)
{
    import core.sys.posix.unistd : write;
    import core.stdc.errno : errno, EAGAIN, EWOULDBLOCK;
    R r;
    size_t sent = 0;
    while (sent < data.length)
    {
        auto n = write(cast(int) fd, data.ptr + sent, data.length - sent);
        if (n > 0) sent += n;
        else if (errno == EAGAIN || errno == EWOULDBLOCK) { if (!tuckAwaitWrite(fd)) break; }
        else break;
    }
    r.sent = cast(long) sent;
    return r;
}

void fdClose(long fd)
{
    tuckCloseFd(fd);
}

private long statusCode(int st)
{
    return (st & 0x7f) == 0 ? (st >> 8) & 0xff : 128 + (st & 0x7f);
}

/// Waits for the child and answers its exit code (128 + N when signal N ended
/// it). BLOCKS the caller: read the child's output first.
R waitProcess(R)(long pid)
{
    import core.sys.posix.sys.wait : waitpid;
    import core.stdc.errno : errno, EINTR;
    R r;
    for (;;)
    {
        int st;
        auto w = waitpid(cast(int) pid, &st, 0);
        if (w >= 0) { r.code = statusCode(st); return r; }
        if (errno != EINTR) { r.code = 127; return r; }
    }
}

/// How the child ended, or none while it still runs.
R pollProcess(R)(long pid)
{
    import core.sys.posix.sys.wait : waitpid, WNOHANG;
    alias P = typeof(R.value);
    int st;
    auto w = waitpid(cast(int) pid, &st, WNOHANG);
    if (w == 0) return tnone!P();
    if (w < 0) return tok(tuckRec!(P, "code")(127L));
    return tok(tuckRec!(P, "code")(statusCode(st)));
}

R killProcess(R)(long pid, long sig)
{
    import core.sys.posix.signal : kill;
    R r;
    r.code = kill(cast(int) pid, cast(int) sig) == 0 ? 0 : -1;
    return r;
}

R setEnv(R)(string name, string value)
{
    import core.sys.posix.stdlib : setenv;
    import std.string : toStringz;
    R r;
    r.code = setenv(toStringz(name), toStringz(value), 1);
    return r;
}

R unsetEnv(R)(string name)
{
    import core.sys.posix.stdlib : unsetenv;
    import std.string : toStringz;
    R r;
    r.code = unsetenv(toStringz(name));
    return r;
}

R currentDir(R)()
{
    import std.file : getcwd;
    R r;
    try r.path = getcwd(); catch (Exception) r.path = "";
    return r;
}

R changeDir(R)(string path)
{
    import std.file : chdir;
    R r;
    try { chdir(path); r.code = 0; } catch (Exception) r.code = -1;
    return r;
}

R cpuCount(R)()
{
    import std.parallelism : totalCPUs;
    return tuckRec!(R, "cores")(cast(long) (totalCPUs > 0 ? totalCPUs : 1));
}

R hostName(R)()
{
    import core.sys.posix.unistd : gethostname;
    char[256] buf;
    R r;
    if (gethostname(buf.ptr, buf.length) != 0) { r.name = ""; return r; }
    import core.stdc.string : strlen;
    r.name = buf[0 .. strlen(buf.ptr)].idup;
    return r;
}

R osName(R)()
{
    R r;
    version (linux) r.name = "linux";
    else version (OSX) r.name = "macosx";
    else version (Windows) r.name = "windows";
    else version (FreeBSD) r.name = "freebsd";
    else r.name = "unknown";
    return r;
}

R exePath(R)()
{
    import std.file : thisExePath;
    R r;
    try r.path = thisExePath(); catch (Exception) r.path = "";
    return r;
}

R argCount(R)()
{
    long n = tuckArgs.length > 0 ? cast(long) tuckArgs.length - 1 : 0;
    return tuckRec!(R, "total")(n);
}

R argAt(R)(long index)
{
    // 1-based like Nim's paramStr: 1..argCount are the arguments, 0 the program
    if (index < 0 || index >= cast(long) tuckArgs.length)
        return tuckRec!(R, "arg")("");
    return tuckRec!(R, "arg")(tuckArgs[cast(size_t) index]);
}

/// `?{value: str}` — an unset variable is ABSENT, not an error and not an
/// empty string. Absence is a first-class status, so the caller matches on
/// it rather than comparing against a sentinel.
// --- signals as values (std/sys) -----------------------------------------------
// One signalfd for the process: every watched signal is blocked for normal
// delivery and read from it instead, so receiving one is reading a descriptor
// the reactor can await.
private __gshared int gSigFd = -1;
private __gshared bool gSigInit = false;
private __gshared imported!"core.sys.posix.signal".sigset_t gSigMask;

void watchSignal(long number)
{
    import core.sys.posix.signal : sigemptyset, sigaddset, pthread_sigmask, SIG_BLOCK;
    import core.sys.linux.sys.signalfd : signalfd, SFD_NONBLOCK, SFD_CLOEXEC;
    if (!gSigInit) { sigemptyset(&gSigMask); gSigInit = true; }
    sigaddset(&gSigMask, cast(int) number);
    pthread_sigmask(SIG_BLOCK, &gSigMask, null);
    auto fd = signalfd(gSigFd, &gSigMask, SFD_NONBLOCK | SFD_CLOEXEC);
    if (fd >= 0) gSigFd = fd;
}

/// The next watched signal, or none after `timeoutMs`. In a task the wait
/// suspends only that task; in `main` it is a plain poll.
R nextSignal(R)(long timeoutMs)
{
    import core.sys.linux.sys.signalfd : signalfd_siginfo;
    import core.sys.posix.unistd : read;
    import core.stdc.errno : errno, EAGAIN, EWOULDBLOCK;
    alias P = typeof(R.value);
    if (gSigFd < 0) return tnone!P();
    signalfd_siginfo info;
    for (;;)
    {
        auto n = read(gSigFd, &info, info.sizeof);
        if (n == info.sizeof) return tok(tuckRec!(P, "number")(cast(long) info.ssi_signo));
        if (n >= 0 || (errno != EAGAIN && errno != EWOULDBLOCK)) return tnone!P();
        if (!tuckAwaitReadOrTimeout(gSigFd, timeoutMs)) return tnone!P();
    }
}

/// raise(3): to the calling thread, which is the one that blocked it.
void raiseSignal(long number)
{
    import core.stdc.signal : raise;
    raise(cast(int) number);
}

R getEnv(R)(string name)
{
    import std.process : environment;
    alias P = typeof(R.value);
    auto v = environment.get(name);
    if (v is null) return tnone!P();
    return tok(tuckRec!(P, "value")(v));
}

void exit(long code)
{
    import core.stdc.stdlib : cexit = exit;
    cexit(cast(int) code);
}

// std/time — the wall clock, and a sleep. Until the coroutine runtime lands
// there are no other tasks to keep running, so a blocking sleep IS the
// reactor semantics for a single-task program.
// std/random's one shim: the operating system's entropy, as 64 bits.
R osSeed(R)()
{
    ulong seed;
    tuckEntropy(&seed, seed.sizeof);
    return tuckRec!(R, "seed")(seed);
}

// --- std/net — TCP over the reactor -----------------------------------------------
// The same shape as tuck_rt.nim's and tuck_rt.odin's: sockets are plain
// non-blocking fds, and every call that can wait suspends the CALLING task on
// readiness (tuckAwaitRead/Write) instead of blocking the thread. An empty
// recv means the peer closed cleanly. Renamed imports keep the POSIX names
// (`accept`, `send`, `close`...) from colliding with the externs below.
private static import sock = core.sys.posix.sys.socket;
private static import inet = core.sys.posix.netinet.in_;
private static import arpa = core.sys.posix.arpa.inet;
private static import fcntl_ = core.sys.posix.fcntl;
private static import errno_ = core.stdc.errno;

private enum NetErrKind { Refused, AddressInUse, Unreachable, Closed, IoFailed }

/// One place mapping an errno class onto the NetError variants declared in
/// std/net.tuck. Exhaustive, so a new kind is a compile error here.
private uint netErrCode(NetErrKind k)
{
    final switch (k)
    {
    case NetErrKind.Refused:      return errCode("net/NetError.Refused");
    case NetErrKind.AddressInUse: return errCode("net/NetError.AddressInUse");
    case NetErrKind.Unreachable:  return errCode("net/NetError.Unreachable");
    case NetErrKind.Closed:       return errCode("net/NetError.Closed");
    case NetErrKind.IoFailed:     return errCode("net/NetError.IoFailed");
    }
}

/// errno at the moment of failure, bucketed into what a Tuck program can act
/// on. Anything unrecognised is IoFailed rather than a guess.
private uint netErrnoCode(int e)
{
    with (errno_)
    {
        if (e == ECONNREFUSED) return netErrCode(NetErrKind.Refused);
        if (e == EADDRINUSE) return netErrCode(NetErrKind.AddressInUse);
        if (e == ENETUNREACH || e == EHOSTUNREACH)
            return netErrCode(NetErrKind.Unreachable);
        if (e == EPIPE || e == ECONNRESET) return netErrCode(NetErrKind.Closed);
    }
    return netErrCode(NetErrKind.IoFailed);
}

private void setNonBlocking(int fd)
{
    auto fl = fcntl_.fcntl(fd, fcntl_.F_GETFL, 0);
    fcntl_.fcntl(fd, fcntl_.F_SETFL, fl | fcntl_.O_NONBLOCK);
}

/// A non-blocking TCP socket listening on all interfaces at `port`
/// (SO_REUSEADDR set, backlog 64), or the classified errno.
R listen(R)(long port)
{
    alias P = typeof(R.value);
    int fd = sock.socket(sock.AF_INET, sock.SOCK_STREAM, 0);
    if (fd < 0) return terr!P(netErrnoCode(errno_.errno));
    // SO_REUSEADDR so a restarted server does not trip over its own TIME_WAIT
    // sockets - without it, rebinding within ~60s of a shutdown fails.
    int yes = 1;
    sock.setsockopt(fd, sock.SOL_SOCKET, sock.SO_REUSEADDR, &yes, yes.sizeof);
    inet.sockaddr_in sa;
    sa.sin_family = cast(ushort) sock.AF_INET;
    sa.sin_port = arpa.htons(cast(ushort) port);
    sa.sin_addr.s_addr = inet.INADDR_ANY;
    if (sock.bind(fd, cast(sock.sockaddr*) &sa, sa.sizeof) < 0)
    {
        auto e = errno_.errno;
        posixClose(fd);
        return terr!P(netErrnoCode(e));
    }
    if (sock.listen(fd, 64) < 0)
    {
        auto e = errno_.errno;
        posixClose(fd);
        return terr!P(netErrnoCode(e));
    }
    setNonBlocking(fd);
    return tok(tuckRec!(P, "fd")(cast(long) fd));
}

/// Suspends on the listening fd until a client arrives. Re-parks on a spurious
/// wake (another coroutine took the connection first).
R accept(R)(long fd)
{
    alias P = typeof(R.value);
    for (;;)
    {
        int c = sock.accept(cast(int) fd, null, null);
        if (c >= 0)
        {
            setNonBlocking(c);
            return tok(tuckRec!(P, "fd")(cast(long) c));
        }
        auto e = errno_.errno;
        if (e != errno_.EAGAIN && e != errno_.EWOULDBLOCK)
            return terr!P(netErrnoCode(e));
        if (!tuckAwaitRead(fd)) return terr!P(netErrCode(NetErrKind.Closed));
    }
}

/// Only a dotted quad: a hostname needs DNS, which blocks.
private bool netAddress(string host, long port, out inet.sockaddr_in sa)
{
    char[16] quad = 0;           // "255.255.255.255" and its end
    if (host.length >= quad.length) return false;
    quad[0 .. host.length] = host[];
    sa.sin_family = cast(ushort) sock.AF_INET;
    sa.sin_port = arpa.htons(cast(ushort) port);
    sa.sin_addr.s_addr = arpa.inet_addr(quad.ptr);
    return sa.sin_addr.s_addr != uint.max || host == "255.255.255.255";
}

/// Non-blocking connect: the syscall returns EINPROGRESS immediately and the fd
/// becomes WRITABLE when the handshake finishes, so the task suspends on
/// write-readiness. Only dotted-quad hosts.
R connect(R)(string host, long port)
{
    alias P = typeof(R.value);
    inet.sockaddr_in sa;
    if (!netAddress(host, port, sa)) return terr!P(netErrCode(NetErrKind.Unreachable));
    int fd = sock.socket(sock.AF_INET, sock.SOCK_STREAM, 0);
    if (fd < 0) return terr!P(netErrnoCode(errno_.errno));
    setNonBlocking(fd);
    if (sock.connect(fd, cast(sock.sockaddr*) &sa, sa.sizeof) < 0)
    {
        auto e = errno_.errno;
        if (e != errno_.EINPROGRESS)
        {
            posixClose(fd);
            return terr!P(netErrnoCode(e));
        }
        tuckAwaitWrite(fd);
        // The handshake's real outcome lands in SO_ERROR, not in connect's return.
        int soErr = 0;
        uint sl = soErr.sizeof;
        sock.getsockopt(fd, sock.SOL_SOCKET, sock.SO_ERROR, &soErr, &sl);
        if (soErr != 0)
        {
            posixClose(fd);
            return terr!P(netErrnoCode(soErr));
        }
    }
    return tok(tuckRec!(P, "fd")(cast(long) fd));
}

/// Where this thread reads what arrives, before it is copied out at the size it
/// turned out to have. One per thread, as nothing waits between the two: a
/// `recv` that waits holds no buffer.
private char[] roomToRead(size_t size)
{
    import core.stdc.stdlib : realloc;
    import core.exception : onOutOfMemoryError;
    static char[] buffer;       // thread-local, as every static in D
    if (buffer.length < size)
    {
        auto at = cast(char*) realloc(buffer.ptr, size);
        if (at is null) onOutOfMemoryError();
        buffer = at[0 .. size];
    }
    return buffer[0 .. size];
}

/// MSG_DONTWAIT, which druntime does not declare.
version (linux) private enum DontWait = 0x40;
else private enum DontWait = 0x80;

/// An EMPTY result means the peer closed cleanly - not an error, so callers
/// test `.data.length == 0` rather than matching a variant.
R recv(R)(long fd, long max)
{
    alias P = typeof(R.value);
    if (max <= 0) return tok(tuckRec!(P, "data")(""));
    for (;;)
    {
        auto buf = roomToRead(cast(size_t) max);
        auto n = sock.recv(cast(int) fd, buf.ptr, buf.length, DontWait);
        if (n > 0) return tok(tuckRec!(P, "data")(buf[0 .. n].idup));
        if (n == 0) return tok(tuckRec!(P, "data")(""));
        auto e = errno_.errno;
        if (e != errno_.EAGAIN && e != errno_.EWOULDBLOCK)
            return terr!P(netErrnoCode(e));
        if (!tuckAwaitRead(fd)) return terr!P(netErrCode(NetErrKind.Closed));
    }
}

/// Sends ALL of it, suspending on write-readiness whenever the kernel buffer
/// fills. A partial write is not surfaced: the caller asked to send a value.
R send(R)(long fd, string data)
{
    alias P = typeof(R.value);
    size_t sent = 0;
    while (sent < data.length)
    {
        auto n = sock.send(cast(int) fd, data.ptr + sent, data.length - sent,
                           sock.MSG_NOSIGNAL);
        if (n > 0) sent += n;
        else
        {
            auto e = errno_.errno;
            if (e == errno_.EAGAIN || e == errno_.EWOULDBLOCK) { if (!tuckAwaitWrite(fd)) return terr!P(netErrCode(NetErrKind.Closed)); }
            else return terr!P(netErrnoCode(e));
        }
    }
    return tok(tuckRec!(P, "sent")(cast(long) sent));
}

// UDP: single packets, each whole or lost.

R bindUdp(R)(long port)
{
    alias P = typeof(R.value);
    int fd = sock.socket(sock.AF_INET, sock.SOCK_DGRAM, 0);
    if (fd < 0) return terr!P(netErrnoCode(errno_.errno));
    inet.sockaddr_in sa;
    sa.sin_family = cast(ushort) sock.AF_INET;
    sa.sin_port = arpa.htons(cast(ushort) port);
    sa.sin_addr.s_addr = inet.INADDR_ANY;
    if (sock.bind(fd, cast(sock.sockaddr*) &sa, sa.sizeof) < 0)
    {
        auto e = errno_.errno;
        posixClose(fd);
        return terr!P(netErrnoCode(e));
    }
    setNonBlocking(fd);
    return tok(tuckRec!(P, "fd")(cast(long) fd));
}

/// Who is at the other end of a connection.
R peerOf(R)(long fd)
{
    import core.stdc.string : strlen;
    alias P = typeof(R.value);
    inet.sockaddr_in sa;
    uint size = sa.sizeof;
    if (sock.getpeername(cast(int) fd, cast(sock.sockaddr*) &sa, &size) < 0)
        return terr!P(netErrnoCode(errno_.errno));
    auto host = arpa.inet_ntoa(sa.sin_addr);
    P p;
    p.host = host[0 .. strlen(host)].idup;
    p.port = arpa.ntohs(sa.sin_port);
    return tok(p);
}

/// Waits for one packet: up to `max` bytes of it, and where it came from.
R recvFrom(R)(long fd, long max)
{
    import core.stdc.string : strlen;
    alias P = typeof(R.value);
    for (;;)
    {
        auto buf = roomToRead(max > 0 ? cast(size_t) max : 0);
        inet.sockaddr_in sa;
        uint size = sa.sizeof;
        auto n = sock.recvfrom(cast(int) fd, buf.ptr, buf.length, DontWait,
                               cast(sock.sockaddr*) &sa, &size);
        if (n >= 0)
        {
            auto host = arpa.inet_ntoa(sa.sin_addr);
            P p;
            p.data = buf[0 .. n].idup;
            p.host = host[0 .. strlen(host)].idup;
            p.port = arpa.ntohs(sa.sin_port);
            return tok(p);
        }
        auto e = errno_.errno;
        if (e != errno_.EAGAIN && e != errno_.EWOULDBLOCK)
            return terr!P(netErrnoCode(e));
        if (!tuckAwaitRead(fd)) return terr!P(netErrCode(NetErrKind.Closed));
    }
}

/// One packet, and never a wait: what the system has no room for is lost.
R sendTo(R)(long fd, string host, long port, string data)
{
    alias P = typeof(R.value);
    inet.sockaddr_in sa;
    if (!netAddress(host, port, sa)) return terr!P(netErrCode(NetErrKind.Unreachable));
    auto n = sock.sendto(cast(int) fd, data.ptr, data.length, DontWait | sock.MSG_NOSIGNAL,
                         cast(sock.sockaddr*) &sa, sa.sizeof);
    if (n >= 0) return tok(tuckRec!(P, "sent")(cast(long) n));
    auto e = errno_.errno;
    if (e == errno_.EAGAIN || e == errno_.EWOULDBLOCK) return tok(tuckRec!(P, "sent")(0L));
    return terr!P(netErrnoCode(e));
}

/// Ends the conversation both ways: whoever waits to read gets no data.
void shutdown(long fd)
{
    import core.sys.posix.sys.socket : SHUT_RDWR, posixShutdown = shutdown;
    cast(void) posixShutdown(cast(int) fd, SHUT_RDWR);
}

/// Closes an fd. Errors are ignored: there is nothing a caller can do.
void close(long fd)
{
    tuckCloseFd(fd);
}

R monoNs(R)()
{
    import core.time : MonoTime, convClockFreq;
    // Not `ticks * 1e9 / rate`: that overflows after 18.4 s of ns ticks (#368).
    return tuckRec!(R, "ns")(cast(ulong) convClockFreq(MonoTime.currTime.ticks,
            MonoTime.ticksPerSecond, 1_000_000_000));
}

R nowMs(R)()
{
    import std.datetime.systime : Clock;
    return tuckRec!(R, "epochMs")(
        cast(ulong)(Clock.currStdTime / 10_000 - 62_135_596_800_000L));
}

/// The reactor's timer: a task's sleep suspends only that task, and main's
/// runs the scheduler for the duration (tuckSleep).
void sleepMs(uint ms)
{
    tuckSleep(ms);
}

// --- a demo async source -----------------------------------------------
// A REAL non-blocking source: a one-shot timerfd, readable once `ms` passes,
// so a task racing `read fd` against `timeout N` sees the true winner. It has
// no helper coroutine — that held `tuckRun` open past a fired timeout (A16).
// Mirrors tuck_async.nim's openSource and tuckrt/tuck_coro.odin's openSource —
// the runtimes must agree on what "async" means, or a program's behaviour
// would depend on which backend built it.
R openSource(R)(long ms)
{
    return tuckRec!(R, "fd")(cast(long) tuckTimerSource(ms));
}

/// `lease.release` (the system layer's affine Lease): the transfer is done and
/// the buffer is the CPU's again. A full fence, so what the hardware wrote is
/// what the CPU reads next (hosted: there is no DMA, the fence is harmless).
void tuckLeaseRelease(uint lease) @nogc nothrow { atomicFence(); }

/// The system layer's run-time shadow of each part's protocol state: `enter`
/// stores a state's code, `x is S` reads it; zero is the protocol's `start`.
__gshared ubyte[64] tuckPartStates;

void tuckPartEnter(long slot, long code) @nogc nothrow {
    atomicStore(*cast(shared ubyte*)&tuckPartStates[cast(size_t)slot], cast(ubyte)code);
}

bool tuckPartIs(long slot, long code) @nogc nothrow {
    return atomicLoad(*cast(shared ubyte*)&tuckPartStates[cast(size_t)slot]) == code;
}

/// `lend B to X` / `take B from X`: a buffer changes hands; a full fence.
void tuckHandover() @nogc nothrow { atomicFence(); }

/// The system layer's shares: a slot each, typed at use, inside its `lock`.
__gshared long[64] tuckShares;
