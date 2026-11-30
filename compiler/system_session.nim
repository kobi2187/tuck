# compiler/system_session.nim — per-value protocols (TK-SY15): many
# connections, each in its own state (docs/design/SYSTEM-DECLARATIONS.md).
#
#   device Broker:
#     serves connect, publish, close
#     handle Session                 # every Session value is a session
#     protocol per Session:
#       start: Closed
#       end: Closed                  # where a Session may be dropped
#       Closed -> Open: connect
#       Open -> Open: publish
#       Open -> Closed: close
#
# A device's own `protocol:` is about the one part; this one is about each
# VALUE of the handle type, so a program may hold any number of sessions:
#   * an operation of the device that returns the handle type (or `!T`)
#     opens one: the variable it is bound to starts at `start`;
#   * an operation that takes a tracked session must be allowed from the
#     states it can be in, and makes its edges enterable for THAT value;
#   * `enter s: Open` moves that value, as `enter` moves a part
#     (owner, 2026-11-29: every move is written);
#   * `let t = s.value` (or `= s`) renames it; any other use hands it on (an
#     argument to other code, a field, a message, a return), and the check
#     stops following it;
#   * a session still held at an exit must be in an `end:` state.
# A parameter of the handle type is borrowed: it starts in every state and is
# not the callee's to end. Sessions inside a collection are not followed.
import std/[strutils, tables, sets, sequtils, algorithm]
import ast, ast_ops, resolution, diagnostics, system_check, typecheck_util

type
  States = HashSet[string]
  Sess = object
    s, e: States             ## states it can be in; states a call made enterable
    line: int                ## where it was opened (0: a parameter)
  Env = object
    dead: bool
    vals: Table[string, Sess]

  Walk = object
    res: Resolution
    md: ptr SysModel
    dev: DeviceDef
    m: Module
    file, fnName: string
    allStates: States
    loops: seq[(Env, Env)]   ## breaks, continues
    reported: HashSet[string]

proc deadEnv(): Env = Env(dead: true)

proc join(a, b: Env): Env =
  if a.dead: return b
  if b.dead: return a
  result = a
  for k, v in b.vals:
    if k in result.vals:
      result.vals[k].s = result.vals[k].s + v.s
      result.vals[k].e = result.vals[k].e * v.e
    else: result.vals[k] = v

proc same(a, b: Env): bool =
  if a.dead or b.dead: return a.dead == b.dead
  if a.vals.len != b.vals.len: return false
  for k, v in a.vals:
    if k notin b.vals or b.vals[k].s != v.s or b.vals[k].e != v.e: return false
  true

proc report(w: var Walk, line: int, msg: string, code = dcSyProtocol) =
  let k = w.file & $line & msg
  if k in w.reported: return
  w.reported.incl k
  w.md[].atCode(code, Site(file: w.file, line: line), msg)

proc isHandleType(w: Walk, t: Type): bool =
  t != nil and typeName(t) in [w.dev.handle, "!" & w.dev.handle, "?" & w.dev.handle]

proc deviceOp(w: Walk, n: Expr): Decl =
  ## The device's operation `n` calls, or nil.
  if n == nil or n.kind notin {exkCall, exkVar}: return nil
  let callee = w.res.resolvedCallee(w.m, n)
  if callee == nil: return nil
  let inst = w.md.owner.getOrDefault(key(callee))
  if inst == "" or w.md[].devOf(inst).name != w.dev.name: return nil
  if writtenName(callee) notin w.dev.serves & w.dev.setup: return nil
  callee

proc sessionNamed(e: Expr, env: Env): string =
  ## `s` or `s.value` for a tracked session, else "".
  if e == nil: return ""
  if e.kind == exkVar and e.name in env.vals: return e.name
  if e.kind == exkField and e.fieldName == "value" and e.receiver != nil and
     e.receiver.kind == exkVar and e.receiver.name in env.vals:
    return e.receiver.name
  ""

proc targetsFrom(w: Walk, s: States, label: string): States =
  for t in w.dev.perProtocol:
    if t.label == label and t.frm in s and t.to != t.frm: result.incl t.to

proc allows(w: Walk, s: States, label: string): bool =
  w.dev.perProtocol.anyIt(it.label == label and it.frm in s)

