# compiler/codegen_decl.nim
#
# Declaration codegen for the Nim backend: genDecl's dispatch (one arm per
# DeclKind) and everything it calls — fn/object/actor/registry/register/
# mixin/err-handler. Calls INTO codegen.nim's genExpr for fn
# bodies (one-way: genExpr never calls back into anything here).
import ast, strutils, sets, tables, sequtils
import mangle   # mangleName — a requirement's emitted spelling, for `mixin`
import resolution
import ast_query
import codegen_common, codegen_type
import codegen_ctx
import concurrency, codegen_stages   # stackless frames (#216)
import ./codegen

proc genDecl*(ctx: var CodegenCtx, d: Decl): string
  ## Forward-declared: genRecordType (manager-type member fns) recurses
  ## into it before its own definition.

proc genPendingStub*(d: Decl): string =
  ## A `pending` fn as a Nim stub that prints "TUCK PENDING" to stderr when
  ## called. One generic parameter per declared one, so any argument types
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
  return "proc " & fnNameSanitized & "*" & paramStr & ": " & retTypeStr &
         " =\n  stderr.writeLine(\"TUCK PENDING: " & d.writtenName &
         " invoked (not implemented)\")\n"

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
    result.add(p.name & ": " & genType(p.typ))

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

proc genMemberFn*(ctx: var CodegenCtx, m: Decl, objName: string): string =
  ## lowering.normalizeSelf has already given the member its `self`
  ## parameter, and rewrite.bindSelf resolved `Self` to the object. What is
  ## left here is the one thing that is a NIM question: a member that
  ## changes its object takes `self: var T`, so the change reaches the
  ## caller's value; one that only reads takes `self: T`, so it may be called
  ## on a parameter or a `let` (typecheck.checkSelfWrites, ruled 2026-09-28).
  var params = m.fnParams
  for i in 0 ..< params.len:
    if params[i].name == "self" and writesSelf(ctx.res, m):
      params[i].typ = Type(span: m.span, kind: tkNamed,
                           name: "var " & objName)
  # QUALIFIED, like Odin and D. Nim overloads on the self parameter's type so
  # a bare `noise` compiled, but a bare name also collided with a top-level
  # `noise` at mangling time and silently called the wrong one (#50). One
  # naming rule across the three makes that collision impossible instead of
  # resolving it by precedence.
  let copy = Decl(span: m.span, kind: dkFn,
                  name: memberProcName(objName, m.name), fnParams: params,
                  fnReturnType: m.fnReturnType, fnBody: m.fnBody,
                  fnEffects: m.fnEffects, fnGenerics: m.fnGenerics,
                  fnDepth: m.fnDepth)
  ctx.genFnDecl(copy)

proc genActorMemberFn*(ctx: var CodegenCtx, m: Decl, actorName: string): string =
  ## An actor's member `fn` (A24). Its state rides as `self`, the ref object
  ## `handleMsg` holds, so a field write reaches the singleton; a bare field
  ## name prints as `self.<name>` (isOwnerField) as it does in a handler.
  let copy = Decl(span: m.span, kind: dkFn, id: m.id,
                  name: memberProcName(actorName, m.name),
                  fnParams: @[actorSelfParam(actorName, m)] & m.fnParams,
                  fnReturnType: m.fnReturnType, fnBody: m.fnBody,
                  fnEffects: m.fnEffects, fnDepth: m.fnDepth)
  ctx.genFnDecl(copy)

proc sharedTags*(m: Module): HashSet[string] =
  ## Variant names declared by more than one sum type in the module. Nim lets
  ## an enum field be used bare only while it is unambiguous (issue #102).
  var seen: HashSet[string]
  for d in m.decls:
    if d != nil and d.kind == dkType and d.typeBody != nil and
       d.typeBody.kind == tkSum:
      for v in d.typeBody.variants:
        if v.name in seen: result.incl v.name
        seen.incl v.name

proc genTransitionProcs*(d: Decl, kindName: string, hasPayload: bool,
                         shared: HashSet[string] = initHashSet[string]()): string =
  ## The two procs a sum with a `transitions` block gets: `canTransition`, a
  ## pure case over the allowed edges, and `transitionTo`, which raises on a
  ## disallowed edge before assigning.
  var canLines: seq[string]
  canLines.add("proc canTransition*(frm, to: " & kindName & "): bool =")
  canLines.add("  case frm")
  proc tag(n: string): string =
    if n in shared: kindName & "." & n else: n
  for v in d.typeBody.variants:
    let allowed = allowedTransitions(d.typeBody, v.name)
    if allowed.len > 0:
      canLines.add("  of " & tag(v.name) & ": to in {" &
                   allowed.mapIt(tag(it)).join(", ") & "}")
    else:
      canLines.add("  of " & tag(v.name) & ": false")
  var res = canLines.join("\n") & "\n"
  let kindOf = if hasPayload: ".kind" else: ""
  res.add("proc transitionTo*(self: var " & d.name & ", target: " & d.name & ") =\n" &
          "  if not canTransition(self" & kindOf & ", target" & kindOf & "):\n" &
          "    raise newException(ValueError, \"Invalid transition \" & $self" & kindOf &
          " & \" -> \" & $target" & kindOf & ")\n" &
          "  self = target\n")
  return res

proc genSumEquality(d: Decl): string =
  ## `==` for a payload sum.
  ##
  ## Nim's structural `==` for objects walks `fields`, and that iterator does
  ## not work over a CASE object: comparing two of them reported "parallel
  ## 'fields' iterator does not work for 'case' objects", pointing into
  ## Nim's system.nim. So `a == b` on any payload sum failed to build — with
  ## or without recursion, and on this backend alone. Odin compares its
  ## tagged union natively and D its tagged struct, so this compiled on two
  ## backends out of three.
  ##
  ## Same tag, then the ACTIVE payload only. Comparing the inactive branches
  ## is what Nim refuses and would be meaningless anyway — a union's other
  ## arms hold whatever was last written there.
  ## `{.noSideEffect.}` is explicit because Nim cannot INFER it through
  ## recursion, and a recursive sum's `==` is recursive by construction:
  ## comparing two `Add`s compares their `seq[Expr]` edges, which compares
  ## two more Exprs. Without the pragma that reported "'==' can have side
  ## effects" from inside Nim's own comparisons.nim.
  result = "\nproc `==`*(a, b: " & d.name & "): bool {.noSideEffect.} =\n" &
           "  if a.kind != b.kind: return false\n" &
           "  case a.kind\n"
  for v in d.typeBody.variants:
    if v.fields.len == 0:
      result.add("  of " & v.name & ": true\n")
    else:
      let f = sumPayloadField(v.name)
      result.add("  of " & v.name & ": a." & f & " == b." & f & "\n")

proc genSumDrop(d: Decl): string =
  ## `tuckDrop` for a payload sum: the live variant's payload, dropped
  ## deeply. Nim's `fields` does not work over a CASE object, so the runtime's
  ## generic drop cannot reach the variants; this overload is the one a drop
  ## of the sum (or of anything holding it) finds.
  result = "\nproc tuckDrop*(x: var " & d.name & ") =\n  case x.kind\n"
  for v in d.typeBody.variants:
    if v.fields.len == 0:
      result.add("  of " & v.name & ": discard\n")
    else:
      result.add("  of " & v.name & ": tuckDrop(x." & sumPayloadField(v.name) & ")\n")

