# compiler/codegen/nim/nim_emit.nim
#
# Whole-module orchestration for the Nim backend: walk a module's decls by
# kind, calling genDecl on each, then stitch together imports/link flags/
# entry point into one Nim source file. The public entry point
# (`emitNim`) — imported by tuck.nim; genDecl (nim_decl.nim) and, below it,
# genExpr (nim_expr.nim) sit beneath this in the import order.
import std/[strutils, tables, sets]
import ../../[ast, resolution, ast_query, codegen_common, name_prefix, extern_bufs]
import ./nim_ctx, ./nim_decl

proc genDeclsOfKind*(ctx: var CodegenCtx, m: Module, kinds: set[DeclKind]): string =
  ## Emits every declaration of `m` whose kind is in `kinds`, in source order,
  ## one blank-line-separated chunk each.
  for d in m.decls:
    if d == nil or d.kind notin kinds: continue
    let code = ctx.genDecl(d)
    if code != "": result.add(code & "\n")

proc genDeclsExcept*(ctx: var CodegenCtx, m: Module, kinds: set[DeclKind]): string =
  ## Emits every declaration of `m` whose kind is NOT in `kinds` — the
  ## complement of `genDeclsOfKind`, used to print the rest after the types.
  for d in m.decls:
    if d == nil or d.kind in kinds: continue
    let code = ctx.genDecl(d)
    if code != "": result.add(code & "\n")

proc genRtExport*(m: Module): string =
  ## rt-implemented extern fns: importers reach them as <module>.<fn>, so the
  ## module re-exports the runtime that actually defines them. tuck_rt is the
  ## single facade — it re-exports tuck_async, so async externs (waitUntil,
  ## openSource, ...) resolve through this one export.
  for mem in m.externFns():
    if mem.externHeader == "": return "export tuck_rt\n"
  ""

proc genImplImports*(m: Module): string =
  ## `impl: nim "..."` — a header-less extern whose bodies live somewhere
  ## other than tuck_rt. Imported AND re-exported for the same reason tuck_rt
  ## is: importers reach these fns as <module>.<fn>. This is what lets the
  ## stdlib grow without editing the compiler's own runtime.
  ##
  ## Nim exports by MODULE NAME, not by path: `export std/strutils` is a
  ## syntax error, `export strutils` is what re-exports it.
  var seen: seq[string]
  for mem in m.externFns():
    if mem.externHeader != "": continue
    for (backend, module) in mem.externImpl:
      if backend != "nim" or module in seen: continue
      seen.add(module)
      result.add("import \"" & module & "\"\nexport " &
                 module.rsplit('/', 1)[^1] & "\n")

proc linkPragma*(lib: string): string =
  ## Vendored C source uses {.compile.}, which places the object WITH the rest
  ## so it links regardless of order — a static .a through {.passL.} does NOT
  ## work, because Nim emits passL flags ahead of the object files and an
  ## archive only contributes members resolving already-pending symbols.
  ## A path links verbatim; a bare name gets -l.
  ##
  ## In a kernel module (`tuckKernel`) the C file is the one place kernel
  ## headers are allowed, so the kernel's own build compiles it, beside the
  ## platform glue (kernel_target): Nim compiles the program, not it.
  if lib.endsWith(".c"):
    "when not defined(tuckKernel): {.compile: \"" & lib & "\".}\n"
  elif '/' in lib or lib.endsWith(".a") or lib.endsWith(".so"):
    "{.passL: \"" & lib & "\".}\n"
  else: "{.passL: \"-l" & lib & "\".}\n"

proc hiddenNames(imp: Decl): string =
  ## ` except tuckˑfnˑput` for the fns the import renames: their old names are
  ## not in scope, and Nim still reads them through the module's alias.
  if imp.importHidden.len == 0: return ""
  " except " & imp.importHidden.join(", ")

