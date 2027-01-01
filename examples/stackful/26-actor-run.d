module _26_actor_run;

import rt = tuck_rt;

enum tuckˑactorˑCounterMsgKind { msgAdd }

struct tuckˑactorˑCounterMsg {
    tuckˑactorˑCounterMsgKind tuckTag;
    long n;
}

struct tuckˑactorˑCounter {
    long total;
    rt.Mailbox!(tuckˑactorˑCounterMsg, 128) mailbox;
}

__gshared tuckˑactorˑCounter tuckˑactorˑCounterSingleton;

shared static this() {
    tuckˑactorˑCounterSingleton.total = 0L;
}

void handleMsg_tuckˑactorˑCounter(ref tuckˑactorˑCounter self, tuckˑactorˑCounterMsg msg) {
    final switch (msg.tuckTag) {
        case tuckˑactorˑCounterMsgKind.msgAdd:
            auto n = msg.n;
            rt.tuckPoke(self.total, rt.tuckArith!(long, rt.OvOp.Add, rt.OvPolicy.Trap)(self.total, n, "int"));
            break;
    }
}

__gshared void* tuckˑactorˑCounterSlot;

bool drain_tuckˑactorˑCounter() {
    bool did = false;
    foreach (ref msg; tuckˑactorˑCounterSingleton.mailbox) {
        handleMsg_tuckˑactorˑCounter(tuckˑactorˑCounterSingleton, msg);
        rt.tuckCheckWaiters();
        did = true;
    }
    return did;
}

void sendAdd_tuckˑactorˑCounter(ref tuckˑactorˑCounter self, long n) {
    rt.sendWaiting(self.mailbox, tuckˑactorˑCounterMsg(tuckTag: tuckˑactorˑCounterMsgKind.msgAdd, n: n), tuckˑactorˑCounterSlot, "Counter");
    rt.tuckNotifySend(tuckˑactorˑCounterSlot);
}


bool tuckˑfnˑsumReady() {
    return (rt.tuckPeekAt(&tuckˑactorˑCounterSingleton.total) == 55L);
}

long tuckˑfnˑmain() {
    foreach (tuckˑvˑi; 1L .. 10L + 1) {
        rt.tuckTurn();
        sendAdd_tuckˑactorˑCounter(tuckˑactorˑCounterSingleton, tuckˑvˑi);
    }
    rt.tuckTurn();
    rt.tuckWaitOn(tuckˑactorˑCounterSlot, &tuckˑfnˑsumReady);
    return rt.tuckPeekAt(&tuckˑactorˑCounterSingleton.total);
}

int main(string[] args) {
    rt.tuckSetArgs(args);
    rt.tuckAsyncInit();
    tuckˑactorˑCounterSlot = rt.tuckStartActor(&drain_tuckˑactorˑCounter);
    rt.tuckLeakMark();
    auto mainRc = tuckˑfnˑmain();
    rt.tuckDrainActors();
    return rt.tuckLeakCheck(cast(int) mainRc);
}
