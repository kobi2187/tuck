# compiler/codegen.nim
#
# STAGE 8 OF THE PIPELINE — the tree becomes Nim source text.
# (codegen_odin.nim is this file's twin, emitting Odin instead.)
#
# This is the least mysterious stage: walk the tree, print strings. By the time
# code reaches here every hard question has been answered — types check,
# effects add up, names cannot collide, the fancy constructs are lowered away.
# What is left is transcription.
#
# THE SHAPE OF A CODE GENERATOR, and why the long `case` statements stay long.
#
# genExpr and genDecl are each one big `case` over node kinds, one arm per
# kind. They are long, and they are deliberately NOT split up. The reason is
# that Nim errors on a `case` that misses an enum value — so the day someone
# adds a node kind to ast.nim, the compiler immediately names every backend
# that has not handled it yet. Break the dispatch into smaller procs and that
# error becomes a silent gap that ships.
#
# The rule this codebase follows: LENGTH IS NOT THE PROBLEM, NESTING IS. A flat
# 200-line dispatch where every arm is one line is easy to read. A 40-line proc
# nested four deep is not. So the dispatch stays whole and the arms delegate to
# small named procs — genFnDecl, genObjectDecl, genTaskDecl, and so on.
#
# WHAT IS SHARED WITH THE ODIN BACKEND, AND WHAT IS NOT.
#
# Shared, in codegen_common.nim: logic that has nothing to do with which
# language is being emitted — errNameFor, actorSingletonName.
# These were byte-identical copies in both backends and had no business being
# duplicated.
#
# NOT shared, on purpose: anything whose difference IS the target syntax.
# genObjectDecl exists in both files because Nim spells it `type X = object`
# and Odin spells it `X :: struct {}`. A shared abstraction over that would
# need a mini templating layer, which is harder to read than two honest copies.
# Share the logic; never share the syntax.
#
# A DECISION TABLE is not here. It is lowered before any emitter runs
# (lowering_decisions.nim) into a `match` over a packed integer key, or an
# `if` chain, and printed as one. Only `exkOrdinal` — how this target spells
# an enum or bool's ordinal — is backend syntax, and it is one arm below.
import bounds_guard
import ast, strutils, sets, tables, options
import resolution
import ast_query
import codegen_common
import name_prefix
import record_shape  # what a combinator PRODUCES, decided once for all backends
import codegen_type   # genType: Tuck type -> Nim type text
import ./ast_query
import ./codegen_ctx
import concurrency   # --concurrency:stackless spawn/await sites (#216)
from ownership_elab import owning
from ownership_rules import isPlaceRead
export genType        # re-exported: this file's public face is the backend


# module::fn — a real imported module rides Nim's own namespacing; a
# sketch-pending qualified name maps to its mangled stub (genPendingStub).

proc genQualified(ctx: CodegenCtx, e: Expr): string =
  ## `module::fn`: a real imported module rides Nim's own namespacing, and a
  ## sketch-pending qualified name maps to its mangled stub (`mod_fn`).
  ## A bare `:name` fn reference is cast to the module's C callback signature
  ## when it has one, so it can be handed to C.
  let modName = if e.modulePath.len > 0: e.modulePath[0] else: ""
  if modName == "":
    # `:name` — a bare fn reference. Feeding one to a C function pointer needs
    # the C calling convention; a cast is enough, so ordinary Tuck fns stay
    # ordinary Nim procs instead of every fn carrying a {.cdecl.} it rarely
    # needs. Non-capturing is guaranteed: Tuck fns are top-level.
    let cb = cCallbackSig(ctx.module)
    if cb != "": return "cast[" & cb & "](" & e.qualName & ")"
    return e.qualName
  elif e.qualModule in ctx.realModules: moduleAlias(e.qualModule) & "." & e.qualName
  else: modName & "_" & e.qualName

proc genExpr*(ctx: var CodegenCtx, e: Expr): string
proc genStmt(ctx: var CodegenCtx, s: Expr, ind: string): string

# The bigger genExpr arms live as their own procs so the dispatch `case` reads
# as a routing table; each takes the ctx + node and recomputes its own indent.
proc genExprAssign(ctx: var CodegenCtx, e: Expr): string
proc genAppend(ctx: var CodegenCtx, e: Expr): string
proc genAssignTarget(ctx: var CodegenCtx, e: Expr): string
proc genExprMatch(ctx: var CodegenCtx, e: Expr): string
proc genExprSend(ctx: var CodegenCtx, e: Expr): string
proc genExprSelect(ctx: var CodegenCtx, e: Expr): string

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

proc genCombinator(ctx: var CodegenCtx, e: Expr): string =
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

proc genDiscard(ctx: var CodegenCtx, e: Expr): string
  ## Defined after genExpr, which it calls.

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

# exkReturn emission: auto-wrapped tok()/terr() results, typed struct
# literals, invariant-carrying returns, or a plain return.
proc genReturnTypedLit(ctx: var CodegenCtx, v: Expr): string =
  ## `return {value: 42}` against a declared payload record: cast numeric
  ## fields to their declared Nim type so the literal matches
  ## `tuple[value: uint16]` instead of defaulting to `int`.
  var parts: seq[string]
  for f in v.fields:
    var fieldNim = ""
    for fd in ctx.retInnerT.fields:
      if fd.name == f.name: fieldNim = genType(fd.typ)
    let ex = ctx.genExpr(f.value)
    if fieldNim != "" and fieldNim notin ["int", "float", "string", "bool"] and
       (fieldNim.startsWith("uint") or fieldNim.startsWith("int") or
        fieldNim.startsWith("float")):
      parts.add(f.name & ": " & fieldNim & "(" & ex & ")")
    else:
      parts.add(f.name & ": " & ex)
  "return tok((" & parts.join(", ") & "))"

proc genWrappedReturn(ctx: var CodegenCtx, v: Expr): string =
  ## `return` inside a fn declared `-> !T`/`-> ?T`: the value auto-wraps.
  if v.kind == exkRaise:
    return ctx.genExpr(v)  # err X already emits the full error return
  # ...unless it is already one. `return {..} writeFile` inside a fn that
  # itself returns `!void` is a PASS-THROUGH, not a value to wrap: wrapping
  # built TuckResult[TuckResult[tuple[]]], which typechecked clean here and
  # failed in the Nim compile. The checker's own type for the expression is
  # what tells the two apart.
  if isResultCarrierType(ctx.res.typeFor(v)):
    return "return " & ctx.genExpr(v)
  if v.kind == exkField and v.receiver != nil and v.receiver.kind == exkVar and
     v.receiver.name == "Error":
    # Error.name → app-wide 16-bit code, hashed at Nim compile time
    return "return terr[" & ctx.retInnerNim & "](errCode(\"" & v.fieldName & "\"))"
  if v.kind == exkStruct and ctx.retInnerT != nil and ctx.retInnerT.kind == tkRecord:
    return ctx.genReturnTypedLit(v)
  "return tok(" & ctx.genExpr(v) & ")"

proc genPlainReturn(ctx: var CodegenCtx, e: Expr): string =
  ## A `return`: auto-wrapped into the result carrier in a fallible fn (a bare
  ## return is `tnone`/`tokVoid`), validated for an invariant-carrying type,
  ## or plain.
  if e.returnVal == nil:
    if ctx.retWrapped and ctx.retAbsentCapable:
      # `tnone[T]()` for a plain T (a bare generic param or an ordinary named
      # type) — but NOT when T's Nim text is itself a compound instantiation
      # like `array[N, T]`. In a file that also declares another
      # sufficiently generic-heavy fn (found with `?Array[N, T]` alongside a
      # `chunk[T]` doing nested Seq-of-Seq construction), Nim misread
      # `tnone[array[N, T]]()`'s brackets as an INDEX expression rather than
      # a generic instantiation — "type mismatch ... Expected [] on array" —
      # even though the identical file compiles fine with either piece
      # removed alone. Spelling out what `tnone[T]()` does internally
      # sidesteps the bracket ambiguity for exactly the compound case;
      # kept narrow because the plain-T form is otherwise unaffected and a
      # blanket switch reintroduces the same ambiguity from the other side.
      if '[' in ctx.retInnerNim:
        return "return TuckResult[" & ctx.retInnerNim & "](status: tsAbsent)"
      return "return tnone[" & ctx.retInnerNim & "]()"
    elif ctx.retWrapped and ctx.retInnerNim == "tuple[]": return "return tokVoid()"
    else: return "return"
  elif ctx.retWrapped:
    return ctx.genWrappedReturn(e.returnVal)
  elif ctx.retInvName != "" and not validatesItself(ctx.module, e.returnVal):
    # production site: return value of an invariant-carrying type.
    # `validatesItself` keeps a construction from being wrapped twice — it
    # already validated at the construction site, on this same value.
    let tmp = ctx.freshName("tuckInv")
    return "return (let " & tmp & " = " & ctx.genExpr(e.returnVal) & "; validate(" &
      tmp & "); " & tmp & ")"
  else: return "return " & ctx.genExpr(e.returnVal)