proc genModuleImports*(m: Module, realModules: ModuleMap): string =
  ## Each imported Tuck module is imported under its alias (`moduleAlias`), so
  ## no module name can meet a Nim type or module of the same name — `import
  ## seq` used to make the next `seq[...]` in the file "cannot instantiate the
  ## 'seq' module". Nim still merges the module's names into this scope; the
  ## alias is what a `module::fn` call is spelled through.
  var imported: seq[ModuleId]
  for d in m.decls:
    if d != nil and d.kind == dkImport and d.importTarget in realModules:
      imported.add d.importTarget
      result.add("import " & nameOf(d.importTarget) & " as " &
                 moduleAlias(d.importTarget) & hiddenNames(d) & "\n")
  # A module only a CLONE of another module's generic reaches (its body calls
  # `owner::name`, iface_generics.cloneReach): reachable qualified, with
  # none of its names merged into this module's scope (audit M14). Odin and
  # D import whatever a qualified name reaches already.
  for key in cloneReach.getOrDefault(nameOf(m.id)):
    let owner = knownModule(key[0 ..< key.find("::")])
    if owner notin realModules or owner in imported: continue
    imported.add owner
    result.add("from " & nameOf(owner) & " as " & moduleAlias(owner) &
               " import nil\n")

proc genOrderedDecls*(ctx: var CodegenCtx, m: Module): string =
  ## Nim needs decl-before-use; Tuck is order-independent. So: type
  ## declarations first, then everything else in source order — object type
  ## headers land in ctx.typeSection during that pass and join the type block.
  ##
  ## Interfaces come LAST in the type block: an interface variant names the
  ## object types it wraps, and those headers only reach typeSection during
  ## the body pass.
  var typePart = ctx.genDeclsOfKind(m, {dkType, dkFnSig})
  let body = ctx.genDeclsExcept(m, {dkType, dkFnSig, dkInterface})
  for ts in ctx.typeSection:
    typePart.add(ts & "\n\n")
  typePart.add(ctx.genDeclsOfKind(m, {dkInterface}))
  typePart & body

proc genLinkFlags*(m: Module): string =
  ## C-extern link flags. `{.passL.}` is a module pragma, so linking is
  ## settled in the emitted source — the driver needs no per-library plumbing.
  var seen: seq[string]
  for mem in m.externFns():
    let lib = mem.externLib
    if lib == "" or lib in seen: continue
    seen.add(lib)
    result.add(linkPragma(lib))

proc emitNim*(m: Module, res: Resolution,
              rtImport = "../compiler/tuck_rt",
              realModules = initOrderedTable[ModuleId, Module](),
              moduleName = "main",
              lineInfo = false, srcPath = ""): string =
  ## `res` is the semantic layer typechecking produced. Taking it as an
  ## argument is the point: this stage cannot run before the one that fills
  ## it, and now the signature says so instead of a comment on checkOrDie.
  ##
  ## `lineInfo` + `srcPath` are `--debug-lines`: every statement gets a
  ## `{.line: (srcPath, N).}` pragma so DWARF names the Tuck file, not the
  ## generated Nim. Off by default — emitted output stays byte-identical.
  var ctx = newCodegenCtx(m, realModules, moduleName, res, lineInfo, srcPath)
  let body = ctx.genOrderedDecls(m)
  # Nim resolves mutual type references only within ONE `type` block, and each
  # emit site writes its own — so `type A = {b: Seq[B]}` + `type B = {a: Seq[A]}`
  # (finite and legal, Seq is a handle) failed with `undeclared identifier`.
  # Odin and D resolve module-wide and never had this.
  # ponytail: one pragma instead of merging 11 emit sites into a single block;
  # do that if codeReordering ever bites.
  result = "{.experimental: \"codeReordering\".}\n"
  if moduleName == VariantsModule: result.add(variantsHeader(m, "#"))
  # QUOTED: an import is a path, and an unquoted one is parsed as Nim
  # expressions — a checkout under `my-projects/` imported `my - projects`,
  # and one under a directory starting with a digit read it as a number.
  # Every Nim build from such a checkout failed. Nim takes a string literal.
  result.add("import \"" & rtImport & "\"\n")
  if m.hasProbes: result.add("import \"" & rtImport[0 ..< rtImport.rfind('/')] & "/tuck_probe\"\n")
  if m.hasGuarded: result.add("import \"" & rtImport[0 ..< rtImport.rfind('/')] & "/tuck_region\"\n")
  result.add(genRtExport(m))
  result.add(genImplImports(m))
  result.add(genLinkFlags(m))
  result.add(genModuleImports(m, realModules))
  result.add("\n")
  # Ahead of the body: codeReordering handles TYPES but not mutually recursive
  # PROCS — see fnForwardDecls.
  result.add(ctx.sumEqForwardDecls(m))
  result.add(fnForwardDecls(m))
  result.add(body)
  result.add(genRegister(m))
