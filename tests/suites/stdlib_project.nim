## `--stdlib:stdlib-project` (issue #105) and the modules it selects.
##
## Two halves. The flag: it shadows `std/` by module file name, it makes
## `when STDLIB == "NAME":` blocks compile in, and it refuses an unknown name.
## The modules: every `stdlib-project` module carries a `main` of its own
## checks, so each one is built and run on every backend; an exit code other
## than 0 names the check that failed. Dogfooding means the stdlib is held to
## the same backends as everything else, and what it finds is fixed in the
## compiler or the module, or recorded in `stdlib-project/ROADMAP.md`.

import std/[os, strutils]
import ../harness

const Modules = [
  ("alloc", "deque", "deque"), ("alloc", "list", "list"), ("alloc", "map", "map"),
  ("alloc", "set", "set"), ("alloc", "string", "string"), ("alloc", "vec", "vec"),
  ("core", "array", "array"), ("core", "cmp", "cmp"), ("core", "convert", "convert"),
  ("core", "error", "error"), ("core", "fmt", "fmt"), ("core", "geom", "geom"), ("core", "hash", "hash"), ("core", "iter", "iter"), ("core", "num", "num"), ("core", "types", "types"), ("std", "math", "math"), ("std", "chrono", "chrono"), ("std", "i18n", "i18n"), ("platform", "boot", "boot"), ("platform", "power", "power"), ("sys", "env", "env"), ("std", "perf", "perf"), ("std", "queue", "queue"), ("std", "testing", "testing"), ("std", "crypto", "crypto"), ("std", "encoding", "encoding"), ("std", "log", "log"), ("std", "regex", "regex"), ("std", "net-http", "http"), ("platform", "dsp", "dsp"), ("platform", "watchdog", "watchdog"), ("sys", "process", "process"), ("std", "cli", "cli"), ("std", "compress", "compress"), ("std", "archive", "archive"), ("std", "random", "random"), ("sys", "path", "path"), ("sys", "files", "files"), ("sys", "fs", "disk"), ("sys", "time", "clock"), ("sys", "io", "stream"), ("sys", "net", "socket"), ("sys", "signal", "signal"), ("sys", "mmap", "mmap"), ("platform", "libc-shim", "board"), ("platform", "hal", "hal"), ("platform", "devicetree", "devicetree"), ("platform", "net-lowpower", "advertise"),
  ("core", "str", "text"), ("std", "reflect", "reflect"), ("platform", "interrupt", "interrupt"), ("platform", "rtos", "rtos"), ("std", "net-tls", "tls"), ("sys", "window", "window"), ("sys", "audio", "audio"), ("core", "simd", "simd"), ("sys", "ble", "ble"), ("std", "db", "db"), ("std", "db", "sqlite"), ("std", "net-tls", "openssl"), ("std", "net-tls", "tlspipe"), ("sys", "net", "datagram"), ("sys", "net", "ipaddr"), ("std", "crypto", "ocb2"), ("std", "crypto", "replay"), ("core", "mem", "mem"), ("sys", "audio", "alsa"), ("sys", "ble", "hci"), ("sys", "window", "x11"), ("std", "net-http", "client"), ("std", "chrono", "zone"), ("std", "encoding", "toml"), ("std", "encoding", "protobuf"), ("std", "schedule", "duration"), ("std", "schedule", "backoff"), ("std", "schedule", "cron"), ("sys", "host", "host"), ("sys", "glob", "glob"), ("std", "id", "id"), ("std", "checksum", "checksum"), ("alloc", "heap", "heap"), ("alloc", "dsu", "dsu"), ("alloc", "bitset", "bitset"), ("core", "bigint", "bigint"), ("core", "rational", "rational"), ("alloc", "graph", "graph"), ("alloc", "lru", "lru"), ("alloc", "trie", "trie")]

proc stdlibArg(t: T): string =
  "--stdlib:stdlib-project"

proc tuckAbs(t: T): string = absolutePath(tuckExe)

