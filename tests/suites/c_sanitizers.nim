## Programs on the C backend, under gcc's address and undefined-behaviour
## sanitizers and Tuck's own leak count (`-DTUCK_TRACK`).
##
## The other suites ask whether a program answers right. A write past a buffer
## or a read of freed memory can still answer right; here it stops the program
## with exit 97, and a block never freed with exit 90. The programs are ones the
## tree has anyway: the benchmarks, whose output is compared with the
## hand-written C beside them, the actor benchmarks and apps, the examples, and
## every `stdlib-project` module's own checks.
##
## A sanitizer sees only what runs. The thread sanitizer runs last, on actor
## programs: a word one actor reads of another's while it writes it must be
## an atomic load beside an atomic store (#424), or it reports a race.
##
## Skipped under `--concurrency:stackful`, where C has no tasks and everything
## else comes out the same, and where gcc has no sanitizer runtime, unless
## TUCK_REQUIRE_SANITIZERS=1 (CI).

import std/[algorithm, os, strutils]
import ../harness

const
  Flags = "-g -fsanitize=address,undefined -fno-sanitize-recover=undefined"
  Env = "ASAN_OPTIONS=exitcode=97 UBSAN_OPTIONS=exitcode=97:halt_on_error=1 "
  Caught = 97    ## a sanitizer stopped the program
  Leaked = 90    ## TUCK_TRACK: a block was never freed

proc shell(cmd: string): seq[string] = @["sh", "-c", cmd]

proc programs(dir, pattern: string): seq[string] =
  ## The `.tuck` files `pattern` names under `dir` that have a `main`.
  for f in walkPattern(dir / pattern):
    if "\nfn main" in "\n" & readFile(f): result.add f
  result.sort()

proc buildAndRun(t: T, src, dir, args: string): string =
  ## Build `src` in `dir` with the sanitizers, then run it there; its output
  ## goes to the file `out`, what a sanitizer reports to the log. A build that
  ## fails exits 99.
  let bin = src.extractFilename.changeFileExt("").replace("-", "_") & "_c"
  "mkdir -p " & dir & " && cd " & dir & " && { TUCK_CC=gcc TUCK_C_EXTRA='" &
    Flags & " -DTUCK_TRACK' " & absolutePath(tuckExe) & " b " & src &
    " --c --stdlib:stdlib-project --root:" & t.root &
    " --max-fn-lines:0 --max-complexity:0 -o:" & dir &
    " > build.log 2>&1 || { cat build.log; exit 99; }; } && " & Env &
    "timeout 60 ./" & bin & " " & args & " < /dev/null > out"

proc module(t: T, src: string): string =
  ## A `stdlib-project` module's own checks, in a copy beside its `shim/`.
  let dir = t.curDir / "mod-" & src.extractFilename.changeFileExt("")
  let shims = src.parentDir / "shim"
  "mkdir -p " & dir & " && cp " & src & " " & dir / "m.tuck" &
    (if dirExists(shims): " && cp -r " & shims & " " & dir else: "") &
    " && " & t.buildAndRun(dir / "m.tuck", dir, "")

proc benchmark(t: T, src: string): string =
  ## A benchmark at its small size, its output against the C reference's.
  let name = src.extractFilename.changeFileExt("")
  let size = readFile(src.parentDir / "size").splitLines[1]
  let dir = t.curDir / "game-" & name
  let reference = src.changeFileExt("c")
  t.buildAndRun(src, dir, size) & " && { gcc -O1 -w -o ref " & reference &
    " -lm || gcc -O1 -w -o ref " & reference & " -lm -lgmp; } && ./ref " & size &
    " | cmp - out"

type Case = tuple[name: string, idx: int, anyExit: bool]
  ## `anyExit`: the program's own exit code is its answer, checked elsewhere.

proc collectCases(t: var T): seq[Case] =
  proc add(t: var T, cases: var seq[Case], name, cmd: string, anyExit = false) =
    cases.add (name, t.needCmd(shell(cmd), verb = vRun), anyExit)
  for f in programs(t.root / "benches/game", "*/*.tuck"):
    if not fileExists(f.changeFileExt("c")): continue   # a variant, no reference
    t.add(result, "benchmark " & f.extractFilename, t.benchmark(f))
  for dir in ["benches/savina", "benches/apps", "examples"]:
    for f in programs(t.root / dir, "*.tuck"):
      let name = f.extractFilename.changeFileExt("")
      t.add(result, dir & "/" & name,
            t.buildAndRun(f, t.curDir / "run-" & name, ""), anyExit = true)
  for f in programs(t.root / "stdlib-project/modules", "*/*/*.tuck"):
    t.add(result, "stdlib-project " & f.extractFilename, t.module(f))

proc verdict(t: var T, c: Case) =
  let title = c.name & " is clean under the sanitizers"
  if t.skippedCmd(c.idx): t.skip title; return
  let (rc, outp) = t.resultOf(c.idx)
  if rc == 99 and CNotYet in outp: t.skip title & " (not supported on C yet)"
  elif rc == 0 or (c.anyExit and rc notin [Caught, Leaked, 99, 124]): t.ok title
  else: t.no title, "exit " & $rc & "\n" & outp

