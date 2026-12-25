# compiler/codegen/odin/odin_calls.nim
#
# Calls and construction: struct literals and record constructors, sum
# variant constructors, combinators (renderShape), runtime calls by pointer or
# by value, actor members, interface dispatch, field access, and task spawns
# and binds (stackful and stackless).

import std/[strutils, sequtils, sets, tables, options]
import ../../[bounds_guard, ast, lowering, resolution, ast_query, codegen_common, twin_calls, record_shape, concurrency]
from ../../twin_shape import seqFieldNames
from ../../ownership_elab import owning, dropsDeep
import ./odin_util, ./odin_ctx
import ./odin_literals, ./odin_memory

proc genStacklessSpawn(ctx: var OdinCodegenCtx, e: Expr): string

proc unawaitedCall(ctx: var OdinCodegenCtx, task: Decl, call: string): string =
  ## A task's body run for nobody (stackful): what it returns is freed here.
  let ret = task.fnReturnType
  if ret == nil or (ret.kind == tkNamed and ret.name == "void"): call
  elif ctx.res.owning(ctx.module, ret):
    "tuckV := " & call & "; " & ctx.odinDrop(ret, "tuckV", ctx.res.dropsDeep(ctx.module, ret))
  else: "_ = " & call

proc recCtorFromLiteral*(ctx: var OdinCodegenCtx, declFields: seq[FieldDef],
                        litFields: seq[FieldInit]): string =
  ## A hoisted record struct built from a struct literal: fields named in
  ## declared order, numeric values cast to the declared width. Fields the
  ## literal omits are left out, and Odin zero-initialises them.
  let structName = recStructName(ctx, declFields)
  # Odin struct literals are named — `T{a = 1, b = 2}` — so a field the
  # literal omits simply stays zero-valued and needs no placeholder.
  var parts: seq[string]
  for fd in declFields:
    for f in litFields:
      if f.name == fd.name:
        let fieldOdin = ctx.odinType(fd.typ)
        let ex = ctx.genOdinExpr(f.value)
        # Narrow a value to the declared field width. Decided on the TUCK
        # type: this read the first letter of the emitted Odin name, so any
        # type whose spelling happened to start with u/i/f would be cast.
        let t = fd.typ
        if t != nil and t.kind == tkNamed and
           (t.name in OdinWidthNames or t.name == "usize"):
          parts.add(fd.name & " = " & fieldOdin & "(" & ex & ")")
        else:
          parts.add(fd.name & " = " & ex)
        break
  return structName & "{" & parts.join(", ") & "}"

proc genStructLit*(ctx: var OdinCodegenCtx, e: Expr): string =
  ## Struct literal outside call/return contexts: use the checker's ty stamp to
  ## pick the record shape. Odin has no anonymous record type, so an unresolved
  ## shape hoists a named struct from the literal's own inferred field types.
  var declFields: seq[FieldDef]
  if ctx.res.typeFor(e) != nil:
    declFields = getFieldsForType(ctx.res, ctx.module, ctx.res.typeFor(e))
  var allKnown = declFields.len > 0
  for f in declFields:
    if hasMissingType(f.typ): allKnown = false
  if allKnown:
    return ctx.recCtorFromLiteral(declFields, e.fields)
  if e.fields.len == 1:
    let ft = inferLitType(e.fields[0].value)
    if ft != nil:
      return ctx.recCtorFromLiteral(@[FieldDef(name: e.fields[0].name, typ: ft)],
                                    e.fields)
    # no type information at all: sketch mode, emit the bare value
    return ctx.genOdinExpr(e.fields[0].value)
  # Multi-field sketch literal: infer each field's type and hoist a shape.
  # Odin has no anonymous struct type, so a bare `{a = 1}` is a hard error
  # ("missing type in compound literal") — every literal MUST land on a named
  # shape. A field whose type can't be inferred falls back to the runtime's
  # `any`, which keeps sketch code compiling the way the Nim backend does.
  var inferred: seq[FieldDef]
  for f in e.fields:
    var ft = inferLitType(f.value)
    if ft == nil: raise newException(ValueError, "Odin: struct literal field has no type")
    inferred.add(FieldDef(name: f.name, typ: ft, span: e.span))
  return ctx.recCtorFromLiteral(inferred, e.fields)

# exkCall: record construction (with invariant validation and generic
# instantiation), payload explosion, named-param reordering, or a plain call.
# {payload} Type.Variant — construction of a payload-carrying sum type
# (kind + per-variant TRec struct field). Fieldless-only sums are plain Odin
# enums, where Type.Variant is already valid — returns "" to fall through.
proc sumVariantCtor(ctx: var OdinCodegenCtx, typeName, variantName: string,
                    payload: Expr): string =
  ## `{payload} Type.Variant` for a payload-carrying sum: the variant's own
  ## struct, which the Odin union tags by itself. "" when the sum has no
  ## payloads (a plain enum, where `Type.Variant` is already valid).
  let found = payloadSumVariant(ctx.module, typeName, variantName)
  if found.isNone: return ""
  let v = found.get
  # Odin union: constructing a variant IS constructing its struct; the union
  # carries the tag itself, so there is no kind field to set and no
  # per-variant payload slot to name.
  # In the declaring module's package when the sum is imported (A91).
  let vName = ctx.importPrefix(typeName) & typeName & "_" & v.name
  if v.fields.len == 0 or payload == nil:
    return vName & "{}"
  var vals: seq[string]
  for (name, value) in payloadInDeclOrder(v, payload):
    if value != nil: vals.add(name & " = " & ctx.genOdinExpr(value))
  vName & "{" & vals.join(", ") & "}"

