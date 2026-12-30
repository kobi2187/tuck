# compiler/codegen/c/c_instances.nim
#
# Which fn a name reaches, and asking for its body. A fn is written once per
# binding of its type parameters, the first time something calls it or takes
# its address; c_fns works the queue until it is empty.
import std/[os, tables, sets, strutils]
import ../../[ast, ast_query, resolution, codegen_common, twin_shape, name_prefix, extern_bufs]
import ./c_ctx, ./c_types

proc lookupIn*(ctx: CCodegenCtx, home: ModuleId, name: string): FnEntry =
  ## The callable `name` of module `home`; its `d` is nil when it has none.
  let id = if home == NoModule: ctx.module.id else: home
  ctx.prog.fns.getOrDefault((id, name))

proc lookupFn*(ctx: CCodegenCtx, name: string): FnEntry =
  ## The callable a bare `name` reaches from this module.
  result = ctx.lookupIn(NoModule, name)
  if result.d == nil:
    let home = callableOrigin(ctx.module, ctx.realModules, name)
    if home != NoModule: result = ctx.lookupIn(home, name)

proc paramType*(d: Decl, i: int): Type = d.fnParams[i].typ

proc bindType(ctx: var CCodegenCtx, want, got: Type, gens: seq[string],
              binds: var Table[string, Type])

proc bindEach(ctx: var CCodegenCtx, want, got: seq[Type], gens: seq[string],
              binds: var Table[string, Type]) =
  for i in 0 ..< min(want.len, got.len): ctx.bindType(want[i], got[i], gens, binds)

proc bindApp(ctx: var CCodegenCtx, want, got: Type, gens: seq[string],
             binds: var Table[string, Type]) =
  ## `Seq[T]` against `Seq[int]`; a carrier meets any carrier, and `N * T` is
  ## an Array.
  if got.kind == tkFunc:
    let sig = fnSigInstance(ctx.module, want)
    if sig != nil: ctx.bindType(sig, got, gens, binds)
  if got.kind != tkApp: return
  if want.base != nil and want.base.kind == tkNamed and want.base.name == "*":
    ctx.bindEach(@[want.args[1], want.args[0]], got.args, gens, binds)
  else: ctx.bindEach(want.args, got.args, gens, binds)

proc bindType(ctx: var CCodegenCtx, want, got: Type, gens: seq[string],
              binds: var Table[string, Type]) =
  ## Read the type parameters of `want` off the closed type `got`.
  if want == nil or got == nil or not got.isClosed: return
  case want.kind
  of tkNamed:
    if want.name in gens and want.name notin binds: binds[want.name] = got
  of tkApp: ctx.bindApp(want, got, gens, binds)
  of tkFunc:
    if got.kind == tkFunc:
      ctx.bindEach(want.params, got.params, gens, binds)
      ctx.bindType(want.result, got.result, gens, binds)
  of tkRecord:
    if got.kind == tkRecord:
      for f in want.fields:
        for g in got.fields:
          if f.name == g.name: ctx.bindType(f.typ, g.typ, gens, binds)
  of tkEffect: ctx.bindType(want.inner, got, gens, binds)
  of tkRename: ctx.bindType(want.underlying, got, gens, binds)
  of tkTuple, tkSum, tkUnion: discard

proc bindingsOf*(ctx: var CCodegenCtx, d: Decl, args: seq[Type], ret: Type,
                 stated: seq[Type] = @[]): Table[string, Type] =
  ## What each type parameter of `d` is at a call: as the checker recorded it,
  ## else read off the arguments, else off the result.
  for i, g in d.fnGenerics:
    if i < stated.len: result[g] = ctx.canon(stated[i])
  for i in 0 ..< min(args.len, d.fnParams.len):
    ctx.bindType(d.fnParams[i].typ, args[i], d.fnGenerics, result)
  ctx.bindType(d.fnReturnType, ret, d.fnGenerics, result)
  for g in d.fnGenerics:
    if g notin result:
      cUnsupported("a call of '" & d.name.writtenSpelling & "' that leaves '" & g & "' open")

