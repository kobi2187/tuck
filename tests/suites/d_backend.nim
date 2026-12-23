## Unit tests for the D backend, grown one milestone at a time — each
## milestone of the D backend (compiler/codegen/d/) lands with its assertions here.
##
## Three layers, mirroring odin_backend:
##   * emitsD/omitsD — the emitted text says what the backend decided
##     (cheap, runs in --quick).
##   * dmd build + RUN with an exit code, against a hand-written snippet —
##     the decisions actually compute (a compile-only check cannot see a
##     wrong value; exit codes can).
##   * the example sweep at the bottom of `run*` — every gated example in
##     examples/ builds under --dlang, and the ones with a known exit code
##     (mirroring odin_backend's odinCompile/odinRun) must run it. This is
##     what turns "43 of 44 examples compile" from a one-off, hand-run sweep
##     recorded in a ledger into a permanent regression a red assertion
##     would catch. No staging step is needed here, unlike Odin's: `tuck c
##     --dlang -o:DIR` already copies tuck_coro.d/tuck_rt.d/minicoro.a into
##     DIR itself, so dmd just needs `-i -IDIR`.
##
## Skips with a notice when dmd is absent, unless TUCK_REQUIRE_D=1.

import std/[os, strutils]
import ../harness

proc runsD(t: var T, name: string, want: int, dmdExe: string) =
  ## Build the current snippet's emitted D with dmd and run it, asserting
  ## the exit code. Chained through the pool: emit -> dmd build -> run.
  let e = t.needD()
  let dir = t.curDir / "dlang"
  # minicoro.a rides along: tuck_rt re-exports the coroutine engine, so
  # every emitted program references its extern(C) symbols even when it
  # spawns nothing. `tuck c --dlang` already copies the archive beside the
  # emitted .d, so this just hands it to the linker.
  let b = t.needCmdAfter(@[dmdExe, "-i", "-I" & dir, dir / "t.d",
                           dir / "minicoro.a", "-of=" & dir / "prog"],
                         e, proc (dir: string) = discard, dir)
  let r = t.needCmdAfter(@[dir / "prog"], b,
                         proc (dir: string) = discard, dir)
  if t.phase == pCollect: return
  if t.skippedCmd(r): t.skip name; return
  let (brc, bout) = t.resultOf(b)
  if brc != 0:
    t.no name, "dmd build failed: " & bout.strip().splitLines()[^1]
    return
  let (rc, output) = t.resultOf(r)
  if rc == want: t.ok name
  else: t.no name, "exit " & $rc & ", want " & $want & ": " & output.strip()

proc runsDWith(t: var T, name: string, want: int, dmdExe: string,
               flags: seq[string], tag: string) =
  ## Like runsD, but with extra dmd flags — so a build MODE can be asserted,
  ## not just the source. The binary is named per tag so two modes of one
  ## snippet do not overwrite each other.
  let e = t.needD()
  let dir = t.curDir / "dlang"
  let bin = dir / ("prog_" & tag)
  let b = t.needCmdAfter(@[dmdExe, "-i", "-I" & dir] & flags &
                         @[dir / "t.d", dir / "minicoro.a", "-of=" & bin],
                         e, proc (dir: string) = discard, dir)
  let r = t.needCmdAfter(@[bin], b, proc (dir: string) = discard, dir)
  if t.phase == pCollect: return
  if t.skippedCmd(r): t.skip name; return
  let (brc, bout) = t.resultOf(b)
  if brc != 0:
    t.no name, "dmd build failed: " & bout.strip().splitLines()[^1]
    return
  let (rc, _) = t.resultOf(r)
  if rc == want: t.ok name
  else: t.no name, "exit " & $rc & ", want " & $want

proc runsDRepeatedly(t: var T, name: string, want: int, dmdExe: string,
                     times: int) =
  ## Like runsD, but runs the one binary `times` times and wants the exit
  ## code EVERY time. For a race: a single run of a program that failed
  ## about half the time is a coin flip, and a green coin flip proves
  ## nothing. Stops at the first wrong exit and names the run.
  let e = t.needD()
  let dir = t.curDir / "dlang"
  let b = t.needCmdAfter(@[dmdExe, "-i", "-I" & dir, dir / "t.d",
                           dir / "minicoro.a", "-of=" & dir / "prog"],
                         e, proc (dir: string) = discard, dir)
  let loop = "for i in $(seq " & $times & "); do timeout 10 \"$0\"; " &
             "rc=$?; [ $rc -eq " & $want & " ] || " &
             "{ echo \"run $i exited $rc\"; exit 1; }; done"
  let r = t.needCmdAfter(@["sh", "-c", loop, dir / "prog"], b,
                         proc (dir: string) = discard, dir)
  if t.phase == pCollect: return
  if t.skippedCmd(r): t.skip name; return
  let (brc, bout) = t.resultOf(b)
  if brc != 0:
    t.no name, "dmd build failed: " & bout.strip().splitLines()[^1]
    return
  let (rc, output) = t.resultOf(r)
  if rc == 0: t.ok name
  else: t.no name, output.strip()

