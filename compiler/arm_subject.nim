# compiler/arm_subject.nim
#
# A MATCH ARM KNOWS ITS SUBJECT'S VARIANT ONLY WHILE NOTHING REPLACES IT
# (TK-SC05, ruled 2026-12-23, #284).
#
#   match k.sh:
#     Box:
#       let n = k.turn          # `turn` may store another variant in k.sh
#       return k.sh.w.len       # refused: `w` is Box's
#
# Inside `Box:` a read of `k.sh.w` is not checked again: the arm proved it. A
# plain local given a new value in the arm lost that proof in the checker (O7), but
# only where no variant it may now be has the field. Every other place can be replaced too: by an assignment to it or
# to what holds it, through another reference to its slab cell, by a member that
# writes the field, by an extern that does, or by another task while a call
# waits. Whether a call does is a question about the whole program, so this runs
# after the checker, beside `cell_changes`, which answers it for slabs.
#
# A field of ANOTHER ACTOR may be replaced at any moment, by that actor's own
# thread, so no arm outside the actor reads its variant's fields through one:
# match on a `let` of it.
#
# `if r.last.ok:` is the `ok` arm of a match on `r.last` (#290): inside it, and
# after an `if not r.last.ok: return`, `r.last.value` is read unchecked under the
# same proof, and what ends the one ends the other. A name needs no walk: the
# checker sees every store to it.
#
# Storing a variant the arm is for (`k.sh = {w: "x"} Sh.Box`) keeps the proof, in
# the arm or in a member it calls.
import std/[tables, sets, strutils, sequtils]
import ast, ast_ops, ast_query
import resolution
import cell_changes
import call_args
import flow_walk
import diagnostics
from typecheck_util import fail, isWrapper
from typecheck_flow import guardKey

type
  Store = object
    ## A place something is stored into: its path from a local or `self`, and
    ## its slab cell with the path inside it, when it is in one.
    path: seq[string]
    cell: CellPath
    variants: seq[string]   ## those stored there, when they are known

  FieldStore = tuple[field: string, variants: seq[string]]
    ## A field of its object that a member stores into; "" is all of it.

  Lets = Table[string, Expr]
    ## What each `let` of a body was given.

  Seen = object
    dead: bool
    by: Expr            ## what may have replaced the subject; nil: nothing

  Arm = object
    res: Resolution
    m: Module
    fs: FlowState[Seen]
    subject: Expr
    isGuard: bool                 ## the subject is one `.ok` tests
    path: seq[string]
    cells: seq[CellPath]
    keys: HashSet[CellKey]
    names: HashSet[string]        ## every variable the place is found through
    variants: seq[string]         ## those the arm is for
    lets: Lets
    rechecked: HashSet[NodeId]    ## reads another `match` of the place proves

proc isDead(s: Seen): bool = s.dead
proc deadOf(t: typedesc[Seen]): Seen = Seen(dead: true)
proc sameAs(a, b: Seen): bool = a.dead == b.dead and a.by == b.by
proc join(a, b: Seen): Seen =
  if a.dead: b elif b.dead: a elif a.by != nil: a else: b

proc stepsOf(res: Resolution, e: Expr): seq[string] =
  ## `k.at.sh` as its steps, an owner's field from `self`, any element as `[]`;
  ## empty for what is no place.
  if e == nil: return
  case e.kind
  of exkVar: result = if res.isOwnerField(e): @["self", e.name] else: @[e.name]
  of exkField, exkBracket:
    let of0 = if e.kind == exkField: e.receiver else: e.brReceiver
    result = res.stepsOf(of0)
    if result.len > 0: result.add(if e.kind == exkField: e.fieldName else: "[]")
  else: discard

proc holds(a, b: seq[string]): bool =
  ## Is place `b` in `a`, or `a` itself? Then a store to `a` replaces `b`.
  if a.len == 0 or a.len > b.len: return false
  for i, s in a:
    if s != b[i]: return false
  true

