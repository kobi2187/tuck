module _18_alias;

import rt = tuck_rt;

struct TRec_trackId_title_durationMs(T_trackId, T_title, T_durationMs) {
    T_trackId trackId;
    T_title title;
    T_durationMs durationMs;
}

struct TRec_id_name_length(T_id, T_name, T_length) {
    T_id id;
    T_name name;
    T_length length;
}

void tuckˑfnˑplayTrack(T0, T1, T2)(T0 p0, T1 p1, T2 p2) {
    rt.tuckPending("playTrack", false, true);
}

void tuckˑfnˑmain() {
    TRec_trackId_title_durationMs!(long, string, long) tuckˑvˑexternalTrack = TRec_trackId_title_durationMs!(long, string, long)(trackId: 42L, title: rt.tuckStrOwned("Slow Jam"), durationMs: 215000L);
    TRec_id_name_length!(long, string, long) tuckˑvˑplayerInput = TRec_id_name_length!(long, string, long)(id: tuckˑvˑexternalTrack.trackId, name: tuckˑvˑexternalTrack.title, length: tuckˑvˑexternalTrack.durationMs);
    scope(exit) rt.tuckDrop(tuckˑvˑplayerInput.name);
    tuckˑfnˑplayTrack(tuckˑvˑplayerInput.id, tuckˑvˑplayerInput.name, tuckˑvˑplayerInput.length);
    return;
}

int main(string[] args) {
    rt.tuckSetArgs(args);
    rt.tuckLeakMark();
    tuckˑfnˑmain();
    return rt.tuckLeakCheck(0);
}
