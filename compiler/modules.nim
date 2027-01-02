# compiler/modules.nim — import-closure loading with a msgpack AST cache.
#
# STAGE 3 OF THE PIPELINE — find the rest of the program.
#
# `import time` means the compiler now needs std/time.tuck too, and whatever
# THAT imports, and so on. This file walks the import graph and loads the whole
# closure before any checking starts, because you cannot typecheck a call to
# something you have not read yet.
#
# THE IDEA WORTH STEALING: checking a program does not need the full BODIES of
# its imports — only their SIGNATURES, the names and types of what they export.
# So a signature index is kept on disk, and `tuck check` loads signatures
# instead of re-parsing entire files. `tuck build` asks for real bodies,
# because now it genuinely has to emit code for them. Same walk, two depths,
# and the cheap one is what you run on every keystroke.
#
# `import http` in foo.tuck loads http.tuck from foo's directory. Imported
# modules are cached as serialized msgpack next to their source
# (<dir>/.tuck-cache/<name>.bin) keyed by compiler build stamp + source hash,
# so unchanged modules skip lex+parse on later compiles (incremental
# compilation groundwork). The cache is best-effort: any mismatch or damage
# falls back to a fresh parse.
#
# ---------------------------------------------------------------------------
# TWO CACHES, DOING DIFFERENT JOBS
#
# 1. THE AST CACHE (.tuck-cache/<name>.bin) — skips lex+parse.
#    A whole parsed Module, msgpack-serialized, keyed on compiler build stamp
#    + source hash. Deserializing beats re-parsing, and the key means a
#    recompiled compiler or an edited source invalidates it automatically.
#    Saves the ~43% of compile time that lexing and parsing cost.
#
# 2. THE SIGNATURE INDEX (.tuck-cache/index.bin) — skips the imports entirely.
#    This is the bigger win by far. Checking a module needs its imports'
#    SIGNATURES — exported names, their params and return types — not their
#    bodies. The index stores just that, so `tuck check` never walks the
#    interior of an imported module at all: no typechecking it, no effect
#    verification, no lowering.
#
# The asymmetry is deliberate. `tuck check` runs on every save and asks for
# signatures. `tuck build` runs when you actually want a binary and asks for
# bodies, because now it has to emit code for them. Same loader, two depths.
#
# WHY THIS BEATS OPTIMIZING THE PASSES. Per-phase tuning is worth a few percent
# (measured: no single phase exceeded ~30% of the total).
# Not loading the import closure at all is worth however large that closure
# is — unbounded, and it grows with the project rather than the file. The
# fastest pass is the one that does not run.
#
# CORRECTNESS OVER SPEED, ALWAYS. Every cache here is best-effort: a stamp
# mismatch, a hash mismatch, a truncated or unreadable file all fall back to a
# fresh parse rather than trusting stale data. A cache that can serve a wrong
# answer is worse than no cache, because the failure surfaces later as a
# baffling type error in code the user did not touch.
# ---------------------------------------------------------------------------
import os, strutils, hashes, sets, tables, times, algorithm, sequtils
import msgpack4nim
import ast, parser, rewrite
import generic_actors   # generic actors expand BEFORE the checker sees them
import ast_query   # exportedNames — one definition, shared with the checker
import ../lexer

type
  ModuleError* = object of ValueError
    ## A module could not be found or the imports form a cycle. Reported by the
    ## driver as a plain message naming the path.

  LoadedModule* = object
    ## One module of the program: its name (the file's base name, which is what
    ## `import` and `mod::` use), its absolute path, and its parsed tree.
    name*: string   # module name = file base name
    path*: string   # absolute source path
    m*: Module

  CacheEntry = object
    ## What `.tuck-cache/<name>.bin` holds: the compiler build and source hash
    ## it was made from, and the rewritten tree. Either mismatch means reparse.
    stamp: string
    srcHash: string
    m: Module

# New compiler build invalidates every cache (AST layout may have changed).
const buildStamp = CompileDate & " " & CompileTime

proc id*(lm: LoadedModule): ModuleId =
  ## The module's identity, numbered on first sight (module_ids).
  moduleId(lm.name)

proc lexSource*(source: string): seq[Token] =
  ## Text to tokens. Raises SyntaxError on a malformed source.
  var lex = Lexer(source: source, position: 0, line: 1, column: 1,
                  indentStack: @[0])
  while true:
    let t = lex.nextToken()
    result.add(t)
    if t.kind == tkEOF: break

