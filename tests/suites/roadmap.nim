## ROADMAP.md's status claims, as assertions (2026-10-26).
##
## A roadmap row is prose, and it goes stale the day the work lands: this pass
## found `mod::Type`, recursive types, hashing, numeric sigils and memoization
## all still listed as missing, months after each was built. Each entry here
## states how a roadmap item behaves when it is BUILT, plus a marker:
##
##   featureDone     -> built; a permanent guard, like `bugFixed`.
##   featureMissing  -> not built: expected to fail, printed as a TODO. When
##                      it starts passing the suite fails and says so — flip
##                      the marker and correct the ROADMAP line it names.
##
## One short assertion per item, naming the ROADMAP section it checks. Deep
## coverage lives in each feature's own suite; this one answers "is the
## roadmap telling the truth" in a single run.

import std/[os, strutils]
import ../harness

proc doneItems(t: var T) =
  ## Items ROADMAP listed as missing, deferred or unverified, found built.

  # "## Missing — Stack-depth budgets `[stack: N]` §6.2". Retired instead:
  # `[no_recursion]` forbids recursion below a fn, `[recursion: N]` traps
  # beyond N nested calls, and `[stack: N]` itself says so (TK-EF06).
  t.src """
fn deep({n: int}) -> int [stack: 64]:
  return n

fn main() -> int:
  return {n: 1} deep
"""
  t.quietly: t.badCheck "§6.2 stack budgets: [stack: N] is retired", "retired"
  t.featureDone "§6.2 stack budgets: [stack: N] is retired"
  t.src """
fn walk({n: int}) -> int [recursion: 5]:
  if n == 0:
    return 0
  return {n: n - 1} walk + 1

fn main() -> int:
  return {n: 3} walk
"""
  t.quietly: t.hostRuns "§6.2 stack budgets: [recursion: N] replaces it", 3
  t.featureDone "§6.2 stack budgets: [recursion: N] replaces it"

  # "## Missing — Visibility ... STILL MISSING: `mod::Type` in a TYPE position".
  t.src """
import geo

fn main() -> int:
  let p: geo::Point = {x: 3, y: 4} Point
  return p.x + p.y
"""
  t.addFile "geo.tuck", "type Point:\n  x: int\n  y: int\n"
  t.quietly: t.runs "Visibility: mod::Type in a type position", 7
  t.featureDone "Visibility: mod::Type in a type position"

  # "### Deferred — #11 recursive types".
  t.src """
type Expr:
  | Num({value: int})
  | Add({left: Expr, right: Expr})

fn total({e: Expr}) -> int:
  match e:
    Num: return e.value
    Add: return {e: e.left} total + {e: e.right} total

fn main() -> int:
  let a = Expr.Num {value: 3}
  let s = Expr.Add {left: a, right: a}
  return {e: s} total
"""
  t.quietly: t.hostRuns "Deferred #11: recursive sum types", 6
  t.featureDone "Deferred #11: recursive sum types"

  # "### Deferred — #12 hashing".
  t.src """
import hash

fn main() -> int:
  let a = {data: "abc"} hash
  let b = {data: "abc"} hash
  let c = {data: "abd"} hash
  if a == b and a != c:
    return 0
  return 1
"""
  t.quietly: t.hostRuns "Deferred #12: std/hash", 0
  t.featureDone "Deferred #12: std/hash"

  # "### Deferred — #16 numeric sigils": `~T` may lose, `^T` cannot.
  t.src """
fn main() -> int:
  let wide: u32 = 300
  let narrow = wide ~u8
  return narrow ^int
"""
  t.quietly: t.hostRuns "Deferred #16: numeric sigils ~T and ^T", 44
  t.featureDone "Deferred #16: numeric sigils ~T and ^T"

  # "### Deferred — #69" and S4.1's "fn memo BUILT": both said, one row each.
  t.src """
fn memo(64) fib({n: int}) -> int [pure]:
  if n < 2:
    return n
  return {n: n - 1} fib + {n: n - 2} fib

fn main() -> int:
  return {n: 40} fib % 256
"""
  t.quietly: t.hostRuns "Deferred #69: fn memo", 203
  t.featureDone "Deferred #69: fn memo"

  # "### Deferred — #74": an actor's liveness, answered by its drain loop.
  t.src """
actor Counter [queue: 16]:
  total: int = 0

  on add({n: int}):
    total += n

fn main() -> int:
  Counter send add {n: 1}
  if not Counter.alive {withinMs: 500}:
    return 1
  return 0
"""
  t.quietly: t.hostRuns "Deferred #74: Actor.alive", 0
  t.featureDone "Deferred #74: Actor.alive"

  # "## Partial — Type composition `+` | conflict detection unverified".
  t.src """
type A:
  x: int
type B:
  x: str
type C = A + B

fn main() -> int:
  return 0
"""
  t.quietly: t.badCheck "Partial: composition detects a field clash", "TK-TY05"
  t.featureDone "Partial: composition detects a field clash"

  # "## Partial — Static transition checking ... Ceilings: match arms
  # single-line". A multi-line arm narrows the same as a one-line one.
  t.src """
type Door:
  | Closed
  | Open
  | Locked
  transitions:
    Closed -> Open
    Open -> Closed
    Closed -> Locked
    Locked -> Closed

fn step({start: Door}) -> int:
  var d = start
  match d:
    Open:
      let x = 1
      d = Door.Locked
    _: return 0
  return 1

fn main() -> int:
  return 0
"""
  t.quietly: t.badCheck "Partial: transitions narrow inside a multi-line arm",
                        "Open -> Locked"
  t.featureDone "Partial: transitions narrow inside a multi-line arm"

  # "S3.2 — D: `[saturating]`". 70000 clamps to 65535 on every backend.
  t.src """
type SafeRPM = u16 [saturating]

fn main() -> int:
  let over = 70000 SafeRPM
  if over == 65535 SafeRPM:
    return 0
  return 1
"""
  t.quietly: t.hostRuns "S3.2: [saturating] clamps on every backend", 0
  t.featureDone "S3.2: [saturating] clamps on every backend"

  # "S5.1 — #22 callParamsFor pending fns". A pending fn's payload now
  # explodes like any fn's (A96).
  t.src """
pending:
  fn put({a: int, b: str}) -> int

fn main() -> int:
  let q = {a: 2, b: "y"}
  return q put + 5
"""
  t.quietly: t.hostRuns "S5.1 #22: call params for pending fns", 5
  t.featureDone "S5.1 #22: call params for pending fns"

