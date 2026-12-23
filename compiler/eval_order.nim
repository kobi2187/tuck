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
import cell_changes
from twin_calls import markBuilt

const Shared = {exkActorRef, exkRegisterRef, exkRegistryRef, exkPoolRef,
                exkPoolOp}
  ## State a call can change without being handed it. A slab's cells are too,
  ## and which of them a call changes is known (cell_changes).

const InPlace = {uMutBorrow, uWrite, uDrop}
  ## Uses that change the place itself: it is not a value to be kept.

var tmpCount: int
  ## Numbers the bindings the ownership passes make, unique in a build.

proc rfind(hits: seq[bool], what: bool): int =
  ## The last place `what` stands, or -1.
  result = hits.high
  while result >= 0 and hits[result] != what: dec result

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

proc changesSomething(o: Order, call: Expr): bool =
  ## Can this call change a value the caller can read, or let another
  ## message run? Effects are declared and checked.
  let mem = memberCallDecl(o.res, o.m, call)
  if o.res.writesSelf(mem) or o.res.callChanges(o.m, call).len > 0: return true
  let d = if mem != nil: mem else: o.res.calleeOf(o.m, call)
  d != nil and (d.externWrites.len > 0 or
    (d.fnEffects.len > 0 and emPure notin d.fnEffects))

proc hasEffect(o: Order, e: Expr): bool =
  for n in e.printed(o.res):
    if n.kind in {exkSend, exkPoolOp, exkSlabOp}: return true
    if n.kind == exkCall and o.changesSomething(n): return true

proc affects(o: Order, by, read: Expr): bool =
  ## May evaluating `by`, which has an effect, change what `read` reads?
  if overlap(o.res.changedBy(o.m, by), o.res.cellsRead(read)): return true
  for n in read.printed(o.res):
    if n.kind in Shared: return true
    if n.kind == exkVar and o.res.callWrites(o.m, by, n.name): return true

proc copyInPlace(o: Order, n: Expr, plain = false) =
  ## The owned place `n` reads, copied where it stands; `plain`: any value.
  if n.kind notin {exkVar, exkField, exkBracket} or
     n.kind != exkBracket and o.res.hasCall(n): return
  let t = o.res.typeFor(n)
  if not plain and not o.res.owning(o.m, t): return
  let val = Expr()
  val[] = n[]
  n[] = Expr(span: val.span, kind: exkCopy, copied: val,
             copyKind: o.res.copyKindOf(o.m, t))[]
  fillIdsIn(n)
  o.res.setType(n, t)
  markBuilt(n)

proc keepUpTo(o: var Order, last: int, taken: proc (i: int): bool) =
  ## The operands up to `last` that `taken` names, bound ahead (or copied where
  ## they stand), with the effects that ran before them.
  for i in 0 .. last:
    let e = o.seen[i]
    let own = taken(i)
    if not own and not o.hasEffect(e): continue
    if o.fixed: o.copyInPlace(e, plain = own)
    elif o.res.typeFor(e) != nil: o.ahead.add o.res.bindHere(e)

proc keepBefore(o: var Order, by: Expr, count: int) =
  ## `by` runs now. Of the first `count` operands, those it may change are
  ## taken first, with the effects that ran before them.
  if count == 0 or not o.hasEffect(by): return
  var hit: seq[bool]
  for i in 0 ..< count: hit.add o.affects(by, o.seen[i])
  o.keepUpTo(hit.rfind(true), proc (i: int): bool = hit[i])

proc isLent(o: Order, e: Expr): bool =
  ## Is the operand `e` handed on as the storage it is read from? A number is
  ## copied into its parameter; a record may go by its address, on any backend.
  let t = o.res.typeFor(e)
  t != nil and e.kind notin {exkCopy, exkLit} and
    (o.res.owning(o.m, t) or t.kind != tkNamed or o.res.declForType(t) != nil)

proc keepLent(o: var Order, call: Expr, start: int) =
  ## `call` gets the operands from `start` on. One lent from a slab's cell that
  ## the call may change, or that changes while it waits, is taken first (#281).
  if o.res.slabNames.len == 0 or start == o.seen.len: return
  let changed = o.res.callChanges(o.m, call)
  if changed.len == 0: return
  var hit: seq[bool]
  for i, e in o.seen:
    hit.add i >= start and o.isLent(e) and overlap(changed, o.res.cellsRead(e))
  o.keepUpTo(hit.rfind(true), proc (i: int): bool = hit[i])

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

