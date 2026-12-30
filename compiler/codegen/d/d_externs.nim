# compiler/codegen/d/d_externs.nim
#
# Foreign code: C bindings, C types, forwarders to runtime and impl fns, extern and `mixin` blocks.

import std/[strutils, sets, tables, sequtils]
import ../../[ast, ast_query, codegen_common, extern_bufs]
import ./d_ctx, ./d_expr
import ./d_fns

proc dExternTodo*(mem: Decl): string =
  ## Why this extern cannot emit a binding yet, or "" when it can. A TODO
  ## comment is visible in the output, and the D compiler names the missing
  ## symbol only if a call site actually references it — loud where it
  ## matters, without blocking every program that merely imports the module.
  ##
  ## THREE KINDS OF EXTERN, and they are not interchangeable:
  ##   1. runtime  — no header, no impl: implemented by tuck_rt (forwarder)
  ##   2. C FFI    — `header:` names a real C header: a native binding
  ##   3. shim     — `impl: <backend> "module"`: a BACKEND-LANGUAGE module
  ## Only the third is still unhandled here, and only when it names no `d`
  ## module — there is nothing for this backend to point at.
  if mem.externImpl.len > 0:
    var hasD = false
    for (backend, _) in mem.externImpl:
      if backend == "d": hasD = true
    if not hasD:
      return "// D backend TODO: extern " & mem.name &
             " needs an `impl: d \"...\"` module\n"
  ""

proc genDCBinding*(ctx: var DCodegenCtx, mem: Decl): string =
  ## A real C symbol (spec: `extern [c, header: "zlib.h"]`). D declares the
  ## prototype with the C calling convention and the linker resolves it —
  ## the identical construct to Nim's {.importc, header.} and Odin's
  ## `foreign` block, and simpler than either: D needs no header include,
  ## because the declaration IS the binding.
  ##
  ## `[emit: "c_fn"]` names the C symbol when it differs from the Tuck name;
  ## `pragma(mangle)` is what keeps the D-side name while linking against
  ## the C one.
  var params: seq[string]
  for prm in mem.fnParams:
    params.add(ctx.dType(prm.typ) & " " & prm.name)
  let retStr = ctx.dType(mem.fnReturnType)
  # The library this symbol lives in, collected for a top-level pragma(lib).
  # A vendored `.c` is compiled to an object by the driver (as the Nim
  # backend takes it via {.compile.}), so link the object.
  if mem.externLib != "":
    ctx.cLibs.incl(if mem.externLib.endsWith(".c"):
                     mem.externLib[0 ..< mem.externLib.len - 2] & ".o"
                   else: mem.externLib)
  let cName = if mem.externEmit != "": mem.externEmit else: mem.name
  let mangle = if cName != mem.name:
                 " pragma(mangle, \"" & cName & "\")"
               else: ""
  "extern (C)" & mangle & " " & retStr & " " & mem.name & "(" &
    params.join(", ") & ");\n"

proc guardedDParam(ctx: var DCodegenCtx, m: Decl, p: Param,
                   prelude, args, after: var seq[string]): string =
  ## One of a guarded C fn's own parameters, as its prototype takes it, with
  ## what the wrapper does for it.
  let role = bufRole(p.typ)
  if role != "":
    let names = ", \"" & m.name & "\", \"" & p.name & "\")"   # for a fault's message
    let fill = if role == "BufRead": "rt.tuckRegionIn(" & p.name & names
               else: "rt.tuckRegionOut(" & p.name & names
    prelude.add("    auto tuckˑgˑ" & p.name & " = " & fill & ";")
    args.add("tuckˑgˑ" & p.name & ".start")
    after.add("    rt.tuckRegionDrop(tuckˑgˑ" & p.name & ");")
    return (if role == "BufRead": "const(ubyte)* " else: "ubyte* ") & p.name
  let t = ctx.dType(p.typ)
  let owner = m.sizeOwner(p.name)
  if owner == "":
    args.add(p.name)
  elif m.lengthByAddress and p.name == m.externLength:
    prelude.add("    " & t & " tuckˑgˑlength = cast(" & t & ") tuckˑgˑ" & owner & ".size;")
    args.add("&tuckˑgˑlength")
    return t & "* " & p.name
  else:
    args.add("cast(" & t & ") tuckˑgˑ" & owner & ".size")
  t & " " & p.name

