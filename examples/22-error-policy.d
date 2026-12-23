module _22_error_policy;

import rt = tuck_rt;

struct TRec_value(T_value) {
    T_value value;
}

void tuck_unhandled(uint code, string site) {
    rt.tuckReportUnhandled(code, site);
}
shared static this() { rt.tuckUnhandledHook = &tuck_unhandled; }

rt.TuckResult!(TRec_value!(ushort)) tuckˑfnˑreadSensor(ubyte port) {
    if ((port > cast(ubyte)3)) {
        return rt.terr!(TRec_value!(ushort))(0x4CFF6123 /* badPort */);
    }
    return rt.tok(TRec_value!(ushort)(value: cast(ushort)(cast(ushort)42)));
}

long tuckˑfnˑpoll(ubyte port) {
    { auto tuckDrop1 = tuckˑfnˑreadSensor(port);
      if (tuckDrop1.status != rt.TuckStatus.Ok) { tuck_unhandled(tuckDrop1.err, "poll line 18"); } }
    return 0L;
}

