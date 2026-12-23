module _20_embedded_mp3_player;

import rt = tuck_rt;
import core.volatile : volatileLoad, volatileStore;

alias tuckˑtypeˑHz = uint;

alias tuckˑtypeˑMilliseconds = uint;

enum tuckˑregistryˑSystemEventsKind { PlaybackStarted, PlaybackStopped, HardwareError }

struct tuckˑregistryˑSystemEvents {
    tuckˑregistryˑSystemEventsKind tuckTag;
    ubyte code;
}

__gshared tuckˑregistryˑSystemEvents latesttuckˑregistryˑSystemEvents;
__gshared bool latestRaisedtuckˑregistryˑSystemEvents;

void raise_tuckˑregistryˑSystemEvents_PlaybackStarted() {
    latesttuckˑregistryˑSystemEvents = tuckˑregistryˑSystemEvents(tuckˑregistryˑSystemEventsKind.PlaybackStarted);
    latestRaisedtuckˑregistryˑSystemEvents = true;
    tuckˑfnˑSystemEvents_PlaybackStarted();
}

void raise_tuckˑregistryˑSystemEvents_PlaybackStopped() {
    latesttuckˑregistryˑSystemEvents = tuckˑregistryˑSystemEvents(tuckˑregistryˑSystemEventsKind.PlaybackStopped);
    latestRaisedtuckˑregistryˑSystemEvents = true;
    tuckˑfnˑSystemEvents_PlaybackStopped();
}

void raise_tuckˑregistryˑSystemEvents_HardwareError(ubyte code) {
    latesttuckˑregistryˑSystemEvents = tuckˑregistryˑSystemEvents(tuckˑregistryˑSystemEventsKind.HardwareError, code: code);
    latestRaisedtuckˑregistryˑSystemEvents = true;
    tuckˑfnˑSystemEvents_HardwareError(code);
}


__gshared uint* tuckˑregisterˑDAC_CR = cast(uint*)(0x40007400);
enum tuckˑregisterˑDAC_CR_EN_SHIFT = 0;
enum tuckˑregisterˑDAC_CR_BOFF_SHIFT = 1;
bool tuckˑregisterˑDAC_CR_EN_get() {
    return (volatileLoad(tuckˑregisterˑDAC_CR) & (1u << tuckˑregisterˑDAC_CR_EN_SHIFT)) != 0;
}
void tuckˑregisterˑDAC_CR_EN_set(bool value) {
    if (value) volatileStore(tuckˑregisterˑDAC_CR, volatileLoad(tuckˑregisterˑDAC_CR) | (1u << tuckˑregisterˑDAC_CR_EN_SHIFT));
    else volatileStore(tuckˑregisterˑDAC_CR, volatileLoad(tuckˑregisterˑDAC_CR) & ~(1u << tuckˑregisterˑDAC_CR_EN_SHIFT));
}
bool tuckˑregisterˑDAC_CR_BOFF_get() {
    return (volatileLoad(tuckˑregisterˑDAC_CR) & (1u << tuckˑregisterˑDAC_CR_BOFF_SHIFT)) != 0;
}
void tuckˑregisterˑDAC_CR_BOFF_set(bool value) {
    if (value) volatileStore(tuckˑregisterˑDAC_CR, volatileLoad(tuckˑregisterˑDAC_CR) | (1u << tuckˑregisterˑDAC_CR_BOFF_SHIFT));
    else volatileStore(tuckˑregisterˑDAC_CR, volatileLoad(tuckˑregisterˑDAC_CR) & ~(1u << tuckˑregisterˑDAC_CR_BOFF_SHIFT));
}

