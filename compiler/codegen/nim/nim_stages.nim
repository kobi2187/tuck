# compiler/codegen/nim/nim_stages.nim
#
# Stackless transform, phase 2 (#216): print a frame fn's StagePlan
# (stages.nim) as Nim. The code between the cuts goes through the ordinary
# statement emitter unchanged: each stage opens with a template per frame
# field (`template x: untyped = tuckF.x`), so the statements read the frame
# by their own names and nothing in them is rewritten. A `return` inside a
# stage is the one statement that changes, and genReturn does that when
# `ctx.frameVar` is set.
#
# Emitted, for a frame fn or task `f` with result type R (bool when void):
#   TuckFˑf          the frame: header, slot/dest for the result, params,
#                    the locals that live in the frame
#   TuckNewˑf(...)   allocate and fill one, entry stage set
#   TuckSˑfˑK        stage K: `proc (env: pointer): TuckHop`
import std/[strutils, sets, tables]
import ../../[ast, resolution, stages]
from ../../codegen_common import nimParamName
import ./nim_ctx, ./nim_type, ./nim_expr

proc frameType*(name: string): string = "TuckFˑ" & name
proc frameNew*(name: string): string = "TuckNewˑ" & name
proc stageName(name: string, k: int): string = "TuckSˑ" & name & "ˑ" & $k

proc resultType(d: Decl): string =
  if d.fnReturnType == nil or genType(d.fnReturnType) == "void": "bool"
  else: genType(d.fnReturnType)

# --- the frame type and its constructor ------------------------------------------

proc fieldLine(f: FrameField): string =
  let t = if f.isSlot: "TuckSlot[" & (if f.typ == nil: "bool" else: genType(f.typ)) & "]"
          else: genType(f.typ)
  "    " & f.name & ": " & t & "\n"

proc subTypes(ctx: var CodegenCtx, plan: StagePlan): seq[string] =
  ## The frame types this frame embeds (#219), qualified as its calls name
  ## them: one per callee, in first-call order.
  for st in plan.stages:
    let t = st.term
    if t.kind in {tkCall, tkAwait} and t.embed:
      let q = stacklessHelper(ctx.genExpr(t.call.callee), "TuckFˑ")
      if q notin result: result.add q

proc genSubUnion(ctx: var CodegenCtx, d: Decl, plan: StagePlan): string =
  ## `tuckSub`'s type: a union of every frame this one embeds. One callee
  ## runs at a time, so one storage serves them all.
  let subs = ctx.subTypes(plan)
  if subs.len == 0: return ""
  result = "type TuckUˑ" & d.name & "* {.union.} = object\n"
  for i, q in subs: result.add "    s" & $i & ": " & q & "\n"
  result.add "\n"

proc genFrameType(ctx: var CodegenCtx, d: Decl, plan: StagePlan): string =
  let r = resultType(d)
  result = ctx.genSubUnion(d, plan) & "type " & frameType(d.name) & "* = object\n" &
           "    tuckHdr*: TuckFrameHdr\n    tuckRes*: ptr TuckSlot[" & r & "]\n" &
           "    tuckDest*: ptr " & r & "\n"
  for p in d.fnParams: result.add "    " & nimParamName(p.name) & ": " & genType(p.typ) & "\n"
  for f in plan.fields: result.add fieldLine(f)
  for k in 0 ..< plan.defers.len: result.add "    tuckDefer" & $k & ": bool\n"
  if plan.subs.len > 0: result.add "    tuckSub: TuckUˑ" & d.name & "\n"

proc holderLine(field: string): string =
  ## A frame runs as the holder it was made under, until its task enters one
  ## of its own (lowering_connections); only where resources exist.
  if programHasResources(): "  " & field & "\n" else: ""

