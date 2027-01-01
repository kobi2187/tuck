# compiler/codegen/c/c_calls.nim
#
# Calls and construction: records, sum variants, combinators, conversions, the
# runtime's own fns, member calls, generic instances and their providers, the
# moved twin, interface values, and field reads.
import std/[options, sets, strutils, tables]
import ../../[ast, ast_query, call_args, codegen_common, lowering, record_shape,
              resolution, twin_calls, twin_shape]
import ./c_ctx, ./c_types, ./c_helpers, ./c_text, ./c_instances, ./c_literals, ./c_ops,
       ./c_registry, ./c_hardware, ./c_frames, ./c_actors

proc callArgs*(ctx: CCodegenCtx, e: Expr): seq[Expr] =
  ## The arguments in the callee's parameter order.
  if e.isPayloadCall: payloadArgs(ctx.res, ctx.module, e) else: e.args

# --- construction ------------------------------------------------------------------

proc validated*(ctx: var CCodegenCtx, typeName: string, s: Shape, value: string): string =
  ## A value of an invariant-carrying type is checked where it is made.
  if not ctx.hasInvariants(typeName): return value
  result = ctx.temp(s, value)
  ctx.line(ctx.requestValidator(typeName) & "(" & result & ");")

proc genVariant*(ctx: var CCodegenCtx, typeName, variant: string, payload: Expr,
                 built: Type): string =
  ## `{payload} Sum.Variant`, or "" when `typeName` is no sum with that variant.
  ## `built` is the value's type: a generic sum's instance is one per closed
  ## type (#407), `Resource[int]`, which the name alone does not say.
  let d = ctx.res.typeDecls.getOrDefault(typeName)
  if d == nil or d.kind != dkType: return ""
  let s = ctx.shapeOf(if d.generics.len > 0: built
                      else: Type(kind: tkNamed, name: typeName))
  if s.kind notin {skEnum, skSum}: return ""
  for v in s.variants:
    if v.name != variant: continue
    if v.payload == nil or payload == nil: return ctx.tagValue(s, v.tag)
    return "(" & s.c & "){.kind = " & v.tag & ", .u = {." & v.member & " = " &
      ctx.genFields(v.payload, payload.fields) & "}}"
  ""

proc asVariantCall(ctx: var CCodegenCtx, e: Expr): string =
  let c = e.callee
  if c == nil or c.kind != exkField or c.receiver == nil or c.receiver.kind != exkVar: return ""
  let payload = if e.args.len == 1 and e.args[0].kind == exkStruct: e.args[0] else: nil
  ctx.genVariant(c.receiver.name, c.fieldName, payload, ctx.res.typeFor(e))

proc namedType(ctx: var CCodegenCtx, e: Expr): Type =
  ## The type a callee names, nil when it names none.
  if e.callee.kind != exkVar or e.callee.name in ctx.locals: return nil
  let d = ctx.res.typeDecls.getOrDefault(e.callee.name)
  if d == nil:
    if primOf(e.callee.name) == "": return nil
  elif d.kind == dkType and d.generics.len > 0: return ctx.res.typeFor(e)
  elif d.kind notin {dkType, dkObject}: return nil
  Type(kind: tkNamed, name: e.callee.name)

proc converted(ctx: var CCodegenCtx, e: Expr, s: Shape): string =
  ## `{value: x} T`: the one value, as a `T` declared over no number (those are
  ## an `exkCast`, lowering_conversions).
  let args = ctx.callArgs(e)
  if args.len != 1: cUnsupported("the conversion to '" & e.callee.name & "'", e)
  let v = ctx.genCExpr(args[0])
  if s.kind in {skInt, skFloat, skBool, skRaw, skEnum}: "((" & s.c & ")" & v & ")"
  else: v

proc asConversion(ctx: var CCodegenCtx, e: Expr): string =
  ## `{value: n} u16`, `{value: n} Celsius`, `{fields} Point`: a callee that
  ## names a type. "" when it names none.
  let t = ctx.namedType(e)
  if t == nil: return ""
  let s = ctx.shapeOf(t)
  if s.kind == skRecord and e.args.len == 1 and e.args[0].kind == exkStruct:
    ctx.validated(e.callee.name, s, ctx.genFields(s, e.args[0].fields))
  else: ctx.converted(e, s)