proc crossModuleItems(t: var T) =
  ## "### S6 — R13 ... an interface as a generic fn's bound ... Not yet:
  ## calling such a fn from another module". Built 2026-10-27: the clone is
  ## made in the CALLING module, the usual shape being a library declaring
  ## the interface and the fn, an app declaring the object. Here both: an
  ## object of the app, one of a third module, and the library's own helper
  ## called from the generic body.
  t.src """
import audio
import codecs

object Mp3:
  satisfies AudioSource
  bitrate: int
  fn sampleRate({self: Mp3}) -> int:
    return 44100

fn main() -> int:
  let m = Mp3{bitrate: 3}
  let f = Flac{bits: 16}
  return {a: m} rateOf + {a: f} rateOf + {} flacRate
"""
  t.addFile "audio.tuck", """
interface AudioSource:
  fn sampleRate({self: Self}) -> int

fn khz({hz: int}) -> int:
  return hz /i 1000

fn rateOf[T: AudioSource]({a: T}) -> int:
  return {hz: a.sampleRate} khz
"""
  t.addFile "codecs.tuck", """
import audio

object Flac:
  satisfies AudioSource
  bits: int
  fn sampleRate({self: Flac}) -> int:
    return 96000

fn flacRate() -> int:
  let f = Flac{bits: 24}
  return {a: f} rateOf
"""
  t.quietly: t.hostRuns "R13: an interface-bounded generic called across modules", 236
  t.featureDone "R13: an interface-bounded generic called across modules"

