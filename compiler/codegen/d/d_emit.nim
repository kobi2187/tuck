# compiler/codegen/d/d_emit.nim
#
# Whole-module orchestration for the D backend: walk a module's decls by
# kind, calling genDDecl on each, then stitch together imports/link flags/
# entry point into one D source file. The public entry points
# (`emitD`/`emitDModule`) sit above genDDecl/genDExpr in the import order,
# same shape as nim_emit.nim / odin_emit.nim.
import std/[strutils, tables, sets]
import ../../[shape_pool, ast, resolution, ast_query, codegen_common, name_prefix]
import ../../concurrency   # --concurrency:stackless (#216)
from ../../ownership_elab import owning
import ./d_ctx, ./d_decl

proc emitDBody*(ctx: var DCodegenCtx, m: Module): tuple[body, mains: string] =
  ## Splits a module into its declarations (`body`) and its top-level
  ## statements (`mains`, which become the entry point's body), emitting each
  ## through the D backend.
  var body = ""
  var mainStmts: seq[string]
  for d in m.decls:
    if d != nil and d.kind == dkExpr:
      let oldIndent = ctx.indent
      ctx.indent = 1
      let stmtCode = ctx.genDStmt(d.expr)
      ctx.indent = oldIndent
      if stmtCode != "": mainStmts.add(stmtCode)
    else:
      let code = ctx.genDDecl(d)
      if code != "": body.add(code & "\n")
  let register = ctx.genDRegister(m)
  if register != "": body.add(register & "\n")
  (body, mainStmts.join(""))

const DShadowingModuleNames* = [
  "string", "wstring", "dstring", "size_t", "ptrdiff_t", "object",
  "alias", "byte", "ubyte", "short", "ushort", "int", "uint", "long",
  "ulong", "float", "double", "real", "bool", "char", "wchar", "dchar",
  "void", "cent", "ucent", "ifloat", "idouble", "ireal",
]
  ## Names that are a D type or keyword. A Tuck module may be called any of
  ## them — `alias` and `string` both turned up in the stdlib within an hour
  ## of each other.

proc dModuleName*(base: string): string =
  ## A D module name must be a valid identifier; example files are named
  ## like `01-data-flow`. Hyphens become underscores and a leading digit
  ## gets a prefix — the FILE keeps its own name (only imported modules
  ## need name==file, and those are mod_<name> which never start digital).
  ## A module named after a D TYPE shadows it for the whole file: a module
  ## named `string` emitted `module string;` and every `string` below it was
  ## "module `string` is used as a type". Same class as a Tuck module named
  ## `seq` shadowing Nim's own — see codegen_common.nimEntryStem. Only the
  ## ENTRY module needs the rename; a library module is emitted as
  ## `mod_<name>`, which cannot collide.
  result = base.replace("-", "_")
  if result.len > 0 and result[0] in {'0' .. '9'}: result = "_" & result
  if result in DShadowingModuleNames: result = "tuck_mod_" & result

proc usesSymbol*(code, sym: string): bool =
  ## Does the emitted text call or qualify `sym`? Both spellings, because a
  ## symbol may be invoked (`writeln(x)`) or reached through (`stderr.x`).
  (sym & "(") in code or (sym & ".") in code

proc dBootSequence*(ctx: DCodegenCtx, m: Module, real: ModuleMap, hasTasks: bool): string =
  ## What runs BEFORE main: the scheduler, then every actor as a daemon.
  ## An actor is a singleton service alive for the whole program, not
  ## something main spawns — but one with no messages has no drain to start
  ## (actorHasMessages), so it is skipped here exactly as it is skipped in
  ## genDActor.
  var daemons: seq[string]
  for d in m.decls:
    if runsActor(d):
      # The slot is KEPT: `Actor.waitUntil` names the actor at the call site,
      # so the emitted call needs a handle to hand the predicate to.
      daemons.add("    " & actorSlotName(d.name) &
                  " = rt." & actorStarter(d) & "(&drain_" & d.name &
                  actorStartName(d) & ");\n")
  # Another module's actors start themselves (A18): their drains and slots
  # live in that module.
  let bootMods = actorBootModules(m, real)
  for p in bootMods: daemons.add("    " & ctx.pkgQualifierD(p) & ActorsBootProc & "();\n")
  if not hasTasks and daemons.len == 0: return ""
  (if ctx.res.awaitsSignals(m, real): "    rt." & AwaitSignalsProc & "();\n" else: "") &
    "    rt.tuckAsyncInit();\n" &
    (if mainSpreads(ctx.res, hasTasks): "    rt.tuckSpreadMain();\n" else: "") &
    daemons.join("")

