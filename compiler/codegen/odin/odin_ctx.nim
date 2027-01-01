# compiler/codegen/odin/odin_ctx.nim
#
# The Odin backend's codegen context, type emission, and decl-shape fast
# lookups. No genOdinExpr/genOdinDecl calls here — pure state and type
# translation, safe to split from the recursive expression/decl codegen
# in odin_expr.nim / odin_decl.nim and the concern modules beside them.
#
# THE HOOKS. genOdinExpr and genOdinDecl below forward to proc variables
# that odin_expr.nim and odin_decl.nim fill in when they are loaded: the
# concerns recurse into the dispatch, and Nim modules cannot import in a
# cycle. The same arrangement as the Nim backend's nim_ctx.nim.
import std/[tables, sets, strutils, sequtils]
import ../../[shape_pool, name_prefix, ast, ast_query, resolution, decl_index]
from ../../codegen_common import peekHasPlace
export decl_index

type
  OdinCodegenCtx* = object
    ## Everything the Odin emitter carries while printing one package: the
    ## semantic layer and ownership decisions it prints, the current fn's return
    ## shape, hoisted struct/enum names, and the imports the package header needs.
    res*: Resolution
      ## The semantic layer this emission reads. Handed over by the pipeline
      ## rather than reached for: which is what makes the stage ordering —
      ## typecheck fills it, everything after reads it — visible instead of a
      ## comment on checkOrDie.
    definedVars*: HashSet[string]
    atGlobalScope*: bool
      ## Printing a package-level initialiser: Odin cannot call a procedure
      ## that needs a `context` there, so a Seq literal stays a literal.
    indent*: int
    fastLoops*: HashSet[NodeId]
      ## loops whose unchecked copy is being printed (bounds_guard)
    module*: Module
    hoisted*: seq[string]  # named decls hoisted out of field positions
    recShapes*: Table[string, string]  # record shape signature -> struct name
    modPrefix*: string     # library modules prefix hoisted names (dedupe per project)
    retWrapped*: bool      # current fn returns !T/?T -> returns auto-wrap
    retAbsentCapable*: bool  # return type is ?T/!?T -> bare return means tnone
    retInnerOdin*: string  # Odin type of the payload (for terr<T>)
    retInnerT*: Type       # payload Tuck type (typed struct-literal emission)
    retInvName*: string    # fn returns an invariant-carrying type: validate at return
    providerParams*: HashSet[string]  # requirements the current fn takes as constant
                           # proc params (A34): its body calls THEM, unqualified
    tmpCounter*: int
    movedParam*: string    # while emitting a fn's MOVED twin: the param it
                           # takes destructively. NOT a reason to skip a
                           # copy — what is copied is the copy pass's call
                           # (lowering_seqcopy, movedTransfer)
    errPolicy*: string     # from the errors declaration; "" = strict
    realModules* {.cursor.}: ModuleMap  # imported modules emitted as own Odin files
    used*: ModuleUse         # the modules this package reached through: its imports
    shapes*: ShapePool       # the program's shared record shapes; nil for one module
    staticAsserts*: seq[string]  # collected into one `static this()` block
    actorInits*: seq[string]     # `singleton.field = v`, run by the entry
                                 # point before any actor starts (#87)
    moduleName*: string    # error codes hash over "module/Enum.Variant"
    frameVar*: string      # in a stackless stage (#216): "tuckF"; a return
                           # finishes the frame through `frameRet` instead
    frameRet*: string      # that frame's TuckRetˑf proc
    loopLabels*: int        # labels given to loops so far (codegen_common.labelledLoop)
    frameJumps*: Table[pointer, string]  # break/continue/arm carriers, by
                           # identity, printed as these jumps instead
    currentParams*: seq[FieldDef]  # enclosing fn's params — `input` rebuilds them
    refParams*: seq[string]  # the fn's parameters taken by reference (by_ref)
    ptrSelf*: bool         # inside a member fn: `self` is ^T and needs a deref
    fnAsParam*: bool       # emitting a param list: a bare `fn` is `$T` there
    foreignLibs*: Table[string, string]  # C libs bound by extern blocks:
                                        # alias -> import spec. Each needs a
                                        # `foreign import` at package top level
    implMods*: Table[string, string]     # `impl: odin "..."` modules: alias ->
                                        # import spec. Odin has no unqualified
                                        # re-export, so each extern fn also gets
                                        # a local forwarder calling <alias>.<fn>
                                        # — call sites stay unqualified, as on
                                        # the Nim side
    unionBinds*: seq[tuple[subject, bound, variant: string]]
                        # inside `switch v in value`: the name bound to the
                        # matched variant. A payload field is read through
                        # IT, not off the subject — Odin's union has no
                        # discriminant field to reach past.
    idx: DeclIndex       # decl_index, shared by all three backends; read
    idxBuilt: bool       # through `index`, which builds it on first use
    taskArgsHoisted*: HashSet[string]   # task names whose Env_/wrap_ pair is
                                       # already hoisted — one signature per
                                       # task, unlike anonymous records,
                                       # so the task's own name IS the key
    taskSpawnHoisted*: HashSet[string]  # the same, for fire-and-forget spawns

