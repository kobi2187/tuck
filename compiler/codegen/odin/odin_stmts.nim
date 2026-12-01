# compiler/codegen/odin/odin_stmts.nim
#
# Statements in sequence: one statement (dropped results, error routing, a
# task spawn laying itself out), then blocks, with an unread binding
# silenced.

import std/[strutils]
import ../../[ast, resolution, ast_query, codegen_common]
from ../../ast_ops import pathOf, nodes
import ./odin_ctx
import ./odin_calls, ./odin_match

proc genDroppedResult(ctx: var OdinCodegenCtx, s: Expr, stmtCode, ind: string): string =
  ## continue/exit policy: a dropped result routes to the global handler.
  let tn = ctx.freshName("tuckDrop")
  let site = ctx.res.shortcut(s)
  let handler = unhandledCallee(ctx.res, ctx.module, "rt.")
  let onErr = if ctx.errPolicy == "exit":
                handler & "(" & tn & ".err, \"" & site &
                  "\"); panic(\"unhandled error\")"
              else:
                handler & "(" & tn & ".err, \"" & site & "\")"
  ind & "\t" & tn & " := " & stmtCode & "\n" &
    ind & "\tif " & tn & ".status != .Ok { " & onErr & " }"

proc genRoutedStmt(ctx: var OdinCodegenCtx, s: Expr, stmtCode,
                   ind: string): string =
  ## Route an unanswered error to the global handler.
  ##
  ## Two shapes, because a BINDING is not an expression: capturing
  ## `r := f()` in a temp would emit `tuckDrop1 := r := f()`. A binding
  ## already names its value, so it is tested in place.
  ##
  ## It is also tested for `.Err` and not `!= .Ok`: a binding only reaches
  ## here as the `!?T` case where `if r.ok:` answered ABSENCE and left the
  ## error open, and an absence the author handled must not fire the handler.
  if s.kind != exkAssign or s.target == nil or s.target.kind != exkVar:
    return ctx.genDroppedResult(s, stmtCode, ind)
  let site = ctx.res.shortcut(s)
  let name = s.target.name
  let handler = unhandledCallee(ctx.res, ctx.module, "rt.")
  let onErr = if ctx.errPolicy == "exit":
                handler & "(" & name & ".err, \"" & site &
                  "\"); panic(\"unhandled error\")"
              else:
                handler & "(" & name & ".err, \"" & site & "\")"
  ind & "\t" & stmtCode & "\n" &
    ind & "\tif " & name & ".status == .Err { " & onErr & " }"

proc ownsItsLayout(ctx: var OdinCodegenCtx, s: Expr): bool =
  ## Constructs that emit their own indentation and terminator.
  if ctx.isTaskArgsBind(s) or ctx.isTaskArgsSpawn(s): return true
  s.kind in {exkIf, exkFor, exkWhile, exkBlock, exkDefer, exkCritical}

proc genStmt*(ctx: var OdinCodegenCtx, s: Expr, ind: string): string =
  ## One statement of a block, indented unless it lays itself out.
  if ctx.isTaskArgsSpawn(s): return ctx.genOdinTaskArgsSpawn(s, ind & "  ")
  var ownsLayout = s.kind == exkMatch and s.subject != nil
  var code = if ownsLayout: ctx.genMatchStmt(s) else: ctx.genOdinExpr(s)
  if code != "" and ctx.res.shortcut(s) != "":
    code = ctx.genRoutedStmt(s, code, ind)
    ownsLayout = true
  if code == "": return ""
  # Odin has no statement terminator
  if ctx.ownsItsLayout(s) or ownsLayout: code else: ind & "  " & code

proc unreadBinding(stmts: seq[Expr], i: int): string =
  ## The emitted name of a `let`/`var` at `stmts[i]` that no later statement
  ## of the block reads, or "".
  let s = stmts[i]
  if s == nil or s.kind != exkAssign or not s.isDecl or s.target == nil or
     s.target.kind != exkVar: return ""
  let name = s.target.name
  for j in i + 1 ..< stmts.len:
    if stmts[j] == nil: continue
    for n in stmts[j].nodes:
      if n.kind == exkVar and n.name == name: return ""
  name

proc genBlock*(ctx: var OdinCodegenCtx, e: Expr, ind: string): string =
  ## No braces here: Odin's block-owning constructs (proc, if, for) emit their
  ## own `{`, and a bare nested block is rare enough not to need one.
  let saved = ctx.indent
  ctx.indent += 1
  var lines: seq[string]
  for i, s in e.stmts:
    let code = tagTuckLine(ctx.genStmt(s, ind), if s == nil: 0 else: s.span.line)
    if code != "": lines.add(code)
    # A binding nothing after it reads (`let clocks = {tx: 255} spi2`, kept
    # for its call) is "declared but not used" to Odin, which refuses it.
    let unread = unreadBinding(e.stmts, i)
    if unread != "" and code != "":
      lines.add(ind & "  ".repeat(ctx.indent - saved) & "_ = " & unread)
  ctx.indent = saved
  lines.join("\n")
