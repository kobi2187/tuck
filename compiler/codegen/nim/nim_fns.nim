# compiler/codegen/nim/nim_fns.nim
#
# Functions: a fn's header and parameters, the return context its body
# emits under, memo wrappers, member fns, tasks and their stackless frames,
# fn signature types, the forward declarations a module opens with, pending
# stubs, and the error handler a module's `on error` becomes.

import std/[strutils, sets, tables]
import ../../[ast, mangle, resolution, ast_query, codegen_common, concurrency]
import ./nim_type, ./nim_ctx, ./nim_stages, ./nim_expr

proc genPendingStub*(d: Decl): string =
  ## A `pending` fn as a Nim stub that names itself on stderr when called, and
  ## then does what the error policy says (`PendingPlan`). One generic parameter per declared one, so any argument types
  ## the checker accepted still compile — a pending signature may name types
  ## nothing declares yet.
  # A call site spreads a record payload into one argument per field, as it
  # does for any fn (`{a: 1, b: "x"} put` is `put(1, "x")`), so the stub takes
  # them the same way. One `payload: T` used to absorb a one-field call only:
  # a second field was "extra argument given" (issue #70, found by --mock).
  let fnNameSanitized = d.name.replace(".", "_").replace("::", "_")
  let retTypeStr = if d.fnReturnType != nil: genType(d.fnReturnType) else: "void"
  var gens, ps: seq[string]
  for i in 0 ..< d.fnParams.len:
    gens.add "T" & $i
    ps.add "p" & $i & ": T" & $i
  let paramStr = if ps.len > 0: "[" & gens.join(", ") & "](" & ps.join(", ") & ")"
                 else: "()"
  let gives = case stubGives(d)
    of sgNothing, sgMadeUp: ""     # `result` is already the zero
    of sgError: "  result.status = tsErr\n  result.err = errCode(\"" & PendingErrName & "\")\n"
    of sgAbsent: "  result.status = tsAbsent\n"
  return "proc " & fnNameSanitized & "*" & paramStr & ": " & retTypeStr &
         " =\n  tuckPending(" & stubCallArgs(d.writtenName, d.pendingPlan) & ")\n" & gives

proc fnHeaderNim*(name, genericStr: string, params: seq[string],
                  retTypeStr, inlineStr: string, exported = true): string =
  ## A fn's Nim signature, without the trailing ` =`. Shared by the definition
  ## and by the forward declaration emitNim writes ahead of the body, so the
  ## two cannot drift — Nim rejects a forward declaration whose signature
  ## differs from its definition by so much as a pragma.
  ##
  ## `exported` is the `public:` block reaching the emitted artifact (spec
  ## 2.3c): a name the module does not export gets no `*`, so it is invisible
  ## outside the emitted Nim module too, not merely to the Tuck checker.
  ## Defaults true — a module with no public block exports everything.
  "proc " & name & (if exported: "*" else: "") & genericStr &
    "(" & params.join(", ") & "): " & retTypeStr & inlineStr

proc nimFnParams*(res: Resolution, m: Module, d: Decl): seq[string] =
  ## The emitted parameter list, built ONCE — genFnDecl and fnForwardDecls
  ## both need it and Nim requires them to agree exactly, so a `sink` added
  ## to one and not the other is "type mismatch" on the forward declaration.
  ##
  ## PARAMS ARE NEVER `var`. In Nim, `var` on a parameter is not write
  ## permission — it is a by-reference pass — so emitting it for every record
  ## param meant a callee could write through to the CALLER's record, which
  ## spec §7.1 says is impossible. A fn that read like a preview
  ## (`{acct, fee} afterFee`) silently withdrew the money. Dropping it is
  ## free: verified in the emitted C, a `var Big` param and a plain `Big`
  ## param have byte-identical signatures (both `Big*`). The exception is
  ## `self` in an object member, emitted by genMemberFn below.
  ##
  ## A parameter the body OWNS (rule P: `Decl.ownedParams`, written by the
  ## ownership rules on the tree every backend prints) is still declared
  ## plain; the body adopts it (`adoptedParams`) and the rules' drop at the
  ## end of the scope frees it, as in Odin and D.
  for p in d.fnParams:
    let byRef = if p.name in d.refParams: "var " else: ""
    result.add(p.name & ": " & byRef & genType(p.typ))