proc genPayloadUnion(d: Decl, kindName: string): string =
  ## The tagged union: a kind enum, an object type of its own for each
  ## variant's payload, and the case object holding one field per variant
  ## (named after it: no cross-branch name clashes). One `type` section, so
  ## the payload types and the sum may refer to each other.
  var tags: seq[string]
  for v in d.typeBody.variants: tags.add(v.name)
  result.add("type\n  " & kindName & "* = enum " & tags.join(", ") & "\n")
  for v in d.typeBody.variants:
    if v.fields.len == 0: continue
    result.add("  " & sumPayloadType(d.name, v.name) & "* = object\n")
    for f in v.fields:
      result.add("    " & f.name & "*: " & genType(f.typ) & "\n")
  result.add("  " & d.name & "* = object\n    case kind*: " & kindName & "\n")
  for v in d.typeBody.variants:
    if v.fields.len == 0:
      result.add("    of " & v.name & ": discard\n")
    else:
      result.add("    of " & v.name & ": " & sumPayloadField(v.name) & "*: " &
                 sumPayloadType(d.name, v.name) & "\n")

proc genSumType*(ctx: var CodegenCtx, d: Decl): string =
  ## A sum type as Nim: a plain `enum` when no variant has a payload, else a
  ## `<Name>Kind` enum plus a case object whose branches each hold one NAMED
  ## object (`<Name>_<Variant>`). Named, not a tuple: Nim's classic runtime
  ## cannot generate C for a recursive type through an anonymous tuple
  ## (`Expr` holding `seq[Expr]` in a variant), which a program built
  ## `--mm:none` needs. Payload sums also get structural `==`; transitions add their
  ## procs.
  let hasPayload = sumHasPayload(d.typeBody)
  let hasTransitions = d.typeBody.transitions.len > 0
  if not hasPayload and not hasTransitions:
    # plain enum (also what decision tables key over)
    var tags: seq[string]
    for v in d.typeBody.variants:
      tags.add(if v.value != "": v.name & " = " & v.value else: v.name)
    return "type " & d.name & "* = enum " & tags.join(", ") & "\n"

  var res = ""
  var kindName = d.name
  if hasPayload:
    kindName = d.name & "Kind"
    res.add(genPayloadUnion(d, kindName))
  else:
    res.add("type " & d.name & "* = enum ")
    var tags: seq[string]
    for v in d.typeBody.variants: tags.add(v.name)
    res.add(tags.join(", ") & "\n")

  if hasPayload:
    res.add(genSumEquality(d))
    res.add(genSumDrop(d))
  if hasTransitions:
    # transition matrix: pure predicate + checked assignment
    res.add(genTransitionProcs(d, kindName, hasPayload, sharedTags(ctx.module)))
  return res

proc genRecordType*(ctx: var CodegenCtx, d: Decl): string =
  ## A record as a Nim value `object`, followed by its invariant validator and
  ## its member fns. A record declared in a C `extern` block imports the C
  ## struct instead (a pointer alias when it has no fields — an opaque handle).
  var fieldsStr: seq[string]
  for f in d.typeBody.fields:
    fieldsStr.add("  " & f.name & "*: " & ctx.fieldType(d.name, f))
  let fieldsBody = if fieldsStr.len > 0: fieldsStr.join("\n") else: "  discard"
  let tGen = if d.generics.len > 0: "[" & d.generics.join(", ") & "]" else: ""
  # A C struct (declared inside `extern [c, header: ...]`) must DECLARE the
  # foreign type, not define a second one: Nim #includes the header, so a
  # plain object would be a distinct C type with identical layout and the
  # C compiler rejects the call ("cannot convert struct <anonymous>").
  # Mirrors how Nim's own posix module binds `struct timespec`. `bycopy`
  # keeps it passed by value, which is the C signature's contract.
  if d.typeExternHeader != "":
    # A FIELDLESS extern type is an opaque handle: `typedef struct Foo Foo;`
    # with no definition in the header. Its size is unknown, so it can only
    # ever be held as a pointer — `bycopy` would ask C for a size it does
    # not have ("unknown type size"). The alias is what callers name.
    if d.typeBody.fields.len == 0:
      return "type " & d.name & "Obj {.importc: \"" & d.name & "\", header: \"" &
             d.typeExternHeader & "\", incompleteStruct.} = object\n" &
             "type " & d.name & "* = ptr " & d.name & "Obj\n"
    return "type " & d.name & "* {.importc: \"" & d.name & "\", header: \"" &
           d.typeExternHeader & "\", bycopy.} = object\n" & fieldsBody & "\n"
  # Tier 1 records are value types (spec §7.1) — plain object, not ref
  var res = "type " & d.name & "*" & tGen & " = object\n" & fieldsBody & "\n"
  var invariantChecks: seq[string]
  # The predicate's bare names are the type's fields; the checker
  # recorded them (Resolution.ownerFields), so they print as `self.<name>`.
  var checkCtx = CodegenCtx(definedVars: initHashSet[string](), indent: 0,
                            res: ctx.res)
  for member in d.typeMembers:
    if member.kind == dkExpr:
      let condStr = checkCtx.genExpr(member.expr)
      # NOT `assert`: `-d:release` strips it outright, which is exactly
      # the build where a violated invariant means corrupt data.
      # ROADMAP's 2026-08-25 ruling 5 says invariants stay on in release,
      # opt-out only — `tuckNoInvariants` is that opt-out, independent of
      # `release`/`danger` (mirrors the D backend's `tuckNoInvariants`).
      invariantChecks.add("  if not (" & condStr & "): tuckInvariantFailed(" &
                          invariantCondLit(member.expr) & ", " &
                          invariantTypeLit(d.name) & ")")
  if invariantChecks.len > 0:
    res.add("\nproc validate*(self: " & d.name & ") =\n  when not defined(tuckNoInvariants):\n" &
            invariantChecks.join("\n").indent(2) & "\n")
  # manager types carry functionality: member fns join the catalog
  for member in d.typeMembers:
    if member.kind == dkFn:
      res.add("\n" & ctx.genDecl(member) & "\n")
  return res

