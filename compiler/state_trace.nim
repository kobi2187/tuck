# compiler/state_trace.nim — which states can this value be in?
#
# The question behind every check of `transitions:` (spec 4.4b): for a sum type
# T, the variants an expression can give. A construction gives one, a place
# what is known of it, a value `if` or `match` what its branches give, and a
# call what the callee returns FOR THE STATES IT IS HANDED: `{c: c} step` with
# `c` Closed is only what `step` does with a closed connection.
#
# A callee is followed through its own body, with its own names, on the walk
# every other flow check uses (`flow_walk`). The scan this replaced read a
# callee's `return c` with the CALLER's `c`, so `c = {c: d} same` took c's own
# state for d's, and it did not end on a fn that calls itself (A214, A215).
#
# The state may sit inside a record: `path` says where, `c` for a `Box`'s
# connection and "" for the value itself, so `b = {b: b} bump` is followed to
# what `bump` leaves in `b.c`.
#
# Only fns of the module being checked are followed. A signature that states
# its result (`-> Conn.Authed | Conn.Closed`) says more, for a fn of any module:
# the result is one of those, and, when one param is of the type, a state that
# param's leads to (returning a state is a move, ruling S4;
# `typecheck_stated` holds the body to it). Any other call gives every variant,
# as does whatever is not understood. "Every variant" is always a safe
# answer: a move is legal only when every variant it can give is reachable.
#
# The caller's places are the checker's to know, so `statesOf` asks for them
# through `placeStates(places, e, path)` (an empty answer is "not known") and
# `binds(places, name)`, found by `mixin`. It needs nothing else of the
# checker and sits below it.
#
# WHICH ONE. A type may say what makes a value this one and not another
# (`identity:`, spec 4.4c). A move then asks more: is what comes back still the
# same thing? So while one place is followed, a state also carries a mark for
# each identity field that did NOT come from that place: `Authed!link` is an
# Authed with another link. The place starts with no mark, every other value
# with all of them. `Tracer.ids` is empty when nobody asks, and then no state
# is marked.
import tables, sets, strutils, sequtils
import ast, ast_ops, flow_walk, resolution
import call_args, module_ids
from ast_query import implicitTailValue, memberCallDecl, alternatives

type
  StateNames* = seq[string]

  RecordInfo* = object
    ## A record type that holds the state somewhere.
    fields*: Table[string, string]   ## its fields' type names
    paths*: seq[string]              ## where the state is: `c`, `box.c`
  Records* = ref Table[string, RecordInfo]

  Edges* = seq[tuple[frm, to: string]]   ## the type's `transitions:`

  Identity* = Table[string, seq[string]]
    ## The identity fields each variant has.

  ReturnSite* = tuple[value: Expr, states: StateNames]
    ## A value a body returns, and what it can be.

  Given = seq[tuple[path: string, states: StateNames]]
    ## What a param is handed: its states, by where in it they are.

  Active = tuple[key: string, soFar: StateNames]
    ## A call being followed, and what it is known to give so far: a fn that
    ## reaches itself is answered with that, and followed again while it grows.

  Tracer* = ref object
    m: Module
    typ: string              ## the sum type's name
    all: StateNames          ## its variants
    ids: Identity            ## empty unless identity is followed
    unknown: StateNames      ## any variant, of any other thing
    edges: Edges
    records: Records         ## the record types that hold it
    allPaths: seq[string]    ## every path of theirs, and "" for the value
    active: seq[Active]
    reached: int             ## the outermost open call an answer drew on
    memo: Table[string, StateNames]   ## answers that drew on none

  Locals = object
    ## What a callee's own names can be at one point of its body. A name that
    ## is not here can be anything.
    dead: bool
    known: Table[string, StateNames]
    names: ref HashSet[string]   ## every name the callee binds
    typed: ref Table[string, string]  ## those that hold a record, and which

  BodyWalk = object
    fs: FlowState[Locals]
    t: Tracer
    path: string             ## where in the returned value the state is
    twice: HashSet[string]   ## bound more than once: which one is not followed
    tails: seq[Expr]         ## the values the body can fall off its end with
    returned: seq[ReturnSite]

