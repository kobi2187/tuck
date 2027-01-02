# compiler/lowering.nim
#
# STAGE 7 OF THE PIPELINE — make the tree boring before emitting it.
#
# Lowering rewrites constructs that are pleasant to WRITE into constructs that
# are easy to EMIT. Every shape eliminated here is one that neither backend
# has to learn — and with two backends, that saving doubles.
#
# Two jobs in this compiler, both worth understanding as examples of the idea:
#
# 1. REGISTRY RAISES BECOME ORDINARY CALLS. `Registry.raise SomeEvent` reads
#    nicely and parses into an awkward tree: a call whose callee is a call
#    whose argument is a field access. Lowering flattens it into a plain call
#    to `raise_Registry_SomeEvent`. Codegen then emits it like any other call
#    and never learns that registries exist at all.
#
# 2. PAYLOAD EXPLOSION. Tuck lets you hand a struct to a function that declares
#    separate parameters, matched up BY NAME rather than by position. That
#    matching happens here, and the call is rewritten into positional
#    arguments, so codegen just emits arguments in order.
#
# Both have the same shape: something friendly at the source level becomes
# something dull before the emitter sees it. That is the entire purpose of a
# lowering pass, in any compiler.
#
# WHY EACH BACKEND LOWERS ITS OWN COPY. lowerModule mutates the tree in place.
# tuck.nim gives each backend a deepCopy to lower, because otherwise the second
# backend would be lowering already-lowered code — mangling names twice,
# exploding payloads that were already exploded. The passes here are written to
# be idempotent where practical, but the deep copy is what actually guarantees
# it.
import std/sequtils
import ast
import resolution
import ast_query
import lowering_recursive   # recursive sum edges get a Seq handle
import lowering_slab        # a field through a slab reference reads the checked cell
import lowering_decisions   # a decision table becomes a match or an if chain
import lowering_chains      # a `..` chain becomes statements
import lowering_iface       # a call through an interface becomes a dispatch
import lowering_alias       # an argument aliasing a by-reference receiver is copied
import lowering_connections  # a task is a holder; handles given are passed
import lowering_optional    # a plain T into a ?T place is wrapped; T? fields start absent
import lowering_saturating  # a chain stored into a [saturating] type is clamped once
import lowering_conversions # one node for every numeric conversion
import lowering_match_binds # a binding match arm becomes a catch-all
import lowering_handover    # `@field` reads the field and leaves `none`
import call_args           # which payload field feeds which param
import options
import tables

proc getFieldsForType*(res: Resolution, m: Module, t: Type): seq[FieldDef]

proc namedTypeFields(res: Resolution, m: Module, t: Type): seq[FieldDef] =
  ## The fields behind a NAME. Follows the edge the checker recorded
  ## (resolveTypeNames) rather than matching t.name against the decl list — the
  ## name is what the user wrote, the edge is what it means, and after mangling
  ## the two differ.
  let d = res.declForType(t)
  if d == nil:
    # #21: every named type the checker makes carries its edge from birth
    # (typecheck_collect.namedType). A miss here that the decl list WOULD
    # answer is that bug back — say so, rather than quietly rescanning by
    # name, which is how it stayed hidden and made emit quadratic (#23).
    doAssert m.findDecl(dkType, t.name) == nil,
      "lowering: type '" & t.name & "' has a declaration but no edge to it (#21)"
    return @[]
  # An object keeps its fields in objFields, not typeBody, and `+ Record`
  # merges more in — composedFields answers both. Records fall through to
  # their body as before.
  if d.kind != dkType: return composedFields(m, d)
  getFieldsForType(res, m, d.typeBody)

proc renamedFields(res: Resolution, m: Module, t: Type): seq[FieldDef] =
  ## The underlying type's fields, with `renames` applied to their names.
  result = getFieldsForType(res, m, t.underlying)
  for f in result.mitems:
    for r in t.renames:
      if f.name == r[0]:
        f.name = r[1]
        break

