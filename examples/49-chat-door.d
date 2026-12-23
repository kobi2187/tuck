module _49_chat_door;

import rt = tuck_rt;
import tuckˑmodˑseq = mod_seq;

enum tuckˑtypeˑLoginKind { Asked, Accepted, Refused }

struct tuckˑtypeˑLogin_Asked {
    long link;
    string name;
}

struct tuckˑtypeˑLogin_Accepted {
    long link;
    string name;
    long user;
}

struct tuckˑtypeˑLogin_Refused {
    long link;
}

struct tuckˑtypeˑLogin {
    tuckˑtypeˑLoginKind kind;
    union {
        tuckˑtypeˑLogin_Asked tuckˑvariantˑasked;
        tuckˑtypeˑLogin_Accepted tuckˑvariantˑaccepted;
        tuckˑtypeˑLogin_Refused tuckˑvariantˑrefused;
    }
    void tuckFree() {
        final switch (kind) {
        case tuckˑtypeˑLoginKind.Asked: rt.tuckDrop(tuckˑvariantˑasked); break;
        case tuckˑtypeˑLoginKind.Accepted: rt.tuckDrop(tuckˑvariantˑaccepted); break;
        case tuckˑtypeˑLoginKind.Refused: rt.tuckDrop(tuckˑvariantˑrefused); break;
        }
    }
    tuckˑtypeˑLogin tuckDup() {
        tuckˑtypeˑLogin r = this;
        final switch (kind) {
        case tuckˑtypeˑLoginKind.Asked: r.tuckˑvariantˑasked = rt.tuckCopy(tuckˑvariantˑasked); break;
        case tuckˑtypeˑLoginKind.Accepted: r.tuckˑvariantˑaccepted = rt.tuckCopy(tuckˑvariantˑaccepted); break;
        case tuckˑtypeˑLoginKind.Refused: r.tuckˑvariantˑrefused = rt.tuckCopy(tuckˑvariantˑrefused); break;
        }
        return r;
    }
    bool opEquals(const tuckˑtypeˑLogin o) const {
        if (kind != o.kind) return false;
        final switch (kind) {
        case tuckˑtypeˑLoginKind.Asked: return tuckˑvariantˑasked == o.tuckˑvariantˑasked;
        case tuckˑtypeˑLoginKind.Accepted: return tuckˑvariantˑaccepted == o.tuckˑvariantˑaccepted;
        case tuckˑtypeˑLoginKind.Refused: return tuckˑvariantˑrefused == o.tuckˑvariantˑrefused;
        }
    }
    ref inout(long) tuckˑtypeˑLoginˑlinkˑAsked() inout return {
        switch (kind) {
        case tuckˑtypeˑLoginKind.Asked: return tuckˑvariantˑasked.link;
        case tuckˑtypeˑLoginKind.Accepted: return tuckˑvariantˑaccepted.link;
        case tuckˑtypeˑLoginKind.Refused: return tuckˑvariantˑrefused.link;
        default: assert(0, "unreachable variant");
        }
    }
    ref inout(string) tuckˑtypeˑLoginˑnameˑAsked() inout return {
        switch (kind) {
        case tuckˑtypeˑLoginKind.Asked: return tuckˑvariantˑasked.name;
        case tuckˑtypeˑLoginKind.Accepted: return tuckˑvariantˑaccepted.name;
        default: assert(0, "unreachable variant");
        }
    }
}

enum tuckˑtypeˑConnKind { Open, Authed, Closed }

struct tuckˑtypeˑConn_Open {
    long link;
}

struct tuckˑtypeˑConn_Authed {
    long link;
    long user;
}

