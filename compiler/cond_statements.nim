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
# An `if` or `match` used as a value is the same: what a branch builds on the
# way is never named, and a local one branch moves is emptied after either
# (#321). It becomes the statement, each branch storing its value:
#
#   let s = if c: k else: p + "." + k
#   var s = <empty>; if c: s = k; else: s = p + "." + k
#
# Only where the condition or a branch builds an owned value, or a branch is an
# `err X`, which gives no value but leaves the fn; every other prints as it was
# written. Run first of the ownership passes, on every body.

import ast, ast_ops, ast_query
import resolution
import ownership_rules, ownership_elab
import cell_changes, eval_order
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

proc isChoice(e: Expr): bool

proc givesOrLeaves(b: Expr): bool =
  ## A branch on one line that gives a value, or leaves the fn with `err X`.
  if b == nil or b.kind == exkBlock: return false
  b.kind == exkRaise or (if b.kind == exkIf: b.isChoice else: not b.isStatementBranch)

proc isChoice(e: Expr): bool =
  ## An `if` or a `match` used as a value, no arm of it a block.
  if e == nil: return false
  if e.kind == exkIf: return e.thenBranch.givesOrLeaves and e.elseBranch.givesOrLeaves
  if e.kind != exkMatch: return false
  for arm in e.arms:
    if arm.body == nil or arm.body.kind in {exkBlock, exkReturn}: return false
  true

proc choices(e: Expr): seq[Expr] =
  if e.kind == exkIf: return @[e.thenBranch, e.elseBranch]
  for arm in e.arms: result.add arm.body

proc needsStatement(res: Resolution, m: Module, e: Expr): bool =
  ## Does a branch of the value `e` build something to free, hand a local on, or
  ## leave the fn with `err X`, which is a statement on every backend?
  if not e.isChoice: return false
  for b in e.choices:
    if b.kind == exkRaise: return true
    if b.isChoice:
      if res.needsStatement(m, b): return true
    elif b.kind != exkLit and (res.owning(m, res.typeFor(b)) or res.builds(m, b)):
      return true

proc valueSet(s: Expr): Expr =
  ## The value an assignment stores or a `return` gives, or nil.
  if s.kind == exkAssign: s.assignVal elif s.kind == exkReturn: s.returnVal else: nil

proc storeInto(res: Resolution, s, v: Expr): Expr =
  ## A branch of `s`: the statement `s` is, of the value `v` alone.
  if v.kind == exkRaise: return res.blockOf(@[v])
  let one = if s.kind == exkReturn: Expr(span: v.span, kind: exkReturn, returnVal: v)
            else: Expr(span: v.span, kind: exkAssign, target: res.freshCopy(s.target),
                       assignVal: v)
  if s.kind == exkAssign: res.setType(one.target, res.typeFor(s.target))
  res.blockOf(@[res.made one])

proc asStatement(res: Resolution, m: Module, s: Expr): seq[Expr] =
  ## `s`, whose value is an `if` or `match` with an owned value in a branch,
  ## as the statement form; `s` itself otherwise.
  let v = s.valueSet
  if v == nil or not res.needsStatement(m, v) or
     s.kind == exkAssign and s.target.kind notin {exkVar, exkField}: return @[s]
  var form = Expr(span: v.span, kind: v.kind)
  if v.kind == exkIf:
    form.cond = v.cond
    form.thenBranch = res.storeInto(s, v.thenBranch)
    form.elseBranch = res.storeInto(s, v.elseBranch)
  else:
    form[] = v[]
    for arm in form.arms.mitems: arm.body = res.storeInto(s, arm.body)
  if s.kind == exkAssign and s.isDecl:
    let t = if s.declType != nil: s.declType
            elif res.typeFor(s.target) != nil: res.typeFor(s.target)
            else: res.typeFor(v)
    s.assignVal = res.made(Expr(span: v.span, kind: exkEmpty, emptyType: t), t)
    s.isMutable = true
    result.add s
  result.add res.made form

proc valueRoot(s: Expr): Expr =
  ## The expression statement `s` evaluates once, before any body of its own.
  case s.kind
  of exkIf: s.cond
  of exkMatch: s.subject
  of exkFor: s.iterable
  of exkWhile, exkBlock, exkSelect, exkDefer, exkCritical: nil
  else: s

proc holds(res: Resolution, outer, n: Expr): bool =
  for x in outer.printed(res):
    if x == n: return true

proc unseenEarly(res: Resolution, m: Module, n: Expr, around: seq[Expr]): bool =
  ## Can `n` be evaluated before the rest of its statement and nobody tell? It
  ## has no effect, nothing else in the statement but what takes it as an
  ## operand has one, and it is reached whatever a condition decides.
  if res.hasEffect(m, n): return false
  for x in around:
    if x == n or res.holds(n, x): continue
    if (if res.holds(x, n): x.conditional else: res.hasEffect(m, x)): return false
  true

proc choicesAhead(res: Resolution, m: Module, s: Expr): seq[Expr] =
  ## An `if` or `match` value deeper in `s` (`{s: if c: k else: a + b} size`),
  ## bound ahead of it, where it can become a statement.
  let root = s.valueRoot
  if root == nil: return
  var found, around: seq[Expr]
  for n in root.printed(res):
    if n != root and n != s.valueSet and res.needsStatement(m, n): found.add n
  if found.len == 0: return
  for n in root.printed(res):
    if n.conditional or res.hasEffect(m, n): around.add n
  for n in found:
    if res.unseenEarly(m, n, around): result.add res.bindHere(n)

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
        for c in res.choicesAhead(m, s): stmts.add res.asStatement(m, c)
        stmts.add res.asStatement(m, s)
      b.stmts = stmts