proc adoptedParams(d: Decl, ind: string): string =
  ## `var x = tuckBits(x)` for each parameter the body owns: a variable of
  ## its own holding the caller's bits (Nim's parameters are not writable, and
  ## the body moves out of it and drops it). The caller copied or moved the
  ## value in; a plain `var x = x` would copy it again and lose the original.
  for p in d.fnParams:
    if p.name in d.ownedParams:
      result.add(ind & "var " & p.name & " = tuckBits(" & p.name & ")\n")

proc groupMixins(ctx: CodegenCtx, d: Decl): string =
  ## `mixin` for every requirement a group-bounded generic may call.
  ##
  ## Nim binds symbols in a generic body at DEFINITION scope. A group's whole
  ## point is that the satisfying fn arrives from somewhere the abstraction
  ## does not know — so the module declaring `fn smallerOf[T: Sortable]` has
  ## no `compare` in scope and Nim answers "undeclared identifier". `mixin`
  ## marks the name open: resolution moves to each INSTANTIATION site, where
  ## the concrete type's provider is visible. That is exactly what a group
  ## bound means, so the mapping is one-to-one.
  ##
  ## Deliberately NOT the Odin/D approach of importing the provider's module.
  ## Importing works for them, but it makes the abstraction depend on its
  ## implementations, and it CANNOT work when the provider imports the
  ## abstraction back — a plain arrangement (`compare` needs the group's
  ## `Order`) that Odin rejects outright as a cyclic import. `mixin` adds no
  ## import at all, so it is correct in both shapes.
  if d.kind != dkFn or d.fnGenericBounds.len == 0: return ""
  var names: seq[string]
  for bounds in d.fnGenericBounds:
    for b in bounds:
      let gname = groupNameOf(b)
      if gname == "": continue
      var g = ctx.module.findDecl(dkGroup, gname)
      if g == nil:
        for _, im in ctx.realModules:
          g = im.findDecl(dkGroup, gname)
          if g != nil: break
      if g == nil: continue
      for want in g.groupMembers:
        if want == nil or want.kind != dkFn: continue
        let n = mangleName(want.name, nkFn)
        if n notin names: names.add(n)
  if names.len == 0: return ""
  "  mixin " & names.join(", ") & "\n"

proc enterReturnContext(ctx: var CodegenCtx, retType: Type) =
  ## What a `return` inside this fn's body must know: whether results are
  ## wrapped (`!T`/`?T`), whether a bare return means absence, the payload
  ## type, and the invariant-carrying type to validate, if any.
  let (bw, binner, binnerT) = bangInfo(retType)
  ctx.retWrapped = bw
  ctx.retAbsentCapable = absentCapable(retType)
  ctx.retInnerNim = binner
  ctx.retInnerT = binnerT
  ctx.retInvName =
    if not bw and retType != nil and retType.kind == tkNamed and
       ctx.index.hasInvariants(retType.name): retType.name
    else: ""

proc leaveReturnContext(ctx: var CodegenCtx) =
  ## Undoes `enterReturnContext` after a fn body — all five fields, as Odin's
  ## and D's twins do. (This reset two of them; harmless only because every
  ## fn sets all five on entry.)
  ctx.retWrapped = false
  ctx.retAbsentCapable = false
  ctx.retInnerNim = ""
  ctx.retInnerT = nil
  ctx.retInvName = ""