proc genFrameNew(d: Decl): string =
  ## The constructor: arguments are stored by their bits — the caller's
  ## rules moved or copied each one for this frame, as for a spawned job.
  let r = resultType(d)
  var params = @["tuckAt: ptr " & frameType(d.name), "tuckRes: ptr TuckSlot[" & r & "]",
                 "tuckDest: ptr " & r]
  for p in d.fnParams: params.add nimParamName(p.name) & ": " & genType(p.typ)
  # `tuckAt`: storage the caller provides — its own frame's `tuckSub`, or
  # main's stack — or nil for the heap (#219).
  result = "proc " & frameNew(d.name) & "*(" & params.join(", ") & "): ptr " &
           frameType(d.name) & " =\n" &
           "  if tuckAt == nil: result = tuckSlAlloc(" & frameType(d.name) & ")\n" &
           "  else:\n    zeroMem(tuckAt, sizeof(" & frameType(d.name) & "))\n" &
           "    result = tuckAt\n    result.tuckHdr.embedded = true\n" &
           "  result.tuckHdr.stage = " & stageName(d.name, 0) & "\n" &
           "  result.tuckRes = tuckRes\n  result.tuckDest = tuckDest\n" &
           holderLine("result.tuckHdr.holder = tuckHolderCur")
  for p in d.fnParams:
    let n = nimParamName(p.name)
    result.add "  tuckStore(result." & n & ", " & n & ")\n"

# --- terminators -----------------------------------------------------------------

proc ioName(d: Decl, site: int): string = "TuckIOˑ" & d.name & "ˑ" & $site

proc jump(d: Decl, k: int): string = "return " & stageName(d.name, k) & "(env)"

proc genFall(d: Decl): string =
  if resultType(d) == "bool" and (d.fnReturnType == nil or genType(d.fnReturnType) == "void"):
    "  return tuckSlRetVoid(tuckF, tuckSlExit)\n"
  else:
    "  quit \"tuck: stackless " & d.name & " ended without a return\"\n"

proc at(calleeStr: string, t: Term): string =
  ## Where the callee's frame is built: inside this frame (#219), or nil
  ## for the heap (a call on a recursion cycle).
  if t.embed: "cast[ptr " & stacklessHelper(calleeStr, "TuckFˑ") & "](addr tuckF.tuckSub)"
  else: "nil"

proc genCall(ctx: var CodegenCtx, d: Decl, t: Term): string =
  ## A frame call: build the callee's frame pointing back at this one, and
  ## enter its first stage directly.
  let calleeStr = ctx.genExpr(t.call.callee)
  let dest = if t.target == nil: "nil" else: "addr " & ctx.genExpr(t.target)
  let args = ctx.genCallArgs(t.call)
  let ctor = stacklessHelper(calleeStr, "TuckNewˑ")
  let entry = stacklessHelper(calleeStr, "TuckSˑ") & "ˑ0"
  "  let tuckC = " & ctor & "(" & at(calleeStr, t) & ", nil, " & dest &
    (if args.len > 0: ", " & args.join(", ") else: "") & ")\n" &
  "  tuckC.tuckHdr.caller = addr tuckF.tuckHdr\n" &
  "  tuckF.tuckHdr.stage = " & stageName(d.name, t.next) & "\n" &
  "  return " & entry & "(tuckC)\n"

proc genAwait(ctx: var CodegenCtx, d: Decl, t: Term): string =
  ## Spawn the task into this frame's slot and park until it is done.
  let calleeStr = ctx.genExpr(t.call.callee)
  let args = ctx.genCallArgs(t.call)
  let ctor = stacklessHelper(calleeStr, "TuckNewˑ")
  "  tuckSlArm(addr tuckF." & t.slot & ")\n" &
  "  tuckSlReady(addr " & ctor & "(" & at(calleeStr, t) & ", addr tuckF." & t.slot & ", nil" &
    (if args.len > 0: ", " & args.join(", ") else: "") & ").tuckHdr)\n" &
  "  return tuckSlAwait(addr tuckF.tuckHdr, addr tuckF." & t.slot & ", " &
    stageName(d.name, t.next) & ")\n"

