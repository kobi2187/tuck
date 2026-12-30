# compiler/codegen/odin/odin_externs.nim
#
# Foreign code: runtime forwarders, C bindings, impl forwarders, foreign
# library blocks and `mixin` blocks.

import std/[strutils, sets, tables]
import ../../[ast, ast_query, codegen_common, extern_bufs]
import ./odin_ctx, ./odin_expr
import ./odin_fns

proc forwarderParamType*(ctx: var OdinCodegenCtx, p: Param, mem: Decl): string =
  ## A bare `fn` param on an extern (std/scheduler's `waitUntil {pred: fn}`)
  ## is a PREDICATE the runtime calls, so it needs a callable proc type —
  ## `rawptr` would not convert at the rt boundary.
  ##
  ## The `$T` marking is NOT done here — genRtForwarder does it with
  ## markFirstTypeParam, the same proc fnParamList uses. It used to be a
  ## second copy of the rule that tested for a bare named `T`, which
  ## `Seq[T]` (rendered `[dynamic]T`) is not: std/seq's `push` came out as
  ## `proc(items: [dynamic]T, value: $T)` — the sigil on the wrong param and
  ## `T` in the first one undeclared, so every backend but Nim lost `push`
  ## the moment a module imported std/seq rather than calling it bare.
  let named = p.typ != nil and p.typ.kind == tkNamed
  if named and p.typ.name == "fn": return "proc() -> bool"
  ctx.odinType(p.typ)

proc recordFromFields*(ctx: var OdinCodegenCtx, fields: seq[FieldDef],
                      source: string): string =
  ## Rebuild a record from `source`'s same-named fields — the runtime's shape
  ## and this module's hoisted shape agree on names, not on identity.
  var args: seq[string]
  for f in fields: args.add(f.name & " = " & source & "." & f.name)
  recStructName(ctx, fields) & "{" & args.join(", ") & "}"

proc forwardWrappedRecord*(ctx: var OdinCodegenCtx, innerT: Type,
                          callStr, retTypeStr, ind: string): string =
  ## Convert TuckResult(RuntimeShape) -> TuckResult(ModuleShape) field by field.
  ind & "\tr := " & callStr & "\n" &
    ind & "\tres: " & retTypeStr & "\n" &
    ind & "\tres.status = r.status\n" &
    ind & "\tres.err = r.err\n" &
    ind & "\tif r.status == .Ok {\n" &
    ind & "\t\tres.value = " & ctx.recordFromFields(innerT.fields, "r.value") &
    "\n" & ind & "\t}\n" & ind & "\treturn res\n"

proc forwardRecord*(ctx: var OdinCodegenCtx, retT: Type,
                   callStr, ind: string): string =
  ## Plain record return: the runtime returns the single raw value, whose
  ## fields carry the same names as this module's hoisted shape.
  ind & "\traw := " & callStr & "\n" &
    ind & "\treturn " & ctx.recordFromFields(retT.fields, "raw") & "\n"

proc implAlias*(module: string): string =
  ## Package alias for an `impl: odin "..."` spec. Odin import paths use both
  ## ':' (collection separator, "core:strings") and '/' (subdirectories), and
  ## the last segment is the package name: "core:strings" -> strings,
  ## "./tuckrt/zlib_shim" -> zlib_shim.
  result = module
  if ':' in result: result = result.rsplit(':', 1)[^1]
  if '/' in result: result = result.rsplit('/', 1)[^1]

proc forwardedCall(ctx: var OdinCodegenCtx, mem: Decl, alias: string,
                   argNames: seq[string]): string =
  ## What a forwarder's body calls. `[emit: "..."]` names the REAL runtime
  ## symbol, which may differ from the name Tuck sees: std/seq's `len` binds
  ## to `rtSeqLen`, because a runtime proc called `len` is ambiguous with
  ## Nim's own. A bit cast has no runtime proc: the forwarder is the cast.
  if mem.isBitCast:
    return "transmute(" & ctx.odinType(mem.fnReturnType) & ")(" & argNames[0] & ")"
  let rtName = if mem.externEmit != "": mem.externEmit else: mem.name
  alias & "." & rtName & "(" & argNames.join(", ") & ")"