proc odinType*(ctx: var OdinCodegenCtx, t: Type): string
  ## Forward-declared: recStructName/odinTupleType/odinAppType/odinFuncType
  ## below recurse into it before its own definition.

proc index*(ctx: var OdinCodegenCtx): var DeclIndex =
  ## The module's declaration index (decl_index), built on first use — a
  ## throwaway ctx (an invariant's check proc) builds its own when it asks.
  if not ctx.idxBuilt:
    ctx.idx = buildDeclIndex(ctx.module)
    ctx.idxBuilt = true
  ctx.idx

proc recStructName*(ctx: var OdinCodegenCtx, fields: seq[FieldDef]): string =
  ## Record shapes become hoisted structs, giving every shape a stable
  ## nominal type for construction and field access. Odin needs no
  ## constructor: struct literals take named fields (`Name{a = 1, b = 2}`).
  ##
  ## PARAMETERISED by its own field types, for the reason spelled out on the
  ## D backend's twin: a shape mentioning a type param (`{rest: Seq[T],
  ## value: T}`) hoisted a struct with no `T` in scope — "Undeclared name: T"
  ## — and the generic and substituted ends named two different structs for
  ## one Tuck type. `TRec_rest_value([dynamic]T, T)` and
  ## `TRec_rest_value([dynamic]int, int)` are the same template, so they
  ## agree by construction when T is int.
  var typeStrs: seq[string]
  var nameParts: seq[string]
  for f in fields:
    typeStrs.add(ctx.odinType(f.typ))
    nameParts.add(f.name)
  let args = "(" & typeStrs.join(", ") & ")"
  let pooled = ctx.shapes != nil
  let name = "TRec_" & (if pooled: "" else: ctx.modPrefix) & nameParts.join("_")
  let known = if pooled: name in ctx.shapes.defs else: name in ctx.recShapes
  if not known:
    var params: seq[string]
    for f in fields: params.add("$T_" & f.name)
    var decl: seq[string]
    for p in params: decl.add(p & ": typeid")
    var res = name & " :: struct " & "(" & decl.join(", ") & ") {\n"
    for i, f in fields:
      res.add("\t" & f.name & ": T_" & f.name & ",\n")
    res.add("}")
    if pooled: ctx.shapes.defs[name] = res
    else:
      ctx.recShapes[name] = name
      ctx.hoisted.add(res)
  # In a program of several modules every shape lives in one module, so two
  # modules naming a shape name one type.
  let home = if pooled: ctx.used.moduleQualifier(ctx.module.id, moduleId(ctx.shapes.module))
             else: ""
  return home & name & args

proc isOddBitWidth*(name: string): bool =
  ## `u2`, `u12` — a width a decision table produced that no machine type has.
  name.len >= 2 and name[0] in {'u', 'i'} and
    name[1..^1].allCharsInSet({'0'..'9'})

proc roundedIntType*(name: string): string =
  ## Odd bit widths round UP to the next real machine int.
  let bits = parseInt(name[1..^1])
  let base = if name[0] == 'u': "u" else: "i"
  if bits <= 8: base & "8"
  elif bits <= 16: base & "16"
  elif bits <= 32: base & "32"
  else: base & "64"

proc pkgQualifier*(ctx: OdinCodegenCtx, id: ModuleId): string =
  ## `<alias>.` for something module `id` declares, "" when it is this module's
  ## own. The header imports exactly the modules asked for here
  ## (codegen_odin_emit.moduleImports), so a name and its import cannot disagree.
  ctx.used.moduleQualifier(ctx.module.id, id)

