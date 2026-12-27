# compiler/ownership_write.nim
#
# THE RULES WRITE THE TREE — the ownership of a program, written into the
# one tree every backend prints (thoughts/shared/plans/2026-10-05-
# ownership-rules-proposal.md, §8). The elaborator (ownership_elab) answers
# the rules; this writes the answers as nodes; rule V (ownership_check)
# checks them. No backend is named here: each emitter decides how a node
# prints (backend_prepare, "ONE TREE, THREE PRINTERS").
#
#   P  calling convention. Every call to a fn with a moved twin calls the
#      twin, which is the body itself (twin_calls); the parameters the body
#      consumes are P's answer (`Decl.ownedParams`), which the copying
#      wrapper copies and Nim's `sink` reads.
#   S  every sink is decided: a binding, a construction's field, a list's
#      element, a `return`, a value appended, an argument to a consuming
#      parameter (a callee with no body by its declaration's contract). A
#      read of a place the body owns moves at its final use and copies
#      otherwise (`exkCopy`); a read of a place it borrows, or of an element,
#      always copies; a temporary moves. The take, `st = {b: st} apply` (an
#      actor's field handed over and refilled by the same statement), moves.
#   D  every owned place is dropped where its scope ends unless it was moved
#      out on every path (`exkDrop` in a `deferReleases` defer), and an
#      overwrite drops the old value unless it was moved out (`dropsOld`).
#   M  a place moved on some paths only (`maybe`) is reset after each
#      statement that moves it (`exkReset`), and dropped like any other. A
#      move in a `return` binds the value first, so the reset runs before
#      the scope's drops.
#   G  what a copy or a drop of a type is (`copyKind`, `dropDeep`).
#
# A temporary only borrowed (a list a `for` iterates, a call's result given
# to a reading parameter, a `str` concatenation's operand) gets a NAME first:
# a binding inserted before its statement, an owned place dropped where its
# scope ends (D). Only when nothing with an effect runs before it in its
# statement, so the order of effects is kept. A branch or arm that is one
# statement gets a block of its own only when a binding or a reset lands in
# it.
#
import tables, sets, strutils
import ast, ast_ops, ast_query
import resolution
import ownership_rules, ownership_elab, ownership_nodes, ownership_views
import cell_changes
from system_super import restartSites
import eval_order
from twin_calls import markBuilt
from ssa_ir import rootOf

type Writer = object
  res: Resolution
  m: Module
  memo: ConsumeMemo
  ps: Places
  refills: string     ## the place the enclosing assignment defines (the take)
  refillsHalf: bool   ## ...on some paths only: then nothing takes it
  dry: bool           ## a first look: mark final reads, bind nothing
  redefined: string   ## the local the NEXT statement assigns whole, from a value that never reads it

proc owns(w: Writer, t: Type): bool =
  ## Does a value of `t` own storage (rule G)?
  w.res.owning(w.m, t)

proc consumed(w: var Writer, a: ArgOf): bool =
  ## Does the parameter this argument feeds consume it (rule P)?
  a.call != nil and w.res.argConsumesWhy(w.m, a, w.memo).len > 0

proc copyNode(w: Writer, v: Expr, kind: CopyKind): Expr =
  ## `v` copied; the copy is new and typed as its value.
  result = w.res.typed(Expr(span: v.span, kind: exkCopy, copied: v,
                            copyKind: kind),
                       w.res.typeFor(v))
  fillIdsIn(result)

proc taken(w: Writer, v: Expr): bool =
  ## The take: an actor's field handed over by the assignment that refills
  ## it, never seen empty.
  w.refills.len > 0 and not w.refillsHalf and w.res.isOwnerField(v) and pathOf(v) == w.refills

proc isConstruction(w: Writer, v: Expr): bool =
  ## `State.Ready`: a path that starts at a TYPE'S name builds a value of a
  ## sum, it does not name a place.
  w.m.findDecl(dkType, pathOf(v).split('.')[0]) != nil

proc isStatic(v: Expr): bool =
  ## A `str` literal: static storage, which no owner may free.
  v.kind == exkLit and v.litKind == lkStr

proc atSink(w: var Writer, v: Expr): Expr =
  ## `v` put to a sink: the copy rule S makes of it, or `v` itself (a move).
  ## What the copy is, is rule G's.
  let t = w.res.typeFor(v)
  if v == nil or v.kind == exkCopy or not w.owns(t): return v
  if w.taken(v) or not isStatic(v) and not w.res.copiesRead(w.ps, v):
    if w.res.isPlaceRead(v) and not w.isConstruction(v):
      v.movedOut = true   # a place handed over whole
    return v
  w.copyNode(v, w.res.copyKindOf(w.m, t))

proc walk(w: var Writer, e: Expr, use: Use, arg: ArgOf)