proc unionFields(res: Resolution, m: Module, t: Type): seq[FieldDef] =
  ## Every member's fields, concatenated — a union is flattened, not tagged.
  for mem in t.members:
    result.add(getFieldsForType(res, m, mem))

proc getFieldsForType*(res: Resolution, m: Module, t: Type): seq[FieldDef] =
  ## The fields of a type, whichever way it was written: an inline record has
  ## them directly, a named type needs its declaration looked up, a union or
  ## rename needs its members flattened first. Callers asking "what fields does
  ## this have?" should not have to care which case they are in.
  if t == nil: return @[]
  case t.kind
  of tkRecord: t.fields
  of tkNamed: namedTypeFields(res, m, t)
  of tkUnion: unionFields(res, m, t)
  of tkRename: renamedFields(res, m, t)
  # Named rather than `else: discard`: these kinds genuinely have no fields to
  # flatten, and saying so per kind means a new TypeKind stops compiling here
  # rather than silently answering "no fields".
  of tkTuple, tkApp, tkFunc, tkSum, tkEffect: @[]

proc lowerExpr(res: Resolution, e: Expr, m: Module)

proc recordArg(res: Resolution, m: Module, a: Expr, t: Type): Expr

proc eventFields(res: Resolution, registry, event: string): seq[FieldDef] =
  for d in res.registryNames.values:
    if d.name != registry: continue
    for v in d.variants:
      if v.name == event: return v.fields

proc raiseArgs(res: Resolution, m: Module, payload: Expr, declared: seq[FieldDef]): seq[Expr] =
  for p in declared:
    for f in payload.fields:
      if f.name == p.name: result.add res.recordArg(m, f.value, p.typ)

proc raiseParts(e: Expr): tuple[field, event: Expr, payload: seq[Expr]] =
  ## The `Registry.raise` access, the event and the payload of a raise, in
  ## either of the two shapes below; nil for any other call.
  let c = e.callee
  if c == nil: return
  if c.kind == exkCall and c.callee != nil and c.callee.kind == exkVar and
     c.args.len == 1:
    result = (c.args[0], c.callee, e.args)
  elif c.kind == exkVar and e.args.len == 1:
    result = (e.args[0], c, @[])
  let f = result.field
  if f == nil or f.kind != exkField or f.fieldName != "raise" or
     f.receiver == nil or f.receiver.kind != exkRegistryRef: result.field = nil

proc flattenRegistryRaise(res: Resolution, m: Module, e: Expr) =
  ## `Registry.raise Event` — Tuck's ordinary postfix-call grammar applied
  ## twice over, and the two arities parse to two DIFFERENT shapes:
  ##
  ##   no payload:   `Registry.raise Event`
  ##                 ONE exkCall: callee = Event (exkVar), args = [the
  ##                 `.raise` field access].
  ##
  ##   with payload: `Registry.raise Event {payload}`
  ##                 `{payload}` is applied to `Registry.raise Event` as
  ##                 ITS OWN callee-expression — Tuck's standard
  ##                 `{payload} calleeExpr` form, where calleeExpr here
  ##                 happens to be a call. So this is a DOUBLY-NESTED
  ##                 exkCall: outer.args = [payload struct], outer.callee =
  ##                 an exkCall whose OWN callee = Event and args = [the
  ##                 `.raise` field access].
  ##
  ## A payload's fields are the arguments, in the order the event declares
  ## them, as a fn's are: handed on as written, `raise Low {b: 2, a: 1}` gave
  ## `a` the 2 on Nim, Odin and D (#327).
  ##
  ## Both flatten to a plain call to `raise_Registry_Event` — which every
  ## backend already generates (nim_registry.genRegistry,
  ## odin_registry.genRegistry) and emits like any other call,
  ## never learning registries exist.
  ##
  ## The no-payload shape was never actually matched here: the ORIGINAL
  ## guard checked only for the doubly-nested (with-payload) shape — right
  ## for `known_bugs.nim`'s own regression test (`AppEvents.raise LowMemory
  ## {remaining: 42}`), which is why that one passed — but a payload-free
  ## raise (`SystemEvents.raise PlaybackStarted`, the only kind example 20
  ## uses) is the SINGLE-level shape, which the guard's `e.callee.kind ==
  ## exkCall` check always rejected. This pass was therefore a silent
  ## no-op for every payload-free raise in the corpus, and codegen fell
  ## through to a plain call reading the event name as the function and
  ## `Registry.raise` as its one argument
  ## ("PlaybackStarted(tuck_SystemEvents.raise)"). Confirmed by dumping
  ## the real AST (`tuck p --ast`) for both shapes side by side.
  let (fieldNode, eventNameNode, payloadArgs) = raiseParts(e)
  if fieldNode == nil: return
  let registry = fieldNode.receiver.refName
  e.callee = Expr(span: e.span, kind: exkVar,
                  name: raiseProcName(registry, eventNameNode.name))
  e.args = payloadArgs
  if payloadArgs.len == 1 and payloadArgs[0].kind == exkStruct:
    e.args = res.raiseArgs(m, payloadArgs[0], res.eventFields(registry, eventNameNode.name))
    e.argsExploded = true

