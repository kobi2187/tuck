# compiler/taken.nim — what `takeOut` gives, followed until it is put somewhere
# (TK-TR06, spec 4.4d; ruled 2026-12-23)
#
#   let @s = {items: self.waiting, index: i} takeOut
#   if s.ok:
#     self.active = {items: self.active, value: @s.value} push
#
# `@` marks the thing itself on the move; the name without it only looks. So:
#   - what `takeOut` gives is bound with `@`, and `@` binds nothing else;
#   - `@s` hands the whole of it over, once;
#   - on every path where there is something in it (`s.ok`), it is handed over
#     or `discard`ed.
#
# This asks about NAMES, one body at a time, for any element type. Whether a
# plain `s` was stored where a state is kept is `state_owner`'s question: only
# a type with `transitions:` may not be copied.
import std/[tables, strutils]
import ast, ast_ops, ast_query, resolution, diagnostics, flow_walk, typecheck_util, state_trace, semantics

type
  Where = enum
    inHand
    handedOver
    nothing      ## the place was empty: `s.ok` is false here

  Env = object
    dead: bool
    names: Table[string, set[Where]]    ## on some path it is ...

  Walk = object
    res: Resolution
    m: Module
    fs: FlowState[Env]
    sites: Table[string, Span]          ## where each was taken out

proc isDead(s: Env): bool = s.dead
proc deadOf(t: typedesc[Env]): Env = Env(dead: true)
proc sameAs(a, b: Env): bool = a == b

proc join(a, b: Env): Env =
  if a.dead: return b
  if b.dead: return a
  result = a
  for name, w in b.names:
    result.names[name] = result.names.getOrDefault(name) + w

# the walk's hooks (flow_walk.nim), declared before any `w.flow` instantiates it
proc step(w: var Walk, e: Expr, s: Env, handled: var bool): Env
proc atExit(w: var Walk, s: Env, line: int)
proc narrowIf(w: var Walk, cond: Expr, s: Env): (Env, Env)

proc takes(w: Walk, e: Expr): bool =
  ## Is `e` a call of `takeOut`, whichever way it is written?
  if e == nil or e.kind notin {exkCall, exkField, exkVar}: return false
  let call = if e.kind != exkCall and w.res.hasCall(e): w.res.call(e) else: e
  isTakeOut(w.res.calleeDecl(w.m, call))

proc failLost(w: Walk, s: Env) =
  ## Something still in hand, where its name ends.
  for name, where in s.names:
    if inHand notin where: continue
    let some = if handedOver in where: ", on one of the ways through," else: ""
    fail(dcTrTaken, "You took `" & name & "` out" & some & " and never put it " &
         "anywhere, so it would be lost. Fix: store `@" & name & "`, or write `discard @" &
         name & "` to let it go", w.sites[name])

proc atExit(w: var Walk, s: Env, line: int) = w.failLost(s)

proc whenEmpty(cond: Expr): (string, bool) =
  ## `s.ok` or `not s.ok`: the name, and whether it holds something then.
  if cond == nil: return
  if cond.kind == exkUnary and cond.unaryOp == uoNot:
    let (name, there) = cond.operand.whenEmpty
    return (name, not there)
  if cond.kind == exkField and cond.fieldName == "ok" and cond.receiver.kind == exkVar:
    return (cond.receiver.name, true)

proc narrowIf(w: var Walk, cond: Expr, s: Env): (Env, Env) =
  result = (s, s)
  let (name, there) = cond.whenEmpty
  if s.names.getOrDefault(name) != {inHand}: return
  if there: result[1].names[name] = {nothing}
  else: result[0].names[name] = {nothing}

proc declare(w: var Walk, e: Expr, s: var Env) =
  let name = e.target.name
  let taken = w.takes(e.assignVal)
  if taken and not e.takes:
    fail(dcTrTaken, "This takes `" & name & "` out of its list, so mark it: `" &
         (if e.isMutable: "var" else: "let") & " @" & name & " = ...`", e.span)
  if e.takes and not taken:
    fail(dcTrTaken, "`@" & name & "` is for what `takeOut` gives. Write `" & name & "`", e.span)
  if inHand in s.names.getOrDefault(name): w.failLost(s)
  s.names.del name
  if taken:
    s.names[name] = {inHand}
    w.sites[name] = e.span

