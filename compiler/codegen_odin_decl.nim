# compiler/codegen_odin_decl.nim
#
# Declaration codegen for the Odin backend: genOdinDecl's dispatch (one arm
# per DeclKind) and everything it calls -- fn/object/actor/registry/
# register/mixin/err-handler. Calls INTO codegen_odin.nim's
# genOdinExpr for fn bodies (one-way: genOdinExpr never calls back into
# anything here).
import ast, strutils, sets, tables, options
import resolution
import ast_query
import codegen_common
import codegen_odin_ctx
import ./codegen_odin
import concurrency, codegen_odin_stages   # stackless frames (#216)
from mangle import mangleName, nkFn
from board_build import bufferSymbol
from ownership_elab import owning, dropsDeep

const DefaultMailboxSize = "8"
  ## Messages an actor's ring holds unless `[queue: N]` says otherwise.

proc odinPolicyName(p: ResourcePolicy): string =
  ## Odin spells the runtime enum's members bare after a `.`. Exhaustive, so a
  ## new policy states its spelling here or this stops compiling.
  case p
  of rpStrict: ".Strict"
  of rpLazy: ".Lazy"
  of rpExit: ".Exit"

proc odinOnFullName(f: ResourceOnFull): string =
  ## How Odin spells a resource's on-full behaviour: an implicit-selector enum
  ## member. Exhaustive, so a new behaviour must state its spelling here.
  case f
  of rofAbsent: ".Absent"
  of rofError: ".Error"

proc genOdinResourceTables(d: Decl, ind: string): string =
  ## spec §7.4, the Odin twin of codegen_decl.genResourceTables. A static
  ## package-level initializer, for the same reason: the knobs ARE the
  ## declaration, and the runtime sizes a capped table on first acquire.
  for k in d.resKinds:
    result.add(ind & resourceHandleName(k.name) & " :: rt.ResourceHandle\n")
    let onFin = rtOnFinishProc(k.onFinish)
    result.add(ind & resourceTableName(k.name) & ": rt.ResourceTable = {kind = " &
               escape(k.name) & ", cap = " & $k.cap & ", policy = " &
               odinPolicyName(k.policy) & ", onFull = " &
               odinOnFullName(k.onFull) & ", sweepBatch = " & $k.sweepBatch &
               (if onFin == "": "" else: ", onFinish = rt." & onFin) & "}\n")
  if d.resKinds.len == 0: return
  # §7.4's close-all, reached from the entry point. Reverse DECLARATION order
  # across kinds — the same LIFO reading the within-table order follows.
  result.add(ind & ResourceShutdownProc & " :: proc() {\n")
  for i in countdown(d.resKinds.len - 1, 0):
    result.add(ind & "\trt.shutdownResources(&" &
               resourceTableName(d.resKinds[i].name) & ")\n")
  result.add(ind & "}\n")

proc genOdinDecl*(ctx: var OdinCodegenCtx, d: Decl): string
  ## Forward-declared: genRecordType (manager-type member fns) recurses
  ## into it before its own definition.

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
                  fnDepth: m.fnDepth)
  # `self` is a POINTER here, so every mention in the body needs a deref —
  # `self^` reads the value and `self^ = x` writes through to the caller.
  let oldPtrSelf = ctx.ptrSelf
  ctx.ptrSelf = byPointer
  result = ctx.genOdinDecl(copy)
  ctx.ptrSelf = oldPtrSelf

proc genOdinActorMemberFn*(ctx: var OdinCodegenCtx, m: Decl,
                           actorName: string): string =
  ## An actor's member `fn` (A24): `self: ^T`, as the dispatch takes it, so a
  ## field write reaches the singleton. `ptrSelf` stays off: a bare `self` is
  ## only ever handed on to another member, which wants the pointer itself.
  let copy = Decl(span: m.span, kind: dkFn, id: m.id,
                  name: memberProcName(actorName, m.name),
                  fnParams: @[actorSelfParam("^" & actorName, m)] & m.fnParams,
                  fnReturnType: m.fnReturnType, fnBody: m.fnBody,
                  fnEffects: m.fnEffects, fnDepth: m.fnDepth)
  ctx.genOdinDecl(copy)

proc genPendingStub*(ctx: var OdinCodegenCtx, d: Decl): string =
  ## Pending stub: logs on invocation, returns the zero value.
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
            ind & "\tfmt.println(\"TUCK PENDING: " & d.writtenName &
            " invoked (not implemented)\")\n"
  if retTypeStr != "void":
    res.add(ind & "\treturn {}\n")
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
  for mem in ctx.module.externMembers():
    if mem.kind != dkFnSig or not mem.sigIsCCallback or
       mem.sigParams.len != d.fnParams.len: continue
    var same = true
    for i, sp in mem.sigParams:
      if ctx.odinType(sp.typ) != ctx.odinType(d.fnParams[i].typ): same = false
    if same: return "\"c\" "
  ""

proc markFirstTypeParam(ty, g: string): string =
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
  for n in d.fnBody.nodes:
    let root = writtenRoot(n)
    if root == "" or root in result or (root == "self" and ptrSelf): continue
    for p in d.fnParams:
      if p.name == root: result.add p.name

proc genOdinMemoWrapper(ctx: var OdinCodegenCtx, d: Decl, header, retTypeStr: string): string =
  ## `fn memo(N) f` in Odin: N direct-mapped slots in a thread-local array, or
  ## a thread-local map when unbounded. See genMemoWrapper in codegen_decl.
  let v = memoVar(d)
  let fname = d.name.replace(".", "_")
  let raw = fname & MemoRawSuffix
  var fieldDecls, names, params, cmp, assign, init: seq[string]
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
  ctx.movedParam = movedP
  var bodyStr = ctx.genFnBody(d, retTypeStr, ind)
  for p in writtenParams(d, ctx.ptrSelf):
    bodyStr = ind & "  " & p & " := " & p & "\n" & bodyStr
  var depthDecl = ""
  if d.fnDepth > 0:
    let v = depthVar(d)
    depthDecl = ind & "@(thread_local) " & v & ": int\n"
    bodyStr = ind & "  " & v & " += 1\n" & ind & "  defer " & v & " -= 1\n" &
      ind & "  if " & v & " > " & $d.fnDepth & " { rt.tuckDepthExceeded(\"" &
      depthDisplayName(d) & "\", " & $d.fnDepth & ") }\n" & bodyStr
  ctx.movedParam = savedMoved
  ctx.leaveReturnContext()
  ctx.definedVars = savedVars
  if movedP == "": depthDecl & header & "\n" & bodyStr & "\n" & ind & "}\n"
  else: depthDecl & ctx.genMovedTwin(d, header, bodyStr, movedP, ind)

proc genTransitionProcs*(ctx: var OdinCodegenCtx, d: Decl, kindName: string,
                        hasPayload: bool): string =
  ## A sum's `transitions` as two type-qualified Odin procs:
  ## `canTransition_<T>`, a switch over the allowed edges, and
  ## `transitionTo_<T>`, which asserts the edge before assigning through `self`.
  let ind = "  ".repeat(ctx.indent)
  # Names are type-qualified: Odin has no overloading or class scoping, so
  # two sum types in one package would otherwise collide.
  let canName = "canTransition_" & d.name
  var canLines: seq[string]
  canLines.add(ind & canName & " :: proc(frm: " & kindName & ", to: " &
               kindName & ") -> bool {")
  canLines.add(ind & "\tswitch frm {")
  for v in d.typeBody.variants:
    let allowed = allowedTransitions(d.typeBody, v.name)
    if allowed.len > 0:
      var conds: seq[string]
      for a in allowed: conds.add("to == ." & a)
      canLines.add(ind & "\tcase ." & v.name & ": return " & conds.join(" || "))
    else:
      canLines.add(ind & "\tcase ." & v.name & ": return false")
  canLines.add(ind & "\t}")
  canLines.add(ind & "\treturn false")
  canLines.add(ind & "}")
  var res = canLines.join("\n") & "\n"
  # A union-typed value carries its own tag, so the payload case assigns the
  # whole value rather than copying slot by slot.
  let subject = if hasPayload: "tag_" & d.name & "(self^)" else: "self^"
  let target = if hasPayload: "tag_" & d.name & "(target)" else: "target"
  res.add(ind & "transitionTo_" & d.name & " :: proc(self: ^" & d.name &
          ", target: " & d.name & ") {\n" &
          ind & "\tassert(" & canName & "(" & subject & ", " & target &
          "), \"Invalid transition\")\n" &
          ind & "\tself^ = target\n" & ind & "}\n")
  return res

