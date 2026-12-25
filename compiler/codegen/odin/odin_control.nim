# compiler/codegen/odin/odin_control.nim
#
# Control flow: raise and return (bare, wrapped, through a frame), if and
# the ternary form, for (guarded), while, defer, critical sections, send and
# select.

import std/[strutils, sets, tables]
import ../../[bounds_guard, ast, resolution, ast_query, codegen_common]
from ../../ast_ops import pathOf, nodes
from ../../ownership_rules import constructs
import ./odin_util, ./odin_ctx
import ./odin_assign, ./odin_calls, ./odin_memory, ./odin_stmts

# exkRaise: err X — early-return an error result
proc genRaise*(ctx: var OdinCodegenCtx, e: Expr): string =
  ## `err X`: an early error return from a fallible fn. A declared error enum
  ## value becomes its stable hashed code; anything else is converted to the
  ## 32-bit code as it stands.
  let rv = e.raiseVal
  let inner = if ctx.retInnerOdin != "": ctx.retInnerOdin else: "rt.TuckUnit"
  if isErrEnumRef(ctx.module, rv):
    "return rt.terr(" & inner & ", " &
      errCodeLit(errNameFor(ctx.module, ctx.moduleName, rv.receiver.writtenName, rv.fieldName)) & ")"
  else:
    "return rt.terr(" & inner & ", u32(" & ctx.genOdinExpr(rv) & "))"

# exkReturn emission: auto-wrapped tok()/terr() results, typed struct
# literals, invariant-carrying returns, or a plain return.
proc genOdinBareReturn(ctx: OdinCodegenCtx): string =
  ## A `return` with no value: absent (?T/!?T), void success (!void), or a
  ## plain Odin `return` otherwise.
  if ctx.retWrapped and ctx.retAbsentCapable: "return rt.tnone(" & ctx.retInnerOdin & ")"
  elif ctx.retWrapped and ctx.retInnerOdin == "rt.TuckUnit": "return rt.tokVoid()"
  else: "return"

proc okValue(ctx: var OdinCodegenCtx, v: Expr): string =
  ## The value a fallible or optional fn answers with, as `rt.tok(...)` takes
  ## it. A payload variant (`{n: 1} Sh.A`) is a struct of its own in Odin, and
  ## `tok` of it would be a result of THAT struct rather than of the union the
  ## fn declares, so it is converted to the union first.
  let inner = ctx.genOdinExpr(v)
  if ctx.retInnerT != nil and payloadSumTypeName(ctx.module, ctx.retInnerT) != "":
    return "rt.tok(" & ctx.retInnerOdin & "(" & inner & "))"
  "rt.tok(" & inner & ")"

proc genOdinReturn(ctx: var OdinCodegenCtx, e: Expr): string =
  ## A `return`: auto-wrapped `tok()`/`terr()` in a fallible fn (a carrier or
  ## an `err X` passes through), a typed struct literal, a validated value of
  ## an invariant-carrying type, or a plain return.
  if e.returnVal == nil:
    return ctx.genOdinBareReturn()
  elif ctx.retWrapped:
    let v = e.returnVal
    if v.kind == exkRaise:
      return ctx.genRaise(v)  # err X already emits the full error return
    elif isResultCarrierType(ctx.res.typeFor(v)):
      # Already a carrier: pass it through rather than wrapping it twice.
      return "return " & ctx.genOdinExpr(v)
    elif isErrorDotRef(v):
      # Error.name → app-wide 32-bit code, hashed by the emitter
      return "return rt.terr(" & ctx.retInnerOdin & ", " &
             errCodeLit(v.fieldName) & ")"
    elif v.kind == exkStruct and ctx.retInnerT != nil and ctx.retInnerT.kind == tkRecord:
      # Typed literal: cast numeric fields to the declared payload field type
      return "return rt.tok(" & ctx.recCtorFromLiteral(ctx.retInnerT.fields, v.fields) & ")"
    else:
      return "return " & ctx.okValue(v)
  elif ctx.retInvName != "" and not validatesItself(ctx.module, e.returnVal):
    # production site: return value of an invariant-carrying type.
    # `validatesItself` keeps a construction from being wrapped twice — it
    # already validated at the construction site, on this same value.
    return "return " & ctx.validatorName(ctx.retInvName) & "(" &
           ctx.genOdinExpr(e.returnVal) & ")"
  else: return "return " & ctx.genOdinExpr(e.returnVal)

