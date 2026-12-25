## Smoke test for the tuck CLI: runs every command, checks fail-fast.
##
## The one suite that does not use the assertion DSL. Its cases are SEQUENCES —
## write a source, build it, run the binary, grep what it printed, then again
## with a different source — where each step needs the one before. The DSL's
## collect/report split is for assertions whose work is independent, so these
## stay imperative exactly as the bash was, with tests/suites/smokelib.nim
## holding the idioms they repeat.
##
## Each case raises SmokeFail on the first thing that is wrong, which is
## `set -e` plus `exit 1` in a subshell; the runner below catches per case so
## one failure does not hide the other twenty-four.
##
## The cases are independent — each owns tests/.smoke_<name> and shares nothing
## writable — so they run one per core, as the bash ran them as background jobs.
## That matters because this suite is ~31 `tuck build` calls and a build is
## ~1.05s of `nim c` compiling and linking, against ~5ms for a `tuck ch`. The
## builds ARE the suite's runtime, and serially they were 36.6s with five cores
## idle.

import std/[os, strutils]
import ../harness
import smokelib

# --- individual cases ------------------------------------------------------

proc caseInv(w: Work) =
  ## invariants: validate() auto-inserted at construction and return sites
  let d = caseDir("inv")
  const body = """
type Temperature:
  celsius: int
  invariant:
    celsius >= -273
"""
  buildOk(d.write("viol.tuck", body & """
fn main() -> void:
  let t = {celsius: -400} Temperature
  return
"""), d / "out")
  mustAbort(d / "out" / "viol", "Invariant violated")

  # `--no-invariants` (R9) is the one way off, on every backend: the same
  # violating program runs to completion. Each backend's binary gets its own
  # suffix; a backend whose compiler is absent is skipped, as elsewhere.
  # Reached from an actor's handler and from nowhere else (A349).
  let inActor = d.write("handler.tuck", """
extern [c, header: "nowhere.h"]:
  fn dial({n: int}) -> int [io]

actor Line [queue: 4]:
  got: int = 0

  on call({n: int}) [io]:
    got = {n: n} dial

fn main() -> int [io]:
  Line send call {n: 1}
  return 0
""")
  let (hrc, hout) = sh(@["./tuck", "mock", inActor, "--root:" & getCurrentDir()])
  if hrc != 0 or not hout.contains("dial({n: int}) -> int [io]"):
    fail "an extern only a handler calls is not listed: " & hout
  for (flag, exe, suffix) in [("", "nim", ""), ("--odin", "odin", "_odin"),
                              ("--dlang", "dmd", "_d")]:
    if findExe(exe) == "": continue
    var args = @["./tuck", "build", d / "viol.tuck", "-o:" & d / "outNoInv",
                 "--root:" & getCurrentDir(), "--no-invariants"]
    if flag != "": args.add flag
    let (rc, outp) = sh(args)
    if rc != 0: fail "--no-invariants " & flag & " build failed: " & outp.strip()
    mustExit(d / "outNoInv" / ("viol" & suffix), 0)

  buildOk(d.write("ok.tuck", body & """
fn freeze() -> Temperature:
  return {celsius: 0} Temperature

fn main() -> void:
  let t = {} freeze
  return
"""), d / "out2")
  mustExit(d / "out2" / "ok", 0)

  # mutation site: `..` on an invariant-carrying var validates after the chain
  buildOk(d.write("mut.tuck", body & """
fn main() -> void:
  var t = {celsius: 0} Temperature
  t ..celsius {-400}
  return
"""), d / "out3")
  mustAbort(d / "out3" / "mut", "Invariant violated")

  # !T-wrapped return: the payload validates before tok() wraps it
  buildOk(d.write("wrap.tuck", body & """
fn read() -> !Temperature [io]:
  return {celsius: -400} Temperature

fn main() -> void [io]:
  {} read discard
  return
"""), d / "out4")
  mustAbort(d / "out4" / "wrap", "Invariant violated")

  # extern boundary: a call to an extern fn returning an invariant-carrying
  # type validates at the call site (emission check — no rt impl to run)
  discard compileTo(d.write("ext.tuck", body & """
extern:
  fn readSensor({pin: int}) -> Temperature

fn main() -> void:
  let t = {pin: 3} readSensor
  return
"""), d / "out5")
  mustContain(d / "out5" / "ext.nim", "validate(")
  removeDir(d)

proc caseTdl(w: Work) =
  ## type-directed lowering: record var as whole payload explodes to params
  let d = caseDir("tdl")
  buildOk(d.write("p.tuck", """
type Player = {position: int, step: int}

fn advance({position: int, step: int}) -> int:
  return position + step

fn main() -> void:
  let p = {position: 10, step: 5} Player
  let n = p advance
  return
"""), d / "out")
  mustContain(d / "out" / "p.nim", "advance(tuckˑvˑp.position, tuckˑvˑp.step)")
  mustExit(d / "out" / "p", 0)
  removeDir(d)

proc caseChaintail(w: Work) =
  ## `..` chain as the fn's tail: mutate a local copy, which is the chain's
  ## implicit result.
  ##
  ## Was `self ..n {41}` straight on the parameter. That stopped compiling when
  ## parameters became immutable values (spec §7.1) — a mutator copies first
  ## and returns the copy, so the caller's record is never written through.
  ## What this case is actually for (a chain in tail position IS the return
  ## value) is unchanged.
  let d = caseDir("chaintail")
  buildOk(d.write("t.tuck", """
import sys

type Counter:
  n: int

fn bump({self: Counter}) -> Counter:
  var s = self
  s ..n {41}

fn main() -> void [io]:
  var c = {n: 0} Counter
  c ..bump ..n {42}
  c.n sys::exit
"""), d / "out")
  mustExit(d / "out" / "t", 42)
  removeDir(d)