proc parseSource*(source: string): Module =
  ## Text to AST — the whole front end. Raises SyntaxError on a malformed
  ## source, from either stage.
  ##
  ## THE single front-end entry point. It used to be three: this file's
  ## parseTuckFile plus a lexTokens/parseSource pair in tuck.nim, each with
  ## its own copy of the lex-then-parse loop. Only one of them was wrapped
  ## when the front end started raising, so `tuck ch` on a bad character
  ## printed an unhandled-exception traceback instead of a diagnostic.
  ##
  ## Being the single entry point is also why the rewrite pass hooks here:
  ## every module reaches the checker normalized, however it was loaded. The
  ## msgpack cache therefore stores already-rewritten trees, which is safe
  ## because buildStamp keys on the compiler's own build time — see rewrite.nim.
  var p = Parser(source: source, tokens: lexSource(source), cursor: 0)
  result = p.parseModule()
  try:
    rewriteModule(result)
  except SyntaxError as err:
    # rewrite has the position but not the text; the caret needs the line.
    if err.context.len == 0: err.context = getLineContext(source, err.line)
    raise
  # Before ANY later stage: a generic actor becomes one ordinary actor per
  # instantiation, so typechecking, mangling and all three backends see nothing
  # but plain actors and never learn that generic actors exist (#18).
  expandGenericActors(result)
  # THE FRONT END ENDS WITH EVERY NODE NUMBERED. The rewrite mints nodes (a
  # dot-call's payload record, `5.ms` -> `{value: 5} ms`) after the parser
  # numbered the tree; the checker used to give them ids lazily on first
  # touch, which left them keyless for anything that looked earlier.
  # pipeline.assertTreeIds("load") holds this.
  fillIds(result)

proc parseTuckFile*(path: string): Module =
  ## Parse one file, naming it in any rejection. The lexer and parser see only
  ## a string, so the path is added here — the layer that opened the file.
  try:
    parseSource(readFile(path))
  except SyntaxError as err:
    err.msg = path & ": " & err.msg
    raise

proc cachePathFor(path: string): string =
  ## Where the AST cache for source `path` lives: `.tuck-cache/<name>.bin`
  ## beside it.
  path.parentDir / ".tuck-cache" / extractFilename(path).changeFileExt("bin")

proc loadModuleCached(path: string): Module =
  ## Parses `path`, or restores it from the AST cache when the cache was
  ## written by this compiler build from identical source. Restored ids are
  ## renumbered into this run's id space; a damaged cache is just reparsed.
  let source = readFile(path)
  let srcHash = $hash(source)
  let cp = cachePathFor(path)
  if fileExists(cp):
    try:
      var entry: CacheEntry
      unpack(readFile(cp), entry)
      if entry.stamp == buildStamp and entry.srcHash == srcHash:
        # A cached module carries the ids it had when it was written, which
        # would collide with the ids handed out this run. Renumber into the
        # current program's space.
        result = entry.m
        clearIds(result)
        assignIds(result)
        return result
    except CatchableError, Defect:
      # msgpack raises Defects (ObjectConversionDefect) on layout changes,
      # which the stamp check never gets to see — treat both as stale
      discard  # stale or damaged cache: reparse below
  result = parseTuckFile(path)
  try:
    createDir(cp.parentDir)
    writeFile(cp, pack(CacheEntry(stamp: buildStamp, srcHash: srcHash, m: result)))
  except CatchableError:
    discard  # cache write is best-effort

proc importsOf*(m: Module): seq[string] =
  ## The module names `m` imports, in declaration order.
  for d in m.decls:
    if d != nil and d.kind == dkImport:
      result.add(d.name)

# ---------- signature index ----------
# One msgpack table per directory (.tuck-cache/index.bin): module name →
# source hash, signatures, deps (+ their hashes at index time), cache time.
# `check` resolves unchanged imports from here — no AST deserialization, no
# reparse, no body re-check. Entries are written only after a whole-program
# check passed, so trusting a fresh entry is sound.

