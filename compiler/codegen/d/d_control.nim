# compiler/codegen/d/d_control.nim
#
# Control flow: raise and return (wrapped, through a frame), if, defer,
# critical sections, while, for, send and select.

import std/[strutils, sets, tables]
import ../../[bounds_guard, ast, resolution, ast_query, codegen_common, decl_index]
import ./d_ctx
import ./d_assign, ./d_calls, ./d_literals, ./d_stmts

proc genDRaise*(ctx: var DCodegenCtx, e: Expr): string =
  ## `err X` / `return Error.x` — an early return carrying the code. A
  ## RETURNED value, never a thrown one: Tuck's failure is data.
  let rv = e.raiseVal
  let inner = if ctx.retInnerD != "": ctx.retInnerD else: "rt.TuckUnit"
  if isErrEnumRef(ctx.module, rv):
    let name = errNameFor(ctx.module, ctx.moduleName,
                          rv.receiver.writtenName, rv.fieldName)
    return "return rt.terr!(" & inner & ")(" & ctx.errCodeArg(name) & ")"
  "return rt.terr!(" & inner & ")(cast(ushort)(" & ctx.genDExpr(rv) & "))"

proc isErrorDotRef(v: Expr): bool =
  ## `Error.name` — the app-wide error namespace, hashed by the emitter.
  v.kind == exkField and v.receiver != nil and
    v.receiver.kind == exkVar and v.receiver.name == "Error"

proc genDWrappedReturn(ctx: var DCodegenCtx, v: Expr): string =
  ## The return of a fallible fn: every value leaves wrapped in the carrier.
  if v.kind == exkRaise: return ctx.genDRaise(v)
  # Already a carrier: pass it through rather than wrapping it twice.
  if isResultCarrierType(ctx.res.typeFor(v)):
    return "return " & ctx.genDExpr(v)
  if isErrorDotRef(v):
    return "return rt.terr!(" & ctx.retInnerD & ")(" &
           ctx.errCodeArg(v.fieldName) & ")"
  if v.kind == exkStruct and ctx.retInnerT != nil and
     ctx.retInnerT.kind == tkRecord:
    # typed literal: land it on the declared payload shape, casts included
    return "return rt.tok(" &
           ctx.recCtorFromLiteralD(ctx.retInnerT.fields, v.fields) & ")"
  "return rt.tok(" & ctx.genDExpr(v) & ")"

proc frameReturnD*(ctx: DCodegenCtx, ret: string): string =
  ## In a stackless stage (#216) a `return [v]` finishes the FRAME: the
  ## value goes to its slot or destination and the stage returns the hop.
  if ctx.frameVar == "" or not ret.startsWith("return"): return ret
  let v = ret["return".len .. ^1].strip
  "return " & ctx.frameRet & "(" & ctx.frameVar & (if v.len > 0: ", " & v else: "") & ")"

proc genDReturn*(ctx: var DCodegenCtx, e: Expr): string =
  ## A `return`. In a fallible fn the value is wrapped in the result carrier
  ## (a bare return is `tnone`/`tokVoid`); a value of an invariant-carrying
  ## type is validated on the way out unless it validated itself.
  if e.returnVal == nil:
    if ctx.retWrapped and ctx.retAbsentCapable:
      return "return rt.tnone!(" & ctx.retInnerD & ")()"
    if ctx.retWrapped and ctx.retInnerD == "rt.TuckUnit":
      return "return rt.tokVoid()"
    return "return"
  if ctx.retWrapped: return ctx.genDWrappedReturn(e.returnVal)
  let v = ctx.genDExpr(e.returnVal)
  # production site: handing back a value of an invariant-carrying type
  let rt = ctx.res.typeFor(e.returnVal)
  # `validatesItself` keeps a construction from being wrapped twice — it
  # already validated at the construction site, on this same value.
  if rt != nil and rt.kind == tkNamed and ctx.index.hasInvariants(rt.name) and
     not validatesItself(ctx.module, e.returnVal):
    return "return " & ctx.validatorNameD(rt.name) & "(" & v & ")"
  "return " & v

proc genDIf*(ctx: var DCodegenCtx, e: Expr): string =
  ## An `if`: a ternary in value position, otherwise a statement with its
  ## `elif` chain folded into `} else if (...)`.
  if isValueIf(e):
    return "(" & ctx.genDExpr(e.cond) & " ? " & ctx.genDExpr(e.thenBranch) &
           " : " & ctx.genDExpr(e.elseBranch) & ")"
  let ind = ctx.indD
  result = ind & "if (" & ctx.genDExpr(e.cond) & ") {\n" &
           ctx.genDNested(e.thenBranch)
  if e.elseBranch != nil:
    if e.elseBranch.kind == exkIf:
      # `elif` chain: fold into `} else if (...)` rather than nesting.
      let elseCode = ctx.genDIf(e.elseBranch)
      result.add(ind & "} else " & elseCode.strip(chars = {' '}, trailing = false))
      return
    result.add(ind & "} else {\n" & ctx.genDNested(e.elseBranch))
  result.add(ind & "}")

