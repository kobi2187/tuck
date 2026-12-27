# compiler/c_lines.nim — the Tuck line of every C statement (`--debug-lines`).
#
# The emitted Nim says its Tuck lines with `{.line: ("app.tuck", 12).}:`, and
# Nim writes them into its C as `#line`. That is not enough for a debugger or a
# crash report, for three reasons, and Nim has no switch for any:
#
#   - since 2.4 each C statement stands on a line of its own, and Nim writes
#     one `#line N` for all that come of one Nim statement: the second is line
#     N+1 to the C compiler;
#   - the pragma gives its line to everything inside, so an `if` or a loop
#     cannot carry one without taking its body's. Those are marked with a
#     comment instead (`LineMark`), and Nim names its own line for them;
#   - what is expanded in place (an iterator, an inlined proc) names Nim's
#     library, and `step` went there.
#
# So for these builds `tuck` stands in as Nim's C compiler: it writes the Tuck
# line before every statement of a Tuck fn, then runs the real compiler on
# that. Nim keeps its cache and its parallel compiles.
import std/[os, osproc, strutils, tables]

const
  RealCompiler = "TUCK_LINES_CC"
    ## Set while Nim runs: the C compiler to hand over to.
  LineMark* = "#@tuck "          ## `#@tuck 12 /path/app.tuck`, above a statement
  LinePragma* = "{.line: (\""

type
  Lines = object
    ## What one C file's `#line N FX_k` mean.
    names: Table[string, string]       ## FX_k -> the file
    emitted: Table[string, seq[string]]  ## a Nim file this compiler wrote -> its lines

proc indentOf(s: string): int =
  while result < s.len and s[result] == ' ': inc result

proc linesOf(l: var Lines, file: string): seq[string] =
  ## The lines of an emitted Nim file; empty for any other.
  if file notin l.emitted:
    var text = ""
    if file.endsWith(".nim") and fileExists(file): text = readFile(file)
    let ours = LinePragma in text or LineMark in text
    l.emitted[file] = if ours: text.splitLines else: @[]
  l.emitted[file]

proc markedLine(nim: seq[string], at: int): string =
  ## The `N "file"` of the mark that line `at` (from 1) of an emitted file
  ## stands under: right below it, or a later branch of the same statement.
  ## "" for anything else: a `defer`'s drop, a declaration.
  if at < 1 or at > nim.len: return ""
  let depth = nim[at - 1].indentOf
  for i in countdown(at - 2, 0):
    let text = nim[i].strip
    if text == "" or nim[i].indentOf > depth: continue
    if text.startsWith(LineMark):
      let parts = text[LineMark.len .. ^1].split(' ', 1)
      return parts[0] & " \"" & parts[1].replace("\\", "/") & "\""
    let branches = nim[at - 1].strip
    if nim[i].indentOf < depth or not (branches.startsWith("el") or branches.startsWith("of ")):
      return ""
  ""

proc tuckLine(l: var Lines, directive: string): string =
  ## `#line 12 FX_9` as a Tuck line, or "" when it names none.
  let parts = directive.strip.splitWhitespace(2)
  if parts.len < 3: return ""
  let file = l.names.getOrDefault(parts[2], parts[2].strip(chars = {'"'}))
  if file.endsWith(".tuck"): return directive.strip & "\n"
  let marked = l.linesOf(file).markedLine(parts[1].parseInt)
  if marked == "": "" else: "#line " & marked & "\n"

proc firstTuckLine(l: var Lines, body: openArray[string]): string =
  ## "" for a fn that is not Tuck's.
  for line in body:
    if line.startsWith("#line "):
      result = l.tuckLine(line)
      if result != "": return

proc writeFn(l: var Lines, body: openArray[string], into: var string) =
  ## One fn, its Tuck line before each statement. Only where a statement can
  ## begin: a directive inside an expression that spans lines could land in a
  ## macro's arguments, which C leaves undefined. A runtime fn keeps its own.
  var inForce = l.firstTuckLine(body)
  let ours = inForce != ""
  into.add inForce               # up to its first statement, the fn's first line
  var canBegin = false
  for line in body:
    let text = line.strip
    if text == "": continue        # it would count as a line of the statement
    if text.startsWith("#line "):
      let named = if ours: l.tuckLine(line) else: line
      if named != "":
        inForce = named
        into.add named
      continue
    if canBegin and inForce != "" and text[0] != '#': into.add inForce
    into.add line
    canBegin = text[^1] in {';', '{', '}', ':'}

proc readName(l: var Lines, line: string) =
  ## `#define FX_9 "/path/app.tuck"`
  if line.startsWith("#define FX_"):
    let parts = line.strip.split(' ', 2)
    if parts.len == 3: l.names[parts[1]] = parts[2].strip(chars = {'"'}).replace("\\\\", "\\")

proc repeatLines*(c: string): string =
  ## Nim's C with a `#line` before each statement, and a Tuck fn's all Tuck's.
  var l: Lines
  let lines = c.splitLines(keepEol = true)
  for line in lines: l.readName line
  var at = 0
  while at < lines.len:
    # A fn's body runs from a line in the first column that opens it to `}`.
    let opens = lines[at].len > 0 and lines[at][0] notin {'#', ' ', '\t', '}'} and
                lines[at].strip.endsWith(") {")
    if not opens:
      result.add lines[at]
      inc at
      continue
    var last = at
    while last < lines.high and not lines[last].startsWith("}"): inc last
    l.writeFn(lines.toOpenArray(at, last), result)
    at = last + 1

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