type
  IndexEntry* = object
    ## One module's entry in the signature index: its source hash, the deps it
    ## was checked against (with their hashes then), and its fn signatures.
    srcHash*: string
    cachedAt*: int64                      # unix seconds, informational
    deps*: seq[tuple[name, hash: string]] # dep set at index time
    sigs*: seq[SigInfo]
    byNameOnly*: bool
      ## Does this module declare anything an importer resolves BY NAME rather
      ## than by calling — a type, object, interface, group or fnsig?
      ##
      ## The entry carries fn signatures and nothing else, so a module served
      ## from the index contributes no type declarations: injectImportedTypes
      ## finds none to copy, and the importer cannot see the name at all. The
      ## same hole swallows imported groups, their bounds, and fnsig names,
      ## which are gathered from fully loaded modules only.
      ##
      ## It went unseen because the missing name used to resolve to Unknown,
      ## which is compatible with everything — the program checked clean on a
      ## warm cache and failed on a cold one, or the reverse, depending on
      ## which ran first. Removing Unknown turned it into the hard error it
      ## always was.
      ##
      ## Such a module loads in full. The index still serves modules that
      ## export only callables, which is what it was measured on.

  SigIndex = object
    ## The whole `.tuck-cache/index.bin` of one directory: the compiler build
    ## that wrote it, and one entry per module.
    stamp: string   # compiler build stamp; mismatch = whole index stale
    entries: Table[string, IndexEntry]

proc indexPathFor(dir: string): string =
  ## Where directory `dir`'s signature index lives.
  dir / ".tuck-cache" / "index.bin"

proc loadIndex*(dir: string): Table[string, IndexEntry] =
  ## The signature index of `dir`, or an empty table when there is none, it
  ## is damaged, or a different compiler build wrote it.
  let ip = indexPathFor(dir)
  if fileExists(ip):
    try:
      var idx: SigIndex
      unpack(readFile(ip), idx)
      if idx.stamp == buildStamp:
        return idx.entries
    except CatchableError, Defect:
      discard  # damaged index (incl. msgpack layout Defects): treat as empty
  initTable[string, IndexEntry]()

proc srcHashOf(path: string): string =
  ## The hash the caches key a source file by.
  $hash(readFile(path))

proc resolveImport*(importerPath, module: string): string  # defined below

proc resolvedImportPath(dir, name: string): string =
  ## The source path an import resolves to FROM `dir` — its own directory, the
  ## --root project, or the stdlib (same search resolveImport uses at load time).
  ## A module imported as `import sys` lives under std/, NOT dir/sys.tuck, so the
  ## cache must hash it where it actually is or std imports never validate.
  ## Returns "" when the module can't be found.
  try: resolveImport(dir / "_.tuck", name)
  except ModuleError: ""

proc entryValid(idx: Table[string, IndexEntry], dir, name: string,
                seen: var HashSet[string]): bool =
  ## Entry is trustworthy iff its module's source is unchanged AND every dep it
  ## was checked against is itself still valid (a changed dep changes the sigs
  ## this module was checked against).
  if name in seen: return true  # cycle guard; load path errors on real cycles
  seen.incl(name)
  if not idx.hasKey(name): return false
  let path = resolvedImportPath(dir, name)
  if path == "" or not fileExists(path): return false
  let e = idx[name]
  if e.byNameOnly: return false   # the entry cannot carry what importers need
  if e.srcHash != srcHashOf(path): return false
  for (dep, h) in e.deps:
    if not idx.hasKey(dep) or idx[dep].srcHash != h: return false
    if not entryValid(idx, dir, dep, seen): return false
  true

proc entryValid*(idx: Table[string, IndexEntry], dir, name: string): bool =
  ## Is the index entry for module `name` still trustworthy — its source and
  ## every dependency's unchanged since it was written?
  var seen: HashSet[string]
  entryValid(idx, dir, name, seen)

proc servedBySigs(m: Module): bool =
  ## Can an importer be served this module's fn signatures alone? Only when
  ## it declares nothing but fns: a type, a pool, a slab, an actor, a const, a
  ## registry — every other declaration — is resolved by NAME, which an
  ## entry of signatures cannot carry. Listing the by-name kinds instead let
  ## a module declaring only a pool or a slab be served from the index, and
  ## its importer's `Ints.new` was undeclared on the second `tuck ch`.
  for d in m.decls:
    if d == nil: continue
    # `errors [policy: strict]` is what makes a module finished; importers
    # never resolve it by name, so it does not stop the module being served.
    if d.kind == dkErrors and d.policyName == "strict": continue
    if d.kind notin {dkFn, dkImport, dkExpr, dkStaticAssert}:
      return false
  true