proc moduleImports(ctx: DCodegenCtx): seq[string] =
  ## One import per module the file reached through (`pkgQualifierD` records
  ## each), by the module's alias. The entry point's boot and register calls
  ## qualify through modules too, so it is written before this list is.
  for id in ctx.used.byName:
    result.add("import " & moduleAlias(id) & " = mod_" & moduleSlug(id) & ";")

proc templateAliasLines(ctx: DCodegenCtx): seq[string] =
  ## `alias X = mod.Template;` for each generic type of another module the file
  ## applied (A118: D deduces through an alias, not through the renamed import).
  for alias, target in ctx.used.templateAliases:
    result.add("alias " & alias & " = " & target & ";")

proc dImports*(ctx: DCodegenCtx, body, mains: string,
              inModuleDir = false): seq[string] =
  ## Only import what the emitted code references — same policy as the Odin
  ## backend (and D warns on unused imports under -w).
  let code = body & mains
  # The entry point always calls rt.tuckSetArgs, so an entry module always
  # needs the runtime; a library module only if its own body reached for it.
  if usesSymbol(code, "rt") or not inModuleDir:
    result.add("import rt = tuck_rt;")
  # C libraries bound by an extern block. `pragma(lib, "z")` is a SYSTEM
  # library — dmd turns it into -lz. An object file is not: dmd would emit
  # `-lcffi/point.o` and the linker would hunt for a library by that name
  # (verified). Objects go on the dmd command line instead, which the driver
  # builds — see tuck.nim's --dlang build step.
  for lib in ctx.cLibs:
    if not (lib.endsWith(".o") or lib.endsWith(".a") or "/" in lib):
      result.add("pragma(lib, \"" & lib & "\");")
  if usesSymbol(code, "volatileLoad") or usesSymbol(code, "volatileStore"):
    result.add("import core.volatile : volatileLoad, volatileStore;")
  var stdioSyms: seq[string]
  for sym in ["writeln", "stderr"]:
    if usesSymbol(code, sym): stdioSyms.add(sym)
  if stdioSyms.len > 0:
    result.add("import std.stdio : " & stdioSyms.join(", ") & ";")
  result.add(ctx.moduleImports())
  result.add(ctx.templateAliasLines())
  # `impl: d "..."` modules — a bare module name, unlike Nim's/Odin's own
  # relative-path imports, so tuck.nim's build step resolves it with an
  # extra dmd `-I` rather than anything rebased or copied here.
  for alias in ctx.implMods.keys:
    if usesSymbol(code, alias):
      result.add("import " & alias & ";")

proc slabReports(ctx: DCodegenCtx, m: Module): string =
  for s in reportedSlabs(m, ctx.realModules):
    result.add("    rt.tuckSlabReport(" & ctx.pkgQualifierD(s.origin) & s.name & ");\n")
  for s in allSlabs(m, ctx.realModules):
    result.add("    rt.tuckSlabRelease(" & ctx.pkgQualifierD(s.origin) & s.name & ");\n")