const
  MaxFollowed = 12           ## calls deep; past it, every variant
  Mark = '!'
  Same = "="                 ## the path at which a plain value is known to be
                             ## an identity field of the place followed

proc bare*(state: string): string =
  ## The state without its marks.
  let at = state.find(Mark)
  if at < 0: state else: state[0 ..< at]

proc bare*(states: StateNames): StateNames = states.mapIt(it.bare).deduplicate

proc marks(state: string): seq[string] = state.split(Mark)[1 .. ^1]

proc isOther*(state, field: string): bool = field in state.marks
  ## Is `field` of a value in `state` not the one of the place followed?

proc marked(ids: Identity, state: string, fields: seq[string]): string =
  ## `state`, with a mark for those of `fields` that it has.
  result = state
  for f in ids.getOrDefault(state.bare):
    if f in fields and not state.isOther(f): result.add Mark & f

proc ofAnother*(ids: Identity, states: StateNames): StateNames =
  ## The same states, of a thing that is not the one followed.
  states.mapIt(ids.marked(it, ids.getOrDefault(it.bare)))

proc samePath*(field: string): string = Same & field
  ## Where a place that is no state but the identity `field` itself is noted.

proc newTracer*(m: Module, typ: string, variants: StateNames, edges: Edges,
                records: Records, ids = default(Identity)): Tracer =
  ## Follows values of the sum type `typ` in the module `m`, alone or inside
  ## one of `records`; with `ids`, which one they are as well.
  result = Tracer(m: m, typ: typ, all: variants, edges: edges,
                  ids: ids, unknown: ids.ofAnother(variants), records: records,
                  allPaths: @[""], reached: high(int))
  for info in records[].values:
    for p in info.paths:
      if p notin result.allPaths: result.allPaths.add p

proc under*(root, path: string): string =
  ## The place at `path` in `root`.
  if path == "": root elif root == "": path else: root & "." & path

proc splitHead(path: string): tuple[head, rest: string] =
  let dot = path.find('.')
  if dot < 0: (path, "") else: (path[0 ..< dot], path[dot + 1 .. ^1])

proc addNew(acc: var StateNames, more: StateNames) =
  for s in more:
    if s notin acc: acc.add s

# --- the walk's state ------------------------------------------------------

proc isDead(s: Locals): bool = s.dead
proc deadOf(t: typedesc[Locals]): Locals = Locals(dead: true)
proc sameAs(a, b: Locals): bool = a.dead == b.dead and a.known == b.known

proc join(a, b: Locals): Locals =
  ## Known after two paths meet: only what both know, and all of it.
  if a.dead: return b
  if b.dead: return a
  result.names = a.names
  result.typed = a.typed
  for k, v in a.known:
    if b.known.hasKey(k):
      var both = v
      both.addNew b.known[k]
      result.known[k] = both

proc placePath*(e: Expr): string =
  ## A name, or a field path of names (`w.c`, `r.value.c`), as text; "" for
  ## anything read afresh each time: a call, an index, or a field reached
  ## through a slab reference, whose cell others can write.
  if e == nil: return ""
  if e.kind == exkVar: return e.name
  if e.kind != exkField or semLayer.slabDerefOf(e) != nil: return ""
  let root = placePath(e.receiver)
  if root == "": "" else: root & "." & e.fieldName

proc placeStates(s: Locals, e: Expr, path: string): StateNames =
  let place = placePath(e)
  if place == "": @[] else: s.known.getOrDefault(under(place, path))

proc binds(s: Locals, name: string): bool = s.names != nil and name in s.names[]

# --- calls -----------------------------------------------------------------

proc statesOf*[P](t: Tracer, places: P, e: Expr, path = ""): StateNames

proc named(t: Type): string =
  ## The name a type is written as, or "".
  if t != nil and t.kind == tkNamed: t.name else: ""

proc pathsIn(t: Tracer, typ: Type): seq[string] =
  ## Where a value of the type `typ` holds the state.
  if typ == nil or typ.kind != tkNamed: @[]
  elif typ.name == t.typ: @[""]
  else: t.records[].getOrDefault(typ.name).paths

