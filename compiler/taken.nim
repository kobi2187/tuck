# compiler/taken.nim — what is handed over, followed until it is put somewhere
# (TK-TR06, spec 4.4d; ruled 2026-12-23, and 2026-12-30 for `[handover]` types)
#
#   let @s = {items: self.waiting, index: i} takeOut
#   if s.ok:
#     self.active = {items: self.active, value: @s.value} push
#
# `@` marks the thing itself on the move; the name without it only looks. So:
#   - what `takeOut` gives is bound with `@`, and `@` binds nothing else;
#   - `@s` hands the whole of it over, once;
#   - on every path where there is something in it (`s.ok`), it is handed over
#     or `discard`ed.
#
# A value of a `[handover]` type (handover_types.nim) is the one of its kind,
# so it is followed the same way from wherever it comes: a call, `acquire`, a
# construction, a parameter. And more strictly: it is never copied, so a plain
# name may not stand where a value is given away, and once it is handed over
# the name may not even look at it (another thread may hold it by then).
#
#   let @h = acquire c, conn, :hangUp       # in hand
#   {text: h.value.name} printLine          # a look
#   Keeper send take {h: @h.value}          # handed over; `h` is gone
#
# A fn's parameter of such a type is in its hand when the body hands it over
# somewhere, and its caller writes `@` then (rule P, spelled out): otherwise
# the fn only looks, and the caller writes the plain name. A task and an `on`
# handler own what they are given.
#
# This asks about NAMES, one body at a time, for any element type. Whether a
# plain `s` was stored where a state is kept is `state_owner`'s question: only
# a type with `transitions:` may not be copied.
import std/[tables, strutils, sets]
import ast, ast_ops, ast_query, resolution, diagnostics, flow_walk, typecheck_util, state_trace, semantics
import ownership_rules, handover_types
from ownership_elab import argTarget, bodyless, keeps

type
  Where = enum
    inHand
    handedOver
    nothing      ## the place was empty: `s.ok` is false here

  Env = object
    dead: bool
    names: Table[string, set[Where]]    ## on some path it is ...

  Walk = object
    res: Resolution
    m: Module
    fs: FlowState[Env]
    sites: Table[string, Span]          ## where each was taken out
    goneAt: Table[string, Span]         ## where each was last handed over
    handed: HashSet[string]             ## names of a `[handover]` type
    fields: HashSet[string]             ## the actor's `?T` fields of one: they
                                        ## stay in the actor, `none` once given
    wholes: HashSet[string]             ## the `tuckPartsN` a `let {...} = @t`
                                        ## binds: taken apart, never handed on

proc isDead(s: Env): bool = s.dead
proc deadOf(t: typedesc[Env]): Env = Env(dead: true)
proc sameAs(a, b: Env): bool = a == b

proc join(a, b: Env): Env =
  if a.dead: return b
  if b.dead: return a
  result = a
  for name, w in b.names:
    result.names[name] = result.names.getOrDefault(name) + w

# the walk's hooks (flow_walk.nim), declared before any `w.flow` instantiates it
proc step(w: var Walk, e: Expr, s: Env, handled: var bool): Env
proc atExit(w: var Walk, s: Env, line: int)
proc narrowIf(w: var Walk, cond: Expr, s: Env): (Env, Env)
proc loopEntry(w: var Walk, over: Expr, s: Env): Env

proc takes(w: Walk, e: Expr): bool =
  ## Is `e` a call of `takeOut`, whichever way it is written?
  if e == nil or e.kind notin {exkCall, exkField, exkVar}: return false
  let call = if e.kind != exkCall and w.res.hasCall(e): w.res.call(e) else: e
  isTakeOut(w.res.calleeDecl(w.m, call))

proc handsOverType(w: Walk, e: Expr): bool =
  ## Is `e` a value of a `[handover]` type?
  e != nil and w.res.isHandover(w.m, w.res.typeFor(e))

proc isMarked(e: Expr): bool = e != nil and e.kind == exkVar and e.handsOver

