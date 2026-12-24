# compiler/codegen/c/c_emit.nim
#
# The whole program as one C file: index what every module declares, ask for
# the entry module's fns, then write bodies until nothing asks for another.
import std/[os, sets, strutils, tables]
import ../../[ast, ast_query, codegen_common, modules, resolution]
import ./c_expr, ./c_fns

type CFile* = object
  text*: string
  usesSys*, usesStore*: bool
  libs*, sources*: seq[string]   ## what the link line needs
  shims*: seq[string]            ## C files named from the output directory

proc addFn(p: CProgram, home: ModuleId, d: Decl, name: string, refSelf = false) =
  p.fns[(home, name)] = FnEntry(d: d, home: home, name: name, refSelf: refSelf)

proc addMembers(p: CProgram, res: Resolution, home: ModuleId, d: Decl) =
  ## An object's fns, under the names calls reach them by.
  for mem in d.objMembers:
    if mem != nil and mem.kind == dkFn:
      p.addFn(home, mem, memberProcName(d.name, mem.name), writesSelf(res, mem))

proc addType(p: CProgram, home: ModuleId, d: Decl) =
  ## A type two modules hold is one: the declaration wins over an import's copy.
  if d.name in p.typeDecls and d.origin != NoModule: return
  p.typeDecls[d.name] = d
  p.typeHomes[d.name] = if d.origin != NoModule: d.origin else: home

proc addExterns(p: CProgram, home: ModuleId, d: Decl) =
  for mem in d.mixinMembers:
    if mem == nil: continue
    if mem.kind == dkFn: p.addFn(home, mem, mem.name)
    elif mem.kind in {dkType, dkFnSig}:
      p.addType(home, mem)
      p.externTypes.incl mem.name

proc addPlain(p: CProgram, home: ModuleId, members: seq[Decl], skipSelf = false) =
  ## Fns declared inside something else, called by their own names.
  for mem in members:
    if mem != nil and mem.kind == dkFn and not (skipSelf and takesSelf(mem)):
      p.addFn(home, mem, mem.name)

proc indexDecl(p: CProgram, res: Resolution, home: ModuleId, d: Decl) =
  case d.kind
  of dkFn: p.addFn(home, d, d.name)
  of dkObject:
    p.addType(home, d)
    if d.origin == NoModule: p.addMembers(res, home, d)
  of dkType:
    p.addType(home, d)
    if d.origin == NoModule: p.addPlain(home, d.typeMembers)
  of dkInterface, dkFnSig: p.addType(home, d)
  of dkExtern: p.addExterns(home, d)
  of dkMixin, dkPending:
    p.addPlain(home, d.mixinMembers, skipSelf = d.kind == dkMixin)
  of dkTask, dkActor, dkPool, dkSlab, dkArena, dkRegistry, dkRegister, dkBuffer,
     dkBind, dkDevice, dkSystem, dkFulfils, dkExpr, dkConst, dkStaticAssert,
     dkErrors, dkImport, dkSelect, dkSatisfies, dkGroup, dkWhen, dkPublic: discard
  of dkResources:
    for k in d.resKinds: p.refTypes.incl resourceHandleName(k.name)

proc refuseDecl(d: Decl) =
  ## What the entry module declares and this backend cannot run yet.
  case d.kind
  of dkTask: cUnsupported("tasks")
  of dkActor, dkSelect: cUnsupported("actors")
  of dkType, dkObject, dkFn, dkMixin, dkExtern, dkPending, dkFnSig, dkDevice,
     dkSystem, dkFulfils, dkExpr, dkConst, dkStaticAssert, dkErrors, dkImport,
     dkSatisfies, dkInterface, dkGroup, dkWhen, dkPublic, dkPool, dkSlab,
     dkArena, dkRegistry, dkRegister, dkBuffer, dkBind, dkResources: discard