proc genIndented*(ctx: var OdinCodegenCtx, e: Expr): string =
  ## Emit a nested body one level deeper, restoring the indent afterwards.
  ## Every block-owning construct needs this, and each used to spell out the
  ## save/increment/restore by hand.
  ## A nested body is its own SCOPE, so a name declared inside it is gone
  ## afterwards. `definedVars` decides declaration-vs-assignment and was keyed
  ## by bare name with no scope: a second `let lead` in a SIBLING branch saw
  ## the name present and emitted an assignment to a variable the first branch
  ## had taken out of scope. Restoring the set makes emitted scoping match
  ## Tuck's — the codegen twin of the checker's name-keyed shadow bug.
  let saved = ctx.indent
  let savedVars = ctx.definedVars
  ctx.indent += 1
  result = ctx.genOdinExpr(e)
  ctx.indent = saved
  ctx.definedVars = savedVars

proc genUnindented(ctx: var OdinCodegenCtx, e: Expr): string =
  ## Emit an expression with no indentation — for a value position, where a
  ## leading run of spaces would land in the middle of an expression.
  let saved = ctx.indent
  ctx.indent = 0
  result = ctx.genOdinExpr(e)
  ctx.indent = saved

proc guardConds(ctx: var OdinCodegenCtx, guards: seq[Guard]): string =
  ## The loop's range is in bounds for every access its guards cover.
  var conds: seq[string]
  for g in guards:
    conds.add "(" & ctx.genOdinExpr(g.low) & " >= 0) && (" &
              ctx.genOdinExpr(g.high) & " <= len(" & ctx.genOdinExpr(g.recv) & "))"
  conds.join(" && ")

proc genGuardedFor(ctx: var OdinCodegenCtx, e: Expr, ind, head: string,
                   guards: seq[Guard]): string =
  ## Its accesses are proved in range before the loop: an unchecked copy under
  ## the guard, the original (checked) otherwise (bounds_guard).
  let cond = ctx.guardConds(guards)
  let ind2 = ind & "  "
  inc ctx.indent
  ctx.fastLoops.incl e.id
  let fast = ind2 & labelledLoop(ctx.frameJumps, ctx.loopLabels, e.body) & head & ctx.genIndented(e.body) & "\n" & ind2 & "}"
  ctx.fastLoops.excl e.id
  let slow = ind2 & labelledLoop(ctx.frameJumps, ctx.loopLabels, e.body) & head & ctx.genIndented(e.body) & "\n" & ind2 & "}"
  dec ctx.indent
  ind & "if " & cond & " {\n" & fast & "\n" & ind & "} else {\n" & slow & "\n" & ind & "}"

proc genFor*(ctx: var OdinCodegenCtx, e: Expr, ind: string): string =
  ## Odin's range-for yields the index natively, so `for idx, item in xs:`
  ## needs no counter to maintain.
  ##
  ## An iterable holding a compound literal is parenthesized. In a `for`
  ## header Odin, like Go, reads the literal's `{` as the loop body's start:
  ## `for r in [dynamic]int{1, 2, 3} {` was a syntax error, so `for r in
  ## [1, 2, 3]:` built on Nim and D and not on Odin.
  var iterStr = ctx.genOdinExpr(e.iterable)
  let it = e.iterable
  if it != nil and (it.kind in {exkList, exkFill, exkStruct} or
                    it.kind == exkCall and ctx.res.constructs(it)):
    iterStr = "(" & iterStr & ")"
  let vars = if e.iter != nil and e.iter.kind == pkTuple and e.iter.elems.len == 2:
               genPatternStr(e.iter.elems[1]) & ", " &
                 genPatternStr(e.iter.elems[0])
             else: genPatternStr(e.iter)
  var reserve = ""
  if e.fillTargets.len > 0:     # a counted loop that pushes: room first (#210)
    let n = if it.kind == exkVar: "len(" & ctx.genOdinExpr(it) & ")"
            else: "(" & ctx.genOdinExpr(it.right) & " - " & ctx.genOdinExpr(it.left) &
                  (if it.binOp == boRangeIncl: " + 1)" else: ")")
    for t in e.fillTargets:
      reserve.add ind & "rt.tuckReserve(&" & ctx.genOdinAssignTarget(t) & ", " & n & ")\n"
  let guards = loopGuards(e)
  if guards.len == 0:
    let label = labelledLoop(ctx.frameJumps, ctx.loopLabels, e.body)
    let bodyStr = ctx.genIndented(e.body)
    return reserve & ind & label & "for " & vars & " in " & iterStr & " {\n" & bodyStr & "\n" & ind & "}"
  reserve & ctx.genGuardedFor(e, ind, "for " & vars & " in " & iterStr & " {\n", guards)