proc genAliasType*(d: Decl): string =
  ## A type alias: a `distinct` with borrowed arithmetic, comparison and `$`
  ## when the declaration makes it a new type, else a plain Nim alias.
  let typeBodyStr = genType(d.typeBody)
  if isDistinctAlias(d.typeBody):
    # Nim distinct + borrowed ops: same bits, incompatible type
    var res = "type " & d.name & "* = distinct " & typeBodyStr & "\n"
    # `div`/`mod` are INTEGER ops in Nim — borrowing them for a float
    # base makes the type fail to compile the moment it is declared,
    # which is what blocked the language's own recommended unit-safety
    # pattern (`distinct Miles = f64`, mirroring std/time's u32 units)
    # for every non-integer unit.
    let isFloat = typeBodyStr in ["float32", "float64", "float"]
    let arith = if isFloat: @["+", "-", "*"]
                else: @["+", "-", "*", "div", "mod"]
    for op in arith:
      res.add("proc `" & op & "`*(a, b: " & d.name & "): " & d.name & " {.borrow.}\n")
    for op in ["==", "<", "<="]:
      res.add("proc `" & op & "`*(a, b: " & d.name & "): bool {.borrow.}\n")
    res.add("proc `$`*(a: " & d.name & "): string {.borrow.}\n")
    return res
  let aGen = if d.generics.len > 0: "[" & d.generics.join(", ") & "]" else: ""
  return "type " & d.name & "*" & aGen & " = " & typeBodyStr & "\n"

proc genMsgTypes*(handlers: seq[ActorMsgHandler],
                 msgEnumName, msgTypeName: string): string =
  ## The message-kind enum + the message envelope object. Handler params ride
  ## in the envelope, deduped by name across handlers.
  var enumVariants: seq[string]
  for h in handlers:
    enumVariants.add(msgVariantName(h.name))
  var msgFields: seq[string]
  var seen = initHashSet[string]()
  for h in handlers:
    for p in h.params:
      if p.name notin seen:
        seen.incl(p.name)
        msgFields.add("  " & p.name & "*: " & genType(p.typ))
  let enumStr = "type " & msgEnumName & "* = enum " & enumVariants.join(", ") & "\n"
  let envelopeStr = "type " & msgTypeName & "* = object\n  " & TagField &
                    "*: " & msgEnumName & "\n" &
                    (if msgFields.len > 0: msgFields.join("\n") & "\n" else: "")
  enumStr & envelopeStr

proc actorStateName*(actorType: string): string =
  ## The object an actor's state lives in; the actor type itself is a
  ## pointer to its one static instance.
  actorType & "State"

proc actorStorageName*(actorType: string): string =
  actorType & "Storage"

proc genActorState*(ctx: var CodegenCtx, d: Decl, msgTypeName,
                   queueSize: string): string =
  ## The actor's state: declared fields + mailbox, in a plain object. The
  ## actor type is a POINTER to the one static instance (spec §9: an actor is
  ## a singleton), not a `ref`: a ref needs Nim's heap to allocate, which a
  ## freestanding build does not have (`system module needs: newObj`), and
  ## a singleton never needed a heap in the first place.
  var fieldsStr: seq[string]
  for f in d.actorFields:
    fieldsStr.add("  " & f.name & "*: " & ctx.fieldType(d.name, f))
  fieldsStr.add("  mailbox*: Mailbox[" & msgTypeName & ", " & queueSize & "]")
  if actorHasUrgent(d):
    fieldsStr.add("  " & UrgentMailbox & "*: Mailbox[" & msgTypeName & ", " &
                  queueSize & "]")
  "type " & d.name & "* = ptr " & actorStateName(d.name) & "\n" &
    "type " & actorStateName(d.name) & "* = object\n" & fieldsStr.join("\n") & "\n"

proc genActorDispatch*(ctx: CodegenCtx, d: Decl, msgTypeName: string,
                      handlers: seq[ActorMsgHandler]): string =
  ## The `handleMsg` proc: a case over the message kind. Runs in its own ctx
  ## (its own locals); realModules/module are inherited so qualified calls
  ## (e.g. sys::exit) resolve as `module.fn`. A bare name the checker resolved
  ## to one of the actor's fields prints as `self.<name>`.
  var hctx = CodegenCtx(definedVars: initHashSet[string](), indent: 2,
                        realModules: ctx.realModules, module: ctx.module,
                        moduleName: ctx.moduleName, res: ctx.res)
  # a block body self-indents; a single-expression arm body needs the arm indent
  proc armBody(e: Expr): string =
    ## One handler arm's body, indented to sit under its `of` branch.
    let raw = hctx.genExpr(e)
    if e != nil and e.kind == exkBlock: raw else: "    " & raw
  var handlerCases: seq[string]
  # EACH ARM IS ITS OWN SCOPE. `definedVars` decides declaration against
  # assignment, and one set for the whole actor made a second handler's
  # `let r` an assignment to the `r` a sibling arm declared — undeclared
  # identifier, on correct Tuck (#79).
  let outer = hctx.definedVars
  for h in handlers:
    var caseBody = ""
    for p in h.params:
      caseBody.add("    let " & p.name & " = msg." & p.name & "\n")
    handlerCases.add("  of " & msgVariantName(h.name) & ":\n" & caseBody & armBody(h.body))
    hctx.definedVars = outer
  "proc handleMsg*(self: " & d.name & ", msg: " & msgTypeName & ") =\n  case msg." & TagField & "\n" &
    handlerCases.join("\n") & "\n"

proc genActorDrain*(drainName, singleton: string, urgent = false): string =
  ## The drain closure: take everything waiting, dispatch it, report progress.
  ## The scheduler registers this; it never sees the concrete Msg type.
  ##
  ## `messages` swaps the mailbox's two buffers once and then yields each
  ## message in place, so this loop holds no lock and copies nothing — which
  ## is why it names no message type any more.
  result =
    "proc " & drainName & "(): bool {.gcsafe.} =\n" &
    "  {.cast(gcsafe).}:\n" &
    "    result = false\n"
  # `[urgent]` (spec §9.1): the urgent mailbox is emptied first, and again
  # after EACH ordinary message, so an urgent one sent while a backlog is
  # being worked through is taken next rather than after it.
  let takeUrgent =
    "for u in messages(" & singleton & "." & UrgentMailbox & "):\n" &
    "  handleMsg(" & singleton & ", u)\n" &
    "  tuckCheckWaiters()\n" &
    "  result = true"
  if urgent: result.add takeUrgent.indent(4) & "\n"
  result.add(
    "    for m in messages(" & singleton & ".mailbox):\n" &
    "      handleMsg(" & singleton & ", m)\n" &
    # After EACH message, not once per drain pass: a registered predicate is
    # about the exact moment a condition becomes true, and a condition that
    # went true and false again inside one batch would otherwise be missed.
    # Costs one length check when nobody is waiting.
    "      tuckCheckWaiters()\n" &
    "      result = true\n")
  if urgent: result.add takeUrgent.indent(6) & "\n"