proc memberParams(res: Resolution, e, inner: Expr): seq[string] =
  ## The member fn's parameter names, in order, as the checker recorded them:
  ## against the call as written, else against the call it resolved to.
  result = res.callParamsFor(e)
  if result.len == 0: result = res.callParamsFor(inner)

proc payloadArgsForMember(res: Resolution, e: Expr, params: seq[string]): seq[Expr] =
  ## The payload's fields, ordered to match the member's params and SKIPPING
  ## the receiver — the resolved inner call already supplied it, and the
  ## payload names `self` explicitly (it is an ordinary param, spec §5.1), so
  ## passing it again would duplicate the argument.
  let resolved = res.argFieldsFor(e)
  for i, paramName in params:
    if paramName == "self": continue
    let fieldName = if i < resolved.len and resolved[i].len > 0: resolved[i]
                    else: paramName
    for field in e.args[0].fields:
      if field[0] == fieldName:
        result.add(field[1])
        break

proc flattenMemberCallPayload(res: Resolution, e: Expr, m: Module) =
  ## `{self: b, count: 7} b.grow` — a call whose CALLEE is a member access the
  ## checker already resolved to its own call.
  ##
  ## Left alone the two calls nest: the callee emits `grow(b)` and the outer
  ## call appends its arguments, giving `grow(b)(b, 7)` — which every backend
  ## emitted, and which no target compiler accepts. `tuck ch` passed, so this
  ## reached all three as identically-wrong output.
  ##
  ## Same shape as flattenRegistryRaise above, and fixed the same way: one
  ## call, built once, here. Threading the receiver used to be left to the
  ## backends "which see the receiver" — but a decision made in three places
  ## was made wrong in three places.
  if e.callee == nil or e.callee.kind != exkField: return
  if not res.hasCall(e.callee): return
  let inner = res.call(e.callee)
  if inner == nil or inner.callee == nil: return
  var merged: seq[Expr]
  if inner.args.len > 0: merged.add(inner.args[0])   # the receiver
  let params = memberParams(res, e, inner)
  if params.len > 0 and e.args.len == 1 and e.args[0].kind == exkStruct:
    merged.add(payloadArgsForMember(res, e, params))
  else:
    for a in e.args: merged.add(a)
  e.callee = inner.callee
  e.args = merged

proc namedConstruction(res: Resolution, a: Expr, t: Type): Expr

