## Generic fns, and the one thing they exposed: whether Tuck's `int` is the
## same width on every backend.
##
## Nothing in the corpus is a generic fn. So two of three backends could not
## emit one, and nothing noticed:
##
##   Odin declared the type param as an ARGUMENT — `proc($T: typeid, a: T,
##   b: T)` — which the call site never passed, giving "Parameter 'b' of type
##   'typeid' is missing in procedure call".
##
##   D refused outright: `dUnsupported "generic fn"`. An entire language
##   feature was absent from a backend, with nothing to report it.
##
## Both now use the form each backend's own RUNTIME already hand-writes for
## exactly these shapes: inference from the first parameter that mentions the
## param on Odin (`tuckAt :: proc(items: []$T, index: int) -> T`), a template
## on D (`T[] push(T)(T[] items, T value)`).
##
## THE WIDTH TEST BELONGS HERE because generics are what found it. Tuck's
## `int` is D's `long`, but a bare D integer literal is `int` — 32-bit.
## Everywhere else there is a declared type to convert to, so it never showed;
## a generic call is the first place D INFERS from a literal, and `twice(5)`
## instantiated `T = int` and then would not assign to the `long[]` the
## declared return type says it is. A Tuck int literal now carries `L`.
##
## Same semantics on every backend is the rule this protects: a program whose
## arithmetic silently changes width depending on which backend built it is
## not one program.

import ../harness