struct tuckˑtypeˑConn {
    tuckˑtypeˑConnKind kind;
    union {
        tuckˑtypeˑConn_Open tuckˑvariantˑopen;
        tuckˑtypeˑConn_Authed tuckˑvariantˑauthed;
    }
    void tuckFree() {
        final switch (kind) {
        case tuckˑtypeˑConnKind.Open: rt.tuckDrop(tuckˑvariantˑopen); break;
        case tuckˑtypeˑConnKind.Authed: rt.tuckDrop(tuckˑvariantˑauthed); break;
        case tuckˑtypeˑConnKind.Closed: break;
        }
    }
    tuckˑtypeˑConn tuckDup() {
        tuckˑtypeˑConn r = this;
        final switch (kind) {
        case tuckˑtypeˑConnKind.Open: r.tuckˑvariantˑopen = rt.tuckCopy(tuckˑvariantˑopen); break;
        case tuckˑtypeˑConnKind.Authed: r.tuckˑvariantˑauthed = rt.tuckCopy(tuckˑvariantˑauthed); break;
        case tuckˑtypeˑConnKind.Closed: break;
        }
        return r;
    }
    bool opEquals(const tuckˑtypeˑConn o) const {
        if (kind != o.kind) return false;
        final switch (kind) {
        case tuckˑtypeˑConnKind.Open: return tuckˑvariantˑopen == o.tuckˑvariantˑopen;
        case tuckˑtypeˑConnKind.Authed: return tuckˑvariantˑauthed == o.tuckˑvariantˑauthed;
        case tuckˑtypeˑConnKind.Closed: return true;
        }
    }
    ref inout(long) tuckˑtypeˑConnˑlinkˑOpen() inout return {
        switch (kind) {
        case tuckˑtypeˑConnKind.Open: return tuckˑvariantˑopen.link;
        case tuckˑtypeˑConnKind.Authed: return tuckˑvariantˑauthed.link;
        default: assert(0, "unreachable variant");
        }
    }
}

struct tuckˑtypeˑSession {
    tuckˑtypeˑConn conn;
    long said;
}

tuckˑtypeˑLogin tuckˑfnˑcheckKey(tuckˑtypeˑLogin l, long key) {
    scope(exit) rt.tuckDrop(l);
    if ((key != 42L)) {
        return tuckˑtypeˑLogin(kind: tuckˑtypeˑLoginKind.Refused, tuckˑvariantˑrefused: tuckˑtypeˑLogin_Refused(link: l.tuckˑvariantˑasked.link));
    }
    tuckˑtypeˑLogin tuckOwnTmp1 = tuckˑtypeˑLogin(kind: tuckˑtypeˑLoginKind.Accepted, tuckˑvariantˑaccepted: tuckˑtypeˑLogin_Accepted(link: l.tuckˑvariantˑasked.link, name: l.tuckˑvariantˑasked.name, user: 7L));
    l.tuckˑvariantˑasked.name = typeof(l.tuckˑvariantˑasked.name).init;
    return tuckOwnTmp1;
}

tuckˑtypeˑConn tuckˑfnˑfinishLogin(tuckˑtypeˑConn c, tuckˑtypeˑLogin l) {
    switch (l.kind) {
    case tuckˑtypeˑLoginKind.Accepted:
        if ((l.tuckˑvariantˑaccepted.link != c.tuckˑvariantˑopen.link)) {
            return tuckˑtypeˑConn(tuckˑtypeˑConnKind.Closed);
        }
        return tuckˑtypeˑConn(kind: tuckˑtypeˑConnKind.Authed, tuckˑvariantˑauthed: tuckˑtypeˑConn_Authed(link: c.tuckˑvariantˑopen.link, user: l.tuckˑvariantˑaccepted.user));
    default:
        return tuckˑtypeˑConn(tuckˑtypeˑConnKind.Closed);
    }
    return typeof(return).init;
}

tuckˑtypeˑConn tuckˑfnˑlogin(tuckˑtypeˑConn c, long key) {
    switch (c.kind) {
    case tuckˑtypeˑConnKind.Open:
        tuckˑtypeˑLogin tuckˑvˑasked = tuckˑtypeˑLogin(kind: tuckˑtypeˑLoginKind.Asked, tuckˑvariantˑasked: tuckˑtypeˑLogin_Asked(link: c.tuckˑvariantˑopen.link, name: ("ann").idup));
        tuckˑtypeˑLogin tuckˑvˑverdict = tuckˑfnˑcheckKey(tuckˑvˑasked, key);
        scope(exit) rt.tuckDrop(tuckˑvˑverdict);
        return tuckˑfnˑfinishLogin(c, tuckˑvˑverdict);
    default:
        return c;
    }
    return typeof(return).init;
}

