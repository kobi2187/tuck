# compiler/cell_changes.nim
#
# WHAT MAY CHANGE IN A SLAB WHILE A VALUE IS LENT FROM IT (#281).
#
#   let k = {t: r.name, r: r} show      # `show` may replace r's name
#   for c in r.children: ...            # so may the loop's body
#
# A value read from a cell is lent, not copied, and any reference to the cell
# can replace it. Only the slab's owner touches it (slab_owner), and tasks
# switch only where one waits, so while a value is lent its cell changes in two
# ways: a call made meanwhile changes it, or a call made meanwhile waits and
# another task does. `noteCellChanges` finds, for every fn of the program, which
# FIELDS of which slab running it may change either way; `changedBy` answers it
# for an expression. A field, not a slab: `c.depth = 1` leaves `r.children`
# alone, and walking a tree must not copy each node's list.
#
# WHAT CHANGES A CELL. A store through a reference (`r.name = ..`, an append,
# `r.xs[0] = ..`, an extern that writes the field it is given) changes that
# field. `set`, `free` and `reset` change all of it; so does `new` in a
# contiguous slab, whose cells move when it grows.
#
# AN ACTOR'S FIELD is the same question (#277): a value lent from `name` in a
# handler may be replaced by a member of the actor that the handler calls. Only
# the actor's own code touches it (actor_reads, TK-AC14) and it handles one
# message at a time, so no wait changes it.
#
# CALLS are slab_owner's: a call through a fn value may run every fn the program
# names as one, a call through an interface every member of that name. A raise
# runs its handlers. A call this pass has not seen may change everything.
#
# Runs in checkOrDie beside slab_owner, on the checked program, and is asked
# after lowering too: a node keeps its id, which is what the facts hang on.
import std/[tables, sets, sequtils, strutils]
import ast, ast_ops, ast_query
import resolution
import slab_owner
import name_prefix
import call_args
from modules import LoadedModule

type Keys = HashSet[CellKey]

const Living = "#"
  ## Which cells are in use (`Nodes.count`, `Nodes.live`): no field's name.

const ActorFields* = -1
  ## The `slab` of a key that is a field of an actor. Two actors' fields of one
  ## name share a key: no code changes both.

proc tracksChanges*(res: Resolution): bool =
  ## Has the program storage more than one part of it can name?
  res.slabNames.len > 0 or res.actorNames.len > 0

proc slabId(d: Decl): int = cast[int](d)

proc slabOf(res: Resolution, refName: string): Decl =
  ## The slab an operation names: as written, or as mangling renamed it.
  result = res.slabNames.getOrDefault(refName, nil)
  if result != nil: return
  for d in res.slabNames.values:
    if d.name == refName: return d

# --- which part of a cell a node reads or writes ----------------------------------

type CellPath* = tuple[slab: int, path: seq[string]]
  ## A place in a slab's cell: the slab, and the way there from the cell.

proc cellPaths*(res: Resolution, place: Expr): seq[CellPath] =
  ## The cell `place` is in and its path there, then the cells that lead to it:
  ## `r.next.value.sh` is `sh` of one cell, found through `next.value` of
  ## another. An element is `[]`, whichever it is.
  var path: seq[string]
  var x = place
  while x != nil:
    case x.kind
    of exkField:
      path.insert(x.fieldName, 0)
      let slab = res.slabDerefOf(x)
      if slab != nil:
        result.add (slab: slabId(slab), path: path)
        path.setLen 0
      x = x.receiver
    of exkBracket:
      path.insert("[]", 0)
      x = x.brReceiver
    else: return

proc cellKeys*(res: Resolution, place: Expr): Keys =
  ## The cell `place` is in, and the field of it the path goes through:
  ## `r.at.x` is in `at`. The same for an actor's field. None for any other.
  var x = place
  while x != nil:
    case x.kind
    of exkField:
      let slab = res.slabDerefOf(x)
      if slab != nil: return toHashSet([(slab: slabId(slab), field: x.fieldName)])
      if x.receiver != nil and x.receiver.kind == exkActorRef:
        return toHashSet([(slab: ActorFields, field: x.fieldName)])
      x = x.receiver
    of exkBracket: x = x.brReceiver
    of exkVar:
      if res.isOwnerField(x): result.incl (slab: ActorFields, field: x.name)
      return
    else: return