proc actorFieldReleases(ctx: DCodegenCtx, m: Module): string =
  ## Every actor's owned fields, handed back at exit under `-version=
  ## tuckTrack`, the way the slabs are: an actor is a daemon whose state lives
  ## until exit by design, and reported as a leak it hides the program's real
  ## ones. A `str` field that holds a literal is left alone by the free.
  for (home, d) in programActors(m, ctx.realModules):
    for f in d.actorFields:
      if ctx.res.owning(home, f.typ):
        result.add "        rt.tuckDrop(" & ctx.pkgQualifierD(home.id) & actorSingletonName(d.name) & "." &
                   f.name & ");\n"
  if result.len > 0: result = "    version (tuckTrack) {\n" & result & "    }\n"

proc resourceClosings(ctx: DCodegenCtx, m: Module): string =
  for r in resourcesToClose(m, ctx.realModules):
    result.add("    rt.shutdownResources(" & ctx.pkgQualifierD(r.origin) & resourceTableName(r.kind) & ");\n")

proc stacklessDrainD(hasTasks: bool): string =
  ## Stackless frames nobody awaited still run to their end (#216).
  if drainsFrames(hasTasks): "    rt.tuckSlRunAll();\n" else: ""

proc metalDEntry(ctx: DCodegenCtx, m: Module, mainFn: Decl, boot, mains: string,
                 hasTasks: bool): string =
  ## A board's entry (bare-metal roadmap Phase 8): startup's C `main`
  ## (board_build.entryGlue) calls this, and its value is QEMU's exit status.
  ## No argv, no leak report; `bind` lines enabled before main, as on Nim.
  let call = if mainFn == nil: ""
             elif mainFn.returnsValue: "    auto mainRc = " & mainFn.name & "();\n"
             else: "    " & mainFn.name & "();\n"
  let rc = if mainFn != nil and mainFn.returnsValue: "cast(int) mainRc" else: "0"
  "extern (C) int tuck_main() {\n" & boot & mains &
    "    rt.tuckBindInit();\n" & call & stacklessDrainD(hasTasks) &
    (if programRunsActors(m, ctx.realModules): "    rt.tuckDrainActors();\n" else: "") &
    "    return " & rc & ";\n}\n"

proc genDEntryPoint*(ctx: DCodegenCtx, m: Module, mains: string, lib = false): string =
  ## Tuck's `fn main` is a plain fn; D's entry point calls it. A
  ## value-returning `fn main` IS the process exit code — D's `int main`
  ## says exactly that natively (the Nim backend needs quit(), Odin
  ## os.exit(); this is the identical-construct rule paying off).
  let hasTasks = programHasTasks(m, ctx.realModules)
  let mainFn = mainDecl(m)
  if mainFn == nil and mains == "" and not lib: return ""
  # The command line reaches std/sys through the runtime, which cannot read
  # it for itself in D (no global argv the way Nim's os module has one), so
  # the entry point hands it over. Emitted always: whether a program calls
  # argCount is not knowable from the entry point alone, and the call is
  # one assignment.
  let seedArgs = "    rt.tuckSetArgs(args);\n"
  # A program with tasks boots the scheduler before main and drives it
  # after, so anything main spawned and did not await still runs to
  # completion. Mirrors tuck.nim's Nim entry and the Odin one.
  # Handlers declared for another module's registry are handed over before
  # anything can raise: each such module's own, then this module's.
  var register = ""
  for p in registerModules(m, ctx.realModules):
    register.add("    " & ctx.pkgQualifierD(p) & RegisterProc & "();\n")
  if registersAnything(m): register.add("    " & RegisterProc & "();\n")
  let boot = register & dBootSequence(ctx, m, ctx.realModules, hasTasks)
  # A library has no main: `tuck_<m>_init` (compiler/lib_d.nim) runs this.
  if lib: return "private void tuckLibBegin() {\n" & boot & mains & "}\n"
  # Drive the loop only when TASKS exist. Actors are daemons whose drain
  # loops never finish, so running the scheduler for them after main would
  # spin forever — main owns the lifecycle and ends the program itself.
  let drive = stacklessDrainD(hasTasks) &
    (if hasTasks: "    rt.tuckRun();\n" else: "") &
    # Wait for every actor to empty its mailbox before exiting: an actor thread
    # is detached, so without this a `send` races the process teardown and a
    # fire-and-forget message can be lost.
    (if programRunsActors(m, ctx.realModules): "    rt.tuckDrainActors();\n" else: "") &
    # §7.4's close-all, after the loop is driven so anything a task acquired
    # is still registered when the tables close. In the entry point rather
    # than a `static ~this()` module destructor, so the three backends put it
    # in one place — Odin cannot use a finalizer at all (os.exit is _exit).
    ctx.resourceClosings(m) &
    # The slab proposal's exit report (Q3): cells never freed, per slab.
    ctx.slabReports(m) &
    # ...and every actor's state, after the drain above left them idle.
    ctx.actorFieldReleases(m)
  if metalBuild: return metalDEntry(ctx, m, mainFn, boot, mains, hasTasks)
  let head = "(string[] args) {\n" & seedArgs & boot & "    rt.tuckLeakMark();\n" & mains
  if mainFn != nil and mainFn.returnsValue:
    # The exit code is main's result, but tasks still get to finish first.
    result = "int main" & head &
             "    auto mainRc = " & mainFn.name & "();\n" & drive &
             "    return rt.tuckLeakCheck(cast(int) mainRc);\n}\n"
  elif mainFn != nil:
    result = "int main" & head & "    " & mainFn.name & "();\n" & drive &
             "    return rt.tuckLeakCheck(0);\n}\n"
  else:
    result = "void main" & head & drive & "}\n"