proc isFinished(m: Module): bool =
  ## `errors [policy: strict]` (ruling 2026-11-22). Mirrors
  ## ast_query.isFinishedModule, which this file cannot import.
  for d in m.decls:
    if d != nil and d.kind == dkErrors: return d.policyName == "strict"
  false

proc slabReachers(mods: seq[LoadedModule]): HashSet[string] =
  ## The modules whose fns can reach a slab: those declaring one, and every
  ## module importing one of those. Loaded from source, never the index, so
  ## slab_owner always has every body that can touch a slab.
  for lm in mods:
    for d in lm.m.decls:
      if d != nil and d.kind in {dkSlab, dkArena}: result.incl lm.name
  var grew = true
  while grew:
    grew = false
    for lm in mods:
      if lm.name in result: continue
      for imp in importsOf(lm.m):
        if imp in result:
          result.incl lm.name
          grew = true
          break

proc updateIndex*(dir: string, mods: seq[LoadedModule],
                  sigsOf: proc(m: Module): seq[SigInfo]) =
  ## Refresh index entries for the given fully-loaded modules. `sigsOf` is
  ## injected by the driver (typecheck.moduleSigs) to keep this file free of
  ## checker dependencies. Call only after the program checked clean.
  var idx = SigIndex(stamp: buildStamp, entries: loadIndex(dir))
  let reachesSlab = slabReachers(mods)
  for lm in mods:
    if lm.path == "": continue   # generated (iface_hoist): no source to hash
    var deps: seq[tuple[name, hash: string]]
    for imp in importsOf(lm.m):
      let ipath = resolvedImportPath(lm.path.parentDir, imp)
      if ipath != "" and fileExists(ipath):
        deps.add((imp, srcHashOf(ipath)))
    # A PARTIAL module always loads in full: whether its bodies check depends
    # on the importing application's error policy (ruling 2026-11-22), so an
    # entry written under one application says nothing about the next. Only
    # a finished module's verdict is the same for every importer.
    let byName = not servedBySigs(lm.m) or lm.name in reachesSlab or
                 not isFinished(lm.m)
    idx.entries[lm.name] = IndexEntry(
      srcHash: srcHashOf(lm.path),
      cachedAt: getTime().toUnix,
      deps: deps,
      sigs: sigsOf(lm.m),
      byNameOnly: byName)
  try:
    createDir(indexPathFor(dir).parentDir)
    writeFile(indexPathFor(dir), pack(idx))
  except CatchableError:
    discard  # index is an accelerator, never a blocker

# A project root passed explicitly on the CLI (`--root:DIR`). Set once at
# startup; searched before the ambient getAppDir() locations so a moved
# binary (test runner, installed tuck) still finds std/ and sibling modules.
var projectRoot*: string = ""

# The build's TARGET, passed on the CLI (`--target:NAME`). Set once at
# startup, read by resolveWhenBlocks below. Empty by default — with no
# --target given, every `when TARGET == "...":` block is dropped (fails
# closed: nothing platform-specific compiles in unless a target is named).
var buildTarget*: string = ""

# The build's STDLIB (`--stdlib:NAME`, issue #105): the name `when STDLIB ==
# "...":` is compared against, and the root of the tree whose modules shadow
# `std/` on the import path. Both empty = the blessed stdlib, `std/`.
var buildStdlib*: string = ""
var stdlibRoot*: string = ""
var stdlibIndexCache: Table[string, string]
var stdlibIndexBuilt = false

proc whenDeclsFor(d: Decl, target: string): seq[Decl] =
  ## What `d` contributes to the module once `when` is resolved: an ordinary
  ## decl contributes itself; a MATCHING `when` block contributes its inner
  ## decls; a non-matching one contributes nothing — dropped entirely, never
  ## typechecked, never emitted, exactly as if it had not been written (spec:
  ## "no preprocessor, no #ifdef soup" — the other target's code simply does
  ## not exist here).
  if d == nil: return @[]
  if d.kind != dkWhen: return @[d]
  let current = if d.whenVar == "STDLIB": buildStdlib else: target
  if d.whenTargetValue == current: d.whenDecls else: @[]

