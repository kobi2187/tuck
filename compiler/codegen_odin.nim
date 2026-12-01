# compiler/codegen_odin.nim
# Odin backend. Mirrors codegen.nim (the Nim backend) construct for
# construct: !T/?T result auto-wrap, record construction with invariant
# validation, payload sum types,
# actors with message envelopes, registries, mixins/extern bindings,
# pending stubs, and qualified module references. Generated code links
# against compiler/tuck_rt.odin the way Nim output imports
# compiler/tuck_rt.nim.
#
# Started as a copy of codegen_beef.nim: both target value-type, no-GC
# languages, so ~1150 of its lines are AST logic that ports unchanged and
# only the emitted syntax differs. Keep the two diffable — a fix in one is
# usually a fix in the other.
import bounds_guard
import ast, lowering, strutils, sets, tables, options
import resolution
import ast_query
import codegen_common
import twin_calls  # which calls take the moved twin — decided in prepare
from twin_shape import seqFieldNames
from ast_ops import pathOf, nodes
from ownership_rules import constructs
from ownership_elab import owning, dropsDeep

import record_shape  # what a combinator PRODUCES, decided once for all backends
import codegen_odin_util  # ctx-free helpers: lib specs, err codes, pure AST predicates
export odinLibSpec
import ./codegen_odin_ctx
import concurrency   # --concurrency:stackless spawn/await sites (#216)

# Type emission, the ctx type, and the decl-shape fast lookups now live in
# codegen_odin_ctx.nim, imported above.


# Field type emission. An inline sum type is hoisted to a named enum
# `<Parent><Field>Kind` (the same name the Nim and Beef backends use).

# --- Shared declaration lookups (mirror codegen.nim) -----------------------

# hasInvariants / externInvRet / isRecordType / isErrEnumRef used to be
# copy-pasted here from codegen.nim (this backend began as a fork). They are
# backend-neutral questions about the AST, so they live in ast_query.

# fn param TYPES by position, for call sites deciding whether an arg needs
# the `ref` marker (mutable record param).


proc genOdinExpr*(ctx: var OdinCodegenCtx, e: Expr): string
proc genStacklessSpawn(ctx: var OdinCodegenCtx, e: Expr): string
proc genOdinDiscard(ctx: var OdinCodegenCtx, e: Expr): string


# Type-directed explosion: a record-typed VAR as the whole payload
# (`p advance`) explodes to the fn's params by field name, in param order.
proc explodeRecordArg(ctx: var OdinCodegenCtx, e: Expr, calleeStr: string): string =
  ## codegen_common.recordArgFields, printed: `f(p.a, p.b)`, or "" when the
  ## call is not a record variable standing for its payload.
  let fields = recordArgFields(ctx.res, ctx.module, e)
  if fields.isNone: return ""
  let recv = ctx.genOdinExpr(e.args[0])
  var parts: seq[string]
  for f in fields.get: parts.add(recv & "." & f)
  calleeStr & "(" & parts.join(", ") & ")"

const OdinWidthNames = ["u8", "u16", "u32", "u64",
                        "i8", "i16", "i32", "i64", "f32"]
  ## The Tuck numeric types whose Odin spelling is a fixed width, into which
  ## an untyped `int`/`f64` value does not convert implicitly.

