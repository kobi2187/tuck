module http;

import rt = tuck_rt;

struct TRec_body(T_body) {
    T_body body;
}

enum tuckˑtypeˑHttpError { Unreachable, BadStatus }

rt.TuckResult!(TRec_body!(string)) tuckˑfnˑget(T0)(T0 p0) {
    rt.tuckPending("get", false, true);
    typeof(return) r;
    r.status = rt.TuckStatus.Err;
    r.err = 0x29C502AA /* NotImplemented */;
    return r;
}