proc handOver(w: Walk, e: Expr, s: var Env) =
  if e.name notin s.names:
    fail(dcTrTaken, "`" & e.name & "` was not taken out of a list here, so there " &
         "is nothing to hand over. Write `" & e.name & "`", e.span)
  if s.names[e.name] == {nothing}:
    fail(dcTrTaken, "Here `" & e.name & "` is `none`: there is nothing to hand over", e.span)
  if handedOver in s.names[e.name]:
    fail(dcTrTaken, "`@" & e.name & "` was already handed over" &
         (if inHand in s.names[e.name]: ", on one of the ways to here" else: "") &
         ". It is in one place. To look at it, write `" & e.name & "`", e.span)
  s.names[e.name] = {handedOver}

proc step(w: var Walk, e: Expr, s: Env, handled: var bool): Env =
  result = s
  case e.kind
  of exkAssign:
    if not e.isDecl or e.target.kind != exkVar: return
    handled = true
    result = w.flow(e.assignVal, s)
    if not result.dead: w.declare(e, result)
  of exkVar:
    if not e.handsOver: return
    handled = true
    w.handOver(e, result)
  of exkRaise:
    handled = true
    result = w.flowChildren(e, s)
    if not result.dead: w.failLost(result)
  else: discard      # not a gap: nothing else declares or hands over

# --- where each may be written ----------------------------------------------

proc isMarked(e: Expr): bool = e != nil and e.kind == exkVar and e.handsOver

proc isWhole(e: Expr): bool =
  ## `@s.value`: all of what is in `@s`.
  e.kind == exkField and e.fieldName == "value" and e.receiver.isMarked and e.dotArg == nil

proc failIfOnlyLooks(e: Expr) =
  if e == nil: return
  let e = if e.isWhole: e.receiver else: e
  if e.isMarked:
    fail(dcTrTaken, "`@" & e.name & "` hands the whole of `" & e.name & "` over. To " &
         "look at it, or at a part of it, write `" & e.name & "`", e.span)

proc failUnbound(w: Walk, e: Expr) =
  if w.takes(e):
    fail(dcTrTaken, "What `takeOut` gives needs a name: `let @s = ... takeOut`, " &
         "then store `@s`", e.span)

proc checkPlace(w: Walk, n: Expr, tails: seq[Expr]) =
  ## `@s` is written where a value is given away, `takeOut` where it is bound.
  case n.kind
  of exkStruct, exkReturn, exkList, exkVar: discard
  of exkDiscard: return
  of exkAssign:
    let v = if n.assignVal != nil and n.assignVal.isWhole: n.assignVal.receiver
            else: n.assignVal
    if n.isDecl and v.isMarked:
      fail(dcTrTaken, "`@" & v.name & "` is in your hand already. Store " &
           "it, or write `" & v.name & "` for a copy to look at", n.span)
    if n.isDecl: return
    failIfOnlyLooks(n.target)
  of exkBracketAssign, exkSend, exkSlabOp, exkPoolOp, exkCall: discard
  of exkBlock:
    for st in n.stmts:
      if st notin tails: failIfOnlyLooks(st)
  of exkField:
    if not n.isWhole: failIfOnlyLooks(n.receiver)
  else:              # not a gap: every other node only looks at its parts
    for c in n.children: failIfOnlyLooks(c)
  for c in n.children: w.failUnbound(c)

proc boundNames(n: Expr): seq[string] =
  ## The names a loop or a `match` gives to what it goes over.
  if n.kind == exkFor and n.iter != nil and n.iter.kind in {pkVar, pkBind}:
    result.add n.iter.name
  elif n.kind == exkMatch:
    for a in n.arms:
      if a.pattern != nil and a.pattern.kind in {pkVar, pkBind}: result.add a.pattern.name

proc usesTakeOut(w: Walk, body: Expr): bool =
  for n in body.nodes:
    if n.isMarked or n.kind == exkAssign and n.takes or w.takes(n): return true

proc checkBody(res: Resolution, m: Module, body: Expr) =
  var w = Walk(res: res, m: m)
  if not w.usesTakeOut(body): return
  var tails: seq[Expr]
  tails.addTails implicitTailValue(body)
  var marked: seq[string]
  for n in body.nodes:
    if n.kind == exkAssign and n.takes: marked.add n.target.name
    w.checkPlace(n, tails)
  for n in body.nodes:
    for name in n.boundNames:
      if name in marked:
        fail(dcTrTaken, "`" & name & "` is also the name of what was taken out. Give " &
             "this one another name", n.span)
  discard w.walkBody(body, Env())

proc checkTaken*(res: Resolution, mods: seq[(string, Module)]) =
  for (path, m) in mods:
    inModule(path):
      for d in m.allDecls:
        if d.isImportedCopy: continue
        for body in d.ownExprs:
          if body != nil: checkBody(res, m, body)