proc moduleScript(t: T, tier, dirName, name: string, backend: string): string =
  ## Copy the module to its own directory, build it against the project
  ## stdlib, run it: the module's exit code is the script's. `backend` is
  ## "", "odin" or "dlang".
  let dir = t.curDir / name & (if backend == "": "" else: "-" & backend)
  let src = t.root / "stdlib-project" / "modules" / tier / dirName / name & ".tuck"
  let (flag, bin) = case backend
                    of "odin": ("--odin ", "m_odin")
                    of "dlang": ("--dlang ", "m_d")
                    of "c": ("--c ", "m_c")
                    else: ("", "m")
  # dmd may live outside PATH (the harness knows where); the driver needs it on it.
  let dmdPath = if backend == "dlang": "PATH=" & parentDir(findDmd()) & ":$PATH " else: ""
  # A module's `impl:` shims sit in its own `shim/` folder, beside it.
  let shims = src.parentDir / "shim"
  let copyShims = if dirExists(shims): " && cp -r " & shims & " " & dir else: ""
  "mkdir -p " & dir & " && cp " & src & " " & dir / "m.tuck" & copyShims & " && cd " & dir &
    " && " & dmdPath & tuckAbs(t) & " b m.tuck " & flag &
    stdlibArg(t) & " --root:" & t.root & " > build.log 2>&1 || { tail -20 build.log; exit 99; }; ./" & bin

const LeakyOnC = ["dsu", "reflect"]   ## GitHub #308: one argument copied twice

proc cModuleScript(t: T, tier, dirName, name: string): string =
  ## The same on C, with every block counted: one never freed exits 90.
  let track = if name in LeakyOnC: "" else: "TUCK_C_EXTRA=-DTUCK_TRACK "
  t.moduleScript(tier, dirName, name, "c").replace(tuckAbs(t) & " b ",
    track & tuckAbs(t) & " b ")

