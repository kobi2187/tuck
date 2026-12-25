# compiler/tuck_mem.nim
## The runtime's memory section: what the ownership rules decide, printed as
## calls (see the comment below). Imported by tuck_rt, which re-exports it, and
## by tuck_async / tuck_coro, which manage their own storage the same way.
import std/typetraits
import ./tuck_say   # tuckStop: a message, then exit 1

# --- memory: the ownership rules, printed ------------------------------------
# A Tuck program is compiled with `--mm:none -d:useMalloc`: no collector, no
# destructors, so storage is freed where the rules say (`tuckDrop`) and
# nowhere else. Under that setting Nim copies a seq, a string or an object
# holding one on every assignment from a place and never frees the old
# value, so what the rules decide is printed in terms of bits:
#
#   tuckCopy     a value that shares no storage with its argument (rule S)
#   tuckMove     the value, and the place it came from emptied (rule M)
#   tuckStore    a value built here, stored by its bits (no copy of a copy)
#   tuckReplace  drop what the place held, store the new value (rule D)
#   tuckDrop     free what a value owns, deeply (rule D)
#   tuckPush / tuckStrAppend   grow in place, freeing the block it left
#
# A seq and a string are one pointer to a block that begins with two words,
# the length and the capacity; `tuckPush` and `tuckStrAppend` know that
# layout (the Nim pinned in CI), `static` below checks the part they rely on.
# Nim's own `copyMem`/`zeroMem` are calls into its system module (`nimCopyMem`,
# `nimSetMem`, and `__memcpy_chk` under fortification) that the C compiler does
# not inline, so moving a one-word seq was a call: 789k of them were 14% of
# fannkuch's instructions. Named straight at libc, a copy of a size the compiler
# can see is a move.
proc cMemcpy(dest, src: pointer, n: csize_t) {.importc: "memcpy", header: "<string.h>".}
proc cMemset(dest: pointer, c: cint, n: csize_t) {.importc: "memset", header: "<string.h>".}
template fastCopy(dest, src: pointer, n: untyped) = cMemcpy(dest, src, csize_t(n))
template fastZero(dest: pointer, n: untyped) = cMemset(dest, 0, csize_t(n))

# Release builds link a small-block allocator over glibc's (tuck_malloc.c):
# every block this runtime and the program allocate is freed by hand, so
# malloc/free are the hot path of anything that builds trees, strings, Seqs.
# Not a library: its `malloc` would take the place of the app's.
when defined(release) and defined(linux) and appType != "lib" and not defined(tuckNoArena):
  {.compile: "tuck_malloc.c".}

proc cMalloc(n: csize_t): pointer {.importc: "malloc", header: "<stdlib.h>".}
proc cRealloc(p: pointer, n: csize_t): pointer {.importc: "realloc", header: "<stdlib.h>".}

proc outOfMemory() {.noreturn, codegenDecl: tuckStopDecl.} =
  ## No block to be had: the program stops here, not at a write through nil,
  ## which a board without an MPU lets pass.
  when defined(freestanding):
    proc tuckFatal(msg: cstring) {.importc: "tuck_fatal", noreturn.}
    tuckFatal("tuck heap exhausted")
  else:
    tuckStop("out of memory")

template orStop(p: pointer): pointer =
  let got = p
  if unlikely(got == nil): outOfMemory()
  got

proc heapAlloc(n: csize_t): pointer {.inline.} = orStop(cMalloc(n))
proc heapGrow(p: pointer, n: csize_t): pointer {.inline.} = orStop(cRealloc(p, n))
proc heapFree(p: pointer) {.importc: "free", header: "<stdlib.h>".}

type SeqHead = object
  len, reserved: int

const
  seqShallowFlag = 1 shl (sizeof(int) * 8 - 1)   # a seq Nim does not own
  strLitFlag = 1 shl (sizeof(int) * 8 - 2)       # a string literal: static
  flagBits = seqShallowFlag or strLitFlag
  headSize = sizeof(SeqHead)

static:
  doAssert not defined(nimSeqsV2) and not defined(gcDestructors),
    "tuck_rt's memory section expects --mm:none (the classic seq layout)"

template headOf(x: typed): ptr SeqHead = cast[ptr SeqHead](cast[pointer](x))

template ownsNothingToFree(T: typedesc): bool =
  ## A value of `T` holds no storage a drop could free.
  supportsCopyMem(T) or T is ref or T is ptr or T is pointer or
    T is proc or T is cstring

proc tuckDrop*[T](x: var T)

proc dropBlock[T](x: var T) =
  ## A string's or seq's block: freed unless Nim did not allocate it (a
  ## literal, a shallow seq), and `x` left empty.
  let h = headOf(x)
  if h != nil and (h.reserved and flagBits) == 0: heapFree(h)
  fastZero(addr x, sizeof(T))

