module _08_actors_isolated_state;

import rt = tuck_rt;

enum tuckˑtypeˑLight { Red, Yellow, Green }

enum tuckˑactorˑTrafficLightMsgKind { msgNext }

struct tuckˑactorˑTrafficLightMsg {
    tuckˑactorˑTrafficLightMsgKind tuckTag;
}

struct tuckˑactorˑTrafficLight {
    tuckˑtypeˑLight state;
    rt.Mailbox!(tuckˑactorˑTrafficLightMsg, 4) mailbox;
}

__gshared tuckˑactorˑTrafficLight tuckˑactorˑTrafficLightSingleton;

shared static this() {
    tuckˑactorˑTrafficLightSingleton.state = tuckˑtypeˑLight.Red;
}

void handleMsg_tuckˑactorˑTrafficLight(ref tuckˑactorˑTrafficLight self, tuckˑactorˑTrafficLightMsg msg) {
    final switch (msg.tuckTag) {
        case tuckˑactorˑTrafficLightMsgKind.msgNext:
            self.state = (() { final switch (self.state) {
    case tuckˑtypeˑLight.Red: return tuckˑtypeˑLight.Green;
    case tuckˑtypeˑLight.Green: return tuckˑtypeˑLight.Yellow;
    case tuckˑtypeˑLight.Yellow: return tuckˑtypeˑLight.Red;
            } })();
            break;
    }
}

__gshared void* tuckˑactorˑTrafficLightSlot;

bool drain_tuckˑactorˑTrafficLight() {
    bool did = false;
    foreach (ref msg; tuckˑactorˑTrafficLightSingleton.mailbox) {
        handleMsg_tuckˑactorˑTrafficLight(tuckˑactorˑTrafficLightSingleton, msg);
        rt.tuckCheckWaiters();
        did = true;
    }
    return did;
}

void sendNext_tuckˑactorˑTrafficLight(ref tuckˑactorˑTrafficLight self) {
    rt.sendWaiting(self.mailbox, tuckˑactorˑTrafficLightMsg(tuckTag: tuckˑactorˑTrafficLightMsgKind.msgNext), tuckˑactorˑTrafficLightSlot, "TrafficLight");
    rt.tuckNotifySend(tuckˑactorˑTrafficLightSlot);
}