proc declaredFields(m: Module, name: string): seq[FieldDef] =
  ## A record type's or an object's fields, from its declaration.
  let d = m.findDecl(dkType, name)
  if d != nil and d.typeBody != nil and d.typeBody.kind == tkRecord:
    return d.typeBody.fields
  let o = m.findDecl(dkObject, name)
  if o != nil: return composedFields(m, o)

proc constructRecordFields(res: Resolution, m: Module, e: Expr)

proc recordArg(res: Resolution, m: Module, a: Expr, t: Type): Expr =
  ## `a`, given for a place of type `t`: a record literal for a named record
  ## or object is that type's construction, to any depth.
  if a == nil or a.kind != exkStruct or t == nil or t.kind != tkNamed or
     not isRecordType(m, t.name): return a
  result = res.namedConstruction(a, t)
  res.constructRecordFields(m, result)

proc constructFieldsOf(res: Resolution, m: Module, lit: Expr,
                       declared: seq[(string, Type)]) =
  ## In the literal `lit`, each field declared as a named record and given a
  ## record literal gets that type's construction, to any depth.
  for i in 0 ..< lit.fields.len:
    for (name, t) in declared:
      if name == lit.fields[i].name:
        lit.fields[i].value = res.recordArg(m, lit.fields[i].value, t)

proc constructRecordFields(res: Resolution, m: Module, e: Expr) =
  ## Inside a construction — `{point: {x: 1, y: 2}, w: 3} Thing` — each field
  ## given a record literal for a named record type is that type's
  ## construction too, to any depth. The case TK-PA13's own message calls
  ## fine; it built on no backend, for the reason constructRecordArgs gives.
  if not isRecordConstruction(m, e): return
  res.constructFieldsOf(m, e.args[0], declaredFields(m, e.callee.name).mapIt((it.name, it.typ)))

proc settleMessagePayload(res: Resolution, m: Module, e: Expr) =
  ## The payload of a send and of a task's call stays a payload; a fn's is
  ## arguments by now. Its fields go in the order they are declared: Odin and
  ## D pass them by position, so `send put {b: 2, a: 1}` gave `a` the 2
  ## (#327). And a record literal in one is its type's construction, as an
  ## argument's is (#326).
  let lit = e.sendOrTaskPayload
  if lit == nil or lit.kind != exkStruct: return
  var params: seq[Param]
  if e.kind == exkSend:
    let d = m.findDecl(dkActor, e.sendActor)
    if d == nil or not d.findHandlerParams(e.sendHandler, params): return
  else:
    let d = res.taskCallee(m, e)
    if d == nil: return
    params = d.fnParams
  var ordered: seq[FieldInit]
  for p in params:
    for f in lit.fields:
      if f.name == p.name: ordered.add f
  if ordered.len == params.len: lit.fields = ordered
  res.constructFieldsOf(m, lit, params.mapIt((it.name, it.typ)))

proc namedConstruction(res: Resolution, a: Expr, t: Type): Expr =
  ## `{...}` as `{...} T`.
  result = Expr(span: a.span, kind: exkCall, args: @[a],
                callee: Expr(span: a.span, kind: exkVar, name: t.name))
  res.setType(result, t)

proc constructRecordArgs(res: Resolution, m: Module, e: Expr) =
  ## A record LITERAL passed for a parameter of a named record or object
  ## type — `{b: {tag: 9}} take` — becomes that type's construction,
  ## `{tag: 9} Bag`, which every backend prints as one. Left a bare literal,
  ## each printed an anonymous record (a Nim tuple, an Odin `TRec_tag`) that
  ## no host would pass as a `Bag` (#97). The checker accepted it by shape;
  ## the callee's declaration says the name.
  var callee = res.declFor(e)
  if callee == nil: callee = memberCallDecl(res, m, e)
  if callee == nil or callee.kind != dkFn: return
  for i in 0 ..< min(e.args.len, callee.fnParams.len):
    e.args[i] = res.recordArg(m, e.args[i], callee.fnParams[i].typ)

