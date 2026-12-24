# compiler/codegen/c/c_emit.nim
#
# The whole program as one C file: index what every module declares, ask for
# the entry module's fns, then write bodies until nothing asks for another.
import std/[json, os, sets, strutils, tables]
import ../../[ast, ast_query, codegen_common, concurrency, modules, resolution]
import ./c_bodies, ./c_lib, ./c_expr, ./c_fns, ./c_frames
from ../../mangle import mangleName, nkFn

type CFile* = object
  text*: string
  usesSys*, usesStore*, usesNet*, usesTask*: bool   ## the runtime files it needs
  threads*: bool                 ## an actor has a thread (`--actors:thread`)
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
  of dkFn, dkTask: p.addFn(home, d, d.name)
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
  of dkActor, dkPool, dkSlab, dkArena, dkRegistry, dkRegister, dkBuffer,
     dkBind, dkDevice, dkSystem, dkFulfils, dkExpr, dkConst, dkStaticAssert,
     dkErrors, dkImport, dkSelect, dkSatisfies, dkGroup, dkWhen, dkPublic: discard
  of dkResources:
    for k in d.resKinds: p.refTypes.incl resourceHandleName(k.name)

proc addContractMembers(p: CProgram, res: Resolution, home: ModuleId, m: Module) =
  ## Its members of an interface another module declares, under the names that
  ## module's dispatch calls them by: in one file the member itself is in reach.
  for (iface, o) in movedSatisfiers(m):
    let there = moduleDeclaringType(m, iface.name)
    for mem in iface.ifaceMembers:
      if mem == nil or mem.kind != dkFn: continue
      let own = findObjectMember(o, implementingName(o, iface.name, mem.name))
      if own != nil:
        p.fns[(there, implVarName(iface.name, mem.name, o.name))] =
          FnEntry(d: own, home: home, name: memberProcName(o.name, own.name),
                  refSelf: writesSelf(res, own))

proc newProgram(res: Resolution, mods: seq[LoadedModule], base: string): CProgram =
  result = CProgram(entry: mods[^1].id)
  for i, lm in mods:
    result.modAt[lm.id] = i
    result.mods.add lm.m
    result.modPaths[lm.id] = lm.path
    result.modNames[lm.id] = if i == mods.high: base else: lm.name
  for lm in mods:
    for d in lm.m.decls:
      if d != nil: result.indexDecl(res, lm.id, d)
    result.addContractMembers(res, lm.id, lm.m)

proc askForDecl(ctx: var CCodegenCtx, d: Decl) =
  ## What a declaration of the entry module needs printed, used or not.
  case d.kind
  of dkTask: discard ctx.requestFrame(ctx.lookupFn(d.name))
  of dkActor: ctx.requestActor(d)
  of dkType:
    if d.generics.len == 0 and d.typeBody != nil and d.typeBody.kind in {tkRecord, tkSum}:
      discard ctx.shapeOf(Type(kind: tkNamed, name: d.name))
  else: discard                            # fns: below, by what they are called by

proc isPlainFn(f: FnEntry): bool =
  f.d.kind == dkFn and not f.d.isExtern and f.d.fnGenerics.len == 0

proc askForEntry(ctx: var CCodegenCtx, m: Module) =
  ## Every fn the entry module declares, whoever calls it: what it says must
  ## hold for the file, not only for what `main` reaches. A generic one waits
  ## for a call to say what it is of.
  for d in m.decls:
    if d != nil and d.origin == NoModule: ctx.askForDecl(d)
  for key, f in ctx.prog.fns:
    if key[0] == ctx.prog.entry and f.isPlainFn:
      discard ctx.requestFn(f, initTable[string, Type]())

proc work(ctx: var CCodegenCtx) =
  ## Write bodies until none is owed; each may ask for more.
  var next = 0
  while next < ctx.prog.jobs.len:
    let j = ctx.prog.jobs[next]
    inc next
    ctx.genJob(j)

proc settled(ctx: var CCodegenCtx, m: Module): string =
  ## What is still running when `main` ends gets to finish: the tasks, then
  ## every message already sent.
  if programHasTasks(m, ctx.realModules): result.add "  tk_run_frames();\n  tk_run_tasks();\n"
  if programRunsActors(m, ctx.realModules): result.add "  tk_drain_actors();\n"

proc starting(ctx: CCodegenCtx, handler: bool): string =
  ## What runs before any code of the program's.
  if handler: result.add "  tk_unhandled_hook = " & UnhandledHandlerName & ";\n"
  if ctx.prog.usesTask: result.add "  tk_task_init();\n"
  if ctx.prog.awaitsSignals and ctx.prog.usesTask and actorThreads():
    result.add "  tk_signals_awaited = true;\n"
  result.add ctx.prog.inits

proc mainCall(ctx: var CCodegenCtx, mainFn: Decl): string =
  if mainFn == nil: ""
  else: ctx.requestFn(ctx.lookupIn(ctx.prog.entry, mainFn.name), initTable[string, Type]()) & "()"