proc genReturn(ctx: var CodegenCtx, e: Expr): string =
  ## A `return`. In a stackless stage (#216) the value finishes the FRAME —
  ## into its task slot or its caller's destination — and the stage returns
  ## the hop to whoever resumes next.
  result = ctx.genPlainReturn(e)
  if ctx.frameVar == "": return
  # `return err X`: genRaise already finished the frame with the error, so
  # wrapping it again returned a hop as the frame's value (audit C8).
  if e.returnVal != nil and e.returnVal.kind == exkRaise: return
  if result == "return": return "return tuckSlRetVoid(" & ctx.frameVar & ", tuckSlExit)"
  result = "return tuckSlRet(" & ctx.frameVar & ", " & result["return ".len .. ^1] &
           ", tuckSlExit)"

proc genIndented(ctx: var CodegenCtx, e: Expr): string =
  ## Emit a nested body one level deeper, restoring the indent afterwards.
  ## Twin of codegen_odin's genIndented.
  ## A nested body is its own SCOPE, so a name declared inside it is gone
  ## afterwards. `definedVars` is what decides declaration-vs-assignment, and
  ## it was keyed by bare name with no scope at all: a second `let lead` in a
  ## SIBLING branch saw the name already present and emitted an assignment to
  ## a variable the first branch had taken out of scope — "undeclared
  ## identifier: tuck_lead". Restoring the set afterwards makes the emitted
  ## scoping match Tuck's. (The same shape as the checker's name-keyed
  ## shadow bug; this is its codegen twin.)
  ##
  ## A body that is not a block — `if c: n = n + 1`, `for c: step` — is ONE
  ## statement, and is laid out exactly as a block holding it would be. It
  ## used to go through genExpr bare and land at column 0, which Nim
  ## rejects; Odin's and D's emitters already indented it.
  let saved = ctx.indent
  let savedVars = ctx.definedVars
  ctx.indent += 1
  result = if e != nil and e.kind != exkBlock:
             ctx.genStmt(e, "  ".repeat(saved))
           else: ctx.genExpr(e)
  ctx.indent = saved
  ctx.definedVars = savedVars

proc genInterfaceWrap(inner, ifaceName, objName: string): string =
  ## A concrete object entering an interface slot is COPIED into the variant
  ## (spec §5.3): `Animal(tag: Animal_is_Dog, DogVal: d)`. The backend
  ## generates the right copy for managed fields, and the value owns its data
  ## — so it can be returned, stored in a field, or collected with no lifetime
  ## question. Mutation through it hits the copy, which is the same rule
  ## records and actor messages already follow.
  ##
  ## Takes the inner value ALREADY emitted: it is not always a bare name —
  ## `[{n: 1} A, {n: 2} B]` reaching a Seq[Rule] wraps two construction
  ## calls, and emitting `e.name` for those produced an empty field and an
  ## unwrapped element that Nim then typed as seq[tuck_A].
  ifaceName & "(tag: " & ifaceName & "_is_" & objName & ", " &
    objName & "Val: " & inner & ")"

const NimLitSuffix = {
  "u8": "'u8", "u16": "'u16", "u32": "'u32", "u64": "'u64",
  "i8": "'i8", "i16": "'i16", "i32": "'i32", "i64": "'i64",
}.toTable
  ## Nim's literal suffixes, for a literal whose width the checker settled but
  ## whose spelling would otherwise default to `int`. `int` itself is absent
  ## on purpose: it is Nim's default and suffixing every ordinary number would
  ## churn every golden for nothing.

proc genLit(ctx: CodegenCtx, e: Expr): string =
  ## A literal in Nim syntax. A number carries the width the checker settled
  ## on (`'u8`...), and a decimal integer past `int64` is a `'u64` literal.
  case e.litKind
  of lkStr: "\"" & escapeStringLit(e.litValue) & "\""
  of lkInt:
    # An integer literal past the signed range is a u64 literal and has to say
    # so. Nim reads a bare one as `int` and refuses it — "number out of range:
    # '14695981039346656037'" — which is FNV-1a's offset basis, so every hash
    # constant in the stdlib lands here. Same shape as the D backend's `L`
    # suffix: a literal in an INFERRED position must carry its own width.
    const i64Max = "9223372036854775807"
    let digits = e.litValue.allCharsInSet({'0'..'9'})
    # Compare by LENGTH first: lexicographic order only agrees with numeric
    # order for equal-length digit strings, and "10000000000000000000" (20
    # digits) sorts BELOW i64Max (19) by first character.
    let tooBig = digits and (e.litValue.len > i64Max.len or
                             (e.litValue.len == i64Max.len and
                              e.litValue > i64Max))
    if tooBig: return e.litValue & "'u64"
    # Otherwise take the width the CHECKER settled on. A literal has no width
    # of its own — the place it is going does — so `fn f() -> u64: return 3`
    # must emit a uint64 literal or Nim reports "got 'int64' ... but expected
    # 'uint64'". synthLit reads the same expected-type channel to decide it.
    let t = ctx.res.typeFor(e)
    if t != nil and t.kind == tkNamed and t.name in NimLitSuffix:
      return e.litValue & NimLitSuffix[t.name]
    e.litValue
  of lkFloat:
    # A float literal Nim reads as `float` (64-bit) whatever it meets, so
    # `x * 10.0` with `x: f32` was computed and kept in f64 on Nim alone
    # (audit Y7). The width the checker settled on is spelled, as for ints.
    let t = ctx.res.typeFor(e)
    if t != nil and t.kind == tkNamed and t.name == "f32" and
       e.litValue.allCharsInSet({'0'..'9', '.', 'e', 'E', '-', '+'}):
      return e.litValue & "'f32"
    e.litValue
  else: e.litValue

proc genInputPayload(ctx: CodegenCtx): string =
  ## `input` — the whole incoming payload, rebuilt as a tuple.
  var parts: seq[string]
  for p in ctx.currentParams: parts.add(p.name & ": " & p.name)
  "(" & parts.join(", ") & ")"

proc genVar(ctx: var CodegenCtx, e: Expr): string =
  ## A bare name: a checker-stamped call, a payload, a field, or a plain
  ## variable.
  if ctx.res.hasCall(e): ctx.genExpr(ctx.res.call(e))
  elif isInputRef(e, ctx.currentParams): ctx.genInputPayload()
  elif ctx.res.isOwnerField(e): "self." & e.name
  else: nimRtCallee(e.name)

proc genPoolOp(ctx: var CodegenCtx, e: Expr): string =
  ## A pool operation: `codegen_common.poolOpProc`, the pool, its args.
  var args = @[e.poolRef.refName]
  for a in e.poolOperands: args.add ctx.genExpr(a)
  poolOpProc(e.poolOp) & "(" & args.join(", ") & ")"

proc genSlabOp(ctx: var CodegenCtx, e: Expr): string =
  ## A slab operation (slab proposal, section 3) on the runtime's slab procs.
  ## `get` and `set` reach the value through the checked cell, as a field
  ## access through a reference does (exkSlabCell).
  let arg = if e.slabArg != nil: ctx.genExpr(e.slabArg) else: ""
  let value = if e.slabValue != nil: ctx.genExpr(e.slabValue) else: ""
  let slab = declAnywhere(ctx.module, ctx.realModules, e.slabRef.refName, dkSlab)
  let arena = arenaOfSlab(ctx.module, ctx.realModules, slab)
  if e.slabOp == soNew and arena != nil and arena.arenaSize > 0:
    # An arena's budget pays for the cell first (tuckArenaNew).
    return "tuckArenaNew(" & e.slabRef.refName & ", " & arena.name & ", " &
           $slab.slabCost & ", " & value & ")"
  slabOpCall(e.slabOp, e.slabRef.refName, arg, value)

proc genIfaceCall(ctx: var CodegenCtx, e: Expr, ind: string): string =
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