__gshared uint* tuckˑregisterˑDMA1_CH3 = cast(uint*)(0x40020030);
enum tuckˑregisterˑDMA1_CH3_EN_SHIFT = 0;
enum tuckˑregisterˑDMA1_CH3_TCIE_SHIFT = 1;
bool tuckˑregisterˑDMA1_CH3_EN_get() {
    return (volatileLoad(tuckˑregisterˑDMA1_CH3) & (1u << tuckˑregisterˑDMA1_CH3_EN_SHIFT)) != 0;
}
void tuckˑregisterˑDMA1_CH3_EN_set(bool value) {
    if (value) volatileStore(tuckˑregisterˑDMA1_CH3, volatileLoad(tuckˑregisterˑDMA1_CH3) | (1u << tuckˑregisterˑDMA1_CH3_EN_SHIFT));
    else volatileStore(tuckˑregisterˑDMA1_CH3, volatileLoad(tuckˑregisterˑDMA1_CH3) & ~(1u << tuckˑregisterˑDMA1_CH3_EN_SHIFT));
}
bool tuckˑregisterˑDMA1_CH3_TCIE_get() {
    return (volatileLoad(tuckˑregisterˑDMA1_CH3) & (1u << tuckˑregisterˑDMA1_CH3_TCIE_SHIFT)) != 0;
}
void tuckˑregisterˑDMA1_CH3_TCIE_set(bool value) {
    if (value) volatileStore(tuckˑregisterˑDMA1_CH3, volatileLoad(tuckˑregisterˑDMA1_CH3) | (1u << tuckˑregisterˑDMA1_CH3_TCIE_SHIFT));
    else volatileStore(tuckˑregisterˑDMA1_CH3, volatileLoad(tuckˑregisterˑDMA1_CH3) & ~(1u << tuckˑregisterˑDMA1_CH3_TCIE_SHIFT));
}

enum tuckˑtypeˑPlayerStateKind { Idle, Decoding, Paused }

struct tuckˑtypeˑPlayerState_Decoding {
    tuckˑtypeˑHz sampleRate;
}

struct tuckˑtypeˑPlayerState {
    tuckˑtypeˑPlayerStateKind kind;
    union {
        tuckˑtypeˑPlayerState_Decoding tuckˑvariantˑdecoding;
    }
    void tuckFree() {
        final switch (kind) {
        case tuckˑtypeˑPlayerStateKind.Idle: break;
        case tuckˑtypeˑPlayerStateKind.Decoding: rt.tuckDrop(tuckˑvariantˑdecoding); break;
        case tuckˑtypeˑPlayerStateKind.Paused: break;
        }
    }
    tuckˑtypeˑPlayerState tuckDup() {
        tuckˑtypeˑPlayerState r = this;
        final switch (kind) {
        case tuckˑtypeˑPlayerStateKind.Idle: break;
        case tuckˑtypeˑPlayerStateKind.Decoding: r.tuckˑvariantˑdecoding = rt.tuckCopy(tuckˑvariantˑdecoding); break;
        case tuckˑtypeˑPlayerStateKind.Paused: break;
        }
        return r;
    }
    bool opEquals(const tuckˑtypeˑPlayerState o) const {
        if (kind != o.kind) return false;
        final switch (kind) {
        case tuckˑtypeˑPlayerStateKind.Idle: return true;
        case tuckˑtypeˑPlayerStateKind.Decoding: return tuckˑvariantˑdecoding == o.tuckˑvariantˑdecoding;
        case tuckˑtypeˑPlayerStateKind.Paused: return true;
        }
    }
}

__gshared rt.ObjectPool!(ubyte[512], 4) tuckˑpoolˑBufferPool;

struct tuckˑtypeˑVolume {
    ubyte level;
}

void validate_tuckˑtypeˑVolume(tuckˑtypeˑVolume self)
{
    version (tuckNoInvariants) {} else
    {
        if (!((self.level <= cast(ubyte)100)))
            rt.tuckInvariantFailed("level <= 100", "Volume");
    }
}

tuckˑtypeˑVolume __validated_tuckˑtypeˑVolume(tuckˑtypeˑVolume v)
{
    validate_tuckˑtypeˑVolume(v);
    return v;
}

struct TuckFˑtuckˑtaskˑstreamReader
{
    rt.TuckFrameHdr tuckHdr;
    rt.TuckSlot!(rt.TuckResult!(rt.TuckUnit))* tuckRes;
    rt.TuckResult!(rt.TuckUnit)* tuckDest;
    ubyte streamId;
    uint[] chunks;
    bool tuckDefer0;
}