proc genActor*(ctx: var CodegenCtx, d: Decl): string =
  ## An actor as Nim: message kinds and envelope, the ref-object state, its
  ## one global singleton, the dispatch and drain procs, and the
  ## `registerActor<Name>` hook main's prologue calls. An actor with no
  ## handlers is just its state object.
  if isActorTemplate(d): return ""   # `public: Box[T]`: a template, not code
  let queueSize = actorQueueSize(ctx.module, d)
  let handlers = collectHandlers(d)
  let msgEnumName = d.name & "MsgKind"
  let msgTypeName = d.name & "Msg"

  let singleton = actorSingletonName(d.name)   # spec §9: one global per actor
  if handlers.len == 0:
    # No handlers: an empty enum is invalid Nim, so no message type and no
    # mailbox. The state and its singleton still exist — its fields are read
    # by name (`Grow.items`) — with their initialisers, and its member fns
    # (audit C17: the singleton was missing, so Nim alone did not build).
    var bareFields: seq[string]
    for f in d.actorFields:
      bareFields.add("  " & f.name & "*: " & ctx.fieldType(d.name, f))
    let bareBody = if bareFields.len > 0: bareFields.join("\n") else: "  discard"
    var bareInits: seq[string]
    for f in d.actorFields:
      if f.default != nil: bareInits.add(f.name & ": " & ctx.genExpr(f.default))
    var bareMembers = ""
    for m in actorMemberFns(d): bareMembers.add ctx.genActorMemberFn(m, d.name) & "\n"
    return "type " & d.name & "* = ref object\n" & bareBody & "\n\n" &
           "let " & singleton & "* = " & d.name & "(" & bareInits.join(", ") & ")\n\n" &
           bareMembers

  let drainName = "drain" & d.name
  let msgTypes = genMsgTypes(handlers, msgEnumName, msgTypeName)
  let stateStr = genActorState(ctx, d, msgTypeName, queueSize)
  let dispatchStr = genActorDispatch(ctx, d, msgTypeName, handlers)
  # Field initialisers (#87) go into the construction itself.
  var inits: seq[string]
  for f in d.actorFields:
    if f.default != nil: inits.add(f.name & ": " & ctx.genExpr(f.default))
  let storage = actorStorageName(d.name)
  let singletonStr = "var " & storage & "* = " & actorStateName(d.name) & "(" &
                     inits.join(", ") & ")\n" &
                     "let " & singleton & "* = addr " & storage & "\n"
  let drainStr = genActorDrain(drainName, singleton, actorHasUrgent(d))
  var memberStr = ""
  for m in actorMemberFns(d): memberStr.add ctx.genActorMemberFn(m, d.name) & "\n"
  # auto-registration hook: main's prologue calls registerActors()
  # The slot is KEPT, not discarded: `Actor.waitUntil {pred: :p}` names the
  # actor at the call site, so the emitted call needs a handle to hand the
  # predicate to. One global per actor, exactly like the singleton beside it.
  let slotName = actorSlotName(d.name)
  let registerStr = "var " & slotName & "*: pointer\n" &
                    "proc registerActor" & d.name & "*() =\n" &
                    "  " & slotName & " = " & actorStarter(d) & "(" & drainName & ")\n"

  msgTypes & "\n" & stateStr & "\n" & singletonStr & "\n" & memberStr &
    dispatchStr & "\n" & drainStr & "\n" & registerStr

proc handlerInvokes(ctx: var CodegenCtx, d: Decl, v: VariantDef,
                     paramStr: string, decls: var string): string =
  ## The calls that deliver one event: this module's handlers directly, then
  ## (declaring its list into `decls`) the ones other modules registered.
  var argNames: seq[string]
  for f in v.fields: argNames.add(f.name)
  var calls: seq[string]
  for decl in registryHandlers(ctx.module, d, v):
    calls.add("  " & handlerProcName(decl) & "(" & argNames.join(", ") & ")")
  # Handlers in other modules are handed to this registry as references:
  # the event keeps a list and the raise proc walks it after its own.
  if hasForeignHandlers(ctx.res, ctx.module, d, v):
    let list = handlerListName(d.name, v.name)
    decls.add("var " & list & "*: seq[proc (" & paramStr & ") {.nimcall.}]\n")
    calls.add("  for h in " & list & ": h(" & argNames.join(", ") & ")")
  if calls.len > 0: calls.join("\n") else: "  discard"

const DefaultEventQueue* = 8
  ## The `[stream]` queue of an event no `bind` sizes (raised from normal
  ## code, or by a bound fn whose bind gives no `queue:`).

proc eventTuple(v: VariantDef): string =
  ## The stored form of one event: its payload fields as a named tuple, or a
  ## placeholder bool for an event with none.
  if v.fields.len == 0: return "bool"
  var parts: seq[string]
  for f in v.fields: parts.add f.name & ": " & genType(f.typ)
  "tuple[" & parts.join(", ") & "]"

proc eventStore(d: Decl, v: VariantDef, what: string): string =
  "tuck" & what & "ˑ" & d.name & "ˑ" & v.name

proc genQueuedRaise(d: Decl, v: VariantDef, q: int, paramStr, latestSet,
                    handlerInvokes: string, stores: var string): string =
  ## A `[stream]`/`[signal]`/`[latest]` event (DESIGN-interrupt-events §5).
  ## On metal the raise only POSTS (safe inside an interrupt) and readies the
  ## registry's delivery frame; the handlers run there, after the interrupt
  ## returns. A hosted build has no interrupts, so it delivers at once.
  var store = ""
  var post = "    let tuckCs = tuckCriticalEnter()\n"
  var fieldsTuple: seq[string]
  for f in v.fields: fieldsTuple.add f.name & ": " & f.name
  let item = if v.fields.len == 0: "true" else: "(" & fieldsTuple.join(", ") & ")"
  case v.delivery
  of edStream:
    let buf = eventStore(d, v, "Q")
    let head = eventStore(d, v, "QHead")
    let count = eventStore(d, v, "QCount")
    let dropped = eventStore(d, v, "Dropped")
    store = "  var " & buf & "*: array[" & $q & ", " & eventTuple(v) & "]\n" &
            "  var " & head & "*, " & count & "*: int\n" &
            "  var " & dropped & "*: uint32   ## overflowed posts, counted\n"
    post.add "    if " & count & " < " & $q & ":\n" &
             "      " & buf & "[(" & head & " + " & count & ") mod " & $q & "] = " & item & "\n" &
             "      inc " & count & "\n"
    if v.overflow == "drop_oldest":
      post.add "    else:\n" &
               "      " & buf & "[" & head & "] = " & item & "\n" &
               "      " & head & " = (" & head & " + 1) mod " & $q & "\n" &
               "      inc " & dropped & "\n"
    else:
      post.add "    else:\n      inc " & dropped & "   # drop_newest\n"
  of edSignal:
    store = "  var " & eventStore(d, v, "Sig") & "*: uint32\n"
    post.add "    inc " & eventStore(d, v, "Sig") & "\n"
  of edLatest:
    store = "  var " & eventStore(d, v, "Slot") & "*: " & eventTuple(v) & "\n" &
            "  var " & eventStore(d, v, "Has") & "*: bool\n"
    post.add "    " & eventStore(d, v, "Slot") & " = " & item & "\n" &
             "    " & eventStore(d, v, "Has") & " = true\n"
  of edNone: discard
  post.add "    tuckCriticalExit(tuckCs)\n" &
           "    tuckDeliveryPost(tuckDeliverˑ" & d.name & ", tuckDrainˑ" & d.name & ")\n"
  # The stores go first in the file: Nim's codeReordering does not reach
  # into a `when` block, so the drain and the raise must come after them.
  stores.add "when defined(freestanding):\n" & store & "\n"
  "proc " & raiseProcName(d.name, v.name) & "*(" & paramStr & ") =\n" &
    "  when defined(freestanding):\n" & post &
    "  else:\n    " & latestSet & "\n" & handlerInvokes.indent(2) & "\n\n"