proc missingItems(t: var T) =
  ## Items ROADMAP lists as not built, still not built.

  # "Message priority (owner, 2026-09-28) ... `on reset() [urgent]:`". Built
  # 2026-10-27; what it DOES (jumps the queue, on every backend and actor
  # mode) is asserted in `mailbox_full`.
  t.src """
actor Box:
  n: int = 0

  on bump():
    n += 1

  on reset() [urgent]:
    n = 0

fn main() -> int:
  return 0
"""
  t.quietly: t.okCheck "Message priority: an [urgent] handler"
  t.featureDone "Message priority: an [urgent] handler"

  # "## Partial — Resource registry ... MISSING: §7.4's static
  # acquire-must-finish check". Built 2026-10-27 as a warning (TK-RS12), the
  # build-time twin of the OPEN RESOURCES report at exit: a handle whose only
  # use is `.ok`.
  t.src """
resources:
  conn [cap: 4]

extern:
  fn dial({port: int}) -> int [io]

fn leak({port: int}) -> int [io, resource: conn]:
  let raw = {port: port} dial
  let h = acquire raw, conn
  if h.ok:
    return 1
  return 0

fn main() -> int:
  return 0
"""
  t.quietly: t.checkSays "§7.4: an acquire never finished is reported", "TK-RS12"
  t.featureDone "§7.4: an acquire never finished is reported"

proc registryItems(t: var T) =
  ## "## Partial — Event registry" (2026-11-22). The registry is the planned
  ## home of hardware interrupts on bare metal (docs/bare-metal/
  ## DESIGN-interrupt-events.md), so what it does today is pinned before it is extended.
  ## Until this, it had no behavioural assertion at all (LANGUAGE-OVERVIEW §15).
  t.src """
import console

registry AppEvents:
  | Tick({n: int})
  | Byte({b: u8})

on AppEvents.Tick({n: int}) [io: console]:
  {text: "tick"} console::printLine

on AppEvents.Byte({b: u8}) [io: console]:
  {text: "byte"} console::printLine

fn main() -> int [io]:
  AppEvents.raise Tick {n: 1}
  AppEvents.raise Byte {b: 7}
  return 3
"""
  t.quietly: t.hostRuns "Part 10: raise runs the handler, on every backend", 3,
                        "tick\\s+byte"
  t.featureDone "Part 10: raise runs the handler, on every backend"

  # Spec Part 10: "Multiple handlers for the same event are permitted and
  # called in declaration order". Run-gated in event_registry.
  t.src """
registry AppEvents:
  | Tick({n: int})

on AppEvents.Tick({n: int}):
  let a = n

on AppEvents.Tick({n: int}):
  let b = n

fn main() -> int:
  AppEvents.raise Tick {n: 1}
  return 0
"""
  t.quietly: t.okCheck "Part 10: two handlers for one event"
  t.featureDone "Part 10: two handlers for one event"

  # Spec Part 10, Query: `AppEvents.latest is LowMemory`. Run-gated in
  # event_registry.
  t.src """
registry AppEvents:
  | Tick({n: int})

on AppEvents.Tick({n: int}):
  let a = n

fn main() -> int:
  AppEvents.raise Tick {n: 1}
  if AppEvents.latest is Tick:
    return 1
  return 0
"""
  t.quietly: t.okCheck "Part 10: latest queries the last raised event"
  t.featureDone "Part 10: latest queries the last raised event"

  # Spec Part 10: a handler lives "in a manager or actor". Run-gated in
  # event_registry.
  t.src """
registry AppEvents:
  | Tick({n: int})

actor Counter [queue: 8]:
  total: int = 0
  on AppEvents.Tick({n: int}):
    total += n

fn main() -> int:
  AppEvents.raise Tick {n: 2}
  return 0
"""
  t.quietly: t.okCheck "Part 10: an actor handles a registry event"
  t.featureDone "Part 10: an actor handles a registry event"