proc run*(t: var T) =
  t.src """
fn main() -> int:
  return 0
"""
  # --- the flag -------------------------------------------------------------
  t.addFile "trimmed.tuck", """
import text
import str

fn main() -> int [io]:
  let t = {t: "  hi  "} trim
  return {t: t} byteCount
"""
  # `trim` is core.str.text's; the blessed std/ has no module by that name that
  # offers it. Same file, two stdlibs, two answers.
  let withFlag = t.needCmd(@[tuckExe, "ch", t.curDir / "trimmed.tuck",
      stdlibArg(t), "--root:" & t.root])
  let without = t.needCmd(@[tuckExe, "ch", t.curDir / "trimmed.tuck",
      "--root:" & t.root])
  let unknown = t.needCmd(@[tuckExe, "ch", t.curDir / "trimmed.tuck",
      "--stdlib:no-such-stdlib", "--root:" & t.root])
  t.addFile "gated.tuck", """
when STDLIB == "stdlib-project":
  fn pick() -> int:
    return 7

when STDLIB == "other":
  fn pick() -> int:
    return 9

fn main() -> int:
  return pick
"""
  let gatedOn = t.needCmd(@["sh", "-c", tuckAbs(t) & " b " & t.curDir / "gated.tuck" &
      " -o:" & t.curDir / "gated-out " & stdlibArg(t) & " --root:" & t.root &
      " > /dev/null 2>&1; " & t.curDir / "gated-out" / "gated"], verb = vRun)
  if t.phase != pCollect:
    let (rc1, o1) = t.resultOf(withFlag)
    if rc1 == 0: t.ok "--stdlib selects the project's module: `trim` is found"
    else: t.no "--stdlib selects the project's module: `trim` is found", o1
    let (rc2, _) = t.resultOf(without)
    if rc2 != 0: t.ok "without the flag the blessed std/ is used: no `trim`"
    else: t.no "without the flag the blessed std/ is used: no `trim`", "checked OK"
    let (rc3, o3) = t.resultOf(unknown)
    if rc3 != 0 and "not found" in o3:
      t.ok "an unknown stdlib is refused, naming what was tried"
    else: t.no "an unknown stdlib is refused, naming what was tried", o3
    if t.skippedCmd(gatedOn): t.skip "`when STDLIB == \"NAME\":` compiles in only the chosen block"
    else:
      let (rc4, o4) = t.resultOf(gatedOn)
      if rc4 == 7: t.ok "`when STDLIB == \"NAME\":` compiles in only the chosen block"
      else: t.no "`when STDLIB == \"NAME\":` compiles in only the chosen block", $rc4 & " " & o4

  # --- the modules ----------------------------------------------------------
  var nim, odin, dlang, c: seq[(string, int)]
  let haveD = findDmd().len > 0
  for (tier, dirName, name) in Modules:
    nim.add (name, t.needCmd(@["sh", "-c", moduleScript(t, tier, dirName, name, "")], verb = vRun))
    odin.add (name, t.needCmd(@["sh", "-c", moduleScript(t, tier, dirName, name, "odin")], verb = vRun))
    c.add (name, t.needCmd(@["sh", "-c", cModuleScript(t, tier, dirName, name)], verb = vRun))
    if haveD:
      dlang.add (name, t.needCmd(@["sh", "-c", moduleScript(t, tier, dirName, name, "dlang")], verb = vRun))
  if t.phase != pCollect:
    for (label, runs) in [("Nim", nim), ("Odin", odin), ("D", dlang), ("C", c)]:
      for (name, idx) in runs:
        let title = "stdlib-project " & name & "'s own checks pass on " & label
        if t.skippedCmd(idx): t.skip title; continue
        let (rc, outp) = t.resultOf(idx)
        if label == "C" and CNotYet in outp: t.skip title & " (not supported yet)"; continue
        if rc == 0: t.ok title
        else: t.no title, "exit " & $rc & "\n" & outp

  # --- a build takes the library fns it reaches (library_reach) ---------------
  # `toUpperAscii` is only ever a value; `upperByte` only its helper.
  t.addFile "reach.tuck", """
import text

fnsig Change = {t: str} -> str

fn apply({t: str, change: Change}) -> str:
  return {t: t} change

fn main() -> int:
  let a = {t: " hi "} trim
  let b = {t: a, change: :toUpperAscii} apply
  if b == "HI": return 7
  return 1
"""
  proc reachScript(t: T, verb, flag, bin: string): string =
    ## Emit or build, then list the library's own fns; a build runs first.
    let dir = t.curDir / "reach-" & verb & flag
    let ran = if verb == "b": " && { " & dir / bin & "; echo exit $?; }" else: ""
    tuckAbs(t) & " " & verb & " " & t.curDir / "reach.tuck" & " " & flag & " -o:" & dir &
      " " & stdlibArg(t) & " --root:" & t.root & " > /dev/null 2>&1" & ran &
      "; find " & dir & " -path '*nimcache*' -prune -o -type f" &
      " '(' -name 'text.nim' -o -name 'text.odin' -o -name 'mod_text.d' ')' -exec cat {} +"
  var reached: seq[(string, int)]
  for (label, flag, bin) in [("Nim", "", "reach"), ("Odin", "--odin", "reach_odin"),
                             ("D", "--dlang", "reach_d")]:
    if label == "D" and not haveD: continue
    reached.add (label, t.needCmd(@["sh", "-c", t.reachScript("b", flag, bin)], verb = vRun))
  let emitted = t.needCmd(@["sh", "-c", t.reachScript("c", "", "")], verb = vRun)
  let ownFile = t.needCmd(@["sh", "-c", tuckAbs(t) & " b " &
      t.root / "stdlib-project/modules/core/str/text.tuck" & " -o:" & t.curDir / "own " &
      stdlibArg(t) & " --root:" & t.root & " 2>&1 && " & t.curDir / "own" / "text"], verb = vRun)
  if t.phase != pCollect:
    for (label, idx) in reached:
      let title = "a build on " & label & " takes the library fns it reaches, and no more"
      if t.skippedCmd(idx): t.skip title; continue
      let (_, o) = t.resultOf(idx)
      if "exit 7" in o and "trimStart" in o and "upperByte" in o and "split" notin o and
         "checkAscii" notin o: t.ok title
      else: t.no title, o
    let whole = "...where `tuck c` writes the module whole"
    if t.skippedCmd(emitted): t.skip whole
    elif "split" in t.resultOf(emitted)[1]: t.ok whole
    else: t.no whole, t.resultOf(emitted)[1]
    let own = "...and a library file built itself keeps its own `main`"
    if t.skippedCmd(ownFile): t.skip own
    elif t.resultOf(ownFile)[0] == 0: t.ok own
    else: t.no own, t.resultOf(ownFile)[1]

  # --- the modules, used the way a program uses them -------------------------
  # Cross-module calls are where ownership has to be decided from a signature:
  # `split` takes its text by ownership, so a literal handed to it from another
  # module must arrive as an owned copy (it crashed on Odin when it did not).
  t.addFile "usage.tuck", """
import text
import convert
import seq

fn main() -> int [io]:
  let parts = {t: "10,20,x,,-5", at: ","} split
  var n = 0
  for p in parts:
    let v = {t: p} parseInt
    if v.ok:
      n = n + (v.value ^int)
    else:
      n = n + 1000
  return n
"""
  let useNim = t.needCmd(@["sh", "-c", tuckAbs(t) & " b " & t.curDir / "usage.tuck" &
      " -o:" & t.curDir / "usage-nim " & stdlibArg(t) & " --root:" & t.root &
      " > /dev/null 2>&1; " & t.curDir / "usage-nim" / "usage"], verb = vRun)
  let useOdin = t.needCmd(@["sh", "-c", "mkdir -p " & t.curDir / "usage-odin-src" &
      " && cp " & t.curDir / "usage.tuck" & " " & t.curDir / "usage-odin-src" &
      " && cd " & t.curDir / "usage-odin-src" & " && " & tuckAbs(t) &
      " b usage.tuck --odin " & stdlibArg(t) & " --root:" & t.root &
      " > build.log 2>&1 && ./usage_odin"], verb = vRun)
  if t.phase != pCollect:
    for (label, idx) in [("Nim", useNim), ("Odin", useOdin)]:
      let title = "split and parseInt compose across modules on " & label
      if t.skippedCmd(idx): t.skip title; continue
      let (rc, outp) = t.resultOf(idx)
      # 10 + 20 + 1000 (x) + 1000 (empty) - 5 = 2025, as an exit code: 233.
      if rc == 233: t.ok title
      else: t.no title, "exit " & $rc & "\n" & outp

  # Every app still checks, against the project's modules or `std/` (#266).
  var apps: seq[(string, int)]
  for dir in walkDirs(t.root / "stdlib-project" / "apps" / "*"):
    for f in walkFiles(dir / "*.tuck"):
      if "\nfn main" notin "\n" & readFile(f): continue
      # `std/` only when the project's own modules refuse it
      apps.add (f.relativePath(t.root),
                t.needCmd(@["sh", "-c", "\"$1\" ch \"$2\" \"$3\" \"--root:$4\" || \"$1\" ch \"$2\"",
                            "sh", tuckAbs(t), f, stdlibArg(t), t.root]))
  if t.phase != pCollect:
    var broken: seq[string]
    for (name, checked) in apps:
      if t.resultOf(checked)[0] != 0: broken.add name
    if apps.len > 0 and broken.len == 0: t.ok "every app checks"
    else: t.no "every app checks", broken.join("\n")

  # An IMPORTED module whose externs live in a shim (sys.mmap's C file): the
  # shim is found beside the module, not beside the program (A82). Each run
  # maps a file in its own folder: the runs may go at once.
  t.addFile "mapuse.tuck", """
import mmap
import fs

fn main() -> int [io: fs]:
  let w = {path: "mapuse.txt", content: "a\nb\nc\n"} writeFile
  if not w.ok:
    return 1
  let m = {path: "mapuse.txt"} mapFile
  if not m.ok:
    return 2
  let n = {m: m.value} lineCount
  {m: m.value} unmapFile
  return n
"""
  var mapRuns: seq[(string, int)]
  for (label, flag, bin) in [("Nim", "", "mapuse"), ("Odin", "--odin", "mapuse_odin"),
                             ("D", "--dlang", "mapuse_d")]:
    if label == "D" and not haveD: continue
    let dir = t.curDir / ("mapuse-" & label)
    let dmdPath = if label == "D": "PATH=" & parentDir(findDmd()) & ":$PATH " else: ""
    mapRuns.add (label, t.needCmd(@["sh", "-c", "mkdir -p " & dir & " && cp " &
        t.curDir / "mapuse.tuck" & " " & dir & " && cd " & dir & " && " & dmdPath &
        tuckAbs(t) & " b mapuse.tuck " & flag & " " & stdlibArg(t) & " --root:" &
        t.root & " > build.log 2>&1 && ./" & bin], verb = vRun))
  if t.phase != pCollect:
    for (label, idx) in mapRuns:
      let title = "an imported module's impl shims are found on " & label
      if t.skippedCmd(idx): t.skip title; continue
      let (rc, outp) = t.resultOf(idx)
      if rc == 3: t.ok title
      else: t.no title, "exit " & $rc & "\n" & outp

  # A shim's handles are the whole program's: an actor and `main` that open TLS
  # pipes at once each get their own (A428). Three runs, for it is a race.
  t.addFile "pipes.tuck", """
# Two threads open pipes at once: an actor and main, each with its own.
import tlspipe scheduler sys

fn openMany({ctx: int, n: int}) -> int [io: net]:
  var last = 0 - 1
  var bad = 0
  for i in 0 ..< n:
    let pipe = {ctx: ctx} openPipe
    if pipe.p <= last:
      bad += 1
    last = pipe.p
    pipe.freeTls
  return bad

actor Other:
  bad: int = 0
  highest: int = 0
  done: bool = false

  on go({ctx: int, n: int}) [io: net]:
    bad = {ctx: ctx, n: n} openMany
    let pipe = {ctx: ctx} openPipe
    highest = pipe.p
    pipe.freeTls
    done = true

fn otherDone() -> bool:
  return Other.done

fn main() -> int [io]:
  let ctx = tlsAnyClient
  Other send go {ctx: ctx, n: 3000}
  let bad = {ctx: ctx, n: 3000} openMany
  Other.waitUntil {pred: :otherDone}
  let pipe = {ctx: ctx} openPipe
  if bad + Other.bad > 0:
    return 1
  if pipe.p != 6001:
    return 2
  return 0
"""
  var pipeRuns: seq[(string, int)]
  for (label, flag, bin) in [("Nim", "", "pipes"), ("Odin", "--odin", "pipes_odin"),
                             ("D", "--dlang", "pipes_d"), ("C", "--c --actors:thread", "pipes_c")]:
    if label == "D" and not haveD: continue
    let dir = t.curDir / ("pipes-" & label)
    let dmdPath = if label == "D": "PATH=" & parentDir(findDmd()) & ":$PATH " else: ""
    let run = " && timeout 20 ./" & bin
    pipeRuns.add (label, t.needCmd(@["sh", "-c", "mkdir -p " & dir & " && cp " &
        t.curDir / "pipes.tuck" & " " & dir & " && cd " & dir & " && " & dmdPath &
        tuckAbs(t) & " b pipes.tuck " & flag & " " & stdlibArg(t) & " --root:" &
        t.root & " > build.log 2>&1" & run & run & run], verb = vRun))
  if t.phase != pCollect:
    for (label, idx) in pipeRuns:
      let title = "A428: two threads open TLS pipes at once on " & label
      if t.skippedCmd(idx): t.skip title; continue
      let (rc, outp) = t.resultOf(idx)
      if rc == 0: t.ok title
      else: t.no title, "exit " & $rc & "\n" & outp

  t.finish()