proc explodePayload(res: Resolution, m: Module, e: Expr) =
  ## `{a: 1, b: 2} f` -> `f(1, 2)`. One arg per declared param, in order.
  ##
  ## The checker recorded the callee's params when it resolved the call —
  ## for top-level fns and object members, never tasks (a task is the
  ## backends' to schedule) — so a RECORDED list means "safe to explode".
  ##
  ## A QUALIFIED callee (`fs::readFile`) explodes here too — the checker's
  ## mapping decides either way, so the callee's spelling was never a reason
  ## to treat the two differently. It used to be excluded, which left every
  ## backend re-implementing this loop for the qualified case.
  ##
  ## WHAT STILL REACHES THE BACKENDS as a payload: the checker records
  ## nothing for pending fns, distinct-type constructors (`5 Milliseconds`)
  ## and the combinators (`alias`) — measured, not assumed — and those are
  ## ordered by `call_args.payloadArgs` when printed (#22).
  ##
  ## WHICH FIELD FEEDS WHICH PARAM is `call_args.argsFor`'s, the list every
  ## backend prints: the checker's by-type mapping where it made one, else
  ## the param's own name, and every param asserted present. This used to be
  ## a copy of that loop that put a `none` literal where a field was missing.
  ## A callee the checker recorded as taking NO params gets no arguments —
  ## its recorded list was empty, which read as "not recorded" and left
  ## `{a: 1, b: 2} g` for the backends to print as `g(1, 2)`.
  if e.callee == nil or e.callee.kind notin {exkVar, exkQualified}: return
  if not e.isPayloadCall: return
  let known = res.knownCallParams(e)
  if known.isNone: return
  e.args = argsFor(res, e, known.get)
  e.argsExploded = true
  res.constructRecordArgs(m, e)

proc blockVoidIf(res: Resolution, e: Expr) =
  ## A one-line `if` that yields NOTHING — `if n > 2: {} hi else: {} lo`,
  ## void calls on both sides — is a statement (R3, ruled 2026-09-28): each
  ## branch becomes a one-statement block, so every backend prints the
  ## statement form. `isValueIf` is syntax, and a void call is syntactically
  ## an expression; only the type says there is no value. Printed as a
  ## value, Odin's ternary and D's `?:` refused the void operands and Nim put
  ## it at column 0. (Statement BRANCHES are `isValueIf`'s own rule.)
  if not isValueIf(e): return
  let t = res.typeFor(e)
  if t == nil or t.kind != tkNamed or t.name notin ["void", "unit"]: return
  e.thenBranch = Expr(span: e.thenBranch.span, kind: exkBlock,
                      stmts: @[e.thenBranch])
  e.elseBranch = Expr(span: e.elseBranch.span, kind: exkBlock,
                      stmts: @[e.elseBranch])

