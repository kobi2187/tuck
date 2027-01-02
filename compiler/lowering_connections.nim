# compiler/lowering_connections.nim
#
# RESOURCES AS CONNECTIONS, LOWERED (docs/design/2027-01-02-resources-as-
# connections.md §1, §6).
#
# Each holder that uses a resource (main, an actor, a task) is connected to
# it; `finish` ends the running holder's own connection and the last one out
# closes it. The runtime keeps the lists (tuck_holders, and each backend's
# resource table). The compiler marks only where that changes:
#
#     task serve({c: ConnHandle}) -> int:      task serve({c: ConnHandle}) -> int:
#       ...                              =>      <enter>
#                                                defer: <leave>
#                                                <claim c>
#                                                ...
#
#     let r = {c: h.value} serve           =>  <pass h.value, last>
#                                              let r = {c: h.value} serve
#
# A task is a holder of its own from its first statement to its end, however
# it ends: `<leave>` goes before every `return` and `err`, and at the end of a
# body that falls off it (Tuck has no other way out of a fn). Not a `defer`:
# a closing fn may wait, and a wait in a `defer` is not cut into stages yet
# (#216). A handle given to a task or an
# actor keeps its row open until the receiver claims it (the pass counts it),
# and given at the giver's last use, the giver's connection goes with it. An
# actor's handler claims what it receives; the actor is one lasting holder.
# A task returning a handle passes its connection with it, and whoever binds
# the task's result (`let h = {..} open`, or `return {..} open`) claims it.
#
# Only where the program declares resource kinds: elsewhere nothing changes.
import std/sets
import ast, ast_ops, ast_query, resolution
from handle_match import handleKindOf
from handover_types import isAbsentable

proc conn(op: ResConnOp, span: Span, kind = "", h: Expr = nil,
          optional = false, last = false): Expr =
  Expr(kind: exkResConn, span: span, connOp: op, connKind: kind, connHandle: h,
       connOptional: optional, connLast: last)

proc handleOf(t: Type): (string, bool) =
  ## The kind whose handle `t` is, and whether it is a `?H`; "" if neither.
  if t.isAbsentable: (handleKindOf(t.args[0]), true)
  else: (handleKindOf(t), false)

proc storedNames(body: Expr): HashSet[string] =
  ## The locals whose handle is copied somewhere else in this body: into a
  ## record, a list, another name or a result. Passing one of them is never
  ## the giver's last use of the handle, whatever liveness says of the name.
  ## A call's or a send's `{...}` is its arguments, not a copy.
  var payloads: HashSet[pointer]
  for n in body.nodes:
    if n.kind == exkCall:
      for a in n.args: payloads.incl cast[pointer](a)
    elif n.kind == exkSend: payloads.incl cast[pointer](n.sendPayload)
  proc note(s: var HashSet[string], v: Expr) =
    let b = if v != nil and v.kind == exkField and v.fieldName == "value": v.receiver else: v
    if b != nil and b.kind == exkVar: s.incl b.name
  for n in body.nodes:
    case n.kind
    of exkStruct:
      if cast[pointer](n) notin payloads:
        for f in n.fields: result.note(f.value)
    of exkList:
      for it in n.items: result.note(it)
    of exkAssign: result.note(n.assignVal)
    of exkReturn: result.note(n.returnVal)
    else: discard

proc givenValues(res: Resolution, m: Module, e: Expr): seq[Expr] =
  ## What a task call or a send gives its receiver: the payload's values.
  var payload: seq[Expr]
  case e.kind
  of exkSend:
    if e.sendPayload != nil: payload.add e.sendPayload
  of exkCall:
    let d = calleeDecl(res, m, e)
    if d == nil or d.kind != dkTask: return
    payload = e.args
  else: return
  for p in payload:
    if p.kind == exkStruct:
      for f in p.fields: result.add f.value
    else: result.add p

proc gives(e: Expr, found: var seq[Expr]) =
  ## The sends and calls in one statement, not looking inside its blocks:
  ## each of those is a statement list of its own.
  if e == nil: return
  if e.kind in {exkSend, exkCall}: found.add e
  for c in e.children:
    if c != nil and c.kind != exkBlock: gives(c, found)

proc passesFor(res: Resolution, m: Module, s: Expr, stored: HashSet[string]): seq[Expr] =
  ## The passes to print before statement `s`.
  var sites: seq[Expr]
  gives(s, sites)
  for site in sites:
    for v in res.givenValues(m, site):
      let (kind, optional) = handleOf(res.typeFor(v))
      if kind == "": continue
      let b = if v.kind == exkField and v.fieldName == "value": v.receiver else: v
      # Liveness marks the read: `h.value` as a whole, or the bare `h`.
      let last = b.kind == exkVar and (res.isLastUse(v) or res.isLastUse(b)) and
        b.name notin stored
      result.add conn(rcPass, v.span, kind, res.freshCopy(v), optional, last)

proc taskResult(res: Resolution, m: Module, e: Expr): (string, bool) =
  ## The kind of handle a task call `e` returns, and whether it is a `?H`.
  if e == nil or e.kind != exkCall: return ("", false)
  let d = calleeDecl(res, m, e)
  if d == nil or d.kind != dkTask: return ("", false)
  handleOf(res.typeFor(e))