proc cellsRead*(res: Resolution, e: Expr): Keys =
  ## Every part of a cell `e` reads.
  for n in e.printed(res):
    if n.kind in {exkField, exkVar}: result.incl res.cellKeys(n)
    elif n.kind == exkSlabOp and n.slabOp in {soGet, soCount, soLive}:
      let slab = res.slabOf(n.slabRef.refName)
      let part = if n.slabOp == soGet: "" else: Living
      if slab != nil: result.incl (slab: slabId(slab), field: part)

proc overlap*(a, b: Keys): bool =
  ## Do two sets share a part of a cell? A whole cell shares every field.
  for x in a:
    for y in b:
      if x.slab != y.slab: continue
      if x.field == y.field: return true
      if "" in [x.field, y.field] and Living notin [x.field, y.field]: return true

proc opChanges(res: Resolution, n: Expr): Keys =
  let slab = res.slabOf(n.slabRef.refName)
  if slab == nil: return
  case n.slabOp
  of soSet: result.incl (slab: slabId(slab), field: "")
  of soFree, soReset:
    result.incl (slab: slabId(slab), field: "")
    result.incl (slab: slabId(slab), field: Living)
  of soNew:
    result.incl (slab: slabId(slab), field: Living)
    if slab.slabStorage == ssContiguous: result.incl (slab: slabId(slab), field: "")
  of soLive, soCount, soGet: discard

proc resetChanges(res: Resolution): Keys =
  ## `Frame.reset` empties the slabs of its arena; any arena's, to be simple.
  for d in res.slabNames.values:
    if d.slabArena != "":
      result.incl (slab: slabId(d), field: "")
      result.incl (slab: slabId(d), field: Living)

proc everything(res: Resolution): Keys =
  for d in res.slabNames.values:
    result.incl (slab: slabId(d), field: "")
    result.incl (slab: slabId(d), field: Living)

# --- what a node changes ------------------------------------------------------------

const Parking = {emIo, emIoNet, emIoFs, emIoClock, emIoConsole, emIoSys,
                 emMayBlock}
  ## The effects of an extern that may park its caller.

const ActorWaits = ["waitUntil", "alive", "pingUs"]

proc waits(n: Expr): bool =
  ## Does `n` itself let another task run? (A call that does says so by the
  ## fn it reaches.)
  n.kind in {exkSend, exkSelect} or
    (n.kind == exkField and n.receiver != nil and
     n.receiver.kind == exkActorRef and n.fieldName in ActorWaits)

proc waitsIn(d: Decl): bool =
  ## Does running `d` wait, before what it calls is asked? A task is waited
  ## for, and an extern that does I/O may park its caller.
  if d.kind == dkTask: return true
  d.kind == dkFn and d.fnBody == nil and
    d.fnEffects.anyIt(it in Parking)

proc ownChanges(res: Resolution, n: Expr): Keys =
  ## What the node `n` changes by itself, the calls in it aside.
  case n.kind
  of exkAssign:
    if not n.isDecl: result = res.cellKeys(n.target)
  of exkBracketAssign: result = res.cellKeys(n.brTarget)
  of exkAppend: result = res.cellKeys(n.appendTarget)
  of exkSlabOp: result = res.opChanges(n)
  of exkArenaReset: result = res.resetChanges()
  else: discard

proc writtenCells(res: Resolution, m: Module, call: Expr): Keys =
  ## A cell the call changes in place: what an extern writes to, or the
  ## object of a member that writes it.
  let d = calleeDecl(res, m, call)
  if d != nil and d.kind == dkFn:
    for p in d.externWrites: result.incl res.cellKeys(writtenArg(res, call, d, p))
  if res.writesSelf(memberCallDecl(res, m, call)): result.incl res.cellKeys(call.args[0])

proc ownMember*(res: Resolution, m: Module, call: Expr): Decl =
  ## The actor's own member that `call` runs, or nil.
  if not call.id.isSet or not res.actorMemberCalls.hasKey(call.id): return nil
  let (owner, name) = res.actorMemberCalls[call.id]
  for d in m.decls(dkActor):
    if d.name != owner: continue
    for c in d.childDecls:
      if c != nil and c.kind == dkFn and c.name == name: return c

proc reached(res: Resolution, m: Module, call: Expr): seq[Decl] =
  ## The declarations a call may run, or none when it has no single one.
  let own = res.ownMember(m, call)
  if own != nil: return @[own]
  for d in [calleeDecl(res, m, call), ifaceMemberDecl(res, m, call)]:
    if d != nil: return @[d]