proc samePlace(a, b: Expr): bool =
  ## The same place, written the same way.
  if a == nil or b == nil or a.kind != b.kind: return a == b
  case a.kind
  of exkVar: a.name == b.name
  of exkActorRef: a.refName == b.refName
  of exkLit: a.litValue == b.litValue
  of exkField: a.fieldName == b.fieldName and samePlace(a.receiver, b.receiver)
  of exkBracket: a.brArgs.len == 1 and b.brArgs.len == 1 and
    samePlace(a.brReceiver, b.brReceiver) and samePlace(a.brArgs[0], b.brArgs[0])
  of exkBinary: a.binOp == b.binOp and samePlace(a.left, b.left) and samePlace(a.right, b.right)
  else: false

proc letsOf(body: Expr): Lets =
  for n in body.nodes:
    if n.kind == exkAssign and n.isDecl and not n.isMutable and
       n.target != nil and n.target.kind == exkVar: result[n.target.name] = n.assignVal

proc variantsReturned(d: Decl): seq[string] =
  ## Those a fn is declared to return (`-> Conn.Authed`).
  if d.kind == dkFn and d.fnReturnType != nil and d.fnReturnType.kind == tkNamed:
    result = d.fnReturnType.states

proc variantNamed(lets: Lets, e: Expr): seq[string] =
  ## The one `e` spells, `Sh.Box`.
  if e != nil and e.kind == exkField and e.receiver != nil and
     e.receiver.kind == exkVar and e.receiver.name notin lets: result = @[e.fieldName]

proc variantsGiven(res: Resolution, m: Module, lets: Lets, e: Expr): seq[string] =
  ## The variants the value `e` can be: the one it builds (`{w: "x"} Sh.Box`),
  ## those its fn returns, or what a `let` was given; empty when not known.
  if e == nil: return
  if e.kind == exkVar:
    let given = lets.getOrDefault(e.name)
    if given != nil and given.kind != exkVar: result = res.variantsGiven(m, lets, given)
  elif e.kind == exkCall:
    let d = calleeDecl(res, m, e)
    result = if d != nil: d.variantsReturned else: lets.variantNamed(e.callee)
  else: result = lets.variantNamed(e)

proc stored(res: Resolution, m: Module, lets: Lets, place, value: Expr): seq[string] =
  ## The variants `value` can be once it is in `place`: a plain `T` in a `T?` is `ok`.
  let t = res.typeFor(value)
  if isWrapper(res.typeFor(place)):
    if t != nil and not isWrapper(t) and value.kind != exkAbsent: result = @["ok"]
  else: result = res.variantsGiven(m, lets, value)

proc storeAt(res: Resolution, place: Expr, field = "",
             variants: seq[string] = @[]): Store =
  ## A store into `place`, or into `field` of it.
  result.variants = variants
  result.path = res.stepsOf(place)
  let cells = res.cellPaths(place)
  if cells.len > 0: result.cell = cells[0]
  if field != "":
    if result.path.len > 0: result.path.add field
    if result.cell.slab != 0: result.cell.path.add field

# --- which fields of its object a member replaces -----------------------------------

proc callOf(res: Resolution, n: Expr): Expr =
  ## The call the node `n` is, or resolved to; nil when it is none.
  result = if n.kind == exkCall: n else: res.call(n)
  if result != nil and result.kind != exkCall: result = nil

proc directStores(res: Resolution, m: Module, n: Expr, lets: Lets): seq[Store] =
  ## What the node `n` stores into by itself, the bodies it calls aside.
  case n.kind
  of exkAssign:
    if not n.isDecl:
      return @[res.storeAt(n.target, variants = res.stored(m, lets, n.target, n.assignVal))]
  of exkBracketAssign: return @[res.storeAt(n.brTarget)]
  of exkChain:
    for s in n.steps:
      let c = res.stepCall(s)
      result.add res.storeAt(n.base, if c == nil and s.target != nil and
                                        s.target.kind == exkVar: s.target.name else: "",
                             res.variantsGiven(m, lets, c))
    return
  else: discard
  let c = res.callOf(n)
  if c == nil: return
  let d = calleeDecl(res, m, c)
  if d != nil and d.kind == dkFn:
    for p in d.externWrites: result.add res.storeAt(writtenArg(res, c, d, p))