proc caseErrmatch(w: Work) =
  ## match over r.err: arms compile to hashed code constants, branch correctly
  let d = caseDir("errmatch")
  buildOk(d.write("t.tuck", """
import sys

type ParseError:
  | Empty
  | TooLong

fn parseTitle({raw: str}) -> !str [io, error: ParseError]:
  if raw == "":
    err Empty
  return raw

fn main() -> void [io]:
  let r = {raw: ""} parseTitle
  if r.ok:
    0 sys::exit
  match r.err:
    Empty: 42 sys::exit
    TooLong: 7 sys::exit
"""), d / "out")
  mustExit(d / "out" / "t", 42)
  removeDir(d)

proc caseTour123(w: Work) =
  ## toStr + string concat + list literals + for loops (tour gaps 1-3)
  let d = caseDir("tour123")
  buildOk(d.write("t.tuck", """
import console
import str
import sys

type Episode:
  minutes: int

fn main() -> void [io]:
  let name = "tuck"
  {text: "hello, " + name} console::printLine
  let n = 42
  {text: n.toStr} console::printLine
  let eps = [{minutes: 10} Episode, {minutes: 32} Episode]
  var total = 0
  for e in eps:
    total = total + e.minutes
  total sys::exit
"""), d / "out")
  let (rc, outp) = exec(d / "out" / "t")
  if not outp.contains("hello, tuck"): fail "concat output"
  var sawBare42 = false
  for l in outp.splitLines():
    if l.strip() == "42": sawBare42 = true
  if not sawBare42: fail "toStr output"
  if rc != 42: fail "list/for sum exit " & $rc & ", want 42"
  removeDir(d)

proc caseErrname(w: Work) =
  ## unhandled report names the error via the reverse table (debug builds)
  let d = caseDir("errname")
  buildOk(d.write("t.tuck", """
errors [policy: continue]:
  on unhandled({code: u32, site: str}):
    ...

type ParseError:
  | Empty

fn parseTitle({raw: str}) -> !str [io, error: ParseError]:
  if raw == "":
    err Empty
  return raw

fn main() -> void [io]:
  {raw: ""} parseTitle
  return
"""), d / "out")
  let (_, outp) = exec(d / "out" / "t")
  if not outp.contains("TUCK ERROR NAME: t/ParseError.Empty"):
    fail "unhandled report missing error name"
  removeDir(d)

proc caseLib(w: Work) =
  ## top-level statements are declarations-only violations; library builds
  let d = caseDir("lib")
  let bad = d.write("bad.tuck", "fn f({a: int}) -> int:\n  return a\n\nlet x = {a: 1} f\n")
  let (brc, bout) = check(bad)
  if brc == 0: fail "top-level statement accepted"
  if not bout.contains("top-level statements"): fail "wrong top-level error"

  let libmod = d.write("libmod.tuck", "fn helper({a: int}) -> int:\n  return a\n")
  let (_, lout) = build(libmod, d / "out")
  if not lout.contains("library (no fn main)"): fail "library build message missing"
  if not fileExists(d / "out" / "libmod.nim"): fail "library did not emit Nim"
  if fileExists(d / "out" / "libmod"): fail "library build produced a binary"
  removeDir(d)

  # (the Beef backend was removed in 7c84d1f; its --beef check lived here and
  # went with it. It had been unreachable anyway — the err-match check above
  # aborted this script long before reaching it.)

proc caseCtrlflow(w: Work) =
  ## control flow: loop/break, for-cond, continue, ranges, indexed for, fn inline
  let d = caseDir("ctrlflow")
  buildOk(d.write("cf.tuck", """
fn inline bump({x: int}) -> int:
  return x + 1

fn main() -> int:
  var acc = 0
  loop:
    acc += 1
    if acc == 5:
      break
  for acc > 3:
    acc -= 1
  for i in 0 ..< 4:
    if i == 2:
      continue
    acc += i
  for i in 1 .. 3:
    acc += i
  let xs = [10, 20, 30]
  for idx, item in xs:
    acc += idx
  return bump {x: acc}
"""), d / "out")
  mustExit(d / "out" / "cf", 17)
  mustContain(d / "out" / "cf.nim", "{.inline.}")
  removeDir(d)

proc caseValuetype(w: Work) =
  ## records are VALUE types (spec §7.1): == compares fields, not identity, a
  ## copy is independent of its source, and PASSING one to a fn does not let
  ## that fn write back through it.
  ##
  ## `shift` used to be `p ..x {99}` — mutating the parameter directly, which
  ## the emitter turned into a `var` (by-reference) param, so the caller's
  ## record changed. The case asserting value semantics was itself violating
  ## them. It now copies, and the caller checks its own value survived.
  let d = caseDir("valuetype")
  buildOk(d.write("t.tuck", """
type Point = {x: int, y: int}

fn shift({p: Point}) -> Point:
  var s = p
  s ..x {99}

fn main() -> int:
  let a = {x: 1, y: 2} Point
  let b = {x: 1, y: 2} Point
  var acc = 0
  if a == b:
    acc += 10
  var c = {x: 1, y: 2} Point
  let d = c
  c ..x {50}
  if d.x == 1:
    acc += 7
  var e = {x: 1, y: 2} Point
  let moved = {p: e} shift
  if e.x == 1 and moved.x == 99:
    acc += 5
  return acc
"""), d / "out")
  mustExit(d / "out" / "t", 22)
  mustContain(d / "out" / "t.nim", "= object")
  removeDir(d)

