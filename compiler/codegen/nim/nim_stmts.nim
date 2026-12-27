# compiler/codegen/nim/nim_stmts.nim
#
# Statements in sequence: one statement of a block (the dropped-result and
# bound-error routing, `tuckYield` before a suspension, the `#line` wrap),
# then statements, fn bodies and blocks built from it. Below every other
# concern: they call it, it calls only genExpr.

from ../../c_lines import LineMark, LinePragma
import std/[strutils, sets]
import ../../[ast, resolution, ast_query, codegen_common]
import ./nim_ctx

proc genStmtCode(ctx: var CodegenCtx, s: Expr, ind: string): string

proc genDroppedResult(ctx: var CodegenCtx, s: Expr, stmtCode: string): string =
  ## continue/exit policy: a dropped result routes to the global handler.
  let tn = ctx.freshName("tuckDrop")
  let site = ctx.res.shortcut(s)
  let handler = unhandledCallee(ctx.res, ctx.module, "")
  let onErr = if ctx.errPolicy == "exit":
                "(" & handler & "(" & tn & ".err, \"" & site & "\"); quit(1))"
              else:
                handler & "(" & tn & ".err, \"" & site & "\")"
  "(let " & tn & " = " & stmtCode & "; (if not " & tn & ".ok: " & onErr & "))"

proc ownsItsLayout(res: Resolution, s: Expr): bool =
  ## Nodes that carry their own indentation. (A `..` chain was one, and a
  ## call or binding fed by one; lowering_chains rewrites every chain into
  ## plain statements before any emitter runs.)
  s.kind in {exkIf, exkBlock, exkFor, exkWhile, exkCritical, exkDefer}

proc stmtValueDropped(ctx: var CodegenCtx, s: Expr): bool =
  ## A call in STATEMENT position whose value nothing consumes. Nim rejects
  ## a bare expression with a type ("has to be used (or discarded)"), so it
  ## needs an explicit `discard` — `{self: c} bump` as its own line used to
  ## emit code that did not compile.
  ##
  ## Only a plain call: a chain lays itself out, and the errors-policy path
  ## has already wrapped its own drop site by the time this is asked.
  if s == nil or s.kind != exkCall: return false
  if ctx.res.shortcut(s) != "": return false   # errors policy owns this one
  # A TASK call in statement position is already wrapped in tuckSpawn(...),
  # which is a void expression — discarding it is the very "no type (or is
  # ambiguous)" error this proc exists to avoid, just one level out. The
  # task's own return type says nothing about the emitted statement.
  if ctx.taskOf(s) != nil: return false
  let t = ctx.res.typeFor(s)
  if t == nil: return false
  # `discard` over a void call is itself an error in Nim, so the question is
  # whether there is anything TO discard.
  not (t.kind == tkNamed and t.name in ["void", "unit"])

proc genBoundErrorRouted(ctx: var CodegenCtx, s: Expr, stmtCode,
                         ind: string): string =
  ## continue/exit policy on a BINDING whose error was never answered — the
  ## `!?T` case where `if r.ok:` settled absence and left the error open.
  ##
  ## `genDroppedResult` wraps a statement EXPRESSION in a temp, which a
  ## binding is not: wrapping one produced `let tuckDrop1 = var tuck_r = ...`.
  ## A binding already has a name, so the check reads it directly and needs no
  ## temp at all.
  let site = ctx.res.shortcut(s)
  let name = if s.target != nil and s.target.kind == exkVar: s.target.name
             else: ""
  if name == "": return stmtCode
  let handler = unhandledCallee(ctx.res, ctx.module, "")
  let onErr = if ctx.errPolicy == "exit":
                "(" & handler & "(" & name & ".err, \"" & site &
                  "\"); quit(1))"
              else:
                handler & "(" & name & ".err, \"" & site & "\")"
  stmtCode & "\n" & ind & "  if " & name & ".status == tsErr: " & onErr

proc escapeNimStr(s: string): string =
  ## A Tuck path inside the emitted `{.line: ("...", N).}` pragma.
  result = s.replace("\\", "\\\\").replace("\"", "\\\"")

proc genProbe*(ctx: var CodegenCtx, e: Expr): string =
  ## A debug build's probe: tuck_probe records the value, or judges it.
  let where = "\"" & escapeNimStr(e.probeText) & "\", \"" & escapeNimStr(ctx.srcPath) &
              "\", " & $e.span.line & ", " & ctx.genExpr(e.probeValue)
  if e.probeKind == prAssert: "tuckHolds(" & where & ")"
  else: "tuckTrack(" & where & ", " & $(e.probeKind == prPause) & ", " & $e.probeIsNew & ")"

