# compiler/tuck_holders.nim — who is connected to a resource (2027-01-02)
#
# docs/design/2027-01-02-resources-as-connections.md. A holder is main (0), an
# actor, or a task: whoever is running now is `tuckHolderCur`, set by a task's
# frame stages and a coroutine's resume, and by an actor's drain. A row lists the
# holders connected to it, and each holder lists its connections, so a task's
# end ends every one of them. Both lists change under a lock: the row's under
# its table's, a holder's under `holderLock`, taken in that order.


when defined(freestanding):
  var tuckHolderCur*: uint32
else:
  var tuckHolderCur* {.threadvar.}: uint32
    ## The holder running on this thread. 0 is main's.

type
  HolderLeave* = proc(t: pointer, slot, gen, who: uint32) {.nimcall.}
  HolderConn = object
    leave: HolderLeave   ## ends `who`'s connection to row (slot, gen) of table `t`
    t: pointer
    slot, gen: uint32
  HolderRec = object
    prev: uint32         ## the holder that ran before it entered
    nextFree: uint32     ## plus one
    leaves: bool         ## a task's: it lists its connections, to end them. Main
                         ## and actors never leave (the end closes what they hold)
    conns: ptr UncheckedArray[HolderConn]
    n, cap: int32

var
  holderRecs: ptr UncheckedArray[HolderRec]
  holderLen, holderCap: int
  holderFree: uint32
  holderLock: int32

proc rawFree(p: pointer) =
  when defined(freestanding):
    proc tuckFreeC(p: pointer) {.importc: "free", header: "<stdlib.h>".}
    tuckFreeC(p)
  else: deallocShared(p)

proc rawAlloc0(bytes: int): pointer =
  when defined(freestanding):
    proc tuckCallocC(n, size: csize_t): pointer {.importc: "calloc", header: "<stdlib.h>".}
    proc tuckFatal(msg: cstring) {.importc: "tuck_fatal", noreturn.}
    result = tuckCallocC(1, csize_t(bytes))
    if result == nil: tuckFatal("TUCK RESOURCE: out of heap for holders")
  else: result = allocShared0(bytes)

proc grown[E](p: ptr UncheckedArray[E], n: int, cap: var int32): ptr UncheckedArray[E] =
  ## `p` with room for one more than `n`: doubled and copied when full.
  if n < int(cap): return p
  let more = max(4, 2 * int(cap))
  result = cast[ptr UncheckedArray[E]](rawAlloc0(more * sizeof(E)))
  if p != nil:
    copyMem(result, p, n * sizeof(E))
    rawFree(p)
  cap = int32(more)

proc lockHolders() {.inline.} =
  when not defined(freestanding):
    while atomicExchangeN(addr holderLock, 1'i32, ATOMIC_ACQUIRE) != 0: cpuRelax()

proc unlockHolders() {.inline.} =
  when not defined(freestanding): atomicStoreN(addr holderLock, 0'i32, ATOMIC_RELEASE)

proc recOf(who: uint32): ptr HolderRec {.inline.} = addr holderRecs[int(who)]

proc newHolder(): uint32 =
  ## A free holder record; record 0 is main's. Holders locked.
  if holderLen == 0:
    var c32 = int32(holderCap)
    holderRecs = grown(holderRecs, 0, c32)
    holderCap = int(c32)
    holderLen = 1                          # main's
  if holderFree != 0:
    result = holderFree - 1
    holderFree = recOf(result).nextFree
  else:
    var c32 = int32(holderCap)
    holderRecs = grown(holderRecs, holderLen, c32)
    holderCap = int(c32)
    result = uint32(holderLen)
    inc holderLen
  recOf(result).n = 0
  recOf(result).leaves = false

proc tuckHolderNew*(): uint32 =
  ## A lasting holder, such as an actor's: it never leaves.
  lockHolders()
  result = newHolder()
  unlockHolders()

proc tuckHolderEnter*() =
  ## A task begins: it is a holder of its own from here on.
  lockHolders()
  let id = newHolder()
  recOf(id).prev = tuckHolderCur
  recOf(id).leaves = true
  unlockHolders()
  tuckHolderCur = id

proc holdersGrown*(p: ptr UncheckedArray[uint32], n: int, cap: var int32): ptr UncheckedArray[uint32] =
  ## A row's holder list with room for one more.
  grown(p, n, cap)

proc holderAdd*(who: uint32, leave: HolderLeave, t: pointer, slot, gen: uint32) =
  lockHolders()
  if int(who) >= holderLen or not recOf(who).leaves:
    unlockHolders()
    return
  let r = recOf(who)
  r.conns = grown(r.conns, int(r.n), r.cap)
  r.conns[r.n] = HolderConn(leave: leave, t: t, slot: slot, gen: gen)
  inc r.n
  unlockHolders()

proc holderDrop*(who: uint32, t: pointer, slot, gen: uint32) =
  lockHolders()
  if int(who) < holderLen and recOf(who).leaves:
    let r = recOf(who)
    for i in 0 ..< int(r.n):
      if r.conns[i].t == t and r.conns[i].slot == slot and r.conns[i].gen == gen:
        r.conns[i] = r.conns[r.n - 1]
        dec r.n
        break
  unlockHolders()

proc tuckHolderLeave*() =
  ## A task ends: each of its connections ends, then the holder that ran before
  ## it runs again. A closing fn runs here, in the task, as any `finish`'s does.
  let who = tuckHolderCur
  while true:
    lockHolders()
    let r = recOf(who)
    if r.n == 0:
      tuckHolderCur = r.prev
      r.nextFree = holderFree
      holderFree = who + 1
      unlockHolders()
      return
    dec r.n
    let c = r.conns[r.n]
    unlockHolders()
    c.leave(c.t, c.slot, c.gen, who)