proc selfField(w: Walk, e: Expr): string =
  ## `self.conn` (or `@self.conn`) in a member, where `conn` is the object's
  ## `?T` field of a value that is handed over: its name here, "self.conn".
  ## Like an actor's field, it holds one or `none`, and `@self.conn` leaves
  ## `none` there.
  if e == nil or e.kind != exkField or e.dotArg != nil or e.receiver == nil or
     e.receiver.kind != exkVar or e.receiver.name != "self": return ""
  let t = w.res.typeFor(e)
  if t.isAbsentable and w.res.isHandover(w.m, t): "self." & e.fieldName else: ""

proc isMarkedField(w: Walk, e: Expr): bool =
  ## `@self.conn`: the field's value handed over, not `self`.
  w.selfField(e) != "" and e.receiver.isMarked

proc isWhole(e: Expr): bool =
  ## `@s.value`: all of what is in `@s`.
  e.kind == exkField and e.fieldName == "value" and e.receiver.isMarked and e.dotArg == nil

proc isPart(w: Walk, e: Expr): bool =
  ## `tuckPartsN.under`: a field of what a `let {...} = @t` takes apart.
  e != nil and e.kind == exkField and e.receiver != nil and
    e.receiver.kind == exkVar and e.receiver.name in w.wholes

proc fresh(w: Walk, e: Expr): bool =
  ## A `[handover]` value made here (a call's, a construction's), or one
  ## handed over by `@`: never a plain name, which would be a copy.
  w.handsOverType(e) and not w.res.isPlaceRead(e) or e.isMarked or
    e != nil and e.isWhole or w.isMarkedField(e)

proc failLost(w: Walk, s: Env) =
  ## Something still in hand, where its name ends.
  for name, where in s.names:
    if inHand notin where or name in w.fields: continue
    let some = if handedOver in where: ", on one of the ways through," else: ""
    if name in w.handed:
      fail(dcTrTaken, "`" & name & "` holds a value that is handed over, and" & some &
           " it never is, so it would be lost. Fix: give `@" & name & "` away (finish, " &
           "store, send or return it), or write `discard @" & name & "` to let it go",
           w.sites[name])
    fail(dcTrTaken, "You took `" & name & "` out" & some & " and never put it " &
         "anywhere, so it would be lost. Fix: store `@" & name & "`, or write `discard @" &
         name & "` to let it go", w.sites[name])

proc atExit(w: var Walk, s: Env, line: int) = w.failLost(s)

proc loopEntry(w: var Walk, over: Expr, s: Env): Env =
  ## `for @h in @hs:` puts one element in hand each round, and the round
  ## before must have handed its one over: the state at the head says so.
  result = s
  if over == nil or over.kind != exkFor or not over.consumes: return
  let name = over.iter.name
  if inHand in s.names.getOrDefault(name):
    w.failLost(Env(names: {name: s.names[name]}.toTable))
  result.names[name] = {inHand}
  w.sites[name] = over.iter.span

proc whenEmpty(cond: Expr): (string, bool) =
  ## `s.ok` or `not s.ok`: the name, and whether it holds something then.
  if cond == nil: return
  if cond.kind == exkUnary and cond.unaryOp == uoNot:
    let (name, there) = cond.operand.whenEmpty
    return (name, not there)
  if cond.kind == exkField and cond.fieldName == "ok" and cond.receiver.kind == exkVar:
    return (cond.receiver.name, true)
  if cond.kind == exkField and cond.fieldName == "ok" and cond.receiver.kind == exkField and
     cond.receiver.receiver != nil and cond.receiver.receiver.kind == exkVar and
     cond.receiver.receiver.name == "self":
    return ("self." & cond.receiver.fieldName, true)

proc narrowIf(w: var Walk, cond: Expr, s: Env): (Env, Env) =
  result = (s, s)
  let (name, there) = cond.whenEmpty
  if s.names.getOrDefault(name) != {inHand}: return
  if there: result[1].names[name] = {nothing}
  else: result[0].names[name] = {nothing}

