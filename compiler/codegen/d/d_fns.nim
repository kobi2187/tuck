# compiler/codegen/d/d_fns.nim
#
# Functions: visibility and calling convention, trailing returns, pending
# stubs (one fn or a whole block), fn signature types, tasks and their
# stackless frames, template parameter lists, provider aliases, the return
# context a body emits under, twin and memo wrappers, the fn itself, and the
# error handler.

import std/[strutils, sets]
import ../../[ast, concurrency, ast_query, codegen_common]
import ./d_ctx, ./d_stages, ./d_expr, ./d_literals

proc dVisibility*(ctx: DCodegenCtx, d: Decl, emitted: string): string =
  ## The `public:` block reaching the emitted artifact (spec 2.3c). D defaults
  ## to public at module scope, so a name the module does not export is marked
  ## `private` — invisible outside the emitted D module, not merely to the
  ## Tuck checker. "" for an exported name, and for every module with no
  ## public block, which exports everything.
  if isExportedDecl(ctx.module, d, emitted): "" else: "private "

proc dCallConv*(ctx: var DCodegenCtx, d: Decl): string =
  ## `extern (C)` when this fn is used as a C CALLBACK — a D function
  ## pointer and a C one are different types, so a plain fn's address cannot
  ## be handed to C.
  ##
  ## Matched by SHAPE against the C callback signatures the module declares,
  ## which is what the Odin backend does for the same reason.
  ## ponytail: shape match, not reference tracking. A same-shape fn that
  ## never crosses the boundary gets extern(C) harmlessly; tighten if that
  ## ever matters.
  for (mem, _) in ctx.module.cCallbackSigs(ctx.realModules):
    if mem.sigParams.len != d.fnParams.len: continue
    var same = true
    for i, sp in mem.sigParams:
      if ctx.dType(sp.typ) != ctx.dType(d.fnParams[i].typ): same = false
    if same: return "extern (C) "
  ""

proc dTrailingReturn*(body: Expr, retStr: string, indent: int): string =
  ## D rejects a value-returning function that can fall off the end, so a
  ## body the checker left open (a `...` pending hole, or a tail the checker
  ## already proved exhaustive by other means) gets a zero-value return.
  ## `typeof(return)` names the type without repeating it, so this works for
  ## a carrier, a record or a scalar alike. Odin needs the same thing and
  ## spells it `return {}` (odin_fns.ensureTrailingReturn).
  if retStr == "void": return ""
  if body != nil and body.kind == exkBlock and body.stmts.len > 0 and
     body.stmts[^1].kind in {exkReturn, exkRaise}: return ""
  "    ".repeat(indent) & "return typeof(return).init;\n"

proc genDErrHandler*(ctx: var DCodegenCtx, d: Decl): string =
  ## The `errors [policy: ...]` block's `on unhandled({code, site})` handler
  ## (spec 4.9) — an ordinary function the drop sites call.
  ##
  ## Most of this feature is STATIC: `strict` is a compile error listing
  ## every unhandled site, so a strict program reaches codegen with no drop
  ## sites at all, and the SHORTCUTS report is the checker's. What is left
  ## here is the handler itself and the call to it.
  let handler = d.errHandler
  if handler == nil: return ""   # strict: no handler, and no drop sites
  # The application's only (ruling 2026-11-22); a module constructor
  # registers it so a partial library's sites (`rt.tuckRouteUnhandled`) reach it.
  if not isPolicyEntry(ctx.res, ctx.module): return ""
  ctx.definedVars.incl("code")
  ctx.definedVars.incl("site")
  ctx.indent = 1
  var body = ctx.genDStmtOrBlock(handler.fnBody).strip()
  ctx.indent = 0
  ctx.definedVars.clear()
  # rt logger FIRST, then the user's body — the same order Nim and Odin use
  # (nim_fns.genErrHandler, odin_fns.genErrHandler). D used to
  # emit the logger only when the body was empty, so a D program with a
  # handler of its own reported nothing: an error the other two backends
  # printed was invisible here.
  if body == "" or body == ";":
    body = "rt.tuckReportUnhandled(code, site);"
  else:
    body = "rt.tuckReportUnhandled(code, site);\n    " & body
  # One shared name: the handler is emitted here but CALLED from every drop
  # site (genDDroppedResult), and the two must agree.
  "void " & UnhandledHandlerName & "(uint code, string site) {\n    " &
    body & "\n}\n" &
    "shared static this() { rt.tuckUnhandledHook = &" & UnhandledHandlerName &
    "; }\n"