proc genMemoWrapper(ctx: var CodegenCtx, d: Decl, header: string): string =
  ## `fn memo(N) f`: `f` consults a per-thread cache before calling the raw
  ## body. Bounded: N direct-mapped slots, a collision overwrites. Unbounded:
  ## a table. The cast is the one place a `[pure]` fn is allowed to write
  ## state: the cache is invisible to callers (same arguments, same answer).
  let v = memoVar(d)
  let raw = d.name.replace(".", "_") & MemoRawSuffix
  var types, names: seq[string]
  for p in d.fnParams:
    types.add genType(p.typ)
    names.add p.name
  let retT = genType(d.fnReturnType)
  let call = raw & "(" & names.join(", ") & ")"
  let key = if names.len == 1: names[0] else: "(" & names.join(", ") & ")"
  let keyT = if types.len == 1: types[0] else: "(" & types.join(", ") & ")"
  let direct = memoDirectSize(d)
  if direct > 0:
    let idx = memoIndexExpr(d, proc (n: string, isBool: bool, half: int): string =
      if isBool: "ord(" & n & ")"
      elif half > 0: "(int(" & n & ") + " & $half & ")"
      else: "int(" & n & ")")
    return "type " & v & "Slot = object\n    used: bool\n    r: " & retT &
      "\nvar " & v & " {.threadvar.}: array[" & $direct & ", " & v & "Slot]\n" &
      header & " =\n  {.cast(noSideEffect).}:\n" &
      "    let slot = " & idx & "\n" &
      "    if " & v & "[slot].used: return " & v & "[slot].r\n" &
      "    result = " & call & "\n" &
      "    " & v & "[slot].used = true\n    " & v & "[slot].r = result\n"
  if d.memoSize == 0:
    return "var " & v & " {.threadvar.}: TuckMemoTable[" & keyT & ", " & retT &
      "]\n" & header & " =\n  {.cast(noSideEffect).}:\n" &
      "    var hit: " & retT & "\n" &
      "    if tuckMemoGet(" & v & ", " & key & ", hit): return hit\n" &
      "    result = " & call & "\n" &
      "    tuckMemoPut(" & v & ", " & key & ", result)\n"
  var fields, cmp, mix: seq[string]
  for i in 0 ..< names.len:
    fields.add "    k" & $i & ": " & types[i] & "\n"
    cmp.add v & "[slot].k" & $i & " == " & names[i]
    mix.add "h = tuckMemoMix(h, " & names[i] & ")"
  var assign: seq[string]
  for i in 0 ..< names.len:
    assign.add "      " & v & "[slot].k" & $i & " = " & names[i] & "\n"
  return "type " & v & "Slot = object\n    used: bool\n" & fields.join("") &
    "    r: " & retT & "\nvar " & v & " {.threadvar.}: array[" & $d.memoSize &
    ", " & v & "Slot]\n" & header & " =\n  {.cast(noSideEffect).}:\n" &
    "    var h = 14695981039346656037'u64\n    " & mix.join("\n    ") & "\n" &
    "    let slot = int(h mod " & $d.memoSize & "'u64)\n" &
    "    if " & v & "[slot].used and " & cmp.join(" and ") &
    ": return " & v & "[slot].r\n" &
    "    result = " & call & "\n" &
    "    " & v & "[slot].used = true\n" & assign.join("").replace("      ", "    ") &
    "    " & v & "[slot].r = result\n"