proc failUnmarked(e: Expr) =
  ## `let h = ...` of a value that is handed over: bound with `@`.
  fail(dcTrTaken, "`" & e.target.name & "` holds a value that is handed over, never " &
       "copied, so mark it: `" & (if e.isMutable: "var" else: "let") & " @" &
       e.target.name & " = ...`", e.span)

proc failCopy(e: Expr) =
  ## `let @b = a`: the plain name would copy it.
  fail(dcTrTaken, "That would copy a value that is handed over. Move it with `@`: `" &
       (if e.isMutable: "var" else: "let") & " @" & e.target.name & " = @" &
       pathOf(e.assignVal) & "`", e.span)

proc failDestructure(e: Expr, msg: string) =
  fail(dcTrTaken, msg & ". `let {a: x, b: y} = p` binds fields of `p`: a part " &
       "that is handed over is named with `@` (`{conn: @c} = @s`), a part that " &
       "is copied without it", e.span)

proc takeApart(w: var Walk, e: Expr) =
  ## `let {under: @u, key: k} = @t`, at the binding of the whole: it is handed
  ## over, and every field of it that is handed over is named.
  let t = w.res.typeFor(e.assignVal)
  if not w.res.isHandover(w.m, t): return    # copied: each part is a copy
  if not w.fresh(e.assignVal):
    failDestructure(e, "Hand the whole over: write `= @" & pathOf(e.assignVal) & "`")
  for f in w.res.recordFields(w.m, t):
    if w.res.isHandover(w.m, f.typ) and f.name notin e.parts:
      failDestructure(e, "`" & f.name & "` is handed over: name it, `{" & f.name &
                      ": @" & f.name & ", ...}`, or it would be lost")

proc takePart(w: var Walk, e: Expr, s: var Env) =
  ## `{under: @u}` binds a part that is handed over, `{key: k}` one copied.
  let name = e.target.name
  let handover = w.handsOverType(e.assignVal)
  if handover and not e.takes:
    failDestructure(e, "`" & e.assignVal.fieldName & "` is handed over: write `{" &
                    e.assignVal.fieldName & ": @" & name & "}`")
  if e.takes and not handover:
    failDestructure(e, "`" & e.assignVal.fieldName & "` is copied: write `{" &
                    e.assignVal.fieldName & ": " & name & "}`")
  if not handover: return
  w.handed.incl name
  s.names[name] = {inHand}
  w.sites[name] = e.span

proc declareOne(w: var Walk, e: Expr, s: var Env) =
  let name = e.target.name
  let mark = (if e.isMutable: "var" else: "let") & " @" & name & " = ...`"
  let handover = w.handsOverType(e.assignVal)
  let taken = w.takes(e.assignVal) or handover
  if handover and not e.takes: failUnmarked(e)
  if taken and not e.takes:
    fail(dcTrTaken, "This takes `" & name & "` out of its list, so mark it: `" & mark, e.span)
  if e.takes and not taken:
    fail(dcTrTaken, "`@" & name & "` is for what `takeOut` gives, or a value that " &
         "is handed over. Write `" & name & "`", e.span)
  if handover and not w.fresh(e.assignVal): failCopy(e)
  if handover: w.handed.incl name
  if inHand in s.names.getOrDefault(name): w.failLost(s)
  s.names.del name
  if taken:
    s.names[name] = {inHand}
    w.sites[name] = e.span

proc declare(w: var Walk, e: Expr, s: var Env) =
  ## A binding: of what a `let {...} = @t` takes apart, of one of its parts,
  ## or of anything else.
  if e.parts.len > 0: w.takeApart(e)
  elif w.isPart(e.assignVal): w.takePart(e, s)
  else: w.declareOne(e, s)

