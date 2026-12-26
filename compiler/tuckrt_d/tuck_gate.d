/// A library's lock and its own thread (issue #316), for D: the binding of
/// compiler/tuckrt_c/tuck_gate.c, which says how it works. Linked in by
/// `tuck b --lib --dlang` when the library has tasks or actors.
module tuck_gate;

version (TuckLib) enum tuckLib = true;
else enum tuckLib = false;

enum int gateReady = 1;     /// as `work`: something can run now
enum int gateLooking = 2;   /// ...a task waits for what Tuck code may have changed

extern (C) nothrow @nogc
{
    int tuck_gate_ours();
    void tuck_gate_touch();
    int tuck_gate_crowded();
    void tuck_gate_take();
    void tuck_gate_give(int work);
    void tuck_gate_wait(long ms, int work);
    void tuck_gate_sleep();
    void tuck_gate_woke();
    int tuck_gate_bell();
    int tuck_gate_start(void function() run, int deaf);
    void tuck_gate_changed();
    int tuck_gate_serve();
    void tuck_gate_errand(void function(void*) run, void* env, void function() meanwhile);
}

version (TuckActorsSingle) enum bool tuckOnActor = false;
else bool tuckOnActor;
    /// Is this an actor's own thread? It has a scheduler of its own and stays
    /// outside the gate; every other thread shares the library's.

/// Does this thread share the library's scheduler? One that does not, and any in
/// a program, waits as a program's do.
bool tuckInLibrary() nothrow @nogc { return tuckLib && !tuckOnActor; }

/// A runtime variable a program has once a thread: in a library, one for all the
/// threads that share the gate, and one for each actor's.
mixin template TuckPerSide(T, string name)
{
    mixin("private T own_" ~ name ~ ";
        static if (tuckLib) private __gshared T libs_" ~ name ~ ";
        @property ref T " ~ name ~ "() nothrow @nogc
        {
            static if (tuckLib) if (!tuckOnActor) return libs_" ~ name ~ ";
            return own_" ~ name ~ ";
        }");
}
