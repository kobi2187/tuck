# compiler/codegen/c/c_stmts.nim
#
# Blocks and what they owe. C has no scope exit, so each open block keeps the
# list of what must run when it is left (`defer`, and the drops the ownership
# rules put in one), and every way out prints it: the block's end, a `return`,
# a `break` or `continue` out of it.
import std/[sets, strutils, tables]
import ../../[ast, ast_query, resolution, codegen_common]
import ./c_ctx, ./c_types, ./c_literals

proc leaves*(s: Expr): bool =
  ## Does control never reach what follows `s`?
  s != nil and s.kind in {exkReturn, exkRaise, exkBreak, exkContinue}

proc endsLeaving*(body: Expr): bool =
  if body == nil: return false
  if body.kind == exkBlock: body.stmts.len > 0 and endsLeaving(body.stmts[^1])
  else: body.leaves

proc payOwed(ctx: var CCodegenCtx, owed: seq[Owed]) =
  ## Last in, first out.
  for i in countdown(owed.high, 0):
    let o = owed[i]
    if o.node == nil: ctx.line(o.line)
    elif o.node.deferReleases:
      for s in o.node.deferBody.stmts: ctx.genCStmt(s)
    else:
      ctx.line("{")
      ctx.nested:
        # Its own scope, and none of the ones being left: a `defer` body
        # cannot leave the fn, and a `break` in it is its own loop's.
        let outer = ctx.scopes
        ctx.scopes = @[Scope()]
        for s in o.node.deferBody.stmts: ctx.genCStmt(s)
        ctx.payOwed(ctx.scopes[0].owed)
        ctx.scopes = outer
      ctx.line("}")

proc payDownTo*(ctx: var CCodegenCtx, depth: int) =
  ## What every scope from the innermost to `depth` owes, on the way out.
  for i in countdown(ctx.scopes.high, depth):
    let owed = ctx.scopes[i].owed
    ctx.payOwed(owed)

proc payOwedHere*(ctx: var CCodegenCtx) =
  ## What the innermost scope owes, at its own end.
  ctx.payOwed(ctx.scopes[^1].owed)

proc owesAnything*(ctx: CCodegenCtx): bool =
  for s in ctx.scopes:
    if s.owed.len > 0: return true
  false

proc owe*(ctx: var CCodegenCtx, o: Owed) = ctx.scopes[^1].owed.add o

proc genCBlock*(ctx: var CCodegenCtx, body: Expr) =
  ## The statements of `body`, in the scope already open.
  if body == nil: return
  if body.kind != exkBlock:
    ctx.genCStmt(body)
    return
  for s in body.stmts: ctx.genCStmt(s)

proc genCScope*(ctx: var CCodegenCtx, body: Expr, kind = scBlock): string {.discardable.} =
  ## `body` one level in, as its own scope, between braces the caller prints.
  ## Answers the label a `break` in it needs, or "".
  ctx.scopes.add Scope(kind: kind)
  ctx.nested:
    ctx.genCBlock(body)
    if not endsLeaving(body): ctx.payOwedHere()
  result = ctx.scopes[^1].label
  discard ctx.scopes.pop

proc genCDefer*(ctx: var CCodegenCtx, e: Expr) =
  if e.deferBody != nil: ctx.owe(Owed(node: e))

proc loopDepth(ctx: CCodegenCtx, e: Expr): int =
  for i in countdown(ctx.scopes.high, 0):
    if ctx.scopes[i].kind == scLoop: return i
  cUnsupported("a `break` or `continue` outside a loop", e)

proc asFrameJump(ctx: var CCodegenCtx, e: Expr): bool =
  ## In a stage, a jump out of a loop that pauses goes to another stage.
  let code = ctx.frameJumps.getOrDefault(cast[pointer](e))
  if code.len == 0: return false
  ctx.payDownTo(0)
  for c in code: ctx.line(c)
  true

proc genCBreak*(ctx: var CCodegenCtx, e: Expr) =
  ## Out of the loop. Inside a C `switch` that takes a label, since a C
  ## `break` there leaves only the switch.
  if ctx.asFrameJump(e): return
  let loop = ctx.loopDepth(e)
  ctx.payDownTo(loop)
  for i in loop + 1 .. ctx.scopes.high:
    if ctx.scopes[i].kind == scSwitch:
      if ctx.scopes[loop].label == "": ctx.scopes[loop].label = ctx.fresh()
      ctx.line("goto " & ctx.scopes[loop].label & ";")
      return
  ctx.line("break;")

proc genCContinue*(ctx: var CCodegenCtx, e: Expr) =
  if ctx.asFrameJump(e): return
  ctx.payDownTo(ctx.loopDepth(e))
  ctx.line("continue;")

# --- a fallible result nobody looked at (spec 4.9) ------------------------------------

proc routed(ctx: CCodegenCtx, value, site: string): string =
  "tk_route_unhandled(" & value & ".err, " & strLit(site) & ");" &
    (if ctx.errPolicy == "exit": " tk_exit(1);" else: "")

proc genCRouted*(ctx: var CCodegenCtx, s: Expr) =
  ## Hand an unanswered error to the global handler. A binding is tested where
  ## it stands, for an error only: `if r.ok` already answered absence. A
  ## dropped result is named, and anything but Ok goes.
  let site = ctx.res.shortcut(s)
  if s.kind == exkAssign and s.target != nil and s.target.kind == exkVar:
    cStmtGen(ctx, s)
    let name = ctx.genCExpr(s.target)
    ctx.line("if (" & name & ".status == TK_ERR) { " & ctx.routed(name, site) & " }")
    return
  let shape = ctx.shapeFor(if s.kind == exkDiscard: s.discardVal else: s)
  let t = ctx.temp(shape, ctx.genCExpr(if s.kind == exkDiscard: s.discardVal else: s))
  ctx.line("if (" & t & ".status != TK_OK) { " & ctx.routed(t, site) & " }")