proc genDPendingStub*(ctx: var DCodegenCtx, mem: Decl): string =
  ## A pending fn runs as a stub: it names itself, then does what the error
  ## policy says. Each argument rides a template param exactly like
  ## the Nim backend's generic stub, one per declared parameter.
  if mem.kind != dkFn: return ""
  let retStr = ctx.dType(mem.fnReturnType)
  var gens, ps: seq[string]
  for i in 0 ..< mem.fnParams.len:
    gens.add "T" & $i
    ps.add "T" & $i & " p" & $i
  let params = if ps.len > 0: "(" & gens.join(", ") & ")(" & ps.join(", ") & ")"
               else: "()"
  result = retStr & " " & mem.name & params & " {\n" &
           "    rt.tuckPending(" & stubCallArgs(mem.writtenName, mem.pendingPlan) & ");\n"
  case stubGives(mem)
  of sgNothing: discard
  of sgMadeUp: result.add("    return typeof(return).init;\n")
  of sgError:
    result.add("    typeof(return) r;\n    r.status = rt.TuckStatus.Err;\n    r.err = " &
               ctx.errCodeArg(PendingErrName) & ";\n    return r;\n")
  of sgAbsent:
    result.add("    typeof(return) r;\n    r.status = rt.TuckStatus.Absent;\n    return r;\n")
  result.add("}\n")

proc genDFnSig*(ctx: var DCodegenCtx, d: Decl): string =
  ## `fnsig NAME = {params} -> ret` — a named callback shape, filled by a
  ## `:fnRef` and called through.
  ##
  ## D's `function` pointer is the identical construct, and it is the RIGHT
  ## one rather than `delegate`: Tuck has no captured environment (a "closure"
  ## is a baked record whose body reads the record's own fields), so a bare
  ## pointer loses nothing and is what a C callback needs anyway. Nim has to
  ## reach for {.cdecl.} on the C path for exactly this reason.
  # A GENERIC fnsig emits NOTHING — every USE spells the substituted
  # signature inline instead (see ast_query.fnSigInstance). An alias cannot
  # carry the parameter: `alias Pred = bool function(T value)` reached dmd as
  # "undefined identifier `T`". Same answer as the Odin backend, for the same
  # reason: a fn type is structural here, so there is no nominal identity to
  # lose by erasing the name.
  if d.sigGenerics.len > 0: return ""
  var params: seq[string]
  for prm in d.sigParams:
    params.add(ctx.dType(prm.typ) & " " & prm.name)
  let retStr =
    if d.sigReturn != nil and not (d.sigReturn.kind == tkNamed and
                                   d.sigReturn.name == "void"):
      ctx.dType(d.sigReturn)
    else: "void"
  let conv = if d.sigIsCCallback: "extern (C) " else: ""
  "alias " & d.name & " = " & conv & retStr & " function(" &
    params.join(", ") & ");\n"

proc genDFrameDecl*(ctx: var DCodegenCtx, d: Decl): string =
  ## Under --concurrency:stackless (#216): the frame form of a task or of a
  ## fn that can pause, with the return shape set as for its ordinary body.
  let payload = bangInner(d.fnReturnType)
  ctx.retWrapped = payload != nil
  ctx.retAbsentCapable = absentCapable(d.fnReturnType)
  ctx.retInnerT = payload
  ctx.retInnerD =
    if payload == nil: ""
    else:
      let inner = ctx.dType(payload)
      if inner == "void": "rt.TuckUnit" else: inner
  ctx.currentParams = paramFields(d)
  result = ctx.genDFrameForm(d)
  ctx.currentParams = @[]
  ctx.retWrapped = false
  ctx.retAbsentCapable = false

