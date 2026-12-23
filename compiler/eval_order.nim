# EVALUATION ORDER: a read stands for the value it had when it was reached.
#
#   let line = k.name + k.rename       # `rename` replaces `k.name`
#   let sum = Counter.n + {ms: 5} nap  # another message runs meanwhile
#
# An expression is evaluated left to right, so the left operand is the value
# from BEFORE the call on its right. A backend can lose that in two ways: the
# ownership rules name an owned temporary ahead of its statement
# (`ownership_write`), which runs the call first; and a text or a Seq is a
# pointer, whose block the call may free. So where a call may change something
# an earlier operand reads, that operand is bound to a local of its own ahead
# of the statement, and so is every effect that ran before it (#274).
#
# Where nothing can stand ahead of the expression (a loop's condition, an
# `elif`'s, the right side of `and`), an owned value read there is copied in
# place instead: right, at the price of the copy's block.
#
# Run per body, before views, copies and moves are decided.

import tables, sets
import ast, ast_ops, ast_query
import resolution
import ownership_rules, ownership_elab, ownership_views
import call_args
from twin_calls import markBuilt

const Shared = {exkActorRef, exkRegisterRef, exkRegistryRef, exkPoolRef,
                exkPoolOp, exkSlabRef, exkSlabOp, exkSlabCell}
  ## State a call can change without being handed it.

const InPlace = {uMutBorrow, uWrite, uDrop}
  ## Uses that change the place itself: it is not a value to be kept.

var tmpCount: int
  ## Numbers the bindings the ownership passes make, unique in a build.

proc bindHere*(res: Resolution, n: Expr): Expr =
  ## `n` becomes a read of a new local, and the binding of what `n` was is
  ## returned. The value keeps its node's id, so its type and every fact
  ## recorded against it follow it; the read is its local's only one, so it
  ## is final.
  inc tmpCount
  let name = "tuckOwnTmp" & $tmpCount
  let t = res.typeFor(n)
  let val = Expr()
  val[] = n[]
  n[] = Expr(span: val.span, kind: exkVar, name: name)[]
  res.setType(n, t)
  res.markLastUseId(n.id)
  let target = res.typed(Expr(span: val.span, kind: exkVar, name: name), t)
  result = Expr(span: val.span, kind: exkAssign, target: target,
                assignVal: val, isDecl: true)
  # `[]` says nothing about its element type; Nim cannot infer it for a temp.
  if val.kind == exkList and val.items.len == 0: result.declType = t
  fillIdsIn(result)
  markBuilt(result)
  markBuilt(n)

proc conditional*(n: Expr): bool =
  ## Evaluated on some paths only, or more than once: nothing in it moves
  ## ahead of its statement.
  n.kind in {exkIf, exkMatch, exkBlock, exkSelect, exkFor, exkWhile,
             exkDefer} or
    (n.kind == exkBinary and n.binOp in {boAnd, boOr})

type Order = object
  res: Resolution
  m: Module
  seen: seq[Expr]        ## the operands evaluated so far, in order
  ahead: seq[Expr]       ## bindings to put before the statement
  fixed: bool            ## nothing can stand before the expression: copy

var slabWriters: Table[NodeId, bool]

proc throughCell(res: Resolution, e: Expr): bool =
  ## Is `e` in a slab's cell? A callee may be the checker's tree, where the
  ## access is a fact about the node and not yet a node (lowering_slab).
  for n in e.nodes:
    if n.kind == exkSlabCell or res.slabDerefOf(n) != nil: return true

proc changesCell(res: Resolution, n: Expr): bool =
  ## Does `n` itself write a slab's cell, or run one of its operations?
  case n.kind
  of exkSlabOp: true
  of exkAssign: not n.isDecl and res.throughCell(n.target)
  of exkBracketAssign: res.throughCell(n.brTarget)
  of exkAppend: res.throughCell(n.appendTarget)
  else: false

proc writesSlab(res: Resolution, m: Module, d: Decl): bool =
  ## Does `d`, or a fn it calls, change what is in a slab's cells?
  if d.id in slabWriters: return slabWriters[d.id]
  var todo = @[d]
  var known: HashSet[NodeId]
  while todo.len > 0 and not result:
    let f = todo.pop()
    if f == nil or f.fnBody == nil or known.containsOrIncl(f.id): continue
    for n in f.fnBody.printed(res):
      if res.changesCell(n): result = true
    for c in res.callSites(f.fnBody): todo.add res.calleeOf(m, c)
  slabWriters[d.id] = result

proc changesSomething(o: Order, call: Expr): bool =
  ## Can this call change a value the caller can read, or let another
  ## message run? Effects are declared and checked.
  let mem = memberCallDecl(o.res, o.m, call)
  if o.res.writesSelf(mem): return true
  let d = if mem != nil: mem else: o.res.calleeOf(o.m, call)
  d != nil and (d.externWrites.len > 0 or
    (d.fnEffects.len > 0 and emPure notin d.fnEffects) or
    writesSlab(o.res, o.m, d))