proc genFieldAccess(ctx: var CodegenCtx, e: Expr, ind: string): string =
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

proc genCallExpr(ctx: var CodegenCtx, e: Expr): string =
  ## An [io] call is a suspend point (the effect marker IS the async
  ## annotation). Cooperative-yield first cut: yield so other tasks progress,
  ## then perform the call. (Real fd-await lands with the async externs.)
  let base = ctx.genConstruction(e)
  if ctx.res.isAsync(e) and ctx.inTask and
     not (e.id.isSet and e.id in ctx.preYielded): "(tuckYield(); " & base & ")"
  else: base

proc genStruct(ctx: var CodegenCtx, e: Expr): string =
  ## A payload/record literal as a Nim named tuple: `(a: 1, b: x)`.
  var parts: seq[string]
  for f in e.fields: parts.add(f.name & ": " & ctx.genExpr(f.value))
  "(" & parts.join(", ") & ")"

proc genFill(ctx: var CodegenCtx, e: Expr): string =
  ## `[v; N]` (R8): a zero fill is `default(array[N, T])`, the zeroed
  ## storage; any other value goes through `tuckFill`.
  let n = ctx.genExpr(e.fillCount)
  let t = genType(fillElemType(ctx.res, e))
  if isZeroFill(e): "default(array[" & n & ", " & t & "])"
  else: "tuckFill[" & n & ", " & t & "](" & t & "(" & ctx.genExpr(e.fillValue) & "))"

proc genList(ctx: var CodegenCtx, e: Expr): string =
  ## `@[a, b]` for a `Seq[T]` (Nim's dynamic seq), bare `[a, b]` for an
  ## `Array[N, T]` (Nim's fixed `array[N, T]`, which Nim itself infers as a
  ## STATIC array from a bracket literal with no `@`) — the checker already
  ## says which one this literal IS (synthList), so ask it rather than
  ## guessing. Getting this wrong is the bug that shipped once: a Seq-shaped
  ## `@[1, 2, 3, 4]` landed in a field declared `array[4, int]` and Nim
  ## rejected it outright.
  var items: seq[string]
  for it in e.items: items.add(ctx.genExpr(it))
  let t = ctx.res.typeFor(e)
  let isArray = t != nil and t.kind == tkApp and t.base != nil and
                t.base.kind == tkNamed and t.base.name == "Array"
  if isArray: "[" & items.join(", ") & "]"
  else: "@[" & items.join(", ") & "]"

proc genCallResolved(ctx: var CodegenCtx, e: Expr): string =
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

proc loopVarNames(iter: Pattern): string =
  ## The name(s) a `for` binds. Nim's `for a, b in xs` needs both spelled out.
  if iter == nil: return "_"
  if iter.kind == pkVar: return iter.name
  if iter.kind != pkTuple: return "_"
  var names: seq[string]
  for el in iter.elems:
    names.add(if el.kind == pkVar: el.name else: "_")
  names.join(", ")

proc guardCond(ctx: var CodegenCtx, e: Expr, guards: seq[Guard]): string =
  ## The loop's range is in bounds for every access its guards cover.
  let r = e.iterable
  let lo = ctx.genExpr(r.left)
  let hi = "(" & ctx.genExpr(r.right) & (if r.binOp == boRangeIncl: " + 1)" else: ")")
  var parts: seq[string]
  for g in guards:
    let inv = if g.inv == nil: "0" else: ctx.genExpr(g.inv)
    parts.add "(" & lo & " + " & inv & " + " & $g.lo & " >= 0) and (" &
              hi & " + " & inv & " + " & $g.hi & " <= len(" &
              ctx.genExpr(g.recv) & "))"
  parts.join(" and ")

proc genFor(ctx: var CodegenCtx, e: Expr, ind: string): string =
  ## A `for` loop; the loop pattern's names become Nim's loop variables.
  let iterStr = loopVarNames(e.iter)
  let iterable = ctx.genExpr(e.iterable)
  var reserve = ""
  if e.fillTargets.len > 0:     # a counted loop that pushes: room first (#210)
    let r = e.iterable
    let n = if r.kind == exkVar: "len(" & r.name & ")"
            else: "(" & ctx.genExpr(r.right) & " - " & ctx.genExpr(r.left) &
                  (if r.binOp == boRangeIncl: " + 1)" else: ")")
    for t in e.fillTargets: reserve.add ind & "tuckReserve(" & t.name & ", " & n & ")\n"
  let guards = loopGuards(e)
  if guards.len == 0:
    return reserve & ind & "for " & iterStr & " in " & iterable & ":\n" & ctx.genIndented(e.body)
  # Its accesses are proved in range before the loop: an unchecked copy under
  # the guard, the original (checked) otherwise (bounds_guard).
  let cond = ctx.guardCond(e, guards)
  let head = ind & "  for " & iterStr & " in " & iterable & ":\n"
  inc ctx.indent
  ctx.fastLoops.incl e.id
  let fast = head & ctx.genIndented(e.body)
  ctx.fastLoops.excl e.id
  let slow = head & ctx.genIndented(e.body)
  dec ctx.indent
  reserve & ind & "if " & cond & ":\n" & fast & "\n" & ind & "else:\n" & slow

proc genWhile(ctx: var CodegenCtx, e: Expr, ind: string): string =
  ## A `while` loop; a condition-less `loop` is `while true`.
  let condStr = if e.whileCond == nil: "true" else: ctx.genExpr(e.whileCond)
  ind & "while " & condStr & ":\n" & ctx.genIndented(e.whileBody)

proc nimBinOp(op: BinOp): string =
  ## Nim's `/` is ALWAYS float, even for int operands — that was bug B3.
  ## Integer divide is the `div` keyword.
  case op
  of boAdd: "+"
  of boSub: "-"
  of boMul: "*"
  of boDivInt: "div"
  of boDivFloat: "/"
  of boMod: "mod"
  of boEq: "=="
  of boNeq: "!="
  of boLt: "<"
  of boGt: ">"
  of boLe: "<="
  of boGe: ">="
  of boAnd: "and"
  of boOr: "or"
  of boXor: "xor"
  of boRangeIncl: ".."
  of boRangeExcl: "..<"

proc genCheckedArith(ctx: var CodegenCtx, e: Expr, plan: OverflowPlan): string =
  ## `a + b` on a narrow integer, through the runtime's checked helper so the
  ## author's overflow policy (trap by default) is what runs — not whatever
  ## Nim does with a bare `+` (it wraps here, silently).
  let op = case e.binOp
           of boAdd: "ovAdd"
           of boSub: "ovSub"
           else: "ovMul"
  let base = genType(Type(kind: tkNamed, name: plan.base))
  var l = ctx.genExpr(e.left)
  var r = ctx.genExpr(e.right)
  if plan.named != "":
    # a distinct integer: through its base and back
    l = base & "(" & l & ")"
    r = base & "(" & r & ")"
  let call = "tuckArith(" & l & ", " & r & ", " & op & ", ov" &
             plan.policy & ", " & quoteTypeName(plan.base) & ")"
  if plan.named != "": genType(Type(kind: tkNamed, name: plan.named)) & "(" & call & ")"
  else: call

proc genRange(ctx: var CodegenCtx, e: Expr): string =
  ## `lo .. hi` with both ends in the range's own integer type. Nim's `..`
  ## takes one type for both ends, and `0 .. top` with `top: u8` was
  ## ambiguous between its uint32 and uint64 overloads (audit Y16); Odin and
  ## D read the literal as the other end's type, so Nim spells it out.
  var t = ctx.res.typeFor(e.left)
  if e.left.kind == exkLit or t == nil: t = ctx.res.typeFor(e.right)
  var lo = ctx.genExpr(e.left)
  var hi = ctx.genExpr(e.right)
  if t != nil and t.kind == tkNamed and t.name in IntegerNames and t.name != "int":
    let tn = genType(t)
    lo = tn & "(" & lo & ")"
    hi = tn & "(" & hi & ")"
  "(" & lo & " " & nimBinOp(e.binOp) & " " & hi & ")"

proc genSatWide(ctx: var CodegenCtx, e: Expr): string =
  ## A stored `[saturating]` chain on its 64-bit intermediate, which itself
  ## saturates, so no step of it can wrap (lowering_saturating).
  if e.kind == exkBinary and e.binOp in {boAdd, boSub, boMul}:
    let op = case e.binOp
             of boAdd: "ovAdd"
             of boSub: "ovSub"
             else: "ovMul"
    return "tuckArith(" & ctx.genSatWide(e.left) & ", " &
           ctx.genSatWide(e.right) & ", " & op & ", ovSat, \"i64\")"
  "int64(" & ctx.genExpr(e) & ")"

