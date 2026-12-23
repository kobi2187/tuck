# compiler/typecheck_edges.nim — edges that name who may take them (spec 4.4b, S5)
#
#   transitions:
#     Connected -> Closed
#     Authing -> Authed: finishAuth, resume
#
# An edge that names fns is taken only by them. The rule has three parts, each a
# way round the names if it were missing (all TK-TR02):
#
#   BUILDING (`checkBuild`). A state a named edge leads to is GUARDED: only the
#   fns named on edges into it build it. Where an unnamed edge leads there too,
#   anyone may, as a move along that one.
#
#   WRITING (`checkGuardedWrite`). Nor does anyone else write its fields: a new
#   `user` on a connection that is logged in is a login.
#
#   MOVING (`checkNamedMoves`, `failReturnedMove`). Anyone else takes a named
#   edge by calling a fn that does, and hands it the very value that moves: with
#   two connections about, one's login does not land in the other.
#
# A wrapper around `finishAuth` therefore needs no naming, and `[unsafe]` on a
# construction stands outside all three. A place that stays in its state may be
# given another value in that state: that one was made by who may.
import tables, sets, strutils, sequtils
import ast, ast_ops, ast_query, diagnostics, resolution, state_trace
import typecheck_util, typecheck_state, typecheck_flow

proc callIn*(e: Expr): Expr =
  ## The call `e` is, whichever way it is written, or nil.
  if e == nil: nil
  elif semLayer.hasCall(e): semLayer.call(e)
  elif e.kind == exkCall: e
  else: nil

# --- who may ---------------------------------------------------------------

proc edgesInto(tc: TypeChecker, sum, state: string): seq[Transition] =
  tc.typeDecls[sum].transitions.filterIt(it.to == state)

proc makers(tc: TypeChecker, sum, state: string): seq[string] =
  ## The fns named on the edges into `state`; empty when none names any.
  for tr in tc.edgesInto(sum, state): result.add tr.by
  result = result.deduplicate

proc hasNamedEdge(tc: TypeChecker, sum: string): bool =
  tc.typeDecls[sum].transitions.anyIt(it.by.len > 0)

proc declaresType(m: Module, name: string): bool =
  ## Is `name` a type this module declares, and not a copy of an imported one?
  m.decls.anyIt(it != nil and it.kind == dkType and it.name == name and
                not isImportedCopy(it))

proc isOwn(tc: TypeChecker, d: Decl): bool =
  ## A fn at the module's top level: `pending`, `extern` or written.
  for x in tc.module.decls:
    if x == d or x != nil and x.kind in {dkExtern, dkPending} and d in x.mixinMembers:
      return true

proc isNamed(tc: TypeChecker, d: Decl, names: seq[string], sum: string): bool =
  ## Is `d` one of the fns `names`, which are those of `sum`'s module?
  d != nil and d.name in names and tc.isOwn(d) == tc.module.declaresType(sum)

proc byCurrent(tc: TypeChecker, names: seq[string], sum: string): bool =
  tc.module.declaresType(sum) and tc.isNamed(tc.currentDecl, names, sum)

proc takers(tc: TypeChecker, sum, frm, to: string): seq[string] =
  ## Who may bring a value in `frm` to `to` with a state of their own making;
  ## empty for anyone.
  if frm == to: return tc.makers(sum, to)
  for tr in tc.typeDecls[sum].transitions:
    if tr.`from` == frm and tr.to == to: return tr.by

proc isUnsafe(e: Expr): bool = e.kind == exkField and e.ctorUnsafe
  ## `Conn.Authed [unsafe]`.

proc builtState(tc: TypeChecker, sum: string, v: Expr): tuple[state: string, site: Expr] =
  ## The state of `sum` that `v` names outright, and where; "" for any other value.
  if v == nil: return
  result.site = if v.kind == exkCall: v.callee else: v
  result.state = tc.tracer(sum).variantNamed(result.site)

proc onlyBy(names: seq[string]): string =
  "Only " & names.mapIt("`" & it & "`").orList

# --- building --------------------------------------------------------------

proc checkBuild*(tc: TypeChecker, sum, state: string, e: Expr, isMove: bool) =
  ## `e` builds a `sum` in `state`. `isMove`: as a checked move, whose edge
  ## `checkNamedMoves` or `failReturnedMove` then looks at.
  let names = tc.makers(sum, state)
  if names.len == 0 or e.isUnsafe or tc.byCurrent(names, sum): return
  if isMove and tc.edgesInto(sum, state).anyIt(it.by.len == 0): return
  fail(dcTrNotNamed, onlyBy(names) & " may make a " & sum & "." & state &
       ": the `transitions:` of " & sum & " name who leads to it. Fix: call " &
       names.mapIt("`" & it & "`").orList & " to get one, or name this fn on " &
       "the edge too, in " & sum & "'s own module", e.span)

