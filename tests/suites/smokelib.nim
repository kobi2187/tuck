## Helpers for tests/suites/cli_smoke.nim.
##
## cli_smoke is the one suite that does not fit the assertion DSL. Its cases
## are SEQUENCES — write a .tuck, build it, run the binary, grep what it
## printed, then do it again with a different source — where each step needs
## the one before. The DSL's collect/report split is for assertions whose work
## is independent; expressing a hundred sequential dependencies as pool edges
## would obscure this rather than parallelize it.
##
## So the cases stay imperative, exactly as the bash was, and these are the
## idioms they repeat. A failing check raises SmokeFail, which cli_smoke's
## runner catches per case — that is `set -e` plus `exit 1` inside a subshell,
## which is how the bash reported a failing case without killing the rest.

import std/[os, osproc, strutils, locks]
import ../harness

type SmokeFail* = object of CatchableError
  ## Raised by a failing smoke check; the runner catches it per case, so one
  ## failing case does not stop the rest.

type Work* = object
  ## One case to run. `body` is a plain `{.nimcall.}` proc, NOT a closure:
  ## a closure allocated on the main thread, run on a worker and destroyed
  ## back on the main thread crosses ORC's thread-local heap and segfaults in
  ## cycle collection. The nine example cases need arguments, so they carry
  ## them as DATA here and `body` reads them, rather than capturing.
  name*: string
  body*: proc (w: Work) {.nimcall, gcsafe.}
  src*, binary*: string
  want*: int

proc fail*(msg: string) {.noreturn.} =
  ## Fails the current smoke case with `msg`.
  raise newException(SmokeFail, msg)

proc caseDir*(name: string): string =
  ## Each case gets its own tests/.smoke_<name>, as in the bash. Named rather
  ## than mktemp so a failure leaves the tree behind to look at.
  result = "tests/.smoke_" & name
  removeDir(result)
  createDir(result)

proc dropCase*(dir: string) =
  ## Delete a passed case's directory. One that cannot be deleted fails the
  ## case and names what is left in it: those files say who was still writing.
  try: removeDir(dir)
  except OSError as e:
    var left: seq[string]
    for p in walkDirRec(dir): left.add p
    fail "cleaning up: " & e.msg.splitLines.join(" ") & "; " & $left.len &
         " files left: " & left[0 ..< min(5, left.len)].join(", ")

proc write*(dir, fname, code: string): string =
  ## Write a .tuck source into the case directory, returning its path.
  result = dir / fname
  writeFile(result, code)

proc build*(src, outDir: string): tuple[rc: int, output: string] =
  ## `tuck build src -o:outDir`, rooted at the checkout so imports resolve.
  sh(@["./tuck", "build", src, "-o:" & outDir, "--root:" & getCurrentDir()])

proc buildOk*(src, outDir: string) =
  ## `build`, failing the case if it does not succeed.
  let (rc, outp) = build(src, outDir)
  if rc != 0: fail "build failed for " & src & ": " & outp.strip()

proc compileTo*(src, outDir: string): tuple[rc: int, output: string] =
  ## `tuck c src -o:outDir` — emit without building.
  sh(@["./tuck", "c", src, "-o:" & outDir, "--root:" & getCurrentDir()])

proc check*(src: string): tuple[rc: int, output: string] =
  ## `tuck ch src` — typecheck only.
  sh(@["./tuck", "ch", src, "--root:" & getCurrentDir()])

proc exec*(binary: string): tuple[rc: int, output: string] =
  ## Runs a built binary, failing the case if it was never produced.
  if not fileExists(binary): fail "no binary at " & binary
  sh(@[binary])

proc mustExit*(binary: string, want: int) =
  ## The binary must exit with `want`; the case fails with its output
  ## otherwise.
  let (rc, outp) = exec(binary)
  if rc != want:
    fail binary.lastPathPart & " exited " & $rc & ", want " & $want &
         ": " & outp.strip()

proc mustAbort*(binary, needle: string) =
  ## The binary must FAIL, and say why. Two halves of one assertion: an abort
  ## with the wrong message is as much a regression as no abort at all.
  ##
  ## KNOWN FLAKE (seen 2026-08-14, before closeOnce): this could fail with rc != 0 and outp EMPTY —
  ## "aborted without /X/: " with nothing after the colon. The binary did abort
  ## correctly; the output capture came back blank under parallel load. Same
  ## family as the `Bad file descriptor` IOError this harness occasionally
  ## raises. An empty `outp` on a non-zero rc means "rerun before believing
  ## it", not "the compiler regressed" — verify by running the binary by hand.
  let (rc, outp) = exec(binary)
  if rc == 0: fail binary.lastPathPart & " did not abort"
  if needle.len > 0 and not outp.contains(needle):
    fail binary.lastPathPart & " aborted without /" & needle & "/: " & outp.strip()

proc mustContain*(path, needle: string) =
  ## The file at `path` must exist and contain `needle` (a plain substring).
  if not fileExists(path): fail "no file at " & path
  if not readFile(path).contains(needle):
    fail path.lastPathPart & " lacks /" & needle & "/"

proc mustNotContain*(path, needle: string) =
  ## The file at `path` must exist and NOT contain `needle`.
  if not fileExists(path): fail "no file at " & path
  if readFile(path).contains(needle):
    fail path.lastPathPart & " contains /" & needle & "/ but should not"

# --- parallel case execution ----------------------------------------------
#
# Every case here spends ~1.05s per `tuck build`, which is `nim c` compiling
# and linking — 31 of them, and serially that was 36.6s while five cores sat
# idle. The cases share nothing writable (each owns tests/.smoke_<name>) and
# the bash ran them as background jobs, so overlapping them is what the
# structure already allowed. Measured 3x on this box.

type Shared = object
  ## The case queue the worker threads share: the cases, the next one to
  ## take, how many failed, and the lock guarding both counters.
  work: seq[Work]
  at, failed: int
  lock: Lock

proc worker(sh: ptr Shared) {.thread.} =
  ## Pull the next case off the queue until it is empty. A ptr to the caller's
  ## stack object rather than globals: `{.thread.}` procs may not touch GC'ed
  ## globals, and threading the state through explicitly says who owns it.
  while true:
    acquire sh.lock
    if sh.at >= sh.work.len:
      release sh.lock
      break
    let item = sh.work[sh.at]
    sh.at.inc
    release sh.lock
    try:
      item.body(item)
    except CatchableError as e:   # any of them is this case's, not the run's
      acquire sh.lock
      echo "FAIL: " & item.name & ": " & e.msg
      sh.failed.inc
      release sh.lock

proc runParallel*(work: seq[Work]): int =
  ## Run every case, at most one per core, and return the failure count.
  assert work.len > 0
  var sh = Shared(work: work)
  initLock sh.lock
  let n = min(countProcessors(), work.len)
  var threads = newSeq[Thread[ptr Shared]](n)
  for t in threads.mitems: createThread(t, worker, addr sh)
  joinThreads threads
  deinitLock sh.lock
  sh.failed