proc fnNamed(t: Tracer, name: string): Decl =
  ## The module's own fn of that name, or nil.
  for d in t.m.decls:
    if d != nil and d.kind == dkFn and d.name == name: return d

proc importedFn(t: Tracer, c: Expr): Decl =
  ## The fn of another module that `f` or `mod::f` names, or nil; nil too when
  ## two imports offer one.
  if c.kind == exkQualified: return semLayer.programFn(callKey(c))
  for d in t.m.decls:
    if d == nil or d.kind != dkImport: continue
    let f = semLayer.fnBodies.getOrDefault(nameOf(d.importTarget) & "::" & c.name,
              semLayer.externs.getOrDefault(nameOf(d.importTarget) & "::" & c.name))
    if f == nil or f == result: continue
    if result != nil: return nil
    result = f

proc calleeText(e: Expr): string =
  ## The name a call is written with, or "".
  if e == nil: ""
  elif e.kind == exkVar: e.name
  elif e.kind == exkQualified: e.qualName
  else: ""

proc recordOf(t: Tracer, s: Locals, e: Expr): string =
  ## The record type the callee's place `e` holds, or "" when not known.
  if e == nil or s.typed == nil: ""
  elif e.kind == exkVar: s.typed[].getOrDefault(e.name)
  elif e.kind == exkField:
    t.records[].getOrDefault(t.recordOf(s, e.receiver)).fields.getOrDefault(e.fieldName)
  else: ""

proc isRecord(t: Tracer, name: string): bool = t.records[].hasKey(name)
  ## Is `name` a record type that holds the state?

proc valueRecord(t: Tracer, s: Locals, e: Expr): string =
  ## The record type of a value in a body that may not be checked yet, or "".
  if e == nil: return ""
  case e.kind
  of exkVar, exkField: t.recordOf(s, e)
  of exkCombinator: (if e.comb == ckWith: t.valueRecord(s, e.combRecv) else: "")
  of exkCall:
    let name = e.callee.calleeText
    if t.isRecord(name): return name
    let f = t.fnNamed(name)
    if f == nil: "" else: f.fnReturnType.named
  else: ""     # not a gap: any other value's type is not known here

proc valueType[P](t: Tracer, places: P, e: Expr): Type =
  ## The type of a value, as far as `argOf` asks: nil when it is not known.
  when P is Locals:
    if placeStates(places, e, "").len > 0:
      return Type(span: e.span, kind: tkNamed, name: t.typ)
    let name = t.valueRecord(places, e)
    if name == "": return nil
    result = Type(span: e.span, kind: tkRecord)
    for f in t.records[][name].fields.keys: result.fields.add FieldDef(name: f)
  else:
    result = semLayer.typeFor(e)
    if t.isRecord(result.named):
      let fields = t.records[][result.named].fields
      result = Type(span: e.span, kind: tkRecord)
      for f in fields.keys: result.fields.add FieldDef(name: f)

proc calleeOf[P](t: Tracer, places: P, call: Expr): Decl =
  ## The fn a call reaches, of this module or another, or nil. A name bound
  ## here is a fn held in a variable, and says nothing.
  mixin binds
  let c = call.callee
  if c == nil or c.kind == exkVar and binds(places, c.name): return nil
  # The checker's answer where it has one; a body it has not reached yet is
  # read by name.
  result = semLayer.declFor(call)
  if result == nil: result = memberCallDecl(semLayer, t.m, call)
  if result == nil and c.kind == exkVar: result = t.fnNamed(c.name)
  if result == nil and c.kind in {exkVar, exkQualified}: result = t.importedFn(c)
  if result != nil and result.kind != dkFn: result = nil

proc argOf*(call: Expr, params: seq[Param], i: int, typ: Type): Expr =
  ## What `call` gives the param `i` of `params`, or nil when that is not plain.
  ## `typ` is the type of a lone argument that is no literal: a record that
  ## has a field of the param's name is taken apart into the params.
  let p = params[i]
  result = writtenArg(semLayer, call, params, i)
  if result == nil or call.args.len != 1 or isPayloadCall(call) or
     call.argsExploded: return
  if typ == nil: return nil
  if typ.kind == tkRecord and typ.fields.anyIt(it.name == p.name):
    result = Expr(span: result.span, kind: exkField, receiver: result,
                  fieldName: p.name)