proc genCCombinator*(ctx: var CCodegenCtx, e: Expr): string =
  ## `bake` / `with` / `alias` / `merge`, from the shape record_shape decides.
  let shape = shapeOf(ctx.module, ctx.res, e)
  if shape.ctor == ckPassThrough: return ctx.genCExpr(shape.receivers[0])
  let s = if shape.ctor == ckStructural:
            ctx.shapeOf(Type(kind: tkRecord, fields: shape.declFields))
          else: ctx.shapeOf(Type(kind: tkNamed, name: shape.typeName))
  var recv: Table[NodeId, string]
  for r in shape.receivers:
    let v = ctx.genCExpr(r)
    recv[r.id] = if ctx.isPlace(r): v else: ctx.temp(ctx.shapeFor(r), v)
  var parts: seq[string]
  for f in shape.fields:
    let v = case f.src
            of vsExpr: ctx.genCExpr(f.value)
            of vsProject: recv[f.fromExpr.id] & "." & cName(f.fromField)
    parts.add "." & cName(f.name) & " = " & v
  result = "(" & s.c & "){" & parts.join(", ") & "}"
  if shape.invariantsOwed: result = ctx.validated(shape.typeName, s, result)

# --- the runtime's own fns -----------------------------------------------------------

proc genSetAt*(ctx: var CCodegenCtx, s: Shape, recv, index, value: string): string =
  ## `xs[i] = v`. The element it replaces is the container's, so it is dropped.
  let e = ctx.elemShape(s)
  if not ctx.owns(e): return ctx.indexText(s, recv, index, "setAt") & " = " & value
  let v = ctx.temp(e, value)
  let at = ctx.fresh()
  ctx.line(e.c & " *" & at & " = &" & ctx.indexText(s, recv, index, "setAt") & ";")
  ctx.line(ctx.dropStmt(e, "*" & at))
  "*" & at & " = " & v

proc holdIndices(ctx: var CCodegenCtx, place: Expr): seq[NodeId] =
  ## A store's outer indices, `g[a][b] = v`: each is worked out here, before
  ## the inner one and the value, and the place's text reads the results.
  ## A literal or a local reads the same later. Answers what it held.
  if place == nil: return
  case place.kind
  of exkField: return ctx.holdIndices(place.receiver)
  of exkBracket:
    if not ctx.res.hasCall(place): return
    let args = ctx.callArgs(ctx.res.call(place))
    result = ctx.holdIndices(args[0])
    let i = args[1]
    if i.kind == exkLit or i.kind == exkVar and i.name in ctx.locals: return
    let s = ctx.shapeFor(i)
    ctx.heldIndex[i.id] = ctx.temp(s, ctx.genCExpr(i))
    result.add i.id
  else: return

proc genIndexCall(ctx: var CCodegenCtx, e: Expr, name: string): string =
  ## What `xs[i]` and `xs[i] = v` were resolved to.
  let args = ctx.callArgs(e)
  let s = ctx.shapeFor(args[0])
  if name in ["tuckAt", "tuckArrayAt"]:
    if args[1].id in ctx.heldIndex:
      return ctx.indexText(s, ctx.genCExpr(args[0]), ctx.heldIndex[args[1].id])
    let v = ctx.genOperands(args, @[])
    return ctx.indexText(s, v[0], v[1])
  # The container is changed in place, so it is never copied aside.
  let index = ctx.shapeFor(args[1])
  let held = ctx.holdIndices(args[0])
  let v = ctx.genOperands(args[1 .. 2], @[index, ctx.elemShape(s)])
  result = ctx.genSetAt(s, ctx.genCExpr(args[0]), v[0], v[1])
  for id in held: ctx.heldIndex.del id

proc genEcho(ctx: var CCodegenCtx, e: Expr): string =
  ## The builtin debug print.
  for a in ctx.callArgs(e):
    let s = ctx.shapeFor(a)
    let t = ctx.temp(ctx.shapeOf(Type(kind: tkNamed, name: "str")),
                     ctx.valueText(s, ctx.genCExpr(a)))
    ctx.line("tk_print(" & t & ");")
    ctx.line("tk_str_drop(&" & t & ");")
  "tk_print_line(TK_LIT(\"\"))"

