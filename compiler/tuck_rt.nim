# compiler/tuck_rt.nim
## Shared Tuck compiler runtime implementation for static environments.
import std/bitops
import std/macros
import std/typetraits
import ./tuck_mem
export tuck_mem   # tuckDrop, tuckMove, tuckCopy, …: what emitted code calls
import ./tuck_sl
import ./tuck_holders
export tuck_holders
export tuck_sl    # frames and stages: `--concurrency:stackless` (#216)
import ./tuck_say
export tuck_say   # tuckSay, and tuckLog on Android
when defined(freestanding):
  proc tuckRegisterFlush*(a, b: pointer, c: pointer) = discard
  proc tuckFlushStaged*() = discard
  proc tuckFlushDueStaged*() = discard
  proc tuckAwaitRoom*(handle: pointer, actor: string) = discard
from std/parseutils import nil
import std/tables as stdtables
import std/math as stdmath

type
  TuckStatus* = enum
    ## How a fallible or optional result came out: a value, an error code, or
    ## absence.
    tsOk, tsErr, tsAbsent
  TuckResult*[T] = object
    ## The runtime shape of `!T`, `?T` and `!?T`: a status, the 32-bit error code
    ## when it failed, and the value when it succeeded.
    status*: TuckStatus
    err*: uint32   # app-wide error code; meaningful only when status == tsErr
    value*: T

# --- the text of a float --------------------------------------------------
# ONE rule on every backend (A67, ruled 2026-10-22), so the runtime writes the
# text itself rather than taking the host's: Python's `repr`. The shortest
# digits that read back as the same value; fixed notation for a decimal
# exponent from -4 to 15, keeping `.0` on a whole number (`1.0`, `100.0`);
# otherwise `1e+22`, `1.2e-05`; `nan`, `inf`, `-inf`, `-0.0`. The digits come
# from C's snprintf("%.*e") and strtod, which all three runtimes call, so
# they cannot differ; the layout below is written out identically in
# tuckrt/tuck_rt.odin and tuckrt_d/tuck_rt.d.
proc cSnprintf(buf: cstring, n: csize_t, frmt: cstring): cint
  {.importc: "snprintf", header: "<stdio.h>", varargs.}
proc cStrtod(s: cstring, rest: ptr cstring): cdouble
  {.importc: "strtod", header: "<stdlib.h>".}

proc tuckZeros(n: int): string =
  for _ in 1 .. n: result.add '0'

proc tuckFloatLayout(neg: bool, digitsIn: string, exp: int): string =
  ## Shortest digits `d1d2...` meaning d1.d2... x 10^exp, laid out.
  var digits = digitsIn
  while digits.len > 1 and digits[^1] == '0': digits.setLen(digits.len - 1)
  let n = digits.len
  var body = ""
  if exp >= -4 and exp < 16:
    if exp >= 0:
      if n <= exp + 1:
        body = digits & tuckZeros(exp + 1 - n) & ".0"
      else:
        body = digits[0 .. exp] & "." & digits[exp + 1 .. ^1]
    else:
      body = "0." & tuckZeros(-exp - 1) & digits
  else:
    body = digits[0 .. 0]
    if n > 1: body.add("." & digits[1 .. ^1])
    let e = abs(exp)
    body.add(if exp < 0: "e-" else: "e+")
    if e < 10: body.add('0')
    body.add($e)
  if neg: "-" & body else: body

proc tuckShortestE(x: float64, single: bool): string =
  ## `x` as C's "%.*e" at the fewest digits that read back as `x` (as an f32,
  ## when `single`): `1.2e-05`, `1e+00`.
  var buf: array[64, char]
  for p in 0 .. 17:
    discard cSnprintf(cast[cstring](addr buf[0]), 64, "%.*e", cint(p), x)
    let back = float64(cStrtod(cast[cstring](addr buf[0]), nil))
    if (single and float32(back) == float32(x)) or (not single and back == x):
      break
  $cast[cstring](addr buf[0])

proc tuckSplitE(text: string): tuple[digits: string, exp: int] =
  ## `-1.25e+03` -> ("125", 3): the mantissa's digits and the exponent.
  var i = 0
  if text[i] == '-': inc i
  while i < text.len and text[i] != 'e':
    if text[i] != '.': result.digits.add(text[i])
    inc i
  discard parseutils.parseInt(text, result.exp, i + 1)

proc tuckFloatText*(x: float64, single: bool): string =
  ## The text of a float (see above). `single`: the value is an f32, whose
  ## shortest digits are the ones that read back as the same f32.
  if x != x: return "nan"
  if x == Inf: return "inf"
  if x == NegInf: return "-inf"
  let neg = x < 0.0 or (x == 0.0 and 1.0 / x < 0.0)
  if x == 0.0: return (if neg: "-0.0" else: "0.0")
  let (digits, exp) = tuckSplitE(tuckShortestE(x, single))
  tuckFloatLayout(neg, digits, exp)

proc toStr*[T](value: T): string =
  ## Any value as its string form: a float by the one rule above, a value made
  ## of parts as Tuck writes it (`tuckValueText`), the rest through Nim's `$`.
  mixin tuckValueText
  when T is distinct: toStr(distinctBase(T)(value))
  elif T is float32: tuckFloatText(float64(value), true)
  elif T is float64: tuckFloatText(value, false)
  elif T is SomeInteger or T is string or T is cstring or T is bool or T is enum or T is char: $value
  else: tuckValueText(value)

# `{.inline.}` is a hint, and the C compiler declined it: `tuckAt` stayed a call
# at hundreds of thousands of sites in fannkuch, a third of its instructions.
# These are a compare, a branch and a load; every call to one is meant to be
# the access itself. (24.0M instructions against 42.3M for fannkuch 8.)
{.pragma: hot, codegenDecl: "static inline __attribute__((always_inline)) $# $#$#".}

proc tuckOutOfBounds(index, length: int, op: string) {.noreturn, codegenDecl: tuckStopDecl.} =
  ## The cold half of tuckSeqBounds: the message is built only on failure,
  ## out of line, so the check itself is small enough to inline.
  when defined(freestanding):
    discard index
    discard length
    discard op
    tuckFatal("index out of bounds")
  else:
    {.cast(noSideEffect).}:   # a pure fn may stop: it never returns from here
      tuckStop("tuck: " & op & ": index " & $index &
               " out of bounds for seq of length " & $length)

proc tuckSeqBounds(index, length: int, op: string) {.inline, hot.} =
  ## Stops the program unless `0 <= index < length`; `op` names the access.
  ##
  ## Bounds are a PRECONDITION: violating one is a program error,
  ## reported with the caller's file/line, not an error value the caller matches.
  ##
  ## INLINE, with the failure out of line: every `xs[i]` in a loop is a call
  ## to tuckAt/tuckSetAt, and with the message built here they were too big
  ## to inline even under LTO — 40% of fannkuch's time was the calls
  ## themselves (benches/game).
  when defined(freestanding):
    # Straight to the board from the inlined check, so the trap's LR is the
    # access site in the Tuck fn rather than a runtime helper.
    if index < 0 or index >= length: tuckFatal("index out of bounds")
  else:
    # One comparison: a negative index is a huge unsigned one.
    if cast[uint](index) >= cast[uint](length): tuckOutOfBounds(index, length, op)

{.push boundChecks: off.}
# The bounds are checked once, by tuckSeqBounds; Nim's own check on the index
# below would be a second, identical one.
proc tuckAt*[T](items: seq[T], index: int): lent T {.inline, hot.} =
  ## What `xs[i]` lowers to: a bounds-checked read.
  ##
  ## A BORROW (`lent`), not a copy. By value, reading an element that owns
  ## storage copied all of it — and a recursive edge (lowering_recursive reads
  ## `e.left` as `tuckAt(e.left, 0)`) owns the whole subtree, so a tree walk
  ## copied every subtree it passed through: 0.25 s against 0.011 s on a
  ## 2^15-leaf tree (benches/SCORES.md, "Trees"). A caller that keeps the
  ## element (`var x = xs[i]`) still gets its own copy.
  ##
  ## `xs[i]` bracket sugar lowers to tuckAt/tuckSetAt, NOT to std/seq's `at` —
  ## brackets are grammar, so they must work without `import seq`, and the
  ## reserved `tuck` prefix (same convention as tuckConcat above) is
  ## what keeps them from colliding with a user's own `fn at`. std/seq.tuck's
  ## `at`/`setAt` stay as the explicit spelling and delegate here.
  tuckSeqBounds(index, items.len, "at")
  items[index]
{.pop.}

proc at*[T](items: seq[T], index: int): T =
  ## std/seq's explicit `at`: the same bounds-checked read as `xs[i]`.
  tuckAt(items, index)

proc charAt*(s: string, index: int): string =
  ## The character at `index` as a one-character string. Out of range is a
  ## program error, like any index.
  tuckSeqBounds(index, s.len, "charAt")
  $s[index]

proc containsChar*(s: string, ch: string): bool =
  ## Does `s` contain the substring `ch`?
  if ch.len == 0: return true
  for i in 0 .. s.len - ch.len:
    if s[i] == ch[0] and equalMem(unsafeAddr s[i], unsafeAddr ch[0], ch.len): return true

proc splitLines*(s: string): seq[string] =
  ## The lines of `s`, without what ends them: `\n`, `\r\n` or `\r`. The last
  ## one needs no ending.
  var start, i = 0
  while i <= s.len:
    if (if i == s.len: start < s.len else: s[i] in {'\r', '\n'}):
      tuckPush(result, s[start ..< i])
      if i < s.len and s[i] == '\r' and i + 1 < s.len and s[i + 1] == '\n': inc i
      start = i + 1
    inc i

proc ord*(ch: string): int =
  ## The byte value of a string's first character. An empty string is an
  ## out-of-bounds read.
  tuckSeqBounds(0, ch.len, "ord")
  system.ord(ch[0])