proc caseNullary(w: Work) =
  ## spec 2.3: a bare name IS a call — a zero-arg fn referenced bare must be
  ## invoked, not taken as a proc reference (`:name` is the fn-ref form)
  let d = caseDir("nullary")
  buildOk(d.write("t.tuck", """
fn getFive() -> int:
  return 5

fn getSeven() -> int:
  return 7

fn main() -> int:
  let a = getFive
  let b = getSeven {}
  return a + b
"""), d / "out")
  mustExit(d / "out" / "t", 12)
  removeDir(d)

proc caseMatchret(w: Work) =
  ## a trailing `match subject:` IS the fn's result — its value arms carry no
  ## returns of their own, so the implicit-return rewrite must wrap the match
  let d = caseDir("matchret")
  buildOk(d.write("t.tuck", """
type Light:
  | Red
  | Yellow
  | Green

fn code({t: Light}) -> int:
  match t:
    Red: 3
    Yellow: 5
    Green: 9

fn main() -> int:
  return {t: Light.Green} code
"""), d / "out")
  mustExit(d / "out" / "t", 9)
  removeDir(d)

proc caseSeqat(w: Work) =
  ## std/seq: indexed read/write as named fns (`at`/`setAt`), not `[]` sugar.
  ## Bounds are a precondition — out of range aborts at the call site.
  let d = caseDir("seqat")
  buildOk(d.write("t.tuck", """
import seq

fn main() -> int:
  var xs = [10, 20, 30]
  {items: xs, index: 1, value: 5} seq::setAt
  let a = {items: xs, index: 0} seq::at
  let b = {items: xs, index: 1} seq::at
  let c = {items: xs, index: 2} seq::at
  return a + b + c
"""), d / "out")
  mustExit(d / "out" / "t", 45)

  buildOk(d.write("oob.tuck", """
import seq

fn main() -> int:
  var xs = [10, 20, 30]
  return {items: xs, index: 7} seq::at
"""), d / "oout")
  mustAbort(d / "oout" / "oob", "out of bounds for seq of length 3")
  removeDir(d)

proc caseIndex(w: Work) =
  ## bracket sugar: xs[i] reads, xs[i] = v writes, xs[i] += v compounds.
  ## All desugar to the seq::at / seq::setAt calls above — same bounds
  ## precondition, no new codegen path.
  let d = caseDir("index")
  buildOk(d.write("t.tuck", """
import seq

fn main() -> int:
  var xs = [10, 20, 30]
  xs[1] = 5
  xs[0] += 5
  return xs[0] + xs[1] + xs[2]
"""), d / "out")
  mustExit(d / "out" / "t", 50)

  # the tight-`[` rule must not eat list literals or generic/type brackets
  buildOk(d.write("amb.tuck", """
import seq

fn firstOf[T]({items: Seq[T]}) -> T:
  return {items: items, index: 0} seq::at

fn main() -> int:
  let ys = [1, 2, 3]
  var grid = [7, 8, 9]
  let a = {items: ys} firstOf
  return a + grid[2] + ys[1]
"""), d / "aout")
  mustExit(d / "aout" / "amb", 12)

  # bounds still fire through the sugar
  buildOk(d.write("oob.tuck", """
import seq

fn main() -> int:
  var xs = [10, 20, 30]
  return xs[7]
"""), d / "oout")
  mustAbort(d / "oout" / "oob", "out of bounds for seq of length 3")

  # A program error ends the program, so Nim need not read its error flag after
  # each access or operation, a recursive call's included (richards: 2.4x).
  # Its own cache, not the suite's shared one: the C is read from there.
  let flagsBuilt = sh(@["env", "-u", "TUCK_NIMCACHE", "./tuck", "build", d.write("flags.tuck", """
fn total({xs: Seq[int], i: int}) -> int:
  if i < 0:
    return 0
  let rest = {xs: xs, i: i - 1} total
  return rest + xs[i]

fn main() -> int:
  let xs = [10, 20, 12]
  return {xs: xs, i: 2} total
"""), "--release", "-o:" & d / "fout", "--root:" & getCurrentDir()])
  if flagsBuilt.rc != 0: raise newException(SmokeFail, flagsBuilt.output)
  mustExit(d / "fout" / "flags", 42)
  var code = ""
  for f in walkDirRec(d / "fout" / ".nimcache"):
    if f.endsWith("flags.nim.c"): code = readFile(f)
  let at = code.rfind("total__u0__flags)(")
  let body = if at < 0: "" else: code[at ..< code.find("\n}", at)]
  if "tuckArith" notin body: raise newException(SmokeFail, "the C of `total` was not found")
  if "nimErr_" in body: raise newException(SmokeFail, "`total` reads Nim's error flag")

  # a non-indexable receiver names the type and the fn to define
  let bad = d.write("bad.tuck", """
fn main() -> int:
  let n = 5
  return n[0]
""")
  let (rc, outp) = check(bad)
  if rc == 0: fail "indexing an int was accepted"
  if not outp.contains("not indexable"): fail "wrong non-indexable error"
  removeDir(d)

