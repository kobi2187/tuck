# compiler/codegen/c/c_expr.nim
#
# The C backend's two dispatches: genCExpr over expressions, genCStmt over
# statements. Each arm delegates to the module of its concern, named as its
# twins are in the other backends. Every kind is named, so a new one does not
# compile until C handles it or refuses it.
import std/[sets, strutils]
import ../../[ast, ast_query, codegen_common, resolution]
import ./c_ctx, ./c_types, ./c_helpers, ./c_instances, ./c_literals, ./c_ops,
       ./c_calls, ./c_stmts, ./c_assign, ./c_control, ./c_match,
       ./c_store, ./c_registry, ./c_hardware, ./c_actors
export c_ctx, c_types, c_helpers, c_instances, c_literals, c_ops, c_calls, c_stmts,
       c_store, c_actors, c_hardware

proc genWrapOk(ctx: var CCodegenCtx, e: Expr): string =
  ## A plain value into a `T?` place (lowering_optional).
  let s = ctx.shapeFor(e)
  let v = ctx.genAs(e.optValue, ctx.elemShape(s))
  "(" & s.c & "){.status = TK_OK, .value = " & v & "}"

proc genOrdinal(ctx: var CCodegenCtx, e: Expr): string =
  let s = ctx.shapeFor(e.ordinalOf)
  let v = ctx.genCExpr(e.ordinalOf)
  "((int64_t)(" & v & ")" & (if s.kind == skSum: ".kind" else: "") & ")"

proc genPending(ctx: var CCodegenCtx, e: Expr) =
  ## A `...`: the stub's report, inside a fn; nothing outside one.
  if e.stubFn == "": return
  ctx.line("tk_pending(" & strLit(e.stubFn) & ", " & $(e.stubPlan in {ppRoute, ppRouteStop}) &
           ", " & $(e.stubPlan in {ppStop, ppRouteStop}) & ");")

proc cStmtDispatch(ctx: var CCodegenCtx, s: Expr)

proc cExprDispatch(ctx: var CCodegenCtx, e: Expr): string =
  if e == nil: return ""
  # A concrete value entering an interface's place (the checker marked it).
  let w = ctx.res.wrapOf(e)
  if w.objName != "" and e.kind in {exkVar, exkCall, exkIfacePayload}:
    return ctx.genIfaceWrap(e, w)
  case e.kind
  of exkLit: ctx.genCLit(e)
  of exkVar: ctx.genCVar(e)
  of exkField: ctx.genCField(e)
  of exkQualified: ctx.genCQualified(e)
  of exkStruct: ctx.genCStruct(e)
  of exkList: ctx.genCList(e)
  of exkFill: ctx.genCFill(e)
  of exkBracket, exkBracketAssign: ctx.genCBracket(e)
  of exkCall: ctx.genCCall(e)
  of exkCombinator: ctx.genCCombinator(e)
  of exkBinary: ctx.genCBinary(e)
  of exkUnary: ctx.genCUnary(e)
  of exkCast: ctx.genCCast(e)
  of exkIf: ctx.genCIfValue(e)
  of exkMatch: ctx.genCMatchValue(e)
  of exkCopy: ctx.genCCopy(e)
  of exkIfaceCall: ctx.genCIfaceCall(e)
  of exkIfaceIs: ctx.ifaceIs(e)
  of exkIfacePayload: ctx.ifacePayload(e)
  of exkWrapOk: ctx.genWrapOk(e)
  of exkEmpty: "(" & ctx.shapeOf(e.emptyType).c & "){0}"
  of exkAbsent: "(" & ctx.shapeFor(e).c & "){.status = TK_ABSENT}"
  of exkOrdinal: ctx.genOrdinal(e)
  of exkBlock:
    if e.stmts.len == 1: ctx.genCExpr(e.stmts[0])
    else: cUnsupported("a block as a value", e)
  of exkImport: ""
  of exkFor, exkWhile, exkBreak, exkContinue, exkAssign, exkAppend, exkDrop,
     exkReset, exkReturn, exkRaise, exkDiscard, exkTripleDot, exkValidate,
     exkDefer:
    ctx.cStmtDispatch(e)
    ""
  of exkChain: raiseAssert "codegen_c: a `..` chain reached the emitter; " &
    "lowering_chains rewrites every one into statements"
  of exkProbe: raiseAssert "codegen: a probe reached a backend that has none (tuck.nim refuses it)"
  of exkIs: raiseAssert "`is` is a match once checked (variant_is)"
  of exkRestart: ""                 # lowered before checking (system_super)
  of exkCritical, exkArenaReset, exkSend, exkSelect:
    ctx.cStmtDispatch(e)
    ""
  of exkBufferRef: ctx.genCBuffer(e)
  of exkHandover: ctx.genCHandover()
  of exkEnter: ctx.genCEnter(e)
  of exkShareRef: ctx.genCShare(e)
  of exkStateIs: ctx.genCStateIs(e)
  of exkLatestIs: ctx.genCLatestIs(e)
  of exkPoolOp: ctx.genCPoolOp(e)
  of exkSlabOp: ctx.genCSlabOp(e)
  of exkSlabCell: ctx.genCSlabCell(e)
  of exkFinish: ctx.genCFinish(e)
  of exkResConn: ctx.genCResConn(e)
  of exkHandleOpen: ctx.genCHandleOpen(e)
  of exkAcquire: ctx.genCAcquire(e)
  of exkMixinRef, exkRegisterRef, exkRegistryRef, exkPoolRef, exkSlabRef,
     exkArenaRef, exkActorRef: e.refName

