# compiler/codegen/odin/odin_fns.nim
#
# Functions: parameter lists and headers (C callback convention, provider
# procs), the return context a body emits under, trailing returns, moved
# twins, memo wrappers, member fns, tasks and their stackless frames, fn
# signature types, pending stubs, and the error handler.

import std/[strutils, sets, tables]
import ../../[ast, resolution, ast_query, codegen_common, concurrency]
import ./odin_ctx, ./odin_stages, ./odin_expr, ./odin_util

proc genOdinMemberFn*(ctx: var OdinCodegenCtx, m: Decl, objName: string): string =
  ## Object member fn (or a mixin fn materialized by `+ mixin`): the object
  ## rides as a `self: ^T` first parameter (reassignment must reach the
  ## caller, and call sites pass `&v`); `Self` resolves to the object.
  ## Shallow copy — the shared AST stays untouched for the other backend.
  # lowering.normalizeSelf has already given the member its `self` parameter,
  # and rewrite.bindSelf resolved `Self` to the object. What is left is the
  # ODIN spelling: self is a pointer, `^T`, so a mutation reaches the
  # caller's value.
  # Only a member that changes its object takes a pointer; one that reads
  # takes `self: T` by value, so it may be called on a parameter, which Odin
  # cannot take the address of (typecheck.checkSelfWrites).
  let byPointer = writesSelf(ctx.res, m)
  var params = m.fnParams
  for i in 0 ..< params.len:
    if params[i].name == "self" and byPointer:
      params[i].typ = Type(span: m.span, kind: tkNamed,
                           name: "^" & ctx.importedTypeQualifier(objName))
  # THE MEMBER'S OWN ID: this is the same fn — same body, same decisions —
  # printed with Odin's `self` convention, and every side table (ownership,
  # SSA, resolution) knows it by that id.
  let copy = Decl(span: m.span, kind: dkFn, name: memberProcName(objName, m.name),
                  id: m.id, fnParams: params,
                  fnReturnType: m.fnReturnType, fnBody: m.fnBody,
                  fnEffects: m.fnEffects, fnGenerics: m.fnGenerics,
                  fnDepth: m.fnDepth, ownedParams: m.ownedParams)
  # `self` is a POINTER here, so every mention in the body needs a deref —
  # `self^` reads the value and `self^ = x` writes through to the caller.
  let oldPtrSelf = ctx.ptrSelf
  ctx.ptrSelf = byPointer
  result = ctx.genOdinDecl(copy)
  ctx.ptrSelf = oldPtrSelf

proc genPendingStub*(ctx: var OdinCodegenCtx, d: Decl): string =
  ## A stub that names itself when called, then does what the error policy says.
  let ind = "  ".repeat(ctx.indent)
  let fnNameSanitized = d.name.replace(".", "_").replace("::", "_")
  let retTypeStr = if d.fnReturnType != nil: ctx.odinType(d.fnReturnType) else: "void"
  # One polymorphic parameter per declared one: a call spreads a record
  # payload into one argument per field (see the Nim backend's genPendingStub).
  var ps: seq[string]
  for i in 0 ..< d.fnParams.len: ps.add "p" & $i & ": $T" & $i
  let paramStr = "(" & ps.join(", ") & ")"
  let retStr = if retTypeStr != "void": " -> " & retTypeStr else: ""
  var res = ind & fnNameSanitized & " :: proc" & paramStr & retStr & " {\n" &
            ind & "\trt.tuckPending(" & stubCallArgs(d.writtenName, d.pendingPlan) & ")\n"
  case stubGives(d)
  of sgNothing: discard
  of sgMadeUp: res.add(ind & "\treturn {}\n")
  of sgError: res.add(ind & "\treturn {status = .Err, err = " & errCodeLit(PendingErrName) & "}\n")
  of sgAbsent: res.add(ind & "\treturn {status = .Absent}\n")
  res.add(ind & "}\n")
  return res

