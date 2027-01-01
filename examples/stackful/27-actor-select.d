module _27_actor_select;

import rt = tuck_rt;

enum tuckˑactorˑAccumulatorMsgKind { msgAdd, msgFinish }

struct tuckˑactorˑAccumulatorMsg {
    tuckˑactorˑAccumulatorMsgKind tuckTag;
    long n;
}

struct tuckˑactorˑAccumulator {
    long total;
    bool done;
    rt.Mailbox!(tuckˑactorˑAccumulatorMsg, 64) mailbox;
}

__gshared tuckˑactorˑAccumulator tuckˑactorˑAccumulatorSingleton;

shared static this() {
    tuckˑactorˑAccumulatorSingleton.total = 0L;
    tuckˑactorˑAccumulatorSingleton.done = false;
}

void handleMsg_tuckˑactorˑAccumulator(ref tuckˑactorˑAccumulator self, tuckˑactorˑAccumulatorMsg msg) {
    final switch (msg.tuckTag) {
        case tuckˑactorˑAccumulatorMsgKind.msgAdd:
            auto n = msg.n;
            rt.tuckPoke(self.total, rt.tuckArith!(long, rt.OvOp.Add, rt.OvPolicy.Trap)(self.total, n, "int"));
            break;
        case tuckˑactorˑAccumulatorMsgKind.msgFinish:
            rt.tuckPoke(self.done, true);
            break;
    }
}

__gshared void* tuckˑactorˑAccumulatorSlot;

bool drain_tuckˑactorˑAccumulator() {
    bool did = false;
    foreach (ref msg; tuckˑactorˑAccumulatorSingleton.mailbox) {
        handleMsg_tuckˑactorˑAccumulator(tuckˑactorˑAccumulatorSingleton, msg);
        rt.tuckCheckWaiters();
        did = true;
    }
    return did;
}

void sendAdd_tuckˑactorˑAccumulator(ref tuckˑactorˑAccumulator self, long n) {
    rt.sendWaiting(self.mailbox, tuckˑactorˑAccumulatorMsg(tuckTag: tuckˑactorˑAccumulatorMsgKind.msgAdd, n: n), tuckˑactorˑAccumulatorSlot, "Accumulator");
    rt.tuckNotifySend(tuckˑactorˑAccumulatorSlot);
}

void sendFinish_tuckˑactorˑAccumulator(ref tuckˑactorˑAccumulator self) {
    rt.sendWaiting(self.mailbox, tuckˑactorˑAccumulatorMsg(tuckTag: tuckˑactorˑAccumulatorMsgKind.msgFinish), tuckˑactorˑAccumulatorSlot, "Accumulator");
    rt.tuckNotifySend(tuckˑactorˑAccumulatorSlot);
}


bool tuckˑfnˑready() {
    return rt.tuckPeekAt(&tuckˑactorˑAccumulatorSingleton.done);
}

long tuckˑfnˑmain() {
    foreach (tuckˑvˑi; 1L .. 10L + 1) {
        rt.tuckTurn();
        sendAdd_tuckˑactorˑAccumulator(tuckˑactorˑAccumulatorSingleton, tuckˑvˑi);
    }
    rt.tuckTurn();
    sendFinish_tuckˑactorˑAccumulator(tuckˑactorˑAccumulatorSingleton);
    rt.tuckTurn();
    rt.tuckWaitOn(tuckˑactorˑAccumulatorSlot, &tuckˑfnˑready);
    return rt.tuckPeekAt(&tuckˑactorˑAccumulatorSingleton.total);
}

int main(string[] args) {
    rt.tuckSetArgs(args);
    rt.tuckAsyncInit();
    tuckˑactorˑAccumulatorSlot = rt.tuckStartActor(&drain_tuckˑactorˑAccumulator);
    rt.tuckLeakMark();
    auto mainRc = tuckˑfnˑmain();
    rt.tuckDrainActors();
    return rt.tuckLeakCheck(cast(int) mainRc);
}