proc genEventDrainPart(d: Decl, v: VariantDef, q: int, latestSet,
                       handlerInvokes: string): string =
  ## One event's share of the registry's drain: take ONE posted occurrence
  ## (a stream item, a signal's merged count, the latest slot) and run the
  ## handlers on it. The drain is called until it finds nothing.
  var take = "  block:\n    var tuckGot = false\n"
  var bindFields = ""
  for f in v.fields: bindFields.add "      let " & f.name & " = tuckItem." & f.name & "\n"
  case v.delivery
  of edStream:
    let buf = eventStore(d, v, "Q")
    let head = eventStore(d, v, "QHead")
    let count = eventStore(d, v, "QCount")
    take.add "    var tuckItem: " & eventTuple(v) & "\n" &
             "    let tuckCs = tuckCriticalEnter()\n" &
             "    if " & count & " > 0:\n" &
             "      tuckItem = " & buf & "[" & head & "]\n" &
             "      " & head & " = (" & head & " + 1) mod " & $q & "\n" &
             "      dec " & count & "\n" &
             "      tuckGot = true\n" &
             "    tuckCriticalExit(tuckCs)\n"
  of edSignal:
    let sig = eventStore(d, v, "Sig")
    take.add "    let tuckCs = tuckCriticalEnter()\n" &
             "    tuckGot = " & sig & " > 0\n" &
             "    " & sig & " = 0\n" &
             "    tuckCriticalExit(tuckCs)\n"
  of edLatest:
    take.add "    var tuckItem: " & eventTuple(v) & "\n" &
             "    let tuckCs = tuckCriticalEnter()\n" &
             "    if " & eventStore(d, v, "Has") & ":\n" &
             "      tuckItem = " & eventStore(d, v, "Slot") & "\n" &
             "      " & eventStore(d, v, "Has") & " = false\n" &
             "      tuckGot = true\n" &
             "    tuckCriticalExit(tuckCs)\n"
  of edNone: discard
  take & "    if tuckGot:\n      result = true\n" & bindFields &
    "      " & latestSet & "\n" & handlerInvokes.indent(4) & "\n"

proc genRegistryDrain(d: Decl, parts: seq[string]): string =
  ## The registry's delivery frame body (tuck_actors_metal.TuckDelivery).
  "when defined(freestanding):\n" &
    ("var tuckDeliverˑ" & d.name & ": TuckDelivery\n" &
     "proc tuckDrainˑ" & d.name & "(): bool {.nimcall, gcsafe.} =\n" &
     "  {.cast(gcsafe).}:\n" & parts.join("").indent(2)).indent(2) & "\n\n"

proc genRegistry*(ctx: var CodegenCtx, d: Decl): string =
  ## An event registry as Nim: a kind enum, a ref-object event holding every
  ## variant's fields, the `latest<Name>` global, and one raise proc per event
  ## that fills it and calls every handler registered for that event.
  let msgEnumName = d.name & "Kind"
  var enumVariants: seq[string]
  var fieldsStr: seq[string]
  var seenFields = initHashSet[string]()
  for v in d.variants:
    enumVariants.add(v.name)
    for f in v.fields:
      if f.name notin seenFields:
        seenFields.incl(f.name)
        fieldsStr.add("  " & f.name & "*: " & genType(f.typ))

  let enumStr = "type " & msgEnumName & "* = enum " & enumVariants.join(", ") & "\n"
  let fieldsBody = if fieldsStr.len > 0: fieldsStr.join("\n") else: ""
  # TWO spaces, matching the payload fields built above. This line used to
  # indent `kind*` by four while every payload field used two, which nim
  # rejects outright ("invalid indentation") — so ANY registry whose event
  # carries a payload emitted Nim that could not compile. Invisible because
  # no registry example has an `fn main`, making `tuck build` a library
  # build that never hands the output to nim.
  let typeStr = "type " & d.name & "* = ref object\n  " & TagField &
                "*: " & msgEnumName & "\n" & fieldsBody & "\n"
  let globalVarStr = "var latest" & d.name & "*: " & d.name & "\n\n"

  # NO forward declarations for the handlers HERE. A handler is an ordinary
  # top-level fn and the file's own forward-declaration block already
  # declares it; emitting a second one made the proc declared TWICE, which
  # the emitted file's `{.experimental: "codeReordering".}` rejects —
  # "implementation of 'tuck_SystemEvents_PlaybackStarted' expected", with
  # the implementation sitting further down the same file.
  var raiseProcsStr = ""
  var drainParts: seq[string]
  var stores, queuedRaises: string   # metal delivery: stores, then drain, then raises
  for v in d.variants:
    var params: seq[string]
    var assignParts: seq[string]
    for f in v.fields:
      params.add(f.name & ": " & genType(f.typ))
      assignParts.add(f.name & ": " & f.name)
    let paramStr = params.join(", ")
    let assignStr = if assignParts.len > 0: ", " & assignParts.join(", ") else: ""

    let handlerInvokes = ctx.handlerInvokes(d, v, paramStr, raiseProcsStr)
    let latestSet = "latest" & d.name & " = " & d.name & "(" & TagField & ": " &
                    v.name & assignStr & ")"
    if v.delivery == edNone:
      raiseProcsStr.add("proc " & raiseProcName(d.name, v.name) & "*(" & paramStr &
                        ") =\n  " & latestSet & "\n" & handlerInvokes & "\n\n")
    else:
      let q = ctx.res.eventQueues.getOrDefault(writtenName(d) & "." & v.name,
                                               DefaultEventQueue)
      queuedRaises.add genQueuedRaise(d, v, q, paramStr, latestSet,
                                      handlerInvokes, stores)
      drainParts.add genEventDrainPart(d, v, q, latestSet, handlerInvokes)

  if drainParts.len > 0:
    raiseProcsStr.add stores & genRegistryDrain(d, drainParts) & queuedRaises
  return enumStr & typeStr & "\n" & globalVarStr & raiseProcsStr

proc genObjectDecl*(ctx: var CodegenCtx, d: Decl): string =
  ## A manager object: its fields land in the type section, its members and
  ## anything composed into it come back as top-level procs.
  var fields: seq[string]
  for f in d.objFields:
    fields.add("  " & f.name & "*: " & ctx.fieldType(d.name, f))
  var members = ""
  for member in d.objMembers:
    # lowering.composeObject has already merged every RESOLVED `+ X`. What
    # can still reach here is one that named nothing declared — a sketch.
    if isCompositionEntry(member):
      members.add("# + " & compositionTargetName(member) & " (undeclared — sketch)\n")
    elif member.kind == dkFn:
      members.add(ctx.genMemberFn(member, d.name) & "\n")
    else:
      members.add(ctx.genDecl(member) & "\n")
  let body = if fields.len > 0: fields.join("\n") else: "  discard"
  # manager objects hold var state but are Tier 1 value types too. A moved
  # object's struct is the generated module's (iface_hoist); only its members
  # are emitted here.
  if d.hoistedTo == "":
    ctx.typeSection.add("type " & d.name & "* = object\n" & body)
  members