proc genDTaskDecl*(ctx: var DCodegenCtx, d: Decl): string =
  ## `task name(...)` — an ordinary D function. What makes it a task is the
  ## CALL SITE: calling it schedules a coroutine, and binding its result
  ## awaits completion (spec §9.2). The body needs no marking of its own.
  if d.isFrameDecl: return ctx.genDFrameDecl(d)
  let retStr = ctx.dType(d.fnReturnType)
  # A task's return type is fallible exactly as a fn's can be, and a bare
  # `return` inside one has to produce the carrier — `return;` in a function
  # returning TuckResult is "`return` expression expected". genDFnDecl set
  # these three and genDTaskDecl did not, so every early return in a
  # `task ... -> !void` emitted D that would not compile.
  let payload = bangInner(d.fnReturnType)
  ctx.retWrapped = payload != nil
  ctx.retAbsentCapable = absentCapable(d.fnReturnType)
  ctx.retInnerT = payload
  ctx.retInnerD =
    if payload == nil: ""
    else:
      let inner = ctx.dType(payload)
      if inner == "void": "rt.TuckUnit" else: inner
  result = retStr & " " & d.name & "(" & ctx.genDParams(d.fnParams) & ") {\n"
  ctx.indent = 1
  ctx.definedVars.clear()
  ctx.currentParams = paramFields(d)
  for p in d.fnParams:
    ctx.definedVars.incl(p.name)
  result.add(ctx.genDStmtOrBlock(d.fnBody))
  result.add(dTrailingReturn(d.fnBody, retStr, 1))
  ctx.indent = 0
  ctx.currentParams = @[]
  ctx.retWrapped = false
  ctx.retAbsentCapable = false
  ctx.retInnerT = nil
  ctx.retInnerD = ""
  result.add("}\n")

proc genDPendingBlock*(ctx: var DCodegenCtx, d: Decl): string =
  ## A `pending` block: one stub per member, each of which fails loudly at
  ## runtime if called, so a sketch still compiles and links.
  for mem in d.mixinMembers:
    let code = ctx.genDPendingStub(mem)
    if code != "": result.add(code & "\n")

proc dTemplateParamList(generics: seq[string], params: seq[Param]): string =
  ## A generic fn is a D template — `T smaller(T)(T a, T b)` — and D treats
  ## every bare name in that list as a TYPE parameter. `Array[N, T]` breaks
  ## that: `N` is the array's LENGTH, a VALUE, and `T[N] items` is only
  ## legal D once `N` is declared `size_t N` — bare `N` reported "template
  ## `fn` is not callable using argument types `(long[4], long)`", D having
  ## silently failed to match the array length against a type parameter.
  ## Find which generic names are actually a size slot (`Array`'s first type
  ## argument, by position) among this fn's own params, and declare only
  ## those as `size_t`; everything else stays an ordinary type parameter.
  var sizeNames: seq[string]
  for p in params:
    let t = p.typ
    if t != nil and t.kind == tkApp and t.base != nil and
       t.base.kind == tkNamed and t.base.name == "Array" and
       t.args.len == 2 and t.args[0] != nil and t.args[0].kind == tkNamed and
       t.args[0].name in generics:
      sizeNames.add(t.args[0].name)
  var parts: seq[string]
  for g in generics:
    parts.add(if g in sizeNames: "size_t " & g else: g)
  parts.join(", ")

proc dProviderAliases(needs: seq[ProviderNeed]): string =
  ## `, alias size`: the providers of a group the fn's own module cannot name
  ## are template parameters the call site supplies (A34). They keep the
  ## requirement's own name, so the body is unchanged.
  for n in needs: result.add(", alias " & n.req)

proc enterReturnContext(ctx: var DCodegenCtx, retType: Type) =
  ## A fallible fn wraps every return in the carrier; the arms of its body
  ## need the payload type to name terr!(T). Cleared by leaveReturnContext.
  let payload = bangInner(retType)
  ctx.retWrapped = payload != nil
  ctx.retAbsentCapable = absentCapable(retType)
  ctx.retInnerT = payload
  ctx.retInnerD =
    if payload == nil: ""
    else:
      let inner = ctx.dType(payload)
      if inner == "void": "rt.TuckUnit" else: inner

proc leaveReturnContext(ctx: var DCodegenCtx) =
  ## Undoes `enterReturnContext` after a fn body, so the next emission — a
  ## sibling fn or a nested member — starts with no return carrier assumed.
  ctx.retWrapped = false
  ctx.retAbsentCapable = false
  ctx.retInnerD = ""
  ctx.retInnerT = nil
  ctx.providerParams.clear()