proc newProgram(res: Resolution, mods: seq[LoadedModule], base: string): CProgram =
  result = CProgram(entry: mods[^1].id)
  for i, lm in mods:
    result.modAt[lm.id] = i
    result.mods.add lm.m
    result.modDirs[lm.id] = lm.path.parentDir
    result.modNames[lm.id] = if i == mods.high: base else: lm.name
  for lm in mods:
    for d in lm.m.decls:
      if d != nil: result.indexDecl(res, lm.id, d)

proc askForEntry(ctx: var CCodegenCtx, m: Module) =
  ## Every fn the entry module declares, whoever calls it: what it says must
  ## hold for the file, not only for what `main` reaches. A generic one waits
  ## for a call to say what it is of.
  for d in m.decls:
    if d == nil or (d.origin != NoModule and d.kind != dkFn): continue
    refuseDecl(d)
    if d.kind == dkType and d.generics.len == 0 and d.typeBody != nil and
       d.typeBody.kind in {tkRecord, tkSum}:
      discard ctx.shapeOf(Type(kind: tkNamed, name: d.name))
  for key, f in ctx.prog.fns:
    if key[0] == ctx.prog.entry and not f.d.isExtern and f.d.fnGenerics.len == 0:
      discard ctx.requestFn(f, initTable[string, Type]())

proc work(ctx: var CCodegenCtx) =
  ## Write bodies until none is owed; each may ask for more.
  var next = 0
  while next < ctx.prog.jobs.len:
    let j = ctx.prog.jobs[next]
    inc next
    ctx.genJob(j)

proc genMain(ctx: var CCodegenCtx, m: Module, mains: string, handler: bool): string =
  ## C's `main`: the consts, the top-level statements, `fn main`, whose value is
  ## the exit status.
  let mainFn = mainDecl(m)
  if mainFn == nil and mains == "": return ""
  result = "int main(int argc, char **argv) {\n  tk_set_args(argc, argv);\n"
  if handler: result.add "  tk_unhandled_hook = " & UnhandledHandlerName & ";\n"
  result.add ctx.prog.inits & "  tk_leak_mark();\n" & mains
  let call = if mainFn == nil: "" else: ctx.requestFn(ctx.lookupIn(ctx.prog.entry, mainFn.name),
                                                      initTable[string, Type]()) & "()"
  let answers = mainFn != nil and mainFn.returnsValue
  if answers: result.add "  int rc = (int)" & call & ";\n"
  elif call != "": result.add "  " & call & ";\n"
  result.add ctx.storesAtExit(m) & "  return tk_leak_check(" & (if answers: "rc" else: "0") & ");\n}\n"

proc emitC*(mods: seq[LoadedModule], res: Resolution, real: ModuleMap, base: string): CFile =
  ## The program whose modules are `mods`, dependencies first, the entry last.
  resetShapes()
  let p = newProgram(res, mods, base)
  var ctx = CCodegenCtx(res: res, prog: p, realModules: real)
  ctx.enter(p.entry)
  template m: untyped = p.mods[^1]
  var handler = false
  for d in m.decls:
    if d != nil and d.kind == dkErrors:
      ctx.errPolicy = d.policyName
      handler = ctx.genCErrHandler(d) or handler
  if res.programErrPolicy != "": ctx.errPolicy = res.programErrPolicy
  for d in m.decls(dkResources): ctx.genCResourceTables(d)
  let mains = ctx.genMains(m)
  ctx.enter(p.entry)
  ctx.askForEntry(m)
  ctx.work()
  let entry = ctx.genMain(m, mains, handler)
  result.usesSys = p.usesSys
  result.usesStore = p.usesStore
  for lib in p.libs: result.libs.add lib
  for src in p.sources: result.sources.add src
  for src in p.shims: result.shims.add src
  result.text = "/* " & base & ", written by the Tuck compiler. */\n#include \"tuck_rt.h\"\n" &
    (if p.usesStore: "#include \"tuck_store.h\"\n" else: "") & "\n" &
    p.types & "\n" & p.globals & "\n" & p.protos & "\n" & p.helpers & "\n" & p.bodies & entry
