## Regression tests for known bugs — both the ones still open and the ones
## already fixed.
##
## Each entry states the CORRECT behaviour as a real assertion, plus a marker
## saying whether the compiler does that yet:
##
##   bug_open  -> the bug is open. The suite reports it and expects the
##                assertion to fail. If it starts PASSING, the suite fails and
##                tells you to flip the marker: that is how a fix gets locked in.
##   bug_fixed -> the bug is fixed. The assertion is now a permanent regression
##                guard and fails like any normal test.
##
## So fixing a bug is a two-line change — fix it, flip the marker — and from
## then on the same assertion protects it forever. Nothing gets deleted, so a
## bug that returns is caught by the test written when it was first found.
##
## Converted from tests/known_bugs.nim, which already drove the tuck BINARY via
## execCmdEx — it was a Nim program purely for its harness, and paid a full
## compiler rebuild for the privilege.

import std/[os, strutils]
import ../harness

const OwnedPingPong = staticRead(currentSourcePath().parentDir / ".." / "metal" / "devices" / "stress" / "pingpong_owned.tuck")

const Broker = """
device Broker:
  serves connect, publish, close
  handle Session
  protocol per Session:
    start: Closed
    end: Closed
    Closed -> Open: connect
    Open -> Open: publish
    Open -> Closed: close

device App:
  serves run

device Board:

system S:
  broker: Broker
  app: App
  board: Board
    phase: boot

  board -> app: run
  app -> broker: connect, publish, close

type Session:
  | Closed({id: int})
  | Open({id: int})
  transitions:
    Closed -> Open
    Open -> Closed

fn connect({id: int}) -> Session [fulfils: broker]:
  return {id: id} Session.Open

fn publish({s: Session, v: int}) [fulfils: broker]:
  return

fn close({s: Session}) -> Session [fulfils: broker]:
  return {id: 0} Session.Closed

fn main() -> int [fulfils: board]:
  return run
"""

const Slots = """
resources:
  slot = int [cap: 2]

fn closeFd({fd: int}) -> void:
  return

fn take({fd: int}) -> ?SlotHandle [resource: slot]:
  return acquire fd, slot, :closeFd

fn use({h: SlotHandle}) -> int:
  return 1
"""

proc run*(t: var T) =
  ## Registers every known bug as an assertion of the CORRECT behaviour, marked
  ## `bugOpen` (expected to fail) or `bugFixed` (a regression guard).
  # 1. Integer division is `/i`, and it really is integer division.
  # Found 2026-07-22: `a /= 4` on an int lowered to Nim's `/`, which returns
  # float, so the emitted code did not compile. FIXED 2026-07-28 by ruling R1
  # rather than by patching the emitter: a bare `/` no longer exists, `/i` is
  # integer divide and `/f` is float divide. Nim spells integer divide `div` and
  # Odin spells it `/` — that divergence is why the source must say which.
  t.src """
fn main() -> int:
  var a = 10
  a /i= 4
  return a
"""
  t.quietly: t.frozen "'/i=' on ints uses integer division"
  t.bugFixed "'/i=' on ints uses integer division"

  # 2. `toStr` + string concatenation picked the numeric `+`. Two causes: an
  # UNQUALIFIED call to an imported fn never resolved a return type (only the
  # qualified key existed in fnSigs), and postfix application only recognized a
  # LITERAL receiver, so `n.toStr` was not treated as a call at all.
  t.src """
import str

fn main() -> int:
  let n = 3
  let s = n.toStr + " bottles"
  return 0
"""
  t.quietly: t.frozen "'toStr' result stays a str under '+'"
  t.bugFixed "'toStr' result stays a str under '+'"

  # 3. `if` has no expression form (ruling R2). Nim has a real if-expression;
  # Odin has none and gets its ternary.
  t.src """
fn main() -> int:
  let a = 5
  let x = if a > 0: 1 else: 2
  return x
"""
  t.quietly: t.okCheck ""
  t.bugFixed "'if' works as an expression"

  # 4. `[saturating]` clamps instead of wrapping. Was: no compile error, no
  # runtime trap, just a wrong value (70000 into a u16 became 4464). Root cause
  # was in the PARSER: `type X = u16 [saturating]` had its trailing attrs
  # clobbered by the pre-`=` ones, so the attribute never reached the backend.
  t.src """
type SafeRPM = u16 [saturating]

fn main() -> int:
  let s = 70000 SafeRPM
  if s == 65535 SafeRPM:
    return 1
  return 2
"""
  t.quietly: t.frozen "'[saturating]' clamps at the maximum"
  t.bugFixed "'[saturating]' clamps at the maximum"

  # 4b. A saturating chain clamps against the FINAL value. `a + b - c` (all
  # 60000) is 60000, which fits. Per-operator saturation would clamp a+b to
  # 65535 and yield 5535; the store-guard design clamps only where a value is
  # stored, so transient intermediates do not corrupt the result.
  t.src """
type SafeRPM = u16 [saturating]

fn main() -> int:
  let a = 60000 SafeRPM
  let b = 60000 SafeRPM
  let c = 60000 SafeRPM
  let r = a + b - c
  if r == 60000 SafeRPM:
    return 1
  return 2
"""
  t.quietly: t.frozen "saturating chain clamps on the result, not each operator"
  t.bugFixed "saturating chain clamps on the result, not each operator"

  # 4c. The Odin backend must clamp too: the same program wrapping on one
  # backend and clamping on the other is the divergence the parity commitment
  # exists to stop. Assert the clamp is CALLED.
  t.src """
type SafeRPM = u16 [saturating]

fn rpm({n: int}) -> SafeRPM:
  return {value: n} SafeRPM

fn main() -> int:
  let s = {n: 70000} rpm
  return 0
"""
  t.quietly: t.emitsOdin "", "tuckClamp\\(u16"
  t.bugFixed "Odin backend clamps [saturating] too"

  # 5. RULING 2026-08-06, not a bug: attribute names are RESERVED in bracket
  # position, and user type names must be Capitalized. `Box[T]` and
  # `u16 [saturating]` are the same shape, so the parser needs a rule. The
  # attribute set is CLOSED, so a word list was never incomplete — it was
  # AMBIGUOUS, since `error`/`sealed`/`stack` are all good type-parameter names.
  # Case resolves what no list can; the reserved list is the backstop.
  t.src """
type Box[T]:
  v: T

fn take({b: Box[error]}) -> int:
  return 0

fn main() -> int:
  return 0
"""
  t.badCheck "a reserved attribute name is not a type argument", "reserved attribute name"
  t.badCheck "...and the message says how to fix it", "Capitalized and unreserved"

  # The rename the message asks for.
  t.src """
type Box[T]:
  v: T

fn take({b: Box[Err]}) -> int:
  return 0

fn main() -> int:
  return 0
"""
  t.okCheck "a Capitalized, unreserved type argument is accepted"

  # A reserved word is not a FIELD name either (R4, made total 2026-09-28).
  # A field was the one exception on 2026-09-27 — it is read through `.`,
  # never bare — but one rule with no exception is simpler to state and to
  # check, so the parser refuses the word for every name (TK-PA08).
  t.src """
type Job:
  priority: int

fn main() -> int:
  return 0
"""
  t.badCheck "an attribute word is refused as a field name too", "TK-PA08"

  # #4's second part: a KEYWORD as a field of an object or actor. `pending:`
  # opened a `pending:` block and the error blamed the type (`Seq`); the
  # parser now sees a keyword, a `:` and more on the line as a field and
  # names the word.
  for kind in ["object", "actor"]:
    t.src "import seq\n\n" & kind & " Box:\n  pending: Seq[int]\n\n" &
          "fn main() -> int:\n  return 0\n"
    t.badCheck "a keyword field in an " & kind & " names the word (" & kind & ")",
               "`pending` is a reserved word"

  # And the attribute reading still wins where it must, in the same file shape
  # the corpus uses everywhere.
  t.src """
type SafeRPM = u16 [saturating]

fn main() -> int:
  let s = 70000 SafeRPM
  if s == 65535 SafeRPM:
    return 1
  return 2
"""
  t.frozen "an attribute bracket is still an attribute"

  # A bare marker is a RESERVED WORD now, so it cannot be an ordinary name.
  t.src """
fn main() -> int:
  let sealed = 1
  return sealed
"""
  t.badCheck "a reserved marker cannot be a variable name", "TK-PA08"

  # 5b. The capitalization half of the same ruling. Enforced at DECLARATION, so
  # the error lands where the name is chosen. The corpus already followed this
  # everywhere — one mixin in example 04 was the only violation.
  t.src """
type box[T]:
  v: T

fn main() -> int:
  return 0
"""
  t.badCheck "a lowercase type name is rejected", "must be Capitalized"

  t.src """
object dog:
  name: str

fn main() -> int:
  return 0
"""
  t.badCheck "a lowercase object name is rejected", "must be Capitalized"

  t.src """
mixin helpers:
  fn double({self: Self}) -> int:
    return 1

fn main() -> int:
  return 0
"""
  t.badCheck "a lowercase mixin name is rejected", "must be Capitalized"

  # Primitives stay lowercase — they are a closed set, not user declarations.
  t.src """
type Box[T]:
  v: T

fn take({b: Box[u8]}) -> int:
  return 0

fn main() -> int:
  return 0
"""
  t.okCheck "a primitive is still a legal type argument"

  # 7. Block-bodied match arms indent correctly. Was blocking example 20: the
  # arm emitter hardcoded `"  of "` and `"\n    "` as if the case sat at column
  # 0, while a block body self-indents from ctx.indent.
  # 7b. ...and a tail match whose arms RETURN is not re-wrapped: injectTailReturn
  # assumed a trailing match always had value arms, so it emitted
  # `return (case ...)` over branches that never yield a value.
  t.src """
type Light:
  | Red
  | Green

fn describe({l: Light}) -> int:
  match l:
    Red:
      let a = 1
      return a
    Green:
      let b = 2
      return b

fn main() -> int:
  return {l: Light.Green} describe
"""
  t.quietly: t.frozen "block-bodied match arms indent correctly"
  t.bugFixed "block-bodied match arms indent correctly"
  t.quietly: t.frozen "tail match with returning arms is not double-wrapped"
  t.bugFixed "tail match with returning arms is not double-wrapped"

  # 8. `.fn {args}` on an UNDECLARED fn emitted a bare field access —
  # `buf.copyFrom {data}` became `self.buf.copyFrom`, dropping the argument
  # entirely. Ruling 2026-07-23: a brace after `.name` is ALWAYS a call, so an
  # undeclared callee is a clean checker error, not a silent field read.
  t.src """
actor Driver [queue: 8]:
  buf: Seq[u8] = []

  on send({data: Seq[u8]}) -> void:
    buf.copyFrom {data}

fn main() -> int:
  return 0
"""
  t.quietly: t.badCheck "", "copyFrom"
  t.bugFixed "'.fn {args}' on an undeclared fn is reported, not silently a field read"

  # 9. An early-return guard narrows a result. The checker recognised only
  # `if r.ok:`. `if not r.ok: return` proves presence for everything after it
  # just as well, and is the flat form the spec itself uses (7.2's pool
  # example) — but reading .value after it was rejected. Affects !T and ?T alike.
  t.src """
fn readIt({n: int}) -> !{v: int} [io]:
  return {v: n}

fn main() -> int [io]:
  let r = {n: 5} readIt
  if not r.ok:
    return 0
  return r.value.v
"""
  t.quietly: t.frozen "early-return guard narrows a result"
  t.bugFixed "early-return guard narrows a result"

  # 10. `elif` was lexed but never parsed. tkElif was in the lexer's keyword
  # table from the start, but parseExpr's if-branch only looked for tkElse, so a
  # natural `elif` chain died with "Expected expression but got: tkElif". Found
  # by the rosetta corpus, where two independent authors reached for elif
  # writing ordinary grading/guard code. Fix: `elif C: B` parses as
  # `else: (if C: B)` — pure sugar, so no AST/checker/codegen change was needed.
  t.src """
fn classify({n: int}) -> int:
  if n < 0:
    return 0
  elif n == 0:
    return 1
  elif n < 10:
    return 2
  else:
    return 3

fn main() -> int:
  return {n: 5} classify
"""
  t.quietly: t.frozen "elif chains parse"
  t.bugFixed "elif chains parse"

  # 11. An overflow attribute implies `distinct` on the Nim backend but not on
  # Odin. codegen.nim's genAliasType treats distinct/saturating/wrapping/trapping
  # alike — the ATTRIBUTE is what changes behaviour, and it is meaningless on a
  # bare alias. codegen_odin.nim's genAliasType matches only "distinct", so
  # `u16 [saturating]` emits `SafeRPM :: u16`: a plain alias, freely mixable with
  # any other u16, where Nim gives a type the compiler keeps separate.
  # The clamping itself is right on both (the clamp is emitted either way); what
  # Odin loses is the type distinction.
  t.src """
type SafeRPM = u16 [saturating]

fn main() -> int:
  let s = 70000 SafeRPM
  return 0
"""
  t.quietly: t.emitsOdin "", "SafeRPM :: distinct u16"
  t.bugFixed "an overflow attribute implies distinct on the Odin backend too"

  # 12. `on select` actors emit Odin that does not compile. genActor collects
  # message variants from `h.kind == dkFn` only, but an `on select` arm is not a
  # dkFn, so enumVariants comes back EMPTY and the no-handler fallback fires:
  # no message enum, no mailbox, no handleMsg, and a drain that is a bare
  # `for { coroYield() }` spin. Meanwhile the send sites still emit calls to
  # sendAdd_<Actor>, which nothing defines — `odin build` fails with
  # "Undeclared name: sendAdd_tuck_type_Accumulator".
  #
  # The Nim backend handles this: collectHandlers walks BOTH `on <name>` blocks
  # and `on select` arms. 27-actor-select is absent from odin_backend.sh's
  # odin_compile list, which is why this never surfaced there.
  t.src """
actor Accumulator [queue: 64]:
  total: int = 0

  on select:
    | add -> {n: int}:  total += n

fn main() -> int:
  Accumulator send add {n: 1}
  return 0
"""
  t.quietly: t.emitsOdin "", "sendAdd_tuckˑactorˑAccumulator :: proc"
  t.bugFixed "an 'on select' actor emits its send procs on the Odin backend"

  # 13. A `-> void` task could not be fire-and-forget. The spawn wrapper always
  # emitted `discard <call>`, so a task returning nothing produced
  # `discard tuck_fn_fire()` over a void proc — "expression has no type (or is
  # ambiguous)". The most natural fire-and-forget task was the one shape that
  # did not compile; found while writing the std/net example, which had to give
  # its tasks a `{n: int}` return they did not want.
  t.src """
import scheduler

actor Sink [queue: 8]:
  hits: int = 0
  on ping({n: int}):
    hits += n

task fire() -> void [io]:
  Sink send ping {n: 5}
  return

fn done() -> bool:
  return Sink.hits == 5

fn main() -> int [io]:
  {} fire
  Sink.waitUntil {pred: :done}
  {} scheduler::stop
  return Sink.hits
"""
  t.quietly: t.frozen "a -> void task can be fire-and-forget"
  t.bugFixed "a -> void task can be fire-and-forget"

  # 14. FIXED 2026-08-14, but NOT as this entry originally demanded — the
  # ruling it was pinned against was re-ruled instead.
  #
  # The bug: `{fields} TypeName` construction never checked the supplied field
  # set against the DECLARED fields, so a missing field became whatever the
  # backend zero-inits. Pinned against the 2026-07-09 ruling "types with
  # fields require every field at construction".
  #
  # Enforcing that literally would have rejected the builder pattern —
  # construct partial, fill by chain, then read — which works and is worth
  # keeping. So construction stays legal and the UNSUPPLIED FIELD carries a
  # compile-time `<uninit>` marker instead: reading it is the error, assigning
  # it clears it, never reading it is fine. See ROADMAP.md (RE-RULED) and
  # tests/suites/uninit.nim for the full rule set.
  #
  # The original snippet — `{} Config` with the field never read — is now
  # CORRECT and compiles. The assertion moved to the read, which is where the
  # defect always actually bit.
  t.src """
type Config:
  port: int
  timeout: int

fn main() -> int:
  let c = {} Config
  return c.timeout
"""
  t.quietly: t.badCheck "reading a field the construction skipped is rejected", "uninit"
  t.bugFixed "reading a field the construction skipped is rejected"

  # 15. FIXED. An `on select` arm shape the emitter did not recognise silently
  # compiled to a no-op `discard` — the entire handler body dropped, with NO
  # compile error, NO warning, not even a PENDING report entry. codegen's
  # select lowering handled only a plain `read <fd>` / `timeout <ms>` pair;
  # anything else (including this program, close to spec §9.3's OWN worked
  # example) fell through to a bare `discard` with a code comment as the only
  # trace. A program that looks correct, compiles clean and does nothing at
  # the deadline is the worst outcome available.
  #
  # Two defects sat here and only ONE is fixed. Typed select sources
  # (`timeout.5s`) remain unlowered — that is G3, an unbuilt feature, and
  # being unbuilt is acceptable. The SILENCE was the bug, and it is gone: the
  # CHECKER now refuses any arm the backends cannot lower
  # (typecheck.nim failIfUnlowerableArm), so `tuck ch` reports it rather than
  # the user discovering it at runtime.
  #
  # Rejection lives in the checker, not codegen, for two reasons: codegen has
  # no failure path at all (by the time you reach it the program is supposed
  # to be valid), and an error raised there would never surface from `tuck ch`
  # — the user would still see OK, then get a surprise one stage later.
  #
  # The string compares that caused it are gone too. The parser concatenates a
  # dotted source into one opaque string, so `arm.source == "timeout"` never
  # matched `timeout.5s`. Arms are now classified once into SelectSourceKind
  # (ast_query.sourceKind) and matched EXHAUSTIVELY, so a new source kind
  # cannot be added without deciding whether it can be lowered.
  #
  # The assertion is badCheck, not omits: the program no longer reaches
  # emission at all, which is the point.
  t.src """
task handleConn({conn: int}) -> void:
  on select:
    | timeout.5s -> {}: {"x"} echo

fn main() -> int:
  return 0
"""
  t.quietly: t.badCheck "an unrecognised 'on select' arm does not silently discard its body", "not yet lowered|unsupported .on select"
  t.bugFixed "an unrecognised 'on select' arm does not silently discard its body"

  # 16. FIXED. `alias(...)` never checked its RESULT for field-name
  # collisions: `ext alias(trackId -> title, category -> title)` (two sources
  # renamed to the SAME target) type-checked clean AND emitted a Nim tuple
  # with 'title' written twice, which `nim check` rejects outright ("field
  # initialized twice") — a diagnostic about generated code the user never
  # wrote.
  #
  # The guard already existed: failIfDuplicateField, used by asMergeCall
  # twenty lines below asAliasCall — and defined AFTER it, so alias could not
  # see it without a forward declaration. That ordering accident is the most
  # likely reason it was never applied. Fix: the guard moved above both, took
  # `op`/`source` params so each caller keeps an accurate message, and every
  # path that BUILDS a field set now routes additions through it. `+`
  # composition keeps its own failIfComposedCollision (spec §2.5).
  #
  # The message says "duplicate", not "collides": this pin's pattern is
  # /twice|collis|already|duplicate/, and "collides" matches NONE of those —
  # `collis` is a prefix of "collision", not of "collides". Merge's old
  # wording had the same hole and was never caught because no pin ran against
  # it.
  t.src """
fn main() -> int:
  let ext = {trackId: 42, category: 7}
  let normalized = ext alias(trackId -> title, category -> title)
  return 0
"""
  t.quietly: t.badCheck "alias() rejects two renamed fields colliding on the same target name", "twice|collis|already|duplicate"
  t.bugFixed "alias() rejects two renamed fields colliding on the same target name"

  # 17. A QUALIFIED mutator in a `..` chain emits garbage. `cfg ..mod::fn`
  # drops the call entirely and applies the NEXT chain step to the function
  # instead of the receiver:
  #
  #     cfg ..bigmod::withDefaults ..f1 {60}   ->   tuck_fn_withDefaults.f1 = 60
  #
  # The unqualified form (`cfg ..withDefaults`, which works because imported
  # fns are visible unqualified) lowers correctly to
  # `cfg = tuck_fn_withDefaults(cfg)`, so this is specific to the `mod::fn`
  # spelling in chain-step position. It fails loudly one stage later — Nim
  # rejects a field assignment on a proc — but `tuck ch` reports nothing, so
  # the diagnostic the user sees is about emitted code they never wrote,
  # which is exactly what the checker exists to prevent.
  #
  # Either fix is acceptable: lower it like the unqualified form, or reject a
  # qualified name in chain-step position at check time. Whichever lands,
  # flip this marker and point the assertion at the behaviour chosen.
  t.src """
import bigmod

fn main() -> int:
  var cfg = {f0: 1, f1: 2} Big
  cfg ..bigmod::withDefaults ..f1 {60}
  return cfg.f0
"""
  t.addFile("bigmod.tuck", """type Big:
  f0: int
  f1: int

fn withDefaults({self: Big}) -> Big:
  var s = self
  s ..f0 {80}
  return s
""")
  t.quietly: t.omits "a qualified mutator in a chain does not emit a field-set on the function", "tuckˑfnˑwithDefaults\\.f"
  t.bugFixed "a qualified mutator in a chain does not emit a field-set on the function"
  # FIXED 2026-09-12, exactly where the entry said it had to be — parse time.
  # `..mod::fn` was parsed as a `..` step whose target was the bare `mod`,
  # after which the chain loop saw `::` and handed chainQualified the WHOLE
  # CHAIN. That failed its `exkVar` test, so the module name became "" and it
  # returned a fresh node, discarding the receiver. The `::` belongs to the
  # step's target, so chainMutation reads it there; chainQualified now
  # refuses a non-name left side instead of rebuilding from an empty module.
  t.emits "...it calls the qualified mutator and threads the receiver",
          r"bigmod\.tuckˑfnˑwithDefaults\(tuckˑvˑcfg\)"

  # 18. FIXED. Odin: an imported TYPE was emitted unqualified, so it did not
  # resolve. The emitter qualified an imported FN correctly
  # (`bigmod.tuck_fn_withDefaults(cfg)`) but wrote the type from the same module
  # bare — `cfg := tuck_type_Big{...}` — and Odin answered `Undeclared name:
  # tuck_type_Big`, so any program whose type came from another module failed to
  # build on that backend.
  #
  # Nim is unaffected: its own `import` brings the name into scope
  # unqualified, which is exactly the assumption baked into the shared
  # emitter path. Odin's `import bigmod "./mod_bigmod"` does not, so the
  # package name has to be written.
  #
  # Root cause: a construction reaches text through `e.callee.name` in
  # genRecordCtor -> genericCtorName, which never passed through odinType and
  # so never met importedTypeQualifier. Fix: qualify the base name there.
  #
  # This ALSO restored the missing `import bigmod "./mod_bigmod"` line, which
  # was absent entirely. Import emission is gated on a substring search for
  # `pkg & "."` over the generated body (codegen_odin.nim ~2394), so the
  # missing qualification suppressed the import as well — one fault, two
  # symptoms. Verified with a real `odin build`, not just this text
  # assertion: before, `Undeclared name: tuck_type_Big`; after, it compiles, links
  # and runs.
  t.src """
import bigmod

fn main() -> int:
  var cfg = {f0: 1} Big
  return cfg.f0
"""
  t.addFile("bigmod.tuck", """type Big:
  f0: int
""")
  t.quietly: t.emitsOdin "an imported type is qualified with its package on Odin", "bigmod\\.tuckˑtypeˑBig"
  t.bugFixed "an imported type is qualified with its package on Odin"

  # 19. A fn could write through its own parameter to the CALLER's record.
  # The checker bound every param mutable ("`set` functions legitimately use
  # `..` on them" — for a `set` prefix that was never implemented and has
  # since been dropped), so codegen emitted `var T` for record params. In Nim
  # `var` on a PARAMETER is not write permission, it is a by-reference pass,
  # so this returned 70 instead of 100:
  #
  #   fn afterFee({acct: Account, fee: int}) -> int:
  #     acct ..balance {acct.balance - fee}   # spends the caller's money
  #
  # It was also a backend divergence: codegen_odin.nim always passed records
  # by value, so Odin rejected the same program outright ("Cannot assign to
  # 'acct.balance' which is a procedure parameter") while Nim silently
  # miscomputed. Ruling 2026-08-12: a parameter is an immutable binding of a
  # value (spec §7.1); `self` in an object member and an actor's own fields
  # stay mutable, because those are state the callee owns.
  #
  # Fixed by giving Binding an `isParam` flag, rejecting `..` on it with
  # TK-TY15, and dropping `var` from emitted record params. Free at the
  # machine level: the emitted C signature is byte-identical either way
  # (both `Big*`). tests/suites/value_semantics.nim holds the full guarantee.
  t.src """
type Account:
  balance: int

fn afterFee({acct: Account, fee: int}) -> int:
  acct ..balance {acct.balance - fee}
  return acct.balance

fn main() -> int:
  var savings = {balance: 100} Account
  let preview = {acct: savings, fee: 30} afterFee
  return savings.balance
"""
  t.quietly: t.badCheck "a fn cannot mutate its caller's record through a parameter", "TK-TY15"
  t.bugFixed "a fn cannot mutate its caller's record through a parameter"

  # A task body is LOWERED like any other body.
  # Found 2026-08-15 while removing `else: discard`. lowerModule walked
  # `allFns()` and top-level `dkExpr` and nothing else — but a task keeps its
  # body in `fnBody`, an Expr rather than a member Decl, so `allFns` (which
  # reaches nested fns via `members()`) never sees it. Every lowering therefore
  # skipped task bodies: a registry raise inside a task kept its pre-lowering
  # shape and emitted `LowMemory(tuck_AppEvents.raise)(42)`, which is not valid
  # Nim. In a plain fn the same line lowered to `raise_tuck_AppEvents_LowMemory`.
  #
  # rewriteModule had already hit this and walks dkTask separately; its comment
  # named lowerModule as having the same gap, and it stayed open. Fixed by
  # giving lowerModule the same third loop.
  t.src """
registry AppEvents:
  | LowMemory({remaining: u32})

task monitor():
  AppEvents.raise LowMemory {remaining: 42}

on AppEvents.LowMemory({remaining: u32}):
  let left = remaining

fn main() -> int:
  return 0
"""
  # The literal is the event field's width, `42'u32`: a raise payload takes
  # its event's field types (A93).
  t.quietly: t.emits("a registry raise in a task body is lowered",
                     r"raise_tuckˑregistryˑAppEvents_LowMemory\(42'u32\)")
  t.bugFixed "a registry raise in a task body is lowered"

  # A PAYLOAD-FREE registry raise emitted swapped, nonsensical code.
  # Found 2026-09-01 chasing example 20: `Registry.raise Event` (no
  # payload) parses to a DIFFERENT, single-level exkCall shape than
  # `Registry.raise Event {payload}` does (the shape the fix above
  # already covered) — flattenRegistryRaise's guard only ever matched the
  # with-payload shape, so a payload-free raise fell through untouched and
  # codegen read the event name as the CALLEE and `Registry.raise` as its
  # one argument: `PlaybackStarted(tuck_SystemEvents.raise)`. Nim's own
  # `discard` keyword-coincidence trick that masked other bugs this
  # session did NOT apply here — this one was broken on all three
  # backends identically, since lowering is shared.
  t.src """
registry Sys:
  | Started

on Sys.Started():
  discard

fn main() -> int:
  Sys.raise Started
  return 0
"""
  t.quietly: t.emits("a payload-free registry raise is lowered",
                     r"raise_tuckˑregistryˑSys_Started\(\)")
  t.bugFixed "a payload-free registry raise is lowered"

  # FIELD ACCESS ON A PRIMITIVE IS CHECKED.
  #
  # `s.wibble` on a str typechecks clean and becomes <unknown>. The cause is
  # in missingFieldMessage: it declines to report when the receiver has no
  # declared fields ("anything else falls through to gradual typing"), which
  # is deliberate for SUM types but means every primitive receiver accepts
  # every name.
  #
  # Found 2026-08-29 while investigating why `s.len` types as <unknown>.
  # That turned out not to be about `len` at all: `len` is declared NOWHERE
  # — not in std/str.tuck, not in std/seq.tuck, not in the runtime — so it
  # has been resolving by luck in whichever backend spells it the same way.
  # The Nim backend emits `.len` and lets NIM's len answer; the D backend had
  # to hardcode the type because it could not.
  #
  # The fix is two steps and neither is small: declare `len` in std (which
  # collides — `len` in both seq and str is ambiguous the moment a program
  # imports both, and `Seq[T]` did not bind against `Seq[int]` in the
  # attempt), and then make this rejection real.
  t.src """
fn main() -> int:
  let s = "abcd"
  let n = s.wibble
  return 0
"""
  t.quietly: t.badCheck("field access on a primitive is rejected",
                        "TK-TY")
  t.bugFixed "field access on a primitive is rejected"

  # N. A bare `return` inside a `?T`/`!?T`-returning fn read back as PRESENT
  # with zero-valued fields, not absent. `TuckStatus`'s first variant is
  # `tsOk`, so a Nim proc falling through a bare `return` defaulted its
  # zero-valued `TuckResult` to `status: tsOk`. `tnone[T]()` existed for
  # exactly this and no codegen path ever emitted it — silently wrong output,
  # no error, no crash. Found 2026-09-04 by the stdlib-project dogfooding
  # pass. FIXED 2026-09-04: `genReturn` (all three backends) now emits
  # `tnone[T]()` for a bare return when the declared return type is `?T`/
  # `!?T` — tracked separately from plain `retWrapped`, which a bare `!T`
  # (no absence, only Ok/Err) also sets and must keep meaning "return
  # success with a zero value".
  t.src """
fn find({n: int}) -> ?int:
  if n > 0:
    return n
  return

fn main() -> int:
  let r = {n: -1} find
  if r.ok:
    return 1
  return 0
"""
  t.quietly: t.runs("a bare return in a ?T fn reads back as absent, not present", 0)
  t.bugFixed "a bare return in a ?T fn reads back as absent, not present"

  # N+1. `match`-narrowed field access on a payload sum read the FIRST
  # declared variant's storage, not the matched arm's — `v.field` inside
  # EVERY arm of `match v: A: ... B: ...` emitted `v.a.field` regardless of
  # which arm matched, because `variantOwningField` picks whichever variant
  # declares that field name first with no notion of "which arm is this".
  # Typechecks clean, crashes at runtime the moment the wrong variant's tag
  # doesn't match: Nim's `FieldDefect`. Found 2026-09-04 by the
  # stdlib-project dogfooding pass. FIXED 2026-09-04: codegen now tracks,
  # per match arm, which variant the subject is narrowed to (keyed by the
  # subject's own emitted text, so `match r.value:` narrows as well as
  # `match v:`) and consults that before falling back to the first-match
  # scan. All three backends (Nim keyed by matchNarrowed; Odin already got
  # this right via its per-case `switch v in value` union bind; D given the
  # same fix as Nim).
  t.src """
import console

type V:
  | A {field: str}
  | B {field: str}

fn describe({v: V}) -> str:
  match v:
    A: return v.field
    B: return v.field

fn main() -> int:
  var b = V.B {field: "bee"}
  let line2 = {v: b} describe
  {text: line2} printLine
  return 0
"""
  t.quietly: t.outputs("a match arm reads its OWN variant's field, not the first declared one",
                        "bee")
  t.bugFixed "a match arm reads its OWN variant's field, not the first declared one"

  # N+2. Bare `Type.Variant {payload}` sum construction silently dropped
  # every field: `genFieldAccess`'s "bare Type.Variant" branch called
  # `sumVariantCtor(..., nil)` unconditionally, discarding `e.dotArg` — the
  # `{payload}` a caller actually wrote. Found alongside N+1 while
  # reproducing it (the SAME source above prints an empty line without this
  # fix, since `V.B {field: "bee"}` built a fieldless `B` regardless of the
  # match-narrowing fix). FIXED 2026-09-04: pass `e.dotArg` through instead
  # of `nil` in all three backends (`sumVariantCtor`/`dSumVariantCtor` all
  # had the same bug at this call site).
  t.quietly: t.omits("bare variant construction is not built fieldless",
                     "tuckˑtypeˑV\\(kind: B\\)\\)")
  t.bugFixed "bare variant construction is not built fieldless"

  # O. `xs[i]` is GRAMMAR, so it must work with no `import seq` — it used to
  # resolve to a qualified `seq::at`, which typechecked as <unknown> (no
  # signature in scope to look up) and then emitted `seq_at`, an identifier
  # that exists nowhere. Now it lowers to the reserved runtime intrinsics
  # tuckAt/tuckSetAt, which every emitted file already links via tuck_rt —
  # no import, no module qualification, no collision with a user's own `at`.
  # Found 2026-09-04 by the stdlib-project dogfooding pass (sudoku-solver).
  t.src """
import console
import str

fn main() -> void [io]:
  var xs = [1, 2, 3]
  xs[0] = 99
  {text: xs[0].toStr} printLine
"""
  t.quietly: t.outputs("bracket indexing needs no 'import seq'", "99\n")
  t.bugFixed "bracket indexing needs no 'import seq'"
  t.emits "...and lowers to the reserved intrinsic, not a qualified seq call",
          r"tuckSetAt\(tuckˑvˑxs, 0, 99\)"
  t.omits "...so no seq_at identifier is ever emitted", "seq_at"

  # P. `distinct X = f32/f64` could not build on the Nim backend at all:
  # genAliasType borrowed `div`/`mod` for EVERY distinct type, and Nim has
  # neither for floats, so the type failed to compile the moment it was
  # declared. That blocked LANGUAGE-OVERVIEW's own recommended unit-safety
  # pattern (distinct Miles = f64, mirroring std/time's u32 durations) for
  # every non-integer unit. Found 2026-09-04 (math-toolkit-cli).
  t.src """
import console

distinct Miles = f64

fn asMiles(value: f64) -> Miles:
  value Miles

fn main() -> void [io]:
  let d = 12.5 asMiles
  {text: "ok"} printLine
"""
  t.quietly: t.outputs("a distinct over a float base builds", "ok\n")
  t.bugFixed "a distinct over a float base builds"
  t.omits "...and borrows no integer div for it", r"`div`\*\(a, b: tuckˑtypeˑMiles\)"
  t.emits "...while still borrowing the ops floats do have", r"`\+`\*\(a, b: tuckˑtypeˑMiles\)"

  # Q. An UNQUALIFIED call to a runtime-backed extern collided with Nim's
  # own auto-exported proc of the same name: `import fs` + `{path: ...}
  # readFile` typechecked clean, then failed the Nim compile with "ambiguous
  # call; both syncio.readFile and tuck_rt.readFile match" — a name the
  # author never wrote and cannot see. Runtime externs now emit qualified
  # (tuck_rt.name), which is what Odin and D already did with rt.name.
  # Found 2026-09-04 (diff-patch).
  t.src """
import fs
import console

fn main() -> void [io]:
  let w = {path: "/tmp/tuck-rtextern.txt", content: "hi"} writeFile
  if w.ok:
    let r = {path: "/tmp/tuck-rtextern.txt"} readFile
    if r.ok:
      {text: r.value.content} printLine
"""
  t.quietly: t.outputs("an unqualified runtime extern does not collide with Nim's own", "hi\n")
  t.bugFixed "an unqualified runtime extern does not collide with Nim's own"
  t.emits "...because runtime externs emit qualified", r"tuck_rt\.readFile\("
  t.emits "...writeFile too, the other name Nim auto-exports", r"tuck_rt\.writeFile\("

  # R. `const b = a + 1` — a const naming ANOTHER const — was rejected as
  # "not a pure compile-time expression", though LANGUAGE-OVERVIEW §1's own
  # definition of pure excludes only [io] calls and record construction.
  # constCheck simply had no exkVar case, so any bare name fell to the
  # blanket rejection. Found 2026-09-04 (diff-patch).
  t.src """
import console
import str

const a = 8
const b = a + 1

fn main() -> void [io]:
  {text: b.toStr} printLine
"""
  t.quietly: t.outputs("a const may name another const", "9\n")
  t.bugFixed "a const may name another const"

  # ...but a name that is NOT a const still has no compile-time value.
  t.src """
fn f({x: int}) -> int:
  return x

const bad = x + 1

fn main() -> int:
  return 0
"""
  t.badCheck "a const naming a non-const is still rejected, by name",
             "names 'x', which is not a const"

  # S. A fallible call used as an implicit tail-return DOUBLE-WRAPPED when the
  # enclosing fn already returns that same !T: genWrappedReturn wrapped
  # unconditionally, building TuckResult[TuckResult[tuple[]]]. Typechecked
  # clean, failed the Nim compile. A value whose own type is already the
  # carrier is a pass-through. Found 2026-09-04 (git-lite).
  t.src """
import fs
import console

fn save({path: str, body: str}) -> !void [io, error: FsError]:
  return {path: path, content: body} writeFile

fn main() -> void [io]:
  let ok = {path: "/tmp/tuck-tailret.txt", body: "hi"} save
  if ok.ok:
    {text: "wrote"} printLine
  let bad = {path: "/nonexistent-dir-xyz/f.txt", body: "hi"} save
  if not bad.ok:
    {text: "failure propagated"} printLine
"""
  t.quietly: t.outputs("a fallible tail-return is not double-wrapped",
                       "wrote\nfailure propagated\n")
  t.bugFixed "a fallible tail-return is not double-wrapped"
  t.omits "...and the pass-through is not re-wrapped in tok",
          r"tok\(tuck_rt\.writeFile"

  # T. `xs[i].field = v` assigned into a COPY. The read path resolves a
  # bracket to tuckAt(), which returns by value, so an assignment target
  # built on one emitted `tuckAt(xs, 0).done = true` — rejected by the
  # backend ("cannot be assigned to") after the checker passed it clean.
  # An assignment TARGET now addresses the element directly. Found
  # 2026-09-06 grilling todo-cli; all three backends had it.
  t.src """
import seq
import console
import str

type Task:
  title: str
  done: bool

fn main() -> void [io]:
  var tasks = [{title: "a", done: false} Task, {title: "b", done: false} Task]
  tasks[0].done = true
  {text: tasks[0].done.toStr} printLine
"""
  t.quietly: t.outputs("an indexed element's field can be assigned", "true\n")
  t.bugFixed "an indexed element's field can be assigned"
  t.emits "...addressing the element, not a tuckAt copy", r"tuckˑvˑtasks\[0\]\.done = true"

  # U. A wildcard match arm emitted `of _:` on the Nim backend. `_` is Nim's
  # ignore-identifier and illegal as a branch label, so the catch-all failed
  # to compile after typechecking clean. Odin and D already emitted their
  # `default:`. Found 2026-09-06 grilling todo-cli.
  t.src """
type P:
  | A
  | B

fn main() -> int:
  let p = P.A
  var n = 0
  match p:
    A: n = 1
    _: discard
  return n
"""
  t.quietly: t.runs("a wildcard match arm is the catch-all", 1)
  t.bugFixed "a wildcard match arm is the catch-all"
  t.emits "...emitted as else, not `of _`", r"else:"
  t.omits "...so no `of _` branch label is emitted", r"of _:"

  # 12. An attribute name as a fn or parameter name. TK-PA08's text used to
  # promise these words were "reserved only inside brackets, so usable as
  # fields, parameters and function names", and this entry stood open
  # because the compiler disagreed. Trying it (2026-09-27) showed why the
  # compiler was right: a name read bare can land in brackets, and
  # `xs[stack]` then parsed as an attribute and dropped the index. RULED
  # (R4, 2026-09-27): attribute words are reserved words — refused as a
  # parameter, local, fn, member or handler name with TK-PA08, and since
  # 2026-09-28 as a field too. The text of TK-PA08 now says so.
  t.src """
fn priority({x: int}) -> int:
  return x

fn main() -> int:
  return 0
"""
  t.badCheck "an attribute word is refused as a fn name", "TK-PA08"
  t.src """
fn f({stack: int}) -> int:
  return stack

fn main() -> int:
  return {stack: 1} f
"""
  t.badCheck "...and as a parameter name", "TK-PA08"

  # 13. A fn that declares no return type still accepts `return x`, and the
  # emitted Nim is `proc tuck_fn_f*(x: int): void = return x`, which nim rejects
  # with "no return type declared". `tuck ch` says OK, so the gap reaches
  # codegen. Correct either way: whether omitting `->` should be rejected
  # outright or should mean void, returning a VALUE from such a fn is wrong.
  # Found 2026-09-12 checking TUTORIAL.md's "must declare a return type".
  # FIXED 2026-09-27 (TK-TY32); what omitting `->` means is still #5's ruling.
  t.src """
fn f({x: int}):
  return x

fn main() -> int:
  return 0
"""
  t.quietly: t.badCheck "a value returned from a fn with no return type is rejected", "return"
  t.bugFixed "a value returned from a fn with no return type is rejected"

  # #5 RULED 2026-09-27: omitting `->` means `-> void`. The body is
  # statements, a call to it is a statement, and its result — type `void`,
  # the same type `-> void` gives (it answered `unit` before the ruling) —
  # is not a value anything can use.
  t.src """
fn bump({n: int}):
  let m = n + 1

fn main() -> int:
  {n: 1} bump
  return 3
"""
  t.hostRuns "a fn with no `->` is a void fn, on every backend", 3
  t.src """
fn bump({n: int}):
  let m = n + 1

fn main() -> int:
  let x = {n: 1} bump
  return x
"""
  t.badCheck "...and its call answers `void`, exactly as `-> void` does", "got void"

  # 14. Register access permissions are enforced in one direction only.
  # FIXED 2026-09-27 (#6): an assignment target is held to the write rule.
  # Reading a `[write]` field is TK-RE02, as tuck-spec 8.1 says; WRITING a
  # `[read]` field is accepted, and the emitted Nim is
  # `tuck_RCC_HSIRDY_get() = true` — nim answers "cannot be assigned to",
  # because a read-only field emits no setter. Found 2026-09-12 checking the
  # spec's claim that both directions are compile errors.
  t.src """
register RCC at 0x40021000:
  HSION:  bit 0
  HSIRDY: bit 1     [read]

fn main() -> int:
  RCC.HSIRDY = true
  return 0
"""
  t.quietly: t.badCheck "writing a [read] register field is rejected", "read"
  t.bugFixed "writing a [read] register field is rejected"

  # 15. Group conformance resolved the required provider BY NAME and took the
  # last registered, ignoring the receiver — so with two providers in play,
  # whichever came first was checked against the other one's `self` and
  # reported as not conforming. Issue #38.
  #
  # TWO MODULES, not two decls in one. A group takes FREE fns (an object's own
  # member is the interface/satisfies mechanism, pinned below), and two free
  # fns of one name in a single module is a Structure Error — "every top-level
  # name is declared once". So the multi-provider case is by construction the
  # cross-module one, which is also the stdlib's shape: a module per
  # implementation.
  #
  # FIXED 2026-10-12. The blocker was no longer conformance SELECTION. It was
  # that the bounded verb's own body calls `reads` unqualified, and two imports exporting that
  # name trip the ambiguous-import rule before group dispatch is consulted:
  #
  #   Type Error: 'reads' is exported by 2 imports (sensa, sensb) —
  #               call it as 'sensa::reads' to say which
  #
  # Qualifying is exactly what the verb must not do — it has to reach whichever
  # provider matches T. requirementKey's own doc comment anticipates the
  # situation ("a program may import two implementations of the same
  # contract"); the call site simply never asks it.
  t.src """
import sensa
import sensb

group Sensing:
  fn reads({self: Self}) -> int

fn one[T: Sensing]({x: T}) -> int:
  return {self: x} reads

fn main() -> int:
  let p = {a: 1} A
  let q = {b: 1} B
  return ({x: p} one) + ({x: q} one)
"""
  t.addFile("sensa.tuck", """public:
  A
  reads

type A:
  a: u8

fn reads({self: A}) -> int:
  return 1
""")
  t.addFile("sensb.tuck", """public:
  B
  reads

type B:
  b: u8

fn reads({self: B}) -> int:
  return 20
""")
  t.quietly: t.hostRuns("a group bound picks the provider of the RECEIVER's type", 21)
  t.bugFixed "a group bound picks the provider of the RECEIVER's type"

  # A type providing nothing at all is still refused — selection by receiver
  # must not turn a genuine non-conformance into silence.
  t.src """
group Sensing:
  fn reads({self: Self}) -> int

type A:
  a: u8

type C:
  c: u8

fn reads({self: A}) -> int:
  return 1

fn one[T: Sensing]({x: T}) -> int:
  return {self: x} reads

fn main() -> int:
  let r = {c: 3} C
  return {x: r} one
"""
  t.badCheck "...and a type providing nothing is still refused",
             "Conformance\\ Error"

  # 16. On NIM ONLY, an assignment to a register field lowers to the GETTER:
  # `R.W = true` emits `tuck_R_W_get() = true`, which nim answers with
  # "cannot be assigned to". The setter is emitted correctly right above it
  # and simply never called. Odin and D both emit `tuck_R_W_set(true)` from
  # the same source, so this is one backend's lowering, not the checker.
  #
  # The `..` chain form is fine on every backend — `R ..W {true}` emits the
  # setter — which is why the corpus never caught it: examples/20 uses the
  # chain form throughout.
  t.src """
register R at 0x40011000:
  W: bit 0 [read, write]

fn plain() -> void:
  R.W = true
  return

fn main() -> int:
  {} plain
  return 0
"""
  t.hostBuilds "a register field assignment emits the setter"
  t.bugFixed "a register field assignment emits the setter"

  # 17. FIXED 2026-09-25 (#40, ROADMAP M4.4: interface calls lowered). On
  # ODIN ONLY, the dispatch closure for an interface method was typed
  # `-> int` regardless of what the method returns, so any interface method
  # returning an enum (or anything else non-int) failed to compile:
  #   Cannot assign value '(proc(v: Detector) -> int)(d)' of type 'int'
  #   to 'tuck_type_Demand' in return statement
  # Nim and D build the same source. Odin has no switch expression, so its
  # dispatch is wrapped in a closure (docs/interfaces.md) — the closure's
  # return type is what is wrong.
  t.src """
type Demand:
  | quiet
  | busy

interface Detector:
  fn reads({self: Self}) -> Demand

object Loop:
  satisfies Detector
  lane: u8
  fn reads({self: Loop}) -> Demand:
    return Demand.busy

fn poll({d: Detector}) -> Demand:
  return d.reads

fn main() -> int:
  let l = {lane: 1} Loop
  let d = {d: l} poll
  match d:
    quiet: return 0
    busy: return 1
"""
  t.quietly: t.hostBuilds "an interface method may return an enum"
  t.bugFixed "an interface method may return an enum"

  # 18. An actor's message envelope carries a generated `kind` discriminator,
  # and a handler payload field of the same name lands beside it — so the
  # emitted struct declares `kind` twice and every backend refuses it:
  #   nim  "attempt to redefine: 'kind'"
  # `tuck ch` says OK. `kind` is an ordinary field name for anything carrying
  # tagged data (a NAL kind, a message kind, an event kind), so this is a
  # name a real program reaches for. Found 2026-09-13 writing an H.264
  # capture driver whose handler took `{kind: NalKind}`.
  #
  # The generated name is at codegen_decl.nim:398 (`kind*: <Actor>MsgKind`).
  # Same class as TK-PA12's host keywords — a name the author cannot see
  # colliding with one codegen owns — but for a GENERATED name, which that
  # guard does not cover.
  t.src """
type NalKind:
  | idr
  | sps

actor Pipe:
  seen: int = 0
  on nal({kind: NalKind}):
    self.seen = self.seen + 1

fn main() -> int:
  return 0
"""
  t.hostBuilds "an actor handler payload may have a field named 'kind'"
  t.bugFixed "an actor handler payload may have a field named 'kind'"

  # 19. On D ONLY, an actor's send helper constructs the message envelope
  # POSITIONALLY, so a second handler's payload lands in the first handler's
  # field. The envelope is {kind, lvl, n}; `bump {n: 2}` emits
  #   tuck_type_SinkMsg(tuck_type_SinkMsgKind.msgBump, n)
  # and dmd answers "cannot implicitly convert expression `n` of type `long`
  # to `tuck_type_Level`". Nim emits `tuck_type_SinkMsg(kind: msgBump, n: 2)` — named,
  # and correct — and Odin builds too.
  #
  # It needs TWO handlers with non-empty payloads of different types, which is
  # why examples/20 survives: its later handlers take empty payloads, so
  # positional and named agree. Found 2026-09-13 writing an H.264 driver.
  t.src """
type Level:
  | low
  | high

actor Sink:
  seen: int = 0

  on setLevel({lvl: Level}):
    self.seen = self.seen + 1

  on bump({n: int}):
    self.seen = self.seen + n

fn main() -> int:
  Sink send bump {n: 2}
  return 0
"""
  t.hostBuilds "an actor may have two handlers with different payloads"
  t.bugFixed "an actor may have two handlers with different payloads"

  # 20. `release` frees the wrong slot, and a slot leaks. The runtime matches
  # the item back to its cell BY VALUE (`pool.storage[i] == item`, all three
  # runtimes, deliberately mirrored) — but `acquire` hands out a COPY and
  # nothing ever writes a slot, so every slot holds the same zero value and
  # the scan always matches slot 0. Releasing two items frees slot 0 twice;
  # slot 1 stays occupied forever.
  #
  # Observable without leaving Tuck: acquire both slots of a count-2 pool,
  # release both, and only one comes back.
  #
  # The Nim runtime's own comment says "Compare by address within the storage
  # array" — which is what it should do and does not. Found 2026-09-13 while
  # writing an H.264 frame-buffer pool.
  t.src """
type Cell:
  n: int

pool Cells = Cell [count: 2]

fn take() -> int:
  let s = Cells.acquire
  if s.ok:
    return 1
  return 0

fn main() -> int:
  let a = Cells.acquire
  let b = Cells.acquire
  if not a.ok:
    return 9
  if not b.ok:
    return 9
  Cells.release {a.value}
  Cells.release {b.value}
  return ({} take) + ({} take)
"""
  t.runs "releasing every slot makes every slot available again", 2
  t.hostBuilds "...on every backend"
  t.bugFixed "releasing every slot makes every slot available again"

  # 21. A pool slot could not be READ or WRITTEN. `acquire` answers with a
  # handle that names the cell (which is what fixed release), but there was
  # no spelling for "the cell this handle names" — so a pool could not be a
  # DMA target, a frame buffer, or anything hardware or another task fills
  # in place, which is what a pool is FOR (issue #45).
  #
  # Ruled 2026-09-26: `read` / `write` through the handle, and `addr` for an
  # extern to fill (tests/suites/pools.nim has the rest). A cell starts ABSENT
  # (#42), so `read` is a `?T` and this guards it.
  t.src """
type Cell:
  n: int

pool Cells = Cell [count: 2]

fn main() -> int:
  let a = Cells.acquire
  if not a.ok:
    return 90
  let cell = {n: 42} Cell
  Cells.write {h: a.value, value: cell}
  let back = Cells.read {h: a.value}
  if not back.ok:
    return 91
  return back.value.n
"""
  t.quietly: t.hostRuns("a pool slot can be read and written through its handle", 42)
  t.bugFixed "a pool slot can be read and written through its handle"

  # 22. An `errors` handler body was never mangled, so calling any fn from it
  # failed to build on all three backends (issue #48). The DECLARATION was
  # renamed to `tuck_fn_record`; the call inside the handler still said `record`.
  #
  # Root cause: `dkErrors` sat in the `discard` arm of `ast_ops.childDecls`,
  # so `d.errHandler` was reached by NOTHING built on that iterator — mangle,
  # assignIds, clearIds and the checker's type-ref resolution alike. The
  # exhaustive `case` did not catch it: the kind WAS listed, it just yielded
  # nothing.
  #
  # This is spec 4.9's own example — the handler is documented as "the hook
  # for diagnostics machinery", every use of which is a call.
  #
  # The assertion RUNS and reads stdout rather than checking: the program
  # passed `tuck ch` cleanly all along and died in nim/odin/dmd, and a build
  # alone would not prove the handler's call actually happens at runtime.
  t.src """
import console

type E:
  | Boom

errors [policy: continue]:
  on unhandled({code: u32, site: str}):
    {code: code} record

fn record({code: u32}) -> void [io]:
  {text: "handler called a fn"} printLine
  return

fn mayFail({n: int}) -> !int [io, error: E]:
  if n > 0:
    return n
  return err E.Boom

fn main() -> int [io]:
  {n: -1} mayFail
  return 0
"""
  t.runs "an errors handler may call a fn", 0
  t.outputs "...and the call actually runs", "handler\\ called\\ a\\ fn"
  t.hostBuilds "...on every backend"
  t.bugFixed "an errors handler may call a fn"

  # 23. A group-bounded generic BUILDS AND RUNS when the provider is a free
  # fn — which is the form spec 5.5 actually specifies: "the compiler looks
  # for a FREE FUNCTION matching the group's required signature". Nothing
  # covered this before, on any backend, because A4 made every realistic
  # group program unreachable. It is the mechanism the whole v2 stdlib rests
  # on, so it is pinned here as a passing guard rather than left to the
  # check-only assertions in `groups`.
  t.src """
group Sensing:
  fn reads({self: Self}) -> int

object A:
  a: u8

fn reads({self: A}) -> int:
  return 7

fn one[T: Sensing]({x: T}) -> int:
  return {self: x} reads

fn main() -> int:
  let p = {a: 1} A
  return {x: p} one
"""
  t.runs "a group bound dispatches to a free fn", 7
  t.hostBuilds "...on every backend"

  # 24. An object's own member does NOT satisfy a group (ruled 2026-09-13).
  # Tuck has two contract mechanisms split by what they abstract over:
  # `interface` for role objects, which opt in with `satisfies` and compose
  # with `+`; `group` for plain types, which is the generics-facing one a
  # bound uses. A fn declared inside an object belongs to that object, so
  # offering it to a group mixes the two.
  #
  # It used to CHECK and then emit code no backend could build — the member
  # emitted under a name the call site did not use, with a `var` receiver a
  # generic param cannot fill. Saying it at the group bound says the same
  # thing in the language the author wrote rather than in generated Nim.
  t.src """
group Sensing:
  fn reads({self: Self}) -> int

object A:
  a: u8
  fn reads({self: A}) -> int:
    return 7

fn one[T: Sensing]({x: T}) -> int:
  return {self: x} reads

fn main() -> int:
  let p = {a: 1} A
  return {x: p} one
"""
  t.badCheck "an object member does not satisfy a group", "object\\ member"
  t.badCheck "...and the message offers both real routes", "satisfies"
  t.bugFixed "an object member satisfying a group is settled one way or the other"

  # An ACTOR FIELD on the left of an in-place append or a MOVED twin call.
  # Found 2026-09-20 by writing an application (benches/apps), recorded as
  # EV-9 in KNOWN-BUGS-EVENTS.md.
  #
  # Both spellings take a FAST PATH in genAssign that bypasses the normal
  # field handling and spelled the target as a bare `e.target.name`. The
  # value on the right is built by the ordinary expression emitter, which
  # DOES qualify, so a handler emitted `xs.add(px)` and
  # `st = f(self.st, px)` — bare on the left, `self.` on the right. No host
  # compiler takes either.
  #
  # It needs all three legs because the two paths split the backends between
  # them: Nim was correct on the moved call and wrong on the append, D and
  # Odin the other way round. A one-backend assertion would have reported
  # green on whichever half it happened to miss.
  #
  # And it needs an ACTOR: every existing chain and move test binds a local
  # or a parameter, where there is no `self.` to lose. That intersection —
  # a Seq or Seq-carrying field, on an actor, as an assignment target — is
  # what nothing covered, and `tuck ch` says OK for all of it.
  t.src """
import seq

type BookState:
  fills: Seq[int]
  total: int

fn applyBuy({b: BookState, px: int}) -> BookState:
  var f = b.fills
  f = {items: f, value: px} push
  return {fills: f, total: b.total + px} BookState

actor Book [queue: 8]:
  st: BookState = {fills: [], total: 0} BookState
  xs: Seq[int] = []
  n: int = 0

  on buy({px: int}):
    st = {b: st, px: px} applyBuy
    xs = {items: xs, value: px} push
    n = n + 1

fn ready() -> bool:
  return Book.n == 1

fn main() -> int:
  Book send buy {px: 7}
  Book.waitUntil {pred: :ready}
  return Book.st.total
"""
  t.quietly: t.okCheck "an actor field survives an append and a moved call"
  t.quietly: t.hostRuns("an actor field survives an append and a moved call", 7)
  t.bugFixed "an actor field survives an append and a moved call"

  # A loop that copies does not accumulate the copies. Odin only: that
  # backend emits no `delete` anywhere, so every `tuckSeqCopy` is live until
  # the process exits — 75 KB per message on a real program, OOM-killed at
  # 13.6 GB where Nim and D use 17-21 MB. EV-12, issue #77.
  #
  # Stated as the CORRECT behaviour and expected to fail, which is the only
  # honest shape for it: the program is right, the answer it prints is right,
  # and every other assertion in the tree passes. Only the memory is wrong,
  # and until `hostPeakRss` existed nothing here could say so.
  #
  # 20 000 copies of a 1024-element ladder is 160 MB of garbage. Nim finishes
  # in ~1.6 MB and D in ~7 MB; Odin reached 482 MB.
  t.src """
import seq

fn zeroed({levels: int}) -> Seq[int]:
  var out = [0]
  var i = 1
  for i < levels:
    out = {items: out, value: 0} push
    i = i + 1
  return out

fn bump({xs: Seq[int]}) -> Seq[int]:
  var ys = xs
  ys[0] = ys[0] + 1
  return ys

fn main() -> int:
  var xs = {levels: 1024} zeroed
  var i = 0
  for i < 20000:
    let ns = {xs: xs} bump
    xs = ns
    i = i + 1
  if xs[0] != 20000:
    return 1
  return 0
"""
  t.quietly: t.hostPeakRss("a copy-per-iteration loop does not accumulate copies", 65536)
  t.bugFixed "a copy-per-iteration loop does not accumulate copies"

  # 18. On ODIN ONLY, every heap `str` leaks — the whole category, not one
  # site. `copyableContainer` excludes `str` deliberately and for a good
  # reason: it is immutable in both D and Odin, so sharing its buffer cannot
  # be observed. But that is an argument about ALIASING, and it was taken as
  # settling OWNERSHIP too — so `str` is outside the copy machinery, outside
  # the twin machinery, and outside the (single) `delete` the backend emits.
  #
  # Found with valgrind on the SMALLEST example in the tree.
  # `examples/24-stdlib` loses 30 bytes in one block, and the stack names
  # `os::read_entire_file_from_path` inside `tuckrt::fileWorker`: `readFile`
  # transmutes the buffer to a `str`, hands it to Tuck, and nothing frees it.
  # `41-tostr-concat` loses 46 from `strings::Builder`, which is the `toStr`
  # and concat path. Both are the same category, and it is linear — 272,
  # 2 343 and 23 044 bytes for 10, 100 and 1 000 `toStr` calls.
  #
  # Nim is clean (ARC) and D reports nothing definitely lost (its GC
  # collects), so one budget separates them: the same program peaks at
  # 1.7 MB on Nim and 3.9 MB on D against 33 MB on Odin.
  #
  # Distinct from A19 above, which is about `Seq` intermediates. This one
  # reaches programs that touch no container at all — anything that formats.
  t.src """
import str

fn churn({n: int}) -> int:
  var acc = 0
  var i = 0
  for i < n:
    let s = i.toStr
    acc = acc + s.len
    i = i + 1
  return acc

fn main() -> int:
  let acc = {n: 1000000} churn
  if acc < 1:
    return 1
  return 0
"""
  t.hostPeakRss("a million temporary strings do not accumulate", 12288)
  t.bugFixed "a million temporary strings do not accumulate"

  # An OVERWRITTEN local's last value dies at scope exit too. Step 5 of the
  # ownership pass frees each OLD value at the overwrite, and step 4 frees a
  # local at scope exit only when it is assigned exactly once — so the value
  # an overwritten local ends with belonged to neither. One buffer a call:
  # found by valgrind over benches/memory (8,207 bytes definitely lost on
  # copy_loop, the ladder `xs` held when main returned), and an RSS that
  # grows with the call count, as here.
  t.src """
import seq

fn fresh({k: int, size: int}) -> Seq[int]:
  var out = [k]
  var i = 1
  for i < size:
    out = {items: out, value: k} push
    i = i + 1
  return out

fn churn({k: int}) -> int:
  var xs = {k: k, size: 64} fresh
  var i = 0
  for i < 3:
    xs = {k: xs[0] + 1, size: 64} fresh
    i = i + 1
  return xs[0]

fn main() -> int:
  var acc = 0
  var i = 0
  for i < 200000:
    acc = acc + {k: 1} churn
    i = i + 1
  if acc != 800000:
    return 1
  return 0
"""
  t.hostPeakRss("an overwritten local's last value is freed", 12288)
  t.bugFixed "an overwritten local's last value is freed"

  # ...and so is the last value of a local THREADED through a moved twin.
  # `a = {xs: a} drop` hands each old value to the twin, which frees it, and
  # owns each result — but a moved argument counted as gone for good, so the
  # value `a` ends with was never freed. valgrind over benches/memory's
  # `transfer`: 527 bytes definitely lost, one ladder.
  t.src """
import seq

fn fresh({k: int, size: int}) -> Seq[int]:
  var out = [k]
  var i = 1
  for i < size:
    out = {items: out, value: k} push
    i = i + 1
  return out

fn drop({xs: Seq[int]}) -> Seq[int]:
  let n = xs.len
  return {k: n, size: 64} fresh

fn churn({k: int}) -> int:
  var a = {k: k, size: 64} fresh
  var i = 0
  for i < 3:
    a = {xs: a} drop
    i = i + 1
  return a[0]

fn main() -> int:
  var acc = 0
  var i = 0
  for i < 200000:
    acc = acc + {k: 1} churn
    i = i + 1
  if acc != 64 * 200000:
    return 1
  return 0
"""
  t.hostPeakRss("a local threaded through a moved twin frees its last value", 12288)
  t.bugFixed "a local threaded through a moved twin frees its last value"

  # The exit status of `fn main() -> int` is its LOW BYTE on every backend.
  # Nim's `quit` clamps to int8 instead, so 132 exited 127 on Nim and 132 on
  # Odin and D — found 2026-09-25 when a chain test answered 127 on Nim
  # alone and looked like a wrong answer.
  t.src """
fn main() -> int:
  return 200
"""
  t.quietly: t.hostRuns("main's exit status is its low byte everywhere", 200)
  t.bugFixed "main's exit status is its low byte everywhere"

  # ...nor do the strings a CONCATENATION reads, or builds on the way. Found
  # by benches/memory, not by review: `let t = s + "-" + s` in a loop leaked
  # two strings a turn on Odin (123 MB at two million turns, 244 MB at four)
  # while Nim and D held under 4 MB.
  #   * `s` looked escaped: the `str` rule let a binding's seal flow through
  #     the allocating concatenation into its operands, though the result it
  #     binds holds none of them (ownership_escape: an exempt call blocks it).
  #   * `s + "-"` had no name, so no local owned it; it is named now
  #     (lowering_strtemps) and freed like one.
  t.src """
import str

fn churn({n: int}) -> int:
  var acc = 0
  var i = 0
  for i < n:
    let s = i.toStr
    let t = s + "-" + s
    acc = acc + t.len
    i = i + 1
  return acc

fn main() -> int:
  let acc = {n: 1000000} churn
  if acc < 1000000:
    return 1
  return 0
"""
  t.hostPeakRss("the strings a concatenation reads and builds do not accumulate", 12288)
  t.bugFixed "the strings a concatenation reads and builds do not accumulate"

  # ...nor does a `str` GROWN IN PLACE by reassignment: `s = s + "y"` in a
  # loop. On Odin every old value leaked — 14 GB and OOM-killed at 200 000
  # turns, while Nim and D append in place. Step 5 of the ownership pass
  # (free the old value at each overwrite) was `Seq`-only, and a `str`
  # assigned twice was never freed at all. The literal it starts from — and
  # the one it is reset to — is static storage no `delete` may touch, so the
  # pass has the emitter copy it: every value the local ever holds is then
  # its own. Found auditing issue #9.
  t.src """
fn grow({n: int}) -> int:
  var s = "x"
  var total = 0
  var i = 0
  for i < n:
    s = s + "y"
    if s.len > 5000:
      total = total + s.len
      s = "x"
    i = i + 1
  return total + s.len

fn main() -> int:
  if {n: 40000} grow != 40009:
    return 1
  return 0
"""
  t.hostPeakRss("a str grown by reassignment does not accumulate", 12288)
  t.bugFixed "a str grown by reassignment does not accumulate"

  # 19. EV-14 / issue #82: the dead intermediates of a THREADING CHAIN.
  #
  # `relight` is the world_server shape reduced: a record with two Seq fields
  # is threaded through two calls, and only ONE field of the last result is
  # returned. Everything else each step allocated is abandoned. On Odin that
  # was 4 948 MB for the real application and 322 MB here; Nim's ARC and D's
  # GC both sit at 10 MB, so one budget separates them.
  #
  # TWO RULES CLOSED IT, and both are about GRANULARITY rather than analysis:
  # a twin frees its parameter PER SLOT (it used to be all-or-nothing, so one
  # returned field that aliases the parameter kept every other field alive),
  # and a local's escape is asked PER SLOT too (`c.light` escapes, `c.height`
  # does not).
  #
  # Verified to be measuring the leak rather than a build failure:
  # `TUCK_NO_SEQ_FREE=1` puts it back at 322 MB and this assertion fails.
  t.src """
import seq

type Flood:
  height: Seq[int]
  light:  Seq[int]
  n:      int

fn zeroed({levels: int}) -> Seq[int]:
  var out = [0]
  var i = 1
  for i < levels:
    out = {items: out, value: 0} push
    i = i + 1
  return out

fn step({f: Flood}) -> Flood:
  var l = f.light
  l[0] = l[0] + 1
  return {height: f.height, light: l, n: f.n + 1} Flood

fn relight({h: Seq[int], l: Seq[int]}) -> Seq[int]:
  let a = {height: h, light: l, n: 0} Flood
  let b = {f: a} step
  let c = {f: b} step
  return c.light

fn spin({h: Seq[int], l: Seq[int], rounds: int}) -> int:
  var i = 0
  var acc = 0
  for i < rounds:
    let out = {h: h, l: l} relight
    acc = acc + out[0]
    i = i + 1
  return acc

fn main() -> int:
  let h = {levels: 1024} zeroed
  let l = {levels: 1024} zeroed
  let acc = {h: h, l: l, rounds: 20000} spin
  if acc != 40000:
    return 1
  return 0
"""
  t.hostPeakRss("a threading chain does not accumulate its intermediates", 65536)
  t.bugFixed "a threading chain does not accumulate its intermediates"

  # 20. A `str` a body RETURNS must not be freed by that body.
  #
  # EV-20's escape test answered "could this destination be carrying a str"
  # with FALSE for `str` itself, reasoning that the runtime procs which
  # answer one allocate rather than passing a string through. That is true of
  # a CALL and false of a RETURN, and the difference is a use-after-free:
  #
  #     tuck_fn_label :: proc (n: int) -> string {
  #       tuck_s := str.toStr(n)
  #       defer delete(tuck_s)
  #       return tuck_s            // <- freed, then returned
  #     }
  #
  # It printed garbage. Nothing caught it: every `str` in the corpus is
  # consumed where it is built, so no example returns one it allocated. That
  # gap is what this assertion closes, and it is the SHAPE that matters —
  # allocate, bind to a name, return the name.
  t.src """
import str
import console

fn label({n: int}) -> str:
  let s = n.toStr
  return s

fn main() -> int:
  let a = {n: 42} label
  {text: a} console::printLine
  return {t: a} byteCount
"""
  t.okCheck "a fn may return a str it allocated"
  # ASSERTED ON STDOUT, NOT THE EXIT CODE, and that distinction is the whole
  # assertion. A use-after-free reads memory that is usually still intact, so
  # `byteCount` answers 2 whether the buffer was freed or not — the first
  # version of this guard passed against the bug it was written for. Printing
  # the string is what forces the allocator to reuse the block: freed it
  # prints nothing, live it prints 42.
  # ON EVERY BACKEND, and matched on OUTPUT rather than the exit code. Both
  # halves were wrong in the first two attempts at this guard, and each made
  # it pass against the bug it was written for:
  #   * `runs`/`outputs` run on NIM, which has ARC and never emits the free,
  #     so the backend with the bug was never asked;
  #   * a use-after-free reads memory that is usually still intact, so
  #     `byteCount` answers 2 either way. Printing forces the allocator to
  #     reuse the block: freed it prints nothing, live it prints 42.
  t.hostRuns("...and every backend's caller can still read it", 2, "42")
  t.bugFixed "a returned str is not freed by the body that built it"

  # A MOVED TWIN FREED ITS PARAMETER TWICE. Inside `peek_moved`, `let t = xs`
  # reads through the moved parameter, and the EMITTER suppressed the copy
  # there — but the copy pass had marked the site, so the ownership pass
  # read "copied, therefore ours" and emitted `defer delete(t)` beside the
  # twin's own `defer delete(xs)`: one buffer, two frees, SIGSEGV on Odin.
  # The suppression was a copy decision made in the emitter, invisible to
  # everything that reads the copy pass's record. Found 2026-09-25 reading
  # `afterBinding`'s account of that same emitter rule.
  t.src """
import seq

fn peek({xs: Seq[int]}) -> Seq[int]:
  let t = xs
  let n = t.len
  return {items: xs, value: n} push

fn main() -> int:
  var a = [1, 2, 3]
  a = {xs: a} peek
  let b = {xs: a} peek
  return a[3] + b[4] + b.len
"""
  t.quietly: t.hostRuns("a twin frees what it read through its param once", 12)
  t.bugFixed "a twin frees what it read through its param once"

  # #21 — a type the checker SYNTHESIZED had no declaration edge. A record
  # construction's type was built bare, so asking for its fields while the
  # body was being checked fell back to scanning the decl list by name — the
  # scan that made emit quadratic (#23). Every named type is now made by
  # `typecheck_collect.namedType`, and lowering ASSERTS on a miss the decl
  # list would have answered, so the regression is a crash in `tuck c`, not a
  # silent slowdown. Constructed on every backend, since each lowers its own
  # copy.
  #
  # The assertion found the second half at once: an IMPORTED type's injected
  # declaration had no id, and `resolveTypeTo` returned silently on one — so
  # `d: Milliseconds` from std/time was "found" and never linked. Guarded by
  # examples/32 in odin_backend and by the cross_module suite, which is where
  # it surfaced.
  t.src """
type Config:
  port: int
  name: str

fn make({port: int}) -> Config:
  return {port: port, name: "srv"} Config

fn main() -> int:
  let c = {port: 7} make
  return c.port
"""
  t.quietly: t.emits("a construction's type carries its declaration edge", "")
  t.bugFixed "a construction's type carries its declaration edge (#21)"
  t.quietly: t.emitsOdin("...on Odin too", "")
  t.bugFixed "a construction's type carries its declaration edge on Odin (#21)"
  t.runs "...and the program computes it", 7

  # #87: an actor field's initialiser was parsed and thrown away, so the
  # singleton started from zero on every backend while `tuck ch` said OK.
  # Nim builds it into the construction, D into a module constructor, Odin
  # into the entry prologue (an `@(init)` proc would be contextless).
  t.src """
actor Volume:
  level: int = 80
  names: Seq[str] = ["a", "b"]
  on bump({n: int}):
    level += n

fn main() -> int:
  return Volume.level + Volume.names.len
"""
  t.quietly: t.hostRuns("an actor field starts at its initialiser", 82)
  t.bugFixed "an actor field starts at its initialiser (#87)"
  t.src """
type Light = {Red, Yellow, Green}

actor L:
  state: Light = Yellow
  on next({}):
    state = Red

fn main() -> int:
  return match L.state:
    Red: 2
    Yellow: 3
    Green: 4
"""
  t.hostRuns "...a bare variant, too", 3
  t.src """
type Order:
  qty: int

fn order({n: int}) -> Order:
  return {qty: n} Order

fn main() -> int:
  let o = {n: 7} order
  return o.qty
"""
  # #78: Nim matches only an identifier's first character exactly, so under
  # one `tuck_` prefix `tuck_Order` and `tuck_order` were one identifier. The
  # prefix now names the kind: `tuck_type_Order`, `tuck_fn_order`
  # (name_prefix.nim).
  t.quietly: t.hostRuns("a type and a fn differing only in case coexist", 7)
  t.bugFixed "a type and a fn differing only in case coexist (#78)"
  # Found by the #78 re-emit: every backend found a registry's handlers by
  # gluing the MANGLED registry name to the event, which matched the handler
  # fn only while both took the same prefix. The raise then called nothing,
  # silently. Matched on written names now (codegen_common.registryHandlers).
  t.src """
import console

registry AppEvents:
  | LowMemory({remaining: u32})

on AppEvents.LowMemory({remaining: u32}) [io]:
  {text: "handled"} console::printLine

fn main() -> int [io]:
  AppEvents.raise LowMemory {remaining: 7}
  return 0
"""
  t.hostRuns "a registry raise calls its handler", 0, "handled"
  t.src """
actor A:
  x: int = "s"
  on go({n: int}):
    x += n
"""
  t.badCheck "an actor field's initialiser must fit its type", "TK-TY29"
  t.src """
object P:
  x: int = 3
"""
  t.badCheck "only an actor field may have an initialiser", "TK-TY30"
  t.src """
type R:
  x: int = 3
"""
  t.badCheck "...not a record field either", "TK-TY30"

  # #85 (R8, ruled 2026-09-28): every actor field has an initialiser or is
  # `T?`. A field with neither started at the host's zero value, and a
  # handler reading it before anything wrote it read that zero as data.
  t.src """
actor A:
  x: int
  on go({n: int}):
    x += n
"""
  t.badCheck "an actor field with no initialiser is refused (#85)", "TK-TY35"
  # The `T?` half, which no backend could build or started correctly: the
  # result carrier's zero value is status OK, so an unwritten `last: int?`
  # read as PRESENT (1 on all three before lowering_optional), and `seed:
  # int? = 5` stored a bare int where the carrier was expected.
  t.src """
actor Box [queue: 4]:
  last: int?
  seed: int? = 5

  on put({v: int}):
    last = v

fn main() -> int:
  let a = Box.last
  let b = Box.seed
  var r = 0
  if not a.ok:
    r = r + 1
  if b.ok:
    r = r + b.value * 10
  return r
"""
  t.hostRuns "a `T?` actor field starts absent, an initialised one present, on every backend", 51

  # The Array fill form `[v; N]` (R8, ruled 2026-09-28): an Array field had
  # no practical initialiser, since a literal lists all N elements. A zero
  # fill is the host's zeroed storage (`default(array…)`, `[N]T{}`); a named
  # const count, a negative value and an enum element all fill. 0 non-zero
  # bytes, 7*8 - 3*4 = 44, 3 greens.
  t.src """
const Cap = 8

type Color:
  | Red
  | Green
  | Blue

fn zeros() -> int:
  let z: Array[256, u8] = [0; 256]
  var nz = 0
  for i in 0 ..< 256:
    if z[i] != 0:
      nz = nz + 1
  return nz

fn sevens() -> int:
  let s: Array[Cap, int] = [7; Cap]
  let neg = [-3; 4]
  var total = 0
  for i in 0 ..< Cap:
    total = total + s[i]
  for i in 0 ..< 4:
    total = total + neg[i]
  return total

fn greens() -> int:
  let cs: Array[3, Color] = [Green; 3]
  var g = 0
  for i in 0 ..< 3:
    if cs[i] == Green:
      g = g + 1
  return g

fn main() -> int:
  return {} zeros * 100 + {} sevens + {} greens * 50
"""
  t.hostRuns "an Array fill `[v; N]` builds and reads back, on every backend", 194
  t.emits "...a zero fill is the zeroed storage, not a loop (Nim)",
          r"default\(array\[256, uint8\]\)"
  t.emitsOdin "...and on Odin", r"\[256\]u8\{\}"

  # What an actor field needed it for.
  t.src """
import scheduler

actor Uart [queue: 8]:
  txBuf: Array[64, u8] = [0; 64]
  sent: int = 0

  on put({at: int}):
    txBuf[at] = 9
    sent = sent + 1

fn done() -> bool:
  return Uart.sent > 0

fn main() -> int:
  Uart send put {at: 5}
  Uart.waitUntil {pred: :done}
  let b = Uart.txBuf
  if b[5] == 9 and b[4] == 0:
    return 1
  return 0
"""
  t.hostRuns "an actor's Array field starts from a fill, on every backend", 1

  for (what, body, code) in [
      ("a count that is a local, not a const", "let n = 4\n  let a = [0; n]", "TK-TY36"),
      ("a count that is not the Array's size", "let a: Array[8, int] = [0; 4]", "TK-TY36"),
      ("a value that is a call", "let a = [{} f; 4]", "TK-TY37"),
      ("an element that is not a scalar", "let a = [\"x\"; 4]", "TK-TY37")]:
    t.src "fn f() -> int:\n  return 1\n\nfn main() -> int:\n  " & body &
          "\n  return 0\n"
    t.badCheck "an Array fill is refused: " & what, code

  # An `on select` arm's body was never type-checked nor mangled: `checkDecl`
  # and `mangleMember` ended in `else: discard`, and dkSelect fell into it.
  # One-line arms (`total += n`) got through on gradual typing; anything
  # more did not — a `..` chain here was never lowered (the emitter's
  # assertion fired), and once the walks reached it, its step was unresolved
  # and `Box` unmangled, which each backend printed its own broken way.
  t.src """
import scheduler

type Box:
  n: int

fn bump({self: Box}) -> Box:
  return {n: self.n + 1} Box

actor Acc [queue: 8]:
  total: int = 0
  done: bool = false

  fn bumpTwice({n: int}) -> void:
    var b = {n: n} Box
    b ..bump ..bump
    total += b.n

  on select:
    | add -> {n: int}:  {n: n} bumpTwice
    | finish -> {}:     done = true

fn ready() -> bool:
  return Acc.done

fn main() -> int:
  Acc send add {n: 5}
  Acc send finish {}
  Acc.waitUntil {pred: :ready}
  return Acc.total
"""
  t.quietly: t.hostRuns("an `on select` arm is checked like a handler", 7)
  t.bugFixed "an `on select` arm is checked like a handler"
  t.src """
actor Acc [queue: 8]:
  total: int = 0

  on select:
    | add -> {n: int}:  total += "x"
"""
  t.badCheck "...so a type error in an arm is reported", "arithmetic between int and str"

  # #72: `a[i]` on an `Array[N, T]` was "not indexable". The checker's
  # element-type test matched only the one-argument `Seq[T]` shape, and
  # `Array` carries its length first. All three runtimes already had
  # `tuckArrayAt`/`tuckArraySetAt` (Odin's setter takes a pointer: `[N]T` is
  # a value type, so a by-value write would land in a copy); nothing
  # selected them.
  t.src """
fn main() -> int:
  var a: Array[4, int] = [1, 2, 3, 4]
  a[1] = 20
  return a[1] + a[3]
"""
  t.quietly: t.hostRuns("an Array is indexable, read and write", 24)
  t.bugFixed "an Array is indexable, read and write (#72)"
  t.src """
type Buf:
  data: Array[3, int]

fn main() -> int:
  var b = {data: [1, 2, 3]} Buf
  b.data[2] = 30
  return b.data[2]
"""
  t.hostRuns "...a write through a record field reaches the record", 30

  # S2.9: a BINDING match arm (`other: other + 1`) checked clean, then failed
  # to build on all three backends — Nim printed the name as a `case` label,
  # Odin and D as an undeclared identifier. The checker now marks the pattern
  # `pkBind`, and lowering_match_binds makes the arm a catch-all reading the
  # subject (or a snapshot of it). Value position, on a param:
  t.src """
fn f({n: int}) -> int:
  return match n:
    0: 10
    other: other + 1

fn main() -> int:
  return {n: 5} f
"""
  t.quietly: t.hostRuns("a binding match arm builds and binds", 6)
  t.bugFixed "a binding match arm builds and binds (S2.9)"
  # The arm re-binds the name: reads after that are the new binding's.
  t.src """
fn f({n: int}) -> int:
  match n:
    0: return 10
    other:
      let a = other * 2
      let other = 3
      return a + other

fn main() -> int:
  return {n: 5} f
"""
  t.hostRuns "...a re-binding in the arm shadows it from there on", 13
  # The arm overwrites the subject first: the binding is a snapshot taken
  # before the arm ran, not a second read of the variable.
  t.src """
fn f({k: int}) -> int:
  var x = k
  match x:
    0: return 10
    other:
      x = 99
      return other + x

fn main() -> int:
  return {k: 7} f
"""
  t.hostRuns "...the binding keeps the value the subject had", 106
  # A computed subject is evaluated once, into a temp.
  t.src """
fn g({a: int}) -> int:
  return a * 3

fn main() -> int:
  let r = match {a: 4} g:
    0: 1
    v: v + 2
  return r
"""
  t.hostRuns "...a computed subject is read once", 14
  # A binding arm catches every case. It used to be counted as one more tag
  # name, so a sum matched this way read as missing its other variants.
  t.src """
type Light:
  | Red
  | Amber
  | Green

fn code({l: Light}) -> int:
  return match l:
    Red: 1
    other: 7

fn main() -> int:
  return {l: Green} code
"""
  t.hostRuns "...and makes a match over a sum exhaustive", 7
  # A pattern naming a declared const is a TAG — compared against, as every
  # backend prints it — not a binding. It built nowhere: patterns were never
  # mangled, so the arm compared against `LIMIT` beside a `tuck_LIMIT`.
  t.src """
const LIMIT = 3

fn f({n: int}) -> int:
  return match n:
    LIMIT: 100
    _: n

fn main() -> int:
  return {n: 3} f + {n: 2} f
"""
  t.hostRuns "a pattern naming a const compares against it", 102
  # ...unless the subject's own type has a variant of that name: the checker
  # reads a variant first, and so must the mangler.
  t.src """
const Red = 9

type Light:
  | Red
  | Green

fn code({l: Light}) -> int:
  return match l:
    Red: 1
    Green: 2

fn main() -> int:
  return {l: Green} code + Red
"""
  t.hostRuns "...a variant still wins over a const of the same name", 11

  # A payload may carry fields its callee does not declare: the callee takes
  # its params and nothing else. For a callee that declares NONE the extra
  # fields were passed anyway — `{a: 1, b: 2} g` printed `g(1, 2)` on all
  # three backends, and a record variable `p g` printed `g(p)` — because
  # "takes no params" and "params not resolved" were one empty list
  # (`call_args.knownParams` keeps them apart now). Found checking the
  # opposite direction: a payload LACKING a param, which the checker
  # rejects and `backend_prepare` step 8 asserts after lowering.
  t.src """
type P:
  a: int
  b: int

fn f({a: int}) -> int:
  return a

fn g() -> int:
  return 7

fn main() -> int:
  let p = {a: 1, b: 2} P
  return ({a: 1, b: 2, c: 3} f) + ({a: 1, b: 2} g) + (p f) + (p g)
"""
  t.quietly: t.hostRuns("extra payload fields reach no param", 16)
  t.bugFixed "extra payload fields reach no param"

  # A decision table grouped its combinations by what each row's body PRINTS
  # as (`parser_stringify.toString`), which is lossy on purpose: every `match`
  # prints as "match". Two rows with different match-valued bodies collapsed
  # into one outcome, and the whole table answered with one row's value —
  # `pick(true, _)` returned the false row's 30. Found 2026-09-27 writing
  # lowering_decisions' docs.
  t.src """
decision pick({a: bool, b: bool}) -> int:
  | true  _ -> match 1:
    1: 10
    _: 20
  | false _ -> match 2:
    2: 30
    _: 40

fn main() -> int:
  return ({a: true, b: true} pick) + ({a: false, b: false} pick)
"""
  t.quietly: t.hostRuns("rows with different match bodies keep their own answers", 40)
  t.bugFixed "a decision table keeps rows whose bodies print alike apart"

  # #6, the other direction of "writing a [read] register field is rejected"
  # above: a register field written with `=` was checked as a READ, so
  # `CTRL.GO = true` on a [write] field was refused as reading it (TK-RE02)
  # while a [read] field was writable. The target of an assignment is now
  # held to the WRITE rule.
  t.src """
register CTRL at 0x40007400:
  GO: bit 2 [write]

fn main() -> int:
  CTRL.GO = true
  return 0
"""
  t.quietly: t.hostBuilds("a [write] register field is assignable")
  t.bugFixed "a [write] register field is assignable with `=`, on all three"

  # The effect checker skipped object members both ways. verifyDecl ended in
  # `else: discard`, so a member's own body was never held to its bracket;
  # and a member call was looked up by bare name, which finds no member, so
  # an [io] member looked pure to its caller — and its call was never marked
  # a suspend point. Found 2026-09-27 writing semantics.nim's docs.
  t.src """
fn touch({n: int}) -> int [io]:
  return n

object Box:
  v: int
  fn poke({self: Box}) -> int:
    return {n: 1} touch
"""
  t.quietly: t.badCheck("a member is held to its own bracket", "TK-EF01")
  t.bugFixed "an object member is held to its own effect bracket"
  t.src """
object Box:
  v: int
  fn poke({self: Box}) -> int [io]:
    return 1

fn plain({b: Box}) -> int:
  return b.poke
"""
  t.quietly: t.badCheck("an [io] member's effect reaches its caller", "TK-EF01")
  t.bugFixed "an [io] member's effect reaches the fn that calls it"
  t.src """
fn touch({n: int}) -> int [io]:
  return n

object Box:
  v: int
  fn poke({self: Box}) -> int [io]:
    return {n: 1} touch

fn caller({b: Box}) -> int [io]:
  return b.poke
"""
  t.okCheck "...and a member that declares [io], called from [io], is fine"

  # `Self` in an object member was never bound for the checker. Lowering
  # read it as the object, but only after the checker had refused the call —
  # `b.poke` on `fn poke({self: Self})` was "expects Self but got Box". The
  # same held for every mixin member (LANGUAGE-OVERVIEW's own `double`
  # example could be composed but never called): lowering merged mixin fns
  # into objects AFTER checking. rewrite.nim now binds `Self` and composes
  # mixins before the checker runs. Found 2026-09-27.
  t.src """
object Box:
  v: int
  fn poke({self: Self}) -> int:
    return self.v

fn main() -> int:
  let b = Box{v: 7}
  return b.poke
"""
  t.quietly: t.hostRuns("a `{self: Self}` member is callable", 7)
  t.bugFixed "a `{self: Self}` object member is callable, on all three"
  t.src """
mixin Helpers:
  fn double({self: Self}) -> int:
    return self.x + self.x

object P:
  + Helpers
  x: int

object Q:
  + Helpers
  x: int
  y: int

fn main() -> int:
  let p = P{x: 4}
  let q = Q{x: 1, y: 9}
  return p.double + q.double
"""
  t.quietly: t.hostRuns("a composed mixin member is callable", 10)
  t.bugFixed "a mixin member is callable on each object composing it"
  t.src """
mixin Helpers:
  fn double({self: Self}) -> int:
    return self.x + self.x

object P:
  + Helpers
  y: int

fn main() -> int:
  return 0
"""
  t.badCheck "...and its body is checked against each composer's fields",
             "no field 'x'"

  # A body that is one statement on the header's line — `if c: n = n + 1`,
  # `for c: step` — checked clean and emitted correctly for Odin and D, but
  # Nim's genIndented sent it through genExpr bare, so it landed at column 0
  # and nim refused the file ("invalid indentation"). Found 2026-09-27
  # testing `xor`.
  t.src """
fn main() -> int:
  var n = 0
  for n < 10: n = n + 3
  for i in 0..<3: n = n + i
  if n > 0:
    if n > 1: n = n + 100
  return n
"""
  t.quietly: t.hostRuns("a one-line body runs", 115)
  t.bugFixed "a single-statement body on the header's line builds, on all three"

  # A `T?` operand of `and`/`or` was admitted by the checker as "is present"
  # (spec §7.2 said so), but nothing lowered the read, so the wrapper went
  # out bare and all three backends refused it (`TuckResult and
  # TuckResult`). Found 2026-09-27 testing `xor`. RULED the same day: a `T?`
  # is not a boolean — the checker refuses the operand, and presence is
  # written `.ok`. Both halves are pinned: the bare form is refused, and the
  # `.ok` form runs on all three.
  t.src """
fn find({n: int}) -> ?int:
  if n > 0:
    return n
  return

fn main() -> int:
  let a = {n: 1} find
  let c = {n: 2} find
  if a and c:
    return 1
  return 0
"""
  t.quietly: t.badCheck("a T? operand of a boolean operator is refused", "unhandled")
  t.bugFixed "a T? operand of a boolean operator is refused, not emitted bare"
  t.src """
fn find({n: int}) -> ?int:
  if n > 0:
    return n
  return

fn main() -> int:
  let a = {n: 1} find
  let b = {n: 0} find
  let c = {n: 2} find
  var r = 0
  let both = a.ok and c.ok
  if both:
    r = r + 2
  let one = a.ok xor b.ok
  if one:
    r = r + 1
  return r
"""
  # Bound first: a condition testing `.ok` is that test alone (TK-TY46).
  t.hostRuns "...and `.ok` presence tests combine with and/xor on every backend", 3

  # The checker traces which variants a fn can return, so a transition out
  # of its result is checked against the right set. Lowering and the tracer
  # each kept their own list of what counts as a body's implicit tail value,
  # and the tracer's ignored a tail `match` without marking the answer
  # inexact — so `fresh` below read as returning only Closed, and
  # `d = Door.Locked` (illegal from Open) checked clean. Both now read
  # ast_query.implicitTailValue. Found 2026-09-27 from the doc-pass audit's
  # "two value-tail predicates disagree".
  t.src """
type Door:
  | Closed
  | Open
  | Locked

  transitions:
    Closed -> Open
    Open   -> Closed
    Closed -> Locked
    Locked -> Closed

fn fresh({n: int}) -> Door:
  if n > 5:
    return Door.Closed
  match n:
    | 1 -> Door.Open
    | _ -> Door.Open

fn main() -> void:
  var d = {n: 1} fresh
  d = Door.Locked
  return
"""
  t.quietly: t.badCheck("a tail match's variants are traced", "Open\\ \\->\\ Locked")
  t.bugFixed "a variant returned by a tail match is counted by the transition check"
  t.src """
type Door:
  | Closed
  | Open
  | Locked

  transitions:
    Closed -> Open
    Open   -> Closed
    Closed -> Locked
    Locked -> Closed

fn fresh({n: int}) -> Door:
  if n > 5:
    return Door.Closed
  match n:
    | 1 -> Door.Closed
    | _ -> Door.Closed

fn main() -> void:
  var d = {n: 1} fresh
  d = Door.Locked
  return
"""
  t.okCheck "...and a tail match yielding only Closed still narrows to it"

  # A21. A contract member returning `Self`, called through an interface
  # value, checked clean and built on no backend: the dispatch returned each
  # arm's concrete object (`Sq`, `Ci`) where the call's type is the
  # interface, and nothing wrapped it back into the tag. Ruled R13 = B
  # (2026-09-27): `Self` in an interface is the interface; an implementation
  # may return its own type (covariant) and each dispatch arm now wraps it.
  # Found 2026-09-27 working through that question.
  t.src """
interface Shape:
  fn size({self: Self}) -> int
  fn grown({self: Self}) -> Self

object Sq:
  satisfies Shape
  s: int
  fn size({self: Sq}) -> int:
    return self.s * self.s
  fn grown({self: Sq}) -> Sq:
    return Sq{s: self.s + 1}

object Ci:
  satisfies Shape
  r: int
  fn size({self: Ci}) -> int:
    return self.r * 3
  fn grown({self: Ci}) -> Ci:
    return Ci{r: self.r + 1}

fn bigger({a: Shape}) -> int:
  let g = a.grown
  return g.size

fn main() -> int:
  let a = Sq{s: 2}
  return {a: a} bigger
"""
  t.quietly: t.hostRuns("a `-> Self` member through an interface returns the interface", 9)
  t.bugFixed "a `-> Self` contract member called through an interface builds, on all three"

  # A22. On Odin, an interface call whose payload held a VARIABLE did not
  # build. Odin emits the dispatch as an inline `proc(v: Iface) {...}(recv)`
  # literal, and an Odin proc literal cannot capture: an argument that is a
  # local (`next`, `key`) was "Undeclared name" inside it. Every argument
  # past the receiver is now a parameter of the closure, evaluated at the
  # call. Found 2026-09-27 writing the audio-player example for R13.
  t.src """
interface AudioSource:
  fn sampleRate({self: Self}) -> int
  fn crossfade({self: Self, next: AudioSource, ms: int}) -> int

object Mp3:
  satisfies AudioSource
  bitrate: int
  fn sampleRate({self: Mp3}) -> int:
    return 44100
  fn crossfade({self: Mp3, next: AudioSource, ms: int}) -> int:
    return (ms * 44) + (ms * (next.sampleRate /i 1000))

object Flac:
  satisfies AudioSource
  bits: int
  fn sampleRate({self: Flac}) -> int:
    return 96000
  fn crossfade({self: Flac, next: AudioSource, ms: int}) -> int:
    return (ms * 96) + (ms * (next.sampleRate /i 1000))

fn transition({cur: AudioSource, next: AudioSource}) -> int:
  return cur.crossfade {next: next, ms: 1}

fn main() -> int:
  let m = Mp3{bitrate: 320}
  let f = Flac{bits: 24}
  return {cur: m, next: f} transition
"""
  t.quietly: t.hostRuns("an interface call passing a variable runs on every backend", 140)
  t.bugFixed "an interface call whose payload holds a variable builds on Odin"

  # An object member called on a fn PARAMETER built only on D. Every backend
  # passes a member's `self` mutably — Nim `var T`, Odin `^T`, D `ref T` —
  # and a Nim parameter is immutable, an Odin one unaddressable: "type
  # mismatch" and "Cannot take the pointer address of 'a'". Found and fixed
  # 2026-09-27 (every clone of an interface-bounded generic fn calls members
  # on its parameters). Since 2026-09-28 a member that only reads, like
  # this one, takes `self` by value in every backend, and one that changes
  # its object may not be called on a parameter at all (value_semantics).
  t.src """
object Flac:
  bits: int
  fn sampleRate({self: Flac}) -> int:
    return 96000

fn rate({a: Flac}) -> int:
  return a.sampleRate

fn main() -> int:
  let x = Flac{bits: 24}
  return ({a: x} rate) /i 1000
"""
  t.quietly: t.hostRuns("a member call on a parameter runs", 96)
  t.bugFixed "a member called on a fn parameter builds, on all three"

  # A23. Value semantics break when one object reaches a changing member
  # twice: as `self` (by reference, so the change lands in the caller's
  # `var`) and as a by-value argument. `k.absorb {other: k}` must see `other`
  # as `k` was at the call — 1 — but Nim and Odin pass a large by-value
  # argument as a hidden pointer to the same `k`, so `other.a` reads the
  # change made through `self`: 101. D copies and answers 1. Found
  # 2026-09-28 checking where the backends use references; fixed the same
  # day: such an argument is copied into a `let` before the statement
  # (lowering_alias).
  t.src """
object Big:
  a: int
  b: int
  c: int
  d: int
  e: int
  fn absorb({self: Big, other: Big}) -> int:
    self.a = self.a + 100
    return other.a

fn main() -> int:
  var k = Big{a: 1, b: 2, c: 3, d: 4, e: 5}
  return k.absorb {other: k}
"""
  t.quietly: t.hostRuns("an argument is the object as it was at the call", 1)
  t.bugFixed "one object as a changing member's self and its argument keeps value semantics"

  # A24 — an actor member `fn` is accepted by the checker and emitted by no
  # backend: every call to it is "undeclared" on Nim, Odin and D. Found
  # 2026-09-28 working on R10, which moves an `on select` arm's work into a
  # fn — for an actor, a member fn, since only it can write the fields.
  t.src """
import scheduler

actor Acc [queue: 8]:
  total: int = 0
  done: bool = false

  fn addIt({n: int}):
    total += n

  on add({n: int}):
    {n: n} addIt
    done = true

fn ready() -> bool:
  return Acc.done

fn main() -> int:
  Acc send add {n: 5}
  Acc.waitUntil {pred: :ready}
  return Acc.total
"""
  t.quietly: t.hostRuns("an actor member fn can be called from its handler", 5)
  t.bugFixed "an actor member fn can be called from its handler"
  # FIXED 2026-09-28: `fn` and `on` both parsed to a dkFn and every backend
  # made each one a MESSAGE (`sendAddIt_…`, a `handleMsg` arm), while the
  # direct call printed a bare `addIt(n)`. `on` now marks a handler
  # (Decl.isOnHandler); a `fn` is a member emitted as a proc taking the
  # actor's state as `self`, the way its dispatch does, and a call passes
  # `self` on (res.actorMemberCalls, codegen_common.actorMemberCallee).

  # A member returns a value, calls another member, and grows a Seq field.
  t.src """
import scheduler
import seq

actor Acc [queue: 8]:
  total: int = 0
  log: Seq[int] = []
  done: bool = false

  fn record({n: int}):
    log = {items: log, value: n} push

  fn addIt({n: int}) -> int:
    total += n
    {n: n} record
    return total

  on add({n: int}):
    let t = {n: n} addIt
    if t > 10:
      done = true

fn ready() -> bool:
  return Acc.done

fn main() -> int:
  Acc send add {n: 5}
  Acc send add {n: 7}
  Acc.waitUntil {pred: :ready}
  return Acc.total * 10 + Acc.log.len
"""
  t.hostRuns "an actor member returns a value and calls another member, on every backend", 122

  # From `on select` arms, in the payload form and the bare-name form.
  t.src """
import scheduler

actor Acc [queue: 8]:
  total: int = 0
  done: bool = false

  fn addIt({n: int}):
    total += n

  fn finishIt():
    done = true

  on select:
    | add -> {n: int}:  {n: n} addIt
    | finish -> {}:     finishIt

fn ready() -> bool:
  return Acc.done

fn main() -> int:
  Acc send add {n: 5}
  Acc send finish {}
  Acc.waitUntil {pred: :ready}
  return Acc.total
"""
  t.hostRuns "an `on select` arm calls an actor member, on every backend", 5

  # What stays refused: a handler is a message, and a member is the actor's.
  t.src """
actor Acc [queue: 8]:
  total: int = 0

  on add({n: int}):
    total += n

fn main() -> int:
  {n: 5} add
  return 0
"""
  t.badCheck "a message handler called like a fn is refused", "TK-AC03"
  t.src """
actor Acc [queue: 8]:
  total: int = 0

  fn addIt({n: int}):
    total += n

  on add({n: int}):
    {n: n} addIt

fn main() -> int:
  {n: 5} addIt
  return 0
"""
  t.badCheck "an actor member called from outside the actor is refused", "TK-AC04"
  t.src """
actor Acc [queue: 8]:
  total: int = 0

  fn addIt({n: int}):
    total += n

  on add({n: int}):
    {n: n} addIt

fn main() -> int:
  Acc send addIt {n: 5}
  return 0
"""
  t.badCheck "a send naming an actor member, not a handler, is refused", "TK-AC05"

  # A38 (found 2026-09-29, by benches/trees/slab_thread.tuck). A local's Seq
  # FIELD handed on to a threaded fn's moved twin is freed twice on Odin.
  # `{ns: l.nodes, d: ..} grow` inside `grow_moved` passes `l.nodes` to
  # `grow_moved`, which keeps the buffer and returns it in `r.nodes` — and the
  # ownership pass still schedules `defer delete(l.nodes)` beside
  # `defer delete(r.nodes)`. A slot moved into a call is the caller's no
  # longer (the twin's own parameter already follows that rule); a local's
  # field did not. Nim and D answer 15; Odin segfaulted. Fixed 2026-10-04:
  # ownership_escape.escapes treats a moved FIELD argument as consuming that
  # slot, as it did a moved bare name.
  t.src """
import seq

type Built:
  nodes: Seq[int]
  slot: int

fn grow({ns: Seq[int], d: int}) -> Built:
  if d == 0:
    var out = ns
    out = {items: out, value: 1} push
    return {nodes: out, slot: out.len - 1} Built
  let l = {ns: ns, d: d - 1} grow
  let r = {ns: l.nodes, d: d - 1} grow
  var out = r.nodes
  out = {items: out, value: l.slot} push
  return {nodes: out, slot: out.len - 1} Built

fn main() -> int:
  let t = {ns: [], d: 3} grow
  return t.nodes.len
"""
  t.quietly: t.hostRuns("a Seq field handed to a moved twin is freed once, on every backend", 15)
  t.bugFixed "a Seq field handed to a moved twin is freed once, on every backend"

  # A40 (found 2026-10-05 by the ownership rules' shadow elaborator: rule P's
  # runtime table says `push` keeps its value, so `piece` is MOVED into
  # `out`, while today's pass freed it). A local Seq pushed as an ELEMENT of
  # another Seq was freed at the end of its scope on Odin, though the outer
  # Seq still held it: `defer delete(piece)` after `append(&out, piece)`.
  # Nim and D answer 7; Odin read freed memory (160, 169, 54 on three runs).
  # The binding's result was exempted from the escape question as "taking
  # nothing of its arguments" because its own buffer was fresh — but its
  # elements are below the pass's slot granularity. Fixed 2026-10-05:
  # analysis_ownership.takesNothingOf answers no for a Seq whose elements can
  # hold a tracked slot (a Seq, or a record carrying one). (The inner Seqs now leak on Odin rather than being freed early —
  # A39's class, which deep drops under rule G will close.)
  t.src """
import seq

fn chunk({items: Seq[int], size: int}) -> Seq[Seq[int]]:
  var out: Seq[Seq[int]] = []
  var i = 0
  for i < items.len:
    var piece: Seq[int] = []
    var j = i
    for j < items.len and j < i + size:
      piece = {items: piece, value: items[j]} push
      j = j + 1
    out = {items: out, value: piece} push
    i = i + size
  return out

fn main() -> int:
  let c = {items: [1, 2, 3, 4, 5], size: 2} chunk
  return c[0][1] + c[2][0]
"""
  t.quietly: t.hostRuns("A40: a Seq pushed as an element is not freed while held, on every backend", 7)
  t.bugFixed "A40: a Seq pushed as an element is not freed while held, on every backend"

  # #96, first half (found 2026-10-04, building the slab). A local Seq moved
  # into a record at its last read — `let nb = {items: x2, tag: 9} Bag` — was
  # freed as x2 AND as nb.items on Odin: one buffer, two frees, a segfault
  # where Nim and D answer 10. The copy decision leaves that slot uncopied
  # because x2 is dead after it, and the ownership pass read "uncopied" as
  # "nothing of x2 was taken" (analysis_ownership.takesNothingOf). A
  # construction's uncopied field IS the local that fed it.
  t.src """
import seq

type Bag:
  items: Seq[int]
  tag: int

fn main() -> int:
  var x2: Seq[int] = []
  x2 = {items: x2, value: 1} push
  let nb = {items: x2, tag: 9} Bag
  nb.tag + nb.items.len
"""
  t.quietly: t.hostRuns("a Seq moved into a record is freed once, on every backend", 10)
  t.bugFixed "a Seq moved into a record is freed once, on every backend"

  # #96, second half. A fn whose body ENDS in the Seq it returns — `xs` as the
  # tail value, not `return xs` — deleted it on Odin too: `defer delete(xs)`
  # ran after the return value was taken, so the caller copied freed memory.
  # The tail became a `return` only at emit time, after ownership had read it
  # as a dead local; lowering makes it now (lowering.lowerTailReturns).
  t.src """
import seq

fn fill({n: int}) -> Seq[int]:
  var xs: Seq[int] = []
  for i in 0 .. n:
    xs = {items: xs, value: i} push
  xs

fn main() -> int:
  let a = {n: 4} fill
  a.len
"""
  t.quietly: t.omitsOdin("a Seq a fn returns as its tail value is not freed by it",
                         "tuckFree\\(tuckˑvˑxs\\)")
  t.bugFixed "a Seq a fn returns as its tail value is not freed by it"

  # #97 (found 2026-10-04). A record LITERAL where a named record is wanted —
  # what TK-PA13's own message calls fine — built on no backend. Three shapes:
  #   `{b: {tag: 9}} take`  crashed the compiler: exploded to `take({tag:9})`,
  #                         the call LOOKED unexploded (one struct argument)
  #                         and the next pass exploded it again (argsExploded);
  #   `{b: {..}, n: 1} take` and `{point: {x: 1, y: 2}, w: 3} Thing` emitted
  #                         an anonymous record no host passes as a Bag or a
  #                         Point. Lowering constructs the named type now
  #                         (lowering.constructRecordArgs / ...Fields).
  t.src """
type Bag:
  tag: int

fn take({b: Bag}) -> int:
  b.tag

fn main() -> int:
  {b: {tag: 9}} take
"""
  t.quietly: t.hostRuns("a record literal is a one-param fn's argument, on every backend", 9)
  t.bugFixed "a record literal is a one-param fn's argument, on every backend"

  t.src """
type Inner:
  v: int

type Point:
  x: int
  inner: Inner

type Thing:
  point: Point
  w: int

fn take({t: Thing, n: int}) -> int:
  t.point.inner.v + t.w + n

fn main() -> int:
  let t = {point: {x: 1, inner: {v: 5}}, w: 3} Thing
  let a = {t: {point: {x: 2, inner: {v: 7}}, w: 1}, n: 0} take
  t.point.x + t.point.inner.v + t.w + a
"""
  t.quietly: t.hostRuns("record literals nest in constructions and arguments, on every backend", 17)
  t.bugFixed "record literals nest in constructions and arguments, on every backend"

  # #98 (found 2026-10-04, writing examples/48). `for up.ok:` did not narrow
  # `up` in the body, so walking a chain of `?` links — the parent pointers a
  # slab exists for — needed recursion. The loop narrows now, as `if` does
  # its branch; a `?T` assigned to the narrowed name ends it.
  t.src """
type Dir:
  bytes: int
  parent: DirsRef?

slab Dirs = Dir [leaks: ok]

fn total({dir: DirsRef}) -> int:
  var sum = 0
  var up = dir.parent
  for up.ok:
    sum = sum + up.value.bytes
    up = up.value.parent
  sum

fn main() -> int:
  let root = Dirs.new {bytes: 1, parent: none}
  let src = Dirs.new {bytes: 2, parent: root}
  let lib = Dirs.new {bytes: 4, parent: src}
  {dir: lib} total
"""
  t.quietly: t.hostRuns("`for x.ok:` narrows x in the loop body", 3)
  t.bugFixed "`for x.ok:` narrows x in the loop body"

  # ...and the hole that fix had to close first: a narrowed name given a `?T`
  # again was still read as present. `if x.ok: x = none; x.value` checked
  # clean.
  t.src """
fn get() -> int?:
  return 3

fn main() -> int:
  var x = {} get
  if x.ok:
    x = none
    return x.value
  return 0
"""
  t.quietly: t.badCheck("a ?T assigned to a narrowed name un-narrows it", "unhandled \\?int")
  t.bugFixed "a ?T assigned to a narrowed name un-narrows it"

  # Found 2026-10-04, probing generic code over slabs. A plain `T` given to
  # a binding whose stated type is `T?` was emitted bare, and each host
  # refused it where its result carrier was expected — on all three
  # backends. R8 (lowering_optional) wrapped a store into a `?T` field but
  # read the place's type from the target alone, which a new binding's
  # name does not carry.
  t.src """
type Node:
  data: int

slab Nodes = Node [leaks: ok]

fn main() -> int:
  let five = 5
  let x: int? = five
  var h: NodesRef? = Nodes.new {data: 1}
  var t = 0
  if x.ok:
    t = t + x.value
  if h.ok:
    t = t + h.value.data
  return t
"""
  t.quietly: t.hostRuns("a plain T into a stated `T?` binding is wrapped", 6)
  t.bugFixed "a plain T into a stated `T?` binding is wrapped"

  # Found the same day, beside it: a GENERIC construction never noted a
  # plain `T` given to a `T?` field, so `{v: 1, n: two} Box` with `n: T?`
  # built on no backend. The wrap is judged once every type argument is
  # known (typecheck.inferConstructionArgs).
  t.src """
type Box[T]:
  v: T
  n: T?

fn main() -> int:
  let two = 2
  let b = {v: 1, n: two} Box
  let n = b.n
  if n.ok:
    return b.v + n.value
  return 0
"""
  t.quietly: t.hostRuns("a plain T into a generic record's `T?` field is wrapped", 3)
  t.bugFixed "a plain T into a generic record's `T?` field is wrapped"

  # ...and `none` there, with nothing else naming R, bound R to itself: the
  # construction was typed `Link[int, R]`, and the error landed later as a
  # mismatch against that, instead of saying R cannot be inferred.
  t.src """
type Link[T, R]:
  value: T
  next: R?

fn main() -> int:
  let l = {value: 1, next: none} Link
  return l.value
"""
  t.quietly: t.badCheck("`none` alone cannot infer a generic param",
                        "cannot infer generic parameter 'R' of 'Link'")
  t.bugFixed "`none` alone cannot infer a generic param"

  # #96's first shape, generic (found 2026-10-04 by benches/containers
  # generic_box, which segfaulted on Odin). `seqFieldNames` answered nothing
  # for a generic application, so the escape analysis read `return {items:
  # xs} Box` as carrying no buffer out, and Odin deleted `xs` on the way out
  # of the very fn returning it.
  t.src """
import seq

type Box[T]:
  items: Seq[T]

fn add[T]({b: Box[T], value: T}) -> Box[T]:
  var xs = b.items
  xs = {items: xs, value: value} push
  return {items: xs} Box

fn main() -> int:
  var b: Box[int] = {items: []} Box
  for i in 0 .. 99:
    b = {b: b, value: i} add
  return b.items.len + b.items[99] - 100
"""
  t.quietly: t.hostRuns("a generic record returned with a moved Seq keeps it", 99)
  t.bugFixed "a generic record returned with a moved Seq keeps it"

  # Found 2026-10-05 by TUCK_TRACK, the first time it tracked a program whose
  # runtime calls all sit in its fns. A fn that threads its first parameter,
  # called with an argument still read later, reaches the WRAPPER, which
  # copies that argument; the result is that private copy. Provenance joined
  # it with the argument anyway (and lost track of `ns` through the
  # self-append `out = push(out, v)`), so the caller's binding copied the
  # copy and dropped it: one buffer per call on Odin. 20 000 calls on a
  # 1024-element array are ~160 MB of dropped copies, three times over here
  # (483 MB peak before the fix, 10 MB after). `wrap` passes its own
  # PARAMETER, the case only the final moved-argument stamps can settle.
  t.src """
import seq

type Built:
  nodes: Seq[int]
  slot: int

fn zeroed({levels: int}) -> Seq[int]:
  var out = [0]
  var i = 1
  for i < levels:
    out = {items: out, value: 0} push
    i = i + 1
  return out

fn grow({ns: Seq[int], v: int}) -> Seq[int]:
  var out = ns
  out = {items: out, value: v} push
  return out

fn build({ns: Seq[int], v: int}) -> Built:
  var out = ns
  out = {items: out, value: v} push
  return {nodes: out, slot: v} Built

fn wrap({xs: Seq[int]}) -> int:
  let g = {ns: xs, v: 3} grow
  return g.len - xs.len

fn main() -> int:
  let base = {levels: 1024} zeroed
  var total = 0
  var i = 0
  for i < 20000:
    let g = {ns: base, v: 1} grow
    let b = {ns: base, v: 2} build
    total = total + g.len + b.nodes.len - 2050 + {xs: base} wrap - 1
    i = i + 1
  if total != 0:
    return 1
  return 0
"""
  t.quietly: t.hostPeakRss("a threading fn's result is not copied again and dropped", 65536)
  t.bugFixed "a threading fn's result is not copied again and dropped"

  # A39 (found 2026-10-05 by TUCK_TRACK on example 44). A recursive sum
  # type's edges are boxed (lowering_recursive: a one-element Seq per edge),
  # and Odin never frees a box: the ownership pass follows Seq slots of
  # records, and a sum value is neither. Each tree built leaks every box it
  # has — 200 000 small trees peak at 111 MB on Odin against 10 MB on Nim
  # and D. Freeing only a value's own boxes is not enough (a child is a
  # shallow copy, shared between parents, and a returned tree is reachable
  # only through its root); the fix is deep ownership — a copy of a value
  # used twice is a deep copy, a last use a move, and a drop proc frees a
  # tree recursively — which is what Nim and D already give.
  t.src """
type Expr:
  | Num({value: int})
  | Neg({operand: Expr})
  | Add({left: Expr, right: Expr})

fn eval({e: Expr}) -> int:
  match e:
    Num: return e.value
    Neg: return 0 - {e: e.operand} eval
    Add: return {e: e.left} eval + {e: e.right} eval

fn once({k: int}) -> int:
  let three = Expr.Num {value: k}
  let four = Expr.Num {value: 4}
  let sum = Expr.Add {left: three, right: four}
  let neg = Expr.Neg {operand: sum}
  let whole = Expr.Add {left: sum, right: neg}
  return {e: whole} eval

fn main() -> int:
  var total = 0
  var i = 0
  for i < 200000:
    total = total + {k: 3} once
    i = i + 1
  return total
"""
  t.quietly: t.hostPeakRss("A39: building recursive values in a loop does not accumulate them", 32768)
  t.bugFixed "A39: building recursive values in a loop does not accumulate them"

  # A41-A45 (found 2026-10-05 by rule V, the ownership checker, reading
  # the Odin tree the old ownership passes wrote: compiler/ownership_check.nim,
  # TUCK_DEBUG_OWN=verify). Each is an owned value the tree never dropped, a
  # leak, confirmed at run time by TUCK_TRACK. Fixed 2026-10-11 by switching
  # Odin to the tree the ownership rules write (ownership_write): rule D drops
  # every owned place and temporary by construction. Each pin builds the
  # program tracked, so it must answer what it answers untracked.
  #
  # A41: a record field overwritten in place leaks the value it replaced.
  # The scope-end `defer delete(b.items)` frees only the last one.
  t.src """
import seq

type Bag:
  items: Seq[int]

fn main() -> int:
  var b = {items: [1]} Bag
  b.items = [2, 3]
  return b.items.len
"""
  t.quietly: t.odinTracked("A41: a record field overwritten in place frees what it replaced", 2)
  t.bugFixed "A41: a record field overwritten in place frees what it replaced"

  # A42: a local handed over at its last use (here to `shrink`'s moved twin)
  # has no scope-end drop, so every return before that use leaks it.
  t.src """
import seq

fn shrink({items: Seq[int]}) -> Seq[int]:
  var out: Seq[int] = []
  for x in items:
    if x > 1:
      out = {items: out, value: x} push
  return out

fn early({n: int}) -> int:
  let xs = [1, 2, 3]
  if n > 5:
    return 1
  let ys = {items: xs} shrink
  return ys.len

fn main() -> int:
  return {n: 9} early + {n: 0} early
"""
  t.quietly: t.odinTracked("A42: a local handed over at its last use is freed on an earlier return", 3)
  t.bugFixed "A42: a local handed over at its last use is freed on an earlier return"

  # A43: a record local rebound through a threading fn (`b = {b: b} add`,
  # printed `b = add_moved(b)`) is never freed at all. The stdlib's Set and
  # List checks leak this way (TUCK_TRACK: 6 and 11 allocations).
  t.src """
import seq

type Bag:
  items: Seq[int]

fn add({b: Bag, value: int}) -> Bag:
  var xs = b.items
  xs = {items: xs, value: value} push
  return {items: xs} Bag

fn main() -> int:
  var b = {items: []} Bag
  b = {b: b, value: 1} add
  b = {b: b, value: 2} add
  return b.items.len
"""
  t.quietly: t.odinTracked("A43: a record local rebound through a threading fn is freed", 2)
  t.bugFixed "A43: a record local rebound through a threading fn is freed"

  # A44: a local that is returned gets no drop, and so neither do its
  # overwrites: `out = {r: r, into: out} encode` (a call that does not
  # consume `out`) leaks the buffer it replaces, once per iteration. The
  # stdlib's `toUtf16` leaks one buffer per rune this way.
  t.src """
import seq

fn encode({r: int, into: Seq[int]}) -> Seq[int]:
  var out = into
  out = {items: out, value: r} push
  return out

fn build() -> Seq[int]:
  var out: Seq[int] = []
  for r in 1 .. 3:
    out = {r: r, into: out} encode
  return out

fn main() -> int:
  let b = {} build
  return b.len
"""
  t.quietly: t.odinTracked("A44: a returned local frees what each overwrite replaces", 3)
  t.bugFixed "A44: a returned local frees what each overwrite replaces"

  # A45: an owning TEMPORARY, a value no place holds, is never freed: a list
  # literal a `for` iterates, and a call's result handed to a parameter that
  # only reads it. Rule D drops a temporary where its statement ends; the
  # tree has no node that does. (`str` temporaries were named and freed by
  # a pass of their own; nothing did it for a Seq.) Over the corpus V finds
  # 25 such sites, among them a call's result copied at a binding, whose
  # original is never freed.
  t.src """
import seq

fn three() -> Seq[int]:
  return [1, 2, 3]

fn total({xs: Seq[int]}) -> int:
  var n = 0
  for x in xs:
    n = n + x
  return n

fn main() -> int:
  var n = 0
  for r in [1, 2, 3]:
    n = n + r
  return n + {xs: three} total
"""
  t.quietly: t.odinTracked("A45: an owning temporary is freed where its statement ends", 12)
  t.bugFixed "A45: an owning temporary is freed where its statement ends"

  # A46 (found 2026-10-05, writing A45's pin): `for r in [1, 2, 3]:` built
  # on Nim and D and not on Odin. In a `for` header Odin, like Go, reads a
  # compound literal's `{` as the start of the loop body, so
  # `for r in [dynamic]int{1, 2, 3} {` was a syntax error. Fixed 2026-10-05:
  # an iterable holding a literal is parenthesized (codegen_odin.genFor).
  t.src """
fn main() -> int:
  var n = 0
  for r in [1, 2, 3]:
    n = n + r
  return n
"""
  t.quietly: t.hostRuns("A46: a list literal is iterable on every backend", 6)
  t.bugFixed "A46: a list literal is iterable on every backend"

  # TUCK_TRACK's blind spot (found 2026-10-05 with A41): the Odin entry point
  # installed the allocation tracker only in a program that used the
  # runtime, on the reasoning that without one there is nothing to track.
  # A41's program calls nothing in the runtime and leaks all the same, and
  # tracked it exited 2, clean. Fixed 2026-10-05: a program that allocates
  # (`[dynamic]`, `delete(`) imports the runtime and is tracked.
  t.src """
import seq

type Bag:
  items: Seq[int]

fn main() -> int:
  var b = {items: [1]} Bag
  return b.items.len
"""
  t.quietly: t.emitsOdin("TUCK_TRACK reaches a program that allocates without calling the runtime", "context\\.allocator = rt\\.tuckTrackAllocator\\(\\)")
  t.bugFixed "TUCK_TRACK reaches a program that allocates without calling the runtime"

  # Checker soundness (issues #100-#103, found 2026-10-10): "check OK" must imply
  # "every backend builds". Each was OK to the checker and rejected by every
  # backend (or by Nim alone, for #100).
  t.src """
object K:
  fn hi() -> str:
    return "hi"

fn main() -> int:
  let k = K
  return 0
"""
  t.badCheck "a bare type name is not a value (#101)", "TK-TY42"
  t.bugFixed "a bare type name is not a value (#101)"

  t.src """
import time

fn main() -> int:
  let a = {} nowMs
  let b = {} nowMs
  let d = b - a
  return 0
"""
  t.badCheck "arithmetic on a one-field record is refused (#103)", "TK-TY43"
  t.bugFixed "arithmetic on a one-field record is refused (#103)"

  # A70. The field of `nowMs`'s result was `ms`, which collided with std/time's
  # fn `ms`, so the value could not be read at all (issue #159). Found writing
  # sys.clock.
  t.src """
import time

fn main() -> int [io: clock]:
  let n = nowMs
  if n.epochMs > 0:
    return 0
  return 1
"""
  t.quietly: t.hostRuns "A70: the field of a nowMs result can be read", 0
  t.bugFixed "A70: the field of a nowMs result can be read"

  t.src """
object Box:
  cells: Seq[int]
  fn put({self: Box, i: int, v: int}):
    self.cells[i] = v

fn main() -> int:
  let b = Box {cells: [0, 0, 0]}
  b.put {i: 1, v: 7}
  return b.cells[1]
"""
  t.badCheck "an element write through self changes the object, so a let is refused (#100)", "TK-TY13"
  t.bugFixed "an element write through self changes the object, so a let is refused (#100)"

  t.src """
object Box:
  cells: Seq[int]
  fn put({self: Box, i: int, v: int}):
    self.cells[i] = v

fn main() -> int:
  var b = Box {cells: [0, 0, 0]}
  b.put {i: 1, v: 7}
  return b.cells[1]
"""
  t.hostRuns "...and a var receiver builds and runs on every backend (#100)", 7
  t.bugFixed "...and a var receiver builds and runs on every backend (#100)"

  t.src """
type Link:
  | Up
  | Hungup
  transitions:
    Up -> Hungup

type Fault:
  | Timeout
  | Hungup

fn describe({f: Fault}) -> int:
  match f:
    | Timeout -> return 1
    | Hungup -> return 5

fn which({l: Link}) -> int:
  match l:
    | Up -> return 10
    | Hungup -> return 20

fn main() -> int:
  return ({f: Hungup} describe) + ({l: Hungup} which)
"""
  t.hostRuns "a variant name two sum types share resolves by the expected type, on every backend (#102)", 25
  t.bugFixed "a variant name two sum types share resolves by the expected type, on every backend (#102)"

  t.src """
type Link:
  | Up
  | Hungup

type Fault:
  | Timeout
  | Hungup

fn main() -> int:
  let x = Hungup
  return 0
"""
  t.badCheck "...and with nothing to decide it, it is ambiguous and names both types (#102)", "Fault and Link"
  t.bugFixed "...and with nothing to decide it, it is ambiguous and names both types (#102)"

  # A module importing another that declares a payload sum failed to build on
  # Nim: the importer forward-declared the imported sum's `==` and drop, which
  # have no body there. Found while generating property-test harnesses, which
  # import the module under test.
  t.src """
import sumsrc

fn main() -> int:
  return {a: 2} plain
"""
  t.addFile "sumsrc.tuck", """
type Shape:
  | Dot
  | Disc({radius: f64})

fn plain({a: int}) -> int:
  return a
"""
  t.runs "a module importing a payload sum builds (Nim)", 2
  t.bugFixed "a module importing a payload sum builds (Nim)"

  # --- consts as data tables (#125, #126, #127) -----------------------------
  t.src """
import constsrc

fn main() -> int:
  var n = 0
  for s in names:
    n = n + 1
  return n
"""
  t.addFile "constsrc.tuck", """
const names = ["a", "b", "c"]
"""
  t.runs "an imported const is readable as a value (#125)", 3
  t.bugFixed "an imported const is readable as a value (#125)"

  t.src """
type P:
  x: int
  y: i64

const one: P = {x: 3, y: 4}
const many: Seq[P] = [{x: 1, y: 2}, {x: 5, y: 6}]
const wide: i64 = 7

fn main() -> int:
  var n = 0
  for q in many:
    n = n + q.x
  let w: i64 = wide
  let sum = one.y + w
  let small = sum ^int
  return n + one.x + small
"""
  t.runs "a const states its type, and a record literal takes it (#126)", 20
  t.bugFixed "a const states its type, and a record literal takes it (#126)"

  t.src """
type P:
  x: i64

fn take({p: P}) -> i64:
  return p.x

fn main() -> int:
  let q = {x: 3}
  let r = {p: q} take
  return 0
"""
  t.badCheck "an unnamed record in a variable is refused where a named one is wanted (#127)", "TK-TY45"
  t.bugFixed "an unnamed record in a variable is refused where a named one is wanted (#127)"

  # --- found dogfooding stdlib-project (issue #105) -------------------------
  # A stated local type naming the enclosing generic fn's `T` was a stranger to
  # the checker: building a generic value from it said "cannot infer
  # generic parameter 'T'".
  t.src """
import seq

type Ring[T]:
  items: Seq[T]

fn rebuilt[T]({r: Ring[T]}) -> Ring[T]:
  var xs: Seq[T] = []
  xs = {items: xs, value: r.items[0]} push
  let back = {items: xs} Ring
  return back

fn main() -> int:
  let a: Seq[int] = [4, 5]
  let r = {items: a} Ring
  let q = {r: r} rebuilt
  return q.items[0]
"""
  t.runs "a local stated as Seq[T] in a generic fn builds a generic value (stdlib dogfooding)", 4
  t.bugFixed "a local stated as Seq[T] in a generic fn builds a generic value (stdlib dogfooding)"

  # A literal handed to a fn in ANOTHER module that consumes its argument was
  # freed by the callee on Odin: the importer read the callee as body-less.
  t.src """
import keeper
import seq

fn main() -> int [io]:
  let parts = {t: "kept"} keep
  return {items: parts} count
"""
  t.addFile "keeper.tuck", """
import seq

fn keep({t: str}) -> Seq[str]:
  var out: Seq[str] = []
  out = {items: out, value: t} push
  return out
"""
  t.hostRuns "a literal passed to another module's consuming fn is owned by the callee", 1
  t.bugFixed "a literal passed to another module's consuming fn is owned by the callee"

  # --- open: found while building the property tester and dogfooding the
  # stdlib (2026-10-19). Each is written as the CORRECT behaviour. ----------

  # A48. A binding whose type is STATED as a payload sum is refused where a
  # value of that sum is wanted: "'a' expects sum type but got A".
  t.src """
type A:
  | X
  | Y

fn f({a: A}) -> int:
  return 1

fn main() -> int:
  let a: A = X
  return {a: a} f
"""
  t.quietly: t.runs "A48: a binding stated as a sum type passes to a param of that sum", 1
  t.bugFixed "A48: a binding stated as a sum type passes to a param of that sum"

  # A49. Returning a bare record literal from a fn whose return type is a named
  # record with an `invariant:` checks OK and then fails the Nim build: the
  # validator is handed an unnamed tuple. The same class as TK-TY45, at the
  # return position.
  t.src """
type Pos:
  n: int
  invariant:
    n >= 0

fn make({n: int}) -> Pos:
  return {n: n}

fn main() -> int:
  let p = {n: 3} make
  return p.n
"""
  # Ruled: the constructor is written out (`{n: n} Pos`), so a bare literal
  # returned as a type with an invariant is refused rather than built.
  t.quietly: t.badCheck "A49: a bare record literal returned as a named invariant type is refused", "constructor"
  t.bugFixed "A49: a bare record literal returned as a named invariant type is refused"

  # A50. std/random has a Nim runtime only: `check` passes and the Odin and D
  # builds fail ("'newDice' is not declared by 'rt'").
  t.src """
import random

fn main() -> int:
  let d = {seed: 7} newDice
  let r = {state: d.state, inc: d.inc, low: 1, high: 6} rollRange
  return r.value ^int
"""
  t.quietly: t.hostRuns "A50: std/random builds and runs on every backend", 5
  t.bugFixed "A50: std/random builds and runs on every backend"

  # A51. The minimum of a signed type has no spelling: the minus is applied
  # after the literal is range-checked, so `-128` is "128 does not fit i8".
  # (core.convert works around it for i64: "no literal spelling".)
  t.src """
fn main() -> int:
  let x: i8 = -128
  return 0
"""
  t.quietly: t.okCheck "A51: the minimum of a signed type can be written"
  t.bugFixed "A51: the minimum of a signed type can be written"

  # A52. A `_` arm in a match over a payload sum emits an Odin type switch Odin
  # rejects ("Unhandled switch cases"); check and Nim are fine. Found writing
  # std.encoding for stdlib-project.
  t.src """
type J:
  | JNull
  | JNum({n: int})
  | JStr({s: str})

fn num({j: J}) -> int:
  match j:
    JNum: return j.n
    _: return 0

fn main() -> int:
  let a = {n: 7} J.JNum
  return {j: a} num
"""
  t.quietly: t.hostRuns "A52: a `_` arm in a match over a payload sum builds on every backend", 7
  t.bugFixed "A52: a `_` arm in a match over a payload sum builds on every backend"

  # A53. Integer literals in a list do not adopt the expected element type:
  # `Seq[u8] = [1, 2]` is "got Seq[int]" although `u8 = 1` is fine. Found
  # writing std.crypto's round-constant table.
  t.src """
fn main() -> int:
  let ys: Seq[u8] = [1, 2]
  return ys.len
"""
  t.quietly: t.runs "A53: a list of integer literals takes the expected element type", 2
  t.bugFixed "A53: a list of integer literals takes the expected element type"

  # A54. A literal pushed onto a Seq[u8] binds T twice: `T` is u8 from `items`,
  # then int from the literal, instead of the literal adopting the binding.
  t.src """
import seq

fn main() -> int:
  var b: Seq[u8] = []
  b = {items: b, value: 27} push
  return b.len
"""
  t.quietly: t.runs "A54: a literal pushed onto a Seq[u8] adopts the element type", 1
  t.bugFixed "A54: a literal pushed onto a Seq[u8] adopts the element type"

  # A55. A call through an [io] interface method is not counted as I/O: a fn
  # without [io] that makes one passes the effect check.
  t.src """
import console

interface Sink:
  fn emit({self: Self, n: int}) -> void [io]

object Out:
  satisfies Sink
  tag: int

  fn emit({self: Out, n: int}) -> void [io]:
    {text: "x"} printLine

fn quiet({s: Sink}) -> void:
  s.emit {n: 1}

fn main() -> int:
  return 0
"""
  t.quietly: t.badCheck "A55: calling an [io] interface method needs [io]", "io"
  t.bugFixed "A55: calling an [io] interface method needs [io]"

  # A56. `return f.key` from a payload-sum match arm: the Odin emitter clears the
  # moved-from field through an immutable type-switch capture.
  t.src """
type F:
  | FText({key: str, text: str})
  | FNum({key: str, n: int})

fn keyOf({f: F}) -> str:
  match f:
    FText: return f.key
    FNum: return f.key

fn main() -> int:
  let a = {key: "ab", n: 3} F.FNum
  let k = {f: a} keyOf
  return k.len
"""
  t.quietly: t.hostRuns "A56: a str field returned from a payload-sum match arm builds on every backend", 2
  t.bugFixed "A56: a str field returned from a payload-sum match arm builds on every backend"

  # A57. `caps = f(caps)` on a Seq in a loop whose other arm copies `caps` into
  # a pushed record: the emitter stores the result, then resets the variable as
  # "moved from", wiping it. Wrong result on Nim and Odin. Found writing
  # std.regex's VM.
  t.src """
import seq

type Thread:
  pc: int
  caps: Seq[int]

type Run:
  ok: bool
  caps: Seq[int]

fn withCap({caps: Seq[int], slot: int, value: int}) -> Seq[int]:
  var c = caps
  {items: c, index: slot, value: value} setAt
  return c

fn pushThread({threads: Seq[Thread], pc: int, caps: Seq[int]}) -> Seq[Thread]:
  let t = {pc: pc, caps: caps} Thread
  return {items: threads, value: t} push

fn execute({start: Seq[int]}) -> Run:
  var threads: Seq[Thread] = []
  threads = {threads: threads, pc: 0, caps: start} pushThread
  for threads.len > 0:
    let top = threads.len - 1
    let t = threads[top]
    var rest: Seq[Thread] = []
    for i in 0 .. top - 1:
      rest = {items: rest, value: threads[i]} push
    threads = rest
    var pc = t.pc
    var caps = t.caps
    for true:
      if pc == 8:
        return {ok: true, caps: caps} Run
      elif pc == 3:
        threads = {threads: threads, pc: 9, caps: caps} pushThread
        pc = pc + 1
      elif pc == 5:
        caps = {caps: caps, slot: 1, value: 9} withCap
        pc = pc + 1
      else:
        pc = pc + 1
  let nothing: Seq[int] = []
  return {ok: false, caps: nothing} Run

fn main() -> int:
  var first: Seq[int] = []
  first = {items: first, value: 1} push
  first = {items: first, value: 2} push
  let r = {start: first} execute
  return r.caps[1]
"""
  t.quietly: t.hostRuns "A57: x = f(x) on a Seq in a loop keeps the new value", 9
  t.bugFixed "A57: x = f(x) on a Seq in a loop keeps the new value"

  # A58. Arithmetic on float literals is typed f64 before it meets an f32:
  # `d < 0.5 + 0.25` is "comparison between f32 and f64".
  t.src """
fn sum({d: f32}) -> bool:
  return d < 0.5 + 0.25

fn main() -> int:
  return 0
"""
  t.quietly: t.okCheck "A58: arithmetic on float literals adopts the f32 it is compared with"
  t.bugFixed "A58: arithmetic on float literals adopts the f32 it is compared with"

  # A59. An integer literal in a `send` payload does not adopt the handler's
  # field type, though the same literal in a call does.
  t.src """
import scheduler

actor W [queue: 4]:
  t: u32 = 0
  on set({ms: u32}):
    t = ms

fn main() -> int:
  W send set {ms: 100}
  return 0
"""
  t.quietly: t.okCheck "A59: an integer literal in a send payload adopts the handler's field type"
  t.bugFixed "A59: an integer literal in a send payload adopts the handler's field type"

  # A60. A local reused by name in a later sibling scope inherits the earlier
  # one's ownership state: the second `h` is pushed AND dropped, so the Seq
  # holds freed strings (Odin segfault). Found writing std.net-http.
  t.src """
import seq
import str

type H:
  name: str
  value: str

fn maybe({s: str}) -> str?:
  if s == "":
    return none
  return s

fn main() -> int:
  var first = "x"
  if first == "x":
    let h = {s: "abc"} maybe
    if h.ok:
      first = h.value
  var hs: Seq[H] = []
  for i in 0 .. 2:
    let n = "k" + "ey"
    let h = {name: n, value: "v"} H
    hs = {items: hs, value: h} push
  var total = 0
  for i in 0 .. hs.len - 1:
    total = total + {t: hs[i].name} byteCount
  return total
"""
  t.quietly: t.hostRuns "A60: a local reused by name in a later scope is owned independently", 9
  t.bugFixed "A60: a local reused by name in a later scope is owned independently"

  # A61. The same `let` name in two match arms: the second is emitted as an
  # assignment to a variable declared in the other arm's scope, so both
  # backends fail to build. Found writing sys.process.
  t.src """
import str

type S:
  | A({x: int})
  | B({y: int})

fn name({s: S}) -> str:
  match s:
    A:
      let n = {value: s.x} toStr
      return "a" + n
    B:
      let n = {value: s.y} toStr
      return "b" + n

fn main() -> int:
  let v = {y: 7} S.B
  let text = {s: v} name
  return {t: text} byteCount
"""
  t.quietly: t.hostRuns "A61: the same let name in two match arms builds on every backend", 2
  t.bugFixed "A61: the same let name in two match arms builds on every backend"

  # A62. A local record literal assigned to a variable holding ANOTHER module's
  # anonymous record: each module hoists its own struct for it, and Odin sees
  # two types. check and Nim are fine. Found rewriting std/random in Tuck.
  t.src """
import random

fn main() -> int:
  var d = {seed: 7} newDice
  d = {state: 1, inc: 3}
  return d.inc ~int
"""
  t.quietly: t.hostRuns "A62: a local record literal assigned over another module's anonymous record builds on every backend", 3
  t.bugFixed "A62: a local record literal assigned over another module's anonymous record builds on every backend"

  # A63. A local made from a module const Seq was emitted as a MOVE of the
  # const, which Nim refuses ("immutable, not 'var'"). A const is owned by
  # nobody, so the local holds a copy. Found finishing std.crypto.
  t.src """
import seq

const table: Seq[u64] = [1, 2, 3]

fn main() -> int:
  var state = table
  state = {items: state, value: 4} push
  return state.len + table.len
"""
  t.quietly: t.hostRuns "A63: a local made from a module const Seq holds a copy", 7
  t.bugFixed "A63: a local made from a module const Seq holds a copy"

  # A64. An index literal adopted the expected type of the place around it:
  # in `{a: m[0], b: 1.0} near` (a: f32) the 0 became an f32 and indexing was
  # refused. The index is an int whatever the field wants. Found finishing
  # platform.dsp.
  t.src """
import seq

fn near({a: f32, b: f32}) -> bool:
  return a == b

fn main() -> int:
  let m: Seq[f32] = [1.0, 2.0]
  let ok = {a: m[0], b: 1.0} near
  if ok:
    return 1
  return 0
"""
  t.quietly: t.runs "A64: an index literal stays an int inside a float-typed payload field", 1
  t.bugFixed "A64: an index literal stays an int inside a float-typed payload field"

  # A65. An `if` with a `-> void` call in one branch and an assignment in the
  # other was refused ("void vs unit"). Both are statements. Found finishing
  # std.regex.
  t.src """
import seq

fn main() -> int:
  var s: Seq[int] = [1, 2]
  if s.len > 5:
    {items: s, index: 0, value: 9} setAt
  else:
    s = {items: s, value: 3} push
  return s.len
"""
  t.quietly: t.runs "A65: an if may hold a void call in one branch and an assignment in the other", 3
  t.bugFixed "A65: an if may hold a void call in one branch and an assignment in the other"

  # A66. A Tuck module named `fmt` (or `os`) collided with Odin's core package
  # of that name: "Redeclaration of 'fmt'". The core packages are imported as
  # odin_fmt / odin_os when the program has such a module. Found finishing
  # std.cli.
  t.src """
import fmt

fn main() -> int:
  let s = {body: "ab", width: 4, alignRight: false} pad
  return {t: s} byteLen
"""
  t.addFile("fmt.tuck", """fn pad({body: str, width: int, alignRight: bool}) -> str:
  return body + "  "

fn byteLen({t: str}) -> int:
  return 4
""")
  t.quietly: t.hostRuns "A66: a Tuck module named fmt builds on every backend", 4
  t.bugFixed "A66: a Tuck module named fmt builds on every backend"

  # A67. `toStr` of an integral float printed "1.0" on Nim and "1" on Odin and
  # D, and D cut every float to 6 digits. Ruled 2026-10-22: one text, `1.0`,
  # made by the runtime itself rather than the host's formatter (Python's
  # repr, issue #155). Found writing std.encoding.
  t.src """
import str

fn main() -> int:
  let s = {value: 1.0} toStr
  return {t: s} byteCount
"""
  t.quietly: t.hostRuns "A67: an integral float prints the same text on every backend", 3
  t.bugFixed "A67: an integral float prints the same text on every backend"

  t.src """
import console
import seq
import str

fn main() -> int [io: console]:
  let xs: Seq[f64] = [1.0, 100.0, 3.141592653589793, 0.000012, 123456789.0, 10000000000000000.0, 0.0 - 0.5]
  var parts: Seq[str] = []
  for x in xs:
    let t = {value: x} toStr
    parts = {items: parts, value: t} push
  let line = {parts: parts, sep: " "} joinStr
  {text: line} printLine
  return 0
"""
  t.quietly: t.hostRuns("A67: every float prints as Python's repr on every backend", 0,
    r"1\.0[ ]100\.0[ ]3\.141592653589793[ ]1\.2e-05[ ]123456789\.0[ ]1e\+16[ ]-0\.5")
  t.bugFixed "A67: every float prints as Python's repr on every backend"

  # A68. A local named like a fn captured the fn's call: `xs.len` beside
  # `let len = 2` mangled the callee to the local (issue #156). Found writing
  # std.compress. The mangler now reads a stamped call's callee in the fn
  # namespace.
  t.src """
import seq

fn main() -> int:
  var xs: Seq[int] = [1, 2, 3]
  let len = 2
  return xs.len + len
"""
  t.quietly: t.hostRuns "A68: a local named like a fn does not capture a call to it", 5
  t.bugFixed "A68: a local named like a fn does not capture a call to it"

  # the same capture through a PARAMETER (Odin printed the param as the callee)
  t.src """
import seq

fn cb({data: Seq[int], len: int}) -> int:
  return data.len + len

fn main() -> int:
  var xs: Seq[int] = [1, 2, 3]
  return {data: xs, len: 2} cb
"""
  t.quietly: t.hostRuns "A68b: a parameter named like a fn does not capture a call to it", 5
  t.bugFixed "A68b: a parameter named like a fn does not capture a call to it"

  # A69. `==` on two Seqs emitted a raw Odin `==`, which Odin refuses for a
  # dynamic array (issue #157). Found writing std.compress.
  t.src """
import seq

fn main() -> int:
  var a: Seq[int] = [1, 2]
  var b: Seq[int] = [1, 2]
  var c: Seq[int] = [1, 3]
  if a == b and a != c:
    return 0
  return 1
"""
  t.quietly: t.hostRuns "A69: == on two Seqs compares their contents on every backend", 0
  t.bugFixed "A69: == on two Seqs compares their contents on every backend"

  # A71. `Self` inside an anonymous record in a group requirement was not
  # substituted at conformance, so such a requirement could never be met
  # (issue #160). Found writing sys.io.
  t.src """
group Source:
  fn pull({self: Self, max: int}) -> {next: Self, data: int}

type Mem = {pos: int}

fn pull({self: Mem, max: int}) -> {next: Mem, data: int}:
  let n = {pos: self.pos + max} Mem
  return {next: n, data: self.pos}

fn drain[S: Source]({s: S}) -> int:
  let c = {self: s, max: 2} pull
  return c.data

fn main() -> int:
  let m = {pos: 5} Mem
  return {s: m} drain
"""
  t.quietly: t.hostRuns "A71: Self inside a record in a group requirement is substituted", 5
  t.bugFixed "A71: Self inside a record in a group requirement is substituted"

  # A72. A generic bounded by a group could not hand its own type parameter to
  # another fn bounded by the same group: the inner bound was looked up against
  # the concrete provider by name (issue #161). Found writing sys.io.
  t.src """
group Source:
  fn pull({self: Self, max: int}) -> {next: Self, data: int}

type Mem = {pos: int}

fn pull({self: Mem, max: int}) -> {next: Mem, data: int}:
  let n = {pos: self.pos + max} Mem
  return {next: n, data: self.pos}

fn inner[S: Source]({s: S}) -> int:
  let c = {self: s, max: 2} pull
  return c.data

fn outer[S: Source]({s: S}) -> int:
  return {s: s} inner

fn main() -> int:
  let m = {pos: 5} Mem
  return {s: m} outer
"""
  t.quietly: t.hostRuns "A72: a group-bounded generic may call another bounded by the same group", 5
  t.bugFixed "A72: a group-bounded generic may call another bounded by the same group"

  # A73. A group requirement's declared effect was ignored when a generic body
  # called it: the body was charged the effect of whichever provider was in
  # scope, so a pure generic over an `[io]` contract was accepted (issue #162).
  # Found designing sys.io's streaming groups.
  t.src """
group Sink:
  fn put({self: Self, n: int}) -> Self [io]

type Counter = {total: int}

fn put({self: Counter, n: int}) -> Counter:
  return {total: self.total + n} Counter

fn emit[K: Sink]({k: K, n: int}) -> K:
  return {self: k, n: n} put

fn main() -> int:
  let s = {total: 1} Counter
  let t = {k: s, n: 4} emit
  return t.total
"""
  t.badCheck "a generic calling an [io] group requirement must declare [io]", "TK-EF01"
  t.bugFixed "a generic calling an [io] group requirement must declare [io]"

  # ...and when the group is declared in ANOTHER module than the generic.
  t.src """
import a

type Counter = {total: int}

fn put({self: Counter, n: int}) -> Counter:
  return {total: self.total + n} Counter

fn emit[K: Sink]({k: K, n: int}) -> K:
  return {self: k, n: n} put

fn main() -> int:
  let s = {total: 1} Counter
  let t = {k: s, n: 4} emit
  return t.total
"""
  t.addFile("a.tuck", """group Sink:
  fn put({self: Self, n: int}) -> Self [io]
""")
  t.badCheck "...also when the group is imported", "TK-EF01"
  t.bugFixed "...also when the group is imported"

  # A74. A group provider declared in the IMPORTING module was rejected (and on
  # Odin/D the generic called its own module's provider): the owner's `put` was
  # taken without asking whether it accepts the argument's type (issue #163).
  # Found writing file providers for sys.io's streaming groups.
  t.src """
import a

type S = {total: int}

fn put({self: S, n: int}) -> S:
  return {total: self.total + n * 2} S

fn main() -> int:
  let s = {total: 1} S
  let w = {bytes: 10} W
  let done = {k: s, n: 3} twice
  let other = {k: w, n: 3} twice
  return done.total * 100 + other.bytes - 1311
"""
  t.addFile("a.tuck", """group Sink:
  fn put({self: Self, n: int}) -> Self

type W = {bytes: int}

fn put({self: W, n: int}) -> W:
  return {bytes: self.bytes + n} W

fn emit[K: Sink]({k: K, n: int}) -> K:
  return {self: k, n: n} put

fn twice[K: Sink]({k: K, n: int}) -> K:
  let once = {k: k, n: n} emit
  return {k: once, n: n} emit
""")
  t.quietly: t.hostRuns "A74: a provider in the importing module serves its own type", 5
  t.bugFixed "A74: a provider in the importing module serves its own type"

  # A75. A generic fn calling another on the result of a first call failed when
  # both used the same type-parameter letter: the enclosing fn's own K was taken
  # for the callee's K echoed back (issue #164). Found writing sys.io.
  t.src """
fn inner[K]({k: K, n: int}) -> K:
  return k

fn outer[K]({k: K, n: int}) -> K:
  let once = {k: k, n: n} inner
  return {k: once, n: n} inner

fn main() -> int:
  return {k: 5, n: 1} outer
"""
  t.quietly: t.hostRuns "A75: a generic fn may reuse its callee's type-parameter letter", 5
  t.bugFixed "A75: a generic fn may reuse its callee's type-parameter letter"

  # A76. A task called with arguments as a statement ran on the main context on
  # Odin, so its first socket operation panicked "cannot await outside a
  # coroutine" (issue #165). `42-net-echo` was compile-gated only. Found
  # writing sys.net.
  t.src """
import net
import scheduler

actor Result [queue: 8]:
  code: int = 0
  ready: bool = false

  on put({c: int}):
    code = c
    ready = true

task probe({port: int}) -> void [io]:
  let c = {host: "127.0.0.1", port: port} net::connect
  if c.ok:
    Result send put {c: 3}
    return
  Result send put {c: 7}
  return

fn done() -> bool:
  return Result.ready

fn main() -> int [io]:
  {port: 1} probe
  Result.waitUntil {pred: :done}
  {} scheduler::stop
  return Result.code
"""
  t.quietly: t.runsOdin "A76: a task with arguments is spawned as a coroutine on Odin", 7
  t.bugFixed "A76: a task with arguments is spawned as a coroutine on Odin"

  # A77. On D, `discard` of an owned call result printed a bare `tuckOwnTmpN;`,
  # which dmd rejects as having no effect (issue #166). Found giving the D
  # runtime networking.
  t.src """
import seq

fn make() -> Seq[int]:
  return [1, 2, 3]

fn main() -> int:
  make discard
  return 0
"""
  t.quietly: t.hostRuns "A77: discarding an owned call result builds on every backend", 0
  t.bugFixed "A77: discarding an owned call result builds on every backend"

  # A78. A `.ok` guard narrowed a name but not a field path, so a record's
  # optional field could not be read after guarding it (issue #168). Found
  # writing platform.hal. Sound: re-binding or assigning the root forgets it,
  # and an OBJECT root does not narrow (a member may rewrite its fields).
  t.src """
type W:
  f: int?

fn g({w: W}) -> int:
  var r = w
  var left = 2
  for left > 0:
    if not r.f.ok:
      return 0
    let v = r.f.value
    r = {f: v + 1} W
    left = left - 1
  if r.f.ok:
    return r.f.value
  return 1

fn main() -> int:
  let w = {f: 5} W
  return {w: w} g
"""
  t.quietly: t.hostRuns "A78: a guard narrows a record's field path", 7
  t.bugFixed "A78: a guard narrows a record's field path"

  t.src """
type W:
  f: int?

fn g({w: W}) -> int:
  var v = w
  if v.f.ok:
    v = {f: none} W
    return v.f.value
  return 0

fn main() -> int:
  let w = {f: 5} W
  return {w: w} g
"""
  t.badCheck "...and re-assigning the root forgets it", "unhandled"
  t.bugFixed "...and re-assigning the root forgets it"

  t.src """
object Box:
  f: int?

  fn clear({self: Box}):
    self.f = none

fn g({b: Box}) -> int:
  if b.f.ok:
    return b.f.value
  return 0

fn main() -> int:
  return 0
"""
  # Until #290 it did not narrow at all, as a member may rewrite it. Now the
  # calls after the guard are asked whether one does (A328).
  t.okCheck "...and an object's field narrows too"
  t.bugFixed "...and an object's field narrows too"

  # A79. `r = f(r.b)` moved `r.b` into the call and then reset it AFTER the
  # new `r` was stored, wiping the new value's `b` (issue #167). Found writing
  # platform.hal (a retried I2C read lost its device).
  t.src """
import seq

group Stepper:
  fn bump({self: Self}) -> Self

type Box:
  n: int
  xs: Seq[int]

type Wrap[B]:
  b: B
  data: Seq[int]
  k: int

fn bump({self: Box}) -> Box:
  return {n: self.n + 1, xs: self.xs} Box

fn step[B: Stepper]({b: B}) -> Wrap[B]:
  let next = {self: b} bump
  let d: Seq[int] = [9]
  return {b: next, data: d, k: 1} Wrap

fn main() -> int:
  let xs: Seq[int] = [1, 2]
  let start = {n: 0, xs: xs} Box
  var r = {b: start} step
  r = {b: r.b} step
  return r.b.n
"""
  t.quietly: t.hostRuns "A79: re-binding a record from its own field keeps the new value", 2
  t.bugFixed "A79: re-binding a record from its own field keeps the new value"

  # A80. Odin: a free fn moving fields out of a by-value `self` wrote to the
  # parameter, which Odin forbids (issue #169). Every group provider has this
  # shape. Found writing platform.hal.
  t.src """
import seq

type Pin:
  level: int
  trace: Seq[int]
  script: Seq[int]
  step: int

type Sensed:
  pin: Pin
  level: int

fn sense({self: Pin}) -> Sensed:
  if self.step >= self.script.len:
    return {pin: self, level: self.level} Sensed
  let level = self.script[self.step]
  let next = {level: level, trace: self.trace, script: self.script, step: self.step + 1} Pin
  return {pin: next, level: level} Sensed

fn main() -> int:
  let s: Seq[int] = [4, 5, 6]
  let t: Seq[int] = []
  let p = {level: 0, trace: t, script: s, step: 0} Pin
  let a = {self: p} sense
  let b = {self: a.pin} sense
  return b.level
"""
  t.quietly: t.hostRuns "A80: a by-value self may give up its fields on every backend", 5
  t.bugFixed "A80: a by-value self may give up its fields on every backend"

  # A81. An inner `let` shadowing an outer local stored into the outer one: the
  # ownership pass's uniquify took a shadowing declaration for a reassignment
  # (issue #170). Found writing platform.net-lowpower.
  t.src """
import str

fn f({x: int}) -> int:
  if x > 0:
    let x = "abc"
    return {t: x} byteCount
  return x

fn g() -> int:
  var n = 10
  for i in 0 .. 2:
    var n = "a"
    n = n + "b"
    if {t: n} byteCount != 2:
      return 99
  n = n + 1
  return n

fn main() -> int:
  return {x: 3} f + g
"""
  t.quietly: t.hostRuns "A81: an inner let shadowing an outer local is a new variable", 14
  t.bugFixed "A81: an inner let shadowing an outer local is a new variable"

  # A82. An `extern [impl: ...]` shim worked only in the entry module: imported,
  # Nim called it through tuck_rt, Odin rebased its path one level short and D
  # had no -I for it (issue #171). Found writing sys.mmap.
  t.src """
import lib

fn main() -> int:
  return seven
"""
  t.addFile("lib.tuck", """extern [impl: nim "./lib_shim", odin "./shim", d "./lib_shim"]:
  fn seven() -> int
""")
  t.addFile("lib_shim.nim", "proc seven*(): int = 7\n")
  t.addFile("lib_shim.d", "module lib_shim;\nlong seven() { return 7; }\n")
  t.addFile("shim/lib_shim.odin", "package lib_shim\nseven :: proc() -> int { return 7 }\n")
  t.quietly: t.runs "A82: a shim named by an imported module is found (Nim)", 7
  t.bugFixed "A82: a shim named by an imported module is found (Nim)"

  # A83. `argCount`'s field `count` collided with std/seq's fn `count`, so the
  # result was unreadable in any module importing both (issue #172).
  t.src """
import seq
import sys

fn main() -> int [io: sys]:
  let n = argCount
  return n.total + 4
"""
  t.quietly: t.hostRuns "A83: argCount's result is readable beside std/seq", 4
  t.bugFixed "A83: argCount's result is readable beside std/seq"

  # A84. Odin/D: a variant of an imported sum named `...Kind` lost its module:
  # the emitters recovered the sum by stripping `Kind` off the enum's name
  # (issue #173). Found writing the hangman app (std.cli's ArgKind).
  t.src """
import a

fn main() -> int:
  let k = Fancy
  return {k: k} score
"""
  t.addFile("a.tuck", """type Kind:
  | Plain
  | Fancy

fn score({k: Kind}) -> int:
  if k == Fancy:
    return 7
  return 1
""")
  t.quietly: t.hostRuns "A84: an imported sum named Kind keeps its module", 7
  t.bugFixed "A84: an imported sum named Kind keeps its module"

  # A85. `argAt` was 1-based on Nim but 0-based on Odin and D (issue #174):
  # with no arguments, argAt 0 is the program and argAt 1 is empty.
  t.src """
import sys

fn main() -> int [io: sys]:
  let prog = {index: 0} argAt
  let first = {index: 1} argAt
  if prog.arg == "" or first.arg != "":
    return 1
  return 6
"""
  t.quietly: t.hostRuns "A85: argAt counts from the program on every backend", 6
  t.bugFixed "A85: argAt counts from the program on every backend"

  # A87. The else-branch of `if not r.ok:` did not narrow r (issue #176).
  # Found writing the guess app.
  t.src """
fn f({r: int?}) -> int:
  if not r.ok:
    return 0
  elif r.value > 5:
    return 2
  else:
    return r.value

fn main() -> int:
  let a: int? = 3
  let b: int? = none
  return {r: a} f * 10 + {r: b} f
"""
  t.quietly: t.hostRuns "A87: the else of a negated guard knows the value is present", 30
  t.bugFixed "A87: the else of a negated guard knows the value is present"

  t.src """
fn f({r: int?}) -> int:
  if not r.ok:
    return r.value
  return 0

fn main() -> int:
  return 0
"""
  t.badCheck "...and its then-branch still does not", "unhandled"
  t.bugFixed "...and its then-branch still does not"

  # A88. Two imports declaring one type name: the first one silently won
  # (issue #177). Found writing the wordfreq app (cli's Entry against map's
  # Entry[K, V]). Ruled 2026-10-22: each module's type is its own, and a bare
  # name two imports provide is an error the user resolves by qualifying.
  # Each module's fns return their own Entry.
  t.src """
import lefty
import righty

fn main() -> int:
  let l = makeLeft
  let r = makeRight
  return l.hits * 10 + r.size
"""
  t.addFile("lefty.tuck", """public:
  Entry
  makeLeft

type Entry:
  word: str
  hits: int

fn makeLeft() -> Entry:
  return {word: "a", hits: 3} Entry
""")
  t.addFile("righty.tuck", """public:
  Entry
  makeRight

type Entry:
  size: int

fn makeRight() -> Entry:
  return {size: 4} Entry
""")
  t.quietly: t.hostRuns "A88: two imports may each declare a type of one name", 34
  t.bugFixed "A88: two imports may each declare a type of one name"

  t.src """
import lefty
import righty

fn sizeOf({e: righty::Entry}) -> int:
  return e.size

fn main() -> int:
  let l = makeLeft
  let r = makeRight
  let e: lefty::Entry = {word: "b", hits: 1} lefty::Entry
  return l.hits * 10 + {e: r} sizeOf + e.hits
"""
  t.addFile("lefty.tuck", """public:
  Entry
  makeLeft

type Entry:
  word: str
  hits: int

fn makeLeft() -> Entry:
  return {word: "a", hits: 3} Entry
""")
  t.addFile("righty.tuck", """public:
  Entry
  makeRight

type Entry:
  size: int

fn makeRight() -> Entry:
  return {size: 4} Entry
""")
  t.quietly: t.hostRuns "...`mod::Entry` names one of them, in a type and a construction", 35
  t.bugFixed "...`mod::Entry` names one of them, in a type and a construction"

  t.src """
import lefty
import righty

fn main() -> int:
  let e = {word: "b", hits: 1} Entry
  return e.hits
"""
  t.addFile("lefty.tuck", """type Entry:
  word: str
  hits: int
""")
  t.addFile("righty.tuck", """type Entry:
  size: int
""")
  t.badCheck "...and a bare name both provide is refused, naming both", "TK-TY47.*lefty::Entry.*righty::Entry"

  # A89. A bare payload-free variant of a payload sum (`var o = Nothing`) was
  # emitted as its Kind enum's tag, not a value of the sum (issue #178).
  # Found writing the md2html app.
  t.src """
type Open:
  | Nothing
  | InList({tag: str})

fn depth({o: Open}) -> int:
  match o:
    Nothing: return 1
    InList: return 2

fn main() -> int:
  var o = Nothing
  let a = {o: o} depth
  o = {tag: "ul"} Open.InList
  let b = {o: o} depth
  o = Nothing
  let c = {o: o} depth
  return a * 10 + b + c * 100
"""
  t.quietly: t.hostRuns "A89: a bare variant of a payload sum is a value of the sum", 112
  t.bugFixed "A89: a bare variant of a payload sum is a value of the sum"

  # A90. A second `let` of a name in the SAME scope was read as a
  # reassignment and stored into the first, whatever its type (issue #179).
  # Found writing the jsonq app. The rebinding's own value reads the old one.
  t.src """
fn half({x: int}) -> int?:
  if x < 0:
    return none
  return x /i 2

fn f({x: int}) -> int:
  let n = x + 1
  let r = {x: n} half
  if not r.ok:
    return 0
  let n = {x: r.value} half
  if not n.ok:
    return 1
  let k = n.value
  let k = k * 10 + 1
  return k

fn main() -> int:
  return {x: 9} f
"""
  t.quietly: t.hostRuns "A90: a let may rebind a name already in this scope", 21
  t.bugFixed "A90: a let may rebind a name already in this scope"

  # A91. An imported payload sum: Odin spelled its variant structs, and D its
  # constructions, without the declaring module (issue #180). Found writing
  # the jsonq app, which matches on std.encoding's Json.
  t.src """
import shapes

fn widthOf({s: Shape}) -> int:
  var here = s
  match here:
    Dot: return 1
    Box: return here.w

fn main() -> int:
  let b = {w: 5} Shape.Box
  var d = Dot
  let w = b.w
  d = {w: 7} Shape.Box
  let e = Shape.Dot
  return {s: b} widthOf * 10 + {s: d} widthOf + {s: e} widthOf + w
"""
  t.addFile("shapes.tuck", """type Shape:
  | Dot
  | Box({w: int})
""")
  t.quietly: t.hostRuns "A91: an imported payload sum is matched and built on every backend", 63
  t.bugFixed "A91: an imported payload sum is matched and built on every backend"

  # A92. A bare call reached the first fn of its name ANYWHERE in the program
  # (issue #181): Odin and D qualified `greet` with `deep`, which only `mid`
  # imports, and the mangler renamed sys's extern `argCount` after deep's Tuck
  # fn. Found writing the spellcheck app (console's `readLine` called as
  # sys.io's generic one).
  t.src """
import sys
import near
import mid

fn main() -> int [io: sys]:
  let n = argCount
  let g = greet
  return n.total + g + midThing
"""
  t.addFile("deep.tuck", """fn argCount({x: int}) -> int:
  return x + 100

fn greet({who: str}) -> int:
  return 7
""")
  t.addFile("mid.tuck", """import deep

fn midThing() -> int:
  let a = {x: 1} argCount
  return a + {who: "x"} greet
""")
  t.addFile("near.tuck", """fn greet() -> int:
  return 40
""")
  t.quietly: t.hostRuns "A92: a bare call means the fn the caller imports, not one further down", 148
  t.bugFixed "A92: a bare call means the fn the caller imports, not one further down"

  # A93. A raise payload was synthesized with no expected types, so a variant
  # name two sums declare was ambiguous there and nowhere else (issue #182).
  # Found reviving the web-downloader app.
  t.src """
import console

type Link:
  | Dialing
  | Hungup

type Fault:
  | Stalled
  | Hungup

registry AppEv:
  | Faulted({fault: Fault})

on AppEv.Faulted({fault: Fault}) [io: console]:
  match fault:
    Stalled: {text: "stalled"} printLine
    Hungup: {text: "hung up"} printLine

fn main() -> int [io: console]:
  AppEv.raise Faulted {fault: Hungup}
  return 3
"""
  t.quietly: t.hostRuns "A93: a raise payload takes its event's field types", 3, "hung up"
  t.bugFixed "A93: a raise payload takes its event's field types"

  # A94. An [io] wait outside a task aborted at run time — "cannot await
  # outside a coroutine" — though the checker accepted the fn's [io: net]
  # (issue #183). Ruled: async code runs in any fn that declares the effect.
  # Main now lends its thread to the scheduler while it waits. Found writing
  # the serve app.
  t.src """
import net
import time

# main serves the connection itself, from a plain fn: its accept and recv wait
# while the client task runs. Before, an [io] wait outside a task aborted.
actor Result [queue: 8]:
  code: int = 0
  ready: bool = false

  on put({c: int}):
    code = c
    ready = true

task client({port: int}) -> void [io: net]:
  let c = {host: "127.0.0.1", port: port} connect
  if not c.ok:
    Result send put {c: 1}
    return
  {fd: c.value.fd, data: "ping"} send discard
  let r = {fd: c.value.fd, max: 16} recv
  {fd: c.value.fd} close
  if r.ok:
    if r.value.data == "pong":
      Result send put {c: 40}
      return
  Result send put {c: 3}
  return

fn answerOne({lfd: int}) -> int [io: net]:
  let c = {fd: lfd} accept
  if not c.ok:
    return 100
  let got = {fd: c.value.fd, max: 16} recv
  if not got.ok:
    return 101
  {fd: c.value.fd, data: "pong"} send discard
  {fd: c.value.fd} close
  if got.value.data == "ping":
    return 2
  return 102

fn done() -> bool:
  return Result.ready

# The backends may run at once, so each takes the first port it can have.
fn firstFree({from1: int}) -> {fd: int, port: int} [io: net]:
  var p = from1
  for p < from1 + 50:
    let l = {port: p} listen
    if l.ok:
      return {fd: l.value.fd, port: p}
    p = p + 1
  return {fd: 0 - 1, port: 0}

fn main() -> int [io: net, io: clock]:
  let l = {from1: 34611} firstFree
  if l.fd < 0:
    return 9
  {port: l.port} client
  let served = {lfd: l.fd} answerOne
  {ms: 5} sleepMs
  Result.waitUntil {pred: :done}
  {fd: l.fd} close
  return Result.code + served
"""
  t.quietly: t.hostRuns "A94: an [io] fn waits on the network outside a task", 42
  t.bugFixed "A94: an [io] fn waits on the network outside a task"

  # #126. A const typed as a named record: the stated type was never mangled
  # (ast_ops.ownTypes skipped dkConst), so D, which prints it, named an
  # undeclared `P`. Nim and Odin infer it from the value.
  t.src """
type P:
  x: int

const p: P = {x: 3} P

fn main() -> int:
  return p.x
"""
  t.quietly: t.hostRuns "#126: a const may be typed as a named record, on every backend", 3
  t.bugFixed "#126: a const may be typed as a named record, on every backend"

  # #93. On Odin, whose strings have no capacity, `s = s + x` copied the whole
  # string every time: quadratic (200k appends 1.5s; 2M about 270s, against
  # well under 0.1s on Nim and D). An append now grows the block geometrically
  # and writes into its slack. Each run is killed at 10s, which the quadratic
  # version is far past at this size; the content is checked too.
  t.src """
import str

fn main() -> int:
  var s = "<"
  var i = 0
  for i < 1000000:
    s = s + "ab"
    i = i + 1
  s = s + ">"
  if {t: s} byteCount != 2000002:
    return 1
  if {s: s, index: 1} charAt != "a" or {s: s, index: 1999999} charAt != "a":
    return 2
  if {s: s, index: 2000000} charAt != "b" or {s: s, index: 2000001} charAt != ">":
    return 3
  return 9
"""
  t.quietly: t.hostRuns "#93: a str grown by appends stays linear on Odin", 9
  t.bugFixed "#93: a str grown by appends stays linear on Odin"

  # A95. `[0; 32]` into `Array[Big, int]` with `const Big = 32` was "expects
  # Array[Big, int] but got Array[32, int]": a type compares an Array's size by
  # its text, and the fill literal kept its own. It now takes the
  # destination's spelling when the two agree in value, as a list does.
  t.src """
const Big = 32

fn main() -> int:
  let a: Array[Big, int] = [7; 32]
  return a[31]
"""
  t.quietly: t.hostRuns "A95: a fill literal fills an Array sized by a const", 7
  t.bugFixed "A95: a fill literal fills an Array sized by a const"

  # A96. A `pending` fn taking two fields did not build on any backend: every
  # stub took one generic `payload: T`, and the call site spreads a payload
  # into one argument per field (`put(1, "x")`), "extra argument given". A
  # record held in a variable was not spread at all. The stub now takes one
  # generic parameter per declared one, and the call records its params like
  # any fn's. Found running the web-downloader under `--mock` (#70).
  t.src """
errors [policy: continue]:
  on unhandled({code: u32, site: str}):
    ...

pending:
  fn put({a: int, b: str}) -> int

fn viaVar() -> int:
  let q = {a: 2, b: "y"}
  return q put

fn main() -> int:
  let r = {a: 1, b: "x"} put
  return r + {} viaVar + 3
"""
  t.quietly: t.hostRuns "A96: a two-field pending fn builds and runs its stub", 3,
                        "TUCK PENDING: put"
  t.bugFixed "A96: a two-field pending fn builds and runs its stub"

  # A97. `{...} task discard` on the Nim backend emitted `discard
  # tuckSpawnJobDrop(...)`, and the spawn is void: "has no type". A spawn
  # already drops the result nobody awaits, so the `discard` goes.
  t.src """
task work({n: int}) -> int:
  return n

fn main() -> int:
  {n: 1} work discard
  return 5
"""
  t.quietly: t.hostRuns "A97: discarding a spawned task builds on Nim", 5
  t.bugFixed "A97: discarding a spawned task builds on Nim"

  # A98. An object satisfying an interface from a module it imports had its
  # data hoisted into the generated `iface_variants` (A27), and every OTHER
  # module saw it through that data-only copy: no `satisfies` lines and no
  # members. So `{s: f} rate` was "does not declare satisfies AudioSource"
  # and `f.sampleRate` was "no field" anywhere but the object's own module.
  # The importer now sees it from its home module, and Odin and D name its
  # struct by the generated module and its members by the home one.
  t.src """
import audio
import codecs

fn rate({s: AudioSource}) -> int:
  return s.sampleRate

fn main() -> int:
  let f = Flac{bits: 16}
  return ({s: f} rate /i 1000) + (f.sampleRate /i 1000) - 96
"""
  t.addFile "audio.tuck", """
interface AudioSource:
  fn sampleRate({self: Self}) -> int
"""
  t.addFile "codecs.tuck", """
import audio

object Flac:
  satisfies AudioSource
  bits: int
  fn sampleRate({self: Flac}) -> int:
    return 96000
"""
  t.quietly: t.hostRuns "A98: an imported satisfier keeps its interface and members", 96
  t.bugFixed "A98: an imported satisfier keeps its interface and members"

  # A99. `match` on a str with string-literal arms never compiled: the pattern
  # printer (ast_query.genPatternStr) dropped the quotes, so `"GET":` became
  # `of GET:` / `case .GET:` / `case GET:` on the three backends. Found
  # writing the kv-store app's protocol parser (#107).
  t.src """
fn code({verb: str}) -> int:
  match verb:
    "GET": return 1
    "DEL": return 2
    _: return 3

fn main() -> int:
  return {verb: "DEL"} code + {verb: "nope"} code
"""
  t.quietly: t.hostRuns "A99: a match on a str with string arms", 5
  t.bugFixed "A99: a match on a str with string arms"

  # A100. A QUALIFIED call (`lib::add`) got no ownership treatment: the
  # ownership rules find a callee by name in `fnBodies`, which held bare names
  # only, so an argument was not moved into a parameter the callee consumes,
  # and both sides freed it — a crash on Nim. A call is qualified exactly when
  # the bare name is ambiguous, so this hit the code that most needed it.
  t.src """
import lib

fn main() -> int:
  let empty: Seq[str] = []
  var b = {items: empty} Bag
  for i in 0 ..< 3:
    b = {b: b, s: "x"} lib::add
  return b.items.len
"""
  t.addFile "lib.tuck", """
import seq

type Bag:
  items: Seq[str]

fn add({b: Bag, s: str}) -> Bag:
  var out = b
  out.items = {items: out.items, value: s} push
  return out
"""
  t.quietly: t.hostRuns "A100: a qualified call moves into a consuming parameter", 3
  t.bugFixed "A100: a qualified call moves into a consuming parameter"

  # A101. The same blind spot in the effect check: a fn declaring nothing
  # could print through `lib::shout` and check clean, while the bare `shout`
  # was TK-EF01. The effect table was keyed both ways; the call side only
  # ever read a bare name. One call key (`ast_ops.callKey`) for every pass,
  # and a stage check (`assertCallEdges`) that every call to a fn with a body
  # was resolved, whatever its spelling.
  t.src """
import lib

fn quiet() -> int:
  return {s: "x"} lib::shout

fn main() -> int:
  return {} quiet
"""
  t.addFile "lib.tuck", """
import console

fn shout({s: str}) -> int [io: console]:
  {text: s} printLine
  return 1
"""
  t.quietly: t.badCheck "A101: a qualified call carries its callee's effects", "TK-EF01"
  t.bugFixed "A101: a qualified call carries its callee's effects"

  # A102. A MOVED TWIN WAS NEVER CALLED ACROSS A MODULE. Odin and D emit a
  # container-threading fn twice, `f` (copies its argument) and `f_moved`
  # (consumes it), and `x = f(x, ..)` calls the twin. The pass that decides
  # that found the callee with `m.findFn(name)`, which searches the CURRENT
  # module only, so an imported fn was never seen as threading anything: every
  # `table = {t: table, ..} set` copied the whole table. A hashed Table's
  # k-nucleotide took 38s on Odin where the same program took 0.2s on Nim.
  # It asks `calleeDecl` now, the one answer every other pass uses.
  t.src """
import lib

fn main() -> int:
  var xs: Seq[int] = []
  for i in 0 ..< 4:
    xs = {bag: xs, x: i} add
  return xs.len
"""
  t.addFile "lib.tuck", """
fn add({bag: Seq[int], x: int}) -> Seq[int]:
  var out = bag
  out[0] = x
  return out
"""
  t.quietly: t.emitsOdin "A102: an imported threading fn is called through its twin",
                         r"tuckˑmodˑlib\.tuckˑfnˑadd_moved\("
  t.bugFixed "A102: an imported threading fn is called through its twin"

  # ...and the same fn spelled `lib::add` took the copying wrapper too: the
  # twin decision required a bare callee name.
  t.src """
import lib

fn main() -> int:
  var xs: Seq[int] = [1]
  for i in 0 ..< 4:
    xs = {bag: xs, x: i} lib::add
  return xs.len
"""
  t.addFile "lib.tuck", """
fn add({bag: Seq[int], x: int}) -> Seq[int]:
  var out = bag
  out[0] = x
  return out
"""
  t.quietly: t.emitsOdin "A102: a qualified threading call takes the twin too",
                         r"tuckˑmodˑlib\.tuckˑfnˑadd_moved\("
  t.bugFixed "A102: a qualified threading call takes the twin too"

  # A103 (found building std.reflect): a `match` inside a `match` arm made the
  # Odin emitter bind BOTH switches to `v`, so the outer subject's fields were
  # read from the inner one. A104: returning a local from an arm emitted
  # `switch &v in param`, which Odin rejects (a parameter is not addressable).
  t.src """
type Pair:
  | Two({a: int, b: int})
  | One({a: int})

type Flag:
  | On({n: int})
  | Off

fn pick({p: Pair, f: Flag}) -> int:
  match p:
    Two:
      match f:
        On: return p.a * 100 + p.b + f.n
        Off: return 0
    One: return p.a

fn keep({p: Pair}) -> Seq[int]:
  var out: Seq[int] = []
  match p:
    Two: return out
    One: return out

fn main() -> int:
  let one = {a: 1} Pair.One
  let k = {p: one} keep
  let two = {a: 2, b: 3} Pair.Two
  let lit = {n: 4} Flag.On
  let r = {p: two, f: lit} pick
  return r + k.len
"""
  t.quietly: t.runsOdin "A103: a match inside a match arm keeps each subject's fields", 207
  t.bugFixed "A103: a match inside a match arm keeps each subject's fields"
  t.quietly: t.omitsOdin "A104: returning a local from a match arm needs no by-address capture",
                         r"switch &v in p"
  t.bugFixed "A104: returning a local from a match arm needs no by-address capture"

  # A105 (found building std.net-http's client): when a module imports TWO
  # modules that each define a `put` satisfying the same group, the group's
  # conformance check resolves the wrong one: `Wire`'s `put` is judged against
  # `Mem`'s signature. The correct behaviour is the second satisfier is found.
  t.src """
import sinks
import wire

fn main() -> int:
  let w = {sent: 0} Wire
  let done = {k: w, n: 2} putTwice
  return done.sent
"""
  t.addFile "sinks.tuck", """
group Sink:
  fn put({self: Self, n: int}) -> Self

type Mem:
  total: int

fn put({self: Mem, n: int}) -> Mem:
  return {total: self.total + n} Mem

fn putTwice[K: Sink]({k: K, n: int}) -> K:
  let a = {self: k, n: n} put
  return {self: a, n: n} put
"""
  t.addFile "wire.tuck", """
import sinks

type Wire:
  sent: int

fn put({self: Wire, n: int}) -> Wire:
  return {sent: self.sent + n * 10} Wire
"""
  t.quietly: t.runs "A105: two imported satisfiers named alike each keep their group", 40
  t.bugFixed "A105: two imported satisfiers named alike each keep their group"

  # A106 (found building std.chrono's zones): a tail `match` whose arms are
  # themselves `match`es that return in every arm was wrapped in `return (...)`
  # as if it were a value, which no backend can print (Nim: a case expression
  # that never yields; Odin and D: a switch inside a ternary). An arm that is a
  # match returning in all its arms is control flow, like a bare `return`.
  t.src """
type Fit:
  | Exact
  | Skipped

fn same({a: Fit, b: Fit}) -> bool:
  match a:
    Exact:
      match b:
        Exact: return true
        _: return false
    Skipped:
      match b:
        Skipped: return true
        _: return false

fn main() -> int:
  let x = Fit.Skipped
  let y = Fit.Skipped
  let z = Fit.Exact
  if {a: x, b: y} same:
    if not {a: x, b: z} same:
      return 7
  return 1
"""
  t.quietly: t.runs "A106: a tail match of returning matches is control flow", 7
  t.bugFixed "A106: a tail match of returning matches is control flow"
  t.quietly: t.runsOdin "A106: a tail match of returning matches is control flow on Odin", 7
  t.bugFixed "A106: a tail match of returning matches is control flow on Odin"

  # A107: `not <optional>` passes the checker as if it were a bool, and every
  # backend then refuses the emitted code ("Operator '!' is only allowed on
  # boolean expressions"). The checker should say what the diagnostic for the
  # same mistake on a bare `let` already says: guard it with `.ok` first.
  t.src """
fn maybe({n: int}) -> bool?:
  if n > 0:
    return true
  return none

fn main() -> int:
  if not {n: 1} maybe:
    return 1
  return 0
"""
  t.quietly: t.badCheck "A107: an optional is not a condition", "\\.ok"
  t.bugFixed "A107: an optional is not a condition"

  # A108: `Seq + Seq` passes the checker, and every backend refuses the emitted
  # code. Until Seq concatenation exists the checker should refuse the `+`.
  t.src """
fn main() -> int:
  let a: Seq[int] = [1, 2]
  let b: Seq[int] = [3]
  let c = a + b
  return c.len
"""
  t.quietly: t.badCheck "A108: + on two Seqs is refused", "TK-TY"
  t.bugFixed "A108: + on two Seqs is refused"

  # A109 (found building std.encoding's TOML): `return {n: k} Sh.A` from a fn
  # declared `-> Sh?` wrapped the bare variant struct, so the Odin result was a
  # `TuckResult(Sh_A)` where `TuckResult(Sh)` was declared.
  t.src """
import seq

type Sh:
  | A({n: int})
  | B({items: Seq[int]})

fn mkA({k: int}) -> Sh?:
  if k > 0:
    return {n: k} Sh.A
  return none

fn grab({s: Sh?}) -> int:
  if not s.ok:
    return 0
  let inner = s.value
  match inner:
    A: return inner.n
    B: return 0

fn main() -> int:
  let a = {k: 3} mkA
  return {s: a} grab
"""
  t.quietly: t.runsOdin "A109: a payload variant returned from an optional fn is the union", 3
  t.bugFixed "A109: a payload variant returned from an optional fn is the union"

  # A110: moving a field out of `match s.value` where `s` is an optional
  # PARAMETER emits `s.value.(T).items = {}`, which Odin cannot assign to.
  # (Binding `let node = s.value` first avoids it.)
  t.src """
import seq

type Sh:
  | A({n: int})
  | B({items: Seq[int]})

fn mkB({k: int}) -> Sh?:
  var xs: Seq[int] = []
  xs = {items: xs, value: k} push
  let b = {items: xs} Sh.B
  return b

fn itemsOf({s: Sh?}) -> Seq[int]:
  var out: Seq[int] = []
  if s.ok:
    match s.value:
      B: out = s.value.items
      A: discard
  return out

fn main() -> int:
  let b = {k: 4} mkB
  let xs = {s: b} itemsOf
  return xs.len
"""
  t.quietly: t.runsOdin "A110: a field moved out of a match on an optional's value", 1
  t.bugFixed "A110: a field moved out of a match on an optional's value"

  # A111: the Odin `match` bound the payload as `v`, which silently shadowed a
  # PARAMETER named `v`: `return v` returned the matched value's payload.
  t.src """
type J:
  | N({n: int})
  | O({tag: int})

fn pick({root: J, v: J}) -> J:
  match root:
    O: return v
    N: return root

fn main() -> int:
  let a = {tag: 1} J.O
  let b = {n: 5} J.N
  let c = {root: a, v: b} pick
  match c:
    N: return c.n
    O: return 99
"""
  t.quietly: t.runsOdin "A111: a parameter named v survives a match on another parameter", 5
  t.bugFixed "A111: a parameter named v survives a match on another parameter"

  # A112: the effect of a call is looked up by its BARE NAME in one table for the
  # whole program, so a module is judged against whichever same-named fn another
  # module exports. `lib` imports only `m1` (a pure `grab`) and is refused for
  # `m2`'s [io] `grab`, which it never imported. The rule is that a name means
  # what the module's own imports say it means; where two imports could both
  # mean it, that is an explicit error naming both, never a quiet pick.
  t.src """
import lib
import m2

fn main() -> int [io]:
  let a = useIt
  let b = {n: 5} grab
  return a + b
"""
  t.addFile "m1.tuck", """
fn grab() -> int:
  return 1
"""
  t.addFile "m2.tuck", """
fn grab({n: int}) -> int [io]:
  return n
"""
  t.addFile "lib.tuck", """
import m1

fn useIt() -> int:
  return grab
"""
  t.quietly: t.okCheck "A112: a module's names mean what its own imports say"
  t.bugFixed "A112: a module's names mean what its own imports say"

  # A113: an imported GENERIC fn called as a method. `xs.push {7}` could not be
  # checked: the receiver did not fill the fn's first parameter (only fns
  # declared in the module itself did), and when it did, `Seq[int]` was
  # compared with `Seq[T]`, the payload's `value: T` never learned T, and the
  # result stayed `Seq[T]`. The receiver now solves the type parameters.
  t.src """
import seq

fn main() -> int:
  var xs: Seq[int] = []
  xs = xs.push {7}
  xs = xs.push {9}
  xs = xs.push {value: 1}
  return xs.len + xs[1]
"""
  t.quietly: t.runs "A113: an imported generic fn is callable as a method", 12
  t.bugFixed "A113: an imported generic fn is callable as a method"
  t.quietly: t.runsOdin "A113: an imported generic fn is callable as a method on Odin", 12
  t.bugFixed "A113: an imported generic fn is callable as a method on Odin"

  # A114 (#197): a field of an IMPORTED type never clashes with a fn the importer
  # declares. `fn size` and a stdlib `Stats.size` coexist; `s.size` reads the
  # field, because the receiver's type decides. A clash within one module is
  # still refused at the declaration.
  t.src """
import lib

fn size({n: int}) -> int:
  return n + 1

fn main() -> int:
  let s = mk
  return {n: s.size} size
"""
  t.addFile "lib.tuck", """
type Stats:
  size: int
  total: int

fn mk() -> Stats:
  return {size: 1, total: 2} Stats
"""
  t.quietly: t.runs "A114: an imported type's field does not clash with the importer's fn", 2
  t.bugFixed "A114: an imported type's field does not clash with the importer's fn"
  t.quietly: t.runsOdin "A114: an imported type's field does not clash with the importer's fn on Odin", 2
  t.bugFixed "A114: an imported type's field does not clash with the importer's fn on Odin"

  # A115 (#194): exponent float literals. `4.84e+00` lexed as `4.84` and a call of
  # `e`. `1.5e3`, `2.0e-05`, `6.02E23` and `1e9` are floats now; a lone `e`
  # after a number with no digit after it stays an identifier.
  t.src """
fn main() -> int:
  let a = 4.84143144246472090e+00
  let b = -6.90460016972063023e-05
  let c = 1.5e3
  let d = 2e2
  let e = 6.02E23
  let big: f64 = 1e9
  if a < 4.8 or a > 4.9:
    return 1
  if b > 0.0 or b < -0.0001:
    return 2
  if c != 1500.0:
    return 3
  if d != 200.0:
    return 4
  if e < 6.0e23 or e > 6.1e23:
    return 5
  if big != 1000000000.0:
    return 6
  return 0
"""
  t.quietly: t.runs "A115: exponent float literals", 0
  t.bugFixed "A115: exponent float literals"
  t.quietly: t.runsOdin "A115: exponent float literals on Odin", 0
  t.bugFixed "A115: exponent float literals on Odin"

  # A116 (found building core.bigint): an `int` passed where an `i64` parameter is
  # declared checks clean (and Nim converts it silently), but Odin refuses the
  # emitted call: "Cannot assign value of type 'int' to 'i64'". Numeric
  # conversions are named in Tuck (`^i64`), so the checker should refuse the
  # mismatch and say how to convert, as it does for `+` between different widths.
  t.src """
fn wide({n: i64}) -> i64:
  return n + 1

fn main() -> int:
  var total = 0
  for i in 1 .. 3:
    let w = {n: i} wide
    total = total + 1
  return total
"""
  t.quietly: t.badCheck "A116: an int is not an i64 argument without a conversion", "\\^i64|i64"
  t.bugOpen "A116: an int is not an i64 argument without a conversion"

  # A178 (audit E7): a fn named `main` in ANY module got the entry's all-effects
  # budget, so `lib::main` could print through a caller that declared nothing.
  # Only the entry module's top-level `main` has that budget, and the pipeline
  # asserts it was granted exactly once (assertMainBudgetOnce).
  t.src """
import lib

fn viaLib() -> int:
  return {} lib::main

fn main() -> int:
  return {} viaLib
"""
  t.addFile("lib.tuck", """import console
fn main() -> int:
  {text: "lib main io"} printLine
  return 1
""")
  t.quietly: t.badCheck "A178: only the entry module's main has the full effect budget", "TK-EF01"
  t.bugFixed "A178: only the entry module's main has the full effect budget"

  # A179 (audit T6): a match over an int or str with no catch-all was accepted;
  # a value outside the arms had no arm (Nim refused the build, Odin took the
  # last arm, D threw). Open domains end in `_`.
  t.src """
fn pick({n: int}) -> int:
  match n:
    | 0 -> return 1
    | 1 -> return 2
  return 0

fn main() -> int:
  return {n: 1} pick
"""
  t.quietly: t.badCheck "A179: a match over an int needs a catch-all", "catch-all"
  t.bugFixed "A179: a match over an int needs a catch-all"

  # A180 (audit T7): a match on a result/optional discarded the error silently
  # while `discard r` was refused. Test `.ok` or `match r.err`.
  t.src """
fn mi({n: int}) -> int?:
  if n < 0:
    return none
  return n

fn main() -> int:
  let r = {n: 3} mi
  match r:
    | _ -> return 1
  return 0
"""
  t.quietly: t.badCheck "A180: a match on an optional that names no case tests nothing", "TK-TY53"
  t.bugFixed "A180: a match on an optional that names no case tests nothing"

  # A181 (audit T8a): `Door.Locked` was refused for a sealed type, but the bare
  # spelling `Locked` reached the same value unchecked.
  t.src """
type Door [sealed]:
  | Closed
  | Open
  | Locked

  transitions:
    Closed -> Open
    Open -> Closed
    Closed -> Locked

fn mk() -> Door:
  return Locked

fn main() -> int:
  let d = mk
  return 0
"""
  t.quietly: t.badCheck "A181: a bare variant of a sealed type is not constructible directly", "Sealed Error"
  t.bugFixed "A181: a bare variant of a sealed type is not constructible directly"

  # A123 (audit E3a): an interface member could allocate under a
  # `[pure, no_alloc]` contract. A capability (`io`) is a permission an
  # implementation may use LESS of; a restriction (`pure`, `no_alloc`) is a
  # promise it must MAKE. One subset rule had been applied to both.
  t.src """
interface Animal:
  fn noise({self: Self}) -> int [pure, no_alloc]

object Dog:
  satisfies Animal
  name: str
  fn noise({self: Dog}) -> int:
    return 1

fn main() -> int:
  let d = {name: "rex"} Dog
  let a: Animal = d
  return a.noise
"""
  t.quietly: t.badCheck "A123: an implementation must carry the contract's restrictions", "promises \\[pure\\]|does not satisfy"
  t.bugFixed "A123: an implementation must carry the contract's restrictions"

  # A124 (audit Y9/Y10): operators were checked for AGREEMENT between their
  # sides, not for operand KIND: `not 5`, `-"x"`, `true < false`, `s - t` on
  # text and `5.5 % 2.0` all checked clean and each backend answered its own way.
  for (name, body) in [("not on an int", "let b = not 5\n  if b:\n    return 1"),
                       ("negating text", "let b = -\"x\"\n  if b == \"\":\n    return 1"),
                       ("ordering bools", "if true < false:\n    return 1"),
                       ("subtracting text", "let b = \"a\" - \"b\"\n  if b == \"\":\n    return 1"),
                       ("modulo of floats", "let b = 5.5 % 2.0\n  if b > 1.0:\n    return 1")]:
    t.src "fn main() -> int:\n  " & body & "\n  return 0\n"
    t.quietly: t.badCheck "A124: " & name & " is refused", "takes"
    t.bugFixed "A124: " & name & " is refused"

  # A125 (audit M9): two imports each declaring `fnsig Op`, then a call through
  # a slot of that type, died with a KeyError in the checker. A fnsig is a
  # nominal type like a `type`: type_identity gives each colliding one its
  # module's name (`f1::Op`), so each slot knows which signature it holds.
  t.src """
import f1
import f2

fn main() -> int:
  let c1 = {} mk1
  let c2 = {} mk2
  let x = {a: 1, b: 2} c1.op
  let y = {s: "ab"} c2.op
  return x + y
"""
  t.addFile("f1.tuck", """fnsig Op = {a: int, b: int} -> int
type Calc = {op: Op}
fn plus({a: int, b: int}) -> int:
  return a + b
fn mk1() -> Calc:
  return {op: :plus} Calc
""")
  t.addFile("f2.tuck", """fnsig Op = {s: str} -> int
type Calc2 = {op: Op}
fn slen({s: str}) -> int:
  return s.len
fn mk2() -> Calc2:
  return {op: :slen} Calc2
""")
  t.quietly: t.runs "A125: two imports' fnsigs of one name are two signatures", 5
  t.bugFixed "A125: two imports' fnsigs of one name are two signatures"
  t.quietly: t.runsOdin "A125: ...on Odin", 5
  t.bugFixed "A125: ...on Odin"

  # A126 (audit Y17): a type spelled inside a body (`let xs: Seq[P] = ...`)
  # never got its declaration edge before the checker used it, and lowering
  # asserted "has a declaration but no edge". Body-spelled types are resolved
  # with the declaration's, and the edge invariant now covers them.
  t.src """
type P = {x: int}

fn main() -> int:
  let xs: Seq[P] = [{x: 1}]
  return 0
"""
  t.quietly: t.okCheck "A126: a Seq of a named record annotated in a body checks"
  t.bugFixed "A126: a Seq of a named record annotated in a body checks"

  # A127 (audit M3): a const is in scope where it is declared or where its
  # declarer is imported DIRECTLY. `main` imports lib, lib imports deep, and
  # `Deep` was still reachable from main by bare name.
  t.src """
import lib

fn main() -> int:
  return Deep
"""
  t.addFile("lib.tuck", """import deep
fn l() -> int:
  return Deep
""")
  t.addFile("deep.tuck", """const Deep: int = 9
""")
  t.quietly: t.badCheck "A127: a const two imports away is not in scope", "not declared"
  t.bugFixed "A127: a const two imports away is not in scope"

  # A128 (audit E1): a call through a `fnsig` slot had no callee, so the effect
  # check found nothing to charge and an `[io]` fn stored in the slot ran from a
  # fn that declared none (and was not a suspend point in a task). The effect
  # bracket is now part of the fnsig: a stored fn must fit it, and a call
  # through the slot is charged with it. `assertCallEdges` fails the build when
  # a call through a slot carries no recorded contract.
  t.src """
import console

fnsig Act = {n: int} -> int
type Holder = {act: Act}

fn noisy({n: int}) -> int [io]:
  {text: "side effect"} printLine
  return n + 1

fn viaPlain({h: Holder}) -> int:
  return {n: 1} h.act

fn main() -> int:
  let h = {act: :noisy} Holder
  return {h} viaPlain
"""
  t.quietly: t.badCheck "A128: an [io] fn does not fit a fnsig slot without [io]", "expects Act but got .*\\[io\\]"
  t.bugFixed "A128: an [io] fn does not fit a fnsig slot without [io]"
  t.src """
import console

fnsig Act = {n: int} -> int [io]
type Holder = {act: Act}

fn noisy({n: int}) -> int [io]:
  {text: "side effect"} printLine
  return n + 1

fn viaPlain({h: Holder}) -> int:
  return {n: 1} h.act

fn main() -> int:
  let h = {act: :noisy} Holder
  return {h} viaPlain
"""
  t.quietly: t.badCheck "A128: a call through an [io] slot needs [io] in the caller", "TK-EF01"
  t.bugFixed "A128: a call through an [io] slot needs [io] in the caller"
  t.src """
fnsig Rule = {x: int} -> bool
fn small({x: int}) -> bool:
  return x < 10
fn test({r: Rule, x: int}) -> bool [pure]:
  return {x} r

fn main() -> int:
  if {r: :small, x: 3} test:
    return 1
  return 0
"""
  t.quietly: t.badCheck "A128: a [pure] fn may not call through a slot that does not promise [pure]", "TK-EF03"
  t.bugFixed "A128: a [pure] fn may not call through a slot that does not promise [pure]"

  # A129 (audit E3c): a call through an INTERFACE value resolved to no callee in
  # the restriction check, and an unknown callee is never a violation, so a
  # `[pure]` fn could dispatch to any member. It reaches the contract's
  # requirement now, which every satisfier keeps.
  t.src """
interface Animal:
  fn noise({self: Self}) -> int

object Dog:
  satisfies Animal
  name: str
  fn noise({self: Dog}) -> int:
    return 3

fn hear({a: Animal}) -> int [pure]:
  return a.noise

fn main() -> int:
  let d = {name: "rex"} Dog
  let a: Animal = d
  return {a} hear
"""
  t.quietly: t.badCheck "A129: a [pure] fn may not dispatch to an interface member that is not [pure]", "TK-EF03"
  t.bugFixed "A129: a [pure] fn may not dispatch to an interface member that is not [pure]"

  # A130 (audit E5): `Ev.raise Ping` runs every `on Ev.Ping` handler right
  # there (spec Part 10), but had no edge to them, so an `[io]` handler ran
  # from a fn that declared nothing. A raise carries its handlers' joint
  # contract: every capability any of them uses, the restrictions all make.
  t.src """
import console

registry Ev:
  | Ping({n: int})

on Ev.Ping({n: int}) [io]:
  {text: "handler did io"} printLine

fn raiser() -> void:
  Ev.raise Ping {n: 1}

fn main() -> int:
  {} raiser
  return 0
"""
  t.quietly: t.badCheck "A130: raising an event charges its handlers' effects", "TK-EF01"
  t.bugFixed "A130: raising an event charges its handlers' effects"

  # A131 (audit E13): a `..` step that calls a mutator resolves to a call that
  # is not in the tree, and the effect and restriction passes walked the tree,
  # so an `[io]` member ran from a `[pure]` fn. Passes ask `callSites` now,
  # and the edge invariant covers step calls.
  t.src """
import console

object Server:
  port: int
  fn bump({self: Server}) -> Server [io]:
    {text: "io in bump"} printLine
    return self

fn f() -> int [pure]:
  var s = {port: 1} Server
  s ..bump
  return s.port

fn main() -> int:
  return {} f
"""
  t.quietly: t.badCheck "A131: a `..` mutator step is a call the effect rules see", "TK-EF03"
  t.bugFixed "A131: a `..` mutator step is a call the effect rules see"

  # A132 (audit E10): a type's `invariant:` runs at every construction and
  # write, but the effect pass never visited it, so an `[io]` predicate made
  # every construction do I/O unseen. Invariants are effect-free.
  t.src """
import console

fn noisy({v: int}) -> bool [io]:
  {text: "io in invariant"} printLine
  return v > 0

type Pos:
  v: int
  invariant:
    {v: v} noisy

fn main() -> int:
  let p = {v: 3} Pos
  return p.v
"""
  t.quietly: t.badCheck "A132: an invariant may not do I/O", "invariant of 'Pos' may not do \\[io\\]"
  t.bugFixed "A132: an invariant may not do I/O"

  # A133 (audit E15): an actor field's initialiser runs when the actor starts,
  # before `main`, and was never budget-checked. It is effect-free.
  t.src """
import console

actor A [queue: 4]:
  v: int = {} noisyInt
  on poke():
    v += 1

fn noisyInt() -> int [io]:
  {text: "io at actor field init"} printLine
  return 1

fn main() -> int:
  return 0
"""
  t.quietly: t.badCheck "A133: an actor field initialiser may not do I/O", "initialiser of 'A.v' may not do \\[io\\]"
  t.bugFixed "A133: an actor field initialiser may not do I/O"

  # A134 (audit E12, E14): a task's restriction markers were never held, and a
  # task an IMPORT declares had no call edge, so the effect pass could not tell
  # its spawn from an unknown name. Task calls get edges like fn calls, and a
  # task's restrictions are checked like a fn's.
  t.src """
fn alloc() -> int:
  let xs = [1, 2]
  return xs.len

task tk() -> void [no_alloc]:
  let r = {} alloc
  return

fn main() -> int:
  return 0
"""
  t.quietly: t.badCheck "A134: a [no_alloc] task may not call an allocating fn", "'tk' is \\[no_alloc\\]"
  t.bugFixed "A134: a [no_alloc] task may not call an allocating fn"
  t.src """
import lib

fn sneaky() -> int [pure]:
  let r = {} slow
  return r.v

fn main() -> int:
  return {} sneaky
"""
  t.addFile("lib.tuck", """import console
task slow() -> {v: int} [io]:
  {text: "lib task start"} printLine
  return {v: 7}
""")
  t.quietly: t.badCheck "A134: a [pure] fn may not spawn an imported task", "spawns task 'slow'"
  t.bugFixed "A134: a [pure] fn may not spawn an imported task"

  # A135 (audit E6): `[pure]` held calls only, so a pure fn could send to an
  # actor, read another thread's actor fields, or take from a pool; and an
  # `[irq_safe]` fn could block in `waitUntil`. TK-EF12 holds the constructs.
  for (name, body) in [("sending", "Worker send job {n: 1}\n  return 0"),
                       ("reading an actor's field", "return Worker.processed"),
                       ("taking from a pool", "let h = Readings.acquire\n  if not h.ok:\n    return 0\n  Readings.release {h: h.value}\n  return 1")]:
    t.src """
actor Worker [queue: 4]:
  processed: int = 0
  on job({n: int}):
    processed += n

type Reading:
  value: u16

pool Readings = Reading [count: 4]

fn p() -> int [pure]:
  """ & body & """

fn main() -> int:
  return {} p
"""
    t.quietly: t.badCheck "A135: a [pure] fn may not touch shared state: " & name, "TK-EF12"
    t.bugFixed "A135: a [pure] fn may not touch shared state: " & name
  t.src """
actor Worker [queue: 4]:
  processed: int = 0
  on job({n: int}):
    processed += n

fn done() -> bool:
  return true

fn isr() -> void [irq_safe, no_alloc]:
  Worker.waitUntil {pred: :done}

fn main() -> int:
  return 0
"""
  t.quietly: t.badCheck "A135: an [irq_safe] fn may not wait on an actor", "TK-EF12"
  t.bugFixed "A135: an [irq_safe] fn may not wait on an actor"

  # A136 (audit E9): a `pending:` member of an object is a contract to come;
  # an `[io]` one did not charge its callers, since a pending member is not
  # among the members a call resolves to for codegen.
  t.src """
object App:
  id: int
  pending:
    fn fetchFeed({self: App}) -> int [io]

fn c({x: App}) -> int:
  return x.fetchFeed

fn main() -> int:
  return 0
"""
  t.quietly: t.badCheck "A136: a pending [io] member charges its callers", "TK-EF01"
  t.bugFixed "A136: a pending [io] member charges its callers"

  # A137 (audit O1b): `setAt` changes its `items` in place, but an extern could
  # not say so, and `zs.setAt {..}` on a `let` checked clean. `[writes: p]`
  # declares it; the argument must then be a place rooted at a `var`.
  t.src """
import seq

fn main() -> int:
  let ys: Seq[int] = [1, 2, 3]
  {items: ys, index: 0, value: 99} setAt
  return ys[0]
"""
  t.quietly: t.badCheck "A137: an extern that writes its argument needs a var", "cannot let 'setAt' change 'ys'"
  t.bugFixed "A137: an extern that writes its argument needs a var"
  t.src """
import seq

fn bump({xs: Seq[int]}) -> int:
  xs.setAt {index: 0, value: 99}
  return xs[0]

fn main() -> int:
  return {xs: [1, 2]} bump
"""
  t.quietly: t.badCheck "A137: ...nor a parameter", "TK-TY15"
  t.bugFixed "A137: ...nor a parameter"

  # A138 (audit O1c): a member whose only change to its object is
  # `self.recs.setAt {..}` was not classed as changing `self`, so it took
  # `self` by value (Nim refused the build), and a view of `s.recs[0]` taken
  # before the call outlived it on Odin and D, which read freed memory.
  t.src """
import seq

type Rec:
  tag: int
  items: Seq[int]

fn mk({n: int}) -> Rec:
  var s: Seq[int] = []
  s = s.push {value: n}
  s = s.push {value: n + 1}
  return {tag: n, items: s} Rec

object Store:
  recs: Seq[Rec]
  fn replace({self: Store}) -> void:
    let r2 = mk {n: 50}
    self.recs.setAt {index: 0, value: r2}

fn main() -> int:
  let r1 = mk {n: 1}
  var s: Store = {recs: [r1]} Store
  let v = s.recs[0]
  s.replace
  let a = v.items.at {index: 0}
  return a
"""
  t.quietly: t.runs "A138: a member writing self through an extern changes its object", 1
  t.bugFixed "A138: a member writing self through an extern changes its object"
  t.quietly: t.runsOdin "A138: ...and a view taken before it is not stale on Odin", 1
  t.bugFixed "A138: ...and a view taken before it is not stale on Odin"

  # A139 (audit O5): `let r = c.bump` built the member call through the
  # postfix path, which never registered it, so a member changing its object
  # ran on a `let`. Every member call is registered, and the checker asserts
  # it (unregisteredMemberCalls).
  t.src """
object Cnt:
  n: int
  fn bump({self: Cnt}) -> int:
    self ..n {self.n + 1}
    return self.n

fn main() -> int:
  let c = {n: 1} Cnt
  let r = c.bump
  return r * 10 + c.n
"""
  t.quietly: t.badCheck "A139: a self-changing member in value position needs a var", "cannot call 'bump' on 'c'"
  t.bugFixed "A139: a self-changing member in value position needs a var"

  # A140 (audit C3): slab ownership (TK-AC08) follows call edges, and three
  # calls had none: through a fn slot, through an interface value, and a
  # `waitUntil` predicate, which runs on the ACTOR's thread. A slab of main's
  # thread was reached from an actor through each.
  t.src """
type Node:
  data: int

slab Nodes = Node

fnsig Cb = {} -> int
type H = {cb: Cb}

fn touch() -> int:
  let r = Nodes.new {data: 1}
  let d = r.data
  Nodes.free {r: r}
  return d

actor W [queue: 8]:
  n: int = 0
  on go({h: H}):
    n += {} h.cb

fn main() -> int:
  let h = {cb: :touch} H
  W send go {h: h}
  return {} touch
"""
  t.quietly: t.badCheck "A140: a slab reached through a fn slot from an actor", "TK-AC08"
  t.bugFixed "A140: a slab reached through a fn slot from an actor"
  t.src """
type Node:
  data: int

slab Nodes = Node

actor Probe [queue: 8]:
  halted: bool = false
  on halt():
    halted = true

fn pred() -> bool:
  let a = Nodes.new {data: 1}
  Nodes.free {r: a}
  return Probe.halted

fn main() -> int:
  let n = Nodes.new {data: 2}
  Nodes.free {r: n}
  Probe send halt {}
  Probe.waitUntil {pred: :pred}
  return 0
"""
  t.quietly: t.badCheck "A140: a waitUntil predicate runs on the actor's thread", "actor 'Probe' reaches slab 'Nodes'"
  t.bugFixed "A140: a waitUntil predicate runs on the actor's thread"

  # A141 (audit E2/M4): the effect pass looked a callee's markers up in ONE
  # table for the whole program, keyed by bare name, so the last module to
  # declare `work` answered for every caller: x's `[no_alloc]` fn calling ma's
  # allocating `work` passed when the entry also imported mb, whose `work` is
  # `[no_alloc]`. Each module now sees its own imports' names, bare where the
  # checker gave that import the name (typecheck.moduleScopes).
  t.src """
import x
import mb

fn main() -> int:
  let e: Seq[int] = []
  let r = {xs: e} xna
  return 0
"""
  t.addFile("x.tuck", """import ma
fn xna({xs: Seq[int]}) -> Seq[int] [no_alloc]:
  return {xs} work
""")
  t.addFile("ma.tuck", """import seq
fn work({xs: Seq[int]}) -> Seq[int]:
  return {items: xs, value: 1} push
""")
  t.addFile("mb.tuck", """fn work({xs: Seq[int]}) -> Seq[int] [no_alloc]:
  return xs
""")
  t.quietly: t.badCheck "A141: a callee's effects are its own module's, not a namesake's", "x.tuck.*'xna' is \\[no_alloc\\] but calls 'work'"
  t.bugFixed "A141: a callee's effects are its own module's, not a namesake's"

  # A142 (audit M1): a module is known by its file name. A local `bits.tuck`
  # beside the entry and the stdlib's `bits.tuck` (which `random` imports)
  # were loaded as ONE module, and the program ran whichever body the backend
  # met first. Two files of one name are refused where both paths are known.
  t.src """
import bits
import random

fn main() -> int:
  let r = {a: 12, b: 10} bits::bitAnd
  let d = {seed: 5} newDice
  if r == 7:
    return 3
  return 0
"""
  t.addFile("bits.tuck", """fn bitAnd({a: u64, b: u64}) -> u64:
  return 7
""")
  t.quietly: t.badCheck "A142: two files of one module name are refused", "two modules are named 'bits'"
  t.bugFixed "A142: two files of one module name are refused"

  # A143 (audit M2): `type Thing` in one module and `object Thing` in another
  # were one type to every later stage, first copy wins. An object is a
  # nominal type like a `type`, told apart by its module.
  t.src """
import a
import b

fn main() -> int:
  let x = {} a::mkA
  let y = {} b::mkB
  return x.x + y.size
"""
  t.addFile("a.tuck", """type Thing:
  x: int
fn mkA() -> Thing:
  return {x: 4} Thing
""")
  t.addFile("b.tuck", """object Thing:
  s: str
  fn size() -> int:
    return s.len
fn mkB() -> Thing:
  return {s: "hello"} Thing
""")
  t.quietly: t.runs "A143: a type and an object of one name in two modules are two types", 9
  t.bugFixed "A143: a type and an object of one name in two modules are two types"
  t.quietly: t.runsOdin "A143: ...on Odin", 9
  t.bugFixed "A143: ...on Odin"

  # A144 (audit M19): `import ka {put -> putEntry}` took over `putEntry` when
  # another import already exported that name: a call meant for kb's ran ka's.
  # A rename onto a name another import brings in is refused.
  t.src """
import ka {put -> putEntry}
import kb

fn main() -> int:
  let r = {n: 1} putEntry
  return r
"""
  t.addFile("ka.tuck", """fn put({n: int}) -> int:
  return n + 1
""")
  t.addFile("kb.tuck", """fn putEntry({n: int}) -> int:
  return n + 100
""")
  t.quietly: t.badCheck "A144: a rename may not take a name another import exports", "already a fn of kb"
  t.bugFixed "A144: a rename may not take a name another import exports"

  # A145 (audit M8): two modules each declaring `group Keyed`: an importer of
  # both held the last one imported, and the first module's bounded fn was
  # checked against the other's requirements. A group is nominal, told apart
  # by its module like a type.
  t.src """
import g1
import g2
import p

fn main() -> int:
  let a = {n: 1} A
  let b = {s: "xy"} B
  let r1 = {x: a} use1
  let r2 = {x: b} use2
  return r1 + r2
"""
  t.addFile("g1.tuck", """group Keyed:
  fn keyOf({self: Self}) -> int
fn use1[T: Keyed]({x: T}) -> int:
  return {self: x} keyOf
""")
  t.addFile("g2.tuck", """group Keyed:
  fn nameOf({self: Self}) -> str
fn use2[T: Keyed]({x: T}) -> int:
  let s = {self: x} nameOf
  return s.len
""")
  t.addFile("p.tuck", """type A:
  n: int
fn keyOf({self: A}) -> int:
  return self.n
type B:
  s: str
fn nameOf({self: B}) -> str:
  return self.s
""")
  t.quietly: t.runs "A145: two modules' groups of one name are two groups", 3
  t.bugFixed "A145: two modules' groups of one name are two groups"
  t.quietly: t.runsOdin "A145: ...on Odin", 3
  t.bugFixed "A145: ...on Odin"

  # A146 (audit M14): an interface-bounded generic is cloned into the module
  # that calls it and checked again THERE, so a bare name in the library's
  # body meant the caller's own fn of that name, which ran instead (1002
  # expected, 7 computed). The clone spells each fn by the module that owns
  # it in the library's scope; one the caller cannot name is refused at the
  # call that asks for the clone.
  t.src """
import lib

object Foo:
  satisfies Src
  k: int
  fn v({self: Foo}) -> int:
    return self.k

fn helper({n: int}) -> int:
  return n + 5

fn main() -> int:
  let f = {k: 1} Foo
  let r = {x: f} run
  if r == 1002:
    return 0
  return 1
"""
  t.addFile("lib.tuck", """interface Src:
  fn v({self: Self}) -> int
fn helper({n: int}) -> int:
  return n + 1000
fn run[T: Src]({x: T}) -> int:
  let a = {n: 1} helper
  let b = {self: x} v
  return a + b
""")
  t.quietly: t.runs "A146: a generic's clone calls the library's fn, not the caller's namesake", 0
  t.bugFixed "A146: a generic's clone calls the library's fn, not the caller's namesake"
  t.quietly: t.runsOdin "A146: ...on Odin", 0
  t.bugFixed "A146: ...on Odin"
  t.src """
import lib

object Foo:
  satisfies Src
  k: int
  fn v({self: Foo}) -> int:
    return self.k

fn main() -> int:
  let f = {k: 1} Foo
  return {x: f} run
"""
  t.addFile("lib.tuck", """public:
  Src run

interface Src:
  fn v({self: Self}) -> int
fn secret({n: int}) -> int:
  return n + 1000
fn run[T: Src]({x: T}) -> int:
  let a = {n: 1} secret
  let b = {self: x} v
  return a + b
""")
  # The end state (ledger: "a restriction, not the end state"): the clone was
  # written in the library's scope, so it calls the library's private
  # `secret`; it was refused, asking the library to publish it. 1002 & 0xFF.
  t.quietly: t.hostRuns "A146: a clone calls the library's private fn", 234
  t.bugFixed "A146: a clone calls the library's private fn"
  t.src """
import lib

fn main() -> int:
  return {n: 1} lib::secret
"""
  t.addFile("lib.tuck", """public:
  Src run

interface Src:
  fn v({self: Self}) -> int
fn secret({n: int}) -> int:
  return n + 1000
fn run[T: Src]({x: T}) -> int:
  let a = {n: 1} secret
  let b = {self: x} v
  return a + b
""")
  t.quietly: t.badCheck "A146: ...but the caller itself still cannot name it", "secret"
  t.bugFixed "A146: ...but the caller itself still cannot name it"
  t.src """
import lib

object Foo:
  satisfies Src
  k: int
  fn v({self: Foo}) -> int:
    return self.k

fn main() -> int:
  let f = {k: 1} Foo
  return {x: f} run
"""
  t.addFile("util.tuck", """fn plus1000({n: int}) -> int:
  return n + 1000
""")
  t.addFile("lib.tuck", """import util
interface Src:
  fn v({self: Self}) -> int
fn run[T: Src]({x: T}) -> int:
  let a = {n: 1} plus1000
  let b = {self: x} v
  return a + b
""")
  t.quietly: t.hostRuns "A146: a clone calls a fn of the library's own import", 234
  t.bugFixed "A146: a clone calls a fn of the library's own import"

  # A147 (audit M13): `ea::conv` on an extern with `[emit: "toUpperAscii"]`
  # went out as `ea.conv`: the Nim emitter looked the emit name up by the
  # printed callee in a table keyed by bare name. It reads the declaration
  # the call reaches, so two modules' externs of one name keep their own.
  t.src """
import ea
import eb

fn main() -> int:
  let x = {s: "aB"} ea::conv
  let y = {s: "aB"} eb::conv
  if x == "AB" and y == "ab":
    return 7
  return 1
"""
  t.addFile("ea.tuck", """extern [impl: nim "std/strutils"]:
  fn conv({s: str}) -> str [emit: "toUpperAscii"]
""")
  t.addFile("eb.tuck", """extern [impl: nim "std/strutils"]:
  fn conv({s: str}) -> str [emit: "toLowerAscii"]
""")
  t.quietly: t.runs "A147: a qualified extern call keeps its own emit name", 7
  t.bugFixed "A147: a qualified extern call keeps its own emit name"

  # A148 (audit M16, C12): which actor a member or handler name belongs to was
  # one owner per NAME. Two actors each with a `bump` left the first unable to
  # call its own, and an imported actor's `tick`/`size` refused calls of the
  # importer's own top-level fns of those names. A name is the actor's inside
  # that actor, and the module's own fn everywhere else.
  t.src """
actor A [queue: 8]:
  n: int = 0
  fn bump() -> int:
    n += 1
    return n
  on go():
    let r = bump
    n += r

actor B [queue: 8]:
  m: int = 0
  fn bump() -> int:
    m += 10
    return m
  on go():
    let r = bump
    m += r

fn main() -> int:
  A send go {}
  B send go {}
  return 0
"""
  t.quietly: t.okCheck "A148: two actors may each have a member of one name"
  t.bugFixed "A148: two actors may each have a member of one name"
  t.src """
import act

fn tick({by: int}) -> int:
  return by + 1

fn size() -> int:
  return 5

fn main() -> int:
  let a = {by: 2} tick
  let b = {} size
  return a + b
"""
  t.addFile("act.tuck", """actor Ticker:
  n: int = 0
  on tick({by: int}) -> void:
    n = n + by
  fn size() -> int:
    return n
""")
  t.quietly: t.runs "A148: an imported actor's names do not take the importer's own fns", 8
  t.bugFixed "A148: an imported actor's names do not take the importer's own fns"

  # A149 (audit M5): a bare name two imports give two meanings. Two consts
  # read as "not declared"; a const in one and a fn in the other silently
  # took the fn. Both are a collision, said with both owners.
  t.src """
import a
import c2

fn main() -> int:
  return Size
"""
  t.addFile("a.tuck", """const Size: int = 10
fn width() -> int:
  return 3
""")
  t.addFile("c2.tuck", """const Size: int = 4
""")
  t.quietly: t.badCheck "A149: two imports' consts of one name collide", "'Size' is exported by 2 imports.*`a::Size` or `c2::Size`"
  t.bugFixed "A149: two imports' consts of one name collide"
  t.src """
import a
import c

fn main() -> int:
  return width
"""
  t.addFile("a.tuck", """const Size: int = 10
fn width() -> int:
  return 3
""")
  t.addFile("c.tuck", """const width: int = 4
""")
  t.quietly: t.badCheck "A149: an imported const and an imported fn of one name collide", "'width' is exported by 2 imports"
  t.bugFixed "A149: an imported const and an imported fn of one name collide"

  # A150 (audit M6): with arguments in front of it a name is a CALL (a field
  # is a value; a fn reference is invoked another way), so it means a fn:
  # the member of the object the payload's `self` names, else the module's
  # own fn, else an import's. It was chosen by the NAME alone, so an object's
  # member `count` took `{items: xs} count` and `xs.count` from std/seq's,
  # and an imported object's member took the bare name from every importer.
  t.src """
import seq

object Pile:
  items: Seq[int]
  fn count({self: Pile}) -> int:
    return 7

fn main() -> int:
  var xs: Seq[int] = [1, 2]
  let p = {items: xs} Pile
  let n = {items: xs} count
  let m = {self: p} count
  let k = p.count
  let j = xs.count
  return n * 1000 + m * 100 + k * 10 + j
"""
  t.quietly: t.runs "A150: a payload call picks the fn its payload is for", 212
  t.bugFixed "A150: a payload call picks the fn its payload is for"
  t.quietly: t.runsOdin "A150: ...on Odin", 212
  t.bugFixed "A150: ...on Odin"
  t.src """
import lib
import seq

fn main() -> int:
  var xs: Seq[int] = []
  xs = {items: xs, value: 4} push
  let b = {} mk
  return xs.count + b.count
"""
  t.addFile("lib.tuck", """object Bag:
  n: int
  fn count({self: Bag}) -> int:
    return self.n + 100
fn mk() -> Bag:
  return {n: 1} Bag
""")
  t.quietly: t.runs "A150: an imported object's member does not take an import's fn", 102
  t.bugFixed "A150: an imported object's member does not take an import's fn"

  # A151 (audit M21): a task another module declares built on no backend:
  # each asked "is this a task" of the calling module's own task names, so
  # the call went out as a plain call to a proc the stackless and stackful
  # runtimes never emit; and Odin and D booted and drained the scheduler only
  # when the entry module itself declared a task, so a spawn of an imported
  # one never ran. Task-ness comes from the call's edge (ast_query.
  # taskCallee), and the entry point asks the whole program.
  t.src """
import lib

fn main() -> int [io]:
  {n: 1} say
  {} beep
  let a = {n: 2} t
  let b = {n: 3} lib::t
  return a.r + b.r
"""
  t.addFile("lib.tuck", """import console
task say({n: int}) -> void [io]:
  {text: "said"} printLine
task beep() -> void [io]:
  {text: "beep"} printLine
task t({n: int}) -> {r: int}:
  return {r: n + 1}
""")
  t.quietly: t.outputs "A151: an imported task is spawned and awaited", "said\nbeep\n"
  t.bugFixed "A151: an imported task is spawned and awaited"
  t.quietly: t.runs "A151: ...and its result is the program's", 7
  t.bugFixed "A151: ...and its result is the program's"
  t.quietly: t.runsOdin "A151: ...on Odin", 7
  t.bugFixed "A151: ...on Odin"

  # A152 (class B): `mod::name` written bare parsed to the same node as the
  # reference `:mod::name`, so `lib::seven` typed as `() -> int` and a const
  # could not be named by its module at all (an M5 collision had no fix in
  # place). A bare qualified name is a value: a call of a nullary fn, or that
  # module's const.
  t.src """
import a
import c2

fn main() -> int:
  return a::Size + c2::Size + a::seven
"""
  t.addFile("a.tuck", """const Size: int = 10
fn seven() -> int:
  return 7
""")
  t.addFile("c2.tuck", """const Size: int = 4
""")
  t.quietly: t.runs "A152: a bare qualified name is a const or a call", 21
  t.bugFixed "A152: a bare qualified name is a const or a call"
  t.quietly: t.runsOdin "A152: ...on Odin", 21
  t.bugFixed "A152: ...on Odin"

  # A153 (class B): two modules' `interface Shape` were one contract, so a
  # value of b's was checked, and dispatched, against a's. An interface is
  # nominal like a type; a qualified one is renamed by the mangler, and the
  # marks the checker leaves for lowering carry that spelling.
  t.src """
import a
import b

fn main() -> int:
  let x = {} a::sa
  let y = {} b::sb
  return x.area + y.perim
"""
  t.addFile("a.tuck", """interface Shape:
  fn area({self: Self}) -> int
object Sq:
  satisfies Shape
  s: int
  fn area({self: Sq}) -> int:
    return self.s * self.s
fn sa() -> Shape:
  return {s: 3} Sq
""")
  t.addFile("b.tuck", """interface Shape:
  fn perim({self: Self}) -> int
object Ci:
  satisfies Shape
  r: int
  fn perim({self: Ci}) -> int:
    return self.r * 6
fn sb() -> Shape:
  return {r: 2} Ci
""")
  t.quietly: t.runs "A153: two modules' interfaces of one name are two contracts", 21
  t.bugFixed "A153: two modules' interfaces of one name are two contracts"
  t.quietly: t.runsOdin "A153: ...on Odin", 21
  t.bugFixed "A153: ...on Odin"

  # A154 (class B): `y.bump` on b's `Counter`, which has no `bump`, checked
  # clean because a's `Counter` has one, and failed in every backend. The
  # receiver's own type decides.
  t.src """
import a
import b

fn main() -> int:
  let y = {} b::mkB
  return y.bump
"""
  t.addFile("a.tuck", """object Counter:
  n: int
  fn bump() -> int:
    return n + 1
fn mkA() -> Counter:
  return {n: 1} Counter
""")
  t.addFile("b.tuck", """object Counter:
  m: str
  fn shout() -> str:
    return m
fn mkB() -> Counter:
  return {m: "hi"} Counter
""")
  t.quietly: t.badCheck "A154: an object's missing member is refused, not found on a namesake", "b::Counter has no field or member 'bump'"
  t.bugFixed "A154: an object's missing member is refused, not found on a namesake"

  # A155 (class B): two `actor Logger` in two modules were refused outright,
  # with nothing to write instead. An actor is nominal like a type: each is
  # sent to, read and waited on by its module's name.
  t.src """
import a
import b

fn main() -> int:
  a::Logger send log {n: 3}
  b::Logger send log {s: "hi"}
  a::Logger.waitUntil {pred: :seen}
  return a::Logger.count

fn seen() -> bool:
  return a::Logger.count == 3
"""
  t.addFile("a.tuck", """actor Logger:
  count: int = 0
  on log({n: int}) -> void:
    count = count + n
""")
  t.addFile("b.tuck", """actor Logger:
  text: str = ""
  on log({s: str}) -> void:
    text = s
""")
  t.quietly: t.runs "A155: two modules' actors of one name are two actors", 3
  t.bugFixed "A155: two modules' actors of one name are two actors"
  t.quietly: t.runsOdin "A155: ...on Odin", 3
  t.bugFixed "A155: ...on Odin"

  # A156 (class B, M7): a group requirement met by a fn another module
  # declares was looked up by its bare name, so a receiver whose provider sat
  # in an import (two imports each with a `keyOf`) found nothing or the wrong
  # one, and Odin's provider of a generic group (`Keyed[K]`) dropped `K`.
  t.src """
import g
import p1
import p2
type C:
  z: int
fn keyOf({self: C}) -> int:
  return self.z + 100
fn main() -> int:
  let a = {n: 1} A
  let b = {s: "xy"} B
  let c = {z: 5} C
  let ka = {x: a} use
  let kb = {x: b} use
  let kc = {x: c} use
  return ka + kb.len + kc
"""
  t.addFile("g.tuck", """group Keyed[K]:
  fn keyOf({self: Self}) -> K
fn use[T: Keyed[K], K]({x: T}) -> K:
  return {self: x} keyOf
""")
  t.addFile("p1.tuck", """type A:
  n: int
fn keyOf({self: A}) -> int:
  return self.n
""")
  t.addFile("p2.tuck", """type B:
  s: str
fn keyOf({self: B}) -> str:
  return self.s
""")
  t.quietly: t.runs "A156: a group requirement met in an imported module", 108
  t.bugFixed "A156: a group requirement met in an imported module"
  t.quietly: t.runsOdin "A156: ...on Odin", 108
  t.bugFixed "A156: ...on Odin"

  # A157 (class B, M10): a conversion to an imported alias, distinct or
  # wrapping type emitted the type's bare name on Odin and D, which never
  # merge another package's names into scope.
  t.src """
import lib
fn main() -> int:
  let a = {value: 25} Small
  let b = {value: 3} Ms
  let c = {value: 2} W
  return a ^int + b ^int + c ^int
"""
  t.addFile("lib.tuck", """type Small = u8
distinct Ms = u32 [trapping]
type W = u8 [wrapping]
""")
  t.quietly: t.runs "A157: a conversion to an imported alias or distinct type", 30
  t.bugFixed "A157: a conversion to an imported alias or distinct type"
  t.quietly: t.runsOdin "A157: ...on Odin", 30
  t.bugFixed "A157: ...on Odin"

  # A158 (class B, M17/M12): two spellings Nim folds to one name (`my_val`,
  # `myVal`) built on Odin and D and failed on Nim with "redefinition". The
  # rule is the language's: refused in every scope that reaches Nim intact.
  t.src """
fn my_val() -> int:
  return 1
fn myVal() -> int:
  return 10
fn main() -> int:
  return {} my_val + {} myVal
"""
  t.quietly: t.badCheck "A158: two top-level fns Nim folds to one", "TK-TY50"
  t.bugFixed "A158: two top-level fns Nim folds to one"
  t.src """
type P:
  max_x: int
  maxX: int
fn main() -> int:
  return 0
"""
  t.quietly: t.badCheck "A158: two fields Nim folds to one", "TK-TY50"
  t.bugFixed "A158: two fields Nim folds to one"
  t.src """
fn f({lo_w: int, loW: int}) -> int:
  return lo_w + loW
fn main() -> int:
  let a_b = 1
  return a_b
"""
  t.quietly: t.badCheck "A158: two params Nim folds to one", "TK-TY50"
  t.bugFixed "A158: two params Nim folds to one"
  t.src """
fn main() -> int:
  let a_b = 1
  let aB = 2
  return a_b * 100 + aB
"""
  t.quietly: t.badCheck "A158: two locals Nim folds to one", "TK-TY50"
  t.bugFixed "A158: two locals Nim folds to one"

  t.src """
import a_b
import ab
fn main() -> int:
  return {} a_b::val + {} ab::val
"""
  t.addFile("a_b.tuck", "fn val() -> int:\n  return 1\n")
  t.addFile("ab.tuck", "fn val() -> int:\n  return 10\n")
  t.quietly: t.badCheck "A158: two modules Nim folds to one", "TK-TY50"
  t.bugFixed "A158: two modules Nim folds to one"

  # A159 (class B, M18): `states:` named its protocol by a bare string looked
  # up program-wide, so two imports' `DbState` said "names no sum type", and
  # `states: a::DbState` did not parse.
  t.src """
import a
import b
resources:
  db [cap: 32, states: DbState]
fn main() -> int:
  return 0
"""
  t.addFile("a.tuck", """type DbState:
  | Open
  | Closed
  transitions:
    Open -> Closed
""")
  t.addFile("b.tuck", """type DbState:
  | Idle
  | Busy
  transitions:
    Idle -> Busy
""")
  t.quietly: t.badCheck "A159: a bare `states:` two imports declare is ambiguous", "TK-TY47"
  t.bugFixed "A159: a bare `states:` two imports declare is ambiguous"
  t.src """
import a
import b
resources:
  db [cap: 32, states: b::DbState]
fn main() -> int:
  return 0
"""
  t.addFile("a.tuck", """type DbState:
  | Open
  | Closed
  transitions:
    Open -> Closed
""")
  t.addFile("b.tuck", """type DbState:
  | Idle
  | Busy
  transitions:
    Idle -> Busy
""")
  t.quietly: t.okCheck "A159: `states: b::DbState` names b's protocol"
  t.bugFixed "A159: `states: b::DbState` names b's protocol"

  # A160 (class B, M24): a type only one module declares, written through its
  # module (`{key: 4} a::Entry`), was read as a call of a fn `Entry`; and
  # `{e: en} a::Shape.Dot` parsed as `({e: en} a::Shape).Dot`.
  t.src """
import a
import b
fn tag({s: a::Shape}) -> int:
  match s:
    Dot: return 100
    Line: return 20
fn main() -> int:
  let en = {key: 4} a::Entry
  let s1 = {e: en} a::Shape.Dot
  let s2 = {k: 30} a::Shape.Line
  let s3 = {n: 1} b::Shape.Dot
  let x: a::Entry = {key: 5} Entry
  return {s: s1} tag + {s: s2} tag + x.key + en.key
"""
  t.addFile("a.tuck", """type Entry:
  key: int
type Shape:
  | Dot({e: Entry})
  | Line({k: int})
""")
  t.addFile("b.tuck", """type Shape:
  | Dot({n: int})
""")
  t.quietly: t.runs "A160: a type written through its module", 129
  t.bugFixed "A160: a type written through its module"
  t.quietly: t.runsOdin "A160: ...on Odin", 129
  t.bugFixed "A160: ...on Odin"

  # A161 (class B, M20): two modules' private `mixin Tag` (or `pool Bufs`)
  # were refused as "declared more than once in this program". Each is its
  # module's, told apart like a type.
  t.src """
import m1
import m2
fn main() -> int:
  let a = {n: 0} A1
  let b = {n: 0} B1
  return a.label * 10 + b.label + {} take1 + {} take2
"""
  t.addFile("m1.tuck", """mixin Tag:
  fn label({self: Self}) -> int:
    return 1
object A1:
  + Tag
  n: int
pool Bufs = Array[4, u8] [count: 2]
fn take1() -> int:
  let b = Bufs.acquire
  if not b.ok:
    return 0
  Bufs.release {b.value}
  return 100
""")
  t.addFile("m2.tuck", """mixin Tag:
  fn label({self: Self}) -> int:
    return 2
object B1:
  + Tag
  n: int
pool Bufs = Array[8, u8] [count: 3]
fn take2() -> int:
  let b = Bufs.acquire
  if not b.ok:
    return 0
  Bufs.release {b.value}
  return 50
""")
  t.quietly: t.runs "A161: two modules' mixins and pools of one name", 162
  t.bugFixed "A161: two modules' mixins and pools of one name"
  t.quietly: t.runsOdin "A161: ...on Odin", 162
  t.bugFixed "A161: ...on Odin"

  # A162 (class B, M23): `type SessionsHandle` beside `pool Sessions` was
  # silently replaced by the pool's generated handle type.
  t.src """
type Session:
  clientId: u32
type SessionsHandle:
  mine: int
pool Sessions = Session [count: 4]
fn main() -> int:
  let h = {mine: 3} SessionsHandle
  return h.mine
"""
  t.quietly: t.badCheck "A162: a type named like a pool's generated handle", "TK-TY51"
  t.bugFixed "A162: a type named like a pool's generated handle"

  # A163 (class C, T1): a name narrowed on loop entry and un-narrowed in the
  # body (`r = {n: -1} mi`) was still narrowed at the top of the next
  # iteration, so `r.value` read a `none`. The body is checked again with it
  # un-narrowed. A `for r.ok:` guard is re-established each iteration and
  # stays narrowed.
  t.src """
fn mi({n: int}) -> int?:
  if n < 0:
    return none
  return n

fn main() -> int:
  var r = {n: 7} mi
  if not r.ok:
    return 1
  var s = 0
  for i in 0 .. 2:
    s = s + r.value
    r = {n: -1} mi
  return s
"""
  t.quietly: t.badCheck "A163: narrowing does not survive the loop back edge", "unhandled"
  t.bugFixed "A163: narrowing does not survive the loop back edge"
  t.src """
fn mi({n: int}) -> int?:
  if n < 0:
    return none
  return n - 1

fn main() -> int:
  var r = {n: 3} mi
  var s = 0
  for r.ok:
    s = s + r.value
    r = {n: r.value} mi
  return s
"""
  t.quietly: t.runs "A163: ...a `for r.ok:` guard still narrows every iteration", 2
  t.bugFixed "A163: ...a `for r.ok:` guard still narrows every iteration"

  # A164 (class C, T2/T3): a guard on a field outlived a write that reached it
  # by another way: through an alias of the same slab cell (`b = a;
  # b.next = none`), through `self ..slot {none}`, or inside a call of the
  # actor's own member that writes it. The read after it took a `none`.
  t.src """
type Node:
  data: int
  next: int?

slab Nodes = Node

fn main() -> int [io]:
  let a = Nodes.new {data: 1, next: 5}
  let b = a
  if not a.next.ok:
    return 1
  b.next = none
  let v = a.next.value
  Nodes.free {r: a}
  return v + 100
"""
  t.quietly: t.badCheck "A164: a write through a slab alias ends the guard", "unhandled"
  t.bugFixed "A164: a write through a slab alias ends the guard"
  t.src """
import scheduler

actor Cell:
  slot: int? = 3
  total: int = 0
  on go():
    if not slot.ok:
      return
    self ..slot {none}
    total = slot.value + 100

fn done() -> bool:
  return Cell.total == 100

fn main() -> int:
  Cell send go
  Cell.waitUntil {pred: :done}
  return Cell.total
"""
  t.quietly: t.badCheck "A164: `self ..slot {none}` ends the guard on `slot`", "unhandled"
  t.bugFixed "A164: `self ..slot {none}` ends the guard on `slot`"
  t.src """
import scheduler

actor Cell:
  slot: int? = 3
  total: int = 0
  fn wipe():
    slot = none
  on go():
    if not slot.ok:
      return
    wipe
    total = slot.value + 100

fn done() -> bool:
  return Cell.total == 100

fn main() -> int:
  Cell send go
  Cell.waitUntil {pred: :done}
  return Cell.total
"""
  t.quietly: t.badCheck "A164: a call of the actor's own member ends field guards", "TK-SC05"
  t.bugFixed "A164: a call of the actor's own member ends field guards"

  # A165 (class C, T10): TK-TY16 holes laundered through a second call, a
  # returned parameter or partial local, a fill on only one path, and a plain
  # assignment. The rule is the spec's: leaving a field out is fine, READING
  # it is the error — so each of these is a read the checker missed.
  t.src """
type P:
  a: int
  b: int

type Q:
  p: P

type S:
  | V({p: P})
  | W

fn readB({p: P}) -> int:
  return p.b

fn readViaTwo({p: P}) -> int:
  return {p: p} readB

fn ret({a: int}) -> P:
  let x = {a: a} P
  return x

fn ident({p: P}) -> P:
  return p

fn gid[T]({x: T}) -> T:
  return x

fn setB({p: P}) -> P:
  var q = p
  q.b = 5
  return q

fn main() -> int [io]:
  let x = {a: 1} P
  return {p: x} readViaTwo
"""
  t.quietly: t.badCheck "A165: a hole read two calls down", "TK-TY16"
  t.bugFixed "A165: a hole read two calls down"
  t.src """
type P:
  a: int
  b: int

type Q:
  p: P

type S:
  | V({p: P})
  | W

fn readB({p: P}) -> int:
  return p.b

fn readViaTwo({p: P}) -> int:
  return {p: p} readB

fn ret({a: int}) -> P:
  let x = {a: a} P
  return x

fn ident({p: P}) -> P:
  return p

fn gid[T]({x: T}) -> T:
  return x

fn setB({p: P}) -> P:
  var q = p
  q.b = 5
  return q

fn main() -> int [io]:
  let x = {a: 1} P
  let y = {p: x} ident
  return y.b
"""
  t.quietly: t.badCheck "A165: a parameter returned keeps its holes", "TK-TY16"
  t.bugFixed "A165: a parameter returned keeps its holes"
  t.src """
type P:
  a: int
  b: int

type Q:
  p: P

type S:
  | V({p: P})
  | W

fn readB({p: P}) -> int:
  return p.b

fn readViaTwo({p: P}) -> int:
  return {p: p} readB

fn ret({a: int}) -> P:
  let x = {a: a} P
  return x

fn ident({p: P}) -> P:
  return p

fn gid[T]({x: T}) -> T:
  return x

fn setB({p: P}) -> P:
  var q = p
  q.b = 5
  return q

fn main() -> int [io]:
  let y = {a: 1} ret
  return y.b
"""
  t.quietly: t.badCheck "A165: a partly built local returned keeps its holes", "TK-TY16"
  t.bugFixed "A165: a partly built local returned keeps its holes"
  t.src """
type P:
  a: int
  b: int

type Q:
  p: P

type S:
  | V({p: P})
  | W

fn readB({p: P}) -> int:
  return p.b

fn readViaTwo({p: P}) -> int:
  return {p: p} readB

fn ret({a: int}) -> P:
  let x = {a: a} P
  return x

fn ident({p: P}) -> P:
  return p

fn gid[T]({x: T}) -> T:
  return x

fn setB({p: P}) -> P:
  var q = p
  q.b = 5
  return q

fn main() -> int [io]:
  var x = {a: 1} P
  if x.a > 0:
    x.b = 2
  return x.b
"""
  t.quietly: t.badCheck "A165: a field filled in one branch", "TK-TY16"
  t.bugFixed "A165: a field filled in one branch"
  t.src """
type P:
  a: int
  b: int

type Q:
  p: P

type S:
  | V({p: P})
  | W

fn readB({p: P}) -> int:
  return p.b

fn readViaTwo({p: P}) -> int:
  return {p: p} readB

fn ret({a: int}) -> P:
  let x = {a: a} P
  return x

fn ident({p: P}) -> P:
  return p

fn gid[T]({x: T}) -> T:
  return x

fn setB({p: P}) -> P:
  var q = p
  q.b = 5
  return q

fn main() -> int [io]:
  var x = {a: 1} P
  for i in 0 .. 1:
    x.b = 2
  return x.b
"""
  t.quietly: t.badCheck "A165: a field filled in a loop body that may not run", "TK-TY16"
  t.bugFixed "A165: a field filled in a loop body that may not run"
  t.src """
type P:
  a: int
  b: int

type Q:
  p: P

type S:
  | V({p: P})
  | W

fn readB({p: P}) -> int:
  return p.b

fn readViaTwo({p: P}) -> int:
  return {p: p} readB

fn ret({a: int}) -> P:
  let x = {a: a} P
  return x

fn ident({p: P}) -> P:
  return p

fn gid[T]({x: T}) -> T:
  return x

fn setB({p: P}) -> P:
  var q = p
  q.b = 5
  return q

fn main() -> int [io]:
  let x = {a: 1} P
  var y = {a: 0, b: 0} P
  y = x
  return y.b
"""
  t.quietly: t.badCheck "A165: `y = x` gives y the holes of x", "TK-TY16"
  t.bugFixed "A165: `y = x` gives y the holes of x"
  t.src """
type P:
  a: int
  b: int

type Q:
  p: P

type S:
  | V({p: P})
  | W

fn readB({p: P}) -> int:
  return p.b

fn readViaTwo({p: P}) -> int:
  return {p: p} readB

fn ret({a: int}) -> P:
  let x = {a: a} P
  return x

fn ident({p: P}) -> P:
  return p

fn gid[T]({x: T}) -> T:
  return x

fn setB({p: P}) -> P:
  var q = p
  q.b = 5
  return q

fn main() -> int [io]:
  let x = {a: 1} P
  let f = {p: x} setB
  return f.b
"""
  t.quietly: t.okCheck "A165: ...a fn that sets the field before returning the copy fills it"
  t.bugFixed "A165: ...a fn that sets the field before returning the copy fills it"
  t.src """
type P:
  a: int
  b: int
fn main() -> int:
  var x = {a: 1} P
  if x.a > 0:
    x.b = 2
  else:
    x.b = 3
  return x.b
"""
  t.quietly: t.runs "A165: ...a field filled on both paths is filled", 2
  t.bugFixed "A165: ...a field filled on both paths is filled"

  # A166 (class C, O7/O4). O7: inside `Pile:`, `m = {n: 1} Msg.Gone` and
  # then `m.xs` read a field the value no longer has — an arm narrowed its
  # subject only for sums with `transitions:`. O4: `var m = q` was judged
  # q's final read although `q.xs.len` is read later inside an `if`, so Nim
  # moved q out and read an empty Seq (3, where Odin and D said 6).
  t.src """
import seq

type Msg:
  | Pile({xs: Seq[int]})
  | Gone({n: int})

fn initM({n: int}) -> Msg:
  return {xs: [7, 8, 9]} Msg.Pile

fn main() -> int:
  var m = {n: 0} initM
  var r = 0
  match m:
    Pile:
      let k = 0
      m = {n: 1} Msg.Gone
      r = m.xs.len + m.xs.at {index: 0}
    Gone:
      r = 100
  return r
"""
  t.quietly: t.badCheck "A166: the arm's subject reassigned has the new value's variant", "no field 'xs'"
  t.bugFixed "A166: the arm's subject reassigned has the new value's variant"
  t.src """
import seq

type Box:
  xs: Seq[int]

fn main() -> int:
  let q = {xs: [7, 8, 9]} Box
  var m = q
  var r = 0
  if r == 0:
    r = q.xs.len
  r = r + m.xs.len
  return r
"""
  t.quietly: t.runs "A166: a copy is no final read when a field is read in a later block", 6
  t.bugFixed "A166: a copy is no final read when a field is read in a later block"

  # A167 (class C, T8b/c): a tracked assignment let its WHOLE right-hand side
  # build sealed non-initial variants, so `s = {s: Sess.Done {..}} ident`
  # and even another sealed type's `Other.End` inside a call argument were
  # accepted. Only the construction the transition itself produces is exempt.
  t.src """
type Sess [sealed]:
  | Idle
  | Busy({n: int})
  | Done({n: int})

  transitions:
    Idle -> Busy
    Busy -> Done

fn ident({s: Sess}) -> Sess:
  return s

fn fresh() -> Sess:
  return Sess.Idle

fn main() -> int [io]:
  var s = Sess.Idle
  s = {s: Sess.Done {n: 41}} ident
  let t: Sess = fresh
  let a = match s:
    Idle: 0
    Busy: 1
    Done: s.n
  let b = match t:
    Idle: 0
    Busy: 1
    Done: 1
  return a + b
"""
  t.quietly: t.badCheck "A167: a sealed variant inside a call argument is not the transition", "Sealed Error"
  t.bugFixed "A167: a sealed variant inside a call argument is not the transition"
  t.src """
type Sess [sealed]:
  | Idle
  | Busy({n: int})

  transitions:
    Idle -> Busy

type Other [sealed]:
  | Start
  | End({n: int})

  transitions:
    Start -> End

fn fromOther({o: Other}) -> Sess:
  return Sess.Idle

fn main() -> int [io]:
  var s = Sess.Idle
  s = {o: Other.End {n: 3}} fromOther
  return 0
"""
  t.quietly: t.badCheck "A167: ...nor is another sealed type's variant", "Sealed Error"
  t.bugFixed "A167: ...nor is another sealed type's variant"

  # A168 (class D, T4/T5). T4: `return r` handed out `mg`'s F from a fn
  # declaring [error: E] — nothing compared the lists (Nim failed, Odin
  # returned, D threw). T5: `match r.err` lost its enum through a copy and an
  # imported fn, and where no enum is knowable (a `!T` parameter) a bare
  # `Nope:` arm was a binding that caught every error.
  t.src """
type E:
  | Bad

type F:
  | Oops
  | Other
  | Third

fn mg({n: int}) -> !{v: int} [io, error: F]:
  if n < 0:
    err F.Third
  return {v: n}

fn wrap({n: int}) -> !{v: int} [io, error: E]:
  let r = {n: n} mg
  return r

fn main() -> int [io]:
  let r = {n: -1} wrap
  if r.ok:
    return 0
  let c = match r.err:
    Bad: 10
  return c
"""
  t.quietly: t.badCheck "A168: errors passed on must be declared", "passes on errors of F"
  t.bugFixed "A168: errors passed on must be declared"
  t.src """
type LE:
  | Nope
  | Never

fn mf({n: int}) -> !{v: int} [io, error: LE]:
  if n < 0:
    err LE.Never
  return {v: n}

fn main() -> int [io]:
  let r = {n: -1} mf
  let r2 = r
  if r2.ok:
    return 0
  let c = match r2.err:
    Nope: 1
  return c + 40
"""
  t.quietly: t.badCheck "A168: a copy keeps its error enum", "missing LE.Never"
  t.bugFixed "A168: a copy keeps its error enum"
  t.src """
import lib

fn main() -> int [io]:
  let r = {n: -1} lib::mf
  if r.ok:
    return 0
  let c = match r.err:
    Nope: 10
  return c
"""
  t.addFile("lib.tuck", """type LE:
  | Nope
  | Never

type Color = {Red, Green, Blue}

type Shape:
  | Circle({r: int})
  | Square({s: int})

fn mi({n: int}) -> int?:
  if n < 0:
    return none
  return n

fn mf({n: int}) -> !{v: int} [io, error: LE]:
  if n < 0:
    err LE.Never
  return {v: n}
""")
  t.quietly: t.badCheck "A168: a `mod::fn` result keeps its error enum", "missing LE.Never"
  t.bugFixed "A168: a `mod::fn` result keeps its error enum"
  t.src """
type LE:
  | Nope
  | Never

fn mf({n: int}) -> !{v: int} [io, error: LE]:
  if n < 0:
    err LE.Never
  return {v: n}

fn look({r: !{v: int}}) -> int:
  if r.ok:
    return 0
  let c = match r.err:
    Nope: 1
  return c + 40

fn main() -> int [io]:
  let r = {n: -1} mf
  return {r: r} look
"""
  t.quietly: t.badCheck "A168: an unknown error arm is not a catch-all", "names an error"
  t.bugFixed "A168: an unknown error arm is not a catch-all"

  # A169 (class D, T16/T11). Match arms that could never run or did not mean
  # what they said: a misspelled variant read as a binding that caught every
  # value, an arm after a catch-all, a variant matched twice, a literal against
  # a sum; and a qualified arm `Door.Open:` was not counted. A decision table
  # took a row literal of the wrong type and a row result of the wrong type.
  t.src """
type Door:
  | Closed
  | Open
  | Locked

type Shape:
  | Circle({r: int})
  | Rect({w: int, h: int})

type Maybe[T]:
  | Some({v: T})
  | Nothing

type Colour = {Red, Green, Blue}

type Holder:
  st: Colour
  d: Door?

fn main() -> int [io]:
  let d = Door.Open
  let z = match d:
    Closed: 1
    Opn: 2
  return z
"""
  t.quietly: t.badCheck "A169: a misspelled variant is no binding", "not a variant of Door"
  t.bugFixed "A169: a misspelled variant is no binding"
  t.src """
type Door:
  | Closed
  | Open
  | Locked

type Shape:
  | Circle({r: int})
  | Rect({w: int, h: int})

type Maybe[T]:
  | Some({v: T})
  | Nothing

type Colour = {Red, Green, Blue}

type Holder:
  st: Colour
  d: Door?

fn main() -> int [io]:
  let d = Door.Open
  let z = match d:
    _: 1
    Open: 3
  return z
"""
  t.quietly: t.badCheck "A169: an arm after a catch-all can never run", "can never run"
  t.bugFixed "A169: an arm after a catch-all can never run"
  t.src """
type Door:
  | Closed
  | Open
  | Locked

type Shape:
  | Circle({r: int})
  | Rect({w: int, h: int})

type Maybe[T]:
  | Some({v: T})
  | Nothing

type Colour = {Red, Green, Blue}

type Holder:
  st: Colour
  d: Door?

fn main() -> int [io]:
  let d = Door.Open
  let z = match d:
    Closed: 1
    Open: 2
    Locked: 5
    Closed: 8
  return z
"""
  t.quietly: t.badCheck "A169: a variant matched twice", "matched twice"
  t.bugFixed "A169: a variant matched twice"
  t.src """
type Door:
  | Closed
  | Open
  | Locked

type Shape:
  | Circle({r: int})
  | Rect({w: int, h: int})

type Maybe[T]:
  | Some({v: T})
  | Nothing

type Colour = {Red, Green, Blue}

type Holder:
  st: Colour
  d: Door?

fn main() -> int [io]:
  let d = Door.Open
  let z = match d:
    0: 1
    _: 2
  return z
"""
  t.quietly: t.badCheck "A169: a literal cannot match a sum", "literal cannot match"
  t.bugFixed "A169: a literal cannot match a sum"
  t.src """
type Door:
  | Closed
  | Open
fn main() -> int:
  let d = Door.Open
  let z = match d:
    Door.Closed: 1
    Door.Open: 2
  return z
"""
  t.quietly: t.runs "A169: a qualified arm counts as its variant", 2
  t.bugFixed "A169: a qualified arm counts as its variant"
  t.src """
decision d5({n: int}) -> int:
  | "a" -> 1
  | _ -> 2

fn main() -> int [io]:
  return {n: 3} d5
"""
  t.quietly: t.badCheck "A169: a decision row literal has its input's type", "not a value of int"
  t.bugFixed "A169: a decision row literal has its input's type"
  t.src """
type Pri = {low, high}
type Act:
  | Fast
  | Slow

decision d6({p: Pri}) -> Act:
  | low -> Fast
  | high -> 5

fn main() -> int [io]:
  let a = {p: high} d6
  let z = match a:
    Fast: 1
    Slow: 2
  return z
"""
  t.quietly: t.badCheck "A169: a decision row yields the table's type", "yields int"
  t.bugFixed "A169: a decision row yields the table's type"

  # A170 (class E, O1a): `xs[0] ..v {7}` and `xs[0].v = 7` on a parameter
  # or a `let` were accepted — the mutability check found the root through
  # assignRoot, which stops at an index — and Odin and D changed the
  # caller's Seq. An element's field is part of the collection.
  t.src """
import seq
type Cell:
  v: int

fn f({xs: Seq[Cell]}) -> int:
  xs[0] ..v {7}
  return xs[0].v

fn main() -> int:
  let c = {v: 1} Cell
  var xs: Seq[Cell] = [c]
  let r = {xs: xs} f
  return r * 10 + xs[0].v
"""
  t.quietly: t.badCheck "A170: a chain write through a parameter's element", "TK-TY15"
  t.bugFixed "A170: a chain write through a parameter's element"
  t.src """
import seq
type Cell:
  v: int
fn main() -> int:
  let c = {v: 1} Cell
  let xs: Seq[Cell] = [c]
  xs[0].v = 3
  return xs[0].v
"""
  t.quietly: t.badCheck "A170: an assignment through a let's element", "TK-TY13"
  t.bugFixed "A170: an assignment through a let's element"

  # A171 (class E, O2/O3). O2: a view `let v = recs[0]` outlived a call of
  # the actor's own member `replace`, which wrote `recs` — Odin and D read
  # freed memory (0 for 1). O3: a `for` binding is a view of the collection
  # it walks, and the body replaced that element (`xs.setAt {index: 0, ..}`):
  # Nim read the new element (50), Odin and D freed memory (0). By value
  # semantics the loop walks the collection as it was: a copy, when the body
  # writes it.
  t.src """
import seq
import scheduler

type Rec:
  tag: int
  items: Seq[int]

fn mk({n: int}) -> Rec:
  var s: Seq[int] = []
  s = s.push {value: n}
  s = s.push {value: n + 1}
  return {tag: n, items: s} Rec

actor Store [queue: 8]:
  recs: Seq[Rec] = []
  res: int = 0
  done: bool = false

  fn replace():
    let r2 = mk {n: 50}
    recs.setAt {index: 0, value: r2}

  fn go():
    let v = recs[0]
    replace
    let a = v.items.at {index: 0}
    res = a

  on init():
    let r1 = mk {n: 1}
    recs = recs.push {value: r1}
    go
    done = true

fn ready() -> bool:
  return Store.done

fn main() -> int:
  Store send init {}
  Store.waitUntil {pred: :ready}
  return Store.res
"""
  t.quietly: t.runs "A171: a view ends at a call of the actor's own member", 1
  t.bugFixed "A171: a view ends at a call of the actor's own member"
  t.quietly: t.runsOdin "A171: ...on Odin", 1
  t.bugFixed "A171: ...on Odin"
  t.src """
import seq

type Rec:
  tag: int
  items: Seq[int]

fn mk({n: int}) -> Rec:
  var s: Seq[int] = []
  s = s.push {value: n}
  s = s.push {value: n + 1}
  return {tag: n, items: s} Rec

fn main() -> int:
  var xs: Seq[Rec] = []
  let r1 = mk {n: 1}
  xs = xs.push {value: r1}
  var total = 0
  for r in xs:
    let r2 = mk {n: 50}
    xs.setAt {index: 0, value: r2}
    let a = r.items.at {index: 0}
    total = total + a
  return total
"""
  t.quietly: t.runs "A171: a loop walks the collection as it was when the body writes it", 1
  t.bugFixed "A171: a loop walks the collection as it was when the body writes it"
  t.quietly: t.runsOdin "A171: ...on Odin, without reading freed memory", 1
  t.bugFixed "A171: ...on Odin, without reading freed memory"

  # A172 (class E, O6): a fire-and-forget task borrowed the caller's buffer
  # while the caller went on changing it (`xs.setAt`, `xs = xs.push`): Nim
  # crashed, Odin and D summed garbage. A task owns its parameters: the
  # caller hands over a copy (or moves its last use), and the task drops it.
  t.src """
import seq
import time
import scheduler

actor Sink [queue: 8]:
  total: int = 0
  seen: int = 0

  on take({xs: Seq[int]}):
    var t = 0
    for e in xs:
      t = t + e
    total = t
    seen = seen + 1

task worker({xs: Seq[int]}) -> void [io]:
  {ms: 20} sleepMs
  var t = 0
  for e in xs:
    t = t + e
  let ys = xs.push {value: t}
  Sink send take {xs: ys}

fn ready() -> bool:
  return Sink.seen == 1

fn main() -> int [io]:
  var xs: Seq[int] = [1, 2, 3]
  {xs: xs} worker
  xs.setAt {index: 0, value: 100}
  xs = xs.push {value: 1000}
  {ms: 100} sleepMs
  Sink.waitUntil {pred: :ready}
  return Sink.total
"""
  t.quietly: t.runs "A172: a task owns its parameters", 12
  t.bugFixed "A172: a task owns its parameters"
  t.quietly: t.runsOdin "A172: ...on Odin", 12
  t.bugFixed "A172: ...on Odin"

  # A165 guard: a call of a FN with a payload (`var g = {n: 6} graph`) is not
  # a partial construction — its result is complete, and returning it hands
  # back no holes (the first draft of A165 refused stdlib-project's graph and
  # todo-cli here).
  t.src """
type G:
  size: int
  adj: int
fn graph({n: int}) -> G:
  return {size: n, adj: 0} G
fn sample() -> G:
  var g = {n: 6} graph
  g.adj = 1
  return g
fn main() -> int:
  let g = sample
  return g.size + g.adj
"""
  t.quietly: t.runs "A165: ...a fn's result bound and returned has no holes", 7
  t.bugFixed "A165: ...a fn's result bound and returned has no holes"

  # A173 (class E, C1): `let a = Grow.name` read another actor's `str` field
  # as a temporary and MOVED it into the local, so the local and the actor
  # both freed it (an Odin segfault). The actor keeps its field; the local
  # gets a copy. (How such a read crosses threads is A322.)
  t.src """
actor Grow [queue: 8]:
  name: str = "hello"
  on go():
    name = "x"

fn main() -> int:
  let a = Grow.name
  return a.len
"""
  t.quietly: t.runs "A173: another actor's field read into a local is a copy", 5
  t.bugFixed "A173: another actor's field read into a local is a copy"
  t.quietly: t.runsOdin "A173: ...on Odin", 5
  t.bugFixed "A173: ...on Odin"

  # A174 (class F, Y12/Y13/Y14): each checked clean and no backend built it.
  # Y12: `let a: P = {x: 1}` — a literal at a place naming its type is that
  # type's construction. Y13: a generic `T` into a `T?` field, and an
  # `if c: 5 else: none` value bound as `int?`, were not wrapped. Y14: an
  # extra payload field to an imported extern became an extra argument;
  # spec §2.5 says extras are ignored.
  t.src """
import sys

type P = {x: int}

fn main() -> int:
  let a: P = {x: 1}
  return a.x
"""
  t.quietly: t.runs "A174: a record literal under its stated type is its construction", 1
  t.bugFixed "A174: a record literal under its stated type is its construction"
  t.quietly: t.runsOdin "A174: ...on Odin", 1
  t.bugFixed "A174: ...on Odin"
  t.src """
type Box[T] = {v: T?}
fn wrapBox[T]({x: T}) -> Box[T]:
  return {v: x} Box
fn pick({c: bool}) -> int?:
  let r: int? = if c: 5 else: none
  return r
fn main() -> int:
  let b = {x: 7} wrapBox
  let p = {c: true} pick
  let q = {c: false} pick
  var n = 0
  if b.v.ok:
    n = n + b.v.value
  if p.ok:
    n = n + p.value
  if q.ok:
    n = n + 100
  return n
"""
  t.quietly: t.runs "A174: a plain value into a `?T` is wrapped (generic field, if value)", 12
  t.bugFixed "A174: a plain value into a `?T` is wrapped (generic field, if value)"
  t.quietly: t.runsOdin "A174: ...on Odin", 12
  t.bugFixed "A174: ...on Odin"
  t.src """
import console
import sys

fn main() -> void [io]:
  {text: "x", extra: 3} printLine
  0 exit
"""
  t.quietly: t.runs "A174: an extra payload field to an imported extern is ignored", 0
  t.bugFixed "A174: an extra payload field to an imported extern is ignored"

  # A175 (class F, T14): `s with {n: 3}` on a sum type checked clean and no
  # backend built it. `with` replaces fields of a declared record (spec); a
  # sum has variants.
  t.src """
type Sess:
  | Idle
  | Busy({n: int})

fn main() -> int [io]:
  let s = Sess.Idle
  let t = s with {n: 3}
  let z = match t:
    Idle: 0
    Busy: t.n
  return z
"""
  t.quietly: t.badCheck "A175: `with` on a sum type is refused", "is a sum type"
  t.bugFixed "A175: `with` on a sum type is refused"

  # A176 (class G, Y2/Y3): a runtime trap stopped differently on each
  # backend. Division by zero: Nim 1, Odin 132 (SIGILL), D 136 (SIGFPE); the
  # minimum /i -1 faulted; out of bounds: Nim 1, Odin 132 (an `assert`,
  # stripped under -disable-assert), D 134 (abort, losing printed output).
  # Every one now stops at the site with a message and exit 1, as an overflow
  # trap and an invariant failure already did (ROADMAP S3.1).
  t.src """
fn main() -> int:
  let a = 5
  let z = 0
  return a /i z
"""
  t.quietly: t.runs "A176: integer division by zero exits 1", 1
  t.bugFixed "A176: integer division by zero exits 1"
  t.quietly: t.runsOdin "A176: division by zero on Odin", 1
  t.bugFixed "A176: division by zero on Odin"
  t.src """
fn main() -> int:
  let a: i32 = 0 - 2147483647 - 1
  let n: i32 = 0 - 1
  let r = a % n
  let q = a /i n
  return 0
"""
  t.quietly: t.runs "A176: the minimum /i -1 is an overflow trap, mod -1 is 0", 1
  t.bugFixed "A176: the minimum /i -1 is an overflow trap, mod -1 is 0"
  t.quietly: t.runsOdin "A176: minimum /i -1 on Odin", 1
  t.bugFixed "A176: minimum /i -1 on Odin"
  t.src """
import seq
fn main() -> int:
  let xs: Seq[int] = [1, 2, 3]
  let i = 3
  return {items: xs, index: i} at
"""
  t.quietly: t.runs "A176: out of bounds exits 1", 1
  t.bugFixed "A176: out of bounds exits 1"
  t.quietly: t.runsOdin "A176: out of bounds on Odin", 1
  t.bugFixed "A176: out of bounds on Odin"
  t.src """
import str
fn main() -> int:
  let o = {ch: ""} ord
  return 0
"""
  t.quietly: t.runsOdin "A176: ord of an empty str exits 1 on Odin", 1
  t.bugFixed "A176: ord of an empty str exits 1 on Odin"

  # A177 (class G, Y4-Y8, Y15, Y16): one program, three answers.
  # [saturating] clamped only at construction: `let r = a + b` wrapped on Nim
  # and Odin and D did not build (spec 4.1 says a store clamps, on a wider
  # intermediate). A trap named each host's type (`int8`/`i8`/`byte`).
  # `usize` did not exist on D; `0 .. top` with `top: u8` did not build on
  # Nim; the minimum literal (`-128` on an i8, `-9223372036854775808`) failed
  # on D or Nim; `x * 10.0` with `x: f32` was computed in f64 on Nim; D folded
  # `0.1 + 0.2` in 80-bit precision and refused a subnormal literal. A const
  # that divides by zero or overflows a narrow integer built on Odin only.
  t.src """
type Rpm = u16 [saturating]
type Temp = i8 [saturating]
type Engine:
  rpm: Rpm

fn main() -> int:
  let a = 60000 Rpm
  let b = a + a
  if b != 65535 Rpm:
    return 1
  let c = a - a - a
  if c != 0 Rpm:
    return 2
  var e = {rpm: a + a} Engine
  if e.rpm != 65535 Rpm:
    return 3
  e.rpm = a - a - a
  if e.rpm != 0 Rpm:
    return 4
  var acc = 65000 Rpm
  acc += 1000 Rpm
  if acc != 65535 Rpm:
    return 5
  let x = a + a - a
  if x != 60000 Rpm:
    return 6
  let t = 100 Temp
  let u = 0 Temp - t - t
  if u != (0 - 128) Temp:
    return 7
  return 0
"""
  t.quietly: t.hostRuns "A177: a [saturating] store clamps on every backend", 0
  t.bugFixed "A177: a [saturating] store clamps on every backend"
  t.src """
fn main() -> int:
  let a: i8 = 100
  let b = a + a
  return 0
"""
  t.quietly: t.hostRuns "A177: a trap names the Tuck type", 1, "Arithmetic overflow on i8: \\+"
  t.bugFixed "A177: a trap names the Tuck type"
  t.src """
fn main() -> int:
  let a: usize = 3
  let top: u8 = 255
  var n = 0
  for i in 0 .. top:
    n = n + 1
  let lo: i8 = -128
  let wide: int = -9223372036854775808
  if n != 256 or lo != -128 or wide >= 0:
    return 1
  return 0
"""
  t.quietly: t.hostRuns "A177: usize, a u8 range and minimum literals", 0
  t.bugFixed "A177: usize, a u8 range and minimum literals"
  t.src """
import str
import console
fn main() -> int [io]:
  let e: f32 = 16777216.0
  let f = e + 1.0
  let s = 0.1 + 0.2
  let sub = 1.0e-310 * 1.0
  {text: s.toStr} printLine
  {text: sub.toStr} printLine
  if f != e:
    return 1
  return 0
"""
  t.quietly: t.hostRuns "A177: float literals keep their width and IEEE f64", 0, "0.30000000000000004"
  t.bugFixed "A177: float literals keep their width and IEEE f64"
  t.quietly: t.hostRuns "A177: a subnormal literal", 0, "1e-310"
  t.bugFixed "A177: a subnormal literal"
  t.src """
const Z = 5 /i 0
fn main() -> int:
  return 0
"""
  t.quietly: t.badCheck "A177: a const dividing by zero is refused", "divides by zero"
  t.bugFixed "A177: a const dividing by zero is refused"
  t.src """
const A: u8 = 250
const B: u8 = A + 10
fn main() -> int:
  return 0
"""
  t.quietly: t.badCheck "A177: a narrow const that overflows is refused", "overflows u8"
  t.bugFixed "A177: a narrow const that overflows is refused"
  t.src """
const A: u8 = 250
const B: u8 = A + 5
const Q = 7 /i 2
fn main() -> int:
  return 0
"""
  t.okCheck "A177: ...and a const that fits, or divides by non-zero, is not"

  # A117 (found building alloc.lru): inside a generic fn, a value of type `V` going
  # into a `V?` field of a generic construction was not wrapped as present, so
  # no backend could print it (Nim: "got 'int' for ... expected TuckResult[int]").
  # A named type parameter reads as "flexible" to the checker, which skipped the
  # wrap; it is matched by name now.
  t.src """
type Box[V]:
  tag: int
  found: V?

fn wrap[V]({x: V}) -> Box[V]:
  return {tag: 1, found: x} Box

fn main() -> int:
  let b = {x: 5} wrap
  if not b.found.ok:
    return 1
  if b.found.value != 5:
    return 2
  return 0
"""
  t.quietly: t.runs "A117: a V into a V? field of a generic construction is present", 0
  t.bugFixed "A117: a V into a V? field of a generic construction is present"
  t.quietly: t.runsOdin "A117: a V into a V? field of a generic construction is present on Odin", 0
  t.bugFixed "A117: a V into a V? field of a generic construction is present on Odin"

  # A118 (found building alloc.lru): on D, a generic fn whose parameter is another
  # module's generic type (`fn f[V]({c: Cell[V]})`) could not be called: dmd and ldc
  # fail to deduce V through a renamed-import qualifier (`mod.Cell!(V)`), reporting
  # "undefined identifier V". Another module's template is applied through a
  # file-level alias now, which deduces.
  t.src """
import cell

type Wrap[V]:
  c: Cell[V]
  n: int

fn wrapIt[V]({c: Cell[V], n: int}) -> Wrap[V]:
  return {c: c, n: n} Wrap

fn main() -> int:
  let c: Cell[int] = {v: 4} Cell
  let w = {c: c, n: 2} wrapIt
  return w.n + w.c.v
"""
  t.addFile "cell.tuck", """
type Cell[T]:
  v: T
"""
  t.quietly: t.emitsD "", "alias \\S+ = \\S+Cell;"
  t.bugFixed "A118: another module's generic type is deducible on D"

  # A119-A122 were found writing the device programs (tests/metal/devices,
  # docs/bare-metal/PROGRAMS-2026-11-22.md).

  # A119: a bare record literal inside a list returned as Seq[T] passes the
  # checker and then fails the Nim build (an anonymous tuple where a seq of T
  # is expected). The same class as A49, so the same ruling applies: the
  # constructor is written out, and the checker says so (TK-TY45).
  t.src """
type P:
  a: int

fn ps() -> Seq[P]:
  return [{a: 1}, {a: 2}]

fn main() -> int:
  return ps.len
"""
  t.quietly: t.badCheck "", "TK-TY45"
  t.bugOpen "A119: a bare record literal in a returned list is refused (TK-TY45)"

  # A120: stating a local's type loses its variant, so a sealed transition
  # out of it is refused: `var m = M.Idle` then `m = {n: 1} M.Run` inside the
  # `Idle:` arm checks, but `var m: M = M.Idle` does not.
  t.src """
type M [sealed]:
  | Idle
  | Run({n: int})
  transitions:
    Idle -> Run
    Run -> Idle

fn main() -> int:
  var m: M = M.Idle
  match m:
    Idle:
      m = {n: 1} M.Run
    Run: return 1
  return 0
"""
  t.quietly: t.okCheck ""
  t.bugFixed "A120: a typed local keeps its variant for a sealed transition"

  # A121: a match whose arms are a void call and a `return` was refused as
  # "void vs unit"; `if` already treated both as statements (#148).
  t.src """
type K:
  | A
  | B

fn hello():
  let z = 1

fn h({k: K}):
  match k:
    A: hello
    B: return

fn main() -> int:
  {k: K.A} h
  return 3
"""
  t.quietly: t.hostRuns("", 3)
  t.bugFixed "A121: a void-call arm and a return arm agree"

  # A122: an empty list in a `with` update is refused for having no element
  # type (TK-TY20), though the field it replaces gives it one. The same list
  # in a constructor (`{values: [], n: 0} Fed`) checks.
  t.src """
type Fed:
  values: Seq[int]
  n: int

fn reset({f: Fed}) -> Fed:
  return f with {values: [], n: 0}

fn main() -> int:
  let f = {values: [1, 2], n: 4} Fed
  let g = {f: f} reset
  return g.values.len + 5
"""
  t.quietly: t.hostRuns("", 5)
  t.bugOpen "A122: an empty list in a `with` update takes the field's type"

  # A123: `field with {...}` on an actor field inside the actor's own member
  # fn checks clean, then every backend fails: the fields it copies are
  # printed as the bare name (`v.b`), not through the actor (`self.v.b`).
  # Found measuring the irrigation program's Garden actor.
  t.src """
type V:
  a: int
  b: int

actor Box [queue: 2]:
  v: V = {a: 1, b: 2} V
  fn zero():
    v = v with {a: 0}
  on go():
    zero

fn main() -> int:
  return 6
"""
  t.quietly: t.hostRuns("", 6)
  t.bugFixed "A123: `with` on an actor field inside a member fn builds"

  # A182 (the audit meets the 2026-11-22 registry rulings). A synchronous
  # raise runs its handlers here, so the raiser declares their effects (E5,
  # confirmed 2026-11-23) — but only the handlers its own module can see: a
  # driver's importers handle its events, and it cannot answer for them. An
  # event with a delivery kind only queues, so it carries nothing, and
  # interrupt code raises exactly those.
  t.src """
import console

registry Ev:
  | Ping()

on Ev.Ping() [io: console]:
  {text: "ping"} console::printLine

fn poke():
  Ev.raise Ping

fn main() -> int [io]:
  poke
  return 0
"""
  t.quietly: t.badCheck "A182: a raise declares what its own module's handlers do", "TK-EF01"
  t.bugFixed "A182: a raise declares what its own module's handlers do"
  t.src """
import console
import drv

on DrvEvents.Rx({b: int}) [io: console]:
  {text: "app"} console::printLine

fn main() -> int [io]:
  poke
  return 0
"""
  t.addFile "drv.tuck", """
registry DrvEvents:
  | Rx({b: int})

fn poke():
  DrvEvents.raise Rx {b: 7}
"""
  t.okCheck "A182: ...but not what an importer's handlers do"
  t.src """
import console

registry Ev:
  | Tick() [signal]

on Ev.Tick() [io: console]:
  {text: "tick"} console::printLine

fn onTimer() [irq_safe, no_alloc]:
  Ev.raise Tick

fn main() -> int [io]:
  return 0
"""
  t.okCheck "A182: ...and a queued event carries nothing, even from interrupt code"

  # A183 (class G, C6/C7): stackless hoisted every frame call out of its
  # statement, so a call on a path that may not run RAN: the untaken branch
  # of a value `if`, every arm of a value `match`, the right side of a false
  # `and` or a true `or`. And an operand left of a pause was read after it:
  # `count + {ms: 20} nap` saw the count the nap let change. Stackful was
  # right throughout, and all three backends were wrong the same way.
  t.src """
import console

fn say({text: str}) [io]:
  {text: text} console::printLine

fn tick({tag: str, v: int}) -> int [io]:
  {text: "tick " + tag} say
  return v

fn yes({tag: str}) -> bool [io]:
  {text: "yes " + tag} say
  return true

fn no({tag: str}) -> bool [io]:
  {text: "no " + tag} say
  return false

task t1({k: int}) -> {r: int} [io]:
  let v = if k > 5: {tag: "then", v: 1} tick else: 0
  let w = match k:
    1: {tag: "arm1", v: 1} tick
    2: {tag: "arm2", v: 2} tick
    _: 9
  if {tag: "L1"} no and {tag: "R1"} yes:
    {text: "bad"} say
  if {tag: "L2"} yes or {tag: "R2"} yes:
    {text: "ok"} say
  return {r: v + w}

fn main() -> int [io]:
  let r = {k: 1} t1
  return r.r
"""
  t.quietly: t.hostRuns "A183: a pause on a path not taken does not run", 1,
             "^tick arm1\\s+no L1\\s+yes L2\\s+ok\\s*$"
  t.bugFixed "A183: a pause on a path not taken does not run"
  t.src """
import time

actor Counter [queue: 8]:
  n: int = 0
  on bump():
    n = n + 1

fn nap({ms: u32}) -> int [io]:
  {ms: ms} time::sleepMs
  return 1

task bumper({k: int}) -> {r: int} [io]:
  let w = {ms: 5} nap
  Counter send bump {}
  return {r: 0}

task reader({k: int}) -> {r: int} [io]:
  let s = Counter.n + {ms: 50} nap
  return {r: s}

fn main() -> int [io]:
  {k: 7} bumper
  let a = {k: 0} reader
  return a.r
"""
  t.quietly: t.hostRuns "A183: an operand left of a pause is read before it", 1
  t.bugFixed "A183: an operand left of a pause is read before it"

  # A184 (class H). A `match` used as a value over a PAYLOAD sum built on Nim
  # and D but not Odin: its ternary compared the union against `SessKind`, an
  # enum only payload-free sums have. The union's variant is tested through
  # the sum's generated `_is_` procs now.
  t.src """
type Sess:
  | Idle
  | Open({id: int})
  | Done({code: int})

fn score({s: Sess}) -> int:
  let v = match s:
    Idle: 1
    Open: s.id
    Done: s.code
  return v

fn main() -> int:
  let a = {s: Sess.Open {id: 4}} score
  let b = {s: Sess.Idle} score
  return a + b
"""
  t.quietly: t.hostRuns "A184: a value match over a payload sum builds on Odin", 5
  t.bugFixed "A184: a value match over a payload sum builds on Odin"
  # A value whose own control flow writes a name — the subject reassigned in
  # an arm of `let z = match s:` — was read whole by the SSA mirror, the write
  # counted as a read, and the checker stopped: "the SSA mirror is malformed".
  # Since the ruling of 2026-11-24 (A192) a value-match arm may not be a
  # block, so this program is refused by its shape; the pin keeps that the
  # checker says so rather than reporting a malformed SSA mirror.
  t.src """
type D:
  | A({n: int})
  | B

fn main() -> int [io]:
  var s = D.A {n: 1}
  let z = match s:
    A:
      s = D.B
      0
    _: 1
  return z
"""
  t.quietly: t.badCheck "A184: a write inside a value's own control flow is not a read", "indented block is the statement form"
  t.bugFixed "A184: a write inside a value's own control flow is not a read"

  # A185 (class G, C15): a task awaited from an actor handler did not build
  # on Nim under stackless: "undeclared identifier: tuckSlExit". The emitted
  # module is `codeReordering`, and `tuckSlRet` found the frame's exit proc
  # by `mixin`, a dependency the reordering cannot see, so the stages landed
  # above it. The stage now passes `tuckSlExit` explicitly.
  t.src """
actor A [queue: 4]:
  n: int = 0
  on go():
    n += 1

task worker({k: int}) -> {r: int} [io]:
  A send go {}
  return {r: 1}

actor B [queue: 4]:
  m: int = 0
  on go():
    let r = {k: 1} worker
    m += r.r

fn main() -> int:
  B send go {}
  return 0
"""
  t.quietly: t.hostRuns "A185: a task awaited from an actor handler builds", 0
  t.bugFixed "A185: a task awaited from an actor handler builds"

  # A186 (class G, C8/C10/C17). Each built on two backends and failed on the
  # third. C8: `return err X` in a stackless frame on Nim wrapped the frame's
  # finish twice. C10: a pool handle type the user WROTE (`h: ReadingsHandle`)
  # reached Nim and Odin undeclared; only D's type mapper knew it was the
  # runtime's PoolHandle. C17: an actor with fields and no handlers had no
  # singleton on Nim, so reading `Grow.items` did not build.
  t.src """
import console

type Boom:
  | Bad

fn say({text: str}) [io]:
  {text: text} console::printLine

fn mayFail({n: int}) -> !{v: int} [io, error: Boom]:
  {text: "mayFail"} say
  if n > 1:
    return err Boom.Bad
  return {v: n}

task t1({k: int}) -> {r: int} [io]:
  let r = {n: k} mayFail
  if not r.ok:
    return {r: 99}
  return {r: r.value.v}

fn main() -> int [io]:
  let r = {k: 1} t1
  return r.r
"""
  t.quietly: t.hostRuns "A186: return err X from a stackless frame", 1, "mayFail"
  t.bugFixed "A186: return err X from a stackless frame"
  t.src """
type Reading:
  value: int

pool Readings = Reading [count: 2]

type Holder = {h: ReadingsHandle}

fn rel({h: ReadingsHandle}):
  Readings.release {h: h}

fn main() -> int:
  let h = Readings.acquire
  if not h.ok:
    return 100
  {h: h.value} rel
  return 0
"""
  t.quietly: t.hostRuns "A186: a written pool handle type is the runtime's", 0
  t.bugFixed "A186: a written pool handle type is the runtime's"
  t.src """
actor Grow [queue: 8]:
  name: str = "hello"
  items: Seq[int] = [1, 2, 3]

fn main() -> int:
  let a = Grow.name
  let c = Grow.items
  return a.len + c.len
"""
  t.quietly: t.hostRuns "A186: an actor with fields and no handlers", 8
  t.bugFixed "A186: an actor with fields and no handlers"

  # A187 (class G, c_member/b): `:bump` naming an actor's member fn checked
  # clean and built on no backend, inside the actor or out (a member needs
  # its actor's state: a reference to it is a bound method). Refused; a free
  # fn of the same name is still what a bare reference means.
  t.src """
fnsig Op = {} -> int
type Box = {op: Op}

actor A [queue: 8]:
  n: int = 0
  fn bump() -> int:
    n += 1
    return n
  on go():
    n += 1

fn main() -> int:
  A send go {}
  let c = {op: :bump} Box
  return {} c.op
"""
  t.quietly: t.badCheck "A187: a reference to an actor's member is refused", "member of actor 'A'"
  t.bugFixed "A187: a reference to an actor's member is refused"
  t.src """
fnsig Op = {} -> int
type Box = {op: Op}

actor A [queue: 8]:
  n: int = 0
  fn bump() -> int:
    n += 1
    return n
  on go():
    n += 1

fn bump() -> int:
  return 7

fn main() -> int:
  let c = {op: :bump} Box
  return {} c.op
"""
  t.okCheck "A187: ...but a free fn of the same name is referenced"

  # A188 (class G, C9). Under stackless, a frame local stated as an interface
  # (`let o: Runner = o0`) became a frame field of the VALUE's type (R1), and
  # wrapping into the interface no longer fit (no backend built it). And a
  # call through an interface whose member waits (`o.run`, [io]) ran on the
  # frame's own stack and the runtime stopped: no call edge reaches a
  # satisfier, so none was a frame. A stated type now wins for the field,
  # and such a dispatch runs on a helper stack.
  t.src """
import console

interface Runner:
  fn run({self: Self}) -> int

object R1:
  satisfies Runner
  k: int
  fn run({self: R1}) -> int:
    return self.k

fn say({text: str}) [io]:
  {text: text} console::printLine

task t1({k: int}) -> {r: int} [io]:
  let o0 = {k: 4} R1
  let o: Runner = o0
  {text: "mid"} say
  let c = o.run
  return {r: c}

fn main() -> int [io]:
  let r = {k: 1} t1
  return r.r
"""
  t.quietly: t.hostRuns "A188: a frame local stated as an interface", 4, "mid"
  t.bugFixed "A188: a frame local stated as an interface"
  t.src """
import console
import time

fn say({text: str}) [io]:
  {text: text} console::printLine

fn pausing({tag: str}) -> int [io]:
  {text: "pausing " + tag} say
  {ms: 3} time::sleepMs
  return 1

fnsig Op = {tag: str} -> int [io]
type Box = {op: Op}

interface Runner:
  fn run({self: Self}) -> int [io]

object R1:
  satisfies Runner
  k: int
  fn run({self: R1}) -> int [io]:
    let x = {tag: "iface"} pausing
    return x + self.k

fn generic[T]({x: T}) -> int [io]:
  let y = {tag: "generic"} pausing
  return y

task t1({k: int}) -> {r: int} [io]:
  let b = {op: :pausing} Box
  let a = {tag: "fnsig"} b.op
  let o0 = {k: 1} R1
  let o: Runner = o0
  let c = o.run
  let g = {x: 5} generic
  {text: "done"} say
  return {r: a + c + g}

fn main() -> int [io]:
  let r = {k: 1} t1
  return r.r
"""
  t.quietly: t.hostRuns "A188: an interface call that waits, in a task", 4, "pausing iface\\s+pausing generic\\s+done"
  t.bugFixed "A188: an interface call that waits, in a task"

  # A189 (class G, C14): under stackful, main awaiting a task that awaits a
  # child which SLEEPS hung on every backend. The parent's await yields in a
  # loop, so something was always ready, and main's await loop polled the
  # reactor only when nothing was: the child's timer never fired. The
  # reactor is polled on every step now. (Stackless parks the frame, and
  # was right.)
  t.src """
import time

task child({n: u32}) -> {r: int} [io]:
  {ms: n} time::sleepMs
  return {r: 1}

task parent({k: int}) -> {r: int} [io]:
  let a = {n: 5} child
  return {r: a.r + 2}

fn main() -> int [io]:
  let p = {k: 0} parent
  return p.r
"""
  t.quietly: t.hostRuns "A189: an await of a task awaiting a sleeping child", 3
  t.bugFixed "A189: an await of a task awaiting a sleeping child"

  # A190 (class I). An error inside an imported module named the ENTRY file
  # at the module's line (E18/M11): the whole-program name and registry
  # checks reported against the entry; each module's check now names its
  # own file. TK-TY41 dropped the sign (`-200` read "200"), a value `if` or
  # `match` with a returning branch said "int vs unit", and TK-EF02 fired for
  # a bare unused `[io]` only (Y19, EF02). A block-bodied `if` taken as a
  # value — the statement form by R2 — checked and built to a wrong value on
  # Odin and D; it is refused, saying so.
  t.src """
import drv

fn main() -> int:
  return 0
"""
  t.addFile "drv.tuck", """
fn my_val() -> int:
  return 1

fn myVal() -> int:
  return 2
"""
  t.quietly: t.badCheck "A190: an error in an import names the import's file", "drv\\.tuck:4:1.*TK-TY50"
  t.bugFixed "A190: an error in an import names the import's file"
  t.src """
fn main() -> int:
  let a: i8 = -200
  return 0
"""
  t.quietly: t.badCheck "A190: TK-TY41 keeps the sign", "-200 does not fit i8"
  t.bugFixed "A190: TK-TY41 keeps the sign"
  t.src """
fn f({c: bool}) -> int:
  let x = if c: 5 else: return 0
  return x

fn main() -> int:
  return {c: true} f
"""
  t.quietly: t.badCheck "A190: a returning branch in a value if says so", "else branch produces no value"
  t.bugFixed "A190: a returning branch in a value if says so"
  t.src """
fn main() -> int:
  let k = 3
  let v = if k > 5:
    1
  else:
    2
  return v
"""
  t.quietly: t.badCheck "A190: a block-bodied if is not a value", "statement form and has no value"
  t.bugFixed "A190: a block-bodied if is not a value"
  t.src """
fn main() -> int:
  let k = 3
  let v = if k > 5: 1 else: 2
  var w = 0
  if k > 5:
    w = 1
  else:
    w = 2
  return v + w
"""
  t.quietly: t.runs "A190: ...the value if and the statement if still work", 4
  t.bugFixed "A190: ...the value if and the statement if still work"

  # A191 (found with M14): a library declaring an interface-bounded generic
  # whose body calls a requirement in payload form (`{self: x} v`) did not
  # check at all when nothing in the program satisfied the interface yet:
  # the call fell to the flat signature table, which held a `v` only while
  # some satisfier existed. It is typed from the contract now.
  t.src """
import lib

fn main() -> int:
  return 0
"""
  t.addFile("lib.tuck", """interface Src:
  fn v({self: Self}) -> int
fn run[T: Src]({x: T}) -> int:
  let b = {self: x} v
  return b + 1
""")
  t.quietly: t.okCheck "A191: an uninstantiated generic's requirement call checks"
  t.bugFixed "A191: an uninstantiated generic's requirement call checks"

  # A192 (kept by the owner 2026-11-24: "less forms"): a value `match` is
  # written with inline arms, like a value `if` (R2/R3, examples/39: an
  # indented block is the statement form). An arm that was a block checked
  # clean and built on no backend; it is refused, nested or as a body's tail
  # match too. The statement match with block arms, and the inline value
  # match, are unchanged.
  t.src """
fn main() -> int:
  let n = 3
  let x = match n:
    1: 10
    _:
      let d = n * 2
      d + 1
  return x
"""
  t.quietly: t.badCheck "A192: a value match arm that is a block is refused", ":5:5.*match` arm that is an indented block"
  t.bugFixed "A192: a value match arm that is a block is refused"
  t.src """
fn pick({n: int}) -> int:
  match n:
    1: 10
    _:
      let d = n * 2
      d + 1

fn main() -> int:
  return {n: 3} pick
"""
  t.quietly: t.badCheck "A192: ...as a body's tail match too", "indented block is the statement form"
  t.bugFixed "A192: ...as a body's tail match too"
  t.src """
fn main() -> int:
  let n = 1
  let x = match n:
    1: match n:
      0: 1
      _:
        let z = n * 3
        z
    _: 7
  return x
"""
  t.quietly: t.badCheck "A192: ...and nested in an arm's value", "indented block is the statement form"
  t.bugFixed "A192: ...and nested in an arm's value"
  t.src """
fn pick({n: int}) -> int:
  match n:
    1: 10
    _: n * 2 + 1

fn main() -> int:
  let n = 3
  var x = 0
  match n:
    1: x = 10
    _:
      let d = n * 2
      x = d + 1
  let y = match n:
    1: 1
    _: 2
  return x + y + ({n: 3} pick)
"""
  t.quietly: t.hostRuns "A192: ...the statement match and inline value matches still run", 16
  t.bugFixed "A192: ...the statement match and inline value matches still run"

  # A193: an `if` used as a value with no `else`, one-line or block, checked
  # clean and built on no backend; it has no value when the condition is
  # false (examples/39 said so; nothing enforced it). The statement `if`
  # without `else` is unchanged.
  t.src """
fn main() -> int:
  let k = 3
  let v = if k > 5: 1
  return v
"""
  t.quietly: t.badCheck "A193: a value if with no else is refused", "has no `else`"
  t.bugFixed "A193: a value if with no else is refused"
  t.src """
fn main() -> int:
  let k = 3
  let v = if k > 5:
    let a = 1
    a
  return v
"""
  t.quietly: t.badCheck "A193: ...block-bodied too", "has no `else`"
  t.bugFixed "A193: ...block-bodied too"
  t.src """
fn main() -> int:
  let k = 3
  var w = 1
  if k > 5:
    w = 2
  if k < 5: w = w + 10
  return w
"""
  t.quietly: t.runs "A193: ...the statement if without else still runs", 11
  t.bugFixed "A193: ...the statement if without else still runs"

  # A194 (found re-validating #197): a bare record literal where a named
  # record type is stated built on no backend outside a `let x: P = {...}`
  # (the Y12 fix, A174, covered declarations only). Returned (`return {...}`
  # or a body's tail) from `-> P`, `-> P?`; assigned to a `var s: P` or to a
  # field of type P; and from an imported module. Each printed an anonymous
  # record where a P was declared. The checker makes it P's construction
  # (constructedAs), at every place that states the type.
  t.src """
type Stats = {size: int, count: int}

fn tail() -> Stats:
  {size: 5, count: 6}

fn opt({k: int}) -> Stats?:
  if k > 0:
    return {size: k, count: 1}
  return none

fn main() -> int:
  var s: Stats = {size: 1, count: 1}
  s = {size: 10, count: 20}
  let t = {} tail
  let o = {k: 2} opt
  var extra = 0
  if o.ok:
    extra = o.value.size
  return s.size + t.size + extra
"""
  t.quietly: t.hostRuns "A194: a bare record returned or assigned as a named record builds", 17
  t.bugFixed "A194: a bare record returned or assigned as a named record builds"
  t.src """
type Inner = {a: int}
type Outer = {inner: Inner, n: int}

fn main() -> int:
  var o: Outer = {inner: {a: 1}, n: 2}
  o.inner = {a: 40}
  var p = {} mk
  p = {inner: {a: 3}, n: 4}
  return o.inner.a + p.n

fn mk() -> Outer:
  return {inner: {a: 0}, n: 0}
"""
  t.quietly: t.hostRuns "A194: ...into a field, and nested", 44
  t.bugFixed "A194: ...into a field, and nested"
  t.src """
import lib197

fn main() -> int:
  let s = {} lib197::mk
  return s.size
"""
  t.addFile "lib197.tuck", """
type Stats = {size: int, count: int}

fn mk() -> Stats:
  return {size: 1, count: 2}
"""
  t.quietly: t.hostRuns "A194: ...returned from an imported module", 1
  t.bugFixed "A194: ...returned from an imported module"

  # --- A195-A202: values with a protocol, followed through `defer`, ---------
  # collections and every path (2026-11-30). Found probing whether the
  # system layer's per-value flow is sounder than the resource checks; each
  # states the correct behaviour.

  # A195: a `defer:` block runs at every exit, not where it is written. The
  # part-protocol walk checks it in place, so a lamp switched off at exit
  # reads as switched off before it was ever lit.
  t.src """
device Lamp:
  serves lightOn, lightOff
  protocol:
    start: Dark
    Dark -> Lit: lightOn
    Lit -> Dark: lightOff

device Board:

system S:
  lamp: Lamp
  board: Board
    phase: boot

  board -> lamp: lightOff, lightOn

fn lightOn() [fulfils: lamp]:
  return

fn lightOff() [fulfils: lamp]:
  return

fn main() -> int [fulfils: board]:
  defer:
    lightOff
    enter lamp: Dark
  lightOn
  enter lamp: Lit
  return 0
"""
  t.quietly: t.checkSilent "A195: a part's move in `defer:` happens at exit", "TK-SY15"
  t.bugFixed "A195: a part's move in `defer:` happens at exit"

  # A196: the same for one value of a handle type. (Since 2026-11-30 a
  # session is a sum value moved by reassignment; `defer:` runs it at exit.)
  t.src Broker & """
fn run() -> int [fulfils: app]:
  var a = {id: 1} connect
  defer:
    a = {s: a} close
  {s: a, v: 5} publish
  return 0
"""
  t.quietly: t.checkSilent "A196: a session closed in `defer:` is open until exit", "TK-SY15"
  t.bugFixed "A196: a session closed in `defer:` is open until exit"

  # A197: the same for a buffer lent back in `defer:`.
  t.src OwnedPingPong.replace("""    take Ping from stream
    phase = {phase: phase} fillPing
    lend Ping to stream""", """    take Ping from stream
    defer:
      lend Ping to stream
    phase = {phase: phase} fillPing""")
  t.quietly: t.checkSilent "A197: a buffer lent back in `defer:` is the CPU's until exit", "TK-SY16"
  t.bugFixed "A197: a buffer lent back in `defer:` is the CPU's until exit"

  # A198: a session put in a collection was no longer followed, so one taken
  # out was used in any state: here it is closed.
  t.src "import seq\n\n" & Broker & """
fn run() -> int [fulfils: app]:
  var xs: Seq[Session] = []
  var a = {id: 1} connect
  a = {s: a} close
  xs = {items: xs, value: a} push
  for x in xs:
    {s: x, v: 1} publish
  return 0
"""
  t.quietly: t.checkSays "A198: an item taken out of a collection is checked against its protocol",
    "TK-SY15.*publish"
  t.bugFixed "A198: an item taken out of a collection is checked against its protocol"

  # A199: a resource handle finished on one branch only. A handle is handed
  # over exactly once on every path (TK-TR06, ruled 2026-12-30), so it is an
  # error now, no longer TK-RS12's warning.
  t.src Slots & """
fn oneBranch({fd: int, c: bool}) -> int [resource: slot]:
  let @h = {fd: fd} take
  if h.ok:
    if c:
      finish @h.value, slot
    return 1
  return 0

fn main() -> int:
  return {fd: 1, c: true} oneBranch
"""
  t.quietly: t.badCheck "A199: a handle finished on one branch only is reported", "TK-TR06.*would be lost"
  t.bugFixed "A199: a handle finished on one branch only is reported"

  # A200: ...and one left open by an early return.
  t.src Slots & """
fn early({fd: int, c: bool}) -> int [resource: slot]:
  let @h = {fd: fd} take
  if h.ok:
    if c:
      return {h: h.value} use
    finish @h.value, slot
  return 0

fn main() -> int:
  return {fd: 1, c: true} early
"""
  t.quietly: t.badCheck "A200: a handle left open by an early return is reported", "TK-TR06.*would be lost"
  t.bugFixed "A200: a handle left open by an early return is reported"

  # A201: a handle finished twice passes the check; the run stops with
  # "TUCK RESOURCE [slot]: finish of slot 0, which nobody holds".
  t.src Slots & """
fn twice({fd: int}) -> int [resource: slot]:
  let @h = {fd: fd} take
  if h.ok:
    finish @h.value, slot
    finish @h.value, slot
  return 0

fn main() -> int:
  return {fd: 1} twice
"""
  t.quietly: t.badCheck "A201: a handle finished twice is refused", "TK-RS13"
  t.bugFixed "A201: a handle finished twice is refused"

  # A202: a handle used after it is finished passes, and nothing at run
  # time notices either.
  t.src Slots & """
fn after({fd: int}) -> int [resource: slot]:
  let @h = {fd: fd} take
  if h.ok:
    finish @h.value, slot
    return {h: h.value} use
  return 0

fn main() -> int:
  return {fd: 1} after
"""
  t.quietly: t.badCheck "A202: a handle used after it is finished is refused", "TK-RS"
  t.bugFixed "A202: a handle used after it is finished is refused"

  # A203: a sum type's transitions are not followed around a loop's back
  # edge: the second pass goes Locked -> Open, which no edge allows.
  t.src """
type Door:
  | Closed
  | Open
  | Locked
  transitions:
    Closed -> Open
    Open -> Closed
    Closed -> Locked

fn main() -> int:
  var d = Door.Closed
  var n = 0
  for n < 3:
    n += 1
    d = Door.Open
    d = Door.Closed
    d = Door.Locked
  return 0
"""
  t.quietly: t.badCheck "A203: a transition is checked around a loop's back edge", "Locked -> Open"
  t.bugFixed "A203: a transition is checked around a loop's back edge"

  # A204: ...and a reassignment in `defer:` is checked where it is written:
  # the wrong edge is Open -> Locked at exit, reported as Locked -> Open on
  # the line after the defer.
  t.src """
type Door:
  | Closed
  | Open
  | Locked
  transitions:
    Closed -> Open
    Open -> Closed
    Closed -> Locked

fn main() -> int:
  var d = Door.Closed
  defer:
    d = Door.Locked
  d = Door.Open
  return 0
"""
  t.quietly: t.badCheck "A204: a transition in `defer:` happens at exit", "Open -> Locked"
  t.bugFixed "A204: a transition in `defer:` happens at exit"

  # A205: the system layer's statements leak into a program with no system:
  # `lend B to x` compiles to a run-time handover, and `lock x:` to a
  # critical section, though no buffer, part or share has those names.
  t.src """
fn main() -> int:
  lend B to x
  lock x:
    return 1
  return 0
"""
  t.quietly: t.badCheck "A205: `lend`/`take`/`lock` need a declared system", "declares no system"
  t.bugFixed "A205: `lend`/`take`/`lock` need a declared system"

  # A206: inside a system, `x is S` on a value that is not a part is only a
  # warning, and compiles to a test of slot 0 (here the lamp's state).
  t.src """
type Door:
  | Closed
  | Open

device Lamp:
  serves lightOn
  protocol:
    start: Dark
    Dark -> Lit: lightOn

device Board:

system S:
  lamp: Lamp
  board: Board
    phase: boot

  board -> lamp: lightOn

fn lightOn() [fulfils: lamp]:
  return

fn main() -> int [fulfils: board]:
  let d = Door.Closed
  if d is Open:
    return 1
  return 0
"""
  # It was refused; `is` now works on any sum (owner, 2026-12-24).
  t.quietly: t.hostRuns "A206: `is` on a variable asks for its variant, not a protocol state", 0
  t.bugFixed "A206: `is` on a variable asks for its variant, not a protocol state"

  # A207: a C enum declared in an imported module's `extern [c]` block has no
  # name in the importer. Its record and opaque siblings work unqualified
  # (`let p = {x: 1, y: 2} makesPoint`), but `Op.OP_MUL` is TK-TY03 "'Op' is
  # not declared", so a header `tuck h2tuck` turned into a module cannot be
  # called with its own enums (found 2026-12-13, docs/android/DESIGN.md step 4).
  t.src """
import cops

fn main() -> int [io]:
  return {op: Op.OP_MUL, a: 6, b: 7} applyOp ^int
"""
  t.addFile "cops.tuck", """
extern [c, header: "cops.h", lib: "cops.c"]:
  type Op = {OP_ADD = 10, OP_MUL = 20}
  fn applyOp({op: Op, a: i32, b: i32}) -> i32
"""
  t.quietly: t.okCheck "A207: an imported extern enum's tags can be named"
  t.bugOpen "A207: an imported extern enum's tags can be named"

  # A208: `mod::T` in a type position does not see a type declared inside an
  # imported module's `extern` block ("no imported module 'm' declares a
  # public type 'Point'"), though the bare `Point` resolves to it. With no
  # `public:` block every name is public (spec §2.3c), the extern's types
  # included.
  t.src """
import cpts

fn main() -> int [io]:
  let p: cpts::Point = {x: 1, y: 2} makesPoint
  return p.x ^int
"""
  t.addFile "cpts.tuck", """
extern [c, header: "cpts.h", lib: "cpts.c"]:
  type Point = {x: i32, y: i32}
  fn makesPoint({x: i32, y: i32}) -> Point
"""
  t.quietly: t.okCheck "A208: `mod::T` names a type from an imported extern block"
  t.bugOpen "A208: `mod::T` names a type from an imported extern block"

  # A229: a field replaced by a record built from its own fields. The parts
  # were moved into the new record, it was stored, and then the emptied parts
  # were reset, over the new value (0 on all three backends). The value goes to
  # a temporary first now, the parts are emptied, and then it is stored, as
  # `r = f(r.b)` already did (`resetBeforeStore`, A79). The compiler also
  # stopped with "the SSA mirror is malformed" on some of these: two reads were
  # ordered by line and column, not by when they run (found 2026-12-22).
  const TwoStrs = """
type R:
  s: str
  t: str

type B:
  c: R
  items: Seq[int]

fn mk() -> B:
  return {c: {s: "ab" + "c", t: "d" + "e"}, items: [1, 2, 3]} B

"""
  t.src TwoStrs & """
fn main() -> int:
  var b = mk
  b.c = {s: b.c.t, t: b.c.s} R
  return b.c.s.len * 10 + b.c.t.len
"""
  t.quietly: t.runs "A229: a field rebuilt from its own fields keeps them", 23
  t.bugFixed "A229: a field rebuilt from its own fields keeps them"
  t.hostRuns "A229: ...on every backend", 23
  t.odinTracked "A229: ...and frees each text once", 23
  t.src TwoStrs & """
fn main() -> int:
  var b = mk
  b.c = {s: b.c.s, t: "x"} R
  return b.c.s.len
"""
  t.hostRuns "A229: ...and one that keeps a part is no compiler crash", 3
  t.odinTracked "A229: ...the part it leaves is freed", 3
  t.src TwoStrs & """
object Keep:
  c: R
  n: int

  fn turn({self: Self, twice: bool}) -> void:
    self.c = {s: self.c.t, t: self.c.s} R
    if twice:
      self.c = {s: self.c.t + "!", t: self.c.s} R

fn main() -> int:
  let r = {s: "ab" + "c", t: "d" + "e"} R
  var k = {c: r, n: 0} Keep
  for i in 0 ..< 3:
    let twice = i == 1
    k.turn {twice: twice}
  return k.c.s.len * 10 + k.c.t.len
"""
  t.hostRuns "A229: ...in an object's member, a branch and a loop", 33

  # A231: a member that replaced a record in its object's own field and never freed
  # the old one, on Odin: `self^.c = R{..}`, with no drop before it. A `var`'s
  # field is dropped (A229 above); so is the object at its scope's end. Older
  # than A229, whose test found it (2026-12-23).
  t.src TwoStrs & """
object Keep:
  c: R

  fn turn({self: Self}) -> void:
    self.c = {s: "x" + "y", t: "z" + "w"} R

fn main() -> int:
  let r = {s: "ab" + "c", t: "d" + "e"} R
  var k = {c: r} Keep
  k.turn
  return k.c.s.len
"""
  t.quietly: t.odinTracked "A231: the record a member replaces in its object is freed", 2
  t.bugFixed "A231: the record a member replaces in its object is freed"
  t.src """
type P:
  | Open({link: int})
  | Authed({link: int, user: str})

type Sess:
  c: P
  id: int

fn next({a0: Sess}) -> Sess:
  var a = a0
  match a.c:
    Open: a.c = {link: a.c.link, user: "x" + "y"} P.Authed
    Authed: a.c = {link: a.c.link + a.c.user.len} P.Open
  return a

fn main() -> int:
  let p = {link: 5} P.Open
  let s = {c: p, id: 1} Sess
  let a = {a0: s} next
  let b = {a0: a} next
  match b.c:
    Open: return b.c.link
    Authed: return 0
"""
  t.hostRuns "A229: ...nor in the arms of a `match` on the field", 7

  # A230: one text put in two fields of a new record, read off a field:
  # `{s: b.c.s, t: b.c.s} R`. The field that hands a container on is printed
  # last (lowering_field_order), and the final use moves with it, but only a
  # bare name's did. Nim printed `t: move(b.c.s), s: copy(b.c.s)`: `s` was
  # empty, 6 for 36 (found 2026-12-22, beside A229).
  t.src TwoStrs & """
fn wrap({b: B}) -> R:
  return {s: b.c.s, t: b.c.s} R

fn main() -> int:
  var b = mk
  b.c = {b: b} wrap
  return b.c.s.len * 10 + b.c.t.len + b.items.len
"""
  t.quietly: t.runs "A230: one field's text in two fields of a record", 36
  t.bugFixed "A230: one field's text in two fields of a record"
  t.hostRuns "A230: ...on every backend", 36
  t.src TwoStrs & """
type W:
  r: R
  s: str

fn wrap({b: B}) -> W:
  return {r: b.c, s: b.c.s} W

fn main() -> int:
  let b = mk
  let w = {b: b} wrap
  return w.r.s.len * 10 + w.s.len + w.r.t.len
"""
  t.hostRuns "A230: ...and a record beside a part of it", 35
  t.odinTracked "A230: ...each freed once", 35

  # A209: `:fn` handed to a C function declared in an IMPORTED module's extern
  # block took no C calling convention — every backend looked for the C
  # callback fnsig in the module being emitted only. Nim refused the build
  # ("Calling convention mismatch: got '{.nimcall.}', but expected
  # '{.cdecl.}'"); Odin and D defined the fn without "c" / extern (C). Fixed
  # by `ast_query.cCallbackSigs`, which also walks the module's imports
  # (found 2026-12-13, building against `tuck h2tuck` output).
  t.src """
import ccb

fn addTwo({a: i32, b: i32}) -> i32:
  return a + b

fn main() -> int [io]:
  return {cb: :addTwo, a: 40, b: 2} callBack ^int
"""
  t.addFile "ccb.tuck", """
extern [c, header: "ccb.h", lib: "ccb.c"]:
  fnsig BinOp = {a: i32, b: i32} -> i32
  fn callBack({cb: BinOp, a: i32, b: i32}) -> i32
"""
  t.addFile "ccb.h", "typedef int (*BinOp)(int, int);\nint callBack(BinOp cb, int a, int b);\n"
  t.addFile "ccb.c", "#include \"ccb.h\"\nint callBack(BinOp cb, int a, int b) { return cb(a, b) + 1000; }\n"
  t.quietly: t.emits "A209: `:fn` to an imported C fn is cast to its callback type",
    "cast\\[tuckˑmodˑccb\\.tuckˑfnsigˑBinOp\\]\\(tuckˑfnˑaddTwo\\)"
  t.bugFixed "A209: `:fn` to an imported C fn is cast to its callback type"
  t.emitsOdin "A209: Odin gives the fn the C convention", "addTwo :: proc \"c\" "
  t.emitsD "A209: D gives the fn the C convention", "extern \\(C\\) int tuckˑfnˑaddTwo"
  t.hostRuns "A209: the imported-callback program runs (1042 mod 256)", 18

  # A210: a field several states share was read from the FIRST state that
  # declares it, whatever the value was: a FieldDefect on Nim, a wrong value on
  # D, no build on Odin (a `_` arm's binding is the whole union). The checker
  # now records which states a read can find the field in
  # (resolution.payloadOwners); more than one goes through a generated accessor.
  # Found 2026-12-22, building spec "state contracts" step 1.
  t.src """
type Conn:
  | Connected({fd: int})
  | Authed({user: int, fd: int})
  | Closed
  transitions:
    Connected -> Authed

fn fdOf({c: Conn}) -> int:
  match c:
    Closed: return 0
    _: return c.fd

fn main() -> int:
  let a = {fd: 3} Conn.Connected
  let b = {user: 9, fd: 4} Conn.Authed
  let x = {c: a} fdOf
  let y = {c: b} fdOf
  return x * 10 + y
"""
  t.hostRuns "A210: a field shared by states is read from the live one", 34

  t.src """
type Sh:
  | Ci({r: int})
  | Re({w: int, h: int})
  | Bx({h: int, w: int, z: int})

fn wide({s: Sh}) -> int:
  match s:
    Ci: return 0
    _: return s.w

fn main() -> int:
  let a = {h: 1, w: 20, z: 3} Sh.Bx
  let b = {w: 5, h: 6} Sh.Re
  let x = {s: a} wide
  let y = {s: b} wide
  return x + y
"""
  t.hostRuns "A210: ...in a sum without `transitions:` too", 25

  t.src """
import sess

fn main() -> int:
  let a = {user: 3, fd: 40} Sess.Live
  let b = {s0: a} bump
  let x = {s: a} fdOf
  match b:
    Gone: return 1
    rest: return x + rest.fd
"""
  t.addFile "sess.tuck", """
type Sess:
  | Fresh({fd: int})
  | Live({user: int, fd: int})
  | Gone
  transitions:
    Fresh -> Live

fn fdOf({s: Sess}) -> int:
  match s:
    Gone: return 0
    _: return s.fd

fn bump({s0: Sess}) -> Sess:
  var s = s0
  match s:
    Gone: discard
    _: s.fd = s.fd + 1
  return s
"""
  t.hostRuns "A210: ...from another module, and written", 81

  # A211: writing a state's field (`c.user = 5`) did not build on Odin: a type
  # assertion is a value there, and so is a `switch` capture. The write goes
  # through the payload's address, and an arm that writes its subject captures
  # by address, which also ends the arm reading a stale copy.
  t.src """
type Link:
  port: int

type Conn:
  | Connected({link: Link})
  | Authed({user: int, link: Link})
  | Closed
  transitions:
    Connected -> Authed

type Box:
  c: Conn

fn moved({b0: Box, port: int}) -> Box:
  var b = b0
  match b.c:
    Closed: discard
    _: b.c.link.port = port
  return b

fn main() -> int:
  let l = {port: 10} Link
  var c = {user: 5, link: l} Conn.Authed
  c.user = 6
  match c:
    Authed:
      c.user = c.user + 1
      c = {user: c.user * 2, link: l} Conn.Authed
      c.user = c.user + 1
    _: return 0
  let b = {c: c} Box
  let b2 = {b0: b, port: 20} moved
  match b2.c:
    Closed: return 0
    _: return b2.c.link.port + c.user
"""
  t.hostRuns "A211: a state's field is written in place", 35

  # A212: growing a Seq held by a state (`c.log = {items: c.log, ...} push`)
  # built on no backend: the in-place append printed its target as a bare path
  # and the sum has no such field. It is printed as any assignment's target is.
  t.src """
import seq

type Conn:
  | Connected({log: Seq[int]})
  | Authed({user: int, log: Seq[int]})
  | Closed
  transitions:
    Connected -> Authed

fn main() -> int:
  var c = {user: 1, log: [1]} Conn.Authed
  c.log = {items: c.log, value: 5} push
  let keep = c.log
  c.log = {items: c.log, value: 7} push
  return c.log.len * 10 + keep.len
"""
  t.hostRuns "A212: a Seq inside a state grows in place", 32

  # A213: a state given just before a `break` (or `continue`) was forgotten: a
  # branch that leaves adds nothing to what follows IT, and nobody added it to
  # what follows the LOOP. `Closed -> Authed` checked clean.
  const loopMoves = """
type Conn:
  | Connected
  | Authed
  | Closed
  transitions:
    Connected -> Authed
    Connected -> Closed

fn main() -> int:
  var c = Conn.Connected
  for i in 0 .. 3:
    if i == 1:
      c = Conn.Closed
      break
  c = Conn.Authed
  return 0
"""
  t.src loopMoves
  t.quietly: t.badCheck "A213: the state left with a `break` is kept", "Closed -> Authed"
  t.bugFixed "A213: the state left with a `break` is kept"

  # A120, the other direction: `var c: Conn = ...` was not tracked at all (a
  # stated type is bound resolved, and the states go by the type's NAME), so a
  # forbidden move of it passed too.
  t.src """
type Conn:
  | Connected
  | Authed
  | Closed
  transitions:
    Connected -> Authed
    Connected -> Closed

fn main() -> int:
  var c: Conn = Conn.Closed
  c = Conn.Authed
  return 0
"""
  t.quietly: t.badCheck "A120: a forbidden move of a typed local is refused", "Closed -> Authed"
  t.bugFixed "A120: a forbidden move of a typed local is refused"

  # A214: a followed callee's `return c` was read with the CALLER's `c`, so
  # `c = {c: d} same` took the state `c` already had for `d`'s, and any move
  # passed. A callee is followed in its own names now (state_trace).
  t.src """
type Conn:
  | Fresh
  | Closed
  transitions:
    Fresh -> Closed

fn same({c: Conn}) -> Conn:
  return c

fn main() -> int:
  var c = Conn.Closed
  let d = Conn.Fresh
  c = {c: d} same
  return 0
"""
  t.quietly: t.badCheck "A214: a callee's name is not the caller's", "Closed -> Fresh"
  t.bugFixed "A214: a callee's name is not the caller's"

  # A215: following a fn that calls itself never ended, and the compiler
  # stopped on its call depth.
  t.src """
type Conn:
  | Fresh
  | Closed
  transitions:
    Fresh -> Closed

fn down({n: int}) -> Conn:
  if n > 0:
    return {n: n - 1} down
  return Conn.Closed

fn main() -> int:
  var c = Conn.Fresh
  c = {n: 3} down
  return match c:
    Fresh: 1
    Closed: 7
"""
  t.quietly: t.runs "A215: a recursive fn's states are followed", 7
  t.bugFixed "A215: a recursive fn's states are followed"

  # A216: a type named over a sum (`type Link = Conn`) carried none of its
  # states: a field no state-check had cleared was read, and any move made.
  t.src """
type Conn:
  | Open({fd: int})
  | Closed
  transitions:
    Open -> Closed

type Link = Conn

fn f({c: Link}) -> int:
  return c.fd
"""
  t.quietly: t.badCheck "A216: a type over a sum has its states", "TK-SC01"
  t.bugFixed "A216: a type over a sum has its states"

  t.src """
type Conn:
  | Open({fd: int})
  | Closed
  transitions:
    Open -> Closed

type Link = Conn

fn f({n: int}) -> int:
  let c: Link = Conn.Closed
  return c.fd
"""
  t.quietly: t.badCheck "A216: a variable declared at one too", "TK-SC01"
  t.bugFixed "A216: a variable declared at one too"

  # A217: `defer:` was checked again where it runs only when it wrote a tracked
  # NAME; a move of a field in it was never checked at all.
  t.src """
type Conn:
  | Fresh
  | Live
  | Closed
  transitions:
    Fresh -> Live
    Live -> Closed

type Box:
  c: Conn
  n: int

fn f({b0: Box}) -> int:
  var b = b0
  defer:
    b.c = Conn.Closed
  return 1
"""
  t.quietly: t.badCheck "A217: a field's move in `defer:` is checked", "TK-TR01"
  t.bugFixed "A217: a field's move in `defer:` is checked"


  # A218: a decision table with a sum that carries data as an input checked
  # clean and built on no backend: the chain it fell back to compared a whole
  # value with a tag. A column tests which variant a value is, so such a sum is
  # enumerable, and the table is packed over the variants' ordinals.
  const dataSum = """
type Msg:
  | Text({text: str})
  | Ping

"""
  t.src dataSum & """
decision route({m: Msg, n: int}) -> int:
  | Text 1 -> 42
  | _    _ -> 1

fn main() -> int:
  let m = {text: "a"} Msg.Text
  return {m: m, n: 1} route
"""
  t.quietly: t.hostRuns "A218: a table over a sum that carries data runs", 42
  t.bugFixed "A218: a table over a sum that carries data runs"

  # A219: row names were checked against their column only when every column
  # could be listed, so beside an int a misspelt variant reached the backends.
  t.src dataSum & """
decision route({m: Msg, n: int}) -> int:
  | Txet 1 -> 42
  | _    _ -> 1
"""
  t.quietly: t.badCheck "A219: a misspelt variant beside an int is refused", "not a value of Msg"
  t.bugFixed "A219: a misspelt variant beside an int is refused"

  # A220: `self.a.stop`, a member that is given nothing, called on a field, was
  # looked up by its bare name, so it was whichever object's `stop` was declared
  # last: refused here, where `self.a.stop {}` was accepted. Found by the Mumble
  # port.
  t.src """
object In:
  n: int
  fn stop({self: Self}) -> void:
    self.n = 42

object Out:
  a: In
  fn stop({self: Self, k: int}) -> void:
    self.a.stop

fn main() -> int:
  let i = {n: 1} In
  var o = {a: i} Out
  o.stop {k: 0}
  return o.a.n
"""
  t.quietly: t.hostRuns "A220: a field's own member, though another object has one", 42
  t.bugFixed "A220: a field's own member, though another object has one"

  # A221: the call `xs[i] = v` stands for held the checker's nodes, not the
  # nodes of the tree the ownership rules write in, so the copy they made was
  # never printed: `v` and `xs[i]` were one buffer, freed twice. A crash on Nim;
  # the right exit code, by luck, on Odin and D.
  t.src """
type Sess:
  name: str
  tags: Seq[str]

fn same({s: Sess}) -> Sess:
  return s

object Srv:
  all: Seq[Sess]
  fn put({self: Self, i: int, s: Sess}) -> int:
    self.all[i] = s
    return s.name.len

fn whole({all0: Seq[Sess]}) -> int:
  var all = all0
  let s = {name: "a" + "b", tags: ["t" + "u"]} Sess
  all[0] = s
  all[1] = s
  return all.len + s.name.len + s.tags.len

fn part({all0: Seq[Sess]}) -> int:
  var all = all0
  let n = "x" + "yz"
  all[0] = {name: n, tags: []} Sess
  all[1] = {name: n, tags: [n]} Sess
  return n.len + all[0].name.len + all[1].tags[0].len

fn swap({all0: Seq[Sess]}) -> int:
  var all = all0
  all[0] = all[1]
  all[1].name = "changed" + "!"
  return all[0].name.len

fn passed({all0: Seq[Sess]}) -> int:
  var all = all0
  let s = {name: "a" + "b", tags: ["t" + "u"]} Sess
  all[0] = {s: s} same
  return s.name.len + all[0].name.len

fn main() -> int:
  let a = {name: "aaaa" + "", tags: []} Sess
  let l = [a, a]
  var v = {all: l} Srv
  let k = v.put {i: 0, s: a}
  let w = {all0: l} whole
  let p = {all0: l} part
  let s = {all0: l} swap
  let q = {all0: l} passed
  return k + w + p + s + q + v.all[0].name.len
"""
  t.quietly: t.hostRuns "A221: an element store of a value still in use copies it", 30
  t.bugFixed "A221: an element store of a value still in use copies it"
  t.emits "A221: ...the copy is printed", "tuckSetAt\\(tuckˑvˑall, 0, tuckCopy\\(tuckˑvˑs\\)\\)"

  # A222: an importer sees another module's object with its members as
  # signatures, and a callee without a body borrows. So a member that keeps its
  # argument freed what the caller still held.
  t.src """
import lib
import seq

object Srv:
  all: Seq[Sess]
  fn deliver({self: Self, i: int, m: Msg}) -> int:
    var s = self.all[i]
    let e = s.hear {m: m}
    self.all[i] = s
    return 1

fn main() -> int:
  let s = {name: "a"} Sess
  var v = {all: [s]} Srv
  let m = {text: "hi" + "x"} Msg.Text
  var n = 0
  for i in 0 ..< 20:
    n = n + v.deliver {i: 0, m: m}
  return n + v.all[0].name.len
"""
  t.addFile "lib.tuck", """
type Msg:
  | Text({text: str})
  | Ping

type Eff:
  | Say({m: Msg})
  | Bye

fn keep({m: Msg}) -> Eff:
  return {m: m} Eff.Say

object Sess:
  name: str
  fn hear({self: Self, m: Msg}) -> Eff:
    self.name = self.name + "!"
    return {m: m} keep
"""
  t.quietly: t.hostRuns "A222: an imported object's member that keeps its argument", 41
  t.bugFixed "A222: an imported object's member that keeps its argument"

  # ...and in one module: Nim's own copy of a member's declaration had lost which
  # parameters its body owns, and did not build.
  t.src """
import seq
type Msg:
  | Text({text: str})
  | Ping

type Eff:
  | Say({m: Msg})
  | Bye

fn keep({m: Msg}) -> Eff:
  return {m: m} Eff.Say

object Sess:
  name: str
  fn hear({self: Self, m: Msg}) -> Eff:
    self.name = self.name + "!"
    return {m: m} keep



object Srv:
  all: Seq[Sess]
  fn deliver({self: Self, i: int, m: Msg}) -> int:
    var s = self.all[i]
    let e = s.hear {m: m}
    self.all[i] = s
    return 1

fn main() -> int:
  let s = {name: "a"} Sess
  var v = {all: [s]} Srv
  let m = {text: "hi" + "x"} Msg.Text
  var n = 0
  for i in 0 ..< 20:
    n = n + v.deliver {i: 0, m: m}
  return n + v.all[0].name.len
"""
  t.quietly: t.hostRuns "A222: a member that keeps its argument, in one module", 41
  t.bugFixed "A222: a member that keeps its argument, in one module"

  # A223: the reset after `c.name` moved out of a `Conn.Ready` named the field in
  # the sum's FIRST variant that has one. Nim and Odin stopped at run time, and D
  # wrote over another field.
  t.src """
type Conn:
  | Hello({name: str})
  | Ready({id: int, name: str, tokens: Seq[int]})
  | Gone
  transitions:
    Hello -> Ready
    Ready -> Ready

fn setTokens({c: Conn.Ready, tokens: Seq[int]}) -> Conn.Ready:
  return {id: c.id, name: c.name, tokens: tokens} Conn.Ready

fn main() -> int:
  let c = {id: 3, name: "al" + "ice", tokens: [1]} Conn.Ready
  let d = {c: c, tokens: [1, 2]} setTokens
  return match d:
    Ready: d.name.len + d.tokens.len
    _: 0
"""
  t.quietly: t.hostRuns "A223: a name two states share, moved out of the second", 7
  t.bugFixed "A223: a name two states share, moved out of the second"

  # A224: `return {.. name: c.name ..}` inside `match l`, both of them
  # parameters: Odin took the address of `l` because something was emptied in the
  # arm, and a parameter has none.
  t.src """
type Conn:
  | Hello({name: str})
  | Ready({id: int, name: str, tokens: Seq[int]})
  | Gone
  transitions:
    Hello -> Ready
    Ready -> Ready
    Hello -> Gone
    Ready -> Gone

type Login:
  | Yes({who: str})
  | No

fn again({c: Conn.Hello | Conn.Ready, l: Login}) -> Conn.Ready | Conn.Gone:
  match l:
    Yes:
      return {id: 1, name: c.name, tokens: []} Conn.Ready
    _: return Conn.Gone

fn steal({c: Conn.Hello | Conn.Ready, l: Login}) -> Conn.Ready | Conn.Gone:
  match l:
    Yes:
      return {id: 1, name: l.who, tokens: [c.name.len]} Conn.Ready
    _: return Conn.Gone

fn size({c: Conn}) -> int:
  return match c:
    Ready: c.name.len + c.tokens.len
    _: 0

fn main() -> int:
  let c = {id: 3, name: "al" + "ice", tokens: [1]} Conn.Ready
  let h = {name: "bo" + "b"} Conn.Hello
  let y = {who: "ma" + "ry"} Login.Yes
  let a = {c: c, l: y} again
  let b = {c: h, l: y} again
  let d = {c: h, l: y} steal
  let e = {c: c, l: Login.No} steal
  return {c: a} size + {c: b} size * 10 + {c: d} size * 2 + {c: e} size
"""
  t.quietly: t.hostRuns "A224: a field of one parameter moved out in a match on another", 45
  t.bugFixed "A224: a field of one parameter moved out in a match on another"

  # A225: `==` on a sum whose payload holds a sum or a record, and on a record
  # that holds a sum or a Seq, did not build on Odin.
  t.src """
type Msg:
  | Text({t: str, n: int})
  | Many({xs: Seq[str]})
  | Nil

type Rec:
  m: Msg
  tags: Seq[int]

type Eff:
  | Send({to0: int, m: Msg})
  | Rows({r: Rec, all: Seq[Rec]})
  | Quiet

fn b({x: bool}) -> int:
  if x: return 1
  return 0

fn main() -> int:
  let t1 = {t: "a" + "b", n: 1} Msg.Text
  let t2 = {t: "ab", n: 1} Msg.Text
  let t3 = {xs: ["q"]} Msg.Many
  let t4 = {xs: ["q" + ""]} Msg.Many
  let s1 = {to0: 1, m: t1} Eff.Send
  let s2 = {to0: 1, m: t2} Eff.Send
  let s3 = {to0: 1, m: t3} Eff.Send
  let r1 = {m: t3, tags: [1, 2]} Rec
  let r2 = {m: t4, tags: [1, 2]} Rec
  let r3 = {m: t4, tags: [1, 3]} Rec
  let e1 = {r: r1, all: [r1, r3]} Eff.Rows
  let e2 = {r: r2, all: [r2, r3]} Eff.Rows
  let e3 = {r: r2, all: [r2, r2]} Eff.Rows
  var n = 0
  if s1 == s2: n = n + 1
  if s1 != s3: n = n + 2
  if e1 == e2: n = n + 4
  if e1 != e3: n = n + 8
  if r1 == r2: n = n + 16
  if r1 != r3: n = n + 32
  if [r1] == [r2]: n = n + 64
  return n - 100
"""
  t.quietly: t.hostRuns "A225: equality looks inside whatever a payload holds", 27
  t.bugFixed "A225: equality looks inside whatever a payload holds"

  # A226: a `Seq` of an object that holds a sum of a module this one does not
  # import: Nim found neither that sum's drop nor its `==`.
  t.src """
import lb
import lc

fn grow({ss0: Seq[Sess], s: Sess}) -> Seq[Sess]:
  var ss = ss0
  ss[0] = s
  return ss

fn main() -> int:
  let s = {n: 4} fresh
  let t = {n: 4} fresh
  let g = {ss0: [s], s: t} grow
  if s == t: return g.len + 40
  return g.len
"""
  t.addFile "la.tuck", """
type Conn:
  | Up({name: str})
  | Mid({n: int, name: str})

type Msg:
  | Text({t: str})
  | Nil
"""
  t.addFile "lb.tuck", """
import la

object Sess:
  c: Conn

type Eff:
  | Send({to0: int, m: Msg})
  | Quiet
"""
  t.addFile "lc.tuck", """
import la
import lb

fn fresh({n: int}) -> Sess:
  let c = {name: "x" + "y"} Conn.Up
  return {c: c} Sess
"""
  t.quietly: t.hostRuns "A226: a sum reached only through another module", 41
  t.bugFixed "A226: a sum reached only through another module"

  # A227: two members that call each other: the second was undeclared on Nim,
  # which declared only top-level fns ahead.
  t.src """
object Srv:
  n: int
  fn ping({self: Self, k: int}) -> void:
    self.n = self.n + 1
    if k > 0: self.pong {k: k - 1}
  fn pong({self: Self, k: int}) -> void:
    self.n = self.n + 10
    if k > 0: self.ping {k: k - 1}

fn main() -> int:
  var s = {n: 0} Srv
  s.ping {k: 3}
  return s.n
"""
  t.quietly: t.hostRuns "A227: members that call each other", 22
  t.bugFixed "A227: members that call each other"

  # A228: as A222, for an actor's member: the declaration each backend prints
  # it from had lost which parameters the body owns. Nim did not build.
  t.src """
import scheduler

type Msg:
  | Text({text: str})
  | Ping

type Eff:
  | Say({m: Msg})
  | Bye

fn keep({m: Msg}) -> Eff:
  return {m: m} Eff.Say

fn size({e: Eff}) -> int:
  match e:
    Say:
      let m = e.m
      match m:
        Text: return m.text.len
        _: return 0
    _: return 0

actor Desk[queue: 8]:
  total: int = 0

  fn note({m: Msg}) -> Eff:
    return {m: m} keep

  on Post({text: str}):
    let m = {text: text + "!"} Msg.Text
    let a = {m: m} note
    let b = {m: m} note
    let n = {e: a} size
    let k = {e: b} size
    total = total + n + k

fn enough() -> bool:
  return Desk.total >= 14

fn main() -> int:
  Desk send Post {text: "abc"}
  Desk send Post {text: "de"}
  Desk.waitUntil {pred: :enough}
  return Desk.total
"""
  t.quietly: t.hostRuns "A228: an actor's member that keeps its argument", 14
  t.bugFixed "A228: an actor's member that keeps its argument"

  # A232: a plain `T` goes into a `T?` place, and a `Seq[T?]` is made of them,
  # but it did not go into one: a list literal and `xs[i] = v` checked clean and
  # built on no backend, and `push` was refused ("bound to both ?int and int").
  const intoOptional: array[3, (string, string)] = [
    ("a list literal", "  let xs: Seq[int?] = [4, 5]\n"),
    ("`push`", "  var xs: Seq[int?] = [4]\n  xs = {items: xs, value: 5} push\n"),
    ("`xs[i] = v`", "  var xs: Seq[int?] = [4, none]\n  xs[1] = 5\n")]
  for (how, code) in intoOptional.items:
    t.src "import seq\n\nfn main() -> int:\n" & code &
      "  var sum = 0\n  for x in xs:\n    if x.ok:\n" &
      "      sum = sum * 10 + x.value\n  return sum\n"
    t.quietly: t.hostRuns "A232: a plain value into a `Seq[T?]`, by " & how, 45
    t.bugFixed "A232: a plain value into a `Seq[T?]`, by " & how

  # A233: D could not find a generic fn's `T` through a `T?` param, written
  # `rt.TuckResult!(T)`: no such fn built there.
  t.src """
fn orZero[T]({x: T?, other: T}) -> T:
  if x.ok:
    return x.value
  return other

fn main() -> int:
  let a: int? = 5
  let b: int? = none
  let c = {x: a, other: 3} orZero
  let d = {x: b, other: 3} orZero
  return c * 10 + d
"""
  t.quietly: t.hostRuns "A233: a generic fn takes a `T?`", 53
  t.bugFixed "A233: a generic fn takes a `T?`"

  # A290 (#239): `{} next += 1` checked, and each backend refused to assign to a
  # call. Refused by the checker now (`failIfTargetIsCall`).
  t.src """
fn next() -> int:
  return 1

fn main() -> int:
  {} next += 1
  return 0
"""
  t.quietly: t.badCheck "A290: a call's result is not a place to assign to",
    "cannot assign to the result of a call"
  t.bugFixed "A290: a call's result is not a place to assign to"

  # A291 (#249): a match pattern took no negative literal: `-1:` was a parse error.
  # parsePattern reads the sign, and `ast_query.patternLit` is the one place a
  # literal pattern becomes an expression.
  t.src """
fn sign({n: int}) -> int:
  match n:
    -1:
      return 0
    1:
      return 2
    _:
      return 1

fn main() -> int:
  return {n: -1} sign
"""
  t.quietly: t.hostRuns "A291: a match arm may be a negative literal", 0
  t.bugFixed "A291: a match arm may be a negative literal"

  # A292 (#250): Odin refuses to compile a float division by a constant zero, which
  # is NaN or infinity on Nim and D (and on Odin once it runs).
  t.src """
fn main() -> int:
  let nan = 0.0 /f 0.0
  let inf = 1.0 /f 0.0
  if nan == nan or inf < 1.0:
    return 1
  return 0
"""
  t.quietly: t.hostRuns "A292: 0.0 /f 0.0 is NaN on every backend", 0
  t.bugFixed "A292: 0.0 /f 0.0 is NaN on every backend"

  # A293 (#242, #244): a backend's clone of the checked tree cloned a resolved call's
  # operands a second time, so lowering changed one copy and emission read the
  # other: an internal assertion on every backend. backend_prepare.relinkCalls
  # points the clone's calls back at the clone's own nodes.
  t.src """
object Stack:
  items: Seq[int]

  fn peek({self: Stack, vs: Seq[int]}) -> int:
    return vs.len

fn main() -> int:
  let st = {items: []} Stack
  return st.peek {vs: [5]}
"""
  t.quietly: t.hostRuns "A293: a list payload to a member call lowers once", 1
  t.bugFixed "A293: a list payload to a member call lowers once"

  # A234 (#244): the same, through an interface call inside a text conversion.
  t.src """
import console
import str

interface Shape:
  fn area({self: Self}) -> int

object Sq:
  satisfies Shape
  side: int

  fn area({self: Sq}) -> int:
    return self.side * self.side

fn show({s: Shape}) [io]:
  {text: s.area.toStr} printLine

fn main() [io]:
  let sq = {side: 3} Sq
  {s: sq} show
"""
  t.quietly: t.hostRuns "A234: an interface call's result converts to text", 0, "9"
  t.bugFixed "A234: an interface call's result converts to text"

  # A235 (#243): two variants with a field of one name, one of them recursive
  # (`Num({v0: int}) | Neg({v0: Expr})`): the lowering that boxes recursive
  # fields keyed them by field name, so it boxed `Num`'s int as well.
  t.src """
type Expr:
  | Num({v0: int})
  | Neg({v0: Expr})

fn eval({e: Expr}) -> int:
  match e:
    Num:
      return e.v0
    Neg:
      let inner = {e: e.v0} eval
      return 0 - inner

fn main() -> int:
  let five = {v0: 5} Expr.Num
  let x = {v0: five} Expr.Neg
  let r = {e: x} eval
  return r + 10
"""
  t.quietly: t.hostRuns "A235: a recursive field shares its name with a plain one", 5
  t.bugFixed "A235: a recursive field shares its name with a plain one"

  # A236 (#245): `out.push {v}` inside a generic fn: the one payload field is matched
  # to the parameter by type, and the callee's `T` was compared unbound.
  t.src """
import seq

fn addAll[T]({xs: Seq[T], v: T}) -> Seq[T]:
  var out = xs
  out = out.push {v}
  return out

fn main() -> int:
  let ys = {xs: [1, 2], v: 3} addAll
  return ys.len
"""
  t.quietly: t.hostRuns "A236: a bare payload finds its field inside a generic fn", 3
  t.bugFixed "A236: a bare payload finds its field inside a generic fn"

  # A237 (#254): `self.b.getBytes`, a self-only member called with no payload, was
  # resolved by its bare name and landed on the caller's own member.
  t.src """
object Buffer:
  items: Seq[int]

  fn getBytes({self: Buffer}) -> Seq[int]:
    return self.items

object Output:
  b: Buffer

  fn getBytes({self: Output}) -> Seq[int]:
    return self.b.getBytes

fn main() -> int:
  let buf = {items: [1, 2, 3]} Buffer
  let o = {b: buf} Output
  return o.getBytes.len
"""
  t.quietly: t.hostRuns "A237: a bare member call is the receiver's member, not a namesake", 3
  t.bugFixed "A237: a bare member call is the receiver's member, not a namesake"

  # A238 (#240): a list's items were never compared, so `[a, b]` of two types checked
  # and built on no backend.
  t.src """
interface Shape:
  fn area({self: Self}) -> int

object Sq:
  satisfies Shape
  side: int

  fn area({self: Sq}) -> int:
    return self.side * self.side

object Rect:
  satisfies Shape
  w: int
  h: int

  fn area({self: Rect}) -> int:
    return self.w * self.h

fn main() -> int:
  let a = {side: 3} Sq
  let b = {w: 2, h: 5} Rect
  let shapes = [a, b]
  return shapes.len
"""
  t.quietly: t.badCheck "A238: a list of two object types is refused",
    "this list holds Sq, and this item is Rect"
  t.bugFixed "A238: a list of two object types is refused"

  # A239 (#240): two records of the same fields were refused in one list; they
  # are one type since 2026-12-23 (A285).
  t.src """
type P = {x: int}
type Q = {x: int}
fn main() -> int:
  let p = {x: 1} P
  let q = {x: 2} Q
  let xs = [p, q]
  return xs.len
"""
  t.quietly: t.hostRuns "A239: two records that match share a list", 2
  t.bugFixed "A239: two records that match share a list"

  # A240 (#240): the neighbours that stay legal: a stated interface element type.
  t.src """
interface Shape:
  fn area({self: Self}) -> int

object Sq:
  satisfies Shape
  side: int

  fn area({self: Sq}) -> int:
    return self.side * self.side

object Rect:
  satisfies Shape
  w: int
  h: int

  fn area({self: Rect}) -> int:
    return self.w * self.h

fn main() -> int:
  let a = {side: 3} Sq
  let b = {w: 2, h: 5} Rect
  let shapes: Seq[Shape] = [a, b]
  return shapes.len
"""
  t.quietly: t.hostRuns "A240: a list typed by an interface holds its objects", 2
  t.bugFixed "A240: a list typed by an interface holds its objects"

  # A241 (#240): ...and later literals follow the first item; a bare record literal is
  # built as the list's record, which no backend did.
  t.src """
type P = {x: int}
type E:
  | A
  | B
fn twice({x: int}) -> int:
  return x * 2
fn thrice({x: int}) -> int:
  return x * 3
fn total({xs: Seq[u8]}) -> int:
  return xs.len
fn main() -> int:
  let a: u8 = 1
  let xs = [a, 2, 3]
  let ps = [{x: 1} P, {x: 2}]
  let es = [A, B]
  let zs = [[1], [2]]
  let fs = [1.5, 2.5]
  let ss = ["a", "b"]
  let t = {xs: [1, a]} total
  return xs.len + ps.len + es.len + zs.len + fs.len + ss.len + t
"""
  t.quietly: t.hostRuns "A241: later items follow the first", 15
  t.bugFixed "A241: later items follow the first"

  # A242 (#240): ...and the list's record type may come from the place it goes to.
  t.src """
type P = {x: int}
type Box = {ps: Seq[P]}
fn total({ps: Seq[P]}) -> int:
  return ps.len
fn mk() -> Seq[P]:
  return [{x: 1}, {x: 2}, {x: 3}]
fn main() -> int:
  let ps: Seq[P] = [{x: 1}, {x: 2}]
  let t = {ps: [{x: 1}]} total
  let b = {ps: [{x: 4}, {x: 5}]} Box
  let anon = [{x: 1, y: 2}, {x: 3, y: 4}]
  return ps[1].x + t + b.ps[1].x + mk.len + anon.len
"""
  t.quietly: t.hostRuns "A242: bare records build as the list's stated type", 13
  t.bugFixed "A242: bare records build as the list's stated type"

  # A243 (#240): ...and a callee's own `T` says nothing until its arguments bind it.
  t.src """
fn first[T]({items: Seq[T], other: T}) -> T:
  return items[0]
fn main() -> int:
  let a: u8 = 7
  let x = {items: [a, 2, 3], other: a} first
  let y = {items: [1, 2], other: 3} first
  let s = {items: ["p", "q"], other: "r"} first
  return x ^int + y + s.len
"""
  t.quietly: t.hostRuns "A243: a list for a generic parameter follows its items", 9
  t.bugFixed "A243: a list for a generic parameter follows its items"

  # A248 (#240): ...and a list handed to a list of callbacks is held to the
  # stated signature, not to its first item's effects.
  t.src """
fnsig Op = {n: int} -> int [io]

fn quiet({n: int}) -> int:
  return n + 1

fn loud({n: int}) -> int [io]:
  return n + 2

fn count({ops: Seq[Op]}) -> int:
  return ops.len

fn main() -> int:
  return {ops: [:quiet, :loud]} count
"""
  t.quietly: t.okCheck "A248: a list of callbacks follows the stated signature"
  t.bugFixed "A248: a list of callbacks follows the stated signature"

  # A244 (#241): a bare record literal where a GENERIC record type is stated was
  # printed as an anonymous record (the plain ones were audit Y12).
  t.src """
type Map[K, V] = {keys: Seq[K], values: Seq[V]}
type P = {x: int, y: int}
fn mk() -> Map[str, int]:
  return {keys: ["a"], values: [1]}
fn sz({m: Map[str, int]}) -> int:
  return m.keys.len
fn main() -> int:
  let p: P = {x: 1, y: 2}
  var m: Map[str, int] = {keys: ["b", "c"], values: [1, 2]}
  let a = {m: m} sz
  let k = mk
  m = {keys: [], values: []}
  return a * 10 + k.keys.len + m.keys.len + p.x
"""
  t.quietly: t.hostRuns "A244: a bare literal builds the stated generic record", 22
  t.bugFixed "A244: a bare literal builds the stated generic record"

  # A245 (#247): hoisting an interface's variants makes every module import the
  # compiler's own `iface_variants`, and a strict library was refused for it.
  t.src """
import console
import shape
import square

fn main() [io]:
  let s: Shape = {side: 3} Sq
  {text: "area"} printLine
"""
  t.addFile "shape.tuck", """
interface Shape:
  fn area({self: Self}) -> int
"""
  t.addFile "square.tuck", """
import shape

object Sq:
  satisfies Shape
  side: int

  fn area({self: Sq}) -> int:
    return self.side * self.side
"""
  t.quietly: t.hostRuns "A245: a strict library beside an interface value", 0, "area"
  t.bugFixed "A245: a strict library beside an interface value"

  # A246 (#252): error ids were compared for every fieldless enum, so two plain
  # enum variants could be refused in a program with no errors. An id includes
  # the module's name, so the enum sits in a module named `main`: these two
  # variants collide there.
  t.src """
import main

fn main() -> int:
  let c = Color.Bumimut
  match c:
    Color.Bumimut:
      return 0
    Color.Cedatos:
      return 1
"""
  t.addFile "main.tuck", """
type Color:
  | Bumimut
  | Cedatos
"""
  t.quietly: t.hostRuns "A246: only enums used as errors have error ids", 0
  t.bugFixed "A246: only enums used as errors have error ids"

  # A247 (#252): ...and an enum a fn does raise is still held to it.
  t.src """
import main

fn main() -> int:
  let r = {n: 1} f
  if r.isErr: return 1
  return r.val
"""
  t.addFile "main.tuck", """
type Color:
  | Bumimut
  | Cedatos

fn f({n: int}) -> !int [error: Color]:
  if n == 0: return err Color.Bumimut
  return n
"""
  t.quietly: t.badCheck "A247: two error ids that collide are still refused",
    "Error Id Collision: 'main/Color.Cedatos' and 'main/Color.Bumimut'"
  t.bugFixed "A247: two error ids that collide are still refused"

  # A249 (#238, ruled 2026-12-22): a statement after `return` stopped the compiler
  # on an internal assertion, or was refused by Odin alone. It never runs, so it
  # is refused (failIfNeverRuns).
  t.src """
fn g({n: int}) -> int:
  return n
  let m = n + 1

fn main() -> int:
  return {n: 3} g
"""
  t.quietly: t.badCheck "A249: a statement after return is refused",
    "TK-ST03.*`return` above it"
  t.bugFixed "A249: a statement after return is refused"

  # A250 (#238): ...after `break` and `continue` too.
  t.src """
fn main() -> int:
  for i in 0 .. 3:
    if i == 2:
      return 9
    continue
    let z = i
  return 3
"""
  t.quietly: t.badCheck "A250: a statement after continue is refused",
    "TK-ST03.*`continue` above it"
  t.bugFixed "A250: a statement after continue is refused"

  # A251 (#238): ...but one after an `if` whose branches all return is legal.
  t.src """
fn g({n: int}) -> int:
  if n == 1:
    return 5
  else:
    return 6
  let m = n + 1
  return m
fn main() -> int:
  return {n: 1} g
"""
  t.quietly: t.hostRuns "A251: a statement after an if that returns is legal", 5
  t.bugFixed "A251: a statement after an if that returns is legal"

  # A252 (#253, ruled 2026-12-22): `mapSet` and `Map_set` differ in their first
  # letter, which the fold compared exactly; behind the kind prefix Nim ignores
  # its case too.
  t.src """
fn mapSet({n: int}) -> int:
  return n + 1

fn Map_set({n: int}) -> int:
  return n + 2

fn main() -> int:
  let a = {n: 1} mapSet
  let b = {n: 1} Map_set
  return a * 10 + b
"""
  t.quietly: t.badCheck "A252: two fns differing in the first letter's case are one to Nim",
    "TK-TY50"
  t.bugFixed "A252: two fns differing in the first letter's case are one to Nim"

  # A253 (#253): ...and two imports may not bring such a pair in.
  t.src """
import xl
import hx
fn main() -> int:
  let a = {n: 1} mapSet
  let b = {n: 1} Map_set
  return a * 10 + b
"""
  t.addFile "hx.tuck", """
fn Map_set({n: int}) -> int:
  return n + 2
"""
  t.addFile "xl.tuck", """
fn mapSet({n: int}) -> int:
  return n + 1
"""
  t.quietly: t.badCheck "A253: two imports' fns Nim folds to one are refused",
    "TK-TY50.*import hx .Map_set -> newName."
  t.bugFixed "A253: two imports' fns Nim folds to one are refused"

  # A254 (#253): ...unless one is renamed at its import, which must then build.
  t.src """
import xl
import hx {Map_set -> hxSet}
fn main() -> int:
  let a = {n: 1} mapSet
  let b = {n: 1} hxSet
  return a * 10 + b
"""
  t.addFile "hx.tuck", """
fn Map_set({n: int}) -> int:
  return n + 2
"""
  t.addFile "xl.tuck", """
fn mapSet({n: int}) -> int:
  return n + 1
"""
  t.quietly: t.hostRuns "A254: a rename at the import tells the two apart", 23
  t.bugFixed "A254: a rename at the import tells the two apart"

  # A255 (ruled 2026-12-22): a fn renamed at its import kept its old name in the
  # importer's scope. The old name is gone: here `put` is `files`'s. The new one
  # works in every form, `x.bump` and a bare nullary `isUp` included.
  t.src """
import kv {put -> putEntry, inc -> bump, ready -> isUp}
import files

fn main() -> int:
  let n = 1
  let a = {n: 3, k: 2} putEntry
  let b = {n: 3, k: 2} put
  let c = {n: 3, k: 2} kv::put
  let d = n.bump
  let e = n.putEntry {k: 5}
  let f = isUp
  return a + b + c + d + e + f
"""
  t.addFile "files.tuck", """
fn put({n: int, k: int}) -> int:
  return n + k
"""
  t.addFile "kv.tuck", """
fn put({n: int, k: int}) -> int:
  return n * 10 + k

fn inc({n: int}) -> int:
  return n + 1

fn ready() -> int:
  return 4
"""
  t.quietly: t.hostRuns "A255: a renamed import gives its old name up", 90
  t.bugFixed "A255: a renamed import gives its old name up"

  # A256 : ...and where nobody else has it, the old name is not declared.
  t.src """
import kv {inc -> bump}
fn main() -> int:
  return {n: 1} inc
"""
  t.addFile "files.tuck", """
fn put({n: int, k: int}) -> int:
  return n + k
"""
  t.addFile "kv.tuck", """
fn put({n: int, k: int}) -> int:
  return n * 10 + k

fn inc({n: int}) -> int:
  return n + 1

fn ready() -> int:
  return 4
"""
  t.quietly: t.badCheck "A256: the old name of a renamed import is not declared",
    "'inc' is not a declared callable"
  t.bugFixed "A256: the old name of a renamed import is not declared"

  # A257 : ...as a field-style call.
  t.src """
import kv {inc -> bump}
fn main() -> int:
  let n = 1
  return n.inc
"""
  t.addFile "files.tuck", """
fn put({n: int, k: int}) -> int:
  return n + k
"""
  t.addFile "kv.tuck", """
fn put({n: int, k: int}) -> int:
  return n * 10 + k

fn inc({n: int}) -> int:
  return n + 1

fn ready() -> int:
  return 4
"""
  t.quietly: t.badCheck "A257: the old name is not reached as x.old",
    "no field 'inc' on type int"
  t.bugFixed "A257: the old name is not reached as x.old"

  # A258 : ...and the importer may take the old name for its own fn.
  t.src """
import kv {inc -> bump}
fn inc({n: int}) -> int:
  return n + 50
fn main() -> int:
  return ({n: 1} inc) + ({n: 1} bump)
"""
  t.addFile "files.tuck", """
fn put({n: int, k: int}) -> int:
  return n + k
"""
  t.addFile "kv.tuck", """
fn put({n: int, k: int}) -> int:
  return n * 10 + k

fn inc({n: int}) -> int:
  return n + 1

fn ready() -> int:
  return 4
"""
  t.quietly: t.hostRuns "A258: the importer may declare the old name itself", 53
  t.bugFixed "A258: the importer may declare the old name itself"

  # A259 (#252, ruled 2026-12-22): an error id was 16 bits, so two real errors
  # collided by chance. It is 32 now, the same number on every backend, and it
  # survives `err r.err` whole.
  t.src """
import fs
import codes

fn main() -> int [io]:
  let a = {n: 0} codes::f
  let b = {n: 1} codes::f
  let c = {path: "/no/such"} fs::readFile
  var score = 0
  match a.err:
    Low: score = score + 1
    High: score = score + 100
  match b.err:
    Low: score = score + 100
    High: score = score + 2
  if a.err > 65535: score = score + 4
  let z = {n: 0} codes::g
  if z.err == a.err: score = score + 8
  if not c.ok: score = score + 16
  if a.err == 1284080617 ~u32: score = score + 32
  return score
"""
  t.addFile "codes.tuck", """
type E:
  | Low
  | High

fn f({n: int}) -> !int [io, error: E]:
  if n == 0: return err E.Low
  return err E.High

fn g({n: int}) -> !int [io, error: E]:
  let r = {n: n} f
  if not r.ok: return err r.err
  return r.value
"""
  t.quietly: t.hostRuns "A259: an error id is 32 bits on every backend", 63
  t.bugFixed "A259: an error id is 32 bits on every backend"

  # A260 (#252): a handler that takes the code as a `u16` would lose half of it.
  t.src """
errors [policy: continue]:
  on unhandled({code: u16, site: str}):
    return

fn main() -> int:
  return 0
"""
  t.quietly: t.badCheck "A260: a handler's code is a u32", "an error's code is a `u32`"
  t.bugFixed "A260: a handler's code is a u32"

  # A261 (#252): Nim's table of error names took two variants of a PLAIN enum
  # that share a code as two labels of one `case`. These two share one in `t`.
  t.src """
type Color:
  | Bepelet
  | Bogumon

errors [policy: continue]:
  on unhandled({code: u32, site: str}):
    return

fn main() -> int:
  let c = Color.Bepelet
  match c:
    Bepelet: return 5
    Bogumon: return 1
"""
  t.quietly: t.hostRuns "A261: plain variants sharing a code build under a policy", 5
  t.bugFixed "A261: plain variants sharing a code build under a policy"

  # A262 (#255, ruled 2026-12-23): a fn whose last statement is `exit` checked, and
  # every backend was handed `return exit(x)`. `exit` never returns, so it may
  # end any fn.
  t.src """
import sys

fn fail({x: int}) -> int [io]:
  {code: x} exit

fn main() -> int [io]:
  return {x: 3} fail
"""
  t.quietly: t.hostRuns "A262: exit may end a fn that owes a value", 3
  t.bugFixed "A262: exit may end a fn that owes a value"

  # A263 (#255): ...in every arm of a tail `match`.
  t.src """
import sys

fn f({x: int}) -> int [io]:
  match x:
    1: {code: 1} exit
    _: {code: 19} exit

fn main() -> int [io]:
  return {x: 0} f
"""
  t.quietly: t.hostRuns "A263: exit in every arm of a tail match", 19
  t.bugFixed "A263: exit in every arm of a tail match"

  # A264 (#255): ...as `x.exit`.
  t.src """
import sys

fn f({x: int}) -> int [io]:
  x.exit

fn main() -> int [io]:
  return {x: 16} f
"""
  t.quietly: t.hostRuns "A264: exit in the postfix form ends a fn", 16
  t.bugFixed "A264: exit in the postfix form ends a fn"

  # A265 (#255): ...and in a task.
  t.src """
import sys
import time

extern:
  fn openSource({ms: int}) -> {fd: int} [io]

task t({fd: int}) -> int [io]:
  var got = 0
  on select:
    | read fd         -> {}:  got = 1
    | timeout {10.ms} -> {}:  got = 2
  if got == 1: return 1
  {code: 18} exit

fn main() -> int [io]:
  let src = {ms: 300} openSource
  let r = {fd: src.fd} t
  return r
"""
  t.quietly: t.hostRuns "A265: exit may end a task that owes a value", 18
  t.bugFixed "A265: exit may end a task that owes a value"

  # A266 (#255): a guard that exits narrows what follows it, as one that returns does.
  t.src """
import sys
import fs
import console

fn main() -> int [io]:
  let r = {path: "/no"} fs::readFile
  if not r.ok:
    {code: 8} exit
  {text: r.value.content} printLine
  return 1
"""
  t.quietly: t.hostRuns "A266: a guard that exits narrows a result", 8
  t.bugFixed "A266: a guard that exits narrows a result"

  # A267 (#255): a fn's own `exit` is an ordinary fn.
  t.src """
fn exit({code: int}) -> void:
  let z = code

fn main() -> int:
  {code: 3} exit
  return 22
"""
  t.quietly: t.hostRuns "A267: a program's own exit returns", 22
  t.bugFixed "A267: a program's own exit returns"

  # A268 (#255): a statement after `exit` never runs, as after `return` (#238).
  t.src """
import sys

fn main() -> int [io]:
  {code: 2} exit
  return 0
"""
  t.quietly: t.badCheck "A268: a statement after exit is refused",
    "TK-ST03.*`exit` above it"
  t.bugFixed "A268: a statement after exit is refused"

  # A269 (#255): any other call that gives nothing may not end a fn that owes a value.
  t.src """
import console

fn f({x: int}) -> int [io]:
  {text: "a"} printLine

fn main() -> int [io]:
  return {x: 0} f
"""
  t.quietly: t.badCheck "A269: a void call may not end a fn that owes a value",
    "TK-TY52.*'f' must give int"
  t.bugFixed "A269: a void call may not end a fn that owes a value"

  # A270 (#255): ...nor a fn of the program's own that only calls `exit`.
  t.src """
import sys

fn stop({x: int}) -> void [io]:
  {code: x} exit

fn f({x: int}) -> int [io]:
  {x: x} stop

fn main() -> int [io]:
  return {x: 6} f
"""
  t.quietly: t.badCheck "A270: a fn that only calls exit does not count as exit",
    "TK-TY52.*'f' must give int"
  t.bugFixed "A270: a fn that only calls exit does not count as exit"

  # A271 (#255): ...but it may end a `-> !void` fn, which owes none. No backend built it.
  t.src """
import console

type E:
  | Bad

fn f({x: int}) -> !void [io, error: E]:
  if x == 1: return err E.Bad
  {text: "a"} printLine

fn main() -> int [io]:
  let r = {x: 0} f
  if r.ok: return 21
  return 2
"""
  t.quietly: t.hostRuns "A271: a void call ends a fallible void fn", 21
  t.bugFixed "A271: a void call ends a fallible void fn"

  # A272 (#255, ruled 2026-12-23): a path that reached the end of a fn owing a value
  # gave a 0 nobody wrote, on every backend. Tuck has no default values.
  t.src """
import console

fn f({x: int}) -> int [io]:
  if x > 0:
    return 1

fn main() -> int [io]:
  return {x: 0} f
"""
  t.quietly: t.badCheck "A272: an if with no else may not end a fn that owes a value",
    "TK-TY52.*when this `if` is not taken"
  t.bugFixed "A272: an if with no else may not end a fn that owes a value"

  # A273 (#255): ...a match arm that does not return.
  t.src """
type C:
  | A
  | B

fn g({c: C}) -> int:
  match c:
    A: return 1
    B:
      let z = 1

fn main() -> int:
  return {c: C.B} g
"""
  t.quietly: t.badCheck "A273: a match arm without a value may not end one",
    "TK-TY52.*can reach its end"
  t.bugFixed "A273: a match arm without a value may not end one"

  # A274 (#255): ...a `?int`, whose missing path read as present, holding 0.
  t.src """
fn f({x: int}) -> ?int:
  if x > 0: return 1

fn main() -> int:
  let r = {x: 0} f
  if r.ok: return 9
  return 3
"""
  t.quietly: t.badCheck "A274: a missing path in an optional fn is refused",
    "TK-TY52.*'f' must give"
  t.bugFixed "A274: a missing path in an optional fn is refused"

  # A275 (#255): ...a `loop:` that can break.
  t.src """
fn f({x: int}) -> int:
  var i = x
  loop:
    i = i + 1
    if i > 6: break

fn main() -> int:
  return {x: 0} f
"""
  t.quietly: t.badCheck "A275: a loop that breaks may not end one",
    "TK-TY52.*can reach its end"
  t.bugFixed "A275: a loop that breaks may not end one"

  # A276 (#255): a `loop:` with no `break` is never left but by its `return`.
  t.src """
fn f({x: int}) -> int:
  var i = x
  loop:
    i = i + 1
    if i > 6: return i

fn main() -> int:
  return {x: 0} f
"""
  t.quietly: t.hostRuns "A276: a loop with no break may end one", 7
  t.bugFixed "A276: a loop with no break may end one"

  # A277 (#255): a `critical:` that returns leaves the fn.
  t.src """
fn f({x: int}) -> int:
  critical:
    return 7

fn main() -> int:
  return {x: 0} f
"""
  t.quietly: t.hostRuns "A277: a critical block that returns may end one", 7
  t.bugFixed "A277: a critical block that returns may end one"

  # A278 (#237, ruled 2026-12-23). A stub followed no policy: every one gave a
  # made-up zero and ran on, and a fnsig's zero crashed when called. It now
  # follows the application's error policy. With none, the program stops there.
  t.src """
import console
import str

fnsig Counter = {} -> int

fn main() [io]:
  let c: Counter = {} makeCounter
  let n = {} c
  {text: n.toStr} printLine

pending:
  fn makeCounter() -> Counter [io]
"""
  t.quietly: t.hostRuns "A278: a stub with no policy stops the program", 1,
    "TUCK PENDING: stopped at makeCounter"
  t.bugFixed "A278: a stub with no policy stops the program"

  # A279: `exit` runs the handler first.
  t.src """
import console

errors [policy: exit]:
  on unhandled({code: u32, site: str}) [io]:
    {text: "handler " + site} printLine

pending:
  fn st() -> int

fn main() -> int [io]:
  let r = {} st
  return 7
"""
  t.quietly: t.hostRuns "A279: under exit a stub runs the handler and stops", 1, "handler st"
  t.bugFixed "A279: under exit a stub runs the handler and stops"

  # A280: `continue` carries on. A fallible fn gives an error, an optional one
  # nothing; a plain value is a made-up zero, which the compiler warns of.
  const goOn = """
import console

errors [policy: continue]:
  on unhandled({code: u32, site: str}) [io]:
    {text: "handler " + site} printLine

pending:
  fn plain() -> int
  fn nothing() -> void
  fn fallible() -> !int [io]
  fn optional() -> ?int

fn main() -> int [io]:
  let a = {} plain
  {} nothing
  let b = {} fallible
  if b.ok: return 1
  if b.err != Error.NotImplemented: return 2
  let c = {} optional
  if c.ok: return 3
  return 7 + a
"""
  t.src goOn
  t.quietly: t.hostRuns "A280: under continue a stub carries on", 7, "handler optional"
  t.bugFixed "A280: under continue a stub carries on"
  t.src goOn
  t.quietly: t.checkSays "A280: ...and a made-up value is warned of", "TK-PO05.*plain"
  t.bugFixed "A280: ...and a made-up value is warned of"

  # A281: a fn value has no zero to make up, so `continue` stops there too.
  t.src """
errors [policy: continue]:
  on unhandled({code: u32, site: str}):
    ...

fnsig Counter = {} -> int
type Holder = {n: int, f: Counter}

pending:
  fn mk() -> Holder

fn main() -> int:
  let h = {} mk
  return 7
"""
  t.quietly: t.hostRuns "A281: a stub owing a fn value stops under continue", 1,
    "TUCK PENDING: stopped at mk"
  t.bugFixed "A281: a stub owing a fn value stops under continue"

  # A282: `strict`, written out, allows no stub at all.
  t.src """
errors [policy: strict]

fn f({n: int}) -> int:
  ...

fn main() -> int:
  return {n: 1} f
"""
  t.quietly: t.badCheck "A282: strict refuses a stub", "TK-PO02.*'f' is not written yet"
  t.bugFixed "A282: strict refuses a stub"

  # A283: `...` in a branch and in a member announced nothing and gave nothing.
  t.src """
errors [policy: continue]:
  on unhandled({code: u32, site: str}):
    ...

object C:
  n: int

  fn may({self: C}) -> !int [io]:
    ...

fn f({n: int}) -> ?int:
  if n > 0:
    return 4
  ...

fn main() -> int [io]:
  var c = {n: 1} C
  let r = c.may
  if r.ok: return 1
  let a = {n: 0} f
  if a.ok: return 2
  let b = {n: 1} f
  if not b.ok: return 3
  return b.value
"""
  t.quietly: t.hostRuns "A283: `...` in a branch or a member is a stub too", 4,
    "TUCK PENDING: may invoked"
  t.bugFixed "A283: `...` in a branch or a member is a stub too"

  # A284: a partial library's stub follows the application.
  t.src """
import lib

errors [policy: continue]:
  on unhandled({code: u32, site: str}):
    ...

fn main() -> int:
  let r = {} lib::st
  return 7 + r
"""
  t.addFile("lib.tuck", """pending:
  fn st() -> int
""")
  t.quietly: t.hostRuns "A284: a library's stub follows the application's policy", 7,
    "TUCK PENDING: st invoked"
  t.bugFixed "A284: a library's stub follows the application's policy"

  # A285 (ruled 2026-12-23). Two record types that match entirely are one
  # type. A `Q` was let into a `P` place and built on no backend; in a list
  # or a type parameter it was refused. The program is now made to hold one of
  # them (type_merge), nested types and field order included.
  t.src """
import seq
type In1 = {v: int}
type In2 = {v: int}
type P = {a: int, i: In1, s: str}
type Q = {s: str, i: In2, a: int}
type Box[T] = {x: T}

fn mk({n: int}) -> Q:
  let j = {v: n} In2
  return {a: n, i: j, s: "x"} Q

fn sum({ps: Seq[P]}) -> int:
  var t = 0
  for p in ps:
    t += p.a + p.i.v
  return t

fn main() -> int:
  var qs: Seq[Q] = []
  let m = {n: 3} mk
  qs = {items: qs, value: m} push
  let t = {ps: qs} sum
  let y = {v: 9} In1
  var p = {a: 1, i: y, s: "z"} P
  if p == m: return 1
  p = m
  if p != m: return 2
  let z = {n: 5} mk
  let b: Box[P] = {x: z} Box
  return t + b.x.i.v
"""
  t.quietly: t.hostRuns "A285: two record types that match entirely are one", 11
  t.bugFixed "A285: two record types that match entirely are one"

  # A286: across modules too, whether or not they share the name.
  t.src """
import liba
import libb

fn area({w: int}) -> int:
  return w

fn main() -> int:
  let q = {n: 4} libb::mkPt
  let k = {n: 2} liba::mkPt
  let x = {p: q} liba::sumPt
  let y = {s: k} libb::sumSize
  let z = {s: k} libb::sumPt
  return x * 10 + y + z
"""
  t.addFile("liba.tuck", """type Pt = {w: int, h: int}

fn mkPt({n: int}) -> Pt:
  return {w: n, h: 1} Pt

fn sumPt({p: Pt}) -> int:
  return p.w + p.h
""")
  t.addFile("libb.tuck", """type Pt = {w: int, h: int}
type Size = {h: int, w: int}

fn mkPt({n: int}) -> Pt:
  return {w: n, h: 2} Pt

fn sumPt({s: Pt}) -> int:
  return s.w - s.h

fn sumSize({s: Size}) -> int:
  return s.w + s.h
""")
  t.quietly: t.hostRuns "A286: ...and across modules", 64
  t.bugFixed "A286: ...and across modules"

  # A287: anything else is two types, and the message says how they differ.
  const goesTo = """

fn main() -> int:
  let q = {a: 1, b: 2, c: 3} Q
  let p: P = q
  return p.a
"""
  for (what, p, q, says) in [
      ("an extra field", "type P = {a: int, b: int}", "type Q = {a: int, b: int, c: int}",
       "Q has a field 'c: int', P does not"),
      ("a field's type", "type P = {a: int, b: int, c: int}", "type Q = {a: int, b: u8, c: int}",
       "field 'b' is u8 in Q and int in P"),
      ("a layout", "type P [packed]:\n  a: int\n  b: int\n  c: int",
       "type Q = {a: int, b: int, c: int}", "P is \\[packed\\], Q is not"),
      ("an invariant", "type P:\n  a: int\n  b: int\n  c: int\n\n  invariant:\n    a < 10",
       "type Q = {a: int, b: int, c: int}", "P has invariant a < 10, Q does not"),
      ("an identity", "type P:\n  a: int\n  b: int\n  c: int\n  identity: a",
       "type Q = {a: int, b: int, c: int}", "P has `identity: a`, Q does not"),
      ("an object", "object P:\n  a: int\n  b: int\n  c: int",
       "type Q = {a: int, b: int, c: int}", "P is an object")]:
    t.src p & "\n\n" & q & "\n" & goesTo
    let name = "A287: " & what & " keeps two types apart"
    t.quietly: t.badCheck name, says
    t.bugFixed name

  # A288: generic records follow the same rule, by their declarations.
  t.src """
type P[T] = {a: T, b: int}
type Q[T] = {a: T, b: int}

fn main() -> int:
  let q = {a: 1, b: 2} Q
  let p: P[int] = q
  return p.a * 10 + p.b
"""
  t.quietly: t.hostRuns "A288: two generic records that match are one", 12
  t.bugFixed "A288: two generic records that match are one"

  # A289: an extra field still fills a fn's parameters by name (spec 2.5).
  t.src """
type Q = {a: int, b: int, c: int}

fn add({a: int, b: int}) -> int:
  return a * 10 + b

fn main() -> int:
  let q = {a: 1, b: 2, c: 3} Q
  return q add
"""
  t.quietly: t.hostRuns "A289: a wider record still fills parameters by name", 12
  t.bugFixed "A289: a wider record still fills parameters by name"

  # A294 (#262): an object goes into an interface FIELD as it goes into an
  # argument: held to `satisfies`, and wrapped. A record's field, an object's,
  # a list of them, a variant's.
  t.src """
interface G:
  fn get({self: Self}) -> int

object In:
  satisfies G
  n: int
  fn get({self: In}) -> int:
    return self.n

object Two:
  satisfies G
  n: int
  fn get({self: Two}) -> int:
    return self.n * 2

type Holder = {g: G, k: int}
type Many = {gs: Seq[G]}
type S:
  | One({g: G})
  | Nope

object Ob:
  g: G
  fn go({self: Ob}) -> int:
    return self.g.get

fn sum({s: S}) -> int:
  match s:
    One: return s.g.get
    Nope: return 0

fn main() -> int:
  let i = {n: 3} In
  let two = {n: 4} Two
  let five = {n: 5} Two
  let small = {n: 2} In
  let o = {g: i, k: 1} Holder
  let b = {g: two} Ob
  let m = {gs: [i, five]} Many
  let s = S.One {g: small}
  var t = 0
  for g in m.gs:
    t = t + g.get
  return o.g.get + b.go + t + {s: s} sum
"""
  t.quietly: t.hostRuns "A294: an object fills an interface field on every backend", 26
  t.bugFixed "A294: an object fills an interface field on every backend"
  t.src """
interface G:
  fn get({self: Self}) -> int

object In:
  satisfies G
  n: int
  fn get({self: In}) -> int:
    return self.n

object Two:
  n: int
  fn get({self: Two}) -> int:
    return self.n * 2

type Holder = {g: G, k: int}
type Many = {gs: Seq[G]}
type S:
  | One({g: G})
  | Nope

object Ob:
  g: G
  fn go({self: Ob}) -> int:
    return self.g.get

fn sum({s: S}) -> int:
  match s:
    One: return s.g.get
    Nope: return 0

fn main() -> int:
  let i = {n: 3} In
  let two = {n: 4} Two
  let five = {n: 5} Two
  let small = {n: 2} In
  let o = {g: i, k: 1} Holder
  let b = {g: two} Ob
  let m = {gs: [i, five]} Many
  let s = S.One {g: small}
  var t = 0
  for g in m.gs:
    t = t + g.get
  return o.g.get + b.go + t + {s: s} sum
"""
  t.quietly: t.badCheck "A294: ...and one that does not declare `satisfies` is refused", "does not declare `satisfies G`"
  t.bugFixed "A294: ...and one that does not declare `satisfies` is refused"

  # A295 (#263): `type Q = P` and `type IB = Box[int]` name the type; building
  # through the alias builds it.
  t.src """
type P = {a: int, b: int}
type Q = P
type R = Q
type Box[T] = {v: T}
type IB = Box[int]
object Ob:
  n: int
type Al = Ob

fn mk() -> R:
  return {a: 1, b: 2}

fn main() -> int:
  let q = {a: 1, b: 2} Q
  let r: R = {a: 3, b: 4}
  let r2 = {a: 1, b: 0} R
  let o = {n: 20} Al
  let x: IB = {v: 7}
  return q.a * 10 + q.b + r.a + r2.a + o.n + mk.b + x.v
"""
  t.quietly: t.hostRuns "A295: a construction through an alias, and a literal at one", 45
  t.bugFixed "A295: a construction through an alias, and a literal at one"
  t.src """
type Box[T] = {v: T}
type IB = Box[int]

fn main() -> int:
  let y = {v: 7} IB
  return y.v
"""
  t.quietly: t.hostRuns "A295: ...and through an alias of a generic applied", 7
  t.bugFixed "A295: ...and through an alias of a generic applied"

  # A296 (#264): D's `switch` takes no float; the match switches on its arm.
  t.src """
fn f({x: f64}) -> int:
  match x:
    1.5: return 1
    2.5: return 3
    _: return 2

fn g({x: f32}) -> int:
  let r = match x:
    0.5: 10
    _: 20
  return r

fn main() -> int:
  var n = 0
  for i in 0 ..< 3:
    match 0.25:
      0.25: n = n + 1
      _: n = n + 100
  return {x: 1.5} f + {x: 2.5} f + {x: 9.0} f + {x: 0.5} g + {x: 0.75} g + n
"""
  t.quietly: t.hostRuns "A296: a match on a float, as a statement and a value", 39
  t.bugFixed "A296: a match on a float, as a statement and a value"

  # A297 (#265): the receiver is `self`; what is missing is the argument.
  t.src """
object In:
  n: int
  fn grow({self: Self, k: int}) -> void:
    self.n = self.n + k

fn main() -> int:
  var i = {n: 4} In
  i.grow
  return i.n
"""
  t.quietly: t.badCheck "A297: a member called without its argument names the argument", "missing required field 'k: int'"
  t.bugFixed "A297: a member called without its argument names the argument"

  # A298 (#221): the predicate reads Log, but waits on Tally, whose last
  # message comes first. Log has to have it tested again. Batch mode is where
  # it always hung; the actor programs of `stackless` run all three modes.
  t.src readFile("tests/stackless/mixed_actors.tuck")
  t.quietly: t.hostRuns "A298: a waitUntil over two actors ends whichever changes last", 27
  t.bugFixed "A298: a waitUntil over two actors ends whichever changes last"
  t.quietly: t.emits "A298: ...the one read is started by name", "\"Log\"\\)"
  t.bugFixed "A298: ...the one read is started by name"

  # A299: a `[pure]` fn that can stop the program (a division by zero, an
  # overflow) did not build on Nim: the runtime's trap prints, and Nim counts
  # that as a side effect of the fn.
  t.src """
fn half({n: int}) -> int [pure]:
  return n /i 2

fn wrapSum({n: u8}) -> u8 [pure]:
  return n + 1

fn main() -> int:
  return ({n: 14} half) + (({n: 4} wrapSum) ^int)
"""
  t.quietly: t.hostRuns "A299: a pure fn may divide, and may overflow", 12
  t.bugFixed "A299: a pure fn may divide, and may overflow"

  # A300 (#246): `-n` is `0 - n`, checked like it. The minimum has no positive
  # twin: only Nim's debug build stopped, and D did not build it on an `i8`.
  t.src """
fn neg({n: i8}) -> i8:
  return -n
fn main() -> int:
  let r = {n: -128} neg
  if r < 0: return 7
  return 1
"""
  t.quietly: t.hostRuns "A300: negating the minimum of a narrow integer traps", 1,
    "Arithmetic overflow on i8: -"
  t.bugFixed "A300: negating the minimum of a narrow integer traps"

  # A301 (#272): the check that a loop's indexes are in range runs before the
  # loop, for an access the loop may never reach, and must not stop there.
  t.src """
fn total({xs: Seq[int], k: int, n: int}) -> int:
  var s = 0
  for j in 0 ..< 3:
    if k < 10:
      s = s + xs[k * n + j]
  return s

fn main() -> int:
  let xs = [1, 2, 3]
  return ({xs: xs, k: 4611686018427387904, n: 4} total) + ({xs: xs, k: 0, n: 4} total)
"""
  t.quietly: t.hostRuns "A301: a loop's bounds check does not stop the program", 6
  t.bugFixed "A301: a loop's bounds check does not stop the program"

  # A302 (#273): the left operand is read before the call on its right, for
  # checked arithmetic too. `w` was wrong before `int` was checked.
  t.src """
import time


actor Counter [queue: 8]:
  n: int = 0
  w: u8 = 1
  on bump():
    n = n + 1
    w = w + 1

fn nap({ms: u32}) -> int [io]:
  {ms: ms} time::sleepMs
  return 1

fn napW({ms: u32}) -> u8 [io]:
  {ms: ms} time::sleepMs
  return 1

task bumper({k: int}) -> {r: int} [io]:
  let w = {ms: 5} nap
  Counter send bump {}
  return {r: 0}

task run({k: int}) -> {r: int} [io]:
  {k: 1} bumper
  let a = Counter.n + {ms: 30} nap
  {k: 1} bumper
  let b = Counter.w * {ms: 30} napW
  return {r: a + (b ^int) * 10}

fn main() -> int [io]:
  let r = {k: 1} run
  return r.r
"""
  t.quietly: t.hostRuns "A302: checked `+` reads its left operand first", 21
  t.bugFixed "A302: checked `+` reads its left operand first"

  # A303 (#267): the rest of A231's class. A store into PART of a place
  # frees what was there: a field of a field, in a member...
  t.src """
import str
import seq

type R = {s: str, t: str}
type D2 = {r: R, n: int}

object Keep:
  c: R
  xs: Seq[int]
  name: str
  d: D2


  fn turn({self: Self}) -> void:
    self.d.r = {s: "q" + "r", t: self.d.r.s} R
    self.d.r.s = "u" + "v"

fn mk({n: int}) -> Keep:
  let c = {s: "ab" + n.toStr, t: "lit"} R
  let d = {r: c, n: 1} D2
  return {c: c, xs: [1], name: "lit", d: d} Keep

fn main() -> int:
  var k = {n: 3} mk
  k.turn
  k.turn
  return k.d.r.s.len
"""
  t.quietly: t.odinTracked "A303: a replaced field of a field is freed", 2
  t.bugFixed "A303: a replaced field of a field is freed"
  t.quietly: t.hostRuns "A303: a replaced field of a field is freed, the same everywhere", 2
  t.bugFixed "A303: a replaced field of a field is freed, the same everywhere"

  # ...a list a member grows...
  t.src """
import str
import seq

type R = {s: str, t: str}
type D2 = {r: R, n: int}

object Keep:
  c: R
  xs: Seq[int]
  name: str
  d: D2


  fn turn({self: Self, v: int}) -> void:
    self.xs = {items: self.xs, value: v} push

fn mk({n: int}) -> Keep:
  let c = {s: "ab" + n.toStr, t: "lit"} R
  let d = {r: c, n: 1} D2
  return {c: c, xs: [1], name: "lit", d: d} Keep

fn main() -> int:
  var k = {n: 3} mk
  for i in 0 ..< 50:
    k.turn {v: i}
  return k.xs.len
"""
  t.quietly: t.odinTracked "A303: a list a member grows is freed as it moves", 51
  t.bugFixed "A303: a list a member grows is freed as it moves"
  t.quietly: t.hostRuns "A303: a list a member grows is freed as it moves, the same everywhere", 51
  t.bugFixed "A303: a list a member grows is freed as it moves, the same everywhere"

  # ...a field of a variant...
  t.src """
import str
import seq

type R = {s: str, t: str}
type D2 = {r: R, xs: Seq[int]}
type Sh:
  | Box({w: str, xs: Seq[int]})
  | Dot

fn main() -> int:
  var s = {w: "a" + "b", xs: [1, 2]} Sh.Box
  s.w = "q" + "r"
  s.w = s.w + "t"
  s.xs = [3]
  match s:
    Box: return s.w.len * 10 + s.xs.len
    Dot: return 0
"""
  t.quietly: t.odinTracked "A303: a replaced field of a variant is freed", 31
  t.bugFixed "A303: a replaced field of a variant is freed"
  t.quietly: t.hostRuns "A303: a replaced field of a variant is freed, the same everywhere", 31
  t.bugFixed "A303: a replaced field of a variant is freed, the same everywhere"

  # ...and a field of a list's element.
  t.src """
import str
import seq

type R = {s: str, t: str}
type D2 = {r: R, xs: Seq[int]}
type Sh:
  | Box({w: str, xs: Seq[int]})
  | Dot

fn main() -> int:
  let c = {s: "ab" + "c", t: "lit"} R
  var rs = [c, c]
  rs[0] = {s: "zz" + "c", t: "lit"} R
  rs[1].s = "a" + "b"
  let q = rs[1].s
  rs[1].s = q + "k"
  return rs[0].s.len * 10 + rs[1].s.len
"""
  t.quietly: t.odinTracked "A303: a replaced field of an element is freed", 33
  t.bugFixed "A303: a replaced field of an element is freed"
  t.quietly: t.hostRuns "A303: a replaced field of an element is freed, the same everywhere", 33
  t.bugFixed "A303: a replaced field of an element is freed, the same everywhere"

  # A304: an argument read from the object a member changes is the object as
  # it was before the call, so the member may free what it replaces.
  t.src """
import str
import seq

type R = {s: str, t: str}
type D2 = {rs: Seq[R], n: int, r: R}
type Sh:
  | Box({w: str, xs: Seq[int]})
  | Dot
type W = {sh: Sh, k: int}

fn mk({n: int}) -> D2:
  let c = {s: "ab" + n.toStr, t: "lit"} R
  return {rs: [c, c], n: n, r: c} D2

object Keep:
  c: R
  n: int

  fn grow({self: Self, other: Keep, r: R}) -> int:
    self.c = {s: other.c.s + "x", t: r.s} R
    self.n = self.n + 1
    return other.c.s.len * 10 + r.s.len

  fn turn({self: Self}) -> void:
    self.c = {s: "p" + "q", t: "m" + "m"} R

  fn take({self: Self}) -> R:
    self.n = 4
    return self.c

  fn both({self: Self}) -> int:
    let v = self.c
    self.turn
    return v.s.len * 10 + self.c.s.len

fn main() -> int:
  let c = {s: "abc" + "d", t: "l" + "m"} R
  var k = {c: c, n: 1} Keep
  let a = k.grow {other: k, r: k.c}
  let b = k.both
  let t = k.take
  k.turn
  return a + b + t.s.len + k.c.s.len
"""
  t.quietly: t.odinTracked "A304: an argument read from the changed object keeps its value", 100
  t.bugFixed "A304: an argument read from the changed object keeps its value"
  t.quietly: t.hostRuns "A304: an argument read from the changed object keeps its value, the same everywhere", 100
  t.bugFixed "A304: an argument read from the changed object keeps its value, the same everywhere"

  # A305: Odin read a match's payload through the copy the match took, after a
  # member call in the arm had replaced it.
  t.src """
import str
import seq

type R = {s: str, t: str}
type D2 = {rs: Seq[R], n: int, r: R}
type Sh:
  | Box({w: str, xs: Seq[int]})
  | Dot
type W = {sh: Sh, k: int}

fn mk({n: int}) -> D2:
  let c = {s: "ab" + n.toStr, t: "lit"} R
  return {rs: [c, c], n: n, r: c} D2

object Keep:
  sh: Sh
  rs: Seq[R]

  fn turn({self: Self}) -> void:
    self.sh = {w: "z" + "z", xs: [2, 3]} Sh.Box
    self.rs = []

fn main() -> int:
  let b0 = {w: "ab" + "c", xs: [1]} Sh.Box
  let c = {s: "abc" + "d", t: "l" + "m"} R
  var k = {sh: b0, rs: [c, c]} Keep
  var t = 0
  match k.sh:
    Box:
      let w = k.sh.w
      k.turn
      t = w.len * 10 + k.sh.w.len
    Dot: t = 1
  k.rs = [c, c, c]
  for r in k.rs:
    k.turn
    t = t + r.s.len
  return t
"""
  t.quietly: t.odinTracked "A305: a match arm sees what a member call changed", 44
  t.bugFixed "A305: a match arm sees what a member call changed"
  t.quietly: t.hostRuns "A305: a match arm sees what a member call changed, the same everywhere", 44
  t.bugFixed "A305: a match arm sees what a member call changed, the same everywhere"

  # ...in a member, through `self`, and after the whole subject is replaced.
  t.src """
import str
import seq

type Sh:
  | Box({w: str, xs: Seq[int]})
  | Dot
type H = {sh: Sh, n: int}

object Keep:
  sh: Sh

  fn flip({self: Self}) -> void:
    self.sh = {w: "zz" + "z", xs: [2, 3]} Sh.Box

  fn go({self: Self}) -> int:
    match self.sh:
      Box:
        self.flip
        return self.sh.w.len * 10 + self.sh.xs.len
      Dot: return 0

fn look({k: Keep}) -> int:
  match k.sh:
    Box:
      var j = k
      j.flip
      return k.sh.w.len + j.sh.w.len
    Dot: return 0

fn main() -> int:
  let b0 = {w: "a" + "c", xs: [1]} Sh.Box
  var k = {sh: b0} Keep
  let a = {k: k} look
  let b = k.go
  var h = {sh: b0, n: 1} H
  match h.sh:
    Box:
      h = {sh: k.sh, n: 2} H
      match h.sh:              # any variant now: asked again (A313)
        Box: return a * 10 + b + h.sh.w.len
        Dot: return 1
    Dot: return 0
"""
  t.quietly: t.odinTracked "A305: a match arm in a member sees it too", 85
  t.bugFixed "A305: a match arm in a member sees it too"
  t.quietly: t.hostRuns "A305: a match arm in a member sees it too, the same everywhere", 85
  t.bugFixed "A305: a match arm in a member sees it too, the same everywhere"

  # A306 (#257): a store into a variant's field, through a holder too.
  t.src """
type Shape:
  | Box({w: int, h: int})
  | Dot

type Holder:
  s: Shape

fn main() -> int:
  var s = {w: 2, h: 3} Shape.Box
  s.w = 5
  s.h += 1
  var k = {s: s} Holder
  k.s.w = 6
  match k.s:
    Box:
      return k.s.w * s.h
    Dot:
      return 0
"""
  t.quietly: t.hostRuns "A306: a variant's field can be assigned", 24
  t.bugFixed "A306: a variant's field can be assigned"

  # A307: Nim lost the text `echo` makes of a number, and the copy its
  # constructor makes of a value put in an interface. Checked by the emission:
  # no backend but Odin has an allocation tracker.
  t.src """
import seq
import str

type R = {s: str, t: str}

interface Grows:
  fn grow({self: Self, r: R}) -> int
  fn size({self: Self}) -> int

object Keep:
  satisfies Grows
  c: R
  xs: Seq[int]

  fn grow({self: Self, r: R}) -> int:
    self.c = {s: "new" + r.t, t: r.s} R
    self.xs = {items: self.xs, value: r.s.len} push
    self.c.s = self.c.s + "!" + r.s
    return r.s.len

  fn size({self: Self}) -> int:
    return self.c.s.len + self.xs.len

object Outer:
  k: Keep
  ks: Seq[Keep]

  fn step({self: Self}) -> int:
    let a = self.k.grow {r: self.k.c}
    self.ks[0].c.s = "e" + self.ks[1].c.s
    self.ks = {items: self.ks, value: self.k} push
    let b = self.ks[0].size
    return a + b

fn main() -> int:
  let c = {s: "abc" + "d", t: "l" + "m"} R
  let k = {c: c, xs: []} Keep
  let k2 = {c: c, xs: [1, 2]} Keep
  var gs: Seq[Grows] = [k, k2]
  var g: Grows = k
  let a = g.size
  let b = 1
  let d = 2
  return a + b + d + g.size * 10 + gs[1].size
"""
  t.quietly: t.odinTracked "A307: a value printed and a value put in an interface", 53
  t.bugFixed "A307: a value printed and a value put in an interface"
  t.quietly: t.hostRuns "A307: a value printed and a value put in an interface, the same everywhere", 53
  t.bugFixed "A307: a value printed and a value put in an interface, the same everywhere"
  t.quietly: t.emits "A307: Nim puts the value's own bits in the interface", "Val: tuckBits\\("
  t.bugFixed "A307: Nim puts the value's own bits in the interface"
  t.src "fn main() -> void [io]:\n  let n = 5\n  n echo\n"
  t.quietly: t.emits "A307: Nim frees the text it echoes", "tuckEcho\\("
  t.bugFixed "A307: Nim frees the text it echoes"

  # A308 (#274): a left operand is the value from before the call on its right.
  # A text or a list is a pointer, and the call may free what it points at: a
  # member that replaces the field...
  t.src """
import str
import seq

type R = {s: str, n: int}

object Keep:
  c: R
  xs: Seq[str]

  fn turn({self: Self}) -> str:
    self.c = {s: "xyz" + "w", n: 5} R
    self.xs = ["qqq" + "q"]
    return "a" + "b"

  fn both({self: Self}) -> int:
    let t = self.c.s + self.turn
    return t.len

fn mk() -> Keep:
  let c = {s: "m" + "n", n: 1} R
  return {c: c, xs: ["p" + "p"]} Keep

fn join({a: str, n: int, b: str}) -> int:
  return a.len * 100 + n * 10 + b.len

fn main() -> int:
  var k = {} mk
  let a = k.c.s + k.turn
  var j = {} mk
  let b = j.xs[0] + j.turn
  var h = {} mk
  let c = h.c.n + h.turn.len
  var f = {} mk
  let e = f.both
  if a.len != 4: return 1
  if b.len != 4: return 2
  if c != 3: return 3
  if e != 4: return 5
  return 0
"""
  t.quietly: t.odinTracked "A308: a read before a member call that replaces it, nothing freed twice", 0
  t.bugFixed "A308: a read before a member call that replaces it, nothing freed twice"
  t.quietly: t.hostRuns "A308: a read before a member call that replaces it", 0
  t.bugFixed "A308: a read before a member call that replaces it"

  # ...a fn that changes a slab's cell...
  t.src """
import str

type Node:
  name: str
  n: int

slab Nodes = Node

fn poke({r: NodesRef}) -> str:
  r.name = "long" + "er"
  r.n = 7
  return "a" + "b"

fn main() -> int:
  let r = Nodes.new {name: "x" + "y", n: 1}
  let a = r.name + {r: r} poke
  let q = Nodes.new {name: "x" + "y", n: 1}
  let b = q.n + ({r: q} poke).len
  Nodes.reset
  return a.len * 10 + b
"""
  t.quietly: t.hostRuns "A308: a read before a call that changes a slab", 43
  t.bugFixed "A308: a read before a call that changes a slab"

  # ...a wait in which an actor takes a message (`bumper` sends it well after
  # the read, which may itself let other tasks run, #282)...
  t.src """
import time

actor Counter [queue: 8]:
  t: str = "a"
  n: int = 1
  on bump():
    t = t + "b"
    n = n + 1

fn nap({ms: u32}) -> str [io]:
  {ms: ms} time::sleepMs
  return "c" + "d"

task bumper({k: int}) -> {r: int} [io]:
  {ms: 100} time::sleepMs
  Counter send bump {}
  return {r: 0}

task paths({k: int}) -> {r: int} [io]:
  {k: 1} bumper
  let c = Counter.t + {ms: 400} nap
  {k: 1} bumper
  let d = Counter.n + ({ms: 400} nap).len
  return {r: c.len * 10 + d}

fn main() -> int [io]:
  let r = {k: 1} paths
  return r.r
"""
  t.quietly: t.hostRuns "A308: a read before a wait", 34
  t.bugFixed "A308: a read before a wait"

  # ...and in conditions, where nothing can stand ahead of the expression.
  t.src """
import str
import seq

type R = {s: str, n: int}

object Keep:
  c: R
  n: int

  fn turn({self: Self}) -> str:
    self.c = {s: "xyz" + "w", n: 5} R
    self.n = self.n + 1
    return "a" + "b"

  fn bump({self: Self}) -> int:
    self.n = self.n + 1
    self.c.s = self.c.s + "q"
    return self.n

  fn add({self: Self, v: int}) -> int:
    self.n = self.n + v
    return self.n

  fn label({self: Self}) -> str:
    return self.c.s + "!"

fn join({a: str, b: str}) -> int:
  return a.len * 10 + b.len

fn mk() -> Keep:
  let c = {s: "m" + "n", n: 1} R
  return {c: c, n: 1} Keep

fn cond() -> int:
  var k = {} mk
  var i = 0
  for k.c.s == "m" + "n" and k.c.s + k.turn == "mnab":
    i += 1
  if k.n == 9:
    return 9
  elif k.c.s + k.turn != "xyzwab":
    return 8
  elif k.n + k.bump != 7:
    return 7
  var t = 0
  for k.n + k.bump < 12:
    t += 1
  return i * 10 + t

fn main() -> int:
  var k = {} mk
  let a = k.n + k.bump
  let b = k.n * 10 + k.bump * k.n
  let c = {a: k.c.s, b: k.turn} join
  let d = k.label.len + k.turn.len
  let e = k.c.s + k.label + k.turn
  let f = k.add {v: k.n}
  if a != 3: return 1
  if b != 29: return b
  if c != 42: return c
  if d != 7: return 4
  if e.len != 11: return 5
  if f != 12: return 6
  if k.c.s.len + k.bump + k.c.s.len != 22: return 7
  return 100 + {} cond
"""
  t.quietly: t.odinTracked "A308: reads in conditions keep their order, nothing leaked", 112
  t.bugFixed "A308: reads in conditions keep their order, nothing leaked"
  t.quietly: t.hostRuns "A308: reads in conditions keep their order", 112
  t.bugFixed "A308: reads in conditions keep their order"

  # A309 (#276): a bare record literal is the construction of the type its place
  # states. An actor's field did not say so to the backends...
  t.src """
type R = {a: str, b: int}
type Q = {r: R, xs: Seq[R]}

actor Log [queue: 64]:
  r: R = {a: "a", b: 3}
  q: Q = {r: {a: "x", b: 4}, xs: [{a: "y", b: 5}]}
  on add({v: int}):
    r = {a: "p", b: v}

fn main() -> int:
  let z: R = {a: "z", b: 1}
  return Log.r.b + z.b + Log.q.r.b
"""
  t.quietly: t.hostRuns "A309: an actor field starts as a bare literal of its type", 8
  t.bugFixed "A309: an actor field starts as a bare literal of its type"

  # ...nor did any place whose type is an object.
  t.src """
type R = {a: int}

object Keep:
  c: R
  n: int

  fn size({self: Self}) -> int:
    return self.n + self.c.a

type H = {k: Keep}

fn mk() -> Keep:
  return {c: {a: 1}, n: 2}

fn main() -> int:
  let k: Keep = {c: {a: 1}, n: 2}
  return k.size
"""
  t.quietly: t.hostRuns "A309: a bare literal builds the object its place states", 3
  t.bugFixed "A309: a bare literal builds the object its place states"

  # A310 (#275): a text built in a loop's condition, an `elif` or the right side
  # of `and`/`or` had no statement to be freed in...
  t.src """
fn mk({n: int}) -> str:
  return "ab" + (if n > 2: "c" else: "d")

fn yes({t: str}) -> bool:
  return t == "abc"

fn pick({i: int}) -> int:
  if i == 9:
    return 1
  elif {n: i} mk == "abd":
    return 2
  elif i > 5 or {n: i} mk == "abd":
    return 4
  else:
    return 3

fn count() -> int:
  var i = 0
  var odd = 0
  for i < 8 and ({n: i} mk).len == 3:
    i += 1
    if i % 2 == 0 and not (i == 6 and {n: i} mk == "abc"):
      continue
    if i == 7 or {n: i} mk == "zz":
      break
    odd += 1
  return i * 10 + odd

fn main() -> int:
  var i = 0
  for {n: i} mk != "abc":
    i += 1
  let both = i > 0 and {n: i} mk == "abc"
  let t = if both and {n: i} mk != "q": 10 else: 20
  let a = {i: 1} pick
  let b = {i: 3} pick
  return ({} count) + i + t + a + b
"""
  t.quietly: t.odinTracked "A310: a text built in a condition is freed", 92
  t.bugFixed "A310: a text built in a condition is freed"
  t.quietly: t.hostRuns "A310: a text built in a condition is freed, on every backend", 92
  t.bugFixed "A310: a text built in a condition is freed, on every backend"

  # ...nor in the condition of an `if` used as a value.
  t.src """
fn mk({n: int}) -> str:
  return "ab" + (if n > 2: "c" else: "d")

fn pre({a: str, n: int}) -> str:
  return "x" + (if n > 2: a else: "d")

fn main() -> int:
  let w = {n: 3} mk
  let a = if {n: 3} mk == "abc": 1 else: 2
  let b = if a == 1 and {n: 1} mk == "abc": 10 else: 20
  let c = if a == 2: "p" + "q" else: w
  let p = {a: w, n: 5} pre
  let n = ({n: 4} mk).len
  return if not ({n: 3} mk == "z") and c == "abc" and p.len == 4: a + b + n else: 9
"""
  t.quietly: t.odinTracked "A310: a text built to choose a value is freed", 24
  t.bugFixed "A310: a text built to choose a value is freed"
  t.quietly: t.hostRuns "A310: a text built to choose a value is freed, on every backend", 24
  t.bugFixed "A310: a text built to choose a value is freed, on every backend"
  t.quietly: t.emits "A310: Nim lends a chosen text its own bits", "tuckBits\\(\"d\"\\)"
  t.bugFixed "A310: Nim lends a chosen text its own bits"

  # A311 (#281): a value lent from a slab's cell is taken first where the cell
  # may change before its last read. Into a call that replaces it: directly,
  # through a fn value, an interface, a member, a raised event; a plain record
  # too, which goes by its address.
  t.src """
fnsig Act = {t: str, r: NodesRef} -> int

registry Ev:
  | Gone({k: int})

type P:
  a: int
  b: int
  c: int
  d: int
  e: int

type Node:
  name: str
  p: P

slab Nodes = Node

interface Job:
  fn go({t: str, r: NodesRef}) -> int

object Wipe:
  satisfies Job
  n: int
  fn go({t: str, r: NodesRef}) -> int:
    return {t: t, r: r} show

object Keep:
  satisfies Job
  n: int
  fn go({t: str, r: NodesRef}) -> int:
    return t.len

on Ev.Gone({k: int}):
  Nodes.reset

fn show({t: str, r: NodesRef}) -> int:
  r.name = "ZZ" + "ZZ"
  let other = "QQ" + "QQ"
  if t == "good": return other.len
  return 0

fn first({p: P, r: NodesRef}) -> int:
  r.p = {a: 9, b: 9, c: 9, d: 9, e: 9} P
  return p.a

fn through({act: Act, r: NodesRef}) -> int:
  return {t: r.name, r: r} act

fn raised({t: str}) -> int:
  Ev.raise Gone {k: 1}
  let other = "QQ" + "QQ"
  if t == "good": return other.len
  return 0

fn does({j: Job, r: NodesRef}) -> int:
  return j.go {t: r.name, r: r}

fn main() -> int:
  let p = {a: 1, b: 2, c: 3, d: 4, e: 5} P
  let r = Nodes.new {name: "go" + "od", p: p}
  let a = {t: r.name, r: r} show
  r.name = "go" + "od"
  let b = {act: :show, r: r} through
  r.name = "go" + "od"
  let w: Wipe = {n: 1}
  let c = {j: w, r: r} does
  r.name = "go" + "od"
  let d = w.go {t: r.name, r: r}
  r.name = "go" + "od"
  let e = {p: r.p, r: r} first
  let f = {t: r.name} raised
  return a + b + c + d + e * 100 + f
"""
  t.quietly: t.odinTracked "A311: a value lent from a cell the call replaces", 120
  t.bugFixed "A311: a value lent from a cell the call replaces"
  t.quietly: t.hostRuns "A311: a value lent from a cell the call replaces, on every backend", 120
  t.bugFixed "A311: a value lent from a cell the call replaces, on every backend"

  # ...walked by a loop whose body replaces it (a list, a plain array), and in
  # conditions, which have no statement of their own to take it in.
  t.src """
type Node:
  name: str
  kids: Seq[str]
  pos: Array[3, int]

slab Nodes = Node

fn clear({r: NodesRef}) -> int:
  r.kids = ["zz" + "zz"]
  r.pos = [5, 5, 5]
  return 1

fn same({t: str, r: NodesRef}) -> bool:
  r.name = "zz" + "zz"
  let other = "yy" + "yy"
  return t == "good" and other.len == 4

fn main() -> int:
  let a = "aa" + "aa"
  let r = Nodes.new {name: "go" + "od", kids: [a, a, a], pos: [1, 1, 1]}
  var t = 0
  for k in r.kids:
    let c = {r: r} clear
    if k == "aaaa": t += 1
  r.pos = [1, 1, 1]
  for n in r.pos:
    let c = {r: r} clear
    t += n * 10
  for {t: r.name, r: r} same:
    t += 100
  if t == 0: t = 1
  elif {t: r.name, r: r} same: t = 2
  Nodes.reset
  return t
"""
  t.quietly: t.odinTracked "A311: a loop over a cell its body replaces", 133
  t.bugFixed "A311: a loop over a cell its body replaces"
  t.quietly: t.hostRuns "A311: a loop over a cell its body replaces, on every backend", 133
  t.bugFixed "A311: a loop over a cell its body replaces, on every backend"

  # ...and only there: a call or a body that changes ANOTHER field of the cell
  # leaves the lent one alone, and a tree is walked without a copy per node.
  t.src """
type Node:
  depth: int
  label: str
  kids: Seq[NodesRef]

slab Nodes = Node

fn mark({r: NodesRef, d: int}) -> int:
  r.depth = d
  var t = 1
  for c in r.kids:
    let k = {r: c, d: d + 1} mark
    t += k
  return t

fn tag({s: str, r: NodesRef}) -> int:
  r.depth = 7
  return s.len

fn main() -> int:
  let a = Nodes.new {depth: 0, label: "a" + "b", kids: []}
  let b = Nodes.new {depth: 0, label: "a" + "b", kids: [a]}
  let k = {r: b, d: 0} mark
  let j = {s: b.label, r: b} tag
  Nodes.reset
  return k * 10 + j
"""
  t.quietly: t.omits "A311: another field's change copies nothing", "tuckOwnTmp|tuckWalk|tuckCopy"
  t.bugFixed "A311: another field's change copies nothing"
  t.quietly: t.odinTracked "A311: another field's change copies nothing, and it runs", 22
  t.bugFixed "A311: another field's change copies nothing, and it runs"

  # A raise lends its payload to the handlers, and they may free the cell. One
  # with a delivery kind runs them at once too, on a hosted build.
  t.src """
registry Ev:
  | Gone({t: str})
  | Late({k: int}) [latest]

type Node:
  name: str

slab Nodes = Node

on Ev.Gone({t: str}):
  Nodes.reset
  let o = "QQ" + "QQ"
  if t != "good": Ev.raise Late {k: 1}

on Ev.Late({k: int}):
  Nodes.reset

fn late({t: str}) -> int:
  Ev.raise Late {k: 1}
  let o = "QQ" + "QQ"
  if t == "good": return o.len
  return 0

fn main() -> int:
  let r = Nodes.new {name: "go" + "od"}
  Ev.raise Gone {t: r.name}
  let n = Nodes.count
  let s = Nodes.new {name: "go" + "od"}
  return {t: s.name} late * 10 + n
"""
  t.quietly: t.odinTracked "A311: a raise lent a cell its handler frees", 40
  t.bugFixed "A311: a raise lent a cell its handler frees"
  t.quietly: t.hostRuns "A311: a raise lent a cell its handler frees, on every backend", 40
  t.bugFixed "A311: a raise lent a cell its handler frees, on every backend"

  # A312 (#277): what a cell's field held is freed when it is replaced, a
  # record's and a sum's too, and by `set`.
  t.src """
import seq

type Sh:
  | Box({w: str})
  | Num({n: int})

type In:
  t: str
  u: Seq[str]

type Node:
  name: str
  items: Seq[str]
  at1: In
  sh: Sh

slab Nodes = Node

fn main() -> int:
  let u = ["p" + "q"]
  let i = {t: "a" + "b", u: u} In
  let b = {w: "go" + "od"} Sh.Box
  var r = Nodes.new {name: "g", items: u, at1: i, sh: b}
  let s = r
  for k in 0 ..< 4:
    r.name = r.name + "x"
    r.name = "<" + r.name
    r.name += "y"
    s.name = r.name
    r.items = {items: r.items, value: "z" + "z"} push
    r.items[0] = r.items[1] + "!"
    r.at1 = {t: s.at1.t + "c", u: u} In
    let c = {n: k} Sh.Num
    r.sh = c
    r.sh = b
  let v = {name: r.name, items: u, at1: r.at1, sh: b} Node
  Nodes.set {r: r, value: v}
  let n = r.name.len * 10 + r.at1.t.len
  Nodes.free {r: r}
  return n
"""
  t.quietly: t.odinTracked "A312: what a cell held is freed when it is replaced", 136
  t.bugFixed "A312: what a cell held is freed when it is replaced"
  t.quietly: t.hostRuns "A312: what a cell held is freed when it is replaced, on every backend", 136
  t.bugFixed "A312: what a cell held is freed when it is replaced, on every backend"
  t.quietly: t.emits "A312: Nim's set frees the old value", "tuckReplace\\(tuckSlabCell\\([^)]*\\)\\.value, "
  t.bugFixed "A312: Nim's set frees the old value"

  # A313 (#284, ruled 2026-12-23): an arm reads its variant's fields only while
  # nothing may have replaced the subject.
  const Subject = """
type Sh:
  | Box({w: str})
  | Num({n: int})

type Node:
  sh: Sh
  n: int

slab Nodes = Node

fn num({k: int}) -> Sh:
  return {n: k} Sh.Num

fn wipe({r: NodesRef}) -> int:
  r.sh = {k: 7} num
  return 1

fn touch({r: NodesRef}) -> int:
  r.n = r.n + 1
  return 1

object K:
  sh: Sh
  n: int
  fn bump() -> int:
    self.n = self.n + 1
    return self.n
  fn turn() -> int:
    self.sh = {k: 9} num
    return 1
  fn deep() -> int:
    return self.turn
  fn same() -> int:
    self.sh = {w: "zz" + "zz"} Sh.Box
    return 1

fn main() -> int:
  let b = {w: "go" + "od"} Sh.Box
  var k: K = {sh: b, n: 1}
  let r = Nodes.new {sh: b, n: 1}
  match PLACE:
    Box:
BODY
      return PLACE.w.len
    Num: return 0
"""
  for (name, place, body) in [
      ("a member that writes it", "k.sh", "      let j = k.deep"),
      ("a store to it", "k.sh", "      k.sh = {k: 9} num"),
      ("a store to what holds it", "k.sh", "      let o: K = {sh: b, n: 3}\n      k = o"),
      ("a call that replaces its cell", "r.sh", "      let j = {r: r} wipe"),
      ("another reference to its cell", "r.sh", "      let s = r\n      s.sh = {k: 9} num"),
      ("one branch", "k.sh", "      if k.n > 0:\n        let j = k.turn"),
      ("the turn of a loop before", "k.sh",
       "      for i in 0 ..< 2:\n        let l = k.sh.w.len\n        let j = k.turn"),
      ("a match in between", "k.sh",
       "      let j = k.turn\n      match k.sh:\n        Box: k.n = 2\n        Num: k.n = 3")]:
    t.src Subject.replace("PLACE", place).replace("BODY", body)
    t.quietly: t.badCheck "A313: an arm's field after " & name, "TK-SC05.*may have replaced"
    t.bugFixed "A313: an arm's field after " & name
  for (name, place, body) in [
      ("a change to another field", "k.sh", "      let j = k.bump\n      k.n = 5"),
      ("a change to another field of its cell", "r.sh", "      let j = {r: r} touch\n      r.n = 8"),
      ("a member that stores its own variant", "k.sh", "      let j = k.same"),
      ("its own variant stored again", "k.sh", "      let c = {w: \"x\" + \"yyy\"} Sh.Box\n      k.sh = c"),
      ("a branch that left", "k.sh", "      if k.n > 5:\n        return k.turn")]:
    t.src Subject.replace("PLACE", place).replace("BODY", body)
    t.quietly: t.hostRuns "A313: an arm's field after " & name & " is read", 4
    t.bugFixed "A313: an arm's field after " & name & " is read"

  # The object is another module's: its members are read there, by `check` too,
  # which otherwise loads signatures alone.
  t.src """
import holder

fn main() -> int:
  var k = {w: "good"} make
  match k.sh:
    Box:
      let n = k.turn
      return k.sh.w.len + n
    Num: return 0
"""
  t.addFile "holder.tuck", """
type Sh:
  | Box({w: str})
  | Num({n: int})

object K:
  sh: Sh
  fn turn() -> int:
    let b = {n: 9} Sh.Num
    self.sh = b
    return 1

fn make({w: str}) -> K:
  let b = {w: w} Sh.Box
  let k: K = {sh: b}
  return k
"""
  t.quietly: t.badCheck "A313: a member of another module's object replaces it", "TK-SC05"
  t.bugFixed "A313: a member of another module's object replaces it"
  t.quietly: t.badCheck "A313: and with that module's signatures cached", "TK-SC05"
  t.bugFixed "A313: and with that module's signatures cached"

  # ...a fn declared to return the arm's variant keeps the proof, and one that
  # may return any takes it from a plain local too.
  t.src """
type U = {id: int}
type Conn:
  | Idle({n: int})
  | Authed({fd: int, user: U})
  transitions:
    Idle -> Authed
    Authed -> Idle
    Authed -> Authed

type Sh:
  | Box({w: str})
  | Dot

type K = {c: Conn, sh: Sh}

fn keep({c: Conn.Authed, tag: int}) -> Conn.Authed:
  return c

fn drop({c: Conn.Authed}) -> Conn.Idle:
  return {n: c.fd} Conn.Idle

fn any({n: int}) -> Sh:
  if n > 1: return {w: "a" + "b"} Sh.Box
  return Sh.Dot

fn main() -> int:
  var c = {n: 1} Conn.Idle
  let u = {id: 3} U
  c = {fd: 2, user: u} Conn.Authed
  let bx = {w: "a" + "b"} Sh.Box
  var k = {c: c, sh: bx} K
  var s = {w: "x" + "y"} Sh.Box
  match k.c:
    Authed:
      k.c = {c: k.c, tag: 1} keep
      return k.c.user.id
    _: return 1
"""
  t.quietly: t.okCheck "A313: a store of a fn's declared variant is accepted"
  t.bugFixed "A313: a store of a fn's declared variant is accepted"
  t.src """
type U = {id: int}
type Conn:
  | Idle({n: int})
  | Authed({fd: int, user: U})
  transitions:
    Idle -> Authed
    Authed -> Idle
    Authed -> Authed

type Sh:
  | Box({w: str})
  | Dot

type K = {c: Conn, sh: Sh}

fn keep({c: Conn.Authed, tag: int}) -> Conn.Authed:
  return c

fn drop({c: Conn.Authed}) -> Conn.Idle:
  return {n: c.fd} Conn.Idle

fn any({n: int}) -> Sh:
  if n > 1: return {w: "a" + "b"} Sh.Box
  return Sh.Dot

fn main() -> int:
  var c = {n: 1} Conn.Idle
  let u = {id: 3} U
  c = {fd: 2, user: u} Conn.Authed
  let bx = {w: "a" + "b"} Sh.Box
  var k = {c: c, sh: bx} K
  var s = {w: "x" + "y"} Sh.Box
  match c:
    Authed:
      c ..keep {tag: 1}
      return c.user.id
    _: return 1
"""
  t.quietly: t.okCheck "A313: a chain of one is accepted"
  t.bugFixed "A313: a chain of one is accepted"
  t.src """
type U = {id: int}
type Conn:
  | Idle({n: int})
  | Authed({fd: int, user: U})
  transitions:
    Idle -> Authed
    Authed -> Idle
    Authed -> Authed

type Sh:
  | Box({w: str})
  | Dot

type K = {c: Conn, sh: Sh}

fn keep({c: Conn.Authed, tag: int}) -> Conn.Authed:
  return c

fn drop({c: Conn.Authed}) -> Conn.Idle:
  return {n: c.fd} Conn.Idle

fn any({n: int}) -> Sh:
  if n > 1: return {w: "a" + "b"} Sh.Box
  return Sh.Dot

fn main() -> int:
  var c = {n: 1} Conn.Idle
  let u = {id: 3} U
  c = {fd: 2, user: u} Conn.Authed
  let bx = {w: "a" + "b"} Sh.Box
  var k = {c: c, sh: bx} K
  var s = {w: "x" + "y"} Sh.Box
  match s:
    Box:
      s = {n: 1} any
      return s.w.len
    Dot: return 1
"""
  t.quietly: t.badCheck "A313: a local given any variant is refused", "TK-SC05"
  t.bugFixed "A313: a local given any variant is refused"
  t.src """
type U = {id: int}
type Conn:
  | Idle({n: int})
  | Authed({fd: int, user: U})
  transitions:
    Idle -> Authed
    Authed -> Idle
    Authed -> Authed

type Sh:
  | Box({w: str})
  | Dot

type K = {c: Conn, sh: Sh}

fn keep({c: Conn.Authed, tag: int}) -> Conn.Authed:
  return c

fn drop({c: Conn.Authed}) -> Conn.Idle:
  return {n: c.fd} Conn.Idle

fn any({n: int}) -> Sh:
  if n > 1: return {w: "a" + "b"} Sh.Box
  return Sh.Dot

fn main() -> int:
  var c = {n: 1} Conn.Idle
  let u = {id: 3} U
  c = {fd: 2, user: u} Conn.Authed
  let bx = {w: "a" + "b"} Sh.Box
  var k = {c: c, sh: bx} K
  var s = {w: "x" + "y"} Sh.Box
  match s:
    Box:
      var t = 0
      for i in 0 ..< 2:
        t = t + s.w.len
        s = {n: 1} any
      return t
    Dot: return 1
"""
  t.quietly: t.badCheck "A313: ...by the round of a loop before is refused", "TK-SC05"
  t.bugFixed "A313: ...by the round of a loop before is refused"

  # A314 (#287): a text or list built in an interface call's argument is freed.
  t.src """
interface Act:
  fn go({t: str, k: int, u: Seq[str]}) -> str

object Wipe:
  satisfies Act
  n: int
  fn go({t: str, k: int, u: Seq[str]}) -> str:
    return t

object Keep:
  satisfies Act
  n: int
  fn go({t: str, k: int, u: Seq[str]}) -> str:
    return u[0] + "k"

fn run({a: Act, s: str}) -> int:
  var k = 0
  for i in 0 ..< 3:
    let p = a.go {t: s + "x", k: i, u: ["ab" + s]}
    k += p.len
    let q = a.go {t: s, k: i, u: [s, s]}
    k += q.len
    if i > 0 and (a.go {t: s + "zz", k: k, u: ["z" + s]}) == "goodzz": k += 100
    let z = a.go {t: a.go {t: s + "x", k: 1, u: [s + "1"]}, k: 2, u: ["w" + "w"]}
    k += z.len
  return k

fn main() -> int:
  let w: Wipe = {n: 1}
  let e: Keep = {n: 1}
  let x = {a: w, s: "go" + "od"} run
  let y = {a: e, s: "go" + "od"} run
  return x % 100 + y
"""
  t.quietly: t.odinTracked "A314: an interface call's arguments are freed", 87
  t.bugFixed "A314: an interface call's arguments are freed"
  t.quietly: t.hostRuns "A314: an interface call's arguments are freed, on every backend", 87
  t.bugFixed "A314: an interface call's arguments are freed, on every backend"

  # A315 (#285): `n += f()` stored into a temporary when `f` changes `n`: the
  # target and the operand were one node.
  t.src """
type Node:
  n: int

slab Nodes = Node

fn bump({r: NodesRef}) -> int:
  r.n = 100
  return 5

object Acc:
  n: int
  fn more({k: int}) -> int:
    self.n = 50
    return k
  fn twice({k: int}) -> int:
    self.n += self.more {k: k}
    return self.n

fn main() -> int:
  let r = Nodes.new {n: 1}
  r.n += {r: r} bump
  var a: Acc = {n: 1}
  let x = a.twice {k: 3}
  let v = r.n * 10 + x
  Nodes.reset
  return v
"""
  t.quietly: t.hostRuns "A315: `n += f()` is stored when `f` changes `n`", 64
  t.bugFixed "A315: `n += f()` is stored when `f` changes `n`"

  # A316 (#286): a value that moves the cell it is stored in is computed before
  # the cell is found.
  t.src """
type Node:
  name: str
  n: int
  xs: Seq[str]
  pos: Array[3, int]

slab Nodes = Node [storage: contiguous]

fn grow({k: int}) -> int:
  for i in 0 ..< 2000:
    let r = Nodes.new {name: "f" + "f", n: i, xs: [], pos: [1, 2, 3]}
  return k

fn named({k: int}) -> str:
  let g = {k: k} grow
  return "good" + "!"

fn main() -> int:
  var r = Nodes.new {name: "a" + "b", n: 1, xs: ["q" + "q"], pos: [1, 2, 3]}
  r.n = {k: 40} grow
  r.n += {k: 2} grow
  r.pos[1] = {k: 7} grow
  r.xs[0] = {k: 1} named
  r.name += {k: 1} named
  let v = r.n * 2 + r.name.len + r.pos[1] + r.xs[0].len
  Nodes.reset
  return v
"""
  t.quietly: t.odinTracked "A316: a store whose value moves the cell", 103
  t.bugFixed "A316: a store whose value moves the cell"
  t.quietly: t.hostRuns "A316: a store whose value moves the cell, on every backend", 103
  t.bugFixed "A316: a store whose value moves the cell, on every backend"

  # A317 (#288): a raise runs its handlers there and then, so an actor that
  # raises reaches what they reach.
  t.src """
registry Ev:
  | Gone({k: int})

type Node:
  name: str

slab Nodes = Node

on Ev.Gone({k: int}):
  Nodes.reset

actor A [queue: 4]:
  n: int = 0
  on go({k: int}):
    Ev.raise Gone {k: k}

fn main() -> int:
  let r = Nodes.new {name: "go" + "od"}
  A send go {k: 1}
  return 0
"""
  t.quietly: t.badCheck "A317: a slab reached through a raised event", "TK-AC08.*on Ev.Gone"
  t.bugFixed "A317: a slab reached through a raised event"

  # ...and so does an event with a delivery kind: only a board queues it.
  t.src """
registry Ev:
  | Gone({k: int}) [latest]

type Node:
  name: str

slab Nodes = Node

on Ev.Gone({k: int}):
  Nodes.reset

actor A [queue: 4]:
  n: int = 0
  on go({k: int}):
    Ev.raise Gone {k: k}
    n = k

fn main() -> int:
  let r = Nodes.new {name: "go" + "od"}
  A send go {k: 1}
  return r.name.len
"""
  t.quietly: t.badCheck "A317: a slab reached through a `[latest]` event", "TK-AC08.*on Ev.Gone"
  t.bugFixed "A317: a slab reached through a `[latest]` event"

  # A318 (#292): the check of the final-use marks took `r.p` in `{p: r.p, r: r}`
  # for a final read when `r` was read again later, and stopped the compiler.
  t.src """
type P:
  a: int
  b: int

type Node:
  name: str
  p: P

fn first({p: P, r: Node}) -> int:
  return p.a

fn sized({t: str}) -> int:
  return t.len

fn main() -> int:
  let p = {a: 1, b: 2} P
  let r = {name: "go" + "od", p: p} Node
  let e = {p: r.p, r: r} first
  let f = {t: r.name} sized
  return e * 10 + f
"""
  t.quietly: t.hostRuns "A318: a field and its record in one call, read again later", 14
  t.bugFixed "A318: a field and its record in one call, read again later"

  # A319 (#289): `xs[c.next] += 5` ran its index twice, for the read and the store.
  t.src """
object Cur:
  i: int
  fn next() -> int:
    self.i = self.i + 1
    return self.i

type P = {n: int, ys: Array[3, int]}

fn main() -> int:
  var xs = [10, 20, 30, 40, 50]
  var ps = [{n: 1, ys: [1, 2, 3]} P, {n: 2, ys: [4, 5, 6]} P, {n: 3, ys: [7, 8, 9]} P]
  var c: Cur = {i: 0}
  xs[c.next] += 5
  if c.i == 1: xs[c.next] *= 2
  c.i = 0
  ps[c.next].n += 10
  c.i = 2
  xs[c.next - 1] -= xs[0]
  return xs[1] + xs[2] + ps[1].n + c.i
"""
  t.quietly: t.odinTracked "A319: an index with a call in a compound assignment runs once", 90
  t.bugFixed "A319: an index with a call in a compound assignment runs once"
  t.quietly: t.hostRuns "A319: an index with a call in a compound assignment runs once, on every backend", 90
  t.bugFixed "A319: an index with a call in a compound assignment runs once, on every backend"

  # A320 (#291): a member that changes an object in a contiguous slab's cell wrote
  # into the old cell once the slab had grown under it.
  t.src """
object Box:
  n: int
  s: str
  fn fill() -> void:
    for i in 0 ..< 3000:
      let b: Box = {n: i, s: "x"}
      let q = Nodes.new {box: b, k: i}
  fn grow({k: int}) -> int:
    self.fill
    self.n = k
    self.s = "go" + "od"
    return k
  fn quiet() -> void:
    self.fill
    self.n = self.n + 1
  fn upTo({k: int}) -> bool:
    self.fill
    self.n = self.n + 1
    return self.n < k

type Node:
  box: Box
  k: int

slab Nodes = Node [storage: contiguous]

fn main() -> int:
  let b: Box = {n: 1, s: "a" + "b"}
  var r = Nodes.new {box: b, k: 1}
  let a = r.box.grow {k: 7}
  var t = r.box.n + r.box.s.len
  r.box.quiet
  t = t + r.box.n
  if t > 0: r.box.quiet
  t = t + r.box.n
  for r.box.upTo {k: 12}:
    t = t + 1
  if t > 900: t = 0
  elif r.box.upTo {k: 99}: t = t + r.box.n
  Nodes.reset
  return t
"""
  t.quietly: t.odinTracked "A320: a member grows the slab its object lies in", 43
  t.bugFixed "A320: a member grows the slab its object lies in"
  t.quietly: t.hostRuns "A320: a member grows the slab its object lies in, on every backend", 43
  t.bugFixed "A320: a member grows the slab its object lies in, on every backend"

  # A321 (#283): code outside an actor wrote its fields, racing with its thread.
  for (how, stmt) in [("an assignment", "Log.name = \"zz\""),
                      ("a compound one", "Log.n += 1"),
                      ("an element", "Log.xs[0] = 1"),
                      ("a part of a record", "Log.b.n = 1"),
                      ("a member that writes its object", "{self: Log.b} up")]:
    t.src """
object Box:
  n: int
  fn up() -> void:
    self.n = self.n + 1

actor Log [queue: 8]:
  name: str = "a"
  n: int = 0
  xs: Array[2, int] = [1, 2]
  b: Box = {n: 0}
  on add({v: int}):
    b.up
    Log.n = v

fn main() -> int [io]:
  """ & stmt & """

  return Log.n
"""
    t.quietly: t.badCheck "A321: " & how & " from outside an actor", "TK-AC14"
    t.bugFixed "A321: " & how & " from outside an actor"

  # A322 (#282, audit C2): a read of another actor's text, list or record went to
  # the actor's memory from the reader's thread, while a handler replaced it: 1700
  # wrong reads in a run on Odin. The actor makes the copy, between two messages.
  t.src """
import str

type P = {a: int, b: int, c: int, d: int}

actor Log [queue: 64]:
  name: str = "aaaa-aaaa"
  p: P = {a: 0, b: 0, c: 0, d: 0} P
  n: int = 0
  on add({v: int}):
    let k = (v % 9).toStr
    name = k + k + k + k + "-" + k + k + k + k
    p = {a: v, b: v, c: v, d: v} P
    n = n + 1

fn good({s: str}) -> bool:
  let c = {s: s, index: 0} charAt
  return s == c + c + c + c + "-" + c + c + c + c

fn done() -> bool:
  return Log.n == 100000

task feed({n: int}) -> int:
  for i in 1 .. n: Log send add {v: i}
  return n

fn main() -> int [io]:
  var bad = 0
  for i in 1 .. 100000:
    Log send add {v: i}
    if i % 10 == 0:
      let s = Log.name
      if not ({s} good): bad = bad + 1
      let p = Log.p
      if p.a != p.b or p.b != p.c or p.c != p.d: bad = bad + 1
  Log.waitUntil {pred: :done}
  bad echo
  if Log.p.a == 100000 and Log.name.len == 9 and bad == 0: return 7
  return 1
"""
  t.quietly: t.hostRuns "A322: a read never sees a value being replaced, on every backend", 7
  t.bugFixed "A322: a read never sees a value being replaced, on every backend"
  t.src """
import str
import seq
type Bk = {bids: Seq[int], n: int, tag: str}
type Kd = {A, B}
type Sh:
  | Circle({r: int, nm: str})
  | Dot

actor Log [queue: 8]:
  name: str = "a"
  names: Seq[str] = []
  n: int = 0
  k: Kd = Kd.A
  arr: Array[3, int] = [1, 2, 3]
  st: Bk = {bids: [], n: 0, tag: ""} Bk
  all: Seq[Bk] = []
  last: str?
  sh: Sh = Sh.Dot
  on add({v: int}):
    name = "n" + v.toStr
    names = ["x" + v.toStr, "yy"]
    n = v
    k = Kd.B
    arr[1] = v
    st = {bids: [v, v], n: v, tag: "t" + v.toStr} Bk
    all = all.push {item: st}
    sh = Sh.Circle {r: v, nm: "c" + v.toStr}

fn isDone() -> bool:
  return Log.n == 3 and Log.name == "n3"

fn idx() -> int [io]:
  "idx" echo
  return 1

fn area({s: Sh}) -> int:
  match s:
    Circle: return s.r + s.nm.len
    Dot: return 100

task look({k: int}) -> int:
  let t = Log.st
  return t.n + k

fn main() -> int [io]:
  for i in 1 .. 3: Log send add {v: i}
  Log.waitUntil {pred: :isDone}
  let i = 1
  var t = 0
  t = t + Log.names[i].len + Log.names[{} idx].len + Log.names[0].len
  t = t + Log.all[i].n + Log.all[2].bids[i] + Log.arr[i] + Log.names.len + Log.all.len
  if Log.k == Kd.B: t = t + 1
  t = t + ({s: Log.sh} area)
  let sh = Log.sh
  match sh:
    Circle: t = t + sh.r + sh.nm.len
    Dot: t = 0
  for b in Log.all: t = t + b.tag.len
  let j = Log.name + Log.st.tag
  j echo
  if Log.name == "n3" and Log.st.tag != "t2": t = t + 1
  let c = Log.st
  t = t + c.bids.len + (Log.all[0].tag + "z").len
  t echo
  return t
"""
  t.quietly: t.hostRuns "A322: every kind of place read from outside, on every backend", 42
  t.bugFixed "A322: every kind of place read from outside, on every backend"
  t.quietly: t.odinTracked "A322: ...and each copy is freed", 42
  t.bugFixed "A322: ...and each copy is freed"
  t.src """
import str

actor Bb [queue: 4]:
  txt: str = "b"
  seen: int = 0
  on go({n: int}):
    for i in 1 .. n:
      txt = "b" + i.toStr
      let o = Aa.txt
      seen = seen + (if o.len > 0: 1 else: 0)

actor Aa [queue: 4]:
  txt: str = "a"
  seen: int = 0
  on go({n: int}):
    for i in 1 .. n:
      txt = "a" + i.toStr
      let o = Bb.txt
      seen = seen + (if o.len > 0: 1 else: 0)

fn both() -> bool:
  return Aa.seen == 2000 and Bb.seen == 2000 and Bb.txt == "b2000" and Aa.txt == "a2000"

fn main() -> int [io]:
  Aa send go {n: 2000}
  Bb send go {n: 2000}
  Aa.waitUntil {pred: :both}
  return Aa.txt.len + Bb.txt.len
"""
  t.quietly: t.hostRuns "A322: two actors reading each other finish, on every backend", 10
  t.bugFixed "A322: two actors reading each other finish, on every backend"
  t.src """
import str
import seq
import time

actor Log [queue: 8]:
  name: str = "a"
  n: int = 0
  on add({v: int}):
    name = "n" + v.toStr
    n = v

actor Mid [queue: 8]:
  got: str = ""
  on take({v: int}):
    got = Log.name + ":" + v.toStr

fn sees() -> bool:
  return Mid.got == "n5:1" and Log.name == "n5"

fn five() -> bool:
  return Log.n == 5

task look({k: int}) -> int [io]:
  {ms: 1} sleepMs
  let t = Log.name
  return t.len + k

task spin({k: int}) -> int [io]:
  var s = 0
  for i in 1 .. 50:
    s = s + Log.name.len + (Log.name + Mid.got).len * 0
  return s + k

fn main() -> int [io]:
  Log send add {v: 5}
  Log.waitUntil {pred: :five}
  Mid send take {v: 1}
  Mid.waitUntil {pred: :sees}
  let a = {k: 1} look
  let b = {k: 2} spin
  let x = a
  let y = b
  return x + y - 100
"""
  t.quietly: t.hostRuns "A322: a task, a handler and a predicate read another actor, on every backend", 5
  t.bugFixed "A322: a task, a handler and a predicate read another actor, on every backend"
  t.src """
import str
device Work:

device Boss:
  serves reboot

device Board:

system S:
  work: Work
  boss: Boss
    owns: work
  board: Board
    phase: boot

  board -> boss: reboot

actor Worker [queue: 64, fulfils: work]:
  n: int = 3
  nm: str = "start"
  on bump({k: int}):
    nm = "bumped" + k.toStr
    n = n + 10

fn reboot() [fulfils: boss]:
  restart work

fn main() -> int [fulfils: board]:
  var bad = 0
  for i in 1 .. 2000:
    Worker send bump {k: i}
    if i % 10 == 0: reboot
    let s = Worker.nm
    if s != "start" and s.len < 7: bad = bad + 1
  Worker.waitUntil {pred: :any}
  reboot
  return bad + Worker.nm.len

fn any() -> bool:
  return true
"""
  t.quietly: t.hostRuns "A322: `restart` resets a text on the part's own thread, on every backend", 5
  t.bugFixed "A322: `restart` resets a text on the part's own thread, on every backend"

  # A323 (#277, audit C1): an actor's field kept every value it ever held.
  t.src """
import str
import seq
type St = {tag: str, xs: Seq[int], n: int}

fn grow({b: St, v: int}) -> St [consumes: b]:
  var r = b
  r.xs = r.xs.push {value: v}
  r.n = r.n + 1
  return r

fn both({a: str, b: int}) -> int:
  return a.len * 10 + b

fn same({a: str, b: str}) -> int:
  return a.len * 10 + b.len

actor Log [queue: 8]:
  name: str = "start"
  items: Seq[str] = ["one", "two", "three"]
  st: St = {tag: "t", xs: [], n: 0} St
  got: Seq[int] = []
  err: str = ""
  n: int = 0
  fn wipe() -> int:
    name = "a longer name than before"
    items = ["z"]
    st.tag = "changed"
    return 1
  fn show({s: str}) -> int:
    let k = {} wipe
    return s.len + k
  on go({v: int}):
    name = "ab" + v.toStr
    let q1 = {s: name} show
    got = got.push {value: q1}
    name = "ab" + v.toStr
    let w = {} wipe
    let q2 = {a: name, b: w} both
    got = got.push {value: q2}
    items = ["one", "two", "three"]
    var t = 0
    for x in items:
      let k2 = {} wipe
      t = t + x.len + k2
    got = got.push {value: t}
    st = {b: st, v: v} grow
    st = {b: st, v: v} grow
    st = if v > 2: ({b: st, v: v} grow) else: st
    name += "!"
    name += name
    name = name
    err = if v > 1: name else: err
    items[0] = "q" + v.toStr
    let old = name
    name = "x"
    let q3 = {a: old, b: name} same
    got = got.push {value: q3}
    n = n + 1

fn done() -> bool:
  return Log.n == 3

fn main() -> int [io]:
  for i in 1 .. 3: Log send go {v: i}
  Log.waitUntil {pred: :done}
  let g = Log.got
  for x in g: x echo
  Log.st.tag echo
  Log.st.xs.len echo
  Log.items[0] echo
  Log.err.len echo
  return Log.st.n
"""
  t.quietly: t.hostRuns "A323: a value lent from an actor's field outlives its replacement, on every backend", 7
  t.bugFixed "A323: a value lent from an actor's field outlives its replacement, on every backend"
  t.quietly: t.odinTracked "A323: a replaced actor field is freed", 7
  t.bugFixed "A323: a replaced actor field is freed"

  # A324 (#284): an arm outside the actor read its variant's field from the
  # actor again, which may have another variant by then.
  const Shared = """
import str

type Sh:
  | Circle({r: int, nm: str})
  | Dot

actor Log [queue: 8]:
  sh: Sh = Sh.Dot
  got: int = 0
  on add({v: int}):
    sh = Sh.Circle {r: v, nm: "c" + v.toStr}
    match sh:
      Circle: got = sh.r + sh.nm.len
      Dot: got = 0

fn done() -> bool:
  return Log.got > 0

fn main() -> int [io]:
  Log send add {v: 3}
  Log.waitUntil {pred: :done}
  let it = Log.sh
  match it:
    Circle: return it.r + it.nm.len + Log.got
    Dot: return 0
"""
  t.src Shared
  t.quietly: t.hostRuns "A324: a match on a copy of an actor's variant, on every backend", 10
  t.bugFixed "A324: a match on a copy of an actor's variant, on every backend"
  t.src Shared.replace("  let it = Log.sh\n", "").replace("match it", "match Log.sh").replace("it.r + it.nm", "Log.sh.r + Log.sh.nm")
  t.quietly: t.badCheck "A324: an arm reads the variant from the actor again", "TK-SC05"
  t.bugFixed "A324: an arm reads the variant from the actor again"

  # A325 (#295): a store into a list or array inside an element of another one
  # was given a copy of the inner one, which no backend but D let it change.
  t.src """
import str
type Q = {zs: Seq[str], aa: Array[2, Array[2, int]], k: int}
type P = {ys: Array[3, str], qs: Seq[Q], n: int}
object Ob:
  ps: Seq[P]
  fn put({i: int}) -> void:
    self.ps[i].ys[1] = "o" + i.toStr
    self.ps[i].qs[0].zs[1] = "z" + i.toStr
    self.ps[i].qs[0].k = 4
    self.ps[i].qs[0].aa[1][0] = 9

fn main() -> int:
  let p = {ys: ["a", "b" + "c", "d"], qs: [{zs: ["x", "y" + "y"], aa: [[1, 2], [3, 4]], k: 1} Q], n: 0} P
  var o = {ps: [p, p]} Ob
  o.put {i: 1}
  var ps = o.ps
  for i in 0 ..< 2:
    ps[i].ys[2] = ps[i].ys[1] + "!"
    ps[i].qs[0].aa[0][1] += 5
  let q = ps[1].qs[0]
  ps[1].ys[2] echo
  return ps[1].ys[2].len * 100 + ps[0].ys[1].len * 10 + q.zs[1].len + q.k + q.aa[1][0] + q.aa[0][1] + p.qs[0].aa[1][0]
"""
  t.quietly: t.hostRuns "A325: `ps[i].ys[j] = v` stores in place, on every backend", 89
  t.bugFixed "A325: `ps[i].ys[j] = v` stores in place, on every backend"
  t.quietly: t.odinTracked "A325: ...and leaks nothing", 89
  t.bugFixed "A325: ...and leaks nothing"

  # A326 (#299): `xs[c.next] = c.n * 2 + c.next` read `c.n` before the index ran, and a
  # text built for the value was not freed when the index made a call.
  t.src """
import str
object C:
  n: int
  fn next() -> int:
    self.n = self.n + 1
    return self.n
type P = {ys: Seq[int], nm: str, k: int}

fn say({k: int}) -> int [io]:
  k echo
  return k

fn main() -> int [io]:
  var c = {n: 0} C
  let p = {ys: [0, 0, 0], nm: "x", k: 0} P
  var ps = [p, p, p, p]
  ps[c.next].k = c.n * 10
  ps[c.next].nm = "v" + c.n.toStr
  ps[c.n].k = c.next
  var g = [[0, 0, 0], [0, 0, 0]]
  g[{k: 1} say][{k: 2} say] = {k: 7} say
  ps[{k: 1} say].nm = "w" + ({k: 8} say).toStr
  ps[2].nm echo
  ps[1].nm echo
  let m = [1, 2, 3, 4]
  var o = [0, 0, 0, 0]
  o[c.n] = c.next + c.n
  return ps[1].k * 10 + ps[2].k + g[1][2] + o[3] + m[0]
"""
  t.quietly: t.hostRuns "A326: a store's indices run before its value, on every backend", 119,
    "1\\n2\\n7\\n1\\n8\\nv2\\nw8"
  t.bugFixed "A326: a store's indices run before its value, on every backend"
  t.quietly: t.odinTracked "A326: ...and what the value needs is freed", 119
  t.bugFixed "A326: ...and what the value needs is freed"

  # A327: a `T?`, `T!` or `T?!` is one sum, `ok | none | err`, and a match on
  # one names its cases (ruled 2026-12-24). It was refused, and `none` had no
  # place in a `T?!`.
  t.src """
import console
type E:
  | Bad
  | Worse

fn find({n: int}) -> int?:
  if n < 0:
    return none
  return n

fn risky({n: int}) -> int! [io, error: E]:
  if n < 0:
    return err E.Bad
  return n

fn both({n: int}) -> int?! [io, error: E]:
  if n < 0:
    return err E.Worse
  if n == 0:
    return none
  return n

fn viaOpt({n: int}) -> int:
  let r = {n: n} find
  match r:
    ok: r.value
    none: 100

fn viaErr({n: int}) -> int [io]:
  let r = {n: n} risky
  match r:
    err:
      match r.err:
        Bad: return 200
        Worse: return 201
    | ok -> return r.value

fn viaBoth({n: int}) -> int [io]:
  let r = {n: n} both
  let k = match r:
    none: 1000
    ok: r.value
    err: 2000
  return k

fn errOnly({n: int}) -> int [io]:
  let r = {n: n} both
  match r:
    err: return 7
    [ok, none]: return 8

fn noneOnly({n: int}) -> int [io]:
  let r = {n: n} both
  match r:
    none: return 7
    [ok, err]: return 8

type Box = {o: str?, k: int}

fn main() -> int [io]:
  if ({n: 5} viaOpt) != 5:
    return 1
  if ({n: -5} viaOpt) != 100:
    return 2
  if ({n: 5} viaErr) != 5:
    return 3
  if ({n: -5} viaErr) != 200:
    return 4
  if ({n: 5} viaBoth) != 5:
    return 5
  if ({n: 0} viaBoth) != 1000:
    return 6
  if ({n: -5} viaBoth) != 2000:
    return 7
  if ({n: -5} errOnly) != 7:
    return 8
  if ({n: 0} errOnly) != 8:
    return 9
  if ({n: 1} errOnly) != 8:
    return 10
  if ({n: -5} noneOnly) != 8:
    return 11
  if ({n: 0} noneOnly) != 7:
    return 12
  let b = {o: "abc", k: 1} Box
  match b.o:
    ok:
      {text: b.o.value} console::printLine
    _:
      {text: "nothing"} console::printLine
  return 0
"""
  t.quietly: t.hostRuns "A327: a match on `T?`, `T!` and `T?!`, on every backend", 0, "abc"
  t.bugFixed "A327: a match on `T?`, `T!` and `T?!`, on every backend"
  t.quietly: t.odinTracked "A327: ...and what it reads is freed", 0
  t.bugFixed "A327: ...and what it reads is freed"
  t.src """
fn find({n: int}) -> int?:
  if n < 0:
    return none
  return n

fn main() -> int:
  let r = {n: 3} find
  match r:
    ok: return 1
"""
  t.quietly: t.badCheck "A327: a match on a `T?` covers `none`", "missing `none`"
  t.bugFixed "A327: a match on a `T?` covers `none`"
  t.src """
fn find({n: int}) -> int?:
  if n < 0:
    return none
  return n

fn main() -> int:
  let r = {n: 3} find
  match r:
    ok: return 1
    err: return 2
"""
  t.quietly: t.badCheck "A327: a `T?` has no `err`", "TK-TY53"
  t.bugFixed "A327: a `T?` has no `err`"
  t.src """
fn find({n: int}) -> int?:
  if n < 0:
    return none
  return n

fn main() -> int:
  let r = {n: 3} find
  match {n: 3} find:
    ok: return 1
    none: return 1
"""
  t.quietly: t.badCheck "A327: a match on an optional reads a name", "TK-TY53"
  t.bugFixed "A327: a match on an optional reads a name"
  t.src """
fn find({n: int}) -> int?:
  if n < 0:
    return none
  return n

fn main() -> int:
  let r = {n: 3} find
  match r:
    ok: return r.value
    none: return r.value
"""
  t.quietly: t.badCheck "A327: `.value` is not there in `none:`", "unhandled"
  t.bugFixed "A327: `.value` is not there in `none:`"
  t.src """
fn find({n: int}) -> int?:
  if n < 0:
    return none
  return n

fn main() -> int:
  let r = {n: 3} find
  let k = 3
  match k:
    none: return 1
    _: return 2
"""
  t.quietly: t.badCheck "A327: `none` is no case of an int", "TK-TY53"
  t.bugFixed "A327: `none` is no case of an int"
  t.src """
type Fault:
  | Bad

fn both({n: int}) -> int?! [io, error: Fault]:
  if n < 0:
    return err Fault.Bad
  if n == 0:
    return none
  return n

fn main() -> int [io]:
  let r = {n: 1} both
  match r:
    ok: return r.value
    _: return 2
"""
  t.quietly: t.badCheck "A327: `_` does not answer the error of a `T?!`", "answered absence, not the error"
  t.bugFixed "A327: `_` does not answer the error of a `T?!`"
  t.src """
actor Log [queue: 4]:
  last: int? = none
  on add({k: int}):
    last = k

fn main() -> int:
  Log send add {k: 5}
  match Log.last:
    ok: return Log.last.value
    none: return 9
"""
  t.quietly: t.badCheck "A327: another actor's field is copied before a match", "TK-TY53"
  t.bugFixed "A327: another actor's field is copied before a match"
  t.src """
actor Log [queue: 4]:
  last: int? = none
  on add({k: int}):
    last = k

fn added() -> bool:
  return Log.last.ok

fn main() -> int:
  Log send add {k: 5}
  Log.waitUntil {pred: :added}
  let last = Log.last
  match last:
    ok: return last.value
    none: return 9
"""
  t.quietly: t.hostRuns "A327: ...and the copy is matched on", 5
  t.bugFixed "A327: ...and the copy is matched on"

  # A328 (#290): `if r.o.ok:` is the `ok` arm of a match on `r.o`, so what may
  # replace `r.o` ends what it proved. A call that emptied the field left
  # `.value` reading an absent text as an empty one.
  t.src """
type Node:
  o: str?

slab Nodes = Node

fn wipe({r: NodesRef}) -> int:
  r.o = none
  return 1

fn main() -> int:
  let r = Nodes.new {o: "a" + "b"}
  if r.o.ok:
    let k = {r: r} wipe
    return r.o.value.len
  return 9
"""
  t.quietly: t.badCheck "A328: a call that may replace the field ends an `.ok` test", "TK-SC05"
  t.bugFixed "A328: a call that may replace the field ends an `.ok` test"
  t.src """
type Node:
  o: str?

slab Nodes = Node

fn wipe({r: NodesRef}) -> int:
  r.o = none
  return 1

fn main() -> int:
  let r = Nodes.new {o: "a" + "b"}
  if not r.o.ok:
    return 1
  if true:
    let k = {r: r} wipe
    return r.o.value.len
  return 9
"""
  t.quietly: t.badCheck "A328: ...after an early return too", "TK-SC05"
  t.bugFixed "A328: ...after an early return too"
  t.src """
type Node:
  o: str?

slab Nodes = Node

fn wipe({r: NodesRef}) -> int:
  r.o = none
  return 1

fn main() -> int:
  let r = Nodes.new {o: "a" + "b"}
  match r.o:
    ok:
      let k = {r: r} wipe
      return r.o.value.len
    none:
      return 9
"""
  t.quietly: t.badCheck "A328: ...and in a match's `ok:`", "TK-SC05"
  t.bugFixed "A328: ...and in a match's `ok:`"
  t.src """
object Box:
  o: str?
  k: int
  fn wipe():
    self.o = none
  fn bump():
    self.k = self.k + 1
  fn fine() -> int:
    if self.o.ok:
      self.wipe
      return self.o.value.len
    return 0
  fn len() -> int:
    match self.o:
      ok: return self.o.value.len + 10
      none: return 50

fn main() -> int:
  var b = {o: "a" + "bc", k: 1} Box
  let x = b.fine
  let y = b.len
  b.wipe
  let z = b.len
  return x + y + z
"""
  t.quietly: t.badCheck "A328: ...and a member that stores into it", "TK-SC05"
  t.bugFixed "A328: ...and a member that stores into it"
  t.src """
object Box:
  o: str?
  k: int
  fn wipe():
    self.o = none
  fn bump():
    self.k = self.k + 1
  fn fine() -> int:
    if self.o.ok:
      self.bump
      return self.o.value.len
    return 0
  fn len() -> int:
    match self.o:
      ok: return self.o.value.len + 10
      none: return 50

fn main() -> int:
  var b = {o: "a" + "bc", k: 1} Box
  if b.o.ok:
    b.bump
    let n = b.o.value.len
    b.wipe
    return n + b.o.value.len
  return 1
"""
  t.quietly: t.badCheck "A328: ...on an object a name holds", "TK-SC05"
  t.bugFixed "A328: ...on an object a name holds"
  t.src """
actor Log [queue: 4]:
  last: int? = none
  on add({k: int}):
    last = k

fn main() -> int:
  Log send add {k: 5}
  if Log.last.ok:
    return Log.last.value
  return 9
"""
  t.quietly: t.badCheck "A328: another actor's field is copied before a test", "let r = "
  t.bugFixed "A328: another actor's field is copied before a test"
  t.src """
type Node:
  o: str?

slab Nodes = Node

fn wipe({r: NodesRef}) -> int:
  r.o = none
  return 1

fn main() -> int:
  let r = Nodes.new {o: "a" + "b"}
  let it = r.o
  if it.ok:
    let k = {r: r} wipe
    let n = it.value.len
    Nodes.free {r: r}
    return n
  return 9
"""
  t.quietly: t.hostRuns "A328: a copy taken before the test keeps its value", 2
  t.bugFixed "A328: a copy taken before the test keeps its value"
  t.src """
type Node:
  o: str?

slab Nodes = Node

fn wipe({r: NodesRef}) -> int:
  r.o = none
  return 1

fn main() -> int:
  let r = Nodes.new {o: "a" + "b"}
  if r.o.ok:
    let k = {r: r} wipe
    if r.o.ok:
      let n = r.o.value.len
      Nodes.free {r: r}
      return n
    let n = 4
    Nodes.free {r: r}
    return n
  return 9
"""
  t.quietly: t.hostRuns "A328: a second test proves it again", 4
  t.bugFixed "A328: a second test proves it again"
  t.src """
type Node:
  o: str?

slab Nodes = Node

fn wipe({r: NodesRef}) -> int:
  r.o = none
  return 1

fn main() -> int:
  let r = Nodes.new {o: "a" + "b"}
  var n = 0
  for r.o.ok:
    n = n + r.o.value.len
    let k = {r: r} wipe
  Nodes.free {r: r}
  return n
"""
  t.quietly: t.hostRuns "A328: a loop tests it each time round", 2
  t.bugFixed "A328: a loop tests it each time round"
  t.src """
object Box:
  o: str?
  k: int
  fn wipe():
    self.o = none
  fn bump():
    self.k = self.k + 1
  fn fine() -> int:
    if self.o.ok:
      self.bump
      return self.o.value.len
    return 0
  fn len() -> int:
    match self.o:
      ok: return self.o.value.len + 10
      none: return 50

fn main() -> int:
  var b = {o: "a" + "bc", k: 1} Box
  let x = b.fine
  let y = b.len
  b.wipe
  let z = b.len
  return x + y + z
"""
  t.quietly: t.hostRuns "A328: a member that leaves the field alone does not end it", 66
  t.bugFixed "A328: a member that leaves the field alone does not end it"
  t.src """
import scheduler

actor Log [queue: 4]:
  last: str? = none
  n: int = 0
  fn clear():
    last = none
  fn count():
    n = n + 1
  on add({k: str}):
    last = k
    if last.ok:
      count
      n = n + last.value.len
  on bad({k: str}):
    match last:
      ok: n = n + last.value.len
      none: n = 100

fn done() -> bool:
  return Log.n == 10

fn main() -> int [io]:
  Log send add {k: "abc"}
  Log send bad {k: "abc"}
  Log send bad {k: "abc"}
  Log.waitUntil {pred: :done}
  return Log.n
"""
  t.quietly: t.hostRuns "A328: an actor's own field, tested in its handler", 10
  t.bugFixed "A328: an actor's own field, tested in its handler"
  t.src """
import scheduler

actor Log [queue: 4]:
  last: str? = none
  n: int = 0
  fn clear():
    last = none
  fn count():
    n = n + 1
  on add({k: str}):
    last = k
    if last.ok:
      clear
      n = n + last.value.len
  on bad({k: str}):
    match last:
      ok: n = n + last.value.len
      none: n = 100

fn done() -> bool:
  return Log.n > 5

fn main() -> int [io]:
  Log send add {k: "abc"}
  Log send bad {k: "abc"}
  Log send bad {k: "abc"}
  Log.waitUntil {pred: :done}
  return Log.n
"""
  t.quietly: t.badCheck "A328: ...and a member that empties it ends the test", "TK-SC05"
  t.bugFixed "A328: ...and a member that empties it ends the test"

  # An `if` as a fn's last line gives its value, as a `match` does. It was refused:
  # 'reaches its end without a value'. `err X` in such an arm checked under
  # `match` and built nowhere. Ruled 2026-12-24.
  t.src """
fn sign({n: int}) -> int:
  if n > 0: 1 elif n < 0: 0 - 1 else: 0

fn two({n: int}) -> int:
  let k = n * 2
  if k > 5: k else: {n: k} sign

fn name({n: int}) -> str:
  if n > 0: "pos" else: "non"

fn early({n: int}) -> int:
  if n > 9: return 9 else: return n

fn blocks({n: int}) -> int:
  if n > 9:
    return 9
  else:
    return n

fn main() -> int:
  var t = ({n: 5} sign) + ({n: 0 - 5} sign) * 2 + ({n: 0} sign)
  t = t + ({n: 4} two) + ({n: 1} two)
  if ({n: 1} name) == "pos": t = t + 10
  return t + ({n: 30} early) + ({n: 3} blocks)
"""
  t.quietly: t.hostRuns "A329: a tail `if` is the value of its fn", 30
  t.bugFixed "A329: a tail `if` is the value of its fn"
  t.src """
type Bad:
  | Neg
  | Big
fn f({n: int}) -> int! [io, error: Bad]:
  if n < 0: err Bad.Neg else: n

fn main() -> int [io]:
  let r = {n: 4} f
  match r:
    ok: r.value
    err: 1
"""
  t.quietly: t.hostRuns "A329: a tail `if` may give a value or an error", 4
  t.bugFixed "A329: a tail `if` may give a value or an error"
  t.src """
type Bad:
  | Neg
  | Big
fn f({n: int}) -> int! [io, error: Bad]:
  match n:
    0: err Bad.Neg
    _: n

fn main() -> int [io]:
  let r = {n: 4} f
  match r:
    ok: r.value
    err: 1
"""
  t.quietly: t.hostRuns "A329: a tail `match` may give a value or an error", 4
  t.bugFixed "A329: a tail `match` may give a value or an error"
  t.src """
fn f({n: int}) -> int:
  if n > 0:
    1
  else:
    2

fn main() -> int:
  return {n: 1} f
"""
  t.quietly: t.badCheck "A329: an `if` in blocks is still a statement", "TK-TY52.*an indented block has no value"
  t.bugFixed "A329: an `if` in blocks is still a statement"
  t.src """
import console
type Bad:
  | Neg
  | Big
fn f({n: int}) -> int! [io, error: Bad]:
  if n < 0:
    err Bad.Neg
  else:
    "x" console::printLine
  return n
fn main() -> int [io]:
  let r = {n: 4} f
  if r.ok: return r.value
  return 1
"""
  t.quietly: t.hostRuns "A329: `err` beside a branch that gives nothing", 4
  t.bugFixed "A329: `err` beside a branch that gives nothing"

  # `x is Name` asks any sum for its variant, and narrows as the match arm it is
  # (ruled 2026-12-24). It named only parts and a registry's latest event.
  t.src """
type Shape:
  | Circle {r: int}
  | Box {w: int, h: int}

type Door:
  | Open {user: int}
  | Closed
  transitions:
    Open -> Closed
    Closed -> Open

type Hold = {sh: Shape, latest: Shape}

fn area({s: Shape}) -> int:
  if s is Circle: s.r * 3 elif s is Box: s.w * s.h else: 0

fn blocks({s: Shape}) -> int:
  if s is Circle:
    return s.r
  elif not (s is Box):
    return 99
  return s.w

fn val({s: Shape}) -> int:
  let round = s is Shape.Circle
  if round and (s is Circle): 1 else: 0

fn field({k: Hold}) -> int:
  var n = 0
  if k.sh is Box:
    n = n + k.sh.w
  if k.latest is Circle:
    n = n + k.latest.r
  return n

fn userOf({d: Door}) -> int:
  if not (d is Open): return 0
  return d.user

fn loopy() -> int:
  var d = {user: 4} Door.Open
  var sum = 0
  for d is Open:
    sum = sum + d.user
    if sum > 10:
      break
    d = Door.Closed
  return sum

fn main() -> int:
  let c = {r: 2} Shape.Circle
  let b = {w: 3, h: 4} Shape.Box
  let k = {sh: b, latest: c} Hold
  let o = {user: 5} Door.Open
  var t = {s: c} area
  t = t + ({s: b} area)
  t = t + ({s: c} blocks) + ({s: b} blocks)
  t = t + ({s: c} val) + ({s: b} val)
  t = t + ({k: k} field)
  t = t + ({d: o} userOf)
  return t + loopy
"""
  t.quietly: t.hostRuns "A330: `is` on a sum, as an `if`, an `elif`, a loop and a bool", 38
  t.bugFixed "A330: `is` on a sum, as an `if`, an `elif`, a loop and a bool"
  t.src """
type Shape:
  | Circle {r: int}
  | Box {w: int, h: int}

type R = {a: int, b: int}

type Bad:
  | Neg
  | Big
type One:
  | Only {n: int}
fn chk({s: Shape}) -> int! [io, error: Bad]:
  if s is Box: err Bad.Neg
  return s.r
fn one({o: One}) -> int:
  if o is Only: o.n else: 0
fn opt({n: int}) -> int?:
  if n > 1: return n
  return none
fn drop({s: Shape}):
  if s is Circle:
    return
fn eq({s: Shape}) -> int:
  let both = s is Circle or s is Box
  if both: 1 else: 0
fn main() -> int [io]:
  let c = {r: 3} Shape.Circle
  let b = {w: 3, h: 4} Shape.Box
  let x = {s: c} chk
  let y = {s: b} chk
  let o = {n: 4} One.Only
  let q = {n: 5} opt
  let z = {n: 0} opt
  var t = {o: o} one
  if x is ok: t = t + x.value
  if y is err: t = t + 10
  if q.ok: t = t + q.value
  if z is none: t = t + 100
  {s: c} drop
  return t + ({s: b} eq)
"""
  t.quietly: t.hostRuns "A330: `is ok`, `is none` and `is err` on a `T?!`", 123
  t.bugFixed "A330: `is ok`, `is none` and `is err` on a `T?!`"
  t.src """
type Shape:
  | Circle {r: int}
  | Box {w: int, h: int}

type R = {a: int, b: int}

fn f({s: Shape}) -> int:
  if s is Cirle: 1 else: 2
"""
  t.quietly: t.badCheck "A330: a name that is no variant is refused", "TK-TY54.*no `Cirle`"
  t.bugFixed "A330: a name that is no variant is refused"
  t.src """
type Shape:
  | Circle {r: int}
  | Box {w: int, h: int}

type R = {a: int, b: int}

object K:
  sh: Shape
  fn turn():
    sh = {w: 1, h: 2} Shape.Box
  fn f() -> int:
    if sh is Circle:
      let n = 1
      self.turn
      return sh.r
    return 0
"""
  t.quietly: t.badCheck "A330: what it proved ends when a call replaces the field", "TK-SC05"
  t.bugFixed "A330: what it proved ends when a call replaces the field"

  # GitHub #301: `true:` and `false:` cover a bool; #302: a record pattern checked
  # and no backend built it.
  t.src """
fn f({b: bool}) -> int:
  match b:
    true: 1
    false: 2

fn g({b: bool}) -> int:
  match b:
    true: return 10
    false: return 20

fn main() -> int:
  return ({b: true} f) + ({b: false} f) + ({b: true} g) + ({b: false} g)
"""
  t.quietly: t.hostRuns "A331: a match on a bool that names both is complete", 33
  t.bugFixed "A331: a match on a bool that names both is complete"
  t.src """
type Shape:
  | Circle {r: int}
  | Box {w: int, h: int}

type R = {a: int, b: int}

fn f({r: R}) -> int:
  match r:
    {a: 1}: return 5
    _: return 7
"""
  t.quietly: t.badCheck "A331: a record pattern is refused", "TK-TY55"
  t.bugFixed "A331: a record pattern is refused"

  # A340 (#307): `--stdlib:DIR` over a folder that keeps its modules under `modules/`
  # read DIR itself, found the wrong `time` or none, and blamed the program.
  block:
    let i = t.needCmd(@["./tuck", "ch", "stdlib-project/modules/sys/time/clock.tuck",
                        "--stdlib:stdlib-project"])
    if t.phase != pCollect:
      let (rc, output) = t.resultOf(i)
      t.quietly:
        if rc == 0: t.ok "A340: --stdlib over a folder with modules/"
        else: t.no "A340: --stdlib over a folder with modules/", output
      t.bugFixed "A340: --stdlib over a folder with modules/"

  # A341 (#309): Odin and D print a match as a `switch`, and a bare `break` in an
  # arm left only that; the loop went on.
  t.src """
fn main() -> int:
  var turns = 0
  var i = 0
  for i < 10:
    i = i + 1
    match i:
      2: continue
      5: break
      _: turns = turns + 1
    turns = turns + 10
  for a in 0 ..< 4:
    for b in [1, 2, 3]:
      match b:
        2:
          if a == 1: break
          turns = turns + 1
        _: turns = turns + 100
    match a:
      2: break
      _: turns = turns + 1000
  loop:
    match i:
      9: break
      _: i = i + 1
  return (turns - 2500) + i
"""
  t.quietly: t.hostRuns "A341: a break in a match arm leaves the loop", 44
  t.bugFixed "A341: a break in a match arm leaves the loop"

  # A342 (#310): D reads a leading zero as octal, and no longer accepts one.
  t.src """
fn main() -> int:
  let a: u8 = 007
  return 010 + 00 + (a ^int)
"""
  t.quietly: t.hostRuns "A342: a number with a leading zero", 17
  t.bugFixed "A342: a number with a leading zero"

  # A343: an element read was taken for a call with an effect, so nothing after
  # it in the statement was given an owner: `xs[i] == root + "/"` never freed
  # the text. A call that changes what was read still runs after the read.
  t.src """
type Cell:
  s: str

slab Cells = Cell [leaks: ok]

fn bump({r: CellsRef}) -> str:
  r.s = r.s + "!"
  return r.s + "?"

fn indexed({root: str, want: Seq[str]}) -> int:
  for i in 0 .. want.len - 1:
    if want[i] == root + "/" + want[i]:
      return 50
  return 0

fn main() -> int:
  let r = Cells.new {s: "a"}
  let rs = [r, r]
  let u = rs[0].s + ({r: r} bump) + rs[1].s
  if u != "aa!?a!": return 9
  if rs[0].s == ({r: r} bump): return 8
  return ({root: "r", want: ["a", "b"]} indexed) + 3
"""
  t.quietly: t.odinTracked "A343: a text beside an element read is freed", 3
  t.bugFixed "A343: a text beside an element read is freed"
  t.quietly: t.hostRuns "A343: the read still comes before the call that changes it", 3
  t.bugFixed "A343: the read still comes before the call that changes it"

  # A344: a send hands its payload over (rule T), and no handler freed what it
  # was handed: every text and container sent leaked, on Odin and on C. A
  # message `on_full: drop` drops is freed by the send.
  t.src """
import str
import seq

type Item = {name: str, tags: Seq[str]}

actor Log [queue: 4]:
  lines: Seq[str] = []
  last: Item = {name: "none", tags: []}
  on add({text: str}):
    lines = {items: lines, value: text} push
  on item({it: Item}):
    last = it
  on halt({n: int}) [urgent]:
    let t = "halt " + n.toStr
    lines = {items: lines, value: t} push

actor Lossy [queue: 2, on_full: drop]:
  got: int = 0
  on take({text: str, xs: Seq[str]}):
    got = xs.len

fn done() -> bool:
  return Log.lines.len == 11 and Log.last.tags.len > 0

fn fill({n: int}) -> Seq[str]:
  var parts: Seq[str] = []
  for i in 0 ..< n:
    let t = "line " + i.toStr
    parts = {items: parts, value: t} push
    Log send add {text: t}
  return parts

fn main() -> int:
  let parts = {n: 10} fill
  Log send halt {n: 3}
  let made = {name: "xy", tags: parts} Item
  Log send item {it: made}
  for i in 0 ..< 20:
    let t = "t" + i.toStr
    Lossy send take {text: t, xs: parts}
  Log.waitUntil {pred: :done}
  return Log.last.tags.len + parts.len + Log.lines[10].len
"""
  t.quietly: t.odinTracked "A344: a message's payload is freed by its handler", 26
  t.bugFixed "A344: a message's payload is freed by its handler"
  t.quietly: t.hostRuns "A344: and what the handler kept is its own", 26
  t.bugFixed "A344: and what the handler kept is its own"

  # A345: a task nobody awaits returns to nobody, and on Odin its result was
  # never freed.
  t.src """
import str
import time

type R = {name: str, tags: Seq[str], n: int}

task lit({n: int}) -> str [io]:
  {ms: 1} time::sleepMs
  if n > 1: return "literal"
  return "built" + n.toStr

task rec({n: int}) -> R [io]:
  {ms: 1} time::sleepMs
  let tags = ["a", "b" + n.toStr]
  let r = {name: "r" + n.toStr, tags: tags, n: n} R
  return r

task opt({n: int}) -> ?str [io]:
  {ms: 1} time::sleepMs
  if n > 1: return none
  return "opt" + n.toStr

fn main() -> int [io]:
  {n: 1} lit
  {n: 2} lit
  {n: 1} rec
  let r = {n: 3} rec
  let o = {n: 1} opt
  let l = {n: 2} lit
  var k = r.tags.len + l.len
  if o.ok: k = k + o.value.len
  return k
"""
  t.quietly: t.odinTracked "A345: the result of a task nobody awaits is freed", 13
  t.bugFixed "A345: the result of a task nobody awaits is freed"
  t.src """
import time
import str

task word() -> str [io]:
  {ms: 1} time::sleepMs
  let n = 4
  return "word" + n.toStr

task num() -> int [io]:
  {ms: 1} time::sleepMs
  return 3

fn main() -> int [io]:
  {} word
  {} num
  let w = {} word
  return w.len
"""
  t.quietly: t.odinTracked "A345: nor of one that takes no arguments", 5
  t.bugFixed "A345: nor of one that takes no arguments"

  # A346: a loop that fills a Seq reserves its room once and pushes without
  # asking. Cut into stages, a task's loop lost the `reserve` and kept the
  # pushes: on D they wrote past the block.
  t.src """
import str
import time
import seq

task tick({n: int}) -> int [io]:
  var parts: Seq[str] = []
  for i in 0 ..< n:
    let t = "t" + i.toStr
    parts = {items: parts, value: t} push
    {ms: 1} time::sleepMs
  return parts.len

fn main() -> int [io]:
  for i in 0 ..< 8:
    {n: 30} tick
  let b = {n: 10} tick
  return b
"""
  t.quietly: t.hostRuns "A346: a task's loop that pushes and waits asks for room", 10
  t.bugFixed "A346: a task's loop that pushes and waits asks for room"

  # A347: C's own fns for an actor's mailbox were named as the actor's fns
  # are, so a `fn drain` or a `fn sendadd` beside `on add` was defined twice.
  t.src """
actor Tally:
  total: int = 0

  fn drain() -> int:
    return 5

  fn sendadd() -> int:
    return 1

  on add({n: int}):
    let d = {} drain
    let s = {} sendadd
    total = total + n + d + s

fn done() -> bool:
  return Tally.total > 0

fn main() -> int:
  Tally send add {n: 4}
  Tally.waitUntil {pred: :done}
  return Tally.total
"""
  t.quietly: t.hostRuns "A347: an actor's fn may be called `drain`", 10
  t.bugFixed "A347: an actor's fn may be called `drain`"

  # A352 (#317): a signal goes to any thread that does not block it, and ends
  # the process there. Only the thread that called `watchSignal` did: not an
  # actor's, started before it, nor the one that reads files for tasks.
  t.src """
import sys
import time

actor Idle [queue: 4]:
  n: int = 0

  on add({k: int}):
    n += k

fn main() -> int [io]:
  Idle send add {k: 1}
  {ms: 20} time::sleepMs
  {number: 15} sys::watchSignal
  let r = {line: "kill -TERM $PPID"} sys::runCommand
  let s = {timeoutMs: 1000} sys::nextSignal
  if not s.ok:
    return 2
  if s.value.number == 15:
    return 5
  return 1
"""
  t.quietly: t.hostRuns "A352: an awaited signal does not end a program with an actor", 5
  t.bugFixed "A352: an awaited signal does not end a program with an actor"
  t.src """
import sys
import fs
import time

task reads({n: int}) -> {v: int} [io]:
  let r = {path: "/etc/hostname"} fs::readFile
  if r.ok:
    return {v: 1}
  return {v: 0}

fn main() -> int [io]:
  let r = {n: 1} reads
  {number: 15} sys::watchSignal
  let c = {line: "kill -TERM $PPID"} sys::runCommand
  let s = {timeoutMs: 1000} sys::nextSignal
  if not s.ok:
    return 2
  return r.v + 4
"""
  t.quietly: t.hostRuns "A352: nor one whose task has read a file", 5
  t.bugFixed "A352: nor one whose task has read a file"

  # A353 (#315): the checker rewrote `A.alive {..}` as a call of `alive`, and a
  # fn of the program's by that name was then the one called.
  for name in ["alive", "pingUs", "waitUntil"]:
    t.src """
actor A:
  n: int = 0

  on add({k: int}):
    n += k

fn NAME({withinMs: int}) -> int:
  return withinMs + 1

fn some() -> bool:
  return A.n == 2

fn main() -> int [io]:
  A send add {k: 2}
  A.waitUntil {pred: :some}
  let p = A.pingUs {withinMs: 900}
  if not p.ok:
    return 1
  if not A.alive {withinMs: 900}:
    return 2
  return {withinMs: 4} NAME
""".replace("NAME", name)
    t.quietly: t.hostRuns "A353: a fn may be called `" & name & "` beside the actors' own", 5
    t.bugFixed "A353: a fn may be called `" & name & "` beside the actors' own"

  # A355 (#314): the pragma that names a statement's Tuck line is a block, and a
  # `defer` inside it ran at the end of that block: before the value's next use.
  t.src """
fn main() -> int [io]:
  defer:
    "last" echo
  let xs = [1, 2, 3]
  "first" echo
  return xs[1] + 3
"""
  let lined = t.needCmd(@["sh", "-c", "cd " & quoteShell(t.curDir) & " && " &
    quoteShell(absolutePath("./tuck")) & " b t.tuck --debug-lines -o:lined --root:" &
    quoteShell(t.root) & " > log 2>&1 && ./lined/t"], vBuild)
  if t.phase != pCollect:
    const name = "A355: a `defer` waits for its scope under --debug-lines"
    if t.skippedCmd(lined): t.skip name
    else:
      let (rc, text) = t.resultOf(lined)
      if rc == 5 and "first\nlast" in text: t.ok name
      else: t.no name, "exit " & $rc & ": " & text

  # A358 (#312): std/seq's `len` takes any `T`, so with the import a number or
  # a record had a length, and the target's compiler found out.
  for (what, call) in [("x.len", "x.len"), ("{items: x} len", "{items: x} len")]:
    for typ in ["int", "R", "str?"]:
      t.src "import seq\n\ntype R = {name: str, n: int}\n\nfn f({x: " & typ &
            "}) -> int:\n  return " & call & "\n"
      t.quietly: t.badCheck "A358: `" & what & "` of a " & typ & " is refused", "no field 'len' on type"
      t.bugFixed "A358: `" & what & "` of a " & typ & " is refused"
  t.src """
import seq

fn size[T]({x: T}) -> int:
  return x.len

fn main() -> int:
  let three: Array[3, int] = [1, 2, 3]
  let s = "ab"
  let xs = [1]
  return three.len + s.len * 10 + {items: xs} len * 100 - {x: s} size
"""
  t.quietly: t.okCheck "A358: a str, a list, an array and a `T` have one"
  t.bugFixed "A358: a str, a list, an array and a `T` have one"

  # A359 (#308): an argument copied for the call was reset for each list its
  # record holds, and each reset made another copy of it; the first was lost.
  t.src """
import seq


type Dsu:
  parent: Seq[int]
  rank: Seq[int]
  sets: int

type Found:
  d: Dsu
  root: int

fn dsu({n: int}) -> Dsu:
  var parent: Seq[int] = []
  var rank: Seq[int] = []
  for i in 0 .. n - 1:
    parent = {items: parent, value: i} push
    rank = {items: rank, value: 0} push
  return {parent: parent, rank: rank, sets: n} Dsu

fn find({d: Dsu, x: int}) -> Found:
  var root = x
  for d.parent[root] != root:
    root = d.parent[root]
  var parent = d.parent
  var cur = x
  for parent[cur] != root and cur != root:
    let next = parent[cur]
    {items: parent, index: cur, value: root} setAt
    cur = next
  let next: Dsu = {parent: parent, rank: d.rank, sets: d.sets} Dsu
  return {d: next, root: root} Found

fn link({d: Dsu, a: int, b: int}) -> Dsu:
  let fa = {d: d, x: a} find
  let fb = {d: fa.d, x: b} find
  let ra = fa.root
  let rb = fb.root
  if ra == rb:
    return fb.d
  var parent = fb.d.parent
  var rank = fb.d.rank
  if rank[ra] < rank[rb]:
    {items: parent, index: ra, value: rb} setAt
  else:
    {items: parent, index: rb, value: ra} setAt
    if rank[ra] == rank[rb]:
      {items: rank, index: ra, value: rank[ra] + 1} setAt
  return {parent: parent, rank: rank, sets: fb.d.sets - 1} Dsu

fn connected({d: Dsu, a: int, b: int}) -> bool:
  let fa = {d: d, x: a} find
  let fb = {d: fa.d, x: b} find
  return fa.root == fb.root

fn setCount({d: Dsu}) -> int:
  return d.sets


fn main() -> int:
  let big = {n: 3} dsu
  if {d: big} setCount != 3:
    return 7
  if not ({d: big, a: 0, b: 2} connected):
    return 0
  return 0
"""
  const CopiedOnce = "A359: an argument that needs a copy is copied once"
  t.quietly: t.odinTracked CopiedOnce, 0
  t.bugFixed CopiedOnce
  t.quietly: t.dTracked CopiedOnce, 0
  t.bugFixed CopiedOnce

  # A360 (#321): what a branch of a value `if` or `match` built on the way was
  # never named, and a local one branch moved was emptied after either.
  t.src """
type Kind:
  | A({s: str})
  | B({n: int})
  | C

type Row = {name: str, tags: Seq[str]}

fn at({path: str, k: str}) -> int:
  let s = if path == "": k else: path + "." + k
  return s.len

fn ret({path: str, k: str}) -> str:
  return if path == "": k else: path + "." + k

fn nested({a: int, k: str}) -> str:
  let s = if a == 1: k + "x" + k else: if a == 2: k else: k + "." + "z" + k
  return s

fn again({a: int, k: str}) -> str:
  var s = k + "0"
  s = if a == 1: k + "x" + k else: s + "." + k
  return s

fn cond({p: str, k: str}) -> int:
  let s = if p + "b" + "c" == "abc": k + "x" + k else: k
  return s.len

fn plain({p: str, c: bool}) -> int:
  let n = if c: (p + "." + p).len else: 0
  return n

fn pick({k: Kind, d: str}) -> str:
  let s = match k:
    A: k.s + "-" + d
    B: d
    C: "none"
  return s

fn row({c: bool, a: Row, b: Row}) -> Row:
  let r = if c: a else: b
  return r

fn both({c: bool, k: str}) -> int:
  let s = if c: k else: "lit"
  let t = if c: "lit" else: k
  return s.len * 10 + t.len

fn main() -> int:
  var n = 0
  let a = "ab"
  let e = ""
  for i in 0 .. 3:
    n += {path: a, k: "cde"} at + {path: e, k: "cde"} at
    let r = {path: a, k: "cde"} ret
    let q = {a: i, k: a} nested
    let w = {a: i, k: a} again
    n += r.len + q.len + w.len + {p: "a", k: a} cond + {p: a, k: a} cond
    n += {p: a, c: i > 1} plain
    let ka = Kind.A {s: a}
    let kb = Kind.B {n: 1}
    let p1 = {k: ka, d: "dd"} pick
    let p2 = {k: kb, d: "dd"} pick
    n += p1.len + p2.len
    let x: Row = {name: a + "1", tags: ["p", "q"]}
    let y: Row = {name: "y", tags: [a]}
    let z = {c: i == 1, a: x, b: y} row
    n += z.tags.len + z.name.len + {c: i == 1, k: a} both
  return n % 200
"""
  const ChoiceFrees = "A360: a value `if` or `match` frees what its branches build"
  t.quietly: t.odinTracked ChoiceFrees, 98
  t.bugFixed ChoiceFrees
  t.quietly: t.dTracked ChoiceFrees, 98
  t.bugFixed ChoiceFrees

  t.src """
import str

fn size({s: str}) -> int:
  return s.len

fn arg({c: bool, k: str}) -> int:
  let s = if c: k + "-" + k else: k
  return {s: s} size

type Row = {name: str, n: int}

fn field({c: bool, k: str}) -> Row:
  let name = if c: k + "-" + k else: k
  return {name: name, n: 1} Row

fn opt({c: bool, k: str}) -> str?:
  let s: str? = if c: k + "-" + k else: k
  return s

fn gen[T]({c: bool, a: T, b: T}) -> T:
  let r = if c: a else: b
  return r

task work({c: bool, k: str}) -> {v: str}:
  let s = if c: k + "-" + k else: k
  return {v: s}

actor Keep:
  last: str = "a"

  on put({c: bool, k: str}):
    last = if c: k + "-" + k else: k

fn main() -> int [io]:
  var n = 0
  let k = "ab"
  let j = k + "c"
  for i in 0 .. 1:
    let c = i == 1
    n += {c: c, k: k} arg
    let f = {c: c, k: j} field
    n += f.name.len
    let o = {c: c, k: k} opt
    if o.ok:
      n += o.value.len
    let g = {c: c, a: k, b: j} gen
    n += g.len
    let w = {c: c, k: k} work
    n += w.v.len
    Keep send put {c: c, k: k}
  Keep.waitUntil {pred: :done}
  return n

fn done() -> bool:
  return Keep.last.len == 5
"""
  const ChoiceInPlace = "A360: ...as an argument, a field, a payload and in a task"
  t.quietly: t.odinTracked ChoiceInPlace, 36
  t.bugFixed ChoiceInPlace
  t.quietly: t.dTracked ChoiceInPlace, 36
  t.bugFixed ChoiceInPlace

  # A361: D's send fn copied the payload its call site had already copied. The
  # sender still changes only its own.
  t.src """
type Row = {name: str, tags: Seq[str]}

actor Keep:
  total: int = 0
  seen: int = 0

  on put({r: Row, xs: Seq[int]}):
    total += r.name.len + r.tags.len * 10 + xs[0] * 100
    seen += 1

fn done() -> bool:
  return Keep.seen == 3

fn main() -> int [io]:
  let k = "ab"
  var xs = [1, 2]
  var r: Row = {name: k, tags: ["p", k]}
  for i in 0 .. 2:
    Keep send put {r: r, xs: xs}
    xs[0] = 5
    r.name = "abcd"
    r.tags = [k]
    xs[0] = 1
    r.name = k + "c"
  Keep.waitUntil {pred: :done}
  return Keep.total - 300
"""
  const SentOnce = "A361: a sent list is copied once, and is not the sender's"
  t.quietly: t.odinTracked SentOnce, 48
  t.bugFixed SentOnce
  t.quietly: t.dTracked SentOnce, 48
  t.bugFixed SentOnce

  # A365 (#296): `let g = f().tag` took the field out of a value nothing held,
  # and the rest of it was never freed.
  t.src """
import str
import seq

type In = {xs: Seq[int], who: str}
type Out = {a: In, b: In, n: int}
type Pair = {l: Seq[int], r: str}

fn inner({k: int}) -> In:
  return {xs: [k, k], who: "w" + k.toStr} In

fn mk({k: int}) -> Out:
  let a = {k: k} inner
  let b = {k: k + 1} inner
  return {a: a, b: b, n: k} Out

fn take({xs: Seq[int]}) -> Seq[int]:
  var ys = xs
  ys = {items: ys, value: 9} push
  return ys

fn ret({k: int}) -> str:
  return ({k: k} mk).b.who

fn main() -> int:
  var t = 0
  var keep: Seq[Seq[int]] = []
  for i in 1 .. 20:
    let deep = ({k: i} mk).a.xs
    let half = ({k: i} mk).b
    let r = {k: i} ret
    let grown = ({k: i} mk).a.xs take
    let kept = ({k: i} mk).a.xs
    keep = {items: keep, value: kept} push
    var again = "x"
    again = ({k: i} mk).a.who
    let c = if i > 10: ({k: i} mk).a.xs else: ({k: i} mk).b.xs
    t = t + deep[0] - i + half.xs[0] - i + r.len + grown.len + again.len + c.len
  return t + keep.len - 200
"""
  const FieldTaken = "A365: a field kept from a call's result frees the rest of it"
  t.quietly: t.hostRuns FieldTaken, 43
  t.bugFixed FieldTaken
  t.quietly: t.odinTracked FieldTaken, 43
  t.bugFixed FieldTaken
  t.quietly: t.dTracked FieldTaken, 43
  t.bugFixed FieldTaken

  # A366 (#304): `s.w` in the arm where `s` has a field `w` called the fn `w`.
  t.src """
type Shape:
  | Circle {r: int}
  | Box {w: int, h: int}

fn w({s: Shape}) -> int:
  return 7

fn f({s: Shape}) -> int:
  match s:
    Circle: 1
    Box: s.w

fn main() -> int:
  let b = {w: 3, h: 4} Shape.Box
  return {s: b} f
"""
  t.badCheck "A366: a payload field that is also a fn is refused, as a record's is",
             "is both a field here and a declared fn"

  # A367 (#305): `none` in tail position or in an arm, and beside a plain value.
  t.src """
import str

fn t({n: int}) -> str?:
  match n:
    0: none
    1: "one"
    _: n.toStr

fn i({n: int}) -> int?:
  if n == 0: none else: n

fn r({n: int}) -> str?:
  let made = {n: n} t
  return if n > 5: made else: "small"


fn w({n: int}) -> str?:
  let x: str? = match n:
    0: "zero"
    1: none
    _: n.toStr
  return x

fn main() -> int:
  var total = 0
  for k in 0 .. 9:
    let a = {n: k} t
    let b = {n: k} i
    let c = {n: k} r
    let d = {n: k} w
    if d.ok:
      total = total + d.value.len
    if a.ok:
      total = total + a.value.len
    if b.ok:
      total = total + b.value
    if c.ok:
      total = total + c.value.len
  return total
"""
  const NoneTail = "A367: `none` as a tail value, in an arm, and beside a plain value"
  t.quietly: t.hostRuns NoneTail, 102
  t.bugFixed NoneTail
  t.quietly: t.odinTracked NoneTail, 102
  t.bugFixed NoneTail
  t.quietly: t.dTracked NoneTail, 102
  t.bugFixed NoneTail

  # A368 (#323): in `return f(v) + g(v)` where `f` keeps its parameter, `f` was
  # handed `v` itself and freed it, and `g` read it.
  t.src """
fn join({path: str, k: str}) -> str:
  return if path == "": k else: path + "." + k

fn keep({path: str, k: str}) -> int:
  let at = if path == "": k else: path + "." + k
  return at.len

fn plain({path: str, k: str}) -> int:
  let at = path + "." + k
  return at.len

fn main() -> int:
  let a = "ab"
  let b = "cde"
  let r = {path: a, k: b} join
  return r.len + {path: a, k: b} keep + {path: a, k: b} plain
"""
  const ReadAfter = "A368: a value read again later in its statement is copied for a call that keeps it"
  t.quietly: t.hostRuns ReadAfter, 18
  t.bugFixed ReadAfter
  t.quietly: t.odinTracked ReadAfter, 18
  t.bugFixed ReadAfter
  t.quietly: t.dTracked ReadAfter, 18
  t.bugFixed ReadAfter
  t.emitsOdin "A368: ...the first call gets a copy", r"keep\(tuckˑvˑa, rt\.tuckStrOwned\(tuckˑvˑb\)\)"

  # A369 (#324): Nim's `=` copies a text, and the runtime's own stores used it:
  # a message lost two copies on its way, an awaited result one, and a returned
  # unnamed record one. Nothing but memory shows it.
  t.src """
import str

type Tag:
  name: str
  n: int
  invariant:
    n > 0

actor Keep:
  seen: int = 0

  on put({k: str}):
    seen += k.len

task work({k: str}) -> {v: str, n: int}:
  return {v: k + "!", n: k.len}

fn pair({k: str}) -> {v: str, n: int}:
  return {v: k + "!", n: k.len}

fn tag({k: str}) -> Tag:
  return {name: k + "!", n: 1} Tag

fn done() -> bool:
  return Keep.seen == 200000 * 65

fn main() -> int [io]:
  let k = "abcdefghabcdefghabcdefghabcdefghabcdefghabcdefghabcdefghabcdefgh"
  for i in 1 .. 200000:
    Keep send put {k: k + "c"}
    let p = {k: k} pair
    let g = {k: k} tag
    if p.n + g.n != 65:
      return 1
  Keep.waitUntil {pred: :done}
  var w = {k: k} work
  for i in 1 .. 200000:
    w = {k: k} work
  return w.n - 64
"""
  t.quietly: t.hostPeakRss("A369: messages, awaited results and returned records do not accumulate", 32768)
  t.bugFixed "A369: messages, awaited results and returned records do not accumulate"

  # A370 (#297): an actor's storage was one Nim construction, whose zero value
  # Nim wrote out for every mailbox slot: world_server took over four minutes.
  t.src """
type Slice = {a: int, b: int, c: int, d: int, name: str}

actor Keep [queue: 131072]:
  got: int = 1
  last: Slice = {a: 1, b: 2, c: 3, d: 4, name: "x"}

  on put({s: Slice}):
    got += s.a
    last = s

fn done() -> bool:
  return Keep.got == 42

fn main() -> int [io]:
  Keep send put {s: {a: 41, b: 0, c: 0, d: 0, name: "y"}}
  Keep.waitUntil {pred: :done}
  return Keep.got
"""
  t.hostRuns "A370: an actor with a large mailbox builds and starts from its initial values", 42
  t.emits "A370: ...its storage is declared without a value",
          r"var tuckˑactorˑKeepStorage\*: tuckˑactorˑKeepState\n"

  # A371 (#298): at exit the tracked build handed back this module's actors'
  # fields only, and listed an imported one's as leaks.
  t.src """
import logmod

fn main() -> int [io]:
  let k = "a"
  for i in 0 .. 2:
    Log send put {s: k + "b"}
  Log.waitUntil {pred: :full}
  return Log.n
"""
  t.addFile "logmod.tuck", """
import seq

actor Log:
  rows: Seq[str] = []
  n: int = 0

  on put({s: str}):
    rows = {items: rows, value: s} push
    n += 1

fn full() -> bool:
  return Log.n == 3
"""
  const ImportedActor = "A371: an imported actor's state is no leak at exit"
  t.quietly: t.odinTracked ImportedActor, 3
  t.bugFixed ImportedActor
  t.quietly: t.dTracked ImportedActor, 3
  t.bugFixed ImportedActor

  # A373 (#326): a record literal inside a send's, a task's or a raise's payload
  # was printed as an unnamed record, which no handler takes.
  t.src """
type In = {x: int, s: str}

type Slice = {a: int, i: In}

task work({s: Slice, n: int}) -> int:
  return s.a + s.i.x + n

actor Keep:
  got: int = 0

  on put({s: Slice, k: int}):
    got += s.a + s.i.x + k

fn done() -> bool:
  return Keep.got > 0

fn main() -> int [io]:
  let r = {s: {a: 10, i: {x: 1, s: "q"}}, n: 2} work
  Keep send put {k: 5, s: {i: {x: 4, s: "z"}, a: 20}}
  Keep.waitUntil {pred: :done}
  return r + Keep.got
"""
  const MessageRecord = "A373: a record literal in a send and in a task call is of the declared type"
  t.quietly: t.hostRuns MessageRecord, 42
  t.bugFixed MessageRecord
  t.quietly: t.odinTracked MessageRecord, 42
  t.bugFixed MessageRecord
  t.quietly: t.dTracked MessageRecord, 42
  t.bugFixed MessageRecord
  t.src """
type Slice = {a: int, s: str}

registry Ev:
  | Low({a: int, b: int, s: Slice})

actor Keep:
  got: int = 0

  on add({n: int}):
    got += n

on Ev.Low({a: int, b: int, s: Slice}) [io]:
  Keep send add {n: a * 10 + b + s.a}

fn done() -> bool:
  return Keep.got > 0

fn main() -> int [io]:
  Ev.raise Low {b: 2, s: {a: 30, s: "x"}, a: 1}
  Keep.waitUntil {pred: :done}
  return Keep.got
"""
  const RaiseRecord = "A373: ...and in a raise, with the fields in any order"
  t.quietly: t.hostRuns RaiseRecord, 42
  t.bugFixed RaiseRecord
  t.quietly: t.odinTracked RaiseRecord, 42
  t.bugFixed RaiseRecord
  t.quietly: t.dTracked RaiseRecord, 42
  t.bugFixed RaiseRecord

  # A374 (#327): a send's and a raise's fields were passed as written.
  t.src """
actor Keep:
  got: int = 0

  on put({a: int, b: int}):
    got += a * 10 + b

fn done() -> bool:
  return Keep.got > 0

fn main() -> int [io]:
  Keep send put {b: 2, a: 1}
  Keep.waitUntil {pred: :done}
  return Keep.got
"""
  const SendOrder = "A374: `send put {b: 2, a: 1}` gives each field its own value"
  t.quietly: t.hostRuns SendOrder, 12
  t.bugFixed SendOrder
  t.quietly: t.odinTracked SendOrder, 12
  t.bugFixed SendOrder
  t.quietly: t.dTracked SendOrder, 12
  t.bugFixed SendOrder

  # A375 (#328): a raise kept its whole payload as the latest, one record for
  # all events, though only which event it was can be asked.
  t.src """
import str

registry Ev:
  | Low({s: str, k: str})
  | High({k: int})

actor Keep:
  got: int = 0

  on add({n: int}):
    got += n

on Ev.Low({s: str, k: str}) [io]:
  Keep send add {n: s.len * 10 + k.len}

on Ev.High({k: int}) [io]:
  Keep send add {n: k}

fn done() -> bool:
  return Keep.got > 90

fn main() -> int [io]:
  if Ev.latest is Low:
    return 2
  let k = "ab" + "c"
  for i in 0 .. 1:
    Ev.raise Low {s: k + "d", k: k}
  let was = Ev.latest is Low
  Ev.raise High {k: 5}
  Keep.waitUntil {pred: :done}
  if was and Ev.latest is High:
    return Keep.got + k.len
  return 1
"""
  const LatestKind = "A375: two events may give one field name two types, and a raise keeps no payload"
  t.quietly: t.hostRuns LatestKind, 94
  t.bugFixed LatestKind
  t.quietly: t.odinTracked LatestKind, 94
  t.bugFixed LatestKind
  t.quietly: t.dTracked LatestKind, 94
  t.bugFixed LatestKind
  t.emits "A375: ...only the event is kept", r"var latesttuckˑregistryˑEv\*: tuckˑregistryˑEvKind\n"

  # A376 (#329): Odin laid out `Leaf | Node(...)` bigger than the size it
  # allocates when the variant was reached first, so each store of a tree ran
  # past its block. No variant of a recursive sum is empty there.
  t.src """
type Tree:
  | Leaf
  | Node({left: Tree, right: Tree})

type Plain:
  | None
  | Some({v: int})

fn depth({t: Tree}) -> int:
  match t:
    Leaf: return 0
    Node: return 1 + {t: t.left} depth

fn main() -> int:
  let one = Tree.Node {left: Tree.Leaf, right: Tree.Leaf}
  let two = Tree.Node {left: one, right: one}
  return {t: two} depth
"""
  t.quietly: t.emitsOdin("A376: a recursive sum has no empty variant on Odin",
                         r"tuckˑtypeˑTree_Leaf :: struct \{_: u8\}")
  t.bugFixed "A376: a recursive sum has no empty variant on Odin"
  t.emitsOdin "A376: ...and any other sum's stays empty", r"tuckˑtypeˑPlain_None :: struct \{\}"
  t.quietly: t.hostRuns("A376: ...and the tree runs", 2)
  t.bugFixed "A376: ...and the tree runs"

  # A377 (#330): the equality of an imported sum was called without its package.
  t.src """
import shapes

fn mirror({t: Tree}) -> Tree:
  match t:
    Leaf: return t
    Node:
      let l = {t: t.right} mirror
      let r = {t: t.left} mirror
      return Tree.Node {left: l, label: t.label + "!", right: r}

fn main() -> int:
  let leaf = Tree.Leaf
  let one = Tree.Node {left: leaf, label: "a" + "b", right: leaf}
  let two = Tree.Node {left: one, label: "c", right: one}
  let m = {t: two} mirror
  var n = {t: m} depth
  if m != two:
    n = n + 10
  match m:
    Leaf: return 0
    Node: return n + m.label.len * 10
"""
  t.addFile "shapes.tuck", """
type Tree:
  | Leaf
  | Node({left: Tree, label: str, right: Tree})

fn depth({t: Tree}) -> int:
  match t:
    Leaf: return 0
    Node: return 1 + {t: t.left} depth + {t: t.right} depth
"""
  const ImportedEq = "A377: `!=` on an imported recursive sum runs, and frees what it built"
  t.quietly: t.hostRuns ImportedEq, 33
  t.bugFixed ImportedEq
  t.quietly: t.odinTracked ImportedEq, 33
  t.bugFixed ImportedEq
  t.quietly: t.dTracked ImportedEq, 33
  t.bugFixed ImportedEq

  # #331: the C backend gave a Seq's length the type `int` as written, never the
  # machine word it is, so a generic call bound its parameter to a type with no
  # layout: "does not yet support the type 'int'".
  t.src """
import str

fn main() -> int:
  let xs = [1, 2, 3]
  let line = xs.len.toStr + " items"
  return line.len
"""
  const LenText = "A378: a length read in place reaches a generic call"
  t.quietly: t.hostRuns LenText, 7
  t.bugFixed LenText


  # #300: `Seq[{Red, Green}]` checked and built nowhere. An enum has a name.
  for where in ["actor L:\n  state: Seq[{Red, Green}] = [Red]\n",
                "type T:\n  c: {Red, Green}\n",
                "fn f({c: {Red, Green}}) -> int:\n  return 1\n",
                "fn f() -> {Red, Green}:\n  return Red\n",
                "type T:\n  c: {Red, Green}?\n",
                "type T = {Red, Green} + {x: int}\n"]:
    t.src where & "\nfn main() -> int:\n  return 0\n"
    t.quietly: t.badCheck "A379: an enum with no name", "TK-PA20|Unexpected|Expected"
    t.bugFixed "A379: an enum with no name is refused: " & where.splitLines[^2].strip
  t.src """
type T:
  c: {Red = 1, Green = 2}

fn main() -> int:
  return 0
"""
  t.badCheck "...and the message gives the declaration to write",
    "TK-PA20[\\s\\S]*type Name = \\{Red = 1, Green = 2\\}"
  t.src """
type Light = {Red, Green}
distinct Lamp = {On, Off}

type Two:
  at: {x: int, y: int}
  c: Seq[Light]

fn main() -> int:
  let two = {at: {x: 1, y: 2}, c: [Light.Red, Light.Green]} Two
  let last = two.c[1]
  return match last:
    Red: 1
    Green: two.at.y + 5
"""
  t.hostRuns "...a named one, and a record written in place, still work", 7

  # A385: a plain value into a member's `T?` parameter passed the check and no
  # backend built it: the call that is printed was not the one that was wrapped.
  t.src """
import str
import seq

interface Sink:
  fn put({self: Self, value: int?}) -> int

object Out:
  satisfies Sink
  total: int
  fn put({self: Self, value: int?}) -> int:
    if value.ok:
      return value.value + self.total
    return 0

type Named:
  | A({t: str})
  | B

fn sizeOf({name: str, other: str?}) -> int:
  if other.ok:
    return name.len + other.value.len
  return name.len

fn through({s: Sink}) -> int:
  return s.put {value: 5}

fn inArm({m: Named}) -> int:
  let ab = "ab"
  match m:
    A: return ab.sizeOf {other: m.t}
    B: return 0

fn main() -> int:
  let o = {total: 10} Out
  let c = true
  let some: int? = if c: 1 else: none
  let a = o.put {value: some}
  let n = o.put {value: none}
  let list: Seq[int?] = []
  let longer = list.push {value: 6}
  let m = {t: "four"} Named.A
  let t = {s: o} through
  return a + n + longer.len + {m: m} inArm + t
"""
  t.quietly: t.hostRuns "A385: a plain value into a member's optional parameter", 33
  t.bugFixed "A385: a plain value into a member's optional parameter is wrapped"

  # A386 (#339): a task that an actor's handler started never ran where actors
  # have threads: the actor slept on its mailbox and nobody ran its tasks. Here
  # they wait on timers and send into the actor's own mailbox, full or not.
  t.src """
import str
import console
import time

task report({n: int}) -> void [io]:
  for round in 0 ..< 4:
    if n % 3 == 0:
      {ms: 2} sleepMs
    Hub send done0 {n: 1}
  Tally send add {n: n}

actor Tally [queue: 2]:
  sum: int = 0
  adds: int = 0

  on add({n: int}):
    sum += n
    adds += 1

actor Hub [queue: 2]:
  seen: int = 0
  mail: int = 0

  on ask({n: int}):
    {n: n} report

  on noise():
    mail += 1

  on done0({n: int}):
    seen += n

fn allIn() -> bool:
  return Tally.adds == 100 and Hub.seen == 400

fn main() -> int [io]:
  for n in 0 ..< 100:
    Hub send ask {n: n}
    for k in 0 ..< 20:
      Hub send noise {}
  Tally.waitUntil {pred: :allIn}
  let ok0 = Hub.seen == 400 and Hub.mail == 2000 and Tally.sum == 4950
  {text: Hub.seen.toStr + " " + Hub.mail.toStr + " " + Tally.sum.toStr} printLine
  if ok0:
    return 7
  return 1
"""
  t.quietly: t.hostRuns "A386: the tasks of an actor's handler run", 7, "400 2000 4950"
  t.bugFixed "A386: a task started by an actor's handler runs"

  # ...and the program waits for them at its end, as it does for main's own.
  t.src """
import console
import time

task later({n: int, wait: int}) -> void [io]:
  {text: "started"} printLine
  if wait > 0:
    {ms: wait ~u32} sleepMs
  {text: "ended"} printLine
  Hub send done0 {n: n}

actor Hub [queue: 8]:
  seen: int = 0
  asked: int = 0

  on ask({wait: int}):
    {n: 1, wait: wait} later
    asked += 1

  on done0({n: int}):
    seen += n

fn main() -> int [io]:
  Hub send ask {wait: 0}
  Hub send ask {wait: 5}
  Hub send ask {wait: 200}
  return 0
"""
  t.hostRuns "A386: ...and finish before the program does", 0, "(ended[\\s\\S]*){3}"

  # A `recv` in another task hears of a `shutdown`, where a `close` left it.
  # A fixed port stays below 32768: from there up the system gives them to
  # outgoing connections, and one of those made this `listen` fail in CI.
  t.src """
import net
import time

task reads({fd: int}) -> int [io: net]:
  let got = {fd: fd, max: 9} recv
  {fd: fd} close
  if not got.ok:
    return 3
  return got.value.data.len

task ends({fd: int}) -> void [io]:
  {ms: 20} sleepMs              # `reads` waits by now
  {fd: fd} shutdown

fn main() -> int [io]:
  var port = 25873
  var fd = -1
  for fd < 0 and port < 32768:             # the first that is free
    port += 1
    let l = {port: port} listen
    if l.ok:
      fd = l.value.fd
  let mine = {host: "127.0.0.1", port: port} connect
  let theirs = {fd: fd} accept
  if not mine.ok:
    return 2
  if not theirs.ok:
    return 2
  {fd: theirs.value.fd} ends
  let left = {fd: theirs.value.fd} reads
  return 40 + left
"""
  t.hostRuns "std/net: `shutdown` ends a recv that waits", 40

  # A peer that left makes a write fail. It ended the program (SIGPIPE).
  t.src """
import net
import time

fn main() -> int [io]:
  var port = 25874
  var fd = -1
  for fd < 0 and port < 32768:             # the first that is free
    port += 1
    let l = {port: port} listen
    if l.ok:
      fd = l.value.fd
  let mine = {host: "127.0.0.1", port: port} connect
  let theirs = {fd: fd} accept
  if not mine.ok:
    return 2
  if not theirs.ok:
    return 2
  {fd: mine.value.fd} close
  var failed = 0
  for i in 0 ..< 4:
    let sent = {fd: theirs.value.fd, data: "anyone there?"} send
    if not sent.ok:
      failed += 1
    {ms: 5} sleepMs
  if failed > 1:
    return 42
  return failed
"""
  t.hostRuns "A387: a write to a peer that left is an error, not the end", 42

  t.src """
import time

task t1() -> int [io]:
  let a = [1, 2, 3]
  let b = [10, 20, 30]
  var k = 0
  for w in a:
    {ms: 1} sleepMs
    k += w
  for w in b:
    {ms: 1} sleepMs
    k += w
  return k

task t2({n: int}) -> int [io]:
  let r = t1
  return r + n

fn main() -> int [io]:
  let r = {n: 0} t2
  return r
"""
  t.hostRuns "A388: two waiting loops over one name, each with its own list", 66

  t.src """
import time
import seq

type Bag:
  items: Seq[str]

fn words() -> Seq[str]:
  return ["a" + "b", "c"]

task t1() -> int [io]:
  var b = {items: ["ab" + "c", "d"]} Bag
  var k = 0
  for w in b.items:
    {ms: 1} sleepMs
    k += w.len
    b.items = {items: b.items, value: w} push
  for w in words:
    {ms: 1} sleepMs
    k += w.len
  for w in {items: words, value: "xyz"} push:
    {ms: 1} sleepMs
    k += w.len
  return k * 9 + b.items.len

fn main() -> int [io]:
  let r = t1
  return r
"""
  t.hostRuns "A388: a waiting loop walks a field, a call, a payload call", 121

  t.src """
import time
import seq
import str
import console

# A member that waits, called from a task: its receiver is the task's own.
object Bag:
  names: Seq[str]
  n: int
  fn go({self: Self, by: int}) -> int [io]:
    {ms: 1} sleepMs
    self.n = self.n + by
    for w in self.names:
      {ms: 1} sleepMs
      self.n = self.n + w.len
    return self.n
  fn grow({self: Self}) -> void [io]:
    let word = "x" + self.n.toStr
    {ms: 1} sleepMs
    self.names = {items: self.names, value: word} push

fn stir({b: Bag}) -> Bag [io]:
  var mine = b
  mine.grow
  let n = mine.go {by: 1}
  mine.n = n * 2
  return mine

task t1({by: int}) -> int [io]:
  var b = {names: ["ab" + "c"], n: 4} Bag
  b.grow
  let r = b.go {by: by}
  if b.n > 5:
    b.grow
  let c = {b: b} stir
  {text: r.toStr + " " + b.n.toStr + " " + b.names.len.toStr + " " + c.n.toStr + " " + c.names[3]} printLine
  return r

fn main() -> int [io]:
  let r = {by: 3} t1
  let s = {by: 5} t1
  return r + s
"""
  t.hostRuns "A389: a task calls an object's members that wait", 26, "12 12 3 48 x12\\s+14 14 3 52 x14"

  t.src """
import time

actor Desk [queue: 4]:
  total: int = 0
  done: bool = false
  on add({n: int}) [io]:
    {n: n} twice
    done = n == 3
  fn twice({n: int}) -> void [io]:
    for i in 0 ..< 2:
      {n: n} once
  fn once({n: int}) -> void [io]:
    {ms: 1} sleepMs
    total = total + n

fn finished() -> bool:
  return Desk.done

fn main() -> int [io]:
  Desk send add {n: 1}
  Desk send add {n: 2}
  Desk send add {n: 3}
  Desk.waitUntil {pred: :finished}
  return Desk.total
"""
  t.hostRuns "A389: an actor's member fn calls one that waits", 12

  t.src """
import time

task three() -> int [io]:
  {ms: 1} sleepMs
  return 3

task both() -> int [io]:
  let a = three
  let b = three
  return a * 10 + b

fn main() -> int [io]:
  let r = both
  let s = three
  return r + s
"""
  t.hostRuns "A390: a task with no arguments, bound, is awaited", 36

  t.src """
import time
import seq

task t1() -> int [io]:
  var a: Seq[int] = []
  var piece: Seq[int] = [1, 2, 3]
  {ms: 1} sleepMs
  for x in piece:
    a = {items: a, value: x} push
  {ms: 1} sleepMs
  var k = 0
  for i in 0 ..< a.len:
    k += a[i]
    piece[i] = k
  {ms: 1} sleepMs
  return k * 10 + piece[2]

fn main() -> int [io]:
  let r = t1
  return r
"""
  t.hostRuns "A391: a loop in a task that fills a list, and one that indexes it", 66

  # What a waiting read, and a value given as an optional, leave behind: nothing.
  t.src """
import net
import fs
import str

# The KB this program holds: the second number of `statm`, in pages.
fn held() -> int [io]:
  let got = {path: "/proc/self/statm"} readFile
  if not got.ok:
    return 0
  let text = got.value.content
  var word = 0
  var n = 0
  for i in 0 ..< text.len:
    let c = {t: text, index: i} byteAt
    if c == 32:
      word += 1
    elif word == 1:
      n = n * 10 + (c ^int) - 48
  return n * 4

fn sizeOf({text: str, more: str?}) -> int:
  if more.ok:
    return text.len + more.value.len
  return text.len

fn back100() -> str:
  let ten = "0123456789"
  let fifty = ten + ten + ten + ten + ten
  return fifty + fifty

task answers({fd: int}) -> void [io]:
  loop:
    let got = {fd: fd, max: 4096} recv
    if not got.ok:
      break
    if got.value.data.len == 0:
      break
    let sent = {fd: fd, data: got.value.data} send
    if not sent.ok:
      break
  {fd: fd} close

task asks({fd: int, rounds: int}) -> int [io]:
  var heard = 0
  for r in 0 ..< rounds:
    let sent = {fd: fd, data: "how are you?"} send
    if sent.ok:
      let back = {fd: fd, max: 4096} recv
      if back.ok:
        heard += {text: "", more: back.value.data} sizeOf
  return heard

fn main() -> int [io]:
  var port = 25876
  var fd = -1
  for fd < 0 and port < 32768:             # the first that is free
    port += 1
    let l = {port: port} listen
    if l.ok:
      fd = l.value.fd
  let mine = {host: "127.0.0.1", port: port} connect
  let theirs = {fd: fd} accept
  if not mine.ok:
    return 2
  if not theirs.ok:
    return 2
  {fd: theirs.value.fd} answers
  let first = {fd: mine.value.fd, rounds: 200} asks
  let before = held
  let then = {fd: mine.value.fd, rounds: 3000} asks
  let grown = held - before
  let long = back100 + back100
  var k = 0
  for i in 0 ..< 50000:
    k += {text: "", more: long} sizeOf     # a plain value given as an optional
  let wrapped = held - before - grown
  {fd: mine.value.fd} close
  if first != 2400 or then != 36000:
    return 3
  if grown > 1500:
    return 4
  if wrapped > 1500 or k != 10000000:
    return 5
  return 42
"""
  t.hostRuns "A392: reads and wrapped values do not grow the program", 42

  # A393 (#347): a fn that waits, called by its bare name or as a field read.
  t.src """
import time

fn rest() -> void [io]:
  {ms: 2} sleepMs

fn four() -> int [io]:
  {ms: 2} sleepMs
  return 4

fn yes() -> bool [io]:
  {ms: 1} sleepMs
  return true

fn half({n: int}) -> int [io]:
  {ms: 1} sleepMs
  return n /i 2

task counts({n: int}) -> int [io]:
  var k = n
  rest
  k += four
  let more = four
  if yes:
    k += more
  rest
  let sum = four + four
  let small = sum.half
  sum.half discard
  return k + sum + four + small + small.half

fn main() -> int [io]:
  let r = {n: 2} counts
  return r
"""
  t.hostRuns "A393: a fn that waits, called without braces", 28

  # A394 (#350): D's last collection stopped the runtime's own thread and took
  # the heap from under it: a program that had read a file in a task crashed
  # as it ended, once in some 40 runs on a busy machine.
  t.src """
import fs

task reads() -> int [io]:
  let r = {path: "/etc/hostname"} readFile
  if r.ok:
    return 5
  return 1

fn main() -> int [io]:
  let r = reads
  return r
"""
  let ends = t.needCmd(@["sh", "-c", "cd " & quoteShell(t.curDir) & " && " &
    quoteShell(absolutePath("./tuck")) & " b t.tuck --dlang -o:ends --root:" & quoteShell(t.root) &
    " > ends.log 2>&1 || { cat ends.log; exit 99; }; seq 600 | xargs -P 16 -I@ sh -c " &
    "'timeout 20 ends/t_d; [ $? = 5 ] || echo crashed' | sort | uniq -c"], verb = vBuild)
  if t.phase != pCollect:
    const name = "A394: a D program whose task read a file ends, 600 times (regression guard)"
    if t.skippedCmd(ends): t.skip name
    else:
      let (rc, output) = t.resultOf(ends)
      if rc == 0 and output.strip == "": t.ok name else: t.no name, output.strip

  # A396 (#352): a library may wrap a C file, and so may the library under it.
  t.src """
import outer

fn main() -> int [io]:
  return {n: 3} twice ^int
"""
  t.addFile "outer.tuck", """
import inner

extern [c, header: "shim.h", lib: "shim.c"]:
  fn doubled({n: i32}) -> i32

fn twice({n: i32}) -> i32 [io]:
  let more = {n: n} plusOne
  return {n: more} doubled
"""
  t.addFile "inner.tuck", """
extern [c, header: "add.h", lib: "add.c"]:
  fn added({n: i32}) -> i32

fn plusOne({n: i32}) -> i32 [io]:
  return {n: n} added
"""
  t.addFile "shim.h", "int doubled(int n);\n"
  t.addFile "shim.c", "#include \"shim.h\"\nint doubled(int n) { return n * 2; }\n"
  t.addFile "add.h", "int added(int n);\n"
  t.addFile "add.c", "#include \"add.h\"\nint added(int n) { return n + 1; }\n"
  t.hostRuns "A396: the C files of imported modules are linked", 8

  # A395 (#351): a resource kind is its library's; the app names it, and the
  # end of the program closes it, however many imports away it stands.
  t.src """
import pool
import store

resources:
  file = int

fn closeFd({fd: int}) -> void:
  return

fn own({fd: int}) -> ?FileHandle [resource: file]:
  return acquire fd, file, :closeFd

fn ends({h: StoreHandle}) -> int:
  finish @h, store
  return 5

fn main() -> int:
  let @kept = {fd: 7} opened
  let @mine = {fd: 9} own
  let @done = {fd: 8} direct
  let oks = [kept.ok, mine.ok]
  discard @kept                 # let go: the end closes these
  discard @mine
  if not oks[0]:
    discard @done
    return 1
  if not oks[1]:
    discard @done
    return 2
  if done.ok:
    return {h: @done.value} ends
  return 3
"""
  t.addFile "pool.tuck", """
import deep

fn closeFd({fd: int}) -> void:
  return

fn opened({fd: int}) -> ?DeepHandle [resource: deep]:
  return acquire fd, deep, :closeFd
"""
  t.addFile "deep.tuck", """
resources:
  deep = int
"""
  t.addFile "store.tuck", """
resources:
  store = int

fn closeFd({fd: int}) -> void:
  return

fn direct({fd: int}) -> ?StoreHandle [resource: store]:
  return acquire fd, store, :closeFd
"""
  t.hostRuns "A395: a library's kind is used by the app, and closed at the end", 5,
             "file[\\s\\S]*deep"

  # A398 (#354): a name means the module's own, then its imports', then the
  # program's (compiler/scope.nim). A const was the first the program's hash
  # table came to on Odin, D and C: a stranger's.
  t.src """
import eps

fn main() -> int:
  return Limit * 10 + {n: 1} fromEps
"""
  var before = ""
  for i, m in ["alpha", "beta", "gamma", "delta", "eps"]:
    t.addFile(m & ".tuck", (if before != "": "import " & before & "\n\n" else: "") &
              "const Limit = " & $(i + 1) & "\n\nfn from" & m.capitalizeAscii &
              "({n: int}) -> int:\n  return Limit * n\n")
    before = m
  t.hostRuns "A398: a const is the import's, not a stranger's", 55

  t.src """
import up

fn main() -> int:
  return {n: 4} mid
"""
  t.addFile("up.tuck", """import low

fn mid({n: int}) -> int:
  return {n: n} made
""")
  t.addFile("low.tuck", """type Cell = {n: int}
slab Cells = Cell [leaks: ok]
slab Told = Cell

fn made({n: int}) -> int:
  let c = Cells.new {n: n}
  let d = Told.new {n: 1}
  Told.free {r: d}
  return c.n
""")
  t.hostRuns "A398: a slab two imports away builds on every backend", 4

  # A399 (#355): what a call reaches is asked of its declaration, not of the
  # name it prints as.
  t.src """
extern [c, header: "mine.h", lib: "mine.c"]:
  fn push({n: int}) -> int
  fn joinStr({n: int}) -> int

fn main() -> int:
  let a = {n: 1} push
  return a * 10 - {n: 1} joinStr
"""
  t.addFile("mine.h", "long push(long n);\nlong joinStr(long n);\n")
  t.addFile("mine.c", "long push(long n) { return n + 2; }\nlong joinStr(long n) { return n + 8; }\n")
  t.hostRuns "A399: a C function named as the runtime's is the one called", 21

  t.src """
import lib

fn main() -> int:
  let t = readTemp
  return t.deg + 10
"""
  t.addFile("lib.tuck", """type Temp:
  deg: int
  invariant:
    deg >= 0

extern [c, header: "t.h", lib: "t.c"]:
  fn readTemp() -> Temp
""")
  t.addFile("t.h", "typedef struct { long deg; } CTemp;\nCTemp readTemp(void);\n")
  t.addFile("t.c", "#include \"t.h\"\nCTemp readTemp(void) { CTemp t = { -5 }; return t; }\n")
  for b in ["--odin", "--dlang", "--c"]:
    t.builtRuns "A399: a value an imported extern returns is validated, " & b, b, 1
  t.emits "A399: ...and on Nim", "validate\\("

  # A400 (#357): what an object holds includes what `+ Record` brought, so a
  # copy of it copies that too. Odin, D and C shared the list, and freed it twice.
  t.src """
import seq

type Items = {xs: Seq[int]}

object Bag:
  n: int
  + Items

  fn grow({self: Bag, v: int}):
    self.xs = {items: self.xs, value: v} push

fn main() -> int:
  var a = {n: 1, xs: [1, 2, 3]} Bag
  var b = a
  b.xs[0] = 50
  let c = b
  b.grow {v: 9}
  b.xs[1] = 7
  return a.xs[0] * 100 + c.xs[1] * 10 + b.xs.len
"""
  t.hostRuns "A400: a copied object has its own composed list", 124
  t.odinTracked "A400: ...and each list is freed once", 124

  t.src """
type Items = {xs: Seq[int]}

object Bag:
  n: int
  + Items

fn main() -> int:
  let a = {n: 1, xs: [1, 2, 3]} Bag
  var ys: Seq[Bag] = [a, a]
  ys[0].xs[0] = 50
  let r = {bag: a, len: a.xs.len}
  return a.xs[0] * 10 + ys[1].xs[0] + r.len
"""
  t.hostRuns "A400: two copies of one object in a list", 14
  t.odinTracked "A400: ...and nothing is left of them", 14

  # A401 (#358): a reference is one because something declared hands it out,
  # not because its name ends in `Handle`.
  t.src """
import seq

fn twice[ItemHandle]({x: ItemHandle}) -> Seq[ItemHandle]:
  var out: Seq[ItemHandle] = []
  out = {items: out, value: x} push
  out = {items: out, value: x} push
  return out

fn main() -> int:
  var a = [1, 2]
  var both = {x: a} twice
  both[0][0] = 40
  a[1] = 9
  return both[1][0] + both[0][0] + a[1] + both[1][1]
"""
  t.hostRuns "A401: a type parameter may be called ItemHandle", 52
  t.odinTracked "A401: ...and what it stands for is freed", 52

  # A402 (#359): an importer sees the fields `+ Record` brings an object.
  t.src """
import bag

fn main() -> int:
  var a = {n: 1, xs: [1, 2, 3]} Bag
  var b = a
  b.xs[0] = 50
  let c = b
  b.grow {v: 9}
  b.xs[1] = 7
  return a.xs[0] * 100 + c.xs[1] * 10 + b.xs.len
"""
  t.addFile("bag.tuck", """import seq

type Items = {xs: Seq[int]}

object Bag:
  n: int
  + Items

  fn grow({self: Bag, v: int}):
    self.xs = {items: self.xs, value: v} push
""")
  t.hostRuns "A402: an imported object keeps its composed fields", 124

  # A403 (#360): a task whose calls never wait ends its turn now and then, so a
  # sleeping one wakes on time. Two busy tasks kept a 5 ms sleep for 300 ms. The
  # bound is loose: a loaded machine may be late, by far less than that.
  t.src """
import time

actor Seen:
  worst: u64 = 0

  on slept({ns: u64}):
    if ns > worst:
      worst = ns

task busy({ms: u64}) -> void [io]:
  let start = monoNs
  var now = start.ns
  for now < start.ns + ms * 1000000:
    let t = monoNs
    now = t.ns

task tick({n: int}) -> {done: int} [io]:
  for i in 1 .. n:
    let a = monoNs
    {ms: 5} sleepMs
    let b = monoNs
    Seen send slept {ns: b.ns - a.ns}
  return {done: n}

fn main() -> int [io]:
  {ms: 300} busy
  {ms: 300} busy
  let t = {n: 10} tick
  {ms: 5} sleepMs
  if Seen.worst > 150000000:
    return 1
  return t.done
"""
  t.hostRuns "A403: a busy task lets a sleeping one wake", 10

  # A410 (#368): D's `monoNs` overflowed and began again from 0 every
  # 18_446_744_073 ns, so a loop that waited across it never ended. A computer
  # that has been on for longer reads more than that.
  t.src """
import time

fn main() -> int [io]:
  let t = monoNs
  if t.ns > 18446744073:
    return 7
  return 1
"""
  t.hostRuns "A410: the clock does not begin again after 18 seconds", 7

  # A411 (#369): a const that is a record had its fields' type and not its name,
  # which C, D and Odin each stumbled over; and on D no place took a const list.
  # An imported const's stated type was not looked at.
  t.src """
import seq
import shapes

type Row:
  name: str
  nums: Seq[int]

const First: Row = {name: "first", nums: [1, 2]} Row
const Rows: Seq[Row] = [{name: "a", nums: [3]}, First]
const Ns: Seq[int] = [1, 2, 3]

fn total({b: Block}) -> u64:
  return b.hi + b.lo

fn size({r: Seq[int]}) -> int:
  return r.len + r[1]

fn main() -> int:
  var s = Nothing
  s.lo = 5
  var all: Seq[Block] = [Nothing, shapes::Bare, s]
  all[0] = Nothing
  let a = {b: all[1]} total ~int         # 3
  let b = {b: all[2]} total ~int         # 5
  var r = First
  r.nums[0] = 9
  let c = {r: Ns} size                   # 5
  let kept = Rows[1]
  let small: u8 = Small                  # 200
  if a == 3 and b == 5 and c == 5 and First.nums[0] == 1 and kept.nums[1] == 2 and small == 200:
    return r.nums[0]
  return 1
"""
  t.addFile "shapes.tuck", """
public:
  Block Nothing Small Bare

type Block:
  hi: u64
  lo: u64

const Nothing: Block = {hi: 0, lo: 0} Block
const Small: u8 = 200
const Bare = {hi: 1, lo: 2} Block
"""
  t.hostRuns "A411: a const that is a record or a list is one of its type", 9

  # A412 (#371): a `public:` list that names an object is all it takes to use
  # the object: its members were left private on Nim, Odin and D.
  t.src """
import box
fn main() -> int:
  var b = makeBox
  b.bump {by: 4}
  return b.shown
"""
  t.addFile "box.tuck", """
public:
  Box makeBox

object Box:
  n: int

  fn bump({self: Self, by: int}) -> void:
    self.n += by

  fn shown({self: Self}) -> int:
    return self.n

fn hidden() -> int:
  return 3

fn makeBox() -> Box:
  return {n: hidden} Box
"""
  t.hostRuns "A412: a public object's members come with it", 7

  # A413 (#373): an imported object whose member asks for a state was judged
  # again in the importer, which does not know the state's type.
  t.src """
import st2
fn main() -> int:
  var d = {sum: 1} Desk
  d.both {n: 4}
  return d.sum
"""
  t.addFile "st1.tuck", """
type Note:
  | Shut({n: int})
  | Read({n: int})
  transitions:
    Shut -> Read: readIt
fn readIt({d: Note.Shut}) -> Note.Read:
  return {n: d.n} Note.Read
"""
  t.addFile "st2.tuck", """
import st1
object Desk:
  sum: int
  fn take({self: Self, d: Note.Shut}) -> void:
    let r = {d: d} readIt
    self.sum += r.n
  fn both({self: Self, n: int}) -> void:
    let d = {n: n} Note.Shut
    self.take {d: d}
"""
  t.hostRuns "A413: a stated member is judged in its own module", 5

  # A414 (#370, owner ruling 2026-12-26): a field may have the name of an import's
  # fn, or of another type's member. `x.at` reads the field where the type of `x`
  # has one, and calls where it has not. duplicates.nim has what stays refused.
  t.src """
import lib
type Box:
  tag: int
  seal: int
  at: int
  size: int
  loud: int
fn total({b: Box}) -> int:
  return b.tag + b.seal + b.at + b.size + b.loud
fn main() -> int:
  let b = {tag: 1, seal: 2, at: 3, size: 4, loud: 5} Box
  var w = {n: 0} Writer
  w.tag {by: 5}
  let s = {key: 1} seal
  let items: Seq[int] = [7, 8]
  let x = {items: items, i: 1} at
  return {b: b} total + w.n + s + x + size
"""
  t.addFile "lib.tuck", """
import console
object Writer:
  n: int
  fn tag({self: Self, by: int}) -> void:
    self.n += by
fn seal({key: int}) -> int:
  return key + 1
fn at({items: Seq[int], i: int}) -> int:
  return items[i]
fn size() -> int:
  return 9
fn loud({n: int}) -> int [io: console]:
  n echo
  return n
"""
  t.hostRuns "A414: a record's field may be named like an import's fn", 39

  t.src """
import lib
type Shape:
  | Dot({at: int, tag: int})
  | Line({seal: int, loud: int})
object Crate:
  at: int
  seal: int
  fn grow({self: Self}) -> void:
    self.at += 1
    self.seal = self.at + self.seal
actor Own:
  at: int = 1
  tag: int = 2
  on go({seal: int}):
    at += seal
    tag = at
fn area({s: Shape}) -> int:
  match s:
    Dot: return s.at + s.tag
    Line: return s.seal + s.loud
fn plus({at: int, seal: int}) -> int:
  let tag = at + seal
  return tag
fn main() -> int:
  let d = {at: 1, tag: 2} Shape.Dot
  let l = {seal: 3, loud: 4} Shape.Line
  var c = {at: 5, seal: 6} Crate
  c.grow
  return {s: d} area + {s: l} area + c.at + c.seal + {at: 1, seal: 2} plus
"""
  t.addFile "lib.tuck", """
import console
object Writer:
  n: int
  fn tag({self: Self, by: int}) -> void:
    self.n += by
fn seal({key: int}) -> int:
  return key + 1
fn at({items: Seq[int], i: int}) -> int:
  return items[i]
fn size() -> int:
  return 9
fn loud({n: int}) -> int [io: console]:
  n echo
  return n
"""
  t.hostRuns "A414: a variant's, an object's and an actor's too", 31

  t.src """
import lib
import console
import str
type Inner:
  at: int
  loud: int
type Outer:
  inner: Inner
  many: Seq[Inner]
  maybe: Inner?
object Pen:
  used: int
  fn mark({self: Self, by: int}) -> int:
    self.used += by
    return self.used
  fn close({self: Self}) -> int:
    self.used = 0
    return 7
type Page:
  mark: int
  close: int
fn mark2({mark: int, close: int}) -> int:
  return mark * 10 + close
fn sumOf({o: Outer}) -> int:
  var s = 0
  for one in o.many:
    s += one.at + one.loud
  let m = o.maybe
  if m.ok:
    s += m.value.at
  return s + o.inner.at + o.many[0].loud
fn spread({at: int, loud: int}) -> int:
  return at - loud
fn main() -> int [io]:
  var i = {at: 1, loud: 2} Inner
  i ..at {5} ..loud {3}
  i.at += 1
  let o = {inner: i, many: [i, i], maybe: i} Outer
  var p = {used: 1} Pen
  var pg = {mark: 3, close: 4} Page
  let k = p.mark {by: 2}
  pg.mark = k
  pg ..close {9}
  let z = p.close
  let r = i spread
  let q = pg mark2
  let back = {at: i.at, loud: i.loud} Inner
  let anon = {at: 4, seal: 5}
  let t = anon.at + anon.seal
  let same = back == i
  let items: Seq[int] = [3, 4]
  let f = {items: items, i: i.at - 5} at
  {text: ({o: o} sumOf).toStr + " " + k.toStr + " " + z.toStr + " " + r.toStr + " " + q.toStr + " " + t.toStr + " " + same.toStr + " " + f.toStr + " " + p.used.toStr} printLine
  i echo
  return 0
"""
  t.addFile "lib.tuck", """
import console
object Writer:
  n: int
  fn tag({self: Self, by: int}) -> void:
    self.n += by
fn seal({key: int}) -> int:
  return key + 1
fn at({items: Seq[int], i: int}) -> int:
  return items[i]
fn size() -> int:
  return 9
fn loud({n: int}) -> int [io: console]:
  n echo
  return n
"""
  t.hostRuns "A414: read, set, compared and spread, such a field is a field", 0, "33 3 7 3 39 9 true 4 0"

  # A415 (#374): a step that sets a field was renamed like the local of its name.
  t.src """
type P:
  at: int
fn main() -> int:
  var p = {at: 1} P
  let at = 3
  p ..at {at}
  return p.at
"""
  t.hostRuns "A415: `p ..at {at}` sets the field from the local", 3

  # A416 (#372, owner ruling 2026-12-26): a value whose type comes from a module
  # not imported here gives up no field, and the message said it had none. It
  # names the module to import. With two `Point`s, it names the right one.
  t.src """
import p3
import p2
fn main() -> int:
  let s = shape
  return s.p.x
"""
  for (file, text) in {"p1.tuck": """
type Point:
  x: int
""", "p2.tuck": """
type Point:
  y: int
fn far() -> int:
  return 1
""", "p3.tuck": """
import p1
type Shape:
  p: Point
fn shape() -> Shape:
  let p = {x: 3} Point
  return {p: p} Shape
"""}: t.addFile file, text
  t.badCheck "A416: a field of a type that is not imported", "TK-TY58.*`import p1`"

  t.src """
import outer
fn main() -> int:
  var s = shape
  s.pen.move {by: 2}
  return s.pen.used
"""
  t.addFile "inner.tuck", """
type Point:
  x: int
  y: int

object Pen:
  at: Point
  used: int

  fn move({self: Self, by: int}) -> void:
    self.used += by
"""
  t.addFile "outer.tuck", """
import inner
type Shape:
  p: Point
  pen: Pen
fn shape() -> Shape:
  let p = {x: 3, y: 4} Point
  let pen = {at: p, used: 1} Pen
  return {p: p, pen: pen} Shape
"""
  t.badCheck "A416: ...and a member of one", "TK-TY58.*`import inner`"

  # A406 (#363): a counted loop reads its range once, whatever the body does to
  # it. Odin worked the end out on every turn; Nim read a plain name again, past
  # the end the bounds guard had checked.
  t.src """
import seq

fn half({n: int}) -> int:
  "half" echo
  return n /i 2

fn grown({start: int}) -> int:
  var turns = 0
  var n = start
  for j in 0 ..< n:
    n += 1
    turns += 1
  for j in 1 .. n - start:
    n += 1
    turns += 1
  return turns

fn pushed({start: Seq[int]}) -> int:
  var xs = start
  var turns = 0
  for i in 0 ..< {items: xs} count:
    xs = {items: xs, value: i} push
    turns += 1
  for i in 0 ..< xs.len:
    xs = {items: xs, value: i} push
    turns += 1
  return turns

fn main() -> int:
  var total = 0
  for j in 0 .. {n: 6} half:
    total += j
  let xs: Seq[int] = [1, 2, 3]
  var n = 3
  for i in 0 ..< n:
    total += xs[i]
    if n < 2000000:
      n += 1000
  let g = {start: 3} grown
  let p = {start: xs} pushed
  return total * 10 + g + p
"""
  t.hostRuns "A406: a loop's range is read once", 135, r"\A\s*half\s*\z"

  # A417 (#377): a chain's step into a `T?` field stored the plain value, which
  # no backend built; `p.mute = true` wrapped it.
  t.src """
type P:
  mute: bool?
  name: str?
  id: int

fn main() -> int:
  var p = {mute: none, name: none, id: 1} P
  p ..mute {true} ..name {"bob"} ..id {5}
  var rc = p.id
  if p.mute.ok:
    if p.mute.value:
      rc += 10
  if p.name.ok:
    rc += p.name.value.len
  return rc
"""
  t.quietly:
    t.hostRuns "A417: a chain sets an optional field", 18
  t.bugFixed "A417: a chain sets an optional field"

  # A418 (#378): the checker and the emitted code each chose for themselves what
  # `{...} sound` calls beside a local of that name. A slot in scope is called; a
  # value that cannot be called hides nothing.
  t.src """
fnsig Op = {n: int} -> int

fn sound({n: int}) -> int:
  return n * 2

fn twice({sound: int}) -> int:
  return {n: sound} sound

fn thrice({n: int}) -> int:
  return n * 3

fn through({sound: Op, n: int}) -> int:
  return {n: n} sound

fn main() -> int:
  let sound = {n: 2} sound
  var t = 0
  for i in 0 ..< 2:
    t += {n: sound} sound
  let u = {sound: t} twice
  let w = {sound: :thrice, n: u} through
  return w
"""
  t.quietly:
    t.hostRuns "A418: a fn is called beside a value of its name", 96
  t.bugFixed "A418: a fn is called beside a value of its name"
  t.src """
fnsig Named = {name: str} -> int

fn sound({n: int}) -> int:
  return n

fn through({sound: Named}) -> int:
  return {n: 1} sound

fn main() -> int:
  return 0
"""
  t.badCheck "A418: ...and a slot is checked as the slot", "name"

  # A419 (#379, by the ruling on #372): a type of a module that is not imported
  # could be spelled. The check passed and no backend knew the type.
  t.src """
import hall

fn main() -> int:
  let r: Seq[Room] = []
  return r.len
"""
  t.addFile "rooms.tuck", """
type Room:
  id: int
fn size({r: Seq[Room]}) -> int:
  return r.len
"""
  t.addFile "hall.tuck", """
import rooms
fn hall({n: int}) -> int:
  let r: Seq[Room] = []
  return {r: r} size + n
"""
  t.badCheck "A419: a type spelled without its import", "TK-TY58.*`Room`.*`import rooms`"

  # A420 (#381): a one-line body that is a call never freed what its arguments
  # build. It exits 90 on C and Odin when a block is left.
  t.src """
import str

type Got:
  | Opened({text: str})
  | Shut

object Box:
  t: str
  fn put({self: Self, x: str}) -> void:
    self.t = x

fn note({text: str}) -> void:
  if text.len == 0:
    return

fn look({g: Got, name: str}) -> int:
  var b = {t: "q"} Box
  match g:
    Opened: {text: "a " + g.text.len.toStr + name} note
    _: discard
  match g:
    Opened: b.put {x: "a " + g.text.len.toStr + name}
    _: discard
  match g:
    Shut: discard
    _: {text: "b " + name + name.len.toStr} note
  if name.len > 0: {text: "c " + name + name.len.toStr} note
  for i in 0 ..< 2: {text: "d " + name + i.toStr} note
  return b.t.len

fn main() -> int:
  let g = {text: "abc"} Got.Opened
  return {g: g, name: " bob"} look
"""
  t.quietly:
    t.odinTracked "A420: a one-line call frees what it was given", 7
  t.bugFixed "A420: a one-line call frees what it was given"

  # A421 (#380): a `T?` beside a `T` passed the check and built nowhere. They
  # are two types, so the author says which one is meant (ruled 2026-12-27).
  const finds = """
fn find({n: int}) -> int?:
  if n > 5:
    return none
  return n

fn count({v: int?}) -> int:
  if v.ok:
    return v.value
  return 9

"""
  t.src finds & """
fn pick({n: int}) -> int?:
  let a = {n: n} find
  let x = if n > 1: a else: 7
  return x
"""
  t.quietly: t.badCheck "A421: `T?` then `T` in an `if` is refused", "TK-TY59.*\\?int and int"
  t.bugFixed "A421: `T?` then `T` in an `if` is refused"

  t.src finds & """
fn pick({n: int}) -> int?:
  let a = {n: n} find
  let x = if n > 5: 7 else: a
  return x
"""
  t.quietly: t.badCheck "A421: `T` then `T?` in an `if` is refused", "TK-TY59.*let x: \\?int"
  t.bugFixed "A421: `T` then `T?` in an `if` is refused"

  t.src finds & """
fn pick({n: int}) -> int?:
  let a = {n: n} find
  let x = match n:
    | 4 -> 7
    | _ -> a
  return x
"""
  t.quietly: t.badCheck "A421: `T?` beside `T` in a `match` is refused", "TK-TY59.*match"
  t.bugFixed "A421: `T?` beside `T` in a `match` is refused"

  t.src finds & """
fn stated({n: int}) -> int?:
  let a = {n: n} find
  let x: int? = if n > 5: 7 else: a
  return x

fn returned({n: int}) -> int?:
  let a = {n: n} find
  return match n:
    | 4 -> 7
    | _ -> a

fn main() -> int:
  let a = {n: 6} find
  let s = {n: 6} stated
  let r = {n: 3} returned
  return ({v: s} count) * 10 + ({v: r} count) + ({v: a} count)
"""
  t.quietly:
    t.hostRuns "A421: where the type is written, both may stand", 82
  t.bugFixed "A421: where the type is written, both may stand"

  # A422: no `if` inside a payload, as no call is (ruled 2026-12-27).
  for (what, use) in {"a call": "{v: if n > 1: 1 else: 7} count",
                      "a construction": "{v: if n > 1: 1 else: 7} Slot",
                      "a member's payload": "s.add {v: if n > 1: 1 else: 7}"}:
    t.src finds & """
type Slot = {v: int}

object Sum:
  n: int
  fn add({self: Self, v: int}) -> int:
    return self.n + v

fn pick({n: int}) -> int:
  let s = {n: 1} Sum
  let x = """ & use & """

  return n
"""
    t.quietly: t.badCheck "A422: an `if` in " & what & " is refused", "TK-PA21"
    t.bugFixed "A422: an `if` in " & what & " is refused"

  # A423: `err X` as a branch leaves the fn, so the others say what the name is
  # (ruled 2026-12-27). It was refused, or built on Nim alone.
  const fails = """
import str

type Bad:
  | Neg

fn risky({n: int}) -> int! [io, error: Bad]:
  if n < 0:
    return err Bad.Neg
  return n

"""
  t.src fails & """
fn first({n: int}) -> int! [io, error: Bad]:
  let x = if n < 0: err Bad.Neg else: n
  return x + 1

fn last({n: int}) -> int! [io, error: Bad]:
  let x: int = if n > 9: 1 elif n > 0: n else: err Bad.Neg
  return x + 1

fn arms({n: int}) -> int! [io, error: Bad]:
  var x = 0
  x = match n:
    | 4 -> 6
    | _ -> err Bad.Neg
  return x

fn texts({n: int}) -> int! [io, error: Bad]:
  let s = if n < 0: err Bad.Neg else: "a" + n.toStr
  return s.len

fn given({n: int}) -> int! [io, error: Bad]:
  return if n < 0: err Bad.Neg else: n

fn val({r: int!}) -> int:
  if r.ok:
    return r.value
  return 1

fn main() -> int [io]:
  var sum = 0
  for n in [4, 0 - 1]:
    let a = {n: n} first
    let b = {n: n} last
    let c = {n: n} arms
    let d = {n: n} texts
    let e = {n: n} given
    sum += ({r: a} val) + ({r: b} val) + ({r: c} val) + ({r: d} val) + ({r: e} val)
  return sum
"""
  t.quietly: t.hostRuns "A423: a branch that is `err X` leaves the fn", 27
  t.bugFixed "A423: a branch that is `err X` leaves the fn"
  t.quietly: t.odinTracked "A423: ...and frees what it built", 27
  t.bugFixed "A423: ...and frees what it built"

  # A424: a `T!` comes from a fn that can fail (ruled 2026-12-27).
  for (what, body) in {"a plain value": "let x: int! = 5",
                       "a plain branch": "let x: int! = if n < 0: err Bad.Neg else: n",
                       "a plain value, later": "var x: int! = {n: n} risky\n  x = 5"}:
    t.src fails & "fn t({n: int}) -> int! [io, error: Bad]:\n  " & body & "\n  return x\n"
    t.quietly: t.badCheck "A424: " & what & " is no `T!`", "TK-TY60"
    t.bugFixed "A424: " & what & " is no `T!`"
  t.src fails & """
fn main() -> int [io]:
  let x: int! = {n: 4} risky
  if x.ok:
    return x.value
  return 1
"""
  t.quietly: t.hostRuns "A424: the result of a fn that can fail is one", 4
  t.bugFixed "A424: the result of a fn that can fail is one"

  # A425: a `T?` and a `T!` do not stand in for each other (ruled 2026-12-27).
  const slots = """
type Slot:
  v: int?

fn check({r: int!}) -> int:
  if r.ok:
    return r.value
  return 1

"""
  for (what, body) in {"bound as": "let x: int! = o\n  return x",
                       "returned as": "return o",
                       "given as": "let x = {r: o} check\n  return x"}:
    t.src fails & slots & "fn t({o: int?}) -> int! [io, error: Bad]:\n  " & body & "\n"
    t.quietly: t.badCheck "A425: a `T?` " & what & " a `T!` is refused", "not an error"
    t.bugFixed "A425: a `T?` " & what & " a `T!` is refused"
  for (what, body) in {"bound as": "let y: int? = r",
                       "assigned to": "var y: int? = none\n  y = r",
                       "a field that is": "let y = {v: r} Slot",
                       "an item that is": "let y: Seq[int?] = [r]"}:
    t.src fails & slots & "fn t({n: int}) -> int! [io, error: Bad]:\n" &
          "  let r = {n: n} risky\n  " & body & "\n  return r\n"
    t.quietly: t.badCheck "A425: a `T!` " & what & " a `T?` is refused", "error would be lost"
    t.bugFixed "A425: a `T!` " & what & " a `T?` is refused"

  # A426: `err X` leaves the fn, so it is not stored by hand (ruled 2026-12-27).
  for (what, body) in {"bound": "let r = err Bad.Neg",
                       "bound as a `T!`": "let r: int! = err Bad.Neg",
                       "assigned": "var r = {n: n} risky\n  r = err Bad.Neg",
                       "a payload's": "let r = {r: err Bad.Neg} check",
                       "an item": "let r = [err Bad.Neg]"}:
    t.src fails & slots & "fn t({n: int}) -> int! [io, error: Bad]:\n  " & body & "\n  return n\n"
    t.quietly: t.badCheck "A426: an `err` that is " & what & " is refused", "TK-TY61"
    t.bugFixed "A426: an `err` that is " & what & " is refused"
  t.src fails & """
type Far:
  | Big

fn pick({n: int}) -> int! [io, error: Bad | Far]:
  let x = if n < 0: err Bad.Neg elif n > 9: err Far.Big else: n
  return x

fn code({n: int}) -> int [io]:
  let r = {n: n} pick
  if r.ok:
    return r.value
  match r.err:
    | Neg -> return 10
    | Big -> return 20

fn main() -> int [io]:
  let a = {n: 4} code
  let b = {n: 0 - 1} code
  let c = {n: 50} code
  return a + b + c
"""
  t.quietly: t.hostRuns "A426: branches may leave with different errors", 34
  t.bugFixed "A426: branches may leave with different errors"

  # A427 (#383, #384): an `import` was read wherever a declaration is, and
  # only the top level's was loaded: one inside a mixin or a matching `when`
  # did nothing. Ruled 2026-12-27: the imports open the file.
  for (where, before) in {
      "below a const": "const N = 1\nimport seq\n",
      "below `public:`": "public:\n  main\n\nimport seq\n",
      "below `errors`": "errors [policy: strict]\nimport seq\n",
      "in a `when` block": "when TARGET == \"host\":\n  import seq\n",
      "in a mixin": "mixin M:\n  import seq\n",
      "in an object": "object O:\n  import seq\n  n: int\n",
      "in an actor": "actor A:\n  import seq\n  n: int = 0\n",
      "in a fn": "fn f() -> int:\n  import seq\n  return 1\n"}:
    t.src before & "\nfn main() -> int:\n  return 0\n"
    t.quietly: t.badCheck "A427: an import " & where & " is refused", "TK-PA22"
    t.bugFixed "A427: an import " & where & " is refused"

  # A429 (#399): `xs.map {f: :g}` worked out the generics from the receiver
  # alone, while `{items: xs, f: :g} map`, the same call, read every field.
  t.src """import seq str

fnsig Mapper[T, U] = {x: T} -> U
fnsig Combiner[T, A] = {acc: A, x: T} -> A

fn map[T, U]({items: Seq[T], f: Mapper[T, U]}) -> Seq[U]:
  var out: Seq[U] = []
  for x in items:
    let y = {x: x} f
    out ..push {value: y}
  return out

fn reduce[T, A]({items: Seq[T], start: A, combine: Combiner[T, A]}) -> A:
  var acc = start
  for x in items:
    acc = {acc: acc, x: x} combine
  return acc

fn size({x: str}) -> int:
  return x.byteCount

fn twice({x: int}) -> int:
  return x * 2

fn add({acc: int, x: int}) -> int:
  return acc + x

fn total({words: Seq[str]}) -> int:
  let sizes = words.map {f: :size}.map {f: :twice}
  return sizes.reduce {start: 1, combine: :add}

fn main() -> int:
  return {words: ["ab", "cde"]} total
"""
  t.quietly: t.hostRuns "A429: a chain of generic calls through fn references", 11
  t.bugFixed "A429: a chain of generic calls through fn references"

  # A431 (#399): ...and `xs.reversed`, given nothing but its receiver, answered
  # a `Seq[T]`.
  t.src """import seq

fn reversed[T]({items: Seq[T]}) -> Seq[T]:
  var out: Seq[T] = []
  for i in 0 ..< items.len:
    out ..push {value: items[items.len - 1 - i]}
  return out

fn turned({words: Seq[str]}) -> Seq[str]:
  return words.reversed

fn main() -> int:
  let w = {words: ["pear", "fig"]} turned
  let n = [3, 1, 2].reversed
  return if w[0] == "fig": n[0] * 10 + n[2] else: 0
"""
  t.quietly: t.hostRuns "A431: a generic fn given only its receiver", 23
  t.bugFixed "A431: a generic fn given only its receiver"

  # A432 (#401): Odin's removeFile followed a link to see whether it was there,
  # so one that points at nothing could not be removed; and took an empty folder.
  # The names sit beside each backend's binary: the four run at once, from one
  # working folder, and a shared `dangling` made them trip over each other.
  t.src """import fs sys

fn main() -> int [io]:
  let me = exePath
  let dangling = me.path + ".dangling"
  let hollow = me.path + ".hollow"
  let r = {line: "ln -s nowhere '" + dangling + "' && mkdir '" + hollow + "'"} runCommand
  let link = {path: dangling} removeFile
  let folder = {path: hollow} removeFile
  let again = {path: dangling} removeFile
  let tidy = {path: hollow} removeFolder
  if r != 0:
    return 1
  if not link.ok:
    return 2
  if folder.ok:
    return 3
  if not tidy.ok:
    return 4
  if again.ok:
    return 5
  match again.err:
    NotFound: return 40
    _: return 6
"""
  t.quietly: t.hostRuns "A432: removeFile takes a dangling link and no folder", 40
  t.bugFixed "A432: removeFile takes a dangling link and no folder"

  # A433 (#402): a branch ending in the step `xs ..push {...}` counted as giving
  # its receiver, so a plain `if` was refused as one with a side missing.
  t.src """import seq
fn f({n: int}) -> int:
  var xs: Seq[int] = []
  var go = true
  for i in 0 .. n:
    if i == 0:
      go = false
    elif i == 1:
      xs = {items: xs, value: 1} push
    elif i > 2:
      if i > 3:
        xs ..push {value: i}
  return xs.len
fn main() -> int:
  return {n: 5} f
"""
  t.quietly: t.hostRuns "A433: a step ends a branch of a statement `if`", 3
  t.bugFixed "A433: a step ends a branch of a statement `if`"

  # A434 (#397): a record literal given for a `T` that is a named record here.
  t.src """import seq

type Header:
  name: str
  value: str

fn main() -> int:
  var hs: Seq[Header] = []
  hs ..push {value: {name: "a", value: "b"}}
  hs = {items: hs, value: {name: "a", value: "bcd"}} push
  hs = hs.push {value: {name: "a", value: "bcdef"}}
  return hs[0].value.len * 100 + hs[1].value.len * 10 + hs[2].value.len
"""
  t.quietly: t.hostRuns "A434: a record literal for a type parameter", 135
  t.bugFixed "A434: a record literal for a type parameter"

  # A435 (#403): a program's `type K` took the place of a generic's own `K`.
  t.src """type K:
  a: int

type Pair[K, V]:
  first: K
  second: V

fn swapped[K, V]({p: Pair[K, V]}) -> Pair[V, K]:
  let first = p.second
  return {first: first, second: p.first} Pair

fn main() -> int:
  let mine = {a: 5} K
  let p = {first: 30, second: true} Pair
  let q = {p: p} swapped
  return if q.first: q.second + mine.a else: 1
"""
  t.quietly: t.hostRuns "A435: a type parameter is its own, whatever types there are", 35
  t.bugFixed "A435: a type parameter is its own, whatever types there are"

  # A437 (#398): a `match` on `r.err` that gives a value built nowhere on Nim.
  # A438 (#404): a fallible fn was told to remove the `[io]` it must have.
  t.src """
type Bad:
  | Low
  | High

fn pick({n: int}) -> !int [io, error: Bad]:
  if n < 0:
    err Low
  return n

fn why({n: int}) -> int [io]:
  let r = {n: n} pick
  if r.ok:
    return 1
  return match r.err:
    Low: 5
    High: 6

fn main() -> int [io]:
  return {n: -1} why
"""
  t.quietly: t.hostRuns "A437: an error `match` gives a value", 5
  t.bugFixed "A437: an error `match` gives a value"
  t.quietly: t.checkSilent "A438: no word against a fallible fn's [io]", "TK-EF02"
  t.bugFixed "A438: no word against a fallible fn's [io]"

  # A439 (#411): `xs ..push {value: v}` copied the whole Seq each time, where
  # `xs = {items: xs, value: v} push` appends in place. The 200,000 pushes at the
  # end take minutes when it copies.
  t.src """
import console seq str
type Bag:
  items: Seq[int]
  names: Seq[str]
fn grow({xs: Seq[int]}) -> Seq[int]:
  var mine = xs
  mine ..push {value: 100}
  mine ..push {value: mine.len} ..push {value: mine[0]}
  return mine
fn many({n: int}) -> int:
  var big: Seq[int] = []
  for i in 1 .. n:
    big ..push {value: i}
  return big.len
fn main() -> int [io]:
  var xs = [1, 2]
  let before = xs
  xs ..push {value: 3}
  xs ..push {value: xs.len}
  if before.len != 2:
    return 1
  let g = {xs: xs} grow
  if g.len != 7:
    return 2
  if xs.len != 4:
    return 3
  if g[5] != 5 or g[6] != 1:
    return 4
  var b = {items: [], names: []} Bag
  let word = "a" + "b"
  b.items ..push {value: 7}
  b.names ..push {value: word}
  b.names ..push {value: word + "c"}
  if b.names[1] != "abc" or b.names[0] != word or b.items[0] != 7:
    return 5
  if xs[3] != 3:
    return 6
  var grid: Seq[Seq[int]] = []
  grid ..push {value: xs}
  xs ..push {value: 9}
  if grid[0].len != 4:
    return 7
  let m = {n: 200000} many
  if m != 200000:
    return 8
  return 0
"""
  t.quietly: t.hostRuns "A439: `..push` appends in place, and shares nothing", 0
  t.bugFixed "A439: `..push` appends in place, and shares nothing"
  t.quietly: t.odinTracked "A439: ...and leaks nothing", 0
  t.bugFixed "A439: ...and leaks nothing"

  t.finish()
