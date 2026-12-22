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
# Only fns of the module being checked are followed; any other call gives every
# variant, as does whatever is not understood. "Every variant" is always a safe
# answer: a move is legal only when every variant it can give is reachable.
#
# The caller's places are the checker's to know, so `statesOf` asks for them
# through `placeStates(places, e)` (an empty answer is "not known") and
# `binds(places, name)`, found by `mixin`. It needs nothing else of the
# checker and sits below it.
import tables, sets, strutils
import ast, ast_ops, flow_walk, resolution
import call_args
from ast_query import implicitTailValue

type
  StateNames* = seq[string]

  Active = tuple[key: string, soFar: StateNames]
    ## A call being followed, and what it is known to give so far: a fn that
    ## reaches itself is answered with that, and followed again while it grows.

  Tracer* = ref object
    m: Module
    typ: string              ## the sum type's name
    all: StateNames          ## its variants
    active: seq[Active]

  Locals = object
    ## What a callee's own names can be at one point of its body. A name that
    ## is not here can be anything.
    dead: bool
    known: Table[string, StateNames]
    names: ref HashSet[string]   ## every name the callee binds

  BodyWalk = object
    fs: FlowState[Locals]
    t: Tracer
    twice: HashSet[string]   ## bound more than once: which one is not followed
    tails: seq[Expr]         ## the values the body can fall off its end with
    returned: StateNames

const MaxFollowed = 12       ## calls deep; past it, every variant

proc newTracer*(m: Module, typ: string, variants: StateNames): Tracer =
  ## Follows values of the sum type `typ` in the module `m`.
  Tracer(m: m, typ: typ, all: variants)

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
  for k, v in a.known:
    if b.known.hasKey(k):
      var both = v
      both.addNew b.known[k]
      result.known[k] = both

proc placeStates(s: Locals, e: Expr): StateNames =
  if e.kind == exkVar: s.known.getOrDefault(e.name) else: @[]

proc binds(s: Locals, name: string): bool = s.names != nil and name in s.names[]

# --- calls -----------------------------------------------------------------

proc statesOf*[P](t: Tracer, places: P, e: Expr): StateNames

proc returnsType(t: Tracer, d: Decl): bool =
  d.fnReturnType != nil and d.fnReturnType.kind == tkNamed and
    d.fnReturnType.name == t.typ

proc ofType(t: Tracer, p: Param): bool =
  p.typ != nil and p.typ.kind == tkNamed and p.typ.name == t.typ

proc fnNamed(t: Tracer, name: string): Decl =
  ## The module's own fn of that name, when it returns the type followed.
  for d in t.m.decls:
    if d != nil and d.kind == dkFn and d.name == name:
      return if d.fnBody != nil and t.returnsType(d): d else: nil

proc fnResult(t: Tracer, d: Decl, given: seq[StateNames]): StateNames

proc argStates[P](t: Tracer, places: P, call: Expr, d: Decl): seq[StateNames] =
  ## What each param of `d` is given, for those of the type followed.
  for i, p in d.fnParams:
    let arg = if t.ofType(p): writtenArg(semLayer, call, d, p.name) else: nil
    result.add(if arg == nil: t.all else: t.statesOf(places, arg))

proc callStates[P](t: Tracer, places: P, call: Expr): StateNames =
  mixin binds
  if call.callee == nil: return t.all
  let c = call.callee
  if c.kind == exkField and c.receiver != nil and c.receiver.kind == exkVar and
     c.receiver.name == t.typ: return @[c.fieldName]
  # A name bound here is a fn held in a variable, not the module's fn.
  let d = if c.kind == exkVar and not binds(places, c.name): t.fnNamed(c.name)
          else: nil
  # The checker's own answer wins where it has one: a member of the same name.
  let edge = semLayer.declFor(call)
  if d == nil or (edge != nil and edge != d): return t.all
  t.fnResult(d, t.argStates(places, call, d))

proc nameStates[P](t: Tracer, places: P, e: Expr): StateNames =
  ## A bare name: a place, or a call of a fn with nothing to give it.
  mixin placeStates, binds
  result = placeStates(places, e)
  if result.len > 0: return
  let d = if binds(places, e.name): nil else: t.fnNamed(e.name)
  result = if d != nil and d.fnParams.len == 0: t.fnResult(d, @[]) else: t.all

proc armStates(t: Tracer, subject: StateNames, arms: seq[MatchArm],
               i: int): StateNames =
  ## The states arm `i` can see: the one it names, or what the arms before it
  ## left. Empty when none of the subject's gets there.
  proc named(a: MatchArm): string =
    if a.pattern == nil or a.pattern.kind != pkVar: return ""
    let n = a.pattern.name
    result = if n.startsWith(t.typ & "."): n[t.typ.len + 1 .. ^1] else: n
    if result notin t.all: result = ""
  let mine = named(arms[i])
  if mine != "": return (if mine in subject: @[mine] else: @[])
  result = subject
  for a in arms[0 ..< i]:
    let n = result.find(named(a))
    if n >= 0: result.delete n