proc kernelExit(ctx: var CCodegenCtx, m: Module): string =
  ## `fn unload`, when declared, runs as the module goes.
  let f = m.findFn(mangleName("unload", nkFn))
  "void NimMain(void) {}\nvoid tuck_kmod_exit(void) {" &
    (if f == nil: "" else: " " & ctx.requestFn(ctx.lookupIn(ctx.prog.entry, f.name),
                                             initTable[string, Type]()) & "(); ") & "}\n"

proc genBoardMain(ctx: var CCodegenCtx, m: Module, mainFn: Decl, mains, boot: string,
                  handler: bool): string =
  ## What the board's startup calls (board_build.entryGlue); its value is the
  ## run's exit status. The bound lines are enabled just before `fn main`.
  ## In a kernel it is what the platform's glue calls at load, and `unload`
  ## what it calls at the end (platforms/tuck_platform.h).
  let answers = mainFn != nil and mainFn.returnsValue
  let entry = if kernelBuild: ctx.kernelExit(m) & "int tuck_kmod_init(void) {\n"
              else: "int tuck_main(void) {\n"
  entry & ctx.starting(handler) & boot & mains & (if kernelBuild: "" else: "  tuck_bind_init();\n") &
    (if answers: "  int rc = (int)" else: "  ") & ctx.mainCall(mainFn) & ";\n" & ctx.settled(m) &
    "  return " & (if answers: "rc" else: "0") & ";\n}\n"

proc genMain(ctx: var CCodegenCtx, m: Module, mains, boot: string, handler: bool): string =
  ## C's `main`: the consts, the actors, the top-level statements, `fn main`,
  ## whose value is the exit status.
  let mainFn = mainDecl(m)
  if mainFn == nil and mains == "": return ""
  if bareBuild(): return ctx.genBoardMain(m, mainFn, mains, boot, handler)
  result = "int main(int argc, char **argv) {\n  tk_set_args(argc, argv);\n" &
    ctx.starting(handler) & "  tk_leak_mark();\n" & boot & mains
  let call = ctx.mainCall(mainFn)
  let answers = mainFn != nil and mainFn.returnsValue
  if answers: result.add "  int rc = (int)" & call & ";\n"
  elif call != "": result.add "  " & call & ";\n"
  result.add ctx.settled(m) & ctx.storesAtExit(m) & ctx.actorsAtExit() & "  return tk_leak_check(" & (if answers: "rc" else: "0") & ");\n}\n"

proc noMangling(name: string): string = name

proc refuseModes(m: Module, real: ModuleMap) =
  ## Ways of running tasks and actors C has no code for.
  if programHasTasks(m, real) and concurrencyMode == cmStackful: cUnsupported("tasks under --concurrency:stackful")

proc errorPolicy(ctx: var CCodegenCtx, m: Module): bool =
  ## Reads the `errors` block; answers whether it has a handler.
  for d in m.decls(dkErrors):
    ctx.errPolicy = d.policyName
    result = ctx.genCErrHandler(d) or result
  if ctx.res.programErrPolicy != "": ctx.errPolicy = ctx.res.programErrPolicy

proc fileText(p: CProgram, base, entry: string): string =
  ## The parts in the order C needs them.
  result = "/* " & base & ", written by the Tuck compiler. */\n#include \"tuck_rt.h\"\n"
  if p.usesStore: result.add "#include \"tuck_store.h\"\n"
  if p.usesTask: result.add "#include \"tuck_task.h\"\n"
  for part in [p.types, p.globals, p.protos, p.helpers]: result.add "\n" & part
  result.add "\n" & p.bodies & entry

proc emitC*(mods: seq[LoadedModule], res: Resolution, real: ModuleMap, base: string,
            lib: JsonNode = nil, mangledOf: proc (name: string): string = noMangling): CFile =
  ## The program whose modules are `mods`, dependencies first, the entry last.
  ## With `lib`, its interface report: the library that offers it (`--lib`).
  refuseModes(mods[^1].m, real)
  resetShapes()
  let p = newProgram(res, mods, base)
  p.lib = lib
  var ctx = CCodegenCtx(res: res, prog: p, realModules: real)
  ctx.enter(p.entry)
  ctx.startLib()
  template m: untyped = p.mods[^1]
  let handler = ctx.errorPolicy(m)
  for d in m.decls(dkResources):
    if bareBuild(): cUnsupported("`resources` " & bareName())
    ctx.genCResourceTables(d)
  ctx.addActorMembers()
  let mains = ctx.genMains(m)
  ctx.enter(p.entry)
  ctx.askForEntry(m)
  ctx.startBody(Job(fn: FnEntry(home: p.entry)))
  let boot = ctx.genActorsBoot()
  let offered = ctx.genCLib(mangledOf)
  let binds = ctx.genCBinds()
  ctx.work()
  let entry = if lib != nil: offered & ctx.genLibInit(ctx.starting(handler) & boot & mains)
              else: ctx.genMain(m, mains, boot, handler)
  result.usesSys = p.usesSys
  result.usesStore = p.usesStore
  result.usesNet = p.usesNet
  result.usesTask = p.usesTask
  result.threads = p.usesTask and actorThreads()
  for lib in p.libs: result.libs.add lib
  for src in p.sources: result.sources.add src
  for src in p.shims: result.shims.add src
  result.text = p.fileText(base, binds & entry)
