module mod_http;

import rt = tuck_rt;
import tuckˑmodˑshapes_14_task = mod_shapes_14_task;

enum tuckˑtypeˑHttpError { Unreachable, BadStatus }

rt.TuckResult!(tuckˑmodˑshapes_14_task.TRec_body!(string)) tuckˑfnˑget(T0)(T0 p0) {
    rt.tuckPending("get", false, true);
    typeof(return) r;
    r.status = rt.TuckStatus.Err;
    r.err = 0x29C502AA /* NotImplemented */;
    return r;
}


