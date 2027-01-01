# compiler/codegen/odin/odin_emit.nim
#
# Whole-module orchestration for the Odin backend: walk a module's decls by
# kind, calling genOdinDecl on each, then stitch together imports/link
# flags/entry point into one Odin source file. The public entry points
# (`emitOdin`/`emitOdinModule`) sit above genOdinDecl/genOdinExpr in the
# import order, same shape as nim_emit.nim for the Nim backend.
import std/[strutils, tables, algorithm]
import ../../[shape_pool, ast, ast_ops, resolution, ast_query, codegen_common, name_prefix]
from ../../ownership_elab import owning
import ../../concurrency   # --concurrency:stackless (#216)
import ./odin_ctx, ./odin_util

# Odin refuses a compound literal for a `[dynamic]T` unless the file opts in:
# "Compound literals of dynamic types are disabled by default". Tuck's `Seq[T]`
# IS `[dynamic]T`, so `{items: [3, 4]} Bag` — a Seq literal in any record
# field — did not compile on this backend at all. The corpus never caught it
# because no example builds a Seq inside a record. The directive must lead the
# file, before `package`.
# `using-stmt`: a stackless stage (#216) opens with `using tuckF`, so the
# frame's fields read by their own names (odin_stages.nim). Only a
# stackless build says so, which keeps every stackful file byte-identical.
proc odinFeatures(): string =
  if concurrencyMode == cmStackless: "#+feature dynamic-literals using-stmt\n"
  else: "#+feature dynamic-literals\n"

proc trimFeatures*(file: string): string =
  ## A file with no frame needs no `using-stmt`: dropped, so a program with
  ## no task reads the same under either mode.
  if "using tuckF" in file: file
  else: file.replace("#+feature dynamic-literals using-stmt\n", "#+feature dynamic-literals\n")

import ./odin_decl

proc declaresSlab(m: Module): bool =
  for d in m.decls:
    if d != nil and d.kind == dkSlab and d.slabKind == "": return true

proc emitBody*(ctx: var OdinCodegenCtx, m: Module): tuple[types, mains: string] =
  ## Splits a module into its declarations and its top-level statements (the
  ## entry point's body), emitting each. The first element is every decl, not
  ## only types, despite its name.
  var body = ""
  var mainStmts: seq[string]
  for d in m.decls:
    if d != nil and d.kind == dkExpr:
      let oldIndent = ctx.indent
      ctx.indent = 2
      var stmtCode = ctx.genOdinExpr(d.expr)
      ctx.indent = oldIndent
      if stmtCode != "":
        if d.expr != nil and d.expr.kind in {exkIf, exkFor, exkWhile, exkBlock}:
          mainStmts.add(stmtCode)
        else:
          mainStmts.add("        " & stmtCode & ";")
    else:
      let code = ctx.genOdinDecl(d)
      if code != "":
        body.add(code & "\n")
  if declaresSlab(m): body.add(ctx.genOdinSlabsRelease(m) & "\n")
  let register = ctx.genOdinRegister(m)
  if register != "": body.add(register & "\n")
  (body, mainStmts.join("\n"))

proc runtimeUsers*(m: Module, actorNames: var seq[string],
                  hasTasks: var bool) =
  ## Which declarations make the program need the scheduler.
  for d in m.decls:
    if d == nil: continue
    # actorHasMessages, not `is an actor`: one with no handlers has no drain
    # to start, exactly as genOdinActor declines to emit one (#61).
    if runsActor(d): actorNames.add(d.name)
    elif d.kind == dkTask: hasTasks = true

proc moduleImports(ctx: OdinCodegenCtx, dirPrefix: string): seq[string] =
  ## One import per module the package reached through (`pkgQualifier` records
  ## each), by the module's alias. Odin rejects an import nothing uses, and
  ## this list cannot hold one: it is the set of qualifiers actually written.
  for id in ctx.used.byName:
    result.add("import " & moduleAlias(id) & " \"" & dirPrefix & "mod_" &
               moduleSlug(id) & "\"")

proc emitOdinShapes*(pool: ShapePool): string =
  ## The generated module holding the program's record shapes (ShapesModule),
  ## or "" when no module asked for one.
  if pool == nil or pool.defs.len == 0: return ""
  result = "#+feature dynamic-literals\n" & "package tuck_" & pool.module & "\n\n"   # no frames here
  for _, def in pool.defs: result.add(def & "\n\n")