proc handOver(w: var Walk, e: Expr, s: var Env, name = "") =
  ## `@x`: `name` is what it hands over, where that is not `e.name`
  ## (`@self.conn`).
  let name = if name != "": name else: e.name
  if name notin s.names:
    if w.res.isOwnerField(e):
      fail(dcTrTaken, "`" & e.name & "` is a field of this actor, and only a field " &
           "of a `?T` that is handed over can be: `@" & e.name & "` leaves `none` " &
           "there", e.span)
    fail(dcTrTaken, "`" & e.name & "` was not taken out of a list here, and is not " &
         "given to this fn to keep, so there is nothing to hand over. Write `" &
         e.name & "`", e.span)
  if s.names[name] == {nothing}:
    fail(dcTrTaken, "Here `" & name & "` is `none`: there is nothing to hand over", e.span)
  if handedOver in s.names[name]:
    fail(dcTrTaken, "`@" & name & "` was already handed over" &
         (if inHand in s.names[name]: ", on one of the ways to here" else: "") &
         ". It is in one place. To look at it, write `" & name & "`", e.span)
  s.names[name] = {handedOver}
  w.goneAt[name] = e.span

proc look(w: Walk, e: Expr, s: Env) =
  ## A plain name of a `[handover]` value looks at it: not once it is gone.
  if e.name notin w.handed or e.name in w.fields or
     handedOver notin s.names.getOrDefault(e.name): return
  let some = if s.names[e.name] != {handedOver}: ", on one of the ways to here," else: ""
  let at = w.goneAt.getOrDefault(e.name)
  fail(dcTrTaken, "`" & e.name & "` was handed over" & some & " at line " & $at.line &
       ", so it is not yours to look at any more: whoever has it may be using it. " &
       "Fix: read what you need before you hand it over", e.span)

proc refill(w: var Walk, e: Expr, s: Env): Env =
  ## `h = ...`: a name of a `[handover]` value given a new one. The one it
  ## held may not be lost, unless the new one is made of it.
  let name = e.target.name
  result = w.flow(e.assignVal, s)
  if result.dead: return
  if inHand in result.names.getOrDefault(name) and not e.assignVal.mentionsName(name):
    fail(dcTrTaken, "`" & name & "` still holds a value that is handed over, and " &
         "this would lose it. Hand it over first (`@" & name & "`)", e.span)
  if not w.fresh(e.assignVal):
    fail(dcTrTaken, "That would copy a value that is handed over. Move it with `@`", e.span)
  result.names[name] = {inHand}
  w.sites[name] = e.span

proc refillField(w: var Walk, e: Expr, s: Env, name: string): Env =
  ## `self.conn = @h`: only where the field is known to be empty, or was
  ## handed over, and only with a value that is handed over.
  result = w.flow(e.assignVal, s)
  if result.dead: return
  if inHand in result.names.getOrDefault(name):
    fail(dcTrTaken, "`" & name & "` can still hold a value that is handed over, and " &
         "this would lose it. Store it where it is empty (`if not " & name &
         ".ok:`), or hand it over first (`@" & name & "`)", e.span)
  if not w.fresh(e.assignVal) and e.assignVal.kind != exkAbsent:
    fail(dcTrTaken, "That would copy a value that is handed over. Move it with `@`", e.span)
  result.names[name] = {inHand}

proc assignStep(w: var Walk, e: Expr, s: Env, handled: var bool): Env =
  ## A binding, or a store into a name or an object's `?T` field.
  result = s
  let field = w.selfField(e.target)
  if field != "" and not e.isDecl:
    handled = true
    return w.refillField(e, s, field)
  if e.target.kind != exkVar: return
  if not e.isDecl:
    if e.target.name notin w.handed and e.target.name notin w.fields: return
    handled = true
    return w.refill(e, s)
  handled = true
  result = w.flow(e.assignVal, s)
  if not result.dead: w.declare(e, result)

proc fieldStep(w: var Walk, e: Expr, s: var Env, handled: var bool) =
  ## `@self.conn` hands over what the field holds; `self` itself stays.
  let field = w.selfField(e)
  if field == "": return
  handled = true
  if e.receiver.isMarked: w.handOver(e, s, field)

