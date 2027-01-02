# compiler/codegen/c/c_stages.nim
#
# Stackless transform, phase 3 (#216): print a frame's StagePlan (stages.nim)
# as C, the twin of nim_stages, odin_stages and d_stages. Each stage is a C fn
# that takes the frame and answers what runs next; the ordinary statement
# emitter prints the code between the cuts.
#
# A jump to a later stage is a plain call. One back to an earlier stage, and a
# call of another frame, are handed to the driver loop instead (tk_hop), so
# that neither a long loop nor a deep recursion of frames grows the C stack.
import std/[sets, tables]
import ../../[ast, ast_query, codegen_common, resolution, stages]
import ./c_bodies, ./c_expr, ./c_frames

type Stages = object
  ## The frame being written.
  name: string
  d: Decl
  plan: StagePlan
  at: int            ## the stage

proc stage(f: Stages, k: int): string = "TuckSˑ" & f.name & "ˑ" & $k
proc scopeExit(f: Stages, sc: int): string = "TuckXˑ" & f.name & "ˑ" & $sc
proc ioName(f: Stages, site: int): string = "TuckIOˑ" & f.name & "ˑ" & $site

proc jump(f: Stages, k: int): string =
  if k > f.at: "return " & f.stage(k) & "(tuckF);"
  else: "return (tk_hop){" & f.stage(k) & ", tuckF};"

proc leaving(f: Stages, leaves: seq[int]): seq[string] =
  ## The armed `defer`s of the scopes a jump leaves.
  for sc in leaves:
    if f.plan.scopeDefers[sc].len > 0: result.add f.scopeExit(sc) & "(tuckF);"

# --- how a stage ends --------------------------------------------------------------

proc roomFor(f: Stages, ctx: var CCodegenCtx, t: Term): string =
  ## Where the callee's frame is built: inside this one (#219), or on the heap.
  if t.embed: "(TuckFˑ" & ctx.requestFrame(ctx.calleeOf(t.call)) & " *)&tuckF->tuckSub" else: "0"

proc genCall(ctx: var CCodegenCtx, f: Stages, t: Term) =
  let dest = if t.target == nil: "0" else: "&" & ctx.genCExpr(t.target)
  let callee = ctx.fresh()
  ctx.line("tk_frame *" & callee & " = &" &
           ctx.genNewFrame(t.call, f.roomFor(ctx, t), "0", dest) & "->tk_hdr;")
  ctx.line(callee & "->caller = &tuckF->tk_hdr;")
  ctx.line("tuckF->tk_hdr.stage = " & f.stage(t.next) & ";")
  ctx.line("return (tk_hop){" & callee & "->stage, " & callee & "};")

proc genAwait(ctx: var CCodegenCtx, f: Stages, t: Term) =
  let slot = "tuckF->" & t.slot
  let dest = if t.callee.fnReturnType == nil or ctx.isVoidFrame(t.callee): "0"
             else: "&" & slotValue(slot)
  ctx.line(slot & " = (tk_slot){0};")
  let callee = ctx.genNewFrame(t.call, f.roomFor(ctx, t), "&" & slot, dest)
  ctx.line("tk_ready(&" & callee & "->tk_hdr);")
  ctx.line("return tk_await(&tuckF->tk_hdr, &" & slot & ", " & f.stage(t.next) & ");")

proc loopVar(lp: Loop): string = "tuckF->" & cName(lp.varName)
proc loopState(lp: Loop): string = "tuckF->" & lp.stateField

proc genTurn(ctx: var CCodegenCtx, f: Stages, lp: Loop) =
  ## Leave the loop when it is over; else set this turn's variable and go in.
  case lp.kind
  of lkRange:
    let past = if lp.node.iterable.binOp == boRangeExcl: " >= " else: " > "
    ctx.line("if (" & lp.loopVar & past & lp.loopState & ") " & f.jump(lp.exit))
  of lkSeq:
    let s = ctx.shapeFor(lp.node.iterable)
    let xs = ctx.genCExpr(lp.node.iterable)
    let i = lp.loopState
    ctx.line("if (" & i & " >= " & (if s.kind == skArray: $s.count else: xs & ".len") & ") " &
             f.jump(lp.exit))
    ctx.line(lp.loopVar & " = " &
             (if s.kind == skArray: xs & ".a[" & i & "]"
              else: "((" & ctx.elemShape(s).c & " *)" & xs & ".p)[" & i & "]") & ";")
  of lkWhile: discard
  ctx.line(f.jump(lp.body))

