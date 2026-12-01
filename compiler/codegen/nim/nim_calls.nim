# compiler/codegen/nim/nim_calls.nim
#
# Calls and construction: a call's callee and arguments, record and sum
# constructors, combinators (renderShape), spawns and task assignment,
# interface calls, field access.

import std/[strutils, sets, tables, options]
import ../../[bounds_guard, ast, resolution, ast_query, codegen_common, record_shape, concurrency]
import ./nim_type, ./nim_ctx

proc renderShape(ctx: var CodegenCtx, s: RecordShape, tag: string): string =
  ## The four record combinators — bake / with / alias / merge — share one
  ## emitter. What each PRODUCES is decided in record_shape.nim, in terms no
  ## target knows about; all that is left here is how Nim spells a constructor
  ## call and a field access. This was four procs, and their Odin and D twins
  ## were eight more.
  ##
  ## Nim's structural shape is an anonymous tuple, so ckStructural ignores the
  ## declared field list the other two backends use to name a struct.
  ##
  ## A non-var receiver is bound to a temp first (`tag` names it), so it is
  ## evaluated once however many fields read it.
  if s.ctor == ckPassThrough: return ctx.genExpr(s.passThrough)
  # A receiver read once per field must not be EVALUATED once per field, so a
  # non-var receiver binds to a temp first. The temps come before the parts,
  # and the invariant temp after, which is the order the hand-written procs
  # allocated them in — the golden corpus pins it.
  var prefix = ""
  var bound: seq[(Expr, string)]
  for r in s.receivers:
    var text = ctx.genExpr(r)
    if r.kind != exkVar:
      let tmp = ctx.freshName(tag)
      prefix.add("let " & tmp & " = " & text & "; ")
      text = tmp
    bound.add (r, text)
  proc textOf(rs: seq[(Expr, string)], want: Expr): string =
    ## The emitted text bound for receiver `want`, or "".
    for (r, text) in rs:
      if r == want: return text
    ""
  var parts: seq[string]
  for f in s.fields:
    let value = case f.src
                of vsExpr: ctx.genExpr(f.value)
                of vsProject: textOf(bound, f.fromExpr) & "." & f.fromField
    parts.add(f.name & ": " & value)
  let ctorName = if s.ctor == ckNamedType: genType(s.namedType) else: ""
  var lit = ctorName & "(" & parts.join(", ") & ")"
  # a rebuilt record is a production site too: its invariants must hold
  if s.invariantsOwed:
    let tmp = ctx.freshName("tuckInv")
    lit = "(let " & tmp & " = " & lit & "; validate(" & tmp & "); " & tmp & ")"
  if prefix == "": lit else: "(" & prefix & lit & ")"

proc genCombinator*(ctx: var CodegenCtx, e: Expr): string =
  ## The tag only names the temps, so the emitted text still says which
  ## combinator produced it.
  let tag = case e.comb
            of ckBake: "tuckBake"
            of ckWith: "tuckWith"
            of ckAlias: "tuckAlias"
            of ckMerge: "tuckMerge"
  ctx.renderShape(shapeOf(ctx.module, ctx.res, e), tag)

proc explodeRecordArg(ctx: var CodegenCtx, e: Expr, calleeStr: string): string =
  ## codegen_common.recordArgFields, printed: `f(p.a, p.b)`, or "" when the
  ## call is not a record variable standing for its payload.
  ##
  ## Type-directed explosion: a record-typed VAR as the whole payload
  ## (`p advance`) explodes to the fn's params by field name, in param order —
  ## same subset matching the checker verified.
  let fields = recordArgFields(ctx.res, ctx.module, e)
  if fields.isNone: return ""
  let recv = ctx.genExpr(e.args[0])
  var parts: seq[string]
  for f in fields.get: parts.add(recv & "." & f)
  calleeStr & "(" & parts.join(", ") & ")"

