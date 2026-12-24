# compiler/codegen/c/c_registry.nim
#
# Event registries (spec Part 10). A raise is a C fn that notes the event as
# the latest and calls its handlers. The program is one C file, so a handler
# in a module that imports the registry's is called like any other: the lists
# of references the other backends hand over at start are not needed.
import std/[strutils, tables]
import ../../[ast, ast_query, codegen_common, resolution]
import ./c_ctx, ./c_types, ./c_helpers, ./c_instances, ./c_literals, ./c_store

type Raised = object
  ## An event of a registry, and the module declaring it.
  d: Decl
  v: VariantDef
  code: int       ## its number, from 1: 0 is "nothing raised yet"
  home: ModuleId

proc eventIn(m: Module, name: string): Raised =
  for d in m.decls(dkRegistry):
    for i, v in d.variants:
      if raiseProcName(d.name, v.name) == name: return Raised(d: d, v: v, code: i + 1, home: m.id)

proc raisedBy(ctx: CCodegenCtx, name: string): Raised =
  ## The event a call of `name` raises; `d` is nil when it raises none.
  if not name.startsWith("raise_"): return
  result = eventIn(ctx.module, name)
  for m in ctx.prog.mods:
    if result.d == nil: result = eventIn(m, name)

proc handlersOf(ctx: CCodegenCtx, r: Raised): seq[FnEntry] =
  ## Its own module's handlers, then the others' in the order the other
  ## backends register them: by module name, the entry module last.
  let entry = ctx.moduleAt(ctx.prog.entry)
  for h in registryHandlers(ctx.moduleAt(r.home), r.d, r.v):
    result.add ctx.lookupIn(r.home, h.name)
  let want = writtenName(r.d) & "." & r.v.name
  for id in registerModules(entry, ctx.realModules) & @[entry.id]:
    if id == r.home: continue
    for h in foreignHandlers(ctx.moduleAt(id)):
      if writtenName(h) == want: result.add ctx.lookupIn(id, h.name)

proc latestVar(ctx: var CCodegenCtx, d: Decl, home: ModuleId): string =
  ## Which event of the registry was raised last, as its number.
  result = "latestˑ" & ctx.globalName(home, d.name)
  let name = result
  ctx.once(name): ctx.prog.globals.add "static int " & name & ";\n"

proc handlerCall*(ctx: var CCodegenCtx, f: FnEntry, args: seq[string]): string =
  ## `f(args)`, each argument the name of a variable of its parameter's type.
  let byRef = ctx.movedParamOf(f) == ""
  var texts: seq[string]
  for i, p in f.d.fnParams:
    texts.add (if byRef and p.name in f.d.refParams: "&" else: "") & args[i]
  ctx.requestFn(f, initTable[string, Type]()) & "(" & texts.join(", ") & ")"

# --- events delivered later, on a board --------------------------------------------

type Queued = object
  ## A `[stream]`, `[signal]` or `[latest]` event on a board: the raise only
  ## posts it, for the registry's delivery to hand out after the interrupt.
  r: Raised
  name: string           ## what its statics start with
  item: string           ## the C type of one occurrence
  size: int              ## a stream's queue
  owned: seq[(Shape, string)]   ## its fields that hold storage

proc queuedOf(ctx: var CCodegenCtx, r: Raised): Queued =
  result = Queued(r: r, name: ctx.globalName(r.home, r.d.name) & "ˑ" & r.v.name)
  result.item = "TuckEvˑ" & result.name
  result.size = ctx.res.eventQueues.getOrDefault(writtenName(r.d) & "." & r.v.name, DefaultEventQueue)
  var fields = ""
  ctx.inModule(r.home, initTable[string, Type]()):
    for f in r.v.fields:
      let s = ctx.shapeOf(f.typ)
      fields.add "  " & s.c & " " & cName(f.name) & ";\n"
      if ctx.owns(s): result.owned.add (s, cName(f.name))
  let q = result
  ctx.once(q.item):
    ctx.prog.types.add "typedef struct {\n" & (if fields == "": "  char none;\n" else: fields) & "} " & q.item & ";\n"
    let room = if r.v.delivery == edStream: "[" & $q.size & "]" else: ""
    ctx.prog.globals.add "static struct { " & q.item & " item" & room &
      "; uint32_t head, count, dropped; } " & q.name & "ˑq;\n"

proc dropsOf(ctx: var CCodegenCtx, q: Queued, item: string): string =
  for (s, name) in q.owned: result.add " " & ctx.dropStmt(s, item & "." & name)

proc postBody(ctx: var CCodegenCtx, q: Queued): string =
  ## Put one occurrence away with interrupts masked. One that finds no room,
  ## or that another pushes out, is `lost`.
  let v = q.name & "ˑq"
  result = "  " & q.item & " e = {0}, lost = {0};\n"
  for f in q.r.v.fields:
    ctx.inModule(q.r.home, initTable[string, Type]()):
      let s = ctx.shapeOf(f.typ)
      result.add "  e." & cName(f.name) & " = " &
        (if ctx.owns(s): ctx.copyText(s, cName(f.name)) else: cName(f.name)) & ";\n"
  result.add "  unsigned saved = tuck_irq_save();\n"
  case q.r.v.delivery
  of edStream:
    let n = $q.size
    result.add "  if (" & v & ".count < " & n & ") " & v & ".item[(" & v & ".head + " & v & ".count++) % " &
               n & "] = e;\n  else {\n    " & v & ".dropped++;\n"
    if q.r.v.overflow == "drop_oldest":
      result.add "    lost = " & v & ".item[" & v & ".head];\n    " & v & ".item[" & v & ".head] = e;\n    " &
                 v & ".head = (" & v & ".head + 1) % " & n & ";\n  }\n"
    else: result.add "    lost = e;\n  }\n"
  of edSignal: result.add "  " & v & ".count = 1;\n"
  of edLatest: result.add "  if (" & v & ".count) lost = " & v & ".item;\n  " & v & ".item = e;\n  " &
                          v & ".count = 1;\n"
  of edNone: discard
  result.add "  tuck_irq_restore(saved);\n" & (if q.owned.len == 0: "" else: " " & ctx.dropsOf(q, "lost") & "\n")