proc visit(w: var Writer, slot: var Expr, use: Use, arg: ArgOf) =
  ## One operand, put to `use`: copied if it is a sink that copies, then
  ## walked for the operands inside it.
  if slot == nil: return
  if use == uSink or (use == uArg and w.consumed(arg)):
    slot = w.atSink(slot)
  if slot.kind == exkCopy: w.walk(slot.copied, uBorrow, NoArg)
  else: w.walk(slot, use, arg)

type Operand = tuple[child: Expr, use: Use, arg: ArgOf]

proc operands(w: Writer, e: Expr, use: Use, arg: ArgOf): seq[Operand] =
  ## `e`'s operands with the use each is put to once `use` is known (rule
  ## U), and the parameter each argument feeds.
  var argNo = 0
  for (c, u) in w.res.uses(e):
    var a = NoArg
    if u == uProject and use in {uSink, uArg} and not w.owns(w.res.typeFor(e)):
      # `k.label.len` stored: the number is kept, the text only looked at.
      result.add (c, uBorrow, NoArg)
      continue
    if u in {uThrough, uProject}: a = arg
    elif u == uArg and e.kind == exkCall:
      a = argOf(e, argNo)
      inc argNo
    result.add (c, effective(use, u), a)

proc find(ops: seq[Operand], c: Expr): int =
  ## The operand that IS `c` (identity), or -1.
  for i, o in ops:
    if o.child == c: return i
  -1

proc visitOne(w: var Writer, slot: var Expr, ops: seq[Operand]) =
  ## One child: visited as the operand it is, or walked as one put to no use.
  let k = ops.find(slot)
  if k >= 0: w.visit(slot, ops[k].use, ops[k].arg)
  else: w.walk(slot, uNone, NoArg)

proc takes(w: var Writer, value, field: Expr): bool =
  ## Would `value`, put to a sink, take the actor's field `field`?
  let place = pathOf(field)
  for pu in w.res.placeUsesUnder(value, uSink):
    if pu.path == place and w.res.isOwnerField(pu.read) and
       (pu.use == uSink or pu.use == uArg and w.consumed(pu.arg)): return true

proc takesHalf(w: var Writer, n: Expr): bool =
  ## `err = if c: name else: err` takes `err` on one path and leaves an old
  ## value to free on the other. No statement can do both, so it copies.
  if n.target == nil or not w.res.isOwnerField(n.target): return false
  for c in n.assignVal.printed(w.res):
    var ways: seq[Expr]
    case c.kind
    of exkIf: ways = @[c.thenBranch, c.elseBranch]
    of exkMatch:
      for arm in c.arms: ways.add arm.body
    else: continue
    var taking = 0
    for way in ways:
      if way != nil and w.takes(way, n.target): inc taking
    if taking notin [0, ways.len]: return true

proc refill(w: var Writer, n: Expr) =
  ## What follows is the value of the assignment `n`.
  w.refills = if n.target != nil: pathOf(n.target) else: ""
  w.refillsHalf = w.refills != "" and w.takesHalf(n)

proc walkAssign(w: var Writer, n: Expr) =
  ## The value is a sink (copied where it is bound); the take is noticed.
  let outer = (w.refills, w.refillsHalf)
  w.refill(n)
  w.visit(n.assignVal, if n.viewBinding: uBorrow else: uSink, NoArg)
  (w.refills, w.refillsHalf) = outer

proc walk(w: var Writer, e: Expr, use: Use, arg: ArgOf) =
  ## Every operand under `e`, each decided where it is put.
  if e == nil or w.res.isPlaceRead(e): return
  if e.kind notin ByOwnKind and w.res.hasCall(e):
    w.walk(w.res.call(e), use, arg)      # the call printed in e's place
    return
  if e.kind == exkAssign:
    w.walkAssign(e)
    return
  if e.kind == exkField and e.dotArg == nil:
    # A projection: what it reads is copied (by its parent, at its sink),
    # never the whole it reads it from (`items[i].next`).
    w.walk(e.receiver, use, arg)
    return
  let ops = w.operands(e, use, arg)
  let payload = if e.kind == exkCall: payloadOf(e) else: nil
  for slot in e.childSlots:
    if slot != nil and slot == payload and ops.find(slot) < 0:
      for field in slot.childSlots: w.visitOne(field, ops)  # the operands
    else: w.visitOne(slot, ops)

proc writeCopies(w: var Writer, d: Decl) =
  ## Rule S over one body: its value is the fn's result, a sink. And a `str`
  ## grown in a place the body owns frees its old bytes where a backend
  ## frees.
  w.ps = w.res.placesOf(w.m, d, w.memo)
  w.walk(d.fnBody, uSink, NoArg)
  for n in d.fnBody.nodes:
    if n.kind == exkAppend and not n.appendsElement:
      let root = rootOf(pathOf(n.appendTarget))
      n.appendFreesOld = w.ps.owns(root) or root == "self" and w.res.writesSelf(d) or
        w.res.cellKeys(n.appendTarget).len > 0

