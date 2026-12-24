# compiler/by_ref.nim
#
# A CONSUMED RECORD THAT COMES BACK IS PASSED BY REFERENCE. Tuck updates a
# value by handing it to a fn that returns the new one:
#
#     w = {w: w, id: 3} markHeld                       -> World
#     let a = {w: w, p: p} addTo                       -> {w: World, next: int}
#     w = a.w
#
# With values, each such call moves the whole record in and out again: a
# record of twelve Seqs is 300 bytes, copied up to four times a call. Where a
# body only ever threads the record it was given, that is an update in place,
# so it is made one here:
#
#     fn markHeld_ref(&w, id)            the body, writing through `w`
#     fn markHeld(w, id) -> World        what it was: calls the other
#
# and a call that hands the record over and takes it back calls the first.
#
# WHAT MAKES IT SOUND is that the ownership rules have already run
# (ownership_write): every hand-over is a move, written in the tree. The
# parameter's value is a TOKEN. The body may rename it (`var v = w`), hand it
# to another such fn, and return it, each time by a move, so exactly one name
# holds it at any point; every name that holds it is then one place, the
# caller's. A body that copies it whole, drops it, stores something else over
# it, or returns anything but it on some path keeps the ordinary form.
#
# The other fields of a returned record (`next`) come back through reference
# parameters of their own. Only numbers and `bool`: they own nothing and have
# a value to start from.
#
# Runs after the rules, on the tree every backend prints; each prints the
# reference its own way (`var T`, `^T`, `ref T`), from `Decl.refParams` and
# `Expr.refArgs`.
#
# NOT YET: a callee in another module, a generic fn, a body under
# `[recursion: N]`, a frame of a stackless task.
import std/[sets, tables]
import ast, ast_ops, ast_query
import resolution
import concurrency
from call_args import isPayloadCall
from typecheck_util import NumericNames
from twin_calls import markBuilt

const
  RefSuffix = "_ref"
  MinFields = 3    ## a smaller record moves in registers, as cheap as a pointer

type
  Threaded = object
    ## A fn that hands back the record it was given.
    d: Decl
    index: int            ## which parameter
    field: string         ## the field of the result it comes back in; "" = whole
    outs: seq[FieldDef]   ## the result's other fields
    ctor: Expr            ## a `{w: w, next: n} Next` of its body, or nil
    body: Decl            ## the by-reference form, once made

  Pass = object
    res: Resolution
    m: Module
    fns: OrderedTable[NodeId, Threaded]

  Names = object
    ## The names of one body that hold the token.
    holds: HashSet[string]                    ## the record itself
    results: Table[string, NodeId]            ## a result holding it: its callee

  Call = object
    ## A call that hands the token over: the call as printed and its callee.
    call: Expr
    fn: NodeId

# --- which fns, by their signature --------------------------------------------

proc recordFields(p: Pass, t: Type): seq[FieldDef] =
  ## The fields of a plain record type, or none.
  if t == nil or t.kind != tkNamed: return
  let d = p.m.findDecl(dkType, t.name)
  if d == nil or d.kind != dkType or d.typeBody == nil or
     d.typeBody.kind != tkRecord or d.generics.len > 0 or d.typeExternHeader != "" or
     p.m.hasInvariants(t.name): return
  d.typeBody.fields

proc startsFromZero(t: Type): bool =
  ## A type an out parameter may have: one with a literal to start from.
  t != nil and t.kind == tkNamed and
    (t.name in NumericNames or t.name == "bool")

proc sameName(a, b: Type): bool =
  a != nil and b != nil and a.kind == tkNamed and b.kind == tkNamed and
    a.name == b.name

proc plainFn(d: Decl): bool =
  ## An ordinary fn with a body of its own in this module.
  d.kind == dkFn and d.fnBody != nil and d.fnBody.kind == exkBlock and
    not d.isPending and not d.isMemo and not d.isInline and d.fnDepth == 0 and
    d.fnGenerics.len == 0 and not d.isImportedCopy and not d.isFrameDecl