proc resourceTable*(ctx: OdinCodegenCtx, kind: string): string =
  ## A resource kind's table, through the package that declares it.
  ctx.pkgQualifier(resourceOrigin(ctx.module, ctx.realModules, kind)) & resourceTableName(kind)

proc importedTypeQualifier*(ctx: OdinCodegenCtx, name: string): string =
  ## `pkg.Name` for a type another module declares, else `Name`.
  ctx.pkgQualifier(moduleDeclaringType(ctx.module, name)) & name

proc importPrefix*(ctx: OdinCodegenCtx, name: string): string =
  ## `pkg.` when another module declares the type, object or interface
  ## `name` (R11), else "" — for the names derived from it (`<I>Tag`,
  ## `__validated_<T>`) that `importedTypeQualifier` cannot look up.
  ctx.pkgQualifier(moduleDeclaringType(ctx.module, name))

proc sumParams*(d: Decl): string =
  ## `($H: typeid)`: what a generic sum's union and variant structs take
  ## (#407). Every variant takes every parameter, so a variant's name at a use
  ## site is always the sum's arguments after it. "" for any other sum.
  if d.generics.len == 0: "" else: "(" & d.generics.mapIt("$" & it & ": typeid").join(", ") & ")"

proc sumArgs*(d: Decl): string =
  ## `(H)`: a generic sum's parameters as arguments, inside its own procs.
  if d.generics.len == 0: "" else: "(" & d.generics.join(", ") & ")"

proc sumParam*(d: Decl): string =
  ## The sum as a proc's parameter type: `R($H)`, which binds H; else `R`.
  if d.generics.len == 0: d.name else: d.name & "(" & d.generics.mapIt("$" & it).join(", ") & ")"

proc instArgs*(ctx: var OdinCodegenCtx, t: Type): string =
  ## `(int)` when `t` applies a generic type to its arguments, else "".
  if t == nil or t.kind != tkApp: return ""
  "(" & t.args.mapIt(ctx.odinType(it)).join(", ") & ")"

proc variantType*(ctx: var OdinCodegenCtx, sum, variant: string, t: Type): string =
  ## A payload sum's variant struct at a use site, where the value has type
  ## `t`: `pkg.R_Open`, or `R_Open(int)` for a generic sum's (#407).
  ctx.importPrefix(sum) & sum & "_" & variant & ctx.instArgs(t)

proc validatorName*(ctx: OdinCodegenCtx, typeName: string): string =
  ## The proc that validates an invariant-carrying type, qualified with its
  ## module when the type is imported (R11, A31).
  ctx.importPrefix(typeName) & "__validated_" & typeName

proc odinNamedFallback*(ctx: OdinCodegenCtx, t: Type): string =
  ## A name the primitive table did not cover.
  if isOddBitWidth(t.name): roundedIntType(t.name)

  else:
    # An Array size naming an imported const (R11, A33).
    let co = constOrigin(ctx.module, ctx.realModules, t.name)
    if co != NoModule: ctx.pkgQualifier(co) & t.name
    else: ctx.importedTypeQualifier(t.name)

proc odinTupleType*(ctx: var OdinCodegenCtx, t: Type): string =
  ## A tuple as Odin: a one-element tuple is just its element, anything wider
  ## a parenthesised multi-value list.
  if t.elems.len == 1: return ctx.odinType(t.elems[0])
  var parts: seq[string]
  for e in t.elems: parts.add(ctx.odinType(e))
  "(" & parts.join(", ") & ")"