proc fnResult(t: Tracer, d: Decl, given: seq[Given], path: string): StateNames

proc isSame[P](t: Tracer, places: P, v: Expr, field: string): bool =
  ## Is `v` the identity `field` of the place followed: read from it, or from
  ## what a step that kept it made of it, or a name given that?
  mixin placeStates
  if v == nil or v.kind notin {exkVar, exkField}: return false
  if placeStates(places, v, samePath(field)).len > 0: return true
  if v.kind != exkField or v.fieldName != field: return false
  let states = t.statesOf(places, v.receiver)
  states.len > 0 and not states.anyIt(it.isOther(field))

proc identityIn[P](t: Tracer, places: P, v: Expr): Given =
  ## The identity fields that `v`, a value of any type, is known to be.
  var seen: seq[string]
  for fields in t.ids.values:
    for f in fields:
      if f in seen: continue
      seen.add f
      if t.isSame(places, v, f): result.add (samePath(f), @[Same])

proc handed[P](t: Tracer, places: P, p: Param, arg: Expr): Given =
  ## What the argument `arg` gives the param `p`; anything when it is nil.
  for path in t.pathsIn(p.typ):
    var states = if arg == nil: t.unknown else: t.statesOf(places, arg, path)
    # A state the param does not take is refused at the call.
    if path == "" and p.typ.states.len > 0:
      states = states.filterIt(it.bare in p.typ.states)
      if states.len == 0: states = t.ids.ofAnother(p.typ.states)
    result.add (path, states)
  result.add t.identityIn(places, arg)

proc fieldOf*(payload: Expr, name: string): Expr =
  ## The value a payload literal gives `name`, or nil.
  if payload != nil and payload.kind == exkStruct:
    for f in payload.fields:
      if f.name == name: return f.value

proc partStates[P](t: Tracer, places: P, payload: Expr, path: string): StateNames =
  ## The state at `path` of a record built from `payload`.
  let (head, rest) = splitHead(path)
  t.statesOf(places, payload.fieldOf(head), rest)

proc variantNamed*(t: Tracer, e: Expr): string =
  ## `X` when `e` is the variant `T.X` of the type followed, else "".
  if e != nil and e.kind == exkField and e.receiver != nil and
     e.receiver.kind == exkVar and e.receiver.name == t.typ: e.fieldName
  else: ""

proc soleParam*(d: Decl, typ: string): int =
  ## The one param of `d` that is a `typ`, or -1.
  result = -1
  for i, p in d.fnParams:
    if p.typ == nil or p.typ.kind != tkNamed or p.typ.name != typ: continue
    if result >= 0: return -1
    result = i

proc leadsTo*(t: Tracer, frm, to: string): bool = frm == to or (frm, to) in t.edges
  ## May a value in `frm` be in `to` next?

proc statedResult(t: Tracer, d: Decl, given: seq[Given]): StateNames =
  ## What the signature says `d` returns for these params.
  result = d.fnReturnType.states
  let i = d.soleParam(t.typ)
  if i < 0 or i >= given.len or given[i].len != 1: return
  var near: StateNames
  for to in result:
    if given[i][0].states.anyIt(t.leadsTo(it.bare, to)): near.add to
  if near.len > 0: result = near

proc statedUnread(t: Tracer, d: Decl, given: seq[Given]): StateNames =
  ## The same of a fn whose body is not followed. Its own module held it to
  ## giving back the thing it was given, so what comes back is that one.
  let i = d.soleParam(t.typ)
  if i < 0 or i >= given.len or given[i].len != 1:
    return t.ids.ofAnother(t.statedResult(d, given))
  var other: seq[string]
  for s in given[i][0].states: other.add s.marks
  t.statedResult(d, given).mapIt(t.ids.marked(it, other))