proc genDTwinWrapper(ctx: var DCodegenCtx, d: Decl, fnName, tmplStr, retStr,
                     movedP: string, refSelf: bool): string =
  ## The one-line `f` of a threaded-container fn: `.dup` its moved parameter
  ## (or each of its Seq fields) and delegate to the twin `f_moved`, which
  ## holds the body.
  result = ctx.dVisibility(d, fnName) & ctx.dCallConv(d) & retStr & " " & fnName &
           tmplStr & "(" & ctx.genDParams(d.fnParams, refSelf, d.fnGenerics.len > 0) & ") {\n"
  var argNames: seq[string]
  for p in d.fnParams: argNames.add(p.name)
  # The BORROWING entry: every parameter the body owns (rule P) is copied
  # whole and deep (rule G), and the body consumes the copies.
  for p in d.ownedParams:
    result.add("    " & p & " = rt.tuckCopy(" & p & ");\n")
  result.add("    return " & movedName(fnName) & "(" & argNames.join(", ") &
             ");\n}\n\n")

proc genDMemoWrapper(ctx: var DCodegenCtx, d: Decl, fnName: string): string =
  ## `fn memo(N) f` in D: module-level state is thread-local by default, so the
  ## cache is per thread. N direct-mapped slots, or an associative array.
  let v = memoVar(d)
  let raw = fnName & MemoRawSuffix
  let retT = ctx.dType(d.fnReturnType)
  var fieldDecls, names, params, cmp, assign, init: seq[string]
  for i, p in d.fnParams:
    let t = ctx.dType(p.typ)
    fieldDecls.add t & " k" & $i & ";"
    names.add p.name
    params.add t & " " & p.name
    cmp.add v & "[slot].k" & $i & " == " & p.name
    assign.add "    " & v & "[slot].k" & $i & " = " & p.name & ";\n"
    init.add p.name
  let sig = retT & " " & fnName & "(" & params.join(", ") & ") {\n"
  let call = raw & "(" & names.join(", ") & ")"
  let direct = memoDirectSize(d)
  if direct > 0:
    let idx = memoIndexExpr(d, proc (n: string, isBool: bool, half: int): string =
      if isBool: "(" & n & " ? 1 : 0)"
      elif half > 0: "cast(size_t)(cast(long) " & n & " + " & $half & ")"
      else: "cast(size_t) " & n)
    return "struct " & v & "Slot { bool used; " & retT & " r; }\n" & v & "Slot[" &
      $direct & "] " & v & ";\n" & sig & "    size_t slot = " & idx & ";\n" &
      "    if (" & v & "[slot].used) return " & v & "[slot].r;\n" &
      "    auto r = " & call & ";\n    " & v & "[slot].used = true;\n    " & v &
      "[slot].r = r;\n    return r;\n}\n"
  if d.memoSize == 0:
    let keyT = v & "Key"
    return "struct " & keyT & " { " & fieldDecls.join(" ") & " }\n" &
      retT & "[" & keyT & "] " & v & ";\n" & sig &
      "    auto key = " & keyT & "(" & init.join(", ") & ");\n" &
      "    if (auto hit = key in " & v & ") return *hit;\n" &
      "    auto r = " & call & ";\n    " & v & "[key] = r;\n    return r;\n}\n"
  var mix: seq[string]
  for n in names:
    mix.add "    h = (h ^ cast(ulong) " & n & ") * 1099511628211UL;\n"
  return "struct " & v & "Slot { bool used; " & fieldDecls.join(" ") & " " &
    retT & " r; }\n" & v & "Slot[" & $d.memoSize & "] " & v & ";\n" & sig &
    "    ulong h = 14695981039346656037UL;\n" & mix.join("") &
    "    size_t slot = cast(size_t)(h % " & $d.memoSize & ");\n" &
    "    if (" & v & "[slot].used && " & cmp.join(" && ") & ") return " & v &
    "[slot].r;\n    auto r = " & call & ";\n    " & v & "[slot].used = true;\n" &
    assign.join("") & "    " & v & "[slot].r = r;\n    return r;\n}\n"

