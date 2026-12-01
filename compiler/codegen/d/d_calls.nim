# compiler/codegen/d/d_calls.nim
#
# Calls and construction: struct literals and record constructors, sum
# variant constructors, combinators (renderShape), callee resolution, runtime
# calls by pointer or by value, primitive conversions, actor members, spawns,
# template calls, interface wrapping and dispatch, field access, and the
# declared type a value constructs.

import std/[strutils, sets, tables, options]
import ../../[ast, resolution, ast_query, twin_calls, codegen_common, record_shape, decl_index, lowering, concurrency]
import ./d_ctx
import ./d_literals

proc recCtorFromLiteralD*(ctx: var DCodegenCtx, declFields: seq[FieldDef],
                         litFields: seq[FieldInit]): string =
  ## Named-argument struct literal — D's native `T(a: 1, b: 2)` (2.103+).
  ## A field the literal omits stays .init, same zero-value story as Odin.
  ## Narrow numeric fields cast explicitly: D's implicit conversions stop at
  ## VRP over literals, and a long variable into a short field is an error.
  let structName = ctx.recStructNameD(declFields)
  var parts: seq[string]
  for fd in declFields:
    for f in litFields:
      if f.name == fd.name:
        let fieldD = ctx.dType(fd.typ)
        let ex = ctx.genDExpr(f.value)
        # Decided on the TUCK type, not by the first letter of the D spelling
        # (which also caught `ubyte*`, the FFI `Buf`).
        let t = fd.typ
        if t != nil and t.kind == tkNamed and t.name in dNarrowNames:
          parts.add(fd.name & ": cast(" & fieldD & ")(" & ex & ")")
        else:
          parts.add(fd.name & ": " & ex)
        break
  structName & "(" & parts.join(", ") & ")"

proc genDStructLit*(ctx: var DCodegenCtx, e: Expr): string =
  ## A struct literal outside call/return payload positions: land it on the
  ## checker-stamped record shape, or hoist one inferred from the literal.
  var declFields: seq[FieldDef]
  if ctx.res.typeFor(e) != nil:
    declFields = getFieldsForType(ctx.res, ctx.module, ctx.res.typeFor(e))
  var allKnown = declFields.len > 0
  for f in declFields:
    if hasMissingType(f.typ): allKnown = false
  if allKnown:
    return ctx.recCtorFromLiteralD(declFields, e.fields)
  var inferred: seq[FieldDef]
  for f in e.fields:
    var ft = inferLitType(f.value)
    if ft == nil:
      return dUnsupported("struct literal with an uninferable field '" &
                          f.name & "'")
    inferred.add(FieldDef(name: f.name, typ: ft, span: e.span))
  ctx.recCtorFromLiteralD(inferred, e.fields)

proc genDCallArgs*(ctx: var DCodegenCtx, e: Expr): seq[string] =
  ## A call's arguments: a payload's as call_args.payloadArgs orders them,
  ## printed; anything else as written.
  let args = if e.isPayloadCall:
               payloadArgs(ctx.res, ctx.module, e)
             else: e.args
  for a in args: result.add(ctx.genDExpr(a))

proc explodeRecordArgD(ctx: var DCodegenCtx, e: Expr,
                       calleeStr: string): string =
  ## codegen_common.recordArgFields, printed: `f(p.a, p.b)`, or "" when the
  ## call is not a record variable standing for its payload.
  let fields = recordArgFields(ctx.res, ctx.module, e)
  if fields.isNone: return ""
  let recv = ctx.genDExpr(e.args[0])
  var parts: seq[string]
  for f in fields.get: parts.add(recv & "." & f)
  calleeStr & "(" & parts.join(", ") & ")"

proc genDRecordCtor(ctx: var DCodegenCtx, e: Expr): string =
  ## `{fields} TypeName` — a named-argument struct literal of the DECLARED
  ## type. A production site: an invariant-carrying value validates before
  ## it flows on (spec 4.7).
  var parts: seq[string]
  for f in e.args[0].fields:
    parts.add(f.name & ": " & ctx.genDExpr(f.value))
  # A GENERIC type is a D template, so the construction names the
  # instantiation: `Pair!(string, long)(...)`. The arguments come from the
  # type the checker stamped on this very call — D cannot infer them from a
  # named-argument literal.
  var name = ctx.importedTypeQualifierD(e.callee.name)
  if ctx.declaredGenericD(e.callee.name):
    let t = ctx.res.typeFor(e)
    if t != nil and t.kind == tkApp:
      let inst = ctx.dDeclType(t)
      if inst != "": name = inst
  let ctor = name & "(" & parts.join(", ") & ")"
  if ctx.index.hasInvariants(e.callee.name):
    return ctx.validatorNameD(e.callee.name) & "(" & ctor & ")"
  ctor

