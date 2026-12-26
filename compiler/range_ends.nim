# compiler/range_ends.nim
#
# A COUNTED LOOP READS ITS RANGE ONCE. `for i in lo ..< hi:` runs over the range
# as it was when the loop began, whatever the body does to `hi`.
#
# The hosts disagree: D and C read both ends once; Odin works the end out again
# on every turn, calling whatever is in it; Nim reads a plain name again. A body
# that changed its bound ran a different number of times on each, and where a
# guard had proved the accesses in range (bounds_guard) the end grew past it.
#
# So an end the body could change, or that calls something, is bound to a name
# ahead of the loop, and every emitter prints the loop over the name:
#
#   let end = {n: 6} half
#   for j in 0 .. end: ...
#
# An end that is the same on every turn anyway (a number, a name or a length the
# body leaves alone, arithmetic on those) stays where it was written.
import ast, ast_ops
import resolution
import ownership_elab, bounds_guard, eval_order

proc writes(body: Expr, name: string): bool =
  ## Does the body store into `name`, or declare another of that name?
  for n in body.nodes:
    if n.kind == exkAssign and n.target != nil and n.target.rootName == name: return true

proc isSteady(res: Resolution, m: Module, memo: var ConsumeMemo,
              body, e: Expr): bool =
  ## Is `e` the same however often the loop asks?
  if e == nil: return true
  case e.kind
  of exkLit: true
  of exkVar:
    not res.isOwnerField(e) and not res.hasCall(e) and not body.writes(e.name)
  of exkField:
    let length = res.lengthRead(e)
    length != nil and not res.isOwnerField(length) and
      res.keepsLength(m, memo, body, length.name)
  of exkBinary:
    e.binOp in {boAdd, boSub, boMul} and res.isSteady(m, memo, body, e.left) and
      res.isSteady(m, memo, body, e.right)
  of exkCast: res.isSteady(m, memo, body, e.castOperand)
  else: false

proc boundAhead(res: Resolution, m: Module, memo: var ConsumeMemo, s: Expr): seq[Expr] =
  ## The bindings loop `s` needs ahead of it: its end, and its start too when
  ## that calls something, which then still comes first.
  if s.kind != exkFor or s.iterable == nil or s.iterable.kind != exkBinary or
     s.iterable.binOp notin {boRangeExcl, boRangeIncl}: return
  let range = s.iterable
  if res.isSteady(m, memo, s.body, range.right): return
  if not res.isSteady(m, memo, s.body, range.left):
    result.add res.bindHere(range.left, final = false)
  result.add res.bindHere(range.right, final = false)

proc bindRangeEnds*(res: Resolution, m: Module) =
  ## Run before anything reads a loop's range as a fact (append_fill,
  ## bounds_guard, arith_fits).
  var memo: ConsumeMemo
  for body in m.bodies:
    for b in body.nodes:
      if b.kind != exkBlock: continue
      var stmts: seq[Expr]
      for s in b.stmts:
        if s != nil: stmts.add res.boundAhead(m, memo, s)
        stmts.add s
      b.stmts = stmts