proc lowerExpr(res: Resolution, e: Expr, m: Module) =
  ## Rewrite one expression and everything under it.
  ##
  ## The traversal is `ast.children`; only two node kinds do anything beyond
  ## recursing, and both are calls. The bracket kinds are the one exception to
  ## the generic walk — they lower the checker-stamped `at()` call instead of
  ## their own children, because that call is what codegen emits and it is not
  ## a child of the sugar node.
  if e == nil: return
  case e.kind
  of exkBracket, exkBracketAssign:
    let c = res.call(e)
    if c != nil: lowerExpr(res, c, m)
    return
  # Every other kind walks its children generically. Listed rather than
  # `else: discard` so adding an ExprKind forces a decision here.
  of exkLit, exkVar, exkField, exkQualified, exkStruct, exkList, exkFill, exkCall,
     exkChain, exkBinary, exkUnary, exkCast, exkBlock, exkIf, exkMatch, exkFor,
     exkWhile, exkBreak, exkContinue, exkAssign, exkReturn, exkRaise,
     exkDiscard, exkTripleDot, exkEnter, exkStateIs, exkHandover, exkShareRef, exkRestart, exkImport, exkSend, exkSelect, exkCombinator,
     exkActorRef,
     exkRegisterRef, exkBufferRef, exkRegistryRef, exkPoolRef, exkSlabRef, exkArenaRef, exkMixinRef, exkCritical, exkDefer,
     exkFinish, exkHandleOpen, exkAcquire, exkOrdinal, exkValidate, exkIfaceCall,
     exkIfaceIs, exkLatestIs, exkIs, exkIfacePayload, exkWrapOk, exkAbsent, exkPoolOp, exkSlabCell, exkSlabOp, exkArenaReset,
     exkAppend, exkCopy, exkDrop, exkReset, exkProbe, exkEmpty, exkResConn:
    discard

  # flattenRegistryRaise runs BEFORE the recursive descent, not after: a
  # payload-bearing raise (`Registry.raise Event {payload}`) is a call whose
  # OWN callee is itself a call (`Event(Registry.raise)`) — a shape that,
  # read on its own, is INDISTINGUISHABLE from a complete, payload-free
  # raise (`Registry.raise Event`). Recursing into children first (as every
  # other pass here does) reaches that inner call before the outer one, so
  # it matches the payload-free case and rewrites itself — corrupting the
  # shape the OUTER call needed to recognize by the time control returns.
  # Found exactly this way: emitted `raise_X_Y()(42)`, a call ALREADY
  # flattened (empty parens) wrapped in a second, unflattened application.
  if e.kind == exkCall: flattenRegistryRaise(res, m, e)

  for c in e.children: lowerExpr(res, c, m)

  if e.kind == exkCall:
    flattenMemberCallPayload(res, e, m)
    explodePayload(res, m, e)
    res.constructRecordFields(m, e)
    res.settleMessagePayload(m, e)
  elif e.kind == exkSend:
    res.settleMessagePayload(m, e)
  elif e.kind == exkIf:
    blockVoidIf(res, e)

# Entry point for the pass. Two phases, in this order: type bodies are
# flattened first so the call-rewriting phase can look up a type's fields and
# get a plain record back, whatever the source declared.
proc mergeComposed(m: Module, d: Decl, compName: string,
                   renames: seq[(string, string)]): bool =
  ## Merge one `+ compName {old -> new}` record into object `d`, each renamed
  ## field under its new name (rewrite.composeMixins has already refused a
  ## rename of a field the record lacks). False when no record by that name
  ## is declared, which leaves the entry in place as a sketch.
  ## A `+ Mixin` never arrives here: rewrite.composeMixins materialised its
  ## fns before the checker ran.
  for cd in m.decls:
    if cd == nil or cd.name != compName: continue
    if cd.kind == dkType and cd.typeBody != nil and
       cd.typeBody.kind == tkRecord:
      for f in renamedFields(cd.typeBody.fields, renames): d.objFields.add(f)
      return true
  false

proc composeObject(m: Module, d: Decl) =
  ## Materialise every `+ X` entry in an object body, then drop the entry.
  ##
  ## `+` is SET UNION (spec §4.5), and it means two different things
  ## depending on what it names:
  ##   `+ AudioPlayer` — a record type: its FIELDS merge in flat, here.
  ##   `+ BulkOperations` — a mixin: its FNS become members of this object,
  ##   already done by rewrite.composeMixins so the checker sees them.
  ## Merge, not embed. Embedding a composed type as a nested field made the
  ## two forms mean different things, and the checker already treats a
  ## composed field as the object's own — `self.volume` typechecks, so the
  ## field has to actually be there.
  ##
  ## This ran at EMIT TIME in both existing backends, as two copies of the
  ## same walk (the Nim and Odin backends') differing only in
  ## how a field line is spelled. It is a whole-program fact, so it belongs
  ## here; each backend then emits a plain object and never learns that `+`
  ## exists. An unresolved name is left in place for the backend to report
  ## as a sketch, which is the one thing it does need to know.
  var kept: seq[Decl]
  for member in d.objMembers:
    if member == nil: continue
    if not isCompositionEntry(member):
      kept.add(member)
      continue
    if not mergeComposed(m, d, compositionTargetName(member), member.renames):
      kept.add(member)   # named nothing declared — sketch, the backend says so
  d.objMembers = kept