proc ensureTrailingReturn*(bodyStr: string, body: Expr, blockIndent: int): string =
  ## Odin rejects non-void procs that can fall off the end; append a
  ## zero-value `return {}` when the last statement doesn't guarantee a
  ## return (the checker enforces the real branch agreement). The block
  ## emitter no longer emits a closing brace, so this appends to the end
  ## of the body.
  if body == nil or body.kind != exkBlock: return bodyStr
  if body.stmts.len == 0: return bodyStr & "\n" &
    "  ".repeat(blockIndent) & "  return {}"
  let last = body.stmts[^1]
  if last.kind in {exkReturn, exkRaise}: return bodyStr
  # A ONE-ARMED select lowers to straight-line code — the await, then the
  # arm's body — so if that body returns, the whole proc does and Odin
  # rejects anything after it ("Statements after this 'return' are never
  # executed"). The two-arm form lowers to if/else, which Odin cannot prove
  # exhaustive, so it still wants the trailing return and keeps it.
  if last.kind == exkSelect and last.selArms.len == 1:
    let b = last.selArms[0].body
    if b != nil and (b.kind in {exkReturn, exkRaise} or
                     (b.kind == exkBlock and b.stmts.len > 0 and
                      b.stmts[^1].kind in {exkReturn, exkRaise})):
      return bodyStr
  return bodyStr & "\n" & "  ".repeat(blockIndent) & "  return {}"

proc cCallbackConvention*(ctx: var OdinCodegenCtx, d: Decl): string =
  ## A fn handed to a C function pointer needs the C calling convention. Odin
  ## cannot cast between conventions the way Nim can, so it goes on the
  ## DEFINITION, matched by shape against the module's C-callback fnsig.
  ##
  ## ponytail: shape match, not reference tracking. A same-shape fn that never
  ## crosses the boundary gets "c" harmlessly; tighten if that ever matters.
  for (mem, _) in ctx.module.cCallbackSigs(ctx.realModules):
    if mem.sigParams.len != d.fnParams.len: continue
    var same = true
    for i, sp in mem.sigParams:
      if ctx.odinType(sp.typ) != ctx.odinType(d.fnParams[i].typ): same = false
    if same: return "\"c\" "
  ""

proc markFirstTypeParam*(ty, g: string): string =
  ## `T` -> `$T` on its first appearance in a rendered type, so Odin infers it
  ## from the argument. Word-boundary matched: `Tail` must not become `$Tail`,
  ## and `[dynamic]T` must become `[dynamic]$T`.
  var i = 0
  while i + g.len <= ty.len:
    if ty[i ..< i + g.len] == g:
      let beforeOk = i == 0 or ty[i - 1] notin IdentChars
      let afterOk = i + g.len == ty.len or ty[i + g.len] notin IdentChars
      if beforeOk and afterOk:
        return ty[0 ..< i] & "$" & ty[i ..< ty.len]
    i.inc
  ty

proc providerProcType(ctx: var OdinCodegenCtx, need: ProviderNeed): string =
  ## `proc(self: T) -> int`: the group's signature with `Self` read as the
  ## bounded type parameter, at any depth (`-> {next: Self, ...}` too).
  var subs = need.groupArgs
  subs["Self"] = Type(kind: tkNamed, name: need.param)
  var ps: seq[string]
  for p in need.member.fnParams:
    ps.add(p.name & ": " & ctx.odinType(substType(p.typ, subs)))
  let rt = need.member.fnReturnType
  let ret = if rt == nil or (rt.kind == tkNamed and rt.name in ["void", "unit"]): ""
            else: " -> " & ctx.odinType(substType(rt, subs))
  "proc(" & ps.join(", ") & ")" & ret