proc genLineWrapped(ctx: CodegenCtx; s: Expr; code, ind: string;
                    layout: bool): string =
  ## One statement wrapped in `{.line: ("file.tuck", N).}:`, which is what
  ## makes DWARF name the TUCK line instead of the generated Nim one. Only
  ## emitted under `--debug-lines`; without it the output is byte-identical.
  ##
  ## The pragma is a block pragma, so the statement moves one level deeper.
  ## Every line loses the statement's own base indent and gains the wrapper's,
  ## which keeps relative layout (case arms, multi-line sends) intact.
  ##
  ## One with statements of its own under it (an `if`, a loop) is not wrapped:
  ## Nim gives the outer pragma's line to everything inside. It is marked, and
  ## c_lines puts the mark's line on what Nim calls its own.
  if LinePragma in code:
    return ind & "  " & LineMark & $s.span.line & " " & ctx.srcPath & "\n" &
           (if layout: code else: ind & "  " & code)
  let base = if layout: ind else: ind & "  "
  result = ind & "  {.line: (\"" & escapeNimStr(ctx.srcPath) & "\", " &
           $s.span.line & ").}:\n"
  # Nim gives a new variable's `#line` to its C declaration, at the top of the
  # fn, and then none to its value: the value ran on the line before it. An
  # empty statement first takes the line where the code is.
  if s.kind == exkAssign and s.isDecl: result.add ind & "    {.emit: \";\".}\n"
  for ln in code.splitLines:
    if ln.len == 0:
      result.add "\n"
    else:
      let stripped = if ln.startsWith(base): ln[base.len .. ^1] else: ln
      result.add ind & "    " & stripped & "\n"

proc genStmt*(ctx: var CodegenCtx, s: Expr, ind: string): string =
  ## One statement of a block, indented unless it lays itself out.
  ctx.genStmtCode(s, ind)

proc genStmtCode(ctx: var CodegenCtx, s: Expr, ind: string): string =
  ## The statement's own code (see genStmt).
  var code = ctx.genExpr(s)
  if code != "" and ctx.res.shortcut(s) != "":
    code = if s.kind == exkAssign: ctx.genBoundErrorRouted(s, code, ind)
           else: ctx.genDroppedResult(s, code)
  elif code != "" and ctx.stmtValueDropped(s):
    code = "discard " & code
  if code == "": return ""
  let layout = ownsItsLayout(ctx.res, s)
  # A `defer` belongs to the block it stands in: inside the pragma's own block
  # it would run right there. Its body's statements carry their lines.
  if ctx.lineInfo and ctx.srcPath != "" and s.span.line > 0 and s.kind != exkDefer:
    return ctx.genLineWrapped(s, code, ind, layout)
  if layout: code else: ind & "  " & code

proc genStmts*(ctx: var CodegenCtx, e: Expr, ind: string): string =
  ## The statements of a block, indented one level, with no scope around them.
  let saved = ctx.indent
  ctx.indent += 1
  var lines: seq[string]
  for s in e.stmts:
    let code = ctx.genStmt(s, ind)
    if code != "": lines.add(code)
  ctx.indent = saved
  lines.join("\n")

proc genFnBody*(ctx: var CodegenCtx, e: Expr, ind: string): string =
  ## A fn's body needs NO scope of its own — the proc already is one. Emitting
  ## the `if true:` that genBlock uses for nested blocks wrapped 79 of the 124
  ## blocks across the examples in a construct that did nothing.
  if e == nil or e.kind != exkBlock: return ctx.genExpr(e)
  result = ctx.genStmts(e, ind)
  if result.len == 0: result = ind & "  discard"

proc genBlock*(ctx: var CodegenCtx, e: Expr, ind: string): string =
  ## A NESTED block — one that introduces a scope inside a fn.
  ##
  ## `if true:` not `block:` — a Nim `block` captures unlabeled `break`, which
  ## must reach the enclosing loop instead. Scoping is identical.
  ##
  ## A fn body is not this: it goes through genFnBody, which skips the wrapper
  ## because the proc supplies the scope.
  let body = ctx.genStmts(e, ind)
  if body.len == 0: return ind & "discard"
  ind & "if true:\n" & body
