# compiler/codegen/c/c_registry.nim
#
# Event registries (spec Part 10). A raise is a C fn that notes the event as
# the latest and calls its handlers. The program is one C file, so a handler
# in a module that imports the registry's is called like any other: the lists
# of references the other backends hand over at start are not needed.
import std/[strutils, tables]
import ../../[ast, ast_query, codegen_common, resolution]
import ./c_ctx, ./c_types, ./c_instances, ./c_literals, ./c_store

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
    var body = "  " & ctx.latestVar(r.d, r.home) & " = " & $r.code & ";\n"
    for h in ctx.handlersOf(r): body.add "  " & ctx.handlerCall(h, args) & ";\n"
    ctx.prog.bodies.add sig & " {\n" & body & "}\n\n"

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