# expr bake {slot: value, ...} — rebuild the record with slots overridden.
# Ported from the Nim backend; neither Beef nor this backend had an arm for it,
# so `bake` used to fall through to a plain call and emit nonsense.
# The four record combinators share one emitter; what each PRODUCES is
# decided in record_shape.nim. Odin's part is only its own syntax: a struct
# literal takes `name = value`, and a structural shape lands on a hoisted
# TRec struct rather than an anonymous tuple.
#
# ponytail: exkVar receivers only. A non-var receiver would need a temp and
# this backend has no expression-position `let`, so it declines and the call
# proceeds as a plain one — exactly what the four hand-written procs did.
proc renderShape(ctx: var OdinCodegenCtx, s: RecordShape): string =
  ## A record combinator's shape as an Odin struct literal (`name = value`), a
  ## structural shape landing on a hoisted struct. Declines ("") for a non-var
  ## receiver, which would need a temp this backend cannot declare here.
  var parts: seq[string]
  for (name, value) in ctx.shapeFieldTexts(s, genOdinExpr): parts.add(name & " = " & value)
  if parts.len == 0: return ""
  if s.ctor == ckStructural:
    return ctx.recStructName(s.declFields) & "{" & parts.join(", ") & "}"
  let ctor = s.typeName & "{" & parts.join(", ") & "}"
  # a rebuilt record is a production site too: its invariants must hold
  if s.invariantsOwed: return ctx.validatorName(s.typeName) & "(" & ctor & ")"
  ctor

proc asSumVariantCall(ctx: var OdinCodegenCtx, e: Expr): string =
  ## `Type.Variant {payload}` — a kind-tagged construction, not a call.
  if e.callee == nil or e.callee.kind != exkField or
     e.callee.receiver == nil or e.callee.receiver.kind != exkVar: return ""
  let payload = if e.args.len == 1 and e.args[0].kind == exkStruct: e.args[0]
                else: nil
  ctx.sumVariantCtor(e.callee.receiver.name, e.callee.fieldName, payload)

proc genericCtorName(ctx: var OdinCodegenCtx, e: Expr, base: string): string =
  ## A generic type: the checker's ty stamp carries the inferred instantiation.
  ##
  ## The base name is QUALIFIED first. A construction reaches text through
  ## `e.callee.name`, which never passes through odinType — so a type declared
  ## in an imported module was written bare (`tuck_Big{...}`) and Odin
  ## answered `Undeclared name`, while a fn from the same module qualified
  ## correctly. Odin never merges package scopes: a package member is ALWAYS
  ## `pkg.name`.
  let qbase = ctx.importedTypeQualifier(base)
  let args = genericInstanceArgs(ctx.res, e, base)
  if args.isNone: return qbase
  var gparts: seq[string]
  for a in args.get: gparts.add(ctx.odinType(a))
  qbase & "(" & gparts.join(", ") & ")"

proc genRecordCtor(ctx: var OdinCodegenCtx, e: Expr): string =
  ## Odin struct literal: `Type{field = value, ...}`, a value not a pointer.
  ## Record construction takes NAMED fields, not positional.
  var parts: seq[string]
  for f in e.args[0].fields:
    parts.add(f.name & " = " & ctx.genOdinExpr(f.value))
  let ctor = ctx.genericCtorName(e, e.callee.name) & "{" & parts.join(", ") & "}"
  if ctx.index.hasInvariants(e.callee.name):
    # production site: construction — validate before the value flows on
    return ctx.validatorName(e.callee.name) & "(" & ctor & ")"
  ctor

proc genCallArgs*(ctx: var OdinCodegenCtx, e: Expr): seq[string] =
  ## ponytail: pass records BY VALUE. A mutating callee would need `^T` and
  ## `&x` at the call site, but Odin proc params aren't addressable, so
  ## `&param` is a hard error — and Tuck's mutators already return the updated
  ## value, which the chain emitter assigns back. Revisit if a real in-place
  ## mutator shows up that the return-and-assign shape can't express.
  ##
  ## A payload's arguments are call_args.payloadArgs's, printed; anything
  ## else as written.
  let args = if e.isPayloadCall:
               payloadArgs(ctx.res, ctx.module, e)
             else: e.args
  for a in args: result.add(ctx.genOdinExpr(a))

const RtByPointer = ["alloc", "reset", "enqueue",
                     "dequeue", "hasRoom", "initMailbox", "tuckArraySetAt"]
  ## Runtime intrinsics whose receiver they MUTATE, so it goes in by pointer.
  ## `tuckArraySetAt` joins this list, not RtByValue below, because Odin's
  ## fixed `[N]T` is a real value type — unlike `[dynamic]T`/`[]T`, whose
  ## header aliases the backing store even passed by value. Mutating a
  ## by-value `[N]T` parameter would mutate a copy and the caller would
  ## never see it.

const RtByValue = ["at", "setAt", "takeOut", "swap", "tuckAt", "tuckSetAt", "tuckPutAt", "tuckArrayAt",
                   "toStr", "tuckConcat", "errCode", "push", "joinStr",
                   "fromBytes", "bitAnd", "bitOr", "bitXor", "bitNot",
                   "shiftLeft", "shiftRight",
                   "tuckSat", "tuckSatI", "tuckReportUnhandled"]
  ## Runtime intrinsics taking their arguments as-is. Odin has no
  ## unqualified import of a package, so both lists qualify explicitly.

proc asParenBuiltinOdin(ctx: var OdinCodegenCtx, e: Expr,
                        calleeStr: string): string =
  ## `sizeof`/`alignof`/`offsetof` parse as ordinary calls
  ## (parser_expr.ParenBuiltins), the identical call syntax as C and as
  ## Tuck's own source — which is also valid Nim, so that backend's
  ## emission is right by coincidence. Odin's real spelling is
  ## `size_of(T)`/`align_of(T)` (a genuine builtin name, still call
  ## syntax — unlike D, which spells these as a postfix property), so this
  ## is a name rewrite, not a shape change. `offsetof` has no example to
  ## verify against and no verified Odin translation, so — mirroring
  ## the D backend's stance on the same gap — it is left alone here rather
  ## than guessed: "" falls through to a plain call, and the Odin compiler
  ## itself reports "undeclared name: offsetof" if one is ever emitted.
  ## "" when `calleeStr` names none of these, so the caller falls through
  ## to a plain call.
  if calleeStr == "sizeof" and e.args.len == 1:
    return "size_of(" & ctx.genOdinExpr(e.args[0]) & ")"
  if calleeStr == "alignof" and e.args.len == 1:
    return "align_of(" & ctx.genOdinExpr(e.args[0]) & ")"
  ""