proc selfFields(stores: seq[Store]): HashSet[FieldStore] =
  ## The fields of `self` among `stores`.
  for s in stores:
    if s.path.len == 0 or s.path[0] != "self": continue
    result.incl (field: if s.path.len > 1: s.path[1] else: "",
                 variants: if s.path.len == 2: s.variants else: @[])

proc memberStores(res: Resolution, m: Module, mem: Decl): HashSet[FieldStore] =
  ## The fields of its object that member `mem` may replace, through the members
  ## it calls on that object too.
  var todo = @[mem]
  var seen: HashSet[NodeId]
  while todo.len > 0:
    let d = todo.pop()
    if d == nil or seen.containsOrIncl(d.id): continue
    if d.fnBody == nil: result.incl (field: "", variants: @[])   # unread: any of them
    else:
      let lets = letsOf(d.fnBody)
      for n in d.fnBody.nodes:
        result.incl selfFields(res.directStores(m, n, lets))
        let c = res.callOf(n)
        if c == nil: continue
        todo.add res.ownMember(m, c)
        if not res.writesSelf(memberCallDecl(res, m, c)): continue
        let on = res.receiverOf(c)
        if res.stepsOf(on) == @["self"]: todo.add calleeDecl(res, m, c)
        else: result.incl selfFields(@[res.storeAt(on)])

proc storesOf(res: Resolution, m: Module, n: Expr, lets: Lets): seq[Store] =
  ## Every place the node `n` may store into, a member's fields included.
  result = res.directStores(m, n, lets)
  let c = res.callOf(n)
  if c == nil: return
  let own = res.ownMember(m, c)
  if own != nil:
    for (f, v) in res.memberStores(m, own):
      result.add Store(path: if f == "": @["self"] else: @["self", f], variants: v)
  if res.writesSelf(memberCallDecl(res, m, c)):
    for (f, v) in res.memberStores(m, calleeDecl(res, m, c)):
      result.add res.storeAt(res.receiverOf(c), f, v)

# --- one arm ---------------------------------------------------------------------------

proc keepsVariant(w: Arm, s: Store): bool =
  ## Is what `s` puts in the subject's own place one of the arm's variants?
  s.variants.len > 0 and s.variants.allIt(it in w.variants) and
    (s.path == w.path or w.cells.len > 0 and s.cell == w.cells[0])

proc hits(w: Arm, s: Store): bool =
  ## Does storing into `s` replace the subject, or what it is found through,
  ## with what may be another variant?
  if w.keepsVariant(s): return false
  if s.path.holds(w.path) or s.path.len == 1 and s.path[0] in w.names: return true
  for c in w.cells:
    if c.slab == s.cell.slab and s.cell.path.holds(c.path): return true

proc replaces(w: Arm, n: Expr): bool =
  ## May the node `n` replace the subject, once its operands have run?
  for s in w.res.storesOf(w.m, n, w.lets):
    if w.hits(s): return true
  overlap(w.res.ranBy(w.m, n), w.keys)

proc readsArm(w: Arm, n: Expr): bool =
  ## Is `n` a field of the arm's variant, read through the subject?
  if n.kind != exkField or n.id in w.rechecked or not samePlace(n.receiver, w.subject):
    return false
  if w.isGuard: return n.fieldName == "value"
  for v in w.res.payloadOwnersOf(n):
    if v in w.variants: return true

proc placeText(e: Expr): string =
  case e.kind
  of exkVar: e.name
  of exkActorRef: e.refName
  of exkField: placeText(e.receiver) & "." & e.fieldName
  of exkBracket: placeText(e.brReceiver) & "[..]"
  else: "it"