proc genWhile*(ctx: var OdinCodegenCtx, e: Expr, ind: string): string =
  ## `for <cond>:` (and bare `loop:`) — Odin has ONE loop keyword and `while`
  ## is not it: the emitted `while (c)` was "Undeclared name: while.
  ## Suggestion: Did you mean 'for'?". Nim and D both accept `while`, which
  ## is why nothing in the corpus caught it — Tuck's conditional loop had
  ## never been built on Odin.
  ##
  ## A condition-less `loop:` is Odin's bare `for { }`, not `for true { }`.
  let label = labelledLoop(ctx.frameJumps, ctx.loopLabels, e.whileBody)
  let bodyStr = ctx.genIndented(e.whileBody)
  if e.whileCond == nil:
    return ind & label & "for {\n" & bodyStr & "\n" & ind & "}"
  ind & label & "for " & ctx.genOdinExpr(e.whileCond) & " {\n" & bodyStr &
    "\n" & ind & "}"

proc genDefer*(ctx: var OdinCodegenCtx, e: Expr, ind: string): string =
  ## `defer:` (spec §7.4). Odin has `defer` natively, with the same scope-exit
  ## LIFO order, and its block form takes braces — so the body is emitted as a
  ## brace-delimited block rather than genBlock's braceless run of statements.
  ## A scope-end drop is one statement, and prints on one line.
  if e.deferBody == nil or e.deferBody.kind != exkBlock: return ""
  if e.deferReleases and e.deferBody.stmts.len == 1:
    return ind & "defer " & ctx.genDrop(e.deferBody.stmts[0])
  let body = ctx.genBlock(e.deferBody, ind)
  if body.len == 0: return ""
  ind & "defer {\n" & body & "\n" & ind & "}"

proc genOdinCritical*(ctx: var OdinCodegenCtx, e: Expr, ind: string): string =
  ## `critical:` — a braced scope whose `defer` restores the interrupt mask
  ## that enter saved, on every exit (return, break, end of block). Restoring
  ## the saved state rather than unmasking is what makes nesting safe.
  if e.criticalBody == nil: return ""
  let saved = "tuckCs" & $uint32(e.id)
  let inner = ind & "  "
  # A priority ceiling (bare-metal roadmap 2.4), on a board: BASEPRI at the
  # ceiling, as the Nim emitter does there.
  let ceil = if metalBuild and e.id in ctx.res.criticalCeilings:
               "At(" & $ctx.res.criticalCeilings[e.id] & ")" else: "()"
  ind & "{\n" &
    inner & saved & " := rt.tuckCriticalEnter" & ceil & "\n" &
    inner & "defer rt.tuckCriticalExit" & (if ceil == "()": "(" else: "At(") & saved & ")\n" &
    ctx.genBlock(e.criticalBody, ind) & "\n" & ind & "}"

proc genTernary(ctx: var OdinCodegenCtx, e: Expr, condStr: string): string =
  ## R2: a value-position if becomes Odin's ternary. Odin has no
  ## if-expression, so the statement form cannot stand in — it is not legal
  ## where a value is expected.
  "(" & condStr & " ? " & ctx.genUnindented(e.thenBranch) & " : " &
    ctx.genUnindented(e.elseBranch) & ")"

proc genBranch(ctx: var OdinCodegenCtx, branch: Expr, ind: string): string =
  ## A branch body, indented by hand when it is a single statement rather than
  ## a block that indents itself.
  result = ctx.genIndented(branch)
  if branch != nil and branch.kind != exkBlock:
    result = ind & "  " & result

proc genIf*(ctx: var OdinCodegenCtx, e: Expr, ind: string): string =
  ## Odin: no parens around the condition, braces mandatory.
  let condStr = ctx.genOdinExpr(e.cond)
  if isValueIf(e): return ctx.genTernary(e, condStr)
  result = ind & "if " & condStr & " {\n" & ctx.genBranch(e.thenBranch, ind)
  # An `elif` chain stays one, at one depth, as on Nim and D.
  var rest = e.elseBranch
  while rest.isElif:
    result.add "\n" & ind & "} else if " & ctx.genOdinExpr(rest.cond) & " {\n"
    result.add ctx.genBranch(rest.thenBranch, ind)
    rest = rest.elseBranch
  if rest != nil:
    result.add "\n" & ind & "} else {\n" & ctx.genBranch(rest, ind)
  result.add "\n" & ind & "}"