proc genOdinCombinator*(ctx: var OdinCodegenCtx, e: Expr): string =
  ## A record combinator, rendered from the shape `record_shape` decides.
  ctx.renderShape(shapeOf(ctx.module, ctx.res, e))

proc asCombinatorCall(ctx: var OdinCodegenCtx, e: Expr,
                      calleeStr: string): string =
  ## The compile-time combinators, each of which rewrites the call rather than
  ## emitting one. Any that declines returns "" and the call proceeds.
  let builtin = ctx.asParenBuiltinOdin(e, calleeStr)
  if builtin != "": return builtin
  if isRecordConstruction(ctx.module, e): return ctx.genRecordCtor(e)
  return ctx.explodeRecordArg(e, calleeStr, genOdinExpr)

proc genSaturatingCtor(ctx: var OdinCodegenCtx, satT: Type,
                       calleeStr, arg: string): string =
  ## spec 4.1: constructing a [saturating] type CLAMPS instead of wrapping.
  ## Mirrors the Nim backend — the guard runs on a wider intermediate so the value
  ## is checked against the real bounds, not after it has wrapped.
  let satBase = ctx.odinType(satT)
  let unsigned = satBase.startsWith("u")
  let widen = if unsigned: "u64" else: "i64"
  let satFn = if unsigned: "rt.tuckSat" else: "rt.tuckSatI"
  calleeStr & "(" & satFn & "(" & satBase & ", " & widen & "(" & arg & ")))"

proc genRtCall*(calleeStr: string, args: seq[string]): string =
  ## A runtime intrinsic, by pointer or by value.
  if calleeStr in RtByPointer and args.len > 0:
    let rest = if args.len > 1: ", " & args[1..^1].join(", ") else: ""
    return "rt." & calleeStr & "(&" & args[0] & rest & ")"
  if calleeStr in RtByValue:
    return "rt." & calleeStr & "(" & args.join(", ") & ")"
  ""

proc genCallWithArgs(ctx: var OdinCodegenCtx, e: Expr, calleeStr: string,
                     args: seq[string]): string =
  ## The emission forms, once the arguments are built.
  # By the name as declared: calleeStr carries an imported type's package (M10).
  let satName = declaredCalleeName(e, calleeStr)
  let satT = ctx.index.saturatingType(satName)
  if satT != nil and args.len == 1:
    # An imported saturating type is named through its package (R11, A35).
    return ctx.genSaturatingCtor(satT, ctx.importedTypeQualifier(satName), args[0])
  let invRet = ctx.index.externInvRet(calleeStr)
  if invRet != "":
    # extern boundary: the returned value validates on entry
    return ctx.validatorName(invRet) & "(" & calleeStr & "(" &
           args.join(", ") & "))"
  if calleeStr == "echo": return "fmt.println(" & args.join(", ") & ")"
  let rt = genRtCall(calleeStr, args)
  if rt != "": return rt
  ""

proc findCalleeDecl(ctx: var OdinCodegenCtx, e: Expr): Decl =
  ## Find the callee declaration, checking local first, then imported modules.
  var d = ctx.res.declFor(e)
  if d == nil and e.callee != nil:
    let want = (if e.callee.kind == exkVar: e.callee.name else: e.callee.qualName)
    d = ctx.module.findFn(want)
    if d == nil:
      for _, im in ctx.realModules:
        d = im.findFn(want)
        if d != nil: break
  return d

proc odinTypeArgs(ctx: var OdinCodegenCtx, e: Expr): seq[string] =
  ## Odin declares a type param no parameter mentions as a leading
  ## `$E: typeid`, which makes the type an ARGUMENT — so the call has to pass
  ## it. Unlike Nim's `[C, E]` and D's `!(C, E)`, only the UN-INFERRED ones are
  ## passed, in declaration order, because the rest Odin still deduces from the
  ## values. Without this Odin reported "Parameter 'c' of type '$C' is missing
  ## in procedure call" — it had matched the value against the typeid slot.
  let targs = ctx.res.callTypeArgsFor(e)
  if targs.len == 0: return @[]
  let d = findCalleeDecl(ctx, e)
  if d == nil or d.kind != dkFn or d.fnGenerics.len != targs.len: return @[]
  for i, g in d.fnGenerics:
    var mentioned = false
    for p in d.fnParams:
      if typeMentionsName(p.typ, g):
        mentioned = true
        break
    if not mentioned: result.add(ctx.odinType(targs[i]))

proc odinActorPkg*(ctx: OdinCodegenCtx, actor: string): string =
  ## "<pkg>." when another module declares the actor, else "" (R11, A32 — as a
  ## pool is qualified). Its singleton, slot and send helpers are that
  ## package's.
  ctx.pkgQualifier(actorOrigin(ctx.module, ctx.realModules, actor))

proc genOdinActorMember(ctx: var OdinCodegenCtx, e: Expr): string =
  ## `Actor.waitUntil {pred: :p}` -> `rt.tuckWaitOn(<Actor>Slot, p)`, and
  ## `pingUs` / `alive` likewise (ActorMembers). The checker rewrote the member
  ## call into `member(<actorRef>, arg)`, so the actor is still named in arg 0.
  ## Twin of the Nim genActorMember.
  let rt = actorMemberRt(e)
  if rt == "": return ""
  failIfBarePing(e, rt)
  "rt." & rt & "(" & ctx.odinActorPkg(e.args[0].refName) &
    actorSlotName(e.args[0].refName) & ", " & e.args[1 .. ^1].mapIt(ctx.genOdinExpr(it)).join(", ") &
    actorMemberReads(e) & ")"