proc genRtForwarder*(ctx: var OdinCodegenCtx, mem: Decl, alias = "rt"): string =
  ## `alias` is the package the bodies live in: the runtime (`rt`) by default,
  ## or an `impl: odin "..."` package. Only the call prefix differs — the shape
  ## conversions below are the same either way, so they are not duplicated.
  let ind = "  ".repeat(ctx.indent)
  var params: seq[string]
  var argNames: seq[string]
  # A type param is inferred from the FIRST parameter that mentions it,
  # wherever it sits in that parameter's type — exactly fnParamList's rule.
  var bound: HashSet[string]
  for p in mem.fnParams:
    var ty = ctx.forwarderParamType(p, mem)
    for g in mem.fnGenerics:
      if g in bound: continue
      let marked = markFirstTypeParam(ty, g)
      if marked != ty:
        ty = marked
        bound.incl(g)
    params.add(p.name & ": " & ty)
    argNames.add(p.name)
  let callStr = ctx.forwardedCall(mem, alias, argNames)
  let (bw, _, binnerT) = ctx.odinBangInfo(mem.fnReturnType)
  let retTypeStr = if mem.fnReturnType != nil: ctx.odinType(mem.fnReturnType)
                   else: "void"
  let retStr = if retTypeStr != "void": " -> " & retTypeStr else: ""
  let header = ind & mem.name & " :: proc(" & params.join(", ") & ")" &
               retStr & " {\n"
  let body =
    if bw and binnerT != nil and binnerT.kind == tkRecord:
      ctx.forwardWrappedRecord(binnerT, callStr, retTypeStr, ind)
    elif mem.fnReturnType != nil and mem.fnReturnType.kind == tkRecord:
      ctx.forwardRecord(mem.fnReturnType, callStr, ind)
    elif retTypeStr == "void":
      ind & "\t" & callStr & "\n"
    else:
      ind & "\treturn " & callStr & "\n"
  header & body & ind & "}\n"

proc genCBinding*(ctx: var OdinCodegenCtx, m: Decl): string =
  ## One `foreign` entry. `-> ret` is omitted entirely for void; "void" is
  ## Tuck's internal sentinel, not an Odin type. [emit: "c_name"] names the
  ## real C symbol; else the Tuck name — externs are not mangled
  ## (mangle.nim:48), so m.name IS the foreign symbol.
  var params: seq[string]
  for prm in m.fnParams:
    params.add(prm.name & ": " & ctx.odinType(prm.typ))
  let retT = if m.fnReturnType != nil: ctx.odinType(m.fnReturnType) else: "void"
  let retStr = if retT == "void": "" else: " -> " & retT
  let cName = if m.externEmit != "": m.externEmit else: m.name
  "\t" & cName & " :: proc(" & params.join(", ") & ")" & retStr & " ---"

proc guardedOdinParam(ctx: var OdinCodegenCtx, m: Decl, p: Param,
                      prelude, args, after: var seq[string]): string =
  ## One of a guarded C fn's own parameters, as its `foreign` entry takes it,
  ## with what the wrapper does for it.
  let role = bufRole(p.typ)
  if role != "":
    let names = ", \"" & m.name & "\", \"" & p.name & "\")"   # for a fault's message
    let fill = if role == "BufRead": "rt.tuckRegionIn(" & p.name & names
               else: "rt.tuckRegionOut(" & p.name & names
    prelude.add("\ttuckˑgˑ" & p.name & " := " & fill)
    args.add("tuckˑgˑ" & p.name & ".start")
    after.add("\trt.tuckRegionDrop(tuckˑgˑ" & p.name & ")")
    return p.name & ": [^]u8"
  let t = ctx.odinType(p.typ)
  let owner = m.sizeOwner(p.name)
  if owner == "":
    args.add(p.name)
  elif m.lengthByAddress and p.name == m.externLength:
    prelude.add("\ttuckˑgˑlength := " & t & "(tuckˑgˑ" & owner & ".size)")
    args.add("&tuckˑgˑlength")
    return p.name & ": ^" & t
  else:
    args.add(t & "(tuckˑgˑ" & owner & ".size)")
  p.name & ": " & t

proc genGuardedOdin*(ctx: var OdinCodegenCtx, m: Decl, cBindings: var seq[string]): string =
  ## A C fn taking a guarded buffer (extern_bufs): its `foreign` entry under a
  ## name of its own, and the proc Tuck calls, which maps each buffer for the
  ## call, passes C the pointers and sizes, takes back the bytes C wrote when
  ## their length fits, and drops the pages.
  let raw = "tuckˑrawˑ" & m.name
  let cName = if m.externEmit != "": m.externEmit else: m.name
  let ret = m.externRawReturn
  var rawParams, prelude, args, after: seq[string]
  for p in m.externRawParams:
    rawParams.add(ctx.guardedOdinParam(m, p, prelude, args, after))
  let retStr = if ret.returnsNothing: "" else: " -> " & ctx.odinType(ret)
  cBindings.add("\t@(link_name = \"" & cName & "\")\n\t" & raw & " :: proc(" &
                rawParams.join(", ") & ")" & retStr & " ---")
  var shown: seq[string]
  for p in m.fnParams: shown.add(p.name & ": " & ctx.odinType(p.typ))
  let shownRet = if m.fnReturnType.returnsNothing: "" else: " -> " & ctx.odinType(m.fnReturnType)
  result = m.name & " :: proc(" & shown.join(", ") & ")" & shownRet & " {\n"
  result.add prelude.join("\n") & "\n"
  let call = raw & "(" & args.join(", ") & ")"
  result.add(if ret.returnsNothing: "\t" & call & "\n" else: "\ttuckˑgˑanswer := " & call & "\n")
  if m.externGives != "":
    let length = if m.lengthByAddress: "u64(tuckˑgˑlength)" else: "u64(tuckˑgˑanswer)"
    result.add "\ttuckˑgˑout: " & ctx.odinType(m.fnReturnType) & "\n"
    result.add "\ttuckˑgˑout." & m.externGives & " = rt.tuckRegionTake(tuckˑgˑ" &
               m.externGives & ", " & length & ")\n"
    if not ret.returnsNothing: result.add "\ttuckˑgˑout.result = tuckˑgˑanswer\n"
  result.add after.join("\n") & "\n"
  if m.externGives != "": result.add "\treturn tuckˑgˑout\n"
  elif not ret.returnsNothing: result.add "\treturn tuckˑgˑanswer\n"
  result.add "}\n"