proc scopeExit(d: Decl, scope: int): string = "TuckXˑ" & d.name & "ˑ" & $scope

proc leaveCalls(d: Decl, plan: StagePlan, leaves: seq[int]): seq[string] =
  ## The exit procs of the scopes a jump leaves (only scopes with defers).
  for sc in leaves:
    if plan.scopeDefers[sc].len > 0: result.add scopeExit(d, sc) & "(tuckF)"

proc genGoto(d: Decl, plan: StagePlan, t: Term): string =
  ## A jump; the scopes it leaves run their armed `defer`s first.
  for c in leaveCalls(d, plan, t.leaves): result.add "  " & c & "\n"
  result.add "  " & jump(d, t.next) & "\n"

proc jumpCode*(d: Decl, plan: StagePlan, j: Jump): string =
  ## The one-line statement a jump carrier prints as.
  let calls = leaveCalls(d, plan, j.leaves)
  let to = stageName(d.name, j.target) & "(env)"
  if calls.len == 0: "return " & to
  else: "return (" & calls.join("; ") & "; " & to & ")"

proc loopTest(ctx: var CodegenCtx, d: Decl, lp: Loop, excl: bool): string =
  ## The bound check before entering the body: out to `exit` when done.
  let op = if excl: " >= " else: " > "
  case lp.kind
  of lkRange: "  if " & lp.varName & op & "tuckF." & lp.stateField & ": " & jump(d, lp.exit) & "\n"
  of lkSeq:
    "  if tuckF." & lp.stateField & " >= len(" & ctx.genExpr(lp.node.iterable) & "): " &
      jump(d, lp.exit) & "\n"
  of lkWhile: ""

proc genLoopEnter(ctx: var CodegenCtx, d: Decl, lp: Loop): string =
  ## Set the loop's state, then the first iteration or nothing at all.
  case lp.kind
  of lkRange:
    let it = lp.node.iterable
    result = "  " & lp.varName & " = " & ctx.genExpr(it.left) & "\n" &
             "  tuckF." & lp.stateField & " = " & ctx.genExpr(it.right) & "\n" &
             ctx.loopTest(d, lp, it.binOp == boRangeExcl)
  of lkSeq: result = "  tuckF." & lp.stateField & " = 0\n" & ctx.loopTest(d, lp, true)
  of lkWhile: discard
  result.add "  " & jump(d, lp.body) & "\n"

proc genLoopNext(ctx: var CodegenCtx, d: Decl, lp: Loop): string =
  ## Advance, then the next iteration or out. An inclusive range tests
  ## BEFORE stepping, so a range ending at the type's top cannot overflow.
  case lp.kind
  of lkRange:
    if lp.node.iterable.binOp == boRangeIncl:
      result = "  if " & lp.varName & " >= tuckF." & lp.stateField & ": " & jump(d, lp.exit) & "\n" &
               "  inc " & lp.varName & "\n"
    else:
      result = "  inc " & lp.varName & "\n" & ctx.loopTest(d, lp, true)
  of lkSeq: result = "  inc tuckF." & lp.stateField & "\n" & ctx.loopTest(d, lp, true)
  of lkWhile: discard
  result.add "  " & jump(d, lp.body) & "\n"

proc genTerm(ctx: var CodegenCtx, d: Decl, plan: StagePlan, t: Term): string =
  case t.kind
  of tkFall: genFall(d)
  of tkGoto: genGoto(d, plan, t)
  of tkBranch:
    "  if " & ctx.genExpr(t.cond) & ": " & jump(d, t.thenS) & "\n" &
    "  else: " & jump(d, t.elseS) & "\n"
  of tkCall: ctx.genCall(d, t)
  of tkAwait: ctx.genAwait(d, t)
  of tkOnStack:
    "  return tuckSlOnStack(addr tuckF.tuckHdr, " & stageName(d.name, t.next) & ", " &
      ioName(d, t.site) & ")\n"
  of tkLoopEnter: ctx.genLoopEnter(d, plan.loops[t.loop])
  of tkLoopNext: ctx.genLoopNext(d, plan.loops[t.loop])

