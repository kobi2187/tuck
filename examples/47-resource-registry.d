module _47_resource_registry;

import rt = tuck_rt;

enum tuckˑtypeˑNetState { Connecting, Ready, Closed }

struct tuckˑtypeˑSocket {
    long fd;
    long sent;
}

alias NetHandle = rt.SlabRef;
__gshared rt.ResourceTable tuckRes_net = {kind: "net", cap: 10000, policy: rt.RtResourcePolicy.Lazy, onFull: rt.RtOnFull.Error, sweepBatch: 100};
alias FileHandle = rt.SlabRef;
__gshared rt.ResourceTable tuckRes_file = {kind: "file", cap: 8, policy: rt.RtResourcePolicy.Strict, onFull: rt.RtOnFull.Absent, sweepBatch: 0};
alias UdpHandle = rt.SlabRef;
__gshared rt.ResourceTable tuckRes_udp = {kind: "udp", cap: 0, policy: rt.RtResourcePolicy.Lazy, onFull: rt.RtOnFull.Absent, sweepBatch: 0};

__gshared rt.SlabFixed!(tuckˑtypeˑSocket, 10000) tuckˑslabˑNetHandleCells = rt.SlabFixed!(tuckˑtypeˑSocket, 10000)("net handle");

__gshared rt.SlabFixed!(long, 8) tuckˑslabˑFileHandleCells = rt.SlabFixed!(long, 8)("file handle");

__gshared rt.SlabChunked!(tuckˑtypeˑSocket) tuckˑslabˑUdpHandleCells = rt.SlabChunked!(tuckˑtypeˑSocket)("udp handle");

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
    return rt.acquireResource(tuckRes_udp, tuckˑslabˑUdpHandleCells, tuckˑtypeˑSocket(fd: tuckˑvˑfd, sent: 0L), "47-resource-registry:94", &tuckˑfnˑcloseSocket_closes_udp);
}

void tuckˑfnˑcount(rt.SlabRef sock, long bytes) {
    rt.tuckSlabCell(tuckˑslabˑUdpHandleCells, sock).value.sent = rt.tuckArith!(long, rt.OvOp.Add, rt.OvPolicy.Trap)(rt.tuckSlabCell(tuckˑslabˑUdpHandleCells, sock).value.sent, bytes, "int");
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
            rt.finishResource(tuckRes_udp, tuckˑslabˑUdpHandleCells, tuckˑvˑsock.value);
        }
        tuckˑfnˑcount(tuckˑvˑsock.value, 1L);
        return rt.tuckSlabCell(tuckˑslabˑUdpHandleCells, tuckˑvˑsock.value).value.sent;
    }
    return 0L;
}

long tuckˑfnˑmain() {
    return tuckˑfnˑwithScratch(16L);
}

void tuckˑfnˑcloseSocket_closes_udp(rt.SlabRef h) {
    tuckˑfnˑcloseSocket(rt.tuckSlabCell(tuckˑslabˑUdpHandleCells, h).value);
    rt.tuckSlabFree(tuckˑslabˑUdpHandleCells, h);
}

int main(string[] args) {
    rt.tuckSetArgs(args);
    rt.tuckLeakMark();
    auto mainRc = tuckˑfnˑmain();
    rt.shutdownResources(tuckRes_udp);
    rt.shutdownResources(tuckRes_file);
    rt.shutdownResources(tuckRes_net);
    rt.tuckSlabRelease(tuckˑslabˑNetHandleCells);
    rt.tuckSlabRelease(tuckˑslabˑFileHandleCells);
    rt.tuckSlabRelease(tuckˑslabˑUdpHandleCells);
    return rt.tuckLeakCheck(cast(int) mainRc);
}