# --- one-statement branches ------------------------------------------------------

const ArmStatements = {exkReturn, exkRaise, exkAssign, exkBracketAssign, exkAppend,
                       exkBreak, exkContinue, exkDiscard, exkSend}
  ## What a branch or arm may be without a block: one statement.

proc isOneStatement(w: Writer, e: Expr): bool =
  ## Is the branch, arm or loop body `e` a statement without a block? A call
  ## that gives nothing is one too: `if late: {t: "a" + b} print` never freed
  ## the text it built (A420).
  e != nil and (e.kind in ArmStatements or
                e.kind in {exkCall, exkField, exkIfaceCall} and w.res.isVoid(e))

proc blockOf(e: Expr): Expr =
  ## A block of its own for the one statement `e`.
  result = Expr(span: e.span, kind: exkBlock, stmts: @[e])
  fillIdsIn(result)
  markBuilt(result)

proc asBlock(w: Writer, e: Expr): Expr =
  ## A branch or arm that is one statement, given a block, so a rule can put a
  ## statement before or after it.
  if w.isOneStatement(e): blockOf(e) else: e

iterator armSlots(body: Expr): var Expr =
  ## Every branch and arm under `body`: a place a single statement can stand
  ## without a block of its own.
  var parents: seq[Expr]
  for n in body.nodes:
    if n.kind in {exkIf, exkMatch, exkFor, exkWhile}: parents.add n
  for n in parents:
    case n.kind
    of exkIf:
      yield n.thenBranch
      yield n.elseBranch
    of exkMatch:
      for arm in n.arms.mitems: yield arm.body
    of exkFor: yield n.body
    of exkWhile: yield n.whileBody
    else: discard

# --- an argument that shares its storage with `self` ----------------------------

proc sharesWith(res: Resolution, arg, receiver: Expr): bool =
  ## Is `arg` read from the object `receiver` names (`k.grow {other: k.c}`)?
  let root = rootName(receiver)
  arg != nil and root.len > 0 and arg.kind in {exkVar, exkField, exkBracket} and
    rootName(arg) == root

proc copyShared(w: Writer, a: var Expr, receiver: Expr) =
  if a != nil and a.kind == exkStruct:            # a payload, still whole
    for f in a.fields.mitems: w.copyShared(f.value, receiver)
  elif w.res.sharesWith(a, receiver) and w.owns(w.res.typeFor(a)):
    a = w.copyNode(a, w.res.copyKindOf(w.m, w.res.typeFor(a)))

proc holdReads(w: Writer, d: Decl) =
  ## Every statement's reads taken before a call in it that may change them
  ## (eval_order). A branch that is one statement gets a block only if needed.
  w.res.holdInConditions(w.m, d.fnBody)
  for slot in d.fnBody.armSlots:
    if not w.isOneStatement(slot): continue
    let held = w.res.heldAhead(w.m, slot)
    if held.len > 0:
      slot = blockOf(slot)
      slot.stmts = held & slot.stmts
  var blocks: seq[Expr]
  for n in d.fnBody.nodes:
    if n.kind == exkBlock: blocks.add n
  for b in blocks:
    var stmts: seq[Expr]
    for s in b.stmts:
      let held = w.res.heldAhead(w.m, s)
      stmts.add held
      stmts.add s
    b.stmts = stmts

proc separateFromSelf(w: Writer, d: Decl) =
  ## A member that changes its object frees what it replaces, and an argument
  ## read from the same object must not see that: by value semantics it is the
  ## object as it was before the call. So it is a copy.
  for c in w.res.callSites(d.fnBody):
    if not w.res.writesSelf(memberCallDecl(w.res, w.m, c)): continue
    for i in 1 .. c.args.high: w.copyShared(c.args[i], c.args[0])

proc replacedFields(w: Writer): HashSet[string] =
  ## The actor fields some code of the module stores into.
  for d in w.m.allDecls:
    for body in d.ownExprs:
      if body == nil: continue
      for n in body.nodes:
        let place = if n.kind == exkAssign: n.target
                    elif n.kind == exkAppend: n.appendTarget else: nil
        for k in w.res.cellKeys(place):
          if k.slab == ActorFields: result.incl k.field

proc ownInitials(w: var Writer) =
  ## An actor's field starts with a record its members may change and free part
  ## by part, so the texts written in it are copies, as in any record. So is a
  ## text by itself, unless nothing ever replaces it (a `restart` in any module
  ## does).
  let replaced = w.replacedFields
  for d in w.m.allDecls:
    if d.kind != dkActor: continue
    for f in d.actorFields.mitems:
      if f.default != nil and (f.default.kind != exkLit or
                               f.name in replaced or restartSites.len > 0):
        w.visit(f.default, uSink, NoArg)