proc deliverPart(ctx: var CCodegenCtx, q: Queued, latest: string): string =
  ## One waiting occurrence taken out, then its handlers run on it.
  let v = q.name & "ˑq"
  let taken = if q.r.v.delivery == edStream:
      "e = " & v & ".item[" & v & ".head]; " & v & ".head = (" & v & ".head + 1) % " & $q.size & "; " & v & ".count--;"
    else: "e = " & v & ".item; " & v & ".count = 0;"
  result = "  {\n    " & q.item & " e = {0};\n    unsigned saved = tuck_irq_save();\n    bool got = " & v &
    ".count > 0;\n    if (got) { " & taken & " }\n    tuck_irq_restore(saved);\n    if (got) {\n      did = true;\n      " &
    latest & " = " & $q.r.code & ";\n"
  var args: seq[string]
  for f in q.r.v.fields: args.add "e." & cName(f.name)
  for h in ctx.handlersOf(q.r): result.add "      " & ctx.handlerCall(h, args) & ";\n"
  result.add "     " & ctx.dropsOf(q, "e") & "\n    }\n  }\n"

proc deliveryOf(ctx: var CCodegenCtx, r: Raised): string =
  ## The delivery of `r`'s registry: its frame, and the fn that empties every
  ## queue of it.
  result = "deliverˑ" & ctx.globalName(r.home, r.d.name)
  let name = result
  ctx.once(name):
    ctx.prog.usesTask = true
    ctx.prog.globals.add "static tk_delivery " & name & ";\n"
    ctx.prog.protos.add "static bool " & name & "ˑrun(void);\n"
    let latest = ctx.latestVar(r.d, r.home)
    var parts = ""
    for i, v in r.d.variants:
      if v.delivery == edNone: continue
      let q = ctx.queuedOf(Raised(d: r.d, v: v, code: i + 1, home: r.home))
      parts.add ctx.deliverPart(q, latest)
    ctx.prog.bodies.add "static bool " & name & "ˑrun(void) {\n  bool did = false;\n" & parts &
      "  return did;\n}\n\n"

proc raiseBody(ctx: var CCodegenCtx, r: Raised, args: seq[string]): string =
  if bareBuild() and r.v.delivery != edNone:
    let d = ctx.deliveryOf(r)
    return ctx.postBody(ctx.queuedOf(r)) & "  tk_post(&" & d & ", " & d & "ˑrun);\n"
  result = "  " & ctx.latestVar(r.d, r.home) & " = " & $r.code & ";\n"
  for h in ctx.handlersOf(r): result.add "  " & ctx.handlerCall(h, args) & ";\n"

proc raiseFn(ctx: var CCodegenCtx, r: Raised): string =
  result = ctx.globalName(r.home, raiseProcName(r.d.name, r.v.name))
  let name = result
  ctx.once(name):
    var params, args: seq[string]
    ctx.inModule(r.home, initTable[string, Type]()):
      for f in r.v.fields:
        params.add ctx.cType(f.typ) & " " & cName(f.name)
        args.add cName(f.name)
    let sig = "static void " & name & "(" & (if params.len == 0: "void" else: params.join(", ")) & ")"
    ctx.prog.protos.add sig & ";\n"
    ctx.prog.bodies.add sig & " {\n" & ctx.raiseBody(r, args) & "}\n\n"

proc asRaise*(ctx: var CCodegenCtx, e: Expr, name: string): string =
  ## `Registry.raise Event {...}` (lowering made it a call), or "".
  let r = ctx.raisedBy(name)
  if r.d == nil: return ""
  var es: seq[Expr]
  var want: seq[Shape]
  let payload = if e.args.len == 1 and e.args[0].kind == exkStruct: e.args[0].fields else: @[]
  ctx.inModule(r.home, initTable[string, Type]()):
    for f in r.v.fields: want.add ctx.shapeOf(f.typ)
  if payload.len == 0: es = e.args
  else:
    for f in r.v.fields:
      for given in payload:
        if given.name == f.name: es.add given.value
  ctx.raiseFn(r) & "(" & ctx.genOperands(es, want).join(", ") & ")"

proc genCLatestIs*(ctx: var CCodegenCtx, e: Expr): string =
  let reg = e.latestReg.refName
  let origin = declOrigin(ctx.module, ctx.realModules, reg, {dkRegistry})
  let home = if origin == NoModule: ctx.module.id else: origin
  let d = ctx.moduleAt(home).findDecl(dkRegistry, reg)
  for i, v in d.variants:
    if v.name == e.latestEvent:
      return "(" & ctx.latestVar(d, home) & " == " & $(i + 1) & ")"
  cUnsupported("the event '" & e.latestEvent & "'", e)
