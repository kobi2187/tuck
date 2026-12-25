module _14_task;

import rt = tuck_rt;
import tuckˑmodˑhttp = mod_http;
import tuckˑmodˑshapes_14_task = mod_shapes_14_task;

struct tuckˑtypeˑFeed {
    long episodes;
}

tuckˑmodˑshapes_14_task.TRec_feed!(tuckˑtypeˑFeed) tuckˑfnˑparse(T0)(T0 p0) {
    rt.tuckPending("parse", false, true);
    return typeof(return).init;
}


rt.TuckResult!(tuckˑmodˑshapes_14_task.TRec_feed!(tuckˑtypeˑFeed)) tuckˑtaskˑfetchFeed(string url) {
    scope(exit) rt.tuckDrop(url);
    rt.tuckTurn();
    rt.TuckResult!(tuckˑmodˑshapes_14_task.TRec_body!(string)) tuckˑvˑresp = tuckˑmodˑhttp.tuckˑfnˑget(url);
    scope(exit) rt.tuckDrop(tuckˑvˑresp);
    if ((tuckˑvˑresp.status == rt.TuckStatus.Ok)) {
        return rt.tok(tuckˑfnˑparse(tuckˑvˑresp.value.body));
    }
    return rt.terr!(tuckˑmodˑshapes_14_task.TRec_feed!(tuckˑtypeˑFeed))(cast(uint)(tuckˑvˑresp.err));
}