proc dropSeq[T](x: var seq[T]) =
  ## Each element first when it owns storage, then the block.
  mixin tuckDrop
  if headOf(x) != nil:
    when not supportsCopyMem(T):
      for e in x.mitems: tuckDrop(e)
    dropBlock(x)

proc tuckDrop*[T](x: var T) =
  ## Free what `x` owns, deeply, and leave it empty. A string literal and a
  ## seq Nim did not allocate are left alone.
  mixin tuckDrop
  when ownsNothingToFree(T): discard
  elif T is string: dropBlock(x)
  elif T is seq: dropSeq(x)
  elif T is array:
    when not supportsCopyMem(typeof(x[0])):
      for e in x.mitems: tuckDrop(e)
  else:
    # On a case object (a payload sum) `fields` walks the live branch, and the
    # discriminator, which cannot be passed as a `var`. This is the drop found
    # for a sum whose own module the caller does not import (A226).
    for f in fields(x):
      when not ownsNothingToFree(typeof(f)): tuckDrop(f)

proc tuckEqual*[T](a, b: T): bool =
  ## Do two values hold the same thing, at any depth? Nim's own `==` will not
  ## walk two case objects side by side, and the one a payload sum comes with is
  ## seen only by the modules that import it (A226). The discriminator is a
  ## field like any other and comes first, so past it both hold one branch.
  when T is seq:
    if a.len != b.len: return false
    for i in 0 ..< a.len:
      if not tuckEqual(a[i], b[i]): return false
    true
  elif T is array:
    for i in low(a) .. high(a):
      if not tuckEqual(a[i], b[i]): return false
    true
  elif T is object or T is tuple:
    for na, fa in fieldPairs(a):
      for nb, fb in fieldPairs(b):
        when na == nb:
          if not tuckEqual(fa, fb): return false
    true
  else: a == b

proc tuckCopy*[T](x: T): T {.inline.} =
  ## A value sharing nothing with `x`: Nim's own assignment, which under
  ## `--mm:none` copies a seq or string and what they hold.
  ##
  ## A seq of plain values (no storage of their own) is copied as one block:
  ## Nim's assignment walks it element by element through genericAssign,
  ## which was most of a copy's cost (benches/game, fannkuch).
  when T is seq:
    when supportsCopyMem(typeof(x[0])):
      result = newSeqUninit[typeof(x[0])](x.len)
      if x.len > 0:
        fastCopy(addr result[0], unsafeAddr x[0], x.len * sizeof(x[0]))
    else:
      result = x
  else:
    result = x

proc tuckBits*[T](x: T): T {.inline.} =
  ## `x`'s bits as a value of its own: a parameter the body owns, adopted
  ## (`var x = tuckBits(x)`). The caller's storage is now this one's.
  fastCopy(addr result, unsafeAddr x, sizeof(T))

proc tuckStore*[T](dst: var T, src: T) {.inline.} =
  ## `dst = src` by bits. `src` is built here or moved in; the assignment
  ## Nim would write copies it again, and loses the original.
  fastCopy(addr dst, unsafeAddr src, sizeof(T))

template tuckSum*(T: typedesc, tag, field, payload: untyped): untyped =
  ## A variant of a sum type, built. A small one is cleared first: a variant
  ## smaller than the largest leaves the rest of the value unset, and where the
  ## arms of a `match` each build another one, clang joined their stores into
  ## one with a computed address, which keeps the value in memory
  ## (benches/game, scheduler: twice the time). One that owns storage is
  ## cleared by Nim itself.
  when supportsCopyMem(T) and sizeof(T) <= 64:
    (var built = T(kind: tag); built.field = payload; built)
  else:
    T(kind: tag, field: payload)

proc tuckReplace*[T](dst: var T, src: T) {.inline.} =
  ## An overwrite that drops the old value (rule D). `src` is already built.
  mixin tuckDrop
  tuckDrop(dst)
  fastCopy(addr dst, unsafeAddr src, sizeof(T))

proc tuckReset*[T](x: var T) {.inline.} =
  ## Empty a place whose value moved away, so its drop frees nothing.
  fastZero(addr x, sizeof(T))

proc tuckMove*[T](x: var T): T {.inline.} =
  ## The value in `x` (its final read), and `x` emptied.
  fastCopy(addr result, addr x, sizeof(T))
  fastZero(addr x, sizeof(T))

proc tuckSwap*[T](a, b: var T) {.inline.} =
  ## Two places trade values, as bytes: nothing is copied or dropped.
  var t {.noinit.}: array[sizeof(T), byte]
  fastCopy(addr t, addr a, sizeof(T))
  fastCopy(addr a, addr b, sizeof(T))
  fastCopy(addr b, addr t, sizeof(T))