proc buildsOwned(o: Order, e: Expr): bool =
  ## Does `e` make a value of its own that someone must free?
  let c = if e.kind in {exkCall, exkList, exkFill, exkBinary, exkIfaceCall}: e
          else: o.res.call(e)
  c != nil and not o.res.isPlaceRead(e) and o.res.owning(o.m, o.res.typeFor(e))

proc shareArgs(o: Order, n: Expr) =
  ## The other arms' arguments made what the first arm's are now: each reads
  ## the locals bound for it. One arm runs, so each read is as final.
  let first = n.dispatchArms[0].call.args
  for arm in n.dispatchArms[1 .. ^1]:
    for i in 1 ..< first.len:
      arm.call.args[i] = o.res.freshCopy(first[i])
      var final: seq[bool]
      for x in first[i].nodes: final.add o.res.isLastUse(x)
      var at = 0
      for x in arm.call.args[i].nodes:
        if final[at]: o.res.markLastUseId(x.id)
        markBuilt(x)
        inc at

proc keepArgs(o: var Order, n: Expr, start: int) =
  ## An interface call `n` runs one of its arms, so nothing inside an arm can
  ## be named ahead of it. Its arguments are the same in each: one lent from a
  ## slab's cell that an arm may change is taken before the call, and so is one
  ## the call must free.
  var changed: HashSet[CellKey]
  for arm in n.dispatchArms: changed.incl o.res.callChanges(o.m, arm.call)
  var hit: seq[bool]
  for i, e in o.seen:
    hit.add i >= start and
      (o.isLent(e) and overlap(changed, o.res.cellsRead(e)) or o.buildsOwned(e))
  o.keepUpTo(hit.rfind(true), proc (i: int): bool = hit[i])

proc scan(o: var Order, n: Expr)

proc scanDispatch(o: var Order, n: Expr) =
  ## An interface call: its receiver, its arguments, then one arm.
  let start = o.seen.len
  o.scan(n.dispatchRecv)
  if n.dispatchArms.len == 0: return
  let call = n.dispatchArms[0].call
  for i in 1 ..< call.args.len:
    let arg = call.args[i]
    let at = o.seen.len
    o.scan(arg)
    if arg.kind in {exkStruct, exkList} and o.res.typeFor(arg) != nil:
      o.seen.setLen(at)       # a parameter's literal has a type: one operand
      o.seen.add arg
  o.keepArgs(n, start)
  o.keepBefore(n, start)
  o.shareArgs(n)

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
  elif n.kind == exkIfaceCall: o.scanDispatch(n)
  elif not o.res.isPlaceRead(n):
    for (c, u) in o.res.uses(n):
      if c == nil or u in InPlace: continue
      if n.kind == exkCall and (c == n.callee or o.changedInPlace(n, c)): continue
      o.scan(c)
    if n.kind == exkCall:
      o.keepLent(n, start)
      o.keepBefore(n, start)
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

proc storedSlot(s: Expr): (Expr, ptr Expr) =
  ## The place statement `s` stores into, and the value it stores there.
  case s.kind
  of exkAssign:
    if not s.isDecl: result = (s.target, addr s.assignVal)
  of exkBracketAssign: result = (s.brTarget, addr s.brValue)
  of exkAppend: result = (s.appendTarget, addr s.appendValue)
  else: discard

proc valueFirst(o: var Order, s: Expr) =
  ## `r.n = {k: 1} grow`: a backend finds `r`'s cell, then runs the call, which
  ## may move or replace what it found, and the store is lost. So a value that
  ## changes the place it goes to is computed ahead.
  let (place, value) = s.storedSlot
  if place == nil or value[] == nil or o.res.typeFor(value[]) == nil: return
  if overlap(o.res.changedBy(o.m, value[]), o.res.cellKeys(place)):
    o.ahead.add o.res.bindHere(value[])

proc heldAhead*(res: Resolution, m: Module, s: Expr): seq[Expr] =
  ## The bindings statement `s` needs before it, for its reads to be the
  ## values they had when they were reached.
  var o = Order(res: res, m: m)
  o.scan(s.valueOf)
  o.valueFirst(s)
  o.ahead

proc holdInConditions*(res: Resolution, m: Module, body: Expr) =
  ## The conditions nothing can stand ahead of: a `while`'s and an `elif`'s.
  for n in body.nodes:
    var o = Order(res: res, m: m, fixed: true)
    if n.kind == exkWhile: o.scan(n.whileCond)
    elif n.kind == exkIf and n.elseBranch != nil and n.elseBranch.kind == exkIf:
      o.scan(n.elseBranch.cond)