proc renderShape(ctx: var DCodegenCtx, s: RecordShape): string =
  ## The four record combinators share one emitter; what each PRODUCES is
  ## decided in record_shape.nim. D's part is only its own syntax: a struct
  ## literal takes `name: value`, and a structural shape lands on a hoisted
  ## struct rather than an anonymous tuple.
  ##
  ## ponytail: exkVar receivers only, matching the Odin backend — a non-var
  ## receiver declines and the call proceeds as a plain one.
  if s.ctor == ckPassThrough: return ""
  for r in s.receivers:
    if r.kind != exkVar or ctx.res.typeFor(r) == nil: return ""
  var parts: seq[string]
  for f in s.fields:
    let value = case f.src
                of vsExpr: ctx.genDExpr(f.value)
                of vsProject: ctx.genDExpr(f.fromExpr) & "." & f.fromField
    parts.add(f.name & ": " & value)
  if parts.len == 0: return ""
  if s.ctor == ckStructural:
    return ctx.recStructNameD(s.declFields) & "(" & parts.join(", ") & ")"
  let ctor = s.typeName & "(" & parts.join(", ") & ")"
  # a rebuilt record is a production site too: its invariants must hold
  if s.invariantsOwed: return ctx.validatorNameD(s.typeName) & "(" & ctor & ")"
  ctor

proc isRecordConstructionD(ctx: DCodegenCtx, e: Expr): bool =
  ## isRecordConstruction, answered through the index rather than a scan.
  e != nil and e.kind == exkCall and e.args.len == 1 and
    e.args[0].kind == exkStruct and
    e.callee != nil and e.callee.kind == exkVar and
    ctx.index.isRecordType(e.callee.name)

proc genDSaturatingCtor(ctx: var DCodegenCtx, satT: Type,
                        calleeStr, arg: string): string =
  ## spec 4.1: constructing a `[saturating]` type CLAMPS instead of
  ## wrapping. The guard runs on a wider intermediate, so the value is
  ## tested against the type's real bounds rather than after it has already
  ## wrapped — mirrors both other backends.
  let satBase = ctx.dType(satT)
  let unsigned = satBase.startsWith("u")
  let widen = if unsigned: "ulong" else: "long"
  let satFn = if unsigned: "rt.tuckSat" else: "rt.tuckSatI"
  calleeStr & "(" & satFn & "!(" & satBase & ")(cast(" & widen & ")(" &
    arg & ")))"

proc asParenBuiltinD(ctx: var DCodegenCtx, e: Expr, calleeStr: string): string =
  ## `sizeof`/`alignof`/`offsetof` parse as ordinary calls
  ## (parser_expr.ParenBuiltins), the identical call syntax as C and as
  ## Tuck's own source — which is also valid Nim, so that backend's
  ## emission is right by coincidence. D spells the first two as a POSTFIX
  ## property (`T.sizeof`), not a call; Odin's own real spelling
  ## (`size_of(T)`) differs too, unfixed there for the same reason — no
  ## example has reached the line yet. `offsetof` has no example to verify
  ## against and no clean 1:1 postfix form for an arbitrary field, so it
  ## stays unsupported rather than guessed. "" when `calleeStr` names none
  ## of these, so the caller falls through to a plain call.
  if calleeStr in ["sizeof", "alignof"] and e.args.len == 1:
    return ctx.genDExpr(e.args[0]) & "." & calleeStr
  if calleeStr == "offsetof":
    return dUnsupported("offsetof (no D translation verified yet)")
  ""

proc genDCombinator*(ctx: var DCodegenCtx, e: Expr): string =
  ## A record combinator (`bake`/`with`/`alias`/`merge`), rendered from the
  ## shape `record_shape` decides for it.
  ctx.renderShape(shapeOf(ctx.module, ctx.res, e))