proc variantTagList*(d: Decl, withValues = false): string =
  ## The variant names, optionally with the explicit ordinals a C enum needs.
  var tags: seq[string]
  for v in d.typeBody.variants:
    tags.add(if withValues and v.value != "": v.name & " = " & v.value
             else: v.name)
  tags.join(", ")

proc genVariantStruct*(ctx: var OdinCodegenCtx, d: Decl, v: VariantDef,
                      ind: string): string =
  ## One variant of a payload union, as its own struct.
  let vName = d.name & "_" & v.name
  if v.fields.len == 0: return ind & vName & " :: struct {}\n"
  var fieldLines: seq[string]
  for f in v.fields:
    fieldLines.add(ind & "\t" & f.name & ": " & ctx.odinType(f.typ) & ",")
  ind & vName & " :: struct {\n" & fieldLines.join("\n") & "\n" & ind & "}\n"

proc genTagProjection*(d: Decl, kindName, ind: string): string =
  ## Transitions compare states, so a payload union also needs a tag enum and
  ## a projection from value to tag.
  result = ind & kindName & " :: enum { " & variantTagList(d) & " }\n"
  result.add(ind & "tag_" & d.name & " :: proc(v: " & d.name & ") -> " &
             kindName & " {\n" & ind & "\tswitch _ in v {\n")
  for v in d.typeBody.variants:
    result.add(ind & "\tcase " & d.name & "_" & v.name & ": return ." &
               v.name & "\n")
  result.add(ind & "\t}\n" & ind & "\treturn ." &
             d.typeBody.variants[0].name & "\n" & ind & "}\n")

proc genPayloadUnion*(ctx: var OdinCodegenCtx, d: Decl, kindName: string,
                     hasTransitions: bool, ind: string): string =
  ## Odin has a real tagged union: each variant becomes its own struct and the
  ## union carries them directly — no hand-rolled kind enum, and
  ## `switch v in value` gets exhaustiveness from the compiler.
  var members: seq[string]
  for v in d.typeBody.variants:
    result.add(ctx.genVariantStruct(d, v, ind))
    members.add(d.name & "_" & v.name)
  result.add(ind & d.name & " :: union {" & members.join(", ") & "}\n")
  if hasTransitions:
    result.add(genTagProjection(d, kindName, ind))

proc sumNamesIn(m: Module): HashSet[string] =
  ## The names of every payload-carrying sum declared in `m`. A field of one
  ## of these types needs its own equality proc, not `==`, when a containing
  ## sum's equality is generated.
  for d in m.decls(dkType):
    if d != nil and d.typeBody != nil and d.typeBody.kind == tkSum and
       sumHasPayload(d.typeBody):
      result.incl(d.name)

proc odinFieldNeq(f: FieldDef, ind: string, sums: HashSet[string]): string =
  ## The lines that return false when this field differs.
  ##
  ## Odin will not compare anything holding a dynamic array — not the union,
  ## not the variant struct, not the array — so a Seq field is compared
  ## element by element, and an element that is itself a payload sum goes
  ## through that sum's own generated `_eq`.
  let elem = seqElem(f.typ)
  if elem == nil:
    return ind & "if av." & f.name & " != bv." & f.name & " { return false }\n"
  result = ind & "if len(av." & f.name & ") != len(bv." & f.name &
           ") { return false }\n"
  result.add(ind & "for i := 0; i < len(av." & f.name & "); i += 1 {\n")
  let a = "av." & f.name & "[i]"
  let b = "bv." & f.name & "[i]"
  if elem.kind == tkNamed and elem.name in sums:
    result.add(ind & "  if !" & elem.name & "_eq(" & a & ", " & b &
               ") { return false }\n")
  else:
    result.add(ind & "  if " & a & " != " & b & " { return false }\n")
  result.add(ind & "}\n")

proc genSumEqProc(d: Decl, ind: string, sums: HashSet[string]): string =
  ## Structural `==` for a payload sum, as a PROC: Odin has no operator
  ## overloading, so codegen_odin's genBinary routes `==`/`!=` here.
  ##
  ## Odin refuses to compare a union that is not "simply comparable", and a
  ## recursive sum never is — its edges are dynamic arrays, and neither the
  ## union nor the variant struct nor the array itself can be compared with
  ## `==`. So every field is compared explicitly. A type assertion on each
  ## side picks the ACTIVE variant; the union carries its own tag, so there is
  ## no kind field to check first.
  result = "\n" & ind & d.name & "_eq :: proc(a, b: " & d.name &
           ") -> bool {\n"
  for v in d.typeBody.variants:
    let vName = d.name & "_" & v.name
    result.add(ind & "  if av, aok := a.(" & vName & "); aok {\n")
    result.add(ind & "    _ = av\n")
    result.add(ind & "    bv, bok := b.(" & vName & ")\n")
    result.add(ind & "    _ = bv\n")
    result.add(ind & "    if !bok { return false }\n")
    for f in v.fields:
      result.add(odinFieldNeq(f, ind & "    ", sums))
    result.add(ind & "    return true\n")
    result.add(ind & "  }\n")
  result.add(ind & "  return false\n" & ind & "}\n")

proc genSumIsProcs(d: Decl, ind: string): string =
  ## `S_is_V`: does a value of payload sum S hold variant V? Odin tests a
  ## union's variant only in a statement (`_, ok := x.(S_V)`), so a `match`
  ## used as a VALUE — a ternary chain — calls these (audit T15: it compared
  ## the union against an `SKind` enum no payload sum declares).
  for v in d.typeBody.variants:
    result.add("\n" & ind & d.name & "_is_" & v.name & " :: proc(x: " & d.name &
               ") -> bool {\n" & ind & "  _, ok := x.(" & d.name & "_" & v.name &
               ")\n" & ind & "  return ok\n" & ind & "}\n")

proc fieldDropLine(ctx: var OdinCodegenCtx, t: Type, path, ind: string): string =
  ## The line that releases one owned field of a variant, or "".
  if not ctx.res.owning(ctx.module, t): return ""
  ind & ctx.odinDrop(t, path, ctx.res.dropsDeep(ctx.module, t)) & "\n"

proc genSumDropProc(ctx: var OdinCodegenCtx, d: Decl, ind: string): string =
  ## `S_drop`: frees what a value of the payload sum owns, depth first, by the
  ## type's own shape (rule G). It takes the value, as `rt.tuckDrop` does, so
  ## a parameter can be dropped; a copy of the header shares every buffer it
  ## frees. A recursive sum's edge is a Seq of the sum, which calls back here.
  result = "\n" & ind & d.name & "_drop :: proc(x: " & d.name & ") {\n"
  result.add(ind & "  #partial switch v in x {\n")
  for v in d.typeBody.variants:
    var lines = ""
    for f in v.fields:
      lines.add(ctx.fieldDropLine(f.typ, "v." & f.name, ind & "    "))
    if lines == "": continue
    result.add(ind & "  case " & d.name & "_" & v.name & ":\n")
    result.add(lines)
  result.add(ind & "  }\n" & ind & "}\n")

proc genRecordDropProc(ctx: var OdinCodegenCtx, d: Decl, ind: string): string =
  ## `R_drop`: frees what a record owns, field by field, by the type's own
  ## shape (rule G) rather than by Odin's type information at every drop.
  if not ctx.recordOwns(d): return ""
  var lines = ""
  for f in d.typeBody.fields:
    lines.add(ctx.fieldDropLine(f.typ, "x." & f.name, ind & "  "))
  "\n" & ind & d.name & "_drop :: proc(x: " & d.name & ") {\n" & lines &
    ind & "}\n"