# {payload} Type.Variant — construction of a payload-carrying sum type
# (object variant: kind enum + per-variant payload tuple). Fieldless-only
# sums are plain Nim enums, where Type.Variant is already valid — returns ""
# and the caller falls through to plain emission.
proc sumVariantCtor(ctx: var CodegenCtx, typeName, variantName: string,
                    payload: Expr): string =
  ## `{payload} Type.Variant` for a payload-carrying sum: the case object with
  ## its `kind` set and the variant's payload tuple in DECLARED field order. ""
  ## for a payload-free sum, whose `Type.Variant` is already valid Nim.
  let found = payloadSumVariant(ctx.module, typeName, variantName)
  if found.isNone: return ""
  let v = found.get
  if v.fields.len == 0 or payload == nil:
    return typeName & "(kind: " & variantName & ")"
  # payload tuple in DECLARED field order
  var parts: seq[string]
  for f in v.fields:
    var valStr = ""
    for pf in payload.fields:
      if pf[0] == f.name: valStr = ctx.genExpr(pf[1])
    parts.add(f.name & ": " & valStr)
  typeName & "(kind: " & variantName & ", " &
    sumPayloadField(variantName) & ": " & sumPayloadType(typeName, variantName) &
    "(" & parts.join(", ") & "))"

proc bangInfo*(t: Type): tuple[wrapped: bool, inner: string, innerT: Type] =
  ## For a `!T`/`?T`/`!?T` type: that it wraps, the payload's Nim type
  ## (`tuple[]` for void) and the payload's Tuck type. Not wrapped otherwise.
  if t != nil and t.kind == tkApp and t.base != nil and t.base.kind == tkNamed and
     t.base.name in ["!", "?", "!?"] and t.args.len == 1:
    let inner = genType(t.args[0])
    return (true, (if inner == "void": "tuple[]" else: inner), t.args[0])
  return (false, "", nil)

# exkCall (module-less overload): record construction (with invariant
# validate() insertion) or plain call.
# Every exkCall, whatever produced it: record and sum-variant construction, the
# alias/bake/merge builtins, payload explosion, and the plain call.
#
# This was two procs — genConstruction for calls straight out of genExpr, genCall
# for ones the checker synthesised (postfix `.fn`, chain steps). They mirrored
# each other closely enough to read as copies, and had drifted: one knew about
# generic instantiation and invariant validation, the other about qualified
# callees and the by-type argument mapping. Fixing "the" bug in the wrong twin
# was easy and silent, so they are one proc now.
proc genericCtorName(ctx: var CodegenCtx, e: Expr, base: string): string =
  ## A generic type: the checker's ty stamp carries the inferred instantiation.
  let t = ctx.res.typeFor(e)
  if t == nil or t.kind != tkApp or t.base == nil or
     t.base.kind != tkNamed or t.base.name != base: return base
  var gparts: seq[string]
  for a in t.args: gparts.add(genType(a))
  base & "[" & gparts.join(", ") & "]"

proc isRecordConstruction(ctx: var CodegenCtx, e: Expr): bool =
  ## Is `e` `{fields} Name` for a record or object `Name` — a construction, not
  ## a call?
  e.args.len == 1 and e.args[0].kind == exkStruct and
    e.callee != nil and e.callee.kind == exkVar and
    ctx.index.isRecordType(e.callee.name)

proc genRecordCtor(ctx: var CodegenCtx, e: Expr): string =
  ## Record construction takes NAMED fields, not positional.
  var parts: seq[string]
  for f in e.args[0].fields:
    parts.add(f.name & ": " & ctx.genExpr(f.value))
  let ctor = ctx.genericCtorName(e, e.callee.name) & "(" & parts.join(", ") & ")"
  if not ctx.index.hasInvariants(e.callee.name): return ctor
  # production site: construction — validate before the value flows on
  let tmp = ctx.freshName("tuckInv")
  "(let " & tmp & " = " & ctor & "; validate(" & tmp & "); " & tmp & ")"

proc asSumVariantCall(ctx: var CodegenCtx, e: Expr): string =
  ## `Type.Variant {payload}` — a kind-tagged construction, not a call.
  if e.callee == nil or e.callee.kind != exkField or
     e.callee.receiver == nil or e.callee.receiver.kind != exkVar: return ""
  let payload = if e.args.len == 1 and e.args[0].kind == exkStruct: e.args[0]
                else: nil
  ctx.sumVariantCtor(e.callee.receiver.name, e.callee.fieldName, payload)