proc genFnDecl*(ctx: var CodegenCtx, d: Decl): string =
  ## A fn as a Nim proc: header (generics, `{.inline.}`, export marker), mixin
  ## grouping, and the body with its tail return made explicit. Sets the ctx's
  ## return-carrier fields for the body's return sites and restores the
  ## scope's defined vars afterwards.
  if d.isPending:
    return genPendingStub(d)
  if d.isMemo:
    let rawText = ctx.genFnDecl(memoRawDecl(d))
    let params = nimFnParams(ctx.res, ctx.module, d)
    let ret = if d.fnReturnType != nil: genType(d.fnReturnType) else: "void"
    let header = fnHeaderNim(d.name.replace(".", "_"), "", params, ret,
                             nimFnPragmas(d), isExportedDecl(ctx.module, d))
    return rawText & genMemoWrapper(ctx, d, header)
  ctx.currentParams = paramFields(d)
  let fnNameSanitized = d.name.replace(".", "_")
  let params = nimFnParams(ctx.res, ctx.module, d)
  let retTypeStr = if d.fnReturnType != nil: genType(d.fnReturnType) else: "void"
  # Generic fns pass their type params straight through — Nim monomorphizes
  let genericStr = if d.fnGenerics.len > 0: "[" & d.fnGenerics.join(", ") & "]" else: ""
  let inlineStr = nimFnPragmas(d)
  let header = fnHeaderNim(fnNameSanitized, genericStr, params, retTypeStr,
                           inlineStr,
                           isExportedDecl(ctx.module, d)) & " ="
  let oldVars = ctx.definedVars
  for p in d.fnParams:
    ctx.definedVars.incl(p.name)
  let oldIndent = ctx.indent
  ctx.enterReturnContext(d.fnReturnType)
  let bodyStr = adoptedParams(d, "  ".repeat(ctx.indent + 1)) &
                ctx.genFnBody(d.fnBody, "  ".repeat(ctx.indent))
  ctx.indent = oldIndent
  ctx.leaveReturnContext()
  ctx.definedVars = oldVars
  let depthDecl = if d.fnDepth > 0: "var " & depthVar(d) & " {.threadvar.}: int\n"
                  else: ""
  let depthIn = if d.fnDepth > 0:
                  let v = depthVar(d)
                  let ind = "  ".repeat(ctx.indent + 1)
                  ind & v & " += 1\n" & ind & "defer: " & v & " -= 1\n" &
                    ind & "if " & v & " > " & $d.fnDepth &
                    ": tuckDepthExceeded(\"" & depthDisplayName(d) & "\", " &
                    $d.fnDepth & ")\n"
                else: ""
  return depthDecl & header & "\n" & groupMixins(ctx, d) & depthIn & bodyStr & "\n"

proc memberAsFn(res: Resolution, m: Decl, objName: string): Decl =
  ## Object member `m` as the top-level proc Nim gets for it.
  ##
  ## lowering.normalizeSelf has already given the member its `self`
  ## parameter, and rewrite.bindSelf resolved `Self` to the object. What is
  ## left here is the one thing that is a NIM question: a member that
  ## changes its object takes `self: var T`, so the change reaches the
  ## caller's value; one that only reads takes `self: T`, so it may be called
  ## on a parameter or a `let` (typecheck.checkSelfWrites, ruled 2026-09-28).
  var params = m.fnParams
  for i in 0 ..< params.len:
    if params[i].name == "self" and writesSelf(res, m):
      params[i].typ = Type(span: m.span, kind: tkNamed,
                           name: "var " & objName)
  # QUALIFIED, like Odin and D. Nim overloads on the self parameter's type so
  # a bare `noise` compiled, but a bare name also collided with a top-level
  # `noise` at mangling time and silently called the wrong one (#50). One
  # naming rule across the three makes that collision impossible instead of
  # resolving it by precedence.
  Decl(span: m.span, kind: dkFn, name: memberProcName(objName, m.name),
       fnParams: params, fnReturnType: m.fnReturnType, fnBody: m.fnBody,
       fnEffects: m.fnEffects, fnGenerics: m.fnGenerics,
       fnDepth: m.fnDepth, ownedParams: m.ownedParams)

proc genMemberFn*(ctx: var CodegenCtx, m: Decl, objName: string): string =
  ## An object member as a top-level proc (`memberAsFn`).
  ctx.genFnDecl(memberAsFn(ctx.res, m, objName))