proc bySignature(p: Pass, d: Decl): seq[Threaded] =
  ## `d` as a fn that hands back one of its consumed parameters, if its types
  ## allow it: the parameter's type is the result, or one field of it.
  if not d.plainFn or d.fnReturnType == nil: return
  let ret = p.recordFields(d.fnReturnType)
  for i, prm in d.fnParams:
    if prm.name notin d.ownedParams or p.recordFields(prm.typ).len < MinFields:
      continue
    if sameName(prm.typ, d.fnReturnType):
      return @[Threaded(d: d, index: i)]
    var found = Threaded(d: d, index: i)
    var fits = true
    for f in ret:
      if sameName(f.typ, prm.typ) and found.field == "": found.field = f.name
      elif startsFromZero(f.typ): found.outs.add f
      else: fits = false
    if fits and found.field != "": return @[found]

# --- the token in a body --------------------------------------------------------

proc partOf(e: Expr): string =
  ## `a.next`: the local whose field this reads, or "".
  if e != nil and e.kind == exkField and e.receiver != nil and
     e.receiver.kind == exkVar: e.receiver.name else: ""

proc heldBy(p: Pass, ns: Names, e: Expr): bool =
  ## Does `e` name the token: a local holding it, or a result's field?
  if e == nil: return false
  if e.kind == exkVar: return e.name in ns.holds
  e.partOf in ns.results and e.fieldName == p.fns[ns.results[e.partOf]].field

proc handedOver(p: Pass, ns: Names, e: Expr): bool =
  p.heldBy(ns, e) and e.movedOut

proc plainValue(p: Pass, a: Expr): bool =
  ## An argument passed as a copy of its bits on every backend.
  startsFromZero(p.res.typeFor(a))

proc readsHeld(p: Pass, ns: Names, e: Expr): bool =
  for n in e.printed(p.res):
    if p.heldBy(ns, n): return true

proc threadedCallOf(p: Pass, ns: Names, e: Expr): seq[Call] =
  ## `e` as a call that takes the token and gives it back, or none. What else
  ## it is given may read the record only as a number: a backend may pass
  ## anything larger by reference, and the body writes the record meanwhile.
  if e == nil: return
  let call = if e.kind == exkCall: e else: p.res.call(e)
  if call == nil or call.kind != exkCall: return
  let d = calleeDecl(p.res, p.m, call)
  if d == nil or d.id notin p.fns: return
  let fn = p.fns[d.id]
  if call.args.len != d.fnParams.len or call.isPayloadCall: return
  if not p.handedOver(ns, call.args[fn.index]): return
  for i, a in call.args:
    if i != fn.index and p.readsHeld(ns, a) and not p.plainValue(a): return
  @[Call(call: call, fn: d.id)]

proc collect(p: Pass, body: Expr, ns: var Names) =
  ## Every name the token is moved into, from the ones already known.
  var grew = true
  while grew:
    grew = false
    for s in body.nodes:
      if s.kind != exkAssign or not s.isDecl or s.target.kind != exkVar or
         s.target.name in ns.holds or s.target.name in ns.results: continue
      if p.handedOver(ns, s.assignVal):
        ns.holds.incl s.target.name
        grew = true
        continue
      for c in p.threadedCallOf(ns, s.assignVal):
        if p.fns[c.fn].field == "": ns.holds.incl s.target.name
        else: ns.results[s.target.name] = c.fn
        grew = true

proc constructed(p: Pass, fn: Threaded, e: Expr): seq[FieldInit] =
  ## The fields of `{w: w, next: n} Next`, when `e` builds the fn's result.
  if fn.field == "" or e == nil or e.kind != exkCall or e.callee == nil or
     e.callee.kind != exkVar or e.callee.name != fn.d.fnReturnType.name or
     e.args.len != 1 or e.args[0] == nil or e.args[0].kind != exkStruct: return
  if e.args[0].fields.len == fn.outs.len + 1: result = e.args[0].fields

type Allowed = HashSet[NodeId]
  ## The reads that hand the token on in a form the rewrite knows.

proc allowCall(p: Pass, ns: Names, e: Expr, ok: var Allowed): seq[Call] =
  result = p.threadedCallOf(ns, e)
  for c in result: ok.incl c.call.args[p.fns[c.fn].index].id

proc returnsIt(p: Pass, ns: Names, fn: Threaded, r: Expr, ok: var Allowed): bool =
  ## Does this `return` give the token back, in a form the rewrite knows?
  let v = r.returnVal
  if fn.field == "" and p.handedOver(ns, v):
    ok.incl v.id
    return true
  for c in p.allowCall(ns, v, ok):
    return sameName(p.fns[c.fn].d.fnReturnType, fn.d.fnReturnType)
  for f in p.constructed(fn, v):
    if f.name == fn.field:
      if not p.handedOver(ns, f.value): return false
      ok.incl f.value.id
      result = true