proc genSatStore(ctx: var CodegenCtx, e: Expr, base: string): string =
  ## spec 4.1: a chain stored into a `[saturating]` type, clamped once.
  let named = genType(ctx.res.typeFor(e))
  named & "(tuckSatI[" & genType(Type(kind: tkNamed, name: base)) & "](" &
    ctx.genSatWide(e) & "))"

const SharedReads = {exkActorRef, exkRegisterRef, exkRegistryRef, exkPoolRef,
                     exkPoolOp, exkSlabRef, exkSlabOp}
  ## Reads of state a call can change. A local cannot be: no call reaches it.

proc hasCallIn(e: Expr): bool =
  for n in e.nodes:
    if n.kind == exkCall: return true

proc pinsLeft(e: Expr): bool =
  ## `Counter.n + f()`: Nim prints a location read beside a call as one C
  ## expression, whose operand order C leaves open, and the call ran first
  ## (audit C7: Odin and D read the field first). Such a left operand is
  ## evaluated into a temp before the right one. `and`/`or` already order.
  if e.binOp in {boAnd, boOr} or e.left == nil or e.right == nil: return false
  if not hasCallIn(e.right): return false
  for n in e.left.nodes:
    if n.kind in SharedReads: return true
  false

proc genBinary(ctx: var CodegenCtx, e: Expr): string

proc genPinnedLeft(ctx: var CodegenCtx, e: Expr): string =
  ## `(let tmp = left; <e with tmp as its left>)`, the read made first.
  let tmp = ctx.freshName("tuckLeft")
  let leftCode = ctx.genExpr(e.left)
  let saved = e.left
  let ph = Expr(kind: exkVar, name: tmp, span: saved.span)
  ctx.res.setType(ph, ctx.res.typeFor(saved))
  e.left = ph
  let whole = ctx.genBinary(e)
  e.left = saved
  "(let " & tmp & " = " & leftCode & "; " & whole & ")"

proc genBinary(ctx: var CodegenCtx, e: Expr): string =
  ## A binary expression, parenthesised; `str + str` goes through `tuckConcat`.
  if isStringConcat(e):
    return "tuckConcat(" & ctx.genExpr(e.left) & ", " & ctx.genExpr(e.right) & ")"
  let satBase = ctx.res.satStoreBase(e)
  if satBase != "": return ctx.genSatStore(e, satBase)
  if e.binOp in {boAdd, boSub, boMul}:
    let plan = overflowPlan(ctx.module, ctx.realModules, ctx.res.typeFor(e))
    if plan.active: return ctx.genCheckedArith(e, plan)
  if e.binOp in {boRangeIncl, boRangeExcl}: return ctx.genRange(e)
  if pinsLeft(e): return ctx.genPinnedLeft(e)
  let rt = ctx.res.typeFor(e)
  if checkedDivision(e, rt):
    return divHelper(e.binOp) & "[" & genType(rt) & "](" & ctx.genExpr(e.left) &
           ", " & ctx.genExpr(e.right) & ", " & quoteTypeName(rt.name) & ")"
  "(" & ctx.genExpr(e.left) & " " & nimBinOp(e.binOp) & " " &
    ctx.genExpr(e.right) & ")"

proc genUnary(ctx: var CodegenCtx, e: Expr): string =
  ## A unary expression: `-` and `not`. A composition entry is a declaration
  ## member, sifted out before emission, so reaching here is a compiler bug.
  let t = ctx.res.typeFor(e)
  if isMinimumLiteral(e, t): return "low(" & genType(t) & ")"
  let opStr = case e.unaryOp
              of uoNeg: "-"
              of uoNot: "not "
              of uoComposition: raiseAssert "codegen: a `+ Type` composition " &
                "member reached the expression emitter"
  opStr & ctx.genExpr(e.operand)

proc isIntegerType(t: Type): bool =
  t != nil and t.kind == tkNamed and t.name in
    ["int", "i8", "i16", "i32", "i64", "u8", "u16", "u32", "u64", "usize"]

proc genCast(ctx: var CodegenCtx, e: Expr): string =
  ## `x ~u16` / `x ^u32`: Nim's own conversion, `uint16(x)`.
  ##
  ## A NARROWING `~` between integers drops the high bits, as it does on Odin
  ## and D (`cast(T)`, `T(x)`). Nim's `T(x)` is range-checked and raised
  ## RangeDefect on `0xFFFF_FFFF_FFFF_FFFF ~int`: the `cast` is the wrap.
  if not e.castWiden and e.castType.isIntegerType and
     ctx.res.typeFor(e.castOperand).isIntegerType:
    return "cast[" & genType(e.castType) & "](" & ctx.genExpr(e.castOperand) & ")"
  genType(e.castType) & "(" & ctx.genExpr(e.castOperand) & ")"

proc genDroppedResult(ctx: var CodegenCtx, s: Expr, stmtCode: string): string =
  ## continue/exit policy: a dropped result routes to the global handler.
  let tn = ctx.freshName("tuckDrop")
  let site = ctx.res.shortcut(s)
  let handler = unhandledCallee(ctx.res, ctx.module, "")
  let onErr = if ctx.errPolicy == "exit":
                "(" & handler & "(" & tn & ".err, \"" & site & "\"); quit(1))"
              else:
                handler & "(" & tn & ".err, \"" & site & "\")"
  "(let " & tn & " = " & stmtCode & "; (if not " & tn & ".ok: " & onErr & "))"

proc ownsItsLayout(res: Resolution, s: Expr): bool =
  ## Nodes that carry their own indentation. (A `..` chain was one, and a
  ## call or binding fed by one; lowering_chains rewrites every chain into
  ## plain statements before any emitter runs.)
  s.kind in {exkIf, exkBlock, exkFor, exkWhile, exkCritical, exkDefer}

proc stmtValueDropped(ctx: var CodegenCtx, s: Expr): bool =
  ## A call in STATEMENT position whose value nothing consumes. Nim rejects
  ## a bare expression with a type ("has to be used (or discarded)"), so it
  ## needs an explicit `discard` — `{self: c} bump` as its own line used to
  ## emit code that did not compile.
  ##
  ## Only a plain call: a chain lays itself out, and the errors-policy path
  ## has already wrapped its own drop site by the time this is asked.
  if s == nil or s.kind != exkCall: return false
  if ctx.res.shortcut(s) != "": return false   # errors policy owns this one
  # A TASK call in statement position is already wrapped in tuckSpawn(...),
  # which is a void expression — discarding it is the very "no type (or is
  # ambiguous)" error this proc exists to avoid, just one level out. The
  # task's own return type says nothing about the emitted statement.
  if ctx.taskOf(s) != nil: return false
  let t = ctx.res.typeFor(s)
  if t == nil: return false
  # `discard` over a void call is itself an error in Nim, so the question is
  # whether there is anything TO discard.
  not (t.kind == tkNamed and t.name in ["void", "unit"])

proc genBoundErrorRouted(ctx: var CodegenCtx, s: Expr, stmtCode,
                         ind: string): string =
  ## continue/exit policy on a BINDING whose error was never answered — the
  ## `!?T` case where `if r.ok:` settled absence and left the error open.
  ##
  ## `genDroppedResult` wraps a statement EXPRESSION in a temp, which a
  ## binding is not: wrapping one produced `let tuckDrop1 = var tuck_r = ...`.
  ## A binding already has a name, so the check reads it directly and needs no
  ## temp at all.
  let site = ctx.res.shortcut(s)
  let name = if s.target != nil and s.target.kind == exkVar: s.target.name
             else: ""
  if name == "": return stmtCode
  let handler = unhandledCallee(ctx.res, ctx.module, "")
  let onErr = if ctx.errPolicy == "exit":
                "(" & handler & "(" & name & ".err, \"" & site &
                  "\"); quit(1))"
              else:
                handler & "(" & name & ".err, \"" & site & "\")"
  stmtCode & "\n" & ind & "  if " & name & ".status == tsErr: " & onErr

proc escapeNimStr(s: string): string =
  ## A Tuck path inside the emitted `{.line: ("...", N).}` pragma.
  result = s.replace("\\", "\\\\").replace("\"", "\\\"")