proc genLoopEnter(ctx: var CCodegenCtx, f: Stages, lp: Loop) =
  case lp.kind
  of lkRange:
    let r = lp.node.iterable
    let s = ctx.shapeFor(if r.left.kind == exkLit: r.right else: r.left)
    let ends = ctx.genOperands(@[r.left, r.right], @[s, s])
    ctx.line(lp.loopVar & " = " & ends[0] & ";")
    ctx.line(lp.loopState & " = " & ends[1] & ";")
  of lkSeq: ctx.line(lp.loopState & " = 0;")
  of lkWhile: discard
  ctx.genTurn(f, lp)

proc genLoopNext(ctx: var CCodegenCtx, f: Stages, lp: Loop) =
  case lp.kind
  of lkRange:
    # The last turn of `lo .. hi` ends here: past `hi` there may be no number.
    if lp.node.iterable.binOp == boRangeIncl:
      ctx.line("if (" & lp.loopVar & " >= " & lp.loopState & ") " & f.jump(lp.exit))
    ctx.line(lp.loopVar & "++;")
  of lkSeq: ctx.line(lp.loopState & "++;")
  of lkWhile: discard
  ctx.genTurn(f, lp)

proc genTerm(ctx: var CCodegenCtx, f: Stages, t: Term) =
  case t.kind
  of tkFall:
    if ctx.retType == nil: ctx.line("return " & ctx.frameRet & "(tuckF);")
    else: ctx.line("tk_unreachable();")
  of tkGoto:
    for c in f.leaving(t.leaves): ctx.line(c)
    ctx.line(f.jump(t.next))
  of tkBranch:
    ctx.line("if (" & ctx.genCExpr(t.cond) & ") " & f.jump(t.thenS))
    ctx.line(f.jump(t.elseS))
  of tkCall: ctx.genCall(f, t)
  of tkAwait: ctx.genAwait(f, t)
  of tkOnStack:
    ctx.prog.usesStack = true
    ctx.line("return tk_on_stack(&tuckF->tk_hdr, " & f.stage(t.next) & ", " & f.ioName(t.site) & ");")
  of tkLoopEnter: ctx.genLoopEnter(f, f.plan.loops[t.loop])
  of tkLoopNext: ctx.genLoopNext(f, f.plan.loops[t.loop])

# --- the C fns of a frame ------------------------------------------------------------

proc open(ctx: var CCodegenCtx, f: Stages) =
  ## A clean slate for one of them, the frame's names in scope.
  ctx.startBody(Job(fn: FnEntry(d: f.d, home: ctx.module.id)))
  ctx.setReturn(f.d.fnReturnType)
  ctx.currentParams = paramFields(f.d)
  ctx.frameRet = "TuckRetˑ" & f.name
  for p in f.d.fnParams: ctx.defineInFrame(p.name, ctx.canon(p.typ))
  for v in f.plan.fields:
    if not v.isSlot: ctx.defineInFrame(v.name, ctx.canon(v.typ))
  for (name, typ) in f.plan.elements: ctx.defineInFrame(name, ctx.canon(typ))
  for node, j in f.plan.jumps:
    ctx.frameJumps[cast[pointer](node)] = f.leaving(j.leaves) & f.jump(j.target)

proc frameArg(f: Stages): string = "TuckFˑ" & f.name & " *tuckF"

proc genTakes(ctx: var CCodegenCtx, f: Stages) =
  ## The value of the task the stage before awaited.
  for s in f.plan.stages:
    let t = s.term
    if t.kind == tkAwait and t.next == f.at and t.target != nil:
      ctx.line(ctx.genCExpr(t.target) & " = tuckF->" & slotValue(t.slot) & ";")

proc genStatement(ctx: var CCodegenCtx, f: Stages, s: Expr) =
  let k = f.plan.defers.find(s)
  if k >= 0: ctx.line("tuckF->tuckDefer" & $k & " = true;")
  else: ctx.genCStmt(s)

proc openFrame(ctx: var CCodegenCtx, f: Stages) =
  ## A stage's first lines: its frame, and the holder it runs as
  ## (lowering_connections), where the program has resources. The runtime's
  ## tk_frame_new gave the frame its maker's.
  ctx.open(f)
  ctx.line(f.frameArg & " = env;")
  if programHasResources(): ctx.line("tk_holder_cur = tuckF->tk_hdr.holder;")

