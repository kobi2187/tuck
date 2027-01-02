# compiler/codegen/odin/odin_expr.nim
#
# Odin backend, expressions. Mirrors nim_expr.nim (the Nim backend) construct for
# construct: !T/?T result auto-wrap, record construction with invariant
# validation, payload sum types,
# actors with message envelopes, registries, mixins/extern bindings,
# pending stubs, and qualified module references. Generated code links
# against compiler/tuck_rt.odin the way Nim output imports
# compiler/tuck_rt.nim.
#
# Started as a copy of codegen_beef.nim: both target value-type, no-GC
# languages, so ~1150 of its lines are AST logic that ports unchanged and
# only the emitted syntax differs. Keep the two diffable — a fix in one is
# usually a fix in the other.
#
# THE CONCERNS. This file is the dispatch and nothing else; each arm delegates
# to a module beside it — odin_literals, odin_calls, odin_ops, odin_memory,
# odin_match, odin_stmts, odin_control, odin_assign. They reach back into the
# dispatch through odin_ctx's genOdinExpr hook, installed at the bottom of
# this file.

import std/[strutils, tables]
import ../../[ast, resolution, ast_query, codegen_common]
import ./odin_util, ./odin_ctx
import ./odin_assign, ./odin_calls, ./odin_control, ./odin_literals, ./odin_match, ./odin_memory, ./odin_ops, ./odin_stmts
export odinLibSpec, odin_ctx, odin_util, odin_literals, odin_calls, odin_ops, odin_memory, odin_match, odin_stmts, odin_control, odin_assign


proc genOdinResConn(ctx: var OdinCodegenCtx, e: Expr): string =
  ## A holder's connection (lowering_connections): one runtime call each.
  case e.connOp
  of rcEnter:
    "rt.tuckHolderEnter()" &
      (if ctx.frameVar != "": "; " & ctx.frameVar & ".tuckHdr.holder = rt.tuckHolderCur" else: "")
  of rcLeave: "rt.tuckHolderLeave()"
  of rcPass:
    "rt.resourcePass(&" & ctx.resourceTable(e.connKind) & ", " & ctx.genOdinExpr(e.connHandle) &
      ", " & $e.connLast & ")"
  of rcClaim:
    "rt.resourceClaim(&" & ctx.resourceTable(e.connKind) & ", " & ctx.genOdinExpr(e.connHandle) & ")"