proc hasEffect(o: Order, e: Expr): bool =
  for n in e.printed(o.res):
    if n.kind in {exkSend, exkPoolOp, exkSlabOp}: return true
    if n.kind == exkCall and o.changesSomething(n): return true

proc affects(o: Order, by, read: Expr): bool =
  ## May evaluating `by`, which has an effect, change what `read` reads?
  for n in read.printed(o.res):
    if n.kind in Shared: return true
    if n.kind == exkVar and o.res.callWrites(o.m, by, n.name): return true

proc copyInPlace(o: Order, n: Expr) =
  ## The owned place `n` reads, copied where it stands.
  if n.kind notin {exkVar, exkField, exkBracket} or
     n.kind != exkBracket and o.res.hasCall(n): return
  let t = o.res.typeFor(n)
  if not o.res.owning(o.m, t): return
  let val = Expr()
  val[] = n[]
  n[] = Expr(span: val.span, kind: exkCopy, copied: val,
             copyKind: o.res.copyKindOf(o.m, t))[]
  fillIdsIn(n)
  o.res.setType(n, t)
  markBuilt(n)

proc keepBefore(o: var Order, by: Expr, count: int) =
  ## `by` runs now. Of the first `count` operands, those it may change are
  ## taken first, with the effects that ran before them.
  if count == 0 or not o.hasEffect(by): return
  var last = -1
  for i in 0 ..< count:
    if o.affects(by, o.seen[i]): last = i
  for i in 0 .. last:
    let e = o.seen[i]
    if not o.affects(by, e) and not o.hasEffect(e): continue
    if o.fixed: o.copyInPlace(e)
    elif o.res.typeFor(e) != nil: o.ahead.add o.res.bindHere(e)

proc changedInPlace(o: Order, call, arg: Expr): bool =
  ## Is `arg` the place `call` changes: the object of a member that writes
  ## it, or what an extern writes to?
  let mem = memberCallDecl(o.res, o.m, call)
  if o.res.writesSelf(mem):
    let recv = call.args[0]
    if arg == recv: return true
    if recv.kind == exkStruct:
      for f in recv.fields:
        if f.name == "self" and f.value == arg: return true
  let d = o.res.calleeOf(o.m, call)
  if d != nil:
    for p in d.externWrites:
      if writtenArg(o.res, call, d, p) == arg: return true

proc scan(o: var Order, n: Expr)

proc scanConditional(o: var Order, n: Expr) =
  ## Its parts run on some paths only: what they may change is read before
  ## it, and inside it nothing can be bound.
  let start = o.seen.len
  o.keepBefore(n, start)
  var inner = Order(res: o.res, m: o.m, fixed: true)
  for (c, _) in o.res.uses(n):
    if c != nil and c.kind != exkBlock:
      inner.scan(c)
      if n.kind != exkBinary: inner.seen.setLen(0)

proc scan(o: var Order, n: Expr) =
  ## `n`'s operands in the order they run, then `n`.
  if n == nil or n.kind == exkLit: return
  let start = o.seen.len
  if conditional(n):
    o.scanConditional(n)
  elif not o.res.isPlaceRead(n):
    for (c, u) in o.res.uses(n):
      if c == nil or u in InPlace: continue
      if n.kind == exkCall and (c == n.callee or o.changedInPlace(n, c)): continue
      o.scan(c)
    if n.kind == exkCall: o.keepBefore(n, start)
  # A literal's items stay apart: it may have no type of its own.
  if n.kind notin {exkStruct, exkList}:
    o.seen.setLen(min(start, o.seen.len))
    o.seen.add n

proc valueOf(s: Expr): Expr =
  ## What statement `s` evaluates before it does anything.
  case s.kind
  of exkAssign: s.assignVal
  of exkReturn: s.returnVal
  of exkRaise: s.raiseVal
  of exkFor: s.iterable
  of exkIf: s.cond
  of exkMatch: s.subject
  of exkWhile, exkBlock, exkDefer, exkSelect, exkBreak, exkContinue: nil
  else: s

proc heldAhead*(res: Resolution, m: Module, s: Expr): seq[Expr] =
  ## The bindings statement `s` needs before it, for its reads to be the
  ## values they had when they were reached.
  var o = Order(res: res, m: m)
  o.scan(s.valueOf)
  o.ahead

proc holdInConditions*(res: Resolution, m: Module, body: Expr) =
  ## The conditions nothing can stand ahead of: a `while`'s and an `elif`'s.
  for n in body.nodes:
    var o = Order(res: res, m: m, fixed: true)
    if n.kind == exkWhile: o.scan(n.whileCond)
    elif n.kind == exkIf and n.elseBranch != nil and n.elseBranch.kind == exkIf:
      o.scan(n.elseBranch.cond)