proc cSymbol(mem: Decl): string =
  if mem.externEmit != "": mem.externEmit else: mem.name

proc instanceName*(ctx: CCodegenCtx, f: FnEntry, binds: Table[string, Type],
                  providers: Table[string, string]): string =
  ## The entry module's names stand; another module's carry it, so two modules
  ## may each have a private `step`.
  result = f.name.replace(".", "_")
  if f.home != ctx.prog.entry: result = moduleSlug(f.home) & "ˑ" & result
  elif f.d.isExtern: result = "rtˑ" & result
  if f.d.fnGenerics.len > 0:
    var key = ""
    for g in f.d.fnGenerics: key.add "ˑ" & binds[g].keyOf
    result.add key
  for req, name in providers: result.add "ˑ" & name
  result = cName(result)

proc signature*(ctx: var CCodegenCtx, f: FnEntry, cname: string, byRef: bool): string =
  ## `R name(P p, ...)`, in the current `subst`. `byRef`: with the params the
  ## tree passes by address (by_ref) as pointers.
  var ps: seq[string]
  for p in f.d.fnParams:
    let star = (f.refSelf and p.name == "self") or (byRef and p.name in f.d.refParams)
    ps.add ctx.cType(p.typ) & (if star: " *" else: " ") & cName(p.name)
  ctx.cType(f.d.fnReturnType) & " " & cname & "(" &
    (if ps.len == 0: "void" else: ps.join(", ")) & ")"

proc calleeName*(e: Expr): string =
  if e.callee == nil: return ""
  case e.callee.kind
  of exkVar: e.callee.name
  of exkQualified: e.callee.qualName
  else: ""

proc calleeOf*(ctx: CCodegenCtx, e: Expr): FnEntry =
  ## The fn a call reaches: an object's member, `mod::fn`, or a bare name.
  let member = memberCallee(ctx.res, ctx.module, e)
  if member != "":
    return ctx.lookupIn(memberCalleeModule(ctx.res, ctx.module, e), member)
  if e.callee != nil and e.callee.kind == exkQualified and e.callee.modulePath.len > 0:
    return ctx.lookupIn(e.callee.qualModule, e.callee.qualName)
  result = ctx.lookupFn(calleeName(e))
  if result.d == nil:
    let home = declOrigin(ctx.module, ctx.realModules, calleeName(e), {dkTask})
    if home != NoModule: result = ctx.lookupIn(home, calleeName(e))

proc movedParamOf*(ctx: CCodegenCtx, f: FnEntry): string =
  ## The container a fn's twin takes destructively, or "" when it has none.
  if f.refSelf or f.name != f.d.name or f.d.isExtern or f.d.isPending: ""
  else: movedFnParam(ctx.res, ctx.moduleAt(f.home), f.d)

proc asForeign(ctx: var CCodegenCtx, f: FnEntry): string =
  ## A fn a C header declares: a prototype of our own, and the linker's to find.
  result = f.d.cSymbol
  if f.d.externLib.endsWith(".c"): ctx.prog.sources.incl ctx.prog.modPaths[f.home].parentDir / f.d.externLib
  elif f.d.externLib != "": ctx.prog.libs.incl f.d.externLib
  if result in ctx.prog.done: return
  ctx.prog.done.incl result
  ctx.prog.protos.add "extern " & ctx.signature(f, result, false) & ";\n"

const RegionDecls = """
typedef struct { uint8_t *base; uint8_t *start; int64_t size, mapped; } tk_region;
tk_region tk_region_in(const uint8_t *p, int64_t n, const char *fn, const char *buf);
tk_region tk_region_out(int64_t n, const char *fn, const char *buf);
int tk_region_fits(tk_region r, uint64_t length);
void tk_region_drop(tk_region r);
"""
  ## compiler/tuckrt_c/tuck_region.c, which says how a region is laid out.