proc genFrameDecl(ctx: var CodegenCtx, d: Decl): string =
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

proc nimBitConsts*(bf: BitFieldInfo): string =
  ## The shift, and for a range the width and mask. `const` so they fold away.
  result = "const " & bf.prefix & "_SHIFT = " & bf.loBit & "\n"
  if bf.isRange:
    result.add("const " & bf.prefix & "_WIDTH = " & bf.hiBit & " - " &
               bf.loBit & " + 1\n")
    # Shift a full word right, not 1 left: a `bits 0..31` field would shift
    # by 32 and overflow uint32 in three backends at once (SVD imports have
    # real whole-word fields such as DMA address registers).
    result.add("const " & bf.prefix & "_MASK = 0xFFFFFFFF'u32 shr (32 - " &
               bf.prefix & "_WIDTH)\n")

proc nimBitGetter*(bf: BitFieldInfo, regName: string): string =
  ## A range reads as a masked uint32; a single bit reads as a bool. Every
  ## access to the register is volatile (tuck_rt.tuckVolatileLoad/Store).
  let load = "tuck_rt.tuckVolatileLoad(" & regName & ")"
  let body = if bf.isRange:
               "  (" & load & " shr " & bf.prefix & "_SHIFT) and " &
                 bf.prefix & "_MASK\n"
             else:
               "  (" & load & " and (1'u32 shl " & bf.prefix &
                 "_SHIFT)) != 0\n"
  let retT = if bf.isRange: "uint32" else: "bool"
  "proc " & bf.prefix & "_get*(): " & retT & " {.inline.} =\n" & body

proc nimBitSetter*(bf: BitFieldInfo, regName: string): string =
  ## A range clears its mask before OR-ing the shifted value in; a single bit
  ## sets or clears one mask.
  let load = "tuck_rt.tuckVolatileLoad(" & regName & ")"
  let store = "tuck_rt.tuckVolatileStore(" & regName & ", "
  if bf.isRange:
    return "proc " & bf.prefix & "_set*(value: uint32) {.inline.} =\n" &
           "  let shifted = (value and " & bf.prefix & "_MASK) shl " &
             bf.prefix & "_SHIFT\n" &
           "  " & store & "(" & load & " and not (" & bf.prefix &
             "_MASK shl " & bf.prefix & "_SHIFT)) or shifted)\n"
  "proc " & bf.prefix & "_set*(value: bool) {.inline.} =\n" &
    "  let mask = 1'u32 shl " & bf.prefix & "_SHIFT\n" &
    "  if value: " & store & load & " or mask)\n" &
    "  else: " & store & load & " and not mask)\n"

proc rtPolicyName*(p: ResourcePolicy): string =
  ## The runtime enum's spelling. Exhaustive rather than derived, for the same
  ## reason ast_ops.effectName is: a new policy must state its target spelling
  ## here or this stops compiling.
  case p
  of rpStrict: "rtStrict"
  of rpLazy: "rtLazy"
  of rpExit: "rtExit"

proc rtOnFullName(f: ResourceOnFull): string =
  ## The Nim runtime's spelling of a resource's on-full behaviour. Exhaustive,
  ## like `rtPolicyName`, so a new behaviour must state its spelling here.
  case f
  of rofAbsent: "rtoAbsent"
  of rofError: "rtoError"

proc genResourceTables(d: Decl): string =
  ## spec §7.4: one registry table per declared kind, plus the kind's handle
  ## type.
  ##
  ## A STATIC initializer, not a start-up call: the knobs ARE the declaration,
  ## and the runtime sizes a capped table on its first acquire — so a program
  ## that never touches a kind pays nothing for declaring it, which is what a
  ## standalone target needs.
  ##
  ## The handle alias is EMITTED rather than resolved away (the route a pool
  ## handle takes, via isPoolHandleType). It costs one line, it makes the
  ## emitted signature say what it holds, and it is what an extern binding
  ## names in its return type.
  for k in d.resKinds:
    result.add("type " & resourceHandleName(k.name) & "* = ResourceHandle\n")
    let onFin = rtOnFinishProc(k.onFinish)
    result.add("var " & resourceTableName(k.name) & "* = ResourceTable(kind: " &
               escape(k.name) & ", cap: " & $k.cap & ", policy: " &
               rtPolicyName(k.policy) & ", onFull: " & rtOnFullName(k.onFull) &
               ", sweepBatch: " & $k.sweepBatch &
               (if onFin == "": "" else: ", onFinish: " & onFin) & ")\n")
  if d.resKinds.len == 0: return
  # §7.4's close-all, reached from the entry point. Across kinds it runs in
  # REVERSE DECLARATION order, which is the same LIFO reading the within-table
  # order already follows — a kind declared later is likelier to sit on top of
  # an earlier one (a TLS session over its socket), and there is no other
  # ordering the declarations can be read to state.
  result.add("proc " & ResourceShutdownProc & "*() =\n")
  for i in countdown(d.resKinds.len - 1, 0):
    result.add("  shutdownResources(" & resourceTableName(d.resKinds[i].name) & ")\n")

proc genBuffer*(d: Decl): string =
  ## `buffer NAME: Array[N, T] [at ADDR]` (owner ruling 2026-11-23). Without
  ## `at`, an aligned global the linker places. With `at`, on metal, the
  ## memory AT that address (the board build keeps the linker and the heap
  ## out of it); a hosted build has no such address, so it is a global there.
  let ty = "array[" & $d.bufCount & ", " & genType(d.bufElem) & "]"
  let global = "var " & d.name & "* {.align: 4.}: " & ty & "\n"
  if d.bufAt == "": return global
  "when defined(freestanding):\n" &
    "  template " & d.name & "*: untyped = cast[ptr " & ty & "](" &
    d.bufAt.replace("_", "") & "'u)[]\n" &
    "else:\n  " & global

proc bindVectorSymbol*(line: string): string =
  ## The C symbol an interrupt line's vector entry calls. The board build
  ## generates the vector table with one weak `tuck_irq_<LINE>` per line,
  ## each falling back to the fault recorder; a `bind` defines the strong one.
  "tuck_irq_" & line

proc genBind*(d: Decl): string =
  ## `bind LINE -> fn`: the line's vector entry calls the bound `[irq]` fn.
  ## Only on a bare-metal build: a hosted program has no interrupts to take,
  ## so the bind is checked there and compiles to nothing.
  "when defined(freestanding):\n" &
    "  proc tuckIrqˑ" & d.bindLine & "() {.exportc: \"" &
    bindVectorSymbol(d.bindLine) & "\".} =\n" &
    "    " & mangleName(d.bindFn, nkFn) & "()\n"