proc providerArgs(ctx: var OdinCodegenCtx, e: Expr): seq[string] =
  ## The providers a bounded fn is handed (A34): for each requirement its own
  ## module cannot name, the fn of that name whose `self` is the argument's
  ## type, found here or in another module.
  if e.callee == nil or e.callee.kind != exkVar: return
  let found = fnHome(ctx.module, ctx.realModules, e.callee.name)
  if found.isNone: return
  let home = found.get
  let args = if e.isPayloadCall: payloadArgs(ctx.res, ctx.module, e)
             else: e.args
  for need in providerNeeds(home, ctx.realModules, home.findFn(e.callee.name)):
    if need.paramIdx >= args.len: continue
    let t = ctx.res.typeFor(args[need.paramIdx])
    if t == nil or t.kind != tkNamed: continue
    let (modName, name) = providerFor(ctx.module, ctx.realModules, need, t.name)
    if name != "":
      result.add(ctx.pkgQualifier(modName) & name)
    elif need.req in ctx.providerParams:
      result.add(need.req)   # a bounded fn handing its own provider on

proc unshadowedCallee(ctx: OdinCodegenCtx, e: Expr, calleeStr: string): string =
  ## A parameter that is not callable cannot be the callee: the name is a fn
  ## it shadows (`len`, beside `xs.len`).
  if e.callee.kind != exkVar or ctx.res.hasCall(e.callee): return calleeStr
  for p in ctx.currentParams:
    if p.name == e.callee.name and (p.typ == nil or p.typ.kind != tkFunc):
      let foreign = ctx.qualifiedForeignFn(p.name)
      if foreign != "": return foreign
  calleeStr

proc passAddresses(args: var seq[string], which: seq[int]) =
  ## Records passed by reference (by_ref).
  for i in which: args[i] = "&" & args[i]

proc storeName(ctx: OdinCodegenCtx, e: Expr, calleeStr: string): string =
  ## `xs[i] = v` over elements that own nothing is `tuckPutAt`, a store.
  ## `tuckSetAt` drops the element it replaces, and for a struct or a union it
  ## can only ask at run time whether there is anything to drop.
  result = calleeStr
  if calleeStr != "tuckSetAt" or not e.isPayloadCall: return
  let elem = seqElem(ctx.res.typeFor(e.args[0].fields[0].value))   # `items`
  if elem != nil and not ctx.res.owning(ctx.module, elem): result = "tuckPutAt"

proc genOdinCall*(ctx: var OdinCodegenCtx, e: Expr): string =
  ## A call in Odin, trying the special shapes first: `waitOn`, a sum
  ## variant, a member or combinator call. A member call passes `&receiver`,
  ## since every member fn takes `self: ^T`.
  let waitOn = ctx.genOdinActorMember(e)
  if waitOn != "": return waitOn
  let variant = ctx.asSumVariantCall(e)
  if variant != "": return variant
  let actorMember = actorMemberCallee(ctx.res, e)
  if actorMember != "":
    # The actor's own member fn (A24): `self` is already the `^T` the
    # dispatch holds, so it is passed as is.
    return actorMember & "(" & (@["self"] & ctx.genCallArgs(e)).join(", ") & ")"
  var calleeStr = ctx.genOdinExpr(e.callee)
  calleeStr = ctx.unshadowedCallee(e, calleeStr)
  let member = memberCallee(ctx.res, ctx.module, e)
  if member != "":
    # An imported object's member lives in its own package (R11, A25).
    calleeStr = ctx.pkgQualifier(memberCalleeModule(ctx.res, ctx.module, e)) & member
  let combinator = ctx.asCombinatorCall(e, calleeStr)
  if combinator != "": return combinator
  var args = ctx.genCallArgs(e)
  args.add(ctx.providerArgs(e))
  # genOdinMemberFn gives EVERY member fn's self a pointer, `^T`,
  # unconditionally — not just the ones that mutate it — so every call
  # site has to pass `&receiver` to match, regardless of whether this
  # particular member reads or writes self. This call shape (a direct
  # `.fn {payload}` on a plain value, resolved via the checker's
  # synthMethodCall) was never reachable before a prior checker bug
  # rejected it outright, which is why the gap went unnoticed: every
  # PASSING member call so far reached its receiver through the chain
  # emitter instead, which threads an existing pointer through, never
  # needing to take one here.
  if args.len > 0 and callWritesSelf(ctx.res, ctx.module, e):
    args[0] = "&" & args[0]
  args.passAddresses(e.refArgs)
  let emitted = ctx.genCallWithArgs(e, ctx.storeName(e, calleeStr), args)
  if emitted != "": return emitted
  # Stackless (#216): a task call reached here is never bound, so it spawns
  # a frame — with arguments or without (a frame holds them, nothing captures).
  let task = taskCallee(ctx.res, ctx.module, e)
  if concurrencyMode == cmStackless and task != nil:
    return ctx.genStacklessSpawn(e)
  if task != nil and args.len == 0:
    # Calling a task SCHEDULES it as a coroutine — it runs concurrently and
    # tuckRun drives it (spec §9.2). Mirrors the Nim backend, which has always
    # emitted tuckSpawn here.
    #
    # Without this the task body runs on the MAIN context, so the first
    # tuckAwaitRead inside it hits parkCurrent's "cannot await outside a
    # coroutine" panic. It went unnoticed because 28-async-task, the only Odin
    # task example, never awaits an fd — only tuckYield, which is legal
    # anywhere.
    #
    # NULLARY ONLY. Odin proc literals cannot capture (verified: "Undeclared
    # name: x" for a literal referencing an outer local), so a task WITH
    # arguments needs them marshalled through a heap context the thunk owns —
    # designed, not guessed. Until then a task with arguments still emits a
    # direct call, which is wrong the moment it awaits; see
    # thoughts/bugs-found-while-building-net.md.
    return "rt.tuckSpawn(proc() { " & ctx.unawaitedCall(task, calleeStr & "()") & " })"
  # A call that may take its first argument destructively, in ANY position —
  # the assignment emitters catch their own two shapes upstream of here, and
  # `return f(x, ...)` is the one nothing else reaches.
  return (if callsTwin(e): movedName(calleeStr) else: calleeStr) &
         "(" & (ctx.odinTypeArgs(e) & args).join(", ") & ")"