proc genFrameDecl*(ctx: var CodegenCtx, d: Decl): string =
  ## Under --concurrency:stackless (#216): the frame form of a task or of a
  ## fn that can pause, with the return shape set as for its ordinary body.
  ctx.currentParams = paramFields(d)
  (ctx.retWrapped, ctx.retInnerNim, ctx.retInnerT) = bangInfo(d.fnReturnType)
  ctx.retAbsentCapable = absentCapable(d.fnReturnType)
  result = ctx.genFrameForm(d)
  ctx.retWrapped = false
  ctx.retAbsentCapable = false

proc genTaskDecl*(ctx: var CodegenCtx, d: Decl): string =
  ## A task is a fn whose body runs on the scheduler: inside it, [io] calls
  ## become async yields (ctx.inTask), which is the only reason it is not
  ## just genFnDecl. Under stackless it is a frame and stages instead.
  if d.isFrameDecl: return ctx.genFrameDecl(d)
  ctx.currentParams = paramFields(d)
  var params: seq[string]
  for p in d.fnParams:
    params.add(p.name & ": " & genType(p.typ))
  let retTypeStr = if d.fnReturnType != nil: genType(d.fnReturnType) else: "void"
  let header = "proc " & d.name & "*(" & params.join(", ") & "): " &
               retTypeStr & " ="
  let oldVars = ctx.definedVars
  for p in d.fnParams: ctx.definedVars.incl(p.name)
  let oldIndent = ctx.indent
  let oldInTask = ctx.inTask
  (ctx.retWrapped, ctx.retInnerNim, ctx.retInnerT) = bangInfo(d.fnReturnType)
  ctx.retAbsentCapable = absentCapable(d.fnReturnType)
  ctx.inTask = true
  # A task lowers to a proc, so its body needs no scope of its own either.
  let bodyStr = adoptedParams(d, "  ".repeat(ctx.indent + 1)) &
                ctx.genFnBody(d.fnBody, "  ".repeat(ctx.indent))
  ctx.inTask = oldInTask
  ctx.indent = oldIndent
  ctx.retWrapped = false
  ctx.retAbsentCapable = false
  ctx.definedVars = oldVars
  header & "\n" & bodyStr & "\n"

proc declaredErrNames*(ctx: CodegenCtx): seq[string] =
  ## Every "module/Enum.Variant" this module declares. Error enums are
  ## FIELDLESS sums; one with payload fields is an ordinary sum type.
  for td in ctx.module.decls:
    if td == nil or td.kind != dkType: continue
    if td.typeBody == nil or td.typeBody.kind != tkSum: continue
    var fieldless = true
    for v in td.typeBody.variants:
      if v.fields.len > 0: fieldless = false
    if not fieldless: continue
    for v in td.typeBody.variants:
      result.add(errNameFor(ctx.module, ctx.moduleName, td.writtenName, v.name))

proc genErrNameTable*(errNames: seq[string]): string =
  ## A reverse table (hash -> "module/Enum.Variant") so a report can name the
  ## error rather than print its code. The names include plain enums, which
  ## are allowed to share a code (#252), and a `case` takes each label once.
  var seen: HashSet[uint32]
  result = "proc tuckErrName*(code: uint32): string =\n  case code\n"
  for n in errNames:
    if seen.containsOrIncl(errIdCode(n)): continue
    result.add("  of errCode(\"" & n & "\"): \"" & n & "\"\n")
  result.add("  else: \"code \" & $code\n")

proc genErrHandlerBody*(ctx: var CodegenCtx, handler: Decl): string =
  ## The user's handler body, with `code` and `site` in scope as its params.
  let savedVars = ctx.definedVars
  ctx.definedVars.incl("code")
  ctx.definedVars.incl("site")
  # A handler body is a PROC body — genFnBody, not genIndented, so it does not
  # get the `if true:` scope that a nested block needs.
  result = ctx.genFnBody(handler.fnBody, "  ".repeat(ctx.indent))
  ctx.definedVars = savedVars
  if result.strip() == "" or result.strip() == "discard": result = ""