proc genLineWrapped(ctx: CodegenCtx; s: Expr; code, ind: string;
                    layout: bool): string =
  ## One statement wrapped in `{.line: ("file.tuck", N).}:`, which is what
  ## makes DWARF name the TUCK line instead of the generated Nim one. Only
  ## emitted under `--debug-lines`; without it the output is byte-identical.
  ##
  ## The pragma is a block pragma, so the statement moves one level deeper.
  ## Every line loses the statement's own base indent and gains the wrapper's,
  ## which keeps relative layout (case arms, multi-line sends) intact.
  let base = if layout: ind else: ind & "  "
  result = ind & "  {.line: (\"" & escapeNimStr(ctx.srcPath) & "\", " &
           $s.span.line & ").}:\n"
  for ln in code.splitLines:
    if ln.len == 0:
      result.add "\n"
    else:
      let stripped = if ln.startsWith(base): ln[base.len .. ^1] else: ln
      result.add ind & "    " & stripped & "\n"

proc yieldsBefore(ctx: var CodegenCtx, s: Expr): int =
  ## In a task, the [io] calls statement `s` makes itself — not those of the
  ## bodies it holds, which are statements of their own, nor a loop's
  ## condition, which yields on every test — each noted as already yielded.
  ## The yield goes BEFORE the statement, as stackless puts it: inline,
  ## `x + (tuckYield(); f())` was a statement-list expression, which Nim
  ## evaluates ahead of the whole expression, so `x` was read after the
  ## pause where Odin, D and stackless read it first (audit C7).
  if not ctx.inTask: return 0
  let own = case s.kind
            of exkIf: s.cond
            of exkMatch: s.subject
            of exkWhile, exkFor, exkBlock, exkSelect: nil
            else: s
  if own == nil: return 0
  for n in own.nodes:
    if n.kind == exkCall and ctx.res.isAsync(n) and n.id.isSet:
      ctx.preYielded.incl n.id
      inc result

proc genStmtCode(ctx: var CodegenCtx, s: Expr, ind: string): string

proc genStmt(ctx: var CodegenCtx, s: Expr, ind: string): string =
  ## One statement of a block, indented unless it lays itself out.
  let yields = ctx.yieldsBefore(s)
  result = ctx.genStmtCode(s, ind)
  if yields > 0 and result != "":
    result = (ind & "  tuckYield()\n").repeat(yields) & result

proc genStmtCode(ctx: var CodegenCtx, s: Expr, ind: string): string =
  ## The statement's own code (see genStmt).
  var code = ctx.genExpr(s)
  if code != "" and ctx.res.shortcut(s) != "":
    code = if s.kind == exkAssign: ctx.genBoundErrorRouted(s, code, ind)
           else: ctx.genDroppedResult(s, code)
  elif code != "" and ctx.stmtValueDropped(s):
    code = "discard " & code
  if code == "": return ""
  let layout = ownsItsLayout(ctx.res, s)
  if ctx.lineInfo and ctx.srcPath != "" and s.span.line > 0:
    return ctx.genLineWrapped(s, code, ind, layout)
  if layout: code else: ind & "  " & code

proc genStmts*(ctx: var CodegenCtx, e: Expr, ind: string): string =
  ## The statements of a block, indented one level, with no scope around them.
  let saved = ctx.indent
  ctx.indent += 1
  var lines: seq[string]
  for s in e.stmts:
    let code = ctx.genStmt(s, ind)
    if code != "": lines.add(code)
  ctx.indent = saved
  lines.join("\n")

proc genFnBody*(ctx: var CodegenCtx, e: Expr, ind: string): string =
  ## A fn's body needs NO scope of its own — the proc already is one. Emitting
  ## the `if true:` that genBlock uses for nested blocks wrapped 79 of the 124
  ## blocks across the examples in a construct that did nothing.
  if e == nil or e.kind != exkBlock: return ctx.genExpr(e)
  result = ctx.genStmts(e, ind)
  if result.len == 0: result = ind & "  discard"

proc genBlock(ctx: var CodegenCtx, e: Expr, ind: string): string =
  ## A NESTED block — one that introduces a scope inside a fn.
  ##
  ## `if true:` not `block:` — a Nim `block` captures unlabeled `break`, which
  ## must reach the enclosing loop instead. Scoping is identical.
  ##
  ## A fn body is not this: it goes through genFnBody, which skips the wrapper
  ## because the proc supplies the scope.
  let body = ctx.genStmts(e, ind)
  if body.len == 0: return ind & "discard"
  ind & "if true:\n" & body

proc genCritical(ctx: var CodegenCtx, e: Expr, ind: string): string =
  ## `critical:` — interrupts off on entry, restored on EVERY exit. Enter
  ## returns the mask state it found and exit puts that state back, so a
  ## nested block (or a block entered with interrupts already off) never turns
  ## them on early. `try/finally` makes a `return`, `break` or `?` inside the
  ## body restore the mask too; an unconditional exit at the end of the text
  ## left interrupts off for good on any early way out. The outer `if true:`
  ## is genBlock's scope (a `break` still reaches the enclosing loop); the
  ## saved state is named by node id so nested blocks never shadow it.
  if e.criticalBody == nil: return ind & "discard"
  let saved = "tuckCs" & $uint32(e.id)
  # A known priority ceiling (2.4) masks only that priority and less urgent
  # ones (BASEPRI); without one, everything (PRIMASK).
  let (enter, leave) =
    if e.id in semLayer.criticalCeilings:
      ("tuckCriticalEnterAt(" & $semLayer.criticalCeilings[e.id] & ")",
       "tuckCriticalExitAt(")
    else: ("tuckCriticalEnter()", "tuckCriticalExit(")
  let inner = ind & "  "
  ctx.indent += 1
  var body = ctx.genStmts(e.criticalBody, inner)
  ctx.indent -= 1
  if body.len == 0: body = inner & "  discard"
  ind & "if true:\n" &
    inner & "let " & saved & " = " & enter & "\n" &
    inner & "try:\n" & body & "\n" &
    inner & "finally:\n" &
    inner & "  " & leave & saved & ")"

proc genDefer(ctx: var CodegenCtx, e: Expr, ind: string): string =
  ## `defer:` (spec §7.4) — Nim spells it identically, scope-exit-ordered and
  ## LIFO, so this is a keyword and a body rather than a lowering. All three
  ## backends reach their own native defer for the same reason: nothing about
  ## scope exit needs re-implementing in Tuck. One the ownership rules made
  ## releases what a place owns (`tuckDrop`), on one line.
  ##
  ## The body is always a block — `defer:` opens one, and the parser has no
  ## other form — so there is no inline arm to write.
  if e.deferBody == nil or e.deferBody.kind != exkBlock: return ind & "discard"
  if e.deferReleases and e.deferBody.stmts.len == 1:
    return ind & "defer: " & ctx.genExpr(e.deferBody.stmts[0])
  let body = ctx.genStmts(e.deferBody, ind)
  if body.len == 0: return ind & "discard"
  ind & "defer:\n" & body

proc genUnindented(ctx: var CodegenCtx, e: Expr): string =
  ## Emit an expression with no indentation — for a value position, where a
  ## leading run of spaces would land in the middle of an expression.
  let saved = ctx.indent
  ctx.indent = 0
  result = ctx.genExpr(e)
  ctx.indent = saved

proc genValueIf(ctx: var CodegenCtx, e: Expr, condStr: string): string =
  ## R2: an if whose branches are single expressions (not blocks) IS a value.
  ## Nim spells that `if c: a else: b` on one line; the indented statement form
  ## would emit a nested block where an expression is expected.
  "(if " & condStr & ": " & ctx.genUnindented(e.thenBranch) & " else: " &
    ctx.genUnindented(e.elseBranch) & ")"

proc genIf(ctx: var CodegenCtx, e: Expr, ind: string): string =
  ## An `if`: an if-expression in value position, otherwise a statement with
  ## indented branches.
  let condStr = ctx.genExpr(e.cond)
  if isValueIf(e): return ctx.genValueIf(e, condStr)
  let thenStr = ctx.genIndented(e.thenBranch)
  let elseStr = if e.elseBranch != nil:
                  "\n" & ind & "else:\n" & ctx.genIndented(e.elseBranch)
                else: ""
  ind & "if " & condStr & ":\n" & thenStr & elseStr

