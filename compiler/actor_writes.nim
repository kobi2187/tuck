# compiler/actor_writes.nim
#
# ONLY AN ACTOR WRITES ITS OWN FIELDS (TK-AC14, ruled 2026-12-23, #283).
#
#   Log.name = "zz"        # in main: refused, `Log send rename {..}` instead
#
# The actor's fields are touched by its own thread. A write from anywhere else
# races with the message being handled, and could free a text the handler is
# reading. Reading a field from outside stays allowed.
#
# The rule is lexical: a fn outside the actor may run on any thread, whoever
# calls it. Every way to change a place counts: an assignment to it or to a part
# of it, an append, a `..` step, a member that writes its object, an extern that
# writes its argument. A supervisor's `restart x` is the one exception. Runs after the checker, which records who writes `self`.
import std/[tables, sets]
import ast, ast_ops, ast_query
import resolution
import call_args
import diagnostics
from system_super import restartSites
from typecheck_util import fail

proc written(res: Resolution, m: Module, n: Expr): seq[Expr] =
  ## The places the node `n` changes by itself.
  case n.kind
  of exkAssign:
    if not n.isDecl: return @[n.target]
  of exkBracketAssign: return @[n.brTarget]
  of exkAppend: return @[n.appendTarget]
  of exkChain: return @[n.base]
  else: discard
  let c = if n.kind == exkCall: n else: res.call(n)
  if c == nil or c.kind != exkCall: return
  if res.writesSelf(memberCallDecl(res, m, c)): result.add res.receiverOf(c)
  let d = calleeDecl(res, m, c)
  if d != nil and d.kind == dkFn:
    for p in d.externWrites: result.add writtenArg(res, c, d, p)

proc actorOf(place: Expr): (string, string) =
  ## The actor whose field `place` is, or is a part of, and that field.
  var x = place
  while x != nil:
    case x.kind
    of exkField:
      if x.receiver != nil and x.receiver.kind == exkActorRef:
        return (x.receiver.refName, x.fieldName)
      x = x.receiver
    of exkBracket: x = x.brReceiver
    else: return

proc restartWrites(body: Expr): HashSet[NodeId] =
  ## The field resets `restart x` was lowered to: a supervisor's right (TK-SY25).
  if restartSites.len == 0: return
  for b in body.nodes:
    if b.kind == exkBlock and b.id in restartSites:
      for n in b.nodes: result.incl n.id

proc check(res: Resolution, m: Module, d: Decl, inside: string) =
  let here = if d.kind == dkActor: d.name else: inside
  for body in d.ownExprs:
    if body == nil: continue
    let resets = restartWrites(body)
    for n in body.nodes:
      if n.id in resets: continue
      for place in res.written(m, n):
        let (actor, field) = actorOf(place)
        if actor == "" or actor == here: continue
        fail(dcAcOutsideWrite, "`" & actor & "." & field & "` is written outside " &
          "actor '" & actor & "', whose own thread may be using it. Fix: give the " &
          "actor a handler that makes the change, and `" & actor & " send` it", n.span)
  for c in d.childDecls:
    if c != nil: check(res, m, c, here)

proc checkActorWrites*(res: Resolution, m: Module) =
  ## No code of module `m` writes a field of an actor it is not in.
  if res.actorNames.len == 0: return
  for d in m.decls:
    if d != nil: check(res, m, d, "")