proc refuse(w: Arm, read, by: Expr) =
  let place = placeText(w.subject)
  let what = if by.kind in {exkAssign, exkBracketAssign, exkChain}: "the store" else: "the call"
  if w.isGuard:
    fail(dcScArmReplaced, "`" & place & ".value` is there only while `" & place &
      ".ok`, and " & what & " on line " & $by.span.line & " may have replaced `" &
      place & "` since that was tested. Fix: `let it = " & place &
      "` before the test, and use `it`, or test `" & place & ".ok` again", read.span)
  fail(dcScArmReplaced, "`" & place & "." & read.fieldName & "` exists only in " &
    w.variants.join(" or ") & ", and " & what & " on line " & $by.span.line &
    " may have replaced `" & place & "` since this arm began. Fix: read `" &
    read.fieldName & "` into a `let` before that, or `match " & place &
    "` again after it", read.span)

proc settles(w: Arm, e: Expr): bool =
  ## Does the store `e` to the subject leave its variant known? The checker
  ## follows the state of a type with `transitions:` through each store (TK-SC01).
  let d = w.res.declForType(w.res.typeFor(w.subject))
  if d != nil and d.kind == dkType and d.typeBody != nil and
     d.typeBody.kind == tkSum and d.typeBody.transitions.len > 0: return true
  let given = w.res.stored(w.m, w.lets, w.subject, e.assignVal)
  given.len > 0 and given.allIt(it in w.variants)

proc okTested(cond: Expr): (Expr, bool) =
  ## `p.ok` or `not p.ok`: the place, and whether it is `ok` where that is true.
  if cond == nil: return
  if cond.kind == exkUnary and cond.unaryOp == uoNot:
    let (place, there) = okTested(cond.operand)
    return (place, not there)
  if cond.kind == exkField and cond.fieldName == "ok": return (cond.receiver, true)

proc narrowIf(w: var Arm, cond: Expr, s: Seen): (Seen, Seen) =
  ## A test of the subject proves it again, on the side where it is `ok`.
  ## Declared before `step`: the walk made there finds it only then.
  result = (s, s)
  if not w.isGuard: return
  let (place, there) = okTested(cond)
  if place == nil or not samePlace(place, w.subject): return
  if there: result[0].by = nil else: result[1].by = nil

proc step(w: var Arm, e: Expr, s: Seen, handled: var bool): Seen =
  handled = true
  if e.kind == exkAssign:          # the value runs first, then the place is found
    result = w.flow(e.target, w.flow(e.assignVal, s))
  elif e.kind == exkBracketAssign: result = w.flow(e.brTarget, w.flow(e.brValue, s))
  else: result = w.flowChildren(e, s)
  if result.dead: return
  if result.by != nil and w.readsArm(e): w.refuse(e, result.by)
  if e.kind == exkAssign and samePlace(e.target, w.subject) and w.settles(e): result.by = nil
  elif w.replaces(e): result.by = e

proc readsNeedingIt(w: Arm, body: Expr): bool =
  for n in body.nodes:
    if w.readsArm(n): return true

proc watching(res: Resolution, m: Module, subject: Expr, lets: Lets): Arm =
  result = Arm(res: res, m: m, subject: subject, path: res.stepsOf(subject),
               cells: res.cellPaths(subject), lets: lets)
  # What an own member stores in an actor's field, `storesOf` knows by variant.
  for k in res.cellsRead(subject):
    if k.slab != ActorFields: result.keys.incl k
  for n in subject.nodes:
    if n.kind == exkVar: result.names.incl n.name

proc armOf(res: Resolution, m: Module, e: Expr, i: int,
           lets: Lets): Arm =
  result = res.watching(m, e.subject, lets)
  for p in e.arms[i].pattern.alternatives:
    if p.kind == pkVar: result.variants.add p.name.rsplit('.', 1)[^1]
  for n in e.arms[i].body.nodes:
    if n.kind != exkMatch or not samePlace(n.subject, e.subject): continue
    for inner in n.arms:
      if inner.body == nil: continue
      for r in inner.body.nodes: result.rechecked.incl r.id