proc failIfGuardedField(tc: TypeChecker, t: Expr, sp: Span) =
  ## Is the field `t` one of a state only others may make?
  let sum = tc.transType(semLayer.typeFor(t.receiver))
  if sum == "": return
  for s in tc.exprVariants(sum, t.receiver):
    let names = tc.makers(sum, s)
    if names.len == 0 or tc.byCurrent(names, sum): continue
    let place = placePath(t.receiver)
    let who = if place == "": "this value" else: "`" & place & "`"
    fail(dcTrNotNamed, onlyBy(names) & " may write a field of a " & sum & "." & s &
         ", and " & who & " can be one here: writing `" & t.fieldName &
         "` would make a new " & s & " without them", sp)

proc checkGuardedWrite*(tc: var TypeChecker, target: Expr) =
  ## A write to `target` writes no field of a guarded state, however deep.
  var t = target
  while t != nil and t.kind in {exkField, exkBracket}:
    if t.kind == exkBracket: t = t.brReceiver
    else:
      tc.failIfGuardedField(t, target.span)
      t = t.receiver

# --- moving ----------------------------------------------------------------

type Origin = object
  ## What a value is asked to come from: the one place it replaces.
  sum, to: string
  place: string
  body: Expr            ## where names are looked up once its scope is gone; nil
                        ## while it is open
  owner: Decl
  names: seq[string]    ## who may take the edge
  seen: ref HashSet[string]

proc comesFrom(tc: TypeChecker, o: Origin, v: Expr, path: string): bool

proc pathsOf(tc: TypeChecker, t: Type, sum: string): seq[string] =
  ## Where a value of the type `t` holds a `sum`.
  for part in tc.stateParts(t):
    if part.sum == sum: result.add part.path

proc givenTo(tc: TypeChecker, o: Origin, call: Expr, d: Decl): bool =
  ## Is the place what `call` hands to `d`? A fn of two such values could give
  ## back either, unless it is one of those named.
  let lone = if call.args.len == 1: semLayer.typeFor(call.args[0]) else: nil
  var takes, given = 0
  for i, p in d.fnParams:
    for path in tc.pathsOf(p.typ, o.sum):
      inc takes
      if tc.comesFrom(o, call.argOf(d.fnParams, i, lone), path): inc given
  given > 0 and (takes == 1 or tc.isNamed(d, o.names, o.sum))

proc keepsTo(tc: TypeChecker, o: Origin, d: Decl): bool =
  ## Does `d` give back what it was given, moved by those who may? One that
  ## states its result was held to that where it is declared.
  if tc.isNamed(d, o.names, o.sum) or d.fnBody == nil: return true
  let sole = d.soleParam(o.sum)
  if sole >= 0 and d.fnReturnType != nil and d.fnReturnType.states.len > 0: return true
  if o.seen[].containsOrIncl("fn " & $d.id.int): return true
  for p in d.fnParams:
    for path in tc.pathsOf(p.typ, o.sum):
      var inner = o
      inner.place = under(p.name, path)
      inner.body = d.fnBody
      inner.owner = d
      for at in tc.pathsOf(d.fnReturnType, o.sum):
        if not returnedValues(d).allIt(tc.comesFrom(inner, it, at)): return false
  true

proc stepsKeep(tc: TypeChecker, o: Origin, chain: Expr): bool =
  ## Do the steps of `x ..f ..g` leave `x` what it was, moved by who may?
  for step in chain.steps:
    let call = semLayer.stepCall(step)
    let d = if call == nil: nil else: calleeDecl(semLayer, tc.module, call)
    if d != nil and not tc.keepsTo(o, d): return false
  true

proc nameComesFrom(tc: TypeChecker, o: Origin, v: Expr, path: string): bool =
  ## The same of a place: the one asked for, or a name given only such values.
  let key = placePath(v)
  if key == "": return false
  if under(key, path) == o.place: return true
  let (root, at) = (key.split('.', 1)[0], key.split('.', 1)[1 .. ^1].join("."))
  if o.seen[].containsOrIncl("name " & $o.owner.id.int & " " & root): return true
  for n in o.body.nodes:
    case n.kind
    of exkAssign:
      let written = placePath(n.target)
      if written.startsWith(root & "."): return false
      if written != root: continue
      result = tc.comesFrom(o, n.assignVal, under(at, path))
      if not result: return
    of exkChain:
      if placePath(n.base) == root and not tc.stepsKeep(o, n): return false
    else: discard

proc letComesFrom(tc: TypeChecker, o: Origin, v: Expr, path: string): bool =
  ## The same while the scope is open: the place as it is now, or a `let`
  ## computed from it since it was last written.
  let key = tc.stateKey(v)
  if key == "": return false
  if under(key, path) == o.place: return true
  let (site, at) = tc.letSite(v)
  site != nil and tc.varVariants.hasKey(linkKey(o.place, site, under(at, path))) and
    tc.comesFrom(o, site.assignVal, under(at, path))