proc fnParamList*(ctx: var OdinCodegenCtx, d: Decl): string =
  ## Records pass BY VALUE. The checker binds every param isVar:true, but a
  ## Tuck mutator returns the updated record and the caller assigns it back
  ## (`server = withDefaults(server)`), so no pointer is needed — and Odin
  ## proc params aren't addressable, so `&arg` at the call site is illegal.
  ##
  ## A type param is INFERRED from the first parameter that mentions it —
  ## `proc(a: $T, b: T)` — not declared ahead of them as `$T: typeid`.
  ##
  ## The explicit form is real Odin, but it makes T an ARGUMENT: the call site
  ## then has to pass the type, and Tuck's does not. `{a: 3, b: 5} smaller`
  ## emitted `tuck_smaller(3, 5)` against `proc($T: typeid, a: T, b: T)` and
  ## Odin reported "Parameter 'b' of type 'typeid' is missing in procedure
  ## call". Inference is also what this backend's own runtime uses for exactly
  ## these shapes — `tuckAt :: proc(items: []$T, index: int) -> T`.
  ##
  ## Nothing in the corpus is a generic fn, which is why a backend that could
  ## not emit one went unnoticed.
  var params: seq[string]
  var bound: HashSet[string]
  ctx.fnAsParam = true
  for p in d.fnParams:
    var ty = ctx.odinType(p.typ)
    for g in d.fnGenerics:
      if g in bound: continue
      let marked = markFirstTypeParam(ty, g)
      if marked != ty:
        ty = marked
        bound.incl(g)
    if p.name in d.refParams: ty = "^" & ty
    params.add(p.name & ": " & ty)
  ctx.fnAsParam = false
  # A type param no parameter mentions cannot be inferred; it stays explicit
  # and the call site passes the type (see genOdinCall's callTypeArgsFor).
  # Built as a prefix rather than repeated insert(0): two such params would
  # otherwise come out in reverse declaration order, and the call site orders
  # its arguments by the declaration.
  var typeParams: seq[string]
  for g in d.fnGenerics:
    if g notin bound: typeParams.add("$" & g & ": typeid")
  # The providers of a group the fn's own module cannot name (A34): constant
  # proc parameters the call site supplies, so the body's `size(x)` calls the
  # caller's. They keep the requirement's own name, so the body is unchanged.
  for need in providerNeeds(ctx.module, ctx.realModules, d):
    params.add("$" & need.req & ": " & ctx.providerProcType(need))
  (typeParams & params).join(", ")

proc fnHeader*(ctx: var OdinCodegenCtx, d: Decl, retTypeStr, ind: string): string =
  ## Names arrive already mangled by the lowering pass (compiler/mangle.nim),
  ## which is also what keeps Tuck's `fn main` from colliding with Odin's entry
  ## point — it is tuck_main by the time it gets here.
  let retStr = if retTypeStr != "void": " -> " & retTypeStr else: ""
  let inlinePrefix = if d.isInline: ind & "@(require_results=false)\n" else: ""
  # The `public:` block reaching the emitted artifact (spec 2.3c). An Odin
  # symbol is visible to its whole package by default; `@(private)` narrows
  # it to the file, which is the closest thing Odin has to a module-private
  # name and is exactly the scope one Tuck module occupies. Absent for an
  # exported name, and for every module with no public block.
  let visPrefix = if isExportedDecl(ctx.module, d): ""
                  else: ind & "@(private)\n"
  visPrefix & inlinePrefix & ind & d.name.replace(".", "_") & " :: proc " &
    ctx.cCallbackConvention(d) & "(" & ctx.fnParamList(d) & ")" & retStr & " {"

proc enterReturnContext*(ctx: var OdinCodegenCtx, d: Decl) =
  ## What the body needs to know about the return: whether it auto-wraps into
  ## a !T/?T result, and whether the returned value carries invariants to
  ## validate on the way out.
  let (wrapped, innerOdin, innerT) = ctx.odinBangInfo(d.fnReturnType)
  ctx.retWrapped = wrapped
  ctx.retAbsentCapable = absentCapable(d.fnReturnType)
  ctx.retInnerOdin = innerOdin
  ctx.retInnerT = innerT
  ctx.retInvName =
    if not wrapped and d.fnReturnType != nil and
       d.fnReturnType.kind == tkNamed and
       ctx.index.hasInvariants(d.fnReturnType.name): d.fnReturnType.name
    else: ""
  for need in providerNeeds(ctx.module, ctx.realModules, d):
    ctx.providerParams.incl(need.req)

proc leaveReturnContext*(ctx: var OdinCodegenCtx) =
  ## Undoes `enterReturnContext` after a fn body, so the next emission starts
  ## with no return carrier or invariant check assumed.
  ctx.retWrapped = false
  ctx.retAbsentCapable = false
  ctx.retInnerOdin = ""
  ctx.retInnerT = nil
  ctx.retInvName = ""
  ctx.providerParams.clear()