TuckFˑtuckˑtaskˑstreamReader* TuckNewˑtuckˑtaskˑstreamReader(TuckFˑtuckˑtaskˑstreamReader* tuckAt, rt.TuckSlot!(rt.TuckResult!(rt.TuckUnit))* tuckRes, rt.TuckResult!(rt.TuckUnit)* tuckDest, ubyte streamId, uint[] chunks)
{
    auto f = tuckAt;
    if (f is null) f = new TuckFˑtuckˑtaskˑstreamReader;
    else { *f = TuckFˑtuckˑtaskˑstreamReader.init; f.tuckHdr.embedded = true; }
    f.tuckHdr.stage = &TuckSˑtuckˑtaskˑstreamReaderˑ0;
    f.tuckRes = tuckRes;
    f.tuckDest = tuckDest;
    f.streamId = streamId;
    f.chunks = chunks;
    return f;
}

rt.TuckHop TuckRetˑtuckˑtaskˑstreamReader(TuckFˑtuckˑtaskˑstreamReader* tuckF, rt.TuckResult!(rt.TuckUnit) v)
{
    rt.tuckSlFinish(tuckF.tuckRes, tuckF.tuckDest, v);
    TuckExitˑtuckˑtaskˑstreamReader(tuckF);
    return rt.tuckSlReturnHop(&tuckF.tuckHdr);
}

rt.TuckHop TuckSˑtuckˑtaskˑstreamReaderˑ0(void* env)
{
    auto tuckF = cast(TuckFˑtuckˑtaskˑstreamReader*) env;
    with (*tuckF)
    {
        tuckDefer0 = true;
        foreach (tuckˑvˑi; chunks) {
            rt.TuckResult!(rt.PoolHandle) tuckˑvˑbuf = rt.tuckPoolAcquire(tuckˑpoolˑBufferPool);
            if (!(tuckˑvˑbuf.status == rt.TuckStatus.Ok)) {
                return TuckRetˑtuckˑtaskˑstreamReader(tuckF, rt.tokVoid());
            }
            tuckˑregisterˑDMA1_CH3_EN_set(true);
            rt.tuckPoolRelease(tuckˑpoolˑBufferPool, tuckˑvˑbuf.value);
        }
        assert(0, "tuck: stackless tuckˑtaskˑstreamReader ended without a return");
    }
}

void TuckExitˑtuckˑtaskˑstreamReader(TuckFˑtuckˑtaskˑstreamReader* tuckF)
{
    with (*tuckF)
    {
        if (tuckDefer0)
        {
            rt.tuckDrop(chunks);
            tuckDefer0 = false;
        }
    }
}
void TuckXˑtuckˑtaskˑstreamReaderˑ0(TuckFˑtuckˑtaskˑstreamReader* tuckF)
{
    with (*tuckF)
    {
        if (tuckDefer0)
        {
            rt.tuckDrop(chunks);
            tuckDefer0 = false;
        }
    }
}

enum tuckˑactorˑDecoderMsgKind { msgPlay, msgPause, msgStop }

struct tuckˑactorˑDecoderMsg {
    tuckˑactorˑDecoderMsgKind tuckTag;
    tuckˑtypeˑHz rate;
}

struct tuckˑactorˑDecoder {
    tuckˑtypeˑPlayerState state;
    tuckˑtypeˑVolume vol;
    rt.Mailbox!(tuckˑactorˑDecoderMsg, 8) mailbox;
}

__gshared tuckˑactorˑDecoder tuckˑactorˑDecoderSingleton;

shared static this() {
    tuckˑactorˑDecoderSingleton.state = tuckˑtypeˑPlayerState(tuckˑtypeˑPlayerStateKind.Idle);
    tuckˑactorˑDecoderSingleton.vol = __validated_tuckˑtypeˑVolume(tuckˑtypeˑVolume(level: cast(ubyte)80));
}