proc asCombinatorCallD(ctx: var DCodegenCtx, e: Expr,
                       calleeStr: string): string =
  ## The compile-time combinators; any that declines returns "" and the call
  ## proceeds as a plain one. Same order as the Odin backend.
  let builtin = ctx.asParenBuiltinD(e, calleeStr)
  if builtin != "": return builtin
  if ctx.isRecordConstructionD(e): return ctx.genDRecordCtor(e)
  return ctx.explodeRecordArgD(e, calleeStr)

proc resolveDCallee*(ctx: var DCodegenCtx, e: Expr): string =
  ## A bare-name callee (exkVar) resolves like an unqualified exkQualified:
  ## local declarations win, then the imports. (The Nim backend leans on
  ## Nim's own resolution here and needs no such step.)
  if e.callee != nil and e.callee.kind == exkVar:
    let owner = ctx.importDeclaring(e.callee.name)
    if owner != NoModule: return ctx.pkgQualifierD(owner) & e.callee.name
    # A conversion to an imported alias or distinct type (`{value: 250}
    # Small`) names the type in its module (M10).
    if e.callee.name notin ctx.providerParams and
       moduleDeclaringType(ctx.module, e.callee.name) != NoModule:
      return ctx.importedTypeQualifierD(e.callee.name)
  # A fn reference in CALLEE position is not a value: `&f` is how D spells
  # taking its address, and `&f(x)` parses as taking the address of the
  # RESULT — "cannot take address of expression because it is not an
  # lvalue". `:twice .invoke {n: 21}` resolves to a call whose callee IS the
  # reference, so the `&` has to come off here.
  if e.callee != nil and e.callee.kind == exkQualified and
     ctx.isFnRefD(e.callee):
    return ctx.genDQualified(e.callee)
  ctx.genDExpr(e.callee)

proc dSumVariantCtor(ctx: var DCodegenCtx, typeName, variantName: string,
                     payload: Expr): string =
  ## `{payload} Type.Variant` — a tagged construction, not a call. A
  ## payload-FREE sum is a plain D enum, where `Type.Variant` is already
  ## valid, so this returns "" and the caller falls through.
  let found = payloadSumVariant(ctx.module, typeName, variantName)
  if found.isNone: return ""
  let v = found.get
  # In the declaring module's package when the sum is imported (A91).
  let q = ctx.importPrefixD(typeName) & typeName
  if v.fields.len == 0 or payload == nil:
    return q & "(" & q & "Kind." & variantName & ")"
  var parts: seq[string]
  for f in v.fields:
    for pf in payload.fields:
      if pf[0] == f.name:
        parts.add(f.name & ": " & ctx.genDExpr(pf[1]))
        break
  # A tagged struct is built by NAMING the discriminant and the variant's own
  # union member. Positionally, the second argument binds to the union's FIRST
  # member whatever variant this is, so `Shape.Rect` built a `Shape_Circle`
  # slot and dmd rejected it — every payload variant after the first was
  # unbuildable on this backend. The union is anonymous, so its members are
  # members of the struct and a named literal reaches them.
  q & "(kind: " & q & "Kind." & variantName & ", " &
    sumPayloadField(variantName) & ": " &
    q & "_" & variantName & "(" & parts.join(", ") & "))"

proc asDSumVariantCall(ctx: var DCodegenCtx, e: Expr): string =
  ## `{payload} Sum.Variant` as a D tagged-struct construction, or "" when the
  ## call is not a variant construction.
  if e.callee == nil or e.callee.kind != exkField or
     e.callee.receiver == nil or e.callee.receiver.kind != exkVar: return ""
  let payload = if e.args.len == 1 and e.args[0].kind == exkStruct: e.args[0]
                else: nil
  ctx.dSumVariantCtor(e.callee.receiver.name, e.callee.fieldName, payload)

const RtByPointer = ["alloc", "reset", "enqueue",
                     "dequeue", "hasRoom", "initMailbox", "tuckArraySetAt"]
  ## Runtime intrinsics that MUTATE their receiver, so it goes in by
  ## reference. D takes `ref`, so the call site passes the value as-is —
  ## unlike Odin, which needs an explicit `&`.

const RtByValue = ["at", "setAt", "tuckAt", "tuckSetAt", "tuckArrayAt",
                   "toStr", "tuckConcat", "errCode", "push", "joinStr",
                   "fromBytes", "bitAnd", "bitOr", "bitXor", "bitNot",
                   "shiftLeft", "shiftRight",
                   "tuckSat", "tuckSatI", "tuckReportUnhandled"]
  ## Runtime intrinsics taking their arguments as-is. Both lists qualify
  ## explicitly: D has no cross-module scope merge, so `rt.` is required.