proc genCallArgs*(ctx: var CodegenCtx, e: Expr): seq[string] =
  ## A call's arguments: a payload's as call_args.payloadArgs orders them,
  ## printed; anything else as written.
  let args = if e.isPayloadCall:
               payloadArgs(ctx.res, ctx.module, e)
             else: e.args
  for a in args: result.add(ctx.genExpr(a))

proc genSaturatingCtor(satBase, calleeStr, arg: string): string =
  ## spec 4.1: constructing a [saturating] type clamps instead of wrapping.
  ## The guard runs on a WIDER intermediate, so the value is checked against
  ## the type's real bounds rather than after it has already wrapped.
  let unsigned = satBase.startsWith("uint")
  let widen = if unsigned: "uint64" else: "int64"
  let satFn = if unsigned: "tuckSat" else: "tuckSatI"
  calleeStr & "(" & satFn & "[" & satBase & "](" & widen & "(" & arg & ")))"

proc stacklessHelper*(calleeStr, prefix: string): string =
  ## `mod.task` -> `mod.<prefix>task`: a frame's helpers sit beside it,
  ## exported from the module that declares it (#216).
  let dot = calleeStr.rfind('.')
  if dot < 0: prefix & calleeStr else: calleeStr[0 .. dot] & prefix & calleeStr[dot + 1 .. ^1]

proc genSpawnCall(ctx: var CodegenCtx, calleeStr, callName: string,
                  args: seq[string], task: Decl): string =
  ## Calling a task SCHEDULES it as a coroutine — it runs concurrently, main
  ## drives it via tuckRun (spec §9.2). Fire-and-forget; a result-bound call
  ## is genTaskAssignment's.
  ##
  ## The arguments are evaluated HERE and handed to the job (the rules moved
  ## or copied each one for it): a closure over them would read them later,
  ## after their owner had dropped them. A result nobody awaits is dropped.
  if concurrencyMode == cmStackless:
    # A frame with nowhere for its result: it is dropped when it finishes.
    return "tuckSlReady(addr " & stacklessHelper(calleeStr, "TuckNewˑ") &
           "(nil, nil, nil" & (if args.len > 0: ", " & args.join(", ") else: "") & ").tuckHdr)"
  let spawn = if taskRetType(task) == "void": "tuckSpawnJob"
              else: "tuckSpawnJobDrop"
  spawn & "(" & callName & (if args.len > 0: ", " & args.join(", ") else: "") & ")"

proc genValidatedCall(ctx: var CodegenCtx, call: string): string =
  ## Extern boundary: the returned value validates on entry.
  let tmp = ctx.freshName("tuckInv")
  "(let " & tmp & " = " & call & "; validate(" & tmp & "); " & tmp & ")"

proc genPlainCall(ctx: var CodegenCtx, calleeStr: string,
                  args: seq[string], callee: Decl = nil): string =
  ## An ordinary call, wrapped by whatever the callee is: a spawned task, an
  ## invariant-validating extern, or neither.
  ##
  ## extern [emit: "..."] renames the emitted call to the real runtime/C proc.
  ##
  ## `callee` is the DECLARATION the call reaches (ast_query.calleeDecl), and
  ## what it is comes from there. It used to come from the printed name, asked
  ## of tables keyed by bare name: `ea::conv` printed as `ea.conv`, which no
  ## table held, so its `[emit:]` was dropped, and two modules' externs of
  ## one name shared whichever emit was filed last (audit M13). The task test
  ## below is still by name: an imported task is not spawnable yet (M21).
  let emitName = if callee != nil and callee.isExtern and callee.externEmit != "":
                   callee.externEmit
                 else: ctx.externEmitName(calleeStr)
  # A PRIMITIVE conversion — `{value: n} u64` — names a Tuck type, and the
  # backend's name for it is not the same word: `u64(n)` reached Nim as an
  # undeclared identifier because Nim spells it `uint64`. The same table
  # genType uses answers it; nimPrimitive returns its argument unchanged for
  # anything that is not a primitive, so a fn named like a type is unaffected.
  let prim = nimPrimitive(calleeStr)
  let callName = if emitName != "": emitName
                 elif ctx.isRuntimeExtern(calleeStr): "tuck_rt." & calleeStr
                 elif nimRtCallee(calleeStr) != calleeStr: nimRtCallee(calleeStr)
                 elif prim != calleeStr: prim
                 else: calleeStr
  let call = callName & "(" & args.join(", ") & ")"
  if callee != nil and callee.kind == dkTask:
    return ctx.genSpawnCall(calleeStr, callName, args, callee)
  if ctx.index.externInvRet(calleeStr) != "": return ctx.genValidatedCall(call)
  call