long tuckˑfnˑsay(tuckˑtypeˑConn c, string text) {
    return rt.tuckArith!(long, rt.OvOp.Add, rt.OvPolicy.Trap)(c.tuckˑvariantˑauthed.user, cast(long) text.length, "int");
}

struct tuckˑobjectˑServer {
    rt.TuckResult!(tuckˑtypeˑSession)[] waiting;
    tuckˑtypeˑSession[] active;
}

bool tuckˑobjectˑServerˑadmit(ref tuckˑobjectˑServer self, long i, long key) {
    rt.TuckResult!(tuckˑtypeˑSession) tuckˑvˑs = tuckˑmodˑseq.takeOut(self.waiting, i);
    if (!(tuckˑvˑs.status == rt.TuckStatus.Ok)) {
        return false;
    }
    tuckˑvˑs.value.conn = tuckˑfnˑlogin(tuckˑvˑs.value.conn, key);
    switch (tuckˑvˑs.value.conn.kind) {
    case tuckˑtypeˑConnKind.Authed:
        self.active = tuckˑmodˑseq.push(self.active, tuckˑvˑs.value);
        return true;
    default:
        cast(void) tuckˑvˑs;
        return false;
    }
    return typeof(return).init;
}


long tuckˑfnˑmain() {
    tuckˑtypeˑConn tuckˑvˑa = tuckˑtypeˑConn(kind: tuckˑtypeˑConnKind.Open, tuckˑvariantˑopen: tuckˑtypeˑConn_Open(link: 1L));
    tuckˑtypeˑConn tuckˑvˑb = tuckˑtypeˑConn(kind: tuckˑtypeˑConnKind.Open, tuckˑvariantˑopen: tuckˑtypeˑConn_Open(link: 2L));
    tuckˑtypeˑSession tuckˑvˑsa = tuckˑtypeˑSession(conn: tuckˑvˑa, said: 0L);
    tuckˑtypeˑSession tuckˑvˑsb = tuckˑtypeˑSession(conn: tuckˑvˑb, said: 0L);
    tuckˑobjectˑServer tuckˑvˑs = tuckˑobjectˑServer(waiting: rt.tuckSeqOf!(rt.TuckResult!(tuckˑtypeˑSession))([rt.tok!(tuckˑtypeˑSession)(tuckˑvˑsa), rt.tok!(tuckˑtypeˑSession)(tuckˑvˑsb)]), active: []);
    scope(exit) rt.tuckDrop(tuckˑvˑs);
    bool tuckˑvˑwrong = tuckˑobjectˑServerˑadmit(tuckˑvˑs, 0L, 9L);
    bool tuckˑvˑright = tuckˑobjectˑServerˑadmit(tuckˑvˑs, 1L, 42L);
    bool tuckˑvˑagain = tuckˑobjectˑServerˑadmit(tuckˑvˑs, 1L, 42L);
    long tuckˑvˑscore = 0L;
    if ((tuckˑvˑright && (!tuckˑvˑwrong && !tuckˑvˑagain))) {
        tuckˑvˑscore = 10L;
    }
    tuckˑtypeˑSession tuckˑvˑwho = rt.tuckAt(tuckˑvˑs.active, 0L);
    switch (tuckˑvˑwho.conn.kind) {
    case tuckˑtypeˑConnKind.Authed:
        tuckˑvˑscore = rt.tuckArith!(long, rt.OvOp.Add, rt.OvPolicy.Trap)(tuckˑvˑscore, tuckˑfnˑsay(tuckˑvˑwho.conn, "hi!"), "int");
        break;
    default:
        tuckˑvˑscore = 1L;
        break;
    }
    return rt.tuckArith!(long, rt.OvOp.Add, rt.OvPolicy.Trap)(tuckˑvˑscore, cast(long) tuckˑvˑs.waiting.length, "int");
}

int main(string[] args) {
    rt.tuckSetArgs(args);
    rt.tuckLeakMark();
    auto mainRc = tuckˑfnˑmain();
    return rt.tuckLeakCheck(cast(int) mainRc);
}