proc resolveWhenBlocks*(m: var Module, target: string) =
  ## spec §8.3: gate `when TARGET == "value":` blocks against the build's
  ## target. Must run AFTER load (fresh parse or cache) and BEFORE anything
  ## else reads `m.decls` — typecheck, effect verification, injecting
  ## imported types, lowering, codegen all assume `dkWhen` is already gone.
  ##
  ## Deliberately NOT done inside parseSource/rewriteModule: those results are
  ## exactly what the AST cache persists, keyed on (build stamp, source
  ## hash) — NOT on target. Resolving here instead means the cache stays
  ## target-agnostic and correct no matter which --target a given run used;
  ## this pass is cheap enough (a linear scan) to redo unconditionally on
  ## every run, cached or not.
  var resolved: seq[Decl]
  for d in m.decls: resolved.add(whenDeclsFor(d, target))
  m.decls = resolved
  declsChanged()

proc selectStdlib*(spec: string) =
  ## `--stdlib:NAME`. A directory path names itself (or its `modules/`, when it
  ## has one: #307); a bare name is looked up
  ## as `NAME/modules` (then `NAME`) beside the compiler or the project root,
  ## which is how `--stdlib:stdlib-project` finds that tree. Raises
  ## ModuleError when nothing matches, listing what was tried.
  var tried: seq[string]
  var roots: seq[string]
  if dirExists(spec):      # the directory's own `modules`, by the same convention
    roots.add spec / "modules"
    roots.add spec
  for base in [projectRoot, getAppDir(), getAppDir() / ".."]:
    if base == "": continue
    roots.add base / spec / "modules"
    roots.add base / spec
  for r in roots:
    tried.add r
    if dirExists(r):
      stdlibRoot = r
      # The name `when STDLIB == "..."` sees: the directory's own, or its
      # parent's when it is the conventional `<name>/modules`.
      let named = absolutePath(spec.strip(trailing = true, chars = {'/'}))
      buildStdlib = if named.extractFilename == "modules": named.parentDir.extractFilename
                    else: named.extractFilename
      stdlibIndexBuilt = false
      return
  raise newException(ModuleError,
    "stdlib '" & spec & "' not found: tried " & tried.join(", "))

proc stdlibIndex(): Table[string, string] =
  ## Module name -> file for every `.tuck` under the selected stdlib root: the
  ## file's base name is the name it is imported by. Sorted, so a name two
  ## files share resolves the same way on every run. Build products (`mod_*`,
  ## `tuckrt*`) and hidden directories are not modules.
  if stdlibIndexBuilt: return stdlibIndexCache
  stdlibIndexCache.clear()
  var files: seq[string]
  for f in walkDirRec(stdlibRoot):
    if not f.endsWith(".tuck"): continue
    let parts = f.relativePath(stdlibRoot).split(DirSep)
    if parts.anyIt(it.startsWith("mod_") or it.startsWith("tuckrt") or
                   it.startsWith(".")): continue
    files.add f
  files.sort()
  for f in files:
    let name = f.extractFilename.changeFileExt("")
    if name notin stdlibIndexCache: stdlibIndexCache[name] = f
  stdlibIndexBuilt = true
  stdlibIndexCache

proc resolveImport*(importerPath, module: string): string =
  ## Import resolution: the importer's directory first, then the stdlib
  ## (--root flag, TUCK_STDLIB env var, or std/ next to the compiler binary).
  ## The first candidate that exists wins; none existing is a ModuleError
  ## listing every path tried.
  var candidates = @[importerPath.parentDir / (module & ".tuck")]
  # A selected stdlib shadows `std/`: choosing it is the point of the flag.
  if stdlibRoot != "":
    let idx = stdlibIndex()
    if module in idx: candidates.add idx[module]
  if projectRoot != "":
    candidates.add(projectRoot / (module & ".tuck"))
    candidates.add(projectRoot / "std" / (module & ".tuck"))
  let envStd = getEnv("TUCK_STDLIB")
  if envStd != "":
    candidates.add(envStd / (module & ".tuck"))
  candidates.add(getAppDir() / "std" / (module & ".tuck"))
  candidates.add(getAppDir() / ".." / "std" / (module & ".tuck"))
  for c in candidates:
    if fileExists(c): return c
  raise newException(ModuleError,
    "imported module '" & module & "' not found: tried " & candidates.join(", "))

proc inLibrary*(path: string): bool =
  ## Is this module file part of a standard library: the selected one, or a
  ## `std/` that `resolveImport` looks in?
  var roots = @[getAppDir() / "std", getAppDir() / ".." / "std"]
  if stdlibRoot != "": roots.add stdlibRoot
  if projectRoot != "": roots.add projectRoot / "std"
  if getEnv("TUCK_STDLIB") != "": roots.add getEnv("TUCK_STDLIB")
  let file = absolutePath(path).normalizedPath
  for r in roots:
    if file.startsWith(absolutePath(r).normalizedPath & DirSep): return true