proc genCallWithArgs(ctx: var CodegenCtx, calleeStr: string,
                     args: seq[string], callee: Decl = nil): string =
  ## The emission forms, once the arguments are built.
  let satBase = ctx.saturatingBase(calleeStr)
  if satBase != "" and args.len == 1:
    return genSaturatingCtor(satBase, calleeStr, args[0])
  ctx.genPlainCall(calleeStr, args, callee)

proc withTypeArgs(ctx: CodegenCtx, calleeStr: string, e: Expr): string =
  ## `tuck_firstOf` -> `tuck_firstOf[tuck_Row, int]` when the checker recorded
  ## type arguments for this call. It does so only where no backend can infer
  ## them — a type param mentioned by no parameter — so the explicit form
  ## appears exactly where Nim would otherwise say "cannot instantiate".
  let targs = ctx.res.callTypeArgsFor(e)
  if targs.len == 0: return calleeStr
  var parts: seq[string]
  for t in targs: parts.add(genType(t))
  calleeStr & "[" & parts.join(", ") & "]"

proc genActorMember(ctx: var CodegenCtx, e: Expr): string =
  ## `Actor.waitUntil {pred: :p}` -> `tuckWaitOn(<Actor>Slot, p)`; `pingUs` and
  ## `alive` the same way (ActorMembers).
  ##
  ## The checker rewrote the member call into `member(<actorRef>, arg)`
  ## (asStaticMemberCall), so the actor is still named in arg 0 and codegen
  ## routes it to THAT actor's slot. Same shape as `Pool.acquire` reaching the
  ## runtime's acquire: the member name belongs to the ACTOR surface, not to a
  ## library the compiler had to learn by name.
  let rt = actorMemberRt(e)
  if rt == "": return ""
  rt & "(" & actorSlotName(e.args[0].refName) & ", " &
    ctx.genExpr(e.args[1]) & ")"

proc genConstruction(ctx: var CodegenCtx, e: Expr): string =
  ## Every exkCall, whatever produced it: `waitOn`, record construction, a sum
  ## variant, a member or combinator call, else a plain call with its
  ## arguments in parameter order and any explicit type arguments.
  let actorBuiltin = ctx.genActorMember(e)
  if actorBuiltin != "": return actorBuiltin
  if ctx.isRecordConstruction(e): return ctx.genRecordCtor(e)
  let variant = ctx.asSumVariantCall(e)
  if variant != "": return variant
  let actorMember = actorMemberCallee(ctx.res, e)
  if actorMember != "":
    # The actor's own member fn (A24): `self` is the state this handler or
    # member already holds.
    return actorMember & "(" & (@["self"] & ctx.genCallArgs(e)).join(", ") & ")"
  var calleeStr = ctx.genExpr(e.callee)
  # A member call emits QUALIFIED, matching the declaration. Derived from the
  # RECEIVER's type rather than the callee's name, because the name alone
  # cannot say which fn is meant once a top-level fn shares it (#50).
  let member = memberCallee(ctx.res, ctx.module, e)
  if member != "": calleeStr = member
  let combinator = ctx.explodeRecordArg(e, calleeStr)
  if combinator != "": return combinator
  let args = ctx.genCallArgs(e)
  ctx.genCallWithArgs(ctx.withTypeArgs(calleeStr, e), args,
                      calleeDecl(ctx.res, ctx.module, e))

