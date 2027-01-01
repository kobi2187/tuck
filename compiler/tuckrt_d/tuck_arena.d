/// THE SEQ ARENA — small blocks for the Seqs the ownership rules allocate and
/// free by hand.
///
/// Tuck's D backend frees every block itself (the collector is disabled), yet
/// every allocation and every free still went through the collector: a lock, a
/// pool search, a block-info lookup, an atomic. Measured with callgrind, about
/// 340 instructions to allocate and ~250 to free one block: 58% of the sum-type
/// binary-trees, 36% of fannkuch. A block this module hands out costs a lock
/// word and a list pop.
///
/// HOW IT STAYS HONEST. One reserved range of address space, cut into one
/// segment per size class. A pointer's class is `(p - base) / SegBytes`, so no
/// block carries a header, and "is this ours?" is a range check. Anything the
/// arena did not hand out (a literal, a library's array, a block over 4 KB, an
/// interior slice) is not ours: `tuckArenaFree` answers false and the caller
/// frees it the way it always did. Capacity falls out of the class, which is
/// what lets a push extend in place without asking the collector.
///
/// Thread-safe: actors run on their own OS threads, so each class has a
/// spinlock around a list pop or a bump.
module tuck_arena;

import core.atomic : atomicStore, atomicLoad, cas, MemoryOrder;
import core.sys.posix.pthread : pthread_key_t, pthread_key_create, pthread_setspecific;
import core.sys.posix.sys.mman : mmap, PROT_READ, PROT_WRITE, MAP_PRIVATE,
    MAP_ANON, MAP_FAILED;

// druntime does not export it; the value is Linux's (0 elsewhere: the range is
// then charged to the commit limit, and the arena may simply fail to reserve).
version (linux) private enum int MAP_NORESERVE = 0x4000;
else private enum int MAP_NORESERVE = 0;

private enum size_t SegBytes = 256UL << 20;       // virtual, untouched until used
private immutable size_t[32] ClassBytes = [
    16, 32, 48, 64, 80, 96, 112, 128, 160, 192, 224, 256,
    320, 384, 448, 512, 640, 768, 896, 1024, 1536, 2048, 3072, 4096,
    8192, 16384, 32768, 65536, 131072, 262144, 524288, 1048576];
private enum size_t SmallTable = 4096;   // classOf covers up to here
private enum size_t MaxSmall = 1048576;
private enum size_t Classes = ClassBytes.length;

private struct Seg
{
    shared int lock;
    ubyte* bump;
    ubyte* end;
    void* free;   /// the depot: full lists of freed blocks, for any thread
}

private __gshared ubyte* base;
private __gshared Seg[Classes] segs;
/// Each thread's own free lists: a block freed here is reused here, with no
/// lock. (Module-level variables are thread-local in D.) Two short lists of a
/// class at most: a full one goes to the segment's depot, where any thread
/// finds it, so what an actor frees is what the sender allocates next (issue
/// #334), and a thread that ends leaves its lists there. Lists link their
/// blocks by the first word; the depot links lists by the second word of each
/// one's first block.
private struct Held
{
    void* list, spare;
    uint room;   /// blocks until `list` is full
}
private Held[Classes] mine;
private bool known;                     /// its lists go to the depot when it ends
private __gshared pthread_key_t ending;
private enum size_t HeldBytes = 64 << 10;   // in a full list, at least 2 blocks

pragma(inline, true)
private uint full(size_t c) nothrow @nogc
{
    immutable n = HeldBytes / ClassBytes[c];
    return n < 2 ? 2 : cast(uint) n;
}

private void handIn(size_t c, void* list) nothrow @nogc
{
    if (list is null) return;
    lockSeg(segs[c]);
    (cast(void**) list)[1] = segs[c].free;
    segs[c].free = list;
    unlockSeg(segs[c]);
}

private extern (C) void atEnd(void*) nothrow @nogc
{
    known = false;
    foreach (c, ref m; mine)
    {
        handIn(c, m.list);
        handIn(c, m.spare);
        m = Held.init;
    }
}

private void meet() nothrow @nogc
{
    if (known) return;
    known = true;
    pthread_setspecific(ending, &known);
}

/// The list is empty: the spare one, a list of the depot's, or a new block.
private void* refill(size_t c) nothrow @nogc
{
    pragma(inline, false);
    void* p = mine[c].spare;
    meet();
    mine[c].spare = null;
    mine[c].room = full(c);
    auto s = &segs[c];
    lockSeg(*s);
    if (p is null && s.free !is null)
    {
        p = s.free;
        s.free = (cast(void**) p)[1];
    }
    if (p !is null)
    {
        mine[c].list = *cast(void**) p;
        mine[c].room = 1;
    }
    else if (s.bump + ClassBytes[c] <= s.end)
    {
        p = s.bump;
        s.bump += ClassBytes[c];
    }
    unlockSeg(*s);
    return p;
}

/// The list is full (or this thread's first): it becomes the spare one, and that goes to the depot.
private void spill(size_t c) nothrow @nogc
{
    pragma(inline, false);
    meet();
    handIn(c, mine[c].spare);
    mine[c].spare = mine[c].list;
    mine[c].list = null;
    mine[c].room = full(c);
}
private __gshared ubyte[SmallTable / 16 + 1] classOf;   // (bytes + 15) / 16 -> class

