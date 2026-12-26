# A NAME THAT IS A CALL BECOMES ONE.
#
#   let r = {n: 4} fetch       an exkCall
#   let r = fetch              a bare name the checker stamped with its call
#   rest                       ...as a statement, or anywhere in one
#   n.half                     ...or a field read that is a fn's call
#
# Whatever looks for the places that may wait (the frame planner, the stage
# splitter, each backend's awaits) works on call nodes. The other spellings had
# none: a bound task was started like one nobody waits for and did not build
# (#344), and a fn that waits ran on the frame's own stack and stopped the
# program (#347). Here each gets the call it stands for, once, right after the
# check and before anything reads the program.
#
# A bare task that is NOT bound stays a name: it is started, not awaited.

import ast, ast_ops, ast_query, resolution

proc fnCall(res: Resolution, m: Module, e: Expr): Expr =
  ## The call of a fn that may wait, which the name or field read `e`
  ## stands for.
  if e == nil or e.kind notin {exkVar, exkField} or not res.hasCall(e): return nil
  let call = res.call(e)
  let d = calleeDecl(res, m, call)
  if d == nil or d.kind != dkFn or d.isExtern or
     not hasIo(d.fnEffects): return nil
  res.resolveTo(call, d)       # the call of a field read has neither yet
  res.setType(call, res.typeFor(e))
  call

proc awaited(res: Resolution, m: Module, n: Expr): Expr =
  ## The call of the task whose bare name the binding `n` waits for.
  if n.kind != exkAssign or n.assignVal == nil or n.assignVal.kind == exkCall or
     not res.hasCall(n.assignVal): return nil
  let call = res.call(n.assignVal)
  if taskCallee(res, m, call) != nil: call else: nil

proc put(slot: var Expr, call: Expr) =
  if call == nil: return
  fillIdsIn(call)              # what the checker built has none below its head
  slot = call

proc callIn(res: Resolution, m: Module, e: var Expr) =
  if e == nil: return
  e.put res.fnCall(m, e)
  if e.kind == exkAssign: e.assignVal.put res.awaited(m, e)
  for slot in e.childSlots: res.callIn(m, slot)

proc callBareNames*(res: Resolution, m: Module) =
  for body in m.bodySlots: res.callIn(m, body)
