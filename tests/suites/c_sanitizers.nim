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
## A sanitizer sees only what runs, and none of this sees a data race.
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
  if t.phase == pCollect: return
  const works = "the sanitizers stop a use after free and an overflow"
  if t.skippedCmd(canary): t.skip works
  elif "caught 97 97" in t.resultOf(canary)[1]: t.ok works
  elif getEnv("TUCK_REQUIRE_SANITIZERS") == "1": t.no works, t.resultOf(canary)[1]
  else:
    t.skip works & " (gcc has no sanitizer runtime here)"
    return
  for c in cases: t.verdict(c)