proc fieldComesFrom(tc: TypeChecker, o: Origin, payload: Expr, path: string): bool =
  let parts = path.split('.', 1)
  tc.comesFrom(o, payload.fieldOf(parts[0]), parts[1 .. ^1].join("."))

proc callComesFrom(tc: TypeChecker, o: Origin, call: Expr, path: string): bool =
  ## The same of a call: of a fn, or of a record's name with its fields.
  let d = calleeDecl(semLayer, tc.module, call)
  if d != nil: tc.givenTo(o, call, d) and tc.keepsTo(o, d)
  else: call.args.len == 1 and path != "" and tc.fieldComesFrom(o, call.args[0], path)

proc withComesFrom(tc: TypeChecker, o: Origin, v: Expr, path: string): bool =
  ## The same of `b with {c: d}`: the fields it names are new, the others `b`'s.
  if v.comb != ckWith: false
  elif path != "" and v.combArg.fieldOf(path.split('.', 1)[0]) != nil:
    tc.fieldComesFrom(o, v.combArg, path)
  else: tc.comesFrom(o, v.combRecv, path)

proc comesFrom(tc: TypeChecker, o: Origin, v: Expr, path: string): bool =
  ## Is `v`, or what it holds at `path`, the value at the place `o` asks for,
  ## as it was or as one of those named left it?
  var tails: seq[Expr]
  tails.addTails v
  if tails.len != 1 or tails[0] != v:
    return tails.len > 0 and tails.allIt(tc.comesFrom(o, it, path))
  let (state, site) = tc.builtState(o.sum, v)
  if path == "" and state != "": return site.isUnsafe or state != o.to
  let call = callIn(v)
  if call != nil and call.kind == exkCall: return tc.callComesFrom(o, call, path)
  case v.kind
  of exkStruct: path != "" and tc.fieldComesFrom(o, v, path)
  of exkCombinator: tc.withComesFrom(o, v, path)
  of exkVar, exkField:
    if o.body != nil: tc.nameComesFrom(o, v, path) else: tc.letComesFrom(o, v, path)
  else: false      # not a gap: a value from elsewhere, the safe answer

proc origin(tc: TypeChecker, sum, frm, to, place: string): Origin =
  result = Origin(sum: sum, to: to, place: place, names: tc.takers(sum, frm, to))
  new result.seen

proc failNamedMove(o: Origin, frm, written: string, sp: Span) =
  let who = o.names[0]
  fail(dcTrNotNamed, onlyBy(o.names) & " may take " & o.sum & " from " & frm &
       " to " & o.to & ", and what `" & written & "` becomes here is not what " &
       "one of them made of `" & written & "`. Fix: hand `" & written &
       "` itself to `" & who & "`, and use what that gives (through a `let` " &
       "if need be)", sp)

proc checkNamedMove(tc: var TypeChecker, part: StatePart, place, written: string,
                    value: Expr, first: bool, sp: Span) =
  ## The state at `place` is replaced by `value`'s, along listed edges.
  let (state, site) = if part.path == "": tc.builtState(part.sum, value) else: ("", nil)
  if first:
    # Where it starts is no move, so no unnamed edge allows it.
    if state != "": tc.checkBuild(part.sum, state, site, false)
    return
  for s in tc.statesAt(place, part.sum):
    for to in tc.exprVariantsIf(part, value, place, s):
      let o = tc.origin(part.sum, s, to, place)
      if o.names.len == 0 or tc.byCurrent(o.names, part.sum): continue
      if to == s and state == "": continue
      if not tc.comesFrom(o, value, part.path): failNamedMove(o, s, written, sp)

proc checkNamedMoves*(tc: var TypeChecker, target: Expr, targetT, valT: Type,
                      value: Expr, sp: Span, filling = false,
                      filled = initHashSet[string]()) =
  ## `target = value`, once `checkMoves` has found every edge listed: those that
  ## name fns are taken by them. Before what was known of `target` is dropped.
  let place = tc.stateKey(target)
  if place == "" or tc.quietTransitions > 0: return
  for part in tc.stateParts(targetT):
    if not tc.hasNamedEdge(part.sum): continue
    let at = under(place, part.path)
    tc.checkNamedMove(part, at, under(placePath(target), part.path), value,
                      filling or part.hole and at notin filled, sp)

proc failReturnedMove*(tc: TypeChecker, d: Decl, param, sum, frm, to: string,
                       value: Expr) =
  ## `d` was given `param` in `frm` and returns `value` in `to`: if that edge
  ## names fns, `d` is one, or passes on what one made of `param`.
  var o = tc.origin(sum, frm, to, param)
  if o.names.len == 0 or tc.byCurrent(o.names, sum): return
  if frm == to and tc.builtState(sum, value).state == "": return
  o.body = d.fnBody
  o.owner = d
  if not tc.comesFrom(o, value, ""): failNamedMove(o, frm, param, value.span)
