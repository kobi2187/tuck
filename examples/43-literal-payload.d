module _43_literal_payload;

import rt = tuck_rt;
import tuckˑmodˑsys = mod_sys;

long tuckˑfnˑdouble(long value) {
    return rt.tuckArith!(long, rt.OvOp.Mul, rt.OvPolicy.Trap)(value, 2L, "int");
}

long tuckˑfnˑaddTen(long value) {
    return rt.tuckArith!(long, rt.OvOp.Add, rt.OvPolicy.Trap)(value, 10L, "int");
}

void tuckˑfnˑmain() {
    long tuckˑvˑa = tuckˑfnˑdouble(5L);
    long tuckˑvˑb = tuckˑfnˑaddTen(tuckˑfnˑdouble(10L));
    long tuckˑvˑtotal = rt.tuckArith!(long, rt.OvOp.Add, rt.OvPolicy.Trap)(tuckˑvˑa, tuckˑvˑb, "int");
    tuckˑmodˑsys.exit(tuckˑvˑtotal);
}

int main(string[] args) {
    rt.tuckSetArgs(args);
    rt.tuckLeakMark();
    tuckˑfnˑmain();
    return rt.tuckLeakCheck(0);
}
