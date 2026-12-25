# compiler/fill_last.nim
#
# THE ELEMENT A LOOP PUSHED LAST, KEPT IN A LOCAL.
#
#   var cur: Seq[int] = [i]
#   for j in 1 ..< n:
#     cur = {items: cur, value: f(cur[j - 1])} push
#
# A row of a table, a running sum: each turn reads what the turn before it
# stored. Through memory that read waits for the store, every turn, and the
# turns then run one after another at that pace: levenshtein took 2.7 times
# as long as C with every check already gone, where C compilers keep the value
# in a register. They cannot here, since only the loop's shape says that
# `cur[j - 1]` is the last element. So the tree says it:
#
#   var last = cur[0]
#   for j in 1 ..< n:
#     last = f(last)
#     cur = {items: cur, value: last} push
#
# WHAT QUALIFIES, all of it read off the tree:
#   - a target of a counted fill (`append_fill`: pushed exactly once a turn, no
#     early exit, otherwise only indexed) whose elements own nothing;
#   - whose length before the loop is in the text: declared as a list of `k`
#     values in the loop's own block, and since then only pushed to there;
#   - a loop `lo ..< hi` with `lo` a number. At turn `v` the last element is
#     then `v + (k - lo - 1)`, and that index, read before the turn's push, is
#     what the local stands for;
#   - and nothing in the loop writes an element of it or lends it to be written.
# Anything else is read from the Seq as written. No check is lost: the index
# is in range by the same count.
import options, sets, strutils
import ast, ast_ops, ast_query
import resolution
import ownership_rules, ownership_elab
from twin_calls import markBuilt
from ssa_ir import rootOf

proc mentions(e: Expr, name: string): bool =
  for n in e.nodes:
    if n.kind == exkVar and n.name == name: return true

proc number(e: Expr): Option[int] =
  if e == nil or e.kind != exkLit or e.litKind != lkInt or e.litValue.len > 9: return
  try: result = some(parseInt(e.litValue.replace("_", "")))
  except ValueError: discard

proc built(e: Expr): Expr =
  ## A statement made here, known to the passes that ask about each one.
  fillIdsIn(e)
  markBuilt(e)
  e

proc pushesTo(s: Expr, name: string): bool =
  s != nil and s.kind == exkAppend and s.appendTarget.kind == exkVar and
    s.appendTarget.name == name

proc lengthBefore(stmts: seq[Expr], at: int, name: string): int =
  ## How many elements `name` has when `stmts[at]` starts, or 0 when the
  ## statements above it do not say.
  var pushed = 0
  for i in countdown(at - 1, 0):
    let s = stmts[i]
    if s == nil or not s.mentions(name): continue
    if s.pushesTo(name) and s.appendsElement and not s.appendValue.mentions(name):
      inc pushed
    elif s.kind == exkAssign and s.isDecl and s.target.kind == exkVar and
         s.target.name == name and s.assignVal != nil and s.assignVal.kind == exkList:
      return s.assignVal.items.len + pushed
    else: return 0

proc startOf(loop: Expr): Option[int] =
  ## The number a plain `for v in lo ..< hi` starts at.
  let r = loop.iterable
  if r == nil or r.kind != exkBinary or r.binOp notin {boRangeExcl, boRangeIncl} or
     loop.iter == nil or loop.iter.kind != pkVar: return
  number(r.left)

proc shadowed(body: Expr, v: string): bool =
  ## Is the loop's name also another local's, or a nested loop's?
  for n in body.nodes:
    if n.kind == exkFor and n.iter != nil and (n.iter.kind != pkVar or n.iter.name == v):
      return true
    if n.kind == exkAssign and n.target != nil and rootOf(pathOf(n.target)) == v:
      return true

proc onlyRead(res: Resolution, body, target: Expr): bool =
  ## Nothing in the loop writes an element of `target`, or lends one to be
  ## written; its one push, which is `target` itself, does not.
  let name = target.name
  for n in body.nodes:
    case n.kind
    of exkAssign:
      if n.target != nil and n.target.mentions(name): return false
    of exkBracketAssign:
      if n.brTarget != nil and n.brTarget.mentions(name): return false
    else: discard
  for pu in res.placeUsesUnder(body, uNone):
    if rootOf(pu.path) == name and pu.read.id != target.id and
       pu.use in {uSink, uMutBorrow, uDrop}: return false
  true