proc run*(t: var T) =
  ## Registers the generic-fn assertions, and the check that `int` has the same
  ## width on every backend.
  # --- generic fns ---------------------------------------------------------
  t.src """
fn smaller[T]({a: T, b: T}) -> T:
  if a < b:
    return a
  return b

fn firstOr[T]({xs: Seq[T], fallback: T}) -> T:
  if xs.len == 0:
    return fallback
  return xs[0]

fn twice[T]({x: T}) -> Seq[T]:
  return [x, x]

fn main() -> int:
  let s = {a: 3, b: 5} smaller
  let f = {xs: [7, 8], fallback: 0} firstOr
  let d = {x: 5} twice
  return s + f + d.len - 12
"""
  t.okCheck "generic fns check"
  t.emitsOdin "Odin infers the type param from a parameter",
              r"proc \(a: \$T, b: T\)"
  t.emitsD "D emits a template", r"T tuckˑfnˑsmaller\(T\)\(T a, T b\)"
  t.hostBuilds "...and every backend builds them"
  t.runs "...including a Seq[T] param and a Seq[T] return", 0

  # --- `int` is 64 bits, on every backend ----------------------------------
  # 2^40 does not fit in 32. If a backend's `int` were narrower, this would
  # not merely be slower or larger — it would compute something else.
  t.src """
fn main() -> int:
  let big = 1099511627776
  let back = big /i 1099511627776
  return back - 1
"""
  t.okCheck "a 2^40 literal checks"
  t.hostBuilds "...and every backend accepts it"
  t.runs "...and round-trips, so int is 64-bit everywhere", 0

  t.emitsD "a D int literal carries L, or D would infer 32 bits",
           r"1099511627776L"

  # Every narrower width still narrows. The `L` suffix must not break the
  # sized types, which is the risk a blanket literal change carries.
  t.src """
type Sizes:
  a: u8
  b: u16
  c: u32
  d: i8
  e: i16
  f: i32
  g: int

fn total({s: Sizes}) -> int:
  return 0

fn main() -> int:
  let s = {a: 200, b: 8080, c: 70000, d: 100, e: 300, f: 90000, g: 5} Sizes
  return {s: s} total
"""
  t.okCheck "every integer width checks"
  t.hostBuilds "...and a widened literal still narrows to each of them"
  t.runs "...and runs", 0

  # --- the width survives a `?T` wrapper -----------------------------------
  # `return 0` in an `-> i64?` fn is wrapped by codegen (`tok(0)`), so the
  # width the literal has to carry is the PAYLOAD's. synthLit read the
  # expected-type channel but only recognised a bare numeric name; `?i64` is
  # a tkApp, so the hint was dropped and the literal stayed `int` — Nim
  # refused `TuckResult[int]` for `TuckResult[int64]` and Odin refused
  # `TuckResult($T=int)` for `TuckResult($T=i64)`. Found writing core.num.
  t.src """
fn zeroOr({n: i64}) -> i64?:
  if n < 0:
    return 0
  if n > 100:
    return
  return n

fn main() -> int:
  let r = {n: 5} zeroOr
  if not r.ok:
    return 1
  return r.value ~int - 5
"""
  t.okCheck "a literal in a ?T return checks"
  t.hostBuilds "...and every backend accepts its width"

  # --- a NARROWING conversion ----------------------------------------------
  # `wide ~u8` is explicit by construction — the author wrote the type
  # name — but D's `ubyte(x)` is a type constructor that only performs the
  # conversions it would do implicitly, so a ulong argument was "cannot
  # implicitly convert expression of type ulong to ubyte". It emits a `cast`.
  t.src """
import bits

fn lowByte({x: u64}) -> u8:
  let low = {a: x, b: 255} bitAnd
  return low ~u8

fn main() -> int:
  let v = {value: 258} u64
  let b = {x: v} lowByte
  return b ^int - 2
"""
  t.okCheck "a narrowing conversion checks"
  t.emitsD "D casts rather than constructing", r"cast\(ubyte\)"
  t.hostBuilds "...and every backend narrows it"
  t.runs "...to the low byte", 0

  # std/bits' foundational pieces, one program, known answers: each failing
  # check sets its own bit of the exit code (0 = all right).
  t.src """
import bits

fn bad({ok: bool, bit: int}) -> int:
  if ok:
    return 0
  return bit

fn main() -> int:
  var code = 0
  let x = 240 ~u64
  let pc = {a: x} popCount
  code = code + {ok: pc == 4, bit: 1} bad
  let lz = {a: 1 ~u64} leadingZeros
  code = code + {ok: lz == 63, bit: 2} bad
  let tz = {a: 8 ~u64} trailingZeros
  code = code + {ok: tz == 3, bit: 4} bad
  let z = {a: 0 ~u64} trailingZeros
  code = code + {ok: z == 64, bit: 8} bad
  let rl = {a: 1 ~u64, by: 65} rotateLeft
  code = code + {ok: rl == (2 ~u64), bit: 16} bad
  let rr = {a: 1 ~u64, by: 1} rotateRight
  let top = {a: 1 ~u64, by: 63} shiftLeft
  code = code + {ok: rr == top, bit: 32} bad
  let bs = {a: 1 ~u64} byteSwap
  let hi = {a: 1 ~u64, by: 56} shiftLeft
  code = code + {ok: bs == hi, bit: 64} bad
  let sh = {a: -8, by: 1} shiftRightInt
  code = code + {ok: sh == -4, bit: 128} bad
  let lg = {a: 12, by: 2} shiftRightLogicalInt
  code = code + {ok: lg == 3, bit: 256} bad
  let tb = {a: 5 ~u64, i: 2} testBit
  code = code + {ok: tb, bit: 512} bad
  let sb = {a: 5 ~u64, i: 1} setBit
  code = code + {ok: sb == (7 ~u64), bit: 1024} bad
  let cb = {a: 7 ~u64, i: 0} clearBit
  code = code + {ok: cb == (6 ~u64), bit: 2048} bad
  let lm = {n: 4} lowMask
  code = code + {ok: lm == (15 ~u64), bit: 4096} bad
  let xi = {a: 12, b: 10} xorInt
  code = code + {ok: xi == 6, bit: 8192} bad
  return code
"""
  t.okCheck "std/bits' counting, rotating and int forms check"
  t.hostRuns "...and compute the known answers on every backend", 0

  # --- an arm body does not inherit the SUBJECT's width --------------------
  # The expected-type channel is set to the match subject so a bare variant
  # in an arm body resolves (it was called `expectedVariantType`). Offering
  # it for anything else is a hint the body never asked for: an error match
  # has a u16 subject, and `42 sys::exit` came out `exit(42'u16)`, which
  # Nim's `exit(int)` refuses. Only a SUM subject is offered now.
  t.src """
type E:
  | Empty
  | TooLong

fn parse({raw: str}) -> !str [io, error: E]:
  if raw == "":
    err Empty
  return raw

fn pick({n: int}) -> int [io]:
  let r = {raw: ""} parse
  if r.ok:
    return 0
  match r.err:
    Empty: return 42
    TooLong: return 7

fn main() -> int [io]:
  return {n: 1} pick - 42
"""
  t.okCheck "a match over r.err checks"
  t.hostBuilds "...and its arm bodies keep their own widths"

  # --- a generic extern reached through an IMPORT --------------------------
  # `push` used bare resolves to the runtime; `import seq` routes it through
  # the emitted library module instead, and only THAT path goes through the
  # extern forwarder. Odin's forwarder marked the type param with its own
  # copy of the rule, testing for a bare named `T` — which `Seq[T]`
  # (`[dynamic]T`) is not, so the sigil landed on the second parameter and
  # the first named an undeclared `T`. Found writing core.num.
  t.src """
import seq

fn noInts() -> Seq[int]:
  return []

fn main() -> int:
  var xs = noInts
  xs = {items: xs, value: 7} push
  return xs.len - 1
"""
  t.okCheck "an imported generic extern checks"
  # The forwarder lands in the emitted mod_seq PACKAGE, not this module's
  # own .odin, so hostBuilds is what sees it — an unbound `T` there is a
  # compile error in a file no `emits` assertion can reach.
  t.hostBuilds "...and every backend builds the forwarder"
  t.runs "...and the pushed element is there", 0

  # --- a generic TYPE, and constructing one inside a generic fn ------------
  # The gate on the whole `alloc` tier: `Table[K, V]`, `Deque[T]`, `List[T]`
  # are all this shape. Two things were missing.
  #
  # D had no generic types at all (`dUnsupported "generic type"`). Its
  # parameterisation IS templates, the same answer the generic-FN fix
  # reached: `struct Pair(K, V)`, instantiated `Pair!(string, long)` at the
  # use site — which the construction has to spell, since D cannot infer a
  # template's arguments from a named-argument literal.
  #
  # And every `T` in a generic body collapsed to ONE nameless abstraction, so
  # a fn could not construct its own return type: the checker saw two
  # indistinguishable sentinels and said "cannot infer generic parameter
  # 'K'". A type param now carries which one it is.
  t.src """
type Pair[K, V]:
  key: K
  value: V

fn mk[K, V]({k: K, v: V}) -> Pair[K, V]:
  return {key: k, value: v} Pair

fn main() -> int:
  let p = {k: "a", v: 5} mk
  let q = {key: "b", value: 7} Pair
  return p.value + q.value - 12
"""
  t.okCheck "a generic type checks, built from a generic fn's own params"
  t.emitsD "D declares it as a template struct",
           r"struct tuckˑtypeˑPair\(K, V\)"
  t.emitsD "...and the use site names the instantiation",
           r"tuckˑtypeˑPair!\(string, long\)"
  t.hostBuilds "...and every backend builds it"
  t.runs "...and the fields hold what was put in them", 0

  # --- a STATED type on a local -------------------------------------------
  # `let x: T = v` / `var x: T = v`. Inference is still the normal case; this
  # exists for the values that carry no type of their own. Before it, the only
  # way to name an empty collection's element type was a fn whose RETURN type
  # said it, and `alloc.map` needed five such fns to say "empty".
  t.src """
import seq

fn main() -> int:
  var acc: Seq[int] = []
  for i in 0 .. 2:
    acc = {items: acc, value: i} push
  let n: int = 3
  var total: u64 = 0
  total = total + 1
  return acc.len - n + total ~int - 1
"""
  t.okCheck "a stated type on a local checks"
  t.emits "Nim states it too rather than re-inferring", r"var tuckˑvˑacc: seq\[int\]"
  t.hostBuilds "...and every backend accepts the declaration"
  t.runs "...and the empty seq fills up", 0

  t.src """
fn main() -> int:
  let n: int = "nope"
  return 0
"""
  t.badCheck "a value that does not match the stated type is rejected",
             "expects int but got str"

  # A generic construction under a stated type binds the type params from the
  # ANNOTATION — so there is no need for a nullary `newTable[K, V]()`, which
  # nothing could ever infer K and V for.
  t.src """
import seq

type Box[K, V]:
  keys: Seq[K]
  vals: Seq[V]

fn main() -> int:
  var b: Box[str, int] = {keys: [], vals: []} Box
  let ks = {items: b.keys, value: "a"} push
  b = {keys: ks, vals: b.vals} Box
  return b.keys.len - b.vals.len - 1
"""
  t.okCheck "a generic construction takes its params from the stated type"
  t.hostBuilds "...on every backend"
  t.runs "...and the two fields are independent", 0

  # A Tuck module may be named after a HOST type. `import seq` bound the
  # module symbol to `seq` in the emitted Nim, shadowing Nim's own `seq`, and
  # the next `seq[tuck_type_Entry[K, V]]` in that file was "cannot instantiate the
  # 'seq' module". Imports are aliased now.
  t.src """
import seq

fn main() -> int:
  var xs: Seq[int] = []
  xs = {items: xs, value: 4} push
  return xs.len - 1
"""
  t.okCheck "a module named after a host type checks"
  t.hostBuilds "...and does not shadow it in the emitted code"
  t.runs "...and Seq still works beside it", 0

  # --- a user fn whose name folds into a runtime intrinsic ----------------
  # Nim identifiers ignore underscores and case after the first character, so
  # `fn at`, when it was mangled `tuck_at`, WAS `tuckAt`, the intrinsic every
  # `xs[i]` lowers to. The module rebound indexing to itself, then reported
  # the user's own call as ambiguous. alloc.vec found it: its API
  # deliberately keeps std/seq's `at`/`setAt` spellings. A fn is `tuck_fn_at`
  # now (#78), which folds to nothing the compiler introduces.
  t.src """
fn at({items: Seq[int], index: int}) -> int?:
  if index < 0 or index >= items.len:
    return
  return items[index]

fn main() -> int:
  let xs: Seq[int] = [10, 20, 30]
  let r = {items: xs, index: 1} at
  if not r.ok:
    return 1
  return r.value - xs[1]
"""
  t.okCheck "a fn named after a runtime intrinsic checks"
  t.emits "it is mangled out of the intrinsic's way", r"tuckˑfnˑat\b"
  t.hostBuilds "...and every backend builds it"
  t.runs "...with indexing still reaching the intrinsic", 0

  # A local could fold too, while locals were plain `tuck_`: `tuck_at` IS
  # `tuckAt` to Nim, and rebound every `xs[i]` in its scope; a special
  # `tuck_val_` spelling dodged a listed few. A local is `tuckˑvˑat` now, and
  # no runtime name can contain the `ˑ`, so there is no list to keep.
  t.src """
fn main() -> int:
  let xs: Seq[int] = [10, 20, 30]
  let at = 2
  return xs[at] - 30
"""
  t.emits "a local named after a runtime intrinsic is mangled aside", r"tuckˑvˑat\b"
  t.hostRuns "...and indexing beside it still reaches the intrinsic", 0

  # --- an already-wrapped return is a pass-through ------------------------
  # `return {..} at` inside a fn that itself returns `?T` wraps a value that
  # is already a carrier — TuckResult[TuckResult[T]], which typechecks clean
  # and fails in the host compile. Nim learned this when `!void` pass-through
  # bit it; Odin and D never got the twin.
  t.src """
fn lookUp({items: Seq[int], index: int}) -> int?:
  if index < 0 or index >= items.len:
    return
  return items[index]

fn firstOf({items: Seq[int]}) -> int?:
  return {items: items, index: 0} lookUp

fn main() -> int:
  let r = {items: [7, 8]} firstOf
  if not r.ok:
    return 1
  return r.value - 7
"""
  t.okCheck "returning an already-wrapped value checks"
  t.omits "Nim does not wrap it twice", r"tok\(tuckˑfnˑlookUp"
  t.hostBuilds "...and no backend does"
  t.runs "...and the payload survives one level", 0

  # --- an append assigned back to itself is an IN-PLACE append ------------
  # `push` returns a NEW seq because value semantics forbid writing through a
  # parameter, so a build loop copied the whole sequence every iteration:
  # 50k/100k appends took 1.29s/5.24s in release, a ratio of 4.06 on a
  # doubled input — textbook O(n^2).
  #
  # `xs = push(xs, v)` is provably a MOVE: the old value dies the instant the
  # new one lands, so nothing can observe the copy. Every host already has an
  # amortised append, so the emitters just recognise the shape. 100k appends
  # now measure 0.00s on all three.
  t.src """
import seq

fn main() -> int:
  var a: Seq[int] = [1, 2]
  # `b` is a COPY — appending to `a` must not reach it.
  let b = a
  a = {items: a, value: 3} push
  if a.len != 3:
    return 1
  if b.len != 2:
    return 2
  # A NON-self append still copies: `c` must not be `a`.
  let c = {items: a, value: 9} push
  if c.len != 4:
    return 3
  if a.len != 3:
    return 4
  return 0
"""
  t.okCheck "a self-append checks"
  t.emits "Nim appends in place", r"tuckPush\(tuckˑvˑa, 3\)"
  t.emitsOdin "Odin appends in place", r"rt\.tuckPush\(&tuckˑvˑa, 3\)"
  t.emitsD "D appends in place", r"rt\.tuckPush\(tuckˑvˑa, 3L\)"
  t.hostBuilds "...on every backend"
  t.runs "...and a copy taken beforehand is untouched", 0

  # --- the same fact one type over: `s = s + v` on a str ------------------
  # A concatenation builds a whole new string, so a build loop was O(n^2)
  # here too — 100k/200k/400k iterations took 117/461/1859 ms on Nim, a clean
  # 4x per doubling. The old `s` is dead the instant the new one lands, so
  # the host's amortised append is equivalent: 461 ms -> 5 ms at 200k, and
  # the curve goes flat.
  #
  # TWO SHAPES MUST NOT BE REWRITTEN, and both are in the program below
  # because both silently compute something else rather than failing:
  #   `b = "ab" + b`  is a PREPEND — appending reverses it
  #   `c = c + c`     would grow a string while reading it
  #
  # Odin is deliberately absent from the emit assertions. Its `string` is an
  # immutable byte slice with no spare capacity, so there is nothing to
  # append into; giving it one is a representation change, not a rewrite.
  t.src """
import str

fn main() -> int:
  var a = "ab"
  a = a + "cd"
  var b = "cd"
  b = "ab" + b
  var c = "xy"
  c = c + c
  if {t: a} byteCount != 4:
    return 1
  if {t: b} byteCount != 4:
    return 2
  if {t: c} byteCount != 4:
    return 3
  let bFirst = {s: b, index: 0} charAt
  if {ch: bFirst} ord != 97:
    return 4
  let aFirst = {s: a, index: 0} charAt
  if {ch: aFirst} ord != 97:
    return 5
  return 0
"""
  t.okCheck "a self-concat checks"
  t.emits "Nim appends a str in place", r"tuckStrAppend\(tuckˑvˑa, "
  t.emitsD "D appends a str in place", r"rt\.tuckStrAppend\(tuckˑvˑa, "
  t.omits "a PREPEND is left alone on Nim", r"tuckˑvˑb\.add\("
  t.omitsD "...and on D", r"tuckˑvˑb ~="
  t.omits "a self-concat is left alone on Nim", r"tuckˑvˑc\.add\("
  t.omitsD "...and on D", r"tuckˑvˑc ~="
  t.hostBuilds "...every backend still builds it"
  t.hostRuns("...and none of the three reversed a prepend", 0)

  # A STATED type names a declaration like any other type reference, so it
  # has to rename with the rest — the mangle pass did not walk the new
  # declType field, and the annotation emitted the user's own `Bag` beside
  # the declaration's `tuck_type_Bag`.
  t.src """
type Bag:
  items: Seq[int]

fn main() -> int:
  var bag: Bag = {items: [1, 2]} Bag
  return bag.items.len - 2
"""
  t.okCheck "a stated USER type on a local checks"
  t.emits "the annotation is mangled with the declaration", r"tuckˑvˑbag: tuckˑtypeˑBag"
  t.hostBuilds "...on every backend"
  t.runs "...and the value is there", 0

  # --- the primitives the stdlib stands on --------------------------------
  # `count` is PROTOCOLS.md's verb for "how many", and naming it that is what
  # made it declarable at all: a runtime `len` made every unqualified `len`
  # inside tuck_rt.nim ambiguous with it, so `.len` had resolved by UFCS
  # accident and was declared nowhere.
  #
  # A `str` is BYTES — `charAt` returns a one-byte str — so a byte fold used
  # to spell `{ch: {s: t, index: i} charAt} ord`, two calls and a temporary to
  # read one byte. `byteAt`/`byteCount` name the operation, and say which of
  # bytes-or-runes "how long" means.
  #
  # `parseFloat` is the one text conversion that cannot be written in Tuck:
  # correctly rounded decimal-to-binary is an algorithm, not a fold, and a
  # hand-rolled one would differ between backends. `parseInt` is deliberately
  # NOT a primitive — it is an honest fold over digits.
  t.src """
import seq
import str

fn main() -> int:
  let xs: Seq[int] = [1, 2, 3]
  if {items: xs} count != 3:
    return 1
  let t = "AB"
  if {t: t} byteCount != 2:
    return 2
  let a65 = {value: 65} u8
  if {t: t, index: 0} byteAt != a65:
    return 3
  let a66 = {value: 66} u8
  if {t: t, index: 1} byteAt != a66:
    return 4
  let f = {t: "2.5"} parseFloat
  if not f.ok:
    return 5
  if f.value != 2.5:
    return 6
  # Not-a-number is ABSENCE, not an error: the question has a legitimate no.
  let bad = {t: "zz"} parseFloat
  if bad.ok:
    return 7
  return 0
"""
  t.okCheck "the stdlib primitives check"
  t.hostBuilds "...and every backend implements them"
  t.runs "...with the same answers on each", 0

  # A CONVERSION types its argument with no expectation — the source is
  # whatever it already is, and the target is what comes out. Letting the
  # target reach the argument stamped the LITERAL in `(v + 32) ~u8` as
  # u8 while `v` stayed an int, and Nim answered "type mismatch: tuck_v +
  # 32'u8". Found writing core.str's ASCII case fold.
  t.src """
fn lowerByte({b: u8}) -> u8:
  let v = b ^int
  if v >= 65 and v <= 90:
    return (v + 32) ~u8
  return b

fn main() -> int:
  let sixtyFive = {value: 65} u8
  let got = {b: sixtyFive} lowerByte
  return got ^int - 97
"""
  t.okCheck "a conversion over an expression checks"
  t.hostBuilds "...on every backend"
  t.runs "...and converts the whole expression, not each literal", 0

  # `len` is DECLARED now, not a UFCS accident. Two things had to be true,
  # and the first attempt got the second wrong:
  #
  #   The runtime proc cannot be CALLED `len` — that is ambiguous with
  #   `system.len` at every unqualified `.len` inside tuck_rt.nim, and only
  #   once a generic body is instantiated, so compiling that file alone is a
  #   false negative. `[emit: "getLength"]` names the real symbol.
  #
  #   And it must be generic over T, NOT over Seq[T]. `.len` answers for a
  #   str as well; a `Seq[T]`-only signature made `s.len` on a string resolve
  #   to it — "expects Seq[T] but got str".
  t.src """
import seq

fn main() -> int:
  let xs: Seq[int] = [1, 2, 3]
  let s = "abcd"
  let a = {items: xs} len
  let b = {items: s} len
  return a + b - 7
"""
  t.okCheck "len is declared, and answers for a Seq and a str alike"
  t.emits "the emitted call names the runtime symbol, not `len`", r"getLength"
  t.hostBuilds "...on every backend"
  t.runs "...with the same two answers", 0

  # --- a GENERIC fnsig -----------------------------------------------------
  # The last thing blocking core.iter, and both backends refused it outright:
  # "Odin backend does not yet support a generic fnsig", "D backend does not
  # yet support type application tuck_type_Pred[...]".
  #
  # The declaration now emits NOTHING and every USE spells the substituted
  # signature inline. Odin's proc TYPES are not parametric — its generics are
  # `$T` parapoly on procs, a different mechanism — and D's alias cannot carry
  # the parameter either ("undefined identifier `T`"). Nothing is lost by
  # erasing the name: a fn type is structural in all three targets, so there
  # was no nominal identity to keep.
  t.src """
import seq

fnsig Pred[T] = {value: T} -> bool

type Filter[T]:
  test: Pred[T]

fn isEven({value: int}) -> bool:
  return value /i 2 * 2 == value

fn keep[T]({f: Filter[T], items: Seq[T]}) -> Seq[T]:
  var out: Seq[T] = []
  for i in 0 .. items.len - 1:
    let v = items[i]
    if {value: v} f.test:
      out = {items: out, value: v} push
  return out

fn main() -> int:
  let f: Filter[int] = {test: :isEven} Filter
  let got = {f: f, items: [1, 2, 3, 4]} keep
  return got.len - 2
"""
  t.okCheck "a generic fnsig checks"
  t.omitsD "D declares no alias for it", r"alias tuckˑfnsigˑPred"
  t.hostBuilds "...and every backend emits the substituted signature"
  t.runs "...and the predicate filters", 0

  # --- a fn-ref straight into a generic fnsig PARAMETER ---------------------
  # Two separate gaps, both visible only here. (1) compatibility: `:double`
  # synthesizes a bare tkFunc while the slot is `Mapper[int, int]`, a tkApp —
  # the fn-ref rule only knew tkNamed, so the arg was rejected as a record.
  # (2) inference: `U` occurs ONLY in the fnsig's RETURN, so nothing else in
  # the payload can bind it; the slot has to be expanded into the signature it
  # stands for and unified against the fn-ref's own shape.
  t.src """
import seq

fnsig Mapper[T, U] = {x: T} -> U

fn map[T, U]({items: Seq[T], f: Mapper[T, U]}) -> Seq[U]:
  var out: Seq[U] = []
  for i in 0 .. items.len - 1:
    let v = {x: items[i]} f
    out = {items: out, value: v} push
  return out

fn double({x: int}) -> int:
  return x * 2

fn main() -> int:
  let doubled = {items: [1, 2, 3], f: :double} map
  return doubled[2] - 6
"""
  t.okCheck "a fn-ref satisfies a generic fnsig parameter"
  t.hostBuilds "...and every backend emits it"
  t.runs "...and the mapping runs", 0

  # #407: a generic SUM's payload. The checker read a variant's field off the
  # declaration (`H`) instead of the instance (`int`), so neither
  # `{handle: 7} Resource.Open` nor `r.handle` checked; Odin and D printed the
  # sum unparameterised, and C had no layout for `Resource[int]`.
  t.src """
import seq
import str

type Either[L, R]:
  | Left({l: L})
  | Right({r: R})
  | Neither

fn wrap[T]({v: T}) -> Either[T, str]:
  return {l: v} Either.Left

fn score[L, R]({e: Either[L, R], whenLeft: int}) -> int:
  match e:
    Left: return whenLeft
    Right: return 2
    Neither: return 3

fn main() -> int:
  let a = {v: 40} wrap
  let t = "te" + "xt"
  let b: Either[int, str] = {r: t} Either.Right
  let n: Either[int, str] = Either.Neither
  var xs: Seq[Either[int, str]] = []
  xs = {items: xs, value: a} push
  xs = {items: xs, value: b} push
  xs = {items: xs, value: n} push
  var total = 0
  for x in xs:
    total = total + {e: x, whenLeft: 1} score
  let same = a == a
  let other = a == b
  var got = 0
  match a:
    Left: got = a.l
    Right: got = 0
    Neither: got = 0
  match b:
    Left: got = got + 0
    Right: got = got + b.r.len
    Neither: got = got + 0
  if same and not other:
    return got + total
  return 99
"""
  t.okCheck "a generic sum's variants are built and read at the instance's types (#407)"
  t.hostRuns("...on every backend, built in a generic fn and matched in one", 50)
  t.odinTracked("...and the text one variant owns is freed", 50)
  t.src """
type Either[L, R]:
  | Left({l: L})
  | Right({r: R})

fn main() -> int:
  let e = {l: 1} Either.Left
  return 0
"""
  t.badCheck "...a variant that names only some parameters needs a declared type",
             "cannot infer generic parameter 'R' of 'Either'"
  t.src """
type Either[L, R]:
  | Left({l: L})
  | Right({r: R})

fn main() -> int:
  let e: Either[int, int] = {l: true} Either.Left
  return 0
"""
  t.badCheck "...and a payload of another type than the declared instance is refused",
             "'L' of 'Either' bound to both int and bool"

  t.finish()
