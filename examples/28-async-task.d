module _28_async_task;

import rt = tuck_rt;

struct TRec_v(T_v) {
    T_v v;
}

struct TRec_r(T_r) {
    T_r r;
}

TRec_v!(long) tuckˑfnˑstepIo(long n) {
    return TRec_v!(long)(v: n);
}

struct TuckFˑtuckˑtaskˑcompute
{
    rt.TuckFrameHdr tuckHdr;
    rt.TuckSlot!(TRec_r!(long))* tuckRes;
    TRec_r!(long)* tuckDest;
    long base;
    TRec_v!(long) tuckˑvˑa;
    TRec_v!(long) tuckˑvˑb;
}

TuckFˑtuckˑtaskˑcompute* TuckNewˑtuckˑtaskˑcompute(TuckFˑtuckˑtaskˑcompute* tuckAt, rt.TuckSlot!(TRec_r!(long))* tuckRes, TRec_r!(long)* tuckDest, long base)
{
    auto f = tuckAt;
    if (f is null) f = new TuckFˑtuckˑtaskˑcompute;
    else { *f = TuckFˑtuckˑtaskˑcompute.init; f.tuckHdr.embedded = true; }
    f.tuckHdr.stage = &TuckSˑtuckˑtaskˑcomputeˑ0;
    f.tuckRes = tuckRes;
    f.tuckDest = tuckDest;
    f.base = base;
    return f;
}

rt.TuckHop TuckRetˑtuckˑtaskˑcompute(TuckFˑtuckˑtaskˑcompute* tuckF, TRec_r!(long) v)
{
    auto slot = tuckF.tuckRes;
    rt.tuckSlFinish(slot, tuckF.tuckDest, v);
    TuckExitˑtuckˑtaskˑcompute(tuckF);
    auto h = rt.tuckSlReturnHop(&tuckF.tuckHdr);
    if (slot !is null) rt.tuckSlSignal(slot);
    return h;
}

rt.TuckHop TuckSˑtuckˑtaskˑcomputeˑ0(void* env)
{
    auto tuckF = cast(TuckFˑtuckˑtaskˑcompute*) env;
    with (*tuckF)
    {
        tuckˑvˑa = tuckˑfnˑstepIo(base);
        tuckˑvˑb = tuckˑfnˑstepIo(base);
        return TuckRetˑtuckˑtaskˑcompute(tuckF, TRec_r!(long)(r: rt.tuckArith!(long, rt.OvOp.Add, rt.OvPolicy.Trap)(tuckˑvˑa.v, tuckˑvˑb.v, "int")));
    }
}

void TuckExitˑtuckˑtaskˑcompute(TuckFˑtuckˑtaskˑcompute* tuckF)
{
    with (*tuckF)
    {
    }
}

long tuckˑfnˑmain() {
    rt.TuckSlot!(TRec_r!(long)) tuckSlot1;
    TuckFˑtuckˑtaskˑcompute tuckSlot1F;
    rt.tuckSlReady(&TuckNewˑtuckˑtaskˑcompute(&tuckSlot1F, &tuckSlot1, null, 21L).tuckHdr);
    TRec_r!(long) tuckˑvˑres = rt.tuckSlAwaitMain(&tuckSlot1);
    return tuckˑvˑres.r;
}

int main(string[] args) {
    rt.tuckSetArgs(args);
    rt.tuckAsyncInit();
    rt.tuckSpreadMain();
    rt.tuckLeakMark();
    auto mainRc = tuckˑfnˑmain();
    rt.tuckSlRunAll();
    rt.tuckRun();
    return rt.tuckLeakCheck(cast(int) mainRc);
}