proc raiseProcOf(call: Expr): string =
  ## The raise proc `call` runs (`raise_Ev_Gone`), "" when it raises nothing.
  ## As written, a raise with a payload is the callee of the payload's call;
  ## lowering has made either a call of the proc itself.
  for e in [call, call.callee]:
    let ev = raisedEvent(e)
    let dot = ev.rfind('.')
    if dot > 0: return raiseProcName(writtenSpelling(ev[0 ..< dot]), ev[dot + 1 .. ^1])
  if call.callee != nil and call.callee.kind == exkVar:
    return writtenSpelling(call.callee.name)

proc bodyChanges(res: Resolution, m: Module, call: Expr): Keys =
  ## What the fns a call runs may change in a cell, or let another task change.
  let facts = res.cellChanges
  if facts.byRaise.len > 0 and calleeDecl(res, m, call) == nil:
    let raised = call.raiseProcOf
    if raised in facts.byRaise: return facts.byRaise[raised]
  if res.isSlotCall(call): return facts.bySlot
  let runs = res.reached(m, call)
  # A generic body calls what a `group` asks for by name alone.
  if runs.len == 0 and callKey(call.callee) in res.groupRequirements:
    return res.everything
  for d in runs:
    if d.kind notin {dkFn, dkTask}: continue
    if d.id in facts.byFn: result.incl facts.byFn[d.id]
    elif d.id notin facts.known: result.incl res.everything

proc callChanges*(res: Resolution, m: Module, call: Expr): Keys =
  ## What a call may change in a cell, by itself or by waiting.
  res.writtenCells(m, call) + res.bodyChanges(m, call)

proc ranBy*(res: Resolution, m: Module, n: Expr): Keys =
  ## What the node `n` may change in a cell other than by a store of its own:
  ## a slab operation, what it calls, what runs while it waits.
  if not res.tracksChanges: return
  if n.kind in {exkSlabOp, exkArenaReset}: result = res.ownChanges(n)
  if n.waits: result.incl res.cellChanges.whileWaiting
  let c = if n.kind == exkCall: n else: res.call(n)
  if c != nil and c.kind == exkCall: result.incl res.bodyChanges(m, c)

proc movesUnder*(res: Resolution, m: Module, call, place: Expr): bool =
  ## May the fns `call` runs move the cell `place` is in? A contiguous slab
  ## moves its cells when it grows.
  let changed = res.bodyChanges(m, call)
  if changed.len == 0: return false
  for k in res.cellKeys(place):
    for d in res.slabNames.values:
      if slabId(d) == k.slab and d.slabStorage == ssContiguous and
         (slab: k.slab, field: "") in changed: return true

iterator run(res: Resolution, e: Expr): Expr =
  ## Every node evaluating `e` runs, a chain's steps included.
  for n in e.printed(res):
    yield n
    if n.kind == exkChain:
      for s in n.steps:
        let c = res.stepCall(s)
        if c != nil: yield c

proc changedBy*(res: Resolution, m: Module, e: Expr): Keys =
  ## Every part of a cell that evaluating `e` may change, or that may change
  ## while it waits.
  if not res.tracksChanges: return
  for n in res.run(e):
    result.incl res.ownChanges(n)
    if n.waits: result.incl res.cellChanges.whileWaiting
    if n.kind == exkCall: result.incl res.callChanges(m, n)

proc lendsChanging*(res: Resolution, m: Module, e: Expr): bool =
  ## Is a call in `e` lent part of a cell that it may change?
  if not res.tracksChanges: return false
  for n in res.run(e):
    if n.kind == exkCall and overlap(res.callChanges(m, n), res.cellsRead(n)):
      return true

# --- every fn of the program ----------------------------------------------------------

type Pass = object
  scan: Scan
  decls: seq[Decl]                ## every declaration, once
  at: Table[int, int]             ## a declaration's place in `decls`
  callers: seq[seq[int]]          ## who calls it
  changes: seq[Keys]
  waiting: seq[bool]

proc add(p: var Pass, d: Decl) =
  if d == nil or cast[int](d) in p.at: return
  p.at[cast[int](d)] = p.decls.len
  p.decls.add d