proc sourcesOf(w: Walk, label: string): seq[string] =
  for t in w.dev.perProtocol:
    if t.label == label and t.frm notin result: result.add t.frm
  result.sort

proc flow(w: var Walk, e: Expr, env: Env): Env

proc opCall(w: var Walk, e: Expr, op: Decl, env: Env): Env =
  ## A call to the device's operation: each session among its arguments
  ## must allow it, and the call makes its edges enterable for that one.
  result = env
  let label = writtenName(op)
  var seen: HashSet[string]
  for n in e.nodes:
    let v = sessionNamed(n, result)
    if v == "" or v in seen: continue
    seen.incl v
    var x = result.vals[v]
    if not w.allows(x.s, label):
      w.report(e.span.line, v & "." & label & " is out of order: " & w.dev.name &
        "'s " & w.dev.handle & " protocol allows it from " & w.sourcesOf(label).join(", ") &
        ", and here " & v & " can only be " & toSeq(x.s).sorted.join(", "))
    x.e = x.e + w.targetsFrom(x.s, label)
    result.vals[v] = x

proc exitCheck(w: var Walk, env: Env, line: int) =
  if env.dead or w.dev.perEnds.len == 0: return
  let ends = w.dev.perEnds.toHashSet
  for v in toSeq(env.vals.keys).sorted:
    let x = env.vals[v]
    if x.line == 0: continue                     # a borrowed parameter
    let open = x.s - ends
    if open.len > 0:
      w.report(x.line, "`" & v & "` can reach the end of " & w.fnName & " (line " & $line &
        ") in " & toSeq(open).sorted.join(", ") & ": a " & w.dev.handle &
        " may only be dropped in " & w.dev.perEnds.join(", ") &
        " (" & w.dev.name & "'s protocol per " & w.dev.handle & ")")

proc checkExclusive(w: var Walk, e: Expr, env: Env) =
  ## `handle T [exclusive]`: no other T may be open when one is opened (two
  ## chip selects low on one bus).
  let ends = w.dev.perEnds.toHashSet
  for v in toSeq(env.vals.keys).sorted:
    let open = env.vals[v].s - ends
    if open.len > 0:
      w.report(e.span.line, "a second " & w.dev.handle & " opened while `" & v &
        "` can still be " & toSeq(open).sorted.join(", ") & ": " & w.dev.name & "'s " &
        w.dev.handle & " is exclusive (one open at a time)")
      return

proc assignFlow(w: var Walk, e: Expr, env: Env): Env =
  let v = e.assignVal
  if e.isDecl and e.target != nil and e.target.kind == exkVar:
    let op = w.deviceOp(v)
    if op != nil and w.isHandleType(op.fnReturnType):
      result = w.opCall(v, op, env)                 # a session among ITS args steps too
      if w.dev.exclusive: w.checkExclusive(e, result)
      result.vals[e.target.name] = Sess(s: [w.dev.perStart].toHashSet,
        e: w.targetsFrom([w.dev.perStart].toHashSet, writtenName(op)), line: e.span.line)
      return
    let src = sessionNamed(v, env)
    if src != "":                                   # `let t = s.value`: a rename
      result = env
      result.vals[e.target.name] = result.vals[src]
      result.vals.del src
      return
  result = w.flow(v, env)
  if e.target != nil and e.target.kind != exkVar: result = w.flow(e.target, result)

proc enterFlow(w: var Walk, e: Expr, env: Env): Env =
  result = env
  if e.enterTarget notin env.vals: return
  var x = env.vals[e.enterTarget]
  let want = e.enterState
  if want notin w.allStates:                     # a typo: said once, no cascade
    w.report(e.span.line, "enter " & e.enterTarget & ": " & want & ", but " & w.dev.name &
      "'s protocol per " & w.dev.handle & " has no state " & want & " (it has " &
      toSeq(w.allStates).sorted.join(", ") & ")", dcSyUnknownName)
    x.s = w.allStates                            # unknown from here: nothing to guess
    x.e.clear
    result.vals[e.enterTarget] = x
    return
  if (want notin x.s or x.s.len > 1) and want notin x.e:
    w.report(e.span.line, "enter " & e.enterTarget & ": " & want & ", but nothing on every " &
      "path here makes that move, and here " & e.enterTarget & " can be " &
      toSeq(x.s).sorted.join(", "))
  x.s = [want].toHashSet
  x.e.clear
  result.vals[e.enterTarget] = x