proc claimsAfter(res: Resolution, m: Module, s: Expr): seq[Expr] =
  ## `let h = {..} open`, where the task `open` returns a handle: the task
  ## passed its connection on, and the one that awaited it is connected now.
  if s.kind != exkAssign or s.target == nil or s.target.kind != exkVar: return
  let (kind, optional) = res.taskResult(m, s.assignVal)
  if kind != "":
    result.add conn(rcClaim, s.span, kind, res.freshCopy(s.target), optional)

var leftCounter = 0

proc boundResult(res: Resolution, s: Expr): Expr =
  ## `return val` as `let tuckLeftN = val` (returned), with the return
  ## reading the name.
  inc leftCounter
  let t = res.typeFor(s.returnVal)
  let name = "tuckLeft" & $leftCounter
  result = Expr(span: s.span, kind: exkAssign, isDecl: true, assignVal: s.returnVal,
                target: res.typed(Expr(span: s.span, kind: exkVar, name: name), t))
  s.returnVal = res.typed(Expr(span: s.span, kind: exkVar, name: name), t)

proc returnsTaskHandle(res: Resolution, m: Module, s: Expr): seq[Expr] =
  ## `return {..} open`: connected to what the task returns, then returning it.
  let bound = res.boundResult(s)
  @[bound] & res.claimsAfter(m, bound) & @[s]

proc blocksOf(body: Expr): seq[Expr] =
  ## Every statement list under `body`, gathered before any is changed.
  for n in body.nodes:
    if n.kind == exkBlock: result.add n

proc passInBlocks(res: Resolution, m: Module, body: Expr, stored: HashSet[string]) =
  for b in body.blocksOf:
    var stmts: seq[Expr]
    for s in b.stmts:
      stmts.add res.passesFor(m, s, stored)
      if s.kind == exkReturn and res.taskResult(m, s.returnVal)[0] != "":
        stmts.add res.returnsTaskHandle(m, s)
      else:
        stmts.add s
        stmts.add res.claimsAfter(m, s)
    b.stmts = stmts

proc leaving(res: Resolution, s: Expr): seq[Expr] =
  ## A task's way out, with its connections ended first. A returned value is
  ## read before that: `return c.id` reads `c` while the task still holds it.
  ## A returned handle takes the task's connection with it, for the one that
  ## awaits the task to claim.
  if s.kind == exkReturn and s.returnVal != nil:
    let bound = res.boundResult(s)
    result.add bound
    let (kind, optional) = handleOf(res.typeFor(bound.target))
    if kind != "":
      result.add conn(rcPass, s.span, kind, res.freshCopy(bound.target), optional, last = true)
  result.add conn(rcLeave, s.span)
  result.add s

proc leaveAtExits(res: Resolution, body: Expr) =
  ## `<leave>` before every `return` and `err` of a task, and at the end of a
  ## body that falls off it. A way out that is not in a statement list (an
  ## arm written on one line) becomes one.
  var blocks, others: seq[Expr]
  for n in body.nodes:
    if n.kind == exkBlock: blocks.add n
    else: others.add n
  for n in others:
    for slot in n.childSlots:
      if slot != nil and slot.kind in {exkReturn, exkRaise}:
        slot = Expr(kind: exkBlock, span: slot.span, stmts: res.leaving(slot))
  for b in blocks:
    var stmts: seq[Expr]
    for s in b.stmts:
      if s != nil and s.kind in {exkReturn, exkRaise}: stmts.add res.leaving(s)
      else: stmts.add s
    b.stmts = stmts
  if body.stmts.len == 0 or body.stmts[^1].kind notin {exkReturn, exkRaise}:
    body.stmts.add conn(rcLeave, body.span)

proc claims(d: Decl): seq[Expr] =
  ## A receiver's claim of each handle it is given.
  for p in d.fnParams:
    let (kind, optional) = handleOf(p.typ)
    if kind != "":
      result.add conn(rcClaim, d.span, kind, Expr(kind: exkVar, span: d.span, name: p.name),
                      optional)

proc prepend(d: Decl, head: seq[Expr]) =
  if head.len == 0 or d.fnBody == nil: return
  if d.fnBody.kind == exkBlock: d.fnBody.stmts = head & d.fnBody.stmts
  else: d.fnBody = Expr(kind: exkBlock, span: d.fnBody.span, stmts: head & @[d.fnBody])

proc lowerConnections*(res: Resolution, m: Module) =
  ## Enter, leave, claims and passes, in every body of `m`.
  if not programHasResources(): return
  for d in m.allDecls:
    if d.kind notin {dkFn, dkTask} or d.fnBody == nil: continue
    res.passInBlocks(m, d.fnBody, storedNames(d.fnBody))
  for d in m.allDecls:
    case d.kind
    of dkTask:
      d.prepend(@[conn(rcEnter, d.span)] & claims(d))
      res.leaveAtExits(d.fnBody)
    of dkActor:
      for h in d.handlers: h.prepend(claims(h))
    else: discard
