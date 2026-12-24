# compiler/variant_is.nim
#
# `x is Name` ON A VALUE (ruled 2026-12-24): does the sum `x` hold `Name`?
#
# It is a match with two arms, so the checker replaces it by one before it types
# anything under it, and every rule about an arm is the rule here too:
#
#   if s is Circle: A        ->   match s:
#   else: B                         Circle: A
#                                   _: B
#
#   let round = s is Circle  ->   match s: Circle: true, _: false
#
# On a `T?`, `T!` or `T?!` it asks what `.ok` asks, so it becomes that field.
# `inverter is Armed` on a part of the system is another question, asked of the
# hardware at run time, and stays an `exkStateIs`.
import ast, ast_query
from typecheck_util import isWrapper

proc isTestIn*(cond: Expr): tuple[test: Expr, holds: bool] =
  ## The `is` that is the whole of `cond`, and whether it holds where `cond`
  ## does (`not` turns it round). Nil when there is none, or more beside it.
  if cond == nil: return
  if cond.kind == exkIs: return (cond, true)
  if cond.kind == exkUnary and cond.unaryOp == uoNot:
    result = isTestIn(cond.operand)
    result.holds = not result.holds

proc arm(sp: Span, name: string, body: Expr): MatchArm =
  let p = if name == "": Pattern(span: sp, kind: pkWild)
          else: Pattern(span: sp, kind: pkVar, name: name)
  MatchArm(span: sp, pattern: p, body: body)

proc matchFor(test: Expr, sp: Span, yes, no: Expr): Expr =
  Expr(span: sp, kind: exkMatch, subject: test.isOf,
       arms: @[arm(test.span, test.isName, yes), arm(test.span, "", no)])

proc become(e, other: Expr) =
  ## `e` is now `other`, and keeps the identity others know it by.
  other.id = e.id
  e[] = other[]

proc ifAsMatch*(e, test: Expr, holds: bool) =
  ## The `if` whose condition is `test` alone, as the match it stands for.
  # Written in blocks it is a statement, and so is every arm, an `elif` too.
  let statement = hasBlockBranch(e)
  proc arm(b: Expr): Expr =
    if b == nil: Expr(span: e.span, kind: exkDiscard)
    elif statement and b.kind != exkBlock: Expr(span: b.span, kind: exkBlock, stmts: @[b])
    else: b
  let (yes, no) = (arm(e.thenBranch), arm(e.elseBranch))
  e.become(if holds: matchFor(test, e.span, yes, no) else: matchFor(test, e.span, no, yes))

proc isAsMatch*(test: Expr) =
  ## `x is Name` where a bool is wanted.
  proc truth(value: string): Expr =
    Expr(span: test.span, kind: exkLit, litKind: lkBool, litValue: value)
  test.become matchFor(test, test.span, truth("true"), truth("false"))

proc isAsField*(test: Expr, asked: StatusCase, of0: set[StatusCase]) =
  ## `r is ok` as `r.ok`; with one other case, that one is `not r.ok`.
  proc field(name: string): Expr =
    Expr(span: test.span, kind: exkField, receiver: test.isOf, fieldName: name)
  if asked != scOk and card(of0) == 2:
    test.become Expr(span: test.span, kind: exkUnary, unaryOp: uoNot, operand: field("ok"))
  else: test.become field(fieldOf(asked))
