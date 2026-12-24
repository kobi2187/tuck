# compiler/c_lines.nim — the Tuck line of every C statement (`--debug-lines`).
#
# Nim writes `#line N` once per statement of its own, and since 2.4 puts each C
# statement that comes of it on a line of its own: the second is line N+1 to
# the C compiler, so a debugger or a crash report named a line below the Tuck
# one. Nim has no switch for it. So for these builds `tuck` stands in as Nim's
# C compiler: it repeats the `#line` before every statement, then runs the
# real compiler on that. Nim keeps its cache and its parallel compiles.
import std/[os, osproc, strutils]

const RealCompiler = "TUCK_LINES_CC"
  ## Set while Nim runs: the C compiler to hand over to.

proc repeatLines*(c: string): string =
  ## `c` with the `#line` in force repeated before each statement. Only where
  ## a statement can begin: a directive inside an expression that spans lines
  ## could land in a macro's arguments, which C leaves undefined.
  var inForce = ""
  var canBegin = false
  for line in c.splitLines(keepEol = true):
    let text = line.strip
    if text.startsWith("#line "): inForce = line
    elif canBegin and inForce != "" and text != "" and text[0] != '#':
      result.add inForce
    result.add line
    canBegin = text != "" and text[^1] in {';', '{', '}', ':'}

proc withTuckLines*(nimCmd: string): string =
  ## `nimCmd` with `tuck` as its C compiler. The last flag given wins, so the
  ## real one is the last `--CC.exe:` there is, or the name of the last `--cc:`.
  var cc = "gcc"
  var real = ""
  for w in nimCmd.parseCmdLine:
    if w.startsWith("--cc:"): cc = w[5 .. ^1]
    elif w.startsWith("--" & cc & ".exe:"): real = w[cc.len + 7 .. ^1]
  if real == "": real = cc
  putEnv(RealCompiler, real)
  nimCmd & " --" & cc & ".exe:" & quoteShell(getAppFilename()) &
    " --" & cc & ".linkerexe:" & quoteShell(real)

proc standInForCompiler*() =
  ## Run by Nim as its C compiler: compile and quit. Otherwise nothing.
  let real = getEnv(RealCompiler)
  if real == "": return
  var args = commandLineParams()
  for a in args.mitems:
    if not a.endsWith(".nim.c"): continue
    let lined = a & ".lines.c"
    writeFile(lined, repeatLines(readFile(a)))
    a = lined
  let p = startProcess(real, args = args, options = {poUsePath, poParentStreams})
  quit(p.waitForExit())