/// Reserve the range and fill the class table. A failed reservation leaves the
/// arena off: every call then answers "not ours" and the collector serves.
void tuckArenaInit()
{
    if (base !is null) return;
    size_t c = 0;
    foreach (i; 0 .. classOf.length)
    {
        while (ClassBytes[c] < i * 16) ++c;
        classOf[i] = cast(ubyte) c;
    }
    auto p = mmap(null, SegBytes * Classes, PROT_READ | PROT_WRITE,
                  MAP_PRIVATE | MAP_ANON | MAP_NORESERVE, -1, 0);
    if (p is MAP_FAILED) return;
    foreach (i; 0 .. Classes)
    {
        segs[i].bump = cast(ubyte*) p + i * SegBytes;
        segs[i].end = segs[i].bump + SegBytes;
    }
    pthread_key_create(&ending, &atEnd);
    base = cast(ubyte*) p;
}

private void lockSeg(ref Seg s) nothrow @nogc
{
    while (!cas!(MemoryOrder.acq, MemoryOrder.raw)(&s.lock, 0, 1)) {}
}

private void unlockSeg(ref Seg s) nothrow @nogc
{
    atomicStore!(MemoryOrder.rel)(s.lock, 0);
}

/// A block of at least `bytes` (a multiple of 16, uninitialised), or null when
/// it is too big for the arena, the segment is spent, or the arena is off.
void* tuckArenaAlloc(size_t bytes) nothrow @nogc
{
    if (base is null || bytes == 0 || bytes > MaxSmall) return null;
    size_t c;
    if (bytes <= SmallTable) c = classOf[(bytes + 15) >> 4];
    else
    {
        c = 24;                       // 8 KB
        while (ClassBytes[c] < bytes) ++c;
    }
    void* p = mine[c].list;
    if (p is null) return refill(c);
    mine[c].list = *cast(void**) p;
    mine[c].room++;
    return p;
}

/// How many bytes the block starting at `p` can hold, or 0 when `p` is not the
/// start of an arena block (null, the collector's, a literal, an interior slice).
pragma(inline, true)
size_t tuckArenaCapacity(const(void)* p) nothrow @nogc
{
    immutable off = cast(size_t)(cast(const(ubyte)*) p - base);
    if (base is null || off >= SegBytes * Classes) return 0;
    immutable c = off / SegBytes;
    immutable cb = ClassBytes[c];
    immutable inSeg = off & (SegBytes - 1);
    // A power-of-two class is tested with a mask; the others need the remainder.
    if ((cb & (cb - 1)) == 0 ? (inSeg & (cb - 1)) != 0 : inSeg % cb != 0) return 0;
    return cb;
}

/// Is `p` anywhere inside the arena (a block start or not)?
bool tuckArenaContains(const(void)* p) nothrow @nogc
{
    immutable off = cast(size_t)(cast(const(ubyte)*) p - base);
    return base !is null && off < SegBytes * Classes;
}

/// Give back the block starting at `p`. True when the arena owned the pointer,
/// whether or not it freed anything (an interior slice is the owner's block's
/// business and is left alone); false when it is not the arena's at all.
bool tuckArenaFree(void* p) nothrow @nogc
{
    if (!tuckArenaContains(p)) return false;
    immutable off = cast(size_t)(cast(ubyte*) p - base);
    immutable c = off / SegBytes;
    // An interior slice is its block's business. Most classes are a power of
    // two, where the test is a mask and not a division (Odin's arenaIsStart).
    immutable cb = ClassBytes[c], inSeg = off & (SegBytes - 1);
    if ((cb & (cb - 1)) == 0 ? (inSeg & (cb - 1)) != 0 : inSeg % cb != 0) return true;
    give(c, p);
    return true;
}

pragma(inline, true)
private void give(size_t c, void* p) nothrow @nogc
{
    if (mine[c].room == 0) spill(c);
    *cast(void**) p = mine[c].list;
    mine[c].list = p;
    mine[c].room--;
}

/// Frees a block known to start where `p` does (an edge's, #205), short of
/// the interior-slice test; false when it is not the arena's.
pragma(inline, true)
bool tuckArenaFreeStart(void* p) nothrow @nogc
{
    if (!tuckArenaContains(p)) return false;
    give(cast(size_t)(cast(ubyte*) p - base) / SegBytes, p);
    return true;
}

/// Byte copy and zero without a libc declaration. A program may declare its
/// own `extern (C) memset`/`memcpy` with another signature, and LLVM-based D
/// compilers refuse two declarations of one symbol in a single module; a
/// slice assignment compiles to the same intrinsic.
pragma(inline, true) void tuckBytesCopy(void* dst, const(void)* src, size_t n) nothrow @nogc
{
    (cast(ubyte*) dst)[0 .. n] = (cast(const(ubyte)*) src)[0 .. n];
}

pragma(inline, true) void tuckBytesZero(void* dst, size_t n) nothrow @nogc
{
    (cast(ubyte*) dst)[0 .. n] = 0;
}