proc genRaiseValue(ctx: var CodegenCtx, e: Expr): string =
  ## The error result `err X` returns.
  let rv = e.raiseVal
  if isErrEnumRef(ctx.module, rv):
    let name = errNameFor(ctx.module, ctx.moduleName, rv.receiver.writtenName,
                          rv.fieldName)
    return "terr[" & ctx.retInnerNim & "](errCode(\"" & name & "\"))"
  "terr[" & ctx.retInnerNim & "](uint16(" & ctx.genExpr(rv) & "))"

proc genRaise(ctx: var CodegenCtx, e: Expr): string =
  ## `err X` — early-return an error result; in a stackless stage it
  ## finishes the frame with it (#216).
  let v = ctx.genRaiseValue(e)
  if ctx.frameVar == "": "return " & v
  else: "return tuckSlRet(" & ctx.frameVar & ", " & v & ", tuckSlExit)"

proc genCopy(ctx: var CodegenCtx, e: Expr): string =
  ## A value that shares nothing with its source (rule S; rule G chose which
  ## kind): Nim's own assignment, under `--mm:none`, copies a seq, a string and
  ## what they hold, and a string literal gets heap bytes of its own.
  "tuckCopy(" & ctx.genExpr(e.copied) & ")"

proc genExpr*(ctx: var CodegenCtx, e: Expr): string =
  ## The Nim backend's expression dispatch. An interface wrap is emitted
  ## around the node first (`wrapping` stops it re-wrapping itself); every
  ## ExprKind has an arm, so a new kind fails to compile here.
  if e == nil: return ""
  let ind = "  ".repeat(ctx.indent)
  let w = ctx.res.wrapOf(e)
  if w.objName != "" and e.id notin ctx.wrapping:
    let (ifaceName, objName) = resolveWrapNames(ctx.module, w.iface, w.objName)
    ctx.wrapping.incl(e.id)
    let inner = ctx.genExpr(e)
    ctx.wrapping.excl(e.id)
    return genInterfaceWrap(inner, ifaceName, objName)
  case e.kind
  of exkLit: ctx.genLit(e)
  # A read the ownership rules move (rule M at an owned place's final use)
  # says so: the value, and the place left empty.
  of exkVar: (if e.movedOut: "tuckMove(" & ctx.genVar(e) & ")" else: ctx.genVar(e))
  of exkActorRef, exkRegisterRef, exkBufferRef, exkRegistryRef, exkPoolRef, exkSlabRef, exkArenaRef, exkMixinRef:
    e.refName
  of exkLatestIs:
    # The slot is a ref, nil until the first raise (spec Part 10's query).
    let slot = "latest" & e.latestReg.refName
    "(" & slot & " != nil and " & slot & "." & TagField & " == " &
      e.latestEvent & ")"
  of exkField:
    let read = ctx.genFieldAccess(e, ind)
    if e.movedOut and not ctx.res.hasCall(e): "tuckMove(" & read & ")" else: read
  of exkQualified: genQualified(ctx, e)
  of exkCall: ctx.genCallExpr(e)
  of exkCombinator: ctx.genCombinator(e)
  of exkStruct: ctx.genStruct(e)
  of exkList: ctx.genList(e)
  of exkFill: ctx.genFill(e)
  of exkBracket, exkBracketAssign: ctx.genCallResolved(e)
  of exkFor: ctx.genFor(e, ind)
  of exkWhile: ctx.genWhile(e, ind)
  of exkBreak: ctx.frameJumps.getOrDefault(cast[pointer](e), "break")
  of exkContinue: ctx.frameJumps.getOrDefault(cast[pointer](e), "continue")
  of exkBinary: ctx.genBinary(e)
  of exkUnary: ctx.genUnary(e)
  of exkCast: ctx.genCast(e)
  of exkBlock: ctx.genBlock(e, ind)
  of exkIf: ctx.genIf(e, ind)
  of exkAssign: ctx.genExprAssign(e)
  of exkAppend: ctx.genAppend(e)
  # The rules' copies, drops and resets are printed (tuck_rt, "memory"). A
  # literal copied to be owned (`cpStatic`) is already one: a string literal
  # is copied by Nim's own assignment, and a drop leaves a static one alone.
  of exkCopy: ctx.genCopy(e)
  of exkDrop: "tuckDrop(" & ctx.genExpr(e.dropped) & ")"
  of exkReset: "tuckReset(" & ctx.genAssignTarget(e.resetPlace) & ")"
  of exkMatch: ctx.genExprMatch(e)
  of exkReturn: ctx.genReturn(e)
  of exkRaise: ctx.genRaise(e)
  of exkDiscard: ctx.genDiscard(e)
  of exkTripleDot: "discard"   # `...` outside a fn body: a no-op statement
  of exkEnter:                  # a protocol state move: the run-time shadow follows it
    if e.partSlot == 0: "discard"
    else: "tuckPartEnter(" & $(e.partSlot - 1) & ", " & $e.stateCode & ")"
  of exkShareRef: "cast[ptr " & nimPrimitive(e.shareType) & "](addr tuckShares[" & $e.shareSlot & "])[]"
  of exkRestart: "discard"          # lowered before checking (system_super)
  of exkHandover: "tuckHandover()"   # a barrier: the other side sees every write
  of exkStateIs: "tuckPartIs(" & $max(e.partSlot - 1, 0) & ", " & $e.stateCode & ")"
  of exkChain:
    raiseAssert "codegen: a `..` chain reached the emitter; lowering_chains " &
      "rewrites every one into statements"
  of exkSend: ctx.genExprSend(e)
  of exkSelect: ctx.genExprSelect(e)
  of exkCritical: ctx.genCritical(e, ind)
  of exkDefer: ctx.genDefer(e, ind)
  of exkFinish:
    # The kind names the table directly, so there is no dispatch and no
    # runtime cost to the redundancy the source spells out.
    "finish(" & resourceTableName(e.finishKind) & ", " &
      ctx.genExpr(e.finishHandle) & ")"
  of exkAcquire:
    # The acquire SITE is supplied here, from the span — the author never
    # writes it, and it is what makes the OPEN RESOURCES report able to say
    # WHERE a leaked handle came from.
    "acquire(" & resourceTableName(e.acquireKind) & ", int64(" &
      ctx.genExpr(e.acquireRef) & "), " & escape(acquireSite(e, ctx.moduleName)) & ")"
  of exkImport: ""  # imports are declarations, never expression position
  of exkOrdinal: "ord(" & ctx.genExpr(e.ordinalOf) & ")"   # enum and bool alike
  of exkValidate: "validate(" & ctx.genExpr(e.validated) & ")"
  of exkIfaceCall: ctx.genIfaceCall(e, ind)
  of exkIfaceIs:
    # `| Flac f ->`'s test: the interface value's tag (lowering_iface).
    "(" & ctx.genExpr(e.tagSubject) & ".tag == " & e.tagIface & "_is_" &
      e.tagObject & ")"
  of exkIfacePayload: ctx.genExpr(e.tagSubject) & "." & e.tagObject & "Val"
  of exkWrapOk:
    # A plain value into a `?T` place (lowering_optional). The object
    # constructor, not `tok[T](v)`, for the bracket ambiguity genReturn notes.
    "TuckResult[" & genType(e.optInner) & "](status: tsOk, value: " &
      ctx.genExpr(e.optValue) & ")"
  of exkAbsent: "TuckResult[" & genType(e.optInner) & "](status: tsAbsent)"
  of exkPoolOp: ctx.genPoolOp(e)
  of exkSlabOp: ctx.genSlabOp(e)
  of exkArenaReset: arenaResetProc(e.arenaRef.refName) & "()"
  of exkSlabCell:
    # The value in the cell a reference names (lowering_slab), checked.
    slabCellValue(e.cellSlab.refName, ctx.genExpr(e.cellRef))


proc genDiscard(ctx: var CodegenCtx, e: Expr): string =
  ## Nim's own `discard` is the identical construct, spelling and all —
  ## except over a task call, which SPAWNS: the spawn is a void statement
  ## that already drops the result nobody awaits, and Nim rejects `discard`
  ## of a void ("has no type", A97).
  let v = e.discardVal
  if v == nil: "discard"
  elif ctx.taskOf(v) != nil: ctx.genExpr(v)
  else: "discard " & ctx.genExpr(v)