proc genSumType*(ctx: var OdinCodegenCtx, d: Decl): string =
  ## A sum type is a plain enum unless it carries payloads or declares
  ## transitions.
  let ind = "  ".repeat(ctx.indent)
  let hasPayload = sumHasPayload(d.typeBody)
  let hasTransitions = d.typeBody.transitions.len > 0
  if not hasPayload and not hasTransitions:
    # plain enum (also what decision tables key over)
    return ind & d.name & " :: enum { " & variantTagList(d, withValues = true) &
           " }\n"
  let kindName = if hasPayload: d.name & "Kind" else: d.name
  result = if hasPayload:
             ctx.genPayloadUnion(d, kindName, hasTransitions, ind)
           else:
             ind & d.name & " :: enum { " & variantTagList(d) & " }\n"
  if hasPayload: result.add(genSumEqProc(d, ind, sumNamesIn(ctx.module)))
  if hasPayload: result.add(genSumIsProcs(d, ind))
  if hasPayload and d.generics.len == 0: result.add(ctx.genSumDropProc(d, ind))
  if hasTransitions:
    # transition matrix: pure predicate + checked assignment
    result.add(ctx.genTransitionProcs(d, kindName, hasPayload))

proc genRecordType*(ctx: var OdinCodegenCtx, d: Decl): string =
  ## A record as an Odin `struct` (parametric when generic), then its
  ## `validate_<T>` proc when it declares invariants. A fieldless extern type
  ## is an opaque C handle and becomes `rawptr`.
  let ind = "  ".repeat(ctx.indent)
  var fieldsStr: seq[string]
  for f in d.typeBody.fields:
    fieldsStr.add(ind & "\t" & f.name & ": " & ctx.fieldType(d.name, f) & ",")
  let fieldsBody = if fieldsStr.len > 0: fieldsStr.join("\n") else: ""
  # Odin's parametric structs take `$T: typeid` params
  var tGenParts: seq[string]
  for g in d.generics: tGenParts.add("$" & g & ": typeid")
  let tGen = if tGenParts.len > 0: "(" & tGenParts.join(", ") & ")" else: ""
  # A fieldless extern type is an opaque C handle (`typedef struct Foo Foo;`
  # with no definition): unknown size, only ever held as a pointer.
  if d.typeExternHeader != "" and d.typeBody.fields.len == 0:
    return ind & d.name & " :: rawptr\n"
  # Tier 1 records are value types (spec §7.1) — struct, not a pointer type
  var res = ind & d.name & " :: struct" & tGen & " {\n" &
            (if fieldsBody != "": fieldsBody & "\n" else: "") & ind & "}\n"
  var invariantChecks: seq[string]
  # The predicate's bare names are the type's fields; the checker recorded
  # them (Resolution.ownerFields), so they print as `self.<name>`.
  # Built only for a type that has an invariant: the context holds the module
  # by value, so making one copies every declaration (once per type, that made
  # the emit quadratic in the number of types, #23).
  var checkCtx: OdinCodegenCtx
  var checkCtxMade = false
  for member in d.typeMembers:
    if member.kind == dkExpr:
      if not checkCtxMade:
        checkCtx = OdinCodegenCtx(definedVars: initHashSet[string](), indent: 0,
                                  module: ctx.module, realModules: ctx.realModules,
                                  res: ctx.res, used: ctx.used, shapes: ctx.shapes)
        checkCtxMade = true
      # A test and a runtime call, NOT `assert`: `-disable-assert` strips
      # those, which would undo the ruling that invariants survive a release
      # build (2026-08-25, ruling 5). `tuckNoInvariants` is the one opt-out,
      # as on Nim and D; the runtime call reports and exits 1, as theirs do.
      let condStr = checkCtx.genOdinExpr(member.expr)
      invariantChecks.add(ind & "\t\tif !(" & condStr & ") {\n" & ind &
                          "\t\t\trt.tuckInvariantFailed(" &
                          invariantCondLit(member.expr) & ", " &
                          invariantTypeLit(d.name) & ")\n" & ind & "\t\t}")
  if invariantChecks.len > 0:
    # Odin has no overloading, so these are type-qualified rather than
    # relying on the parameter type to disambiguate.
    res.add(ind & "validate_" & d.name & " :: proc(self: " & d.name & ") {\n" &
            ind & "\twhen !#config(tuckNoInvariants, false) {\n" &
            invariantChecks.join("\n") & "\n" & ind & "\t}\n" & ind & "}\n")
    # production sites wrap construction/returns in __validated_T(...)
    res.add(ind & "__validated_" & d.name & " :: proc(v: " & d.name & ") -> " &
            d.name & " {\n" & ind & "\tvalidate_" & d.name & "(v)\n" &
            ind & "\treturn v\n" & ind & "}\n")
  res.add(ctx.genRecordDropProc(d, ind))
  # manager types carry functionality: member fns join the catalog
  for member in d.typeMembers:
    if member.kind == dkFn:
      res.add("\n" & ctx.genOdinDecl(member) & "\n")
  return res

proc genAliasType*(ctx: var OdinCodegenCtx, d: Decl): string =
  ## A type alias: Odin's native `distinct` when the declaration makes a new
  ## type, a `using` wrapper struct when generic, else a plain alias.
  let ind = "  ".repeat(ctx.indent)
  let typeBodyStr = ctx.odinType(d.typeBody)
  if isDistinctAlias(d.typeBody):
    # Odin has `distinct` natively: same bits, incompatible type, and
    # arithmetic/comparison already work on the distinct type. No wrapper
    # struct or operator overloads needed.
    return ind & d.name & " :: distinct " & typeBodyStr & "\n"
  var aGenParts: seq[string]
  for g in d.generics: aGenParts.add("$" & g & ": typeid")
  let aGen = if aGenParts.len > 0: "(" & aGenParts.join(", ") & ")" else: ""
  return ind & d.name & " :: " & (if aGen != "": "struct" & aGen & " { " &
         "using _: " & typeBodyStr & " }" else: typeBodyStr) & "\n"

proc mailboxSize*(m: Module, d: Decl): string =
  ## The resolved NUMBER — see codegen_common.actorQueueSize.
  for attr in d.attrs:
    if attr.name != "queue": continue
    let n = constIntOf(m, attr.value)
    return if n.isSome: $n.get else: attr.value
  DefaultMailboxSize

proc actorFieldLines*(ctx: var OdinCodegenCtx, d: Decl): seq[string] =
  ## The actor state struct's field lines, one per declared field, each typed
  ## through `fieldType` so inline sums hoist under the actor's name.
  let ind = "  ".repeat(ctx.indent)
  for f in d.actorFields:
    result.add(ind & "\t" & f.name & ": " & ctx.fieldType(d.name, f) & ",")

proc collectActorInits(ctx: var OdinCodegenCtx, d: Decl) =
  ## The singleton's starting field values (#87), for the entry point.
  for f in d.actorFields:
    if f.default != nil:
      ctx.actorInits.add(actorSingletonName(d.name) & "." & f.name & " = " &
                         ctx.genOdinExpr(f.default))

proc genInertActor*(ctx: var OdinCodegenCtx, d: Decl, ind: string): string =
  ## No message handlers: an empty enum is invalid. Emit the state, its
  ## singleton, and a drain that just parks — the entry point starts every
  ## declared actor, so the drain has to exist even with nothing to receive.
  let fields = ctx.actorFieldLines(d)
  let body = if fields.len > 0: fields.join("\n") & "\n" else: ""
  ind & d.name & " :: struct {\n" & body & ind & "}\n\n" &
    ind & actorSingletonName(d.name) & ": " & d.name & "\n\n" &
    ind & "drain_" & d.name & " :: proc() -> bool { return false }\n"

proc genMsgEnvelope*(ctx: var OdinCodegenCtx, d: Decl, handlers: seq[ActorMsgHandler],
                    variants: seq[string], ind: string): string =
  ## The message enum and the envelope struct. Handler params ride in the
  ## envelope, deduped by name.
  var msgFields: seq[string]
  var seen = initHashSet[string]()
  for h in handlers:
    for p in h.params:
      if p.name in seen: continue
      seen.incl(p.name)
      msgFields.add(ind & "\t" & p.name & ": " & ctx.odinType(p.typ) & ",")
  ind & d.name & "MsgKind :: enum { " & variants.join(", ") & " }\n" &
    ind & d.name & "Msg :: struct {\n" &
    ind & "\t" & TagField & ": " & d.name & "MsgKind,\n" &
    (if msgFields.len > 0: msgFields.join("\n") & "\n" else: "") &
    ind & "}\n"