proc genDRtCall(calleeStr: string, args: seq[string]): string =
  ## A runtime intrinsic, or "" when the name is not one.
  if calleeStr in RtByPointer or calleeStr in RtByValue:
    return "rt." & calleeStr & "(" & args.join(", ") & ")"
  ""

proc taskRetTypeD*(ctx: var DCodegenCtx, task: Decl): string =
  ## The D type a task hands back, for the result slot.
  if task != nil: ctx.dType(task.fnReturnType) else: "void"

proc asDPrimConversion(ctx: var DCodegenCtx, e: Expr,
                       calleeStr: string): string =
  ## `{value: n} u64` — a PRIMITIVE conversion. It names a Tuck type, and D's
  ## name for it is a different word: `u64(n)` reached dmd as an undefined
  ## identifier because D spells it `ulong`. The same table dType uses answers
  ## it. Odin needed no equivalent: its own primitive names ARE Tuck's.
  let prim = dPrimName(calleeStr)
  if prim == "" or prim == calleeStr: return ""
  let arg = ctx.genDCallArgs(e).join(", ")
  # NARROWING needs a cast, not a type constructor: `ubyte(x)` where x is a
  # ulong is "cannot implicitly convert expression of type ulong to ubyte" —
  # D's `T(x)` only performs the conversions it would do implicitly. Tuck's
  # conversion call is explicit BY CONSTRUCTION (the author wrote the type
  # name), so `cast` is what it means. Numeric and bool only: `str` is in the
  # same table but converting to it is `toStr`, never a reinterpretation.
  if prim in DCastablePrims:
    return "cast(" & prim & ")(" & arg & ")"
  prim & "(" & arg & ")"

proc dActorPkg*(ctx: DCodegenCtx, actor: string): string =
  ## "<alias>." when another module declares the actor, else "" (R11, A32 —
  ## as a pool is qualified). Its singleton, slot and send helpers are that
  ## module's.
  ctx.pkgQualifierD(actorOrigin(ctx.module, ctx.realModules, actor))

proc genDActorMember(ctx: var DCodegenCtx, e: Expr): string =
  ## `Actor.waitUntil {pred: :p}` -> `rt.tuckWaitOn(<Actor>Slot, p)`, and
  ## `pingUs` / `alive` likewise (ActorMembers). The checker rewrote the member
  ## call into `member(<actorRef>, arg)`, so the actor is still named in arg 0.
  ## Twin of the Nim and Odin versions.
  let rt = actorMemberRt(e)
  if rt == "": return ""
  # No `&` here: a `:fnRef` already emits D's address-of, and adding one gave
  # `&&tuck_done`.
  "rt." & rt & "(" & ctx.dActorPkg(e.args[0].refName) &
    actorSlotName(e.args[0].refName) & ", " & ctx.genDExpr(e.args[1]) & ")"

proc dMemberCallee(ctx: DCodegenCtx, e: Expr): string =
  ## `memberCallee`, qualified with its module when the receiver's object is
  ## imported (R11, A25); "" when `e` is not a member call.
  let member = memberCallee(ctx.res, ctx.module, e)
  if member == "": return ""
  ctx.pkgQualifierD(memberCalleeModule(ctx.res, ctx.module, e)) & member

proc genDActorCall(ctx: var DCodegenCtx, e: Expr): string =
  ## The two actor-shaped calls, or "": `Actor.waitOn`, and a call to the
  ## actor's own member fn (A24), where `self` is already the `ref` the
  ## dispatch holds.
  let waitOn = ctx.genDActorMember(e)
  if waitOn != "": return waitOn
  let actorMember = actorMemberCallee(ctx.res, e)
  if actorMember != "":
    return actorMember & "(" & (@["self"] & ctx.genDCallArgs(e)).join(", ") & ")"

proc stacklessCtorD*(calleeStr: string): string =
  ## `mod.task` -> `mod.TuckNewˑtask`: the frame constructor (#216).
  let dot = calleeStr.rfind('.')
  if dot < 0: "TuckNewˑ" & calleeStr else: calleeStr[0 .. dot] & "TuckNewˑ" & calleeStr[dot + 1 .. ^1]