proc odinBangInfo*(ctx: var OdinCodegenCtx, t: Type):
    tuple[wrapped: bool, inner: string, innerT: Type] =
  ## For a `!T`/`?T`/`!?T` return type: that it wraps, the payload's Odin
  ## type (`rt.TuckUnit` for void) and the payload's Tuck type. Not wrapped
  ## otherwise.
  if t != nil and t.kind == tkApp and t.base != nil and t.base.kind == tkNamed and
     t.base.name in ["!", "?", "!?"] and t.args.len == 1:
    let inner = ctx.odinType(t.args[0])
    return (true, (if inner == "void": "rt.TuckUnit" else: inner), t.args[0])
  return (false, "", nil)

proc genInterfaceWrap*(ctx: var OdinCodegenCtx, e: Expr,
                      w: tuple[objName, iface: string]): string =
  ## A concrete object entering an interface slot is COPIED into the variant
  ## (spec §5.3). Mirrors the Nim backend: the value owns its data, so it can
  ## be returned or stored with no lifetime question — nothing borrows.
  ## A variable, or a call — an interface dispatch arm whose member returns
  ## its own object type where the call's type is the interface.
  let (ifaceName, objName) = resolveWrapNames(ctx.module, w.iface, w.objName)
  let inner = case e.kind
              of exkCall: ctx.genOdinCall(e)
              of exkIfacePayload:
                ctx.genOdinExpr(e.tagSubject) & "." & e.tagObject & "Val"
              else: e.name
  ctx.importPrefix(ifaceName) & ifaceName & "{tag = ." & ifaceName & "_is_" &
    objName & ", " & objName & "Val = " & inner & "}"

const DispatchArg = "tuckArg"
  ## The dispatch closure's parameter for each argument past the receiver.

proc dispatchArgType(ctx: var OdinCodegenCtx, a: Expr): string =
  ## The Odin type of one argument as the closure receives it: the
  ## interface, when the argument is a concrete object wrapped into one.
  let w = ctx.res.wrapOf(a)
  if w.objName != "": resolveWrapNames(ctx.module, w.iface, w.objName)[0]
  else: ctx.odinType(ctx.res.typeFor(a))

proc armCallOnParams(ctx: var OdinCodegenCtx, call: Expr): Expr =
  ## `call` with each argument past the receiver replaced by the closure's
  ## parameter for it. A shallow copy: it keeps the call's id, so everything
  ## the emitter looks up about the call still answers.
  result = Expr()
  result[] = call[]
  for i in 1 ..< result.args.len:
    result.args[i] = ctx.res.typed(
      Expr(span: call.span, kind: exkVar, name: DispatchArg & $(i - 1)),
      ctx.res.typeFor(call.args[i]))

proc dispatchArmBody(ctx: var OdinCodegenCtx, arm: DispatchArm,
                     isVoid: bool): string =
  ## One arm: the payload copied out, the member called on it, and — when
  ## the member changes its object — the copy stored back through `v`.
  let payload = "v." & arm.satisfier & "Val"
  let call = ctx.genOdinExpr(ctx.armCallOnParams(arm.call))
  result = "\t\t\t" & arm.bindName & " := " & payload & "\n"
  if not arm.writesBack:
    result.add("\t\t\t" & (if isVoid: "" else: "return ") & call)
  elif isVoid:
    result.add("\t\t\t" & call & "\n\t\t\t" & payload & " = " & arm.bindName)
  else:
    result.add("\t\t\ttuckResult := " & call & "\n\t\t\t" & payload & " = " &
               arm.bindName & "\n\t\t\treturn tuckResult")

proc genIfaceCall*(ctx: var OdinCodegenCtx, e: Expr): string =
  ## A call through an interface value, lowered (lowering_iface): switch on
  ## the tag and print each arm's member call. An immediately-called closure,
  ## because Odin has no switch EXPRESSION and a call site needs a value —
  ## typed with the CALL's type. It said `-> int` whatever the member
  ## returned, so a member returning `str` did not compile (#40).
  ##
  ## An Odin proc literal cannot capture, so every argument past the
  ## receiver is a PARAMETER of the closure, evaluated at the call — an
  ## argument naming a local was "Undeclared name" inside it (A22). Every
  ## arm passes the same values (the contract's), so the first arm's name
  ## them.
  if e.dispatchArms.len == 0: return ""
  let recv = ctx.genOdinExpr(e.dispatchRecv)
  let t = ctx.res.typeFor(e)
  let isVoid = t == nil or (t.kind == tkNamed and t.name == "void")
  # An arm that changes the object stores it back into the value, so the
  # closure takes the value by pointer (the checker allows it on a `var`).
  var writesBack = false
  for arm in e.dispatchArms: writesBack = writesBack or arm.writesBack
  var params = @["v: " & (if writesBack: "^" else: "") &
                 ctx.importPrefix(e.dispatchIface) & e.dispatchIface]
  var values = @[(if writesBack: "&" else: "") & recv]
  let first = e.dispatchArms[0].call
  for i in 1 ..< first.args.len:
    params.add(DispatchArg & $(i - 1) & ": " & ctx.dispatchArgType(first.args[i]))
    values.add(ctx.genOdinExpr(first.args[i]))
  var arms: seq[string]
  for arm in e.dispatchArms:
    arms.add("\t\tcase ." & e.dispatchIface & "_is_" & arm.satisfier & ":\n" &
             ctx.dispatchArmBody(arm, isVoid))
  let sig = if isVoid: "" else: " -> " & ctx.odinType(t)
  # The tag is always one of the arms; the panic is what Odin's "missing
  # return" asks for, and what a corrupt value deserves.
  let tail = if isVoid: "" else: "\tpanic(\"unreachable interface tag\")\n"
  "(proc(" & params.join(", ") & ")" & sig & " {\n\tswitch v.tag {\n" &
    arms.join("\n") & "\n\t}\n" & tail & "})(" & values.join(", ") & ")"

