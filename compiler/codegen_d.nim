# compiler/codegen_d.nim
# D (dlang) backend — the third backend beside codegen.nim (Nim) and
# codegen_odin.nim (Odin). ROADMAP "Experimental #1".
#
# Structure mirrors codegen_odin.nim (ctx object, small gen* procs, flat
# exhaustive dispatches). The EMITTED code follows one rule: for each Tuck
# construct use the most identical native D construct, but only where the
# semantics match what codegen.nim (the authority) implements — e.g. Seq[T]
# emits as a native T[] slice, match will emit as `final switch`, but !T/?T
# stays a value-carried TuckResult (D exceptions unwind nonlocally, which is
# a different semantic, so they are out).
#
# A construct this backend cannot emit yet DIES LOUDLY at emission time
# (dUnsupported) — never silent wrong code. Exception: an extern forwarder
# whose signature needs a not-yet-ported type emits a visible TODO comment;
# the D compiler then fails only if a call site actually references it,
# naming the symbol.
import bounds_guard
import ast, strutils, sets, tables, options
import resolution
import ast_query
import twin_calls  # which calls take the moved twin — decided in prepare
import codegen_common
import name_prefix
import record_shape  # what a combinator PRODUCES, decided once for all backends
import decl_index
import lowering                # getFieldsForType
# Shared, ctx-free helpers that happen to live in the Odin backend's util
# module: the record-shape hash (so both backends name a shape alike) and the
# enum a bare tag belongs to. Neither is Odin-specific; if a third consumer
# appears they should move to a backend-neutral module.
from codegen/odin/odin_util import enumTagOwner, enumTagDecl, tagOwnerHint, hintOf, withTagHint
from mangle import mangleName
import ./codegen_d_ctx
import concurrency   # --concurrency:stackless spawn/await sites (#216)

# Type emission, the ctx type, and dPrims (the D primitive-name table) now
# live in codegen_d_ctx.nim, imported above.

# ---------------------------------------------------------- expressions --

proc genDExpr*(ctx: var DCodegenCtx, e: Expr): string
proc isFnRefD(ctx: DCodegenCtx, e: Expr): bool
proc genDMatchStmt(ctx: var DCodegenCtx, e: Expr): string
proc importDeclaring(ctx: DCodegenCtx, name: string): ModuleId =
  ## The imported module that declares `name` as a callable, or NoModule when this
  ## module declares it (local wins) or nobody does. D has no cross-module
  ## scope merge, so every foreign call has to be qualified — three separate
  ## copies of this search had grown before it was named once.
  if name in ctx.providerParams: return NoModule
  callableOrigin(ctx.module, ctx.realModules, name)

proc genDQualified(ctx: DCodegenCtx, e: Expr): string =
  ## An imported module's fn is always `alias.name`. Local declarations win;
  ## only a name this module does not declare is searched for.
  let modName = if e.modulePath.len > 0: e.modulePath[0] else: ""
  if modName == "":
    return ctx.pkgQualifierD(ctx.importDeclaring(e.qualName)) & e.qualName
  if e.qualModule in ctx.realModules:
    return ctx.pkgQualifierD(e.qualModule) & e.qualName
  # not an imported Tuck module: a foreign namespace, flattened by the
  # mangler into one name
  modName & "_" & e.qualName

