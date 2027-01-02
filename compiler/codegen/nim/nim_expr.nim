# compiler/codegen/nim/nim_expr.nim
#
# STAGE 8 OF THE PIPELINE — the tree becomes Nim source text.
# (odin_expr.nim and d_expr.nim are this file's twins.)
#
# This is the least mysterious stage: walk the tree, print strings. By the time
# code reaches here every hard question has been answered — types check,
# effects add up, names cannot collide, the fancy constructs are lowered away.
# What is left is transcription.
#
# THE SHAPE OF A CODE GENERATOR, and why the long `case` statements stay long.
#
# genExpr and genDecl are each one big `case` over node kinds, one arm per
# kind. They are long, and they are deliberately NOT split up. The reason is
# that Nim errors on a `case` that misses an enum value — so the day someone
# adds a node kind to ast.nim, the compiler immediately names every backend
# that has not handled it yet. Break the dispatch into smaller procs and that
# error becomes a silent gap that ships.
#
# The rule this codebase follows: LENGTH IS NOT THE PROBLEM, NESTING IS. A flat
# 200-line dispatch where every arm is one line is easy to read. A 40-line proc
# nested four deep is not. So the dispatch stays whole and the arms delegate to
# small named procs — genFnDecl, genObjectDecl, genTaskDecl, and so on.
#
# WHAT IS SHARED WITH THE ODIN BACKEND, AND WHAT IS NOT.
#
# Shared, in codegen_common.nim: logic that has nothing to do with which
# language is being emitted — errNameFor, actorSingletonName.
# These were byte-identical copies in both backends and had no business being
# duplicated.
#
# NOT shared, on purpose: anything whose difference IS the target syntax.
# genObjectDecl exists in both files because Nim spells it `type X = object`
# and Odin spells it `X :: struct {}`. A shared abstraction over that would
# need a mini templating layer, which is harder to read than two honest copies.
# Share the logic; never share the syntax.
#
# A DECISION TABLE is not here. It is lowered before any emitter runs
# (lowering_decisions.nim) into a `match` over a packed integer key, or an
# `if` chain, and printed as one. Only `exkOrdinal` — how this target spells
# an enum or bool's ordinal — is backend syntax, and it is one arm below.
#
# THE CONCERNS. This file is the dispatch and nothing else; each arm delegates
# to a module beside it — nim_literals, nim_calls, nim_ops, nim_memory,
# nim_control, nim_assign, nim_match, with statement sequencing in nim_stmts.
# They reach back into the dispatch through nim_ctx's genExpr hook, which this
# module installs when it is loaded (bottom of the file).

import std/[strutils, sets, tables]
import ../../[ast, resolution, ast_query, codegen_common]
from ../../ownership_rules import isPlaceRead
from ../../ownership_elab import owning
import ./nim_type, ./nim_ctx
import ./nim_assign, ./nim_calls, ./nim_control, ./nim_literals, ./nim_match, ./nim_memory, ./nim_ops, ./nim_stmts
export genType, nim_ctx, nim_stmts, nim_calls


proc genResConn(ctx: var CodegenCtx, e: Expr): string =
  ## A holder's connection (lowering_connections): one runtime call each.
  case e.connOp
  of rcEnter:
    # In a frame the holder is the frame's, restored by each stage (#216).
    "tuckHolderEnter()" &
      (if ctx.frameVar != "": "; " & ctx.frameVar & ".tuckHdr.holder = tuckHolderCur" else: "")
  of rcLeave: "tuckHolderLeave()"
  of rcPass:
    "resourcePass(" & resourceTableName(e.connKind) & ", " & ctx.genExpr(e.connHandle) &
      ", " & $e.connLast & ")"
  of rcClaim:
    "resourceClaim(" & resourceTableName(e.connKind) & ", " & ctx.genExpr(e.connHandle) & ")"

