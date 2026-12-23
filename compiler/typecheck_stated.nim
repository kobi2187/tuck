# compiler/typecheck_stated.nim — states in signatures (spec 4.4b, rulings S3, S4)
#
#   fn login({c: Conn.Connected, u: User}) -> Conn.Authed | Conn.Closed
#
# A param's states are what its caller must show the argument to be in
# (TK-SC02); a result's are what the body must return (TK-SC03) and what every
# caller, in any module, may count on. The body starts with its param in the
# stated states (`bindParam`).
#
# RETURNING A STATE IS A MOVE from the param's (S4): with one param of the
# type, each state it takes is followed through the body on its own, and what
# comes back must be that state or one an edge leads to. A caller is told so
# too (`state_trace.statedResult`): `login` given a Connected can only give
# what Connected leads to. With no param of the type, or two, there is no one
# state the result came from, and only the names are held to.
#
# The states ride on the type as written in the signature (`Type.states`). The
# type itself is plain `Conn`, for every other part of the compiler.
import strutils, sequtils, tables, sets
import ast, ast_ops, diagnostics, resolution, state_trace
import ast_query
import typecheck_util, typecheck_state, typecheck_flow, typecheck_edges, typecheck_identity

proc stated(t: Type): seq[string] =
  if t != nil and t.kind == tkNamed: t.states else: @[]

proc full(typ: string, states: seq[string]): string =
  states.mapIt(typ & "." & it).orList

# --- where states may be written -------------------------------------------

proc failIfNoStates(tc: TypeChecker, t: Type, where: string) =
  ## A signature's states are states of a type that has `transitions:`.
  if t.stated.len == 0: return
  let known = tc.typeDecls.getOrDefault(t.name)
  if known == nil or known.kind != tkSum:
    fail(dcScBadStates, "`" & t.name & "." & t.states[0] & "` on " & where &
         ": " & t.name & " is no sum type, so it has no states of its own", t.span)
  for s in t.states:
    if s notin tc.allVariants(t.name):
      fail(dcScBadStates, t.name & " has no state `" & s & "`. It has " &
           tc.allVariants(t.name).orList, t.span)
  if known.transitions.len == 0:
    fail(dcScBadStates, "`" & t.name & "." & t.states[0] & "` on " & where &
         ": states are followed only for a type with a `transitions:` block. " &
         "Fix: give " & t.name & " one, or take a plain " & t.name &
         " and `match` it", t.span)

const Hidden = "whoever calls through it does not see one asked for"

proc failIfStated(params: seq[Param], ret: Type, what: string, why = Hidden) =
  ## A signature that cannot ask for a state, and why it cannot.
  for t in params.mapIt(it.typ) & @[ret]:
    if t.stated.len > 0:
      fail(dcScBadStates, "`" & full(t.name, t.states) & "`: " & what &
           " cannot name a state, since " & why & ". Fix: write `" & t.name & "`, and `match` it " &
           "inside", t.span)

proc checkStatedSignature*(tc: TypeChecker, d: Decl) =
  ## The states `d`'s signature names are states, and it may name them.
  if d == nil: return
  case d.kind
  of dkFn:
    if d.isOnHandler: failIfStated(d.fnParams, d.fnReturnType, "a handler",
                                   "it runs later, when a message is read")
    for p in d.fnParams: tc.failIfNoStates(p.typ, "`" & p.name & "`")
    tc.failIfNoStates(d.fnReturnType, "the result of `" & d.name & "`")
  of dkTask:
    for p in d.fnParams: tc.failIfNoStates(p.typ, "`" & p.name & "`")
    failIfStated(@[], d.fnReturnType, "the result of a task",
                                   "it is awaited, and no state is followed there")
  of dkInterface:
    for m in d.ifaceMembers: failIfStated(m.fnParams, m.fnReturnType, "an interface member")
  of dkGroup:
    for m in d.groupMembers: failIfStated(m.fnParams, m.fnReturnType, "a group member")
  else: discard    # not a gap: the kinds with no signature of their own

proc failIfAsksForState*(name: string, params: seq[Param], what: string, sp: Span) =
  ## `name` is about to be called through something that hides its signature.
  for p in params:
    if p.typ.stated.len > 0:
      fail(dcScBadStates, "`" & name & "` takes `" & p.name & "` only as " &
           full(p.typ.name, p.typ.states) & ", and " & what &
           " does not show that to its callers. Fix: use a fn that takes any " &
           p.typ.name & " and matches it", sp)

# --- the caller ------------------------------------------------------------

proc failNotTaken(tc: TypeChecker, name: string, p: Param, arg: Expr,
                  can: seq[string], sp: Span) =
  let place = if arg == nil: "" else: placePath(arg)
  let who = if place == "": "the value given" else: "`" & place & "`"
  let takes = full(p.typ.name, p.typ.states)
  let some = can.filterIt(it in p.typ.states)
  let others = can.filterIt(it notin p.typ.states)
  let fix = if some.len > 0 and place != "":
              "Fix: `match " & place & "` and call it in the " & some.orList & " arm"
            elif place == "": "Fix: bind it to a name and `match` it first"
            else: "Fix: it has to become " & p.typ.states.orList & " first"
  fail(dcScStateNotTaken, "`" & name & "` takes `" & p.name & "` only as " &
       takes & ", and here " & who & (if some.len > 0: " can also be " else: " is ") &
       others.orList & ". " & fix, sp)

