# compiler/codegen/c/c_frames.nim
#
# Asking for a frame: the struct a task, or a fn that can pause, keeps its
# locals in. Its type and the C fns every frame has are declared here, the
# first time something calls it; c_stages writes them.
#
# C stands on the stackless form alone (docs/stackless-concurrency.md). The
# plan (compiler/stages.nim) is every backend's; what differs is how a stage
# reaches the frame. Nim, Odin and D open it with a template, a `using` or a
# `with`; C has none, so a name that lives in the frame prints as `tuckF->name`
# (c_ctx.localText).
import std/[sets, strutils, tables]
import ../../[ast, ast_query, stages, tree_clone]
import ./c_ctx, ./c_types, ./c_instances

proc isVoidFrame*(ctx: var CCodegenCtx, d: Decl): bool = ctx.canon(d.fnReturnType).isVoid

proc slotValue*(slot: string): string = slot & "v"
  ## Where an awaited task leaves its value, beside the slot that says it did.

proc frameParams*(ctx: var CCodegenCtx, d: Decl, name: string): string =
  ## What a frame's constructor takes.
  result = "TuckFˑ" & name & " *tk_at, tk_slot *tk_res, void *tk_dest"
  for p in d.fnParams: result.add ", " & ctx.cType(p.typ) & " " & cName(p.name)

proc requestFrame*(ctx: var CCodegenCtx, f: FnEntry): string

proc subFrames(ctx: var CCodegenCtx, plan: StagePlan): seq[string] =
  ## The frames built inside this one: one at a time, so they share the room.
  for st in plan.stages:
    if st.term.kind in {tkCall, tkAwait}:
      let sub = ctx.requestFrame(ctx.calleeOf(st.term.call))
      if st.term.embed and sub notin result: result.add sub

proc frameFields(ctx: var CCodegenCtx, d: Decl, plan: StagePlan): string =
  template field(t: Type, name: string) =
    result.add "  " & ctx.cType(t) & " " & cName(name) & ";\n"
  for p in d.fnParams: field(p.typ, p.name)
  for f in plan.fields:
    if not f.isSlot: field(f.typ, f.name)
    else:
      result.add "  tk_slot " & f.name & ";\n"
      if f.typ != nil and not ctx.canon(f.typ).isVoid: field(f.typ, slotValue(f.name))
  for lp in plan.loops:
    if lp.kind == lkSeq: field(lp.elemType, lp.varName)
  for k in 0 ..< plan.defers.len: result.add "  bool tuckDefer" & $k & ";\n"

proc declareFrame(ctx: var CCodegenCtx, f: FnEntry, name: string) =
  ## The plan is made on a copy: splitting rewrites the body, which the fn's
  ## plain form is written from too.
  let d = clone(f.d)
  let plan = planStages(ctx.res, ctx.module, d)
  if plan.error != "": quit("tuck: " & d.name & ", " & plan.error, 1)
  ctx.prog.frames[name] = CFrame(d: d, plan: plan)
  let own = "TuckFˑ" & name
  ctx.prog.protos.add "static " & own & " *TuckNewˑ" & name & "(" & ctx.frameParams(d, name) & ");\n"
  for k in 0 ..< plan.stages.len:
    ctx.prog.protos.add "static tk_hop TuckSˑ" & name & "ˑ" & $k & "(void *env);\n"
  let subs = ctx.subFrames(plan)
  let fields = ctx.frameFields(d, plan)     # which may write a type of its own
  var room = ""
  for i, sub in subs: room.add " TuckFˑ" & sub & " s" & $i & ";"
  ctx.prog.types.add "typedef struct {\n  tk_frame tk_hdr;\n  tk_slot *tk_res;\n  void *tk_dest;\n" &
    fields & (if room == "": "" else: "  union {" & room & " } tuckSub;\n") & "} " & own & ";\n"

proc requestFrame*(ctx: var CCodegenCtx, f: FnEntry): string =
  ## The name `f`'s frame goes by: `TuckFˑ`, `TuckNewˑ`, `TuckSˑ...` and it.
  let none = initTable[string, Type]()
  result = ctx.instanceName(f, none, initTable[string, string]())
  let name = result
  ctx.once("TuckFˑ" & name):
    ctx.prog.usesTask = true
    ctx.inModule(f.home, none): ctx.declareFrame(f, name)
    ctx.prog.jobs.add Job(kind: jkFrame, fn: f, cname: name)