proc nimExprDispatch(ctx: var CodegenCtx, e: Expr): string =
  ## The Nim backend's expression dispatch. An interface wrap is emitted
  ## around the node first (`wrapping` stops it re-wrapping itself); every
  ## ExprKind has an arm, so a new kind fails to compile here.
  if e == nil: return ""
  let ind = "  ".repeat(ctx.indent)
  let w = ctx.res.wrapOf(e)
  if w.objName != "" and e.id notin ctx.wrapping:
    let (ifaceName, objName) = resolveWrapNames(ctx.module, w.iface, w.objName)
    ctx.wrapping.incl(e.id)
    var inner = ctx.genExpr(e)
    ctx.wrapping.excl(e.id)
    # A place wrapped where it stands is its own bits, as on Odin: Nim's
    # constructor would copy it, and nothing would free that copy. Where the
    # wrapped value is to own its parts, the rules wrote the copy or the move.
    if ctx.res.isPlaceRead(e) and not e.movedOut and
       ctx.res.owning(ctx.module, ctx.res.typeFor(e)):
      inner = "tuckBits(" & inner & ")"
    return genInterfaceWrap(inner, ifaceName, objName)
  case e.kind
  of exkLit: ctx.genLit(e)
  # A read the ownership rules move (rule M at an owned place's final use)
  # says so: the value, and the place left empty.
  of exkVar: (if e.movedOut: "tuckMove(" & ctx.genVar(e) & ")" else: ctx.genVar(e))
  of exkActorRef, exkRegisterRef, exkBufferRef, exkRegistryRef, exkPoolRef, exkSlabRef, exkArenaRef, exkMixinRef:
    e.refName
  of exkIs: raiseAssert "`is` is a match once checked (variant_is)"
  of exkLatestIs:
    # False until the first raise (spec Part 10's query).
    let reg = e.latestReg.refName
    "(" & latestRaisedName(reg) & " and latest" & reg & " == " & reg & "Kind." &
      e.latestEvent & ")"
  of exkField:
    let read = ctx.genFieldAccess(e, ind)
    if e.movedOut and not ctx.res.hasCall(e): "tuckMove(" & read & ")" else: read
  of exkQualified: genQualified(ctx, e)
  of exkCall: ctx.genCallExpr(e)
  of exkCombinator: ctx.genCombinator(e)
  of exkStruct: ctx.genStruct(e)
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
  of exkCast: ctx.genCast(e)
  of exkBlock: ctx.genBlock(e, ind)
  of exkIf: ctx.genIf(e, ind)
  of exkAssign: ctx.genExprAssign(e)
  of exkAppend: ctx.genAppend(e)
  # The rules' copies, drops and resets are printed (tuck_rt, "memory"). A
  # literal copied to be owned (`cpStatic`) is already one: a string literal
  # is copied by Nim's own assignment, and a drop leaves a static one alone.
  of exkCopy: ctx.genCopy(e)
  of exkDrop: "tuckDrop(" & ctx.genExpr(e.dropped) & ")"
  of exkReset: "tuckReset(" & ctx.genAssignTarget(e.resetPlace) & ")"
  of exkProbe: ctx.genProbe(e)
  of exkMatch: ctx.genExprMatch(e)
  of exkReturn: ctx.genReturn(e)
  of exkRaise: ctx.genRaise(e)
  of exkDiscard: ctx.genDiscard(e)
  of exkTripleDot: pendingStmt(e, "", "discard")
  of exkEnter:                  # a protocol state move: the run-time shadow follows it
    if e.partSlot == 0: "discard"
    else: "tuckPartEnter(" & $(e.partSlot - 1) & ", " & $e.stateCode & ")"
  of exkShareRef: "cast[ptr " & nimPrimitive(e.shareType) & "](addr tuckShares[" & $e.shareSlot & "])[]"
  of exkRestart: "discard"          # lowered before checking (system_super)
  of exkHandover: "tuckHandover()"   # a barrier: the other side sees every write
  of exkStateIs: "tuckPartIs(" & $max(e.partSlot - 1, 0) & ", " & $e.stateCode & ")"
  of exkChain:
    raiseAssert "codegen: a `..` chain reached the emitter; lowering_chains " &
      "rewrites every one into statements"
  of exkSend: ctx.genExprSend(e)
  of exkSelect: ctx.genExprSelect(e)
  of exkCritical: ctx.genCritical(e, ind)
  of exkDefer: ctx.genDefer(e, ind)
  of exkHandleOpen:
    "resourceOpen(" & resourceTableName(e.openKind) & ", " & ctx.genExpr(e.openHandle) & ")"
  of exkFinish:
    "finishResource(" & resourceTableName(e.finishKind) & ", " &
      ctx.genExpr(e.finishHandle) & ")"
  of exkResConn: ctx.genResConn(e)
  of exkAcquire:
    # The acquire SITE is supplied here, from the span: it is what lets the
    # OPEN RESOURCES report say WHERE a leaked handle came from.
    "acquireResource(" & resourceTableName(e.acquireKind) & ", " &
      ctx.genExpr(e.acquireRef) & ", " &
      escape(acquireSite(e, ctx.moduleName)) & ", " & ctx.genExpr(e.acquireCloser) & ")"
  of exkImport: ""  # imports are declarations, never expression position
  of exkOrdinal:
    # Enum and bool alike; a sum that carries data is asked for its tag.
    "ord(" & ctx.genExpr(e.ordinalOf) &
      sumTagSuffix(ctx.module, ctx.res.typeFor(e.ordinalOf)) & ")"
  of exkValidate: "validate(" & ctx.genExpr(e.validated) & ")"
  of exkIfaceCall: ctx.genIfaceCall(e, ind)
  of exkIfaceIs:
    # `| Flac f ->`'s test: the interface value's tag (lowering_iface).
    "(" & ctx.genExpr(e.tagSubject) & ".tag == " & e.tagIface & "_is_" &
      e.tagObject & ")"
  of exkIfacePayload: ctx.genExpr(e.tagSubject) & "." & e.tagObject & "Val"
  of exkWrapOk:
    # A plain value into a `?T` place (lowering_optional). The object
    # constructor, not `tok[T](v)`, for the bracket ambiguity genReturn notes.
    # The value goes in by its bits: whoever owned it still does, or gave it.
    "TuckResult[" & genType(e.optInner) & "](status: tsOk, value: " &
      ctx.byBits(e.optInner, ctx.genExpr(e.optValue)) & ")"
  of exkEmpty: "default(" & genType(e.emptyType) & ")"
  of exkAbsent: "TuckResult[" & genType(e.optInner) & "](status: tsAbsent)"
  of exkPoolOp: ctx.genPoolOp(e)
  of exkSlabOp: ctx.genSlabOp(e)
  of exkArenaReset: arenaResetProc(e.arenaRef.refName) & "()"
  of exkSlabCell:
    # The value in the cell a reference names (lowering_slab), checked.
    ctx.cellValue(e.cellSlab.refName, ctx.genExpr(e.cellRef))

nimExprGen = nimExprDispatch
