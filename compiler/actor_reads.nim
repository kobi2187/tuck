# compiler/actor_reads.nim
#
# AN ACTOR ANSWERS READS OF ITS TEXTS, LISTS AND RECORDS (issue #282).
#
#   let a = Log.name        # in main, while Log's thread may be replacing it
#
# becomes a fn that makes the copy, and a request to run it:
#
#   fn read1() -> str: return Log.name
#   let a = askField(Log, :read1)
#
# The runtime (`tuckAsk`) has the actor run `read1` on its own thread between
# two messages, so the copy is never made from a value a handler is replacing,
# and no lock is needed. A reader already on that thread (a `waitUntil`
# predicate, a fn a handler calls) runs it at once.
#
# A NUMBER IS READ DIRECTLY, and never waits: it is one word in the actor's own
# memory, so it is the old value or the new one. So is the length of a text or
# a list kept there. The mark `othersWord` tells the backends to read it anew each
# time: their optimisers would hoist it out of a loop that waits for it (#367).
# An element of a list is not: the list's block may be freed
# under the reader. An actor with no handlers has no thread, and nothing changes
# its fields: they are read directly too.
#
# `restart x` writes the fields of the actor x, so it goes the same way: the
# whole reset runs on x's thread, between two messages.
#
# Code inside the actor names its fields as `name`, or as `Log.name`, and is
# left as it is. Runs on a backend's own copy, before lowering: from there on a
# read is an ordinary call whose result is the caller's.
import std/[tables, sets]
import ast, ast_ops, ast_query, decl_index, resolution, name_prefix
from system_super import restartSites
from typecheck_util import NumericNames
from codegen_common import collectHandlers
from actor_mode import actorThreads

type Pass = ref object
  res: Resolution
  m: Module
  made: seq[Decl]          ## the fns this module gains

proc payloadFree(sum: Type): bool =
  for v in sum.variants:
    if v.fields.len > 0: return false
  true

proc oneWord(p: Pass, t: Type, depth = 0): bool =
  ## A number, a `bool`, a `char` or an enum without payloads.
  if t == nil or depth > 8: return false
  if t.kind != tkNamed: return t.kind == tkSum      # `{Red, Green}`: only names
  if t.name in NumericNames or t.name in ["bool", "char"]: return true
  var d = p.res.declForType(t)
  if d == nil: d = p.m.findDecl(dkType, t.name)
  if d == nil or d.kind != dkType or d.typeBody == nil: return false
  if d.typeBody.kind == tkSum: d.typeBody.payloadFree
  else: p.oneWord(d.typeBody, depth + 1)

type Part = object
  ## A place inside an actor: `Log.st.items[i].name`.
  actor: string            ## "" when the expression is none
  inHeap: bool             ## reached through a list's block
  indices: seq[Expr]       ## the `[..]` nodes that work something out, outermost first

proc partOf(p: Pass, e: Expr): Part =
  if e == nil: return
  case e.kind
  of exkField:
    if e.receiver == nil or e.dotArg != nil or p.res.hasCall(e): return
    if e.receiver.kind == exkActorRef: return Part(actor: e.receiver.refName)
    p.partOf(e.receiver)
  of exkBracket:
    if e.brArgs.len != 1: return
    var part = p.partOf(e.brReceiver)
    if part.actor == "": return
    if seqElem(p.res.typeFor(e.brReceiver)) != nil: part.inHeap = true
    if e.brArgs[0].kind != exkLit: part.indices.insert(e, 0)
    part
  else: Part()

proc answers(p: Pass, actor: string): bool =
  ## Does `actor` have a thread to answer on? One with no handlers has none:
  ## nothing changes its fields, so they are read directly.
  let d = p.m.findDecl(dkActor, actor)
  d == nil or collectHandlers(d).len > 0

proc isLength(p: Pass, e: Expr): bool =
  ## `Log.items.len`, of a list or a text in the actor's own memory.
  if e.kind != exkField or e.fieldName != "len" or e.dotArg != nil: return false
  let part = p.partOf(e.receiver)
  if part.actor == "" or part.inHeap or part.indices.len > 0: return false
  let t = p.res.typeFor(e.receiver)
  seqElem(t) != nil or t != nil and t.kind == tkNamed and t.name == "str"

proc mint(p: Pass, actor: string, ret: Type, params: seq[Param], body: Expr): Decl =
  ## A fn the actor's thread runs.
  let name = joinedName(joinedName(joinedName("read", moduleSlug(p.m.id)),
                                   writtenSpelling(actor)), $(p.made.len + 1))
  result = Decl(span: body.span, kind: dkFn, id: newNodeId(),
                name: prefixed(name, nkFn), fnParams: params,
                fnReturnType: ret, fnBody: body)
  p.res.indexDecl(result)
  p.made.add result

proc fnType(p: Pass, read: Decl): Type =
  result = Type(span: read.span, kind: tkFunc, result: read.fnReturnType)
  for prm in read.fnParams: result.params.add prm.typ

proc request(p: Pass, at: Expr, actor: string, read: Decl, args: seq[Expr]): Expr =
  ## `askField(<actor>, :read, args)`, which the backends print as `tuckAsk`.
  result = Expr(span: at.span, kind: exkCall, id: newNodeId(),
    callee: Expr(span: at.span, kind: exkVar, id: newNodeId(), name: AskField),
    args: @[Expr(span: at.span, kind: exkActorRef, id: newNodeId(), refName: actor),
            p.res.typed(Expr(span: at.span, kind: exkVar, id: newNodeId(),
                             name: read.name),
                        p.fnType(read))] & args)
  p.res.setType(result, read.fnReturnType)