proc genActorState*(ctx: var OdinCodegenCtx, d: Decl, ind: string): string =
  ## The actor's state struct: its own fields and its mailbox.
  var fields = ctx.actorFieldLines(d)
  fields.add(ind & "\tmailbox: rt.Mailbox(" & d.name & "Msg, " &
             mailboxSize(ctx.module, d) & "),")
  if actorHasUrgent(d):
    fields.add(ind & "\t" & UrgentMailbox & ": rt.Mailbox(" & d.name & "Msg, " &
               mailboxSize(ctx.module, d) & "),")
  ind & d.name & " :: struct {\n" & fields.join("\n") & "\n" & ind & "}\n\n"

proc newHandlerCtx*(ctx: OdinCodegenCtx, d: Decl): OdinCodegenCtx =
  ## Odin has no methods, so the actor rides as a `self` pointer and field
  ## access inside a handler goes through it: a bare name the checker
  ## resolved to one of the actor's fields prints as `self.<name>`.
  result = OdinCodegenCtx(definedVars: initHashSet[string](),
                          indent: ctx.indent + 1,
                          module: ctx.module, realModules: ctx.realModules,
                          errPolicy: ctx.errPolicy, res: ctx.res, used: ctx.used,
                          shapes: ctx.shapes)

proc adoptHandlerCtx*(ctx: var OdinCodegenCtx, hctx: OdinCodegenCtx) =
  ## Anything the handler bodies hoisted belongs to the enclosing file.
  for h in hctx.hoisted:
    if h notin ctx.hoisted: ctx.hoisted.add(h)
  for sig, name in hctx.recShapes:
    if sig notin ctx.recShapes: ctx.recShapes[sig] = name

proc genHandlerCase*(hctx: var OdinCodegenCtx, h: ActorMsgHandler, ind: string): string =
  ## One dispatch arm: unpack the envelope's fields, then run the body.
  var unpack = ""
  for p in h.params:
    hctx.definedVars.incl(p.name)
    unpack.add(ind & "\t\t" & p.name & " := msg." & p.name & "\n")
  ind & "\tcase ." & msgVariantName(h.name) & ":\n" & unpack &
    hctx.genOdinExpr(h.body)

proc genDispatch*(ctx: var OdinCodegenCtx, d: Decl, handlers: seq[ActorMsgHandler],
                 ind: string): string =
  ## The switch that routes an envelope to its handler.
  var hctx = ctx.newHandlerCtx(d)
  var cases: seq[string]
  # EACH ARM IS ITS OWN SCOPE: a name one handler declares is not declared in
  # the next, or its `let r` prints as an assignment to an undeclared name
  # (#79). genHandlerCase also adds the arm's payload names to the set.
  let outer = hctx.definedVars
  for h in handlers:
    cases.add(hctx.genHandlerCase(h, ind))
    hctx.definedVars = outer
  ctx.adoptHandlerCtx(hctx)
  ind & "handleMsg_" & d.name & " :: proc(self: ^" & d.name & ", msg: " &
    d.name & "Msg) {\n" & ind & "\tswitch msg." & TagField & " {\n" & cases.join("\n") &
    "\n" & ind & "\t}\n" & ind & "}\n"

proc genDrain*(d: Decl, ind: string): string =
  ## The actor's coroutine body. Parks when the mailbox empties;
  ## tuckNotifySend wakes it after a send.
  ##
  ## The idle branch is tuckParkActor, NOT coroYield: coroYield re-queues the
  ## coroutine before suspending, so an idle drain stayed permanently runnable
  ## and tuckRun never reached "nothing ready and nothing waiting". This proc's
  ## comment said "parks" from the start; the code yielded (issue #28). Nim and
  ## D do not have the bug because there the RUNTIME owns the actor loop and
  ## makes this decision — the drain merely reports whether it did work.
  let singleton = actorSingletonName(d.name)
  # `[urgent]` (spec §9.1): the urgent mailbox first, and again after EACH
  # ordinary message — the Nim backend's genActorDrain, as a slice loop.
  proc takeUrgent(at: string): string =
    if not actorHasUrgent(d): return ""
    at & "ub, un := rt.takeBatch(&" & singleton & "." & UrgentMailbox & ")\n" &
      at & "for j in 0 ..< un {\n" &
      at & "\thandleMsg_" & d.name & "(&" & singleton & ", ub[j])\n" &
      at & "\trt.tuckCheckWaiters()\n" &
      at & "\tdidWork = true\n" &
      at & "}\n"
  "\n" & ind & actorSlotName(d.name) & ": rawptr\n" &
    "\n" & ind & "drain_" & d.name & " :: proc() -> bool {\n" &
    ind & "\tdidWork := false\n" & takeUrgent(ind & "\t") &
    # takeBatch swaps the mailbox's two buffers once and returns what was
    # waiting, so this loop holds no lock and copies nothing — the same shape
    # genActorDrain emits for Nim, spelled as a slice because Odin has no
    # iterator to hide it behind.
    ind & "\tbatch, n := rt.takeBatch(&" & singleton & ".mailbox)\n" &
    ind & "\tfor i in 0 ..< n {\n" &
    ind & "\t\thandleMsg_" & d.name & "(&" & singleton & ", batch[i])\n" &
    # After EACH message: a registered predicate is about the exact moment a
    # condition becomes true, and one that went true and false again inside a
    # batch would be missed by a once-per-pass check.
    ind & "\t\trt.tuckCheckWaiters()\n" &
    ind & "\t\tdidWork = true\n" & takeUrgent(ind & "\t\t") &
    ind & "\t}\n" &
    ind & "\treturn didWork\n" & ind & "}\n"

proc odinEnqueue(d: Decl, msg: string, box = "mailbox"): string =
  ## A send helper's enqueue of `msg` under the actor's `on_full` (R6): wait
  ## for room (the default), stop the program, or drop — the bare enqueue
  ## every send used to be.
  let actor = "\"" & actorLabel(d, d.name) & "\""
  case actorOnFull(d)
  of ofDrop: "_ = rt.enqueue(&self." & box & ", " & msg & ")"
  of ofWait: "rt.sendWaiting(&self." & box & ", " & msg & ", " &
             actorSlotName(d.name) & ", " & actor & ")"
  of ofAssert: "rt.sendAsserting(&self." & box & ", " & msg & ", " & actor & ")"

proc genSendHelper*(ctx: var OdinCodegenCtx, d: Decl, h: ActorMsgHandler,
                   ind: string): string =
  ## Enqueue an envelope under the actor's `on_full` (R6, `odinEnqueue`).
  ##
  ## A CONTAINER PAYLOAD IS COPIED IN. `[dynamic]T` assignment copies the
  ## header, so `Msg{xs = xs}` handed the actor the sender's own buffer: the
  ## sender's next write landed in the actor's mailbox, breaking value
  ## semantics and actor isolation at once, and under `--actors:thread` that
  ## is two OS threads on one buffer with no synchronisation. EV-13.
  ##
  ## Copied HERE rather than at each send site because this proc is the one
  ## place every send goes through, and it is where a future move — the send
  ## is really an ownership transfer — would replace the copy.
  var params: seq[string]
  var ctorArgs = TagField & " = ." & msgVariantName(h.name)
  var copies = ""
  for p in h.params:
    params.add(p.name & ": " & ctx.odinType(p.typ))
    ctorArgs.add(", " & p.name & " = " & p.name)
    if copyableContainer(ctx.res, ctx.module, p.typ):
      # Odin parameters are immutable, so shadow before copying — the same
      # two-step the MOVED wrapper uses a few procs up.
      copies.add(ind & "\t" & p.name & " := " & p.name & "\n")
      let fields = movedCopyFields(ctx.res, ctx.module, p.typ)
      if fields.len == 0:
        copies.add(ind & "\t" & p.name & " = rt.tuckSeqCopy(" & p.name & ")\n")
      else:
        for f in fields:
          copies.add(ind & "\t" & p.name & "." & f & " = rt.tuckSeqCopy(" &
                     p.name & "." & f & ")\n")
  let sep = if params.len > 0: ", " else: ""
  "\n" & ind & "send" & h.name.capitalize() & "_" & d.name & " :: proc(self: ^" &
    d.name & sep & params.join(", ") & ") {\n" & copies &
    ind & "\t" & odinEnqueue(d, d.name & "Msg{" & ctorArgs & "}",
                             if urgentSend(d, h.name): UrgentMailbox
                             else: "mailbox") & "\n" &
    # An urgent send is handed over at once, batch or not (`flushNow`).
    (if urgentSend(d, h.name): ind & "\trt.flushNow(&self." & UrgentMailbox & ")\n"
     else: "") &
    # The send NOTIFIES. It never did: the actor parks on a condvar when its
    # mailbox comes up empty, so a send to a parked Odin actor was a lost
    # wakeup — the message sat in the ring and nothing arrived to drain it
    # (KNOWN-BUGS-EVENTS.md EV-5).
    ind & "\trt.tuckNotifySend(" & actorSlotName(d.name) & ")\n" &
    ind & "}\n"