proc metalItems(t: var T) =
  ## docs/bare-metal/ROADMAP.md "Where it stands" and Phase 1, pinned where a
  ## check or an emit can say it without QEMU (the QEMU half is in
  ## metal_runtime, sim_tick and crash_decode). Items whose spelling waits on
  ## the owner's design round (interrupt binding, w1c fields, priorities)
  ## have no assertion yet: there is nothing to write until the syntax is.

  # "`critical:` saves/restores PRIMASK and restores on every exit".
  t.src """
register FLAG at 0x20000100:
  VALUE: bits 0..7 [read, write]

fn early({x: int}) -> int:
  critical:
    if x > 0:
      return 1
    FLAG.VALUE = 3
  return 0

fn main() -> int:
  return {x: 1} early
"""
  t.quietly: t.emits "Bare metal: critical: restores the mask on every exit",
                     "finally:\\s+tuckCriticalExit\\(tuckCs"
  t.featureDone "Bare metal: critical: restores the mask on every exit"
  t.quietly: t.emits "Bare metal: a register field write is volatile",
                     "tuckVolatileStore"
  t.featureDone "Bare metal: a register field write is volatile"

  # "interrupt code is strict and complete under any policy" (TK-PO04).
  t.src """
fn helper({n: int}) -> int [irq_safe, no_alloc]:
  ...

fn isr() [irq, irq_safe, no_alloc]:
  let x = {n: 1} helper
  return

fn main() -> int:
  return 0
"""
  t.quietly: t.badCheck "Bare metal: interrupt code may not reach a stub",
                        "TK-PO04"
  t.featureDone "Bare metal: interrupt code may not reach a stub"

  # "TK-EF11 (no I/O, waits or allocation inside critical:)".
  t.src """
extern [impl: nim "./host_sim/hal_shim", odin "./host_sim", d "./host_sim/hal_shim"]:
  fn say({text: str}) -> void [io]

fn main() -> int [io]:
  critical:
    {text: "hi"} say
  return 0
"""
  t.quietly: t.badCheck "Bare metal: no I/O inside critical:", "TK-EF11"
  t.featureDone "Bare metal: no I/O inside critical:"

  # Roadmap 1.3: "stage10 compiles with no annotation (two spawn sites,
  # count inferred)" under --frames:static. Refused today: each fire-and-
  # forget spawn's frame comes from the heap.
  t.src """
task worker({id: int}) -> void [io]:
  return

fn main() -> int [io]:
  {id: 1} worker
  {id: 2} worker
  return 0
"""
  let name13 = "Bare metal 1.3: two spawn sites build under --frames:static"
  let idx = t.needCmd(@["./tuck", "c", t.curDir / "t.tuck", "--frames:static",
                        "--concurrency:stackless", "-o:" & t.curDir,
                        "--root:" & t.root], vEmit)
  t.quietly:
    if t.phase != pCollect:
      let (rc, text) = t.resultOf(idx)
      if rc == 0: t.ok name13 else: t.no name13, text
  t.featureMissing name13

proc cmdItem(t: var T, name: string, argv: seq[string], verb: Verb,
             check: proc (rc: int, text: string): bool) =
  ## One raw-command roadmap claim: run `argv`, judge it with `check`.
  let idx = t.needCmd(argv, verb)
  t.quietly:
    if t.phase != pCollect:
      if t.skippedCmd(idx): t.skip name
      else:
        let (rc, text) = t.resultOf(idx)
        if check(rc, text): t.ok name else: t.no name, text

