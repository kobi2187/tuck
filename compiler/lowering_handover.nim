# compiler/lowering_handover.nim
#
# HANDING OVER WHAT A FIELD HOLDS, LOWERED (spec 4.4d; ruled 2026-12-30).
#
# An actor's `?T` field of a value that is handed over gives it away with
# `@`, and `none` is left there:
#
#     let @old = @waiting
#
# becomes, before any backend sees it,
#
#     let tuckTaken1 = waiting
#     waiting = none
#     let @old = tuckTaken1
#
# so the four emitters print a read, a store and a name they already know.
# An object's `?T` field, `@self.conn` in its members, is lowered the same
# way: `self.conn` is read, and `none` stored in it.
# The checker (taken.nim) has made sure nothing reads the old value through
# the field again. Ownership is decided after lowering, so the read is the
# copy or the move it would be anywhere else.
import ast, ast_ops, ast_query
import resolution
from handover_types import isAbsentable, isHandover

var takenCounter = 0

proc fieldTaken(res: Resolution, m: Module, e: Expr): bool =
  ## `@conn`, where `conn` is the actor's `?T` field, or `@self.conn`, the
  ## object's.
  if e == nil: return false
  let t = res.typeFor(e)
  if not (t.isAbsentable and res.isHandover(m, t)): return false
  if e.kind == exkVar: return e.handsOver and res.isOwnerField(e)
  e.kind == exkField and e.dotArg == nil and e.receiver != nil and
    e.receiver.kind == exkVar and e.receiver.name == "self" and e.receiver.handsOver

proc unmarked(res: Resolution, e: Expr): Expr =
  ## A copy of `@conn` or `@self.conn`, written without the `@`.
  result = res.freshCopy(e)
  if result.kind == exkVar: result.handsOver = false
  else: result.receiver.handsOver = false

proc takeStmts(res: Resolution, e: Expr, pre: var seq[Expr]): Expr =
  ## `let tuckTakenN = conn` and `conn = none`, then a read of the temp in
  ## place of `@conn`.
  inc takenCounter
  let t = res.typeFor(e)
  let name = "tuckTaken" & $takenCounter
  let read = res.unmarked(e)
  pre.add Expr(span: e.span, kind: exkAssign, isDecl: true,
               target: res.typed(Expr(span: e.span, kind: exkVar, name: name), t),
               assignVal: read)
  let place = res.unmarked(e)
  pre.add Expr(span: e.span, kind: exkAssign, target: place,
               assignVal: res.typed(Expr(span: e.span, kind: exkAbsent,
                                         optInner: t.args[0]), t))
  res.typed(Expr(span: e.span, kind: exkVar, name: name), t)

proc replaceTaken(res: Resolution, m: Module, slot: var Expr, pre: var seq[Expr]) =
  ## Each `@field` in a statement, outside the blocks below it (each is
  ## lowered as a block of its own).
  if slot == nil: return
  if res.fieldTaken(m, slot):
    slot = res.takeStmts(slot, pre)
    return
  for c in slot.childSlots:
    if c != nil and c.kind != exkBlock: res.replaceTaken(m, c, pre)

proc lowerBlock(res: Resolution, m: Module, b: Expr) =
  var stmts: seq[Expr]
  for i in 0 ..< b.stmts.len:
    var pre: seq[Expr]
    res.replaceTaken(m, b.stmts[i], pre)
    stmts.add pre
    stmts.add b.stmts[i]
  b.stmts = stmts

proc lowerFieldHandovers*(res: Resolution, m: Module) =
  ## Every `@field` in the module's bodies.
  for body in m.bodies:
    var blocks: seq[Expr]
    for n in body.nodes:
      if n.kind == exkBlock: blocks.add n
    for b in blocks: res.lowerBlock(m, b)