proc normalizeSelf(d: Decl) =
  ## An object member takes its object as `self`.
  ##
  ## This was re-derived at emit time by BOTH existing backends (codegen's
  ## genMemberFn and odin_fns.genOdinMemberFn held the same twenty
  ## lines with one word different), and the D backend had no copy at all —
  ## which is how a zero-parameter member came to emit a fn taking nothing
  ## and a body still mentioning `self`.
  ##
  ## Only the fact that is the same everywhere moves here: `self` EXISTS.
  ## (That `Self` means this object is bound earlier, by rewrite.bindSelf,
  ## so the checker sees it too.) HOW self is passed stays a backend
  ## question — Nim spells it `var T`, Odin `^T`, D `ref T` — decided from
  ## the parameter's name at emit time.
  ##
  ## Idempotent: a member that already declares `self` is left alone.
  let objType = Type(span: d.span, kind: tkNamed, name: d.name)
  for mem in d.objMembers:
    if mem == nil or mem.kind != dkFn: continue
    var hasSelf = false
    for p in mem.fnParams:
      if p.name == "self": hasSelf = true
    if not hasSelf:
      mem.fnParams = @[Param(name: "self", typ: objType, span: mem.span)] &
                     mem.fnParams

proc returnsValue(t: Type): bool =
  ## Does a fn declared `-> t` hand a value back? Every emitter reads `void`,
  ## or no type at all, as "no".
  t != nil and not (t.kind == tkNamed and t.name == "void")

proc givesNothing(res: Resolution, tail: Expr): bool =
  ## Is this trailing expression a call to a `-> void` fn? Under `-> !void` it
  ## may end the body, and there is no value to return.
  let t = if tail == nil: nil else: res.typeFor(tail)
  t != nil and t.kind == tkNamed and t.name in ["void", "unit"]

proc lowerTailReturns(res: Resolution, m: Module) =
  ## Each value-returning fn's and task's trailing value, made a `return`.
  for d in m.allDecls:
    if d.kind notin {dkFn, dkTask} or d.fnBody == nil: continue
    if returnsValue(d.fnReturnType) and
       not res.givesNothing(implicitTailValue(d.fnBody)):
      injectTailReturn(d.fnBody)

proc foldConstCalls(res: Resolution, m: Module) =
  ## A const computed by calling an effect-free fn (#62) becomes the number
  ## it evaluates to. No backend may call a fn in a const's initializer (Odin
  ## refuses one at global scope), and a size that names the const (`[queue:
  ## Cap]`) must find a number. Before the calls below are lowered, while the
  ## arguments are still the payload the evaluator reads. A const with no
  ## call keeps the expression it was written as.
  for d in m.decls(dkConst):
    let e = d.constVal
    if e == nil or e.kind == exkLit: continue
    var calls = false
    for n in e.nodes:
      if n.kind == exkCall or (n.kind == exkVar and res.hasCall(n)): calls = true
    if not calls: continue
    let v = evalConstExpr(m, e)
    if v.isSome:
      d.constVal = Expr(id: e.id, span: e.span, kind: exkLit, litKind: lkInt,
                        litValue: $v.get)