# --- stages ----------------------------------------------------------------------

proc aliases(d: Decl, plan: StagePlan): string =
  ## Every param and frame field, readable by its own name in the stage.
  for p in d.fnParams:
    let n = nimParamName(p.name)
    result.add "  template " & n & ": untyped = tuckF." & n & "\n"
  for f in plan.fields:
    if not f.isSlot: result.add "  template " & f.name & ": untyped = tuckF." & f.name & "\n"

proc elements(ctx: var CodegenCtx, plan: StagePlan, loops: seq[int], ind: string): string =
  ## The element of each split loop the code stands in, as a VIEW of its Seq
  ## (no copy, as Nim's `for`). Only those: two loops one after the other may
  ## give their elements the same name.
  for k in loops:
    let lp = plan.loops[k]
    if lp.kind == lkSeq:
      result.add ind & "template " & lp.varName & ": untyped = " &
                 ctx.genExpr(lp.node.iterable) & "[tuckF." & lp.stateField & "]\n"

proc takes(ctx: var CodegenCtx, plan: StagePlan, k: int): string =
  ## A stage entered after an await starts by taking the task's value.
  for s in plan.stages:
    if s.term.kind == tkAwait and s.term.next == k and s.term.target != nil:
      result.add "  " & ctx.genExpr(s.term.target) & " = tuckMove(tuckF." & s.term.slot & ".value)\n"

proc genStageStmt(ctx: var CodegenCtx, plan: StagePlan, s: Expr): string =
  ## One statement of a stage; a frame-level `defer` only arms its flag.
  let k = plan.defers.find(s)
  if k >= 0: return "  tuckF.tuckDefer" & $k & " = true\n"
  let code = ctx.genStmts(Expr(kind: exkBlock, stmts: @[s]), "")
  if code.len > 0: code & "\n" else: ""

proc genDeferRun(ctx: var CodegenCtx, plan: StagePlan, k: int): string =
  ## Run defer `k` if it was armed, and disarm it.
  let body = ctx.genStmts(plan.defers[k].deferBody, "  ")   # inside the `if`
  "  if tuckF.tuckDefer" & $k & ":\n" & ctx.elements(plan, plan.deferLoops[k], "    ") & body & "\n    tuckF.tuckDefer" & $k & " = false\n"

proc genScopeExit(ctx: var CodegenCtx, d: Decl, plan: StagePlan, sc: int): string =
  ## A scope's exit: its armed `defer`s, last armed first, each disarmed.
  result = "proc " & scopeExit(d, sc) & "(tuckF: ptr " & frameType(d.name) & ") =\n" &
           aliases(d, plan)
  for i in countdown(plan.scopeDefers[sc].high, 0):
    result.add ctx.genDeferRun(plan, plan.scopeDefers[sc][i])

proc genExit(ctx: var CodegenCtx, d: Decl, plan: StagePlan): string =
  ## `tuckSlExit`: every still-armed `defer`, last armed first. The runtime
  ## calls it when the frame finishes, after its value is stored.
  result = "proc tuckSlExit(tuckF: ptr " & frameType(d.name) & ") =\n" & aliases(d, plan)
  for k in countdown(plan.defers.high, 0): result.add ctx.genDeferRun(plan, k)
  result.add "  discard\n"

proc genStage(ctx: var CodegenCtx, d: Decl, plan: StagePlan, k: int): string =
  let st = plan.stages[k]
  result = "proc " & stageName(d.name, k) & "*(env: pointer): TuckHop {.nimcall.} =\n" &
           "  let tuckF = cast[ptr " & frameType(d.name) & "](env)\n" &
           holderLine("tuckHolderCur = tuckF.tuckHdr.holder") & aliases(d, plan) &
           ctx.elements(plan, st.inLoops, "  ") & ctx.takes(plan, k)
  for s in st.stmts: result.add ctx.genStageStmt(plan, s)
  let last = if st.stmts.len > 0: st.stmts[^1] else: nil
  let returned = last != nil and (last.kind in {exkReturn, exkRaise} or last in plan.jumps)
  if not returned:                       # nothing runs after a return or a jump
    result.add ctx.genTerm(d, plan, st.term)