proc genDSpawn(ctx: var DCodegenCtx, e: Expr, task: string): string =
  ## Fire-and-forget: the arguments are evaluated here and handed to the job
  ## (a closure over them would read them after their owner dropped them).
  ## Under stackless, a frame with nowhere for its result, queued.
  let args = ctx.genDCallArgs(e)
  if concurrencyMode == cmStackless:
    return "rt.tuckSlReady(&" & stacklessCtorD(task) & "(null, null, null" &
           (if args.len > 0: ", " & args.join(", ") else: "") & ").tuckHdr)"
  "rt.tuckSpawnJob(&" & task &
    (if args.len > 0: ", " & args.join(", ") else: "") & ")"

proc dProviderArgs(ctx: var DCodegenCtx, e: Expr): seq[string] =
  ## The providers a bounded fn is handed (A34): for each requirement its own
  ## module cannot name, the fn of that name whose `self` is the argument's
  ## type, found here or in another module, qualified by its module's alias.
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
      result.add(ctx.pkgQualifierD(modName) & name)
    elif need.req in ctx.providerParams:
      result.add(need.req)   # a bounded fn handing its own provider on

proc templateCall(ctx: var DCodegenCtx, e: Expr, calleeStr: string,
                  args: seq[string]): string =
  ## A call that needs its template arguments spelled out, "" otherwise: a type
  ## param no parameter mentions (the checker recorded it, recordCallTypeArgs),
  ## or providers the bounded fn is handed as `alias` parameters, which D cannot
  ## deduce — then every type parameter is read off the argument it names.
  var parts: seq[string]
  for t in ctx.res.callTypeArgsFor(e): parts.add(ctx.dType(t))
  let providers = ctx.dProviderArgs(e)
  if providers.len > 0 and parts.len == 0:
    let found = fnHome(ctx.module, ctx.realModules, e.callee.name)
    let f = found.get.findFn(e.callee.name)
    let argEs = if e.isPayloadCall: payloadArgs(ctx.res, ctx.module, e)
                else: e.args
    for g in f.fnGenerics:
      for k, p in f.fnParams:
        if p.typ != nil and p.typ.kind == tkNamed and p.typ.name == g and k < argEs.len:
          parts.add(ctx.dType(ctx.res.typeFor(argEs[k])))
          break
  if parts.len == 0: return ""
  calleeStr & "!(" & (parts & providers).join(", ") & ")(" & args.join(", ") & ")"

proc genDCall*(ctx: var DCodegenCtx, e: Expr): string =
  ## A call in D, trying the special shapes first: `waitOn`, a sum variant, a
  ## primitive conversion, a task spawn, a member or combinator call. What is
  ## left is a plain call with its arguments in parameter order.
  let actorCall = ctx.genDActorCall(e)
  if actorCall != "": return actorCall
  let variant = ctx.asDSumVariantCall(e)
  if variant != "": return variant
  var calleeStr = ctx.resolveDCallee(e)
  # A PRIMITIVE conversion — `{value: n} u64` — names a Tuck type, and D's
  # name for it is a different word: `u64(n)` reached dmd as an undefined
  # identifier because D spells it `ulong`. The same table dType uses answers
  # it. Odin needed no equivalent: its own primitive names ARE Tuck's.
  let conv = ctx.asDPrimConversion(e, calleeStr)
  if conv != "": return conv
  # Calling a task in STATEMENT position schedules it and moves on —
  # fire-and-forget (spec §9.2). A result-BOUND call is handled in
  # genDAssign, which needs the target to build the slot.
  # The task the call reaches, wherever it is declared (M21).
  if taskCallee(ctx.res, ctx.module, e) != nil: return ctx.genDSpawn(e, calleeStr)
  let member = ctx.dMemberCallee(e)
  if member != "": calleeStr = member
  let combinator = ctx.asCombinatorCallD(e, calleeStr)
  if combinator != "": return combinator
  let args = ctx.genDCallArgs(e)
  if calleeStr == "echo":
    # `echo` is the builtin debug print; writeln is D's identical construct.
    return "writeln(" & args.join(", ") & ")"
  # By the name as declared: calleeStr carries an imported type's package (M10).
  let satName = declaredCalleeName(e, calleeStr)
  let satT = ctx.index.saturatingType(satName)
  if satT != nil and args.len == 1:
    # An imported saturating type is named through its module (R11, A35).
    return ctx.genDSaturatingCtor(satT, ctx.importedTypeQualifierD(satName), args[0])
  let rt = genDRtCall(calleeStr, args)
  if rt != "": return rt
  # A type param mentioned by no parameter cannot be deduced from the call, so
  # D gets the template arguments spelled out: `tuck_firstOf!(Row, long)(r)`.
  # Recorded by the checker only where that is the case — see
  # recordCallTypeArgs — so an ordinary generic call is untouched.
  let templated = ctx.templateCall(e, calleeStr, args)
  if templated != "": return templated
  # A call that may take its first argument destructively, in ANY position.
  # See codegen_common.movedCalleeName — the position nothing else reaches is
  # `return f(x, ...)`.
  (if callsTwin(e): movedName(calleeStr) else: calleeStr) & "(" &
    args.join(", ") & ")"

