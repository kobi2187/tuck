{.experimental: "codeReordering".}
import "../compiler/tuck_rt"

proc `==`*(a, b: tuckˑtypeˑPlayerState): bool {.noSideEffect.}
proc tuckDrop*(x: var tuckˑtypeˑPlayerState)

proc tuckˑfnˑSystemEvents_PlaybackStarted*(): void
proc tuckˑfnˑSystemEvents_PlaybackStopped*(): void
proc tuckˑfnˑSystemEvents_HardwareError*(code: uint8): void
proc tuckˑfnˑmain*(): void

type tuckˑtypeˑHz* = distinct uint32
proc `+`*(a, b: tuckˑtypeˑHz): tuckˑtypeˑHz {.borrow.}
proc `-`*(a, b: tuckˑtypeˑHz): tuckˑtypeˑHz {.borrow.}
proc `*`*(a, b: tuckˑtypeˑHz): tuckˑtypeˑHz {.borrow.}
proc `div`*(a, b: tuckˑtypeˑHz): tuckˑtypeˑHz {.borrow.}
proc `mod`*(a, b: tuckˑtypeˑHz): tuckˑtypeˑHz {.borrow.}
proc `==`*(a, b: tuckˑtypeˑHz): bool {.borrow.}
proc `<`*(a, b: tuckˑtypeˑHz): bool {.borrow.}
proc `<=`*(a, b: tuckˑtypeˑHz): bool {.borrow.}
proc `$`*(a: tuckˑtypeˑHz): string {.borrow.}

type tuckˑtypeˑMilliseconds* = distinct uint32
proc `+`*(a, b: tuckˑtypeˑMilliseconds): tuckˑtypeˑMilliseconds {.borrow.}
proc `-`*(a, b: tuckˑtypeˑMilliseconds): tuckˑtypeˑMilliseconds {.borrow.}
proc `*`*(a, b: tuckˑtypeˑMilliseconds): tuckˑtypeˑMilliseconds {.borrow.}
proc `div`*(a, b: tuckˑtypeˑMilliseconds): tuckˑtypeˑMilliseconds {.borrow.}
proc `mod`*(a, b: tuckˑtypeˑMilliseconds): tuckˑtypeˑMilliseconds {.borrow.}
proc `==`*(a, b: tuckˑtypeˑMilliseconds): bool {.borrow.}
proc `<`*(a, b: tuckˑtypeˑMilliseconds): bool {.borrow.}
proc `<=`*(a, b: tuckˑtypeˑMilliseconds): bool {.borrow.}
proc `$`*(a: tuckˑtypeˑMilliseconds): string {.borrow.}

type
  tuckˑtypeˑPlayerStateKind* = enum Idle, Decoding, Paused
  tuckˑtypeˑPlayerState_Decoding* = object
    sampleRate*: tuckˑtypeˑHz
  tuckˑtypeˑPlayerState* = object
    case kind*: tuckˑtypeˑPlayerStateKind
    of Idle: discard
    of Decoding: tuckˑvariantˑdecoding*: tuckˑtypeˑPlayerState_Decoding
    of Paused: discard

proc `==`*(a, b: tuckˑtypeˑPlayerState): bool {.noSideEffect.} =
  if a.kind != b.kind: return false
  case a.kind
  of Idle: true
  of Decoding: a.tuckˑvariantˑdecoding == b.tuckˑvariantˑdecoding
  of Paused: true

proc tuckDrop*(x: var tuckˑtypeˑPlayerState) =
  case x.kind
  of Idle: discard
  of Decoding: tuckDrop(x.tuckˑvariantˑdecoding)
  of Paused: discard
proc canTransition*(frm, to: tuckˑtypeˑPlayerStateKind): bool =
  case frm
  of Idle: to in {Decoding}
  of Decoding: to in {Paused, Idle}
  of Paused: to in {Decoding, Idle}
proc transitionTo*(self: var tuckˑtypeˑPlayerState, target: tuckˑtypeˑPlayerState) =
  if not canTransition(self.kind, target.kind):
    raise newException(ValueError, "Invalid transition " & $self.kind & " -> " & $target.kind)
  self = target

type tuckˑtypeˑVolume* = object
  level*: uint8

