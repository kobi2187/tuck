/// Who is connected to a resource (docs/design/2027-01-02-resources-as-
/// connections.md): the twin of compiler/tuck_holders.nim, which explains each
/// piece. A holder is main (0), an actor, or a task: whoever runs now is
/// `tuckHolderCur`, set by a task's frame stages, a coroutine's resume and an
/// actor's drain. A row lists the holders connected to it, and each holder its
/// connections, so a task's end ends every one. Both lists change under a lock:
/// a row's under its table's, a holder's under `holderLock`, in that order.
///
/// No OS and no GC, so the hosted runtime and a board's (tuckrt_d_metal)
/// import this same file.
module tuck_holders;

extern (C) nothrow @nogc
{
    private void* calloc(size_t n, size_t size);
    private void free(void* p);
    private void* memcpy(void* to, const(void)* from, size_t n);
}

version (TuckMetal)
    __gshared uint tuckHolderCur;   /// a board has one thread
else
    uint tuckHolderCur;             /// per thread (D's module variables are)

/// A closing fn may run in it, so it promises nothing.
alias HolderLeave = void function(void* t, uint slot, uint gen, uint who);

private struct HolderConn
{
    HolderLeave leave;   /// ends `who`'s connection to row (slot, gen) of table `t`
    void* t;
    uint slot, gen;
}

private struct HolderRec
{
    uint prev;       /// the holder that ran before it entered
    uint nextFree;   /// plus one
    bool leaves;     /// a task's: it lists its connections, to end them. Main
                     /// and actors never leave (the end closes what they hold)
    HolderConn* conns;
    int n, cap;
}

private __gshared HolderRec* holderRecs;
private __gshared size_t holderLen, holderCap;
private __gshared uint holderFree;
private __gshared int holderLock;

/// `p` with room for one more than `n`: doubled and copied when full.
E* grown(E)(E* p, size_t n, ref int cap) nothrow @nogc @trusted
{
    if (n < cap) return p;
    const more = cap < 4 ? 4 : 2 * cap;
    auto q = cast(E*) calloc(more, E.sizeof);
    if (p !is null)
    {
        memcpy(q, p, n * E.sizeof);   // not a slice copy: betterC has no _d_array_slice_copy
        free(p);
    }
    cap = more;
    return q;
}

/// Free what `grown` handed out.
void grownFree(E)(ref E* p) nothrow @nogc @trusted
{
    free(p);
    p = null;
}

private void lockHolders() nothrow @nogc @trusted
{
    version (TuckMetal) {} else
    {
        import core.atomic : cas, pause;
        while (!cas(cast(shared int*) &holderLock, 0, 1)) pause();
    }
}

private void unlockHolders() nothrow @nogc @trusted
{
    version (TuckMetal) {} else
    {
        import core.atomic : atomicStore, MemoryOrder;
        atomicStore!(MemoryOrder.rel)(*cast(shared int*) &holderLock, 0);
    }
}

/// A free holder record; record 0 is main's. Holders locked.
private uint newHolder() nothrow @nogc @trusted
{
    int cap = cast(int) holderCap;
    if (holderLen == 0)
    {
        holderRecs = grown(holderRecs, 0, cap);
        holderLen = 1;                             // main's
    }
    uint id;
    if (holderFree != 0)
    {
        id = holderFree - 1;
        holderFree = holderRecs[id].nextFree;
    }
    else
    {
        holderRecs = grown(holderRecs, holderLen, cap);
        id = cast(uint) holderLen++;
    }
    holderCap = cap;
    holderRecs[id].n = 0;
    holderRecs[id].leaves = false;
    return id;
}

/// A lasting holder, such as an actor's: it never leaves.
uint tuckHolderNew() nothrow @nogc
{
    lockHolders();
    scope (exit) unlockHolders();
    return newHolder();
}

/// A task begins: it is a holder of its own from here on.
void tuckHolderEnter() nothrow @nogc
{
    lockHolders();
    const id = newHolder();
    holderRecs[id].prev = tuckHolderCur;
    holderRecs[id].leaves = true;
    unlockHolders();
    tuckHolderCur = id;
}

void holderAdd(uint who, HolderLeave leave, void* t, uint slot, uint gen) nothrow @nogc
{
    lockHolders();
    scope (exit) unlockHolders();
    if (who >= holderLen || !holderRecs[who].leaves) return;
    auto r = &holderRecs[who];
    r.conns = grown(r.conns, r.n, r.cap);
    r.conns[r.n++] = HolderConn(leave, t, slot, gen);
}

void holderDrop(uint who, void* t, uint slot, uint gen) nothrow @nogc
{
    lockHolders();
    scope (exit) unlockHolders();
    if (who >= holderLen || !holderRecs[who].leaves) return;
    auto r = &holderRecs[who];
    foreach (i; 0 .. r.n)
    {
        auto c = &r.conns[i];
        if (c.t == t && c.slot == slot && c.gen == gen)
        {
            *c = r.conns[--r.n];
            return;
        }
    }
}

/// A task ends: each of its connections ends, then the holder that ran before
/// it runs again. A closing fn runs here, in the task, as any `finish`'s does.
void tuckHolderLeave()
{
    const who = tuckHolderCur;
    while (true)
    {
        lockHolders();
        auto r = &holderRecs[who];
        if (r.n == 0)
        {
            tuckHolderCur = r.prev;
            r.nextFree = holderFree;
            holderFree = who + 1;
            unlockHolders();
            return;
        }
        auto c = r.conns[--r.n];
        unlockHolders();
        c.leave(c.t, c.slot, c.gen, who);
    }
}