proc genDiscard(ctx: var CCodegenCtx, e: Expr) =
  if e.discardVal == nil: return
  let text = ctx.genCExpr(e.discardVal)
  if text != "": ctx.line("(void)" & text & ";")

proc genDrop(ctx: var CCodegenCtx, e: Expr) =
  let code = ctx.dropStmt(ctx.shapeFor(e.dropped), ctx.genCExpr(e.dropped))
  if code != "": ctx.line(code)

proc genValue(ctx: var CCodegenCtx, s: Expr) =
  ## An expression for its effect. A bare name or number left over has none.
  let text = ctx.genCExpr(s)
  if text != "" and '(' in text or '=' in text: ctx.line(text & ";")

proc cStmtDispatch(ctx: var CCodegenCtx, s: Expr) =
  if s == nil: return
  case s.kind
  of exkIf: ctx.genCIf(s)
  of exkMatch: ctx.genCMatch(s)
  of exkFor: ctx.genCFor(s)
  of exkWhile: ctx.genCWhile(s)
  of exkBreak: ctx.genCBreak(s)
  of exkContinue: ctx.genCContinue(s)
  of exkReturn: ctx.genCReturn(s)
  of exkRaise: ctx.genCRaise(s)
  of exkAssign: ctx.genCAssign(s)
  of exkAppend: ctx.genCAppend(s)
  of exkReset: ctx.genCReset(s)
  of exkDrop: ctx.genDrop(s)
  of exkDefer: ctx.genCDefer(s)
  of exkDiscard: ctx.genDiscard(s)
  of exkTripleDot: ctx.genPending(s)
  of exkValidate:
    ctx.line(ctx.requestValidator(ctx.res.typeFor(s.validated).name) & "(" &
             ctx.genCExpr(s.validated) & ");")
  of exkArenaReset: ctx.genCArenaReset(s)
  of exkSend: ctx.genCSend(s)
  of exkSelect: ctx.genCSelect(s)
  of exkBlock:
    ctx.line("{")
    ctx.genCScope(s)
    ctx.line("}")
  of exkCritical: ctx.genCCritical(s)
  of exkLit, exkVar, exkField, exkQualified, exkStruct, exkList, exkFill,
     exkBracket, exkBracketAssign, exkCall, exkCombinator, exkBinary, exkUnary,
     exkCast, exkCopy, exkIfaceCall, exkIfaceIs, exkIfacePayload, exkWrapOk,
     exkAbsent, exkEmpty, exkOrdinal, exkImport, exkChain, exkIs, exkRestart,
     exkActorRef, exkRegisterRef, exkBufferRef, exkHandover, exkEnter, exkShareRef, exkStateIs,
     exkRegistryRef, exkLatestIs, exkPoolRef, exkPoolOp, exkSlabRef,
     exkSlabOp, exkSlabCell, exkArenaRef, exkMixinRef,
     exkFinish, exkResConn, exkHandleOpen, exkAcquire, exkProbe:
    ctx.genValue(s)

proc cStmtRouted(ctx: var CCodegenCtx, s: Expr) =
  ## One statement: a fallible result nobody answered goes to the handler.
  let outer = ctx.tuckLine
  if s != nil and s.span.line > 0: ctx.tuckLine = s.span.line
  defer: ctx.tuckLine = outer
  if s != nil and ctx.res.shortcut(s) != "" and not ctx.routing:
    ctx.routing = true
    ctx.genCRouted(s)
    ctx.routing = false
  else: ctx.cStmtDispatch(s)

cExprGen = cExprDispatch
cStmtGen = cStmtRouted