{.push boundChecks: off.}
proc tuckSetAt*[T](items: var seq[T], index: int, value: T) {.inline.} =
  ## What `xs[i] = v` lowers to: a bounds-checked write, in place.
  tuckSeqBounds(index, items.len, "setAt")
  tuckReplace(items[index], value)   # the old element is dropped, `value` kept
{.pop.}

proc setAt*[T](items: var seq[T], index: int, value: T) =
  ## std/seq's explicit `setAt`: the same bounds-checked write as
  ## `xs[i] = v`.
  tuckSetAt(items, index, value)

proc takeOut*[T](items: var seq[TuckResult[T]], index: int): TuckResult[T] =
  ## std/seq's `takeOut`: the element at `index`, moved out; `none` is left.
  tuckSeqBounds(index, items.len, "takeOut")
  result = tuckMove(items[index])
  items[index].status = tsAbsent

proc swap*[T](items: var seq[T], a, b: int) =
  ## std/seq's `swap`: two elements trade places; nothing is copied.
  tuckSeqBounds(a, items.len, "swap")
  tuckSeqBounds(b, items.len, "swap")
  if a != b: tuckSwap(items[a], items[b])

{.push boundChecks: off.}
proc tuckAtU*[T](items: seq[T], index: int): lent T {.inline, hot.} =
  ## `xs[i]` with its loop's guard already holding (bounds_guard): no check.
  items[index]

proc tuckSetAtU*[T](items: var seq[T], index: int, value: T) {.inline.} =
  ## `xs[i] = v` under a guard; the elements own nothing, so a plain store.
  items[index] = value
{.pop.}

proc tuckArrayAt*[N: static int, T](items: array[N, T], index: int): lent T {.inline, hot.} =
  ## A bounds-checked read of a fixed `Array[N, T]`.
  ##
  ## `Array[N, T]` needs its OWN pair, separate from tuckAt/tuckSetAt above.
  ## core.array's `at`/`setAt` cannot be plain Tuck functions using `items[i]`:
  ## the bracket-index dispatch (typecheck.nim's indexCallee) routes to whatever
  ## `fn at` is in scope, which — inside `at`'s OWN body — is `at` itself. A
  ## Tuck-body `at` for Array[N, T] self-recurses infinitely rather than
  ## indexing. std/seq.tuck's `at`/`setAt` dodge this because THIS proc, not a
  ## Tuck fn, is what the bracket actually lowers to; core.array's `at`/`setAt`
  ## must be `extern` declarations bound to these, with no Tuck body to recurse
  ## in — same shape, one container over.
  tuckSeqBounds(index, N, "at")
  items[index]

proc tuckArraySetAt*[N: static int, T](items: var array[N, T], index: int,
                                       value: T) {.inline, hot.} =
  ## A bounds-checked write into a fixed `Array[N, T]`, in place; the length
  ## is the type's `N`.
  tuckSeqBounds(index, N, "setAt")
  tuckReplace(items[index], value)

# Value semantics: `items` is copied on return, same as any other Tuck
# record/seq — growing the result never mutates the caller's seq, unlike
# setAt's in-place write through a `var` receiver.
#
# No sibling `len` extern: a top-level `proc len*[T](items: seq[T]): int`
# in THIS module makes every seq operation inside tuck_rt.nim itself —
# `add`, `newSeq`, `setLen`, all of which expand unqualified `len(x)` deep
# in Nim's own seqs_v2.nim templates — an ambiguous call between
# `system.len` and this module's own `len`. Not the readFile-style
# caller-side collision (that one is dodgeable by qualifying the call
# site); this one fires from inside tuck_rt.nim's own module scope no
# matter how a caller spells it, so there is no workaround short of not
# declaring it. `Seq.len`'s existing accidental-UFCS behavior (TODO.md §3)
# is the only way to get a count today.
proc getLength*[T](x: T): int =
  ## Behind `len`. Named so nothing can be ambiguous with it: a runtime proc
  ## actually called `len` collides with `system.len` at every unqualified
  ## `.len` in this module. FULLY GENERIC on purpose — `len` has to answer for
  ## a Seq AND a str, which a `seq[T]`-only signature cannot.
  system.len(x)

proc count*[T](items: seq[T]): int =
  ## PROTOCOLS.md's verb for "how many". Named `count` rather than `len`
  ## precisely so it does not make every unqualified `len` in this module
  ## ambiguous — see std/seq.tuck.
  system.len(items)

proc byteCount*(s: string): int =
  ## A string's length in BYTES (UTF-8 code units), not characters.
  s.len

proc fromBytes*(bytes: seq[uint8]): string =
  ## A string whose bytes are exactly `bytes`, uninterpreted.
  result = newString(bytes.len)
  for i, b in bytes: result[i] = char(b)

proc byteAt*(s: string, index: int): uint8 =
  ## The byte at `index`; out of range is a program error.
  tuckSeqBounds(index, s.len, "byteAt")
  uint8(s[index])

proc joinStr*(parts: seq[string], sep: string): string =
  ## One pass, one allocation path — `acc = acc & part` in a loop is O(n^2).
  var size = sep.len * max(parts.len - 1, 0)
  for p in parts: size += p.len
  result = newStringOfCap(size)
  for i in 0 ..< parts.len:
    if i > 0: result.add sep
    result.add parts[i]

proc push*[T](items: seq[T], value: T): seq[T] =
  ## `items` with `value` appended, as a NEW seq: the caller's seq is
  ## unchanged (value semantics).
  result = items
  tuckPush(result, value)

# --- bit operations -------------------------------------------------------
#
# Tuck has no bitwise OPERATORS. `|` is already sum-variant syntax, and a
# word operator is refused outright (TK-PA11: `mod`/`div` "parses as a postfix
# call and silently drops the right operand"), so the spelling of `&`/`^`/`<<`
# is a language-surface question with no answer yet.
#
# These are the answer that needs no syntax: ordinary postfix calls, declared
# in std/bits.tuck exactly the way std/seq.tuck declares at/setAt. Everything
# that wants bits — core.num's whole bitset half, core.hash's FNV-1a fold —
# is written against these, and swapping in real operators later changes no
# caller that used them.
#
# u64 throughout: bit work is on the widest unsigned type, and Tuck's own
# `int` is signed, where a shift would be arithmetic rather than logical.
# The same bits read as the other type (std/bits). A call is a `cast` printed
# inline (lowering_conversions); these are what a fn reference reaches.
proc f64ToBits*(value: float64): uint64 = cast[uint64](value)
proc f64FromBits*(bits: uint64): float64 = cast[float64](bits)
proc f32ToBits*(value: float32): uint32 = cast[uint32](value)
proc f32FromBits*(bits: uint32): float32 = cast[float32](bits)

proc bitAnd*(a, b: uint64): uint64 {.inline.} =
  ## Bitwise AND.
  a and b
proc bitOr*(a, b: uint64): uint64 {.inline.} =
  ## Bitwise OR.
  a or b
proc bitXor*(a, b: uint64): uint64 {.inline.} =
  ## Bitwise exclusive OR.
  a xor b
proc bitNot*(a: uint64): uint64 {.inline.} =
  ## Bitwise complement of all 64 bits.
  not a

proc shiftLeft*(a: uint64, by: int): uint64 {.inline.} =
  ## A shift at or past the width is 0, not undefined. C leaves `x << 64`
  ## undefined and the three backends inherit that from their own codegen, so
  ## the guard is here rather than in each of them.
  if by >= 64 or by < 0: 0'u64 else: a shl by

proc shiftRight*(a: uint64, by: int): uint64 {.inline.} =
  ## Logical right shift; a shift at or past the width is 0, as for
  ## `shiftLeft`.
  if by >= 64 or by < 0: 0'u64 else: a shr by

proc popCount*(a: uint64): int {.inline.} =
  ## The number of set bits.
  countSetBits(a)

proc leadingZeros*(a: uint64): int {.inline.} =
  if a == 0: 64 else: countLeadingZeroBits(a)

proc trailingZeros*(a: uint64): int {.inline.} =
  if a == 0: 64 else: countTrailingZeroBits(a)

proc rotateLeft*(a: uint64, by: int): uint64 {.inline.} =
  ## Rotation by `by` modulo 64.
  let n = by and 63
  if n == 0: a else: (a shl n) or (a shr (64 - n))

proc rotateRight*(a: uint64, by: int): uint64 {.inline.} =
  let n = by and 63
  if n == 0: a else: (a shr n) or (a shl (64 - n))