proc boundVariantField*(ctx: var OdinCodegenCtx, e: Expr): string =
  ## Inside `switch v in value`, a payload field belongs to the BOUND
  ## variant, not to the subject — Odin's union has no discriminant field to
  ## reach past. "" when this is not that situation.
  if ctx.unionBinds.len == 0 or e.receiver == nil or
     e.receiver.kind notin {exkVar, exkField}: return ""
  if payloadSumTypeName(ctx.module, ctx.res.typeFor(e.receiver)) == "":
    return ""
  let named = if e.receiver.kind == exkVar: e.receiver.name
              else: ctx.genOdinExpr(e.receiver)
  for i in countdown(ctx.unionBinds.high, 0):
    let (subject, bound, variant) = ctx.unionBinds[i]
    if subject == named or (subject == "" and e.receiver.kind == exkVar):
      # Not in a `_` arm, whose binding is the whole union, nor once the arm
      # gave the subject another state.
      let owners = ctx.res.payloadOwnersOf(e)
      if variant == "" or (owners.len > 0 and owners != @[variant]): return ""
      return bound & "." & e.fieldName
  ""

proc importedTypeMember(ctx: OdinCodegenCtx, e: Expr): string =
  ## `Order.Before` where `Order` came from an IMPORTED module: the type lives
  ## in that module's package and has to be reached through it, exactly as
  ## importedTypeQualifier already does in TYPE position. "" when the receiver
  ## is not an imported type name.
  if e.receiver == nil or e.receiver.kind != exkVar: return ""
  let pkg = ctx.pkgQualifier(moduleDeclaringType(ctx.module, e.receiver.name))
  if pkg == "": return ""
  pkg & e.receiver.name & "." & e.fieldName

proc fieldByReceiverKind(ctx: var OdinCodegenCtx, e: Expr): string =
  ## The two `.name` readings decided by what the RECEIVER is rather than by
  ## what the field is: a bare `Type.Variant` construction, and a register
  ## field (a raw pointer with no real field, so reading it means calling the
  ## getter genRegister emitted). "" when the receiver is neither.
  if e.receiver == nil: return ""
  case e.receiver.kind
  of exkVar:
    # The payload, if any, arrives as `.fn {args}`'s dotArg — passing nil here
    # silently dropped every field a `Type.Variant {payload}` supplied.
    ctx.sumVariantCtor(e.receiver.name, e.fieldName, e.dotArg)
  of exkRegisterRef:
    let prefix = registerAccessorPrefix(ctx.module, e.receiver.refName,
                                        e.fieldName)
    if prefix == "": ""
    else: ctx.pkgQualifier(registerAccessorOrigin(ctx.module,
            e.receiver.refName, e.fieldName)) & prefix & "_get()"
  of exkBufferRef:
    # A hosted build: the address is only for show (no DMA to give it to).
    if e.fieldName in ["address", "lend"]: "u32(uintptr(&" & e.receiver.refName & "))"
    else: "len(" & e.receiver.refName & ")"
  else: ""

proc assertedVariantField(ctx: var OdinCodegenCtx, e: Expr): string =
  ## Reading a payload field of a union-typed value OUTSIDE a type switch.
  ##
  ## Odin's union carries no discriminant field to reach past, so the variant
  ## has to be ASSERTED: `x.(Shape_Rect).w`. Which variant it is comes from the
  ## same question the other two backends ask — who declares this field —
  ## except they can spell the answer as a plain `.rect.w` because they have a
  ## tag field and Odin does not.
  ##
  ## This became reachable when a payload-sum local started being declared at
  ## the UNION type (see unionDeclType). Before that the local was typed as the
  ## variant struct, so a direct `.w` worked and `switch v in x` did not.
  if e.receiver == nil: return ""
  let f = sumFieldRead(ctx.res, ctx.module, e)
  if f.sum == "": return ""
  let pre = ctx.importPrefix(f.sum)
  if f.accessor != "": pre & f.accessor & "(" & ctx.genOdinExpr(e.receiver) & ")"
  else: ctx.genOdinExpr(e.receiver) & ".(" & pre & f.sum & "_" & f.owner & ")." & e.fieldName

proc leaseField(ctx: var OdinCodegenCtx, e: Expr): string =
  ## A Lease IS its buffer's address; `.release` is a fence.
  let t = ctx.res.typeFor(e.receiver)
  if e.receiver == nil or t == nil or t.kind != tkNamed or t.name != "Lease": return ""
  if e.fieldName == "release": return "rt.tuckLeaseRelease(" & ctx.genOdinExpr(e.receiver) & ")"
  ctx.genOdinExpr(e.receiver)

proc genFieldAccess*(ctx: var OdinCodegenCtx, e: Expr, ind: string): string =
  ## A `.name` access: interface dispatch, an actor singleton's field, a
  ## status test, a resolved call, a sum-variant construction, or a plain read.
  doAssert ctx.res.ifaceCallOf(e).member == "",
    "codegen_odin: an interface call reached the emitter unlowered (lowering_iface)"
  if isErrorDotRef(e): return "u32(" & errCodeLit(e.fieldName) & ")"
  # A CHECKER-RESOLVED CALL FIRST, before the actor-field read below. Nim's
  # genFieldAccess has always tested hasCall first; Odin tested the actor
  # branch first, so `Actor.waitUntil {pred: :p}` — a static member call whose
  # receiver is an actor — emitted `Singleton.waitUntil` as though it were a
  # field read, and Odin answered "has no field 'waitUntil'".
  if ctx.res.hasCall(e):
    let stamped = ctx.res.call(e)
    if stamped.kind != exkCall: return ctx.genOdinExpr(stamped)   # a pool op
    return ctx.genOdinCall(stamped)
  # `Counter.total` reads the actor SINGLETON's field, not a type's.
  if e.receiver != nil and e.receiver.kind == exkActorRef:
    return ctx.odinActorPkg(e.receiver.refName) &
      actorSingletonName(e.receiver.refName) & "." & e.fieldName
  if isResultStatusTest(e):
    # parenthesised: a guard may negate it (`!r.ok`), and `!x == y` would
    # otherwise bind the `!` to the receiver alone
    return "(" & ctx.genOdinExpr(e.receiver) & ".status == ." &
      [scOk: "Ok", scNone: "Absent", scErr: "Err"][statusAsked(e)] & ")"
  if isInputField(e, ctx.currentParams): return e.fieldName
  if isLenOnSized(ctx.res, e): return "len(" & ctx.genOdinExpr(e.receiver) & ")"
  let lease = ctx.leaseField(e)
  if lease != "": return lease
  let byRef = ctx.fieldByReceiverKind(e)
  if byRef != "": return byRef
  let bound = ctx.boundVariantField(e)
  if bound != "": return bound
  let asserted = ctx.assertedVariantField(e)
  if asserted != "": return asserted
  let imported = ctx.importedTypeMember(e)
  if imported != "": return imported
  ctx.genOdinExpr(e.receiver) & "." & e.fieldName

