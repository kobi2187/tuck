# compiler/codegen/d/d_expr.nim
#
# D (dlang) backend, expressions and statements — the third backend beside
# nim_expr.nim (Nim) and odin_expr.nim (Odin). ROADMAP "Experimental #1".
#
# Structure mirrors the Odin backend (ctx object, small gen* procs, flat
# exhaustive dispatches). The EMITTED code follows one rule: for each Tuck
# construct use the most identical native D construct, but only where the
# semantics match what the Nim backend (the authority) implements — e.g. Seq[T]
# emits as a native T[] slice, match will emit as `final switch`, but !T/?T
# stays a value-carried TuckResult (D exceptions unwind nonlocally, which is
# a different semantic, so they are out).
#
# A construct this backend cannot emit yet DIES LOUDLY at emission time
# (dUnsupported) — never silent wrong code. Exception: an extern forwarder
# whose signature needs a not-yet-ported type emits a visible TODO comment;
# the D compiler then fails only if a call site actually references it,
# naming the symbol.
#
# THE CONCERNS. This file holds the two dispatches — genDExpr over expression
# kinds and genDStmt over statements — and nothing else. Each arm delegates to
# a module beside it: d_literals, d_calls, d_ops, d_memory, d_stmts, d_match,
# d_control, d_assign. They reach back into both dispatches through d_ctx's
# hooks, installed at the bottom of this file. D needs the second hook where
# Nim and Odin do not: a statement may be a `match`, and a match arm's body is
# statements.

import std/[strutils, tables]
import ../../[ast, resolution, ast_query, codegen_common]
import ./d_ctx
import ./d_assign, ./d_calls, ./d_control, ./d_literals, ./d_match, ./d_memory, ./d_ops, ./d_stmts
export d_ctx, d_literals, d_calls, d_ops, d_memory, d_stmts, d_match, d_control, d_assign


proc genDResConn(ctx: var DCodegenCtx, e: Expr): string =
  ## A holder's connection (lowering_connections): one runtime call each.
  case e.connOp
  of rcEnter:
    "rt.tuckHolderEnter()" &
      (if ctx.frameVar != "": "; " & ctx.frameVar & ".tuckHdr.holder = rt.tuckHolderCur" else: "")
  of rcLeave: "rt.tuckHolderLeave()"
  of rcPass:
    "rt.resourcePass(" & ctx.resourceTable(e.connKind) & ", " & ctx.genDExpr(e.connHandle) &
      ", " & $e.connLast & ")"
  of rcClaim:
    "rt.resourceClaim(" & ctx.resourceTable(e.connKind) & ", " & ctx.genDExpr(e.connHandle) & ")"

proc dExprDispatch(ctx: var DCodegenCtx, e: Expr): string

proc dStmtDispatch(ctx: var DCodegenCtx, s: Expr): string =
  ## One statement inside a block: indent + expression + `;`, except the
  ## constructs that lay themselves out.
  if s != nil and ctx.res.shortcut(s) != "":
    let code = ctx.genDExpr(s)
    if code != "": return ctx.genDRoutedStmt(s, code)
  # A match reached HERE is a statement by construction — genDStmt only
  # ever runs on a block's own top-level statements, never on a nested
  # expression — so it goes straight to genDMatchStmt, bypassing
  # genDExpr's matchArmsReturn check entirely. That check answers a
  # different question ("do this VALUE match's arms already return,
  # so no further wrapping is needed") and answered it wrong here: arms
  # with no explicit return, in a fn returning void, read as `false` and
  # fell into the value/IIFE form — which then only had room for the
  # arm's FIRST statement, stranding the rest as bare statements outside
  # the switch. Mirrors Odin's genStmt, which has the identical direct
  # dispatch for the identical reason.
  if s != nil and s.kind == exkMatch and s.subject != nil:
    let code = ctx.genDMatchStmt(s)
    if code == "": return ""
    return if code.endsWith("\n"): code else: code & "\n"
  if s != nil and ownsLayoutD(s):
    let code = ctx.genDExpr(s)
    if code == "": return ""
    return if code.endsWith("\n"): code else: code & "\n"
  let code = ctx.genDExpr(s)
  if code == "": return ""
  ctx.indD & code & ";\n"