proc emitDShapes*(pool: ShapePool): string =
  ## The generated module holding the program's record shapes (ShapesModule),
  ## or "" when no module asked for one.
  if pool == nil or pool.defs.len == 0: return ""
  result = "module mod_" & pool.module & ";\n\n"
  for _, def in pool.defs: result.add(def & "\n\n")

proc emitDModule*(name: string, m: Module, res: Resolution,
                  realModules = initOrderedTable[ModuleId, Module](),
                  shapes: ShapePool = nil): string =
  ## A library module (import target): file mod_<name>.d, module mod_<name>.
  ## The import alias at the use site keeps the Tuck name, so calls read
  ## `console.printLine` — and the mod_ prefix keeps a Tuck module called
  ## `std` or `core` from colliding with D's own top-level packages.
  let alias = name.replace("-", "_")
  var ctx = newDCtx(m, realModules, name, res, modPrefix = alias & "_",
                    shapes = shapes)
  var (body, _) = ctx.emitDBody(m)
  if hasRunningActors(m): body.add(ctx.genDActorsBoot(m) & "\n")
  result = "module mod_" & alias & ";\n\n"
  if name == VariantsModule: result.add(variantsHeader(m, "//"))
  let imports = ctx.dImports(body, "", inModuleDir = true)
  if imports.len > 0:
    result.add(imports.join("\n") & "\n\n")
  for h in ctx.hoisted:
    result.add(h & "\n\n")
  result.add(body)

proc emitD*(m: Module, res: Resolution,
            realModules = initOrderedTable[ModuleId, Module](),
            moduleName = "main", shapes: ShapePool = nil, lib = false): string =
  ## The entry module: declarations, then D's own `main` calling tuck_main.
  ## `res` is the semantic layer typechecking produced. Taking it as an
  ## argument is the point: this stage cannot run before the one that fills
  ## it, and now the signature says so instead of a comment on checkOrDie.
  var ctx = newDCtx(m, realModules, moduleName, res, shapes = shapes)
  let (body, mains) = ctx.emitDBody(m)
  result = "module " & dModuleName(moduleName) & ";\n\n"
  # The entry point qualifies through modules too (boot, register, slabs), so
  # it is written before the import list that names them.
  let entry = ctx.genDEntryPoint(m, mains, lib)
  let imports = ctx.dImports(body, mains)
  if imports.len > 0:
    result.add(imports.join("\n") & "\n\n")
  for h in ctx.hoisted:
    result.add(h & "\n\n")
  result.add(body)
  result.add(entry)