proc genCallResolved*(ctx: var OdinCodegenCtx, e: Expr): string =
  ## Indexing resolved to an at() call; a type application never reaches
  ## codegen, so an unresolved bracket emits nothing.
  ## An access its loop proved in range (bounds_guard) prints unchecked while
  ## that loop's unchecked copy is the one being printed.
  let loop = vouchingLoop(e)
  if loop != NodeId(0) and loop in ctx.fastLoops:
    if e.kind == exkBracket:
      return "raw_data(" & ctx.genOdinExpr(e.brReceiver) & ")[" &
             ctx.genOdinExpr(e.brArgs[0]) & "]"
    return "raw_data(" & ctx.genOdinExpr(e.brTarget.brReceiver) & ")[" &
           ctx.genOdinExpr(e.brTarget.brArgs[0]) & "] = " & ctx.genOdinExpr(e.brValue)
  if ctx.res.hasCall(e): ctx.genOdinExpr(ctx.res.call(e)) else: ""

proc isTaskArgsBind*(ctx: var OdinCodegenCtx, e: Expr): bool =
  ## `let r = {args} someTask` — binding a task's result awaits it (spec
  ## §9.2), and the task takes real arguments (a nullary task call is the
  ## OTHER case, already spawned via genOdinCall's task branch).
  e.kind == exkAssign and e.assignVal != nil and
    e.assignVal.kind == exkCall and e.assignVal.args.len > 0 and
    taskCallee(ctx.res, ctx.module, e.assignVal) != nil

proc stacklessCtor(calleeStr: string): string =
  ## `pkg.task` -> `pkg.TuckNewˑtask`: the frame constructor (#216).
  let dot = calleeStr.rfind('.')
  if dot < 0: "TuckNewˑ" & calleeStr else: calleeStr[0 .. dot] & "TuckNewˑ" & calleeStr[dot + 1 .. ^1]

proc genStacklessBind(ctx: var OdinCodegenCtx, e: Expr, ind: string): string =
  ## `let r = {args} task` outside a frame, under stackless: the frame gets a
  ## slot here, and this fn lends its thread until the slot is done.
  let task = taskCallee(ctx.res, ctx.module, e.assignVal)
  let retType = if task.fnReturnType != nil: ctx.odinType(task.fnReturnType) else: "bool"
  let args = ctx.genCallArgs(e.assignVal)
  let slotVar = "slot" & $ctx.tmpCounter
  ctx.tmpCounter.inc
  let assignOp = if e.target.kind == exkVar and e.target.name notin ctx.definedVars and
                    not ctx.res.isOwnerField(e.target):
                   ctx.definedVars.incl(e.target.name)
                   " := "
                 else: " = "
  let calleeStr = ctx.genOdinExpr(e.assignVal.callee)
  let frameT = stacklessCtor(calleeStr).replace("TuckNewˑ", "TuckFˑ")
  # Its root frame on THIS stack (#219): this fn waits right here.
  ind & slotVar & ": rt.TuckSlot(" & retType & ")\n" &
  ind & slotVar & "F: " & frameT & "\n" &
  ind & "rt.tuckSlReady(&" & stacklessCtor(calleeStr) & "(&" & slotVar & "F, &" &
    slotVar & ", nil" & (if args.len > 0: ", " & args.join(", ") else: "") & ").tuckHdr)\n" &
  ind & ctx.genOdinExpr(e.target) & assignOp & "rt.tuckSlAwaitMain(&" & slotVar & ")"

proc genStacklessSpawn(ctx: var OdinCodegenCtx, e: Expr): string =
  ## A task call nobody binds, under stackless: a frame with nowhere for its
  ## result, queued.
  let args = ctx.genCallArgs(e)
  "rt.tuckSlReady(&" & stacklessCtor(ctx.genOdinExpr(e.callee)) & "(nil, nil, nil" &
    (if args.len > 0: ", " & args.join(", ") else: "") & ").tuckHdr)"