proc genDDefer*(ctx: var DCodegenCtx, e: Expr): string =
  ## `defer:` (spec §7.4). D spells scope exit `scope(exit)` — the same
  ## construct under a different name, and LIFO like the other two. D also has
  ## `scope(success)` and `scope(failure)`; Tuck's defer is the unconditional
  ## one, so `scope(exit)` is the exact match and not an approximation. One
  ## the ownership rules made releases what a place owns, on one line.
  if e.deferBody == nil: return ""
  let ind = ctx.indD
  if e.deferReleases and e.deferBody.stmts.len == 1:
    return ind & "scope(exit) " & ctx.genDExpr(e.deferBody.stmts[0]) & ";"
  ind & "scope(exit) {\n" & ctx.genDNested(e.deferBody) & ind & "}"

proc genDCritical*(ctx: var DCodegenCtx, e: Expr): string =
  ## `critical:` — a braced scope whose `scope(exit)` restores the interrupt
  ## mask that enter saved, on every exit. Restoring the saved state rather
  ## than unmasking is what makes a nested block safe.
  if e.criticalBody == nil: return ""
  let ind = ctx.indD
  let saved = "tuckCs" & $uint32(e.id)
  let inner = ind & "    "
  # A priority ceiling (bare-metal roadmap 2.4), on a board: BASEPRI at the
  # ceiling, as the Nim emitter does there.
  let ceil = if metalBuild and e.id in ctx.res.criticalCeilings:
               "At(" & $ctx.res.criticalCeilings[e.id] & ")" else: "()"
  ind & "{\n" &
    inner & "auto " & saved & " = rt.tuckCriticalEnter" & ceil & ";\n" &
    inner & "scope(exit) rt.tuckCriticalExit" & (if ceil == "()": "(" else: "At(") &
    saved & ");\n" &
    ctx.genDNested(e.criticalBody) & ind & "}\n"

proc genDWhile*(ctx: var DCodegenCtx, e: Expr): string =
  ## A `while` loop; a condition-less `loop` is `while (true)`.
  let cond = if e.whileCond == nil: "true" else: ctx.genDExpr(e.whileCond)
  ctx.indD & "while (" & cond & ") {\n" & ctx.genDNested(e.whileBody) &
    ctx.indD & "}"

proc dForVars(e: Expr): string =
  ## `for idx, item in xs:` — D's foreach yields the index natively, in the
  ## same (index, value) order.
  if e.iter != nil and e.iter.kind == pkTuple and e.iter.elems.len == 2:
    genPatternStr(e.iter.elems[0]) & ", " & genPatternStr(e.iter.elems[1])
  else: genPatternStr(e.iter)

proc genDFor*(ctx: var DCodegenCtx, e: Expr): string =
  ## foreach over a range or a value. D ranges are exclusive; the inclusive
  ## Tuck range adds one to the upper bound.
  var iterStr: string
  if e.iterable != nil and e.iterable.kind == exkBinary and
     e.iterable.binOp in {boRangeIncl, boRangeExcl}:
    let lo = ctx.genDExpr(e.iterable.left)
    let hi = ctx.genDExpr(e.iterable.right)
    iterStr = lo & " .. " & (if e.iterable.binOp == boRangeIncl: hi & " + 1"
                             else: hi)
  else:
    iterStr = ctx.genDExpr(e.iterable)
  var reserve = ""
  if e.fillTargets.len > 0:     # a counted loop that pushes: room first (#210)
    let r = e.iterable
    let n = if r.kind == exkVar: "(" & ctx.genDExpr(r) & ").length"
            else: "(" & ctx.genDExpr(r.right) & " - " & ctx.genDExpr(r.left) &
                  (if r.binOp == boRangeIncl: " + 1)" else: ")")
    for t in e.fillTargets:
      reserve.add ctx.indD & "rt.tuckReserve(" & ctx.genDAssignTarget(t) & ", " & n & ");\n"
  let guards = loopGuards(e)
  if guards.len == 0:
    return reserve & ctx.indD & "foreach (" & dForVars(e) & "; " & iterStr & ") {\n" &
      ctx.genDNested(e.body) & ctx.indD & "}"
  # Its accesses are proved in range before the loop: an unchecked copy under
  # the guard, the original (checked) otherwise (bounds_guard).
  let r = e.iterable
  let lo = ctx.genDExpr(r.left)
  let hi = "(" & ctx.genDExpr(r.right) & (if r.binOp == boRangeIncl: " + 1)" else: ")")
  var conds: seq[string]
  for g in guards:
    let inv = if g.inv == nil: "0" else: ctx.genDExpr(g.inv)
    conds.add "(" & lo & " + " & inv & " + " & $g.lo & " >= 0) && (" & hi &
              " + " & inv & " + " & $g.hi & " <= cast(long)(" &
              ctx.genDExpr(g.recv) & ").length)"
  let outer = ctx.indD
  let head = "foreach (" & dForVars(e) & "; " & iterStr & ") {\n"
  inc ctx.indent
  ctx.fastLoops.incl e.id
  let fast = ctx.indD & head & ctx.genDNested(e.body) & ctx.indD & "}"
  ctx.fastLoops.excl e.id
  let slow = ctx.indD & head & ctx.genDNested(e.body) & ctx.indD & "}"
  dec ctx.indent
  reserve & outer & "if (" & conds.join(" && ") & ") {\n" & fast & "\n" & outer &
    "} else {\n" & slow & "\n" & outer & "}"