proc satisfiersOfD*(ctx: DCodegenCtx, iface: string): seq[Decl] =
  ## Whole-program satisfier set — see codegen_common.satisfiersOf.
  satisfiersOf(ctx.module, ctx.realModules, iface)

proc genDInterfaceWrap*(ctx: var DCodegenCtx, e: Expr,
                       w: tuple[objName, iface: string]): string =
  ## A concrete object entering an interface slot is COPIED into the variant
  ## (spec 5.3) — verified: mutating the original afterwards leaves the
  ## wrapped value alone.
  ## A variable, or a call — an interface dispatch arm whose member returns
  ## its own object type where the call's type is the interface.
  let (ifaceName, objName) = resolveWrapNames(ctx.module, w.iface, w.objName)
  let inner = case e.kind
              of exkCall: ctx.genDCall(e)
              of exkIfacePayload:
                ctx.genDExpr(e.tagSubject) & "." & e.tagObject & "Val"
              else: e.name
  let pre = ctx.importPrefixD(ifaceName)
  pre & ifaceName & "(" & pre & ifaceName & "Tag." & ifaceName & "_is_" &
    objName & ", " & objName & "Val: " & inner & ")"

proc genDIfaceCall*(ctx: var DCodegenCtx, e: Expr): string =
  ## A call through an interface value, lowered (lowering_iface): switch on
  ## the tag and print each arm's member call — no table, no virtual call.
  ## An immediately-called lambda because D has no switch EXPRESSION; its
  ## return type is inferred. A plain `switch` rather than `final switch`:
  ## the satisfier set can be empty and an unreachable default is cheap.
  let recv = ctx.genDExpr(e.dispatchRecv)
  let pre = ctx.importPrefixD(e.dispatchIface)   # an imported interface (R11)
  let t = ctx.res.typeFor(e)
  let isVoid = t == nil or (t.kind == tkNamed and t.name == "void")
  # An arm that changes the object stores it back into the value, so the
  # lambda takes the value by `ref` (the checker allows it on a `var`).
  var writesBack = false
  var arms: seq[string]
  for arm in e.dispatchArms:
    writesBack = writesBack or arm.writesBack
    let payload = "v." & arm.satisfier & "Val"
    let call = ctx.genDExpr(arm.call)
    var body = "            auto " & arm.bindName & " = " & payload & ";\n"
    if not arm.writesBack:
      body.add("            return " & call & ";")
    elif isVoid:
      body.add("            " & call & ";\n            " & payload & " = " &
               arm.bindName & ";\n            return;")
    else:
      body.add("            auto tuckResult = " & call & ";\n            " &
               payload & " = " & arm.bindName & ";\n            return tuckResult;")
    arms.add("        case " & pre & e.dispatchIface & "Tag." & e.dispatchIface &
             "_is_" & arm.satisfier & ":\n" & body)
  if arms.len == 0: return ""
  "((" & (if writesBack: "ref " else: "") & pre & e.dispatchIface &
    " v) {\n    switch (v.tag) {\n" & arms.join("\n") &
    "\n        default: assert(0, \"unreachable interface tag\");\n" &
    "    }\n})(" & recv & ")"

