# A CONDITION THAT BUILDS A TEXT BECOMES STATEMENTS (#275).
#
#   for {n: i} mk != "abc": ...       elif {n: i} mk == "x": ...
#   if ready and {n: i} mk == "y": ...
#
# The ownership rules free a temporary by naming it in a statement of its own
# ahead of the one that uses it. These three positions have no such place: the
# value is built once per turn, or on some paths only, so it was never named
# and never freed. Each is rewritten to the statements it stands for, which
# have one:
#
#   loop: if not (cond): break; ...
#   else: if cond: ...
#   var t = ready; if t: t = {n: i} mk == "y"; if t: ...
#
# Only where the condition builds an owned value; every other prints as it was
# written. Run first of the ownership passes, on every body.

import ast, ast_ops, ast_query
import resolution
import ownership_rules, ownership_elab
import cell_changes
from twin_calls import markBuilt

var condCount: int
  ## Numbers the flags this pass makes, unique in a build.

proc builds(res: Resolution, m: Module, e: Expr): bool =
  ## Does evaluating `e` build a value that must be freed, or need a value
  ## from a slab's cell taken before a call (cell_changes)?
  if e == nil: return false
  if res.lendsChanging(m, e): return true
  for n in e.printed(res):
    if n.kind == exkCall and res.writesSelf(memberCallDecl(res, m, n)) and
       res.movesUnder(m, n, res.receiverOf(n)): return true
    if n.kind in {exkCall, exkIfaceCall, exkList, exkFill, exkBinary} and
       res.owning(m, res.typeFor(n)) and not res.readsElement(m, n):
      return true

proc made(res: Resolution, e: Expr, t: Type = nil): Expr =
  result = if t == nil: e else: res.typed(e, t)
  fillIdsIn(result)
  markBuilt(result)

proc boolType(sp: Span): Type = Type(span: sp, kind: tkNamed, name: "bool")

proc blockOf(res: Resolution, stmts: seq[Expr]): Expr =
  res.made Expr(span: stmts[0].span, kind: exkBlock, stmts: stmts)

proc rootSlot(s: Expr): ptr Expr =
  ## The value statement `s` starts from, past any `not` and into the condition
  ## of an `if` used as a value.
  case s.kind
  of exkIf: result = addr s.cond
  of exkAssign: result = addr s.assignVal
  of exkReturn: result = addr s.returnVal
  else: return nil
  while result[] != nil:
    if result[].kind == exkUnary and result[].unaryOp == uoNot:
      result = addr result[].operand
    elif result[].kind == exkIf: result = addr result[].cond
    else: break

proc choosesFirst(s: Expr): bool =
  ## Does `s` start with the condition of an `if` used as a value?
  s.kind == exkAssign and s.assignVal != nil and s.assignVal.kind == exkIf or
    s.kind == exkReturn and s.returnVal != nil and s.returnVal.kind == exkIf

proc flagged(res: Resolution, m: Module, s: Expr): seq[Expr] =
  ## `a and b` at the root of `s`, `b` building a text: the flag that stands
  ## for it, set in the statements returned.
  let slot = s.rootSlot
  if slot == nil or slot[] == nil: return
  let e = slot[]
  if not res.builds(m, e): return
  let joined = e.kind == exkBinary and e.binOp in {boAnd, boOr}
  if not joined and not s.choosesFirst: return
  inc condCount
  let name = "tuckOwnCond" & $condCount
  let t = boolType(e.span)
  proc flag(): Expr = res.made(Expr(span: e.span, kind: exkVar, name: name), t)
  if not joined:
    slot[] = flag()
    return @[res.made Expr(span: e.span, kind: exkAssign, target: flag(),
                           assignVal: e, isDecl: true)]
  let first = res.made Expr(span: e.span, kind: exkAssign, target: flag(),
                            assignVal: e.left, isDecl: true, isMutable: true)
  let again = res.made Expr(span: e.span, kind: exkAssign, target: flag(),
                            assignVal: e.right)
  let goesOn = if e.binOp == boAnd: flag()
               else: res.made(Expr(span: e.span, kind: exkUnary, unaryOp: uoNot,
                                   operand: flag()), t)
  slot[] = flag()
  # The left may be an `and` itself, and so may the right.
  result = res.flagged(m, first) & @[first]
  result.add res.made Expr(span: e.span, kind: exkIf, cond: goesOn,
    thenBranch: res.blockOf(res.flagged(m, again) & @[again]))

proc splitLoop(res: Resolution, m: Module, loop: Expr) =
  ## The condition of a `for <cond>:` becomes the body's first statement.
  let c = loop.whileCond
  if not res.builds(m, c): return
  let leave = res.made Expr(span: c.span, kind: exkIf,
    cond: res.made(Expr(span: c.span, kind: exkUnary, unaryOp: uoNot,
                        operand: c), boolType(c.span)),
    thenBranch: res.blockOf(@[res.made Expr(span: c.span, kind: exkBreak)]))
  loop.whileCond = nil
  if loop.whileBody != nil and loop.whileBody.kind == exkBlock:
    loop.whileBody.stmts.insert(leave, 0)
  else: loop.whileBody = res.blockOf(@[leave, loop.whileBody])

proc splitElifs(res: Resolution, m: Module, s: Expr) =
  ## `elif` as the `else:` with an `if` in it that it is.
  var at = s
  while at.elseBranch != nil and at.elseBranch.kind == exkIf:
    let next = at.elseBranch
    if res.builds(m, next.cond): at.elseBranch = res.blockOf(@[next])
    at = next

proc splitUnder(res: Resolution, m: Module, e: Expr, isStatement: bool) =
  ## Every `elif` chain and loop under `e`. An `if` whose value is used stays
  ## an expression, and so do its branches: `isStatement` says `e` is not one.
  if e == nil: return
  case e.kind
  of exkBlock:
    for i, s in e.stmts:     # the last one may be the block's value
      res.splitUnder(m, s, isStatement or i < e.stmts.high)
  of exkIf:
    if isStatement: res.splitElifs(m, e)
    res.splitUnder(m, e.cond, false)
    res.splitUnder(m, e.thenBranch, isStatement)
    res.splitUnder(m, e.elseBranch, isStatement)
  of exkMatch:
    for arm in e.arms: res.splitUnder(m, arm.body, isStatement)
  of exkFor: res.splitUnder(m, e.body, true)
  of exkWhile:
    res.splitLoop(m, e)
    res.splitUnder(m, e.whileBody, true)
  else:
    for c in e.children: res.splitUnder(m, c, false)

proc splitConditions*(res: Resolution, m: Module) =
  ## Every condition that builds a value given a place to free it.
  for d in m.allFnsAndTasks:
    if d == nil or d.fnBody == nil: continue
    res.splitUnder(m, d.fnBody, true)
    for b in d.fnBody.nodes:
      if b.kind != exkBlock: continue
      var stmts: seq[Expr]
      for s in b.stmts:
        stmts.add res.flagged(m, s)
        stmts.add s
      b.stmts = stmts