proc callResult(t: Tracer, d: Decl, given: seq[Given], path: string): StateNames =
  ## What a call of `d` gives, by its body, its signature, or both.
  if path notin t.pathsIn(d.fnReturnType): return t.unknown
  let states = path == "" and d.fnReturnType.states.len > 0
  if d.fnBody == nil or not t.m.decls.anyIt(it == d):
    return if states: t.statedUnread(d, given) else: t.unknown
  result = t.fnResult(d, given, path)
  if states:
    let stated = t.statedResult(d, given)
    result = result.filterIt(it.bare in stated)
    if result.len == 0: result = t.statedUnread(d, given)

proc builtAs[P](t: Tracer, places: P, state: string, call: Expr): string =
  ## `{link: l} Conn.Open`: that state, of the thing whose link `l` is.
  if call.callee.ctorUnsafe: return state
  let payload = if call.args.len == 1: call.args[0] else: nil
  t.ids.marked(state, t.ids.getOrDefault(state).filterIt(
    not t.isSame(places, payload.fieldOf(it), it)))

proc callStates[P](t: Tracer, places: P, call: Expr, path: string): StateNames =
  let c = call.callee
  let built = t.variantNamed(c)
  if built != "" and path == "": return @[t.builtAs(places, built, call)]
  let name = c.calleeText
  if path != "" and call.args.len == 1 and t.records[].hasKey(name):
    return t.partStates(places, call.args[0], path)
  let d = t.calleeOf(places, call)
  if d == nil: return t.unknown
  let lone = if call.args.len == 1: t.valueType(places, call.args[0]) else: nil
  var given: seq[Given]
  for i, p in d.fnParams:
    given.add t.handed(places, p, call.argOf(d.fnParams, i, lone))
  t.callResult(d, given, path)

proc nameStates[P](t: Tracer, places: P, e: Expr, path: string): StateNames =
  ## A bare name that is no known place: a call of a fn given nothing.
  let d = t.calleeOf(places, Expr(span: e.span, kind: exkCall, callee: e))
  result = if d != nil and d.fnParams.len == 0: t.callResult(d, @[], path)
           else: t.unknown

proc receiverArg(t: Tracer, s: Locals, e: Expr, d: Decl): Expr =
  ## `b.bump`: `b`, when it is `bump`'s first param as it stands and not a
  ## record whose fields are its params. A body not checked yet has no other
  ## record of which it is.
  if d.fnParams.len == 0 or d.fnParams[0].typ.named == "": return nil
  let want = d.fnParams[0].typ.name
  if want == t.typ and s.placeStates(e.receiver, "").len > 0: e.receiver
  elif t.recordOf(s, e.receiver) == want: e.receiver
  else: nil

proc postfixStates[P](t: Tracer, places: P, e: Expr, path: string): StateNames =
  ## `x.name` that is no known place: a call written after its argument, or a
  ## field of a value that has no name.
  if semLayer.hasCall(e): return t.statesOf(places, semLayer.call(e), path)
  when P is Locals:
    let d = t.calleeOf(places, Expr(span: e.span, kind: exkCall,
              callee: Expr(span: e.span, kind: exkVar, name: e.fieldName)))
    if d != nil:
      let first = t.receiverArg(places, e, d)
      if first == nil or d.fnParams.len > 1 and e.dotArg == nil: return t.unknown
      var given: seq[Given]
      for i, p in d.fnParams:
        given.add t.handed(places, p, if i == 0: first else: e.dotArg.fieldOf(p.name))
      return t.callResult(d, given, path)
  if placePath(e) != "" or e.receiver == nil: return t.unknown
  if semLayer.slabDerefOf(e) != nil: return t.unknown
  t.statesOf(places, e.receiver, under(e.fieldName, path))