proc genSizeOf(ctx: var CCodegenCtx, e: Expr, name: string): string =
  let a = e.args[0]
  let s = if a.kind == exkVar and a.name notin ctx.locals:
            ctx.shapeOf(Type(kind: tkNamed, name: a.name))
          else: ctx.shapeFor(a)
  if name == "sizeof": "((int64_t)sizeof(" & s.c & "))"
  else: "((int64_t)offsetof(struct { char c; " & s.c & " v; }, v))"

# --- plain calls -----------------------------------------------------------------------

proc providersOf(ctx: var CCodegenCtx, f: FnEntry, types: seq[Type]): Table[string, string] =
  ## The fns a group bound promises and the callee's own module cannot name
  ## (A34): found here, by the type of the argument, and part of the instance.
  let home = ctx.moduleAt(f.home)
  for need in providerNeeds(home, ctx.realModules, f.d):
    if need.paramIdx >= types.len or types[need.paramIdx] == nil or
       types[need.paramIdx].kind != tkNamed: continue
    let t = types[need.paramIdx]
    let (m, name) = providerFor(ctx.module, ctx.realModules, need, t.name)
    if name != "":
      result[need.req] = ctx.requestFn(ctx.lookupIn(m, name), initTable[string, Type]())
    elif need.req in ctx.providers: result[need.req] = ctx.providers[need.req]

proc genArgs(ctx: var CCodegenCtx, f: FnEntry, args: seq[Expr],
             binds: Table[string, Type], byRef: bool): seq[string] =
  ## Each argument as its parameter's type; one passed by address is a place.
  var want: seq[Shape]
  var values: seq[Expr]
  var refs: HashSet[int]
  for i, a in args:
    if i < f.d.fnParams.len:
      let name = f.d.fnParams[i].name
      if (f.refSelf and name == "self") or (byRef and name in f.d.refParams):
        refs.incl i
        continue
      ctx.inModule(f.home, binds): want.add ctx.shapeOf(f.d.fnParams[i].typ)
    else: want.add ctx.shapeFor(a)
    values.add a
  let texts = ctx.genOperands(values, want)
  var next = 0
  for i, a in args:
    if i in refs: result.add ctx.addressOf(a)
    else:
      result.add texts[next]
      inc next

proc chainedFields(ctx: var CCodegenCtx, e: Expr, f: FnEntry): Option[seq[string]] =
  ## A call's record handed straight on (`x parse select`): the fields that
  ## feed `f`, when its params are not that record itself.
  if e.args.len != 1 or e.args[0].kind != exkCall or f.d.fnParams.len == 0 or
     f.d.fnGenerics.len > 0: return none(seq[string])
  let s = ctx.shapeFor(e.args[0])
  if s.kind != skRecord: return none(seq[string])
  var picked: seq[string]
  for i, p in f.d.fnParams:
    if ctx.shapeOf(p.typ).key == s.key: return none(seq[string])
    let name = fieldFor(ctx.res, e, i, p.name)
    for field in s.fields:
      if field.name == name: picked.add name
  if picked.len == f.d.fnParams.len: some(picked) else: none(seq[string])

proc explodedArg(ctx: var CCodegenCtx, e: Expr, f: FnEntry): Option[seq[string]] =
  ## A record standing for its payload: its fields, in param order.
  var fields = recordArgFields(ctx.res, ctx.module, e)
  if fields.isNone: fields = ctx.chainedFields(e, f)
  if fields.isNone: return none(seq[string])
  var recv = ctx.genCExpr(e.args[0])
  if e.args[0].kind != exkVar: recv = ctx.temp(ctx.shapeFor(e.args[0]), recv)
  var parts: seq[string]
  for f in fields.get: parts.add recv & "." & cName(f)
  some(parts)

proc argTypes(ctx: var CCodegenCtx, e: Expr, args: seq[Expr]): seq[Type] =
  ## The arguments' closed types, a payload variable's fields for its own.
  let fields = recordArgFields(ctx.res, ctx.module, e)
  if fields.isNone:
    for a in args: result.add ctx.typeAt(a)
    return
  let s = ctx.shapeFor(e.args[0])
  for name in fields.get:
    for f in s.fields:
      if f.name == name: result.add f.typ

type CallParts = object
  ## A call of a declared fn, its arguments worked out.
  binds: Table[string, Type]
  providers: Table[string, string]
  twin: bool
  texts: seq[string]