proc dFloatLit(text: string): string =
  ## A float literal as D accepts it. D refuses a DECIMAL literal whose value
  ## is subnormal ("`5.0e-324` is not representable as a `double`") where Nim
  ## and Odin take it (audit Y4), so a subnormal goes out as its exact hex
  ## spelling: the integer multiple of 2^-1074 it is.
  var v: float
  try: v = parseFloat(text)
  except ValueError: return text
  if v == 0.0 or abs(v) >= 2.2250738585072014e-308: return text
  const half = 2.0e0 * float(1'i64 shl 62) * float(1'i64 shl 62) *
               float(1'i64 shl 62) * float(1'i64 shl 62) * float(1'i64 shl 62) *
               float(1'i64 shl 62) * float(1'i64 shl 62) * float(1'i64 shl 62) *
               float(1'i64 shl 40)     # 2^537, so half * half is 2^1074
  let m = uint64(abs(v) * half * half)  # exact: scaling by a power of two
  (if v < 0: "-" else: "") & "0x" & m.toHex.strip(trailing = false, chars = {'0'}) & "p-1074"

proc genDLit(e: Expr): string =
  ## A literal in D syntax. Integers get `L` (Tuck's `int` is D's `long`) or
  ## `UL` past the signed range; strings are re-escaped for D; unit prints
  ## nothing.
  case e.litKind
  of lkStr: "\"" & escapeStringLit(e.litValue) & "\""
  of lkInt:
    # `L`, because Tuck's `int` is D's `long` and a bare D integer literal is
    # `int` — 32-bit. Everywhere else there is a declared type to convert to,
    # so this was invisible; the first place D INFERS from a literal is a
    # generic call, where `twice(5)` instantiated `T = int` and then would not
    # assign to the `long[]` the declared return type says it is.
    #
    # A `0x` literal takes `L` whatever its size — D widens a hex literal
    # that does not fit `long` to `ulong` by itself. (This used to test for
    # an `e`, as though for a float exponent; an integer literal has none,
    # so the test only ever caught hex digits, and `0xfe` went out bare —
    # a 32-bit `int` wherever D infers.)
    if e.litValue.startsWith("0x") or e.litValue.startsWith("0X"):
      e.litValue & "L"
    # A DECIMAL literal past the signed range needs `UL`: `L` alone makes it
    # a signed long and dmd reports "signed integer overflow" on FNV-1a's
    # offset basis. Equal-length digit strings compare as numbers.
    elif e.litValue.len > 19 or
         (e.litValue.len == 19 and e.litValue > "9223372036854775807"):
      e.litValue & "UL"
    else: e.litValue & "L"
  of lkFloat: dFloatLit(e.litValue)
  of lkBool: e.litValue

proc genDLitTyped(ctx: var DCodegenCtx, e: Expr): string =
  ## A literal, carrying the narrow integer width the checker gave it. A bare
  ## `10L` is a `long`, and `x + 10L` on a `ubyte` is then "cannot implicitly
  ## convert long to ubyte" — the checked-arithmetic helper takes both
  ## operands as the same T, so the literal says which.
  let t = ctx.res.typeFor(e)
  if e.litKind == lkInt and t != nil and t.kind == tkNamed and
     t.name in ["i8", "i16", "i32", "u8", "u16", "u32"]:
    return "cast(" & ctx.dType(t) & ")" & e.litValue
  genDLit(e)

const dNarrowNames = ["i8", "i16", "i32", "u8", "u16", "u32", "u64", "f32"]
  ## The Tuck numeric types narrower than (or unsigned against) D's `long`
  ## and `double`, into which a record literal's value is cast explicitly.

proc recCtorFromLiteralD(ctx: var DCodegenCtx, declFields: seq[FieldDef],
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

proc genDStructLit(ctx: var DCodegenCtx, e: Expr): string =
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

proc genDCombinator(ctx: var DCodegenCtx, e: Expr): string =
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

proc taskRetTypeD(ctx: var DCodegenCtx, task: Decl): string =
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

proc dActorPkg(ctx: DCodegenCtx, actor: string): string =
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

proc stacklessCtorD(calleeStr: string): string =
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

proc genDCall(ctx: var DCodegenCtx, e: Expr): string =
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

proc errCodeArg(ctx: DCodegenCtx, name: string): string =
  ## An error code, folded at COMPILE time by the emitter rather than at
  ## runtime — the same FNV value every backend produces for the same name
  ## (verified: "Math.Odd" is 55587 in Nim, Odin and D alike).
  "0x" & toHex(errIdCode(name)) & " /* " & name & " */"

proc genDRaise(ctx: var DCodegenCtx, e: Expr): string =
  ## `err X` / `return Error.x` — an early return carrying the code. A
  ## RETURNED value, never a thrown one: Tuck's failure is data.
  let rv = e.raiseVal
  let inner = if ctx.retInnerD != "": ctx.retInnerD else: "rt.TuckUnit"
  if isErrEnumRef(ctx.module, rv):
    let name = errNameFor(ctx.module, ctx.moduleName,
                          rv.receiver.writtenName, rv.fieldName)
    return "return rt.terr!(" & inner & ")(" & ctx.errCodeArg(name) & ")"
  "return rt.terr!(" & inner & ")(cast(ushort)(" & ctx.genDExpr(rv) & "))"

proc isErrorDotRef(v: Expr): bool =
  ## `Error.name` — the app-wide error namespace, hashed by the emitter.
  v.kind == exkField and v.receiver != nil and
    v.receiver.kind == exkVar and v.receiver.name == "Error"

proc genDWrappedReturn(ctx: var DCodegenCtx, v: Expr): string =
  ## The return of a fallible fn: every value leaves wrapped in the carrier.
  if v.kind == exkRaise: return ctx.genDRaise(v)
  # Already a carrier: pass it through rather than wrapping it twice.
  if isResultCarrierType(ctx.res.typeFor(v)):
    return "return " & ctx.genDExpr(v)
  if isErrorDotRef(v):
    return "return rt.terr!(" & ctx.retInnerD & ")(" &
           ctx.errCodeArg(v.fieldName) & ")"
  if v.kind == exkStruct and ctx.retInnerT != nil and
     ctx.retInnerT.kind == tkRecord:
    # typed literal: land it on the declared payload shape, casts included
    return "return rt.tok(" &
           ctx.recCtorFromLiteralD(ctx.retInnerT.fields, v.fields) & ")"
  "return rt.tok(" & ctx.genDExpr(v) & ")"

proc frameReturnD*(ctx: DCodegenCtx, ret: string): string =
  ## In a stackless stage (#216) a `return [v]` finishes the FRAME: the
  ## value goes to its slot or destination and the stage returns the hop.
  if ctx.frameVar == "" or not ret.startsWith("return"): return ret
  let v = ret["return".len .. ^1].strip
  "return " & ctx.frameRet & "(" & ctx.frameVar & (if v.len > 0: ", " & v else: "") & ")"

proc genDReturn(ctx: var DCodegenCtx, e: Expr): string =
  ## A `return`. In a fallible fn the value is wrapped in the result carrier
  ## (a bare return is `tnone`/`tokVoid`); a value of an invariant-carrying
  ## type is validated on the way out unless it validated itself.
  if e.returnVal == nil:
    if ctx.retWrapped and ctx.retAbsentCapable:
      return "return rt.tnone!(" & ctx.retInnerD & ")()"
    if ctx.retWrapped and ctx.retInnerD == "rt.TuckUnit":
      return "return rt.tokVoid()"
    return "return"
  if ctx.retWrapped: return ctx.genDWrappedReturn(e.returnVal)
  let v = ctx.genDExpr(e.returnVal)
  # production site: handing back a value of an invariant-carrying type
  let rt = ctx.res.typeFor(e.returnVal)
  # `validatesItself` keeps a construction from being wrapped twice — it
  # already validated at the construction site, on this same value.
  if rt != nil and rt.kind == tkNamed and ctx.index.hasInvariants(rt.name) and
     not validatesItself(ctx.module, e.returnVal):
    return "return " & ctx.validatorNameD(rt.name) & "(" & v & ")"
  "return " & v

proc indD(ctx: DCodegenCtx): string =
  ## The current statement indent: four spaces per level.
  repeat(' ', ctx.indent * 4)

proc dBinOp(op: BinOp): string =
  ## D's `/` follows the operand type (integer operands truncate) — same
  ## property as Odin, so both Tuck divisions map to `/` and the Tuck source
  ## carries the distinction. `^` works on bools and ints alike.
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
  of boXor: "^"
  of boRangeIncl, boRangeExcl: ""   # only meaningful inside foreach — genDFor

proc genDBracket(ctx: var DCodegenCtx, e: Expr): string =
  ## Indexing resolved to an at()/setAt() call by the checker; a type
  ## application never reaches codegen (mirrors both other backends). An
  ## access its loop proved in range (bounds_guard) prints unchecked while that
  ## loop's unchecked copy is the one being printed.
  let loop = vouchingLoop(e)
  if loop != NodeId(0) and loop in ctx.fastLoops:
    # A pointer index is a size_t: on a board (32-bit) a `long` does not
    # convert to one implicitly.
    let ix = proc (i: string): string = (if metalBuild: "cast(size_t)(" & i & ")" else: i)
    if e.kind == exkBracket:
      return "(" & ctx.genDExpr(e.brReceiver) & ").ptr[" & ix(ctx.genDExpr(e.brArgs[0])) & "]"
    return "(" & ctx.genDExpr(e.brTarget.brReceiver) & ").ptr[" &
           ix(ctx.genDExpr(e.brTarget.brArgs[0])) & "] = " & ctx.genDExpr(e.brValue)
  if ctx.res.hasCall(e): ctx.genDExpr(ctx.res.call(e)) else: ""

proc genDSatWide(ctx: var DCodegenCtx, e: Expr): string =
  ## A stored `[saturating]` chain on its 64-bit intermediate, which itself
  ## saturates, so no step of it can wrap (lowering_saturating).
  if e.kind == exkBinary and e.binOp in {boAdd, boSub, boMul}:
    return "rt.tuckArith!(long, rt.OvOp." & ovOpName(e.binOp) &
           ", rt.OvPolicy.Sat)(" & ctx.genDSatWide(e.left) & ", " &
           ctx.genDSatWide(e.right) & ", \"i64\")"
  "cast(long)(" & ctx.genDExpr(e) & ")"

proc isFloatArith(ctx: var DCodegenCtx, e: Expr): bool =
  ## `+ - * /f` on floats.
  let t = ctx.res.typeFor(e)
  e.binOp in {boAdd, boSub, boMul, boDivFloat} and t != nil and
    t.kind == tkNamed and t.name in ["f32", "f64", "float"]

proc dFloatOperand(ctx: var DCodegenCtx, e: Expr): string =
  ## An operand of float arithmetic; a literal goes through `rt.tuckFlt`, so
  ## D does not fold the operation in `real` precision (see the runtime).
  if e.kind == exkLit and e.litKind in {lkFloat, lkInt}:
    return "rt.tuckFlt!(" & ctx.dType(ctx.res.typeFor(e)) & ")(" &
           ctx.genDExpr(e) & ")"
  ctx.genDExpr(e)

proc genDBinary(ctx: var DCodegenCtx, e: Expr): string =
  ## A binary expression, parenthesised. `str + str` is D's `~`; a range
  ## outside a `for` header has no D value and is refused.
  if isStringConcat(e):
    return "rt.tuckCat(" & ctx.genDExpr(e.left) & ", " & ctx.genDExpr(e.right) & ")"
  if ctx.isFloatArith(e):
    return "(" & ctx.dFloatOperand(e.left) & " " & dBinOp(e.binOp) & " " &
           ctx.dFloatOperand(e.right) & ")"
  let satBase = ctx.res.satStoreBase(e)
  if satBase != "":
    # spec 4.1: a chain stored into a `[saturating]` type, clamped once.
    return "rt.tuckSatI!(" & ctx.dType(Type(kind: tkNamed, name: satBase)) &
           ")(" & ctx.genDSatWide(e) & ")"
  if e.binOp in {boRangeIncl, boRangeExcl}:
    return dUnsupported("a range outside a for loop")
  if e.binOp in {boAdd, boSub, boMul}:
    let plan = overflowPlan(ctx.module, ctx.realModules, ctx.res.typeFor(e))
    if plan.active:
      let tname = ctx.dType(Type(kind: tkNamed,
                                 name: (if plan.named != "": plan.named
                                        else: plan.base)))
      return "rt.tuckArith!(" & tname & ", rt.OvOp." & ovOpName(e.binOp) &
             ", rt.OvPolicy." & plan.policy & ")(" & ctx.genDExpr(e.left) &
             ", " & ctx.genDExpr(e.right) & ", " & quoteTypeName(plan.base) & ")"
  let rt = ctx.res.typeFor(e)
  if checkedDivision(e, rt):
    return "rt." & divHelper(e.binOp) & "!(" & ctx.dType(rt) & ")(" &
           ctx.genDExpr(e.left) & ", " & ctx.genDExpr(e.right) & ", " &
           quoteTypeName(rt.name) & ")"
  "(" & ctx.genDExpr(e.left) & " " & dBinOp(e.binOp) & " " &
    ctx.genDExpr(e.right) & ")"

proc genDUnary(ctx: var DCodegenCtx, e: Expr): string =
  ## A unary expression: `-` and `!`. A composition entry is a declaration
  ## member, sifted out before emission, so reaching here is a compiler bug.
  let t = ctx.res.typeFor(e)
  if isMinimumLiteral(e, t): return ctx.dType(t) & ".min"
  case e.unaryOp
  of uoNeg: "-" & ctx.genDExpr(e.operand)
  of uoNot: "!" & ctx.genDExpr(e.operand)
  of uoComposition: raiseAssert "codegen_d: a `+ Type` composition " &
    "member reached the expression emitter"

proc genDCast(ctx: var DCodegenCtx, e: Expr): string =
  ## `x ~u16` / `x ^u32`: a D `cast`, parenthesised so it composes.
  "cast(" & ctx.dType(e.castType) & ")(" & ctx.genDExpr(e.castOperand) & ")"

proc satisfiersOfD*(ctx: DCodegenCtx, iface: string): seq[Decl] =
  ## Whole-program satisfier set — see codegen_common.satisfiersOf.
  satisfiersOf(ctx.module, ctx.realModules, iface)

proc genDInterfaceWrap(ctx: var DCodegenCtx, e: Expr,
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

proc genDPoolOp(ctx: var DCodegenCtx, e: Expr): string =
  ## A pool operation: `codegen_common.poolOpProc`, the pool by `ref`.
  let origin = declOrigin(ctx.module, ctx.realModules, e.poolRef.refName, {dkPool})
  let pre = ctx.pkgQualifierD(origin)   # R11, A36
  var args = @[pre & e.poolRef.refName]
  for a in e.poolOperands: args.add ctx.genDExpr(a)
  "rt." & poolOpProc(e.poolOp) & "(" & args.join(", ") & ")"

proc dSlab(ctx: var DCodegenCtx, name: string): string =
  ## A slab, qualified by its module's alias when another module declares it
  ## (R11, A36 — as a pool is). The runtime takes it by `ref`.
  ctx.pkgQualifierD(declOrigin(ctx.module, ctx.realModules, name, {dkSlab})) & name

proc dArena(ctx: var DCodegenCtx, name: string): string =
  ## An arena, qualified by its module's alias when another module declares
  ## it (R11, as a slab is).
  ctx.pkgQualifierD(declOrigin(ctx.module, ctx.realModules, name, {dkArena})) & name

proc genDSlabOp(ctx: var DCodegenCtx, e: Expr): string =
  ## A slab operation (slab proposal, section 3); D overloads `tuckSlabNew`
  ## on the storage, a fixed slab's answering `?Ref`.
  let arg = if e.slabArg != nil: ctx.genDExpr(e.slabArg) else: ""
  let value = if e.slabValue != nil: ctx.genDExpr(e.slabValue) else: ""
  let slab = declAnywhere(ctx.module, ctx.realModules, e.slabRef.refName, dkSlab)
  let arena = arenaOfSlab(ctx.module, ctx.realModules, slab)
  if e.slabOp == soNew and arena != nil and arena.arenaSize > 0:
    # An arena's budget pays for the cell first (tuckArenaNew).
    return "rt.tuckArenaNew(" & ctx.dSlab(e.slabRef.refName) & ", " &
           ctx.dArena(arena.name) & ", " & $slab.slabCost & ", " & value & ")"
  if e.slabOp == soSet:     # the old value is the cell's: dropped, then replaced
    return "rt.tuckReplace(" & slabCellValue(ctx.dSlab(e.slabRef.refName), arg, "rt.") &
           ", " & value & ")"
  slabOpCall(e.slabOp, ctx.dSlab(e.slabRef.refName), arg, value, "rt.")

proc genDIfaceCall(ctx: var DCodegenCtx, e: Expr): string =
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

proc dShareType(t: string): string =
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

proc genDField(ctx: var DCodegenCtx, e: Expr): string =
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

proc genDInputPayload(ctx: var DCodegenCtx): string =
  ## `input` — the whole incoming payload, rebuilt as its record shape.
  var vals: seq[string]
  for p in ctx.currentParams: vals.add(p.name & ": " & p.name)
  ctx.recStructNameD(ctx.currentParams) & "(" & vals.join(", ") & ")"

proc qualifyEnumTag*(ctx: DCodegenCtx, name: string): string =
  ## A bare enum tag is written `Owner.Tag` in D — enum members do not leak
  ## into module scope (same as Odin, unlike Nim). "" when `name` is not a
  ## declared tag.
  ##
  ## NO case filter. Odin's patternValue keys off an uppercase initial, and
  ## copying that here dropped every lowercase tag — which is the common
  ## Tuck spelling (`| low`, `| high` in examples/09). The lookup already
  ## answers "is this a declared tag"; a naming convention must not stand in
  ## for it.
  if name.len == 0: return ""
  # A hoisted INLINE sum has no declaration for enumTagOwner to find, so its
  # tags are answered from the hoist table instead.
  if ctx.inlineTagOwner.hasKey(name):
    return ctx.inlineTagOwner[name] & "." & name
  let d = enumTagDecl(ctx.module, name)
  if d == nil: return ""
  # The owner may be an IMPORTED type, in which case the enum lives in that
  # module and has to be reached through it — same rule as the construction
  # site above. Its module is read off the DECLARATION: stripping a `Kind`
  # suffix from the enum's name misread a sum named `...Kind` itself (A84).
  ctx.pkgQualifierD(moduleDeclaringType(ctx.module, d.name)) &
    enumTagOwner(ctx.module, name) & "." & name

proc isFnRefD(ctx: DCodegenCtx, e: Expr): bool =
  ## A `:fnRef` filling a callback slot — a declared fn named as a VALUE
  ## rather than called. In D a bare function name in value position is a
  ## call with no arguments, so the reference needs `&`; Nim and Odin both
  ## take the bare name.
  ##
  ## Decided by the checker's TYPE, not the node kind: a ref arrives as
  ## exkVar or exkQualified depending on how it was written, but its type is
  ## a function type either way (verified — `{add: :plus}` reaches codegen
  ## as exkQualified).
  if e == nil or ctx.res.hasCall(e): return false
  let t = ctx.res.typeFor(e)
  t != nil and t.kind == tkFunc

proc genDVarName(ctx: var DCodegenCtx, e: Expr): string =
  ## A bare name: a checker-stamped call, a pending hole, the whole incoming
  ## payload, an enum tag, or a variable.
  if ctx.res.hasCall(e): return ctx.genDExpr(ctx.res.call(e))
  if isInputRef(e, ctx.currentParams): return ctx.genDInputPayload()
  if ctx.res.isOwnerField(e): return "self." & e.name
  if e.name notin ctx.definedVars:
    var tag = ""
    withTagHint(ctx.res.typeFor(e)): tag = ctx.qualifyEnumTag(e.name)
    if tag != "": return tag
    let co = constOrigin(ctx.module, ctx.realModules, e.name)
    if co != NoModule: return ctx.pkgQualifierD(co) & e.name   # R11, A33
  e.name

proc genDCopy(ctx: var DCodegenCtx, e: Expr): string =
  ## A value copied where a D slice would alias where a Tuck Seq copies
  ## (ownership_write decided where, rule G what): `.dup` for a Seq of plain
  ## values, else the runtime's deep copy. The emitter only prints it.
  let valStr = ctx.genDExpr(e.copied)
  case e.copyKind
  of cpSeq: "rt.tuckDupSeq(" & valStr & ")"
  of cpDeep: "rt.tuckCopy(" & valStr & ")"
  of cpStatic:                             # a str's own bytes, to drop
    # In a stackless stage (#216) a bare field inside `with (*tuckF)` must
    # not be parenthesised: D resolves `(x).idup` as a static member access
    # ("requires an instance"), while `x.idup` finds the field.
    if ctx.frameVar != "" and e.copied.kind == exkVar: valStr & ".idup"
    else: "(" & valStr & ").idup"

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

proc declTypeForValue(ctx: var DCodegenCtx, target, val: Expr): string =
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

proc movedAssignTarget(ctx: DCodegenCtx, t: Expr): string =
  ## The emitted spelling of an assignment target, for the two FAST PATHS
  ## below: the in-place append and the MOVED twin. Both bypass the field
  ## handling in the normal assign path, so both must qualify the target
  ## themselves.
  ##
  ## They did not, and the asymmetry is what made it hard to see: the
  ## right-hand side is built by the ordinary expression emitter, which DOES
  ## add the `self.`, so an actor handler emitted `st = f(self.st, ...)` —
  ## qualified on the right, bare on the left. Rejected here and by Odin;
  ## Nim was correct only because its backend never takes this path. EV-9.
  if ctx.res.isOwnerField(t): "self." & t.name
  else: pathOf(t)

proc genDLocalDecl(ctx: var DCodegenCtx, e: Expr, valStr: string): string

proc genDMovedCall(ctx: var DCodegenCtx, e: Expr): string =
  ## `x = f(x, ...)` on a threaded-container fn: call the MOVED twin, which
  ## may have the container destructively, and skip the defensive copy on the
  ## result — it IS the moved value. "" when this is not that shape.
  let threaded = threadedCall(e)
  if threaded == nil: return ""
  let name = movedName(ctx.resolveDCallee(threaded))
  let call = name & "(" &
             ctx.genDCallArgs(threaded).join(", ") & ")"
  # A DECLARATION needs its type in D. `threadedCall` accepts decls now
  # — that is what lets `let f = sweep(b.ask, ...)` reach the twin at all —
  # and without this the emitted `tuck_f = ...` named something never
  # declared, which dmd answers with "undefined identifier".
  if e.isDecl and e.target.kind == exkVar and
     e.target.name notin ctx.definedVars and
     not ctx.res.isOwnerField(e.target):
    ctx.definedVars.incl(e.target.name)
    return ctx.genDLocalDecl(e, call)
  if e.dropsOld: return "rt.tuckReplace(" & ctx.movedAssignTarget(e.target) & ", " & call & ")"
  ctx.movedAssignTarget(e.target) & " = " & call

proc genDStacklessBind(ctx: var DCodegenCtx, e: Expr, ret: string,
                       args: seq[string], slot: string): string =
  ## `let r = {args} task` outside a frame, under stackless (#216): the
  ## frame gets a slot here, and this fn lends its thread until it is done.
  ## (A frame's own await is a stage cut, never this.)
  let v = e.assignVal
  # The callee as this module spells it: `lib.tuckˑtaskˑt` for an imported
  # task, so the frame's names carry its module (M21).
  let callName = ctx.resolveDCallee(v)
  let declT = ctx.dDeclType(ctx.res.typeFor(e.target))
  let target =
    if e.target.kind == exkVar and e.target.name notin ctx.definedVars:
      ctx.definedVars.incl(e.target.name)
      (if declT != "": declT else: ret) & " " & e.target.name
    else: ctx.genDExpr(e.target)
  # Its root frame on THIS stack (#219): this fn waits right here.
  "rt.TuckSlot!(" & (if ret == "void": "bool" else: ret) & ") " & slot & ";\n" &
    ctx.indD & stacklessCtorD(callName).replace("TuckNewˑ", "TuckFˑ") & " " & slot & "F;\n" &
    ctx.indD & "rt.tuckSlReady(&" & stacklessCtorD(callName) & "(&" & slot & "F, &" & slot &
    ", null" & (if args.len > 0: ", " & args.join(", ") else: "") & ").tuckHdr);\n" &
    ctx.indD & target & " = rt.tuckSlAwaitMain(&" & slot & ")"

proc genDBoundTaskCall(ctx: var DCodegenCtx, e: Expr): string =
  ## `let r = {args} someTask` — spawn the task into a result slot and wait
  ## for it. "" when this assignment is not a task call.
  ##
  ## Await, not block: inside a coroutine awaitResult yields so everything
  ## else keeps running; in `main` (a plain fn, never a coroutine) it drives
  ## the scheduler instead. Mirrors the Nim backend's newAsyncResult /
  ## spawnResult / awaitResult triple.
  let v = e.assignVal
  let task = taskCallee(ctx.res, ctx.module, v)
  if task == nil: return ""
  let ret = ctx.taskRetTypeD(task)
  let callName = ctx.resolveDCallee(v)
  let args = ctx.genDCallArgs(v)
  let slot = ctx.freshName("tuckSlot")
  if concurrencyMode == cmStackless: return ctx.genDStacklessBind(e, ret, args, slot)
  # Three statements, laid out here — the caller strips its own indent and
  # terminator for this shape (see genDStmt's boundTaskCall test).
  var res = "auto " & slot & " = rt.newAsyncResult!(" & ret & ")();\n"
  res.add(ctx.indD & "rt.spawnResult(" & slot & ", &" & callName &
          (if args.len > 0: ", " & args.join(", ") else: "") & ");\n")
  let declT = ctx.dDeclType(ctx.res.typeFor(e.target))
  let targetDecl =
    if e.target.kind == exkVar and e.target.name notin ctx.definedVars:
      ctx.definedVars.incl(e.target.name)
      (if declT != "": declT else: ret) & " " & e.target.name
    else: ctx.genDExpr(e.target)
  res.add(ctx.indD & targetDecl & " = rt.awaitResult(" & slot & ")")
  res

proc genDAssignTarget(ctx: var DCodegenCtx, e: Expr): string =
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
  if not hasBracketBase(e): return ctx.genDExpr(e)
  case e.kind
  of exkBracket:
    ctx.genDExpr(e.brReceiver) & "[" &
      ctx.genDExpr(e.brArgs[0]) & "]"
  of exkField:
    ctx.genDAssignTarget(e.receiver) & "." & e.fieldName
  else: ctx.genDExpr(e)

proc genDLocalDecl(ctx: var DCodegenCtx, e: Expr, valStr: string): string =
  ## A name's FIRST assignment declares it, with its type stated. A STATED
  ## type wins outright — this backend already refuses to let D re-infer, so
  ## an author's annotation is exactly the fact it wants.
  let stated = if e.declType != nil: ctx.dDeclType(e.declType) else: ""
  let declT = if stated != "": stated
              else: ctx.declTypeForValue(e.target, copiedValue(e.assignVal))
  if declT == "":
    return dUnsupported("a declaration of '" & e.target.name &
                        "' whose type the checker did not settle")
  declT & " " & e.target.name & " = " & valStr

proc genDAppend(ctx: var DCodegenCtx, e: Expr): string =
  ## `xs += v` — an append, or a str concat, grown in place. ownership_nodes
  ## made the decision; this prints it. D's `~=` on an array grows through
  ## the GC's capacity, so it is amortised where `a ~ b` builds a whole new
  ## array each time — an O(n) loop against an O(n^2) one.
  ## The block growth leaves behind is freed (`rt.tuckPush`), and so are a
  ## `str`'s old bytes when the body owns them (`appendFreesOld`).
  let target = ctx.movedAssignTarget(e.appendTarget)
  let value = ctx.genDExpr(e.appendValue)
  if e.appendsElement and e.appendFilled:   # room reserved before the loop
    "rt.tuckPushFilled(" & target & ", " & value & ")"
  elif e.appendsElement: "rt.tuckPush(" & target & ", " & value & ")"
  elif e.appendFreesOld: "rt.tuckStrAppend(" & target & ", " & value & ")"
  else: target & " ~= " & value

proc genDInPlaceAssign(ctx: var DCodegenCtx, e: Expr): string =
  ## An assignment that updates its target IN PLACE rather than rebinding
  ## it, or "" when this is not one. (An append grown in place is no longer
  ## one of them: it reaches the emitter as `exkAppend`.)
  # A threaded-container call assigned back over its own argument may take
  # it destructively, so it calls the MOVED twin — and the result needs no
  # defensive dup either, since it IS the moved value.
  ctx.genDMovedCall(e)

proc genDRebind(ctx: var DCodegenCtx, e: Expr): string =
  ## The ordinary assignment: a field of the actor, a new local, a register
  ## field's setter, or a plain store — re-validating a field's invariants.
  let valStr = ctx.genDExpr(e.assignVal)
  # A FIELD is never a new local: inside an actor handler `total += n`
  # assigns the singleton's field, so it must not be declared here.
  if ctx.res.isOwnerField(e.target):
    if e.dropsOld: return "rt.tuckReplace(self." & e.target.name & ", " & valStr & ")"
    return "self." & e.target.name & " = " & valStr
  if e.target.kind == exkVar and e.target.name notin ctx.definedVars:
    ctx.definedVars.incl(e.target.name)
    return ctx.genDLocalDecl(e, valStr)
  if e.target.kind == exkField and e.target.receiver != nil and
     e.target.receiver.kind == exkRegisterRef:
    let prefix = registerAccessorPrefix(ctx.module, e.target.receiver.refName,
                                        e.target.fieldName)
    if prefix != "":
      return ctx.pkgQualifierD(registerAccessorOrigin(ctx.module,
               e.target.receiver.refName, e.target.fieldName)) & prefix &
             "_set(" & valStr & ")"
  result = if e.dropsOld:   # the old value is dropped once the new exists
             "rt.tuckReplace(" & ctx.genDAssignTarget(e.target) & ", " & valStr & ")"
           else: ctx.genDAssignTarget(e.target) & " = " & valStr
  # A field assignment is a mutation site and re-validates, exactly as a `..`
  # chain step does — one shared decision so the three backends cannot drift
  # on which sites check. See codegen_common.assignInvariantOwner.
  let owner = assignInvariantOwner(ctx.res, e)
  if owner != "" and ctx.index.hasInvariants(owner):
    result.add(";\n" & "    ".repeat(ctx.indent) & "validate_" & owner & "(" &
               ctx.genDExpr(e.target.receiver) & ")")

proc genDAssign(ctx: var DCodegenCtx, e: Expr): string =
  ## First assignment to a name declares it, with the CHECKER'S type stated
  ## explicitly. `auto x = 0` would make x a 32-bit D int while Tuck (and
  ## the Nim backend's inference) makes it 64-bit — a value past 2^31 then
  ## wraps in one backend and not the other. Verified with dmd; hidden
  ## Nim-ism #2.
  ##
  ## NEVER `auto`, and never `var`: Tuck HAS a typechecker, so every
  ## declaration's type is a fact the compiler already established, and the
  ## emitted code states it. Asking the target compiler to re-infer would
  ## make the two inference algorithms agree by luck — which is exactly how
  ## the 32-bit `auto x = 0` divergence got in. A type this backend cannot
  ## state is a GAP, reported like any other, not a request for D to guess.
  # `let r = {args} someTask` — schedule the task AND await its result. It
  # reads as an ordinary call at the source level, which is the point
  # (spec §9.2): the effect marker is the async annotation, there is no
  # await keyword.
  let bound = ctx.genDBoundTaskCall(e)
  if bound != "": return bound
  let inPlace = ctx.genDInPlaceAssign(e)
  if inPlace != "": return inPlace
  ctx.genDRebind(e)

# --- statements & control flow -------------------------------------------

proc ownsLayoutD(s: Expr): bool =
  ## Constructs that emit their own indentation, braces and newlines.
  s.kind in {exkIf, exkFor, exkWhile, exkBlock, exkMatch, exkSelect, exkDefer,
             exkCritical}

proc genDDroppedResult(ctx: var DCodegenCtx, s: Expr,
                       stmtCode: string): string =
  ## A fallible result DROPPED in statement position (spec 4.9). The checker
  ## recorded the site; here it is captured, tested, and handed to the global
  ## handler.
  ##
  ## No value is fabricated — the result is discarded, not replaced with a
  ## zero, which is what `continue` promises. Under `exit` the handler still
  ## runs first: it is the hook for diagnostics, and the program stops after.
  let tn = ctx.freshName("tuckDrop")
  let site = ctx.res.shortcut(s)
  let handler = unhandledCallee(ctx.res, ctx.module, "rt.")
  var onErr = handler & "(" & tn & ".err, \"" & site & "\");"
  if ctx.errPolicy == "exit":
    onErr.add(" rt.exit(1);")
  ctx.indD & "{ auto " & tn & " = " & stmtCode & ";\n" &
    ctx.indD & "  if (" & tn & ".status != rt.TuckStatus.Ok) { " & onErr &
    " } }\n"

proc genDRoutedStmt(ctx: var DCodegenCtx, s: Expr, stmtCode: string): string =
  ## Route an unanswered error to the global handler.
  ##
  ## Two shapes, because a BINDING is not an expression: capturing
  ## `auto r = f();` in a temp would emit `auto tuckDrop1 = auto r = f();`,
  ## and wrapping it in `{ }` would scope the binding away from the rest of
  ## the block. A binding already names its value, so it is tested in place.
  ##
  ## It is also tested for `.Err` and not `!= .Ok`: a binding only reaches
  ## here as the `!?T` case where `if r.ok:` answered ABSENCE and left the
  ## error open, and an absence the author handled must not fire the handler.
  if s == nil or s.kind != exkAssign or s.target == nil or
     s.target.kind != exkVar:
    return ctx.genDDroppedResult(s, stmtCode)
  let site = ctx.res.shortcut(s)
  let name = s.target.name
  let handler = unhandledCallee(ctx.res, ctx.module, "rt.")
  var onErr = handler & "(" & name & ".err, \"" & site & "\");"
  if ctx.errPolicy == "exit":
    onErr.add(" rt.exit(1);")
  ctx.indD & stmtCode & ";\n" &
    ctx.indD & "if (" & name & ".status == rt.TuckStatus.Err) { " & onErr &
    " }\n"

proc genDStmt*(ctx: var DCodegenCtx, s: Expr): string =
  ## One statement inside a block: indent + expression + `;`, except the
  ## constructs that lay themselves out.
  if s != nil and ctx.res.shortcut(s) != "":
    let code = ctx.genDExpr(s)
    if code != "": return ctx.genDRoutedStmt(s, code)
  # A match reached HERE is a statement by construction — genDStmt only
  # ever runs on a block's own top-level statements, never on a nested
  # expression — so it goes straight to genDMatchStmt, bypassing
  # genDExpr's matchArmsReturn check entirely. That check answers a
  # different question ("do this VALUE match's arms already return,
  # so no further wrapping is needed") and answered it wrong here: arms
  # with no explicit return, in a fn returning void, read as `false` and
  # fell into the value/IIFE form — which then only had room for the
  # arm's FIRST statement, stranding the rest as bare statements outside
  # the switch. Mirrors Odin's genStmt, which has the identical direct
  # dispatch for the identical reason.
  if s != nil and s.kind == exkMatch and s.subject != nil:
    let code = ctx.genDMatchStmt(s)
    if code == "": return ""
    return if code.endsWith("\n"): code else: code & "\n"
  if s != nil and ownsLayoutD(s):
    let code = ctx.genDExpr(s)
    if code == "": return ""
    return if code.endsWith("\n"): code else: code & "\n"
  let code = ctx.genDExpr(s)
  if code == "": return ""
  ctx.indD & code & ";\n"

proc genDBlock*(ctx: var DCodegenCtx, e: Expr): string =
  ## A block's statements, each on its own line at the current indent.
  for s in e.stmts:
    result.add(tagTuckLine(ctx.genDStmt(s), if s == nil: 0 else: s.span.line))

proc genDNested(ctx: var DCodegenCtx, body: Expr): string =
  ## A branch/loop body one level deeper, always brace-wrapped by the caller.
  ## A nested body is its own SCOPE, so a name declared inside it is gone
  ## afterwards. `definedVars` decides declaration-vs-assignment and was keyed
  ## by bare name with no scope: a second `let lead` in a SIBLING branch saw
  ## the name present and emitted an assignment to a variable the first branch
  ## had taken out of scope. Restoring the set makes emitted scoping match
  ## Tuck's — the codegen twin of the checker's name-keyed shadow bug.
  let savedVars = ctx.definedVars
  ctx.indent += 1
  result = if body == nil: ""
           elif body.kind == exkBlock: ctx.genDBlock(body)
           else: ctx.genDStmt(body)
  ctx.indent -= 1
  ctx.definedVars = savedVars

proc genDIf(ctx: var DCodegenCtx, e: Expr): string =
  ## An `if`: a ternary in value position, otherwise a statement with its
  ## `elif` chain folded into `} else if (...)`.
  if isValueIf(e):
    return "(" & ctx.genDExpr(e.cond) & " ? " & ctx.genDExpr(e.thenBranch) &
           " : " & ctx.genDExpr(e.elseBranch) & ")"
  let ind = ctx.indD
  result = ind & "if (" & ctx.genDExpr(e.cond) & ") {\n" &
           ctx.genDNested(e.thenBranch)
  if e.elseBranch != nil:
    if e.elseBranch.kind == exkIf:
      # `elif` chain: fold into `} else if (...)` rather than nesting.
      let elseCode = ctx.genDIf(e.elseBranch)
      result.add(ind & "} else " & elseCode.strip(chars = {' '}, trailing = false))
      return
    result.add(ind & "} else {\n" & ctx.genDNested(e.elseBranch))
  result.add(ind & "}")

proc genDDefer(ctx: var DCodegenCtx, e: Expr): string =
  ## `defer:` (spec §7.4). D spells scope exit `scope(exit)` — the same
  ## construct under a different name, and LIFO like the other two. D also has
  ## `scope(success)` and `scope(failure)`; Tuck's defer is the unconditional
  ## one, so `scope(exit)` is the exact match and not an approximation. One
  ## the ownership rules made releases what a place owns, on one line.
  if e.deferBody == nil: return ""
  let ind = ctx.indD
  if e.deferReleases and e.deferBody.stmts.len == 1:
    return ind & "scope(exit) " & ctx.genDExpr(e.deferBody.stmts[0]) & ";"
  ind & "scope(exit) {\n" & ctx.genDNested(e.deferBody) & ind & "}"

proc genDCritical(ctx: var DCodegenCtx, e: Expr): string =
  ## `critical:` — a braced scope whose `scope(exit)` restores the interrupt
  ## mask that enter saved, on every exit. Restoring the saved state rather
  ## than unmasking is what makes a nested block safe.
  if e.criticalBody == nil: return ""
  let ind = ctx.indD
  let saved = "tuckCs" & $uint32(e.id)
  let inner = ind & "    "
  # A priority ceiling (bare-metal roadmap 2.4), on a board: BASEPRI at the
  # ceiling, as the Nim emitter does there.
  let ceil = if metalBuild and e.id in ctx.res.criticalCeilings:
               "At(" & $ctx.res.criticalCeilings[e.id] & ")" else: "()"
  ind & "{\n" &
    inner & "auto " & saved & " = rt.tuckCriticalEnter" & ceil & ";\n" &
    inner & "scope(exit) rt.tuckCriticalExit" & (if ceil == "()": "(" else: "At(") &
    saved & ");\n" &
    ctx.genDNested(e.criticalBody) & ind & "}\n"

proc genDWhile(ctx: var DCodegenCtx, e: Expr): string =
  ## A `while` loop; a condition-less `loop` is `while (true)`.
  let cond = if e.whileCond == nil: "true" else: ctx.genDExpr(e.whileCond)
  ctx.indD & "while (" & cond & ") {\n" & ctx.genDNested(e.whileBody) &
    ctx.indD & "}"

proc dForVars(e: Expr): string =
  ## `for idx, item in xs:` — D's foreach yields the index natively, in the
  ## same (index, value) order.
  if e.iter != nil and e.iter.kind == pkTuple and e.iter.elems.len == 2:
    genPatternStr(e.iter.elems[0]) & ", " & genPatternStr(e.iter.elems[1])
  else: genPatternStr(e.iter)

proc genDFor(ctx: var DCodegenCtx, e: Expr): string =
  ## foreach over a range or a value. D ranges are exclusive; the inclusive
  ## Tuck range adds one to the upper bound.
  var iterStr: string
  if e.iterable != nil and e.iterable.kind == exkBinary and
     e.iterable.binOp in {boRangeIncl, boRangeExcl}:
    let lo = ctx.genDExpr(e.iterable.left)
    let hi = ctx.genDExpr(e.iterable.right)
    iterStr = lo & " .. " & (if e.iterable.binOp == boRangeIncl: hi & " + 1"
                             else: hi)
  else:
    iterStr = ctx.genDExpr(e.iterable)
  var reserve = ""
  if e.fillTargets.len > 0:     # a counted loop that pushes: room first (#210)
    let r = e.iterable
    let n = if r.kind == exkVar: "(" & ctx.genDExpr(r) & ").length"
            else: "(" & ctx.genDExpr(r.right) & " - " & ctx.genDExpr(r.left) &
                  (if r.binOp == boRangeIncl: " + 1)" else: ")")
    for t in e.fillTargets:
      reserve.add ctx.indD & "rt.tuckReserve(" & ctx.movedAssignTarget(t) & ", " & n & ");\n"
  let guards = loopGuards(e)
  if guards.len == 0:
    return reserve & ctx.indD & "foreach (" & dForVars(e) & "; " & iterStr & ") {\n" &
      ctx.genDNested(e.body) & ctx.indD & "}"
  # Its accesses are proved in range before the loop: an unchecked copy under
  # the guard, the original (checked) otherwise (bounds_guard).
  let r = e.iterable
  let lo = ctx.genDExpr(r.left)
  let hi = "(" & ctx.genDExpr(r.right) & (if r.binOp == boRangeIncl: " + 1)" else: ")")
  var conds: seq[string]
  for g in guards:
    let inv = if g.inv == nil: "0" else: ctx.genDExpr(g.inv)
    conds.add "(" & lo & " + " & inv & " + " & $g.lo & " >= 0) && (" & hi &
              " + " & inv & " + " & $g.hi & " <= cast(long)(" &
              ctx.genDExpr(g.recv) & ").length)"
  let outer = ctx.indD
  let head = "foreach (" & dForVars(e) & "; " & iterStr & ") {\n"
  inc ctx.indent
  ctx.fastLoops.incl e.id
  let fast = ctx.indD & head & ctx.genDNested(e.body) & ctx.indD & "}"
  ctx.fastLoops.excl e.id
  let slow = ctx.indD & head & ctx.genDNested(e.body) & ctx.indD & "}"
  dec ctx.indent
  reserve & outer & "if (" & conds.join(" && ") & ") {\n" & fast & "\n" & outer &
    "} else {\n" & slow & "\n" & outer & "}"

proc genDFill(ctx: var DCodegenCtx, e: Expr): string =
  ## `[v; N]` (R8): `rt.tuckFill`, whose `T[N] r = v` is D's block
  ## initialisation — for a zero, the zeroed storage.
  let t = ctx.dType(fillElemType(ctx.res, e))
  "rt.tuckFill!(" & t & ", " & ctx.genDExpr(e.fillCount) & ")(cast(" & t &
    ")(" & ctx.genDExpr(e.fillValue) & "))"

proc genDList(ctx: var DCodegenCtx, e: Expr): string =
  ## A list literal as a D array literal.
  var parts: seq[string]
  for item in e.items: parts.add(ctx.genDExpr(item))
  # Through the runtime, so the block comes from the arena rather than the
  # collector's allocator (about 340 instructions a literal).
  if parts.len == 0 or ctx.res.typeFor(e).isFixedArray: return "[" & parts.join(", ") & "]"
  # The element type is named: a list of integer literals bound for a ulong[]
  # would otherwise be inferred long[] by the template.
  let elem = seqElem(ctx.res.typeFor(e))
  var ty = ""
  if elem != nil:
    let t = ctx.dType(elem)
    ty = "!(" & t & ")"
    # Number literals carry their own D type (`5L` is long); cast each to the
    # element's, as the implicit conversion of a typed array literal did.
    if elem.kind == tkNamed and elem.name in ["int", "i8", "i16", "i32", "i64",
         "u8", "u16", "u32", "u64", "usize", "f32", "f64"]:
      for i in 0 ..< parts.len: parts[i] = "cast(" & t & ")(" & parts[i] & ")"
  "rt.tuckSeqOf" & ty & "([" & parts.join(", ") & "])"

proc dPatternStr(ctx: var DCodegenCtx, pat: Pattern): string =
  ## One arm's pattern as a D case label. A bare tag qualifies to its enum;
  ## a literal stands as written.
  let raw = genPatternStr(pat)
  # `match r.err:` dispatches on the u16 CODE the carrier holds, so an arm
  # naming a variant of an error enum is the folded code, not the enum tag —
  # `case E.Empty:` reached dmd as "undefined identifier `E`" (the type is
  # emitted as `tuck_E`, and the subject is not of it anyway). Same treatment
  # the Odin backend already gives it; nothing caught it because the only
  # error match in the corpus was built on Nim alone.
  if pat != nil and pat.kind == pkVar and "." in pat.name:
    let dot = pat.name.find(".")
    return ctx.errCodeArg(errNameFor(ctx.module, ctx.moduleName,
                                     pat.name[0 ..< dot],
                                     pat.name[dot + 1 .. ^1]))
  let tag = ctx.qualifyEnumTag(raw)
  if tag != "": tag else: raw

proc dMatchSubject(ctx: var DCodegenCtx, e: Expr): string =
  ## A PAYLOAD sum emits as a tagged struct, so a match dispatches on the
  ## discriminant. A payload-free sum is a plain enum and matches directly.
  let base = ctx.genDExpr(e.subject)
  if payloadSumTypeName(ctx.module, ctx.res.typeFor(e.subject)) != "":
    base & ".kind"
  else: base

proc endsInExit(body: Expr): bool =
  ## Does an arm body's last statement leave the fn — a `return`, or an error
  ## raise (which D emits as a `return`)? A `break;` after one would be
  ## unreachable. Read off the AST: this used to be decided by scanning the
  ## emitted TEXT for a trailing `return`.
  var last = body
  while last != nil and last.kind == exkBlock and last.stmts.len > 0:
    last = last.stmts[^1]
  last != nil and last.kind in {exkReturn, exkRaise}

proc genDMatchArm(ctx: var DCodegenCtx, arm: MatchArm, narrowKey = ""): string =
  ## `case LABEL:` plus its body, indented one level in. Every arm breaks:
  ## D switch cases fall through by default where Tuck's arms never do, so
  ## the break is the semantics, not decoration. (A body ending in `return`
  ## makes it unreachable, so it is omitted there.)
  let label = ctx.dPatternStr(arm.pattern)
  let isWild = arm.pattern != nil and arm.pattern.kind == pkWild
  let head = if isWild: ctx.indD & "default:\n"
             else: ctx.indD & "case " & label & ":\n"
  # A variant pattern narrows the subject's storage for the arm body:
  # `v.field` must read the MATCHED variant's union member, not whichever
  # variant happens to declare `field` first (see codegen.nim's twin fix).
  var narrowed = false
  if narrowKey != "" and not isWild and arm.pattern.kind == pkVar and
     "." notin arm.pattern.name:
    ctx.matchNarrowed[narrowKey] = arm.pattern.name
    narrowed = true
  let body = ctx.genDNested(arm.body)
  if narrowed: ctx.matchNarrowed.del(narrowKey)
  let needsBreak = not endsInExit(arm.body)
  ctx.indent += 1
  let brk = if needsBreak: ctx.indD & "break;\n" else: ""
  ctx.indent -= 1
  head & body & brk

proc hasWildArm(e: Expr): bool =
  ## Does the match have a `_` arm? That arm becomes `default:`, which D's
  ## `final switch` rejects, so such a match emits a plain `switch`.
  for arm in e.arms:
    if arm.pattern != nil and arm.pattern.kind == pkWild: return true
  false

proc isErrMatch(e: Expr): bool =
  ## `match r.err:` — the arms name variants of an error enum, and the
  ## subject is the u16 code the carrier holds, not an enum value.
  for arm in e.arms:
    if arm.pattern != nil and arm.pattern.kind == pkVar and
       "." in arm.pattern.name: return true
  false

proc genDMatchStmt(ctx: var DCodegenCtx, e: Expr): string =
  ## `final switch` — D's own exhaustiveness check, which is exactly the
  ## guarantee Tuck's match makes, so the compiler re-verifies the arm set
  ## rather than the emitter trusting it. An arm set WITH a wildcard cannot
  ## be `final` (D rejects a default there), so those emit a plain switch.
  if e.subject == nil: return dUnsupported("decision table (T24)")
  let savedHint = tagOwnerHint
  tagOwnerHint = hintOf(ctx.res.typeFor(e.subject))
  defer: tagOwnerHint = savedHint
  # An error match dispatches on a u16, and `final switch` is enum-only in D
  # — so it is a plain switch, which then REQUIRES a default arm.
  let errM = isErrMatch(e)
  let kw = if hasWildArm(e) or errM: "switch" else: "final switch"
  let narrowKey = ctx.genDExpr(e.subject)
  result = ctx.indD & kw & " (" & ctx.dMatchSubject(e) & ") {\n"
  for arm in e.arms:
    result.add(ctx.genDMatchArm(arm, narrowKey))
  if errM and not hasWildArm(e):
    ctx.indent += 1
    result.add(ctx.indD & "default: break;  // no arm; the fn falls through\n")
    ctx.indent -= 1
  result.add(ctx.indD & "}")

proc genDMatchExpr(ctx: var DCodegenCtx, e: Expr): string =
  ## A match in VALUE position. D has no switch-expression, so the arms go
  ## into an immediately-called lambda — which, unlike Odin's chained
  ## ternary, keeps the exhaustiveness check and reads as the same table the
  ## statement form does.
  if e.subject == nil: return dUnsupported("decision table in value position")
  let savedHint = tagOwnerHint
  tagOwnerHint = hintOf(ctx.res.typeFor(e.subject))
  defer: tagOwnerHint = savedHint
  let kw = if hasWildArm(e): "switch" else: "final switch"
  let subj = ctx.dMatchSubject(e)
  let narrowKey = ctx.genDExpr(e.subject)
  let saved = ctx.indent
  ctx.indent = 1
  var arms = ""
  for arm in e.arms:
    let label = ctx.dPatternStr(arm.pattern)
    let isWild = arm.pattern != nil and arm.pattern.kind == pkWild
    let head = if isWild: ctx.indD & "default: "
               else: ctx.indD & "case " & label & ": "
    var narrowed = false
    if not isWild and arm.pattern.kind == pkVar and "." notin arm.pattern.name:
      ctx.matchNarrowed[narrowKey] = arm.pattern.name
      narrowed = true
    let armBody = ctx.genDExpr(arm.body)
    if narrowed: ctx.matchNarrowed.del(narrowKey)
    arms.add(head & "return " & armBody & ";\n")
  ctx.indent = saved
  "(() { " & kw & " (" & subj & ") {\n" & arms &
    ctx.indD & "} })()"

proc genDSend(ctx: var DCodegenCtx, e: Expr): string =
  ## `Actor send handler {payload}` — enqueue on the singleton's mailbox and
  ## wake it. Fire-and-forget with no reply channel (spec 9.1): a caller that
  ## wants a value polls a public field through waitUntil.
  var sendArgs: seq[string]
  if e.sendPayload != nil and e.sendPayload.kind == exkStruct:
    for f in e.sendPayload.fields:
      sendArgs.add(ctx.genDExpr(f.value))
  let sep = if sendArgs.len > 0: ", " else: ""
  let pre = ctx.dActorPkg(e.sendActor)
  pre & "send" & e.sendHandler.capitalize() & "_" & e.sendActor & "(" & pre &
    actorSingletonName(e.sendActor) & sep & sendArgs.join(", ") & ")"

proc dSelectTimeoutMs(ctx: var DCodegenCtx, arm: SelectArm): string =
  ## The `timeout` arm's deadline as a plain int-of-milliseconds expression.
  ## Mirrors the Nim/Odin backends' selectTimeoutMs exactly: `timeout {5.ms}`
  ## unwraps its single-field payload; a bare `timeout 30` is already a
  ## literal and passes through untouched.
  ctx.genDExpr(soleFieldValue(arm.arg))

proc genDSelect(ctx: var DCodegenCtx, e: Expr): string =
  ## Task `on select` (spec §9.3): a `read <fd>` arm racing a `timeout <ms>`
  ## arm via rt.tuckAwaitReadOrTimeout — true means the fd won (run the read
  ## body), false means the deadline won. Mirrors codegen_odin.nim's
  ## genOdinSelect. rt.tuckAwaitReadOrTimeout takes Tuck `int` (D `long`)
  ## for both fd and timeoutMs, so no narrowing cast is needed here — the
  ## narrowing to a real C `int` happens inside tuck_coro.d, once, at the
  ## syscall boundary.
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
  if readArm != nil and timeoutArm == nil:
    return ctx.indD & "rt.tuckAwaitRead(" & ctx.genDExpr(readArm.arg) &
           ");\n" & ctx.genDNested(readArm.body)
  if timeoutArm != nil and readArm == nil:
    return ctx.indD & "rt.tuckSleep(" & ctx.dSelectTimeoutMs(timeoutArm[]) &
           ");\n" & ctx.genDNested(timeoutArm.body)
  if readArm == nil or timeoutArm == nil:
    return ctx.indD & "// select: no lowerable arm (checker should have refused)\n"
  let fd = ctx.genDExpr(readArm.arg)
  let ms = ctx.dSelectTimeoutMs(timeoutArm[])
  let readBody = ctx.genDNested(readArm.body)
  let toBody = ctx.genDNested(timeoutArm.body)
  ctx.indD & "if (rt.tuckAwaitReadOrTimeout(" & fd & ", " & ms & ")) {\n" &
    readBody & ctx.indD & "} else {\n" & toBody & ctx.indD & "}\n"

proc genDExpr*(ctx: var DCodegenCtx, e: Expr): string =
  ## The D backend's expression dispatch. Interface wraps and fn-refs (which
  ## need `&`) are handled before the kind; every ExprKind has an arm, so a new
  ## kind fails to compile here until D handles it.
  if e == nil: return ""
  # A concrete value entering an interface slot is copied into the variant
  # at THIS site — the checker marked it (spec 5.3).
  let w = ctx.res.wrapOf(e)
  if w.objName != "" and e.kind in {exkVar, exkCall, exkIfacePayload}:
    return ctx.genDInterfaceWrap(e, w)
  # A fn used as a VALUE needs `&` in D, whichever way it was written —
  # checked here, where exkVar and exkQualified both pass through.
  if e.kind in {exkVar, exkQualified} and ctx.isFnRefD(e):
    let name = if e.kind == exkVar: ctx.genDVarName(e) else: ctx.genDQualified(e)
    return "&" & name
  case e.kind
  of exkLit: ctx.genDLitTyped(e)
  of exkVar: ctx.genDVarName(e)
  of exkActorRef, exkRegisterRef, exkBufferRef, exkRegistryRef, exkPoolRef, exkSlabRef, exkArenaRef,
     exkMixinRef:
    e.refName
  of exkLatestIs:
    # The slot is a value, zeroed until the first raise, hence the flag.
    let reg = e.latestReg.refName
    let pre = ctx.pkgQualifierD(declOrigin(ctx.module, ctx.realModules, reg,
                                           {dkRegistry}))
    "(" & pre & latestRaisedName(reg) & " && " & pre & "latest" & reg & "." &
      TagField & " == " & pre & reg & "Kind." & e.latestEvent & ")"
  of exkField: ctx.genDField(e)
  of exkQualified: ctx.genDQualified(e)
  of exkStruct: ctx.genDStructLit(e)
  of exkList: ctx.genDList(e)
  of exkFill: ctx.genDFill(e)
  of exkBracket, exkBracketAssign:
    # Indexing resolved to an at()/setAt() call by the checker; a type
    # application never reaches codegen (mirrors both other backends).
    ctx.genDBracket(e)
  of exkCall: ctx.genDCall(e)
  of exkCombinator: ctx.genDCombinator(e)
  of exkChain:
    raiseAssert "codegen_d: a `..` chain reached the emitter; " &
      "lowering_chains rewrites every one into statements"
  of exkBinary: ctx.genDBinary(e)
  of exkUnary: ctx.genDUnary(e)
  of exkCast: ctx.genDCast(e)
  of exkBlock: ctx.genDBlock(e)
  of exkIf: ctx.genDIf(e)
  of exkMatch:
    if matchArmsReturn(e): ctx.genDMatchStmt(e) else: ctx.genDMatchExpr(e)
  of exkFor: ctx.genDFor(e)
  of exkWhile: ctx.genDWhile(e)
  of exkBreak: ctx.frameJumps.getOrDefault(cast[pointer](e), "break")
  of exkContinue: ctx.frameJumps.getOrDefault(cast[pointer](e), "continue")
  of exkAssign: ctx.genDAssign(e)
  of exkAppend: ctx.genDAppend(e)
  of exkCopy: ctx.genDCopy(e)
  # The program frees (the collector does not run): a drop walks what the
  # place owns (`rt.tuckDrop`); a reset leaves it empty after a move.
  of exkDrop: "rt.tuckDrop(" & ctx.genDExpr(e.dropped) & ")"
  of exkReset:
    let place = ctx.genDAssignTarget(e.resetPlace)
    place & " = typeof(" & place & ").init"
  of exkReturn: ctx.frameReturnD(ctx.genDReturn(e))
  of exkRaise: ctx.frameReturnD(ctx.genDRaise(e))
  of exkDiscard:
    # D already allows an expression statement's value to go unused, no
    # keyword needed — the identical construct to Tuck's `discard <expr>`.
    # A bare `discard` has nothing to drop, so it emits nothing.
    # ...except a bare name: dmd rejects `tmp;` ("has no effect"), and the
    # ownership pass leaves exactly that when the discarded value was bound to
    # a temporary it will drop at scope exit (A77).
    if e.discardVal == nil: ""
    elif e.discardVal.kind == exkVar: "cast(void) " & ctx.genDExpr(e.discardVal)
    else: ctx.genDExpr(e.discardVal)
  of exkTripleDot: ""   # `...` outside a fn body: a no-op statement
  of exkEnter:          # a protocol state move: the run-time shadow follows it
    if e.partSlot == 0: ""
    else: "rt.tuckPartEnter(" & $(e.partSlot - 1) & ", " & $e.stateCode & ")"
  of exkShareRef: "(*cast(" & dShareType(e.shareType) & "*)&rt.tuckShares[" & $e.shareSlot & "])"
  of exkRestart: ""                 # lowered before checking (system_super)
  of exkHandover: "rt.tuckHandover()"   # a barrier: the other side sees every write
  of exkStateIs: "rt.tuckPartIs(" & $max(e.partSlot - 1, 0) & ", " & $e.stateCode & ")"
  of exkImport: ""   # imports are assembled by dImports from realModules
  of exkIfaceCall: ctx.genDIfaceCall(e)
  of exkIfaceIs:
    # `| Flac f ->`'s test: the interface value's tag (lowering_iface).
    "(" & ctx.genDExpr(e.tagSubject) & ".tag == " & ctx.importPrefixD(e.tagIface) &
      e.tagIface & "Tag." &
      e.tagIface & "_is_" & e.tagObject & ")"
  of exkIfacePayload:
    ctx.genDExpr(e.tagSubject) & "." & e.tagObject & "Val"
  of exkWrapOk:
    # A plain value into a `?T` place (lowering_optional), instantiated
    # explicitly so a literal takes T rather than its own default type.
    "rt.tok!(" & ctx.dType(e.optInner) & ")(" & ctx.genDExpr(e.optValue) & ")"
  of exkAbsent: "rt.tnone!(" & ctx.dType(e.optInner) & ")()"
  of exkPoolOp: ctx.genDPoolOp(e)
  of exkSlabOp: ctx.genDSlabOp(e)
  of exkArenaReset:
    let q = ctx.dArena(e.arenaRef.refName)
    q[0 ..< q.len - e.arenaRef.refName.len] & arenaResetProc(e.arenaRef.refName) & "()"
  of exkSlabCell:
    # The value in the cell a reference names (lowering_slab), checked.
    slabCellValue(ctx.dSlab(e.cellSlab.refName), ctx.genDExpr(e.cellRef), "rt.")
  of exkOrdinal:
    # A cast, for an enum and a bool alike: D converts both to their ordinal.
    "cast(long)(" & ctx.genDExpr(e.ordinalOf) & ")"
  of exkValidate:
    "validate_" & ctx.res.typeFor(e.validated).name & "(" &
      ctx.genDExpr(e.validated) & ")"
  of exkSend: ctx.genDSend(e)
  of exkSelect: ctx.genDSelect(e)
  of exkCritical: ctx.genDCritical(e)
  of exkDefer: ctx.genDDefer(e)
  of exkFinish:
    "rt.finishResource(" & resourceTableName(e.finishKind) & ", " &
      ctx.genDExpr(e.finishHandle) & ")"
  of exkAcquire:
    "rt.acquireResource(" & resourceTableName(e.acquireKind) & ", cast(long)(" &
      ctx.genDExpr(e.acquireRef) & "), " & escape(acquireSite(e, ctx.moduleName)) & ")"

# --------------------------------------------------------- declarations --

proc genDParams*(ctx: var DCodegenCtx, params: seq[Param],
                refSelf = false): string =
  ## `refSelf`: inside an object member, `self` is D's `ref` — the identical
  ## construct to the `self: var T` the Nim backend emits (verified: two
  ## bumps on one var really accumulate there, so the mutation must reach
  ## the caller's value).
  var parts: seq[string]
  for p in params:
    if refSelf and p.name == "self":
      parts.add("ref " & ctx.dType(p.typ) & " " & p.name)
    else:
      parts.add(ctx.dType(p.typ) & " " & p.name)
  parts.join(", ")

proc genDStmtOrBlock*(ctx: var DCodegenCtx, body: Expr): string =
  ## A body that may be a block or one statement, emitted at the current
  ## indent.
  if body == nil: return ""
  if body.kind == exkBlock: ctx.genDBlock(body)
  else: ctx.genDStmt(body)

