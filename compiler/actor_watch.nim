# compiler/actor_watch.nim
#
# WHICH OTHER ACTORS A `waitUntil` PREDICATE READS (issue #221).
#
#     fn settled() -> bool:
#       return Log.lines == 6 and Tally.total == 21
#
#     Tally.waitUntil {pred: :settled}
#
# The predicate runs on Tally's thread, after each message Tally handles. When
# the last thing to change is Log, Tally has no message left to handle, nothing
# tests the predicate again, and the wait never ends. So the wait is for the
# condition over every actor it reads: each of the others wakes Tally after a
# message of its own, and Tally tests again.
#
# This pass finds the others: every actor named by the predicate or by any fn
# it may call, over the whole program (slab_owner's call graph, which already
# follows callbacks and interface dispatch). The names go on the actor
# reference the call is made through (`refReads`), and each actor so read is
# marked (`actorWatched`) to be started under its name. A program whose
# predicates read only their own actor is emitted as before.
#
# A predicate that is a VALUE (`{pred: p}` with `p` a parameter) cannot be
# read here: it is taken to read every actor (`*`).
#
# After typecheck, on names as written, before mangling: beside
# checkSlabOwnership in checkOrDie.
import ast, ast_ops, ast_query
import slab_owner
from modules import LoadedModule

const AnyActor* = "*"

proc actorsNamedIn(d: Decl, names: var seq[string]) =
  for body in d.ownExprs:
    for n in body.nodes:
      if n.kind == exkActorRef and n.refName notin names: names.add n.refName

proc othersRead(s: var Scan, home: string, pred: Decl): seq[string] =
  ## The actors `pred` may read, less the one it runs on.
  var names: seq[string]
  for d in s.reachedFrom(pred): actorsNamedIn(d, names)
  for n in names:
    if n != home: result.add n

proc isWait(n: Expr): bool =
  n.kind == exkField and n.fieldName == "waitUntil" and n.receiver != nil and
    n.receiver.kind == exkActorRef

proc noteWaits(s: var Scan, home: int, e: Expr, watched: var seq[string]) =
  for n in e.nodes:
    if not n.isWait: continue
    let (actor, pred) = s.predicateOf(home, n)
    n.receiver.refReads = if pred == nil or pred.fnBody == nil: @[AnyActor]
                          else: s.othersRead(actor, pred)
    for r in n.receiver.refReads:
      if r notin watched: watched.add r

proc markWatchedActors*(mods: seq[LoadedModule]) =
  ## Mark every `waitUntil` of the program with the other actors it reads, and
  ## those actors as read. A program with one actor or none has no others.
  var actors: seq[Decl]
  for lm in mods:
    for a in lm.m.decls(dkActor):
      if not isImportedCopy(a): actors.add a
  if actors.len < 2: return
  var s = programScan(mods)
  var watched: seq[string]
  for i, lm in mods:
    for body in lm.m.bodies: s.noteWaits(i, body, watched)
  for a in actors: a.actorWatched = a.writtenName in watched