proc genIfaceCall*(ctx: var CodegenCtx, e: Expr, ind: string): string =
  ## A call through an interface value, lowered (lowering_iface): a `case` on
  ## the tag, each arm naming the payload and printing the member call the
  ## lowering built. A case EXPRESSION, so it composes anywhere a value is
  ## expected.
  ##
  ## The name is an ALIAS of the payload (a template), not a variable holding
  ## a copy: a member that changes its object (`self: var T`) then changes the
  ## interface value's own payload in place, which is what the interface value
  ## owning its data means, and nothing is copied that would have to be
  ## dropped (under `--mm:none` a `var` binding deep-copies).
  let recv = ctx.genExpr(e.dispatchRecv)
  var arms: seq[string]
  for arm in e.dispatchArms:
    let payload = recv & "." & arm.satisfier & "Val"
    let body = ind & "    template " & arm.bindName & ": untyped {.used.} = " &
               payload & "\n" & ind & "    " & ctx.genExpr(arm.call)
    arms.add(ind & "  of " & e.dispatchIface & "_is_" & arm.satisfier & ":\n" &
             body)
  if arms.len == 0: return ""
  "(block:\n" & ind & "  case " & recv & ".tag\n" & arms.join("\n") & ")"

proc genTypeVariantCtor(ctx: var CodegenCtx, e: Expr): string =
  ## Bare Type.Variant of a payload sum when receiver is exkVar.
  if e.receiver == nil or e.receiver.kind != exkVar: return ""
  ctx.sumVariantCtor(e.receiver.name, e.fieldName, e.dotArg)

proc genPayloadSumField(ctx: var CodegenCtx, e: Expr): string =
  ## Field access on a payload sum, accounting for narrowing in match arms.
  let sumName = payloadSumTypeName(ctx.module, ctx.res.typeFor(e.receiver))
  if sumName == "": return ""
  let receiverStr = ctx.genExpr(e.receiver)
  var owner = ""
  if ctx.matchNarrowed.hasKey(receiverStr): owner = ctx.matchNarrowed[receiverStr]
  if owner == "": owner = variantOwningField(ctx.module, sumName, e.fieldName)
  if owner != "":
    return receiverStr & "." & sumPayloadField(owner) & "." & e.fieldName
  ""

proc bufferOrLeaseField(ctx: var CodegenCtx, e: Expr): string =
  ## A buffer's `.address` / `.lend` (its address as a number, behind a
  ## barrier) and `.len` (N); a Lease's fields. "" for any other receiver.
  if e.receiver == nil: return ""
  if e.receiver.kind == exkBufferRef:
    if e.fieldName in ["address", "lend"]:
      return "tuckBufferAddress(" & e.receiver.refName & ")"
    return e.receiver.refName & ".len"
  let recvT = ctx.res.typeFor(e.receiver)
  if recvT != nil and recvT.kind == tkNamed and recvT.name == "Lease":
    # a Lease IS the address; release is a barrier (the CPU then sees what
    # the transfer wrote)
    if e.fieldName == "release": return "tuckLeaseRelease(" & ctx.genExpr(e.receiver) & ")"
    return ctx.genExpr(e.receiver)
  ""

proc genFieldAccess*(ctx: var CodegenCtx, e: Expr, ind: string): string =
  ## A `.name` access: a payload field, interface dispatch, a resolved call, a
  ## sum-variant construction, an actor singleton's field, or a plain read.
  if isInputField(e, ctx.currentParams): return e.fieldName
  doAssert ctx.res.ifaceCallOf(e).member == "",
    "codegen: an interface call reached the emitter unlowered (lowering_iface)"
  if ctx.res.hasCall(e):
    let stamped = ctx.res.call(e)
    if stamped.kind != exkCall: return ctx.genExpr(stamped)   # a pool op
    return ctx.genConstruction(stamped)
  let ctor = ctx.genTypeVariantCtor(e)
  if ctor != "": return ctor
  if e.receiver != nil and e.receiver.kind == exkActorRef:
    return actorSingletonName(e.receiver.refName) & "." & e.fieldName
  if e.receiver != nil and e.receiver.kind == exkRegisterRef:
    let regPrefix = registerAccessorPrefix(ctx.module, e.receiver.refName,
                                           e.fieldName)
    if regPrefix != "": return regPrefix & "_get()"
  let dma = ctx.bufferOrLeaseField(e)
  if dma != "": return dma
  let sumField = ctx.genPayloadSumField(e)
  if sumField != "": return sumField
  ctx.genExpr(e.receiver) & "." & e.fieldName