proc genActor*(ctx: var OdinCodegenCtx, d: Decl): string =
  ## An actor emits its message envelope, state struct, singleton, dispatch,
  ## drain loop and one send helper per handler.
  ##
  ## BOTH forms declare a message: `on add({n: int})` and an
  ## `| add -> {n: int}` select arm. Walking only dkFn made every `on select`
  ## actor take the no-handler path, which emits no enum, no mailbox and no
  ## send procs — while the send SITES still called them, so the package did
  ## not compile.
  if isActorTemplate(d): return ""   # `public: Box[T]`: a template, not code
  let ind = "  ".repeat(ctx.indent)
  let handlers = collectHandlers(d)
  var variants: seq[string]
  for h in handlers: variants.add(msgVariantName(h.name))
  ctx.collectActorInits(d)
  if variants.len == 0:
    return ctx.genInertActor(d, ind)
  result = ctx.genMsgEnvelope(d, handlers, variants, ind)
  result.add(ctx.genActorState(d, ind))
  # One instance per declared actor (spec §9.1); sends and field reads target
  # it, so `Counter.total` means `counterSingleton.total`.
  result.add(ind & actorSingletonName(d.name) & ": " & d.name & "\n\n")
  for m in actorMemberFns(d): result.add(ctx.genOdinActorMemberFn(m, d.name) & "\n")
  result.add(ctx.genDispatch(d, handlers, ind))
  result.add(genDrain(d, ind))
  for h in handlers:
    result.add(ctx.genSendHelper(d, h, ind))

proc registryEventStruct*(ctx: var OdinCodegenCtx, d: Decl, ind: string): string =
  ## The event enum and the flat struct carrying every variant's fields,
  ## deduped by name.
  var variants: seq[string]
  var fields: seq[string]
  var seen = initHashSet[string]()
  for v in d.variants:
    variants.add(v.name)
    for f in v.fields:
      if f.name in seen: continue
      seen.incl(f.name)
      fields.add(ind & "\t" & f.name & ": " & ctx.odinType(f.typ) & ",")
  let fieldsBody = if fields.len > 0: fields.join("\n") & "\n" else: ""
  ind & d.name & "Kind :: enum { " & variants.join(", ") & " }\n" &
    ind & d.name & " :: struct {\n" &
    ind & "\t" & TagField & ": " & d.name & "Kind,\n" & fieldsBody & ind & "}\n"

proc registryHandlerCalls*(ctx: OdinCodegenCtx, d: Decl, v: VariantDef,
                          ind: string): string =
  ## Every declared handler for this event, called with the event's fields.
  var calls: seq[string]
  for decl in registryHandlers(ctx.module, d, v):
    var argNames: seq[string]
    for f in v.fields: argNames.add(f.name)
    calls.add(ind & "\t" & handlerProcName(decl) & "(" & argNames.join(", ") & ")")
  if hasForeignHandlers(ctx.res, ctx.module, d, v):
    var argNames: seq[string]
    for f in v.fields: argNames.add(f.name)
    calls.add(ind & "\tfor h in " & handlerListName(d.name, v.name) & " { h(" &
              argNames.join(", ") & ") }")
  if calls.len > 0: calls.join("\n") & "\n" else: ""

proc foreignHandlerLists(ctx: var OdinCodegenCtx, d: Decl, ind: string): string =
  ## One list of function references per event that other modules handle; the
  ## raise proc walks it after calling its own module's handlers.
  for v in d.variants:
    if not hasForeignHandlers(ctx.res, ctx.module, d, v): continue
    var params: seq[string]
    for f in v.fields: params.add(f.name & ": " & ctx.odinType(f.typ))
    result.add(ind & handlerListName(d.name, v.name) & ": [dynamic]proc(" &
               params.join(", ") & ")\n")
  if result != "": result.add("\n")

proc genOdinRegister*(ctx: OdinCodegenCtx, m: Module): string =
  ## What the entry point calls once, before main, to hand this module's
  ## handlers for other modules' registries to those registries, and its
  ## members of an interface another module declares to that module's
  ## function references (implVarName).
  if not registersAnything(m): return ""
  result = RegisterProc & " :: proc() {\n"
  for h in foreignHandlers(m):
    let reg = ctx.res.registryOfHandler(h)
    let pre = if reg == nil: "" else:
      ctx.pkgQualifier(declOrigin(m, ctx.realModules, reg.name, {dkRegistry}))
    result.add("\tappend(&" & pre & ctx.res.handlerListOf(h) & ", " &
               handlerProcName(h) & ")\n")
  for (iface, o) in movedSatisfiers(m):
    let pre = ctx.pkgQualifier(moduleDeclaringType(m, iface.name))
    for mem in iface.ifaceMembers:
      if mem == nil or mem.kind != dkFn: continue
      result.add("\t" & pre & implVarName(iface.name, mem.name, o.name) & " = " &
                 memberProcName(o.name, implementingName(o, iface.name, mem.name)) & "\n")
  result.add("}\n")

proc genOdinBuffer(ctx: var OdinCodegenCtx, d: Decl, ind: string): string =
  ## `buffer NAME: Array[N, T] [at ADDR]`. On a board an `at` buffer is the
  ## memory AT that address: declared external here, and the link defines its
  ## symbol there (board_build.atBufferLinkArgs), as Nim's cast makes it.
  let ty = "[" & $d.bufCount & "]" & ctx.odinType(d.bufElem)
  if metalBuild and d.bufAt != "":
    return ind & "foreign {\n" & ind & "\t@(link_name = \"" & bufferSymbol(d.name) &
           "\")\n" & ind & "\t" & d.name & ": " & ty & "\n" & ind & "}\n"
  ind & d.name & ": " & ty & "\n"

proc genOdinBind(d: Decl): string =
  ## `bind LINE -> fn`: on a board the line's vector entry (a weak
  ## `tuck_irq_<LINE>` the board build generates) calls the bound `[irq]` fn
  ## through this strong one. A C-convention proc has no context, so it makes
  ## the runtime's. A hosted build has no interrupts: nothing to emit.
  if not metalBuild: return ""
  "@(export, link_name = \"tuck_irq_" & d.bindLine & "\")\n" &
    "tuckIrqˑ" & d.bindLine & " :: proc \"c\" () {\n" &
    "\tcontext = rt.tuckMetalContext()\n" &
    "\t" & mangleName(d.bindFn, nkFn) & "()\n}\n\n"

proc eventStoreOdin(d: Decl, v: VariantDef, what: string): string =
  "tuck" & what & "ˑ" & d.name & "ˑ" & v.name

proc metalEventItem(v: VariantDef): string =
  ## The posted occurrence's value: the event's fields as a record.
  var parts: seq[string]
  for f in v.fields: parts.add f.name & " = " & f.name
  "TuckEvˑ" & v.name & "{" & parts.join(", ") & "}"