proc genRegister*(d: Decl): string =
  ## A memory-mapped register (spec 8.1): named shift constants plus
  ## accessors reading and writing through a typed pointer at the MMIO
  ## address — the SAME lowering Odin and D use, sharing
  ## ast_query.decodeBitField; only the spelling is here.
  ##
  ## This used to hand the layout to a `registerMMIO` macro in the runtime,
  ## and the two halves disagreed about what they produced: the macro made
  ## standalone procs and a FIELD-LESS ref object while codegen emitted a
  ## field access, so every read or write of a register field failed to
  ## compile with "undeclared field". Ruling 2026-09-12: drop the macro, emit
  ## ordinary code like the other two backends. One shape to understand, and
  ## the call sites are shared.
  var consts: seq[string]
  var accessors: seq[string]
  for f in d.regFields:
    let bf = decodeBitField(d.name, f)
    consts.add(nimBitConsts(bf))
    if bf.canRead: accessors.add(nimBitGetter(bf, d.name))
    if bf.canWrite: accessors.add(nimBitSetter(bf, d.name))
  # `var`, not `let`: Nim lowers a `let` pointer to a const one in C, and
  # writing through it is "assignment of read-only location". The pointee is
  # hardware — Odin's `:=` and D's `__gshared` are mutable for the same
  # reason.
  "var " & d.name & " = cast[ptr uint32](" & d.regAddress & ")\n" &
    consts.join("") & accessors.join("")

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
  ## error rather than print its code.
  result = "proc tuckErrName*(code: uint16): string =\n  case code\n"
  for n in errNames:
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
  if errNames.len > 0: result.add(genErrNameTable(errNames))
  result.add("proc " & UnhandledHandlerName & "*(code: uint16, site: string) =\n" &
             "  tuckReportUnhandled(code, site)\n")
  if errNames.len > 0:
    result.add("  stderr.writeLine(\"TUCK ERROR NAME: \" & tuckErrName(code))\n")
  if d.errHandler != nil and d.errHandler.fnBody != nil:
    let body = ctx.genErrHandlerBody(d.errHandler)
    if body != "": result.add(body & "\n")
  if d.errHandler != nil:
    result.add("tuckUnhandledHook = cast[TuckUnhandledProc](" &
               UnhandledHandlerName & ")\n")

proc genImportcBinding*(m: Decl): string =
  ## A C-imported fn. [emit: "c_fn"] sets the importc name; else the Tuck name.
  var params: seq[string]
  for prm in m.fnParams:
    params.add(prm.name & ": " & genType(prm.typ))
  let retStr = if m.fnReturnType != nil: genType(m.fnReturnType) else: "void"
  let cName = if m.externEmit != "": m.externEmit else: m.name
  "proc " & m.name & "*(" & params.join(", ") & "): " & retStr &
    " {.importc: \"" & cName & "\", header: \"" & m.externHeader & "\".}\n"

proc genMixinMember*(ctx: var CodegenCtx, m: Decl): string =
  ## One member of a mixin/extern/pending block.
  if m.kind in {dkType, dkFnSig}:
    # a C struct or callback signature declared in the extern block — genDecl
    # routes them to the importc/header and cdecl forms
    return ctx.genDecl(m) & "\n"
  if m.kind != dkFn: return ""
  if m.isPending: return genPendingStub(m) & "\n"
  if not m.isExtern:
    # interface contract (sig only, no body): nothing to emit — the
    # implementing types provide the code
    if m.fnBody == nil or takesSelf(m): return ""
    # a mixin is a named bucket of functions (spec 5.1) — emit them
    return ctx.genDecl(m) & "\n"
  if m.externHeader != "": return genImportcBinding(m)
  ""   # rt-implemented: tuck_rt provides it, nothing to emit here

proc genMixinBlock*(ctx: var CodegenCtx, d: Decl): string =
  ## All three kinds carry members and emit per-member. dkPending emits stubs;
  ## dkExtern emits nothing for rt-implemented fns (tuck_rt provides them) and
  ## importc bindings for C-imported ones; a real mixin's fns are materialised
  ## onto the objects that compose it.
  for m in d.mixinMembers:
    result.add(ctx.genMixinMember(m))

proc genTypeDecl(ctx: var CodegenCtx, d: Decl): string =
  ## A `type`: a sum, a record, or an alias of another type.
  if d.typeBody == nil: return ""
  if d.typeBody.kind == tkSum: ctx.genSumType(d)
  elif d.typeBody.kind == tkRecord: ctx.genRecordType(d)
  else: genAliasType(d)

proc genPoolDecl(d: Decl): string =
  ## spec 7.2: one static instance; acquire/release are the rt's generic
  ## procs, reached as `Pool.acquire` -> `acquire(Pool)`.
  ## No per-pool handle type is emitted: the CHECKER keeps two pools' handles
  ## apart, so the target needs only the runtime's one `PoolHandle`, which
  ## each backend's type mapper answers with. Same shape as a group bound —
  ## resolved and discarded before codegen.
  "var " & d.name & "* = ObjectPool[" & genType(d.poolElem) & ", " &
    $d.poolCount & "]()"

proc genSlabDecl(d: Decl): string =
  ## A slab (slab proposal, section 5): one global of the runtime storage its
  ## attributes chose, starting empty and carrying only its written name, for
  ## the messages a stale reference stops with. No reference type is emitted:
  ## every `<Slab>Ref` is the runtime's one `SlabRef` (codegen_type), the
  ## checker having kept two slabs' references apart.
  let elem = genType(d.slabElem)
  let store = case d.slabStorage
              of ssChunked: "SlabChunked[" & elem & "]"
              of ssFixed: "SlabFixed[" & elem & ", " & $d.slabCount & "]"
              of ssContiguous: "SlabSeq[" & elem & "]"
  "var " & d.name & "* = " & store & "(name: " & escape(slabLabel(d)) & ")"

proc genArenaDecl(ctx: CodegenCtx, d: Decl): string =
  ## An arena (slab proposal §9): its budget, and its reset — every slab the
  ## checker made for it (one per element type), then the budget, emptied.
  result = "var " & d.name & "* = ArenaBudget(size: " & $d.arenaSize & ")\n" &
           "proc " & arenaResetProc(d.name) & "*() =\n"
  for s in slabsOfArena(ctx.module, d):
    result.add "  tuckSlabReset(" & s.name & ")\n"
  result.add "  " & d.name & ".used = 0"

proc genFnSigType(d: Decl): string =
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

proc implVarDecls(ctx: CodegenCtx, d: Decl, sats: seq[Decl]): string =
  ## Satisfiers whose members live in a module this one cannot import: one
  ## function reference per contract member, which that module fills in at
  ## start-up (tuckRegister) and this module's dispatch calls through.
  for v in implVars(ctx.res, ctx.module, d, sats):
    var params: seq[string]
    for i, p in v.mem.fnParams:
      let ty = if isSelfType(p.typ): (if i == 0 and v.selfByRef: "var " else: "") & v.sat.name
               else: genType(p.typ)
      params.add(p.name & ": " & ty)
    let ret = if v.mem.fnReturnType == nil: "void"
              elif isSelfType(v.mem.fnReturnType): v.sat.name
              else: genType(v.mem.fnReturnType)
    result.add("\nvar " & v.name & "*: proc (" & params.join(", ") & "): " &
               ret & " {.nimcall.}\n")

