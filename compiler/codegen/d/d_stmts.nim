# compiler/codegen/d/d_stmts.nim
#
# Statements in sequence: blocks and nested bodies, a body that may be one
# statement, dropped results and error routing. The statement dispatch
# itself (genDStmt) is in d_expr.nim, reached through d_ctx's hook.

import ../../[ast, resolution, codegen_common]
import ./d_ctx
import ./d_literals

proc ownsLayoutD*(s: Expr): bool =
  ## Constructs that emit their own indentation, braces and newlines.
  s.kind in {exkIf, exkFor, exkWhile, exkBlock, exkMatch, exkSelect, exkDefer,
             exkCritical}

proc genDDroppedResult(ctx: var DCodegenCtx, s: Expr,
                       stmtCode: string): string =
  ## A fallible result DROPPED in statement position (spec 4.9). The checker
  ## recorded the site; here it is captured, tested, and handed to the global
  ## handler.
  ##
  ## No value is fabricated — the result is discarded, not replaced with a
  ## zero, which is what `continue` promises. Under `exit` the handler still
  ## runs first: it is the hook for diagnostics, and the program stops after.
  let tn = ctx.freshName("tuckDrop")
  let site = ctx.res.shortcut(s)
  let handler = unhandledCallee(ctx.res, ctx.module, "rt.")
  var onErr = handler & "(" & tn & ".err, \"" & site & "\");"
  if ctx.errPolicy == "exit":
    onErr.add(" rt.exit(1);")
  ctx.indD & "{ auto " & tn & " = " & stmtCode & ";\n" &
    ctx.indD & "  if (" & tn & ".status != rt.TuckStatus.Ok) { " & onErr &
    " } }\n"

proc genDRoutedStmt*(ctx: var DCodegenCtx, s: Expr, stmtCode: string): string =
  ## Route an unanswered error to the global handler.
  ##
  ## Two shapes, because a BINDING is not an expression: capturing
  ## `auto r = f();` in a temp would emit `auto tuckDrop1 = auto r = f();`,
  ## and wrapping it in `{ }` would scope the binding away from the rest of
  ## the block. A binding already names its value, so it is tested in place.
  ##
  ## It is also tested for `.Err` and not `!= .Ok`: a binding only reaches
  ## here as the `!?T` case where `if r.ok:` answered ABSENCE and left the
  ## error open, and an absence the author handled must not fire the handler.
  if s == nil or s.kind != exkAssign or s.target == nil or
     s.target.kind != exkVar:
    return ctx.genDDroppedResult(s, stmtCode)
  let site = ctx.res.shortcut(s)
  let name = s.target.name
  let handler = unhandledCallee(ctx.res, ctx.module, "rt.")
  var onErr = handler & "(" & name & ".err, \"" & site & "\");"
  if ctx.errPolicy == "exit":
    onErr.add(" rt.exit(1);")
  ctx.indD & stmtCode & ";\n" &
    ctx.indD & "if (" & name & ".status == rt.TuckStatus.Err) { " & onErr &
    " }\n"

proc genDBlock*(ctx: var DCodegenCtx, e: Expr): string =
  ## A block's statements, each on its own line at the current indent.
  for s in e.stmts:
    result.add(tagTuckLine(ctx.genDStmt(s), if s == nil: 0 else: s.span.line))

proc genDNested*(ctx: var DCodegenCtx, body: Expr): string =
  ## A branch/loop body one level deeper, always brace-wrapped by the caller.
  ## A nested body is its own SCOPE, so a name declared inside it is gone
  ## afterwards. `definedVars` decides declaration-vs-assignment and was keyed
  ## by bare name with no scope: a second `let lead` in a SIBLING branch saw
  ## the name present and emitted an assignment to a variable the first branch
  ## had taken out of scope. Restoring the set makes emitted scoping match
  ## Tuck's — the codegen twin of the checker's name-keyed shadow bug.
  let savedVars = ctx.definedVars
  ctx.indent += 1
  result = if body == nil: ""
           elif body.kind == exkBlock: ctx.genDBlock(body)
           else: ctx.genDStmt(body)
  ctx.indent -= 1
  ctx.definedVars = savedVars

proc genDStmtOrBlock*(ctx: var DCodegenCtx, body: Expr): string =
  ## A body that may be a block or one statement, emitted at the current
  ## indent.
  if body == nil: return ""
  if body.kind == exkBlock: ctx.genDBlock(body)
  else: ctx.genDStmt(body)