# Imported TYPES are visible unqualified in the importer (user ruling —
# composition must read clean: `type Player = Playback + Cache`). Inject
# imported type decls into each importer, marked so codegen skips re-emitting
# them (Nim's own import brings the real definitions in).
# `import time` makes time's TYPES usable unqualified — you write `Milliseconds`,
# not `time::Milliseconds`. Rather than teach every lookup in the checker to
# search imported modules, the imported type declarations are copied into the
# importer's own decl list, stamped with their origin module so later stages can
# still tell them apart (codegen skips them: the target's own import already
# brings them in).
proc importedShape(d: Decl, sp: Span): Decl =
  ## What an importer needs of an imported declaration: a type whole (its
  ## body and members — an invariant is checked where a value is produced,
  ## and that may be the importer); an interface's requirement signatures;
  ## an object's SHAPE — fields, `satisfies` lines, and each member as a
  ## body-less signature, so its bodies are checked only where they live.
  case d.kind
  of dkType:
    Decl(kind: dkType, name: d.name, generics: d.generics,
         typeBody: d.typeBody, typeMembers: d.typeMembers,
         typeExternHeader: d.typeExternHeader, span: sp)
  of dkInterface:
    Decl(kind: dkInterface, name: d.name, ifaceMembers: d.ifaceMembers, span: sp)
  of dkRegister:
    # A generated SVD module is a provider of register decls: the importer
    # needs the address and fields to type `PERIPH.REG.FIELD`, while the
    # origin module alone emits the volatile accessors (see the codegen
    # `origin != NoModule` guards in all three backends).
    Decl(kind: dkRegister, name: d.name, regAddress: d.regAddress,
         regFields: d.regFields, span: sp)
  of dkActor:
    # An actor's shape: its fields, its attributes (`queue`, `on_full`), and
    # each handler or member as a body-less signature. A singleton lives where
    # it is declared; the importer only reads its fields, sends to it and
    # waits on it, which needs the types and nothing else (A32).
    var handlers: seq[Decl]
    for h in d.handlers:
      if h == nil or h.kind != dkFn: continue
      handlers.add Decl(kind: dkFn, name: h.name, fnParams: h.fnParams,
                        fnReturnType: h.fnReturnType, fnEffects: h.fnEffects,
                        fnGenerics: h.fnGenerics, isOnHandler: h.isOnHandler,
                        isUrgent: h.isUrgent, span: sp)
    Decl(kind: dkActor, name: d.name, attrs: d.attrs, actorFields: d.actorFields,
         handlers: handlers, span: sp)
  else:
    var members: seq[Decl]
    for m in d.objMembers:
      if m == nil or m.kind != dkFn: continue
      members.add Decl(kind: dkFn, name: m.name, fnParams: m.fnParams,
                       fnReturnType: m.fnReturnType, fnEffects: m.fnEffects,
                       fnGenerics: m.fnGenerics,
                       fnGenericBounds: m.fnGenericBounds,
                       fnErrorTypes: m.fnErrorTypes, span: sp)
    Decl(kind: dkObject, name: d.name, objFields: d.objFields, objAttrs: d.objAttrs,
         satisfies: d.satisfies, satisfiesRenames: d.satisfiesRenames,
         objMembers: members, span: sp)

proc importedCopy*(d: Decl, imp: string): Decl =
  ## The importer's copy of an imported type, interface or object, stamped
  ## with its origin (`isImportedCopy` in ast_query reads the stamp back).
  ## A DEEP copy under fresh ids: sharing the original's nodes put two
  ## objects under one id once each backend took its own copy (A31).
  let sp = Span(line: d.span.line, col: d.span.col)
  result = deepCopy(importedShape(d, sp))
  result.span = sp
  result.origin = moduleId(imp)
  freshIds(result)

proc holdsType(m: Module, name: string): bool =
  ## Does `m` already hold a declaration of this type, object or interface — its
  ## own, or a copy placed there?
  for d in m.decls:
    if d != nil and d.kind in {dkType, dkObject, dkInterface} and d.name == name:
      return true