proc genInterfaceType(ctx: var CodegenCtx, d: Decl): string =
  ## An interface value is a VARIANT over the types that satisfy it: a tag
  ## plus the object itself, copied in (spec §5.3). Copy, not a pointer to
  ## the original — that is the same rule as every other value in Tuck, and
  ## it is what makes returning one, storing one in a field, and collecting
  ## them all just work with no lifetime questions.
  ##
  ## A variant rather than `array[max(sizeof), byte]` + copyMem: Tuck objects
  ## hold `str` and `Seq`, which the backend manages, and a byte blit never
  ## adjusts the refcount — the source's destructor would free the payload out
  ## from under the copy. The variant lets Nim generate the right copy and
  ## destroy per branch.
  ##
  ## The tag replaces the function table entirely: dispatch is a `case`
  ## calling the concrete member fn directly, so there are no thunks and the
  ## optimizer can see through it.
  let sats = ctx.satisfiersOf(d.name)
  if sats.len == 0:
    # Declared but nothing satisfies it — still a legal declaration, and
    # there is no value to represent.
    return "# interface " & d.name & ": no satisfying types\n"
  var tags: seq[string]
  var branches: seq[string]
  for s in sats:
    let tag = d.name & "_is_" & s.name
    tags.add(tag)
    branches.add("  of " & tag & ": " & s.name & "Val*: " & s.name)
  result = "type " & d.name & "Tag* = enum " & tags.join(", ") & "\n\n"
  result.add("type " & d.name & "* = object\n" &
             "  case tag*: " & d.name & "Tag\n" &
             branches.join("\n") & "\n")
  # Its drop (rule G): the live satisfier's payload. A case object, so the
  # runtime's generic walk cannot reach the branches (as for a payload sum).
  result.add("\nproc tuckDrop*(x: var " & d.name & ") =\n  case x.tag\n")
  for s in sats:
    result.add("  of " & d.name & "_is_" & s.name & ": tuckDrop(x." & s.name & "Val)\n")
  result.add(ctx.implVarDecls(d, sats))

proc genDecl*(ctx: var CodegenCtx, d: Decl): string =
  ## One top-level declaration. Every DeclKind is named, so a new one fails
  ## to compile here until it is decided (CLAUDE.md).
  if d == nil: return ""
  if d.kind in {dkType, dkObject, dkInterface, dkActor, dkRegister} and d.origin != NoModule:
    return ""  # defined in its own module; the Nim import brings it in
  case d.kind
  of dkFn:
    # A fn that can pause keeps its ordinary form for native callers and
    # gains a frame form for frames (stackless, #216).
    ctx.genFnDecl(d) & (if d.isFrameDecl: "\n" & ctx.genFrameDecl(d) else: "")
  of dkType: (if d.hoistedTo != "": "" else: ctx.genTypeDecl(d))
  of dkObject: ctx.genObjectDecl(d)
  of dkActor: ctx.genActor(d)
  of dkTask: ctx.genTaskDecl(d)
  of dkExpr: ctx.genExpr(d.expr)
  # explicit static block: the backend evaluates the initializer at compile
  # time (pure computation — the checker already enforced purity)
  of dkConst:
    # Exported like a fn, so an importer can name it (R11, A33).
    "const " & d.name & (if isExportedDecl(ctx.module, d): "*" else: "") &
      " = static:\n  " & ctx.genExpr(d.constVal)
  of dkRegister: genRegister(d)
  of dkBuffer: genBuffer(d)
  of dkBind: genBind(d)
  of dkDevice, dkSystem, dkFulfils: ""   # the system layer is checked, never emitted
  of dkRegistry: ctx.genRegistry(d)
  of dkPool: genPoolDecl(d)
  of dkSlab: genSlabDecl(d)
  of dkArena: ctx.genArenaDecl(d)
  of dkStaticAssert: "static: assert(" & ctx.genExpr(d.assertExpr) & ")"
  of dkErrors: ctx.genErrHandler(d)
  of dkResources: genResourceTables(d)
  of dkMixin, dkExtern, dkPending: ctx.genMixinBlock(d)
  of dkFnSig: genFnSigType(d)
  of dkInterface: ctx.genInterfaceType(d)
  of dkImport: ""     # emitNim adds the Nim import line
  of dkGroup: ""      # a compile-time bound (spec §5.5), resolved away
  of dkSatisfies: ""  # folded into the object's own list before checking
  of dkWhen: ""       # resolved away by modules.resolveWhenBlocks
  of dkPublic: ""     # a list of names, not a declaration
  of dkSelect: ""     # an actor's arms are emitted with the actor

proc sumEqForwardDecls*(m: Module): string =
  ## The generated `==` operators, forward-declared for the same reason the
  ## fns below are: two sums that hold each other need each other's `==`, and
  ## whichever is emitted second is undeclared at the first one's use. Mutual
  ## recursion between TYPES made this reachable the moment `==` was
  ## generated at all.
  for d in m.decls(dkType):
    if d == nil or d.typeBody == nil or d.typeBody.kind != tkSum: continue
    if not sumHasPayload(d.typeBody): continue
    # An IMPORTED sum is visible here as a copy; its `==` and drop live in the
    # module that declares it. Forward-declaring them here left a declaration
    # with no body, so any module importing one failed to build.
    if d.origin != NoModule: continue
    result.add("proc `==`*(a, b: " & d.name & "): bool {.noSideEffect.}\n")
    # And its drop: the runtime's generic walk of a Seq[Other] instantiates
    # where it is first used, so a sum's drop has to be visible before any
    # sum that holds it is defined.
    result.add("proc tuckDrop*(x: var " & d.name & ")\n")
  if result.len > 0: result.add("\n")

proc genRegister*(m: Module): string =
  ## The proc the entry point calls once, before main, to hand this module's
  ## handlers for other modules' registries to those registries (see
  ## handlerListName), and its members that other modules call through an
  ## interface to the interface's module (see implVarName).
  if not registersAnything(m): return ""
  result = "\nproc " & RegisterProc & "*() =\n"
  for h in foreignHandlers(m):
    result.add("  tuckPush(" & semLayer.handlerListOf(h) & ", " &
               handlerProcName(h) & ")\n")
  for (iface, o) in movedSatisfiers(m):
    for mem in iface.ifaceMembers:
      if mem == nil or mem.kind != dkFn: continue
      result.add("  " & implVarName(iface.name, mem.name, o.name) & " = " &
                 memberProcName(o.name, implementingName(o, iface.name, mem.name)) & "\n")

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
  for d in m.decls(dkFn):
    if d == nil or d.isPending: continue
    if d.isExtern: continue
    let params = nimFnParams(semLayer, m, d)
    let ret = if d.fnReturnType != nil: genType(d.fnReturnType) else: "void"
    let gen = if d.fnGenerics.len > 0: "[" & d.fnGenerics.join(", ") & "]"
              else: ""
    let inl = nimFnPragmas(d)
    result.add(fnHeaderNim(d.name.replace(".", "_"), gen, params, ret, inl,
                           isExportedDecl(m, d)) & "\n")
  if result.len > 0: result.add("\n")