proc assignsIt(p: Pass, ns: Names, s: Expr, ok: var Allowed): bool =
  ## An assignment that involves the token's names: is it one the rewrite
  ## knows? Anything stored over the record itself must be the record.
  if p.handedOver(ns, s.assignVal) and s.target.kind == exkVar and
     s.target.name in ns.holds:
    ok.incl s.assignVal.id
    return not s.dropsOld
  let calls = if s.target.kind == exkVar: p.allowCall(ns, s.assignVal, ok)
              else: @[]
  for c in calls:
    return not s.dropsOld and
      (if p.fns[c.fn].field == "": s.target.name in ns.holds
       else: s.isDecl and s.target.name in ns.results)
  not p.heldBy(ns, s.target) and
    not (s.target.kind == exkVar and s.target.name in ns.results)

proc statements(body: Expr): seq[Expr] =
  ## Every statement that stands in a block.
  for b in body.nodes:
    if b.kind == exkBlock: result.add b.stmts

proc rootName(e: Expr): string =
  var r = e
  while r != nil and r.kind == exkField: r = r.receiver
  if r != nil and r.kind == exkVar: r.name else: ""

proc knows(ns: Names, name: string): bool =
  name in ns.holds or name in ns.results

proc emptied(n: Expr): string =
  ## The local a drop or a reset releases or empties (a part of), or "".
  case n.kind
  of exkDrop: n.dropped.rootName
  of exkReset: n.resetPlace.rootName
  else: ""

proc keepsHold(p: Pass, ns: Names, n: Expr): bool =
  ## Does `n`, by itself, leave the token where the rewrite expects it?
  case n.kind
  of exkAssign: n.target.kind == exkVar or n.target.rootName notin ns.results
  of exkDrop, exkReset: not ns.knows(n.emptied)
  of exkVar: n.name != "input"               # the payload, field by field
  of exkDefer, exkSelect: not p.readsHeld(ns, n)
  else: true

proc declaredOnce(ns: Names, body: Expr): bool =
  ## Does each of the token's names mean one local?
  var seen: HashSet[string]
  for n in body.nodes:
    if n.kind == exkAssign and n.isDecl and n.target.kind == exkVar and
       ns.knows(n.target.name) and seen.containsOrIncl(n.target.name): return false
  true

proc partsRead(ns: Names, body: Expr, res: Resolution): HashSet[NodeId] =
  ## The mentions of a result that are not a read of it whole: `a` in
  ## `a.next`, and where it is declared.
  for n in body.printed(res):
    if n.partOf in ns.results: result.incl n.receiver.id
    elif n.kind == exkAssign and n.target.kind == exkVar: result.incl n.target.id

proc onlyThreads(p: Pass, ns: Names, body: Expr, ok: Allowed): bool =
  ## Every other use of the token's names reads or writes PART of it in place.
  if not ns.declaredOnce(body): return false
  let parts = ns.partsRead(body, p.res)
  for n in body.printed(p.res):
    if not p.keepsHold(ns, n): return false
    if n.id in ok: continue
    if n.movedOut and p.heldBy(ns, n): return false
    if n.kind == exkVar and n.name in ns.results and n.id notin parts: return false
  true

proc tokenOf(p: Pass, fn: Threaded): Names =
  ## The names that hold `fn`'s record in its body.
  result.holds.incl fn.d.fnParams[fn.index].name
  p.collect(fn.d.fnBody, result)

proc threads(p: Pass, fn: Threaded): bool =
  ## Does the body give the token back on every path, and only thread it?
  let ns = p.tokenOf(fn)
  var ok: Allowed
  var returns = 0
  for s in fn.d.fnBody.statements:
    case s.kind
    of exkReturn:
      if not p.returnsIt(ns, fn, s, ok): return false
      inc returns
    of exkAssign:
      if not p.assignsIt(ns, s, ok): return false
    else: discard
  for n in fn.d.fnBody.nodes:
    if n.kind == exkReturn: dec returns      # one that stands elsewhere
    if n.kind == exkRaise: return false
  returns == 0 and fn.d.fnBody.stmts.len > 0 and p.onlyThreads(ns, fn.d.fnBody, ok)

# --- building the reference form --------------------------------------------------