proc callParts(ctx: var CCodegenCtx, e: Expr, f: FnEntry): CallParts =
  let args = ctx.callArgs(e)
  var types: seq[Type]
  if f.d.fnGenerics.len > 0: types = ctx.argTypes(e, args)
  if f.d.fnGenerics.len > 0:
    result.binds = ctx.bindingsOf(f.d, types, ctx.typeAt(e), ctx.res.callTypeArgsFor(e))
    result.providers = ctx.providersOf(f, types)
  result.twin = callsTwin(e)
  let exploded = ctx.explodedArg(e, f)
  result.texts = if exploded.isSome: exploded.get
                 else: ctx.genArgs(f, args, result.binds, result.twin or ctx.movedParamOf(f) == "")

proc genFnCall(ctx: var CCodegenCtx, e: Expr, f: FnEntry): string =
  let c = ctx.callParts(e, f)
  result = ctx.requestFn(f, c.binds, c.providers, c.twin) & "(" & c.texts.join(", ") & ")"
  let invRet = foreignInvariant(ctx.module, f.d)
  if invRet != "": result = ctx.validated(invRet, ctx.shapeOf(f.d.fnReturnType), result)

proc genNewFrame*(ctx: var CCodegenCtx, e: Expr, at, slot, dest: string): string =
  ## The frame of a call of a task, or of a fn that can pause: built at `at`
  ## (null: on the heap), not yet run. `slot` is told when it is over, and its
  ## value goes to `dest`.
  let f = ctx.calleeOf(e)
  let c = ctx.callParts(e, f)
  var texts = @[at, slot, dest]
  let copies = ctx.movedParamOf(f) != "" and not c.twin
  for i, p in f.d.fnParams:
    # What its body owns is its own, as in a borrowing call (c_fns.genWrapper).
    if copies and p.name in f.d.ownedParams:
      var s: Shape
      ctx.inModule(f.home, c.binds): s = ctx.shapeOf(p.typ)
      texts.add ctx.copyText(s, c.texts[i])
    else: texts.add c.texts[i]
  "TuckNewˑ" & ctx.requestFrame(f) & "(" & texts.join(", ") & ")"

proc genTaskCall(ctx: var CCodegenCtx, e: Expr): string =
  ## A task called outside a frame. Bound to a name, this fn waits for it
  ## here, its frame on this very stack; else it runs when its turn comes, and
  ## there is no value.
  if e.id notin ctx.awaited:
    ctx.line("tk_ready(&" & ctx.genNewFrame(e, "0", "0", "0") & "->tk_hdr);")
    return ""
  let f = ctx.calleeOf(e)
  let slot = ctx.fresh()
  var s: Shape
  ctx.inModule(f.home, initTable[string, Type]()): s = ctx.shapeOf(f.d.fnReturnType)
  let void = s.kind == skVoid
  ctx.line("tk_slot " & slot & " = {0};")
  ctx.line("TuckFˑ" & ctx.requestFrame(f) & " " & slot & "f;")
  if not void: ctx.line(s.c & " " & slot & "v;")
  let frame = ctx.genNewFrame(e, "&" & slot & "f", "&" & slot, if void: "0" else: "&" & slot & "v")
  ctx.line("tk_ready(&" & frame & "->tk_hdr);")
  ctx.line("tk_await_main(&" & slot & ");")
  if void: "true" else: slot & "v"

proc genValueCall(ctx: var CCodegenCtx, e: Expr): string =
  ## A call through a value: a param, a local or a field of fn type.
  let t = ctx.typeAt(e.callee)
  var want: seq[Shape]
  if t != nil and t.kind == tkFunc:
    for p in t.params: want.add ctx.shapeOf(p)
  let f = ctx.genCExpr(e.callee)
  f & "(" & ctx.genOperands(ctx.callArgs(e), want).join(", ") & ")"

proc asIntrinsic(ctx: var CCodegenCtx, e: Expr, name: string): string =
  ## A callee the emitter itself answers for, or "".
  case name
  of "tuckAt", "tuckSetAt", "tuckArrayAt", "tuckArraySetAt": ctx.genIndexCall(e, name)
  of "tuckTurn": "tk_turn()"
  of "tuckTurnEnds": "tk_turn_ends()"
  else:
    if name notin ctx.providers: ""
    else: ctx.providers[name] & "(" & ctx.genOperands(ctx.callArgs(e), @[]).join(", ") & ")"