proc tuckGrow[T](xs: var seq[T]) {.noinline.} =
  ## Room for one more, where `tuckPush` found none: the block is not the seq's
  ## own, or is full. One that had to move is freed (Nim's own `add` leaves it
  ## behind).
  var h = headOf(xs)
  if h == nil or (h.reserved and flagBits) != 0:
    let n = if h == nil: 0 else: h.len
    let cap = max(4, n + n div 2 + 1)
    let nh = cast[ptr SeqHead](heapAlloc(csize_t(headSize + cap * sizeof(T))))
    if n > 0:
      fastCopy(cast[pointer](cast[int](nh) + headSize),
              cast[pointer](cast[int](h) + headSize), n * sizeof(T))
    nh.len = n
    nh.reserved = cap
    h = nh
  elif h.len >= h.reserved:
    let cap = max(4, h.reserved * 2)
    h = cast[ptr SeqHead](heapGrow(h, csize_t(headSize + cap * sizeof(T))))
    h.reserved = cap
  fastCopy(addr xs, addr h, sizeof(pointer))

proc tuckPush*[T](xs: var seq[T], v: T) {.inline.} =
  ## `xs` grown by `v`, in place; `v` is stored by its bits. The room check is
  ## inline, so a push that has room is a compare and a store. Growing is out of
  ## line (`tuckGrow`) and never sees `v`: with its address passed on, a record
  ## was written to the stack field by field and read back in wider pieces, and
  ## the read waited for the writes on every push.
  var h = headOf(xs)
  if h == nil or (h.reserved and flagBits) != 0 or h.len >= h.reserved:
    tuckGrow(xs)
    h = headOf(xs)
  fastCopy(cast[pointer](cast[int](h) + headSize + h.len * sizeof(T)),
          unsafeAddr v, sizeof(T))
  inc h.len

iterator tuckItems*[T](xs: seq[T]): lent T {.inline.} =
  ## `for x in xs`. Nim's own asks after every turn whether the seq changed its
  ## length, and checks the index; a Tuck loop walks a list nothing changes (the
  ## ownership rules hand it a copy of one its body grows or replaces).
  let h = headOf(xs)
  let n = xs.len
  var i = 0
  while i < n:
    yield cast[ptr T](cast[int](h) + headSize + i * sizeof(T))[]
    inc i

proc tuckReserve*[T](xs: var seq[T], extra: int) =
  ## Room for `extra` more elements, so the pushes of a counted loop that is
  ## about to make them find it (append_fill). Nothing to do for `extra <= 0`.
  if extra <= 0: return
  let h = headOf(xs)
  let n = if h == nil: 0 else: h.len
  let want = n + extra
  var nh: ptr SeqHead
  if h != nil and (h.reserved and flagBits) == 0:
    if h.reserved >= want: return
    nh = cast[ptr SeqHead](heapGrow(h, csize_t(headSize + want * sizeof(T))))
  else:
    nh = cast[ptr SeqHead](heapAlloc(csize_t(headSize + want * sizeof(T))))
    if n > 0:
      fastCopy(cast[pointer](cast[int](nh) + headSize),
              cast[pointer](cast[int](h) + headSize), n * sizeof(T))
    nh.len = n
  nh.reserved = want
  fastCopy(addr xs, addr nh, sizeof(pointer))

proc tuckStrAppend*(s: var string, t: string) =
  ## `s &= t`, in place, freeing the block a growth left behind.
  let m = t.len
  if m == 0: return
  let n = s.len
  var h = headOf(s)
  let th = headOf(t)
  let aliased = th == h
  if h == nil or (h.reserved and flagBits) != 0:
    let cap = max(16, (n + m) * 2)
    let nh = cast[ptr SeqHead](heapAlloc(csize_t(headSize + cap + 1)))
    if n > 0:
      fastCopy(cast[pointer](cast[int](nh) + headSize),
              cast[pointer](cast[int](h) + headSize), n)
    nh.reserved = cap
    h = nh
  elif n + m > h.reserved:
    let cap = max(16, (n + m) * 2)
    h = cast[ptr SeqHead](heapGrow(h, csize_t(headSize + cap + 1)))
    h.reserved = cap
  let src = if aliased: h else: th
  fastCopy(cast[pointer](cast[int](h) + headSize + n),
          cast[pointer](cast[int](src) + headSize), m)
  h.len = n + m
  cast[ptr char](cast[int](h) + headSize + n + m)[] = '\0'
  fastCopy(addr s, addr h, sizeof(pointer))


proc tuckStrTruncate*(s: var string, n: int) =
  ## `s` cut to its first `n` bytes, in place (Nim's `setLen` would copy it
  ## into a new block and leave this one behind).
  let h = headOf(s)
  if h == nil or n >= h.len: return
  h.len = n
  cast[ptr char](cast[int](h) + headSize + n)[] = '\0'