proc step(w: var Walk, e: Expr, s: Env, handled: var bool): Env =
  result = s
  case e.kind
  of exkAssign: result = w.assignStep(e, s, handled)
  of exkField: w.fieldStep(e, result, handled)
  of exkVar:
    handled = true
    if e.name in w.wholes: return        # a part of it is read: takePart's
    if e.handsOver: w.handOver(e, result)
    else: w.look(e, result)
  of exkRaise:
    handled = true
    result = w.flowChildren(e, s)
    if not result.dead: w.failLost(result)
  else: discard      # not a gap: nothing else declares or hands over

# --- where each may be written ----------------------------------------------

proc failIfOnlyLooks(e: Expr) =
  if e == nil: return
  let e = if e.isWhole: e.receiver else: e
  if e.isMarked:
    fail(dcTrTaken, "`@" & e.name & "` hands the whole of `" & e.name & "` over. To " &
         "look at it, or at a part of it, write `" & e.name & "`", e.span)

proc failUnbound(w: Walk, e: Expr) =
  if w.takes(e):
    fail(dcTrTaken, "What `takeOut` gives needs a name: `let @s = ... takeOut`, " &
         "then store `@s`", e.span)

proc checkRebind(w: Walk, n: Expr) =
  ## `let @b = @a`: a value that is handed over moves; what `takeOut` gave
  ## is in your hand already.
  let v = if n.assignVal != nil and n.assignVal.isWhole: n.assignVal.receiver
          else: n.assignVal
  if n.parts.len > 0 and not w.handsOverType(n.assignVal) and v.isMarked:
    failDestructure(n, "`" & v.name & "` is copied, so taking it apart leaves it " &
                    "whole: write `= " & v.name & "`")
  if v.isMarked and not w.handsOverType(v) and n.parts.len == 0:
    fail(dcTrTaken, "`@" & v.name & "` is in your hand already. Store " &
         "it, or write `" & v.name & "` for a copy to look at", n.span)

proc checkConsumingLoop(w: Walk, n: Expr) =
  ## `for @h in @hs:` hands over the list and each element of it; the two
  ## marks go together, and `for h in hs:` only looks.
  let whole = n.iterable.isMarked
  if n.consumes and n.iter.kind notin {pkVar, pkBind}:
    fail(dcTrTaken, "`for @h in @hs:` hands over one element at a time, by one name",
         n.span)
  if n.consumes and not whole:
    fail(dcTrTaken, "`for @" & n.iter.name & "` hands over each element, so the list " &
         "is handed over too: write `in @" & pathOf(n.iterable) & "`", n.iterable.span)
  if whole and not n.consumes:
    fail(dcTrTaken, "`@" & n.iterable.name & "` hands the list over. Write `for @x in @" &
         n.iterable.name & ":` to hand over each element, or `in " & n.iterable.name &
         "` to look at them", n.iterable.span)

proc checkPlace(w: Walk, n: Expr, tails: seq[Expr]) =
  ## `@s` is written where a value is given away, `takeOut` where it is bound.
  case n.kind
  of exkStruct, exkReturn, exkList, exkVar, exkFinish, exkAcquire: discard
  of exkDiscard: return
  of exkAssign:
    if n.isDecl:
      w.checkRebind(n)
      return
    failIfOnlyLooks(n.target)
  of exkBracketAssign, exkSend, exkSlabOp, exkPoolOp, exkCall: discard
  of exkFor:
    w.checkConsumingLoop(n)
    failIfOnlyLooks(n.body)
  of exkBlock:
    for st in n.stmts:
      if st notin tails: failIfOnlyLooks(st)
  of exkField:
    if not n.isWhole and not w.isPart(n) and w.selfField(n) == "":
      failIfOnlyLooks(n.receiver)
  else:              # not a gap: every other node only looks at its parts
    for c in n.children: failIfOnlyLooks(c)
  for c in n.children: w.failUnbound(c)

# --- a plain name where a value is given away -------------------------------

