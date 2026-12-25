# compiler/append_fill.nim
#
# A LOOP THAT FILLS A SEQ: reserve it once, then store (issue #210).
#
#   var out: Seq[u8] = []
#   for i in 0 ..< n:
#     out = {items: out, value: f(i)} push       # one push per iteration
#
# Every push asks "is there room?" and, when there is not, moves the block.
# This loop knows how many times it will ask: n. So it asks once, before the
# loop, and the pushes inside it store without asking. On D, where an append
# is a runtime call costing ~35 ns (reverse-complement, pidigits and fasta
# are 15x C there), it is the difference between a call and a store; on Nim
# it is the check and the reallocations.
#
# The program is unchanged and the author wrote nothing new. The decision
# is a property of the loop, read off the tree:
#
#   - a `for` over a range whose bounds are plain names, numbers and their
#     arithmetic: evaluating one twice (once to reserve, once to loop) does
#     nothing anyone can see
#   - a body that cannot leave early (no break, continue, return, raise):
#     every iteration reaches its push, so the room reserved is the room used
#   - a push at the top of the body's own statements (not inside an `if`),
#     to a local that is not declared in the body
#   - and the local used for nothing else in the body but its elements
#     (`row[j - 1]`, read or written: a push counts the length either way): not
#     passed on, not assigned, not pushed twice
#
# `fillTargets` on the loop names what to reserve; each qualifying push is
# marked `appendFilled`. Every emitter prints both; a backend whose append is
# already a plain store may print the mark as the push it always was.
import ast, ast_ops, ast_query
import resolution

proc simpleBound(res: Resolution, e: Expr): bool

proc lengthOfPlace(res: Resolution, e: Expr): bool =
  ## `xs.len`, resolved to the call it is: reading a length changes nothing,
  ## and it is by far the commonest bound (`for i in 0 ..< a.len`).
  let c = res.call(e)
  c != nil and c.kind == exkCall and c.callee != nil and
    c.callee.kind == exkVar and c.callee.name in ["len", "count"] and
    c.args.len == 1 and res.simpleBound(c.args[0])

proc simpleBound(res: Resolution, e: Expr): bool =
  ## Names, numbers and arithmetic: evaluating it twice changes nothing.
  if e == nil: return false
  case e.kind
  of exkLit: e.litKind == lkInt
  of exkVar: true
  of exkField:
    if res.hasCall(e): res.lengthOfPlace(e)
    else: e.dotArg == nil and e.receiver != nil and res.simpleBound(e.receiver)
  of exkBinary:
    e.binOp in {boAdd, boSub, boMul} and res.simpleBound(e.left) and
      res.simpleBound(e.right)
  else: false

proc countedRange(res: Resolution, loop: Expr): bool =
  ## `for i in lo ..< hi` / `lo .. hi`, with bounds that can be read twice.
  let r = loop.iterable
  r != nil and r.kind == exkBinary and r.binOp in {boRangeExcl, boRangeIncl} and
    res.simpleBound(r.left) and res.simpleBound(r.right)

proc iteratesSeq(res: Resolution, loop: Expr): bool =
  ## `for x in xs` over a Seq held in a local: the trip count is `xs.len`.
  let it = loop.iterable
  it != nil and it.kind == exkVar and loop.iter != nil and
    loop.iter.kind == pkVar and seqElem(res.typeFor(it)) != nil

proc leavesEarly(body: Expr): bool =
  for n in body.nodes:
    if n.kind in {exkBreak, exkContinue, exkReturn, exkRaise}: return true

proc mentions(body: Expr, name: string): int =
  for n in body.nodes:
    if n.kind == exkVar and n.name == name: inc result

proc elementUses(body: Expr, name: string): int =
  ## How often `name` is only the Seq of a `name[i]`.
  for n in body.nodes:
    if n.kind == exkBracket and n.brReceiver != nil and
       n.brReceiver.kind == exkVar and n.brReceiver.name == name: inc result

proc declaredIn(body: Expr, name: string): bool =
  for n in body.nodes:
    if n.kind == exkAssign and n.isDecl and n.target != nil and
       n.target.kind == exkVar and n.target.name == name: return true

proc fillable(res: Resolution, loop: Expr, body: Expr, push: Expr): bool =
  ## Is this top-level push the only thing the body does with its target,
  ## besides its elements?
  let t = push.appendTarget
  push.appendsElement and t != nil and t.kind == exkVar and
    not res.isOwnerField(t) and body.mentions(t.name) == 1 + body.elementUses(t.name) and
    not body.declaredIn(t.name) and
    (loop.iterable == nil or loop.iterable.kind != exkVar or
     loop.iterable.name != t.name)

proc markLoop(res: Resolution, loop: Expr) =
  if loop.body == nil or loop.body.kind != exkBlock or
     not (res.countedRange(loop) or res.iteratesSeq(loop)) or
     loop.body.leavesEarly: return
  for s in loop.body.stmts:
    if s != nil and s.kind == exkAppend and res.fillable(loop, loop.body, s):
      s.appendFilled = true
      loop.fillTargets.add s.appendTarget

proc markFills*(res: Resolution, m: Module) =
  ## Run after the appends are made (`materializeAppends`).
  for body in m.bodies:
    for n in body.nodes:
      if n.kind == exkFor: res.markLoop(n)