proc emitOdinModule*(name: string, m: Module, res: Resolution,
                     realModules = initOrderedTable[ModuleId, Module](),
                     shapes: ShapePool = nil): string =
  ## An imported Tuck module as its own Odin package (`package tuck_<name>`,
  ## in `mod_<name>/`): only the imports its body actually references, then the
  ## hoisted types, then its declarations. No entry point.
  let pkg = name.replace("-", "_")
  var ctx = newOdinCtx(m, realModules, name, res, modPrefix = pkg & "_",
                       shapes = shapes)
  var (body, _) = ctx.emitBody(m)
  if hasRunningActors(m): body.add(ctx.genOdinActorsBoot(m) & "\n")
  # Odin package names are GLOBAL, not scoped to their directory, so a Tuck
  # module called `io` or `os` would collide with core:io / core:os. The
  # emitted package carries a tuck_ prefix; the import alias at the use site
  # keeps the Tuck name, so qualified calls still read as `io.printLine`.
  var res = odinFeatures() & "package tuck_" & pkg & "\n\n"
  if name == VariantsModule: res.add(variantsHeader(m, "//"))
  # This file lives in mod_<pkg>/, so siblings are one level up.
  var imports: seq[string]
  if "fmt.println(" in body: imports.add("import \"core:fmt\"")
  if "intrinsics.volatile_" in body: imports.add("import \"base:intrinsics\"")
  if "rt." in body: imports.add("import rt \"../tuckrt\"")
  imports.add(ctx.moduleImports("../"))
  # C libraries bound by extern blocks. `foreign import` is only legal at
  # package top level, so the emitter collects the names during emitBody and
  # declares them here — this is what makes the binding link.
  for alias, spec in ctx.foreignLibs:
    imports.add("foreign import " & alias & " \"" & odinLibSpec(spec) & "\"")
  # `impl: odin "..."` packages — the forwarders emitted above call <alias>.<fn>
  for alias, spec in ctx.implMods:
    imports.add("import " & alias & " \"" & spec & "\"")
  if imports.len > 0:
    res.add(imports.join("\n") & "\n\n")
  for h in ctx.hoisted:
    res.add(h & "\n\n")
  res.add(body)
  res

proc shouldImportFmt(body, mains: string): bool =
  ## Check if fmt import is needed.
  "fmt.println(" in body or "fmt.println(" in mains

proc shouldImportOs(m: Module, body: string): bool =
  ## Check if os import is needed.
  if metalBuild: return "os.exit(" in body   # a board's entry returns its status
  let mainFn = mainDecl(m)
  (mainFn != nil and mainFn.returnsValue) or "os.exit(" in body

proc slabPackages(m: Module, real: ModuleMap): seq[ModuleId] =
  ## The modules declaring slabs, "" for the entry module's own. The entry
  ## point reports their slabs and calls each one's `tuckSlabsRelease`, so it
  ## imports each — and `rt` — though its body may name neither.
  if declaresSlab(m): result.add NoModule
  var imported: seq[ModuleId]
  for id, other in real:
    if other.id != m.id and declaresSlab(other): imported.add id
  imported.sort(cmpByName)
  result.add imported

proc shouldImportRt(m: Module, body, mains: string): bool =
  ## Check if runtime import is needed.
  var actorNames: seq[string]
  var hasTasks = false
  runtimeUsers(m, actorNames, hasTasks)
  actorNames.len > 0 or hasTasks or "rt." in body or "rt." in mains

proc allocates(m: Module): bool =
  ## The program builds containers, copies or frees values of its own: a
  ## list, an append, a copy or a drop is in its tree. Such a program is
  ## tracked under TUCK_TRACK even when it calls nothing in the runtime:
  ## `b.items = [2, 3]` leaks the `[1]` it overwrote all the same, and the
  ## tracker is the runtime's (A41 was invisible to it).
  for e in m.bodies:
    for n in e.nodes:
      if n.kind in {exkList, exkAppend, exkCopy, exkDrop} or
         n.kind == exkAssign and n.dropsOld: return true
  false

proc tracksAllocations(m: Module, body, mains: string): bool =
  ## Does the entry point install the allocation tracker? Whenever the
  ## program uses the runtime or allocates at all. The header imports the
  ## runtime under the same condition, and the tracker line uses it.
  shouldImportRt(m, body, mains) or allocates(m)

