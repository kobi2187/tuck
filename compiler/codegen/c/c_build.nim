# compiler/codegen/c/c_build.nim
#
# The command that turns an emitted C program into a binary. A development
# build is one TinyCC run, which takes milliseconds; `--release` is clang's
# (or gcc's) optimiser.
import std/[os, strutils]
import ../../[actor_mode, ftlc]
import ./c_emit

proc firstOnPath(names: openArray[string]): string =
  for name in names:
    if result == "": result = findExe(name)

proc cCompiler*(release: bool): string =
  ## The C compiler to use, or "" when there is none. `TUCK_CC` names one (FTLC
  ## is asked first, by the driver, for a development build: ftlc.nim).
  ## `release`: not TinyCC, which has no optimiser, no thread-local variables
  ## and no way to hide a symbol.
  let wanted = wantedCC()
  if wanted != "": return findExe(wanted)
  if release: firstOnPath(["clang", "gcc", "cc"])
  else: firstOnPath(["tcc", "clang", "gcc", "cc"])

proc shimLibs(path: string): seq[string] =
  ## What a shim's `#pragma comment(lib, "z")` lines ask the link for.
  const Mark = "#pragma comment(lib, \""
  for line in readFile(path).splitLines:
    if line.startsWith(Mark): result.add line[Mark.len ..< line.rfind('"')]

proc runtimeFiles(p: CFile, dir: string): string =
  ## The runtime's C files, each only for a program that uses it.
  for (used, f) in [(true, "tuck_rt.c"), (p.usesSys, "tuck_sys.c"),
                    (p.usesStore, "tuck_store.c"), (p.usesNet, "tuck_net.c"),
                    (p.usesTask, "tuck_task.c"), (p.usesRegion, "tuck_region.c")]:
    if used: result.add " " & quoteShell(dir / f)
  if p.usesTask: result.add " -pthread"

proc ownFiles*(p: CFile, dir: string): seq[string] =
  ## The C files the program brings: its externs' and its shims.
  result = p.sources
  for s in p.shims: result.add (if s.isAbsolute: s else: dir / s)

proc foreignFiles(p: CFile, dir: string): string =
  ## The program's own C files and shims, then the libraries they and its
  ## externs name.
  var libs = p.libs
  for path in p.ownFiles(dir):
    result.add " " & quoteShell(path)
    for lib in shimLibs(path):
      if lib notin libs: libs.add lib
  for lib in libs: result.add " " & quoteShell("-l" & lib)

proc actorDefines(p: CFile): string =
  ## What tuck_task.c is told of `--actors:thread` and `--actors:batch`.
  if not p.threads: return ""
  result = " -DTUCK_THREADS"
  if actorPolicy.mode == amBatch:
    result.add " -DTUCK_BATCH -DTUCK_BATCH_COUNT=" & $actorPolicy.batchCount &
      " -DTUCK_BATCH_TIMEOUT_MS=" & $actorPolicy.batchTimeoutMs

const Optimised = " -O3 -fno-strict-aliasing -fwrapv"
  ## Tuck defines what C leaves open: a value may be read through another type's
  ## pointer (a Seq's elements), and signed arithmetic wraps where the type says so.

proc optimiseFlags(cc: string, release, native: bool): string =
  if release:
    result = Optimised & " -DTUCK_RELEASE"
    if native: result.add " -march=native"
  elif cc.extractFilename == "ftlc": result = Optimised   # 25 ms more than its -O0
  elif not cc.extractFilename.startsWith("tcc"): result = " -O0 -fwrapv"

proc cBuildCommand*(p: CFile, src, bin: string, release, native, noInvariants: bool,
                    exports = "", compiler = "", debug = false): string =
  ## `TUCK_C_EXTRA`: flags appended verbatim (`-DTUCK_TRACK` makes the program
  ## report what it never freed, exit code 90).
  ## `exports`: a version script, for a shared library that shows only what it
  ## names. TinyCC can hide nothing, and two Tuck libraries in one process
  ## would then share a runtime, so a library is never its.
  ## `compiler`: another machine's, for a target that is not this one.
  ## `debug`: symbols, which TinyCC writes in a form debuggers do not read.
  let cc = if compiler != "": compiler else: cCompiler(release or debug or exports != "" or p.threads)
  if cc == "": return ""
  let dir = src.parentDir
  result = quoteShell(cc) & " -w"          # emitted code: nothing to warn about
  result.add optimiseFlags(cc, release, native and compiler == "")
  if debug: result.add " -g"
  if exports != "":
    result.add " -shared -fPIC -fvisibility=hidden -Wl,--version-script=" & quoteShell(exports)
  if exports != "" and p.usesTask: result.add " -DTUCK_LIB"
  result.add actorDefines(p)
  if noInvariants: result.add " -DTUCK_NO_INVARIANTS"
  result.add " " & getEnv("TUCK_C_EXTRA")   # before the files: tcc reads in order
  result.add " -I" & quoteShell(dir) & " -o " & quoteShell(bin) & " " & quoteShell(src)
  result.add runtimeFiles(p, dir) & foreignFiles(p, dir) & " -lm"