proc local(p: Pass, name: string, t: Type, at: Expr): Expr =
  p.res.typed(Expr(span: at.span, kind: exkVar, name: name), t)

proc finished(e: Expr): Expr =
  ## A node built here: numbered, and known to call no moved twin.
  fillIdsIn(e)
  markBuilt(e)
  e

proc startAt(p: Pass, name: string, f: FieldDef, at: Expr): Expr =
  ## `var next = 0`: where a reference parameter's value arrives.
  let isBool = f.typ.name == "bool"
  let isFloat = f.typ.name in ["float", "f32", "f64"]
  let zero = p.res.typed(Expr(span: at.span, kind: exkLit,
    litKind: (if isBool: lkBool elif isFloat: lkFloat else: lkInt),
    litValue: (if isBool: "false" elif isFloat: "0.0" else: "0")), f.typ)
  finished(Expr(span: at.span, kind: exkAssign, isDecl: true, isMutable: true,
                declType: f.typ, target: p.local(name, f.typ, at),
                assignVal: zero))

proc refCall(p: Pass, fn: Threaded, token: Expr, args: seq[Expr],
             outs: seq[string], at: Expr): Expr =
  ## `f_ref(&token, args.., &outs..)`, a statement.
  result = Expr(span: at.span, kind: exkCall, argsExploded: true,
    callee: Expr(span: at.span, kind: exkVar, name: fn.d.name & RefSuffix))
  for i, a in args:
    if i == fn.index:
      result.refArgs.add i
      token.movedOut = false
      result.args.add token
    else: result.args.add a
  for i, f in fn.outs:
    result.refArgs.add result.args.len
    result.args.add p.local(outs[i], f.typ, at)
  result = finished(p.res.typed(result, Type(span: at.span, kind: tkNamed, name: "void")))
  p.res.resolveTo(result, fn.body)

proc outName(held: string, f: FieldDef): string =
  ## The local (or parameter) a result's other field arrives in.
  held & "ˑ" & f.name

type Rewrite = object
  p: Pass
  fn: Threaded             ## the fn whose body this is, when it has a token
  ns: Names
  token: string            ## the one name the record has in the new body

proc held(r: Rewrite, at: Expr): Expr =
  r.p.local(r.token, r.fn.d.fnParams[r.fn.index].typ, at)

proc renameUses(r: Rewrite, e: Expr) =
  ## Every name of the token is `token`; a result's other field is its local.
  for n in e.printed(r.p.res):
    let moved = n.movedOut
    if r.p.heldBy(r.ns, n):
      n[] = Expr(span: n.span, id: n.id, kind: exkVar, name: r.token)[]
      n.movedOut = moved
    elif n.partOf in r.ns.results:
      n[] = Expr(span: n.span, id: n.id, kind: exkVar,
                 name: n.receiver.name & "ˑ" & n.fieldName)[]

proc callInPlace(r: Rewrite, c: Call, outs: seq[string]): Expr =
  let fn = r.p.fns[c.fn]
  r.p.refCall(fn, r.held(c.call), c.call.args, outs, c.call)

proc giveBack(r: Rewrite, s: Expr): seq[Expr] =
  ## A `return` in the reference form: the other fields are stored through
  ## their parameters, and the record is where it was.
  var outs: seq[string]
  for f in r.fn.outs: outs.add outName(r.token, f)
  for c in r.p.threadedCallOf(r.ns, s.returnVal):
    result.add r.callInPlace(c, outs)
  for f in r.p.constructed(r.fn, s.returnVal):
    if f.name == r.fn.field: continue
    for o in r.fn.outs:
      if o.name == f.name:
        result.add finished(Expr(span: s.span, kind: exkAssign,
          target: r.p.local(outName(r.token, o), o.typ, s), assignVal: f.value))
  s.returnVal = nil
  result.add s

proc inPlace(r: Rewrite, s: Expr): seq[Expr] =
  ## One statement of the body, in the reference form.
  if s.kind == exkReturn: return r.giveBack(s)
  if s.kind != exkAssign or s.target.kind != exkVar: return @[s]
  if r.p.handedOver(r.ns, s.assignVal): return @[]      # the same place already
  let calls = r.p.threadedCallOf(r.ns, s.assignVal)
  if calls.len == 0: return @[s]
  let fn = r.p.fns[calls[0].fn]
  var outs: seq[string]
  for f in fn.outs:
    outs.add outName(s.target.name, f)
    result.add r.p.startAt(outs[^1], f, s)
  result.add r.callInPlace(calls[0], outs)