proc casePool(w: Work) =
  ## spec 7.2 pools: declaration diagnostics, and a real acquire/release cycle.
  let d = caseDir("pool")

  # a pool needs a count — without one it has no static footprint
  block:
    let (rc, outp) = check(d.write("nocount.tuck",
      "pool Bufs = Array[8, u8]\n\nfn main() -> int:\n  return 0\n"))
    if rc == 0: fail "pool without a count was accepted"
    if not outp.contains("needs a slot count"): fail "wrong no-count error"

  # ... and the count must be a number
  block:
    let (rc, outp) = check(d.write("badcount.tuck",
      "pool Bufs = Array[8, u8] [count: many]\n\nfn main() -> int:\n  return 0\n"))
    if rc == 0: fail "non-numeric count accepted"
    if not outp.contains("whole number"): fail "wrong bad-count error"

  # a pool declares an element type
  block:
    let (rc, outp) = check(d.write("noelem.tuck",
      "pool Bufs [count: 8]\n\nfn main() -> int:\n  return 0\n"))
    if rc == 0: fail "pool without an element type accepted"
    if not outp.contains("declares its element type"): fail "wrong no-element error"

  # runtime: acquire to exhaustion, release, acquire again
  buildOk(d.write("t.tuck", """
type Slot:
  id: int

pool Slots = Slot [count: 2]

fn main() -> int:
  let a = Slots.acquire
  let b = Slots.acquire
  if not a.ok:
    return 91
  if not b.ok:
    return 92
  let c = Slots.acquire        # pool of 2 is exhausted
  if c.ok:
    return 93
  Slots.release {a.value}      # give one back
  let d = Slots.acquire        # ... so this must succeed
  if not d.ok:
    return 94
  return 42
"""), d / "out")
  mustExit(d / "out" / "t", 42)
  removeDir(d)

proc example(w: Work) =
  ## The `case_eNN` family: build one example and check its exit code. Nine
  ## near-identical functions in the bash, one proc over a table here.
  let d = caseDir(w.name)
  buildOk(w.src, d / "out")
  mustExit(d / "out" / w.binary, w.want)
  removeDir(d)

proc caseEffects(w: Work) =
  ## Effects cross the module boundary, from source AND from the cached index.
  ## Both paths must reject identically: a pure fn calling an imported [io] fn is
  ## an error whether the callee was just parsed or restored from .tuck-cache.
  ## Run twice on purpose — the second run is the one that reads the index.
  let d = caseDir("effects")
  discard d.write("lib.tuck", "fn noisy(value: int) -> int [io]:\n  return value + 1\n")
  let bad = d.write("bad.tuck", """
import lib

fn plain(value: int) -> int:
  return value noisy

fn main() -> void:
  return
""")
  let good = d.write("good.tuck", """
import lib

fn wrapper(value: int) -> int [io]:
  return value noisy

fn main() -> void [io]:
  return
""")
  # warms the index for lib
  if sh(@["./tuck", "ch", good, "--root:" & d]).rc != 0:
    fail "correctly-declared [io] propagation rejected"
  for pass in ["cold", "warm"]:
    let (rc, outp) = sh(@["./tuck", "ch", bad, "--root:" & d])
    if rc == 0: fail "imported [io] not enforced on " & pass & " cache"
    if not outp.contains("requires effect [io]"):
      fail "wrong error for imported [io] on " & pass & " cache"
  if sh(@["./tuck", "ch", good, "--root:" & d]).rc != 0:
    fail "good case broke after index warm"
  removeDir(d)

proc caseManifest(w: Work) =
  ## The effect manifest (#63): a committed file of every callable's declared
  ## effects. Unchanged code checks clean, twice — cold, then with the import
  ## restored from the signature index, which once dropped it from the file —
  ## and a fn that gains an effect fails the check, naming the line.
  let d = caseDir("manifest")
  discard d.write("lib.tuck", "fn step({v: int}) -> int:\n  return v + 1\n")
  let main = d.write("m.tuck", "import lib\n\nfn main() -> int:\n  return {v: 1} step\n")
  let file = d / "effects.txt"
  if sh(@["./tuck", "effects", main, "--root:" & d, "--write:" & file]).rc != 0:
    fail "manifest not written"
  if not readFile(file).contains("lib.step  fn  []"):
    fail "manifest does not list the imported fn: " & readFile(file)
  for pass in ["cold", "warm"]:
    let (rc, outp) = sh(@["./tuck", "effects", main, "--root:" & d, "--check:" & file])
    if rc != 0: fail "unchanged program fails the manifest check on " & pass & ": " & outp
  discard d.write("lib.tuck", "import console\n\nfn step({v: int}) -> int [io: console]:\n" &
                  "  {text: \"x\"} printLine\n  return v + 1\n")
  discard d.write("m.tuck", "import lib\n\nfn main() -> int [io: console]:\n  return {v: 1} step\n")
  let (rc, outp) = sh(@["./tuck", "effects", main, "--root:" & d, "--check:" & file])
  if rc == 0: fail "a fn that gained [io: console] passed the manifest check"
  if not outp.contains("+ lib.step  fn  [io: console]"):
    fail "the check does not name the changed line: " & outp
  removeDir(d)

