# compiler/lowering_optional.nim
#
# A `?T` PLACE THAT IS GIVEN A PLAIN `T` (R8, ruled 2026-09-28).
#
#     actor Box:
#       last: int?              # no initialiser: starts absent
#       on put({v: int}):
#         last = v              # an int stored into an int?
#
# Every actor field has an initialiser or is `T?` (TK-TY35). Two things made
# the `T?` half of that rule unusable, on every backend:
#
# - a plain `T` assigned into a `?T` place was emitted bare, and each host
#   refused `int` where its result carrier was expected. A `return` has
#   always been wrapped (each backend's genReturn); an assignment never was.
#   It is now an exkWrapOk around the value.
# - a `T?` field with no initialiser started at the carrier's ZERO value,
#   and the status enum's first member is Ok, so it started present,
#   holding zero. It now starts as an exkAbsent.
#
# The checker already accepted both, and still decides what is legal; this
# only prints what it accepted.
import ast, ast_ops, ast_query
import resolution
from std/sequtils import anyIt

proc optOf(res: Resolution, t: Type, inner: Type, e: Expr,
           kind: ExprKind): Expr =
  ## A `?T` node of `kind` holding `e` (nil when absent), typed `t`.
  result = if kind == exkWrapOk:
             Expr(span: e.span, kind: exkWrapOk, optValue: e, optInner: inner)
           else:
             Expr(span: t.span, kind: exkAbsent, optInner: inner)
  discard res.typed(result, t)

proc wrapped(res: Resolution, place: Type, v: Expr): Expr

proc wrapTail(res: Resolution, place: Type, branch: var Expr) =
  ## One branch of a value-producing `if`/`match`: its value — the last
  ## statement of a block — wrapped where it is plain.
  if branch == nil: return
  if branch.kind == exkBlock and branch.stmts.len > 0:
    branch.stmts[^1] = res.wrapped(place, branch.stmts[^1])
  else:
    branch = res.wrapped(place, branch)

proc wrapped(res: Resolution, place: Type, v: Expr): Expr =
  ## `v` as the carrier that `place` holds: wrapped when it is a plain `T`,
  ## untouched when it is already a carrier (or its type is unknown).
  ##
  ## An `if` or `match` VALUE is wrapped branch by branch: wrapped whole,
  ## `if c: 5 else: none` put the `none` inside the wrap and no backend built
  ## it (audit Y13).
  if v == nil or v.kind == exkRaise or isErrorDotRef(v): return v
  if v.kind == exkIf:
    res.wrapTail(place, v.thenBranch)
    res.wrapTail(place, v.elseBranch)
    discard res.typed(v, place)
    return v
  if v.kind == exkMatch:
    for arm in v.arms.mitems: res.wrapTail(place, arm.body)
    discard res.typed(v, place)
    return v
  let vt = res.typeFor(v)
  if vt == nil or isWrappedType(vt) or v.kind in {exkWrapOk, exkAbsent}:
    return v
  res.optOf(place, place.args[0], v, exkWrapOk)

proc wrapIfPlain(res: Resolution, place: Type, v: Expr): Expr =
  ## `v` as the `?T` that `place` holds; `v` itself for any other place.
  if v == nil or not absenceIsDeclared(place): v else: res.wrapped(place, v)

proc givesCarrier(res: Resolution, v: Expr): bool =
  ## Is a branch of the value `v`, at any depth, a carrier already?
  if v == nil: return false
  case v.kind
  of exkIf: res.givesCarrier(v.thenBranch) or res.givesCarrier(v.elseBranch)
  of exkMatch: v.arms.anyIt(res.givesCarrier(it.body))
  of exkBlock: v.stmts.len > 0 and res.givesCarrier(v.stmts[^1])
  else: isWrappedType(res.typeFor(v))

proc lowerReturns(res: Resolution, d: Decl) =
  ## `return if c: none else: n` (#305): each backend wraps the value of a
  ## `return` whole, or passes a carrier on, so where one branch is a carrier
  ## the plain ones are wrapped here.
  if d.fnBody == nil or not isWrappedType(d.fnReturnType): return
  for n in nodes(d.fnBody):
    if n.kind == exkReturn and n.returnVal != nil and
       n.returnVal.kind in {exkIf, exkMatch} and res.givesCarrier(n.returnVal):
      n.returnVal = res.wrapped(d.fnReturnType, n.returnVal)

proc lowerAssigns(res: Resolution, body: Expr) =
  ## Every assignment in `body` whose target is a `?T` place, a binding
  ## whose stated type is one included (`let x: int? = v`).
  for n in nodes(body):
    if n.kind == exkAssign and n.target != nil:
      let place = if n.declType != nil: n.declType else: res.typeFor(n.target)
      n.assignVal = res.wrapIfPlain(place, n.assignVal)

proc lowerElementWrites(res: Resolution, body: Expr) =
  ## `xs[i] = v` into a `Seq[T?]`: `v` is wrapped in the node and in the
  ## `setAt` call the checker stamped on it, which is what is printed.
  for n in nodes(body):
    if n.kind != exkBracketAssign: continue
    let old = n.brValue
    n.brValue = res.wrapIfPlain(seqElem(res.typeFor(n.brTarget.brReceiver)), old)
    if n.brValue == old or not res.hasCall(n): continue
    for a in res.call(n).args.mitems:
      if a == old: a = n.brValue
      elif a.kind == exkStruct:
        for f in a.fields.mitems:
          if f.value == old: f.value = n.brValue

proc lowerMarkedValues(res: Resolution, body: Expr) =
  ## Every payload field, construction field, list item and positional argument the
  ## checker accepted as a plain `T` into a `?T` place (optWraps). A method
  ## call's arguments are those of the call the checker stamped on it, which
  ## is what is printed (A385).
  for n in nodes(body):
    if res.hasCall(n) and res.call(n).kind == exkCall:
      for a in res.call(n).args.mitems:
        a = res.wrapIfPlain(res.optWrapOf(a), a)
    if n.kind == exkStruct:
      for f in n.fields.mitems:
        f.value = res.wrapIfPlain(res.optWrapOf(f.value), f.value)
    elif n.kind == exkList:
      for it in n.items.mitems: it = res.wrapIfPlain(res.optWrapOf(it), it)
    elif n.kind == exkCall:
      for a in n.args.mitems:
        a = res.wrapIfPlain(res.optWrapOf(a), a)

proc lowerActorFields(res: Resolution, d: Decl) =
  ## A `T?` field starts absent, or holds its initialiser wrapped.
  for f in d.actorFields.mitems:
    if not absenceIsDeclared(f.typ): continue
    f.default = if f.default == nil: res.optOf(f.typ, f.typ.args[0], nil, exkAbsent)
                else: res.wrapIfPlain(f.typ, f.default)

proc lowerOptionals*(res: Resolution, m: Module) =
  ## Every body and actor field of this backend's copy of the module.
  for body in m.bodies:
    res.lowerAssigns(body)
    res.lowerElementWrites(body)
    res.lowerMarkedValues(body)
  for d in m.allFnsAndTasks:
    if d != nil: res.lowerReturns(d)
  for d in m.allDecls:
    if d.kind == dkActor: res.lowerActorFields(d)