proc armStates(t: Tracer, subject: StateNames, arms: seq[MatchArm],
               i: int): StateNames =
  ## The states arm `i` can see: those it names, or what the arms before it
  ## left. Empty when none of the subject's gets there.
  proc named(a: MatchArm): seq[string] =
    for p in a.pattern.alternatives:
      if p.kind != pkVar: continue
      let n = p.name
      let bare = if n.startsWith(t.typ & "."): n[t.typ.len + 1 .. ^1] else: n
      if bare in t.all: result.add bare
  let mine = named(arms[i])
  if mine.len > 0: return subject.filterIt(it.bare in mine)
  let before = arms[0 ..< i].mapIt(named(it)).concat
  subject.filterIt(it.bare notin before)

proc branchStates[P](t: Tracer, places: P, e: Expr, path: string): StateNames =
  ## A value `if` or `match`: what any of its branches gives.
  if e.kind == exkIf:
    result = t.statesOf(places, e.thenBranch, path)
    result.addNew t.statesOf(places, e.elseBranch, path)
  else:
    for a in e.arms: result.addNew t.statesOf(places, a.body, path)
    if result.len == 0: result = t.unknown

proc withStates[P](t: Tracer, places: P, e: Expr, path: string): StateNames =
  ## `b with {c: v}`: the fields it names are new, the others are `b`'s.
  if e.comb != ckWith: return t.unknown
  if e.combArg.fieldOf(splitHead(path).head) != nil:
    t.partStates(places, e.combArg, path)
  else: t.statesOf(places, e.combRecv, path)

proc statesOf*[P](t: Tracer, places: P, e: Expr, path = ""): StateNames =
  ## The variants of the type followed that `e`, or what `e` holds at `path`,
  ## can be.
  mixin placeStates
  if e == nil: return t.unknown
  case e.kind
  of exkCall: t.callStates(places, e, path)
  of exkVar, exkField:
    if path == "" and t.variantNamed(e) != "": return @[t.variantNamed(e)]
    let known = placeStates(places, e, path)
    if known.len > 0: known
    elif e.kind == exkVar: t.nameStates(places, e, path)
    else: t.postfixStates(places, e, path)
  of exkIf, exkMatch: t.branchStates(places, e, path)
  of exkCombinator: t.withStates(places, e, path)
  of exkStruct: (if path == "": t.unknown else: t.partStates(places, e, path))
  else: t.unknown # not a gap: a classifier, whose safe answer is every variant

# --- following a body ------------------------------------------------------

type NamesBound = object
  all: ref HashSet[string]
  twice: HashSet[string]

proc add(b: var NamesBound, name: string) =
  if name != "" and b.all[].containsOrIncl(name): b.twice.incl name

proc add(b: var NamesBound, p: Pattern) =
  if p == nil: return
  case p.kind
  of pkVar, pkBind: b.add p.name
  of pkTuple:
    for q in p.elems: b.add q
  of pkTypeTest: b.add p.bindAs
  else: discard

proc namesState(t: Tracer, p: Pattern): bool =
  ## Does a match pattern name a variant, which it tests and does not bind?
  p != nil and p.kind in {pkVar, pkBind} and p.name.split('.')[^1] in t.all

proc namesBound(t: Tracer, d: Decl): NamesBound =
  ## The names the fn binds, params included, and those it binds twice.
  new result.all
  for p in d.fnParams: result.add p.name
  for n in d.fnBody.nodes:
    case n.kind
    of exkAssign:
      if n.isDecl and n.target != nil and n.target.kind == exkVar:
        result.add n.target.name
    of exkFor: result.add n.iter
    of exkSelect:
      for a in n.selArms:
        for p in a.binding: result.add p.name
    of exkMatch:
      for a in n.arms:
        if not t.namesState(a.pattern): result.add a.pattern
    else: discard

proc recordTypes(t: Tracer, d: Decl): ref Table[string, string] =
  ## The names of `d` that hold a record with the state in it, and which.
  new result
  let s = Locals(typed: result)
  for p in d.fnParams:
    if t.isRecord(p.typ.named): result[p.name] = p.typ.named
  for n in d.fnBody.nodes:
    if n.kind != exkAssign or not n.isDecl or n.target.kind != exkVar: continue
    let typ = if n.declType != nil: n.declType.named else: t.valueRecord(s, n.assignVal)
    if t.isRecord(typ): result[n.target.name] = typ