proc odinImports*(ctx: OdinCodegenCtx, m: Module, body, mains: string,
                 realModules: ModuleMap): seq[string] =
  ## Only import what the emitted body actually uses — Odin rejects unused
  ## imports, so an unconditional header would fail to compile on any program
  ## that happens not to touch the runtime.
  ##
  ## The runtime boot emits rt.* calls of its own, so the decision reads the
  ## DECLARATIONS too, not just the already-emitted body.
  if shouldImportFmt(body, mains):
    result.add("import \"core:fmt\"")
  if shouldImportOs(m, body):
    result.add("import \"core:os\"")
  if "intrinsics.volatile_" in body:
    result.add("import \"base:intrinsics\"")
  # The entry point's slab reports and releases name the runtime and each
  # slab's package, though the body may name neither (genEntryPoint).
  let slabPkgs = slabPackages(m, realModules)
  let bootPkgs = actorBootModules(m, realModules) & registerModules(m, realModules)
  if tracksAllocations(m, body, mains) or slabPkgs.len > 0 or bootPkgs.len > 0 or
     metalBuild:                    # a board's entry starts with the runtime's context
    result.add("import rt \"./tuckrt\"")
  # Imported Tuck modules are sibling packages (mod_<name>/), referenced
  # qualified as `<name>.fn` — import each one the body actually calls. The
  # alias keeps the Tuck name even when it shadows an Odin core package (a
  # module called `io` is fine as long as core:io isn't also imported).
  result.add(ctx.moduleImports("./"))
  # C libraries bound by extern blocks — see emitOdinModule for why these are
  # hoisted here rather than emitted beside the `foreign` block.
  for alias, spec in ctx.foreignLibs:
    result.add("foreign import " & alias & " \"" & odinLibSpec(spec) & "\"")
  # `impl: odin "..."` packages — the forwarders emitted call <alias>.<fn>
  for alias, spec in ctx.implMods:
    result.add("import " & alias & " \"" & spec & "\"")

proc actorInitLines(ctx: OdinCodegenCtx): string =
  ## Actor field initialisers (#87). The entry point runs them AFTER the
  ## allocator is installed — what they allocate is freed through it — and
  ## before any drain can read them. Not an `@(init)` proc: Odin makes those
  ## contextless.
  for s in ctx.actorInits: result.add("\t" & s & "\n")

proc actorFieldReleases(ctx: OdinCodegenCtx, m: Module): string =
  ## Every actor's heap fields, handed back at exit under TUCK_TRACK the way
  ## the slabs are: an actor is a daemon whose state lives until exit by
  ## design, and reported as a leak it hid the program's real ones (every
  ## shard of world_server "leaked" its three Seqs). A text no code replaces
  ## stays: it is the literal it was declared with, and freeing that is a bad
  ## free (ownership_write.ownInitials copies every other).
  for (home, d) in programActors(m, ctx.realModules):
    let owner = ctx.pkgQualifier(home.id) & actorSingletonName(d.name)
    for f in d.actorFields:
      if ctx.res.owning(home, f.typ) and (f.default == nil or f.default.kind != exkLit):
        result.add "		rt.tuckDrop(" & owner & "." & f.name & ")\n"

proc exitLines(ctx: OdinCodegenCtx, m: Module, tracks: bool): string =
  ## What the entry point runs after main and the drain, before `os.exit`
  ## (`_exit`, which runs no defers and no finalizers): the resource tables
  ## closed, the slabs reported and handed back, the actors' state handed
  ## back, and the allocation report — in that order, and each by hand.
  # §7.4's close-all, AFTER the loop is driven so anything a task acquired is
  # still registered when the tables close, and BEFORE os.exit — which is
  # `_exit` and runs no finalizer, so an `@(fini)` hook would never fire. The
  # entry point already owns the lifecycle (it boots the scheduler); this is
  # the other end of it.
  for r in resourcesToClose(m, ctx.realModules):
    result.add("\trt.shutdownResources(&" & ctx.pkgQualifier(r.origin) & resourceTableName(r.kind) & ")\n")
  # The slab proposal's exit report (Q3): cells never freed, per slab.
  for s in reportedSlabs(m, ctx.realModules):
    result.add("\trt.tuckSlabReport(&" & ctx.pkgQualifier(s.origin) & s.name & ")\n")
  # The allocation report, EXPLICITLY and last. `os.exit` below is `_exit`:
  # it runs no defers and no finalizers, which is the same reason the
  # resource registry closes its tables by hand right above. The exit lives
  # INSIDE tuckTrackCheck so this line need not mention `os`, which the
  # header may not have imported. With tracking off it is a no-op call.
  # Every slab's values and storage go back before the allocation report (a
  # no-op unless TUCK_TRACK), so it names what the program leaked rather
  # than the slabs, which live until exit by design.
  for p in slabPackages(m, ctx.realModules):
    result.add("\t" & ctx.pkgQualifier(p) & SlabsReleaseProc & "()\n")
  # ...and every actor's state, after the drain above left them idle.
  let fieldDrops = ctx.actorFieldReleases(m)
  if tracks and fieldDrops.len > 0:
    result.add("\twhen rt.TUCK_TRACK {\n" & fieldDrops & "\t}\n")
  if tracks: result.add("\trt.tuckTrackCheck()\n")