proc frameReturn*(ctx: OdinCodegenCtx, ret: string): string =
  ## In a stackless stage (#216) a `return [v]` finishes the FRAME: the
  ## value goes to its slot or destination and the stage returns the hop.
  if ctx.frameVar == "" or not ret.startsWith("return"): return ret
  let v = ret["return".len .. ^1].strip
  "return " & ctx.frameRet & "(" & ctx.frameVar & (if v.len > 0: ", " & v else: "") & ")"

proc genReturnStmt*(ctx: var OdinCodegenCtx, e: Expr): string =
  ## `return err X` is the raise, not a wrapped return value.
  if e.returnVal != nil and e.returnVal.kind == exkRaise:
    ctx.genOdinExpr(e.returnVal)
  else:
    ctx.frameReturn(ctx.genOdinReturn(e))

proc genSend*(ctx: var OdinCodegenCtx, e: Expr): string =
  ## `Actor send handler {payload}` — enqueue an envelope on the singleton's
  ## mailbox, then wake the actor. A full ring drops (spec §9.1). The send
  ## helper genActor emitted takes the payload fields positionally after the
  ## actor pointer, in handler-param order.
  var sendArgs: seq[string]
  if e.sendPayload != nil and e.sendPayload.kind == exkStruct:
    for f in e.sendPayload.fields:
      sendArgs.add(ctx.genOdinExpr(f.value))
  let sep = if sendArgs.len > 0: ", " else: ""
  let pre = ctx.odinActorPkg(e.sendActor)
  pre & "send" & e.sendHandler.capitalize() & "_" & e.sendActor & "(&" & pre &
    actorSingletonName(e.sendActor) & sep & sendArgs.join(", ") & ")"

proc odinSelectTimeoutMs(ctx: var OdinCodegenCtx, arm: SelectArm): string =
  ## The `timeout` arm's deadline as a plain int of milliseconds. Mirrors
  ## the Nim backend's selectTimeoutMs exactly: `timeout {5.ms}` passes a
  ## duration payload that unwraps to its single field; a bare `timeout 30`
  ## is already an int literal and passes through.
  let ms = ctx.genOdinExpr(soleFieldValue(arm.arg))
  if arm.arg != nil and arm.arg.kind == exkLit: ms
  else: "int(" & ms & ")"

proc genOdinSelect*(ctx: var OdinCodegenCtx, e: Expr, ind: string): string =
  ## Task `on select` (spec §9.3): a `read <fd>` arm racing a `timeout <ms>`
  ## arm via rt.tuckAwaitReadOrTimeout — true means the fd won (run the read
  ## body), false means the deadline won. Mirrors the Nim backend's
  ## genExprSelect; the actor form of `on select` (message arms, no timing)
  ## is a SEPARATE construct lowered at the actor DECLARATION, not here —
  ## this arm only ever sees the task's read/timeout race.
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
  # SEQUENTIAL, not nested — see the Nim backend's genSelect.
  if readArm != nil and timeoutArm == nil:
    return "rt.tuckAwaitRead(" & ctx.genOdinExpr(readArm.arg) & ")\n" &
           ind & ctx.genOdinExpr(readArm.body)
  if timeoutArm != nil and readArm == nil:
    return "rt.tuckSleep(" & ctx.odinSelectTimeoutMs(timeoutArm[]) & ")\n" &
           ind & ctx.genOdinExpr(timeoutArm.body)
  if readArm == nil or timeoutArm == nil:
    return ind & "// select: no lowerable arm (checker should have refused)"
  let fd = ctx.genOdinExpr(readArm.arg)
  let ms = ctx.odinSelectTimeoutMs(timeoutArm[])
  let readBody = ctx.genBranch(readArm.body, ind)
  let toBody = ctx.genBranch(timeoutArm.body, ind)
  "if rt.tuckAwaitReadOrTimeout(" & fd & ", " & ms & ") {\n" & readBody &
    "\n" & ind & "} else {\n" & toBody & "\n" & ind & "}"