proc genOdinTaskArgsBind*(ctx: var OdinCodegenCtx, e: Expr, ind: string): string =
  ## Spawn a task that takes real arguments, and await its result.
  ##
  ## Odin has no closures (verified: a proc literal cannot read an outer
  ## local), so the Nim backend's approach — a closure capturing the call's
  ## actual arguments — has no equivalent. Arguments travel through
  ## context.user_ptr instead, into a per-signature wrapper hoisted once
  ## and shared by every call to this task.
  ##
  ## ONE env, ONE context.user_ptr layer: an earlier version had a generic
  ## rt.spawnResult marshal {slot, body} through context.user_ptr AND
  ## expected the caller's own wrapper to read ITS OWN args through the
  ## same slot — two layers sharing one slot collide, and it segfaulted
  ## inside the coroutine (found only by running it, not by typechecking).
  ## The env built here carries the task's arguments AND the result slot
  ## together, so exactly one wrapper does the whole job: read args, call
  ## the real task, write the slot.
  if concurrencyMode == cmStackless: return ctx.genStacklessBind(e, ind)
  # The task as declared, wherever it is (an import's included, M21); the
  # wrapper is named by the task, and calls it as this module spells it.
  let task = taskCallee(ctx.res, ctx.module, e.assignVal)
  let tname = task.name
  let callName = ctx.genOdinExpr(e.assignVal.callee)
  let params = task.paramNames()
  let paramTypes = task.paramTypes()
  let retType = if task.fnReturnType != nil: ctx.odinType(task.fnReturnType)
                else: "void"
  let envName = "Env_" & tname
  let wrapName = "wrap_" & tname
  if tname notin ctx.taskArgsHoisted:
    ctx.taskArgsHoisted.incl(tname)
    var fields: seq[string]
    for i, p in params: fields.add("\t" & p & ": " & ctx.odinType(paramTypes[i]) & ",")
    fields.add("\tslot: ^rt.TuckAsyncResult(" & retType & "),")
    ctx.hoisted.add(envName & " :: struct {\n" & fields.join("\n") & "\n}")
    var argExprs: seq[string]
    for p in params: argExprs.add("e." & p)
    ctx.hoisted.add(wrapName & " :: proc() {\n" &
      "\te := (^" & envName & ")(context.user_ptr)\n" &
      "\te.slot.value = " & callName & "(" & argExprs.join(", ") & ")\n" &
      "\te.slot.done = true\n" &
      "\tfree(e)\n}")
  let argParts = ctx.genCallArgs(e.assignVal)
  doAssert argParts.len == params.len,
    "odin: task " & tname & " takes " & $params.len & " param(s), and its " &
    "call supplies " & $argParts.len
  let envVar = "env" & $ctx.tmpCounter
  let slotVar = "slot" & $ctx.tmpCounter
  let savedVar = "savedCtx" & $ctx.tmpCounter
  ctx.tmpCounter.inc
  var lines: seq[string]
  lines.add(ind & envVar & " := new(" & envName & ")")
  for i, pn in params:
    lines.add(ind & envVar & "." & pn & " = " & argParts[i])
  lines.add(ind & slotVar & " := rt.newAsyncResult(" & retType & ")")
  lines.add(ind & envVar & ".slot = " & slotVar)
  lines.add(ind & savedVar & " := context.user_ptr")
  lines.add(ind & "context.user_ptr = " & envVar)
  lines.add(ind & "rt.tuckSpawn(" & wrapName & ")")
  lines.add(ind & "context.user_ptr = " & savedVar)
  let targetName = e.target.name
  let assignOp = if e.target.kind == exkVar and targetName notin ctx.definedVars and
                    not ctx.res.isOwnerField(e.target):
                   ctx.definedVars.incl(targetName)
                   " := "
                 else: " = "
  lines.add(ind & ctx.genOdinExpr(e.target) & assignOp & "rt.awaitResult(" &
            slotVar & ")")
  lines.join("\n")

proc isTaskArgsSpawn*(ctx: var OdinCodegenCtx, s: Expr): bool =
  ## `{args} someTask` as a statement: fire and forget, a task that takes real
  ## arguments (the nullary case is genOdinCall's task branch, and the
  ## bound `let r = {args} task` is genOdinTaskArgsBind).
  let task = taskCallee(ctx.res, ctx.module, s)
  task != nil and task.fnParams.len > 0

proc genOdinTaskArgsSpawn*(ctx: var OdinCodegenCtx, e: Expr, ind: string): string =
  ## Spawn a task with arguments and do not wait for it. Same marshalling as
  ## the bound form - the arguments travel through context.user_ptr into a
  ## per-signature wrapper - without a result slot: the wrapper calls the task
  ## and frees the env. Without this the task body ran on the MAIN context, so
  ## the first socket read inside it hit "cannot await outside a coroutine".
  if concurrencyMode == cmStackless: return ind & ctx.genStacklessSpawn(e)
  let task = taskCallee(ctx.res, ctx.module, e)
  let tname = task.name
  let callName = ctx.genOdinExpr(e.callee)
  let params = task.paramNames()
  let paramTypes = task.paramTypes()
  let envName = "SpawnEnv_" & tname
  let wrapName = "spawn_" & tname
  if tname notin ctx.taskSpawnHoisted:
    ctx.taskSpawnHoisted.incl(tname)
    var fields: seq[string]
    for i, p in params: fields.add("\t" & p & ": " & ctx.odinType(paramTypes[i]) & ",")
    ctx.hoisted.add(envName & " :: struct {\n" & fields.join("\n") & "\n}")
    var argExprs: seq[string]
    for p in params: argExprs.add("e." & p)
    ctx.hoisted.add(wrapName & " :: proc() {\n" &
      "\te := (^" & envName & ")(context.user_ptr)\n" &
      "\t" & ctx.unawaitedCall(task, callName & "(" & argExprs.join(", ") & ")") & "\n" &
      "\tfree(e)\n}")
  let argParts = ctx.genCallArgs(e)
  doAssert argParts.len == params.len,
    "odin: task " & tname & " takes " & $params.len & " param(s), and its " &
    "call supplies " & $argParts.len
  let envVar = "env" & $ctx.tmpCounter
  let savedVar = "savedCtx" & $ctx.tmpCounter
  ctx.tmpCounter.inc
  var lines: seq[string]
  lines.add(ind & envVar & " := new(" & envName & ")")
  for i, pn in params:
    lines.add(ind & envVar & "." & pn & " = " & argParts[i])
  lines.add(ind & savedVar & " := context.user_ptr")
  lines.add(ind & "context.user_ptr = " & envVar)
  lines.add(ind & "rt.tuckSpawn(" & wrapName & ")")
  lines.add(ind & "context.user_ptr = " & savedVar)
  lines.join("\n")

proc unionDeclType*(ctx: var OdinCodegenCtx, e: Expr): string =
  ## The union type name, when this value belongs to a payload sum.
  ##
  ## Odin's tagged union has no tag FIELD — a variant simply IS its own struct
  ## type — so `x := Node_Block{...}` declares x as the STRUCT. A later
  ## `switch v in x` then reports "Invalid type for this type switch
  ## expression, got 'tuck_Node_Block'". Naming the union in the declaration is
  ## what puts the value into it; the other backends carry a `.kind` field and
  ## never had the question.
  let t = ctx.res.typeFor(e)
  if t == nil or t.kind != tkNamed: return ""
  let d = findDecl(ctx.module, dkType, t.name)
  if d == nil or d.typeBody == nil or d.typeBody.kind != tkSum: return ""
  if not sumHasPayload(d.typeBody): return ""
  # Spelled as any other use of the type, so one imported from another
  # module carries its package (A91).
  ctx.odinType(t)