proc guardedCParam(ctx: var CCodegenCtx, d: Decl, p: Param,
                   prelude, args, after: var seq[string]): string =
  ## One of a guarded C fn's own parameters, as its prototype takes it, with
  ## what the wrapper does for it.
  let role = bufRole(p.typ)
  let g = "tuckˑgˑ" & cName(p.name)
  if role != "":
    let names = ", \"" & d.name & "\", \"" & p.name & "\")"   # for a fault's message
    let fill = if role == "BufRead": "tk_region_in(" & cName(p.name) & ".p, " & cName(p.name) & ".len" & names
               else: "tk_region_out(" & cName(p.name) & names
    prelude.add("  tk_region " & g & " = " & fill & ";")
    args.add(g & ".start")
    after.add("  tk_region_drop(" & g & ");")
    return (if role == "BufRead": "const uint8_t *" else: "uint8_t *") & cName(p.name)
  let t = ctx.cType(p.typ)
  let owner = d.sizeOwner(p.name)
  if owner == "":
    args.add(cName(p.name))
  elif d.lengthByAddress and p.name == d.externLength:
    prelude.add("  " & t & " tuckˑgˑlength = (" & t & ")tuckˑgˑ" & cName(owner) & ".size;")
    args.add("&tuckˑgˑlength")
    return t & " *" & cName(p.name)
  else:
    args.add("(" & t & ")tuckˑgˑ" & cName(owner) & ".size")
  t & " " & cName(p.name)

proc asGuarded(ctx: var CCodegenCtx, f: FnEntry): string =
  ## A C fn taking a guarded buffer (extern_bufs): its own prototype, and the
  ## fn Tuck calls, which maps each buffer for the call, passes C the pointers
  ## and sizes, takes back the bytes C wrote when their length fits, and
  ## drops the pages.
  let d = f.d
  let sym = d.cSymbol
  result = "tuckˑgˑ" & sym
  if result in ctx.prog.done: return
  ctx.prog.done.incl result
  ctx.prog.usesRegion = true
  ctx.once("tk_region"): ctx.prog.protos.add RegionDecls
  let ret = d.externRawReturn
  let retC = if ret.returnsNothing: "void" else: ctx.cType(ret)
  var raw, prelude, args, after: seq[string]
  for p in d.externRawParams: raw.add(ctx.guardedCParam(d, p, prelude, args, after))
  var text = "extern " & retC & " " & sym & "(" & raw.join(", ") & ");\n"
  text.add "static " & ctx.signature(f, result, false) & " {\n" & prelude.join("\n") & "\n"
  let call = sym & "(" & args.join(", ") & ");"
  text.add(if ret.returnsNothing: "  " & call & "\n" else: "  " & retC & " tuckˑgˑanswer = " & call & "\n")
  let shown = ctx.cType(d.fnReturnType)
  if d.externGives != "":
    let length = if d.lengthByAddress: "(uint64_t)tuckˑgˑlength" else: "(uint64_t)tuckˑgˑanswer"
    let g = "tuckˑgˑ" & cName(d.externGives)
    text.add "  " & shown & " tuckˑgˑout;\n"
    text.add "  tuckˑgˑout." & cName(d.externGives) & " = tk_region_fits(" & g & ", " & length &
             ") ? tk_seq_of(" & g & ".start, (int64_t)" & length & ", 1) : (tk_seq){0, 0, 0};\n"
    if not ret.returnsNothing: text.add "  tuckˑgˑout.result = tuckˑgˑanswer;\n"
  text.add after.join("\n") & "\n"
  if d.externGives != "": text.add "  return tuckˑgˑout;\n"
  elif not ret.returnsNothing: text.add "  return tuckˑgˑanswer;\n"
  ctx.prog.protos.add text & "}\n"

proc shimModule(d: Decl): string =
  ## The C module an extern names for its body (`impl: c "./shim/x"`), or "".
  for (backend, module) in d.externImpl:
    if backend == "c": return module