proc genAssignTarget(ctx: var CodegenCtx, e: Expr): string =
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
  if not hasBracketBase(e): return ctx.genExpr(e)
  case e.kind
  of exkBracket:
    ctx.genExpr(e.brReceiver) & "[" &
      ctx.genExpr(e.brArgs[0]) & "]"
  of exkField:
    ctx.genAssignTarget(e.receiver) & "." & e.fieldName
  else: ctx.genExpr(e)

proc genTaskAssignment(ctx: var CodegenCtx, e: Expr): string =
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

proc genAppend(ctx: var CodegenCtx, e: Expr): string =
  ## `xs += v` — an append, or a str concat, grown in place. ownership_nodes
  ## made the decision (`xs = {items: xs, value: v} push` and `s = s + t`,
  ## each assigned back over its own argument); this prints it. A seq and a
  ## string both carry spare capacity, so growing is amortised where `push` /
  ## `tuckConcat` build a whole new value every time — the difference between
  ## an O(n) loop and an O(n^2) one. `tuckPush` / `tuckStrAppend` (not `add`)
  ## because Nim's own growth leaves the block it moved from behind, and a
  ## pushed element is stored by its bits: it is a value the rules moved or
  ## copied in.
  ##
  ## The target is qualified here rather than taken as a bare name: the
  ## appended VALUE is built by the ordinary expression emitter, which does
  ## add the `self.`. An actor handler therefore emitted `xs.add(self.xs[...])`
  ## — bare on the left, qualified on the right — and Nim rejected it as an
  ## undeclared identifier. The other two backends had the same hole. EV-9.
  let t = e.appendTarget
  let tgt = if ctx.res.isOwnerField(t): "self." & t.name else: pathOf(t)
  let value = ctx.genExpr(e.appendValue)
  if e.appendsElement: "tuckPush(" & tgt & ", " & value & ")"
  else: "tuckStrAppend(" & tgt & ", " & value & ")"

proc genVarDeclaration(ctx: var CodegenCtx, e: Expr, targetStr, valStr: string): string =
  ## Variable declaration with optional stated type.
  let name = e.target.name
  if name notin ctx.definedVars and not ctx.res.isOwnerField(e.target):
    ctx.definedVars.incl(name)
    let declared = if e.declType != nil: ": " & genType(e.declType) else: ""
    return "var " & name & declared & " = " & valStr
  ""

proc genStore(ctx: var CodegenCtx, e: Expr, targetStr, valStr: string): string =
  ## `target = value`. Under `--mm:none` Nim's assignment copies what a place
  ## holds and frees nothing, so a store into a place that owns storage is
  ## by bits: the value was built here or moved in (rule S made every other
  ## read a copy), `tuckStore`; and one that overwrites a live value drops it
  ## first (rule D, `dropsOld`), `tuckReplace`. A bare place read the rules
  ## did not mark keeps Nim's own copy, which is always sound.
  let t = block:
    let tt = ctx.res.typeFor(e.target)
    if tt != nil: tt else: ctx.res.typeFor(e.assignVal)
  if t == nil or not ctx.res.owning(ctx.module, t):
    return targetStr & " = " & valStr
  let bare = ctx.res.isPlaceRead(e.assignVal) and not e.assignVal.movedOut
  if e.dropsOld:
    return "tuckReplace(" & targetStr & ", " &
           (if bare: "tuckCopy(" & valStr & ")" else: valStr) & ")"
  if bare: targetStr & " = " & valStr
  else: "tuckStore(" & targetStr & ", " & valStr & ")"

proc genFieldWrite(ctx: var CodegenCtx, e: Expr,
                   targetStr, valStr: string): string =
  ## A field assignment is a MUTATION SITE, exactly as a `..` chain step is,
  ## and owes the same two things the chain has always paid:
  ##
  ##   1. A register field is a raw pointer with no real field, so writing it
  ##      means CALLING the setter. `REG.F = v` emitted `REG_F_get() = v` and
  ##      nim answered "cannot be assigned to" — the target was rendered with
  ##      the READ emitter, which is what a read of a register spells. Odin
  ##      and D already spelled the setter here (issue #39).
  ##   2. An invariant-carrying value re-validates after it is written. The
  ##      chain form did; the assignment form did not, on ANY backend, so
  ##      `t.celsius = -400` left a value breaking its own contract in plain
  ##      sight (issue #41).
  ##
  ## Both need the VALUE, so neither can live in `genAssignTarget`, which
  ## renders a target alone.
  if e.target != nil and e.target.kind == exkField and
     e.target.receiver != nil and e.target.receiver.kind == exkRegisterRef:
    let regPrefix = registerAccessorPrefix(ctx.module, e.target.receiver.refName,
                                           e.target.fieldName)
    if regPrefix != "":
      return regPrefix & "_set(" & valStr & ")"
  result = ctx.genStore(e, targetStr, valStr)
  let owner = assignInvariantOwner(ctx.res, e)
  if owner != "" and ctx.index.hasInvariants(owner):
    result.add("\n" & "  ".repeat(ctx.indent) & "validate(" &
               ctx.genExpr(e.target.receiver) & ")")

proc genExprAssign(ctx: var CodegenCtx, e: Expr): string =
  ## An assignment or binding, trying the special forms first: a task result
  ## slot, a declaration; else a plain field or variable write. (An append
  ## grown in place is no longer one of them: it reaches here as `exkAppend`.)
  let taskResult = ctx.genTaskAssignment(e)
  if taskResult != "": return taskResult
  let targetStr = ctx.genAssignTarget(e.target)
  var valStr = ctx.genExpr(e.assignVal)
  # A view (ownership_views) is the place's own bits, which Nim's assignment
  # would deep-copy: it owns nothing, and nothing drops it.
  if e.viewBinding: valStr = "tuckBits(" & valStr & ")"
  if e.target.kind == exkVar:
    let declResult = ctx.genVarDeclaration(e, targetStr, valStr)
    if declResult != "": return declResult
  ctx.genFieldWrite(e, targetStr, valStr)

proc matchArmHead(pat: Pattern, patStr: string): string =
  ## The branch label for one match arm. A WILDCARD is the catch-all, which
  ## Nim spells `else`, not `of _` — `_` is Nim's ignore-identifier and
  ## illegal as a branch label, so a `_` arm emitted code that would not
  ## compile ("the special identifier '_' is ignored in declarations") after
  ## the checker had passed it. Odin and D already emit `default:` here.
  if pat != nil and pat.kind == pkWild: "else" else: "of " & patStr

proc analyzeMatchArms(e: Expr): tuple[errMatch: bool, hasWild: bool] =
  ## Detect error matches and wildcard patterns in arms.
  var errMatch = false
  var hasWild = false
  for arm in e.arms:
    if arm.pattern != nil and arm.pattern.kind == pkWild:
      hasWild = true
    if arm.pattern != nil and arm.pattern.kind == pkVar and "." in arm.pattern.name:
      errMatch = true
  (errMatch, hasWild)

proc processMatchArm(ctx: var CodegenCtx, arm: MatchArm, patStr: var string,
                     subjectRecvStr: string, ind: string): string =
  ## Process one match arm, emitting its case branch with narrowing support.
  if arm.pattern != nil and arm.pattern.kind == pkVar and "." in arm.pattern.name:
    let dot = arm.pattern.name.find(".")
    patStr = "errCode(\"" & errNameFor(ctx.module, ctx.moduleName,
      arm.pattern.name[0 ..< dot], arm.pattern.name[dot+1 .. ^1]) & "\")"
  var narrowedKey = ""
  if arm.pattern != nil and arm.pattern.kind == pkVar and "." notin arm.pattern.name:
    narrowedKey = subjectRecvStr
    ctx.matchNarrowed[narrowedKey] = arm.pattern.name
  let armHead = matchArmHead(arm.pattern, patStr)
  let armVars = ctx.definedVars       # each arm is its own scope (#143)
  defer: ctx.definedVars = armVars
  var result: string
  if arm.body != nil and arm.body.kind == exkBlock:
    let oldIndent = ctx.indent
    ctx.indent += 1
    let bodyStr = ctx.genExpr(arm.body)
    ctx.indent = oldIndent
    result = ind & armHead & ":\n" & bodyStr
  else:
    # The indent is bumped for a BARE body too, and not only for a block.
    # An arm body is one *expression* here, but several of them emit more
    # than one LINE — a `send` is `enqueue` plus `tuckNotifySend`, and the
    # second line indents itself from `ctx.indent`. Left unbumped it landed
    # at the `of` level:
    #
    #     of 0:
    #       discard enqueue(Shard0Singleton.mailbox, ...)
    #     tuckNotifySend(Shard0Slot)      # <- falls out of the arm
    #
    # which nim answers with "expression expected, but found 'keyword of'".
    # Only the FIRST line is prefixed here; the rest carry their own indent,
    # which is why the bump is what fixes them.
    let oldIndent = ctx.indent
    ctx.indent += 1
    let bodyStr = ctx.genExpr(arm.body)
    ctx.indent = oldIndent
    result = ind & armHead & ":\n" & ind & "  " & bodyStr
  if narrowedKey != "": ctx.matchNarrowed.del(narrowedKey)
  result