proc genCallExpr*(ctx: var CodegenCtx, e: Expr): string =
  ## An [io] call is a suspend point (the effect marker IS the async
  ## annotation). Cooperative-yield first cut: yield so other tasks progress,
  ## then perform the call. (Real fd-await lands with the async externs.)
  let base = ctx.genConstruction(e)
  if ctx.res.isAsync(e) and ctx.inTask and
     not (e.id.isSet and e.id in ctx.preYielded): "(tuckYield(); " & base & ")"
  else: base

proc genCallResolved*(ctx: var CodegenCtx, e: Expr): string =
  ## Indexing resolved to an at() call; a type application never reaches
  ## codegen, so an unresolved bracket emits nothing.
  ##
  ## An access its loop has proved in range (bounds_guard) prints unchecked
  ## while that loop's unchecked copy is the one being printed.
  let loop = vouchingLoop(e)
  if loop != NodeId(0) and loop in ctx.fastLoops:
    if e.kind == exkBracket:
      return "tuckAtU(" & ctx.genExpr(e.brReceiver) & ", " &
             ctx.genExpr(e.brArgs[0]) & ")"
    return "tuckSetAtU(" & ctx.genExpr(e.brTarget.brReceiver) & ", " &
           ctx.genExpr(e.brTarget.brArgs[0]) & ", " & ctx.genExpr(e.brValue) & ")"
  if ctx.res.hasCall(e): ctx.genExpr(ctx.res.call(e)) else: ""

proc genTaskAssignment*(ctx: var CodegenCtx, e: Expr): string =
  ## Result-bound task call assignment with result slot and await.
  let task = ctx.taskOf(e.assignVal)
  if task == nil: return ""
  # `t` or `lib::t`: the qualified spelling is the module's alias, a dot, and
  # the name, which stacklessHelper prefixes after the dot.
  let tname = if e.assignVal.callee.kind == exkVar: e.assignVal.callee.name
              else: ctx.genExpr(e.assignVal.callee)
  let ret = taskRetType(task)
  let argParts = ctx.genCallArgs(e.assignVal)
  let slot = "tuckSlot" & $ctx.tmpCounter
  ctx.tmpCounter.inc
  # The arguments are evaluated at the spawn (see genSpawnCall); the slot is
  # freed by the await that reads it.
  let spawn = if concurrencyMode == cmStackless:
                # Not a frame here (a frame's await is a stage cut): lend the
                # thread to the frames until the slot is done.
                # Its root frame on THIS stack (#219): main waits right here.
                "(var " & slot & ": TuckSlot[" & ret & "]; var " & slot & "F: " &
                stacklessHelper(tname, "TuckFˑ") & "; tuckSlReady(addr " &
                stacklessHelper(tname, "TuckNewˑ") & "(addr " & slot & "F, addr " & slot & ", nil" &
                (if argParts.len > 0: ", " & argParts.join(", ") else: "") &
                ").tuckHdr); tuckSlAwaitMain(addr " & slot & "))"
              else: "(let " & slot & " = newAsyncResult[" & ret & "](); " &
              "tuckSpawnResultJob(" & slot & ", " & tname &
              (if argParts.len > 0: ", " & argParts.join(", ") else: "") &
              "); awaitResult(" & slot & "))"
  if e.target.kind == exkVar and e.target.name notin ctx.definedVars and
     not ctx.res.isOwnerField(e.target):
    ctx.definedVars.incl(e.target.name)
    return "var " & e.target.name & " = " & spawn
  ctx.genExpr(e.target) & " = " & spawn