# --- names for values a rule needs to see bound -------------------------------

proc isTemporary(w: Writer, n: Expr): bool =
  ## A value no place holds: a call's result, a construction, a list, an
  ## operator that builds one (`a + b` on `str`). An element read is its
  ## container's.
  let c = if n.kind notin ByOwnKind and w.res.hasCall(n): w.res.call(n) else: n
  c != nil and (c.kind in {exkCall, exkList, exkFill, exkIfaceCall, exkCopy} or
                c.kind == exkBinary and c.binOp notin {boRangeIncl, boRangeExcl}) and
    not w.res.isPlaceRead(n) and not w.res.readsElement(w.m, n) and
    w.owns(w.res.typeFor(n))

type Lift = object
  lifted: seq[Expr]   ## bindings to insert before the statement, in order
  effects: bool       ## something with an effect already ran in it
  leaving: bool       ## the statement is a `return`/`raise`: nothing runs after it
  all: Expr           ## everything the statement reads

proc pure(w: Writer, n: Expr): bool =
  ## A call that can run earlier without anyone seeing: a fn with a body
  ## that declares no effect (`[io]`, `[may_block]`, ... are checked) and
  ## sends nothing. So can an element read, which at most stops the program,
  ## as such a fn may (A343). Anything else, the runtime's included, has an
  ## effect.
  if w.res.readsElement(w.m, n): return true
  let c = if n.kind notin ByOwnKind and w.res.hasCall(n): w.res.call(n) else: n
  if c == nil or c.kind != exkCall: return false
  let d = w.res.calleeOf(w.m, c)
  if d == nil or d.fnBody == nil or d.fnEffects.len > 0: return false
  for x in d.fnBody.nodes:
    if x.kind == exkSend: return false
  true

proc readsLocal(w: Writer, n: Expr, name: string): tuple[reads, final: bool] =
  ## Does `n` read local `name`, and is one of those reads its final one?
  for x in n.nodes:
    if x.kind == exkVar and x.name == name:
      result.reads = true
      if w.res.isLastUse(x): result.final = true
    elif x.kind in {exkField, exkBracket} and w.res.isLastUse(x) and
         rootOf(pathOf(x)) == name:
      result.final = true      # the liveness stamps a read like `w.n` on the read

proc quiet(w: Writer, n: Expr): bool =
  ## Can `n` run earlier without anyone seeing: no call with an effect,
  ## nothing evaluated conditionally, nothing written?
  for x in n.nodes:
    if conditional(x) or x.kind in {exkAssign, exkSend}: return false
    if (x.kind == exkCall or x.kind notin ByOwnKind and w.res.hasCall(x)) and
       not w.pure(x): return false
  true

proc sinksLocal(w: var Writer, op: Operand): bool =
  ## Is `op` a local, handed whole to a parameter that consumes it, or
  ## stored whole into a record being built?
  let v = op.child
  v != nil and v.kind == exkVar and w.owns(w.res.typeFor(v)) and
    (op.use == uSink or op.use == uArg and w.consumed(op.arg))

proc readsOf(w: Writer, e: Expr, name: string): int =
  for n in e.printed(w.res):
    if n.kind == exkVar and n.name == name: inc result

proc deadAfter(w: Writer, call: Expr, name: string, L: Lift): bool =
  ## Does nothing read local `name` once `call` has run? Its statement leaves,
  ## or redefines it, and no part of that outside `call` reads it: in
  ## `return f(v) + g(v)` the first call was given `v` to free, and the second
  ## read it (#323).
  (L.leaving or w.refills == name or w.redefined == name) and
    w.readsOf(L.all, name) == w.readsOf(call, name)

proc liftOtherReads(w: var Writer, call: Expr, ops: seq[Operand], i: int, L: var Lift) =
  ## Every other operand that reads the local `ops[i]` sinks, yields a plain
  ## value and runs no effect: bound ahead of the statement. If one held the
  ## local's final read, the sink holds it now.
  let v = ops[i].child
  var left = false          # a read of the local stays where it was
  for j, other in ops:
    if j == i or other.child == nil or other.use == uMutBorrow: continue
    let (reads, final) = w.readsLocal(other.child, v.name)
    if not reads: continue
    if w.owns(w.res.typeFor(other.child)) or not w.quiet(other.child):
      left = true
      continue
    if not w.dry: L.lifted.add w.res.bindHere(other.child)
    if final: w.res.markLastUseId(v.id)
  # A `return` is the last thing that runs: with every other read of the
  # local bound ahead, the sink is its final use whatever the liveness said
  # (a local moved on another path and dropped at the scope's end was never
  # marked, so `return {w: v, next: v.n}` copied it, once per call).
  # `v = f(v, v.n)`: the assignment redefines `v`, so the old value is just as dead.
  if not left and w.deadAfter(call, v.name, L): w.res.markLastUseId(v.id)