proc validate*(self: tuckˑtypeˑVolume) =
  when not defined(tuckNoInvariants):
    if not ((self.level <= 100'u8)): tuckInvariantFailed("level <= 100", "Volume")

type tuckˑregistryˑSystemEventsKind* = enum PlaybackStarted, PlaybackStopped, HardwareError

var latesttuckˑregistryˑSystemEvents*: tuckˑregistryˑSystemEventsKind
var latestRaisedtuckˑregistryˑSystemEvents*: bool

proc raise_tuckˑregistryˑSystemEvents_PlaybackStarted*() =
  (latesttuckˑregistryˑSystemEvents, latestRaisedtuckˑregistryˑSystemEvents) = (tuckˑregistryˑSystemEventsKind.PlaybackStarted, true)
  tuckˑfnˑSystemEvents_PlaybackStarted()

proc raise_tuckˑregistryˑSystemEvents_PlaybackStopped*() =
  (latesttuckˑregistryˑSystemEvents, latestRaisedtuckˑregistryˑSystemEvents) = (tuckˑregistryˑSystemEventsKind.PlaybackStopped, true)
  tuckˑfnˑSystemEvents_PlaybackStopped()

proc raise_tuckˑregistryˑSystemEvents_HardwareError*(code: uint8) =
  (latesttuckˑregistryˑSystemEvents, latestRaisedtuckˑregistryˑSystemEvents) = (tuckˑregistryˑSystemEventsKind.HardwareError, true)
  tuckˑfnˑSystemEvents_HardwareError(code)


var tuckˑregisterˑDAC_CR = cast[ptr uint32](0x40007400)
const tuckˑregisterˑDAC_CR_EN_SHIFT = 0
const tuckˑregisterˑDAC_CR_BOFF_SHIFT = 1
proc tuckˑregisterˑDAC_CR_EN_get*(): bool {.inline.} =
  (tuck_rt.tuckVolatileLoad(tuckˑregisterˑDAC_CR) and (1'u32 shl tuckˑregisterˑDAC_CR_EN_SHIFT)) != 0
proc tuckˑregisterˑDAC_CR_EN_set*(value: bool) {.inline.} =
  let mask = 1'u32 shl tuckˑregisterˑDAC_CR_EN_SHIFT
  if value: tuck_rt.tuckVolatileStore(tuckˑregisterˑDAC_CR, tuck_rt.tuckVolatileLoad(tuckˑregisterˑDAC_CR) or mask)
  else: tuck_rt.tuckVolatileStore(tuckˑregisterˑDAC_CR, tuck_rt.tuckVolatileLoad(tuckˑregisterˑDAC_CR) and not mask)
proc tuckˑregisterˑDAC_CR_BOFF_get*(): bool {.inline.} =
  (tuck_rt.tuckVolatileLoad(tuckˑregisterˑDAC_CR) and (1'u32 shl tuckˑregisterˑDAC_CR_BOFF_SHIFT)) != 0
proc tuckˑregisterˑDAC_CR_BOFF_set*(value: bool) {.inline.} =
  let mask = 1'u32 shl tuckˑregisterˑDAC_CR_BOFF_SHIFT
  if value: tuck_rt.tuckVolatileStore(tuckˑregisterˑDAC_CR, tuck_rt.tuckVolatileLoad(tuckˑregisterˑDAC_CR) or mask)
  else: tuck_rt.tuckVolatileStore(tuckˑregisterˑDAC_CR, tuck_rt.tuckVolatileLoad(tuckˑregisterˑDAC_CR) and not mask)

var tuckˑregisterˑDMA1_CH3 = cast[ptr uint32](0x40020030)
const tuckˑregisterˑDMA1_CH3_EN_SHIFT = 0
const tuckˑregisterˑDMA1_CH3_TCIE_SHIFT = 1
proc tuckˑregisterˑDMA1_CH3_EN_get*(): bool {.inline.} =
  (tuck_rt.tuckVolatileLoad(tuckˑregisterˑDMA1_CH3) and (1'u32 shl tuckˑregisterˑDMA1_CH3_EN_SHIFT)) != 0
proc tuckˑregisterˑDMA1_CH3_EN_set*(value: bool) {.inline.} =
  let mask = 1'u32 shl tuckˑregisterˑDMA1_CH3_EN_SHIFT
  if value: tuck_rt.tuckVolatileStore(tuckˑregisterˑDMA1_CH3, tuck_rt.tuckVolatileLoad(tuckˑregisterˑDMA1_CH3) or mask)
  else: tuck_rt.tuckVolatileStore(tuckˑregisterˑDMA1_CH3, tuck_rt.tuckVolatileLoad(tuckˑregisterˑDMA1_CH3) and not mask)
proc tuckˑregisterˑDMA1_CH3_TCIE_get*(): bool {.inline.} =
  (tuck_rt.tuckVolatileLoad(tuckˑregisterˑDMA1_CH3) and (1'u32 shl tuckˑregisterˑDMA1_CH3_TCIE_SHIFT)) != 0
proc tuckˑregisterˑDMA1_CH3_TCIE_set*(value: bool) {.inline.} =
  let mask = 1'u32 shl tuckˑregisterˑDMA1_CH3_TCIE_SHIFT
  if value: tuck_rt.tuckVolatileStore(tuckˑregisterˑDMA1_CH3, tuck_rt.tuckVolatileLoad(tuckˑregisterˑDMA1_CH3) or mask)
  else: tuck_rt.tuckVolatileStore(tuckˑregisterˑDMA1_CH3, tuck_rt.tuckVolatileLoad(tuckˑregisterˑDMA1_CH3) and not mask)

var tuckˑpoolˑBufferPool* = ObjectPool[array[512, uint8], 4]()
type TuckFˑtuckˑtaskˑstreamReader* = object
    tuckHdr*: TuckFrameHdr
    tuckRes*: ptr TuckSlot[TuckResult[tuple[]]]
    tuckDest*: ptr TuckResult[tuple[]]
    streamId: uint8
    chunks: seq[uint32]
    tuckDefer0: bool

proc TuckSˑtuckˑtaskˑstreamReaderˑ0*(env: pointer): TuckHop {.nimcall.}
proc tuckSlExit(tuckF: ptr TuckFˑtuckˑtaskˑstreamReader)
proc TuckXˑtuckˑtaskˑstreamReaderˑ0(tuckF: ptr TuckFˑtuckˑtaskˑstreamReader)
proc TuckNewˑtuckˑtaskˑstreamReader*(tuckAt: ptr TuckFˑtuckˑtaskˑstreamReader, tuckRes: ptr TuckSlot[TuckResult[tuple[]]], tuckDest: ptr TuckResult[tuple[]], streamId: uint8, chunks: seq[uint32]): ptr TuckFˑtuckˑtaskˑstreamReader =
  if tuckAt == nil: result = tuckSlAlloc(TuckFˑtuckˑtaskˑstreamReader)
  else:
    zeroMem(tuckAt, sizeof(TuckFˑtuckˑtaskˑstreamReader))
    result = tuckAt
    result.tuckHdr.embedded = true
  result.tuckHdr.stage = TuckSˑtuckˑtaskˑstreamReaderˑ0
  result.tuckRes = tuckRes
  result.tuckDest = tuckDest
  tuckStore(result.streamId, streamId)
  tuckStore(result.chunks, chunks)

proc TuckSˑtuckˑtaskˑstreamReaderˑ0*(env: pointer): TuckHop {.nimcall.} =
  let tuckF = cast[ptr TuckFˑtuckˑtaskˑstreamReader](env)
  template streamId: untyped = tuckF.streamId
  template chunks: untyped = tuckF.chunks
  tuckF.tuckDefer0 = true
  for tuckˑvˑi in tuckItems(chunks):
    if true:
      var tuckˑvˑbuf = tuckPoolAcquire(tuckˑpoolˑBufferPool)
      if not tuckˑvˑbuf.ok:
        if true:
          return tuckSlRet(tuckF, tokVoid(), tuckSlExit)
      tuckˑregisterˑDMA1_CH3_EN_set(true)
      tuckPoolRelease(tuckˑpoolˑBufferPool, tuckˑvˑbuf.value)
  quit "tuck: stackless tuckˑtaskˑstreamReader ended without a return"

proc tuckSlExit(tuckF: ptr TuckFˑtuckˑtaskˑstreamReader) =
  template streamId: untyped = tuckF.streamId
  template chunks: untyped = tuckF.chunks
  if tuckF.tuckDefer0:
    tuckDrop(chunks)
    tuckF.tuckDefer0 = false
  discard

proc TuckXˑtuckˑtaskˑstreamReaderˑ0(tuckF: ptr TuckFˑtuckˑtaskˑstreamReader) =
  template streamId: untyped = tuckF.streamId
  template chunks: untyped = tuckF.chunks
  if tuckF.tuckDefer0:
    tuckDrop(chunks)
    tuckF.tuckDefer0 = false


type tuckˑactorˑDecoderMsgKind* = enum msgPlay, msgPause, msgStop
type tuckˑactorˑDecoderMsg* = object
  tuckTag*: tuckˑactorˑDecoderMsgKind
  rate*: tuckˑtypeˑHz

type tuckˑactorˑDecoder* = ptr tuckˑactorˑDecoderState
type tuckˑactorˑDecoderState* = object
  state*: tuckˑtypeˑPlayerState
  vol*: tuckˑtypeˑVolume
  mailbox*: Mailbox[tuckˑactorˑDecoderMsg, 8]

var tuckˑactorˑDecoderStorage*: tuckˑactorˑDecoderState
tuckˑactorˑDecoderStorage.state = tuckˑtypeˑPlayerState(kind: Idle)
tuckˑactorˑDecoderStorage.vol = (let tuckInv1 = tuckˑtypeˑVolume(level: 80'u8); validate(tuckInv1); tuckInv1)
let tuckˑactorˑDecoderSingleton* = addr tuckˑactorˑDecoderStorage

proc handleMsg*(self: tuckˑactorˑDecoder, msg: tuckˑactorˑDecoderMsg) =
  case msg.tuckTag
  of msgPlay:
    let rate = msg.rate
    if true:
      (case self.state.kind
      of Idle:
        if true:
          self.state = tuckSum(tuckˑtypeˑPlayerState, Decoding, tuckˑvariantˑdecoding, tuckˑtypeˑPlayerState_Decoding(sampleRate: rate))
          raise_tuckˑregistryˑSystemEvents_PlaybackStarted()
          tuckˑregisterˑDAC_CR_EN_set(true)
      of Paused:
        if true:
          self.state = tuckSum(tuckˑtypeˑPlayerState, Decoding, tuckˑvariantˑdecoding, tuckˑtypeˑPlayerState_Decoding(sampleRate: rate))
          raise_tuckˑregistryˑSystemEvents_PlaybackStarted()
          tuckˑregisterˑDAC_CR_EN_set(true)
      of Decoding:
        tuckPending("play", false, true))
  of msgPause:
    if true:
      (case self.state.kind
      of Decoding:
        self.state = tuckˑtypeˑPlayerState(kind: Paused)
      of Idle:
        tuckPending("pause", false, true)
      of Paused:
        tuckPending("pause", false, true))
      tuckˑregisterˑDAC_CR_EN_set(false)
  of msgStop:
    if true:
      self.state = tuckˑtypeˑPlayerState(kind: Idle)
      raise_tuckˑregistryˑSystemEvents_PlaybackStopped()
      tuckˑregisterˑDAC_CR_EN_set(false)

proc draintuckˑactorˑDecoder(): bool {.gcsafe.} =
  {.cast(gcsafe).}:
    result = false
    for m in messages(tuckˑactorˑDecoderSingleton.mailbox):
      handleMsg(tuckˑactorˑDecoderSingleton, m)
      tuckCheckWaiters()
      result = true

var tuckˑactorˑDecoderSlot*: pointer
proc registerActortuckˑactorˑDecoder*() =
  tuckˑactorˑDecoderSlot = tuckStartActorFrame(draintuckˑactorˑDecoder)

static: assert((sizeof(tuckˑtypeˑVolume) == 1))
proc tuckˑfnˑSystemEvents_PlaybackStarted*(): void =
  tuckˑregisterˑDAC_CR_EN_set(true)

proc tuckˑfnˑSystemEvents_PlaybackStopped*(): void =
  tuckˑregisterˑDAC_CR_EN_set(false)

proc tuckˑfnˑSystemEvents_HardwareError*(code: uint8): void =
  var tuckˑvˑfailed = code
  tuckˑregisterˑDAC_CR_EN_set(false)

proc tuckˑfnˑmain*(): void =
  discard

