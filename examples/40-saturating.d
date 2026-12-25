module _40_saturating;

import rt = tuck_rt;

alias tuckˑtypeˑSafeRPM = ushort;

long tuckˑfnˑmain() {
    tuckˑtypeˑSafeRPM tuckˑvˑover = cast(tuckˑtypeˑSafeRPM)(cast(ushort)65535);
    tuckˑtypeˑSafeRPM tuckˑvˑok = cast(tuckˑtypeˑSafeRPM)(1200L);
    if ((tuckˑvˑover == cast(tuckˑtypeˑSafeRPM)(65535L))) {
        if ((tuckˑvˑok == cast(tuckˑtypeˑSafeRPM)(1200L))) {
            return 0L;
        }
        return 2L;
    }
    return 1L;
}

int main(string[] args) {
    rt.tuckSetArgs(args);
    rt.tuckLeakMark();
    auto mainRc = tuckˑfnˑmain();
    return rt.tuckLeakCheck(cast(int) mainRc);
}