proc genFnBody*(ctx: var OdinCodegenCtx, d: Decl, retTypeStr, ind: string): string =
  ## The body, with every return path accounted for: a single-expression body
  ## becomes one `return` line, and a block body gets a trailing return when
  ## the fn owes a value.
  let savedIndent = ctx.indent
  result = ctx.genOdinExpr(d.fnBody)
  if d.fnBody != nil and d.fnBody.kind != exkBlock:
    # single-expression body: `header {` is already open, so just the line
    let kw = if retTypeStr != "void": "return " else: ""
    result = ind & "\t" & kw & result
  elif retTypeStr != "void":
    result = ensureTrailingReturn(result, d.fnBody, savedIndent)
  ctx.indent = savedIndent

proc genMovedTwin(ctx: var OdinCodegenCtx, d: Decl, header, bodyStr,
                  movedP, ind: string): string =
  ## A threaded-container fn, emitted twice: a wrapper `f` that copies its
  ## moved parameter and delegates, and the twin `f_moved` holding the body.
  ##
  ## STAGE 3: the twin OWNS its moved parameter, so it may free it at exit —
  ## but only if the value it returns carries none of the parameter's buffers.
  ## `applyBuy` builds two new ladders and qualifies; `takeLevel` returns the
  ## very ladder it was handed and does not. Freeing there would free the
  ## value the caller is about to bind, which is the failure `-define:TUCK_TRACK`
  ## exists to catch.
  ##
  ## `defer`, so every exit path frees once — a twin with two returns would
  ## otherwise need the call duplicated at each.
  ## A slot HANDED ON to another twin is no longer ours to free. `applyBuy`
  ## passes `b.ask` to `sweep_moved`, which takes it destructively and frees
  ## it itself — freeing it here too is a double free, and it segfaulted
  ## immediately under `-define:TUCK_TRACK=true`. This is the third entry in
  ## the escape list: returned, stored in an actor field, or MOVED INTO A CALL.
  ##
  ## ASKED OF THE VALUE MIRROR rather than re-scanned for. This used to be its
  ## own walk over the body, looking for calls whose first argument was rooted
  ## at the moved parameter — a second traversal that had to agree with the
  ## one that DECIDED to hand a slot on, with nothing making them agree. The
  ## consuming site is recorded on the value now, so there is one answer.
  ## Switched after both were computed side by side across the corpus, both
  ## applications, the Savina ports and the stdlib with no difference, and
  ## after `TUCK_TRACK` confirmed no double free.
  ## Step 6 of the ownership pass, now `defer` drops at the top of the
  ## body (ownership_nodes), printed with it.
  let twinName = movedName(d.name.replace(".", "_"))
  var argNames: seq[string]
  for p in d.fnParams: argNames.add(p.name)
  var wrap = header & "\n"
  # The wrapper is the BORROWING entry (a fn value, an interface arm): it
  # copies every parameter the body owns, whole and deep (rule G), and the
  # body consumes the copies.
  for p in d.ownedParams:
    wrap.add(ind & "  " & p & " := " & p & "\n")
    wrap.add(ind & "  " & p & " = rt.tuckCopy(" & p & ")\n")
  wrap.add(ind & "  return " & twinName & "(" & argNames.join(", ") & ")\n")
  wrap.add(ind & "}\n\n")
  let twinHeader = header.replace(d.name.replace(".", "_") & " :: proc",
                                  twinName & " :: proc")
  wrap & twinHeader & "\n" & bodyStr & "\n" & ind & "}\n"

proc writtenRoot(n: Expr): string =
  ## The name a statement stores into (a reset's place, an assignment's
  ## target, through any field path), or "".
  var r = if n.kind == exkReset: n.resetPlace
          elif n.kind == exkAssign and not n.isDecl: n.target
          else: nil
  while r != nil and r.kind == exkField: r = r.receiver
  if r != nil and r.kind == exkVar: r.name else: ""