proc metalQueuedRaiseOdin(ctx: var OdinCodegenCtx, d: Decl, v: VariantDef,
                          q: int, ind: string, stores: var string): string =
  ## A `[stream]`/`[signal]`/`[latest]` event on a board (twin of Nim's
  ## genQueuedRaise): the raise only POSTS, under `critical:`, and readies
  ## the registry's delivery frame; the handlers run there, after the
  ## interrupt returns.
  var fields, params: seq[string]
  for f in v.fields:
    fields.add f.name & ": " & ctx.odinType(f.typ)
    params.add f.name & ": " & ctx.odinType(f.typ)
  let evT = "TuckEvˑ" & d.name & "ˑ" & v.name
  stores.add ind & evT & " :: struct { " & fields.join(", ") & " }\n"
  let item = if v.fields.len == 0: "true" else: metalEventItem(v).replace("TuckEvˑ" & v.name, evT)
  var post = ind & "\ttuckCs := rt.tuckCriticalEnter()\n"
  case v.delivery
  of edStream:
    let buf = eventStoreOdin(d, v, "Q")
    let head = eventStoreOdin(d, v, "QHead")
    let count = eventStoreOdin(d, v, "QCount")
    let dropped = eventStoreOdin(d, v, "Dropped")
    let elem = if v.fields.len == 0: "bool" else: evT
    stores.add ind & buf & ": [" & $q & "]" & elem & "\n" & ind & head & ", " & count &
               ": int\n" & ind & dropped & ": u32\n"
    post.add ind & "\tif " & count & " < " & $q & " {\n" &
             ind & "\t\t" & buf & "[(" & head & " + " & count & ") % " & $q & "] = " & item & "\n" &
             ind & "\t\t" & count & " += 1\n" & ind & "\t} else {\n"
    if v.overflow == "drop_oldest":
      post.add ind & "\t\t" & buf & "[" & head & "] = " & item & "\n" &
               ind & "\t\t" & head & " = (" & head & " + 1) % " & $q & "\n"
    post.add ind & "\t\t" & dropped & " += 1\n" & ind & "\t}\n"
  of edSignal:
    stores.add ind & eventStoreOdin(d, v, "Sig") & ": u32\n"
    post.add ind & "\t" & eventStoreOdin(d, v, "Sig") & " += 1\n"
  of edLatest:
    let elem = if v.fields.len == 0: "bool" else: evT
    stores.add ind & eventStoreOdin(d, v, "Slot") & ": " & elem & "\n" &
               ind & eventStoreOdin(d, v, "Has") & ": bool\n"
    post.add ind & "\t" & eventStoreOdin(d, v, "Slot") & " = " & item & "\n" &
             ind & "\t" & eventStoreOdin(d, v, "Has") & " = true\n"
  of edNone: discard
  post.add ind & "\trt.tuckCriticalExit(tuckCs)\n" &
           ind & "\trt.tuckDeliveryPost(&tuckDeliverˑ" & d.name & ", tuckDrainˑ" & d.name & ")\n"
  ind & raiseProcName(d.name, v.name) & " :: proc(" & params.join(", ") & ") {\n" &
    post & ind & "}\n\n"

proc metalDrainPartOdin(ctx: var OdinCodegenCtx, d: Decl, v: VariantDef, q: int,
                        ind: string): string =
  ## One event's share of the registry's drain: take ONE posted occurrence
  ## and run the handlers on it, with `latest` set as a raise sets it.
  let evT = "TuckEvˑ" & d.name & "ˑ" & v.name
  let elem = if v.fields.len == 0: "bool" else: evT
  result = ind & "\t{\n" & ind & "\t\ttuckGot := false\n" &
           ind & "\t\ttuckItem: " & elem & "\n" &
           ind & "\t\ttuckCs := rt.tuckCriticalEnter()\n"
  case v.delivery
  of edStream:
    let buf = eventStoreOdin(d, v, "Q")
    let head = eventStoreOdin(d, v, "QHead")
    let count = eventStoreOdin(d, v, "QCount")
    result.add ind & "\t\tif " & count & " > 0 {\n" &
               ind & "\t\t\ttuckItem = " & buf & "[" & head & "]\n" &
               ind & "\t\t\t" & head & " = (" & head & " + 1) % " & $q & "\n" &
               ind & "\t\t\t" & count & " -= 1\n" &
               ind & "\t\t\ttuckGot = true\n" & ind & "\t\t}\n"
  of edSignal:
    let sig = eventStoreOdin(d, v, "Sig")
    result.add ind & "\t\ttuckGot = " & sig & " > 0\n" & ind & "\t\t" & sig & " = 0\n"
  of edLatest:
    result.add ind & "\t\tif " & eventStoreOdin(d, v, "Has") & " {\n" &
               ind & "\t\t\ttuckItem = " & eventStoreOdin(d, v, "Slot") & "\n" &
               ind & "\t\t\t" & eventStoreOdin(d, v, "Has") & " = false\n" &
               ind & "\t\t\ttuckGot = true\n" & ind & "\t\t}\n"
  of edNone: discard
  result.add ind & "\t\trt.tuckCriticalExit(tuckCs)\n" &
             ind & "\t\t_ = tuckItem\n" &
             ind & "\t\tif tuckGot {\n" & ind & "\t\t\tresult = true\n"
  var assigns: seq[string]
  for f in v.fields:
    result.add ind & "\t\t\t" & f.name & " := tuckItem." & f.name & "\n"
    assigns.add f.name & " = " & f.name
  let assignStr = if assigns.len > 0: ", " & assigns.join(", ") else: ""
  result.add ind & "\t\t\tlatest" & d.name & " = " & d.name & "{" & TagField & " = ." &
             v.name & assignStr & "}\n" &
             ind & "\t\t\t" & latestRaisedName(d.name) & " = true\n" &
             ctx.registryHandlerCalls(d, v, ind & "\t\t") & ind & "\t\t}\n" & ind & "\t}\n"

proc registryRaiseProc*(ctx: var OdinCodegenCtx, d: Decl, v: VariantDef,
                       ind: string): string =
  ## `raise_<Registry>_<Event>` — record the event as latest, then run its
  ## handlers.
  var params: seq[string]
  var assigns: seq[string]
  for f in v.fields:
    params.add(f.name & ": " & ctx.odinType(f.typ))
    assigns.add(f.name & " = " & f.name)
  let assignStr = if assigns.len > 0: ", " & assigns.join(", ") else: ""
  ind & raiseProcName(d.name, v.name) & " :: proc(" & params.join(", ") &
    ") {\n" & ind & "\tlatest" & d.name & " = " & d.name & "{" & TagField & " = ." &
    v.name & assignStr & "}\n" & ind & "\t" & latestRaisedName(d.name) &
    " = true\n" & ctx.registryHandlerCalls(d, v, ind) &
    ind & "}\n\n"

proc genRegistry*(ctx: var OdinCodegenCtx, d: Decl): string =
  ## An event registry: the event type, the latest-event global, and one
  ## raise proc per event.
  ##
  ## Odin resolves package-level declaration order lazily, so the raise procs
  ## may call handlers declared after them — no forward decls needed.
  let ind = "  ".repeat(ctx.indent)
  result = ctx.registryEventStruct(d, ind) & "\n"
  result.add(ind & "latest" & d.name & ": " & d.name & "\n")
  result.add(ind & latestRaisedName(d.name) & ": bool\n\n")
  result.add(ctx.foreignHandlerLists(d, ind))
  var stores, drain, raises: string
  for v in d.variants:
    # On a board a `[stream]`/`[signal]`/`[latest]` event is delivered later,
    # from the registry's delivery frame (twin of the Nim emitter's).
    if metalBuild and v.delivery != edNone:
      let q = ctx.res.eventQueues.getOrDefault(writtenName(d) & "." & v.name,
                                               DefaultEventQueue)
      raises.add ctx.metalQueuedRaiseOdin(d, v, q, ind, stores)
      drain.add ctx.metalDrainPartOdin(d, v, q, ind)
    else:
      result.add(ctx.registryRaiseProc(d, v, ind))
  if drain != "":
    result.add stores & "\n" & ind & "tuckDeliverˑ" & d.name & ": rt.TuckDelivery\n" &
               ind & "tuckDrainˑ" & d.name & " :: proc() -> (result: bool) {\n" & drain &
               ind & "\treturn\n" & ind & "}\n\n" & raises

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
  # `[emit: "..."]` names the REAL runtime symbol, which may differ from the
  # name Tuck sees — std/seq's `len` binds to `rtSeqLen`, because a runtime
  # proc actually called `len` is ambiguous with Nim's own.
  let rtName = if mem.externEmit != "": mem.externEmit else: mem.name
  let callStr = alias & "." & rtName & "(" & argNames.join(", ") & ")"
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