proc byteSwap*(a: uint64): uint64 {.inline.} =
  var r = 0'u64
  for i in 0 ..< 8:
    r = (r shl 8) or ((a shr (i * 8)) and 0xFF'u64)
  r

proc tuckConcat*(a, b: string): string {.inline.} =
  ## What `str + str` lowers to: a new string, both inputs untouched.
  a & b

type
  OvOp* = enum ovAdd, ovSub, ovMul
  OvPolicy* = enum ovTrap, ovWrap, ovSat

proc tuckOverflowTrap*(ty, op: string) {.noreturn, codegenDecl: tuckStopDecl.} =
  ## Integer overflow under `[trapping]` — the default for every integer.
  ## Stops AT the site, naming the type and the operator, in every build:
  ## a wrong number that keeps travelling is worse than a stopped program
  ## (ROADMAP ruling 2026-08-25 §4), so this is real code, not an assert.
  ## A standalone/freestanding image has no `appendString` compiler magic, so
  ## the descriptive message is host-only; the trap itself still stops here.
  when not defined(freestanding):
    {.cast(noSideEffect).}:   # a pure fn may trap: it never returns from here
      tuckStop("Arithmetic overflow on " & ty & ": " & op)
  else:
    # No string building on metal (no appendString magic), so a fixed text;
    # the fault record's LR names the trapping site.
    discard ty
    discard op
    tuckFatal("arithmetic overflow on a [trapping] integer")

proc tuckLeaseRelease*(lease: uint32) {.inline.} =
  ## `lease.release` (the system layer's affine Lease): the transfer is done
  ## and the buffer is the CPU's again. A barrier, so what the hardware wrote
  ## is what the CPU reads next. The checker made sure nothing touched the
  ## buffer while it was lent.
  discard lease
  when defined(freestanding): tuckBarrierNow()

proc tuckBufferAddress*[T](b: var T): uint32 =
  ## `NAME.address` (owner ruling 2026-11-23): the buffer's address as a
  ## NUMBER for a peripheral register, never a pointer Tuck code can follow.
  ## It is also a barrier: every write to the buffer before it has reached
  ## memory, so a DMA stream started with this address reads what was
  ## written. On a hosted build the address is only for show (64-bit hosts
  ## truncate it).
  when defined(freestanding):
    tuckBarrierNow()
  cast[uint32](cast[uint](addr b))

proc tuckDivTrap*(ty, op: string) {.noreturn, codegenDecl: tuckStopDecl.} =
  ## Integer `/i` or `%` by zero: stops at the site with exit 1, as an
  ## overflow trap does, on every backend (audit Y2 — Nim raised a defect
  ## (1), Odin died on SIGILL (132), D on SIGFPE (136)).
  when not defined(freestanding):
    {.cast(noSideEffect).}:   # a pure fn may trap: it never returns from here
      tuckStop("Division by zero on " & ty & ": " & op)
  else:
    # As tuckOverflowTrap: a fixed text on metal, where the fault record's
    # LR names the dividing site.
    discard ty
    discard op
    tuckFatal("division by zero")

proc tuckDivI*[T: SomeInteger](a, b: T, tn: string): T {.inline.} =
  ## `a /i b`, truncating, with the one case each host faults on instead of
  ## answering — the minimum divided by -1 — stopped as an overflow. `tn` is
  ## the Tuck type's name, which a trap reports (the host's differs per backend).
  if b == 0: tuckDivTrap(tn, "/i")
  when T is SomeSignedInt:
    if b == -1 and a == low(T): tuckOverflowTrap(tn, "/i")
  a div b

proc tuckModI*[T: SomeInteger](a, b: T, tn: string): T {.inline.} =
  ## `a % b`. The minimum mod -1 is 0, which the host's divide faults on.
  if b == 0: tuckDivTrap(tn, "%")
  when T is SomeSignedInt:
    if b == -1: return 0
  a mod b

type ArithRes[T] = tuple[r: T, over, high: bool]
  ## A wrapped result, whether the exact one did not fit, and which end of the
  ## range the exact result lies past.

proc arithNarrow[T: SomeInteger](a, b: T, op: static OvOp): ArithRes[T] {.inline.} =
  ## Under 64 bits: widen to int64, which is exact for + - * of two such values.
  let w = when op == ovAdd: int64(a) + int64(b)
          elif op == ovSub: int64(a) - int64(b)
          else: int64(a) * int64(b)
  (cast[T](w), w < int64(low(T)) or w > int64(high(T)), w > 0)

proc arithWideUnsigned[T: SomeUnsignedInt](a, b: T,
                                           op: static OvOp): ArithRes[T] {.inline.} =
  ## 64-bit unsigned: unsigned arithmetic wraps in Nim, so test the result.
  when op == ovAdd:
    let r = a + b
    (r, r < a, true)
  elif op == ovSub:
    (a - b, a < b, false)
  else:
    let r = a * b
    (r, a != 0 and r div a != b, true)

proc cAddOverflow(a, b: int64, r: ptr int64): bool {.
  importc: "__builtin_add_overflow", nodecl, noSideEffect.}
proc cSubOverflow(a, b: int64, r: ptr int64): bool {.
  importc: "__builtin_sub_overflow", nodecl, noSideEffect.}
proc cMulOverflow(a, b: int64, r: ptr int64): bool {.
  importc: "__builtin_mul_overflow", nodecl, noSideEffect.}
  ## gcc's and clang's own: the operation and the processor's flag. Testing a
  ## product by dividing it back costs ten times the multiply.

proc wideSignedInVm[T: SomeSignedInt](a, b: T, op: static OvOp): (T, bool) =
  ## The wrapped result and whether it is not the exact one, for a constant:
  ## Nim's evaluator has no C builtins. Wraps through the unsigned type.
  let ua = cast[uint64](a)
  let ub = cast[uint64](b)
  when op == ovAdd:
    let r = cast[T](ua + ub)
    (r, ((a xor r) and (b xor r)) < 0)
  elif op == ovSub:
    let r = cast[T](ua - ub)
    (r, ((a xor b) and (a xor r)) < 0)
  else:
    let r = cast[T](ua * ub)
    (r, a != 0 and ((a == T(-1) and b == low(T)) or
                    (a != T(-1) and r div a != b)))

proc arithWideSigned[T: SomeSignedInt](a, b: T, op: static OvOp): ArithRes[T] {.inline.} =
  ## 64-bit signed. `high`: the end of the range the exact result lies past.
  let high = when op == ovAdd: b > 0
             elif op == ovSub: b < 0
             else: (a < 0) == (b < 0)
  when nimvm:
    let (w, lost) = wideSignedInVm(a, b, op)
    (w, lost, high)
  else:
    var r: int64
    let over = when op == ovAdd: cAddOverflow(int64(a), int64(b), addr r)
               elif op == ovSub: cSubOverflow(int64(a), int64(b), addr r)
               else: cMulOverflow(int64(a), int64(b), addr r)
    (T(r), over, high)

proc tuckArith*[T: SomeInteger](a, b: T, op: static OvOp,
                                pol: static OvPolicy, tn: string): T {.inline.} =
  ## `a + b`, `a - b`, `a * b` with the overflow policy
  ## the author's type chose: trap (the default), wrap, or saturate. `tn` is
  ## the Tuck type's name, which a trap reports.
  ## Value semantics, never stripped in release.
  let res =
    when sizeof(T) < 8: arithNarrow(a, b, op)
    elif T is SomeUnsignedInt: arithWideUnsigned(a, b, op)
    else: arithWideSigned(a, b, op)
  if unlikely(res.over):
    when pol == ovTrap:
      tuckOverflowTrap(tn, when op == ovAdd: "+" elif op == ovSub: "-" else: "*")
    elif pol == ovSat:
      return if res.high: high(T) else: low(T)
  res.r

func tuckHolds[T: SomeInteger, S](t: typedesc[T], v: S): bool {.inline.} =
  ## Has `T` this number, a float's fraction dropped?
  when S is SomeFloat:
    const lo = float64(low(T))
    const hi = float64(high(T))
    let f = float64(v)
    (f > lo - 1 or f == lo) and f < hi + 1
  elif S is SomeSignedInt:
    when T is SomeUnsignedInt: v >= 0 and uint64(v) <= uint64(high(T))
    else: int64(v) >= int64(low(T)) and int64(v) <= int64(high(T))
  elif S is SomeUnsignedInt: uint64(v) <= uint64(high(T))
  else: true

{.push checks: off.}
func tuckAs[T: SomeInteger, S](t: typedesc[T], v: S): T {.inline.} =
  when S is SomeInteger: cast[T](v) else: T(v)
{.pop.}

proc tuckFit*[T: SomeInteger, S](t: typedesc[T], v: S, tn: string): T {.inline.} =
  ## A number on its way into a type that may not hold it: one it does not
  ## hold stops the program (compiler/lowering_conversions).
  if unlikely(not tuckHolds(T, v)): tuckOverflowTrap(tn, "conversion")
  tuckAs(T, v)

proc tuckClamp*[T: SomeInteger, S](t: typedesc[T], v: S, tn: string): T {.inline.} =
  ## ...or takes the nearest number the type has, `[saturating]`.
  if tuckHolds(T, v): return tuckAs(T, v)
  when S is SomeFloat:
    if v != v: tuckOverflowTrap(tn, "conversion")     # no number is near NaN
  if v < S(0): low(T) else: high(T)

proc tuckLow*[T: SomeInteger, S](t: typedesc[T], v: S, tn: string): T {.inline.} =
  ## A type parameter's value: an integer's low bits, a float that must fit.
  when S is SomeFloat: tuckFit(T, v, tn) else: tuckAs(T, v)

proc errCode*(name: static string): uint32 =
  ## An error variant's stable 32-bit code, computed at compile time from its
  ## qualified name — the same hash every backend uses, so codes agree.
  # compile-time FNV-1a, top bit clear and never 0 (ast_query.errIdCode); stable across builds, no tables
  var h = 2166136261'u32
  for c in name:
    h = (h xor uint32(c)) * 16777619'u32
  max(h and 0x7FFF_FFFF'u32, 1'u32)

proc ok*[T](r: TuckResult[T]): bool {.inline.} =
  ## Did the result succeed (not failed, not absent)?
  r.status == tsOk

proc absent*[T](r: TuckResult[T]): bool {.inline.} =
  ## Is there no value, with no error either (a `T?` that is `none`)?
  r.status == tsAbsent

proc failed*[T](r: TuckResult[T]): bool {.inline.} =
  ## Did it end in an error?
  r.status == tsErr

proc tok*[T](v: T): TuckResult[T] {.inline.} =
  ## A successful result carrying `v`. The result takes `v` by its bits: it
  ## was built (or moved) for this, and an assignment would copy it and leak
  ## the original.
  result.status = tsOk
  copyMem(addr result.value, unsafeAddr v, sizeof(T))

proc tokVoid*(): TuckResult[tuple[]] {.inline.} =
  ## A successful `!void` result, which carries nothing.
  TuckResult[tuple[]](status: tsOk)

proc terr*[T](code: uint32): TuckResult[T] {.inline.} =
  ## A failed result carrying the error `code`.
  TuckResult[T](status: tsErr, err: code)

proc tuckFill*[N: static int, T](v: T): array[N, T] =
  ## `[v; N]` (R8): N copies of a scalar. A zero fill never reaches here — it
  ## is `default(array[N, T])`, the zeroed storage.
  for i in 0 ..< N: result[i] = v

proc tnone*[T](): TuckResult[T] {.inline.} =
  ## An absent result (`?T` with no value).
  TuckResult[T](status: tsAbsent)

proc parseFloat*(s: string): TuckResult[float] =
  ## Absent, not an error: "that text is not a number" is a question with a
  ## legitimate no, which is what `?T` is for.
  var value: float
  if s.len > 0 and parseutils.parseFloat(s, value) == s.len: tok(value)
  else: tnone[float]()

proc tfwd*[T](status: TuckStatus, err: uint32): TuckResult[T] {.inline.} =
  ## `?` propagation: forward failure OR absence unchanged (status-preserving)
  TuckResult[T](status: status, err: err)

when defined(freestanding):
  proc tuckStop*(msg: string) {.noreturn.} =
    ## `PANIC: msg` and the fault recorder. The hosted one is tuck_say's.
    tuckFatal(cstring(msg))

when defined(freestanding):
  # Nim's own message would go to a stderr that is not there.
  system.outOfMemHook = proc () {.nimcall, gcsafe, raises: [].} =
    tuckFatal(cstring"tuck heap exhausted")

proc tuckReportUnhandled*(code: uint32, site: string) =
  ## The default `errors` handler: reports a dropped error's code and call
  ## site on stderr and lets the program continue.
  tuckSay("TUCK UNHANDLED: error " & $code & " at " & site)

type TuckUnhandledProc* = proc (code: uint32, site: string) {.nimcall, gcsafe.}
var tuckUnhandledHook*: TuckUnhandledProc
  ## The application's `on unhandled`, registered at its module init. A
  ## partial library's shortcut sites reach it through `tuckRouteUnhandled`:
  ## the library cannot import the application (ruling 2026-11-22).

proc tuckRouteUnhandled*(code: uint32, site: string) {.gcsafe.} =
  ## A partial library's shortcut site: the application's handler, or the
  ## default report when none is registered.
  {.cast(gcsafe).}:
    if tuckUnhandledHook != nil: tuckUnhandledHook(code, site)
    else: tuckReportUnhandled(code, site)

proc tuckPending*(name: string, route, stop: static bool) =
  ## A stub (`pending:` or `...`) was reached (owner ruling 2026-12-23): name
  ## it, hand it to the application's `on unhandled` when the policy has one,
  ## and stop unless that policy is `continue`.
  tuckSay("TUCK PENDING: " & name & " invoked (not implemented)")
  when route: tuckRouteUnhandled(errCode("NotImplemented"), name)
  when stop: tuckStop("TUCK PENDING: stopped at " & name)

type TuckMemoTable*[K, V] = object
  ## The unbounded `fn memo` cache: every distinct argument list ever seen.
  t: stdtables.Table[K, V]

proc tuckMemoGet*[K, V](m: var TuckMemoTable[K, V], k: K, v: var V): bool =
  if m.t.hasKey(k):
    v = m.t[k]
    return true
  false

proc tuckMemoPut*[K, V](m: var TuckMemoTable[K, V], k: K, v: V) =
  m.t[k] = v

proc tuckMemoMix*[T](h: uint64, v: T): uint64 {.inline.} =
  ## One argument folded into a `fn memo` slot hash (FNV-1a style). Integers
  ## and bools only, which is all `fn memo` accepts.
  when T is bool: (h xor uint64(ord(v))) * 1099511628211'u64
  elif T is SomeUnsignedInt: (h xor uint64(v)) * 1099511628211'u64
  else: (h xor cast[uint64](int64(v))) * 1099511628211'u64

proc tuckDepthExceeded*(name: string, limit: int) {.noreturn, codegenDecl: tuckStopDecl.} =
  ## A `[depth: N]` fn was entered more than N levels deep. Same exit status
  ## as an invariant violation, and for the same reason it is real code, not
  ## an `assert`: it must survive a release build.
  tuckStop("Recursion depth exceeded in " & name & ": limit " & $limit)

proc tuckInvariantFailed*(cond, typeName: string) =
  ## An invariant violation (spec 4.7) — abort naming the condition.
  ##
  ## NOT Nim's `assert`: `-d:release` strips asserts outright by default, so
  ## a guard built on one silently evaporates in exactly the build where a
  ## violated invariant means corrupt data. ROADMAP's 2026-08-25 ruling 5
  ## says invariants stay on in release by default, opt-out only, so the
  ## check has to be real code the optimizer keeps — same fix as the D
  ## backend's `tuckInvariantFailed`, from the direction Nim needed it.
  tuckStop("Invariant violated on " & typeName & ": " & cond)

type
  BumpArena*[Size: static int] = object
    ## A fixed-size bump allocator (spec 7.3): allocation advances a cursor,
    ## and only `reset` frees. No backend emits a use of it yet.
    buffer*: array[Size, byte]
    cursor*: int

proc alloc*[Size: static int](arena: var BumpArena[Size], bytes: int): pointer =
  ## `bytes` from the arena, or an `OutOfMemoryDefect` when it is exhausted.
  if arena.cursor + bytes > Size:
    when defined(freestanding):
      tuckFatal("arena buffer exhausted")
    else:
      raise newException(OutOfMemoryDefect, "Arena buffer exhausted")
  result = addr arena.buffer[arena.cursor]
  arena.cursor += bytes

proc reset*[Size: static int](arena: var BumpArena[Size]) =
  ## Frees everything the arena handed out, at once.
  arena.cursor = 0

# spec 7.2: N slots of an arbitrary T plus an occupancy bitmask. Fixed size,
# no fragmentation, O(1) release. Exhaustion is ABSENCE (?T), not nil and not
# an error — the caller decides what running out means for its situation.
proc tuckPoolMisuse*(what: string) =
  ## A pool operation that cannot be honoured: a handle for a slot nobody
  ## holds, or one whose tenancy has ended. Aborts rather than returning,
  ## because the alternative is the silent corruption this replaced — a
  ## release that matched the wrong cell freed a slot still in use and leaked
  ## the one being returned, and said nothing.
  tuckStop("TUCK POOL: " & what)

type
  PoolHandle* = object
    ## What `acquire` hands back: WHICH cell, and WHICH TENANCY of it.
    ##
    ## The value used to be the cell's contents, which meant the cell's
    ## identity was gone by the time `release` needed it — it searched by
    ## equality, every slot held the same zero value, and so every release
    ## matched slot 0. Carrying the index is what makes release O(1) and
    ## correct; carrying the generation is what makes a stale handle a caught
    ## error instead of a write into someone else's slot.
    ##
    ## Opaque on the Tuck side: `<Pool>Handle` is emitted per pool as an alias
    ## of this, so the CHECKER separates two pools' handles even though the
    ## target type is shared (spec 7.4's "handles, not refs", reached through
    ## 7.2's machinery, which 7.4 says is the same machinery).
    slot*: int32
    gen*: uint32

  CellState* = enum
    ## Where one cell of a pool stands. A cell STARTS ABSENT (#42): acquiring
    ## it hands out a handle, not a value, and it reads absent until something
    ## writes it — so zeroed storage is never read as a value of the element
    ## type, which may break its invariant.
    csFree      ## nobody holds it
    csAbsent    ## held, and nothing written since it was acquired
    csPresent   ## held, and written — by `write`, or handed out by `addr`

  ObjectPool*[T; Count: static int] = object
    ## A fixed pool of `Count` cells of `T` (spec 7.2): storage, a tenancy
    ## counter per cell, and each cell's state. Exhaustion is absence, never nil.
    storage*: array[Count, T]
    gen*: array[Count, uint32]  ## tenancy counter per cell; 0 = never handed out
    state*: array[Count, CellState]
      ## one per cell; it was a single `u64` of held bits, which capped a pool
      ## at 64 cells the checker never enforced

proc tuckPoolAcquire*[T; Count: static int](pool: var ObjectPool[T, Count]): TuckResult[PoolHandle] =
  ## The first free cell, now held and absent, as a handle carrying its new
  ## tenancy; none when every cell is held.
  for i in 0 ..< Count:
    if pool.state[i] == csFree:
      pool.state[i] = csAbsent
      pool.gen[i] = pool.gen[i] + 1'u32
      return tok(PoolHandle(slot: int32(i), gen: pool.gen[i]))
  tnone[PoolHandle]()

proc heldCell[T; Count: static int](pool: ObjectPool[T, Count], h: PoolHandle,
                                   what: string): int =
  ## The cell a handle names, if its holder still holds it. The handle names
  ## the cell, so there is nothing to search for and nothing to guess; every
  ## way of being wrong is caught rather than absorbed.
  let i = int(h.slot)
  if i < 0 or i >= Count:
    tuckPoolMisuse(what & " of a handle that names no slot (" & $i & ")")
  elif pool.state[i] == csFree:
    tuckPoolMisuse(what & " of slot " & $i & ", which nobody holds")
  elif pool.gen[i] != h.gen:
    tuckPoolMisuse(what & " of a stale handle for slot " & $i & ": tenancy " &
                   $h.gen & ", slot is on " & $pool.gen[i])
  i

proc tuckPoolRelease*[T; Count: static int](pool: var ObjectPool[T, Count], h: PoolHandle) =
  ## Frees the cell `h` holds. A stale or foreign handle aborts the program.
  pool.state[pool.heldCell(h, "release")] = csFree

proc tuckPoolRead*[T; Count: static int](pool: var ObjectPool[T, Count], h: PoolHandle): TuckResult[T] =
  ## The value in `h`'s cell, or none if nothing has been written since it was
  ## acquired.
  let i = pool.heldCell(h, "read")
  if pool.state[i] == csPresent: tok(pool.storage[i]) else: tnone[T]()

proc tuckPoolWrite*[T; Count: static int](pool: var ObjectPool[T, Count], h: PoolHandle, v: T) =
  ## Stores `v` in `h`'s cell, which then reads as present.
  let i = pool.heldCell(h, "write")
  pool.storage[i] = v
  pool.state[i] = csPresent

proc tuckPoolAddr*[T; Count: static int](pool: var ObjectPool[T, Count], h: PoolHandle): ptr UncheckedArray[uint8] =
  ## The cell's bytes, for an extern to fill (DMA). It is PRESENT from here
  ## on: it was handed out to be filled, and the checker allows `addr` only
  ## on a pool whose element carries no invariant (TK-TY31), so whatever the
  ## extern leaves there is a value of the type.
  let i = pool.heldCell(h, "addr")
  pool.state[i] = csPresent
  cast[ptr UncheckedArray[uint8]](addr pool.storage[i])

proc tuckPoolAddress*[T; Count: static int](pool: var ObjectPool[T, Count], h: PoolHandle): uint32 =
  ## `Pool.address {h}` (owner ruling 2026-11-24): the cell's address as a
  ## NUMBER for a DMA register, with `buffer.address`'s barrier. Present from
  ## here on, as after `addr`: the cell was handed out to be filled.
  let i = pool.heldCell(h, "address")
  pool.state[i] = csPresent
  tuckBufferAddress(pool.storage[i])

# ---------------------------------------------------------------------------
# The slab (thoughts/shared/plans/2026-09-29-slab-proposal.md): a table of
# cells of one type, addressed by REFERENCES — which cell, and which tenancy
# of it. Three storages under one set of operations, each storage giving only
# "the cell at i" and "one more cell":
#   SlabChunked  the default: two levels, never copied (below)
#   SlabFixed    `[count: N]`: a static array, for a target with no heap
#   SlabSeq      `[storage: contiguous]`: one Seq, grown by doubling
#
# A cell is {tenancy, link, value}: the stale check and the read touch one
# cache line. `link` is SlabLive while the cell holds a value; a free cell
# keeps the next free cell's index + 1 there instead, so the free list lives
# in the dead cells and freeing allocates nothing. Every slab starts ZERO —
# no free cell, nothing handed out — so a slab is a global with a constant
# initialiser (its name) on every backend, Odin's included.

type
  SlabRef* = object
    ## Eight bytes: a cell's index and the tenancy the reference was made in.
    ## Opaque on the Tuck side: `<Slab>Ref` is emitted per slab as an alias of
    ## this, so the CHECKER keeps two slabs' references apart.
    slot*: uint32
    gen*: uint32

  SlabCell*[T] = object
    gen: uint32
    link: int32
    value*: T

const SlabLive = -1'i32   ## `link` of a cell holding a value

proc tuckSlabMisuse*(name, what: string) =
  ## A reference that no longer names a live cell. Stops, exit 1, as a stale
  ## pool handle does, on every backend.
  tuckStop("TUCK SLAB [" & name & "]: " & what)

# --- the default storage: two levels, never copied -------------------------
#
# A fixed top of directory pages, each a fixed array of chunk pointers, each
# chunk a fixed array of cells (ruled 2026-09-29, Q8: no resize may make a
# program wait). Every allocation is one of two fixed sizes, made when first
# needed; nothing is copied, ever. A chunk is sized in BYTES — 64 KiB rounded
# down to a power-of-two cell count, at least one — so a large element does
# not make a chunk of megabytes. 64 pages x 1024 chunks x 64 KiB is 4 TiB of
# cells, so the top never has to grow. Measured: benches/SCORES.md, "Slab
# storage" — the second level costs nothing once the accessor skips the
# bounds checks its own shifts and masks make redundant.

const
  SlabPageShift = when defined(freestanding): 3 else: 10
  SlabPageN = 1 shl SlabPageShift
  SlabTopN = 64
  SlabChunkBytes = when defined(freestanding): 256 else: 65536
    ## On metal a page is 8 pointers and a chunk 256 bytes: a host's 64 KiB
    ## chunk is all the RAM a small part has, and the first `new` stopped
    ## with "frame heap exhausted" (2026-11-24). 64 x 8 chunks is still
    ## 512 chunks, far past any MCU's RAM.

when defined(freestanding):
  when defined(tuckKernel):   # no libc headers: the glue defines calloc
    proc tuckCalloc(n, size: csize_t): pointer {.importc: "calloc".}
  else:
    proc tuckCalloc(n, size: csize_t): pointer {.importc: "calloc", header: "<stdlib.h>".}

proc slabAlloc(name: string, bytes: int, what = "TUCK SLAB"): pointer =
  ## Zeroed storage for a slab page or chunk. On metal it comes from the
  ## heap (picolibc over `board.ld`'s __heap_start..__heap_end), not the
  ## 2 KB frame heap the scheduler keeps for task frames; running out stops
  ## naming the slab, or the resource kind.
  when defined(freestanding):
    result = tuckCalloc(1, csize_t(bytes))
    if result == nil: tuckStop(what & " [" & name & "]: out of heap")
  else:
    result = allocShared0(bytes)

proc slabChunkShift(cellBytes: int): int {.compileTime.} =
  ## log2 of the cells per chunk: the most that fit in SlabChunkBytes, >= 1.
  while (2 shl result) * cellBytes <= SlabChunkBytes: inc result

type
  SlabChunk[T] = UncheckedArray[SlabCell[T]]
  SlabPage[T] = array[SlabPageN, ptr SlabChunk[T]]
  SlabChunked*[T] = object
    name*: string
    top: array[SlabTopN, ptr SlabPage[T]]
    len: uint32        ## cells handed out since the last reset
    freeHead: int32    ## the first free cell + 1; 0 = none
    live*: int         ## cells holding a value now

  SlabFixed*[T; N: static int] = object
    name*: string
    cells: array[N, SlabCell[T]]
    len: uint32
    freeHead: int32
    live*: int

  SlabSeq*[T] = object
    name*: string
    cells: seq[SlabCell[T]]
    len: uint32
    freeHead: int32
    live*: int

  AnySlab[T] = SlabChunked[T] | SlabSeq[T]

{.push boundChecks: off.}
proc cellAt[T](s: SlabChunked[T], i: uint32): ptr SlabCell[T] {.inline.} =
  ## The cell at `i` (< len): every part in range by construction.
  const cs = slabChunkShift(sizeof(SlabCell[T]))
  addr s.top[i shr (cs + SlabPageShift)][(i shr cs) and (SlabPageN - 1)][
    i and ((1'u32 shl cs) - 1)]

proc cellAt[T; N: static int](s: SlabFixed[T, N], i: uint32): ptr SlabCell[T] {.inline.} =
  unsafeAddr s.cells[i]

proc cellAt[T](s: SlabSeq[T], i: uint32): ptr SlabCell[T] {.inline.} =
  unsafeAddr s.cells[i]
{.pop.}

proc growCell[T](s: var SlabChunked[T]): uint32 =
  ## One more cell: opens a page and a chunk when this is the first cell of
  ## one. A chunk left by a `reset` is reused as it stands.
  const cs = slabChunkShift(sizeof(SlabCell[T]))
  let i = s.len
  if (i and ((1'u32 shl cs) - 1)) == 0:
    let pi = int(i shr (cs + SlabPageShift))
    if pi >= SlabTopN: tuckSlabMisuse(s.name, "full (" & $i & " cells)")
    if s.top[pi] == nil:
      s.top[pi] = cast[ptr SlabPage[T]](slabAlloc(s.name, sizeof(SlabPage[T])))
    let ci = int((i shr cs) and (SlabPageN - 1))
    if s.top[pi][ci] == nil:
      s.top[pi][ci] = cast[ptr SlabChunk[T]](
        slabAlloc(s.name, (1 shl cs) * sizeof(SlabCell[T])))
  inc s.len
  i

proc growCell[T](s: var SlabSeq[T]): uint32 =
  if int(s.len) == s.cells.len: tuckPush(s.cells, default(SlabCell[T]))
  result = s.len
  inc s.len

proc growCell[T; N: static int](s: var SlabFixed[T, N]): uint32 =
  result = s.len
  inc s.len

proc slabTake[S](s: var S): uint32 {.inline.} =
  ## A cell to fill: a freed one first, else one more.
  if s.freeHead != 0:
    result = uint32(s.freeHead - 1)
    s.freeHead = s.cellAt(result).link
  else:
    result = s.growCell()

proc slabFill[S, T](s: var S, i: uint32, v: sink T): SlabRef {.inline.} =
  let c = s.cellAt(i)
  c.gen = c.gen + 1'u32
  c.link = SlabLive
  tuckStore(c.value, v)          # `v` was built or moved for this cell
  inc s.live
  SlabRef(slot: i, gen: c.gen)

proc tuckSlabNew*[T](s: var AnySlab[T], v: sink T): SlabRef =
  ## A cell holding `v`. A growable slab never runs out.
  s.slabFill(s.slabTake(), v)

proc tuckSlabNew*[T; N: static int](s: var SlabFixed[T, N], v: sink T): TuckResult[SlabRef] =
  ## A cell holding `v`, or absent when every cell holds one (`[count: N]`).
  if s.freeHead == 0 and int(s.len) >= N: return tnone[SlabRef]()
  tok(s.slabFill(s.slabTake(), v))

proc tuckSlabCell*[S](s: S, r: SlabRef): auto {.inline.} =
  ## The cell `r` names, if it still holds the value `r` was made for.
  if r.slot >= s.len: tuckSlabMisuse(s.name, "stale reference to cell " & $r.slot)
  result = s.cellAt(r.slot)
  if result.link != SlabLive or result.gen != r.gen:
    tuckSlabMisuse(s.name, "stale reference to cell " & $r.slot)

proc tuckSlabLive*[S](s: S, r: SlabRef): bool =
  ## Does `r` still name a live cell? The question to ask before using one.
  if r.slot >= s.len: return false
  let c = s.cellAt(r.slot)
  c.link == SlabLive and c.gen == r.gen

proc tuckSlabFree*[S](s: var S, r: SlabRef) =
  ## The cell is free; every reference to it is stale from here on.
  let c = s.tuckSlabCell(r)
  tuckDrop(c.value)       # what it holds goes now, not at reuse
  c.link = s.freeHead
  s.freeHead = int32(r.slot) + 1
  dec s.live

proc slabDropLive[S](s: var S) =
  ## What the live cells hold goes with a reset. Only for a cell that owns
  ## storage: a slab of plain values keeps its O(1) reset.
  for i in 0'u32 ..< s.len:
    let c = s.cellAt(i)
    if c.link == SlabLive: tuckDrop(c.value)

proc tuckSlabReset*[S](s: var S) =
  ## Every cell free and every reference stale: the storage stays and is
  ## reused in order, each cell's tenancy moving on as it is. O(1) for a slab
  ## of plain values; a cell that owns storage drops it.
  when not supportsCopyMem(typeof(s.cellAt(0'u32).value)): slabDropLive(s)
  s.len = 0
  s.freeHead = 0
  s.live = 0

proc tuckSlabCount*[S](s: S): int = s.live

type ArenaBudget* = object
  ## An arena's `[size: N]` (slab proposal §9): the bytes its slabs may
  ## hold between resets, charged per `new` by a size the COMPILER computed
  ## from the Tuck type — the same on every backend, so a budget runs out at
  ## the same `new` everywhere. `size` 0 is an arena without a budget.
  size*: int
  used*: int

proc tuckArenaNew*[T](s: var SlabChunked[T], b: var ArenaBudget, cost: int,
                      v: sink T): TuckResult[SlabRef] =
  ## A cell of an arena's slab holding `v`, or absent when the arena's budget
  ## cannot cover it. `reset` gives the whole budget back.
  if b.used + cost > b.size: return tnone[SlabRef]()
  b.used += cost
  tok(s.tuckSlabNew(v))

proc tuckSlabReport*[S](s: S) =
  ## At exit: say how many cells were never freed (slab proposal Q3). A slab
  ## declared `[leaks: ok]` is not reported.
  if s.live > 0:
    tuckSay("TUCK SLAB [" & s.name & "]: " & $s.live & " cell(s) never freed")

# ---------------------------------------------------------------------------
# spec 7.4: the resource registry.
#
# Scope-based RAII is the wrong model for an OS handle: a hot loop that opens
# and closes a file per iteration thrashes on syscalls. The true model is the
# one the OS already uses — a global table of handles, the process fd table —
# so Tuck makes that table explicit and per kind.
#
# This is 7.2's pool machinery with three additions, each of which 7.4 asks
# for by name: an `isFinished` flag (marking and closing are SPLIT, so
# durability never depends on sweep timing), a registration order (close-all
# runs LIFO — a file flushes before the directory holding it closes), and an
# acquire site per entry (the OPEN RESOURCES report has to say WHERE).

#
# The table holds the objects themselves, a row each. A handle is a plain value,
# the row's number and which tenancy of the row it was handed out for, so one
# kept past its object's life is caught, not followed.
#
# ONE TABLE FOR THE WHOLE PROGRAM (ruled 2026-12-30): main, actors and library
# code acquire into it and finish from it, each on its own thread. What changes
# the table (a row taken or given back, the open list, the counts) is done under
# its lock, and only that: a closing fn runs with the lock let go, since it may
# wait, and may itself acquire and finish. Reading an object through a handle
# takes no lock. The handle has one owner, so no other thread uses that row; and
# a row never moves, so the read needs nothing from the rest of the table.

const ResourceChunks = 28
  ## Chunks a growing table may have: 8 shl 27 rows in the last, far past any
  ## process's descriptors.

type
  RtResourcePolicy* = enum
    ## When the closing fn runs. The handle dies at `finish` whichever is in
    ## force, so buggy code behaves the same way in every mode.
    rtStrict   ## at `finish`. Deterministic; the embedded/debug default
    rtLazy     ## at the inline watermark sweep
    rtExit     ## at the program's end

  RtOnFull* = enum
    ## What a CAPPED table does when it fills.
    rtoAbsent  ## report absence; the caller decides (the default)
    rtoError   ## stop, naming the kind and its cap

  RowState = enum
    rowFree
    rowOpen
    rowFinished          ## `finish`ed, not closed yet

  ResourceCloser* = proc(h: SlabRef) {.nimcall.}
    ## Closes the object in row `h`.

  ResourceRow*[T] = object
    state: RowState
    gen: uint32          ## moves on at `finish` and at each new tenancy
    prev, next: int32    ## the rows acquired before and after it, plus one;
                         ## a free row's `next` is the next free one
    close: ResourceCloser
    site: string         ## where it was acquired: the report's whole value
    holders: ptr UncheckedArray[uint32]
    nHolders, capHolders: int32
    pending: int32       ## handles passed on and not yet received
    value*: T            ## the object

  ResourceTable*[T; N: static int] = object
    ## The registry for one resource kind (spec §7.4), and its objects.
    kind*: string        ## the declared kind name, for messages
    cap*: int            ## 0 = it grows; >0 = the bound, and `N`
    policy*: RtResourcePolicy
    onFull*: RtOnFull    ## only consulted when `cap` > 0
    sweepBatch*: int     ## 0 = close every finished one; >0 = that many
    fixed: array[N, ResourceRow[T]]
    chunks: array[ResourceChunks, ptr UncheckedArray[ResourceRow[T]]]
                         ## a table that grows: chunk k holds 8 shl k rows. A row
                         ## never moves, and nothing here is ever reallocated
    lock: int32          ## ATOMIC: 1 while a thread changes the table
    len: int             ## ATOMIC: rows used so far
    free: int32          ## the first free one, plus one
    last: int32          ## the newest open one, plus one; closed first at the end
    count, finishedCount: int

proc chunkOf(i: int): (int, int) {.inline.} =
  ## Which chunk row `i` of a growing table is in, and where in it.
  let k = fastLog2(i shr 3 + 1)
  (k, i - 8 * ((1 shl k) - 1))

{.push boundChecks: off.}
proc rowAt[T; N: static int](t: ResourceTable[T, N], i: int): ptr ResourceRow[T] {.inline.} =
  when N > 0: unsafeAddr t.fixed[i]
  else:
    let (k, at) = chunkOf(i)
    addr t.chunks[k][at]
{.pop.}

proc lockTable[T; N: static int](t: var ResourceTable[T, N]) {.inline.} =
  when not defined(freestanding):      # a board has one thread
    while atomicExchangeN(addr t.lock, 1'i32, ATOMIC_ACQUIRE) != 0: cpuRelax()

proc unlockTable[T; N: static int](t: var ResourceTable[T, N]) {.inline.} =
  when not defined(freestanding): atomicStoreN(addr t.lock, 0'i32, ATOMIC_RELEASE)

proc takeRow[T; N: static int](t: var ResourceTable[T, N]): int =
  ## A row to fill: a freed one first, else one more. The table is locked.
  if t.free != 0:
    result = int(t.free) - 1
    t.free = t.rowAt(result).next
  else:
    result = t.len
    when N == 0:
      let (k, at) = chunkOf(result)
      if at == 0:
        t.chunks[k] = cast[ptr UncheckedArray[ResourceRow[T]]](
          slabAlloc(t.kind, (8 shl k) * sizeof(ResourceRow[T]), "TUCK RESOURCE"))
    atomicStoreN(addr t.len, result + 1, ATOMIC_RELEASE)

proc resourceOpen*[T; N: static int](t: ResourceTable[T, N], h: SlabRef): bool =
  ## Is the object `h` was handed out for still there to be used?
  int(h.slot) < atomicLoadN(unsafeAddr t.len, ATOMIC_ACQUIRE) and
    t.rowAt(int(h.slot)).state != rowFree and t.rowAt(int(h.slot)).gen == h.gen

proc resourceRow*[T; N: static int](t: ResourceTable[T, N], h: SlabRef): ptr ResourceRow[T] {.inline.} =
  ## The row `h` names, if its object has not been finished.
  if not t.resourceOpen(h):
    tuckStop("TUCK RESOURCE [" & t.kind & "]: this handle is already finished (slot " &
             $h.slot & ")")
  t.rowAt(int(h.slot))

proc letGo[T; N: static int](t: var ResourceTable[T, N], i: int) =
  ## Close one object, then give up its row. Called with the table locked, and
  ## returns with it locked; the closing fn runs with the lock let go. The row
  ## is out of the open list first, so nobody else closes it meanwhile.
  let r = t.rowAt(i)
  if r.prev != 0: t.rowAt(r.prev - 1).next = r.next
  if r.next != 0: t.rowAt(r.next - 1).prev = r.prev
  else: t.last = r.prev
  if r.state == rowFinished: t.finishedCount.dec
  r.state = rowOpen                    # for the closing fn, whose handle this is
  t.unlockTable()
  r.close(SlabRef(slot: uint32(i), gen: r.gen))
  tuckDrop(r.value)
  t.lockTable()
  r.state = rowFree
  r.next = t.free
  t.free = int32(i) + 1
  t.count.dec

proc sweep[T; N: static int](t: var ResourceTable[T, N]) =
  ## Close finished objects, up to `sweepBatch` of them (0 = all).
  var left = if t.sweepBatch > 0: t.sweepBatch else: t.len
  for i in 0 ..< t.len:
    if left == 0: break
    if t.rowAt(i).state == rowFinished:
      t.letGo(i)
      left.dec

proc hasRoom[T; N: static int](t: var ResourceTable[T, N]): bool =
  ## The cap is the leak alarm as much as the budget: a table that FILLS is a
  ## bug surfacing early. Shed load or stop is the kind's own `on_full`.
  ## A full table that sweeps lazily closes what is finished first.
  if t.cap > 0 and t.count >= t.cap and t.policy == rtLazy: t.sweep()
  result = t.cap == 0 or t.count < t.cap
  if not result and t.onFull == rtoError:
    tuckStop("TUCK RESOURCE [" & t.kind & "]: table is full (cap " & $t.cap &
             ") and the kind declares `on_full: error`")

proc leaveErased[T; N: static int](t: pointer, slot, gen, who: uint32) {.nimcall.}

proc connect[T; N: static int](t: var ResourceTable[T, N], h: SlabRef, who: uint32): bool =
  ## `who` holds row `h` from here on, once. Locked.
  let r = t.rowAt(int(h.slot))
  for i in 0 ..< int(r.nHolders):
    if r.holders[i] == who: return false
  r.holders = holdersGrown(r.holders, int(r.nHolders), r.capHolders)
  r.holders[r.nHolders] = who
  inc r.nHolders
  holderAdd(who, leaveErased[T, N], addr t, h.slot, h.gen)
  true

proc disconnect[T; N: static int](t: var ResourceTable[T, N], h: SlabRef, who: uint32): bool =
  ## `who` no longer holds row `h`; false if it did not. Locked.
  let r = t.rowAt(int(h.slot))
  for i in 0 ..< int(r.nHolders):
    if r.holders[i] == who:
      r.holders[i] = r.holders[r.nHolders - 1]
      dec r.nHolders
      return true
  false

proc acquireResource*[T; N: static int](t: var ResourceTable[T, N], v: sink T, site: string,
                                        close: ResourceCloser): TuckResult[SlabRef] =
  ## `v`, held until it is finished; absent when the table is full.
  t.lockTable()
  if not t.hasRoom:
    t.unlockTable()
    return tnone[SlabRef]()
  let i = t.takeRow()
  let r = t.rowAt(i)
  r.state = rowOpen
  r.gen.inc
  r.prev = t.last
  r.next = 0
  r.close = close
  r.site = site
  r.nHolders = 0
  r.pending = 0
  tuckStore(r.value, v)          # `v` was built or moved for this row
  if t.last != 0: t.rowAt(t.last - 1).next = int32(i) + 1
  t.last = int32(i) + 1
  t.count.inc
  let h = SlabRef(slot: uint32(i), gen: r.gen)
  result = tok(h)
  discard t.connect(h, tuckHolderCur)   # whoever acquires it holds it
  t.unlockTable()

proc closeRow[T; N: static int](t: var ResourceTable[T, N], h: SlabRef) =
  ## The last connection is gone: every copy of `h` is dead from here on,
  ## whatever the policy says about when the object is closed. Locked.
  let i = int(h.slot)
  t.rowAt(i).gen.inc
  t.rowAt(i).state = rowFinished
  t.finishedCount.inc
  case t.policy
  of rtStrict: t.letGo(i)
  of rtLazy:
    # Swept inline, once ~75% of the cap is finished: no thread, no actor.
    if t.cap > 0 and t.finishedCount * 4 >= t.cap * 3: t.sweep()
  of rtExit: discard

proc leaveAs[T; N: static int](t: var ResourceTable[T, N], h: SlabRef, who: uint32,
                               listed: bool) =
  ## `who`'s connection to `h` ends; the last one out closes it. One that is
  ## not connected (finished already, or never used it) changes nothing.
  t.lockTable()
  defer: t.unlockTable()
  if not t.resourceOpen(h) or not t.disconnect(h, who): return
  if listed: holderDrop(who, addr t, h.slot, h.gen)
  let r = t.rowAt(int(h.slot))
  if r.nHolders == 0 and r.pending == 0: t.closeRow(h)

proc leaveErased[T; N: static int](t: pointer, slot, gen, who: uint32) {.nimcall.} =
  cast[ptr ResourceTable[T, N]](t)[].leaveAs(SlabRef(slot: slot, gen: gen), who, false)

proc finishResource*[T; N: static int](t: var ResourceTable[T, N], h: SlabRef) =
  ## `finish h, kind`: the running holder's connection ends. A handle whose
  ## object was closed already is left alone.
  t.leaveAs(h, tuckHolderCur, true)

proc resourcePass*[T; N: static int](t: var ResourceTable[T, N], h: SlabRef, last: bool) =
  ## `h` is given to a task or an actor. Until it takes it, the row stays open;
  ## given at the giver's last use of it, the giver's connection goes with it.
  t.lockTable()
  defer: t.unlockTable()
  if not t.resourceOpen(h): return
  t.rowAt(int(h.slot)).pending.inc
  if last and t.disconnect(h, tuckHolderCur): holderDrop(tuckHolderCur, addr t, h.slot, h.gen)

proc resourceClaim*[T; N: static int](t: var ResourceTable[T, N], h: SlabRef) =
  ## A task or an actor receives `h`: the running holder is connected to it.
  t.lockTable()
  defer: t.unlockTable()
  if not t.resourceOpen(h): return
  let r = t.rowAt(int(h.slot))
  if r.pending > 0: r.pending.dec
  discard t.connect(h, tuckHolderCur)

proc resourcePass*[T; N: static int](t: var ResourceTable[T, N], h: TuckResult[SlabRef], last: bool) =
  ## A `?H` is passed on only when it holds a handle.
  if h.ok: t.resourcePass(h.value, last)

proc resourceClaim*[T; N: static int](t: var ResourceTable[T, N], h: TuckResult[SlabRef]) =
  if h.ok: t.resourceClaim(h.value)

proc reportOpenResources[T; N: static int](t: ResourceTable[T, N]) =
  ## 7.4's OPEN RESOURCES: what is unfinished and WHERE it was acquired, oldest
  ## first. Debug builds only, and silent when there is nothing to say.
  when not defined(release) and not defined(danger):
    let n = t.count - t.finishedCount
    if n == 0: return
    tuckSay("OPEN RESOURCES [" & t.kind & "] (" & $n & "):")
    var i = t.last
    while t.rowAt(i - 1).prev != 0: i = t.rowAt(i - 1).prev
    while i != 0:
      if t.rowAt(i - 1).state == rowOpen:
        tuckSay("  slot " & $(i - 1) & " acquired at " & t.rowAt(i - 1).site)
      i = t.rowAt(i - 1).next

proc shutdownResources*[T; N: static int](t: var ResourceTable[T, N]) =
  ## The program's end: say what is still open, then close everything, last
  ## acquired first (a TLS session before the socket under it).
  t.lockTable()
  t.reportOpenResources()
  while t.last != 0: t.letGo(t.last - 1)
  t.unlockTable()

import std/atomics
when not defined(freestanding):
  import ./tuck_clock
when not defined(freestanding):
  import ./tuck_async   # batch staging registers its flush hook there; the
                      # stdlib externs below import it again for their own
                      # reason, which Nim is happy to ignore

const CacheLine* = 64
  ## x86-64 and arm64 alike. Only used to keep two hot fields apart, so an
  ## over-estimate costs padding and an under-estimate costs false sharing.

const MailboxNeedsLock* = not defined(tuckActorsSingle)
  ## `--actors:single` puts every actor on main's thread as a coroutine, so
  ## a send and a drain cannot interleave mid-operation and there is nothing
  ## for a lock to protect. It is compiled away rather than left uncontended:
  ## an uncontended atomic is still an atomic, and "no atomics on the send
  ## path" is the whole reason to choose the mode.

const
  TuckActorsBatch* = defined(tuckActorsBatch)
    ## `--actors:batch`. A send writes into a batch owned by the SENDING
    ## thread; the whole batch crosses to the actor at once, as a pointer.
    ##
    ## The message is written ONCE — into the staging batch — and read once,
    ## in place, by the handler. Nothing is copied into the mailbox and
    ## nothing is unpacked out of it: the mailbox carries batch POINTERS, so
    ## the crossing is the same O(1) handover the message queue already used,
    ## one level up. Per message that leaves an array write and a counter
    ## bump; the lock, and the wake behind it, are paid once per batch.
    ##
    ## ORDER is per actor, which is the only order Tuck promises. One
    ## sender's messages to one actor keep their sequence (a batch is
    ## ordered, and that sender's batches cross in order). Between actors
    ## there is no order to lose.
  TuckBatchCount* {.intdefine.} = 64
    ## `--batch-count`: hand over once this many messages are staged.
  TuckBatchTimeoutMs* {.intdefine.} = 0
    ## `--batch-timeout`: ...or this long after the batch was opened. 0
    ## disables the deadline, leaving only the count and the flush points.
  TuckBatchCheckEvery* = 200
    ## How often the deadline is actually consulted, in sends. The clock read
    ## is a vDSO call rather than a syscall (~20ns), so once every 200 sends
    ## is fractions of a nanosecond amortised — and the deadline does not
    ## need to be precise, it needs to exist. A sender that stops sending
    ## entirely is covered by the flush points, not by this.
  TuckMinBatches* = 4
    ## Floor on an actor's pool, so a small `[queue: N]` still lets a couple
    ## of senders hold a batch each while the actor drains another.

# std/math — elementary float functions, direct passthroughs to Nim's own.
proc sqrt*(value: float64): float64 =
  ## Square root.
  stdmath.sqrt(value)
proc pow*(base, exp: float64): float64 =
  ## `base` raised to `exp`.
  stdmath.pow(base, exp)
proc sin*(value: float64): float64 =
  ## Sine of an angle in radians.
  stdmath.sin(value)
proc cos*(value: float64): float64 =
  ## Cosine of an angle in radians.
  stdmath.cos(value)
proc ln*(value: float64): float64 =
  ## Natural logarithm; the caller has already ruled out zero and negatives.
  stdmath.ln(value)

# std/hash — FNV-1a, 64-bit. Same algorithm as errCode above (32-bit,
# compile-time only); this is the runtime, arbitrary-length variant.
proc hash*(data: string): uint64 =
  ## 64-bit FNV-1a of the string's bytes.
  result = 14695981039346656037'u64
  for c in data:
    result = (result xor uint64(ord(c))) * 1099511628211'u64

proc tuckMix(x: uint64): uint64 =
  ## splitmix64's finalizer: spreads an integer's bits so the low ones, which a
  ## table indexes by, depend on all of them. The same on every backend.
  var z = x + 0x9e3779b97f4a7c15'u64
  z = (z xor (z shr 30)) * 0xbf58476d1ce4e5b9'u64
  z = (z xor (z shr 27)) * 0x94d049bb133111eb'u64
  z xor (z shr 31)

when defined(freestanding):
  const tuckKeySeed = [0x736f6d6570736575'u64, 0x646f72616e646f6d'u64]
    ## A board has no entropy to ask for.
else:
  import std/sysrand
  proc tuckNewSeed(): array[2, uint64] =
    var bytes: array[16, byte]
    if not urandom(bytes): quit("the system gave no random bytes")
    cast[array[2, uint64]](bytes)
  let tuckKeySeed = tuckNewSeed()
    ## Of this run alone, so nobody outside can choose keys that collide (#395).

proc tuckSip(data: string): uint64 =
  ## SipHash-1-3 of `data` under the run's seed.
  var v = [tuckKeySeed[0] xor 0x736f6d6570736575'u64, tuckKeySeed[1] xor 0x646f72616e646f6d'u64,
           tuckKeySeed[0] xor 0x6c7967656e657261'u64, tuckKeySeed[1] xor 0x7465646279746573'u64]
  template round() =
    v[0] += v[1]; v[2] += v[3]
    v[1] = rotateLeftBits(v[1], 13) xor v[0]
    v[3] = rotateLeftBits(v[3], 16) xor v[2]
    v[0] = rotateLeftBits(v[0], 32)
    v[2] += v[1]; v[0] += v[3]
    v[1] = rotateLeftBits(v[1], 17) xor v[2]
    v[3] = rotateLeftBits(v[3], 21) xor v[0]
    v[2] = rotateLeftBits(v[2], 32)
  template mix(word: uint64) =
    let m = word
    v[3] = v[3] xor m
    round()
    v[0] = v[0] xor m
  var word = 0'u64
  for i, c in data:
    word = word or uint64(ord(c)) shl ((i and 7) * 8)
    if (i and 7) == 7:
      mix(word)
      word = 0
  mix(word or uint64(data.len) shl 56)
  v[2] = v[2] xor 0xff
  round(); round(); round()
  v[0] xor v[1] xor v[2] xor v[3]

proc hashKey*[T](key: T): uint64 =
  ## The hash of any key a table can hold, under the run's seed: a string by
  ## its bytes, an integer, bool or enum by value, anything else by its text.
  when T is string: tuckSip(key)
  elif T is SomeUnsignedInt: tuckMix(uint64(key) xor tuckKeySeed[0])
  elif T is SomeSignedInt: tuckMix(cast[uint64](int64(key)) xor tuckKeySeed[0])
  elif T is bool or T is enum: tuckMix(uint64(ord(key)) xor tuckKeySeed[0])
  else:
    var text = toStr(key)
    result = tuckSip(text)
    tuckDrop(text)

# --- the text of a value made of parts ---------------------------------------
# The way Tuck writes it (#365): a list is `[1, 2]`, a record
# `{x: 1, name: "a"} P`, a variant `{r: 2} Shape.Circle`, an option its value or
# `none`. What Tuck has no literal for is marked: `<err 7>`, `<ref 0.1>` (its
# cell and that cell's tenancy), `<fn>`. The twins are tuck_values.odin,
# tuckrt_d/tuck_text.d and c_text.nim; tests/contract/ holds the four to one answer.

macro tuckIsCase(T: typedesc): bool =
  ## Whether `T` is a case object: a payload sum or an interface's value.
  let body = getTypeImpl(getTypeInst(T)[1])
  newLit(body.kind == nnkObjectTy and body[2].kind == nnkRecList and
         body[2].len > 0 and body[2][0].kind == nnkRecCase)

func tuckTypeName(name: string): string {.compileTime.} =
  ## A type's own name: `tuckˑtypeˑP` is `P`.
  result = name
  for i in 0 ..< name.len:
    if name[i] == '[': return result[0 ..< result.len - (name.len - i)]
    if i > 0 and name[i - 1] == '\xCB' and name[i] == '\x91': result = name[i + 1 .. ^1]

func tuckNames(words, word: static string): bool {.compileTime.} =
  for i in 0 .. words.len - word.len:
    if words[i ..< i + word.len] == word: return true

proc tuckPutQuoted(o: var string, s: string) =
  ## Built aside in room enough for every character escaped, so that no `add`
  ## grows it: under `--mm:none` nothing frees the block it would leave.
  var q = newStringOfCap(2 * s.len + 2)
  q.add '"'
  for c in s:
    case c
    of '\\': q.add "\\\\"
    of '"': q.add "\\\""
    of '\n': q.add "\\n"
    of '\t': q.add "\\t"
    of '\r': q.add "\\r"
    of '\0': q.add "\\0"
    else: q.add c
  q.add '"'
  tuckStrAppend(o, q)
  tuckDrop(q)

proc tuckPutPlain[T](o: var string, v: T) =
  var t = toStr(v)
  tuckStrAppend(o, t)
  tuckDrop(t)

proc tuckPutValue*[T](o: var string, v: T)

proc tuckPutFields[T](o: var string, v: T) =
  ## `{a: 1, b: 2}`. A field `tuckEdges` names is the one child a recursive type
  ## holds there, kept in a list of one.
  mixin tuckEdges
  tuckStrAppend(o, "{")
  var first = true
  for name, x in fieldPairs(v):
    if not first: tuckStrAppend(o, ", ")
    first = false
    tuckStrAppend(o, name)
    tuckStrAppend(o, ": ")
    when compiles(tuckEdges(T)):
      when tuckNames(tuckEdges(T), " " & name & " "): tuckPutValue(o, x[0])
      else: tuckPutValue(o, x)
    else: tuckPutValue(o, x)
  tuckStrAppend(o, "}")

proc tuckPutItems[T](o: var string, items: T) =
  tuckStrAppend(o, "[")
  var first = true
  for x in items:
    if not first: tuckStrAppend(o, ", ")
    first = false
    tuckPutValue(o, x)
  tuckStrAppend(o, "]")

proc tuckPutCarrier[T](o: var string, v: TuckResult[T]) =
  case v.status
  of tsAbsent: tuckStrAppend(o, "none")
  of tsErr:
    tuckStrAppend(o, "<err ")
    tuckPutPlain(o, v.err)
    tuckStrAppend(o, ">")
  of tsOk:
    when T is tuple[]: tuckStrAppend(o, "ok")
    else: tuckPutValue(o, v.value)

proc tuckPutRef[T](o: var string, v: T) =
  tuckStrAppend(o, "<ref ")
  tuckPutPlain(o, v.slot)
  tuckStrAppend(o, ".")
  tuckPutPlain(o, v.gen)
  tuckStrAppend(o, ">")

proc tuckPutLive[T](o: var string, v: T) =
  ## A case object is its tag, then the live variant's own object: a sum prints
  ## both, an interface's value is the object it holds.
  const isSum = compiles(v.kind)
  for name, x in fieldPairs(v):
    when typeof(x) isnot enum:
      when isSum:
        tuckPutFields(o, x)
        tuckStrAppend(o, " ")
      else: tuckPutValue(o, x)
  when isSum:
    tuckStrAppend(o, static(tuckTypeName($T) & "."))
    tuckPutPlain(o, v.kind)

proc tuckPutValue*[T](o: var string, v: T) =
  ## `v` as it is written inside another value: a text in quotes, a tag with its
  ## type's name.
  when T is distinct: tuckPutValue(o, distinctBase(T)(v))
  elif T is string: tuckPutQuoted(o, v)
  elif T is enum:
    tuckStrAppend(o, static(tuckTypeName($T) & "."))
    tuckPutPlain(o, v)
  elif T is (SomeNumber | bool | char): tuckPutPlain(o, v)
  elif T is (seq | array): tuckPutItems(o, v)
  elif T is TuckResult: tuckPutCarrier(o, v)
  elif T is (SlabRef | PoolHandle): tuckPutRef(o, v)
  elif T is tuple: tuckPutFields(o, v)
  elif T is (proc): tuckStrAppend(o, "<fn>")
  elif T isnot object: tuckStrAppend(o, "<raw>")
  elif tuckIsCase(T): tuckPutLive(o, v)
  else:
    tuckPutFields(o, v)
    tuckStrAppend(o, static(" " & tuckTypeName($T)))

proc tuckValueText*[T](v: T): string =
  tuckPutValue(result, v)

when not defined(freestanding):
  include "tuck_rt_stdlib_externs"
else:
  include "tuck_actors_metal"   # actors on metal: a ring per actor (roadmap 2.0)
  include "tuck_rt_freestanding_io"   # std/console through the platform's log

# The system layer's run-time shadow of each part's protocol state
# (docs/design/SYSTEM-DECLARATIONS.md): every `enter x: S` stores S's code,
# `x is S` reads it. A byte per part, zero at power-up (the protocol's
# `start` is code 0); a byte store is atomic on every target, so an
# interrupt may move a part while lower-priority code tests it.
const tuckPartSlots {.intdefine.} = 1    ## the program's parts with a protocol
var tuckPartStates*: array[tuckPartSlots, uint8]

proc tuckPartEnter*(slot, code: int) {.inline.} =
  tuckPartStates[slot] = uint8(code)

proc tuckPartIs*(slot, code: int): bool {.inline.} =
  int(tuckPartStates[slot]) == code

proc tuckHandover*() {.inline.} =
  ## `lend B to X` / `take B from X`: a buffer changes hands between the CPU
  ## and a part's hardware; a barrier, so each side sees the other's writes.
  when defined(freestanding): tuckBarrierNow()

# The system layer's shares (`share target: int = 0 between speed, current`):
# a slot each, read and written as its own plain type, only inside its
# `lock` (a critical section at the sharers' priority ceiling).
const tuckShareSlots {.intdefine.} = 1   ## the program's shares
var tuckShares*: array[tuckShareSlots, int64]