proc liftReadsBeforeSink(w: var Writer, call: Expr, L: var Lift) =
  ## `p = {p: p, k: p[0]} flipped`: the argument `p` goes to a parameter that
  ## consumes it, but `p[0]` is read AFTER it (rule E, left to right), so the
  ## sink is not p's final use and copies the whole Seq — every call.
  ##
  ## `p[0]` yields a plain value and runs no effect, so it may run first:
  ## it is bound to a temporary ahead of the statement, and if it held p's
  ## final read, the sink holds it now and MOVES. A deduction every
  ## `x = f(x, x.field)` gets (benches/game, fannkuch).
  if L.effects: return
  let ops = w.operands(call, uNone, NoArg)
  for i, sink in ops:
    if w.sinksLocal(sink): w.liftOtherReads(call, ops, i, L)

proc liftSelf(w: var Writer, n: Expr, use: Use, arg: ArgOf, L: var Lift,
              before: bool) =
  ## `n` itself, its operands done: named if a rule needs it named; `before`
  ## is whether something with an effect ran ahead of it.
  let sink = use == uSink or (use == uArg and w.consumed(arg))
  if not sink and use notin {uThrough, uProject, uNone} and
       w.isTemporary(n) and not before:
    if not w.dry: L.lifted.add w.res.bindHere(n)
    L.effects = before
  elif (n.kind == exkCall or w.res.hasCall(n)) and not w.pure(n):
    L.effects = true

proc takesField(w: Writer, n, child: Expr): bool =
  ## `let g = f().tag` takes the field out of a value nothing holds: named
  ## first, the rest of it is dropped (#296).
  n.kind == exkField and child == n.receiver and child != nil and
    w.owns(w.res.typeFor(n)) and w.isTemporary(child)

proc lift(w: var Writer, n: Expr, use: Use, arg: ArgOf, L: var Lift, own = false)

proc liftOperands(w: var Writer, n: Expr, use: Use, arg: ArgOf, L: var Lift) =
  let c = if n.kind notin ByOwnKind and w.res.hasCall(n): w.res.call(n) else: n
  if c.kind in {exkCall, exkStruct}: w.liftReadsBeforeSink(c, L)
  for o in w.operands(c, use, arg):
    w.lift(o.child, if w.takesField(c, o.child): uBorrow else: o.use, o.arg, L)
  if not w.dry and c == n and n.kind == exkField and w.res.isPlaceRead(n):
    w.res.markLastUseId(n.id)      # the only read of a value named just now

proc lift(w: var Writer, n: Expr, use: Use, arg: ArgOf, L: var Lift, own = false) =
  ## Operands first, in the order they run, then `n` itself; `own`: `n` is
  ## the statement's bound value, already named.
  if n == nil: return
  if conditional(n):
    L.effects = true
    return
  let before = L.effects
  if n.kind == exkIfaceCall:
    # One arm runs, chosen by the receiver: nothing inside is named ahead
    # of it, and the call is a temporary as a whole.
    if not own: w.liftSelf(n, use, arg, L, before)
    L.effects = true
    return
  if not w.res.isPlaceRead(n):
    w.liftOperands(n, use, arg, L)
  if not own: w.liftSelf(n, use, arg, L, before)

proc makesCall(w: Writer, n: Expr): bool =
  for x in n.nodes:
    if x.kind == exkCall or x.kind notin ByOwnKind and w.res.hasCall(x): return true

proc bindIndices(w: Writer, place: Expr, L: var Lift) =
  ## The indices of `place` that make a call (`xs[c.next]`), bound in order.
  if place == nil or place.kind notin {exkBracket, exkField}: return
  w.bindIndices(if place.kind == exkField: place.receiver else: place.brReceiver, L)
  if place.kind == exkBracket:
    for i in place.brArgs:
      if w.makesCall(i): L.lifted.add w.res.bindHere(i)

proc liftStore(w: var Writer, s: Expr, L: var Lift) =
  ## `place[i] = v`. Finding the place only reads, once the calls in its
  ## indices have run: they are bound first, then what `v` needs bound (rule
  ## E, left to right).
  w.lift(s.brTarget, uMutBorrow, NoArg, L)
  var value = Lift(all: s)
  w.lift(s.brValue, uSink, NoArg, value)
  if value.lifted.len > 0: w.bindIndices(s.brTarget, L)
  L.lifted.add value.lifted

proc awaitsInto(w: Writer, s: Expr): bool =
  ## `r = {x: 1} work`, a task's result put where a value is already: awaited
  ## into a name first, so the store is a move like any other and the old value
  ## is dropped.
  not s.isDecl and s.assignVal != nil and s.assignVal.kind == exkCall and
    taskCallee(w.res, w.m, s.assignVal) != nil and w.owns(w.res.typeFor(s.assignVal))