proc bootLines(ctx: OdinCodegenCtx, m: Module, actorNames: seq[string], hasTasks: bool,
               bootPkgs: seq[ModuleId]): string =
  ## The runtime boot the entry point runs before main: the scheduler, then
  ## this module's actors, then every other module's own (A18).
  if actorNames.len == 0 and not hasTasks and bootPkgs.len == 0: return ""
  if ctx.res.awaitsSignals(m, ctx.realModules): result = "\trt." & AwaitSignalsProc & "()\n"
  result.add "\trt.tuckAsyncInit()\n"
  if mainSpreads(ctx.res, hasTasks): result.add "\trt.tuckSpreadMain()\n"
  # The slot is KEPT: `Actor.waitUntil` names the actor at the call site, so
  # the emitted call needs a handle to hand the predicate to.
  for a in actorNames:
    let d = ctx.module.findDecl(dkActor, a)
    result.add("\t" & actorSlotName(a) & " = rt." & actorStarter(d) &
               "(drain_" & a & actorStartName(d) & ")\n")
  # Another module's actors start themselves: their drains and slots live in
  # that package.
  for p in bootPkgs:
    result.add("\t" & ctx.pkgQualifier(p) & ActorsBootProc & "()\n")

proc stacklessDrainOdin(hasTasks: bool): string =
  ## Stackless frames nobody awaited still run to their end (#216).
  if drainsFrames(hasTasks): "\trt.tuckSlRunAll()\n" else: ""

proc metalEntryHead(): string =
  ## A board's entry (bare-metal roadmap Phase 8): the board's startup calls C
  ## `main` (board_build.entryGlue), which calls this; its value is the QEMU
  ## exit status. A C-convention proc has no context, so it starts with the
  ## metal runtime's (its allocator is picolibc's heap).
  "@(export, link_name = \"tuck_main\")\n" &
    "tuck_main :: proc \"c\" () -> i32 {\n" &
    "\tcontext = rt.tuckMetalContext()\n"

proc metalBindInit(): string =
  ## On a board, `bind` sets each line's priority and enables it once the
  ## actors are running and before main (as the Nim entry's tuckBindInit).
  if metalBuild: "\trt.tuckBindInit()\n" else: ""

proc entryTail(ctx: OdinCodegenCtx, m: Module, tracks, mainReturns: bool): string =
  ## The end of the entry: a board's returns main's status to startup; a
  ## hosted one closes up and exits with it.
  if metalBuild:
    return (if mainReturns: "\treturn i32(mainRc)\n}\n" else: "\treturn 0\n}\n")
  result = ctx.exitLines(m, tracks)
  if mainReturns: result.add("\tos.exit(mainRc)\n")
  result.add("}\n")

proc entryHead(lib: bool): string =
  if metalBuild: metalEntryHead()
  elif lib: "tuckLibBegin :: proc() {\n"
  else: "main :: proc() {\n"

proc runMain(m: Module, mainReturns: bool): string =
  ## A value-returning `fn main` IS the process exit code (mirrors tuck.nim).
  let mainFn = mainDecl(m)
  if mainFn == nil: return ""
  (if mainReturns: "\tmainRc := " else: "\t") & mainFn.name & "()\n"

