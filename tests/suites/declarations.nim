## The DECLARATION side of the checker.
##
## Call sites were well checked long before declarations were: `send` verifies
## its handler and payload, task results are typed, decision rows are checked
## for gaps and overlaps, transitions against their table. Meanwhile the
## things those refer TO — an actor's queue, an invariant's predicate, the
## event registry, a register's bit layout — were walked by nobody, because
## the checker grew around expressions and a declaration is not one.
##
## Every case here is a rule the SPEC ALREADY STATES. What was missing was
## enforcement, so each rejection below used to be either a Nim error naming
## generated code the user never wrote, or a program that built cleanly and
## then failed at runtime.
##
## Structure per feature: the rules, then what must stay legal. The second
## half matters as much as the first — a checker that rejects real programs
## is worse than one that misses.

import std/strutils
import ../harness

proc run*(t: var T) =
  ## Registers the declaration-side checker assertions: every kind of
  ## declaration refused or accepted for its own shape, before any call.
  # --- actors: [queue: N] (TK-AC01) ----------------------------------------
  #
  # The value rode to codegen as a STRING and was never parsed, so `queue: 0`
  # emitted `Mailbox[Msg, 0]`, built a binary, and died on the first send with
  # a division by zero — the ring wraps with `mod Cap`. `queue: -5` built too
  # and died with an index-out-of-bounds. A declaration that cannot work
  # should not reach a backend.

  const actorSrc = """
actor A [queue: $1]:
  n: int = 0

  on take({v: int}) -> void:
    n += v

fn main() -> int:
  return 0
"""
  for bad in ["0", "-5"]:
    t.src actorSrc.replace("$1", bad)
    t.badCheck "an actor queue of " & bad & " is rejected", "TK-AC01"

  t.src actorSrc.replace("$1", "8")
  t.okCheck "a positive actor queue is accepted"

  # No attribute at all is fine — codegen defaults to 8. Only a WRITTEN value
  # is checked, so this must not start failing.
  t.src """
actor A:
  n: int = 0

  on take({v: int}) -> void:
    n += v

fn main() -> int:
  return 0
"""
  t.okCheck "an actor with no queue attribute takes the default"

  # --- invariants (TK-IV01, TK-IV02) ---------------------------------------
  #
  # spec 4.7: a predicate is a yes/no about a value of its type, so it may
  # name that type's own fields and nothing else. A typo used to reach Nim as
  # a spell-suggestion about generated code; a non-boolean predicate became
  # `assert(value + 1, ...)`, a type error in a file the user never wrote.

  t.src """
type Pct:
  value: int
  invariant:
    nosuchfield <= 100

fn main() -> int:
  return 0
"""
  t.badCheck "an invariant naming a field the type lacks is rejected", "TK-IV01"

  t.src """
type Pct:
  value: int
  invariant:
    value + 1

fn main() -> int:
  return 0
"""
  t.badCheck "a non-boolean invariant is rejected", "TK-IV02"

  # The unknown-name rule is checked on the NAMES, not on the predicate's
  # synthesized type: `nosuchfield <= 100` still synthesizes `bool`, so a
  # result-only check would pass exactly the typo case it exists to catch.
  # This case is that regression, pinned.
  t.src """
type Pct:
  value: int
  invariant:
    value >= 0
    value <= 100

fn main() -> int:
  let p = {value: 5} Pct
  return p.value
"""
  t.okCheck "a valid multi-predicate invariant is accepted"

  t.src """
type Range:
  lo: int
  hi: int
  invariant:
    lo <= hi

fn main() -> int:
  let r = {lo: 1, hi: 2} Range
  return r.hi
"""
  t.okCheck "an invariant may relate two of the type's own fields"

  # --- the event registry, Part 10 (TK-RG01..05) ---------------------------
  #
  # Nothing was checked at all. A raise naming a typo'd event reached the
  # backend and became a Nim "invalid indentation" error; an event nobody
  # handled compiled to a signal that silently went nowhere, which is the
  # exact failure the one-registry design exists to prevent.

  t.src """
registry R:
  | Low({n: u32})

on R.Low({n: u32}):
  let x = n

fn f() -> void:
  R.raise NoSuch {n: 1}

fn main() -> int:
  return 0
"""
  t.badCheck "raising an event the registry does not declare is rejected",
             "TK-RG01"

  t.src """
registry R:
  | Low({n: u32})

on R.Low({n: u32}):
  let x = n

on R.NoSuch():
  let q = 1

fn main() -> int:
  return 0
"""
  t.badCheck "handling an event the registry does not declare is rejected",
             "TK-RG01"

  t.src """
registry R:
  | Low({n: u32, why: str})

on R.Low({n: u32, why: str}):
  let x = n

fn f() -> void:
  R.raise Low {n: 1}

fn main() -> int:
  return 0
"""
  t.badCheck "a raise missing a payload field is rejected", "TK-RG02"

  t.src """
registry R:
  | Low({n: u32})

on R.Low({n: u32}):
  let x = n

fn f() -> void:
  R.raise Low {n: 1, bogus: 2}

fn main() -> int:
  return 0
"""
  t.badCheck "a raise with a payload field the event lacks is rejected",
             "TK-RG02"

  t.src """
registry R:
  | Low({n: u32})

fn main() -> int:
  return 0
"""
  t.badCheck "a declared event with no handler is rejected", "TK-RG03"

  # Raising is synchronous, so a handler raising its own event is not a
  # subtle loop — it is an immediate one.
  t.src """
registry R:
  | Low({n: u32})

on R.Low({n: u32}):
  R.raise Low {n: 1}

fn main() -> int:
  return 0
"""
  t.badCheck "a handler raising the event it handles is rejected", "TK-RG04"

  t.src """
registry A:
  | X

on A.X():
  let q = 1

registry B:
  | Y

on B.Y():
  let q = 1

fn main() -> int:
  return 0
"""
  # TK-RG05 (one registry per program) retired 2026-11-22: one per MODULE.
  t.badCheck "a second registry in one module is rejected", "TK-RG06"

  # The whole surface, used correctly: declare, raise with the right payload,
  # handle every variant.
  t.src """
registry AppEvents:
  | SensorFailure({port: u8, reason: str})
  | LowMemory({remaining: u32})

fn trigger() -> void:
  AppEvents.raise SensorFailure {port: 1, reason: "timeout"}

on AppEvents.SensorFailure({port: u8, reason: str}):
  let p = port

on AppEvents.LowMemory({remaining: u32}):
  let left = remaining

fn main() -> int:
  return 0
"""
  t.okCheck "a fully handled registry with matching payloads is accepted"

  # --- `on` at the top level: only a registry handler (TK-PA15) ----------
  #
  # A registry handler names its registry, `on R.Low(...)`, and lives at the
  # top level. A MESSAGE handler and `on select:` belong to the actor (or
  # task) that delivers to them. Out here `on put({v: int}):` was accepted
  # silently, parsed as an ordinary fn named `put` that nothing ever called.
  t.src """
on put({v: int}):
  let x = v

fn main() -> int:
  return 0
"""
  t.badCheck "a message handler outside an actor is rejected", "TK-PA15"

  t.src """
import time

on select:
  | timeout {5.ms} -> {}:
    return

fn main() -> int:
  return 0
"""
  t.badCheck "`on select:` outside an actor or task is rejected", "TK-PA15"

  # A `when TARGET` block's body is the top level too, only conditional.
  # It used to skip the top-level check altogether.
  t.src """
when TARGET == "host":
  on put({v: int}):
    let x = v

fn main() -> int:
  return 0
"""
  t.badCheck "...and inside a `when` block at the top level", "TK-PA15"

  t.src """
when TARGET == "host":
  typ Light:
    on: bool

fn main() -> int:
  return 0
"""
  t.badCheck "a misspelled keyword inside a `when` block is TK-PA03", "TK-PA03"

  # --- registers, §8.1 (TK-RE01..04) ---------------------------------------
  #
  # The spec states outright that writing a read-only field is a compile
  # error. It was not one: the write emitted, and on hardware it would be
  # ignored or trigger an undocumented side effect.

  t.src """
register RCC at 0x40021000:
  RDY: bit 1 [read]

fn main() -> void:
  RCC ..RDY {true}
"""
  t.badCheck "writing a [read]-only register field is rejected", "TK-RE01"

  t.src """
register RCC at 0x40021000:
  GO: bit 2 [write]

fn main() -> int:
  let x = RCC.GO
  return 0
"""
  t.badCheck "reading a [write]-only register field is rejected", "TK-RE02"

  t.src """
register RCC at 0x40021000:
  X: bit 99 [read, write]

fn main() -> void:
  discard
"""
  t.badCheck "a bit index past the register's width is rejected", "TK-RE03"

  t.src """
register RCC at 0x40021000:
  X: bits 28..40 [read, write]

fn main() -> void:
  discard
"""
  t.badCheck "a bit RANGE past the register's width is rejected", "TK-RE03"

  # Two fields on one bit means writing either corrupts the other — almost
  # always a transcription slip from the datasheet.
  t.src """
register RCC at 0x40021000:
  A: bits 0..3 [read, write]
  B: bit 2 [read, write]

fn main() -> void:
  discard
"""
  t.badCheck "two register fields claiming one bit are rejected", "TK-RE04"

  # A `.field` access on a register is not an ordinary field: the register
  # is a raw pointer, so it has none. genRegister/genDRegister already
  # generate real `<reg>_<field>_get`/`_set` accessors doing the mask/shift
  # math — the bug was that Odin/D field
  # ACCESS SITES never called them, and emitted raw `.field` syntax instead
  # (confirmed directly: `'DAC_CR' of type '^u32' has no field 'EN'`
  # building example 20's own Odin output). No `runs` check here: a
  # register's address is real MMIO hardware, unsafe to dereference on a
  # test machine — codegen-shape coverage is what a raw pointer's semantics
  # allow.
  t.src """
register CTRL at 0x40007400:
  EN: bit 0 [read, write]
  MODE: bits 3..5 [read, write]

fn main() -> int:
  CTRL ..EN {true}
  let en = CTRL.EN
  CTRL ..MODE {5}
  let m = CTRL.MODE
  return 0
"""
  t.emitsOdin "register: a chain-mutate write calls the generated setter",
              r"tuckˑregisterˑCTRL_EN_set\(true\)"
  t.emitsOdin "register: a plain read calls the generated getter",
              r"tuckˑregisterˑCTRL_EN_get\(\)"
  t.omitsOdin "register: never raw field syntax on the pointer",
              r"CTRL\.EN"
  t.emitsD "register: a chain-mutate write calls the generated setter",
           r"tuckˑregisterˑCTRL_EN_set\(true\)"
  t.emitsD "register: a plain read calls the generated getter",
           r"tuckˑregisterˑCTRL_EN_get\(\)"
  t.omitsD "register: never raw field syntax on the pointer",
           r"CTRL\.EN"
  # NIM HAD NO ASSERTIONS HERE, which is exactly how it stayed broken: it
  # emitted a `registerMMIO` macro call whose generated procs did not match
  # the field access codegen emitted, so every register read and write failed
  # with "undeclared field". Ruling 2026-09-12: drop the macro, emit ordinary
  # code like the other two. `hostBuilds` is the half that matters — the
  # macro version EMITTED fine and only failed when nim compiled the result,
  # and no register example has an `fn main`, so nothing ever compiled one.
  t.emits "register: Nim calls the generated setter too",
          r"tuckˑregisterˑCTRL_EN_set\(true\)"
  t.emits "register: Nim calls the generated getter too",
          r"tuckˑregisterˑCTRL_EN_get\(\)"
  t.omits "register: Nim never emits raw field syntax either", r"CTRL\.EN"
  t.hostBuilds "register: every backend's host compiler accepts the accessors"
  # A register is hardware the program shares: an optimiser must not cache a
  # read across statements or drop a write, so every access is volatile on
  # every backend (#30).
  t.emits "register: Nim reads and writes through the volatile helpers",
          r"tuck_rt\.tuckVolatileLoad\(tuckˑregisterˑCTRL\)"
  t.omits "register: Nim never dereferences the pointer plainly",
          r"tuckˑregisterˑCTRL\[\]"
  t.emitsOdin "register: Odin reads through the volatile intrinsic",
              r"intrinsics\.volatile_load\(tuckˑregisterˑCTRL\)"
  t.emitsOdin "register: Odin writes through the volatile intrinsic",
              r"intrinsics\.volatile_store\(tuckˑregisterˑCTRL"
  t.omitsOdin "register: Odin never dereferences the pointer plainly",
              r"tuckˑregisterˑCTRL\^"
  t.emitsD "register: D reads through core.volatile",
           r"volatileLoad\(tuckˑregisterˑCTRL\)"
  t.emitsD "register: D writes through core.volatile",
           r"volatileStore\(tuckˑregisterˑCTRL"
  t.omitsD "register: D never dereferences the pointer plainly",
           r"\*tuckˑregisterˑCTRL"

  # An event registry whose event carries a PAYLOAD. Two defects lived here,
  # both invisible for the same reason as the register ones: no registry
  # example has an `fn main`, so `tuck build` was a library build that never
  # handed the emitted Nim to nim.
  #   1. the generated type indented `kind*` by four spaces and its payload
  #      fields by two — "invalid indentation", so it never compiled at all
  #   2. handler procs were forward-declared a SECOND time by the registry,
  #      on top of the file's own forward-declaration block. A proc declared
  #      twice is what the emitted file's `codeReordering` pragma rejects:
  #      "implementation of X expected", with the implementation right there
  #      further down
  t.src """
registry SystemEvents:
  | PlaybackStarted()
  | HardwareError({code: u8})

on SystemEvents.PlaybackStarted():
  let a = 1

on SystemEvents.HardwareError({code: u8}):
  let b = code

fn main() -> int:
  return 0
"""
  t.okCheck "a registry with a payload-carrying event checks"
  # A registry's type used to hold every event's payload beside its kind, and
  # its indentation and a payload named `kind` each broke it once. It is the
  # kind alone now (#328), with no field to clash.
  t.emits "a registry keeps the kind of its latest event, and no payload",
          r"var latesttuckˑregistryˑSystemEvents\*: tuckˑregistryˑSystemEventsKind\n"
  # The duplicate forward declaration has no emitted-text assertion: what
  # made it a defect is that nim REFUSES it, so hostBuilds below is the guard
  # that actually holds — and is the one this whole family was missing.
  t.hostBuilds "...and every backend's host compiler accepts it"
  t.runs "...and it runs", 0

  # An early `return` inside a FALLIBLE TASK. genDFnDecl set the D backend's
  # return context (retWrapped/retInnerD) and genDTaskDecl did not, so a bare
  # return in a `task ... -> !void` emitted `return;` from a function typed
  # rt.TuckResult — "`return` expression expected". Nim and Odin accepted the
  # same shape, which is why only D ever said so.
  t.src """
pool BufferPool = Array[512, u8] [count: 2]

task streamReader({streamId: u8, chunks: Seq[u32]}) -> !void [io]:
  for i in chunks:
    let buf = BufferPool.acquire
    if not buf.ok:
      return
    BufferPool.release {buf.value}

fn main() -> int:
  return 0
"""
  t.okCheck "an early return inside a fallible task checks"
  t.emitsD "D wraps it in the carrier rather than returning nothing",
           (if stacklessRun(): r"return TuckRetˑtuckˑtaskˑstreamReader\(tuckF, rt\.tokVoid\(\)\)"
            else: r"return rt\.tokVoid\(\)")
  t.hostBuilds "...and every backend's host compiler accepts it"
  t.runs "...and it runs", 0

  t.src """
register RCC at 0x40021000:
  ON: bit 0 [read, write]
  RDY: bit 1 [read]
  TRIM: bits 3..7 [read, write]

fn main() -> int:
  RCC ..ON {true}
  let r = RCC.RDY
  return 0
"""
  t.okCheck "a well-formed register reads and writes normally"

  # --- pools and arenas, §7.2 / §7.3 (TK-TY03, TK-ME01) --------------------
  #
  # Both exist so the footprint is STATIC, which makes the numbers part of the
  # declaration's meaning rather than decoration. A pool over an undeclared
  # type used to reach Nim as a spell suggestion about generated code.

  t.src """
pool P = NoSuchType [count: 4]

fn main() -> int:
  return 0
"""
  t.badCheck "a pool over an undeclared element type is rejected", "TK-TY03"

  t.src """
arena A [size: 0]

fn main() -> int:
  return 0
"""
  t.badCheck "an arena of size 0 is rejected", "TK-ME01"

  t.src """
type Conn:
  fd: int

pool P = Conn [count: 4]

fn main() -> int:
  return 0
"""
  t.okCheck "a pool over a declared record is accepted"

  # A primitive element type is not in typeDecls (primitives are a closed set
  # the backends know), so the rule keys on Capitalization — this case is why.
  t.src """
pool P = Array[64, u8] [count: 8]

fn main() -> int:
  return 0
"""
  t.okCheck "a pool over a primitive array is accepted"

  t.src """
arena A [size: 2048]

fn main() -> int:
  return 0
"""
  t.okCheck "an arena with a real size is accepted"
  # The block form is gone (slab proposal Q5): an arena is a declaration and a
  # lifetime. TK-ME02, which warned that the block did nothing, is retired;
  # the arena itself is tested in tests/suites/slabs.nim.
  t.src """
arena A [size: 2048]:
  discard

fn main() -> int:
  return 0
"""
  t.badCheck "the old block form is refused, naming the declaration form",
             "(?s)TK-PA18.*An arena is a declaration, not a block"

  # --- a type may not contain itself by value -------------------------------
  #
  # Was caught only by the BACKEND, in the backend's words: `tuck ch` passed,
  # then Nim said `illegal recursion in type 'tuck_type_Expr'` — a mangled name in
  # a generated file. (FRICTIONS #4.)
  #
  # A recursive SUM is no longer among them, as of the recursive-types work:
  # its variants end the chain, so it is finite once its edges are handles,
  # and lowering_recursive makes them handles. This assertion said "rejected"
  # and is kept, inverted, rather than deleted — the behaviour it pinned is
  # exactly what changed. `tests/suites/recursive_types.nim` carries the
  # positive cases end to end.

  t.src """
type Expr:
  | Lit({v: int})
  | Add({lhs: Expr, rhs: Expr})

fn main() -> int:
  return 0
"""
  t.okCheck "a sum variant containing its own type is ACCEPTED (was rejected)"

  t.src """
type Cell = {next: Cell, v: int}

fn main() -> int:
  return 0
"""
  t.badCheck "a record field of its own type is rejected too", "field 'next'"

  # Array is INLINE storage — N values, not a handle — so it does not break
  # the cycle. Verified by building before the check existed.
  t.src """
type Tree:
  | Leaf({v: int})
  | Node({kids: Array[4, Tree]})

fn main() -> int:
  return 0
"""
  t.badCheck "Array does not break a containment cycle", "contains itself"

  # An indirect cycle names the ROUTE, not a field that stores something else.
  t.src """
type Inner = {back: Outer, n: int}
type Outer = {mid: Inner}

fn main() -> int:
  return 0
"""
  t.badCheck "an indirect cycle reports the route it takes",
             "Inner -> Outer -> Inner"

  # THE ESCAPE HATCH. A Seq is a growable handle, so this is finite and must
  # keep building — it is how the corpus writes trees.
  t.src """
type Node:
  | Leaf({v: int})
  | Branch({kids: Seq[Node]})

fn main() -> int:
  return 0
"""
  t.okCheck "recursion through Seq stays legal"

  # --- effect markers are reported the way they are SPELLED -----------------
  #
  # Two sites derived the name from the enum mechanically, which drops the
  # underscore: `[may_block]` was reported as `[mayblock]`, a word that is not
  # in the language, so a reader could not search for it.

  t.src """
fn slow({n: int}) -> int [may_block]:
  return n

fn handler({n: int}) -> int [irq_safe, no_alloc]:
  return {n: n} slow

fn main() -> int:
  return 0
"""
  t.badCheck "an irq_safe fn may not call a may_block one", "TK-EF03"

  t.src """
fn slow({n: int}) -> int [may_block]:
  return n

fn middle({n: int}) -> int:
  return {n: n} slow

fn main() -> int:
  return 0
"""
  t.badCheck "the obligation propagates to an undeclared caller",
             "requires effect \\[may_block\\]"

  t.src """
fn slow({n: int}) -> int [may_block]:
  return n

fn middle({n: int}) -> int [may_block]:
  return {n: n} slow

fn main() -> int:
  return 0
"""
  t.okCheck "declaring the effect satisfies the budget"

  # Mutually recursive types THROUGH `Seq` are finite and legal — a Seq is a
  # handle. Nim resolves mutual type references only within ONE `type` block
  # and each emit site writes its own, so this failed with
  # `undeclared identifier: 'tuck_type_B'`. Odin and D always resolved module-wide.
  t.src """
type A = {b: Seq[B]}
type B = {a: Seq[A]}

fn main() -> int:
  return 0
"""
  t.runs "mutually recursive types through Seq build", 0

  # An actor may be generic (spec 9.1, ruled 2026-09-13): the type parameter is
  # forwarded to the actor's own fields, so an actor whose machinery says
  # nothing about what it carries is written once and reused per element type.
  # Ruled again 2026-09-17 on the half that was missing — an actor is a
  # compile-time singleton, so what BINDS the parameter is one singleton per
  # instantiation: `Box[int]` and `Box[str]` are two actors with two mailboxes
  # (#18). That machinery is not built, so the checker refuses the parameter
  # for now rather than dropping it — dropping is what emitted `last*: T` with
  # T declared nowhere.
  #
  # These two assert the PARSE, which is what they were always for: type params
  # come BEFORE attributes, the same order and the same two procs `type Name[T]
  # [attrs]` uses — both are bracket groups, told apart by case. parseDeclAttrs
  # used to eat the FIRST group whatever it was, so `actor Box[T]:` parsed with
  # T recorded as an ATTRIBUTE (it looked supported and meant nothing) and
  # `actor Box[T] [queue: 4]` failed with "Expected `Colon` here, found `[`".
  # Reaching a TYPE error is itself proof the parse got that far — a parse
  # failure would report as one.
  t.src """
actor Box[T] [queue: 4]:
  n: int = 0

  on go():
    n = 1

fn main() -> int:
  return 0
"""
  t.badCheck "an actor takes type params AND attributes", "TK-TY28"

  t.src """
actor Box[T]:
  n: int = 0

  on go():
    n = 1

fn main() -> int:
  return 0
"""
  t.badCheck "...type params alone", "TK-TY28"

  t.src """
actor Box [queue: 4]:
  n: int = 0

  on go():
    n = 1

fn main() -> int:
  return 0
"""
  t.okCheck "...attributes alone"

  t.src """
actor Box:
  n: int = 0

  on go():
    n = 1

fn main() -> int:
  return 0
"""
  t.okCheck "...and neither"

  # A generic actor PARSES (that much is #18's own finding), and used to
  # typecheck clean and then emit `last*: T` with T declared nowhere — so the
  # author's mistake surfaced as the HOST compiler's "undeclared identifier:
  # 'T'", in generated code they never wrote. The type parameter was recorded
  # by the parser and read by nothing but the Array-size check.
  #
  # An actor is a compile-time singleton, so the parameter needs a binding
  # rule. The ruling is one singleton per instantiation — `Box[int]` and
  # `Box[str]` as two actors, two mailboxes, two drains — which is not built.
  # Until it is, this is refused rather than dropped.
  t.src """
actor Box[T] [queue: 4]:
  last: T?

  on put({v: T}):
    last = v

fn main() -> int:
  return 0
"""
  # An actor is one singleton PER INSTANTIATION (#18, ruled 2026-09-17), so a
  # generic actor USED twice becomes two actors — two mailboxes, two drains,
  # two registrations. generic_actors.nim expands them before typechecking, so
  # every backend below sees plain actors and none of them knows that generic
  # actors exist.
  t.src """
import scheduler
import console

actor Box[T] [queue: 4]:
  last: T?
  hits: int = 0

  on put({v: T}):
    last = v
    hits += 1

fn intDone() -> bool:
  return Box[int].hits > 0

fn strDone() -> bool:
  return Box[str].hits > 0

fn say({s: str?}) [io]:
  if s.ok:
    {text: s.value} printLine

fn main() -> int [io]:
  Box[int] send put {v: 7}
  Box[str] send put {v: "hi"}
  Box[int].waitUntil {pred: :intDone}
  Box[str].waitUntil {pred: :strDone}
  {s: Box[str].last} say
  let n = Box[int].last
  if not n.ok:
    return 0
  return n.value
"""
  t.okCheck "one generic actor, two instantiations"
  t.emits "...expands to a SEPARATE singleton per instantiation",
          "tuckˑactorˑBox_strSingleton"
  t.emits "...and its own drain, so each is its own daemon",
          "draintuckˑactorˑBox_int"
  t.outputs "...the str instantiation carries a str", "hi"
  t.runs "...and the int one answers with its own value", 7
  t.hostRuns "...on every backend", 7

  # The parameter substitutes through a COMPOUND field, not only a bare name:
  # `Seq[T]` has to become `Seq[int]`, which a tkNamed cannot do in place —
  # substType returns a new type rather than mutating one.
  t.src """
import seq

actor Box[T] [queue: 4]:
  items: Seq[T] = []

  on put({v: T}):
    items = {items: items, value: v} push

fn main() -> int:
  Box[int] send put {v: 5}
  return 0
"""
  t.okCheck "a type parameter substitutes through a compound field"
  # Escaped: `emits` takes a REGEX, so a bare `items*: seq[int]` reads as
  # "item" plus any number of "s" followed by a character class.
  t.emits "...Seq[T] becomes a concrete seq[int]", r"items\*: seq\[int\]"

  # A generic actor NOBODY instantiates has nothing to expand against, so its
  # fields name a type that does not exist. Refused rather than dropped —
  # dropping is what emitted `last*: T` with T declared nowhere, turning the
  # author's mistake into a host compiler error in code they never wrote.
  t.src """
actor Box[T] [queue: 4]:
  last: T?

  on put({v: T}):
    last = v

fn main() -> int:
  return 0
"""
  t.badCheck "an UNINSTANTIATED generic actor is refused, not dropped",
             "TK-TY28"

  # `...` — the unwritten body — is accepted by every declaration that TAKES a
  # body. `object`, `actor` and `mixin` share parseObjectBodyLine and had it
  # all along; `type` is the one with a parser of its own, so it was the one
  # answering "Expected field or variant in type" to a sketch. Three of four
  # accepting it was an accident of where the code lives, not a rule.
  #
  # The marker is CONSUMED rather than kept: a type's members are its invariant
  # predicates, so storing it there reported "invariant on 'Handle' must be a
  # bool, got <pending>".
  t.src """
type Handle:
  ...

fn main() -> int:
  return 0
"""
  t.okCheck "`...` is a legal type body, as it already was for object/actor"
  t.emits "...and the result is simply a type with no fields",
          r"tuckˑtypeˑHandle\* = object"
  t.hostRuns "...on every backend", 0

  # The three that always took it, pinned so they cannot diverge from `type`
  # again.
  t.src """
object Box:
  ...

mixin Helper:
  ...

actor Sink [queue: 2]:
  ...

fn main() -> int:
  return 0
"""
  t.okCheck "object, mixin and actor take it too"
  t.hostRuns "...and every backend builds the set", 0

  # A `public:` entry may carry the TYPE PARAMETER — `public: Box[T]` — which
  # exports the actor as a TEMPLATE. Instantiation happens at the importing
  # module's call site, not here: an exporting module need not use its own
  # actor at all, so listing concrete instantiations would force it to predict
  # which ones its importers want.
  #
  # The parameter is written rather than a bare `Box` so the entry says what it
  # is: an importer has to know the name must be instantiated before use.
  #
  # Such a declaration therefore SURVIVES generic_actors — the pass expands and
  # drops an unexported template, and keeps an exported one — and the checker
  # exempts it from TK-TY28, since a surviving type parameter is the point
  # rather than an error. Both ask `exportedAsTemplate` (ast_ops), one query,
  # so the two cannot disagree about which templates live.
  t.src """
public:
  Box[T]

actor Box[T] [queue: 4]:
  last: T?

  on put({v: T}):
    last = v
"""
  t.okCheck "`public:` takes a generic actor as a template"

  # ...and the same module may still instantiate it itself. Exporting the
  # template and using it are independent.
  #
  # `waitUntil` is not decoration: a send without one never delivers (#8),
  # because main never yields and the actor daemon never runs. Without it this
  # asserts 0 and proves nothing about the expansion.
  t.src """
import scheduler

public:
  Box[T]

actor Box[T] [queue: 4]:
  last: T?

  on put({v: T}):
    last = v

fn arrived() -> bool:
  return Box[int].last.ok

fn main() -> int [io]:
  Box[int] send put {v: 4}
  Box[int].waitUntil {pred: :arrived}
  let n = Box[int].last
  if not n.ok:
    return 0
  return n.value
"""
  t.okCheck "an exported template is still instantiable in its own module"
  t.omits "...and the template itself is NOT emitted", "last\\*: TuckResult\\[T\\]"
  t.runs "...while its instantiation runs", 4
  t.hostRuns "...on every backend", 4

  # --- `...`, the unwritten body ------------------------------------------
  #
  # `...` used to emit a bare `discard`, so a fn declared `-> int` RETURNED A
  # SILENT ZERO — a plausible wrong answer indistinguishable from a computed
  # one, with nothing said at build time or at run time. Meanwhile `pending:`
  # already did the job properly. Two mechanisms meant "not implemented" and
  # only one of them said so out loud; `...` is now the inline spelling of the
  # other (ast_query.markUnimplemented).
  t.src """
fn half({n: int}) -> int:
  ...

fn main() -> int:
  return {n: 10} half
"""
  t.emits "an unwritten `-> int` body announces itself instead of returning 0",
          "tuckPending"
  t.omits "...and does not fall through to a bare `discard`", "= 0"
  # The message names the fn as the author wrote it, never its mangled form.
  # With no error policy the program stops there (#237).
  t.hostRuns "...on every backend", 1, "TUCK PENDING: half invoked"

  # An actor body is not a fn body: there is no return value to stub and no
  # PENDING entry to make, so `...` there stays the no-op it always was.
  # (examples/15 declares exactly this.)
  t.src """
actor UartDriver [queue: 8]:
  ...

fn main() -> int:
  return 4
"""
  t.okCheck "`...` as an ACTOR body stays a plain no-op"
  t.omits "...with no PENDING entry, since an actor has no return value",
          "tuckPending"
  # #61: the entry point registered EVERY dkActor, while genActor defines
  # registerActor<Name> only for an actor that has something to receive — so a
  # handler-less one emitted a call to a symbol nobody declared. D already had
  # the right query (actorHasMessages) and its own comment said both sites must
  # ask it; the query now lives in codegen_common and all three backends do.
  t.runs "a handler-less actor builds", 4
  t.hostRuns "...on every backend", 4
  t.bugFixed "a handler-less actor builds"

  # A `self` member keeps its own body, which announces itself: every
  # backend's pending stub is a free generic `(payload: T)`, which would drop
  # both the receiver and the owning type's name from the emitted symbol.
  t.src """
mixin Bulk:
  fn setMany(self, {n: int}) -> void:
    ...

fn main() -> int:
  return 5
"""
  t.omits "a `self` member is NOT turned into a free pending stub",
          "tuckPending"
  t.hostRuns "...and still builds", 5

  # --- DMA buffers, bare-metal roadmap 2.0a (spelling ruled 2026-11-23) ----
  #
  # Memory whose ADDRESS hardware can be given: `.address` is a u32, never a
  # pointer, so nothing in Tuck can dereference it. On a host build an `at`
  # buffer is an ordinary global; on a board it IS the memory at ADDR.
  const BufferBase = """
buffer Pulses: Array[17, u32] at 0x2000F000
buffer Scratch: Array[8, u16]

fn main() -> int:
  for i in 0 .. Pulses.len - 1:
    Pulses[i] = 105 ~u32
  Pulses[3] = 210 ~u32
  Scratch[1] = 7 ~u16
  let a = Scratch.address
  if a % 2 != 0:
    return 9
  if Pulses[3] != 210 ~u32 or Scratch[1] != 7 ~u16:
    return 8
  return Pulses.len
"""
  t.src BufferBase
  t.okCheck "a buffer is indexed like an array; .address is a u32"
  t.emits "Nim: on a board an `at` buffer is the memory at its address",
          "cast\\[ptr array\\[17, uint32\\]\\]\\(0x2000F000'u\\)\\[\\]"
  t.emits "Nim: .address goes through the runtime's barrier",
          "tuckBufferAddress\\(\\S*Scratch\\)"
  t.hostRuns "a buffer program runs the same on every backend", 17

  t.src BufferBase.replace("Array[8, u16]", "Array[3, f32]")
  t.badCheck "a buffer holds what DMA moves: u8, u16 or u32", "TK-BF01"
  t.src BufferBase.replace("0x2000F000", "0x2000F002")
  t.badCheck "an `at` address is aligned to the element", "TK-BF02.*not 4-byte aligned"
  t.src BufferBase.replace("buffer Scratch: Array[8, u16]",
                           "buffer Scratch: Array[8, u16] at 0x2000F040")
  t.badCheck "two `at` buffers may not share a byte",
             "TK-BF03.*'Scratch' at 0x2000F040 overlaps buffer 'Pulses'"
  t.src BufferBase.replace("Array[8, u16]", "Array[0, u16]")
  t.badCheck "a buffer holds at least one element", "TK-BF04"

  # A parameter named `result` (#429): Nim declares one in every proc that
  # returns a value, so its backend gives the parameter another name. Every
  # place a parameter reaches Nim is here: a plain fn, one that owns what it
  # is given, a member, a task's frame and an actor's handler.
  t.src """
fn checked({result: int}) -> bool:
  let twice = result * 2
  return twice >= 0

fn kept({result: Seq[int]}) -> Seq[int]:
  return result

object Counter:
  total: int
  fn add({self: Self, result: int}) -> int:
    self.total = self.total + result
    return self.total

fn step({n: int}) -> int [io]:
  return n

task later({result: int}) -> int [io]:
  let a = {n: result} step
  return a + 1

actor Keeper:
  seen: int = 0
  on note({result: int}):
    seen += result

fn main() -> int [io]:
  var c = {total: 0} Counter
  let a = c.add {result: 2}
  let xs = {result: [1, 2, 3]} kept
  let t = {result: 9} later
  if {result: 3} checked:
    return a + xs.len + t
  return 1
"""
  t.hostRuns("a parameter may be named `result`, on Nim too (#429)", 15)

  t.finish()