proc frameVars(d: Decl, plan: StagePlan): HashSet[string] =
  for p in d.fnParams: result.incl p.name
  for f in plan.fields: result.incl f.name

proc genForwards(d: Decl, plan: StagePlan): string =
  ## Forward declarations: every stage, the frame exit, each scope exit,
  ## each helper-stack statement.
  for k in 0 ..< plan.stages.len:
    result.add "proc " & stageName(d.name, k) & "*(env: pointer): TuckHop {.nimcall.}\n"
    if plan.stages[k].term.kind == tkOnStack:
      result.add "proc " & ioName(d, plan.stages[k].term.site) & "*(env: pointer) {.nimcall.}\n"
  result.add "proc tuckSlExit(tuckF: ptr " & frameType(d.name) & ")\n"
  for sc in 0 ..< plan.scopeDefers.len:
    if plan.scopeDefers[sc].len > 0:
      result.add "proc " & scopeExit(d, sc) & "(tuckF: ptr " & frameType(d.name) & ")\n"

proc genIoHelper(ctx: var CodegenCtx, d: Decl, plan: StagePlan, st: Stage): string =
  ## A statement that may park, as a proc a worker runs with the frame as
  ## its environment (tuck_async's tuckSlOnStack).
  "proc " & ioName(d, st.term.site) & "*(env: pointer) {.nimcall.} =\n" &
    "  let tuckF = cast[ptr " & frameType(d.name) & "](env)\n" &
    holderLine("tuckHolderCur = tuckF.tuckHdr.holder") & aliases(d, plan) &
    ctx.elements(plan, st.inLoops, "  ") & ctx.genStageStmt(plan, st.term.stmt) & "  discard\n"

proc genBodies(ctx: var CodegenCtx, d: Decl, plan: StagePlan): string =
  ## The stages, the frame exit and the scope exits, each printed with the
  ## frame's fields as the names already declared.
  for k in 0 ..< plan.stages.len:
    ctx.definedVars = frameVars(d, plan)
    ctx.indent = 0
    result.add ctx.genStage(d, plan, k) & "\n"
  for st in plan.stages:
    if st.term.kind == tkOnStack:
      ctx.definedVars = frameVars(d, plan)
      ctx.indent = 0
      result.add ctx.genIoHelper(d, plan, st) & "\n"
  ctx.definedVars = frameVars(d, plan)
  ctx.indent = 0
  result.add ctx.genExit(d, plan) & "\n"
  for sc in 0 ..< plan.scopeDefers.len:
    if plan.scopeDefers[sc].len > 0: result.add ctx.genScopeExit(d, plan, sc) & "\n"

proc genFrameForm*(ctx: var CodegenCtx, d: Decl): string =
  ## The frame form of `d`: its type, constructor and stages. The caller set
  ## up the return shape (retWrapped, ...) as for the fn's ordinary body.
  let plan = planStages(ctx.res, ctx.module, d)
  if plan.error != "":
    # A shape the splitter does not cut yet: refused by name, never run wrong.
    stderr.writeLine "tuck: " & d.name & ", " & plan.error
    quit 1
  result = ctx.genFrameType(d, plan) & "\n" & genForwards(d, plan) & genFrameNew(d) & "\n"
  let saved = (ctx.frameVar, ctx.definedVars, ctx.indent, ctx.frameJumps)
  ctx.frameVar = "tuckF"
  ctx.frameJumps.clear()
  for node, j in plan.jumps: ctx.frameJumps[cast[pointer](node)] = jumpCode(d, plan, j)
  result.add ctx.genBodies(d, plan)
  (ctx.frameVar, ctx.definedVars, ctx.indent, ctx.frameJumps) = saved