proc lowerModule*(res: Resolution, m: Module, real: ModuleMap) =
  ## Rewrite a module in place into the simpler form the backends expect.
  ## `real` is the rest of the program — an object in another module that
  ## satisfies an interface is an arm of every dispatch through it.
  # A recursive sum has no finite size as written, so its edges get a handle
  # before anything tries to emit one. First, because the phases below read
  # field types.
  boxRecursiveEdges(res, m)
  foldConstCalls(res, m)
  lowerSlabDerefs(res, m)
  # A decision table becomes an ordinary body — a `match` over a packed key,
  # or an `if` chain — before anything below walks fn bodies, so the calls
  # in its rows are lowered like any other.
  lowerDecisionTables(res, m)
  # Phase 1: union / rename type bodies collapse to plain records
  for d in m.decls(dkType):
    if d.typeBody != nil and d.typeBody.kind in {tkUnion, tkRename}:
      d.typeBody = Type(span: d.typeBody.span, kind: tkRecord,
                        fields: getFieldsForType(res, m, d.typeBody),
                        attrs: d.typeBody.attrs)

  # Composition first: a mixin fn spliced in here must still get its `self`
  # from normalizeSelf below, so the order is load-bearing.
  for d in m.decls(dkObject):
    composeObject(m, d)
    normalizeSelf(d)

  # Phase 2: rewrite call arguments (subset matching) in EVERY body
  # (`ast_ops.bodies`). A per-kind walk here once skipped task bodies, and a
  # registry raise inside a task reached codegen unlowered as
  # `LowMemory(tuck_AppEvents.raise)(42)`, which is not valid Nim.
  for e in m.bodies: lowerExpr(res, e, m)
  # A binding arm (`other: other + 1`) becomes a catch-all reading the
  # subject, or a snapshot of it (lowering_match_binds).
  lowerMatchBinds(res, m)
  # `match v: | Flac f ->` on an interface value becomes an `if` chain over
  # v's tag, `f` read as v's Flac payload (lowering_iface). After the line
  # above, which made each such subject a place that can be read twice.
  lowerIfaceMatches(res, m)
  # Every `..` chain becomes the statements it means (lowering_chains).
  # After lowerExpr, as the chain-fed-call hoisting it absorbed always ran:
  # a step's call is the checker's, already in the shape the emitters print.
  lowerChains(res, m)
  # `@conn` on an actor's `?T` field becomes a read of it and a store of
  # `none` (lowering_handover). After the chains, whose steps are statements.
  lowerFieldHandovers(res, m)
  # An argument that reads the variable a changing member is called on is
  # copied into a `let` before the statement (lowering_alias, A23): after
  # the line above, which turned `..` steps into calls; before interface
  # calls, whose dispatch copies the payload itself.
  lowerAliasedArgs(res, m)
  # A plain `T` stored into a `?T` place is wrapped, and a `T?` actor field
  # with no initialiser starts absent (lowering_optional, R8). After the
  # chains above, whose steps become assignments.
  lowerOptionals(res, m)
  # A `+ - *` chain stored into a `[saturating]` type is marked for the
  # emitters to clamp (lowering_saturating, spec 4.1). After the chains and
  # `+=` above have become plain assignments.
  lowerSaturatingStores(res, m, real)
  # A conversion written as a call of its type (`70000 SafeRPM`) becomes the
  # node `x ~u16` is, and each says how it converts (lowering_conversions).
  lowerConversions(res, m, real)
  # Every call through an interface value becomes a dispatch over the
  # objects that satisfy it (lowering_iface). An interface call may sit in a
  # chain step's payload, and a chain's steps are copied above.
  lowerIfaceCalls(res, m, real)
  # Last: a value-returning body's tail becomes an explicit `return`, on the
  # tree every pass above has finished with — the tree the emitters used to
  # add it to at print time. Made here, BEFORE backend_prepare decides
  # ownership, which read a tail `xs` as a dead local and freed the Seq the
  # fn was returning (#96).
  lowerTailReturns(res, m)
  # After the tail returns: a task's end is a `defer` in front of them, and a
  # handle given to a task or an actor is passed before the statement that
  # gives it (lowering_connections).
  lowerConnections(res, m)