proc asShim(ctx: var CCodegenCtx, f: FnEntry, module: string): string =
  ## A fn a C file of the program's own defines, as `tuck_<name>`
  ## (tuck_shim.h), or by the exact name `emit:` gives.
  result = if f.d.externEmit != "": f.d.externEmit else: "tuck_" & f.d.writtenName
  ctx.prog.shims.incl module & ".c"
  let name = result
  ctx.once(name): ctx.prog.protos.add "extern " & ctx.signature(f, name, false) & ";\n"

template inModule*(ctx: var CCodegenCtx, home: ModuleId, binds: Table[string, Type],
                   body: untyped) =
  ## `body` with names read as module `home` reads them, under `binds`.
  block:
    let back = ctx.at
    let outer = ctx.subst
    ctx.enter(home)
    ctx.subst = binds
    body
    ctx.at = back
    ctx.subst = outer

proc requestFn*(ctx: var CCodegenCtx, f: FnEntry, binds: Table[string, Type],
                providers = initTable[string, string](), twin = false): string =
  ## The C name of this instance of `f`, its body asked for.
  if f.d.isGuarded:
    if f.d.externLib.endsWith(".c"): ctx.prog.sources.incl ctx.prog.modPaths[f.home].parentDir / f.d.externLib
    elif f.d.externLib != "": ctx.prog.libs.incl f.d.externLib
    ctx.inModule(f.home, binds): result = ctx.asGuarded(f)
    return
  if f.d.isExtern and f.d.externHeader != "":
    ctx.inModule(f.home, binds): result = ctx.asForeign(f)
    return
  if f.d.isExtern and f.d.shimModule != "":
    ctx.inModule(f.home, binds): result = ctx.asShim(f, f.d.shimModule)
    return
  result = ctx.instanceName(f, binds, providers)
  let moved = twin and ctx.movedParamOf(f) != ""
  if moved: result = movedName(result)
  if result in ctx.prog.done: return
  ctx.prog.done.incl result
  let byRef = moved or ctx.movedParamOf(f) == ""
  ctx.inModule(f.home, binds):
    ctx.prog.protos.add "static " & ctx.signature(f, result, byRef) & ";\n"
  ctx.prog.jobs.add Job(kind: if f.d.isExtern: jkExtern else: jkFn, fn: f,
                        cname: result, moved: moved, subst: binds,
                        providers: providers)

proc requestValidator*(ctx: var CCodegenCtx, typeName: string): string =
  ## The fn that checks an invariant-carrying type's value (spec 4.7).
  let d = ctx.res.typeDecls[typeName]
  result = "validateˑ" & cName(typeName)
  if result in ctx.prog.done: return
  ctx.prog.done.incl result
  ctx.prog.protos.add "static void " & result & "(" & ctx.cType(Type(kind: tkNamed,
    name: typeName)) & " self);\n"
  let home = if d.origin != NoModule: d.origin else: ctx.res.typeHomes[typeName]
  ctx.prog.jobs.add Job(kind: jkValidate, cname: result, fn: FnEntry(d: d, home: home))

proc hasInvariants*(ctx: CCodegenCtx, typeName: string): bool =
  let d = ctx.res.typeDecls.getOrDefault(typeName)
  d != nil and d.kind == dkType and declHasInvariants(d)

proc fnRef*(ctx: var CCodegenCtx, f: FnEntry, want: Type): string =
  ## A fn named as a value. `want` is the closed fn type of the place.
  var binds: Table[string, Type]
  if f.d.fnGenerics.len > 0:
    if want != nil and want.kind == tkFunc:
      for i, p in f.d.fnParams:
        if i < want.params.len: ctx.bindType(p.typ, want.params[i], f.d.fnGenerics, binds)
      ctx.bindType(f.d.fnReturnType, want.result, f.d.fnGenerics, binds)
    for g in f.d.fnGenerics:
      if g notin binds: cUnsupported("a reference to the generic fn '" & f.name.writtenSpelling & "'")
  ctx.requestFn(f, binds)
