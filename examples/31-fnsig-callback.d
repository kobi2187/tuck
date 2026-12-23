module _31_fnsig_callback;

import rt = tuck_rt;
import tuckˑmodˑsys = mod_sys;

alias tuckˑfnsigˑAdder = long function(long a, long b);

struct tuckˑtypeˑCalc {
    tuckˑfnsigˑAdder add;
}

long tuckˑfnˑplus(long a, long b) {
    return rt.tuckArith!(long, rt.OvOp.Add, rt.OvPolicy.Trap)(a, b, "int");
}

void tuckˑfnˑmain() {
    tuckˑtypeˑCalc tuckˑvˑc = tuckˑtypeˑCalc(add: &tuckˑfnˑplus);
    scope(exit) rt.tuckDrop(tuckˑvˑc.add);
    long tuckˑvˑr = tuckˑvˑc.add(40L, 2L);
    tuckˑmodˑsys.exit(tuckˑvˑr);
}

int main(string[] args) {
    rt.tuckSetArgs(args);
    rt.tuckLeakMark();
    tuckˑfnˑmain();
    return rt.tuckLeakCheck(0);
}
