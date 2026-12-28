# compiler/ftlc.nim
#
# FTLC (https://rysana.com/ftlc) as the C compiler of a development build, on
# the backends that go through C: Nim's and C's. Asked for by TUCK_CC=ftlc.
#
# It builds a program in milliseconds, and it is not a whole C toolchain:
#   - a function pointer is a number of its own, not an address, so the assembly
#     that switches stacks (minicoro) jumps nowhere. Such a program would build
#     and then crash, so it is told apart here, before it is built;
#   - it links nothing that it did not build itself (no -lz, no -lssl), and its
#     C library lacks some of glibc's. Those builds fail, and say why.
# What it cannot build, the usual compiler does. A release build, a library, a
# debugged program and another machine's are never its.
import std/[os, osproc, strutils]
import ./actor_mode, ./concurrency

const NeedsStacks* = "it needs a stack of its own for a statement that waits"

proc ftlcAsked*(): bool = getEnv("TUCK_CC").extractFilename == "ftlc"

proc ftlcExe*(): string =
  ## Where it is, or "" when it is not asked for or not there.
  if ftlcAsked(): findExe(getEnv("TUCK_CC")) else: ""

proc wantedCC*(): string =
  ## The compiler TUCK_CC names for every kind of build: not FTLC, which is for
  ## development builds alone.
  if ftlcAsked(): "" else: getEnv("TUCK_CC")

proc nimNeedsStacks*(emitted: openArray[string]): bool =
  ## Does the program made of these Nim files switch stacks? The runtime makes
  ## one for a statement that may wait, for a task under `stackful`, and for an
  ## actor on main's thread that is not a frame.
  if concurrencyMode == cmStackful: return true
  for path in emitted:
    if not fileExists(path): return true     # it cannot be looked at
    let text = readFile(path)
    if "tuckSlOnStack(" in text: return true
    if not actorThreads() and "tuckStartActor(" in text: return true

proc nimFlags*(exe: string): string =
  ## `nim c`'s flags for it. `-O0`: it optimises unless it is told not to.
  " --cc:clang --clang.exe:" & quoteShell(exe) & " --clang.linkerexe:" & quoteShell(exe) &
    " --passC:-O0 --threads:on "

proc firstError(output: string): string =
  for line in output.splitLines:
    if "error:" in line.toLowerAscii: return line.strip

proc ftlcBuilds*(cmd, reason: string): bool =
  ## Run `cmd`, a build by FTLC, unless there is a `reason` not to. False: the
  ## usual compiler is to build it, and the user has been told why.
  var why = reason
  if why == "":
    let (output, rc) = execCmdEx(cmd)
    if rc == 0:
      stdout.write output
      return true
    why = firstError(output)
    if why == "": why = "it failed with exit code " & $rc
  stderr.writeLine "tuck: note: not built by ftlc: " & why