proc genImplForwarders*(ctx: var OdinCodegenCtx, m: Decl): string =
  ## `impl: odin "..."` — the bodies live in a named Odin package rather than
  ## the runtime. Odin has no unqualified import, so a bare call to the
  ## extern's name can never resolve; emit a local forwarder into the aliased
  ## package instead, which keeps call sites identical to Nim's.
  ##
  ## An `impl:` naming only `nim` leaves nothing to emit here: that block is
  ## Nim-backend-only and Odin fails at the undeclared call, which is the
  ## honest outcome.
  for (backend, module) in m.externImpl:
    if backend != "odin": continue
    let alias = implAlias(module)
    ctx.implMods[alias] = module
    result.add(ctx.genRtForwarder(m, alias) & "\n")

proc foreignLibAlias*(cLib: string): string =
  ## A path (vendored `.a`) cannot double as the Odin alias, so the alias is
  ## derived from the file stem and the path rides along as the import spec.
  ## ".../libpoint.a" -> "point".
  if cLib == "": return "libc"   # Odin refuses `c` as a library name
  if '/' notin cLib and '.' notin cLib: return cLib
  var stem = cLib.rsplit('/', 1)[^1]
  if stem.startsWith("lib"): stem = stem[3 .. ^1]
  stem.rsplit('.', 1)[0]

proc genForeignBlock*(ctx: var OdinCodegenCtx, bindings: seq[string],
                     cLib: string): string =
  ## `foreign import <alias> "<spec>"` — mirrors tuck_coro.odin's minicoro.a.
  ## The import line itself is hoisted to the file header by emitOdin, since
  ## it is only legal at package top level.
  let libAlias = foreignLibAlias(cLib)
  ctx.foreignLibs[libAlias] = cLib
  "@(default_calling_convention=\"c\")\n" &
    "foreign " & libAlias & " {\n" & bindings.join("\n") & "\n}\n"

proc genMixinMember*(ctx: var OdinCodegenCtx, m: Decl, cBindings: var seq[string],
                    cLib: var string): string =
  ## One member of a mixin/extern/pending block. A C binding is collected
  ## rather than emitted, because Odin wants ONE `foreign <lib> { ... }` block
  ## rather than a pragma per proc the way Nim's importc works.
  if m.kind in {dkType, dkFnSig}:
    # a C struct or callback signature declared in the extern block. Odin needs
    # no pragma for the struct: it never sees the C header, it links object
    # code, so a plain struct with matching fields IS the ABI declaration. The
    # callback does need `proc "c"` — see genOdinDecl.
    return ctx.genOdinDecl(m) & "\n"
  if m.kind != dkFn: return ""
  if m.isPending: return ctx.genPendingStub(m) & "\n"
  if not m.isExtern:
    # interface contract (sig only): nothing to emit
    if m.fnBody == nil or takesSelf(m): return ""
    # a mixin is a named bucket of functions (spec 5.1) — emit them
    return ctx.genOdinDecl(m) & "\n"
  if m.externHeader != "":
    if m.externLib != "": cLib = m.externLib
    if m.isGuarded: return ctx.genGuardedOdin(m, cBindings) & "\n"
    cBindings.add(ctx.genCBinding(m))
    return ""
  if m.externImpl.len > 0: return ctx.genImplForwarders(m)
  # The app supplies it (`--lib`): the library entry defines it.
  if m.name in libHostImports: return ""
  # rt-implemented (no header, no impl): forward to the runtime. Used to be
  # gated on modPrefix != "" — a library module needs the forwarder so a
  # CROSS-module caller has something to qualify (`console.printLine`
  # reaches a real proc); the entry module was assumed never to declare its
  # own rt-implemented extern, since std/* modules normally carry those.
  # Examples 29/30 declare one directly (`openSource`, a demo async source)
  # and broke that assumption: with no forwarder, the entry module's own
  # bare call to it names nothing Odin has ever declared. The forwarder is
  # harmless here too — a plain top-level proc in package main, same as any
  # other top-level fn.
  ctx.genRtForwarder(m) & "\n"

proc genMixinBlock*(ctx: var OdinCodegenCtx, d: Decl): string =
  ## Pending blocks parse as a mixin named "pending"; emit stubs for members.
  ## Extern blocks: rt-implemented fns forward to the Odin runtime (library
  ## modules) or emit nothing (entry module); C-imported fns become an Odin
  ## `foreign` block with concrete param types.
  var cBindings: seq[string]
  var cLib = ""
  for m in d.mixinMembers:
    result.add(ctx.genMixinMember(m, cBindings, cLib))
  if cBindings.len > 0:
    result.add(ctx.genForeignBlock(cBindings, cLib))
