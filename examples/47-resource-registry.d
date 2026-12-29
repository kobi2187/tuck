module _47_resource_registry;

import rt = tuck_rt;

enum tuckˑtypeˑNetState { Connecting, Ready, Closed }

struct tuckˑtypeˑSocket {
    long fd;
    long sent;
}

alias NetHandle = rt.SlabRef;
alias FileHandle = rt.SlabRef;
alias UdpHandle = rt.SlabRef;

__gshared rt.ResourceTable!(tuckˑtypeˑSocket, 10000) tuckRes_net = {kind: "net", cap: 10000, policy: rt.RtResourcePolicy.Lazy, onFull: rt.RtOnFull.Error, sweepBatch: 100};

__gshared rt.ResourceTable!(long, 8) tuckRes_file = {kind: "file", cap: 8, policy: rt.RtResourcePolicy.Strict, onFull: rt.RtOnFull.Absent, sweepBatch: 0};

__gshared rt.ResourceTable!(tuckˑtypeˑSocket, 0) tuckRes_udp = {kind: "udp", cap: 0, policy: rt.RtResourcePolicy.Lazy, onFull: rt.RtOnFull.Absent, sweepBatch: 0};

void tuck_unhandled(uint code, string site) {
    rt.tuckReportUnhandled(code, site);
}
shared static this() { rt.tuckUnhandledHook = &tuck_unhandled; }

long tuckˑfnˑrawOpenUdp(T0)(T0 p0) {
    rt.tuckPending("rawOpenUdp", true, false);
    return typeof(return).init;
}

void tuckˑfnˑrawClose(T0)(T0 p0) {
    rt.tuckPending("rawClose", true, false);
}


void tuckˑfnˑcloseSocket(tuckˑtypeˑSocket s) {
    tuckˑfnˑrawClose(s.fd);
}

rt.TuckResult!(rt.SlabRef) tuckˑfnˑopenUdp(ushort port) {
    long tuckˑvˑfd = tuckˑfnˑrawOpenUdp(port);
    return rt.acquireResource(tuckRes_udp, tuckˑtypeˑSocket(fd: tuckˑvˑfd, sent: 0L), "47-resource-registry:94", &tuckˑfnˑcloseSocket_closes_udp);
}

void tuckˑfnˑcount(rt.SlabRef sock, long bytes) {
    rt.resourceRow(tuckRes_udp, sock).value.sent = rt.tuckArith!(long, rt.OvOp.Add, rt.OvPolicy.Trap)(rt.resourceRow(tuckRes_udp, sock).value.sent, bytes, "int");
}

long tuckˑfnˑwithScratch(long n) {
    long tuckˑvˑscratch = n;
    scope(exit) {
        tuckˑvˑscratch = 0L;
    }
    return rt.tuckArith!(long, rt.OvOp.Add, rt.OvPolicy.Trap)(tuckˑvˑscratch, 1L, "int");
}

long tuckˑfnˑserve(ushort port) {
    rt.TuckResult!(rt.SlabRef) tuckˑvˑsock = tuckˑfnˑopenUdp(port);
    if ((tuckˑvˑsock.status == rt.TuckStatus.Ok)) {
        scope(exit) {
            rt.finishResource(tuckRes_udp, tuckˑvˑsock.value);
        }
        tuckˑfnˑcount(tuckˑvˑsock.value, 1L);
        return rt.resourceRow(tuckRes_udp, tuckˑvˑsock.value).value.sent;
    }
    return 0L;
}

long tuckˑfnˑmain() {
    return tuckˑfnˑwithScratch(16L);
}

void tuckˑfnˑcloseSocket_closes_udp(rt.SlabRef h) {
    tuckˑfnˑcloseSocket(rt.resourceRow(tuckRes_udp, h).value);
    return;
}

int main(string[] args) {
    rt.tuckSetArgs(args);
    rt.tuckLeakMark();
    auto mainRc = tuckˑfnˑmain();
    rt.shutdownResources(tuckRes_udp);
    rt.shutdownResources(tuckRes_file);
    rt.shutdownResources(tuckRes_net);
    return rt.tuckLeakCheck(cast(int) mainRc);
}