proc writtenParams(d: Decl, ptrSelf: bool): seq[string] =
  ## The parameters the body stores into: an Odin parameter is immutable, so
  ## each is shadowed by a local of the same name first. A reset after a
  ## move (rule M) is the usual one. `self` too, unless it is a member's
  ## POINTER self, which is written through: a group provider's `self` is a
  ## record passed by value like any other parameter (A80).
  if d.fnBody == nil: return
  var roots: seq[string]
  for n in d.fnBody.nodes:
    roots.add writtenRoot(n)
    if n.kind == exkCall:
      for i in n.refArgs: roots.add n.args[i].name    # its address is taken
  for root in roots:
    if root == "" or root in result or root in d.refParams or
       (root == "self" and ptrSelf): continue
    for p in d.fnParams:
      if p.name == root: result.add p.name

proc shadowWritten(d: Decl, ptrSelf: bool, ind: string): string =
  for p in writtenParams(d, ptrSelf):
    result = ind & "  " & p & " := " & p & "\n" & result

proc genOdinMemoWrapper(ctx: var OdinCodegenCtx, d: Decl, header, retTypeStr: string): string =
  ## `fn memo(N) f` in Odin: N direct-mapped slots in a thread-local array, or
  ## a thread-local map when unbounded. See genMemoWrapper in nim_fns.nim.
  let v = memoVar(d)
  let fname = d.name.replace(".", "_")
  let raw = fname & MemoRawSuffix
  var fieldDecls, names, cmp, assign, init: seq[string]
  for i, p in d.fnParams:
    let t = ctx.odinType(p.typ)
    fieldDecls.add "k" & $i & ": " & t
    names.add p.name
    cmp.add "s.k" & $i & " == " & p.name
    assign.add "s.k" & $i & " = " & p.name
    init.add "k" & $i & " = " & p.name
  let call = raw & "(" & names.join(", ") & ")"
  let direct = memoDirectSize(d)
  if direct > 0:
    let idx = memoIndexExpr(d, proc (n: string, isBool: bool, half: int): string =
      if half > 0: "(int(" & n & ") + " & $half & ")" else: "int(" & n & ")")
    return "@(thread_local) " & v & ": [" & $direct & "]struct { used: bool, r: " &
      retTypeStr & " }\n" & header & "\n\ts := &" & v & "[" & idx & "]\n" &
      "\tif s.used { return s.r }\n\tr := " & call & "\n" &
      "\ts.used = true\n\ts.r = r\n\treturn r\n}\n"
  if d.memoSize == 0:
    let keyT = v & "Key"
    return keyT & " :: struct { " & fieldDecls.join(", ") & " }\n" &
      "@(thread_local) " & v & ": map[" & keyT & "]" & retTypeStr & "\n" &
      header & "\n\tkey := " & keyT & "{" & init.join(", ") & "}\n" &
      "\tif cached, ok := " & v & "[key]; ok { return cached }\n" &
      "\tr := " & call & "\n\t" & v & "[key] = r\n\treturn r\n}\n"
  var mix: seq[string]
  for p in d.fnParams: mix.add "\th = (h ~ u64(" & p.name & ")) * 1099511628211\n"
  return "@(thread_local) " & v & ": [" & $d.memoSize & "]struct { used: bool, " &
    fieldDecls.join(", ") & ", r: " & retTypeStr & " }\n" &
    header & "\n\th: u64 = 14695981039346656037\n" & mix.join("") &
    "\ts := &" & v & "[int(h % " & $d.memoSize & ")]\n" &
    "\tif s.used && " & cmp.join(" && ") & " { return s.r }\n" &
    "\tr := " & call & "\n\ts.used = true\n\t" & assign.join("\n\t") &
    "\n\ts.r = r\n\treturn r\n}\n"