proc injectable(m: Module): seq[Decl] =
  ## The declarations of `m` an importer sees: its own types, objects,
  ## interfaces, registers and (non-generic) actors, not the copies it holds
  ## of others'.
  for d in m.decls:
    if d != nil and d.kind in {dkType, dkObject, dkInterface, dkActor, dkRegister} and
       not (d.kind == dkActor and d.actorGenerics.len > 0) and
       d.origin == NoModule:
      result.add d

type Hoisted = Table[string, tuple[home: string, d: Decl]]
  ## Objects whose data was hoisted (iface_hoist, A27), by name: the module
  ## that declares each, and the declaration.

proc hoistedObjects(prog: seq[LoadedModule]): Hoisted =
  for lm in prog:
    for d in lm.m.decls:
      if d != nil and d.kind == dkObject and d.hoistedTo != "" and
         d.origin == NoModule:
        result[d.name] = (lm.name, d)

proc seenElsewhere(hoisted: Hoisted, importer: Module, imp, name: string): bool =
  ## A hoisted object is offered by its home module AND by the generated one;
  ## an importer of the home module takes it from there, members included.
  ## The data-only copy has none, so `f.sampleRate` was "no field" outside
  ## the object's own module (A98).
  name in hoisted and imp != hoisted[name].home and
    hoisted[name].home in importsOf(importer)

proc carryHoisted(hoisted: Hoisted, copy: Decl) =
  ## An importer's copy of a hoisted object: marked so a backend names its
  ## struct by the generated module, and carrying the `satisfies` lines a
  ## data-only copy lacks — without them it satisfied nothing (A98).
  if copy.kind != dkObject or copy.name notin hoisted: return
  let orig = hoisted[copy.name].d
  copy.hoistedTo = orig.hoistedTo
  copy.satisfies = orig.satisfies
  copy.satisfiesRenames = orig.satisfiesRenames

proc injectImportedTypes*(prog: var seq[LoadedModule]) =
  ## Make each module's imported types — and objects — visible unqualified in
  ## the importer.
  var typesByName = initTable[string, seq[Decl]]()
  for lm in prog: typesByName[lm.name] = lm.m.injectable()
  # A module's `public:` list, if it has one, decides which of its types an
  # importer may see. Without a list everything is visible, as it was before
  # the block existed.
  var exportsByName = initTable[string, (bool, HashSet[string])]()
  for lm in prog: exportsByName[lm.name] = exportedNames(lm.m)
  let hoisted = hoistedObjects(prog)
  var at = initTable[string, int]()
  for i, lm in prog: at[lm.name] = i
  for i in 0 ..< prog.len:
    for imp in importsOf(prog[i].m):
      let (restricted, allowed) = exportsByName.getOrDefault(imp, (false, initHashSet[string]()))
      for td in typesByName.getOrDefault(imp):
        # Not exported, or the importer already holds a declaration of the name
        # (its own, whose data moved to a generated module, or a copy placed
        # there): one wins.
        if (restricted and td.name notin allowed) or
           prog[i].m.holdsType(td.name) or
           hoisted.seenElsewhere(prog[i].m, imp, td.name): continue
        # importedCopy numbers it (and everything in it) afresh: a type
        # reference resolves TO this decl, and an edge needs an id to point
        # at (#21).
        let marked = importedCopy(td, imp)
        if td.kind == dkObject:
          # What `+ Record` brings is resolved where the object is written: the
          # importer may not see the record at all (#359).
          marked.objFields = deepCopy(composedFields(prog[at[imp]].m, td))
          freshIds(marked)
        hoisted.carryHoisted(marked)
        prog[i].m.decls.insert(marked, 0)

proc composeImportedMixins*(prog: var seq[LoadedModule]) =
  ## `+ Mixin` naming a mixin another module declares. Parsing composes only
  ## what one file holds, so the importer's object still carries the entry;
  ## now that the program is loaded the mixin's fns are copied in and `Self`
  ## bound to the object, as for a local mixin (R11, A29).
  var mixinsByName = initTable[string, seq[Decl]]()
  var exportsByName = initTable[string, (bool, HashSet[string])]()
  for lm in prog:
    exportsByName[lm.name] = exportedNames(lm.m)
    for d in lm.m.decls(dkMixin): mixinsByName.mgetOrPut(lm.name, @[]).add(d)
  for i in 0 ..< prog.len:
    var visible = initTable[string, Decl]()
    for imp in importsOf(prog[i].m):
      let (restricted, allowed) = exportsByName.getOrDefault(imp, (false, initHashSet[string]()))
      for mx in mixinsByName.getOrDefault(imp):
        if restricted and mx.name notin allowed: continue
        visible[mx.name] = mx
    if visible.len == 0: continue
    for d in composeMixinsFrom(prog[i].m, visible): freshIds(d)