proc returned(value: Expr): Expr =
  Expr(span: value.span, kind: exkReturn, id: newNodeId(), returnVal: value)

proc blockOf(at: Expr, stmts: seq[Expr]): Expr =
  Expr(span: at.span, kind: exkBlock, id: newNodeId(), stmts: stmts)

proc ask(p: Pass, e: Expr, part: Part) =
  ## `e`, a place in the actor, becomes the request for a copy of it. In place:
  ## a call the checker resolved holds the same node.
  let place = Expr()
  place[] = e[]
  var params: seq[Param]
  var args: seq[Expr]
  for b in part.indices:                    # at most one
    let index = if b == e: place else: b
    let t = p.res.typeFor(index.brArgs[0])
    args.add index.brArgs[0]
    params.add Param(name: prefixed("at", nkLocal), typ: t, span: e.span)
    index.brArgs[0] = p.res.typed(Expr(span: e.span, kind: exkVar,
      id: newNodeId(), name: params[0].name), t)
  let read = p.mint(part.actor, p.res.typeFor(e), params,
                    blockOf(place, @[returned(place)]))
  e[] = p.request(place, part.actor, read, args)[]

proc askReset(p: Pass, e: Expr) =
  ## A lowered `restart x`: the block of its field resets runs on x's thread.
  var actor = ""
  for s in e.stmts: actor = p.partOf(s.target).actor
  if actor == "" or not p.answers(actor): return
  let yes = p.res.typed(Expr(span: e.span, kind: exkLit, id: newNodeId(),
                             litKind: lkBool, litValue: "true"),
                        Type(span: e.span, kind: tkNamed, name: "bool"))
  let reset = p.mint(actor, p.res.typeFor(yes), @[],
                     blockOf(e, e.stmts & returned(yes)))
  e.stmts = @[Expr(span: e.span, kind: exkDiscard, id: newNodeId(),
                   discardVal: p.request(e, actor, reset, @[]))]

proc readAnew(p: Pass, e: Expr, actor, here: string) =
  ## `e` is one word of `actor`'s, whose thread may change it at any time.
  if actorThreads() and actor != here and p.answers(actor):
    p.res.markOthersWord(e)
    if e.kind == exkField and e.receiver.kind == exkActorRef:
      p.res.peekedFields.incl actor & "." & e.fieldName

proc visit(p: Pass, e: Expr, here: string)

proc visitPlace(p: Pass, e: Expr, part: Part, here: string): bool =
  ## `e` is a place in another actor. True when nothing under it is left to see.
  if part.indices.len > 1: return false             # what leads to it is asked for
  let t = p.res.typeFor(e)
  if p.oneWord(t) and not part.inHeap:              # read directly
    p.readAnew(e, part.actor, here)
    for b in part.indices: p.visit(b.brArgs[0], here)
    return true
  if t != nil: p.ask(e, part)

proc visit(p: Pass, e: Expr, here: string) =
  ## Every read below `e` of an actor other than `here`.
  if e == nil: return
  if p.isLength(e):
    p.readAnew(e, p.partOf(e.receiver).actor, here)
    return
  if e.kind == exkBlock and e.id in restartSites:
    p.askReset(e)
    return
  let part = p.partOf(e)
  if part.actor notin ["", here] and p.answers(part.actor) and p.visitPlace(e, part, here): return
  for c in e.children: p.visit(c, here)
  let call = p.res.call(e)
  if call != nil and e.kind != exkBracket:
    for c in call.children: p.visit(c, here)

proc bodiesOf(p: Pass, d: Decl, inside: string) =
  let here = if d.kind == dkActor: d.name else: inside
  if d.kind notin {dkConst, dkActor}:       # an initialiser runs before any actor
    for body in d.ownExprs: p.visit(body, here)
  for c in d.childDecls:
    if c != nil: p.bodiesOf(c, here)

proc askActors*(res: Resolution, m: var Module) =
  ## Every read of another actor's text, list or record in `m` is a request.
  if res.actorNames.len == 0: return
  let p = Pass(res: res, m: m)
  for d in m.decls:
    if d != nil: p.bodiesOf(d, "")
  m.decls.add p.made

# --- the other side: the owner's stores (#424) ---------------------------------
# A word another thread reads directly is read with an atomic load, so the
# actor's own stores to it are atomic stores: a plain store beside it is a
# data race by the C11 memory model (and LLVM's, and ThreadSanitizer's), even
# where the hardware cannot tear the word. Only a store of the whole field is
# one: a length or a word inside a record is written inside a larger value.

proc storedField(res: Resolution, target: Expr, actor: string): string =
  ## `Actor.field` when `target` is the whole of an actor's field, or "". A
  ## bare name is a field of the actor it is written in; `Log.n` is Log's,
  ## written on Log's thread (TK-AC14), in a handler or a `restart`.
  if target == nil: return ""
  if target.kind == exkVar and actor != "" and res.isOwnerField(target):
    return actor & "." & target.name
  if target.kind == exkField and target.dotArg == nil and target.receiver != nil and
     target.receiver.kind == exkActorRef:
    return target.receiver.refName & "." & target.fieldName
  ""

proc markPeekedStores*(res: Resolution, m: Module) =
  ## After `askActors` has seen every module: each actor's stores to a field
  ## another thread reads directly.
  if res.peekedFields.len == 0: return
  for top in m.decls:
    if top == nil: continue
    let actor = if top.kind == dkActor: top.name else: ""
    for d in top.allUnder:
      for body in d.ownExprs:
        for n in body.nodes:
          if n.kind == exkAssign and not n.isDecl and
             res.storedField(n.target, actor) in res.peekedFields:
            res.markPeekedStore(n)