proc dPayloadSumField(ctx: var DCodegenCtx, e: Expr): string =
  ## A field access on a PAYLOAD sum, or "" when it is not one.
  ##
  ## Two shapes: reading a variant's field (which lives in the union member
  ## named after that variant), and a bare `Type.Variant` construction with
  ## no payload of its own.
  let sumName = payloadSumTypeName(ctx.module, ctx.res.typeFor(e.receiver))
  if sumName != "":
    # Inside a match arm that narrowed this subject to one variant, that
    # variant is the ONLY one this access can mean — never re-derive from
    # field name alone, which picks whichever variant happens to declare it
    # first (see codegen.nim's twin fix).
    let receiverStr = ctx.genDExpr(e.receiver)
    var owner = ""
    if ctx.matchNarrowed.hasKey(receiverStr): owner = ctx.matchNarrowed[receiverStr]
    if owner == "": owner = variantOwningField(ctx.module, sumName, e.fieldName)
    if owner != "":
      return receiverStr & "." & sumPayloadField(owner) & "." & e.fieldName
  if e.receiver != nil and e.receiver.kind == exkVar:
    # The payload, if any, arrives as `.fn {args}`'s dotArg — passing nil
    # here silently dropped every field a `Type.Variant {payload}`
    # construction supplied.
    return ctx.dSumVariantCtor(e.receiver.name, e.fieldName, e.dotArg)
  ""

proc dBufferOrLeaseField(ctx: var DCodegenCtx, e: Expr): string =
  ## A buffer's `.address` / `.lend` (hosted: only for show) and `.len`; a
  ## Lease IS its buffer's address, and `.release` is a fence.
  if e.receiver == nil: return ""
  if e.receiver.kind == exkBufferRef:
    if e.fieldName in ["address", "lend"]:
      return "cast(uint)cast(size_t)&" & e.receiver.refName
    return "cast(long)" & e.receiver.refName & ".length"
  let leaseT = ctx.res.typeFor(e.receiver)
  if leaseT != nil and leaseT.kind == tkNamed and leaseT.name == "Lease":
    if e.fieldName == "release": return "rt.tuckLeaseRelease(" & ctx.genDExpr(e.receiver) & ")"
    return ctx.genDExpr(e.receiver)
  ""

proc dShareType*(t: string): string =
  ## A share's plain type in D (Tuck's `int` is 64-bit: `long`).
  case t
  of "int", "i64": "long"
  of "i8": "byte"
  of "i16": "short"
  of "i32": "int"
  of "u8": "ubyte"
  of "u16": "ushort"
  of "u32": "uint"
  of "u64": "ulong"
  else: "bool"

proc genDFieldRead(ctx: var DCodegenCtx, e: Expr): string =
  ## A `.name` that is a READ, not a call — the tail of genDField once every
  ## call-shaped interpretation has declined.
  # A PAYLOAD sum keeps each variant's fields in a union member named after
  # the variant, so `s.length` on `Line({length: int})` is `s.line.length`.
  let sumField = ctx.dPayloadSumField(e)
  if sumField != "": return sumField
  # `Counter.total` reads the actor SINGLETON's field — an actor is one
  # instance per declared type, so the type name IS the instance.
  if e.receiver != nil and e.receiver.kind == exkActorRef:
    return ctx.dActorPkg(e.receiver.refName) &
      actorSingletonName(e.receiver.refName) & "." & e.fieldName
  let dma = ctx.dBufferOrLeaseField(e)
  if dma != "": return dma
  # A register field is a raw pointer with no real field — reading it means
  # calling the getter genDRegister already emitted for it.
  if e.receiver != nil and e.receiver.kind == exkRegisterRef:
    let prefix = registerAccessorPrefix(ctx.module, e.receiver.refName, e.fieldName)
    if prefix != "":
      return ctx.pkgQualifierD(registerAccessorOrigin(ctx.module,
               e.receiver.refName, e.fieldName)) & prefix & "_get()"
  ctx.genDExpr(e.receiver) & "." & e.fieldName