proc isLast(e: Expr, name, v: string, offset: int): bool =
  ## `name[v + offset]`, as written: `v`, `v - 1`, `v + 2`.
  if e.kind != exkBracket or e.brArgs.len != 1 or e.brReceiver == nil or
     e.brReceiver.kind != exkVar or e.brReceiver.name != name: return false
  let i = e.brArgs[0]
  if i.kind == exkVar: return i.name == v and offset == 0
  if i.kind != exkBinary or i.binOp notin {boAdd, boSub} or
     i.left.kind != exkVar or i.left.name != v: return false
  let c = number(i.right)
  c.isSome and (if i.binOp == boAdd: c.get else: -c.get) == offset

type Carry = object
  res: Resolution
  name, v, local: string   ## the Seq, the loop's name, the new local
  offset: int              ## the last element is `name[v + offset]`
  elem: Type
  read: Expr               ## one of the reads it stands for, nil: none

proc last(c: Carry, at: Expr): Expr =
  c.res.typed(Expr(span: at.span, kind: exkVar, name: c.local), c.elem)

proc readAt(c: Carry, index: int): Expr =
  ## `name[index]`: the read that was replaced, with a number for its index
  ## and a call of its own (the checker's, which a copy shares).
  result = c.res.freshCopy(c.read)
  let at = result.brArgs[0]
  result.brArgs[0] = c.res.typed(Expr(span: at.span, kind: exkLit, litKind: lkInt,
                                      litValue: $index), c.res.typeFor(at))
  c.res.setCall(result, c.res.freshCopy(c.res.call(c.read)))
  c.res.shareElementCall(result)

proc replaceReads(c: var Carry, slot: var Expr) =
  if slot == nil: return
  if slot.isLast(c.name, c.v, c.offset):
    c.read = slot
    slot = c.last(slot)
  else:
    for s in slot.childSlots: c.replaceReads(s)

proc carry(c: var Carry, loop: Expr, first: int): Expr =
  ## Rewrites the loop's body; the local's declaration, or nil when no turn
  ## reads the last element.
  var push = 0
  while not loop.body.stmts[push].pushesTo(c.name): inc push
  for i in 0 ..< push: c.replaceReads(loop.body.stmts[i])
  let grown = loop.body.stmts[push]
  c.replaceReads(grown.appendValue)
  if c.read == nil: return nil
  let kept = built(Expr(span: grown.span, kind: exkAssign, target: c.last(grown),
                        assignVal: grown.appendValue))
  grown.appendValue = c.last(grown)
  loop.body.stmts.insert(kept, push)
  built Expr(span: loop.span, kind: exkAssign, isDecl: true, isMutable: true,
             declType: c.elem, target: c.last(loop), assignVal: c.readAt(first))

proc carryLast(res: Resolution, m: Module, blk: Expr, counter: var int) =
  ## The loops of one block.
  var i = 0
  while i < blk.stmts.len:
    let loop = blk.stmts[i]
    if loop != nil and loop.kind == exkFor and loop.fillTargets.len > 0:
      let lo = startOf(loop)
      for t in loop.fillTargets:
        let elem = seqElem(res.typeFor(t))
        let n = blk.stmts.lengthBefore(i, t.name)
        if lo.isNone or n == 0 or elem == nil or res.owning(m, elem) or
           loop.body.shadowed(loop.iter.name) or
           not res.onlyRead(loop.body, t): continue
        var c = Carry(res: res, name: t.name, v: loop.iter.name, elem: elem,
                      local: "tuckLast" & $(counter + 1), offset: n - lo.get - 1)
        let decl = c.carry(loop, n - 1)
        if decl == nil: continue
        inc counter
        blk.stmts.insert(decl, i)
        inc i
    inc i

proc carryLastPushed*(res: Resolution, m: Module) =
  ## Run after the fills are marked and before the bounds guards, which then
  ## have one Seq fewer to ask about.
  var counter = 0
  for body in m.bodies:
    var blocks: seq[Expr]
    for n in body.nodes:
      if n.kind == exkBlock: blocks.add n
    for b in blocks: res.carryLast(m, b, counter)