proc genDFnDecl*(ctx: var DCodegenCtx, d: Decl, nameOverride = "",
                refSelf = false): string =
  ## A fn as D source: a template when generic, the MOVED twin plus its
  ## dup-and-delegate wrapper when it threads a container, and the body with
  ## its implicit tail return made explicit. `nameOverride` renames it.
  # A registry handler is declared as `Registry.Event`; the dot is not a D
  # identifier character, and the raise proc calls the sanitised name.
  let fnName = if nameOverride != "": nameOverride
               else: dHandlerFnName(d.name)
  if d.isMemo:
    return ctx.genDFnDecl(memoRawDecl(d), fnName & MemoRawSuffix) &
           ctx.genDMemoWrapper(d, fnName)
  let retStr = ctx.dType(d.fnReturnType)
  # A fallible fn wraps every return in the carrier; the arms below need to
  # know the payload type to name terr!(T). Restored after the body, since
  # a nested emission may set its own.
  ctx.enterReturnContext(d.fnReturnType)
  for need in providerNeeds(ctx.module, ctx.realModules, d):
    ctx.providerParams.incl(need.req)
  # Implicit return: the value flowing at the end of a body is the result.
  # ast_query's shared version, not a private port — the Odin backend kept
  # its own copy and it has since drifted (no matchArmsReturn guard, so a
  # tail match whose arms return gets wrapped in a value-position case).
  # A generic fn is a D TEMPLATE: `T smaller(T)(T a, T b)`. D infers the
  # template argument from the call, so the call site is unchanged — which is
  # what the runtime's own `T[] push(T)(T[] items, T value)` relies on.
  #
  # This backend used to refuse outright (`dUnsupported "generic fn"`).
  # Nothing in the corpus is a generic fn, so a whole language feature was
  # missing from a backend with nothing to notice.
  let tmplStr = if d.fnGenerics.len > 0:
                  "(" & dTemplateParamList(d.fnGenerics, d.fnParams) &
                    dProviderAliases(providerNeeds(ctx.module, ctx.realModules, d)) & ")"
                else: ""
  # A fn that threads a container through (`f(c, ...) -> c`) is emitted TWICE:
  # the real body as `f_moved`, which may read its container param without a
  # defensive `.dup`, and a one-line `f` that dups and delegates. A call site
  # that proves the old value dead — `x = f(x, ...)`, an immediate overwrite —
  # calls the twin; everything else calls `f` and is unchanged.
  #
  # Both dups have to go together or neither pays: measured on a 50k loop,
  # dropping the caller's alone gave 1.26s -> 0.69s and dropping the callee's
  # alone 0.76s, both still quadratic; dropping both gave 0.00s.
  #
  # A WRAPPER rather than a second body: the body is emitted once, so the two
  # cannot drift, and an unrecognised call site merely misses the speedup
  # instead of aliasing a live value.
  let movedP = if refSelf or nameOverride != "": "" else: movedFnParam(ctx.res, ctx.module, d)
  let emitName = if movedP != "": movedName(fnName) else: fnName
  if d.fnDepth > 0: result = "int " & depthVar(d) & ";\n"
  if movedP != "":
    result.add ctx.genDTwinWrapper(d, fnName, tmplStr, retStr, movedP, refSelf)
  result.add(ctx.dVisibility(d, emitName) & ctx.dCallConv(d) & retStr & " " & emitName & tmplStr & "(" &
             ctx.genDParams(d.fnParams, refSelf, d.fnGenerics.len > 0, d.refParams) & ") {\n")
  let savedMoved = ctx.movedParam
  ctx.movedParam = movedP
  ctx.indent = 1
  ctx.definedVars.clear()
  ctx.currentParams = paramFields(d)
  for p in d.fnParams:
    ctx.definedVars.incl(p.name)
  if d.fnDepth > 0:
    let v = depthVar(d)
    result.add("    " & v & "++;\n    scope(exit) " & v & "--;\n    if (" & v &
               " > " & $d.fnDepth & ") rt.tuckDepthExceeded(\"" &
               depthDisplayName(d) & "\", " & $d.fnDepth & ");\n")
  result.add(ctx.genDStmtOrBlock(d.fnBody))
  result.add(dTrailingReturn(d.fnBody, retStr, 1))
  ctx.indent = 0
  ctx.currentParams = @[]
  ctx.leaveReturnContext()
  ctx.movedParam = savedMoved
  result.add("}\n")