proc isValueCallee(ctx: var CCodegenCtx, e: Expr, name: string): bool =
  ## Does the callee hold a fn, rather than name one nothing here declares?
  if e.callee.kind == exkQualified: return ctx.typeAt(e.callee) != nil
  name == "" or name in ctx.locals or ctx.res.isOwnerField(e.callee) or
    ctx.res.hasCall(e.callee)

proc genCCall*(ctx: var CCodegenCtx, e: Expr): string =
  if taskCallee(ctx.res, ctx.module, e) != nil: return ctx.genTaskCall(e)
  result = ctx.asActorCall(e)
  if result != "": return
  let name = calleeName(e)
  result = ctx.asVariantCall(e)
  if result != "": return
  case callForm(ctx.res, ctx.module, e)
  of cfEcho: return ctx.genEcho(e)
  of cfSizeOf, cfAlignOf: return ctx.genSizeOf(e, name)
  of cfOffsetOf: cUnsupported("offsetof", e)
  of cfRuntime, cfFn: result = ctx.asIntrinsic(e, name)
  if result != "": return
  if name notin ctx.locals or memberCallee(ctx.res, ctx.module, e) != "":
    let f = ctx.calleeOf(e)
    if f.d != nil: return ctx.genFnCall(e, f)
  result = ctx.asConversion(e)
  if result != "": return
  result = ctx.asRaise(e, name)
  if result != "": return
  if not ctx.isValueCallee(e, name): cUnsupported("the call of '" & name & "'", e)
  result = ctx.genValueCall(e)

# --- interface values ------------------------------------------------------------------

proc satisfier(s: Shape, obj: string): ShapeVariant =
  for v in s.variants:
    if v.name == obj: return v
  cUnsupported("the satisfier '" & obj & "'")

proc ifacePayload*(ctx: var CCodegenCtx, e: Expr): string =
  let v = ctx.shapeFor(e.tagSubject).satisfier(e.tagObject)
  "(" & ctx.genCExpr(e.tagSubject) & ").u." & v.member

proc ifaceIs*(ctx: var CCodegenCtx, e: Expr): string =
  let s = ctx.shapeOf(Type(kind: tkNamed, name: e.tagIface))
  "((" & ctx.genCExpr(e.tagSubject) & ").kind == " & s.satisfier(e.tagObject).tag & ")"

proc genIfaceWrap*(ctx: var CCodegenCtx, e: Expr, w: tuple[objName, iface: string]): string =
  ## A concrete object entering an interface's place is copied into it.
  let (iface, obj) = resolveWrapNames(ctx.module, w.iface, w.objName)
  let inner = case e.kind
              of exkCall: ctx.genCCall(e)
              of exkIfacePayload: ctx.ifacePayload(e)
              else: ctx.genCVar(e)
  let s = ctx.shapeOf(Type(kind: tkNamed, name: iface))
  let v = s.satisfier(obj)
  "(" & s.c & "){.kind = " & v.tag & ", .u = {." & v.member & " = " & inner & "}}"

proc genDispatchArm(ctx: var CCodegenCtx, arm: DispatchArm, v: ShapeVariant, recv, into: string) =
  let bound = cName(arm.bindName)
  ctx.line("case " & v.tag & ": {")
  ctx.nested:
    ctx.define(arm.bindName, v.payload.typ)
    ctx.line(v.payload.c & " " & bound & " = " & recv & "->u." & v.member & ";")
    let call = ctx.genCExpr(arm.call)
    ctx.line((if into == "": "" else: into & " = ") & call & ";")
    if arm.writesBack: ctx.line(recv & "->u." & v.member & " = " & bound & ";")
    ctx.line("break;")
  ctx.line("}")

proc genCIfaceCall*(ctx: var CCodegenCtx, e: Expr): string =
  ## A call through an interface value: a switch on which object it holds.
  let s = ctx.shapeOf(Type(kind: tkNamed, name: e.dispatchIface))
  let recv = ctx.fresh()
  let address = ctx.addressOf(e.dispatchRecv)
  ctx.line(s.c & " *" & recv & " = " & address & ";")
  let ret = ctx.canon(ctx.res.typeFor(e))
  if not ret.isVoid:
    result = ctx.fresh()
    ctx.line(ctx.cType(ret) & " " & result & " = " & ctx.shapeOf(ret).zero & ";")
  ctx.line("switch (" & recv & "->kind) {")
  for arm in e.dispatchArms: ctx.genDispatchArm(arm, s.satisfier(arm.satisfier), recv, result)
  ctx.line("default: break;")
  ctx.line("}")