proc genEntryPoint*(ctx: OdinCodegenCtx, m: Module, body, mains: string, lib = false): string =
  ## Tuck's `fn main` is a plain proc; Odin's entry point calls it. Static
  ## asserts fold into the same entry (Odin has #assert for compile-time, but
  ## these are runtime-checked, as on the other backends).
  ##
  ## Runtime boot mirrors the Nim entry (tuck.nim): init the scheduler and
  ## reactor, start every actor's drain coroutine, run main, then drive the
  ## loop so spawned tasks and actors get to finish.
  ## A library has no main: `tuck_<m>_init` (compiler/lib_odin.nim) runs the
  ## same up to there.
  result = entryHead(lib)
  # Allocation tracking, for a program that uses the runtime or allocates.
  #
  # Odin rejects an unused import, so the header carries `rt` only when the
  # body needed it — and emitting these two lines unconditionally forced that
  # dependency on every program, breaking 107 assertions over programs that
  # touch no runtime at all. A program that allocates needs it, though, with
  # or without a runtime call: a Seq literal it overwrites leaks all the
  # same, and was untracked until 2026-10-05 (A41, found by rule V).
  #
  # The SAME condition as the header's `import rt`. This read the entry text
  # alone, so a program whose runtime calls all sit in its fns — every
  # `tuckSeqCopy` in a body, every twin — imported the runtime and was never
  # tracked: `-define:TUCK_TRACK=true` reported nothing, leak or bad free.
  let tracks = tracksAllocations(m, body, mains) or
               slabPackages(m, ctx.realModules).len > 0
  if tracks:
    result.add("\tcontext.allocator = rt.tuckTrackAllocator()\n")
  for a in ctx.staticAsserts:
    result.add("\tassert(" & a & ")\n")
  result.add(actorInitLines(ctx))
  # Handlers declared for another module's registry are handed over before
  # anything can raise: each such module's own, then this module's.
  for p in registerModules(m, ctx.realModules):
    result.add("\t" & ctx.pkgQualifier(p) & RegisterProc & "()\n")
  if registersAnything(m): result.add("\t" & RegisterProc & "()\n")
  var actorNames: seq[string]
  var localTasks = false
  runtimeUsers(m, actorNames, localTasks)
  let hasTasks = programHasTasks(m, ctx.realModules)
  let bootPkgs = actorBootModules(m, ctx.realModules)
  result.add(ctx.bootLines(m, actorNames, hasTasks, bootPkgs))
  if mains != "": result.add(mains & "\n")
  if lib: return result & "}\n"
  let mainFn = mainDecl(m)
  let mainReturns = mainFn != nil and mainFn.returnsValue
  result.add(metalBindInit())
  result.add(runMain(m, mainReturns))
  # Drive the loop only when TASKS exist. Actors are daemons whose drain loops
  # never finish, so running the scheduler for them would spin forever —
  # tuck.nim gates on hasTasks for exactly this reason.
  result.add(stacklessDrainOdin(hasTasks))
  if hasTasks: result.add("\trt.tuckRun()\n")
  # Wait for every actor to empty its mailbox before exiting: an actor thread
  # is detached, so without this a `send` races the process teardown.
  if actorNames.len > 0 or bootPkgs.len > 0:
    result.add("\trt.tuckDrainActors()\n")
  result.add(ctx.entryTail(m, tracks, mainReturns))

# Odin errors on unused imports, so the header is assembled from what the
# body actually referenced rather than emitted wholesale.
proc odinPackage(): string = odinFeatures() & "package main\n\n"

proc emitOdin*(m: Module, res: Resolution,
               realModules = initOrderedTable[ModuleId, Module](),
               moduleName = "main", shapes: ShapePool = nil, lib = false): string =
  ## `res` is the semantic layer typechecking produced. Taking it as an
  ## argument is the point: this stage cannot run before the one that fills
  ## it, and now the signature says so instead of a comment on checkOrDie.
  # No provenance rebuild here any more. It was justified by summaries being
  # keyed by fn name alone, so a later module's marking overwrote an earlier
  # one's; they are keyed by module now (analysis_provenance.summaries), and
  # everything the emitter needs was decided in backend_prepare.
  var ctx = newOdinCtx(m, realModules, moduleName, res, shapes = shapes)
  let (body, mains) = ctx.emitBody(m)
  result = odinPackage()
  # The entry point reaches through modules too (boot, register, slab release),
  # so it is written before the header that imports them.
  let entry = ctx.genEntryPoint(m, body, mains, lib)
  let imports = ctx.odinImports(m, body, mains, realModules)
  if imports.len > 0:
    result.add(imports.join("\n") & "\n\n")
  for h in ctx.hoisted:
    result.add(h & "\n\n")
  result.add(body)
  result.add(entry)