proc genObjectDecl*(ctx: var OdinCodegenCtx, d: Decl, ind: string): string =
  ## A manager object: fields become an Odin struct, members and anything
  ## composed into it come back as package-level procs.
  var fields: seq[string]
  for f in d.objFields:
    fields.add(ind & "\t" & f.name & ": " & ctx.fieldType(d.name, f) & ",")
  var members = ""
  for member in d.objMembers:
    # lowering.composeObject has already merged every RESOLVED `+ X`. What
    # can still reach here is one that named nothing declared — a sketch.
    if isCompositionEntry(member):
      members.add(ind & "// + " & compositionTargetName(member) &
                  " (undeclared — sketch)\n")
    elif member.kind == dkFn:
      members.add(ctx.genOdinMemberFn(member, d.name) & "\n")
    else:
      members.add(ctx.genOdinDecl(member) & "\n")
  let body = if fields.len > 0: fields.join("\n") & "\n" else: ""
  # manager objects hold var state but are Tier 1 value types too
  # A moved object's struct is the generated module's (iface_hoist); only its
  # members are emitted here.
  if d.hoistedTo != "": return members
  ind & d.name & " :: struct {\n" & body & ind & "}\n\n" & members

proc genOdinFrameDecl(ctx: var OdinCodegenCtx, d: Decl): string =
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
  result = ind & UnhandledHandlerName & " :: proc(code: u16, site: string) {\n" &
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
    cBindings.add(ctx.genCBinding(m))
    if m.externLib != "": cLib = m.externLib
    return ""
  if m.externImpl.len > 0: return ctx.genImplForwarders(m)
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

proc bitConsts*(bf: BitFieldInfo, ind: string): seq[string] =
  ## The shift, and for a range the width and mask.
  result.add(ind & bf.prefix & "_SHIFT :: " & bf.loBit)
  if bf.isRange:
    result.add(ind & bf.prefix & "_WIDTH :: " & bf.hiBit & " - " & bf.loBit &
               " + 1")
    # Full word shifted right, so a 32-bit field does not shift by 32.
    result.add(ind & bf.prefix & "_MASK :: u32(0xffffffff) >> u32(32 - " &
               bf.prefix & "_WIDTH)")

proc bitGetter*(bf: BitFieldInfo, regName, ind: string): string =
  ## A range reads as a masked u32; a single bit reads as a bool. Every access
  ## to the register is volatile (base:intrinsics).
  let load = "intrinsics.volatile_load(" & regName & ")"
  let body = if bf.isRange:
               "return (" & load & " >> u32(" & bf.prefix & "_SHIFT)) & " &
                 bf.prefix & "_MASK"
             else:
               "return (" & load & " & (u32(1) << u32(" & bf.prefix &
                 "_SHIFT))) != 0"
  let retT = if bf.isRange: "u32" else: "bool"
  ind & bf.prefix & "_get :: proc() -> " & retT & " {\n" &
    ind & "\t" & body & "\n" & ind & "}\n"

proc bitSetter*(bf: BitFieldInfo, regName, ind: string): string =
  ## A range clears its mask before OR-ing the shifted value in; a single bit
  ## sets or clears one mask.
  let load = "intrinsics.volatile_load(" & regName & ")"
  let store = "intrinsics.volatile_store(" & regName & ", "
  if bf.isRange:
    return ind & bf.prefix & "_set :: proc(value: u32) {\n" &
           ind & "\tshifted := (value & " & bf.prefix & "_MASK) << u32(" &
             bf.prefix & "_SHIFT)\n" &
           ind & "\t" & store & "(" & load & " &~ (" & bf.prefix &
             "_MASK << u32(" & bf.prefix & "_SHIFT))) | shifted)\n" &
           ind & "}\n"
  ind & bf.prefix & "_set :: proc(on: bool) {\n" &
    ind & "\tmask := u32(1) << u32(" & bf.prefix & "_SHIFT)\n" &
    ind & "\tif on { " & store & load & " | mask) } else { " & store &
      load & " &~ mask) }\n" & ind & "}\n"

proc genRegister*(ctx: OdinCodegenCtx, d: Decl, ind: string): string =
  ## Memory-mapped register. Every backend now lowers this the same way —
  ## attribute; Odin has neither, so the bits become named masks plus a typed
  ## pointer at the MMIO address — the accessors read/write through it.
  var consts: seq[string]
  var accessors: seq[string]
  for f in d.regFields:
    let bf = decodeBitField(d.name, f)
    consts.add(bitConsts(bf, ind))
    if bf.canRead: accessors.add(bitGetter(bf, d.name, ind))
    if bf.canWrite: accessors.add(bitSetter(bf, d.name, ind))
  ind & d.name & " := cast(^u32)(uintptr(" & d.regAddress & "))\n" &
    consts.join("\n") & "\n" & accessors.join("")

proc genOdinTypeDecl(ctx: var OdinCodegenCtx, d: Decl): string =
  ## A `type`: a sum, a record, or an alias of another type.
  if d.typeBody == nil: return ""
  if d.typeBody.kind == tkSum: ctx.genSumType(d)
  elif d.typeBody.kind == tkRecord: ctx.genRecordType(d)
  else: ctx.genAliasType(d)

proc genOdinConst(ctx: var OdinCodegenCtx, d: Decl, ind: string): string =
  ## A literal is a true compile-time constant (`::`); structured data
  ## becomes a package-level var, still one-time and immutable in intent.
  ctx.atGlobalScope = true
  defer: ctx.atGlobalScope = false
  if d.constVal != nil and d.constVal.kind == exkLit:
    ind & d.name & " :: " & ctx.genOdinExpr(d.constVal)
  else:
    ind & d.name & " := " & ctx.genOdinExpr(d.constVal)

proc genOdinPool(ctx: var OdinCodegenCtx, d: Decl, ind: string): string =
  ## spec 7.2: one package-level instance; acquire/release are the runtime's
  ## generic procs, reached as `Pool.acquire` -> `rt.acquire(&Pool)`.
  ind & d.name & ": rt.ObjectPool(" & ctx.odinType(d.poolElem) & ", " &
    $d.poolCount & ")\n"

proc genOdinSlabDrops(d: Decl, elem: string, owns: seq[string],
                      ind: string): string =
  ## The slab's `free`, `set` and `reset` for an element that owns heap:
  ## Odin has no destructors, so each deletes what a value it ends owns
  ## before the runtime's own step. Nim and D drop it with their generic
  ## `tuckDrop`; here it is spelt per slab, by its Seq fields.
  let s = d.name
  proc drops(c, ind: string): string =
    for _ in owns:
      result.add ind & "rt.tuckDrop(" & c & ".value)\n"
  result = ind & s & "_free :: proc(r: rt.SlabRef) {\n" &
    ind & "\tc := rt.tuckSlabCell(&" & s & ", r)\n" & drops("c", ind & "\t") &
    ind & "\trt.tuckSlabFree(&" & s & ", r)\n" & ind & "}\n"
  result.add ind & s & "_set :: proc(r: rt.SlabRef, v: " & elem & ") {\n" &
    ind & "\tc := rt.tuckSlabCell(&" & s & ", r)\n" & drops("c", ind & "\t") &
    ind & "\tc.value = v\n" & ind & "}\n"
  # A reset ends every live cell's value at once: each one's heap goes here.
  result.add ind & s & "_reset :: proc() {\n" &
    ind & "\tfor i in 0 ..< " & s & ".len {\n" &
    ind & "\t\tc := rt.tuckSlabCellAt(&" & s & ", i)\n" &
    ind & "\t\tif c.link == rt.SLAB_LIVE {\n" & drops("c", ind & "\t\t\t") &
    ind & "\t\t}\n" & ind & "\t}\n" &
    ind & "\trt.tuckSlabReset(&" & s & ")\n" & ind & "}\n"