proc statesOf*[P](t: Tracer, places: P, e: Expr): StateNames =
  ## The variants `e`, a value of the type followed, can be.
  mixin placeStates
  if e == nil: return t.all
  case e.kind
  of exkCall: t.callStates(places, e)
  of exkVar: t.nameStates(places, e)
  of exkField:
    if e.receiver != nil and e.receiver.kind == exkVar and
       e.receiver.name == t.typ: return @[e.fieldName]
    let known = placeStates(places, e)
    if known.len > 0: known else: t.all
  of exkIf:
    var both = t.statesOf(places, e.thenBranch)
    both.addNew t.statesOf(places, e.elseBranch)
    both
  of exkMatch:
    var each: StateNames
    for a in e.arms: each.addNew t.statesOf(places, a.body)
    if each.len > 0: each else: t.all
  else: t.all     # not a gap: a classifier, whose safe answer is every variant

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

proc learn(w: BodyWalk, s: var Locals, name: string, states: StateNames) =
  ## `name` can be `states` from here on.
  if name in w.twice or states.len == 0: s.known.del name
  else: s.known[name] = states

proc chainStates(w: BodyWalk, e: Expr, s: Locals): StateNames =
  ## What `c ..step {..} ..other` leaves in `c`; empty when not followed.
  result = w.t.statesOf(s, e.base)
  for st in e.steps:
    if st.target == nil or st.target.kind != exkVar: return @[]
    let d = w.t.fnNamed(st.target.name)
    if d == nil or d.fnParams.len == 0: return @[]
    var given = @[result]
    for p in d.fnParams[1 .. ^1]:
      var states = w.t.all
      if w.t.ofType(p) and st.arg != nil and st.arg.kind == exkStruct:
        for f in st.arg.fields:
          if f.name == p.name: states = w.t.statesOf(s, f.value)
      given.add states
    result = w.t.fnResult(d, given)

proc step(w: var BodyWalk, e: Expr, s: Locals, handled: var bool): Locals =
  result = s
  for tail in w.tails:
    if tail == e: w.returned.addNew w.t.statesOf(s, e)
  if e.kind == exkAssign and e.target != nil and e.target.kind == exkVar:
    handled = true
    w.learn(result, e.target.name, w.t.statesOf(s, e.assignVal))
  elif e.kind == exkChain and e.base != nil and e.base.kind == exkVar:
    handled = true
    w.learn(result, e.base.name, w.chainStates(e, s))

proc onReturn(w: var BodyWalk, v: Expr, s: Locals): Locals =
  w.returned.addNew w.t.statesOf(s, v)
  s

proc atArm(w: var BodyWalk, e: Expr, i: int, s: Locals): Locals =
  ## Inside arm `i` the subject is in that arm's state, and an arm none of its
  ## states reaches is never run.
  result = s
  if e.subject == nil or e.subject.kind != exkVar or
     not s.known.hasKey(e.subject.name): return
  let left = w.t.armStates(s.known[e.subject.name], e.arms, i)
  if left.len == 0: return deadOf(Locals)
  result.known[e.subject.name] = left
  let p = e.arms[i].pattern
  if p != nil and p.kind in {pkVar, pkBind} and not w.t.namesState(p):
    w.learn(result, p.name, left)

proc addTails(acc: var seq[Expr], e: Expr) =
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

proc bodyStates(t: Tracer, d: Decl, given: seq[StateNames]): StateNames =
  ## What `d` returns when its params are given `given`.
  let names = t.namesBound(d)
  var w = BodyWalk(t: t, twice: names.twice)
  w.tails.addTails implicitTailValue(d.fnBody)
  var s = Locals(names: names.all)
  for i, p in d.fnParams:
    if t.ofType(p): w.learn(s, p.name, given[i])
  discard w.walkBody(d.fnBody, s)
  w.returned

proc rowReaches(t: Tracer, d: Decl, row: Expr, given: seq[StateNames]):
    tuple[reached, always: bool] =
  ## Can a decision row fire for these states, and does it for certain?
  let p = row.arms[0].pattern
  let cols = if p != nil and p.kind == pkTuple: p.elems else: @[p]
  result = (true, true)
  for i, c in cols:
    if c == nil or c.kind == pkWild: continue
    if i < d.fnParams.len and t.ofType(d.fnParams[i]) and c.kind == pkVar:
      let name = c.name.split('.')[^1]
      if name notin given[i]: return (false, false)
      if given[i].len > 1: result.always = false
    else: result.always = false

proc tableStates(t: Tracer, d: Decl, given: seq[StateNames]): StateNames =
  ## What a decision table gives: the results of the rows these states reach.
  for row in d.fnBody.stmts:
    if row.kind != exkMatch or row.arms.len == 0: continue
    let (reached, always) = t.rowReaches(d, row, given)
    if reached: result.addNew t.statesOf(Locals(), row.arms[0].body)
    if always: return

proc fnResult(t: Tracer, d: Decl, given: seq[StateNames]): StateNames =
  ## What fn `d` returns for these params. A fn that reaches itself is followed
  ## from "nothing yet" until what it gives stops growing.
  if t.active.len >= MaxFollowed: return t.all
  let key = d.name & $given
  for a in t.active:
    if a.key == key: return a.soFar
  let at = t.active.len
  t.active.add (key, @[])
  for _ in 0 .. t.all.len:
    let next = if d.isDecision: t.tableStates(d, given) else: t.bodyStates(d, given)
    if next.len == t.active[at].soFar.len: break
    t.active[at].soFar.addNew next
  result = t.active.pop.soFar
  # Nothing at all: it never returns, or only through a call still open.
  if result.len == 0 and at == 0: result = t.all