proc paramHandedOver(d: Decl, p: string): bool =
  ## Does the body of `d` hand its parameter `p` over (`@p`, `@p.value`)?
  ## `@self.conn` hands over what is in the field, and `self` stays.
  if d.kind == dkTask or d.ownsMessage: return true
  if d.fnBody == nil: return false
  var fieldsOf: seq[Expr]
  for n in d.fnBody.nodes:
    if n.kind == exkField and n.fieldName != "value" and n.receiver.isMarked and
       n.receiver.name == "self": fieldsOf.add n.receiver
  for n in d.fnBody.nodes:
    if n.isMarked and n.name == p and n notin fieldsOf: return true

proc keepsArg(w: Walk, a: ArgOf): (bool, string) =
  ## Does the fn this argument is given to keep it? And its name.
  if a.call == nil: return (false, "")
  let t = w.res.argTarget(w.m, a)
  if t.bodyless: return (t.keeps, t.name)
  (paramHandedOver(t.callee, t.param), t.name)

proc checkArg(w: Walk, v: Expr, a: ArgOf) =
  ## A `[handover]` value given to a fn: `@h` where it keeps it, `h` where it
  ## only looks.
  let marked = v.isMarked or v.isWhole or w.isMarkedField(v)
  if not marked and not w.res.isPlaceRead(v): return
  if not w.handsOverType(v): return      # what `takeOut` gave: state_owner's
  let (kept, fn) = w.keepsArg(a)
  let name = if v.isWhole: v.receiver.name else: pathOf(v)
  if kept and not marked:
    fail(dcTrTaken, "`" & fn & "` keeps what it is given here, so hand `" & name &
         "` over: write `@" & name & "`", v.span)
  if marked and not kept:
    fail(dcTrTaken, "`" & fn & "` only looks at what it is given here, so `" & name &
         "` stays yours: write `" & name & "`", v.span)

proc failCopied(e: Expr, field = false) =
  ## A plain name where a value is given away. `field`: it is an object's
  ## `?T` field, handed over by itself (`@self.conn`).
  let path = pathOf(e)
  let parts = path.split('.')
  let how = if parts.len == 1 or parts.len == 2 and parts[1] == "value": "`@" & path & "`"
            elif field: "`@" & path & "`, which leaves `none` there"
            else: "the whole of it, `@" & parts[0] & "`"
  fail(dcTrTaken, "`" & path & "` is handed over, never copied, so this would " &
       "make a second one. Hand over " & how & ", or give a part of it that is copied",
       e.span)

proc checkGiven(w: Walk, e: Expr, use: Use, arg: ArgOf)

proc givenAway(w: Walk, e: Expr): bool =
  ## Is `e` written as the thing itself on the move: `@h`, `@s.value`, a
  ## part of what a `let {...} = @t` took apart, `@self.conn`?
  e.isMarked or e.isWhole or w.isPart(e) or w.isMarkedField(e)

proc checkParts(w: Walk, e: Expr, use: Use, arg: ArgOf) =
  ## The values under `e`, each put to the use `e` makes of it (rule U).
  var argNo = 0
  for (c, u) in w.res.uses(e):
    var a = NoArg
    if u in {uThrough, uProject}: a = arg
    elif u == uArg and e.kind == exkCall:
      a = argOf(e, argNo)
      inc argNo
    w.checkGiven(c, effective(use, u), a)

proc checkGiven(w: Walk, e: Expr, use: Use, arg: ArgOf) =
  ## Every value under `e`, put to `use`: a plain name of a `[handover]` value
  ## may not be given away.
  if e == nil: return
  if use == uArg and arg.call != nil: w.checkArg(e, arg)
  if w.res.isPlaceRead(e) or e.isMarked or e.isWhole:
    if use == uSink and not w.givenAway(e) and w.handsOverType(e):
      failCopied(e, w.selfField(e) != "")
    return
  if e.kind == exkChain:            # `xs ..push {...}`: the base is given back
    for st in e.steps: w.checkGiven(st.arg, uArg, NoArg)
    return
  w.checkParts(e, use, arg)

