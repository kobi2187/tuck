# compiler/run_target.nim
#
# WHERE THE PROGRAM RUNS, in one record: this computer, a board, a kernel. The
# driver sets it once, before anything is checked, and every stage asks it one
# question at a time ("is there a clock?") instead of which kind of build this
# is. So `tuck ch --board:X` refuses a program the board cannot run, at the line
# that asks for too much, and all four backends refuse the same one.
#
# `RuntimeNeeds` is the other half: what each runtime fn needs of the target. A
# fn it does not name runs anywhere.
import std/tables

type
  Facility* = enum
    fcClock = "a clock"
    fcFiles = "files"
    fcNetwork = "a network"
    fcProcesses = "an operating system"
    fcInput = "console input"
    fcThreads = "threads"
    fcFloats = "floating point"
    fcFixedAddresses = "memory at fixed addresses"
    fcVectorTable = "a vector table of the program's own"
    fcPages = "memory pages it maps and guards (a `BufRead` or `BufWrite`)"

  TargetKind* = enum
    tgComputer    ## a program of this computer's operating system, or Android's
    tgBoard       ## `--board:NAME`: built, linked and started by Tuck
    tgBare        ## `--freestanding`: a board of the author's own, linked elsewhere
    tgKernel      ## `--target:linux-kmod | windows-kmd`

  RunTarget* = object
    kind*: TargetKind
    name*: string            ## how a message names it: "on a board"
    wordBits*: int           ## the size of `int` and `usize`
    has*: set[Facility]

const
  thisComputer* = RunTarget(kind: tgComputer, name: "on this computer", wordBits: 64,
    has: {fcClock, fcFiles, fcNetwork, fcProcesses, fcInput, fcThreads, fcFloats,
          fcFixedAddresses, fcVectorTable, fcPages})
    ## A computer has no vector table to give away, but a program for a board is
    ## checked, and run against shims, on one.
  aBoard* = RunTarget(kind: tgBoard, name: "on a board", wordBits: 32,
    has: {fcFloats, fcFixedAddresses, fcVectorTable})
  bareMetal* = RunTarget(kind: tgBare, name: "without an operating system", wordBits: 64,
    has: {fcFloats, fcFixedAddresses, fcVectorTable})
  aKernel* = RunTarget(kind: tgKernel, name: "in a kernel module", wordBits: 64, has: {})

var target* = thisComputer

proc lacks*(t: RunTarget, f: Facility): bool = f notin t.has

template metalBuild*: bool = target.kind == tgBoard
  ## The emitters write a `tuck_main` the board's startup calls instead of a
  ## hosted `main`, and the driver copies the metal runtime beside the program.
  ## Nim needs neither: its emitted text says `when defined(freestanding)`.

template kernelBuild*: bool = target.kind == tgKernel
  ## A module for an operating system's kernel, on the C backend: no system
  ## layer below it, as on a board, but the host's words, and a program that is
  ## loaded and unloaded rather than run.

template bareBuild*: bool = target.kind in {tgBoard, tgKernel}
  ## Nothing below the program but the platform's own few calls.

template wordIs32*: bool = target.wordBits == 32

const RuntimeNeeds* = block:
  var needs: Table[string, Facility]
  for (what, names) in {
      fcClock: @["nowMs", "monoNs", "sleepMs"],
      fcFiles: @["readFile", "writeFile", "appendFile", "removeFile", "fileExists",
                 "listDir", "pathInfo", "renamePath", "removeFolder", "makeDir",
                 "openSource"],
      fcNetwork: @["listen", "accept", "connect", "recv", "send", "shutdown", "close",
                   "bindUdp", "recvFrom", "sendTo", "peerOf"],
      fcInput: @["readLine"],
      fcFloats: @["sqrt", "pow", "sin", "cos", "ln", "parseFloat"],
      fcProcesses: @["argCount", "argAt", "getEnv", "setEnv", "unsetEnv", "runCommand",
                     "captureCommand", "spawnProcess", "fdRead", "fdReadWithin",
                     "fdWrite", "fdClose", "waitProcess", "pollProcess", "killProcess",
                     "currentDir", "changeDir", "exePath", "cpuCount", "hostName",
                     "osName", "osSeed", "watchSignal", "nextSignal", "raiseSignal"]}:
    for n in names: needs[n] = what
  needs

proc isMissing*(rt: string): bool =
  ## Does the target lack what the runtime fn `rt` needs?
  rt in RuntimeNeeds and target.lacks(RuntimeNeeds[rt])