proc rewriteBlocks(body: Expr, change: proc (s: Expr): seq[Expr]) =
  var blocks: seq[Expr]
  for b in body.nodes:
    if b.kind == exkBlock: blocks.add b
  for b in blocks:
    var stmts: seq[Expr]
    for s in b.stmts: stmts.add change(s)
    b.stmts = stmts

proc refDecl(p: Pass, fn: Threaded): Decl =
  ## The declaration of the reference form; its body is moved in later, when
  ## every one of them can be named.
  let d = fn.d
  let token = d.fnParams[fn.index].name
  result = Decl(span: d.span, kind: dkFn, id: newNodeId(),
                name: d.name & RefSuffix, fnParams: d.fnParams,
                fnEffects: d.fnEffects)
  for q in d.ownedParams:
    if q != token: result.ownedParams.add q
  result.refParams.add token
  for f in fn.outs:
    result.fnParams.add Param(name: outName(token, f), typ: f.typ, span: d.span)
    result.refParams.add outName(token, f)
  p.res.indexDecl(result)

proc callThrough(p: Pass, fn: Threaded): Expr =
  ## The body `f` keeps: call the reference form on its own parameter, and
  ## return what it was given.
  let d = fn.d
  let at = d.fnBody
  let prm = d.fnParams[fn.index]
  var args: seq[Expr]
  for q in d.fnParams:
    let a = p.local(q.name, q.typ, at)
    a.movedOut = q.name in d.ownedParams
    args.add a
  var stmts: seq[Expr]
  var outs: seq[string]
  for f in fn.outs:
    outs.add outName(prm.name, f)
    stmts.add p.startAt(outs[^1], f, at)
  stmts.add p.refCall(fn, p.local(prm.name, prm.typ, at), args, outs, at)
  var value = p.local(prm.name, prm.typ, at)
  value.movedOut = true
  if fn.field != "":
    let ctor = p.res.freshCopy(fn.ctor)
    for f in ctor.args[0].fields.mitems:
      if f.name == fn.field: f.value = value
      else: 
        for o in fn.outs:
          if o.name == f.name:
            f.value = p.local(outName(prm.name, o), o.typ, at)
    value = ctor
  stmts.add Expr(span: at.span, kind: exkReturn, returnVal: value)
  finished(Expr(span: at.span, kind: exkBlock, stmts: stmts))

# --- calls from a body that keeps its record -----------------------------------------

proc writesPart(n: Expr, name: string): bool =
  n.kind == exkAssign and n.target.kind == exkField and n.target.rootName == name

proc onlyParts(p: Pass, body: Expr, name: string, fn: Threaded): bool =
  ## Is the result `name` used only field by field, its record only once?
  var records, whole = 0
  for n in body.printed(p.res):
    if n.emptied == name or n.writesPart(name): return false
    if n.kind == exkVar and n.name == name: inc whole
    if n.partOf == name:
      dec whole
      if n.fieldName == fn.field: inc records
  records == 1 and whole == 1       # the one left is its declaration

proc storesLocal(p: Pass, s: Expr): bool =
  ## `w = ..` over a local that holds nothing to drop.
  s != nil and s.kind == exkAssign and not s.isDecl and not s.dropsOld and
    s.target.kind == exkVar and not p.res.isOwnerField(s.target)

proc updatesLocal(p: Pass, s: Expr): bool =
  ## `w = f(w, ..)`, nothing dropped: the local is updated where it is.
  if not p.storesLocal(s): return false
  let ns = Names(holds: [s.target.name].toHashSet)
  for c in p.threadedCallOf(ns, s.assignVal):
    return p.fns[c.fn].field == ""

proc takesBack(p: Pass, body, s, next: Expr): seq[Call] =
  ## `let a = f(w, ..)` and then `w = a.w`: the call, when `a` is otherwise
  ## read only for its other fields.
  if not p.storesLocal(next) or s.kind != exkAssign or not s.isDecl or
     s.target.kind != exkVar: return
  let v = next.assignVal
  if v.partOf != s.target.name or not v.movedOut: return
  for c in p.threadedCallOf(Names(holds: [next.target.name].toHashSet), s.assignVal):
    let fn = p.fns[c.fn]
    if fn.field == v.fieldName and p.onlyParts(body, s.target.name, fn):
      return @[c]