proc caseMock(w: Work) =
  ## The mock surface (#70): `tuck mock` lists exactly the externs reachable
  ## from the entry file, not every extern declared, and `--mock` builds a
  ## program whose C header does not exist, each such extern a logging stub
  ## returning the zero value, on every backend present.
  let d = caseDir("mock")
  let src = d.write("app.tuck", """
extern [c, header: "nowhere.h"]:
  fn dial({host: str, port: int}) -> int [io]
  fn hangup({fd: int}) -> void [io]

fn connect({host: str}) -> int [io]:
  return {host: host, port: 80} dial

fn main() -> int:
  let fd = {host: "example.org"} connect
  return fd + 4
""")
  let (rc, outp) = sh(@["./tuck", "mock", src, "--root:" & getCurrentDir()])
  if rc != 0: fail "tuck mock failed: " & outp
  if not outp.contains("app  dial({host: str, port: int}) -> int [io]"):
    fail "the reachable extern is not listed: " & outp
  if outp.contains("hangup"): fail "an unreachable extern is listed: " & outp
  for (flag, exe, suffix) in [("", "nim", ""), ("--odin", "odin", "_odin"),
                              ("--dlang", "dmd", "_d")]:
    if findExe(exe) == "": continue
    var args = @["./tuck", "build", src, "--mock", "-o:" & d / "out",
                 "--root:" & getCurrentDir()]
    if flag != "": args.add flag
    let (brc, bout) = sh(args)
    if brc != 0: fail "--mock " & flag & " build failed: " & bout.strip()
    let (xrc, xout) = sh(@[d / "out" / ("app" & suffix)])
    if xrc != 4 or not xout.contains("dial invoked"):
      fail "--mock " & flag & " binary: exit " & $xrc & ", output " & xout
  removeDir(d)

proc caseSlabIndex(w: Work) =
  ## A module declaring a pool or a slab is resolved BY NAME (`Ints.new`,
  ## `Cells.acquire`), which a cached entry of fn signatures cannot carry —
  ## so the second `tuck ch` must load it from source as the first did. It
  ## served it from the index, and the warm run called `Ints` undeclared.
  ## And a module of fns only that imports a slab is loaded from source too:
  ## slab_owner needs every body that can touch a slab, so an actor reaching
  ## one through it is refused warm as well as cold (TK-AC08).
  let d = caseDir("slabindex")
  discard d.write("lib.tuck", "slab Ints = int [leaks: ok]\n" &
                              "pool Cells = int [count: 2]\n")
  discard d.write("via.tuck", "import lib\n\nfn stash({n: int}) -> int:\n" &
                              "  let r = Ints.new {value: n}\n" &
                              "  Ints.get {r: r}\n")
  let good = d.write("good.tuck", """
import lib

fn main() -> int:
  let r = Ints.new {value: 4}
  let h = Cells.acquire
  if not h.ok:
    return 0
  Ints.get {r: r}
""")
  let bad = d.write("bad.tuck", """
import via

actor Log:
  total: int = 0

  on add({n: int}):
    total += {n: n} stash

fn main() -> int:
  Log send add {n: 1}
  0
""")
  for pass in ["cold", "warm"]:
    let (rc, outp) = sh(@["./tuck", "ch", good, "--root:" & d])
    if rc != 0: fail "an imported pool and slab undeclared on the " & pass &
                     " cache: " & outp.strip.splitLines[^1]
    let (brc, boutp) = sh(@["./tuck", "ch", bad, "--root:" & d])
    if brc == 0 or not boutp.contains("TK-AC08"):
      fail "an actor reaching a slab through an import not refused on the " &
           pass & " cache"
  removeDir(d)

proc caseBytype(w: Work) =
  ## Payload fields matched to params BY TYPE, with a struct LITERAL receiver.
  ## The checker matches by name first, then by type for whatever is left
  ## (typecheck.nim checkCallArgs pass 2), so `alpha` legitimately feeds `first`.
  ## Lowering has to use that mapping rather than re-deriving it by name — when it
  ## re-derived, nothing matched and every argument became the literal `none`,
  ## which the type checker had already waved through. A variable receiver took a
  ## different path and was always correct, which is why this went unnoticed:
  ## the exit code below is 42 only if all three arguments arrive in order.
  let d = caseDir("bytype")
  buildOk(d.write("t.tuck", """
import sys

fn pick({first: int, second: str, third: bool}) -> int:
  if third:
    return first
  return 0

fn main() -> void [io]:
  let r = {alpha: 42, beta: "x", gamma: true} pick
  r sys::exit
"""), d / "out")
  mustContain(d / "out" / "t.nim", "tuckˑfnˑpick(42, \"x\", true)")
  mustExit(d / "out" / "t", 42)
  removeDir(d)

# --- the suite -------------------------------------------------------------