proc dExprDispatch(ctx: var DCodegenCtx, e: Expr): string =
  ## The D backend's expression dispatch. Interface wraps and fn-refs (which
  ## need `&`) are handled before the kind; every ExprKind has an arm, so a new
  ## kind fails to compile here until D handles it.
  if e == nil: return ""
  # A concrete value entering an interface slot is copied into the variant
  # at THIS site — the checker marked it (spec 5.3).
  let w = ctx.res.wrapOf(e)
  if w.objName != "" and e.kind in {exkVar, exkCall, exkIfacePayload}:
    return ctx.genDInterfaceWrap(e, w)
  # A fn used as a VALUE needs `&` in D, whichever way it was written —
  # checked here, where exkVar and exkQualified both pass through.
  if e.kind in {exkVar, exkQualified} and ctx.isFnRefD(e):
    let name = if e.kind == exkVar: ctx.genDVarName(e) else: ctx.genDQualified(e)
    return "&" & name
  case e.kind
  of exkLit: ctx.genDLitTyped(e)
  of exkVar: ctx.genDVarName(e)
  of exkActorRef, exkRegisterRef, exkBufferRef, exkRegistryRef, exkPoolRef, exkSlabRef, exkArenaRef,
     exkMixinRef:
    e.refName
  of exkIs: raiseAssert "`is` is a match once checked (variant_is)"
  of exkLatestIs:
    # The slot is a value, zeroed until the first raise, hence the flag.
    let reg = e.latestReg.refName
    let pre = ctx.pkgQualifierD(declOrigin(ctx.module, ctx.realModules, reg,
                                           {dkRegistry}))
    "(" & pre & latestRaisedName(reg) & " && " & pre & "latest" & reg &
      " == " & pre & reg & "Kind." & e.latestEvent & ")"
  of exkField: ctx.genDField(e)
  of exkQualified: ctx.genDQualified(e)
  of exkStruct: ctx.genDStructLit(e)
  of exkList: ctx.genDList(e)
  of exkFill: ctx.genDFill(e)
  of exkBracket:
    # Indexing resolved to an at() call by the checker; a type application
    # never reaches codegen (mirrors both other backends).
    ctx.genDBracket(e)
  of exkBracketAssign: ctx.genIndexedStore(e)
  of exkCall: ctx.genDCall(e)
  of exkCombinator: ctx.genDCombinator(e)
  of exkChain:
    raiseAssert "codegen_d: a `..` chain reached the emitter; " &
      "lowering_chains rewrites every one into statements"
  of exkBinary: ctx.genDBinary(e)
  of exkUnary: ctx.genDUnary(e)
  of exkCast: ctx.genDCast(e)
  of exkBlock: ctx.genDBlock(e)
  of exkIf: ctx.genDIf(e)
  of exkMatch:
    if matchArmsReturn(e): ctx.genDMatchStmt(e) else: ctx.genDMatchExpr(e)
  of exkFor: ctx.genDFor(e)
  of exkWhile: ctx.genDWhile(e)
  of exkBreak: ctx.frameJumps.getOrDefault(cast[pointer](e), "break")
  of exkContinue: ctx.frameJumps.getOrDefault(cast[pointer](e), "continue")
  of exkAssign: ctx.genDAssign(e)
  of exkAppend: ctx.genDAppend(e)
  of exkCopy: ctx.genDCopy(e)
  # The program frees (the collector does not run): a drop walks what the
  # place owns (`rt.tuckDrop`); a reset leaves it empty after a move.
  of exkDrop: "rt.tuckDrop(" & ctx.genDExpr(e.dropped) & ")"
  of exkReset:
    let place = ctx.genDAssignTarget(e.resetPlace)
    place & " = typeof(" & place & ").init"
  of exkProbe: raiseAssert "codegen: a probe reached a backend that has none (tuck.nim refuses it)"
  of exkReturn: ctx.frameReturnD(ctx.genDReturn(e))
  of exkRaise: ctx.frameReturnD(ctx.genDRaise(e))
  of exkDiscard:
    # D already allows an expression statement's value to go unused, no
    # keyword needed — the identical construct to Tuck's `discard <expr>`.
    # A bare `discard` has nothing to drop, so it emits nothing.
    # ...except a bare name: dmd rejects `tmp;` ("has no effect"), and the
    # ownership pass leaves exactly that when the discarded value was bound to
    # a temporary it will drop at scope exit (A77).
    if e.discardVal == nil: ""
    elif e.discardVal.kind == exkVar: "cast(void) " & ctx.genDExpr(e.discardVal)
    else: ctx.genDExpr(e.discardVal)
  of exkTripleDot: pendingStmt(e, "rt.", "")
  of exkEnter:          # a protocol state move: the run-time shadow follows it
    if e.partSlot == 0: ""
    else: "rt.tuckPartEnter(" & $(e.partSlot - 1) & ", " & $e.stateCode & ")"
  of exkShareRef: "(*cast(" & dShareType(e.shareType) & "*)&rt.tuckShares[" & $e.shareSlot & "])"
  of exkRestart: ""                 # lowered before checking (system_super)
  of exkHandover: "rt.tuckHandover()"   # a barrier: the other side sees every write
  of exkStateIs: "rt.tuckPartIs(" & $max(e.partSlot - 1, 0) & ", " & $e.stateCode & ")"
  of exkImport: ""   # imports are assembled by dImports from realModules
  of exkIfaceCall: ctx.genDIfaceCall(e)
  of exkIfaceIs:
    # `| Flac f ->`'s test: the interface value's tag (lowering_iface).
    "(" & ctx.genDExpr(e.tagSubject) & ".tag == " & ctx.importPrefixD(e.tagIface) &
      e.tagIface & "Tag." &
      e.tagIface & "_is_" & e.tagObject & ")"
  of exkIfacePayload:
    ctx.genDExpr(e.tagSubject) & "." & e.tagObject & "Val"
  of exkWrapOk:
    # A plain value into a `?T` place (lowering_optional), instantiated
    # explicitly so a literal takes T rather than its own default type.
    "rt.tok!(" & ctx.dType(e.optInner) & ")(" & ctx.genDExpr(e.optValue) & ")"
  of exkEmpty: "(" & ctx.dType(e.emptyType) & ").init"
  of exkAbsent: "rt.tnone!(" & ctx.dType(e.optInner) & ")()"
  of exkPoolOp: ctx.genDPoolOp(e)
  of exkSlabOp: ctx.genDSlabOp(e)
  of exkArenaReset:
    let q = ctx.dArena(e.arenaRef.refName)
    q[0 ..< q.len - e.arenaRef.refName.len] & arenaResetProc(e.arenaRef.refName) & "()"
  of exkSlabCell:
    # The value in the cell a reference names (lowering_slab), checked.
    ctx.dCellValue(e.cellSlab.refName, ctx.genDExpr(e.cellRef))
  of exkOrdinal:
    # A cast, for an enum and a bool alike: D converts both to their ordinal.
    # A sum that carries data is asked for its tag.
    "cast(" & dPrimName("int") & ")(" & ctx.genDExpr(e.ordinalOf) &
      sumTagSuffix(ctx.module, ctx.res.typeFor(e.ordinalOf)) & ")"
  of exkValidate:
    "validate_" & ctx.res.typeFor(e.validated).name & "(" &
      ctx.genDExpr(e.validated) & ")"
  of exkSend: ctx.genDSend(e)
  of exkSelect: ctx.genDSelect(e)
  of exkCritical: ctx.genDCritical(e)
  of exkDefer: ctx.genDDefer(e)
  of exkHandleOpen:
    "rt.resourceOpen(" & ctx.resourceTable(e.openKind) & ", " & ctx.genDExpr(e.openHandle) & ")"
  of exkFinish:
    "rt.finishResource(" & ctx.resourceTable(e.finishKind) & ", " &
      ctx.genDExpr(e.finishHandle) & ")"
  of exkResConn: ctx.genDResConn(e)
  of exkAcquire:
    "rt.acquireResource(" & ctx.resourceTable(e.acquireKind) & ", " &
      ctx.genDExpr(e.acquireRef) & ", " &
      escape(acquireSite(e, ctx.moduleName)) & ", " & ctx.genDExpr(e.acquireCloser) & ")"

dExprGen = dExprDispatch
dStmtGen = dStmtDispatch
