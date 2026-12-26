# compiler/check_report.nim
#
# What one check found, as data: `tuck ch FILE --format:json`.
#
# The driver prints a diagnostic as one line, `path:line:col: message`, and the
# stages that raise them build that line themselves. `diagnosticOf` reads the
# position back off it, so every stage's errors reach the JSON the same way and
# the text a person sees is never a second, different message.
import std/[json, strutils]

type
  Diagnostic* = object
    severity*: string      ## "error" or "warning"
    code*: string          ## TK-XXNN, or "" for a message with no code
    message*: string       ## without its position
    path*: string
    line*, col*: int       ## 1-based; 0 when the message names no place

  PendingFn* = object
    signature*, module*, path*: string
    line*: int

  NarrowCast* = object
    path*, frm*, to*, value*: string
    line*, col*: int
    proven*: bool          ## the compiler confirmed the value fits

  SizedFn* = object
    name*, path*: string
    line*, col*, complexity*, lines*: int
    overComplexity*, overLines*: bool

  CheckReport* = object
    diagnostics*: seq[Diagnostic]
    pending*: seq[PendingFn]
    shortcuts*, policy*: seq[string]
    narrowing*: seq[NarrowCast]
    size*: seq[SizedFn]
    maxComplexity*, maxFnLines*: int

proc codeIn(msg: string): string =
  ## The first `TK-XXNN` in brackets.
  let at = msg.find("[TK-")
  let stop = if at < 0: -1 else: msg.find(']', at)
  if stop > 0: result = msg[at + 1 ..< stop]

proc numberAt(text: string, i: var int): int =
  ## The digits of `text` from `i` and the `:` after them; -1 when it has none.
  let start = i
  while i < text.len and text[i] in Digits: inc i
  if i == start or i >= text.len or text[i] != ':': return -1
  result = parseInt(text[start ..< i])
  inc i

proc diagnosticOf*(severity, text: string): Diagnostic =
  ## `path.tuck:12:3: message`, taken apart. Text with no position is all message.
  result = Diagnostic(severity: severity, message: text, code: codeIn(text))
  let ext = text.find(".tuck:")
  if ext < 0 or '\n' in text[0 ..< ext]: return
  if text.continuesWith(".tuck: ", ext):        # a file, and no place in it
    result.path = text[0 ..< ext + ".tuck".len]
    result.message = text[ext + ".tuck: ".len .. ^1]
    return
  var i = ext + ".tuck:".len
  let line = numberAt(text, i)
  if line < 0: return
  let col = numberAt(text, i)
  if col < 0: return
  result.path = text[0 ..< ext + ".tuck".len]
  result.line = line
  result.col = col
  result.message = text[i .. ^1].strip

proc add*(r: var CheckReport, d: Diagnostic) =
  ## Keep `d`, unless it only counts errors already listed at their places
  ## (`tuck: 3 lease error(s)`).
  for e in r.diagnostics:
    if e == d: return
    if d.severity == "error" and d.line == 0 and e.severity == "error": return
  r.diagnostics.add d

proc failed*(r: CheckReport): bool =
  for d in r.diagnostics:
    if d.severity == "error": return true

proc toJson*(r: CheckReport): string =
  ## Every list is there, empty or not, so a reader never tests for a key.
  pretty(%*{"ok": not r.failed, "diagnostics": r.diagnostics,
            "pending": r.pending, "shortcuts": r.shortcuts, "policy": r.policy,
            "narrowing": r.narrowing, "size": r.size,
            "limits": {"complexity": r.maxComplexity, "lines": r.maxFnLines}}) & "\n"