proc genOdinFnDecl*(ctx: var OdinCodegenCtx, d: Decl): string =
  ## An ordinary fn. A pending fn is a stub, and leaves before any of this
  ## runs. (A decision table arrives here already lowered to a plain body.)
  if d.isPending: return ctx.genPendingStub(d)
  if d.isMemo:
    let rawText = ctx.genOdinFnDecl(memoRawDecl(d))
    let ret = if d.fnReturnType != nil: ctx.odinType(d.fnReturnType) else: "void"
    return rawText & ctx.genOdinMemoWrapper(
      d, ctx.fnHeader(d, ret, "  ".repeat(ctx.indent)), ret)
  ctx.currentParams = paramFields(d)
  # THE OWNERSHIP PASS DECIDES; this emitter prints. Its frees reach here
  # as `exkDrop` nodes and `dropsOld` assignments (ownership_nodes), so
  # nothing about ownership is looked up while printing.
  let ind = "  ".repeat(ctx.indent)
  let retTypeStr = if d.fnReturnType != nil: ctx.odinType(d.fnReturnType)
                   else: "void"
  let header = ctx.fnHeader(d, retTypeStr, ind)
  let savedVars = ctx.definedVars
  for p in d.fnParams: ctx.definedVars.incl(p.name)
  ctx.enterReturnContext(d)
  # A threaded-container fn is emitted twice: the real body as `f_moved`,
  # free to read its container param without a defensive copy, and a one-line
  # `f` that copies and delegates. See codegen_common's MOVED twin note — the
  # D backend does the same thing with `.dup`.
  let movedP = movedFnParam(ctx.res, ctx.module, d)
  let savedMoved = ctx.movedParam
  let savedRefs = ctx.refParams
  ctx.refParams = d.refParams
  ctx.movedParam = movedP
  var bodyStr = ctx.genFnBody(d, retTypeStr, ind)
  bodyStr = shadowWritten(d, ctx.ptrSelf, ind) & bodyStr
  var depthDecl = ""
  if d.fnDepth > 0:
    let v = depthVar(d)
    depthDecl = ind & "@(thread_local) " & v & ": int\n"
    bodyStr = ind & "  " & v & " += 1\n" & ind & "  defer " & v & " -= 1\n" &
      ind & "  if " & v & " > " & $d.fnDepth & " { rt.tuckDepthExceeded(\"" &
      depthDisplayName(d) & "\", " & $d.fnDepth & ") }\n" & bodyStr
  ctx.movedParam = savedMoved
  ctx.refParams = savedRefs
  ctx.leaveReturnContext()
  ctx.definedVars = savedVars
  if movedP == "": depthDecl & header & "\n" & bodyStr & "\n" & ind & "}\n"
  else: depthDecl & ctx.genMovedTwin(d, header, bodyStr, movedP, ind)

proc genOdinFrameDecl*(ctx: var OdinCodegenCtx, d: Decl): string =
  ## Under --concurrency:stackless (#216): the frame form of a task or of a
  ## fn that can pause, with the return shape set as for its ordinary body.
  ctx.currentParams = paramFields(d)
  (ctx.retWrapped, ctx.retInnerOdin, ctx.retInnerT) = ctx.odinBangInfo(d.fnReturnType)
  ctx.retAbsentCapable = absentCapable(d.fnReturnType)
  result = ctx.genOdinFrameForm(d)
  ctx.retWrapped = false
  ctx.retAbsentCapable = false
  ctx.retInnerOdin = ""
  ctx.retInnerT = nil

proc genTaskDecl*(ctx: var OdinCodegenCtx, d: Decl, ind: string): string =
  ## ponytail: a task emits as a plain proc and runs INLINE, so suspension
  ## points do not suspend. The coroutine runtime itself is real and wired
  ## (tuckrt/tuck_coro.odin over minicoro — 28-async-task exits 42 and
  ## 26-actor-run drains its mailbox to 55); what is missing is spawning the
  ## task body ONTO it. Anything relying on a yield behaves synchronously.
  if d.isFrameDecl: return ctx.genOdinFrameDecl(d)
  ctx.currentParams = paramFields(d)
  var params: seq[string]
  for p in d.fnParams:
    params.add(p.name & ": " & ctx.odinType(p.typ))
  let retTypeStr =
    if d.fnReturnType != nil: ctx.odinType(d.fnReturnType) else: "void"
  let retStr = if retTypeStr != "void": " -> " & retTypeStr else: ""
  let header = ind & d.name & " :: proc(" & params.join(", ") & ")" &
               retStr & " {"
  let oldVars = ctx.definedVars
  for p in d.fnParams: ctx.definedVars.incl(p.name)
  let oldIndent = ctx.indent
  (ctx.retWrapped, ctx.retInnerOdin, ctx.retInnerT) =
    ctx.odinBangInfo(d.fnReturnType)
  ctx.retAbsentCapable = absentCapable(d.fnReturnType)
  var bodyStr = ctx.genOdinExpr(d.fnBody)
  if d.fnBody != nil and d.fnBody.kind != exkBlock:
    let kw = if retTypeStr != "void": "return " else: ""
    bodyStr = ind & "\t" & kw & bodyStr
  elif retTypeStr != "void":
    bodyStr = ensureTrailingReturn(bodyStr, d.fnBody, oldIndent)
  bodyStr = shadowWritten(d, false, ind) & bodyStr
  ctx.indent = oldIndent
  ctx.retWrapped = false
  ctx.retAbsentCapable = false
  ctx.retInnerOdin = ""
  ctx.retInnerT = nil
  ctx.definedVars = oldVars
  header & "\n" & bodyStr & "\n" & ind & "}\n"