proc genStage(ctx: var CCodegenCtx, f: Stages) =
  let st = f.plan.stages[f.at]
  ctx.openFrame(f)
  ctx.genTakes(f)
  for s in st.stmts: ctx.genStatement(f, s)
  let last = if st.stmts.len > 0: st.stmts[^1] else: nil
  if last == nil or not (last.kind in {exkReturn, exkRaise} or last in f.plan.jumps):
    ctx.genTerm(f, st.term)
  ctx.writeBody("tk_hop " & f.stage(f.at) & "(void *env)")

proc genOnStack(ctx: var CCodegenCtx, f: Stages, t: Term) =
  ## A statement that waits inside the runtime: a helper stack runs it.
  ctx.openFrame(f)
  ctx.genStatement(f, t.stmt)
  ctx.payDownTo(0)
  ctx.prog.protos.add "static void " & f.ioName(t.site) & "(void *env);\n"
  ctx.writeBody("void " & f.ioName(t.site) & "(void *env)")

proc genExit(ctx: var CCodegenCtx, f: Stages, name: string, defers: seq[int]) =
  ## Run those of `defers` that were reached, the last first.
  ctx.open(f)
  for i in countdown(defers.high, 0):
    let armed = "tuckF->tuckDefer" & $defers[i]
    ctx.line("if (" & armed & ") {")
    ctx.line("  " & armed & " = false;")
    ctx.genCScope(f.plan.defers[defers[i]].deferBody)
    ctx.line("}")
  ctx.prog.protos.add "static void " & name & "(" & f.frameArg & ");\n"
  ctx.writeBody("void " & name & "(" & f.frameArg & ")")

proc genNew(ctx: var CCodegenCtx, f: Stages) =
  ctx.open(f)
  ctx.line(f.frameArg & " = tk_frame_new(tk_at, sizeof *tuckF, " & f.stage(0) & ");")
  ctx.line("tuckF->tk_res = tk_res;")
  ctx.line("tuckF->tk_dest = tk_dest;")
  for p in f.d.fnParams: ctx.line("tuckF->" & cName(p.name) & " = " & cName(p.name) & ";")
  ctx.line("return tuckF;")
  ctx.writeBody("TuckFˑ" & f.name & " *TuckNewˑ" & f.name & "(" & ctx.frameParams(f.d, f.name) & ")")

proc genRet(ctx: var CCodegenCtx, f: Stages) =
  ## The end: the value to whoever wants it (it is dropped when nobody does),
  ## the `defer`s still armed, the frame back, and on in the caller.
  ctx.open(f)
  let ret = ctx.retType
  var params = f.frameArg
  if ret != nil:
    let s = ctx.shapeOf(ret)
    params.add ", " & s.c & " v"
    ctx.line("if (tuckF->tk_dest) *(" & s.c & " *)tuckF->tk_dest = v;")
    if ctx.owns(s): ctx.line("else " & ctx.dropStmt(s, "v"))
  if f.plan.defers.len > 0: ctx.line("TuckExitˑ" & f.name & "(tuckF);")
  ctx.line("return tk_return_from(&tuckF->tk_hdr, tuckF->tk_res);")
  ctx.prog.protos.add "static tk_hop " & ctx.frameRet & "(" & params & ");\n"
  ctx.writeBody("tk_hop " & ctx.frameRet & "(" & params & ")")

proc genCFrame*(ctx: var CCodegenCtx, j: Job) =
  ## Every C fn of one frame.
  let frame = ctx.prog.frames[j.cname]
  ctx.enter(j.fn.home)
  var f = Stages(name: j.cname, d: frame.d, plan: frame.plan)
  ctx.genNew(f)
  ctx.genRet(f)
  for k in 0 ..< f.plan.stages.len:
    f.at = k
    ctx.genStage(f)
    if f.plan.stages[k].term.kind == tkOnStack: ctx.genOnStack(f, f.plan.stages[k].term)
  if f.plan.defers.len > 0:
    var all: seq[int]
    for k in 0 ..< f.plan.defers.len: all.add k
    ctx.genExit(f, "TuckExitˑ" & f.name, all)
  for sc, defers in f.plan.scopeDefers:
    if defers.len > 0: ctx.genExit(f, f.scopeExit(sc), defers)
