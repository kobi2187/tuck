module _19_event_registry;

import rt = tuck_rt;

enum tuckˑregistryˑAppEventsKind { SensorFailure, LowMemory }

__gshared tuckˑregistryˑAppEventsKind latesttuckˑregistryˑAppEvents;
__gshared bool latestRaisedtuckˑregistryˑAppEvents;

void raise_tuckˑregistryˑAppEvents_SensorFailure(ubyte port, string reason) {
    latesttuckˑregistryˑAppEvents = tuckˑregistryˑAppEventsKind.SensorFailure;
    latestRaisedtuckˑregistryˑAppEvents = true;
    tuckˑfnˑAppEvents_SensorFailure(port, reason);
}

void raise_tuckˑregistryˑAppEvents_LowMemory(uint remaining) {
    latesttuckˑregistryˑAppEvents = tuckˑregistryˑAppEventsKind.LowMemory;
    latestRaisedtuckˑregistryˑAppEvents = true;
    tuckˑfnˑAppEvents_LowMemory(remaining);
}


void tuckˑfnˑtriggerEvent() {
    raise_tuckˑregistryˑAppEvents_SensorFailure(cast(ubyte)1, "timeout");
}

void tuckˑfnˑAppEvents_SensorFailure(ubyte port, string reason) {
    ubyte tuckˑvˑx = port;
    string tuckˑvˑy = reason;
    scope(exit) rt.tuckDrop(tuckˑvˑy);
}

void tuckˑfnˑAppEvents_LowMemory(uint remaining) {
    uint tuckˑvˑleft = remaining;
}

static assert((1L == 1L));