proc run*(t: var T) =
  ## Registers the CLI smoke cases: every command run in sequence against
  ## shared temp files, checking exit codes and fail-fast behaviour.
  if t.phase != pReport: return

  # This suite is ~100 SEQUENTIAL `tuck build` + run steps driven through `sh`,
  # which executes immediately and so cannot be filtered by the work pool. It
  # dominates a full run, and every case here is a backend compile by nature,
  # so the cheap modes skip it wholesale rather than pretending to filter it.
  if not buildsAllowed():
    t.skip "cli_smoke (every case builds and runs a binary)"
    t.finish()
    return

  # The CLI's own surface, before the cases: every verb runs, and a type error
  # exits nonzero with a file:line:col prefix.
  block:
    for verb, ex in {"l": "07-comments", "p": "07-comments",
                     "ch": "01-data-flow"}.items:
      if sh(@["./tuck", verb, "examples/" & ex & ".tuck"]).rc != 0:
        t.no "tuck " & verb & " runs", "nonzero exit on examples/" & ex
        t.finish()
        return

    let d = caseDir("cli")
    if sh(@["./tuck", "c", "examples/07-comments.tuck", "-o:" & d]).rc != 0 or
       not fileExists(d / "07-comments.nim"):
      t.no "tuck c emits", "no 07-comments.nim"
      t.finish()
      return

    # tuck help / -h / a known command with no file: previously untested —
    # `tuck dump` with no args fell through to either the full banner or (for
    # `tuck help dump` specifically) tried to open "dump" as a filename and
    # died with "no such file" (fixed 2026-09-01, never pinned).
    block:
      let bare = sh(@["./tuck", "help"])
      if bare.rc != 0 or "tuck" notin bare.output:
        t.no "tuck help", "expected exit 0 and a usage banner"
        t.finish()
        return
      let cmdHelp = sh(@["./tuck", "help", "dump"])
      if cmdHelp.rc != 0 or "dump" notin cmdHelp.output:
        t.no "tuck help dump", "expected exit 0 and dump's own usage"
        t.finish()
        return
      let bogus = sh(@["./tuck", "help", "bogus"])
      if bogus.rc != 2 or "no such command" notin bogus.output:
        t.no "tuck help bogus", "expected exit 2 naming the unknown command"
        t.finish()
        return
      let noFile = sh(@["./tuck", "dump"])
      if noFile.rc != 2 or "dump" notin noFile.output:
        t.no "tuck dump (no file)", "expected exit 2 and dump's own usage"
        t.finish()
        return

    # -v: prints "stage starting"/"stage done" for every PipelineStage a run
    # actually executes (fixed 2026-09-01, never pinned) — off by default.
    block:
      let quiet = sh(@["./tuck", "ch", "examples/07-comments.tuck"])
      if quiet.rc != 0 or "psLoad" in quiet.output:
        t.no "tuck ch (no -v)", "expected no stage timing output"
        t.finish()
        return
      let verbose = sh(@["./tuck", "ch", "examples/07-comments.tuck", "-v"])
      if verbose.rc != 0 or "psLoad" notin verbose.output or
         "psTypecheck" notin verbose.output:
        t.no "tuck ch -v", "expected psLoad/psTypecheck stage timing output"
        t.finish()
        return

    # tuck c <file> [--odin | --dlang]: emits ONLY the requested backend's
    # file, never the others alongside it. TODO.md carried this as an open
    # bug ("emits BOTH .nim and .odin, unconditionally") but `tuck.nim`'s
    # `case backend of bkNim/bkOdin/bkDlang` dispatch (line ~597) already
    # guards it correctly — checked directly, the entry was stale. Pinning
    # the already-correct behavior since nothing did before.
    block:
      for (flag, ext, other) in [("", "nim", "odin"), ("--odin", "odin", "nim"),
                                ("--dlang", "d", "nim")]:
        let outDir = caseDir("singletarget_" & (if ext == "": "nim" else: ext))
        var argv = @["./tuck", "c", "examples/07-comments.tuck", "-o:" & outDir]
        if flag != "": argv.add(flag)
        if sh(argv).rc != 0:
          t.no "tuck c " & flag, "expected exit 0"
          t.finish()
          return
        if not fileExists(outDir / "07-comments." & ext):
          t.no "tuck c " & flag & " emits ." & ext, "file missing"
          t.finish()
          return
        if fileExists(outDir / "07-comments." & other):
          t.no "tuck c " & flag & " does not also emit ." & other,
               "found an unrequested backend's output alongside it"
          t.finish()
          return

    # --verify-stages: diagnostic assertions (compiler/pipeline.nim) must not
    # false-positive on real, working code. 28-async-task exercises an [io]
    # async task without needing a dedicated fixture.
    #
    # NOT 29-task-timeout (the original fixture here): assertNoUnknownTypes
    # (added 2026-09-01) found it — and 15 other examples — genuinely leak
    # the checker's <unknown> marker past typecheck, via `on select`'s
    # return-type handling in 29's case. Real, pre-existing gaps, not a test
    # fixture problem — see TODO.md's "assertNoUnknownTypes found 16
    # examples leaking <unknown>" entry for the full list before picking a
    # different example back up here.
    if sh(@["./tuck", "c", "examples/28-async-task.tuck", "--verify-stages",
            "-o:" & d, "--root:" & getCurrentDir()]).rc != 0:
      t.no "tuck c --verify-stages", "nonzero exit on a working example"
      t.finish()
      return

    # STALE as of 2026-09-03 — this used to assert the checker gap survived
    # WITHOUT --verify-stages (a bare identifier resolving to nothing rode
    # synthBareVariant's silent fallback all the way to exit 0). synthVar's
    # lookup chain now ends in a real diagnostic (TK-TY03), so the flag is no
    # longer load-bearing for this case at all: rejected either way.
    let undefSrc = d.write("undef.tuck",
      "fn main() -> int:\n  totallyUndefinedName\n  0\n")
    if sh(@["./tuck", "ch", undefSrc]).rc == 0:
      t.no "an undefined bare name is rejected without needing --verify-stages",
           "expected a nonzero exit"
      t.finish()
      return
    if sh(@["./tuck", "ch", undefSrc, "--verify-stages"]).rc == 0:
      t.no "...and with it", "expected a nonzero exit"
      t.finish()
      return

    # 14-task.tuck was one of the 16 examples assertNoUnknownTypes caught
    # (found via rr + a breakpoint on unknownType — the exact call site was
    # asResultIntrospection's `.err` arm, self-documented as "code;
    # enum-typed later" and never finished). Now fixed to yield u16 (the
    # runtime's TuckResult.err field type); this is its regression guard.
    if sh(@["./tuck", "ch", "examples/14-task.tuck", "--verify-stages",
            "--root:" & getCurrentDir()]).rc != 0:
      t.no "assertNoUnknownTypes: .err is typed, not <unknown>",
           "examples/14-task.tuck (err resp.err) should pass --verify-stages now"
      t.finish()
      return

    # 29/30 (task-timeout, async-read): `on select:` as a task's tail
    # expression synthesized bare unknownType — a DELIBERATE "leave it
    # unknown, the bodies carry the returns" design (synthSelect), not a
    # checker gap, but riding the wrong sentinel for it. Now returns
    # branchOutcomeType (its own new ast.BranchOutcomeName), which
    # isUnknown() still treats as "don't judge the tail" (tailIsImplicitReturn
    # unaffected) but assertNoUnknownTypes correctly leaves alone.
    for ex in ["29-task-timeout", "30-async-read"]:
      if sh(@["./tuck", "ch", "examples/" & ex & ".tuck", "--verify-stages",
              "--root:" & getCurrentDir()]).rc != 0:
        t.no "assertNoUnknownTypes: on select is a branch outcome, not <unknown>",
             "examples/" & ex & ".tuck should pass --verify-stages now"
        t.finish()
        return

    # Dedicated AST node kinds (exkActorRef/exkRegisterRef/exkRegistryRef/
    # exkPoolRef/exkMixinRef — compiler/ast.nim, resolved once between load
    # and typecheck by compiler/resolve_refs.nim) replaced the string-keyed
    # exkVar guessing at every use site. Fixes actor field access
    # (Counter.total), pool member calls (Bufs.acquire), and the registry
    # NAME half of a raise (AppEvents.raise ...) — the EVENT name half
    # (SensorFailure) is a sibling of the already-tracked inline-sum-variant
    # gap, not fixed here (see TODO.md).
    for ex in ["26-actor-run", "27-actor-select", "42-net-echo",
               "25-pools", "11-embedded-feature"]:
      if sh(@["./tuck", "ch", "examples/" & ex & ".tuck", "--verify-stages",
              "--root:" & getCurrentDir()]).rc != 0:
        t.no "assertNoUnknownTypes: dedicated ref node kinds",
             "examples/" & ex & ".tuck should pass --verify-stages now"
        t.finish()
        return

    # 19-event-registry: the registry NAME half of `AppEvents.raise
    # SensorFailure` resolves (exkRegistryRef, above); the EVENT name
    # half (SensorFailure) is a bare Capitalized name synthBareVariant's
    # sumTypeOwning never finds — a registry event, not a top-level sum
    # type. registryEventOwner (typecheck.nim) fixes it.
    if sh(@["./tuck", "ch", "examples/19-event-registry.tuck",
            "--verify-stages", "--root:" & getCurrentDir()]).rc != 0:
      t.no "assertNoUnknownTypes: registry event names",
           "examples/19-event-registry.tuck should pass --verify-stages now"
      t.finish()
      return

    # 04, 15, 18, 20, 22: three more magic-identifier / bare-type-name
    # gaps in synthBareVariant, found chasing the registry fix above —
    # "..." (the pending-hole marker, parsed as a literal exkVar), a
    # declared type/object name used bare (`+ AudioPlayer` composition),
    # and `Error.name` (spec 4.9's error namespace) on a plain `return`
    # (codegen already special-cased it; typecheck never did). Also fixed:
    # `+ Mixin` composition's operand went from exkVar to exkMixinRef in
    # the previous plan and broke isCompositionEntry/compositionTargetName
    # for the mixin case specifically — real bug, not just a typing gap.
    for ex in ["04-sum-types-interface", "05-actors-effects",
               "15-type-attributes", "18-alias", "20-embedded-mp3-player",
               "22-error-policy"]:
      if sh(@["./tuck", "ch", "examples/" & ex & ".tuck", "--verify-stages",
              "--root:" & getCurrentDir()]).rc != 0:
        t.no "assertNoUnknownTypes: magic identifiers and composition",
             "examples/" & ex & ".tuck should pass --verify-stages now"
        t.finish()
        return

    # 08: the last of the original 16 — not a magic identifier or a ref
    # kind, but a genuinely different shape. `state = match state: Red:
    # Green ...` over an INLINE sum type (`state: {Red, Yellow, Green}`,
    # no name to look up in typeDecls). The pattern side (bindArmPattern)
    # already resolves via the subject's own Type; the arm BODY (`Green`
    # as a plain VALUE) went through ordinary synthBareVariant, which had
    # no way to learn an inline type's variants at all. Fixed by carrying
    # the match's subject type on the checker (matchSubjectType) for the
    # duration of synthesizing each arm's body.
    if sh(@["./tuck", "ch", "examples/08-actors_isolated_state.tuck",
            "--verify-stages", "--root:" & getCurrentDir()]).rc != 0:
      t.no "assertNoUnknownTypes: inline sum-type variant as an arm's value",
           "examples/08-actors_isolated_state.tuck should pass --verify-stages now"
      t.finish()
      return

    # Two more expected-type sites, unified under expectedType/fieldTypeHints
    # (typecheck_state.nim) rather than patched one-off: `check`'s single
    # call site (checkReturnValue) now propagates the declared return type
    # into synthesis, and payloadFields' struct branch does the same from
    # the callee's declared param types — an ORDINARY fn call's payload,
    # not a construction (asNamedCallee's fieldTypeHints already covered
    # that case).
    let retSrc = d.write("retexpected.tuck", """
fn advance() -> {Red, Yellow, Green}:
  return Green

fn main() -> int:
  return 0
""")
    if sh(@["./tuck", "ch", retSrc, "--verify-stages"]).rc != 0:
      t.no "expectedType: a bare inline-sum variant returned against a declared return type",
           "should typecheck clean"
      t.finish()
      return

    let payloadSrc = d.write("payloadexpected.tuck", """
fn setLight({state: {Red, Yellow, Green}}) -> void:
  return

fn main() -> int:
  {state: Green} setLight
  return 0
""")
    if sh(@["./tuck", "ch", payloadSrc, "--verify-stages"]).rc != 0:
      t.no "fieldTypeHints: a bare inline-sum variant in an ordinary call's payload",
           "should typecheck clean"
      t.finish()
      return

    # tuck dump: a thin driver stopping early in the same pipeline, at two
    # ends of it — a bare parse-adjacent stage and the final emitted source.
    for stage in ["load", "emitting"]:
      let (drc, dout) = sh(@["./tuck", "dump", "examples/07-comments.tuck",
                             "--stage:" & stage, "--root:" & getCurrentDir()])
      if drc != 0 or dout.strip().len == 0:
        t.no "tuck dump --stage:" & stage, "nonzero exit or empty output"
        t.finish()
        return

    # fail-fast: type error must exit nonzero with file:line:col
    let bad = d.write("bad.tuck", "fn f({a: int}) -> int:\n  return \"nope\"\n")
    let (rc, outp) = check(bad)
    if rc == 0:
      t.no "tuck ch fails fast", "expected nonzero exit on type error"
      t.finish()
      return
    if not outp.contains("bad.tuck:2:"):
      t.no "tuck ch fails fast", "no file:line:col prefix"
      t.finish()
      return
    removeDir(d)

  let cases = {
    "case_inv": caseInv, "case_tdl": caseTdl, "case_chaintail": caseChaintail,
    "case_errmatch": caseErrmatch, "case_tour123": caseTour123,
    "case_errname": caseErrname, "case_lib": caseLib,
    "case_ctrlflow": caseCtrlflow, "case_valuetype": caseValuetype,
    "case_nullary": caseNullary, "case_matchret": caseMatchret,
    "case_seqat": caseSeqat, "case_index": caseIndex, "case_pool": casePool,
    "case_effects": caseEffects, "case_bytype": caseBytype,
    "case_slabindex": caseSlabIndex, "case_manifest": caseManifest,
    "case_mock": caseMock,
  }

  # The example family: build one example, check its exit code. Nine
  # near-identical functions in the bash, one table here.
  let examples = {
    "e25": ("examples/25-pools.tuck", "m_25_pools", 4),
    "e26": ("examples/26-actor-run.tuck", "m_26_actor_run", 55),
    "e27": ("examples/27-actor-select.tuck", "m_27_actor_select", 55),
    "e28": ("examples/28-async-task.tuck", "m_28_async_task", 42),
    "e29": ("examples/29-task-timeout.tuck", "m_29_task_timeout", 2),
    "e30": ("examples/30-async-read.tuck", "m_30_async_read", 1),
    "e31": ("examples/31-fnsig-callback.tuck", "m_31_fnsig_callback", 42),
    "e32": ("examples/32-duration-units.tuck", "m_32_duration_units", 42),
    "e43": ("examples/43-literal-payload.tuck", "m_43_literal_payload", 40),
    # Run-gated on Nim as well as Odin and D. It was compile-gated here and
    # RUN on the other two, which is the gap that lets a Nim-side regression
    # through on a program whose whole claim is what it computes.
    "e44": ("examples/44-recursive-tree.tuck", "m_44_recursive_tree", 0),
    # Every check in it returns its own code; 0 is all of them holding.
    "e48": ("examples/48-slab-references.tuck", "m_48_slab_references", 0),
    # The program of docs/safer-logic.md.
    "e49": ("examples/49-chat-door.tuck", "m_49_chat_door", 22),
    # 5 packets' frames and headers in one arena, then one reset.
    "e13": ("examples/13-arena-mem.tuck", "m_13_arena_mem", 55),
  }

  var work: seq[Work]
  for (name, body) in cases.items:
    work.add Work(name: name, body: body)
  for (tag, spec) in examples.items:
    let (src, binary, want) = spec
    work.add Work(name: tag, body: example, src: src, binary: binary, want: want)

  let failures = runParallel(work)

  # Reported in the same shape as the DSL suites so the runner's summary line
  # matches uniformly. This suite asserts with explicit failures rather than
  # the harness's counters, so the count is its own.
  t.failed = failures
  if failures == 0:
    echo "cli_smoke.sh: all passed, 0 failed"
  else:
    echo "cli_smoke.sh: " & $failures & " failed"