proc actorOf(place: Expr): string =
  ## The actor whose field `place` is, or is a part of.
  var x = place
  while x != nil:
    case x.kind
    of exkField: x = x.receiver
    of exkBracket: x = x.brReceiver
    of exkActorRef: return x.refName
    else: return ""

proc refuseShared(w: Arm, body: Expr, actor: string) =
  let place = placeText(w.subject)
  for n in body.nodes:
    if not w.readsArm(n): continue
    fail(dcScArmReplaced, "`" & place & "." & n.fieldName & "` exists only in " &
      w.variants.join(" or ") & ", and actor '" & actor & "' may replace `" & place &
      "` at any moment, on its own thread. Fix: `let it = " & place &
      "`, then `match it` and read `it." & n.fieldName & "`", n.span)

proc checkMatch(res: Resolution, m: Module, e: Expr,
                lets: Lets, inside: string) =
  let actor = actorOf(e.subject)
  if actor != "" and actor != inside:
    for i, arm in e.arms:
      if arm.body != nil and arm.pattern != nil:
        refuseShared(res.armOf(m, e, i, lets), arm.body, actor)
    return
  if res.stepsOf(e.subject).len == 0: return
  for i, arm in e.arms:
    if arm.body == nil or arm.pattern == nil: continue
    var w = res.armOf(m, e, i, lets)
    if w.readsNeedingIt(arm.body): discard w.walkBody(arm.body, Seen())

proc testOf(n: Expr): Expr =
  ## The place whose `.ok` the `if` or the loop `n` tests; nil when it is none.
  if n.kind == exkIf: okTested(n.cond)[0]
  elif n.kind == exkWhile: okTested(n.whileCond)[0]
  else: nil

proc checkGuards(res: Resolution, m: Module, body: Expr, tests: seq[Expr], lets: Lets) =
  ## Each place `body` tests with `.ok`: no `.value` of it is read once
  ## something may have replaced it since. That a test comes first, the checker
  ## has seen to.
  var done: HashSet[string]
  for place in tests:
    let key = guardKey(place)
    if key == "" or done.containsOrIncl(key): continue
    if place.kind == exkVar and not res.isOwnerField(place): continue
    if not isWrapper(res.typeFor(place)): continue
    var w = res.watching(m, place, lets)
    w.isGuard = true
    w.variants = @["ok"]
    if w.path.len > 0 and w.readsNeedingIt(body): discard w.walkBody(body, Seen())

proc matchesPlace*(m: Module): bool =
  ## Does the module `match` on more than a name, or test the `.ok` of a field?
  ## Then whether what follows may read it is asked of the fns it calls, in
  ## every module.
  for d in m.allDecls:
    for body in d.ownExprs:
      if body == nil: continue
      for n in body.nodes:
        if n.kind == exkMatch and n.subject != nil and
           n.subject.kind in {exkField, exkBracket}: return true
        let place = testOf(n)
        if place != nil and place.kind == exkField: return true

proc checkBody(res: Resolution, m: Module, body: Expr, inside: string) =
  ## The matches and the `.ok` tests of one body, in the actor `inside` or none.
  var lets: Lets
  var tests: seq[Expr]
  for n in body.nodes:
    let place = testOf(n)
    if place != nil: tests.add place
    if n.kind != exkMatch: continue
    if lets.len == 0: lets = letsOf(body)
    res.checkMatch(m, n, lets, inside)
  if tests.len > 0: res.checkGuards(m, body, tests, letsOf(body))

proc checkArmSubjects*(res: Resolution, m: Module) =
  ## Every `match` of module `m`: no arm reads its variant's fields through a
  ## subject that something may have replaced.
  var home: Table[NodeId, string]        # a handler or member -> its actor
  for d in m.decls:
    if d != nil and d.kind == dkActor:
      for c in d.childDecls:
        if c != nil: home[c.id] = d.name
  for d in m.allDecls:
    for body in d.ownExprs:
      if body != nil: res.checkBody(m, body, home.getOrDefault(d.id))