proc run*(t: var T) =
  ## Registers the D backend's assertions, milestone by milestone: emitted text
  ## for each construct and the programs that must build and run under dmd.
  let dmdExe = findDmd()
  if dmdExe.len == 0:
    if t.phase != pReport: return
    if getEnv("TUCK_REQUIRE_D") == "1":
      echo "FAIL: dmd not found and TUCK_REQUIRE_D=1"
      t.failed.inc
      return
    echo "SKIP D backend check: dmd not found (set TUCK_REQUIRE_D=1 to require it)."
    echo "d_backend.sh: 0 passed, 0 failed"
    return

  # --- Milestone 1: plumbing ---------------------------------------------
  t.src """
import console

fn main() -> int:
  {text: "hello from tuck"} printLine
  return 7
"""
  t.emitsD "M1: entry module carries a valid D module header", "module t;"
  t.emitsD "M1: cross-module call is qualified through the import alias",
           r"console\.printLine\(""hello from tuck""\)"
  t.emitsD "M1: value-returning fn main IS the exit code, via native int main",
           r"int main\(string\[\] args\) \{"
  t.emitsD "M1: the entry point hands the command line to the runtime",
           r"rt\.tuckSetArgs\(args\);"
  t.emitsD "M1: Tuck int maps to 64-bit long, never D's 32-bit int",
           r"long tuckˑfnˑmain\(\)"
  t.runsD "M1: hello world builds with dmd and exits 7", 7, dmdExe
  t.frozenD "M1: hello world's full emitted D is stable"

  # --- Milestone 2: statements & scalars ---------------------------------
  # T6-T9: declarations, arithmetic, control flow, ranges. The program's
  # exit code is a sum every construct contributes to — a wrong branch, a
  # wrong range bound or 32-bit wrap moves it.
  t.src """
fn main() -> int:
  var acc = 0
  for i in 1 ..< 11:
    acc = acc + i
  let d = 55 /i 5
  let m = 55 % 7
  let neg = 0 - 3
  var w = 0
  for w < 4:
    w = w + 1
  var skipped = 0
  for i in 0 .. 4:
    if i == 2:
      continue
    skipped = skipped + 1
  return acc + d + m + neg + w + skipped
"""
  t.emitsD "M2: first assignment declares with the checker's 64-bit type",
           "long tuckˑvˑacc = 0L;"
  t.emitsD "M2: exclusive range is D's native exclusive foreach",
           r"foreach \(tuckˑvˑi; 1L \.\. 11L\)"
  t.emitsD "M2: inclusive range widens the upper bound by one",
           r"foreach \(tuckˑvˑi; 0L \.\. 4L \+ 1\)"
  t.emitsD "M2: while-form for emits a native while", r"while \(\(tuckˑvˑw < 4L\)\)"
  t.runsD "M2: control flow and arithmetic compute 77", 77, dmdExe

  # T10 + leftovers: strings, loop:, value-if, list iteration, echo.
  t.src """
import console
import seq

fn main() -> int:
  var s = "ab"
  s = s + "cd"
  {text: s} printLine
  let n = s.len
  var c = 0
  loop:
    c = c + 1
    if c == 3:
      break
  let pick = if c == 3: 10 else: 20
  let xs = [5, 6, 7]
  var total = 0
  for x in xs:
    total = total + x
  var idxSum = 0
  for i, x in xs:
    idxSum = idxSum + i
  total echo
  return n + c + pick + total + idxSum
"""
  # `s = s + v` grows in place — `rt.tuckStrAppend`, which frees the block a
  # growth moves from — and is not a fresh concatenation. The assertion's
  # point was always "no tuckConcat here"; it is also amortised, where
  # `s = (s ~ v)` rebuilt the whole string every time. The non-self form
  # still emits `~`, which `generics` pins from the other side.
  t.emitsD "M2: string + is D's native append, no runtime call",
           r"rt\.tuckStrAppend\(tuckˑvˑs, ""cd""\)"
  t.emitsD "M2: len is D's native length, cast back to Tuck's signed int",
           r"cast\(long\) tuckˑvˑs\.length"
  t.emitsD "M2: value-position if is D's native ternary",
           r"\(\(tuckˑvˑc == 3L\) \? 10L : 20L\)"
  t.emitsD "M2: index+value loop is D's native two-variable foreach",
           r"foreach \(tuckˑvˑi, tuckˑvˑx; tuckˑvˑxs\)"
  t.emitsD "M2: echo maps to writeln", r"writeln\(tuckˑvˑtotal\)"
  t.omitsD "M2: nothing reaches for a runtime concat helper", "tuckConcat"
  t.runsD "M2: strings, loop and lists compute 38", 38, dmdExe

  # --- Milestone 3: records, calls, objects, aliasing --------------------
  # T11/T15: record shapes hoist as named TRec structs; pending stubs are
  # function templates returning the zero value.
  t.src """
errors [policy: continue]:
  on unhandled({code: u32, site: str}):
    ...

pending:
  fn fetch({url: str}) -> {hits: int, title: str}

fn main() -> int:
  let page = {url: "x"} fetch
  return page.hits
"""
  # Parameterised by its field types, so one template serves the generic
  # shape (`{rest: Seq[T], value: T}`) and every substituted one alike —
  # they used to hash to two different structs for one Tuck type.
  t.emitsD "M3: record shape hoists as a TRec template",
           r"struct TRec_hits_title\(T_hits, T_title\) \{"
  t.emitsD "M3: pending stub is a function template",
           r"tuckˑfnˑfetch\(T0\)\(T0 p0\) \{"
  t.emitsD "M3: pending stub announces itself through the runtime",
           r"tuckPending\(""fetch"""
  t.emitsD "M3: pending stub returns the zero value",
           r"return typeof\(return\)\.init;"
  t.runsD "M3: pending walking skeleton runs and returns the stub zero",
          0, dmdExe

  # T16: object member fns are qualified free procs; `self` is a D ref —
  # the mutation must reach the caller's var (1 then 2, not 1 then 1).
  t.src """
object Counter:
  total: int
  step: int

  fn bump({self: Counter}) -> int:
    self ..total {self.total + self.step}
    return self.total

fn main() -> int:
  var c = {total: 0, step: 3} Counter
  let r1 = {self: c} bump
  let r2 = {self: c} bump
  return c.total + r2 - r1
"""
  t.emitsD "M3: object emits a plain struct",
           r"struct tuckˑobjectˑCounter \{"
  t.emitsD "M3: member fn is a qualified free proc with ref self",
           r"long tuckˑobjectˑCounterˑbump\(ref tuckˑobjectˑCounter self\)"
  t.emitsD "M3: record construction is a named-argument struct literal",
           r"tuckˑobjectˑCounter\(total: 0L, step: 3L\)"
  t.runsD "M3: self mutation persists across calls (6+6-3)", 9, dmdExe

  # T17: Tuck Seq assignment copies; a bare D slice assignment would alias.
  t.src """
import seq

fn firstOf({items: Seq[int]}) -> int:
  return items[0]

fn main() -> int:
  var a = [7, 8, 9]
  var b = a
  b[0] = 50
  let x = a firstOf
  return x + a[0] + b[0]
"""
  t.emitsD "M3: Seq assignment restores value semantics with .dup",
           r"long\[\] tuckˑvˑb = rt\.tuckDupSeq\(tuckˑvˑa\);"
  t.runsD "M3: writing b never writes a (7+7+50)", 64, dmdExe

  # --- Milestone 4: sum types and match ----------------------------------
  # T18/T19, scoped to PAYLOAD-FREE sums: payload-carrying ones do not work
  # end to end in the Nim or Odin backends either (ledger DISCOVERIES), so
  # the authority has to be fixed before a third backend can follow it.
  t.src """
type Color:
  | Red
  | Green
  | Blue

fn rank({c: Color}) -> int:
  match c:
    Red: return 1
    Green: return 2
    Blue: return 3

fn main() -> int:
  let x = Color.Green
  let y = Color.Blue
  return ({c: x} rank) * 10 + ({c: y} rank)
"""
  t.emitsD "M4: a payload-free sum is a plain D enum",
           r"enum tuckˑtypeˑColor \{ Red, Green, Blue \}"
  t.emitsD "M4: match is a final switch — D re-checks the arms are exhaustive",
           r"final switch \(c\) \{"
  t.emitsD "M4: a bare tag qualifies to its enum, which D requires",
           r"case tuckˑtypeˑColor\.Red:"
  t.runsD "M4: match dispatches to the right arm (2*10+3)", 23, dmdExe

  # A match in VALUE position: D has no switch-expression, so the arms go
  # into an immediately-called lambda — which keeps the exhaustiveness check
  # that Odin's chained-ternary lowering loses.
  t.src """
type Color:
  | Red
  | Green
  | Blue

fn main() -> int:
  let c = Color.Green
  let code = match c:
    Red: 1
    Green: 2
    Blue: 3
  return code
"""
  t.emitsD "M4: value-position match keeps the exhaustive switch in a lambda",
           r"\(\(\) \{ final switch \(tuckˑvˑc\) \{"
  t.omitsD "M4: no chained ternary for a value match", r"\? 1 :"
  t.runsD "M4: value-position match yields the arm's value", 2, dmdExe

  # --- T20: !T / ?T as a value carrier -----------------------------------
  # Deliberately NOT D exceptions: Tuck's raise returns a value and .ok
  # inspects a status, where an exception unwinds non-locally. Same three
  # fields as tuck_rt.nim and tuck_rt.odin, same FNV error codes.
  t.src """
fn half({n: int}) -> !int [io]:
  if n % 2 != 0:
    return Error.odd
  return n /i 2

fn main() -> int [io]:
  let a = {n: 20} half
  let b = {n: 7} half
  if a.ok:
    if b.ok:
      return 1
    return a.value
  return 99
"""
  t.emitsD "T20: a fallible fn returns the carrier, not a bare value",
           r"rt\.TuckResult!\(long\) tuckˑfnˑhalf\(long n\)"
  t.emitsD "T20: raise RETURNS an error value, carrying a compile-folded code",
           r"return rt\.terr!\(long\)\(0x[0-9A-F]{8} /\* odd \*/\)"
  t.emitsD "T20: a value return wraps in tok", r"return rt\.tok\(rt\.tuckDivI!\(long\)\(n, 2L, ""int""\)\);"
  t.emitsD "T20: .ok is a status test", r"a\.status == rt\.TuckStatus\.Ok"
  t.omitsD "T20: no exceptions anywhere near the error path", r"\bthrow\b"
  t.runsD "T20: the ok branch reads .value, the err branch does not", 10, dmdExe

  # A record payload and !void — the two shapes that need the runtime's own
  # types (a hoisted TRec, and TuckUnit for a result with nothing to carry).
  t.src """
fn readPort({port: int}) -> !{value: int} [io]:
  if port > 3:
    return Error.badPort
  return {value: 42}

fn touch({n: int}) -> !void [io]:
  if n < 0:
    return Error.negative
  return

fn main() -> int [io]:
  let good = {port: 1} readPort
  let bad = {port: 9} readPort
  let t = {n: 5} touch
  var acc = 0
  if good.ok:
    acc = acc + good.value.value
  if bad.ok:
    acc = acc + 1000
  if t.ok:
    acc = acc + 3
  return acc
"""
  t.emitsD "T20: a record payload rides in the carrier",
           r"rt\.TuckResult!\(TRec_value!\(long\)\) tuckˑfnˑreadPort"
  t.emitsD "T20: !void carries the unit struct, which D has no builtin for",
           r"rt\.TuckResult!\(rt\.TuckUnit\) tuckˑfnˑtouch"
  t.emitsD "T20: a bare return in a fallible fn still wraps",
           r"return rt\.tokVoid\(\);"
  t.runsD "T20: err results never take the ok branch (42+3)", 45, dmdExe

  # --- T22: invariants, on by default and opt-out only -------------------
  # ROADMAP 2026-08-25 ruling 5: invariants stay in a RELEASE build unless
  # the user asks to strip them. The Nim backend hardcodes
  # `when not defined(release)` and cannot honour that; this backend is
  # written to the ruling, and these assertions are what keep it honest.
  t.src """
type Temperature:
  celsius: f32
  invariant:
    celsius >= -273.15

fn main() -> int:
  let ok = {celsius: 20.0} Temperature
  return 0
"""
  t.emitsD "T22: the guard is opt-OUT, not release-stripped",
           r"version \(tuckNoInvariants\) \{\} else"
  t.emitsD "T22: a field in an invariant is reached through self",
           r"self\.celsius >= -273\.15"
  t.emitsD "T22: construction validates before the value flows on",
           r"__validated_tuckˑtypeˑTemperature\(tuckˑtypeˑTemperature\(celsius: 20\.0\)\)"
  t.omitsD "T22: not assert — dmd's -release strips those, undoing the ruling",
           r"assert\("
  t.runsD "T22: a satisfied invariant costs nothing observable", 0, dmdExe

  t.src """
type Temperature:
  celsius: f32
  invariant:
    celsius >= -273.15

fn main() -> int:
  let bad = {celsius: -300.0} Temperature
  return 0
"""
  # Exit 1, as on Nim and Odin (#43; it was 134, SIGABRT). The point is that
  # it is NOT 0 in either build: a violated invariant stops at the site.
  t.runsD "T22: a violated invariant stops in a normal build", 1, dmdExe
  t.runsDWith "T22: and STILL stops under -O -release (the ruling's teeth)",
              1, dmdExe, @["-O", "-release"], "rel"
  t.runsDWith "T22: stripped only when the user explicitly opts out",
              0, dmdExe, @["-version=tuckNoInvariants"], "off"

  # --- T24 (part): saturating, const, static assert ----------------------
  t.src """
type SafeRPM = u16 [saturating]

fn main() -> int:
  let over = 70000 SafeRPM
  let ok = 1200 SafeRPM
  if over == 65535 SafeRPM:
    return (ok ^int) /i 100
  return 1
"""
  t.emitsD "T24: a saturating ctor clamps through the runtime, widened first",
           r"rt\.tuckSat!\(ushort\)\(cast\(ulong\)\(70000L\)\)"
  t.runsD "T24: 70000 CLAMPS to 65535 rather than wrapping to 4464",
          12, dmdExe

  t.src """
const LIMIT = 8

static_assert LIMIT == 8

fn main() -> int:
  return LIMIT
"""
  t.emitsD "T24: a literal const is a D compile-time enum",
           r"enum tuckˑconstˑLIMIT = 8L;"
  t.emitsD "T24: static assert is checked by D at compile time, natively",
           r"static assert\("
  t.runsD "T24: the const reads back as its value", 8, dmdExe

  # --- fnsig: a callback slot is a bare function pointer -----------------
  t.src """
fnsig Adder = {a: int, b: int} -> int

type Calc = {add: Adder}

fn plus({a: int, b: int}) -> int:
  return a + b

fn main() -> int:
  let c = {add: :plus} Calc
  return {a: 40, b: 2} c.add
"""
  t.emitsD "fnsig: a named signature is a D function pointer, not a delegate",
           r"alias tuckˑfnsigˑAdder = long function\(long a, long b\);"
  t.emitsD "fnsig: a fn used as a VALUE takes & — a bare name would call it",
           r"add: &tuckˑfnˑplus"
  t.runsD "fnsig: calling through the slot runs the referenced fn", 42, dmdExe

  # --- the per-backend lowering seam -------------------------------------
  # `.dup` is decided by the ownership rules (a tree pass), not by the emitter. The
  # assertion is the same either way — which is the point: the seam moved
  # the reasoning without changing the meaning.
  t.src """
import seq

fn main() -> int:
  var a = [7, 8, 9]
  var b = a
  b[0] = 50
  return a[0] + b[0]
"""
  t.emitsD "seam: lowering marks the Seq copy, the emitter only prints it",
           r"long\[\] tuckˑvˑb = rt\.tuckDupSeq\(tuckˑvˑa\);"
  t.omitsD "seam: a fresh list literal owns its storage and needs no copy",
           r"= rt\.tuckDupSeq\(rt\.tuckSeqOf\(\[7, 8, 9\]\)\)"
  t.runsD "seam: writing b still never writes a (7+50)", 57, dmdExe

  # A D struct copies field-for-field, so a Seq-typed FIELD's copy is only
  # the slice header — the SAME aliasing hazard as a bare Seq assignment,
  # one level down. Found by direct probe (no example exercised this):
  # `b = a` on a record with a Seq field let `b.items[0] = 999` also write
  # through `a.items[0]`.
  t.src """
import seq

type Bag:
  tag: int
  items: Seq[int]

fn main() -> int:
  var a = {tag: 1, items: [10, 20, 30]} Bag
  var b = a
  b.items[0] = 999
  return a.items[0]
"""
  t.emitsD "seam: a record holding a Seq is copied deeply, not just its header",
           r"tuckˑtypeˑBag tuckˑvˑb = rt\.tuckCopy\(tuckˑvˑa\);"
  t.runsD "seam: writing b.items never writes a.items (still 10)", 10, dmdExe

  # --- decision tables (spec 6.1) ----------------------------------------
  # Lowered before any backend sees it (lowering_decisions), so D prints an
  # ordinary switch; only the ordinal's spelling (a cast) is D's. Enumerable
  # columns collapse to one switch over a packed key.
  t.src """
type Priority:
  | low
  | high

type Action:
  | drop
  | send

decision route({p: Priority, rush: bool}) -> Action:
  | low   false -> drop
  | low   true  -> send
  | high  _     -> send

fn main() -> int:
  let a = {p: Priority.low, rush: false} route
  if a == Action.drop:
    return 3
  return 1
"""
  t.emitsD "decision: enumerable columns collapse to one packed-key switch",
           r"switch \(\(\(cast\(long\)\(p\) \* 2L\) \+ cast\(long\)\(rush\)\)\)"
  t.emitsD "decision: a packed key is an int, so the last group is default",
           r"default:\s+return "
  t.runsD "decision: the table picks the first matching row", 3, dmdExe

  # --- C FFI (spec: extern [c, header: ...]) -----------------------------
  # THREE kinds of extern share the keyword and are not interchangeable:
  # runtime (tuck_rt forwarder), C FFI (a real symbol), and shim
  # (`impl: <backend> "module"`). These assertions cover the second.
  t.src """
extern [c, header: "math.h", lib: "m"]:
  type CPoint = {x: i32, y: i32}
  type CMode = {MODE_A = 3, MODE_B = 7}
  fn hypot({x: f64, y: f64}) -> f64

fn main() -> int:
  return 0
"""
  t.emitsD "ffi: a C fn is a native extern(C) declaration, no header needed",
           r"extern \(C\) double hypot\(double x, double y\);"
  t.emitsD "ffi: a system library links through pragma(lib)",
           r"pragma\(lib, ""m""\);"
  t.emitsD "ffi: a C struct is declared field-for-field with the C ABI",
           r"extern \(C\) struct CPoint \{"
  t.emitsD "ffi: a C enum keeps its explicit values",
           r"extern \(C\) enum CMode \{ MODE_A = 3, MODE_B = 7 \}"
  t.runsD "ffi: a program binding libm builds and runs", 0, dmdExe

  # The third kind: `impl: <backend> "module"` — bodies live in a
  # hand-written module per backend, not tuck_rt and not a real C header.
  # Emit-only (no runsD): a real end-to-end build+run of this shape is
  # 34-ffi-cstring, in the example sweep below.
  t.src """
extern [impl: d "./shim/whatever"]:
  fn zlibVersion() -> str

fn main() -> int:
  return 0
"""
  t.emitsD "ffi: an impl: d shim imports the aliased module by bare name",
           r"import whatever;"
  t.emitsD "ffi: ...and the forwarder calls into it, not the runtime",
           r"return whatever\.zlibVersion\(\);"

  # An opaque handle: `type H = {}` is a typedef with no definition, so its
  # size is unknown and it can only be held as a pointer.
  t.src """
extern [c, header: "stdio.h"]:
  type CFile = {}

fn main() -> int:
  return 0
"""
  t.emitsD "ffi: a fieldless C type is an incomplete struct plus a pointer",
           r"struct CFileObj;\nalias CFile = CFileObj\*;"

  # --- tasks on the shared minicoro engine (spec 9.2) --------------------
  # Calling a task schedules a coroutine; binding its result awaits it. At
  # the source level that reads as an ordinary call — the effect marker IS
  # the async annotation, there is no await keyword.
  t.src """
fn stepIo({n: int}) -> {v: int} [io]:
  return {v: n}

task compute({base: int}) -> {r: int} [io]:
  let a = {n: base} stepIo
  let b = {n: base} stepIo
  return {r: a.v + b.v}

fn main() -> int:
  let res = {base: 21} compute
  return res.r
"""
  if stacklessRun():   # the task is a frame, its result a slot main awaits
    t.emitsD "task: a result-bound call spawns into a slot and awaits it",
             r"rt\.tuckSlReady\(&TuckNewˑtuckˑtaskˑcompute\(&tuckSlot\d+F, &tuckSlot\d+, null, 21L\)"
    t.emitsD "task: the await reads back through the slot",
             r"= rt\.tuckSlAwaitMain\(&tuckSlot\d+\);"
  else:
    t.emitsD "task: a result-bound call spawns into a slot and awaits it",
             r"rt\.spawnResult\(tuckSlot\d+, &tuckˑtaskˑcompute, 21L\)"
    t.emitsD "task: the await reads back through the slot",
             r"= rt\.awaitResult\(tuckSlot\d+\);"
  t.emitsD "task: a program with tasks boots the scheduler",
           r"rt\.tuckAsyncInit\(\);"
  t.emitsD "task: and drives it after main, so spawned work finishes",
           r"rt\.tuckRun\(\);"
  t.runsD "task: schedule + await computes 42 through a real coroutine",
          42, dmdExe

  # --- pools, registers, error policy ------------------------------------
  t.src """
pool Buffers = Array[8, u8] [count: 2]

fn main() -> int:
  let b = Buffers.acquire
  if b.ok:
    return 3
  return 1
"""
  t.emitsD "pool: one module-level instance of a fixed-count pool",
           r"__gshared rt\.ObjectPool!\(ubyte\[8\], 2\) tuckˑpoolˑBuffers;"
  t.emitsD "pool: acquire reaches the runtime intrinsic",
           r"rt\.tuckPoolAcquire\(tuckˑpoolˑBuffers\)"
  t.runsD "pool: acquire yields a slot while any is free", 3, dmdExe

  t.src """
register RCC_CR at 0x40021000:
  HSION:   bit 0
  HSITRIM: bits 3..7

fn main() -> int:
  return 0
"""
  t.emitsD "register: a typed pointer at the MMIO address",
           r"__gshared uint\* tuckˑregisterˑRCC_CR = cast\(uint\*\)\(0x40021000\);"
  t.emitsD "register: a single bit reads as a bool",
           r"bool tuckˑregisterˑRCC_CR_HSION_get\(\)"
  t.emitsD "register: a range gets a width and a mask",
           r"enum uint tuckˑregisterˑRCC_CR_HSITRIM_MASK"

  # Error policy (spec 4.9). MOSTLY STATIC: `strict` is a compile error
  # listing every unhandled site, so a strict program reaches codegen with
  # no drop sites at all, and the SHORTCUTS report is the checker's. What
  # codegen owns is the handler and the call to it — `continue` carries on
  # past the drop, `exit` stops after the handler has run.
  t.src """
errors [policy: continue]:
  on unhandled({code: u32, site: str}):
    ...

fn readSensor({port: u8}) -> !{value: u16} [io]:
  if port > 3:
    return Error.badPort
  return {value: 42}

fn main() -> int [io]:
  {port: 9} readSensor
  return 7
"""
  t.emitsD "errors: the global handler is an ordinary fn",
           r"void tuck_unhandled\(uint code, string site\)"
  t.emitsD "errors: a dropped result is captured, tested and routed",
           r"if \(tuckDrop\d+\.status != rt\.TuckStatus\.Ok\) \{ tuck_unhandled"
  t.omitsD "errors: continue fabricates no value — it just carries on",
           r"rt\.exit\(1\);"
  t.runsD "errors: continue runs the handler and reaches the next statement",
          7, dmdExe

  # --- interfaces: a copying tagged variant, NOT a vtable (spec 5.3) -----
  # Verified against both reference backends before implementing, in
  # scratchpad/iface-playground: Nim and Odin both return 12 on this
  # program, and the D backend had to match rather than merely compile.
  t.src """
interface Animal:
  fn noise({self: Self}) -> int

object Dog:
  satisfies Animal
  volume: int

  fn noise({self: Dog}) -> int:
    return self.volume

object Cat:
  satisfies Animal
  volume: int

  fn noise({self: Cat}) -> int:
    return self.volume * 100

fn hear({a: Animal}) -> int:
  return a.noise

fn report({d: Dog, c: Cat}) -> int:
  var dd = d
  let n1 = {a: dd} hear
  dd ..volume {9}
  let n2 = {a: dd} hear
  let n3 = {a: c} hear
  return n1 + n2

fn main() -> int:
  let d = {volume: 3} Dog
  let c = {volume: 5} Cat
  return {d: d, c: c} report
"""
  t.emitsD "iface: the variant carries a tag plus one field per satisfier",
           r"struct Animal \{\n    AnimalTag tag;"
  t.emitsD "iface: a wrap copies the concrete value in, tag and all",
           r"Animal\(AnimalTag\.Animal_is_tuckˑobjectˑDog, tuckˑobjectˑDogVal: tuckˑvˑdd\)"
  t.omitsD "iface: no thunk per (type, member) — the spec's own claim",
           r"Animal_tuckˑobjectˑDogˑnoise"
  t.runsD "iface: wrap copies (3), a later wrap sees 9, so 3+9=12",
          12, dmdExe

  # --- an inline sum in a field, and a member that declares no params ----
  # Two gaps that met in one program. `{Red, Yellow, Green}` is a sum with
  # no declaration, so it hoists to <Owner><Field>Kind — the same name the
  # Nim and Odin backends give it — and its tags must be qualified, since
  # a D enum member does not leak into module scope.
  #
  # `advance` declares no parameters at all. `self` is supplied by
  # lowering.normalizeSelf now, not by each backend for itself; before that
  # this emitted a fn taking nothing whose body still said `self`.
  t.src """
object Light:
  state: {Red, Yellow, Green}

  fn advance() -> int:
    return match self.state:
      Red:    1
      Green:  2
      Yellow: 3

fn main() -> int:
  let l = {state: Green} Light
  return l.advance
"""
  t.emitsD "inline sum: hoisted under <Owner><Field>Kind",
           r"enum tuckˑobjectˑLightStateKind \{ Red, Yellow, Green \}"
  t.emitsD "inline sum: a tag is qualified — D enum members do not leak",
           r"case tuckˑobjectˑLightStateKind\.Green:"
  # By value: `advance` only reads its object (typecheck.checkSelfWrites).
  t.emitsD "member with no declared params still takes self",
           r"tuckˑobjectˑLightˑadvance\(tuckˑobjectˑLight self\)"
  t.runsD "inline sum: state Green selects the second arm", 2, dmdExe

  # --- bake: a fn-typed slot is a FUNCTION POINTER, not a delegate -------
  # bake is fully lowered before codegen — what arrives is plain record
  # construction, so the only D-specific question is how to spell the type.
  # `function` and `delegate` are distinct types in D and what fills the
  # slot is a top-level fn with no captured environment. Nim's {.closure.}
  # and Odin's `proc` both accept a plain proc, so neither backend had to
  # make this choice.
  t.src """
fnsig BinOp = {a: int, b: int} -> int

type Ctx = {a: int, b: int, op: BinOp}

fn plus({a: int, b: int}) -> int:
  return a + b

fn applyOperation({a: int, b: int, op: BinOp}) -> int:
  op.invoke {a, b}

fn main() -> int:
  let x = {a: 5, b: 10} Ctx
  let withOp = x bake {op: :plus}
  let smaller = withOp bake {b: 2}
  return smaller applyOperation
"""
  t.emitsD "fnsig: a function pointer, spelled with an alias",
           r"alias tuckˑfnsigˑBinOp = long function\(long a, long b\)"
  t.emitsD "fnsig: filling the slot takes the fn's address",
           r"op: &tuckˑfnˑplus"
  t.omitsD "fnsig: never a delegate — nothing here captures",
           r"delegate"
  t.runsD "bake: op=:plus then b=2, so 5+2", 7, dmdExe

  # --- composition: `+ Type` merges FIELDS, `+ Mixin` merges FNS ---------
  # Two different meanings for one `+` (spec §4.5, set union). Both are
  # materialised by lowering.composeObject now, so all three backends see a
  # plain object — before that each backend that had thought to do it kept
  # its own copy of the walk, and D, having none, could not compose at all.
  #
  # `crank` also chains: a `..` step emits as STATEMENTS, and statements
  # sequence rather than nest, so a chain feeding a later call runs into a
  # temp first (genDCallOnChain).
  t.src """
type AudioPlayer:
  volume: int

mixin BulkOps:
  fn bump(self, {by: int}) -> int:
    return by * 2

fn louder({self: Deck, step: int}) -> Deck:
  self

fn main() -> int:
  var d = {volume: 7} Deck
  return d.volume

object Deck:
  + AudioPlayer
  + BulkOps

  fn crank({step: int}) -> int:
    self ..louder {step}
    return self.volume
"""
  t.emitsD "compose: a composed type's field lands flat on the object",
           r"struct tuckˑobjectˑDeck \{\n    long volume;"
  t.emitsD "compose: a mixin fn materialises as a member of the object",
           r"tuckˑobjectˑDeckˑbump\(tuckˑobjectˑDeck self"   # reads: by value
  t.omitsD "compose: never embedded as a nested field",
           r"tuckˑtypeˑAudioPlayer audioPlayer"
  t.emitsD "chain: a standalone step writes back through the base",
           r"self = tuckˑfnˑlouder\(self, step\);"
  t.runsD "compose: the merged field is readable as the object's own", 7,
          dmdExe

  # A chain whose result IS consumed cannot write back through the base —
  # `report(self = louder(self, step))` is an assignment in an argument slot,
  # which none of the three targets accept. It runs into a temp instead, and
  # each step reads the PREVIOUS step's result (threadReceiver, shared with
  # the Nim backend) rather than the base.
  t.src """
fn louder({self: Deck, step: int}) -> Deck:
  self

fn report({self: Deck}) -> void:
  return

object Deck:
  volume: int

  fn crank({step: int}) -> void:
    self ..louder {step} .report

fn main() -> int:
  var d = {volume: 5} Deck
  return d.volume
"""
  t.emitsD "chain: a step feeding a call runs into a temp",
           r"tuckˑobjectˑDeck tuckChain\d+ = self;"
  t.emitsD "chain: the next step reads the temp, not the base",
           r"tuckChain(\d+) = tuckˑfnˑlouder\(tuckChain\1, step\)"
  t.omitsD "chain: the base itself is never written",
           r"self = tuckˑfnˑlouder"
  t.runsD "chain: the object is untouched, so volume is still 5", 5, dmdExe

  # --- reactor: epoll+timerfd (examples 29/30) ----------------------------
  # `on select` racing a real async read against a timeout (spec §9.3) —
  # the two outcomes the tuck_coro.d reactor added this session must produce.
  t.src """
import time

extern:
  fn openSource({ms: int}) -> {fd: int} [io]

task readOrGiveUp({fd: int}) -> {code: int} [io]:
  var code = 0
  on select:
    | read fd          -> {}:  code = 1
    | timeout {30.ms}  -> {}:  code = 2
  return {code: code}

fn main() -> int:
  let src = {ms: 500} openSource
  let r = {fd: src.fd} readOrGiveUp
  return r.code
"""
  t.runsD "reactor: a 30ms timeout beats a 500ms source (code 2)", 2, dmdExe

  t.src """
import time

extern:
  fn openSource({ms: int}) -> {fd: int} [io]

task readOrGiveUp({fd: int}) -> {code: int} [io]:
  var code = 0
  on select:
    | read fd           -> {}:  code = 1
    | timeout {100.ms}  -> {}:  code = 2
  return {code: code}

fn main() -> int:
  let src = {ms: 5} openSource
  let r = {fd: src.fd} readOrGiveUp
  return r.code
"""
  t.runsD "reactor: a 5ms source beats a 100ms timeout (code 1)", 1, dmdExe

  # --- actors at exit: no thread outlives the runtime ----------------------
  # Returning from D's main runs rt_term, which collects and then UNMAPS the
  # GC heap — where every parked actor's slot, Mutex, Condition and Thread
  # live. Before tuckDrainActors retired the actor threads, about half of all
  # two-actor runs died there: "The futex facility returned an unexpected
  # error code", or a segfault in thread_postSuspend. Nim and Odin never
  # showed it; every D `hostRuns` over actors was a coin flip.
  t.src """
import scheduler

actor A [queue: 4]:
  hits: int = 0
  on put({v: int}):
    hits += v

actor B [queue: 4]:
  hits: int = 0
  on put({v: int}):
    hits += v

fn aDone() -> bool:
  return A.hits > 0

fn bDone() -> bool:
  return B.hits > 0

fn main() -> int [io]:
  A send put {v: 3}
  B send put {v: 4}
  A.waitUntil {pred: :aDone}
  B.waitUntil {pred: :bDone}
  return A.hits + B.hits
"""
  t.runsDRepeatedly "actors: two parked actors survive exit, 40 runs of 40",
                    7, dmdExe, 40

  # --- fs: offloaded through the worker thread (tuckSubmitBlocking) ------
  # write, append, read-back, remove, then confirm removal — round-tripping
  # every FileOp arm through the SAME worker seam the reactor tests above
  # exercise for I/O awaiting. A compile-only check could not see any of
  # this: it takes running to know the malloc'd request round-trips the
  # right bytes back across the pipe.
  t.src """
import fs

fn main() -> int [io]:
  let w = {path: "/tmp/tuck-d-backend-fsprobe.txt", content: "one"} fs::writeFile
  if not w.ok: return 1
  let a = {path: "/tmp/tuck-d-backend-fsprobe.txt", content: "-two"} fs::appendFile
  if not a.ok: return 2
  let r = {path: "/tmp/tuck-d-backend-fsprobe.txt"} fs::readFile
  if not r.ok: return 3
  if r.value.content != "one-two": return 4
  let d = {path: "/tmp/tuck-d-backend-fsprobe.txt"} fs::removeFile
  if not d.ok: return 5
  if {path: "/tmp/tuck-d-backend-fsprobe.txt"} fs::fileExists: return 6
  let r2 = {path: "/tmp/tuck-d-backend-fsprobe.txt"} fs::readFile
  if r2.ok: return 7
  return 0
"""
  t.runsD "fs: write, append, read-back, remove — all through the worker", 0,
          dmdExe

  # --- example sweep: every gated example builds under --dlang -------------
  # Same corpus as odin_backend's odinCompile, minus 16 (fails the CHECKER,
  # not codegen — not a backend task, see TODO.md §6).
  # 42-net-echo joined once the D runtime gained networking (std/net on
  # tuck_rt.d, S3.3); it is run-gated below with the other servers-in-one-process.
  const dCompile = """
01-data-flow 02-builder-mutation 03-functions-bake 04-sum-types-interface
05-actors-effects 06-transitions-example 07-comments 08-actors_isolated_state
09-decision-table 10-invariants 11-embedded-feature
12-transition-the-ctor-exception 13-arena-mem 15-type-attributes 17-input-merge
18-alias 19-event-registry 21-decision-bitmask 22-error-policy 23-units
24-stdlib 25-pools 26-actor-run 27-actor-select 31-fnsig-callback
32-duration-units 33-ffi-zlib 34-ffi-cstring 35-ffi-struct
36-ffi-enum-callback 37-ffi-handle 28-async-task 38-division
39-if-match-expr 40-saturating 41-tostr-concat 44-recursive-tree 45-intersection 29-task-timeout 30-async-read
42-net-echo 14-task 20-embedded-mp3-player 43-literal-payload 47-resource-registry
48-slab-references 49-chat-door
"""

  # Examples with a known exit code — RUN, not merely compile. Mirrors
  # odin_backend's odinRun (see there for what each program computes).
  #
  # 34-ffi-cstring: `zlibVersion` is `impl: nim "./shim/zlib_shim",
  # odin "./shim", d "./shim/zlib_shim"` — real `impl: d` support landed in
  # the D backend (genDImplFwd + implMods, mirroring genImplForwarders in
  # odin_externs.nim) and examples/shim/zlib_shim.d, so this is no longer
  # the unimplemented-shim gap it used to be.
  const dRun = """26-actor-run:55 27-actor-select:55 31-fnsig-callback:42
33-ffi-zlib:0 34-ffi-cstring:0 35-ffi-struct:0 36-ffi-enum-callback:0
37-ffi-handle:0 28-async-task:42 38-division:0 39-if-match-expr:0
40-saturating:0 41-tostr-concat:0 44-recursive-tree:0 24-stdlib:0 29-task-timeout:2
30-async-read:1 45-intersection:3 47-resource-registry:17 48-slab-references:0
13-arena-mem:55 42-net-echo:42 49-chat-door:22"""

  proc dProjFor(base: string): string = "tests/d_out" / base.replace("-", "_")

  var dBuildIdx: seq[tuple[base: string, idx: int]]
  for w in dCompile.split({' ', '\n'}):
    if w.len == 0: continue
    let proj = dProjFor(w)
    # `b`, not `c`. This swept with `tuck c` — EMISSION only — so "d compile
    # <example>" asserted that Tuck produced a .d file, never that dmd accepts
    # it. Odin's twin sweep has always run `odin build`. Under the weaker
    # assertion, `12-transition-the-ctor-exception.d` sat in the corpus
    # constructing MqttSession.Connected into the `connecting` union member,
    # green, until a spike compiled it by hand.
    #
    # vBuild because it is now a real backend compile: registered as vCheck it
    # would run in `--check` and cost a second apiece, defeating the mode.
    dBuildIdx.add (w, t.needCmd(@["./tuck", "b", "examples/" & w & ".tuck",
                                  "--dlang", "-o:" & proj,
                                  "--root:" & t.root], verb = vBuild))

  # RUN uses `tuck b`, NOT a hand-assembled dmd invocation: some of these
  # (35/36/37) link a vendored C object, and only tuck.nim's own build path
  # knows how to compile and collect that — duplicating its cObjs logic here
  # would be a second copy of a fact that already lives in one place.
  var dRunIdx: seq[tuple[base: string, want: int, idx: int]]
  if dmdExe.len > 0:
    for entry in dRun.split({' ', '\n'}):
      if entry.len == 0: continue
      let parts = entry.split(':')
      let base = parts[0]
      let want = parseInt(parts[1])
      let proj = dProjFor(base) & "_run"
      var binBase = base.replace("-", "_")
      if binBase.len > 0 and binBase[0] in {'0' .. '9'}: binBase = "m_" & binBase
      let bin = proj / (binBase & "_d")
      let buildI = t.needCmd(@["./tuck", "b", "examples/" & base & ".tuck",
                               "--dlang", "-o:" & proj, "--root:" & t.root],
                             verb = vBuild)
      dRunIdx.add (base, want, t.needCmdAfter(@[bin], buildI,
                                              proc (dir: string) = discard,
                                              proj))

  if t.phase == pReport:
    for (base, i) in dBuildIdx:
      if t.skippedCmd(i): t.skip "d compile " & base
      else:
        let (rc, outp) = t.resultOf(i)
        if rc == 0: t.ok "d compile " & base
        else:
          let last = if outp.strip.len == 0: "" else: outp.strip.splitLines()[^1]
          t.no "d compile " & base, last

    for (base, want, i) in dRunIdx:
      if t.skippedCmd(i): t.skip "d run " & base; continue
      let (rc, outp) = t.resultOf(i)
      if rc == want: t.ok "d run " & base & " -> " & $want
      else: t.no "d run " & base,
                  "exit " & $rc & ", want " & $want & ": " & outp.strip()

  t.finish()