proc genErrHandler*(ctx: var CodegenCtx, d: Decl): string =
  ## Global handler: rt logger first (errors are always visible), then the
  ## user's handler body. Emitted by the application only; a library's own
  ## block is inert when it is imported (ruling 2026-11-22). The application
  ## registers it with the runtime at module init, which is how a partial
  ## library's shortcut sites reach it (`tuckRouteUnhandled`).
  if not isPolicyEntry(ctx.res, ctx.module): return ""
  let errNames = ctx.declaredErrNames()
  if errNames.len > 0: result.add(genErrNameTable(errNames & PendingErrName))
  result.add("proc " & UnhandledHandlerName & "*(code: uint32, site: string) =\n" &
             "  tuckReportUnhandled(code, site)\n")
  if errNames.len > 0:
    result.add("  stderr.writeLine(\"TUCK ERROR NAME: \" & tuckErrName(code))\n")
  if d.errHandler != nil and d.errHandler.fnBody != nil:
    let body = ctx.genErrHandlerBody(d.errHandler)
    if body != "": result.add(body & "\n")
  if d.errHandler != nil:
    result.add("tuckUnhandledHook = cast[TuckUnhandledProc](" &
               UnhandledHandlerName & ")\n")

proc genFnSigType*(d: Decl): string =
  ## `fnsig NAME = {params} -> ret` → a Nim closure proc type. Named delegate
  ## for slots/callbacks; call shape already checked by the type checker.
  var params: seq[string]
  for prm in d.sigParams:
    params.add(prm.name & ": " & genType(prm.typ))
  let retStr = if d.sigReturn != nil and not
                  (d.sigReturn.kind == tkNamed and d.sigReturn.name == "void"):
                 genType(d.sigReturn)
               else: "void"
  # A C callback must be a BARE function pointer with the C calling
  # convention. Nim's default {.closure.} is a (proc, env) pair — the C
  # compiler rejects it outright ("cannot convert struct <anonymous> to
  # int (*)(int, int)"), and a captured environment has nowhere to live on
  # the C side anyway, so C callbacks are necessarily non-capturing.
  let conv = if d.sigIsCCallback: "{.cdecl.}" else: "{.closure.}"
  let sGen = if d.sigGenerics.len > 0: "[" & d.sigGenerics.join(", ") & "]" else: ""
  return "type " & d.name & "*" & sGen & " = proc(" & params.join(", ") &
         "): " & retStr & " " & conv & "\n"

proc forwardDecl(m: Module, d: Decl): string =
  ## The header of `d` alone.
  let ret = if d.fnReturnType != nil: genType(d.fnReturnType) else: "void"
  let gen = if d.fnGenerics.len > 0: "[" & d.fnGenerics.join(", ") & "]" else: ""
  fnHeaderNim(d.name.replace(".", "_"), gen, nimFnParams(semLayer, m, d), ret,
              nimFnPragmas(d), isExportedDecl(m, d)) & "\n"

proc fnForwardDecls*(m: Module): string =
  ## Forward-declare every top-level fn, so a call may precede its definition.
  ##
  ## `{.experimental: "codeReordering".}` was carrying this, and it does NOT
  ## carry mutually recursive PROCS: `isEven` calling `isOdd` declared below it
  ## reported `undeclared identifier: 'tuck_isOdd'`. Odin and D resolve
  ## top-level declarations order-independently and never had the problem, so
  ## a pair of mutually recursive fns compiled on two backends out of three.
  ##
  ## The pragma stays for TYPES, which is what emitNim's comment there is
  ## about, and which it does handle.
  ##
  ## An object's members are procs too, and two that call each other were the
  ## same undeclared identifier (A227).
  for d in m.decls(dkFn):
    if not (d.isPending or d.isExtern): result.add forwardDecl(m, d)
  for d in m.decls(dkObject):
    if isImportedCopy(d): continue
    for mem in d.objMembers:
      if mem != nil and mem.kind == dkFn and not mem.isPending:
        result.add forwardDecl(m, memberAsFn(semLayer, mem, d.name))
  if result.len > 0: result.add("\n")