proc genExprMatch(ctx: var CodegenCtx, e: Expr): string =
  ## A `match` as a Nim case expression; a payload sum switches on `.kind`.
  ## An error match with no `_` gets an `else: discard`, since error codes
  ## are an open set.
  if e.subject == nil: return "discard"
  let ind = "  ".repeat(ctx.indent)
  var subjectStr = ctx.genExpr(e.subject)
  let subjectRecvStr = subjectStr
  if payloadSumTypeName(ctx.module, ctx.res.typeFor(e.subject)) != "":
    subjectStr = subjectStr & ".kind"
  let (errMatch, hasWild) = analyzeMatchArms(e)
  var cases: seq[string]
  for arm in e.arms:
    var patStr = genPatternStr(arm.pattern)
    cases.add(ctx.processMatchArm(arm, patStr, subjectRecvStr, ind))
  if errMatch and not hasWild:
    cases.add(ind & "else: discard")
  "(case " & subjectStr & "\n" & cases.join("\n") & ")"


proc genExprSend(ctx: var CodegenCtx, e: Expr): string =
  ## `Actor send handler {payload}`: enqueue the message on the actor's
  ## mailbox, then notify that actor's scheduler slot.
  # `ActorType send handler {payload}` — enqueue a Msg to the actor's
  # singleton mailbox, then wake the scheduler. The message envelope mirrors
  # genActor: kind = msg<Handler>, fields from the payload struct.
  let singleton = actorSingletonName(e.sendActor)
  let msgType = e.sendActor & "Msg"
  let variant = "msg" & capitalize(e.sendHandler)
  var ctorArgs = TagField & ": " & variant
  if e.sendPayload != nil and e.sendPayload.kind == exkStruct:
    for f in e.sendPayload.fields:
      ctorArgs.add(", " & f.name & ": " & ctx.genExpr(f.value))
  let ind = repeat("  ", ctx.indent)
  # statement form: enqueue + notify on two lines at the current indent.
  #
  # The notify NAMES the actor. It used to take no argument, so the runtime
  # had to take a global lock and signal every actor in the program to reach
  # the one that owned this mailbox — O(actors) per send, on a line shared by
  # every sender. The slot global is right here at the send site.
  #
  # The enqueue is the actor's `on_full` (R6): the message is built once and
  # handed to the wrapper, which waits, stops or — `drop` — is the bare
  # enqueue every send used to be.
  let target = actorDeclNamed(ctx.module, ctx.realModules, e.sendActor)
  let mb = singleton & "." &
           (if urgentSend(target, e.sendHandler): UrgentMailbox else: "mailbox")
  let msg = msgType & "(" & ctorArgs & ")"
  let actor = actorLabel(target, e.sendActor)
  let enqueue =
    case actorOnFull(target)
    of ofDrop: "discard enqueue(" & mb & ", " & msg & ")"
    of ofWait: "sendWaiting(" & mb & ", " & msg & ", " &
               actorSlotName(e.sendActor) & ", " & escape(actor) & ")"
    of ofAssert: "sendAsserting(" & mb & ", " & msg & ", " & escape(actor) & ")"
  # An urgent send is handed over at once, batch or not (`flushNow`).
  let flush = if urgentSend(target, e.sendHandler): "\n" & ind & "flushNow(" & mb & ")"
              else: ""
  enqueue & flush & "\n" & ind & "tuckNotifySend(" & actorSlotName(e.sendActor) & ")"

proc selectTimeoutMs(ctx: var CodegenCtx, arm: SelectArm): string =
  ## The `timeout` arm's deadline as a plain int of milliseconds.
  ##
  ## `timeout {5.ms}` passes a duration payload; the runtime wants an int, so
  ## a single-field `{dur}` struct unwraps to its duration and converts. A
  ## bare `timeout 30` is already an int literal and passes through.
  let ms = ctx.genExpr(soleFieldValue(arm.arg))
  if arm.arg != nil and arm.arg.kind == exkLit: ms
  else: "int(" & ms & ")"

proc genExprSelect(ctx: var CodegenCtx, e: Expr): string =
  ## A task's `on select`: a read and/or timeout arm lowered onto the
  ## runtime's await primitives. The checker refuses every other arm shape.
  # task `on select` (spec §9.3), first cut: exactly a `read <fd>` arm and a
  # `timeout <ms>` arm race via tuckAwaitReadOrTimeout — true = fd readable
  # (run the read body), false = deadline (run the timeout body).
  # Classified, not string-compared: `timeout.5s` is not `timeout`, and the
  # bare compare that missed it is what dropped whole handler bodies into a
  # `discard`. The checker now REFUSES any arm this cannot lower
  # (failIfUnlowerableArm), so the fallback below is unreachable for a
  # checked program and stays only as a belt for direct codegen callers.
  proc armBody(ctx: var CodegenCtx, body: Expr, ind: string,
               nest = true): string =
    ## An arm body is a BLOCK or a single expression, so it is emitted the way a
    ## match arm's is: a block indents itself, an expression gets the branch
    ## indent prefixed. Emitting a block with the expression rule produced
    ## "invalid indentation" the moment arms gained blocks.
    ##
    ## `nest` says whether the body sits inside a branch. The two-arm form
    ## lowers to `if:`/`else:` and its bodies are one level in; the one-arm form
    ## lowers to straight-line code — the await, then the body — and its body
    ## stays at the SAME level. Nesting a sequential body produced Nim's
    ## "invalid indentation".
    if body != nil and body.kind == exkBlock:
      let saved = ctx.indent
      if nest: ctx.indent += 1
      result = ctx.genExpr(body)
      ctx.indent = saved
    elif nest:
      result = ind & "  " & ctx.genExpr(body)
    else:
      result = ind & ctx.genExpr(body)

  var readArm, timeoutArm: ptr SelectArm = nil
  for arm in e.selArms.mitems:
    case arm.sourceKind
    of sskRead: readArm = addr arm
    of sskTimeout: timeoutArm = addr arm
    of sskTimeoutTyped, sskOther: discard   # refused by the checker
  let ind = repeat("  ", ctx.indent)
  # A select with ONE arm is a plain await, not a race. Both single-arm forms
  # are natural to write — "await this read", "wait this long" — and both used
  # to fall to the marker below, which emitted `discard` and threw the arm's
  # body away: the task then answered with a zero-valued record instead of
  # what the arm returned (issue #56). Each runtime already had the primitive.
  # SEQUENTIAL, not nested: the await and the arm body are two statements at
  # the same level, so the body takes `ind` and not a deeper one. The two-arm
  # form indents its bodies only because they sit inside `if:`/`else:`.
  if readArm != nil and timeoutArm == nil:
    return "tuckAwaitRead(" & ctx.genExpr(readArm.arg) & ")\n" &
           ctx.armBody(readArm.body, ind, nest = false)
  if timeoutArm != nil and readArm == nil:
    return "tuckSleep(" & ctx.selectTimeoutMs(timeoutArm[]) & ")\n" &
           ctx.armBody(timeoutArm.body, ind, nest = false)
  if readArm != nil and timeoutArm != nil:
    let fd = ctx.genExpr(readArm.arg)
    let ms = ctx.selectTimeoutMs(timeoutArm[])
    let readBody = ctx.armBody(readArm.body, ind)
    let toBody = ctx.armBody(timeoutArm.body, ind)
    "if tuckAwaitReadOrTimeout(" & fd & ", " & ms & "):\n" & readBody &
      "\n" & ind & "else:\n" & toBody
  else:
    # Unreachable for a checked program — failIfUnlowerableArm rejects these
    # before emission. Kept as a visible marker rather than silence.
    ind & "discard  # select: no lowerable arm (checker should have refused)"

# Declaration codegen (genDecl and everything it dispatches to — fn/object/
# actor/registry/register/mixin/err-handler) now lives in
# codegen_decl.nim, imported above.