proc odinAppType*(ctx: var OdinCodegenCtx, t: Type): string =
  ## Odin puts the size BEFORE the element type: [N]T, not T[N].
  if t.base.kind == tkNamed:
    # `<uninit>[T]` marks a field the construction did not supply. It is not
    # a type any backend emits — the emitted record keeps its declared field
    # types exactly (ast.UninitName) — so it erases here. It leaked as
    # `op: <uninit>(tuck_BinOp)` the first time an example constructed a
    # record with a hole; the D backend had the identical gap.
    if t.base.name == UninitName and t.args.len == 1:
      return ctx.odinType(t.args[0])
    case t.base.name
    of "*":       # elem * count — sized array
      return "[" & ctx.odinType(t.args[1]) & "]" & ctx.odinType(t.args[0])
    of "Array":   # Array[count, elem]
      return "[" & ctx.odinType(t.args[0]) & "]" & ctx.odinType(t.args[1])
    of "!", "?", "!?":
      # errors are first-class values: !T / ?T / !?T lower to rt.TuckResult(T)
      if t.args.len == 1:
        let inner = ctx.odinType(t.args[0])
        return "rt.TuckResult(" &
               (if inner == "void": "rt.TuckUnit" else: inner) & ")"
    of EdgeName: return "rt.TuckEdge(" & ctx.odinType(t.args[0]) & ")"
    of "Seq":
      var parts: seq[string]
      for a in t.args: parts.add(ctx.odinType(a))
      return "[dynamic]" & parts.join(", ")
    else: discard
  var parts: seq[string]
  for a in t.args: parts.add(ctx.odinType(a))
  ctx.odinType(t.base) & "(" & parts.join(", ") & ")"

proc odinFuncType*(ctx: var OdinCodegenCtx, t: Type): string =
  ## A resolved function reference (`:plus`) carries its real signature, so it
  ## emits a callable proc type rather than an opaque pointer.
  var ps: seq[string]
  for p in t.params: ps.add(ctx.odinType(p))
  let r = if t.result != nil and
             not (t.result.kind == tkNamed and t.result.name == "void"):
            " -> " & ctx.odinType(t.result)
          else: ""
  "proc(" & ps.join(", ") & ")" & r

proc odinNamedBuiltin(ctx: var OdinCodegenCtx, name: string): string =
  ## Map Tuck builtin type names to Odin equivalents.
  case name
  of "void": "void"
  of "u8": "u8"
  of "u16": "u16"
  of "u32", "Lease": "u32"        # a Lease is its buffer's address
  of "u64": "u64"
  of "i8": "i8"
  of "i16": "i16"
  of "i32": "i32"
  of "i64": "i64"
  of "int": "int"
  of "string", "str": "string"
  of "cstring": "cstring"
  of "Buf": "[^]u8"
  of "bool": "bool"
  of "float": "f64"
  of "f32": "f32"
  of "f64": "f64"
  of "usize": "uint"
  of "Seq": "[dynamic]"
  of "Array": "[]"
  of "fn": (if ctx.fnAsParam: "$T" else: "proc()")
  else: ""

proc odinSumTypeName(ctx: var OdinCodegenCtx, t: Type): string =
  ## Hoists anonymous enum variants as a named type, or returns "any" for tagged unions.
  var allNoFields = true
  for v in t.variants:
    if v.fields.len > 0: allNoFields = false
  if allNoFields and t.variants.len > 0:
    var tags: seq[string]
    for v in t.variants: tags.add(v.name)
    let name = "TEnum_" & ctx.modPrefix & toHex(errIdCode(tags.join(",")))
    let decl = name & " :: enum { " & tags.join(", ") & " }"
    if decl notin ctx.hoisted: ctx.hoisted.add(decl)
    return name
  return "any"

proc odinType*(ctx: var OdinCodegenCtx, t: Type): string =
  ## The Odin spelling of a Tuck type: builtins map directly, records and sums
  ## become hoisted named structs/unions, and a generic fnsig application is
  ## its substituted signature. The kinds lowering should have removed
  ## fall back to `rawptr`.
  if t == nil: return "void"
  case t.kind
  of tkNamed:
    # `<typeparam:K>` is the checker's name for a type param inside its own
    # generic body; emitted, it is just `K`.
    if t.name.startsWith(NamedTypeParamPrefix):
      return t.name[NamedTypeParamPrefix.len .. ^2]
    let builtin = odinNamedBuiltin(ctx, t.name)
    if builtin != "": return builtin
    if slabOfRefType(t.name) != nil: return "rt.SlabRef"
    if poolOfHandleType(t.name) != nil: return "rt.PoolHandle"
    if isImportedResourceHandle(ctx.module, ctx.realModules, t.name): return "rt.SlabRef"
    ctx.odinNamedFallback(t)
  of tkTuple: ctx.odinTupleType(t)
  of tkApp:
    # A generic fnsig application is the SIGNATURE, substituted — the
    # declaration emits nothing, because Odin's proc types are not
    # parametric. See codegen_common.fnSigInstance.
    let sigInst = fnSigInstance(ctx.module, t)
    if sigInst != nil: ctx.odinFuncType(sigInst)
    elif arenaOfRefType(t) != nil: "rt.SlabRef"   # an arena's FrameRef[T]
    else: ctx.odinAppType(t)
  of tkFunc: ctx.odinFuncType(t)
  of tkRecord:
    recStructName(ctx, t.fields)
  of tkSum:
    odinSumTypeName(ctx, t)
  # A union or rename should have been flattened by lowering before reaching a
  # backend, and tkEffect is a checker-side annotation with no runtime shape;
  # `rawptr` is the it-got-here-anyway answer for all three, as `pointer` is
  # in the Nim backend. Listed rather than left to `else` so a new TypeKind
  # must decide explicitly.
  of tkUnion, tkRename, tkEffect:
    "rawptr"

