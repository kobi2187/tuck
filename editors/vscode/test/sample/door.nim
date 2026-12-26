{.experimental: "codeReordering".}
import "../../../../compiler/tuck_rt"

proc `==`*(a, b: tuckˑtypeˑDoor): bool {.noSideEffect.}
proc tuckDrop*(x: var tuckˑtypeˑDoor)

proc tuckˑfnˑclose*(d: tuckˑtypeˑDoor): tuckˑtypeˑDoor
proc tuckˑfnˑlock*(d: tuckˑtypeˑDoor, code: int): tuckˑtypeˑDoor
proc tuckˑfnˑunlock*(d: tuckˑtypeˑDoor): tuckˑtypeˑDoor
proc tuckˑfnˑopen*(d: tuckˑtypeˑDoor): tuckˑtypeˑDoor
proc tuckˑfnˑspanOf*(a: uint8): tuckˑtypeˑSpan
proc tuckˑfnˑnarrow*(a: uint8): tuckˑtypeˑSpan
proc tuckˑfnˑsize*(n: int): int
proc tuckˑfnˑmain*(): int

type
  tuckˑtypeˑDoorKind* = enum Open, Shut, Locked
  tuckˑtypeˑDoor_Open* = object
    since*: int
  tuckˑtypeˑDoor_Locked* = object
    code*: int
  tuckˑtypeˑDoor* = object
    case kind*: tuckˑtypeˑDoorKind
    of Open: tuckˑvariantˑopen*: tuckˑtypeˑDoor_Open
    of Shut: discard
    of Locked: tuckˑvariantˑlocked*: tuckˑtypeˑDoor_Locked

proc `==`*(a, b: tuckˑtypeˑDoor): bool {.noSideEffect.} =
  if a.kind != b.kind: return false
  case a.kind
  of Open: a.tuckˑvariantˑopen == b.tuckˑvariantˑopen
  of Shut: true
  of Locked: a.tuckˑvariantˑlocked == b.tuckˑvariantˑlocked

proc tuckDrop*(x: var tuckˑtypeˑDoor) =
  case x.kind
  of Open: tuckDrop(x.tuckˑvariantˑopen)
  of Shut: discard
  of Locked: tuckDrop(x.tuckˑvariantˑlocked)
proc canTransition*(frm, to: tuckˑtypeˑDoorKind): bool =
  case frm
  of Open: to in {Shut}
  of Shut: to in {Locked, Open}
  of Locked: to in {Shut}
proc transitionTo*(self: var tuckˑtypeˑDoor, target: tuckˑtypeˑDoor) =
  if not canTransition(self.kind, target.kind):
    raise newException(ValueError, "Invalid transition " & $self.kind & " -> " & $target.kind)
  self = target

type tuckˑtypeˑSpan* = object
  lo*: int
  hi*: int

proc validate*(self: tuckˑtypeˑSpan) =
  when not defined(tuckNoInvariants):
    if not ((self.lo <= self.hi)): tuckInvariantFailed("lo <= hi", "Span")

proc tuckˑfnˑclose*(d: tuckˑtypeˑDoor): tuckˑtypeˑDoor =
  return tuckˑtypeˑDoor(kind: Shut)

proc tuckˑfnˑlock*(d: tuckˑtypeˑDoor, code: int): tuckˑtypeˑDoor =
  return tuckSum(tuckˑtypeˑDoor, Locked, tuckˑvariantˑlocked, tuckˑtypeˑDoor_Locked(code: code))

proc tuckˑfnˑunlock*(d: tuckˑtypeˑDoor): tuckˑtypeˑDoor =
  return tuckˑtypeˑDoor(kind: Shut)

proc tuckˑfnˑopen*(d: tuckˑtypeˑDoor): tuckˑtypeˑDoor =
  return tuckSum(tuckˑtypeˑDoor, Open, tuckˑvariantˑopen, tuckˑtypeˑDoor_Open(since: 0))

proc tuckˑfnˑspanOf*(a: uint8): tuckˑtypeˑSpan =
  return (let tuckInv1 = tuckˑtypeˑSpan(lo: int(a), hi: 300); validate(tuckInv1); tuckInv1)

proc tuckˑfnˑnarrow*(a: uint8): tuckˑtypeˑSpan =
  return (let tuckInv2 = tuckˑtypeˑSpan(lo: int(a), hi: 3); validate(tuckInv2); tuckInv2)

proc tuckˑfnˑring*[T0](p0: T0): int =
  tuckPending("ring", false, true)


proc tuckˑfnˑsize*(n: int): int =
  if (n > 2):
    if true:
      return 1
  return 0

proc tuckˑfnˑmain*(): int =
  return tuckˑfnˑsize(3)