proc forget(s: var Locals, place: string) =
  ## `place` was written: nothing of it is known.
  var gone: seq[string]
  for k in s.known.keys:
    if k == place or k.startsWith(place & "."): gone.add k
  for k in gone: s.known.del k

proc give(w: BodyWalk, s: var Locals, place: string, given: Given) =
  ## `place` holds a new value, in these states.
  s.forget place
  if place.splitHead.head in w.twice: return
  for (path, states) in given:
    if states.len > 0: s.known[under(place, path)] = states

proc holds(w: BodyWalk, s: Locals, v: Expr): Given =
  ## The states of `v`, wherever a value here can hold one. One that can be
  ## any is not worth a note inside a record, whose type is not known here.
  for path in w.t.allPaths:
    let states = w.t.statesOf(s, v, path)
    if path == "" or states.len < w.t.all.len or states != w.t.unknown:
      result.add (path, states)
  result.add w.t.identityIn(s, v)

proc sites(w: BodyWalk, s: Locals, v: Expr): ReturnSite = (v, w.t.statesOf(s, v, w.path))

proc mutated(w: BodyWalk, s: Locals, base: Expr, st: ChainStep, d: Decl): Given =
  ## What `base ..d {..}` leaves in `base`.
  var given: seq[Given]
  for i, p in d.fnParams:
    given.add w.t.handed(s, p, if i == 0: base else: st.arg.fieldOf(p.name))
  if given.len > 0:
    for path in w.t.pathsIn(d.fnReturnType):
      result.add (path, w.t.callResult(d, given, path))

proc chain(w: BodyWalk, e: Expr, s: var Locals) =
  ## `c ..step {..} ..field {v}`: each step in turn.
  let place = placePath(e.base)
  if place == "": return
  let fields = w.t.records[].getOrDefault(w.t.recordOf(s, e.base)).fields
  for st in e.steps:
    let name = if st.target != nil and st.target.kind == exkVar: st.target.name else: ""
    if fields.hasKey(name) and st.arg != nil and st.arg.kind == exkStruct and
       st.arg.fields.len == 1:
      w.give(s, under(place, name), w.holds(s, st.arg.fields[0].value))
    else:
      let d = w.t.calleeOf(s, Expr(span: e.span, kind: exkCall, callee: st.target))
      w.give(s, place, if d == nil: @[] else: w.mutated(s, e.base, st, d))

proc assign(w: BodyWalk, e: Expr, s: var Locals) =
  ## `x = v` or `x.c = v`. A field is only followed in a record: through a
  ## slab reference another name can write it.
  let place = placePath(e.target)
  if place == "": return
  let kept = e.target.kind == exkVar or w.t.recordOf(s, e.target.receiver) != ""
  w.give(s, place, if kept: w.holds(s, e.assignVal) else: @[])

proc step(w: var BodyWalk, e: Expr, s: Locals, handled: var bool): Locals =
  result = s
  for tail in w.tails:
    if tail == e: w.returned.add w.sites(s, e)
  if e.kind == exkAssign and placePath(e.target) != "":
    handled = true
    w.assign(e, result)
  elif e.kind == exkChain and placePath(e.base) != "":
    handled = true
    w.chain(e, result)

proc onReturn(w: var BodyWalk, v: Expr, s: Locals): Locals =
  w.returned.add w.sites(s, v)
  s

proc atArm(w: var BodyWalk, e: Expr, i: int, s: Locals): Locals =
  ## Inside arm `i` the subject is in that arm's state, and an arm none of its
  ## states reaches is never run.
  result = s
  let place = placePath(e.subject)
  if place == "" or not s.known.hasKey(place): return
  let left = w.t.armStates(s.known[place], e.arms, i)
  if left.len == 0: return deadOf(Locals)
  result.known[place] = left
  let p = e.arms[i].pattern
  if p != nil and p.kind in {pkVar, pkBind} and not w.t.namesState(p):
    w.give(result, p.name, @[("", left)])