const
  ThreadFlags = "-g -fsanitize=thread"
  ThreadEnv = "TSAN_OPTIONS=exitcode=96:halt_on_error=1 "
  Raced = 96      ## the thread sanitizer saw a data race
  Peeks = """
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
  level: f64 = 0.0
  mail: int = 0
  on ask({n: int}):
    {n: n} report
  on noise():
    mail += 1
  on done0({n: int}):
    seen += n
    level = level + 0.5

fn allIn() -> bool:
  return Tally.adds == 100 and Hub.seen == 400 and Hub.level > 199.0

fn main() -> int [io]:
  for n in 0 ..< 100:
    Hub send ask {n: n}
    for k in 0 ..< 20:
      Hub send noise {}
  Tally.waitUntil {pred: :allIn}
  return 7
"""
    ## Tally's predicate reads Hub's words on Tally's thread, or worker, while
    ## Hub's handlers write them on Hub's, in an order the tasks and the noise
    ## set. With the words' stores plain, gcc's sanitizer saw a race in 2 of 10
    ## runs under thread and 3 of 10 under pool; so ten runs of each mode
    ## catch it almost always, and never report one that is not there.

proc raceRuns(t: T, name, flags: string): string =
  ## `Peeks` under the thread sanitizer, ten times: each must answer 7.
  let dir = t.curDir / "race-" & name
  "mkdir -p " & dir & " && cd " & dir & " && printf '%s' '" & Peeks & "' > peeks.tuck && " &
    "{ TUCK_CC=gcc TUCK_C_EXTRA='" & ThreadFlags & "' " & absolutePath(tuckExe) &
    " b peeks.tuck --c " & flags & " --root:" & t.root & " -o:" & dir &
    " > build.log 2>&1 || { cat build.log; exit 99; }; } && for i in 1 2 3 4 5 6 7 8 9 10; do " &
    ThreadEnv & "timeout 60 ./peeks_c > out 2>&1; r=$?; [ $r = 7 ] || { cat out; exit $r; }; done"

proc threadChecks(t: var T) =
  ## The thread sanitizer: a race written by hand is caught, and the actor
  ## programs have none.
  let dir = t.curDir / "race-canary"
  let canary = t.needCmd(shell("mkdir -p " & dir & " && cd " & dir & " && printf '%s' '" &
    "#include <pthread.h>\nstatic long n;\nstatic void *bump(void *a) { (void)a; n++; return 0; }\n" &
    "int main(void) { pthread_t t; pthread_create(&t, 0, bump, 0); n++; pthread_join(t, 0); return 0; }'" &
    " > race.c && gcc -w " & ThreadFlags & " race.c -o race -lpthread || exit 1; " &
    ThreadEnv & "./race 2> /dev/null; echo caught $?"), verb = vRun)
  let modes = [("thread", "--actors:thread"), ("pool", "--actors:pool --concurrency:stackless")]
  var runs: seq[int]
  for (name, flags) in modes:
    runs.add t.needCmd(shell(t.raceRuns(name, flags)), verb = vRun)
  if t.phase == pCollect: return
  const works = "the thread sanitizer catches a race written by hand"
  if t.skippedCmd(canary): t.skip works; return
  if "caught 96" notin t.resultOf(canary)[1]:
    if getEnv("TUCK_REQUIRE_SANITIZERS") == "1": t.no works, t.resultOf(canary)[1]
    else: t.skip works & " (gcc has no thread sanitizer runtime here)"
    return
  t.ok works
  for i, (name, _) in modes:
    let title = "an actor's words read by another, under --actors:" & name &
                ", are no data race (#424)"
    let (rc, outp) = t.resultOf(runs[i])
    if t.skippedCmd(runs[i]): t.skip title
    elif rc == 0: t.ok title
    else: t.no title, "exit " & $rc & (if rc == Raced: " (a race)" else: "") & "\n" & tailLines(outp, 12)

proc run*(t: var T) =
  t.src """
fn main() -> int:
  return 0
"""
  if not stacklessRun():
    t.skip "C under the sanitizers (stackful: the same C, without tasks)"
    return
  # The two mistakes the suite is for, written by hand: without them a build
  # that dropped the flags would pass every check below.
  let dir = t.curDir / "canary"
  let canary = t.needCmd(shell("mkdir -p " & dir & " && cd " & dir & " && printf '%s' '" &
    "#include <stdlib.h>\nint main(int c, char **v) { (void)v; int *p = malloc(4); " &
    "*p = c; free(p); return *p; }' > uaf.c && printf '%s' '" &
    "int main(int c, char **v) { (void)v; int n = 2147483647; n += c; return n == 0; }' > ovf.c" &
    " && gcc -w " & Flags & " uaf.c -o uaf && gcc -w " & Flags & " ovf.c -o ovf || exit 1; " &
    Env & "./uaf 2> /dev/null; a=$?; " & Env & "./ovf 2> /dev/null; echo caught $a $?"),
    verb = vRun)
  let cases = t.collectCases()
  t.threadChecks()
  if t.phase == pCollect: return
  const works = "the sanitizers stop a use after free and an overflow"
  if t.skippedCmd(canary): t.skip works
  elif "caught 97 97" in t.resultOf(canary)[1]: t.ok works
  elif getEnv("TUCK_REQUIRE_SANITIZERS") == "1": t.no works, t.resultOf(canary)[1]
  else:
    t.skip works & " (gcc has no sanitizer runtime here)"
    return
  for c in cases: t.verdict(c)