proc askedBy(tc: TypeChecker, e: Expr): Decl =
  ## The fn or task `e` calls, when it takes only some states; else nil.
  let call = callIn(e)
  if call == nil: return nil
  result = calleeDecl(semLayer, tc.module, call)
  if result == nil or result.kind notin {dkFn, dkTask} or
     result.fnParams.allIt(it.typ.stated.len == 0): return nil

proc asksForState*(tc: TypeChecker, body: Expr): bool =
  ## Does `body` call a fn that takes only some states? A `defer:` that does is
  ## checked where it runs.
  for n in body.nodes:
    if tc.askedBy(n) != nil: return true

proc checkStatedArgs*(tc: TypeChecker, e: Expr) =
  ## Every state an argument can be in is one its param takes. Asked of every
  ## expression once typed, through the edge each call carries, so no spelling
  ## of a call goes round it.
  let d = tc.askedBy(e)
  # A defer body is checked where it runs, not where it is written (A204).
  if d == nil or tc.quietTransitions > 0: return
  let call = callIn(e)
  let params = d.fnParams
  let lone = if call.args.len == 1: semLayer.typeFor(call.args[0]) else: nil
  for i, p in params:
    if p.typ.stated.len == 0: continue
    let arg = call.argOf(params, i, lone)
    let can = if tc.transType(p.typ) == "": @["in any state"]
              elif arg == nil: tc.allVariants(p.typ.name)
              else: tc.exprVariants(p.typ.name, arg)
    if can.anyIt(it notin p.typ.states):
      tc.failNotTaken(d.name, p, arg, can, e.span)

# --- the body --------------------------------------------------------------

proc startingStates*(tc: TypeChecker, p: Param): seq[string] =
  ## What a param of a tracked type can be when its fn starts.
  if p.typ.stated.len > 0: p.typ.states else: tc.allVariants(tc.transType(p.typ))

proc noteReturnBuilds*(tc: var TypeChecker, d: Decl) =
  ## Before the body is checked: the states it builds to return are moves from
  ## its param's, so a sealed one may be built there.
  tc.returnBuilds.clear()
  tc.returnFlow.clear()
  if d.fnReturnType.stated.len == 0 or d.soleParam(d.fnReturnType.name) < 0: return
  for v in returnedValues(d):
    let built = if v.kind == exkCall: v.callee else: v
    if built != nil and built.kind in {exkField, exkVar}:
      ensureId(built)
      tc.returnBuilds.incl built.id

proc noteReturned*(tc: var TypeChecker, v: Expr) =
  ## `return v` was reached: what `v` is there, as the checker sees it. It
  ## knows the owner's fields and members, which `state_trace` does not.
  if v == nil or tc.currentRet.stated.len == 0: return
  if tc.transType(tc.currentRet) == "": return
  ensureId(v)
  for s in tc.exprVariants(tc.currentRet.name, v):
    if s notin tc.returnFlow.getOrDefault(v.id):
      tc.returnFlow.mgetOrPut(v.id, @[]).add s

proc checkReturnedFrom(tc: TypeChecker, d: Decl, sole: int, given: seq[seq[string]]) =
  ## Every value `d` returns, its params in the states `given`: in a stated
  ## state, and one the sole param's leads to.
  let ret = d.fnReturnType
  let ids = tc.identityOf(ret.name)
  let t = tc.tracer(ret.name, ids)
  for (v, marked) in t.returnSites(d, given):
    let states = marked.bare
    let seen = if v.id.isSet: tc.returnFlow.getOrDefault(v.id) else: @[]
    let can = if seen.len == 0: states else: states.filterIt(it in seen)
    let bad = can.filterIt(it notin ret.states)
    if bad.len > 0:
      fail(dcScStateNotReturned, "`" & d.name & "` returns " &
           full(ret.name, ret.states) & ", and here it can return " &
           full(ret.name, bad) & ". Fix: `match` it before returning, or name " &
           "that state in the signature", v.span)
    if sole < 0: continue
    for s in given[sole]:
      for to in can:
        if not t.leadsTo(s, to):
          fail(dcTrIllegal, ret.name & " cannot go " & s & " -> " & to & ": `" &
               d.name & "` takes `" & d.fnParams[sole].name & "` in " & s &
               " and here gives it back in " & to & ", which is a move, and " &
               "that edge is not in the transitions table. Fix: `match " &
               d.fnParams[sole].name & "`, take only states that lead to " & to &
               ", or return a state " & s & " leads to", v.span)
        tc.failReturnedMove(d, d.fnParams[sole].name, ret.name, s, to, v)
      for to in marked:
        if to.bare in can:
          tc.failIfAnother(ids, ret.name, s, to, d.fnParams[sole].name, v.span)

proc checkStatedReturns*(tc: TypeChecker, d: Decl) =
  ## The body keeps what its signature says of the result.
  let ret = d.fnReturnType
  if ret.stated.len == 0 or d.fnBody == nil or tc.transType(ret) == "": return
  let sole = d.soleParam(ret.name)
  var given: seq[seq[string]]
  for p in d.fnParams:
    given.add(if p.typ != nil and tc.transType(p.typ) == ret.name:
                tc.startingStates(p) else: @[])
  if sole < 0:
    tc.checkReturnedFrom(d, sole, given)
    return
  # One state at a time, as every caller follows it.
  for s in given[sole]:
    var one = given
    one[sole] = @[s]
    tc.checkReturnedFrom(d, sole, one)