proc genGuardedD*(ctx: var DCodegenCtx, mem: Decl): string =
  ## A C fn taking a guarded buffer (extern_bufs): its prototype under a name
  ## of its own, and the fn Tuck calls, which maps each buffer for the call,
  ## passes C the pointers and sizes, takes back the bytes C wrote when their
  ## length fits, and drops the pages.
  let raw = "tuckˑrawˑ" & mem.name
  let cName = if mem.externEmit != "": mem.externEmit else: mem.name
  let ret = mem.externRawReturn
  if mem.externLib != "":
    ctx.cLibs.incl(if mem.externLib.endsWith(".c"):
                     mem.externLib[0 ..< mem.externLib.len - 2] & ".o"
                   else: mem.externLib)
  var rawParams, prelude, args, after: seq[string]
  for p in mem.externRawParams:
    rawParams.add(ctx.guardedDParam(mem, p, prelude, args, after))
  let retStr = if ret.returnsNothing: "void" else: ctx.dType(ret)
  result = "extern (C) pragma(mangle, \"" & cName & "\") " & retStr & " " & raw & "(" &
           rawParams.join(", ") & ");\n"
  var shown: seq[string]
  for p in mem.fnParams: shown.add(ctx.dType(p.typ) & " " & p.name)
  let shownRet = if mem.fnReturnType.returnsNothing: "void" else: ctx.dType(mem.fnReturnType)
  result.add shownRet & " " & mem.name & "(" & shown.join(", ") & ") {\n"
  result.add prelude.join("\n") & "\n"
  let call = raw & "(" & args.join(", ") & ");"
  result.add(if ret.returnsNothing: "    " & call & "\n" else: "    auto tuckˑgˑanswer = " & call & "\n")
  if mem.externGives != "":
    let length = if mem.lengthByAddress: "cast(ulong) tuckˑgˑlength" else: "cast(ulong) tuckˑgˑanswer"
    result.add "    " & shownRet & " tuckˑgˑout;\n"
    result.add "    tuckˑgˑout." & mem.externGives & " = rt.tuckRegionTake(tuckˑgˑ" &
               mem.externGives & ", " & length & ");\n"
    if not ret.returnsNothing: result.add "    tuckˑgˑout.result = tuckˑgˑanswer;\n"
  result.add after.join("\n") & "\n"
  if mem.externGives != "": result.add "    return tuckˑgˑout;\n"
  elif not ret.returnsNothing: result.add "    return tuckˑgˑanswer;\n"
  result.add "}\n"

proc externShapeArg*(ctx: var DCodegenCtx, ret: Type, retStr: string): string =
  ## A record-returning extern hands the runtime the shape to FILL, as a
  ## template argument: the struct was hoisted by this module, so the
  ## runtime cannot name it (see tuck_rt.d's tuckRec). "" when the return
  ## carries no record and the runtime's own type suffices.
  if ret != nil and ret.kind == tkRecord:
    return "!(" & retStr & ")"
  let payload = bangInner(ret)
  if payload != nil and payload.kind == tkRecord:
    return "!(rt.TuckResult!(" & ctx.dType(payload) & "))"
  ""

proc genDImplFwd*(ctx: var DCodegenCtx, mem: Decl, module: string): string =
  ## `impl: d "..."` — the bodies live in a named D module rather than the
  ## runtime. Mirrors genImplForwarders (odin_externs.nim): a local
  ## forwarder into the aliased module, so call sites read exactly like
  ## Nim's/Odin's own bare-name reach. `tuck.nim`'s D build step adds the
  ## module's directory as an extra dmd `-I`, since a D `import` is a bare
  ## module name, not a path — there is nothing to rebase or copy here.
  let alias = dImplAlias(module)
  ctx.implMods[alias] = module
  let retStr = ctx.dType(mem.fnReturnType)
  var args: seq[string]
  for p in mem.fnParams: args.add(p.name)
  let call = alias & "." & mem.name & "(" & args.join(", ") & ")"
  let body = if retStr == "void": call else: "return " & call
  retStr & " " & mem.name & "(" & ctx.genDParams(mem.fnParams) & ") {\n" &
    "    " & body & ";\n" & "}\n"