proc claimModuleName(owners: var Table[string, string], path: string) =
  ## A module is known by its file's base name: that name is what an import
  ## writes, what `mod::fn` qualifies with and what each backend names the
  ## emitted file. So one program holds ONE file per name. Two files of a name
  ## (a local `bits.tuck` beside the entry, and the stdlib's `bits.tuck` that
  ## `random` imports) were loaded as one module: both sets of declarations
  ## under one id, and whichever body the backend met first was the one that
  ## ran (audit M1). Refused here, where both paths are known.
  let name = extractFilename(path).changeFileExt("")
  if name in owners and owners[name] != path:
    raise newException(ModuleError,
      "two modules are named '" & name & "': " & owners[name] & " and " & path &
      ". A module is known by its file name, so a program holds one file per " &
      "name. Fix: give one of the files another name")
  owners[name] = path

proc loadProgram*(entryPath: string): seq[LoadedModule] =
  ## Parse the entry file and its whole import closure. Dep-first order,
  ## entry module last. Diamond imports collapse; cycles are errors.
  var visiting, done: HashSet[string]
  var order: seq[LoadedModule]
  var owners: Table[string, string]

  proc visit(path: string, isEntry: bool) =
    ## Loads `path` after its imports (depth-first), so the order is
    ## dependency-first; a module reached again while still being visited is an
    ## import cycle.
    let ap = absolutePath(path)
    claimModuleName(owners, ap)
    if ap in done: return
    if ap in visiting:
      raise newException(ModuleError, "import cycle through " & extractFilename(ap))
    visiting.incl(ap)
    # the entry module is always parsed fresh (it's what's being worked on)
    var m = if isEntry: parseTuckFile(ap) else: loadModuleCached(ap)
    m.id = moduleId(extractFilename(ap).changeFileExt(""))
    for imp in importsOf(m):
      visit(resolveImport(ap, imp), false)
    visiting.excl(ap)
    done.incl(ap)
    order.add(LoadedModule(name: extractFilename(ap).changeFileExt(""), path: ap, m: m))

  visit(entryPath, true)
  order

proc loadProgramIndexed*(entryPath: string):
    tuple[full: seq[LoadedModule], sigOnly: Table[string, IndexEntry]] =
  ## `check`-path loading: an import with a fresh index entry contributes
  ## only its signatures — no reparse, no AST deserialization, no body
  ## re-check (it checked clean when indexed). Everything else loads in
  ## full. The entry module always loads in full.
  let dir = absolutePath(entryPath).parentDir
  let idx = loadIndex(dir)
  var visiting, done: HashSet[string]
  var full: seq[LoadedModule]
  var sigOnly = initTable[string, IndexEntry]()
  var owners: Table[string, string]

  proc visit(path: string, isEntry: bool) =
    ## As `loadProgram`'s walk, except an import with a valid index entry is
    ## served from the index (signatures only) instead of being loaded.
    let ap = absolutePath(path)
    claimModuleName(owners, ap)
    if ap in done: return
    if ap in visiting:
      raise newException(ModuleError, "import cycle through " & extractFilename(ap))
    visiting.incl(ap)
    var m = if isEntry: parseTuckFile(ap) else: loadModuleCached(ap)
    m.id = moduleId(extractFilename(ap).changeFileExt(""))
    # `import kv {put -> putEntry}` is checked against kv's declarations, and
    # against every other import's (the rename must not hide one, M19): an
    # index entry holds neither, so a module that renames loads its imports in
    # full. Served from the index, the second `tuck ch` reported that kv
    # "exports no fn 'put'" where the first had passed (M10b).
    var renames = false
    for d in m.decls(dkImport):
      if d.importRenames.len > 0: renames = true
    for imp in importsOf(m):
      let ipath = resolveImport(ap, imp)
      claimModuleName(owners, absolutePath(ipath))
      if absolutePath(ipath) notin done and not renames and
         entryValid(idx, dir, imp):
        sigOnly[imp] = idx[imp]
      else:
        visit(ipath, false)
    visiting.excl(ap)
    done.incl(ap)
    full.add(LoadedModule(name: extractFilename(ap).changeFileExt(""), path: ap, m: m))

  visit(entryPath, true)
  (full, sigOnly)