proc loopFlow(w: var Walk, env: Env, cond, body: Expr, exitsAtCond: bool): Env =
  w.loops.add (deadEnv(), deadEnv())
  var head = env
  var atCond = env
  for _ in 0 ..< 16:
    atCond = if cond != nil: w.flow(cond, head) else: head
    let next = head.join(w.flow(body, atCond)).join(w.loops[^1][1])
    if next.same(head): break
    head = next
  let lp = w.loops.pop
  result = lp[0]
  if exitsAtCond: result = result.join(atCond)

proc jumpFlow(w: var Walk, e: Expr, env: Env): Env =
  result = deadEnv()
  case e.kind
  of exkBreak:
    if w.loops.len > 0: w.loops[^1][0] = w.loops[^1][0].join(env)
  of exkContinue:
    if w.loops.len > 0: w.loops[^1][1] = w.loops[^1][1].join(env)
  else:                                              # return
    var at = w.flow(e.returnVal, env)
    let gone = sessionNamed(e.returnVal, at)        # returned: the caller's now
    if gone != "": at.vals.del gone
    w.exitCheck(at, e.span.line)

proc callFlow(w: var Walk, e: Expr, env: Env): Env =
  let op = w.deviceOp(e)
  if op != nil: return w.opCall(e, op, env)
  result = env
  if e.kind == exkVar:
    if e.name in result.vals: result.vals.del e.name   # any other read hands it on
    return
  for ch in e.children: result = w.flow(ch, result)

proc fieldFlow(w: var Walk, e: Expr, env: Env): Env =
  ## `s.ok` and `s.value` only read the session: no hand-on.
  if sessionNamed(e, env) != "" or (e.fieldName == "ok" and e.receiver != nil and
     e.receiver.kind == exkVar and e.receiver.name in env.vals):
    return env
  w.flow(e.receiver, env)

proc flow(w: var Walk, e: Expr, env: Env): Env =
  if e == nil or env.dead: return env
  case e.kind
  of exkBlock:
    result = env
    for st in e.stmts: result = w.flow(st, result)
  of exkIf:
    let c = w.flow(e.cond, env)
    result = w.flow(e.thenBranch, c).join(
      if e.elseBranch != nil: w.flow(e.elseBranch, c) else: c)
  of exkMatch:
    let c = w.flow(e.subject, env)
    result = deadEnv()
    for arm in e.arms: result = result.join(w.flow(arm.body, c))
  of exkFor:
    result = w.loopFlow(w.flow(e.iterable, env), nil, e.body, true)
  of exkWhile:
    result = w.loopFlow(env, e.whileCond, e.whileBody, e.whileCond != nil)
  of exkBreak, exkContinue, exkReturn:
    result = w.jumpFlow(e, env)
  of exkEnter:
    result = w.enterFlow(e, env)
  of exkAssign:
    result = w.assignFlow(e, env)
  of exkField:
    result = w.fieldFlow(e, env)
  of exkCall, exkVar:
    result = w.callFlow(e, env)
  else:
    result = env
    for ch in e.children: result = w.flow(ch, result)

proc checkBody(w: var Walk, d: Decl) =
  var env = Env()
  for p in d.fnParams:
    if w.isHandleType(p.typ):
      env.vals[p.name] = Sess(s: w.allStates, line: 0)
  let fin = w.flow(d.fnBody, env)
  w.exitCheck(fin, d.span.line)

proc checkSessions*(res: Resolution, md: var SysModel) =
  ## Every fn, against every device that declares a protocol per handle.
  for name, dev in md.devices:
    if dev.handle == "" or dev.perProtocol.len == 0: continue
    var w = Walk(res: res, md: addr md, dev: dev)
    for t in dev.perProtocol:
      w.allStates.incl t.frm
      w.allStates.incl t.to
    for id, d in md.declOf:
      if d.kind != dkFn or d.fnBody == nil or id notin md.modOf: continue
      if md.owner.getOrDefault(id) != "" and md.devOf(md.owner[id]).name == name:
        continue                         # the device's own code implements it
      let (path, m) = md.modOf[id]
      w.file = path
      w.m = m
      w.fnName = writtenName(d)
      w.checkBody(d)