proc genDCType*(ctx: var DCodegenCtx, mem: Decl): string =
  ## A C type declared inside an `extern [c, header: ...]` block.
  ##
  ## A FIELDLESS one is an opaque handle — `typedef struct Foo Foo;` with no
  ## definition — so its size is unknown and it can only be held as a
  ## pointer. D spells that as an incomplete struct plus an alias to a
  ## pointer at it, the same shape Nim's {.incompleteStruct.} + `ptr` gives.
  ##
  ## A struct WITH fields is declared field-for-field with the C calling
  ## convention, so it passes by value with the C ABI.
  if mem.typeBody == nil: return ""
  # A C ENUM: `type Op = {OP_ADD = 10, ...}`. D's enum with explicit values
  # is the identical construct, and extern(C) fixes its underlying type to
  # the C one.
  if mem.typeBody.kind == tkSum:
    var tags: seq[string]
    for v in mem.typeBody.variants:
      tags.add(if v.value != "": v.name & " = " & v.value else: v.name)
    return "extern (C) enum " & mem.name & " { " & tags.join(", ") & " }\n"
  if mem.typeBody.kind != tkRecord: return ""
  if mem.typeBody.fields.len == 0:
    return "struct " & mem.name & "Obj;\n" &
           "alias " & mem.name & " = " & mem.name & "Obj*;\n"
  var res = "extern (C) struct " & mem.name & " {\n"
  for f in mem.typeBody.fields:
    res.add("    " & ctx.dType(f.typ) & " " & f.name & ";\n")
  res.add("}\n")
  res

proc genDExternFwd*(ctx: var DCodegenCtx, mem: Decl): string =
  ## An rt-implemented extern emits a forwarder calling `rt.<name>` — D has
  ## no cross-module scope merge that would make the bare name resolve.
  if mem.kind != dkFn: return ""
  for (backend, module) in mem.externImpl:
    if backend == "d": return ctx.genDImplFwd(mem, module)
  let todo = dExternTodo(mem)
  if todo != "": return todo
  # A C-header extern binds a real symbol rather than forwarding to tuck_rt.
  if mem.isGuarded: return ctx.genGuardedD(mem)
  if mem.externHeader != "": return ctx.genDCBinding(mem)
  # The app supplies it (`--lib`): the library entry defines it.
  if mem.name in libHostImports: return ""
  let ret = mem.fnReturnType
  let retStr = ctx.dType(ret)
  let emitName = if mem.externEmit != "": mem.externEmit else: mem.name
  # A generic extern (`fn toStr[T]`) forwards as a D function template —
  # the same construct the runtime's own toStr(T)(T) already is.
  let tmplParams = if mem.fnGenerics.len > 0:
                     "(" & mem.fnGenerics.join(", ") & ")"
                   else: ""
  var args: seq[string]
  for p in mem.fnParams: args.add(p.name)
  let call = if mem.isBitCast:   # no runtime carries it: the forwarder is the cast
               "rt.tuckBits!(" & retStr & ")(" & args[0] & ")"
             else: "rt." & emitName & ctx.externShapeArg(ret, retStr) &
                   "(" & args.join(", ") & ")"
  let body = if retStr == "void": call else: "return " & call
  retStr & " " & mem.name & tmplParams & "(" &
    ctx.genDParams(mem.fnParams, templated = mem.fnGenerics.len > 0) & ") {\n" & "    " & body & ";\n" & "}\n"

proc genDExternBlock*(ctx: var DCodegenCtx, d: Decl): string =
  ## An `extern` block: C structs and callback signatures become D types, and
  ## each fn becomes a forwarder to the runtime, an `impl: d` module, or a
  ## C-header binding (`genDExternFwd` decides).
  for mem in d.mixinMembers:
    if mem == nil: continue
    # A C struct or callback signature declared in the block, not a fn.
    if mem.kind == dkType:
      let t = ctx.genDCType(mem)
      if t != "": result.add(t & "\n")
      continue
    if mem.kind == dkFnSig:
      result.add(ctx.genDFnSig(mem) & "\n")
      continue
    let code = ctx.genDExternFwd(mem)
    if code != "": result.add(code & "\n")

proc genDMixinBlock*(ctx: var DCodegenCtx, d: Decl): string =
  ## A `mixin` is a named bucket of functions (spec §5.1), not a type.
  ##
  ## A member taking `self` MATERIALISES on every object that composes it —
  ## lowering.composeObject has already spliced it in there — so emitting it
  ## again here would define the same function twice. What is left is a
  ## member that takes no self: an ordinary free function that happens to be
  ## filed under a mixin.
  for mem in d.mixinMembers:
    if mem == nil or mem.kind != dkFn: continue
    if mem.isPending or mem.fnBody == nil or takesSelf(mem): continue
    result.add(ctx.genDFnDecl(mem) & "\n")