proc liftStatement(w: var Writer, s: Expr): seq[Expr] =
  ## The bindings statement `s` needs before it.
  var L = Lift(all: s)
  case s.kind
  of exkAssign:
    if s.target.kind == exkVar: L.all = s.assignVal
    let outer = (w.refills, w.refillsHalf)
    w.refill(s)
    w.lift(s.assignVal, uSink, NoArg, L, own = true)
    if L.lifted.len > 0 and not s.isDecl:
      var first: Lift
      w.bindIndices(s.target, first)
      L.lifted = first.lifted & L.lifted
    if not w.dry and w.awaitsInto(s): L.lifted.add w.res.bindHere(s.assignVal)
    (w.refills, w.refillsHalf) = outer
  of exkReturn:
    L.leaving = true
    w.lift(s.returnVal, uSink, NoArg, L)
  of exkRaise:
    L.leaving = true
    w.lift(s.raiseVal, uSink, NoArg, L)
  of exkBracketAssign: w.liftStore(s, L)
  of exkFor: w.lift(s.iterable, uBorrow, NoArg, L)
  of exkIf: w.lift(s.cond, uBorrow, NoArg, L)
  of exkMatch: w.lift(s.subject, uBorrow, NoArg, L)
  of exkWhile, exkBlock, exkDefer, exkSelect, exkBreak, exkContinue: discard
  else: w.lift(s, uNone, NoArg, L, own = true)
  L.lifted

proc redefinedBy(w: Writer, b: Expr, i: int): string =
  ## `v = a.w` as statement `i` of `b`, where `a.w` never reads `v`: the value
  ## `v` holds before it is dead, so the statement before may hand it on.
  if i >= b.stmts.len: return ""
  let n = b.stmts[i]
  if n.kind == exkAssign and not n.isDecl and n.target != nil and
     n.target.kind == exkVar and n.assignVal != nil and
     not n.assignVal.mentionsName(n.target.name): n.target.name
  else: ""

proc liftAll(w: var Writer, d: Decl) =
  ## Every block's statements, each given the bindings it needs; a branch or
  ## arm that is one statement gets a block only when it needs one.
  if not w.dry:          # asking now would memoise the answers the marks below change
    w.ps = w.res.placesOf(w.m, d, w.memo)
  for slot in d.fnBody.armSlots:
    if not w.isOneStatement(slot): continue
    let lifted = w.liftStatement(slot)
    if lifted.len > 0 and not w.dry:
      slot = w.asBlock(slot)
      slot.stmts = lifted & slot.stmts
  var blocks: seq[Expr]
  for n in d.fnBody.nodes:
    if n.kind == exkBlock: blocks.add n
  for b in blocks:
    var i = 0
    while i < b.stmts.len:
      w.redefined = w.redefinedBy(b, i + 1)
      let lifted = w.liftStatement(b.stmts[i])
      if not w.dry:
        for j, l in lifted: b.stmts.insert(l, i + j)
      i += (if w.dry: 1 else: lifted.len + 1)

# --- rule M: a place moved on some paths is reset where it moves ---------------

proc contains(res: Resolution, s, read: Expr): bool =
  ## Is `read` in statement `s`, or in a call printed in a node's place?
  for n in s.nodes:
    if n == read: return true
    if n.kind != exkCall and res.hasCall(n) and res.contains(res.call(n), read):
      return true
  false

proc statementOf(res: Resolution, body, read: Expr): tuple[b: Expr, i: int] =
  ## The innermost block statement holding `read`, or (nil, -1).
  result = (nil, -1)
  for b in body.nodes:
    if b.kind != exkBlock: continue
    for i, s in b.stmts:
      if res.contains(s, read): result = (b, i)

proc resetOf(w: Writer, read: Expr, place, slot: string): Expr =
  ## `reset(place.slot)`: the slot is empty, and its drop frees nothing.
  let whole = pathOf(read) == place
  let span = read.span
  var target = w.res.typed(Expr(span: span, kind: exkVar, name: place),
    if whole: w.res.typeFor(read)
    elif read.kind == exkField: w.res.typeFor(read.receiver)
    else: nil)
  if slot.len > 0:
    let t = if pathOf(read) == place & "." & slot: w.res.typeFor(read) else: nil
    target = w.res.typed(Expr(span: span, kind: exkField, receiver: target,
                              fieldName: slot), t)
  result = Expr(span: span, kind: exkReset, resetPlace: target)
  fillIdsIn(result)
  markBuilt(result)

proc resetPart(w: Writer, read: Expr): Expr =
  ## `reset(r.value)`: the part a read moved out of a place is empty.
  result = Expr(span: read.span, kind: exkReset,
                resetPlace: w.res.freshCopy(read))
  result.resetPlace.movedOut = false    # it names the place; it does not move it
  fillIdsIn(result)
  markBuilt(result)