proc recCtorFromLiteral(ctx: var OdinCodegenCtx, declFields: seq[FieldDef],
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

proc genStructLit(ctx: var OdinCodegenCtx, e: Expr): string =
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
  for f in v.fields:
    for pf in payload.fields:
      if pf[0] == f.name:
        vals.add(f.name & " = " & ctx.genOdinExpr(pf[1]))
        break
  vName & "{" & vals.join(", ") & "}"

# expr bake {slot: value, ...} — rebuild the record with slots overridden.
# Ported from codegen.nim; neither Beef nor this backend had an arm for it,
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
  if s.ctor == ckPassThrough: return ""
  for r in s.receivers:
    if r.kind != exkVar or ctx.res.typeFor(r) == nil: return ""
  var parts: seq[string]
  for f in s.fields:
    let value = case f.src
                of vsExpr: ctx.genOdinExpr(f.value)
                of vsProject: ctx.genOdinExpr(f.fromExpr) & "." & f.fromField
    parts.add(f.name & " = " & value)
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
  let t = ctx.res.typeFor(e)
  if t == nil or t.kind != tkApp or t.base == nil or
     t.base.kind != tkNamed or t.base.name != base: return qbase
  var gparts: seq[string]
  for a in t.args: gparts.add(ctx.odinType(a))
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

const RtByValue = ["at", "setAt", "tuckAt", "tuckSetAt", "tuckArrayAt",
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
  ## codegen_d.nim's stance on the same gap — it is left alone here rather
  ## than guessed: "" falls through to a plain call, and the Odin compiler
  ## itself reports "undeclared name: offsetof" if one is ever emitted.
  ## "" when `calleeStr` names none of these, so the caller falls through
  ## to a plain call.
  if calleeStr == "sizeof" and e.args.len == 1:
    return "size_of(" & ctx.genOdinExpr(e.args[0]) & ")"
  if calleeStr == "alignof" and e.args.len == 1:
    return "align_of(" & ctx.genOdinExpr(e.args[0]) & ")"
  ""

proc genOdinCombinator(ctx: var OdinCodegenCtx, e: Expr): string =
  ## A record combinator, rendered from the shape `record_shape` decides.
  ctx.renderShape(shapeOf(ctx.module, ctx.res, e))

proc asCombinatorCall(ctx: var OdinCodegenCtx, e: Expr,
                      calleeStr: string): string =
  ## The compile-time combinators, each of which rewrites the call rather than
  ## emitting one. Any that declines returns "" and the call proceeds.
  let builtin = ctx.asParenBuiltinOdin(e, calleeStr)
  if builtin != "": return builtin
  if isRecordConstruction(ctx.module, e): return ctx.genRecordCtor(e)
  return ctx.explodeRecordArg(e, calleeStr)

proc genSaturatingCtor(ctx: var OdinCodegenCtx, satT: Type,
                       calleeStr, arg: string): string =
  ## spec 4.1: constructing a [saturating] type CLAMPS instead of wrapping.
  ## Mirrors codegen.nim — the guard runs on a wider intermediate so the value
  ## is checked against the real bounds, not after it has wrapped.
  let satBase = ctx.odinType(satT)
  let unsigned = satBase.startsWith("u")
  let widen = if unsigned: "u64" else: "i64"
  let satFn = if unsigned: "rt.tuckSat" else: "rt.tuckSatI"
  calleeStr & "(" & satFn & "(" & satBase & ", " & widen & "(" & arg & ")))"

proc genRtCall(calleeStr: string, args: seq[string]): string =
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

proc odinActorPkg(ctx: OdinCodegenCtx, actor: string): string =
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
  "rt." & rt & "(" & ctx.odinActorPkg(e.args[0].refName) &
    actorSlotName(e.args[0].refName) & ", " & ctx.genOdinExpr(e.args[1]) & ")"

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

proc qualifiedForeignFn(ctx: OdinCodegenCtx, name: string): string

proc unshadowedCallee(ctx: OdinCodegenCtx, e: Expr, calleeStr: string): string =
  ## A parameter that is not callable cannot be the callee: the name is a fn
  ## it shadows (`len`, beside `xs.len`).
  if e.callee.kind != exkVar or ctx.res.hasCall(e.callee): return calleeStr
  for p in ctx.currentParams:
    if p.name == e.callee.name and (p.typ == nil or p.typ.kind != tkFunc):
      let foreign = ctx.qualifiedForeignFn(p.name)
      if foreign != "": return foreign
  calleeStr

proc genOdinCall(ctx: var OdinCodegenCtx, e: Expr): string =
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
  let emitted = ctx.genCallWithArgs(e, calleeStr, args)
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
    return "rt.tuckSpawn(proc() { " & calleeStr & "() })"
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

proc qualifiedTagEnum*(ctx: OdinCodegenCtx, tag: string): string =
  ## The enum owning `tag`, reached through its module when the sum declaring
  ## it was imported; "" for a tag no declared sum has. Read off the
  ## DECLARATION: recovering the sum's name by stripping a `Kind` suffix from
  ## the enum's misread every sum whose own name ends in `Kind` (A84).
  let d = enumTagDecl(ctx.module, tag)
  if d == nil: return ""
  ctx.pkgQualifier(moduleDeclaringType(ctx.module, d.name)) & enumTagOwner(ctx.module, tag)

proc patternValue*(ctx: OdinCodegenCtx, patStr: string): string =
  ## Comparison operand for a pattern value: enum tags need qualification (or
  ## Odin's implicit-selector `.Tag` for hoisted inline enums); literals pass.
  if patStr.len == 0: return patStr
  let owner = ctx.qualifiedTagEnum(patStr)
  if owner != "": return owner & "." & patStr
  if patStr[0] in {'A'..'Z'}: return "." & patStr
  patStr

proc armValue*(ctx: var OdinCodegenCtx, e: Expr): string =
  ## A match-arm result that is a bare enum tag needs the same treatment; the
  ## assignment/return target supplies the type for `.Tag` inference.
  if e != nil and e.kind == exkVar and e.name notin ctx.definedVars and
     not ctx.res.isOwnerField(e) and e.name.len > 0 and e.name[0] in {'A'..'Z'}:
    return ctx.patternValue(e.name)
  return ctx.genOdinExpr(e)

# exkRaise: err X — early-return an error result
proc genRaise(ctx: var OdinCodegenCtx, e: Expr): string =
  ## `err X`: an early error return from a fallible fn. A declared error enum
  ## value becomes its stable hashed code; anything else is converted to the
  ## 16-bit code as it stands.
  let rv = e.raiseVal
  let inner = if ctx.retInnerOdin != "": ctx.retInnerOdin else: "rt.TuckUnit"
  if isErrEnumRef(ctx.module, rv):
    "return rt.terr(" & inner & ", " &
      errCodeLit(errNameFor(ctx.module, ctx.moduleName, rv.receiver.writtenName, rv.fieldName)) & ")"
  else:
    "return rt.terr(" & inner & ", u16(" & ctx.genOdinExpr(rv) & "))"

# exkReturn emission: auto-wrapped tok()/terr() results, typed struct
# literals, invariant-carrying returns, or a plain return.
proc genOdinBareReturn(ctx: OdinCodegenCtx): string =
  ## A `return` with no value: absent (?T/!?T), void success (!void), or a
  ## plain Odin `return` otherwise.
  if ctx.retWrapped and ctx.retAbsentCapable: "return rt.tnone(" & ctx.retInnerOdin & ")"
  elif ctx.retWrapped and ctx.retInnerOdin == "rt.TuckUnit": "return rt.tokVoid()"
  else: "return"

proc okValue(ctx: var OdinCodegenCtx, v: Expr): string =
  ## The value a fallible or optional fn answers with, as `rt.tok(...)` takes
  ## it. A payload variant (`{n: 1} Sh.A`) is a struct of its own in Odin, and
  ## `tok` of it would be a result of THAT struct rather than of the union the
  ## fn declares, so it is converted to the union first.
  let inner = ctx.genOdinExpr(v)
  if ctx.retInnerT != nil and payloadSumTypeName(ctx.module, ctx.retInnerT) != "":
    return "rt.tok(" & ctx.retInnerOdin & "(" & inner & "))"
  "rt.tok(" & inner & ")"

proc genOdinReturn(ctx: var OdinCodegenCtx, e: Expr): string =
  ## A `return`: auto-wrapped `tok()`/`terr()` in a fallible fn (a carrier or
  ## an `err X` passes through), a typed struct literal, a validated value of
  ## an invariant-carrying type, or a plain return.
  if e.returnVal == nil:
    return ctx.genOdinBareReturn()
  elif ctx.retWrapped:
    let v = e.returnVal
    if v.kind == exkRaise:
      return ctx.genRaise(v)  # err X already emits the full error return
    elif isResultCarrierType(ctx.res.typeFor(v)):
      # Already a carrier: pass it through rather than wrapping it twice.
      return "return " & ctx.genOdinExpr(v)
    elif v.kind == exkField and v.receiver != nil and v.receiver.kind == exkVar and
       v.receiver.name == "Error":
      # Error.name → app-wide 16-bit code, hashed by the emitter
      return "return rt.terr(" & ctx.retInnerOdin & ", " &
             errCodeLit(v.fieldName) & ")"
    elif v.kind == exkStruct and ctx.retInnerT != nil and ctx.retInnerT.kind == tkRecord:
      # Typed literal: cast numeric fields to the declared payload field type
      return "return rt.tok(" & ctx.recCtorFromLiteral(ctx.retInnerT.fields, v.fields) & ")"
    else:
      return "return " & ctx.okValue(v)
  elif ctx.retInvName != "" and not validatesItself(ctx.module, e.returnVal):
    # production site: return value of an invariant-carrying type.
    # `validatesItself` keeps a construction from being wrapped twice — it
    # already validated at the construction site, on this same value.
    return "return " & ctx.validatorName(ctx.retInvName) & "(" &
           ctx.genOdinExpr(e.returnVal) & ")"
  else: return "return " & ctx.genOdinExpr(e.returnVal)

proc armsHaveWild(e: Expr): bool =
  ## A `_` arm leaves variants unnamed, which a full switch rejects (#134).
  for arm in e.arms:
    if arm.pattern != nil and arm.pattern.kind == pkWild: return true

proc armsResetCapture(e: Expr): bool =
  ## An arm that moves a field out resets it through the capture, which Odin
  ## only lets a by-address capture do (#138). A moved-out LOCAL (`return xs`
  ## of a `var`) is reset too, but it is not the capture and needs no address;
  ## only a field of the subject does.
  for arm in e.arms:
    if arm.body == nil: continue
    for n in arm.body.nodes:
      if n.kind == exkReset and n.resetPlace != nil and n.resetPlace.kind != exkVar:
        return true

# exkMatch in statement position: a real switch statement.
proc genPayloadUnionMatch(ctx: var OdinCodegenCtx, e: Expr,
                          sumName: string): string =
  ## A match over a PAYLOAD union. Odin's tagged union carries its own tag
  ## and has NO kind field, so the dispatch is `switch v in value` with the
  ## variant STRUCT types as case labels, and the payload is reached through
  ## the bound `v` (verified against the real Odin compiler before writing
  ## this — `Shape_Line` as a case, `v.length` inside it).
  ##
  ## This is why the Nim and D backends' `.kind` dispatch is not portable
  ## here: their case-object and tagged-struct both HAVE a discriminant
  ## field, and Odin's union does not.
  let ind = "  ".repeat(ctx.indent)
  let subjectStr = ctx.genOdinExpr(e.subject)
  var cases: seq[string]
  let oldIndent = ctx.indent
  # One binding name per nesting depth, and each remembers which variable it is
  # the payload of: a `match` inside an arm no longer shadows the outer `v`, and
  # a field of some OTHER sum-typed variable is not read through it.
  # In the reserved `tuckˑ` space: a parameter is printed under its own name, so
  # a binding called `v` would silently shadow a parameter called `v` (A111).
  let bindName = "tuckˑm" & $ctx.unionBinds.len
  # A field subject (`match s.value:`) is remembered by its printed text, so a
  # payload field read or MOVED inside an arm goes through the binding: Odin
  # cannot assign through `s.value.(T).items` (A110).
  let subjectName = if e.subject == nil: ""
                    elif e.subject.kind == exkVar: e.subject.name
                    elif e.subject.kind == exkField: subjectStr
                    else: ""
  ctx.unionBinds.add((subject: subjectName, bound: bindName))
  ctx.indent += 1
  for arm in e.arms:
    let patStr = genPatternStr(arm.pattern)
    let armVars = ctx.definedVars     # each arm is its own scope (#143)
    let bodyStr = ctx.genOdinExpr(arm.body)
    ctx.definedVars = armVars
    let caseLabel = if patStr == "_": "case:"
                    else: "case " & ctx.importPrefix(sumName) & sumName & "_" & patStr & ":"
    if arm.body != nil and arm.body.kind == exkBlock:
      cases.add(ind & caseLabel & "\n" & bodyStr)
    else:
      cases.add(ind & caseLabel & " " & bodyStr & ";")
  ctx.indent = oldIndent
  discard ctx.unionBinds.pop()
  let wild = e.armsHaveWild
  let resets = e.armsResetCapture
  ind & (if wild: "#partial switch" else: "switch") & (if resets: " &" & bindName & " in " else: " " & bindName & " in ") & subjectStr & "\n" &
    ind & "{\n" & cases.join("\n") & "\n" & ind & "}"

proc detectMatchPatterns(e: Expr, ctx: var OdinCodegenCtx): tuple[errMatch, hasWild, overEnum: bool] =
  ## Analyze match arms to detect error patterns, wildcards, and enum tags.
  var errMatch = false
  var hasWild = false
  var overEnum = false
  for arm in e.arms:
    if arm.pattern != nil and arm.pattern.kind == pkWild:
      hasWild = true
    if arm.pattern != nil and arm.pattern.kind == pkVar and "." in arm.pattern.name:
      errMatch = true
    elif arm.pattern != nil and
         enumTagOwner(ctx.module, genPatternStr(arm.pattern)) != "":
      overEnum = true
  return (errMatch, hasWild, overEnum)

proc odinSwitchPrefix(errMatch, hasWild, overEnum: bool): string =
  ## Determine the switch statement prefix based on match characteristics.
  ## #partial is needed for enum exhaustiveness when a wildcard is present.
  if hasWild and overEnum: "#partial switch (" else: "switch ("

proc genMatchStmt(ctx: var OdinCodegenCtx, e: Expr): string =
  ## A statement-position `match` as an Odin `switch`. A payload sum switches
  ## on the union's type instead; error-variant patterns compare against
  ## their hashed codes; `_` is Odin's bare `case:`.
  let sumName = payloadSumTypeName(ctx.module, ctx.res.typeFor(e.subject))
  if sumName != "": return ctx.genPayloadUnionMatch(e, sumName)
  let savedHint = tagOwnerHint
  tagOwnerHint = hintOf(ctx.res.typeFor(e.subject))
  defer: tagOwnerHint = savedHint
  let ind = "  ".repeat(ctx.indent)
  let subjectStr = ctx.genOdinExpr(e.subject)
  var cases: seq[string]
  let oldIndent = ctx.indent
  ctx.indent += 1
  let (errMatch, hasWild, overEnum) = detectMatchPatterns(e, ctx)
  for arm in e.arms:
    let patStr = genPatternStr(arm.pattern)
    let armVars = ctx.definedVars     # each arm is its own scope (#143)
    let bodyStr = ctx.genOdinExpr(arm.body)
    ctx.definedVars = armVars
    var caseVal = ""
    if arm.pattern != nil and arm.pattern.kind == pkVar and
       "." in arm.pattern.name:
      let dot = arm.pattern.name.find(".")
      caseVal = errCodeLit(errNameFor(ctx.module, ctx.moduleName, arm.pattern.name[0 ..< dot],
                                          arm.pattern.name[dot+1 .. ^1]))
    # Odin's catch-all is a BARE `case:` — `default` is not a keyword there,
    # so `default: break;` parsed as a variable declaration ("Missing variable
    # type or initialization"). Nothing caught it because the only error
    # match in the corpus was built on Nim alone.
    let caseLabel = if patStr == "_": "case:"
                    elif caseVal != "": "case " & caseVal & ":"
                    else: "case " & ctx.patternValue(patStr) & ":"
    if arm.body != nil and arm.body.kind == exkBlock:
      cases.add(ind & caseLabel & "\n" & bodyStr)
    else:
      cases.add(ind & caseLabel & " " & bodyStr & ";")
  if errMatch and not hasWild:
    cases.add(ind & "case:  // no arm; the fn's own fallthrough answers")
  ctx.indent = oldIndent
  let sw = odinSwitchPrefix(errMatch, hasWild, overEnum)
  return ind & sw & subjectStr & ")\n" & ind & "{\n" &
         cases.join("\n") & "\n" & ind & "}"

proc genMatchExpr(ctx: var OdinCodegenCtx, e: Expr): string =
  ## exkMatch in value position: a ternary chain, since Odin has no switch
  ## expression. The subject's text is repeated in every comparison.
  let savedHint = tagOwnerHint
  tagOwnerHint = hintOf(ctx.res.typeFor(e.subject))
  defer: tagOwnerHint = savedHint
  let subjectStr = ctx.genOdinExpr(e.subject)
  let sumName = payloadSumTypeName(ctx.module, ctx.res.typeFor(e.subject))
  var res = ""
  var closing = 0
  for i, arm in e.arms:
    let patStr = genPatternStr(arm.pattern)
    let bodyStr = ctx.armValue(arm.body)
    if patStr == "_" or i == e.arms.len - 1:
      res.add(bodyStr)
      break
    if sumName != "":
      # a payload union: its variant is tested by the sum's `_is_` proc
      res.add("(" & ctx.importPrefix(sumName) & sumName & "_is_" & patStr &
              "(" & subjectStr & ") ? " & bodyStr & " : ")
      closing.inc
      continue
    var cmpVal = ctx.patternValue(patStr)
    if arm.pattern != nil and arm.pattern.kind == pkVar and
       "." in arm.pattern.name:
      let dot = arm.pattern.name.find(".")
      cmpVal = errCodeLit(errNameFor(ctx.module, ctx.moduleName, arm.pattern.name[0 ..< dot],
                                         arm.pattern.name[dot+1 .. ^1]))
    res.add("((" & subjectStr & " == " & cmpVal & ") ? " &
            bodyStr & " : ")
    closing.inc
  res.add(")".repeat(closing))
  return res

proc genIndented*(ctx: var OdinCodegenCtx, e: Expr): string =
  ## Emit a nested body one level deeper, restoring the indent afterwards.
  ## Every block-owning construct needs this, and each used to spell out the
  ## save/increment/restore by hand.
  ## A nested body is its own SCOPE, so a name declared inside it is gone
  ## afterwards. `definedVars` decides declaration-vs-assignment and was keyed
  ## by bare name with no scope: a second `let lead` in a SIBLING branch saw
  ## the name present and emitted an assignment to a variable the first branch
  ## had taken out of scope. Restoring the set makes emitted scoping match
  ## Tuck's — the codegen twin of the checker's name-keyed shadow bug.
  let saved = ctx.indent
  let savedVars = ctx.definedVars
  ctx.indent += 1
  result = ctx.genOdinExpr(e)
  ctx.indent = saved
  ctx.definedVars = savedVars

proc genUnindented(ctx: var OdinCodegenCtx, e: Expr): string =
  ## Emit an expression with no indentation — for a value position, where a
  ## leading run of spaces would land in the middle of an expression.
  let saved = ctx.indent
  ctx.indent = 0
  result = ctx.genOdinExpr(e)
  ctx.indent = saved

proc genInterfaceWrap(ctx: var OdinCodegenCtx, e: Expr,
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

proc genLit(ctx: var OdinCodegenCtx, e: Expr): string =
  ## A literal in Odin syntax. A number in an inferred position spells the
  ## width the checker settled on (`i64(0)`), since Odin will not convert an
  ## untyped `int` literal's result type implicitly.
  case e.litKind
  of lkStr: "\"" & escapeStringLit(e.litValue) & "\""
  of lkInt, lkFloat:
    # A bare Odin literal is `int` (or `f64`), and Odin does not convert
    # between it and a fixed-width type implicitly: `return rt.tok(0)` in an
    # `-> i64?` fn is "Cannot assign 'TuckResult($T=int)' to
    # 'TuckResult($T=i64)'". So a literal in an INFERRED position spells its
    # own width, the same reason Nim gets a `'u64` suffix and D an `L` — and
    # from the same source, the width the checker settled on in synthLit.
    let t = ctx.res.typeFor(e)
    if t != nil and t.kind == tkNamed and t.name in OdinWidthNames:
      return t.name & "(" & e.litValue & ")"
    e.litValue
  else: e.litValue

proc genInputPayload(ctx: var OdinCodegenCtx): string =
  ## `input` — the whole incoming payload, rebuilt as its TRec shape.
  var vals: seq[string]
  for p in ctx.currentParams: vals.add(p.name & " = " & p.name)
  ctx.recStructName(ctx.currentParams) & "{" & vals.join(", ") & "}"

proc qualifiedForeignFn(ctx: OdinCodegenCtx, name: string): string =
  ## An unqualified cross-module call (`0 exit` for `sys::exit`). Nim resolves
  ## this itself through the emitted `import`; Odin never merges package
  ## scopes, so the owning package has to be found and spelled out here.
  if name in ctx.providerParams: return ""
  let id = callableOrigin(ctx.module, ctx.realModules, name)
  if id == NoModule: "" else: ctx.pkgQualifier(id) & name

proc genVar(ctx: var OdinCodegenCtx, e: Expr): string =
  ## A bare name: a checker-stamped call, a payload, a field, an enum tag, or
  ## a plain variable.
  if ctx.res.hasCall(e): return ctx.genOdinExpr(ctx.res.call(e))
  if isInputRef(e, ctx.currentParams): return ctx.genInputPayload()
  if e.name == "self" and ctx.ptrSelf: return "self^"  # member fn: deref
  if ctx.res.isOwnerField(e): return "self." & e.name
  if e.name in ctx.definedVars: return e.name
  # bare enum tag: qualify with its declared owner (Odin has no module-global
  # enum members the way Nim does)
  var owner = ""
  withTagHint(ctx.res.typeFor(e)): owner = ctx.qualifiedTagEnum(e.name)
  if owner != "": return owner & "." & e.name
  # A variant of an INLINE sum (`state: {Red, Green} = Red`) has no owner to
  # qualify with; Odin's implicit selector names it, the target being typed.
  let t = ctx.res.typeFor(e)
  if t != nil and t.kind == tkSum:
    for v in t.variants:
      if v.name == e.name: return "." & e.name
  let foreign = ctx.qualifiedForeignFn(e.name)
  if foreign != "": return foreign
  let co = constOrigin(ctx.module, ctx.realModules, e.name)
  if co != NoModule: return ctx.pkgQualifier(co) & e.name   # R11, A33
  # A type named as a value — the callee of `{value: 250} Small`, a conversion
  # to an imported alias or distinct type — is its module's (M10).
  ctx.importedTypeQualifier(e.name)

proc genOdinPoolOp(ctx: var OdinCodegenCtx, e: Expr): string =
  ## A pool operation: `codegen_common.poolOpProc`, the pool by pointer.
  let origin = declOrigin(ctx.module, ctx.realModules, e.poolRef.refName, {dkPool})
  let pre = ctx.pkgQualifier(origin)   # R11, A36
  var args = @["&" & pre & e.poolRef.refName]
  for a in e.poolOperands: args.add ctx.genOdinExpr(a)
  "rt." & poolOpProc(e.poolOp) & "(" & args.join(", ") & ")"

proc odinSlabPkg(ctx: OdinCodegenCtx, name: string): string =
  ## The package a slab is reached through when another module declares it,
  ## "" for this module's own (R11, A36 — as a pool is).
  ctx.pkgQualifier(declOrigin(ctx.module, ctx.realModules, name, {dkSlab}))

proc odinArenaPkg(ctx: OdinCodegenCtx, name: string): string =
  ## The package an arena is reached through, "" for this module's own.
  ctx.pkgQualifier(declOrigin(ctx.module, ctx.realModules, name, {dkArena}))

proc odinSlab(ctx: var OdinCodegenCtx, name: string): string =
  ## A slab by pointer, as the runtime takes it.
  "&" & ctx.odinSlabPkg(name) & name

proc odinSlabOwns*(ctx: OdinCodegenCtx, d: Decl): seq[string] =
  ## Does a slab's element own storage (rule G)? `@[""]` — the whole value —
  ## when it does, else nothing. Odin has no destructors, so a cell's value
  ## going (`free`, `set`, `reset`) must be dropped, which the slab's own
  ## procs do (genOdinSlab) with the runtime's reflective drop. Asked of the
  ## slab's own module, so its declaration and every use agree.
  let origin = declOrigin(ctx.module, ctx.realModules, d.name, {dkSlab})
  let home = if origin == NoModule: ctx.module else: ctx.realModules[origin]
  if ctx.res.owning(home, d.slabElem): @[""] else: @[]

proc genOdinSlabOp(ctx: var OdinCodegenCtx, e: Expr): string =
  ## A slab operation (slab proposal, section 3). A fixed slab's `new` is its
  ## own proc: it answers `?Ref`, there being no room once every cell holds.
  let d = declAnywhere(ctx.module, ctx.realModules, e.slabRef.refName, dkSlab)
  let fixed = d != nil and d.slabStorage == ssFixed
  let arg = if e.slabArg != nil: ctx.genOdinExpr(e.slabArg) else: ""
  let value = if e.slabValue != nil: ctx.genOdinExpr(e.slabValue) else: ""
  if d != nil and e.slabOp in {soFree, soSet, soReset} and
     ctx.odinSlabOwns(d).len > 0:
    # A value that owns heap goes through the slab's own procs, which delete
    # what it owns first (genOdinSlab).
    let p = ctx.odinSlabPkg(d.name) & d.name & "_"
    if e.slabOp == soFree: return p & "free(" & arg & ")"
    if e.slabOp == soSet: return p & "set(" & arg & ", " & value & ")"
    return p & "reset()"
  let arena = arenaOfSlab(ctx.module, ctx.realModules, d)
  if e.slabOp == soNew and arena != nil and arena.arenaSize > 0:
    # An arena's budget pays for the cell first (tuckArenaNew).
    return "rt.tuckArenaNew(" & ctx.odinSlab(e.slabRef.refName) & ", &" &
           ctx.odinArenaPkg(arena.name) & arena.name & ", " & $d.slabCost &
           ", " & value & ")"
  slabOpCall(e.slabOp, ctx.odinSlab(e.slabRef.refName), arg, value, "rt.",
             if fixed: "tuckSlabNewFixed" else: "tuckSlabNew")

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

proc genIfaceCall(ctx: var OdinCodegenCtx, e: Expr): string =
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

proc boundVariantField(ctx: var OdinCodegenCtx, e: Expr): string =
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
    let (subject, bound) = ctx.unionBinds[i]
    if subject == named or (subject == "" and e.receiver.kind == exkVar):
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
  let sumName = payloadSumTypeName(ctx.module, ctx.res.typeFor(e.receiver))
  if sumName == "": return ""
  let owner = variantOwningField(ctx.module, sumName, e.fieldName)
  if owner == "": return ""
  ctx.genOdinExpr(e.receiver) & ".(" & ctx.importPrefix(sumName) & sumName & "_" & owner &
    ")." & e.fieldName

proc leaseField(ctx: var OdinCodegenCtx, e: Expr): string =
  ## A Lease IS its buffer's address; `.release` is a fence.
  let t = ctx.res.typeFor(e.receiver)
  if e.receiver == nil or t == nil or t.kind != tkNamed or t.name != "Lease": return ""
  if e.fieldName == "release": return "rt.tuckLeaseRelease(" & ctx.genOdinExpr(e.receiver) & ")"
  ctx.genOdinExpr(e.receiver)

proc genFieldAccess(ctx: var OdinCodegenCtx, e: Expr, ind: string): string =
  ## A `.name` access: interface dispatch, an actor singleton's field, a
  ## status test, a resolved call, a sum-variant construction, or a plain read.
  doAssert ctx.res.ifaceCallOf(e).member == "",
    "codegen_odin: an interface call reached the emitter unlowered (lowering_iface)"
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
    return "(" & ctx.genOdinExpr(e.receiver) & ".status == .Ok)"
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

proc genCallResolved(ctx: var OdinCodegenCtx, e: Expr): string =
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

proc genFill(ctx: var OdinCodegenCtx, e: Expr): string =
  ## `[v; N]` (R8): `[N]T{}` is the zeroed storage; any other value is a
  ## range literal, `[N]T{0..<N = v}`.
  let n = ctx.genOdinExpr(e.fillCount)
  let arr = "[" & n & "]" & ctx.odinType(fillElemType(ctx.res, e))
  if isZeroFill(e): arr & "{}"
  else: arr & "{0..<" & n & " = " & ctx.genOdinExpr(e.fillValue) & "}"

proc genList(ctx: var OdinCodegenCtx, e: Expr): string =
  ## `[dynamic]T{a, b}` — the element type SPELLED OUT, not inferred.
  ##
  ## A bare `{a, b}` works where context supplies the type (a struct literal's
  ## field), and nowhere else: `var xs = [1, 2]` emitted `tuck_a := {1, 2}`
  ## and Odin reported "Missing type in compound literal". The checker has
  ## already stamped this node's type, so naming it costs nothing and is
  ## correct in both positions.
  var parts: seq[string]
  for item in e.items: parts.add(ctx.genOdinExpr(item))
  let t = ctx.res.typeFor(e)
  let prefix = if t == nil or (seqElem(t) == nil and not isFixedArray(t)): ""
               else: ctx.odinType(t)
  # A non-empty Seq is built by one allocation of exactly its elements: the
  # compound literal `[dynamic]T{a}` is a make and an append each, and a
  # recursive sum's edge is a one-element Seq built on every node.
  if parts.len > 0 and not ctx.atGlobalScope and t != nil and
     seqElem(t) != nil and not isFixedArray(t):
    return "rt.tuckSeqFrom([" & $parts.len & "]" & ctx.odinType(seqElem(t)) &
           "{" & parts.join(", ") & "})"
  prefix & "{" & parts.join(", ") & "}"

proc movedAssignTarget(ctx: OdinCodegenCtx, t: Expr): string

proc guardConds(ctx: var OdinCodegenCtx, e: Expr, guards: seq[Guard]): string =
  ## The loop's range is in bounds for every access its guards cover.
  let it = e.iterable
  let lo = ctx.genOdinExpr(it.left)
  let hi = "(" & ctx.genOdinExpr(it.right) & (if it.binOp == boRangeIncl: " + 1)" else: ")")
  var conds: seq[string]
  for g in guards:
    let inv = if g.inv == nil: "0" else: ctx.genOdinExpr(g.inv)
    conds.add "(" & lo & " + " & inv & " + " & $g.lo & " >= 0) && (" & hi &
              " + " & inv & " + " & $g.hi & " <= len(" & ctx.genOdinExpr(g.recv) & "))"
  conds.join(" && ")

proc genGuardedFor(ctx: var OdinCodegenCtx, e: Expr, ind, head: string,
                   guards: seq[Guard]): string =
  ## Its accesses are proved in range before the loop: an unchecked copy under
  ## the guard, the original (checked) otherwise (bounds_guard).
  let cond = ctx.guardConds(e, guards)
  let ind2 = ind & "  "
  inc ctx.indent
  ctx.fastLoops.incl e.id
  let fast = ind2 & head & ctx.genIndented(e.body) & "\n" & ind2 & "}"
  ctx.fastLoops.excl e.id
  let slow = ind2 & head & ctx.genIndented(e.body) & "\n" & ind2 & "}"
  dec ctx.indent
  ind & "if " & cond & " {\n" & fast & "\n" & ind & "} else {\n" & slow & "\n" & ind & "}"

proc genFor(ctx: var OdinCodegenCtx, e: Expr, ind: string): string =
  ## Odin's range-for yields the index natively, so `for idx, item in xs:`
  ## needs no counter to maintain.
  ##
  ## An iterable holding a compound literal is parenthesized. In a `for`
  ## header Odin, like Go, reads the literal's `{` as the loop body's start:
  ## `for r in [dynamic]int{1, 2, 3} {` was a syntax error, so `for r in
  ## [1, 2, 3]:` built on Nim and D and not on Odin.
  var iterStr = ctx.genOdinExpr(e.iterable)
  let it = e.iterable
  if it != nil and (it.kind in {exkList, exkFill, exkStruct} or
                    it.kind == exkCall and ctx.res.constructs(it)):
    iterStr = "(" & iterStr & ")"
  let vars = if e.iter != nil and e.iter.kind == pkTuple and e.iter.elems.len == 2:
               genPatternStr(e.iter.elems[1]) & ", " &
                 genPatternStr(e.iter.elems[0])
             else: genPatternStr(e.iter)
  var reserve = ""
  if e.fillTargets.len > 0:     # a counted loop that pushes: room first (#210)
    let n = if it.kind == exkVar: "len(" & ctx.genOdinExpr(it) & ")"
            else: "(" & ctx.genOdinExpr(it.right) & " - " & ctx.genOdinExpr(it.left) &
                  (if it.binOp == boRangeIncl: " + 1)" else: ")")
    for t in e.fillTargets:
      reserve.add ind & "rt.tuckReserve(&" & ctx.movedAssignTarget(t) & ", " & n & ")\n"
  let guards = loopGuards(e)
  if guards.len == 0:
    let bodyStr = ctx.genIndented(e.body)
    return reserve & ind & "for " & vars & " in " & iterStr & " {\n" & bodyStr & "\n" & ind & "}"
  reserve & ctx.genGuardedFor(e, ind, "for " & vars & " in " & iterStr & " {\n", guards)

proc genWhile(ctx: var OdinCodegenCtx, e: Expr, ind: string): string =
  ## `for <cond>:` (and bare `loop:`) — Odin has ONE loop keyword and `while`
  ## is not it: the emitted `while (c)` was "Undeclared name: while.
  ## Suggestion: Did you mean 'for'?". Nim and D both accept `while`, which
  ## is why nothing in the corpus caught it — Tuck's conditional loop had
  ## never been built on Odin.
  ##
  ## A condition-less `loop:` is Odin's bare `for { }`, not `for true { }`.
  let bodyStr = ctx.genIndented(e.whileBody)
  if e.whileCond == nil:
    return ind & "for {\n" & bodyStr & "\n" & ind & "}"
  ind & "for " & ctx.genOdinExpr(e.whileCond) & " {\n" & bodyStr &
    "\n" & ind & "}"

proc odinBinOp(op: BinOp): string =
  ## Odin's `/` follows the operand type (integer operands give integer
  ## division), so both divisions map to `/` here — the DIFFERENCE from Nim,
  ## which needs `div`, is exactly why the Tuck source has to say which one it
  ## means.
  case op
  of boAdd: "+"
  of boSub: "-"
  of boMul: "*"
  of boDivInt, boDivFloat: "/"
  of boMod: "%"
  of boEq: "=="
  of boNeq: "!="
  of boLt: "<"
  of boGt: ">"
  of boLe: "<="
  of boGe: ">="
  of boAnd: "&&"
  of boOr: "||"
  of boXor: "!="          # Odin's `~` is integer-only; on two bools, xor IS !=
  of boRangeIncl: "..="   # Odin spells inclusive ranges ..=
  of boRangeExcl: "..<"

proc seqEquality(ctx: var OdinCodegenCtx, e: Expr): string =
  ## `==` / `!=` on two Seqs of plain elements: Odin cannot compare a dynamic
  ## array, so the runtime does (length, then elements).
  if e.binOp notin {boEq, boNeq}: return ""
  let lt = ctx.res.typeFor(e.left)
  if lt == nil or seqElem(lt) == nil or seqElem(seqElem(lt)) != nil: return ""
  let call = "rt.tuckSeqEq(" & ctx.genOdinExpr(e.left) & ", " &
             ctx.genOdinExpr(e.right) & ")"
  if e.binOp == boEq: call else: "(!" & call & ")"

proc genSatWide(ctx: var OdinCodegenCtx, e: Expr): string =
  ## A stored `[saturating]` chain on its 64-bit intermediate, which itself
  ## saturates, so no step of it can wrap (lowering_saturating).
  if e.kind == exkBinary and e.binOp in {boAdd, boSub, boMul}:
    return "rt.tuckArith(" & ctx.genSatWide(e.left) & ", " &
           ctx.genSatWide(e.right) & ", ." & ovOpName(e.binOp) & ", .Sat, \"i64\")"
  "i64(" & ctx.genOdinExpr(e) & ")"

proc genBinary(ctx: var OdinCodegenCtx, e: Expr): string =
  ## rt.tuckConcat — `concat` was the Beef runtime's name and never existed in
  ## the Odin one (tuckrt/tuck_rt.odin:87), so any string `+` emitted an
  ## undeclared call.
  if isStringConcat(e):
    return "rt.tuckConcat(" & ctx.genOdinExpr(e.left) & ", " &
           ctx.genOdinExpr(e.right) & ")"
  # A payload sum is a union, and Odin refuses to compare one that is not
  # "simply comparable" — which any recursive sum is not, its edges being
  # dynamic arrays. Odin has no operator overloading, so the comparison is a
  # generated PROC (genSumEqProc) and the call site routes to it.
  if e.binOp in {boEq, boNeq}:
    let sumName = payloadSumTypeName(ctx.module, ctx.res.typeFor(e.left))
    if sumName != "":
      let call = sumName & "_eq(" & ctx.genOdinExpr(e.left) & ", " &
                 ctx.genOdinExpr(e.right) & ")"
      return if e.binOp == boEq: call else: "(!" & call & ")"
  let seqEq = ctx.seqEquality(e)
  if seqEq != "": return seqEq
  let satBase = ctx.res.satStoreBase(e)
  if satBase != "":
    # spec 4.1: a chain stored into a `[saturating]` type, clamped once.
    return ctx.odinType(ctx.res.typeFor(e)) & "(rt.tuckSatI(" &
           ctx.odinType(Type(kind: tkNamed, name: satBase)) & ", " &
           ctx.genSatWide(e) & "))"
  if e.binOp in {boAdd, boSub, boMul}:
    let plan = overflowPlan(ctx.module, ctx.realModules, ctx.res.typeFor(e))
    if plan.active:
      return "rt.tuckArith(" & ctx.genOdinExpr(e.left) & ", " &
             ctx.genOdinExpr(e.right) & ", ." & ovOpName(e.binOp) & ", ." &
             plan.policy & ", " & quoteTypeName(plan.base) & ")"
  let rt = ctx.res.typeFor(e)
  if checkedDivision(e, rt):
    let tn = ctx.odinType(rt)
    return "rt." & divHelper(e.binOp) & "(" & tn & "(" & ctx.genOdinExpr(e.left) &
           "), " & tn & "(" & ctx.genOdinExpr(e.right) & "), " &
           quoteTypeName(rt.name) & ")"
  "(" & ctx.genOdinExpr(e.left) & " " & odinBinOp(e.binOp) & " " &
    ctx.genOdinExpr(e.right) & ")"

proc genUnary(ctx: var OdinCodegenCtx, e: Expr): string =
  ## A unary expression: `-` and `!`. A composition entry is a declaration
  ## member, sifted out before emission, so reaching here is a compiler bug.
  let opStr = case e.unaryOp
              of uoNeg: "-"
              of uoNot: "!"
              of uoComposition: raiseAssert "codegen_odin: a `+ Type` " &
                "composition member reached the expression emitter"
  let operand = ctx.genOdinExpr(e.operand)
  # `-i8(128)` overflows the constant before the minus applies; the minimum
  # of a signed type is written `i8(-128)` (#132).
  if e.unaryOp == uoNeg and e.operand.kind == exkLit and e.operand.litKind == lkInt:
    let open = operand.find('(')
    if open > 0 and operand.endsWith(")"):
      return operand[0 .. open] & "-" & operand[open + 1 .. ^1]
  opStr & operand

proc genOdinCast(ctx: var OdinCodegenCtx, e: Expr): string =
  ## `x ~u16` / `x ^u32`: Odin's type conversion, `u16(x)`.
  ctx.odinType(e.castType) & "(" & ctx.genOdinExpr(e.castOperand) & ")"

proc genDroppedResult(ctx: var OdinCodegenCtx, s: Expr, stmtCode, ind: string): string =
  ## continue/exit policy: a dropped result routes to the global handler.
  let tn = ctx.freshName("tuckDrop")
  let site = ctx.res.shortcut(s)
  let handler = unhandledCallee(ctx.res, ctx.module, "rt.")
  let onErr = if ctx.errPolicy == "exit":
                handler & "(" & tn & ".err, \"" & site &
                  "\"); panic(\"unhandled error\")"
              else:
                handler & "(" & tn & ".err, \"" & site & "\")"
  ind & "\t" & tn & " := " & stmtCode & "\n" &
    ind & "\tif " & tn & ".status != .Ok { " & onErr & " }"

proc genRoutedStmt(ctx: var OdinCodegenCtx, s: Expr, stmtCode,
                   ind: string): string =
  ## Route an unanswered error to the global handler.
  ##
  ## Two shapes, because a BINDING is not an expression: capturing
  ## `r := f()` in a temp would emit `tuckDrop1 := r := f()`. A binding
  ## already names its value, so it is tested in place.
  ##
  ## It is also tested for `.Err` and not `!= .Ok`: a binding only reaches
  ## here as the `!?T` case where `if r.ok:` answered ABSENCE and left the
  ## error open, and an absence the author handled must not fire the handler.
  if s.kind != exkAssign or s.target == nil or s.target.kind != exkVar:
    return ctx.genDroppedResult(s, stmtCode, ind)
  let site = ctx.res.shortcut(s)
  let name = s.target.name
  let handler = unhandledCallee(ctx.res, ctx.module, "rt.")
  let onErr = if ctx.errPolicy == "exit":
                handler & "(" & name & ".err, \"" & site &
                  "\"); panic(\"unhandled error\")"
              else:
                handler & "(" & name & ".err, \"" & site & "\")"
  ind & "\t" & stmtCode & "\n" &
    ind & "\tif " & name & ".status == .Err { " & onErr & " }"

proc isTaskArgsBind(ctx: var OdinCodegenCtx, e: Expr): bool =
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

proc genOdinDiscard(ctx: var OdinCodegenCtx, e: Expr): string =
  ## `discard x`: Odin's own value-drop is `_ = x`. A spawned stackless task
  ## (#216) is no value: the spawn already drops what nobody awaits.
  let v = e.discardVal
  if v == nil: return ""
  let code = ctx.genOdinExpr(v)
  if code.startsWith("rt.tuckSlReady("): code else: "_ = " & code

proc genStacklessSpawn(ctx: var OdinCodegenCtx, e: Expr): string =
  ## A task call nobody binds, under stackless: a frame with nowhere for its
  ## result, queued.
  let args = ctx.genCallArgs(e)
  "rt.tuckSlReady(&" & stacklessCtor(ctx.genOdinExpr(e.callee)) & "(nil, nil, nil" &
    (if args.len > 0: ", " & args.join(", ") else: "") & ").tuckHdr)"

proc genOdinTaskArgsBind(ctx: var OdinCodegenCtx, e: Expr, ind: string): string =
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

proc isTaskArgsSpawn(ctx: var OdinCodegenCtx, s: Expr): bool =
  ## `{args} someTask` as a statement: fire and forget, a task that takes real
  ## arguments (the nullary case is genOdinCall's task branch, and the
  ## bound `let r = {args} task` is genOdinTaskArgsBind).
  let task = taskCallee(ctx.res, ctx.module, s)
  task != nil and task.fnParams.len > 0

proc genOdinTaskArgsSpawn(ctx: var OdinCodegenCtx, e: Expr, ind: string): string =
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
    let discards = if task.fnReturnType == nil or
                      (task.fnReturnType.kind == tkNamed and
                       task.fnReturnType.name == "void"): ""
                   else: "_ = "
    ctx.hoisted.add(wrapName & " :: proc() {\n" &
      "\te := (^" & envName & ")(context.user_ptr)\n" &
      "\t" & discards & callName & "(" & argExprs.join(", ") & ")\n" &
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

proc ownsItsLayout(ctx: var OdinCodegenCtx, s: Expr): bool =
  ## Constructs that emit their own indentation and terminator.
  if ctx.isTaskArgsBind(s) or ctx.isTaskArgsSpawn(s): return true
  s.kind in {exkIf, exkFor, exkWhile, exkBlock, exkDefer, exkCritical}

proc genStmt*(ctx: var OdinCodegenCtx, s: Expr, ind: string): string =
  ## One statement of a block, indented unless it lays itself out.
  if ctx.isTaskArgsSpawn(s): return ctx.genOdinTaskArgsSpawn(s, ind & "  ")
  var ownsLayout = s.kind == exkMatch and s.subject != nil
  var code = if ownsLayout: ctx.genMatchStmt(s) else: ctx.genOdinExpr(s)
  if code != "" and ctx.res.shortcut(s) != "":
    code = ctx.genRoutedStmt(s, code, ind)
    ownsLayout = true
  if code == "": return ""
  # Odin has no statement terminator
  if ctx.ownsItsLayout(s) or ownsLayout: code else: ind & "  " & code

proc unreadBinding(stmts: seq[Expr], i: int): string =
  ## The emitted name of a `let`/`var` at `stmts[i]` that no later statement
  ## of the block reads, or "".
  let s = stmts[i]
  if s == nil or s.kind != exkAssign or not s.isDecl or s.target == nil or
     s.target.kind != exkVar: return ""
  let name = s.target.name
  for j in i + 1 ..< stmts.len:
    if stmts[j] == nil: continue
    for n in stmts[j].nodes:
      if n.kind == exkVar and n.name == name: return ""
  name

proc genBlock*(ctx: var OdinCodegenCtx, e: Expr, ind: string): string =
  ## No braces here: Odin's block-owning constructs (proc, if, for) emit their
  ## own `{`, and a bare nested block is rare enough not to need one.
  let saved = ctx.indent
  ctx.indent += 1
  var lines: seq[string]
  for i, s in e.stmts:
    let code = tagTuckLine(ctx.genStmt(s, ind), if s == nil: 0 else: s.span.line)
    if code != "": lines.add(code)
    # A binding nothing after it reads (`let clocks = {tx: 255} spi2`, kept
    # for its call) is "declared but not used" to Odin, which refuses it.
    let unread = unreadBinding(e.stmts, i)
    if unread != "" and code != "":
      lines.add(ind & "  ".repeat(ctx.indent - saved) & "_ = " & unread)
  ctx.indent = saved
  lines.join("\n")

proc recordOwns*(ctx: OdinCodegenCtx, d: Decl): bool =
  ## A plain record of this module with a field that owns storage: it gets a
  ## derived `_drop` (codegen_odin_decl), like a payload sum.
  if d.typeBody == nil or d.typeBody.kind != tkRecord or d.generics.len > 0 or
     d.typeExternHeader != "": return false
  for f in d.typeBody.fields:
    if ctx.res.owning(ctx.module, f.typ): return true

proc payloadSumNamed*(ctx: OdinCodegenCtx, t: Type): bool =
  ## A payload sum, or a record that owns storage, of this module with a
  ## derived `_drop` (codegen_odin_decl): not generic, so its name alone says
  ## which procedure.
  if t == nil or t.kind != tkNamed: return false
  let d = ctx.module.findDecl(dkType, t.name)
  if d == nil or d.typeBody == nil or d.generics.len > 0: return false
  if d.typeBody.kind == tkSum: return sumHasPayload(d.typeBody)
  ctx.recordOwns(d)

proc odinDrop*(ctx: var OdinCodegenCtx, t: Type, path: string,
               deep: bool): string =
  ## What releases the value at `path`: one buffer (`delete`), a procedure
  ## derived from its type when it is a payload sum or a Seq of them (rule G,
  ## read off the type once instead of off Odin's type information on every
  ## drop), else the runtime's walk.
  if not deep: return "delete(" & path & ")"
  if ctx.payloadSumNamed(t): return ctx.odinType(t) & "_drop(" & path & ")"
  let elem = if t == nil: nil else: seqElem(t)
  if elem != nil and ctx.payloadSumNamed(elem):
    # One statement (a block), because a scope-end drop is `defer`red and a
    # `defer` covers exactly one.
    return "{ for &tuckEl in " & path & " { " & ctx.odinType(elem) &
           "_drop(tuckEl) }; delete(" & path & ") }"
  "rt.tuckDrop(" & path & ")"

proc genDrop(ctx: var OdinCodegenCtx, e: Expr): string =
  ## Release what a place owns (ownership_nodes decided which, and where).
  ## The place prints as its path: a local or parameter is never an owner
  ## field or a register, so there is nothing for a lookup to add. A Seq of
  ## plain values is one buffer; anything else is walked (rule G).
  ctx.odinDrop(e.dropType, pathOf(e.dropped), e.dropDeep)

proc genDefer(ctx: var OdinCodegenCtx, e: Expr, ind: string): string =
  ## `defer:` (spec §7.4). Odin has `defer` natively, with the same scope-exit
  ## LIFO order, and its block form takes braces — so the body is emitted as a
  ## brace-delimited block rather than genBlock's braceless run of statements.
  ## A scope-end drop is one statement, and prints on one line.
  if e.deferBody == nil or e.deferBody.kind != exkBlock: return ""
  if e.deferReleases and e.deferBody.stmts.len == 1:
    return ind & "defer " & ctx.genDrop(e.deferBody.stmts[0])
  let body = ctx.genBlock(e.deferBody, ind)
  if body.len == 0: return ""
  ind & "defer {\n" & body & "\n" & ind & "}"

proc genOdinCritical(ctx: var OdinCodegenCtx, e: Expr, ind: string): string =
  ## `critical:` — a braced scope whose `defer` restores the interrupt mask
  ## that enter saved, on every exit (return, break, end of block). Restoring
  ## the saved state rather than unmasking is what makes nesting safe.
  if e.criticalBody == nil: return ""
  let saved = "tuckCs" & $uint32(e.id)
  let inner = ind & "  "
  # A priority ceiling (bare-metal roadmap 2.4), on a board: BASEPRI at the
  # ceiling, as the Nim emitter does there.
  let ceil = if metalBuild and e.id in ctx.res.criticalCeilings:
               "At(" & $ctx.res.criticalCeilings[e.id] & ")" else: "()"
  ind & "{\n" &
    inner & saved & " := rt.tuckCriticalEnter" & ceil & "\n" &
    inner & "defer rt.tuckCriticalExit" & (if ceil == "()": "(" else: "At(") & saved & ")\n" &
    ctx.genBlock(e.criticalBody, ind) & "\n" & ind & "}"

proc genTernary(ctx: var OdinCodegenCtx, e: Expr, condStr: string): string =
  ## R2: a value-position if becomes Odin's ternary. Odin has no
  ## if-expression, so the statement form cannot stand in — it is not legal
  ## where a value is expected.
  "(" & condStr & " ? " & ctx.genUnindented(e.thenBranch) & " : " &
    ctx.genUnindented(e.elseBranch) & ")"

proc genBranch(ctx: var OdinCodegenCtx, branch: Expr, ind: string): string =
  ## A branch body, indented by hand when it is a single statement rather than
  ## a block that indents itself.
  result = ctx.genIndented(branch)
  if branch != nil and branch.kind != exkBlock:
    result = ind & "  " & result

proc genIf(ctx: var OdinCodegenCtx, e: Expr, ind: string): string =
  ## Odin: no parens around the condition, braces mandatory.
  let condStr = ctx.genOdinExpr(e.cond)
  if isValueIf(e): return ctx.genTernary(e, condStr)
  let thenStr = ctx.genBranch(e.thenBranch, ind)
  var elseStr = ""
  if e.elseBranch != nil:
    elseStr = "\n" & ind & "} else {\n" & ctx.genBranch(e.elseBranch, ind)
  ind & "if " & condStr & " {\n" & thenStr & elseStr & "\n" & ind & "}"

proc genOdinAssignTarget(ctx: var OdinCodegenCtx, e: Expr): string =
  ## Emitting an assignment TARGET. A bracket index must address the element
  ## IN PLACE: the read path resolves `xs[i]` to a tuckAt() call, which
  ## returns a COPY, so `xs[i].f = v` assigned into a temporary and the
  ## backend rejected it ("cannot be assigned to") after the checker had
  ## passed it clean. Direct indexing is what every backend spells here, and
  ## it keeps its own bounds check.
  ##
  ## Only the bracket case diverges; anything else defers to the normal
  ## emitter, which knows about field vars, stamped calls and the rest.
  if e == nil: return ""
  if not hasBracketBase(e): return ctx.genOdinExpr(e)
  case e.kind
  of exkBracket:
    ctx.genOdinExpr(e.brReceiver) & "[" &
      ctx.genOdinExpr(e.brArgs[0]) & "]"
  of exkField:
    ctx.genOdinAssignTarget(e.receiver) & "." & e.fieldName
  else: ctx.genOdinExpr(e)

proc movedAssignTarget(ctx: OdinCodegenCtx, t: Expr): string =
  ## The emitted spelling of an assignment target, for the two FAST PATHS
  ## below: the in-place append and the MOVED twin. Both bypass the field
  ## handling in the normal assign path, so both must qualify the target
  ## themselves.
  ##
  ## They did not, and the asymmetry is what made it hard to see: the
  ## right-hand side is built by the ordinary expression emitter, which DOES
  ## add the `self.`, so an actor handler emitted `st = f(self.st, ...)` —
  ## qualified on the right, bare on the left. Rejected here and by D; Nim
  ## was correct only because its backend never takes this path. EV-9.
  if ctx.res.isOwnerField(t): "self." & t.name
  else: pathOf(t)

proc genOdinCopy(ctx: var OdinCodegenCtx, e: Expr): string =
  ## A whole value copied (ownership_write decided where, rule G what).
  ##
  ##   cpSeq     `[dynamic]T` assignment copies the HEADER, so both names
  ##             would view one buffer, where a Tuck `Seq` assignment copies.
  ##   cpStatic  a `str` on the heap, which its new owner frees.
  ##   cpDeep    anything else that owns storage, walked by the runtime.
  ##
  ## No exception for a read through a MOVED twin's parameter — see the D
  ## emitter's note on `genDCopy`.
  let inner = ctx.genOdinExpr(e.copied)
  case e.copyKind
  of cpSeq: "rt.tuckSeqCopy(" & inner & ")"
  of cpStatic: "rt.tuckStrOwned(" & inner & ")"
  of cpDeep: "rt.tuckCopy(" & inner & ")"

proc unionDeclType(ctx: var OdinCodegenCtx, e: Expr): string =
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

proc withAssignValidate(ctx: var OdinCodegenCtx, e: Expr,
                        stmt: string): string =
  ## A field assignment is a mutation site and re-validates, exactly as a `..`
  ## chain step does. One shared decision across the backends, so they cannot
  ## drift on WHICH sites check — see codegen_common.assignInvariantOwner.
  result = stmt
  let owner = assignInvariantOwner(ctx.res, e)
  if owner != "" and ctx.index.hasInvariants(owner):
    result.add("\n" & "  ".repeat(ctx.indent) & "validate_" & owner & "(" &
               ctx.genOdinExpr(e.target.receiver) & ")")

proc genOdinVarDecl(ctx: var OdinCodegenCtx, e: Expr, valStr: string): string =
  ## The first assignment to a name, which DECLARES it.
  ctx.definedVars.incl(e.target.name)
  # A STATED type wins over both `:=` inference and the union-naming case:
  # the author wrote it precisely because the value cannot say what it is.
  let stated = if e.declType != nil: ctx.odinType(e.declType) else: ""
  let ut = if stated != "": stated
           else: ctx.unionDeclType(copiedValue(e.assignVal))
  let decl = if ut == "": e.target.name & " := " & valStr
             else: e.target.name & ": " & ut & " = " & valStr
  # A local the ownership pass frees at scope exit is followed by its
  # `defer` drops, as statements of their own (ownership_nodes). `defer`
  # rather than a free at the last use, because a defer needs no POSITION:
  # Odin runs it on every path out of the block. See EV-20.
  decl

proc dropThenStore(ctx: var OdinCodegenCtx, e: Expr, tgt, valStr: string): string =
  ## `tgt = valStr`, dropping the old value first when the assignment says
  ## so (`dropsOld`): the new value is built, the old one freed, then stored.
  if not e.dropsOld: return tgt & " = " & valStr
  let next = ctx.freshName("tuckNext")
  let ind = "  ".repeat(ctx.indent)
  result = next & " := " & valStr & "\n" & ind
  if e.dropsOldDeep:
    return result & ctx.odinDrop(ctx.res.typeFor(e.target), tgt, true) & "\n" &
           ind & tgt & " = " & next
  # A record owns its Seq fields, so dropping one drops each of them.
  let fields = seqFieldNames(ctx.res, ctx.module, ctx.res.typeFor(e.target))
  if fields.len == 0: result.add "delete(" & tgt & ")\n" & ind
  for f in fields: result.add "delete(" & tgt & "." & f & ")\n" & ind
  result.add tgt & " = " & next

proc genThreadedAssign(ctx: var OdinCodegenCtx, e, threaded: Expr): string =
  ## `x = f(x)` calling the MOVED twin, with no fix-up copies after it.
  let base = ctx.genOdinExpr(threaded.callee)
  # A DECLARATION introduces the name, so Odin wants `:=`; a reassignment
  # wants `=`. selfThreadedCall accepts both shapes now, and this is the
  # only place the difference shows.
  let isNew = e.isDecl and e.target.name notin ctx.definedVars and
              not ctx.res.isOwnerField(e.target)
  if isNew: ctx.definedVars.incl(e.target.name)
  let call = movedName(base) & "(" & ctx.genCallArgs(threaded).join(", ") & ")"
  if isNew: ctx.movedAssignTarget(e.target) & " := " & call
  else: ctx.dropThenStore(e, ctx.movedAssignTarget(e.target), call)

proc genReassign(ctx: var OdinCodegenCtx, e: Expr, valStr: string): string =
  ## An assignment to something that already exists.
  if e.target.kind == exkField and e.target.receiver != nil and
     e.target.receiver.kind == exkRegisterRef:
    let prefix = registerAccessorPrefix(ctx.module, e.target.receiver.refName,
                                        e.target.fieldName)
    if prefix != "":
      return ctx.pkgQualifier(registerAccessorOrigin(ctx.module,
               e.target.receiver.refName, e.target.fieldName)) & prefix &
             "_set(" & valStr & ")"
  let tgt = ctx.genOdinAssignTarget(e.target)
  # THE OLD VALUE DIES HERE. A `defer` cannot reach this: it fires once, and
  # a loop abandons one buffer per iteration. Step 5 of the ownership pass.
  #
  # AFTER THE NEW VALUE IS BUILT, not before: `xs = {k: xs[0]} f` reads the
  # old value to make the new one, and freeing first handed it freed memory
  # (57 where Nim and D compute 8). The new value is fresh — step 5 only
  # fires when every value assigned is — so freeing the old one once it
  # exists can never free the new one.
  ctx.withAssignValidate(e, ctx.dropThenStore(e, tgt, valStr))

proc genAppend(ctx: var OdinCodegenCtx, e: Expr): string =
  ## `xs += v` — an append assigned back over its own argument, grown in place
  ## by Odin's amortised `append`. ownership_nodes made the decision; this
  ## prints it. Odin's strings do not grow: `s += t` is a concatenation that
  ## frees the old bytes when the body owns them (`appendFreesOld`), and
  ## leaves them otherwise (an actor's field may hold a static literal).
  let target = ctx.movedAssignTarget(e.appendTarget)
  let value = ctx.genOdinExpr(e.appendValue)
  if e.appendsElement and e.appendFilled:   # room reserved before the loop
    "rt.tuckPushFilled(&" & target & ", " & value & ")"
  elif e.appendsElement: "append(&" & target & ", " & value & ")"
  elif e.appendFreesOld: "rt.tuckStrAppend(&" & target & ", " & value & ")"
  else: target & " = rt.tuckConcat(" & target & ", " & value & ")"

proc genAssign(ctx: var OdinCodegenCtx, e: Expr): string =
  ## First assignment to a name DECLARES it (`:=`); later ones assign (`=`).
  if ctx.isTaskArgsBind(e):
    return ctx.genOdinTaskArgsBind(e, "  ".repeat(ctx.indent))
  # Same fact one level up: a threaded-container call assigned back over its
  # own argument calls the MOVED twin, and needs no fix-up copies after it.
  let threaded = threadedCall(e)
  if threaded != nil: return ctx.genThreadedAssign(e, threaded)
  let valStr = ctx.genOdinExpr(e.assignVal)
  if e.target.kind == exkVar and e.target.name notin ctx.definedVars and
     not ctx.res.isOwnerField(e.target):
    return ctx.genOdinVarDecl(e, valStr)
  ctx.genReassign(e, valStr)

proc frameReturn*(ctx: OdinCodegenCtx, ret: string): string =
  ## In a stackless stage (#216) a `return [v]` finishes the FRAME: the
  ## value goes to its slot or destination and the stage returns the hop.
  if ctx.frameVar == "" or not ret.startsWith("return"): return ret
  let v = ret["return".len .. ^1].strip
  "return " & ctx.frameRet & "(" & ctx.frameVar & (if v.len > 0: ", " & v else: "") & ")"

proc genReturnStmt(ctx: var OdinCodegenCtx, e: Expr): string =
  ## `return err X` is the raise, not a wrapped return value.
  if e.returnVal != nil and e.returnVal.kind == exkRaise:
    ctx.genOdinExpr(e.returnVal)
  else:
    ctx.frameReturn(ctx.genOdinReturn(e))

proc genSend(ctx: var OdinCodegenCtx, e: Expr): string =
  ## `Actor send handler {payload}` — enqueue an envelope on the singleton's
  ## mailbox, then wake the actor. A full ring drops (spec §9.1). The send
  ## helper genActor emitted takes the payload fields positionally after the
  ## actor pointer, in handler-param order.
  var sendArgs: seq[string]
  if e.sendPayload != nil and e.sendPayload.kind == exkStruct:
    for f in e.sendPayload.fields:
      sendArgs.add(ctx.genOdinExpr(f.value))
  let sep = if sendArgs.len > 0: ", " else: ""
  let pre = ctx.odinActorPkg(e.sendActor)
  pre & "send" & e.sendHandler.capitalize() & "_" & e.sendActor & "(&" & pre &
    actorSingletonName(e.sendActor) & sep & sendArgs.join(", ") & ")"

proc odinSelectTimeoutMs(ctx: var OdinCodegenCtx, arm: SelectArm): string =
  ## The `timeout` arm's deadline as a plain int of milliseconds. Mirrors
  ## the Nim backend's selectTimeoutMs exactly: `timeout {5.ms}` passes a
  ## duration payload that unwraps to its single field; a bare `timeout 30`
  ## is already an int literal and passes through.
  let ms = ctx.genOdinExpr(soleFieldValue(arm.arg))
  if arm.arg != nil and arm.arg.kind == exkLit: ms
  else: "int(" & ms & ")"

proc genOdinSelect(ctx: var OdinCodegenCtx, e: Expr, ind: string): string =
  ## Task `on select` (spec §9.3): a `read <fd>` arm racing a `timeout <ms>`
  ## arm via rt.tuckAwaitReadOrTimeout — true means the fd won (run the read
  ## body), false means the deadline won. Mirrors the Nim backend's
  ## genExprSelect; the actor form of `on select` (message arms, no timing)
  ## is a SEPARATE construct lowered at the actor DECLARATION, not here —
  ## this arm only ever sees the task's read/timeout race.
  ##
  ## The checker's failIfUnlowerableArm already refuses any arm shape but
  ## these two before this is reached, so the fallback below is unreachable
  ## for a checked program and stays only as a visible marker.
  var readArm, timeoutArm: ptr SelectArm = nil
  for arm in e.selArms.mitems:
    case arm.sourceKind
    of sskRead: readArm = addr arm
    of sskTimeout: timeoutArm = addr arm
    of sskTimeoutTyped, sskOther: discard
  # One arm is a plain await, not a race — see codegen.nim's genSelect for
  # why this is its own case rather than the marker below (issue #56).
  # SEQUENTIAL, not nested — see codegen.nim's genSelect.
  if readArm != nil and timeoutArm == nil:
    return "rt.tuckAwaitRead(" & ctx.genOdinExpr(readArm.arg) & ")\n" &
           ind & ctx.genOdinExpr(readArm.body)
  if timeoutArm != nil and readArm == nil:
    return "rt.tuckSleep(" & ctx.odinSelectTimeoutMs(timeoutArm[]) & ")\n" &
           ind & ctx.genOdinExpr(timeoutArm.body)
  if readArm == nil or timeoutArm == nil:
    return ind & "// select: no lowerable arm (checker should have refused)"
  let fd = ctx.genOdinExpr(readArm.arg)
  let ms = ctx.odinSelectTimeoutMs(timeoutArm[])
  let readBody = ctx.genBranch(readArm.body, ind)
  let toBody = ctx.genBranch(timeoutArm.body, ind)
  "if rt.tuckAwaitReadOrTimeout(" & fd & ", " & ms & ") {\n" & readBody &
    "\n" & ind & "} else {\n" & toBody & "\n" & ind & "}"

proc genOrdinal(ctx: var OdinCodegenCtx, e: Expr): string =
  ## An enum converts to its ordinal with `int(x)`; a bool does not convert
  ## at all in Odin, so it is a ternary.
  let t = ctx.res.typeFor(e.ordinalOf)
  let v = ctx.genOdinExpr(e.ordinalOf)
  if t != nil and t.kind == tkNamed and t.name == "bool": "(" & v & " ? 1 : 0)"
  else: "int(" & v & ")"

proc genOdinExpr*(ctx: var OdinCodegenCtx, e: Expr): string =
  ## The Odin backend's expression dispatch. An interface wrap is handled
  ## before the kind; every ExprKind has an arm, so a new kind fails to compile
  ## here until Odin handles it.
  if e == nil: return ""
  let ind = "  ".repeat(ctx.indent)
  let w = ctx.res.wrapOf(e)
  if w.objName != "" and e.kind in {exkVar, exkCall, exkIfacePayload}:
    return ctx.genInterfaceWrap(e, w)
  case e.kind
  of exkLit: ctx.genLit(e)
  of exkVar: ctx.genVar(e)
  of exkActorRef, exkRegisterRef, exkBufferRef, exkRegistryRef, exkPoolRef, exkSlabRef, exkArenaRef,
     exkMixinRef:
    e.refName
  of exkLatestIs:
    # The slot is a value, zeroed until the first raise, hence the flag.
    let reg = e.latestReg.refName
    let pre = ctx.pkgQualifier(declOrigin(ctx.module, ctx.realModules, reg,
                                          {dkRegistry}))
    "(" & pre & latestRaisedName(reg) & " && " & pre & "latest" & reg & "." &
      TagField & " == ." & e.latestEvent & ")"
  of exkField: ctx.genFieldAccess(e, ind)
  of exkQualified: genQualified(ctx, e)
  of exkCall: ctx.genOdinCall(e)
  of exkCombinator: ctx.genOdinCombinator(e)
  of exkStruct: ctx.genStructLit(e)
  of exkList: ctx.genList(e)
  of exkFill: ctx.genFill(e)
  of exkBracket, exkBracketAssign: ctx.genCallResolved(e)
  of exkFor: ctx.genFor(e, ind)
  of exkWhile: ctx.genWhile(e, ind)
  of exkBreak: ctx.frameJumps.getOrDefault(cast[pointer](e), "break")
  of exkContinue: ctx.frameJumps.getOrDefault(cast[pointer](e), "continue")
  of exkBinary: ctx.genBinary(e)
  of exkUnary: ctx.genUnary(e)
  of exkCast: ctx.genOdinCast(e)
  of exkBlock: ctx.genBlock(e, ind)
  of exkIf: ctx.genIf(e, ind)
  of exkAssign: ctx.genAssign(e)
  of exkAppend: ctx.genAppend(e)
  of exkCopy: ctx.genOdinCopy(e)
  of exkDrop: ctx.genDrop(e)
  # The place is empty after a move (rule M): its drop frees nothing.
  of exkReset: ctx.genOdinAssignTarget(e.resetPlace) & " = {}"
  of exkMatch: (if e.subject != nil: ctx.genMatchExpr(e) else: "")
  of exkReturn: ctx.genReturnStmt(e)
  of exkRaise: ctx.frameReturn(ctx.genRaise(e))
  of exkDiscard:
    # Odin has no `discard` keyword; `_ = expr` is its own native value-drop
    # (same construct Go uses). A bare `discard` has nothing to drop, so it
    # emits nothing — genStmt already skips an empty statement cleanly.
    ctx.genOdinDiscard(e)
  of exkTripleDot: ""   # `...` outside a fn body: a no-op statement
  of exkEnter:          # a protocol state move: the run-time shadow follows it
    if e.partSlot == 0: ""
    else: "rt.tuckPartEnter(" & $(e.partSlot - 1) & ", " & $e.stateCode & ")"
  of exkShareRef: "(^" & e.shareType & ")(&rt.tuckShares[" & $e.shareSlot & "])^"   # plain types keep their names
  of exkRestart: ""                 # lowered before checking (system_super)
  of exkHandover: "rt.tuckHandover()"   # a barrier: the other side sees every write
  of exkStateIs: "rt.tuckPartIs(" & $max(e.partSlot - 1, 0) & ", " & $e.stateCode & ")"
  of exkChain:
    raiseAssert "codegen_odin: a `..` chain reached the emitter; " &
      "lowering_chains rewrites every one into statements"
  of exkSend: ctx.genSend(e)
  of exkSelect: ctx.genOdinSelect(e, ind)
  of exkCritical: ctx.genOdinCritical(e, ind)
  of exkDefer: ctx.genDefer(e, ind)
  of exkFinish:
    "rt.finishResource(&" & resourceTableName(e.finishKind) & ", " &
      ctx.genOdinExpr(e.finishHandle) & ")"
  of exkAcquire:
    "rt.acquireResource(&" & resourceTableName(e.acquireKind) & ", i64(" &
      ctx.genOdinExpr(e.acquireRef) & "), " & escape(acquireSite(e, ctx.moduleName)) & ")"
  of exkImport: ""  # imports are declarations, never expression position
  of exkOrdinal: ctx.genOrdinal(e)
  of exkIfaceCall: ctx.genIfaceCall(e)
  of exkIfaceIs:
    # `| Flac f ->`'s test: the interface value's tag (lowering_iface).
    "(" & ctx.genOdinExpr(e.tagSubject) & ".tag == ." & e.tagIface & "_is_" &
      e.tagObject & ")"
  of exkIfacePayload:
    ctx.genOdinExpr(e.tagSubject) & "." & e.tagObject & "Val"
  of exkWrapOk:
    # A plain value into a `?T` place (lowering_optional). Typed, so an
    # untyped literal takes T rather than `int`.
    "rt.TuckResult(" & ctx.odinType(e.optInner) & "){status = .Ok, value = " &
      ctx.genOdinExpr(e.optValue) & "}"
  of exkAbsent: "rt.tnone(" & ctx.odinType(e.optInner) & ")"
  of exkPoolOp: ctx.genOdinPoolOp(e)
  of exkSlabOp: ctx.genOdinSlabOp(e)
  of exkArenaReset:
    ctx.odinArenaPkg(e.arenaRef.refName) & arenaResetProc(e.arenaRef.refName) & "()"
  of exkSlabCell:
    # The value in the cell a reference names (lowering_slab), checked.
    slabCellValue(ctx.odinSlab(e.cellSlab.refName), ctx.genOdinExpr(e.cellRef), "rt.")
  of exkValidate:
    "validate_" & ctx.res.typeFor(e.validated).name & "(" &
      ctx.genOdinExpr(e.validated) & ")"

# Declaration codegen (genOdinDecl and everything it dispatches to --
# fn/object/actor/registry/register/mixin/err-handler) now
# lives in codegen_odin_decl.nim, imported above; a module's whole emission
# lives in codegen_odin_emit.nim.