proc odinExprDispatch(ctx: var OdinCodegenCtx, e: Expr): string =
  ## The Odin backend's expression dispatch. An interface wrap is handled
  ## before the kind; every ExprKind has an arm, so a new kind fails to compile
  ## here until Odin handles it.
  if e == nil: return ""
  let ind = "  ".repeat(ctx.indent)
  let w = ctx.res.wrapOf(e)
  if w.objName != "" and e.kind in {exkVar, exkCall, exkIfacePayload}:
    return ctx.genInterfaceWrap(e, w)
  case e.kind
  of exkLit: ctx.genLit(e)
  of exkVar: ctx.genVar(e)
  of exkActorRef, exkRegisterRef, exkBufferRef, exkRegistryRef, exkPoolRef, exkSlabRef, exkArenaRef,
     exkMixinRef:
    e.refName
  of exkIs: raiseAssert "`is` is a match once checked (variant_is)"
  of exkLatestIs:
    # The slot is a value, zeroed until the first raise, hence the flag.
    let reg = e.latestReg.refName
    let pre = ctx.pkgQualifier(declOrigin(ctx.module, ctx.realModules, reg,
                                          {dkRegistry}))
    "(" & pre & latestRaisedName(reg) & " && " & pre & "latest" & reg &
      " == ." & e.latestEvent & ")"
  of exkField: ctx.genFieldAccess(e, ind)
  of exkQualified: genQualified(ctx, e)
  of exkCall: ctx.genOdinCall(e)
  of exkCombinator: ctx.genOdinCombinator(e)
  of exkStruct: ctx.genStructLit(e)
  of exkList: ctx.genList(e)
  of exkFill: ctx.genFill(e)
  of exkBracket: ctx.genCallResolved(e)
  of exkBracketAssign: ctx.genIndexedStore(e)
  of exkFor: ctx.genFor(e, ind)
  of exkWhile: ctx.genWhile(e, ind)
  of exkBreak: ctx.frameJumps.getOrDefault(cast[pointer](e), "break")
  of exkContinue: ctx.frameJumps.getOrDefault(cast[pointer](e), "continue")
  of exkBinary: ctx.genBinary(e)
  of exkUnary: ctx.genUnary(e)
  of exkCast: ctx.genOdinCast(e)
  of exkBlock: ctx.genBlock(e, ind)
  of exkIf: ctx.genIf(e, ind)
  of exkAssign: ctx.genAssign(e)
  of exkAppend: ctx.genAppend(e)
  of exkCopy: ctx.genOdinCopy(e)
  of exkDrop: ctx.genDrop(e)
  # The place is empty after a move (rule M): its drop frees nothing.
  of exkReset: ctx.genOdinAssignTarget(e.resetPlace) & " = {}"
  of exkProbe: raiseAssert "codegen: a probe reached a backend that has none (tuck.nim refuses it)"
  of exkMatch: (if e.subject != nil: ctx.genMatchExpr(e) else: "")
  of exkReturn: ctx.genReturnStmt(e)
  of exkRaise: ctx.frameReturn(ctx.genRaise(e))
  of exkDiscard:
    # Odin has no `discard` keyword; `_ = expr` is its own native value-drop
    # (same construct Go uses). A bare `discard` has nothing to drop, so it
    # emits nothing — genStmt already skips an empty statement cleanly.
    ctx.genOdinDiscard(e)
  of exkTripleDot: pendingStmt(e, "rt.", "")
  of exkEnter:          # a protocol state move: the run-time shadow follows it
    if e.partSlot == 0: ""
    else: "rt.tuckPartEnter(" & $(e.partSlot - 1) & ", " & $e.stateCode & ")"
  of exkShareRef: "(^" & e.shareType & ")(&rt.tuckShares[" & $e.shareSlot & "])^"   # plain types keep their names
  of exkRestart: ""                 # lowered before checking (system_super)
  of exkHandover: "rt.tuckHandover()"   # a barrier: the other side sees every write
  of exkStateIs: "rt.tuckPartIs(" & $max(e.partSlot - 1, 0) & ", " & $e.stateCode & ")"
  of exkChain:
    raiseAssert "codegen_odin: a `..` chain reached the emitter; " &
      "lowering_chains rewrites every one into statements"
  of exkSend: ctx.genSend(e)
  of exkSelect: ctx.genOdinSelect(e, ind)
  of exkCritical: ctx.genOdinCritical(e, ind)
  of exkDefer: ctx.genDefer(e, ind)
  of exkHandleOpen:
    "rt.resourceOpen(&" & ctx.resourceTable(e.openKind) & ", " & ctx.genOdinExpr(e.openHandle) & ")"
  of exkFinish:
    "rt.finishResource(&" & ctx.resourceTable(e.finishKind) & ", " &
      ctx.genOdinExpr(e.finishHandle) & ")"
  of exkResConn: ctx.genOdinResConn(e)
  of exkAcquire:
    "rt.acquireResource(&" & ctx.resourceTable(e.acquireKind) & ", " &
      ctx.genOdinExpr(e.acquireRef) & ", " &
      escape(acquireSite(e, ctx.moduleName)) & ", " & ctx.genOdinExpr(e.acquireCloser) & ")"
  of exkImport: ""  # imports are declarations, never expression position
  of exkOrdinal: ctx.genOrdinal(e)
  of exkIfaceCall: ctx.genIfaceCall(e)
  of exkIfaceIs:
    # `| Flac f ->`'s test: the interface value's tag (lowering_iface).
    "(" & ctx.genOdinExpr(e.tagSubject) & ".tag == ." & e.tagIface & "_is_" &
      e.tagObject & ")"
  of exkIfacePayload:
    ctx.genOdinExpr(e.tagSubject) & "." & e.tagObject & "Val"
  of exkWrapOk:
    # A plain value into a `?T` place (lowering_optional). Typed, so an
    # untyped literal takes T rather than `int`.
    "rt.TuckResult(" & ctx.odinType(e.optInner) & "){status = .Ok, value = " &
      ctx.genOdinExpr(e.optValue) & "}"
  of exkEmpty: ctx.odinType(e.emptyType) & "{}"
  of exkAbsent: "rt.tnone(" & ctx.odinType(e.optInner) & ")"
  of exkPoolOp: ctx.genOdinPoolOp(e)
  of exkSlabOp: ctx.genOdinSlabOp(e)
  of exkArenaReset:
    ctx.odinArenaPkg(e.arenaRef.refName) & arenaResetProc(e.arenaRef.refName) & "()"
  of exkSlabCell:
    # The value in the cell a reference names (lowering_slab), checked.
    ctx.odinCellValue(e.cellSlab.refName, ctx.genOdinExpr(e.cellRef))
  of exkValidate:
    "validate_" & ctx.res.typeFor(e.validated).name & "(" &
      ctx.genOdinExpr(e.validated) & ")"

odinExprGen = odinExprDispatch