proc addTails*(acc: var seq[Expr], e: Expr) =
  ## The leaves of a body's tail value: each arm's and branch's.
  if e == nil: return
  case e.kind
  of exkBlock: acc.addTails implicitTailValue(e)
  of exkIf:
    acc.addTails e.thenBranch
    acc.addTails e.elseBranch
  of exkMatch:
    for a in e.arms: acc.addTails a.body
  else: acc.add e

proc returnedValues*(d: Decl): seq[Expr] =
  ## Every value `d`'s body can return.
  result.addTails implicitTailValue(d.fnBody)
  for n in d.fnBody.nodes:
    if n.kind == exkReturn and n.returnVal != nil: result.add n.returnVal

proc bodyReturns(t: Tracer, d: Decl, given: seq[Given],
                 path: string): seq[ReturnSite] =
  ## Each value `d` returns when its params are given `given`.
  let names = t.namesBound(d)
  var w = BodyWalk(t: t, twice: names.twice, path: path)
  w.tails.addTails implicitTailValue(d.fnBody)
  var s = Locals(names: names.all, typed: t.recordTypes(d))
  for i, p in d.fnParams: w.give(s, p.name, given[i])
  discard w.walkBody(d.fnBody, s)
  w.returned

proc rowReaches(t: Tracer, d: Decl, row: Expr, given: seq[Given]):
    tuple[reached, always: bool] =
  ## Can a decision row fire for these states, and does it for certain?
  let p = row.arms[0].pattern
  let cols = if p != nil and p.kind == pkTuple: p.elems else: @[p]
  result = (true, true)
  for i, c in cols:
    if c == nil or c.kind == pkWild: continue
    if i < given.len and given[i].len == 1 and given[i][0].path == "" and
       c.kind == pkVar:
      let can = given[i][0].states.bare
      if c.name.split('.')[^1] notin can: return (false, false)
      if can.len > 1: result.always = false
    else: result.always = false

proc tableReturns(t: Tracer, d: Decl, given: seq[Given],
                  path: string): seq[ReturnSite] =
  ## What a decision table gives: the results of the rows these states reach.
  for row in d.fnBody.stmts:
    if row.kind != exkMatch or row.arms.len == 0: continue
    let (reached, always) = t.rowReaches(d, row, given)
    if reached:
      let v = row.arms[0].body
      result.add (v, t.statesOf(Locals(), v, path))
    if always: return

proc returns(t: Tracer, d: Decl, given: seq[Given], path: string): seq[ReturnSite] =
  if d.isDecision: t.tableReturns(d, given, path) else: t.bodyReturns(d, given, path)

proc returnSites*(t: Tracer, d: Decl, given: seq[StateNames]): seq[ReturnSite] =
  ## Each value `d` returns, and its states, when each param of the type is in
  ## the states `given` says (the others' entries are not read).
  var handed: seq[Given]
  for i, p in d.fnParams:
    handed.add(if p.typ.named == t.typ: @[("", given[i])] else: @[])
  t.returns(d, handed, "")

proc fnResult(t: Tracer, d: Decl, given: seq[Given], path: string): StateNames =
  ## What fn `d` returns, at `path`, for these params. A fn that reaches itself
  ## is followed from "nothing yet" until what it gives stops growing. An
  ## answer that drew on no call still open is kept.
  let key = d.name & "/" & path & $given
  if t.memo.hasKey(key): return t.memo[key]
  for i, a in t.active:
    if a.key == key:
      t.reached = min(t.reached, i)
      return a.soFar
  let at = t.active.len
  if at >= MaxFollowed:
    t.reached = -1        # cut short, not the answer: nothing over it is kept
    return t.unknown
  t.active.add (key, @[])
  let outer = t.reached
  t.reached = high(int)
  while true:
    var next: StateNames
    for site in t.returns(d, given, path): next.addNew site.states
    let known = t.active[at].soFar.len
    t.active[at].soFar.addNew next
    if t.active[at].soFar.len == known: break
  result = t.active.pop.soFar
  # Nothing at all: it never returns, or only through a call still open.
  if result.len == 0 and at == 0: result = t.unknown
  if t.reached >= at: t.memo[key] = result
  t.reached = min(outer, if t.reached >= at: high(int) else: t.reached)