proc resetAfter(w: var Writer, d: Decl, read, reset: Expr): bool =
  ## `reset` right after the statement whose `read` moved what it empties;
  ## false when there is no statement position to put it in. A branch or arm
  ## that is that one statement gets a block of its own first.
  for slot in d.fnBody.armSlots:
    if slot != nil and slot.kind != exkBlock and w.res.contains(slot, read):
      slot = w.asBlock(slot)
  let (b, i) = w.res.statementOf(d.fnBody, read)
  if b == nil: return false
  let s = b.stmts[i]
  case s.kind
  of exkReturn, exkRaise:
    # The value is bound first, so the reset runs before the scope's drops.
    let v = if s.kind == exkReturn: s.returnVal else: s.raiseVal
    b.stmts.insert(w.res.bindHere(v), i)
    v.movedOut = true                  # the new local's one read hands it on
    b.stmts.insert(reset, i + 1)
  of exkIf, exkWhile, exkFor, exkMatch, exkBlock, exkSelect, exkDefer:
    return false                       # moved in a condition: nowhere to go
  else: b.stmts.insert(reset, i + 1)
  true

proc copyInstead(w: Writer, read: Expr) =
  ## A move that cannot be followed by its reset becomes a copy, so the
  ## place keeps what it owns and drops it (rule S's other answer). In
  ## place: the read keeps its id, and a copy of it takes its position.
  let inner = Expr()
  inner[] = read[]
  inner.movedOut = false
  read[] = w.copyNode(inner, w.res.copyKindOf(w.m, w.res.typeFor(inner)))[]

# --- rule D, as a drop source ---------------------------------------------------

proc split(k: string): tuple[place, slot: string] =
  let parts = k.split('\t')
  (parts[0], if parts.len > 1: parts[1] else: "")

proc refilledByStatement(w: Writer, d: Decl, read: Expr): bool =
  ## `x = f(x)`: the statement that moves `x` out also stores a new value back
  ## into it, so resetting afterwards would wipe the result (#139).
  let (b, i) = w.res.statementOf(d.fnBody, read)
  b != nil and b.stmts[i].kind == exkAssign and
    pathOf(b.stmts[i].target) == pathOf(read)

proc storedAbove(w: Writer, d: Decl, read: Expr): bool =
  ## `r = f(r.b)`: the statement moves a PART of the place it then replaces
  ## whole. A reset after it would wipe the new value's part (A79).
  let (b, i) = w.res.statementOf(d.fnBody, read)
  if b == nil or b.stmts[i].kind != exkAssign: return false
  let stored = pathOf(b.stmts[i].target)
  stored.len > 0 and pathOf(read).startsWith(stored & ".")

proc resetBeforeStore(w: var Writer, d: Decl, read, reset: Expr) =
  ## For `r = f(r.b)`: the value is bound first and the part emptied before the
  ## store, so dropping the old `r` frees nothing the new one holds:
  ## `tmp := f(r.b); reset(r.b); r = tmp`.
  let (b, i) = w.res.statementOf(d.fnBody, read)
  let s = b.stmts[i]
  b.stmts.insert(w.res.bindHere(s.assignVal), i)
  s.assignVal.movedOut = true          # the new local's one read hands it on
  b.stmts.insert(reset, i + 1)

proc resetMoves(w: var Writer, d: Decl, plan: DropPlan,
                keys: HashSet[string]): HashSet[string] =
  ## Rule M: every move of the slots in `keys` is followed by a reset of
  ## the slot. Returns the keys some move of which could not be reset.
  ## A move with no statement position after it to reset in is a copy
  ## instead: the place keeps what it owns, and is dropped as planned.
  ## A read of the whole place resets the whole place, once.
  var done: HashSet[string]
  for k in keys:
    let (place, slot) = (k.split('\t')[0], k.split('\t')[1])
    for read in plan.moves.getOrDefault(k):
      if read.kind == exkCopy: continue   # copied instead, for another slot (#308)
      let s = if pathOf(read) == place: "" else: slot
      let key = $read.id.uint32 & "\t" & s
      if key in done: continue
      done.incl key
      if w.refilledByStatement(d, read): continue
      if w.storedAbove(d, read):
        w.resetBeforeStore(d, read, w.resetOf(read, place, s))
        continue
      if not w.resetAfter(d, read, w.resetOf(read, place, s)):
        w.copyInstead(read)

proc maybeKeys(d: Decl, plan: DropPlan): HashSet[string] =
  ## The slots moved on some paths and still dropped: a `maybe` where the
  ## scope ends, or the old value of a `maybe` overwrite.
  for k, fate in plan.scopeEnd:
    if fate == fMaybe: result.incl k
  for n in d.fnBody.nodes:
    if n.kind != exkAssign or plan.overwrite.getOrDefault(n.id) != fMaybe:
      continue
    let root = rootOf(pathOf(n.target))
    for k in plan.scopeEnd.keys:
      if k.split('\t')[0] == root: result.incl k