proc genDField*(ctx: var DCodegenCtx, e: Expr): string =
  ## A `.name` access: a resolved call, a result's status, the len property,
  ## an input param, or a plain read. (Interface dispatch and actor fields
  ## arrive with their milestones.)
  # A call through an interface value: which implementations are POSSIBLE
  # was fixed at the wrap site; which one runs is the tag, read here.
  doAssert ctx.res.ifaceCallOf(e).member == "",
    "codegen_d: an interface call reached the emitter unlowered (lowering_iface)"
  if isInputField(e, ctx.currentParams): return e.fieldName
  if isResultStatusTest(e):
    # parenthesised: a guard may negate it (`!r.ok`), and the `!` would
    # otherwise bind to the receiver alone
    return "(" & ctx.genDExpr(e.receiver) & ".status == rt.TuckStatus.Ok)"
  if isLenOnSized(ctx.res, e):
    # cast: D's .length is size_t (unsigned); Tuck's len is a signed int.
    # Unsigned would poison later arithmetic (n - bigger wraps, comparisons
    # promote) — hidden Nim-ism #3, Nim's .len is already signed.
    return "cast(long) " & ctx.genDExpr(e.receiver) & ".length"
  if ctx.res.hasCall(e):
    # A `..` chain feeding this call was already lowered into statements
    # (lowering_chains) — the receiver here can never be exkChain.
    return ctx.genDExpr(ctx.res.call(e))
  # `Order.Before` where `Order` is declared in an IMPORTED module. The type
  # has to be named THROUGH that module, exactly as importDeclaring already
  # does for a foreign call — D has no cross-module scope merge. Without this
  # the variant emitted as a bare `tuck_Order.Before` and dmd reported an
  # undefined identifier, while the call beside it was correctly qualified.
  # A variant of an imported PAYLOAD sum is a construction, not an enum
  # member (A91).
  if e.receiver != nil and e.receiver.kind == exkVar:
    let pkg = ctx.pkgQualifierD(moduleDeclaringType(ctx.module, e.receiver.name))
    if pkg != "":
      let ctor = ctx.dSumVariantCtor(e.receiver.name, e.fieldName, e.dotArg)
      if ctor != "": return ctor
      return pkg & e.receiver.name & "." & e.fieldName
  ctx.genDFieldRead(e)

proc callOwnerModule(ctx: DCodegenCtx, e: Expr): ModuleId =
  ## The imported module a call resolves into, or NoModule for a local one. A
  ## record shape in that call's RESULT is declared over there, so naming
  ## its type here has to go through the module (see recStructNameD).
  if e == nil or e.kind != exkCall or e.callee == nil: return NoModule
  if e.callee.kind == exkQualified and e.callee.qualModule in ctx.realModules:
    return e.callee.qualModule
  let bare = case e.callee.kind
             of exkVar: e.callee.name
             of exkQualified: e.callee.qualName
             else: ""
  ctx.importDeclaring(bare)

proc ctorDeclType(ctx: var DCodegenCtx, val: Expr): string =
  ## A record CONSTRUCTION is the declared type BY NAME, whatever shape the
  ## checker stamped: constructing with a field left unset stamps a
  ## structural record (the hole rides on the type), which emitted
  ## `TRec_a_b_op_5F99 x = tuck_Ctx(...)` — a mismatch dmd rejects.
  ##
  ## Except a GENERIC one, whose declared type is the instantiation
  ## (`Pair!(string, long)`), not the bare template name. "" when `val` is
  ## not a record construction.
  if not ctx.isRecordConstructionD(val): return ""
  if ctx.declaredGenericD(val.callee.name):
    let inst = ctx.dDeclType(ctx.res.typeFor(val))
    if inst != "": return inst
  ctx.importedTypeQualifierD(val.callee.name)

proc declTypeForValue*(ctx: var DCodegenCtx, target, val: Expr): string =
  ## The declared D type for `let x = <val>`, naming a foreign record shape
  ## through its owning module when the value came from one.
  ##
  ## The type is read from the VALUE first: the checker stamps the call, and
  ## a `let` target often carries no stamp of its own (verified — the target
  ## read back nil for `let r = {..} fs::readFile`).
  var t = ctx.res.typeFor(val)
  if t == nil: t = ctx.res.typeFor(target)
  # `.len` is `int` by definition of the language, but the checker types it
  # <unknown> (verified by instrumenting: a STAMPED sentinel, not a missing
  # stamp). The Nim backend never noticed because it emits `var n = s.len`
  # and lets NIM infer — the hidden-inference dependency this backend exists
  # to avoid. Supply the answer the language already guarantees.
  if val != nil and val.kind == exkField and isLenOnSized(ctx.res, val) and
     (t == nil):
    t = Type(kind: tkNamed, name: "int", span: val.span)
  let ctorT = ctx.ctorDeclType(val)
  if ctorT != "": return ctorT
  let owner = ctx.callOwnerModule(val)
  if owner != NoModule and t != nil:
    let payload = bangInner(t)
    if payload != nil and payload.kind == tkRecord:
      return "rt.TuckResult!(" &
             ctx.recStructNameD(payload.fields, owner) & ")"
    if t.kind == tkRecord:
      return ctx.recStructNameD(t.fields, owner)
  ctx.dDeclType(t)