proc genDSend*(ctx: var DCodegenCtx, e: Expr): string =
  ## `Actor send handler {payload}` — enqueue on the singleton's mailbox and
  ## wake it. Fire-and-forget with no reply channel (spec 9.1): a caller that
  ## wants a value polls a public field through waitUntil.
  var sendArgs: seq[string]
  if e.sendPayload != nil and e.sendPayload.kind == exkStruct:
    for f in e.sendPayload.fields:
      sendArgs.add(ctx.genDExpr(f.value))
  let sep = if sendArgs.len > 0: ", " else: ""
  let pre = ctx.dActorPkg(e.sendActor)
  pre & "send" & e.sendHandler.capitalize() & "_" & e.sendActor & "(" & pre &
    actorSingletonName(e.sendActor) & sep & sendArgs.join(", ") & ")"

proc dSelectTimeoutMs(ctx: var DCodegenCtx, arm: SelectArm): string =
  ## The `timeout` arm's deadline as a plain int-of-milliseconds expression.
  ## Mirrors the Nim/Odin backends' selectTimeoutMs exactly: `timeout {5.ms}`
  ## unwraps its single-field payload; a bare `timeout 30` is already a
  ## literal and passes through untouched.
  ctx.genDExpr(soleFieldValue(arm.arg))

proc genDSelect*(ctx: var DCodegenCtx, e: Expr): string =
  ## Task `on select` (spec §9.3): a `read <fd>` arm racing a `timeout <ms>`
  ## arm via rt.tuckAwaitReadOrTimeout — true means the fd won (run the read
  ## body), false means the deadline won. Mirrors the Odin backend's
  ## genOdinSelect. rt.tuckAwaitReadOrTimeout takes Tuck `int` (D `long`)
  ## for both fd and timeoutMs, so no narrowing cast is needed here — the
  ## narrowing to a real C `int` happens inside tuck_coro.d, once, at the
  ## syscall boundary.
  ##
  ## The checker's failIfUnlowerableArm already refuses any arm shape but
  ## these two before this is reached, so the fallback below is unreachable
  ## for a checked program and stays only as a visible marker.
  var readArm, timeoutArm: ptr SelectArm = nil
  for arm in e.selArms.mitems:
    case arm.sourceKind
    of sskRead: readArm = addr arm
    of sskTimeout: timeoutArm = addr arm
    of sskTimeoutTyped, sskOther: discard
  # One arm is a plain await, not a race — see the Nim backend's genSelect for
  # why this is its own case rather than the marker below (issue #56).
  if readArm != nil and timeoutArm == nil:
    return ctx.indD & "rt.tuckAwaitRead(" & ctx.genDExpr(readArm.arg) &
           ");\n" & ctx.genDNested(readArm.body)
  if timeoutArm != nil and readArm == nil:
    return ctx.indD & "rt.tuckSleep(" & ctx.dSelectTimeoutMs(timeoutArm[]) &
           ");\n" & ctx.genDNested(timeoutArm.body)
  if readArm == nil or timeoutArm == nil:
    return ctx.indD & "// select: no lowerable arm (checker should have refused)\n"
  let fd = ctx.genDExpr(readArm.arg)
  let ms = ctx.dSelectTimeoutMs(timeoutArm[])
  let readBody = ctx.genDNested(readArm.body)
  let toBody = ctx.genDNested(timeoutArm.body)
  ctx.indD & "if (rt.tuckAwaitReadOrTimeout(" & fd & ", " & ms & ")) {\n" &
    readBody & ctx.indD & "} else {\n" & toBody & ctx.indD & "}\n"