# --- Shared declaration lookups (mirror the Nim backend) -----------------------
#
# hasInvariants / externInvRet / isRecordType / isErrEnumRef used to be
# copy-pasted here from the Nim backend (this backend began as a fork). They are
# backend-neutral questions about the AST, so they live in ast_query.

proc genQualified*(ctx: OdinCodegenCtx, e: Expr): string =
  ## A qualified name (`mod::name`, or a bare name the module does not declare)
  ## as an Odin package reference. Odin never merges package scopes, so the
  ## owning package is resolved here: local first, then the imports.
  let modName = if e.modulePath.len > 0: e.modulePath[0] else: ""
  if modName == "":
    # Unqualified name. Nim gets this free — the emitted file `import`s the
    # module and Nim's own overload resolution finds it. Odin has no such
    # scope merge: a package member is ALWAYS `pkg.name`, so the qualifier
    # has to be resolved here. Local declarations win; only a name this
    # module does not declare is searched for among the imports.
    let home = callableOrigin(ctx.module, ctx.realModules, e.qualName)
    if home != NoModule: return ctx.pkgQualifier(home) & e.qualName
    # Not found anywhere (a bare fn reference like `:plus`, a local, or a
    # builtin): the name stands alone. Prefixing an empty module produced
    # `_plus`, an undeclared name.
    return e.qualName
  elif e.qualModule in ctx.realModules:
    return ctx.pkgQualifier(e.qualModule) & e.qualName
  else: return modName & "_" & e.qualName

proc satisfiersOf*(ctx: OdinCodegenCtx, iface: string): seq[Decl] =
  ## Whole-program satisfier set — see codegen_common.satisfiersOf.
  satisfiersOf(ctx.module, ctx.realModules, iface)

proc newOdinCtx*(m: Module, realModules: ModuleMap,
                moduleName: string, res: Resolution,
                modPrefix = "", shapes: ShapePool = nil): OdinCodegenCtx =
  ## indent 0: Odin declarations are top-level in a package, with no enclosing
  ## class around them.
  result = OdinCodegenCtx(definedVars: initHashSet[string](), indent: 0, module: m,
                          realModules: realModules, moduleName: moduleName,
                          modPrefix: modPrefix, res: res,
                          used: newModuleUse(), shapes: shapes)
  for d in m.decls:
    if d != nil and d.kind == dkErrors:
      result.errPolicy = d.policyName
  # One policy per application (ruling 2026-11-22).
  if res.programErrPolicy != "": result.errPolicy = res.programErrPolicy

var odinExprGen*: proc(ctx: var OdinCodegenCtx, e: Expr): string {.nimcall.}
  ## The expression dispatch, installed by odin_expr.nim at load.

proc genOdinExpr*(ctx: var OdinCodegenCtx, e: Expr): string =
  ## One expression as Odin text: the dispatch in odin_expr.nim.
  result = odinExprGen(ctx, e)
  if ctx.res.isOthersWord(e):     # an atomic load where it is a place (#424)
    result = (if peekHasPlace(ctx.res, ctx.module, e): "rt.tuckPeekAt(&" else: "rt.tuckPeek(") & result & ")"

var odinDeclGen*: proc(ctx: var OdinCodegenCtx, d: Decl): string {.nimcall.}
  ## The declaration dispatch, installed by odin_decl.nim at load.

proc genOdinDecl*(ctx: var OdinCodegenCtx, d: Decl): string =
  ## One declaration as Odin text: the dispatch in odin_decl.nim.
  odinDeclGen(ctx, d)