proc directly(res: Resolution, m: Module, d: Decl): (Keys, bool) =
  result[1] = d.waitsIn
  for body in d.ownExprs:
    if body == nil: continue
    for n in res.run(body):
      result[0].incl res.ownChanges(n)
      if n.waits: result[1] = true
      if n.kind == exkCall: result[0].incl res.writtenCells(m, n)

proc callees(p: var Pass, m: Module, d: Decl): seq[Decl] =
  ## Whom running `d` may run. A signature with no body here (an interface's,
  ## or an importer's copy of a member) stands for every member of its name.
  if d.kind == dkFn and d.fnBody == nil and not d.isExtern: return p.scan.membersNamed(d.name)
  result = p.scan.edgesFrom(d)
  for body in d.ownExprs:
    if body == nil: continue
    for n in semLayer.run(body):
      let own = if n.kind == exkCall: semLayer.ownMember(m, n) else: nil
      if own != nil: result.add own

proc spreadWaits(p: var Pass) =
  var todo: seq[int]
  for i, w in p.waiting:
    if w: todo.add i
  while todo.len > 0:
    for c in p.callers[todo.pop()]:
      if not p.waiting[c]:
        p.waiting[c] = true
        todo.add c

proc spreadChanges(p: var Pass) =
  ## One key at a time, from the fns that change it to their callers.
  var todo: seq[(int, CellKey)]
  for i, keys in p.changes:
    for k in keys: todo.add (i, k)
  while todo.len > 0:
    let (i, k) = todo.pop()
    for c in p.callers[i]:
      if not p.changes[c].containsOrIncl(k): todo.add (c, k)

proc isTask(d: Decl): bool =
  ## Run as a task of its own: one declared so, or, on a board, the handler of an
  ## event that a raise only queues.
  d.kind == dkTask or
    (d.kind == dkFn and '.' in d.name and semLayer.raisesDeferred(d.name))

proc isEntry(d: Decl): bool =
  ## Run by main's thread, which a waiting task gives way to.
  d.isTask or d.kind == dkExpr or (d.kind == dkFn and d.name == "main")

proc gather(mods: seq[LoadedModule]): Pass =
  ## Every declaration with what it does itself, and who calls it.
  result.scan = programScan(mods)
  var homes: seq[Module]
  for lm in mods:
    for d in lm.m.allDecls:
      result.add d
      while homes.len < result.decls.len: homes.add lm.m
  result.callers.setLen result.decls.len
  for i, d in result.decls:
    let (keys, waits) = semLayer.directly(homes[i], d)
    result.changes.add keys
    result.waiting.add waits
    for c in result.callees(homes[i], d):
      if cast[int](c) in result.at: result.callers[result.at[cast[int](c)]].add i

proc whileOthersRun(p: Pass): Keys =
  ## What a wait gives other tasks the time to change: with no task, nothing.
  if not p.decls.anyIt(it.isTask): return
  for i, d in p.decls:
    if not d.isEntry: continue
    for k in p.changes[i]:
      if k.slab != ActorFields: result.incl k

proc raiseChanges(res: Resolution, facts: CellFacts): Table[string, Keys] =
  ## What raising each event may change: what its handlers do. A hosted build
  ## runs them at once, whatever the event's delivery kind.
  for name, reg in res.registryNames:
    for v in reg.variants:
      var keys: Keys
      let ev = name & "." & v.name
      for h in res.handlerDecls.getOrDefault(ev): keys.incl facts.byFn.getOrDefault(h.id)
      result[raiseProcName(name, v.name)] = keys

proc noteCellChanges*(mods: seq[LoadedModule]) =
  ## Fill `semLayer.cellChanges`. A program with no slab and no actor has none.
  semLayer.cellChanges = CellFacts()
  if not semLayer.tracksChanges: return
  var p = gather(mods)
  p.spreadWaits()
  p.spreadChanges()
  var facts = CellFacts(whileWaiting: p.whileOthersRun)
  for i, d in p.decls:
    if d.kind notin {dkFn, dkTask}: continue
    facts.known.incl d.id
    let keys = if p.waiting[i]: p.changes[i] + facts.whileWaiting else: p.changes[i]
    if keys.len > 0: facts.byFn[d.id] = keys
  for v in p.scan.fnValuesOf:
    facts.bySlot.incl facts.byFn.getOrDefault(v.id)
  facts.byRaise = semLayer.raiseChanges(facts)
  semLayer.cellChanges = facts
