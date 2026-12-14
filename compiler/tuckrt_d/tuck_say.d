// tuck_say.d — one line of runtime diagnostics, as tuck_rt.nim's tuckSay
// and tuck_rt.odin's tuckErrln: stderr on a host, logcat at
// ANDROID_LOG_ERROR on Android, where an app's stderr goes nowhere. Every
// stop the runtime makes (bounds, overflow, invariant, a pool, slab or actor
// misuse) and a library's unhandled error say why through it, so an app's
// logcat shows the reason before the process ends. Its own module because
// tuck_coro and tuck_sl stop too, and tuck_rt imports them, not they it.
module tuck_say;

version (Android) {
    import tuck_logtag : tuckLogTag;   // written by `tuck build --target:android-*`
    extern (C) int __android_log_write(int prio, const(char)* tag, const(char)* text) nothrow @nogc;

    void tuckLog(int prio, const(char)[] text) {
        import std.string : toStringz;
        __android_log_write(prio, tuckLogTag.ptr, toStringz(text));
    }

    void tuckSay(Args...)(Args args) {
        import std.conv : text;
        tuckLog(6, text(args));   // ANDROID_LOG_ERROR
    }
} else {
    void tuckSay(Args...)(Args args) {
        import std.stdio : stderr;
        stderr.writeln(args);
        stderr.flush();
    }
}
