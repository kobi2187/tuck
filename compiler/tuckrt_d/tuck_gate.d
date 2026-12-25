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
}