proc readOuts(p: Pass, body: Expr, name: string) =
  ## `a.next` is the local the call stored it in.
  for n in body.printed(p.res):
    if n.partOf == name:
      n[] = Expr(span: n.span, id: n.id, kind: exkVar,
                 name: name & "ˑ" & n.fieldName)[]

proc updateLocals(p: Pass, body: Expr) =
  ## Every call that hands a local over and takes it back, by reference.
  var blocks: seq[Expr]
  for b in body.nodes:
    if b.kind == exkBlock: blocks.add b
  for b in blocks:
    var i = 0
    while i < b.stmts.len:
      let s = b.stmts[i]
      let next = if i + 1 < b.stmts.len: b.stmts[i + 1] else: nil
      if p.updatesLocal(s):
        let ns = Names(holds: [s.target.name].toHashSet)
        let c = p.threadedCallOf(ns, s.assignVal)[0]
        b.stmts[i] = p.refCall(p.fns[c.fn], c.call.args[p.fns[c.fn].index],
                               c.call.args, @[], s)
      for c in p.takesBack(body, s, next):
        let fn = p.fns[c.fn]
        var made: seq[Expr]
        var outs: seq[string]
        for f in fn.outs:
          outs.add outName(s.target.name, f)
          made.add p.startAt(outs[^1], f, s)
        made.add p.refCall(fn, c.call.args[fn.index], c.call.args, outs, s)
        b.stmts = b.stmts[0 ..< i] & made & b.stmts[i + 2 .. ^1]
        p.readOuts(body, s.target.name)
        i += made.len - 1
      inc i

# --- the pass --------------------------------------------------------------------------

proc keepOnlyThreading(p: var Pass) =
  ## A fn threads its record only if the fns it hands it to do, so one that
  ## does not takes its callers with it: until nothing changes.
  var changed = true
  while changed:
    changed = false
    var gone: seq[NodeId]
    for id, fn in p.fns:
      if not p.threads(fn): gone.add id
    for id in gone:
      p.fns.del id
      changed = true

proc findCtors(p: var Pass) =
  ## How each result type is built, from a body that builds one. Fns that only
  ## hand each other's results on never do; with none in sight they are left.
  var ctors: Table[string, Expr]
  for fn in p.fns.values:
    for s in fn.d.fnBody.statements:
      if s.kind == exkReturn and p.constructed(fn, s.returnVal).len > 0:
        ctors[fn.d.fnReturnType.name] = p.res.freshCopy(s.returnVal)
  var gone: seq[NodeId]
  for id, fn in p.fns.mpairs:
    if fn.field == "": continue
    fn.ctor = ctors.getOrDefault(fn.d.fnReturnType.name)
    if fn.ctor == nil: gone.add id
  for id in gone: p.fns.del id

proc makeRefForms(p: var Pass) =
  ## The reference form of every fn that threads its record, beside it.
  var names: Table[NodeId, Names]
  for id, fn in p.fns.mpairs:
    names[id] = p.tokenOf(fn)
    fn.body = p.refDecl(fn)
  for id, fn in p.fns:
    let r = Rewrite(p: p, fn: fn, ns: names[id],
                    token: fn.d.fnParams[fn.index].name)
    rewriteBlocks(fn.d.fnBody, proc (s: Expr): seq[Expr] = r.inPlace(s))
    r.renameUses(fn.d.fnBody)
    fn.body.fnBody = fn.d.fnBody
    fn.d.fnBody = p.callThrough(fn)

proc passByReference*(res: Resolution, m: var Module) =
  ## Every fn of `m` that threads a record gets a form that updates it in
  ## place, and every call that can use it does.
  var p = Pass(res: res, m: m)
  for d in m.decls:
    if d == nil: continue
    for fn in p.bySignature(d): p.fns[d.id] = fn
  if p.fns.len == 0: return
  p.keepOnlyThreading()
  p.findCtors()
  p.keepOnlyThreading()
  if p.fns.len == 0: return
  p.makeRefForms()
  var decls: seq[Decl]
  for d in m.decls:
    decls.add d
    if d != nil and d.id in p.fns: decls.add p.fns[d.id].body
  m.decls = decls
  declsChanged()
  for d in m.allFnsAndTasks:
    if d != nil and d.fnBody != nil and not d.isFrameDecl: p.updateLocals(d.fnBody)