void handleMsg_tuckˑactorˑDecoder(ref tuckˑactorˑDecoder self, tuckˑactorˑDecoderMsg msg) {
    final switch (msg.tuckTag) {
        case tuckˑactorˑDecoderMsgKind.msgPlay:
            auto rate = msg.rate;
            final switch (self.state.kind) {
            case tuckˑtypeˑPlayerStateKind.Idle:
                self.state = tuckˑtypeˑPlayerState(kind: tuckˑtypeˑPlayerStateKind.Decoding, tuckˑvariantˑdecoding: tuckˑtypeˑPlayerState_Decoding(sampleRate: rate));
                raise_tuckˑregistryˑSystemEvents_PlaybackStarted();
                tuckˑregisterˑDAC_CR_EN_set(true);
                break;
            case tuckˑtypeˑPlayerStateKind.Paused:
                self.state = tuckˑtypeˑPlayerState(kind: tuckˑtypeˑPlayerStateKind.Decoding, tuckˑvariantˑdecoding: tuckˑtypeˑPlayerState_Decoding(sampleRate: rate));
                raise_tuckˑregistryˑSystemEvents_PlaybackStarted();
                tuckˑregisterˑDAC_CR_EN_set(true);
                break;
            case tuckˑtypeˑPlayerStateKind.Decoding:
                rt.tuckPending("play", false, true);
                break;
            }
            break;
        case tuckˑactorˑDecoderMsgKind.msgPause:
            final switch (self.state.kind) {
            case tuckˑtypeˑPlayerStateKind.Decoding:
                self.state = tuckˑtypeˑPlayerState(tuckˑtypeˑPlayerStateKind.Paused);
                break;
            case tuckˑtypeˑPlayerStateKind.Idle:
                rt.tuckPending("pause", false, true);
                break;
            case tuckˑtypeˑPlayerStateKind.Paused:
                rt.tuckPending("pause", false, true);
                break;
            }
            tuckˑregisterˑDAC_CR_EN_set(false);
            break;
        case tuckˑactorˑDecoderMsgKind.msgStop:
            self.state = tuckˑtypeˑPlayerState(tuckˑtypeˑPlayerStateKind.Idle);
            raise_tuckˑregistryˑSystemEvents_PlaybackStopped();
            tuckˑregisterˑDAC_CR_EN_set(false);
            break;
    }
}

__gshared void* tuckˑactorˑDecoderSlot;

bool drain_tuckˑactorˑDecoder() {
    bool did = false;
    foreach (ref msg; tuckˑactorˑDecoderSingleton.mailbox) {
        handleMsg_tuckˑactorˑDecoder(tuckˑactorˑDecoderSingleton, msg);
        rt.tuckCheckWaiters();
        did = true;
    }
    return did;
}

void sendPlay_tuckˑactorˑDecoder(ref tuckˑactorˑDecoder self, tuckˑtypeˑHz rate) {
    rt.sendWaiting(self.mailbox, tuckˑactorˑDecoderMsg(tuckTag: tuckˑactorˑDecoderMsgKind.msgPlay, rate: rate), tuckˑactorˑDecoderSlot, "Decoder");
    rt.tuckNotifySend(tuckˑactorˑDecoderSlot);
}

void sendPause_tuckˑactorˑDecoder(ref tuckˑactorˑDecoder self) {
    rt.sendWaiting(self.mailbox, tuckˑactorˑDecoderMsg(tuckTag: tuckˑactorˑDecoderMsgKind.msgPause), tuckˑactorˑDecoderSlot, "Decoder");
    rt.tuckNotifySend(tuckˑactorˑDecoderSlot);
}

void sendStop_tuckˑactorˑDecoder(ref tuckˑactorˑDecoder self) {
    rt.sendWaiting(self.mailbox, tuckˑactorˑDecoderMsg(tuckTag: tuckˑactorˑDecoderMsgKind.msgStop), tuckˑactorˑDecoderSlot, "Decoder");
    rt.tuckNotifySend(tuckˑactorˑDecoderSlot);
}


static assert((tuckˑtypeˑVolume.sizeof == 1L));

void tuckˑfnˑSystemEvents_PlaybackStarted() {
    tuckˑregisterˑDAC_CR_EN_set(true);
}

void tuckˑfnˑSystemEvents_PlaybackStopped() {
    tuckˑregisterˑDAC_CR_EN_set(false);
}

void tuckˑfnˑSystemEvents_HardwareError(ubyte code) {
    ubyte tuckˑvˑfailed = code;
    tuckˑregisterˑDAC_CR_EN_set(false);
}

void tuckˑfnˑmain() {
}

int main(string[] args) {
    rt.tuckSetArgs(args);
    rt.tuckAsyncInit();
    tuckˑactorˑDecoderSlot = rt.tuckStartActorFrame(&drain_tuckˑactorˑDecoder);
    rt.tuckLeakMark();
    tuckˑfnˑmain();
    rt.tuckSlRunAll();
    rt.tuckRun();
    rt.tuckDrainActors();
    return rt.tuckLeakCheck(0);
}