proc boundNames(n: Expr): seq[string] =
  ## The names a loop or a `match` gives to what it goes over.
  if n.kind == exkFor and n.iter != nil and n.iter.kind in {pkVar, pkBind}:
    result.add n.iter.name
  elif n.kind == exkMatch:
    for a in n.arms:
      if a.pattern != nil and a.pattern.kind in {pkVar, pkBind}: result.add a.pattern.name

proc usesTakeOut(w: Walk, body: Expr): bool =
  for n in body.nodes:
    if n.isMarked or n.kind == exkAssign and n.takes or w.takes(n) or
       w.handsOverType(n): return true

proc paramsInHand(w: var Walk, d: Decl): Env =
  ## A fn's parameters of a `[handover]` type: in its hand where it keeps them.
  if d == nil or d.kind notin {dkFn, dkTask}: return
  for p in d.fnParams:
    if not w.res.isHandover(w.m, p.typ): continue
    w.handed.incl p.name
    if paramHandedOver(d, p.name):
      result.names[p.name] = {inHand}
      w.sites[p.name] = d.span

proc fieldsInHand(w: var Walk, body: Expr, s: var Env) =
  ## The actor's `?T` fields of a handed-over value: each holds one, or
  ## `none`, so it is in hand until `@conn`, and is stored again only where
  ## it is known to be empty (`if not conn.ok:`) or after it is handed over.
  ## An object's are the same, as `self.conn` in its members.
  for n in body.nodes:
    let field = w.selfField(n)
    if field != "" and field notin w.fields:
      w.fields.incl field
      s.names[field] = {inHand}
      w.sites[field] = n.span
  for n in body.nodes:
    if n.kind != exkVar or n.name in w.fields or not w.res.isOwnerField(n): continue
    let t = w.res.typeFor(n)
    if not (t.isAbsentable and w.res.isHandover(w.m, t)): continue
    w.fields.incl n.name
    s.names[n.name] = {inHand}
    w.sites[n.name] = n.span

proc checkBindings(w: var Walk, body: Expr) =
  ## A binding that is not marked is reported before any use of it.
  for n in body.nodes:
    if n.kind == exkAssign and n.parts.len > 0: w.wholes.incl n.target.name
  for n in body.nodes:
    if n.kind == exkAssign and n.isDecl and n.target.kind == exkVar and not n.takes and
       w.handsOverType(n.assignVal) and not w.isPart(n.assignVal): failUnmarked(n)

proc checkBody(res: Resolution, m: Module, body: Expr, d: Decl = nil) =
  var w = Walk(res: res, m: m)
  var start = w.paramsInHand(d)
  w.fieldsInHand(body, start)
  if start.names.len == 0 and w.handed.len == 0 and not w.usesTakeOut(body): return
  w.checkBindings(body)
  w.checkGiven(body, uNone, NoArg)
  var tails: seq[Expr]
  tails.addTails implicitTailValue(body)
  var marked: seq[string]
  for n in body.nodes:
    if n.kind == exkAssign and n.takes: marked.add n.target.name
    if n.kind == exkFor and n.consumes and n.iter.kind in {pkVar, pkBind}:
      w.handed.incl n.iter.name
    w.checkPlace(n, tails)
  for n in body.nodes:
    for name in n.boundNames:
      if name in marked:
        fail(dcTrTaken, "`" & name & "` is also the name of what was taken out. Give " &
             "this one another name", n.span)
  discard w.walkBody(body, start)

proc checkTaken*(res: Resolution, mods: seq[(string, Module)]) =
  for (path, m) in mods:
    inModule(path):
      checkHandoverDecls(res, m)
      for d in m.allDecls:
        if d.isImportedCopy: continue
        if d.kind in {dkFn, dkTask} and d.fnBody != nil:
          checkBody(res, m, d.fnBody, d)
          continue
        for body in d.ownExprs:
          if body != nil: checkBody(res, m, body)