proc otherBackendLib(t: var T, tuckFile, flag, libDir: string) =
  ## Android step 9 for one backend: `tuck b --lib FLAG` writes libt.so.
  ## SKIPs where that backend's compiler is not installed.
  let n9 = "Android step 9: tuck b --lib " & flag & " builds the same library"
  for b in libBackends():
    if b.flag != flag: continue
    if b.missing != "":
      if t.phase != pCollect: t.skipBackend(b, n9)
      return
    t.cmdItem(n9, @["sh", "-c", (if b.pathDir != "": "PATH=" & quoteShell(b.pathDir) &
                    ":$PATH " else: "") & "./tuck b " & quoteShell(tuckFile) & " --lib " &
                    flag & " -o:" & quoteShell(libDir) & " --root:" & quoteShell(t.root)], vBuild,
      proc (rc: int, text: string): bool =
        rc == 0 and fileExists(libDir / "libt.so"))
    t.featureDone n9

proc androidItems(t: var T) =
  ## docs/android/DESIGN.md, one claim per implementation step that can be
  ## asserted without Android (steps 1-6), `tuck droid doctor` (step 7),
  ## `tuck droid new` (step 8), the other backends (9), compound types (10)
  ## and release builds (11).
  ## The deep coverage goes in each step's own suite as it lands.
  t.src """
public:
  onTap

fn onTap({x: int, y: int}) -> int:
  return x + y

fn helper({n: int}) -> int:
  return n
"""
  let tuckFile = t.curDir / "t.tuck"
  let outDir = t.curDir / "android-out"

  # Step 1: the interface report names each public fn's C symbol, and only those.
  let n1 = "Android step 1: tuck iface --json reports the public: surface"
  t.cmdItem(n1, @["./tuck", "iface", tuckFile, "--json", "--root:" & t.root], vCheck,
    proc (rc: int, text: string): bool =
      rc == 0 and "\"tuck_t_onTap\"" in text and "tuck_t_helper" notin text)
  t.featureDone n1

  # Step 2: a host shared library carrying the public fns as C symbols.
  let n2 = "Android step 2: tuck b --lib builds a host shared library"
  t.cmdItem(n2, @["./tuck", "b", tuckFile, "--lib", "-o:" & outDir,
                  "--root:" & t.root], vBuild,
    proc (rc: int, text: string): bool =
      rc == 0 and fileExists(outDir / "libt.so"))
  t.featureDone n2

  # Step 3: the c-header template renders the report into a header.
  let n3 = "Android step 3: tuck gen --with:c-header writes the C header"
  t.cmdItem(n3, @["./tuck", "gen", tuckFile, "--with:c-header", "-o:" & outDir,
                  "--root:" & t.root], vEmit,
    proc (rc: int, text: string): bool =
      rc == 0 and fileExists(outDir / "t.h") and
        "tuck_t_onTap" in readFile(outDir / "t.h"))
  t.featureDone n3

  # Step 4: h2tuck reads a header back as extern declarations. It drives
  # clang, so the claim is asserted only where clang is (the h2tuck suite
  # SKIPs the same way).
  if findExe("clang") != "":
    let n4 = "Android step 4: tuck h2tuck turns a C header into Tuck externs"
    t.cmdItem(n4, @["./tuck", "h2tuck", t.root / "examples" / "cffi" / "point.h"],
      vCheck,
      proc (rc: int, text: string): bool =
        rc == 0 and "fn takesPoint({p: Point}) -> i32" in text)
    t.featureDone n4

  # Step 5: Kotlin bindings and their JNI glue (run on a JVM in lib_jvm).
  let n5 = "Android step 5: tuck gen --with:kotlin-jni writes Kotlin bindings and JNI glue"
  t.cmdItem(n5, @["./tuck", "gen", tuckFile, "--with:c-header,kotlin-jni",
                  "-o:" & outDir, "--root:" & t.root], vEmit,
    proc (rc: int, text: string): bool =
      rc == 0 and fileExists(outDir / "t.kt") and
        "fun onTap(x: Long, y: Long): Long" in readFile(outDir / "t.kt") and
        "RegisterNatives" in readFile(outDir / "t_jni.c"))
  t.featureDone n5

  # Step 6: TuckHost — an extern the app supplies, through a table it installs.
  t.addFile "h.tuck", "public:\n  go\n\nextern:\n  fn ask({q: int}) -> int [io]\n\n" &
    "fn go({n: int}) -> int [io]:\n  return {q: n} ask\n"
  let n6 = "Android step 6: TuckHost — the app supplies extern fns through an installed table"
  t.cmdItem(n6, @["./tuck", "gen", t.curDir / "h.tuck", "--with:c-header,kotlin-jni",
                  "-o:" & outDir, "--root:" & t.root], vEmit,
    proc (rc: int, text: string): bool =
      rc == 0 and fileExists(outDir / "h.kt") and
        "interface TuckHost" in readFile(outDir / "h.kt") and
        "void tuck_h_install(const tuck_h_Host* host);" in readFile(outDir / "h.h"))
  t.featureDone n6

  # Step 7: doctor reports each tool a --lib build needs, never failing on
  # what is merely absent (exit 0 or 1, not a usage error).
  let n7 = "Android step 7: tuck droid doctor checks the toolchain"
  t.cmdItem(n7, @["./tuck", "droid", "doctor", "--for:lib"], vCheck,
    proc (rc: int, text: string): bool =
      rc in [0, 1] and "C compiler" in text)
  t.featureDone n7

  # Step 8, the half that needs no SDK: `new` writes a project whose Gradle
  # build calls tuck before compiling. (The APK and `--run` are by hand:
  # suite droid_app proves `--prepare`, DESIGN.md §10 the rest.)
  let proj = t.curDir / "droidproj"
  let n8 = "Android step 8: tuck droid new writes the Gradle envelope"
  t.cmdItem(n8, @["sh", "-c", "rm -rf " & quoteShell(proj) & " && ./tuck droid new " &
                  quoteShell(proj)], vCheck,
    proc (rc: int, text: string): bool =
      rc == 0 and fileExists(proj / "droidproj.tuck") and
        "--prepare" in readFile(proj / "app" / "build.gradle.kts"))
  t.featureDone n8

  # Step 9: the same library from the Odin and D backends (lib_odin.nim,
  # lib_d.nim); lib_build and lib_jvm call it on all three.
  t.otherBackendLib(tuckFile, "--odin", t.curDir / "android-odin")
  t.otherBackendLib(tuckFile, "--dlang", t.curDir / "android-d")

  # Step 10: records, enums, sums and lists cross (DESIGN.md §4b): a listed
  # fn taking a record is an export, not TK-LB01.
  t.addFile "r.tuck", "public:\n  norm\n\ntype Point:\n  x: f64\n  y: f64\n\n" &
    "fn norm({p: Point}) -> f64:\n  return p.x * p.x + p.y * p.y\n"
  let n10 = "Android step 10: a record crosses the C boundary"
  t.cmdItem(n10, @["./tuck", "iface", t.curDir / "r.tuck", "--json", "--root:" & t.root], vCheck,
    proc (rc: int, text: string): bool =
      rc == 0 and "\"record\"" in text and "tuck_r_norm" in text)
  t.featureMissing n10

  # Step 11: release builds (DESIGN.md §9a): the envelope targets API 36 and
  # signs its release build from keystore.properties.
  let n11 = "Android step 11: the envelope targets API 36 and signs release builds"
  t.cmdItem(n11, @["sh", "-c", "cat " & quoteShell(proj / "app" / "build.gradle.kts")], vCheck,
    proc (rc: int, text: string): bool =
      rc == 0 and "targetSdk = 36" in text and "keystore.properties" in text)
  t.featureMissing n11

proc run*(t: var T) =
  ## Registers every ROADMAP claim as an assertion of the built behaviour,
  ## marked `featureDone` (a guard) or `featureMissing` (expected to fail).
  t.doneItems()
  t.crossModuleItems()
  t.missingItems()
  t.registryItems()
  t.metalItems()
  t.androidItems()
  t.finish()