proc isBlank*(code: string): bool =
  ## Does this emitted body amount to nothing? A handler whose body generated
  ## only whitespace or an empty block adds no statements.
  for c in code:
    if c notin {' ', '\n', '\t', '{', '}'}: return false
  true

proc genErrHandlerBody*(ctx: var OdinCodegenCtx, handler: Decl): string =
  ## The user's handler body, with `code` and `site` in scope as its params.
  let savedVars = ctx.definedVars
  ctx.definedVars.incl("code")
  ctx.definedVars.incl("site")
  result = ctx.genIndented(handler.fnBody)
  ctx.definedVars = savedVars
  if isBlank(result): result = ""

proc genErrHandler*(ctx: var OdinCodegenCtx, d: Decl, ind: string): string =
  ## Global handler: rt logger first (errors are always visible), then the
  ## user's handler body. The application's only (ruling 2026-11-22),
  ## registered with the runtime by an `@(init)` proc so a partial library's
  ## sites (`rt.tuckRouteUnhandled`) reach it.
  if not isPolicyEntry(ctx.res, ctx.module): return ""
  result = ind & UnhandledHandlerName & " :: proc(code: u32, site: string) {\n" &
           ind & "\trt.tuckReportUnhandled(code, site)\n"
  if d.errHandler != nil and d.errHandler.fnBody != nil:
    let body = ctx.genErrHandlerBody(d.errHandler)
    if body != "": result.add(body & "\n")
  result.add(ind & "}\n")
  if d.errHandler != nil:
    result.add(ind & "@(init)\n" & ind &
               "tuck_register_unhandled :: proc \"contextless\" () {\n" &
               ind & "\trt.tuckUnhandledHook = " & UnhandledHandlerName & "\n" &
               ind & "}\n")

proc genOdinFnSig*(ctx: var OdinCodegenCtx, d: Decl, ind: string): string =
  ## `fnsig NAME = {params} -> ret` → a named Odin proc type, used for
  ## callback slots.
  ##
  ## A GENERIC fnsig emits NOTHING. Odin proc types are not parametric (its
  ## generics are `$T` parapoly on PROCS, a different mechanism), so there
  ## is no named type to declare — every USE spells the substituted
  ## signature inline instead. Nothing is lost: a fn type is structural
  ## here, so there was no nominal identity to keep.
  if d.sigGenerics.len > 0: return ""
  var params: seq[string]
  for prm in d.sigParams:
    params.add(prm.name & ": " & ctx.odinType(prm.typ))
  let retStr =
    if d.sigReturn != nil and not (d.sigReturn.kind == tkNamed and
                                   d.sigReturn.name == "void"):
      " -> " & ctx.odinType(d.sigReturn)
    else: ""
  # A C callback is a bare function pointer using the C calling convention:
  # `proc "c" (...)`. Odin's default convention differs, so passing a plain
  # proc to a C function pointer would be an ABI mismatch.
  let conv = if d.sigIsCCallback: "\"c\" " else: ""
  return ind & d.name & " :: proc " & conv & "(" & params.join(", ") & ")" &
         retStr & "\n"