# --- field reads --------------------------------------------------------------------------

proc sharedAccess(ctx: var CCodegenCtx, s: Shape, e: Expr, owners: seq[string]): string =
  ## A field several variants share, as a place: the live one's.
  let name = "sharedˑ" & s.key & "ˑ" & e.fieldName & "ˑ" & owners[0]
  var typ: Type
  var cases = ""
  for v in s.variants:
    if v.name notin owners: continue
    for f in v.payload.fields:
      if f.name == e.fieldName:
        typ = f.typ
        cases.add "  case " & v.tag & ": return &v->u." & v.member & "." & f.c & ";\n"
  if name notin ctx.prog.done:
    ctx.prog.done.incl name
    let sig = "static " & ctx.cType(typ) & " *" & name & "(" & s.c & " *v)"
    ctx.prog.protos.add sig & ";\n"
    ctx.prog.helpers.add sig & " {\n  switch (v->kind) {\n" & cases &
      "  default: break;\n  }\n  tk_unreachable();\n}\n"
  "(*" & name & "(" & ctx.addressOf(e.receiver) & "))"

proc sumField(ctx: var CCodegenCtx, e: Expr): string =
  ## `v.field` on a sum that carries data: the live variant's.
  let t = ctx.typeAt(e.receiver)
  if t == nil or t.kind notin {tkNamed, tkApp}: return ""   # an applied sum too (#407)
  let s = ctx.shapeOf(t)
  if s.kind != skSum: return ""
  let recv = ctx.genCExpr(e.receiver)
  let f = sumFieldRead(ctx.res, ctx.module, e, ctx.matchNarrowed.getOrDefault(recv))
  if f.accessor != "": return ctx.sharedAccess(s, e, ctx.res.payloadOwnersOf(e))
  for v in s.variants:
    if v.name == f.owner: return "(" & recv & ").u." & v.member & "." & cName(e.fieldName)
  ""

proc statusTest(ctx: var CCodegenCtx, e: Expr): string =
  "((" & ctx.genCExpr(e.receiver) & ").status == " &
    [scOk: "TK_OK", scNone: "TK_ABSENT", scErr: "TK_ERR"][statusAsked(e)] & ")"

proc genLen(ctx: var CCodegenCtx, e: Expr): string =
  let s = ctx.shapeFor(e.receiver)
  if s.kind == skArray: $s.count else: "(" & ctx.genCExpr(e.receiver) & ").len"

proc asDeclaredField(ctx: var CCodegenCtx, e: Expr): string =
  ## A field of something declared, not of a value: a register, a buffer. ""
  ## for any other.
  if e.receiver == nil: return ""
  if ctx.isActorSelf(e.receiver): return ctx.owner & "." & cName(e.fieldName)
  case e.receiver.kind
  of exkActorRef: ctx.actorField(e)
  of exkRegisterRef: ctx.genCRegisterRead(e)
  else: ctx.asBufferField(e)

proc genCField*(ctx: var CCodegenCtx, e: Expr): string =
  ## A `.name`: a resolved call, a status, a length, a variant, or a field.
  if isInputField(e, ctx.currentParams): return ctx.localText(e.fieldName)
  if isErrorDotRef(e): return errCodeText(e.fieldName)
  if isResultStatusTest(e): return ctx.statusTest(e)
  if isLenOnSized(ctx.res, e): return ctx.genLen(e)
  if ctx.res.hasCall(e): return ctx.genCExpr(ctx.res.call(e))
  result = ctx.asDeclaredField(e)
  if result != "": return
  if e.receiver != nil and e.receiver.kind == exkVar and
     e.receiver.name notin ctx.locals:
    result = ctx.genVariant(e.receiver.name, e.fieldName, e.dotArg, ctx.res.typeFor(e))
    if result != "": return
  result = ctx.sumField(e)
  if result != "": return
  let recv = ctx.genCExpr(e.receiver)
  result = (if ctx.isPlace(e.receiver): recv else: "(" & recv & ")") & "." & cName(e.fieldName)