proc scopeEndDrops(d: Decl, plan: DropPlan, unreset: HashSet[string],
                   src: var DropSource) =
  ## Every slot still owned where its scope ends (a `maybe` one once reset
  ## where it moves): a parameter's at the body's exits, a local's after its
  ## declaration.
  var params: HashSet[string]
  for p in d.fnParams: params.incl p.name
  for k, fate in plan.scopeEnd:
    let (place, slot) = split(k)
    if fate == fMoved or k in unreset: continue
    if place in params: src.paramDrops.add (place, slot)
    else: src.atScopeExit.mgetOrPut(place, @[]).add slot

proc dropsOld(n: Expr, plan: DropPlan, unreset: HashSet[string]): bool =
  ## Does this overwrite drop the old value? When it is owned, or `maybe`
  ## with every move of the place reset.
  let fate = plan.overwrite.getOrDefault(n.id, fMoved)
  if fate == fOwned: return true
  if fate != fMaybe: return false
  let root = rootOf(pathOf(n.target))
  for k in unreset:
    if k.split('\t')[0] == root: return false
  true

proc handsOver(w: Writer, value: Expr, place: string): bool =
  ## Does `value` take the actor's field `place` that it refills
  ## (`st = {b: st} apply`)? Then there is no old value left to free.
  for n in value.printed(w.res):
    if n.movedOut and w.res.isOwnerField(n) and n.name == place: return true

proc replacesInCell(w: Writer, n: Expr): bool =
  ## `r.name = v` through a slab reference, or an actor's own field: the cell
  ## or the actor owns the old value, and whoever was still to read it has a
  ## copy (cell_changes, #277).
  not n.isDecl and w.owns(w.res.typeFor(n.target)) and
    w.res.cellKeys(n.target).len > 0 and
    not w.handsOver(n.assignVal, pathOf(n.target))

proc overwriteDrops(w: Writer, d: Decl, plan: DropPlan,
                    unreset: HashSet[string], src: var DropSource) =
  ## Every overwrite whose old value is still owned, and which of them walk
  ## it (rule G).
  for n in d.fnBody.nodes:
    if n.kind != exkAssign or n.target == nil or
       n.target.kind notin {exkVar, exkField} or
       not (dropsOld(n, plan, unreset) or w.replacesInCell(n)): continue
    src.overwriteDrops.incl n.id
    if w.res.dropsDeep(w.m, w.res.typeFor(n.target)):
      src.deepOverwrites.incl n.id

proc rulesDrops(w: var Writer, d: Decl): DropSource =
  ## Rules D and M for one body, as a drop source: every owned place still
  ## owned where its scope ends, a `maybe` one once it is reset where it
  ## moves, and every overwrite whose old value is still owned. What each
  ## drop is, is rule G's.
  let plan = w.res.dropPlan(w.m, d, w.memo)
  let unreset = w.resetMoves(d, plan, maybeKeys(d, plan))
  for read in plan.partMoves:
    if w.storedAbove(d, read): w.resetBeforeStore(d, read, w.resetPart(read))
    elif not w.resetAfter(d, read, w.resetPart(read)): w.copyInstead(read)
  scopeEndDrops(d, plan, unreset, result)
  for k, t in plan.slotTypes:
    if w.res.dropsDeep(w.m, t):
      result.deep.incl k
      result.types[k] = t
  w.overwriteDrops(d, plan, unreset, result)

proc writeRules*(res: Resolution, m: Module) =
  ## Step 7: the rules write the bindings, copies, drops and resets into the
  ## tree every backend prints. Run after the appends are made.
  var w = Writer(res: res, m: m)
  var sources: Table[NodeId, DropSource]
  # A first look at every body, before any answer to "does it consume its
  # parameter" is memoised: a parameter handed on whole beside a read of
  # itself (`f(w, w.n)`) is seen as consumed, the read being bound ahead later.
  w.dry = true
  for d in m.allFnsAndTasks:
    if d != nil and d.fnBody != nil: w.liftAll(d)
  w.dry = false
  for d in m.allFnsAndTasks:
    if d == nil or d.fnBody == nil: continue
    d.ownedParams = @[]
    for p in d.fnParams:
      if res.owning(m, p.typ) and res.consumes(m, d, p.name, w.memo):
        d.ownedParams.add p.name
    w.holdReads(d)
    w.separateFromSelf(d)
    res.markViews(m, d, w.memo)
    w.liftAll(d)
    w.writeCopies(d)
    sources[d.id] = w.rulesDrops(d)
  w.ps = Places()
  w.ownInitials()
  shareElementCalls(res, m)     # the copies written under a bracket are printed
  materializeDropsFrom(res, m, proc (d: Decl): DropSource =
    sources.getOrDefault(d.id))
