# compiler/turns.nim
#
# WHO GOES NEXT (spec 9.2). A call that may wait runs at once, and parks its
# task only when it cannot finish: the socket has nothing, the timer has not
# run out, the mailbox is full. A task whose calls never have to wait would
# then never let go, so the runtime counts the statements that might have
# waited, and after a run of them the task goes to the back of the queue once.
#
# Under stackless such a statement runs on a helper stack, and the runtime
# counts there (`tuckSlOnStack`). Code that already is on a stack of its own (a
# stackful task, a fn with no frame, an actor's handler) counts for itself:
# this pass writes `tuckTurn()` ahead of the statement. Ahead of it, never
# inside: what the statement reads is read after the pause (audit C7).
#
# A call into the user's own foreign code may block for any time, unseen, so it
# always goes to the back of the queue first (`tuckTurnEnds`).
import std/[sets, tables]
import ast, ast_ops, ast_query, concurrency, frames, resolution
from twin_calls import markBuilt

proc turnCall(sp: Span, name: string): Expr =
  result = Expr(span: sp, kind: exkCall, callee: Expr(span: sp, kind: exkVar, name: name))
  fillIdsIn(result)
  markBuilt(result)

proc turnEnds*(res: Resolution, m: Module, e: Expr): seq[Expr] =
  ## What goes ahead of `e` where it calls into foreign code: at most one.
  for n in e.nodes:
    let c = callOf(res, n)
    if c == nil: continue
    let d = calleeDecl(res, m, c)
    if d.isForeign and d.isIoExtern: return @[turnCall(e.span, "tuckTurnEnds")]

proc turnsBefore(res: Resolution, m: Module, e: Expr): seq[Expr] =
  if res.waitsIn(m, e): res.turnEnds(m, e) & turnCall(e.span, "tuckTurn") else: @[]

proc runsFirst(s: Expr): Expr =
  ## What of `s` runs before any statement inside it does.
  case s.kind
  of exkIf: s.cond
  of exkMatch: s.subject
  of exkFor: s.iterable
  of exkWhile, exkBlock, exkDefer: Expr(nil)
  else: s

proc countIn(res: Resolution, m: Module, list: var seq[Expr], again: Expr) =
  ## `again`: a loop's condition, tested before each round of `list`.
  var counted: seq[Expr]
  counted.add res.turnsBefore(m, again)
  for s in list:
    if s != nil: counted.add res.turnsBefore(m, s.runsFirst)
    counted.add s
  list = counted

proc countsForItself(d: Decl): bool =
  ## Is `d` run on a stack, where nothing else counts for it?
  if concurrencyMode == cmStackful: return true
  d.id.isSet and d.id in helperDecls or d.kind == dkSelect or
    d.kind == dkFn and d.isOnHandler

proc hasTurns*(mods: seq[Module]): bool =
  ## Does anything in the program take turns?
  for m in mods:
    for d in m.decls:
      if d != nil and d.kind in {dkTask, dkActor}: return true

proc turnsIn(res: Resolution, m: Module, body: Expr) =
  var again: Table[NodeId, Expr]      ## a loop's body -> what is tested before each round
  var blocks: seq[Expr]
  for n in body.nodes:
    if n.kind == exkWhile and n.whileBody != nil: again[n.whileBody.id] = n.whileCond
    if n.kind == exkBlock: blocks.add n
  for b in blocks: res.countIn(m, b.stmts, again.getOrDefault(b.id))

proc writeTurns*(res: Resolution, m: Module) =
  ## The counting calls, written into every body of `m` that needs them.
  for d in m.allDecls:
    if d == nil or not d.countsForItself: continue
    for body in d.ownExprs:
      if body != nil: res.turnsIn(m, body)