proc genOdinArena(ctx: var OdinCodegenCtx, d: Decl, ind: string): string =
  ## An arena (slab proposal §9): its budget, and its reset — every slab the
  ## checker made for it, through the slab's own reset when its values own
  ## heap (genOdinSlabDrops), then the budget, emptied.
  result = ind & d.name & " := rt.ArenaBudget{size = " & $d.arenaSize & "}\n" &
           ind & arenaResetProc(d.name) & " :: proc() {\n"
  for s in slabsOfArena(ctx.module, d):
    if ctx.odinSlabOwns(s).len > 0:
      result.add ind & "\t" & s.name & "_reset()\n"
    else:
      result.add ind & "\trt.tuckSlabReset(&" & s.name & ")\n"
  result.add ind & "\t" & d.name & ".used = 0\n" & ind & "}\n"

proc genOdinSlabsRelease*(ctx: var OdinCodegenCtx, m: Module): string =
  ## Every slab this module declares, handed back at exit under TUCK_TRACK
  ## (live values first, through the slab's own `reset` when they own heap),
  ## so the tracker names what the program leaked. Public and called by the
  ## entry point unconditionally, which keeps this package's import used.
  result = SlabsReleaseProc & " :: proc() {\n\twhen rt.TUCK_TRACK {\n"
  for d in m.decls(dkSlab):
    if ctx.odinSlabOwns(d).len > 0: result.add "\t\t" & d.name & "_reset()\n"
    result.add "\t\trt.tuckSlabRelease(&" & d.name & ")\n"
  result.add "\t}\n}\n"

proc genOdinActorsBoot*(ctx: OdinCodegenCtx, m: Module): string =
  ## What an imported module's package hands the entry point to boot its
  ## actors: their starting field values (#87), then each drain started with
  ## its slot KEPT in this package. The entry cannot do either itself — the
  ## singleton, the slot and the drain are this package's (A18, A32).
  result = ActorsBootProc & " :: proc() {\n"
  for s in ctx.actorInits: result.add "\t" & s & "\n"
  for d in m.decls:
    if runsActor(d):
      result.add "\t" & actorSlotName(d.name) & " = rt." & actorStarter(d) & "(drain_" &
                 d.name & ")\n"
  result.add "}\n"

proc genOdinSlab(ctx: var OdinCodegenCtx, d: Decl, ind: string): string =
  ## A slab: one package-level instance of the storage its attributes chose,
  ## zero but for its written name (the stale-reference messages carry it).
  let elem = ctx.odinType(d.slabElem)
  let store = case d.slabStorage
              of ssChunked: "rt.SlabChunked(" & elem & ")"
              of ssFixed: "rt.SlabFixed(" & elem & ", " & $d.slabCount & ")"
              of ssContiguous: "rt.SlabSeq(" & elem & ")"
  result = ind & d.name & " := " & store & "{name = " &
           escape(slabLabel(d)) & "}\n"
  let owns = ctx.odinSlabOwns(d)
  if owns.len > 0: result.add genOdinSlabDrops(d, elem, owns, ind)

proc collectStaticAssert(ctx: var OdinCodegenCtx, d: Decl): string =
  ## Odin's `#assert` does not reach a runtime value, so the entry point
  ## asserts these; nothing is emitted in place.
  ctx.staticAsserts.add(ctx.genOdinExpr(d.assertExpr))
  ""

proc genOdinFnSig(ctx: var OdinCodegenCtx, d: Decl, ind: string): string =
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

proc implVarDecls(ctx: var OdinCodegenCtx, d: Decl, sats: seq[Decl], ind: string): string =
  ## Satisfiers whose members live in a module this one cannot import: one
  ## function reference per contract member, filled in at start-up (tuckRegister)
  ## and called through by this module's dispatch.
  for v in implVars(ctx.res, ctx.module, d, sats):
    let selfT = ctx.importedTypeQualifier(v.sat.name)
    var params: seq[string]
    for i, p in v.mem.fnParams:
      let ty = if isSelfType(p.typ): (if i == 0 and v.selfByRef: "^" else: "") & selfT
               else: ctx.odinType(p.typ)
      params.add(p.name & ": " & ty)
    let rt = v.mem.fnReturnType
    let ret = if rt == nil or (rt.kind == tkNamed and rt.name in ["void", "unit"]): ""
              elif isSelfType(rt): " -> " & selfT
              else: " -> " & ctx.odinType(rt)
    result.add("\n" & ind & v.name & ": proc(" & params.join(", ") & ")" & ret & "\n")

proc genOdinInterface(ctx: var OdinCodegenCtx, d: Decl, ind: string): string =
  ## A VARIANT over the satisfying types, copied in — mirrors the Nim backend
  ## (spec §5.3). Odin's tagged union does what Nim's case-object does: the
  ## payload is the object itself, so the value owns its data and there is no
  ## lifetime question.
  let sats = ctx.satisfiersOf(d.name)
  if sats.len == 0:
    return ind & "// interface " & d.name & ": no satisfying types\n"
  var tags: seq[string]
  var fields: seq[string]
  for st in sats:
    tags.add(d.name & "_is_" & st.name)
    fields.add(ind & "\t" & st.name & "Val: " &
               ctx.importedTypeQualifier(st.name) & ",")
  result = ind & d.name & "Tag :: enum { " & tags.join(", ") & " }\n\n"
  result.add(ind & d.name & " :: struct {\n" &
             ind & "\ttag: " & d.name & "Tag,\n" &
             fields.join("\n") & "\n" & ind & "}\n")
  result.add(ctx.implVarDecls(d, sats, ind))

proc genOdinDecl*(ctx: var OdinCodegenCtx, d: Decl): string =
  ## One top-level declaration. Every DeclKind is named, so a new one fails
  ## to compile here until it is decided (CLAUDE.md).
  if d == nil: return ""
  if d.kind in {dkType, dkObject, dkInterface, dkActor, dkRegister} and d.origin != NoModule:
    return ""  # defined in its own module; that module's Odin file has it
  let ind = "  ".repeat(ctx.indent)
  case d.kind
  of dkFn:
    # A fn that can pause keeps its ordinary form and gains a frame form.
    ctx.genOdinFnDecl(d) & (if d.isFrameDecl: "\n" & ctx.genOdinFrameDecl(d) else: "")
  of dkType: (if d.hoistedTo != "": "" else: ctx.genOdinTypeDecl(d))
  of dkObject: ctx.genObjectDecl(d, ind)
  of dkActor: ctx.genActor(d)
  of dkTask: ctx.genTaskDecl(d, ind)
  of dkConst: ctx.genOdinConst(d, ind)
  of dkExpr: ctx.genOdinExpr(d.expr)
  of dkRegister: ctx.genRegister(d, ind)
  of dkBuffer: ctx.genOdinBuffer(d, ind)
  of dkBind: genOdinBind(d)
  of dkDevice, dkSystem, dkFulfils: ""   # the system layer is checked, never emitted
  of dkRegistry: ctx.genRegistry(d)
  of dkStaticAssert: ctx.collectStaticAssert(d)
  of dkErrors: ctx.genErrHandler(d, ind)
  of dkResources: genOdinResourceTables(d, ind)
  of dkMixin, dkExtern, dkPending: ctx.genMixinBlock(d)
  of dkPool: ctx.genOdinPool(d, ind)
  of dkSlab: ctx.genOdinSlab(d, ind)
  of dkArena: ctx.genOdinArena(d, ind)
  of dkFnSig: ctx.genOdinFnSig(d, ind)
  of dkInterface: ctx.genOdinInterface(d, ind)
  of dkImport: ""     # same project, same namespace: no import line
  of dkGroup: ""      # a compile-time bound (spec §5.5), resolved away
  of dkSatisfies: ""  # folded into the object's own list before checking
  of dkWhen: ""       # resolved away by modules.resolveWhenBlocks
  of dkPublic: ""     # a list of names, not a declaration
  of dkSelect: ""     # an actor's arms are emitted with the actor
