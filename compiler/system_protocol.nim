# compiler/system_protocol.nim — protocol order (TK-SY15), the system layer's
# typestate (docs/design/SYSTEM-DECLARATIONS.md).
#
# A device's `protocol:` is a state machine over its operations and its own
# events:
#
#   protocol:
#     start: Unarmed
#     Unarmed -> Armed: armMinuteAlarm
#     Armed -> Alarmed: Minute          # the device's event
#     Alarmed -> Armed: acknowledgeAlarm
#
# Every body that uses an instance's operations is checked by flow analysis
# over SETS of states the instance can be in (typestate, Strom & Yemini): a
# call moves each state along its edge; branches join by union; a loop runs to
# a fixpoint (zero or more iterations); a `return` ends its path. Calls into
# helpers outside the device are followed, so a sequence split across fns is
# one sequence.
#
# Where a body starts decides how much is known:
#   * boot code (an instance with `phase: boot`, entered at `main`) starts at
#     the protocol's `start`;
#   * a handler of the device's own event starts where that event leads;
#   * anything else starts in every state.
# A call is reported only when no state it could be in allows it, so the
# check never guesses: an unknown start only catches orders that are wrong
# from anywhere.
import std/[strutils, tables, sets, sequtils, algorithm]
import ast, ast_ops, resolution, diagnostics, system_check

type
  States = HashSet[string]

  Proto = object
    inst: string             ## the instance whose protocol this is
    dev: DeviceDef
    labels: HashSet[string]  ## every operation and event on an edge
    states: States           ## every state named

  Flow = object
    res: Resolution
    md: ptr SysModel
    p: Proto
    reported: HashSet[string]
    depth: int
    modByPath: Table[string, Module]
    exits: States            ## the states at every `return` of the root body
    results: Table[string, (States, States)]
      ## `let r = dev.op` for an op with `ok`/`err` edges: the states only
      ## its success leads to, and those only its failure does

proc protoOf(md: SysModel, inst: SysInstance): Proto =
  result = Proto(inst: inst.name, dev: md.deviceOf(inst.device))
  for t in result.dev.protocol:
    result.labels.incl t.label
    result.states.incl t.frm
    result.states.incl t.to
  if result.dev.protoStart != "": result.states.incl result.dev.protoStart

proc step(p: Proto, s: States, label: string): States =
  for t in p.dev.protocol:
    if t.label == label and t.frm in s: result.incl t.to

proc sourcesOf(p: Proto, label: string): seq[string] =
  for t in p.dev.protocol:
    if t.label == label and t.frm notin result: result.add t.frm
  result.sort

proc targetsOf(p: Proto, label: string): States =
  for t in p.dev.protocol:
    if t.label == label: result.incl t.to

proc outcomeStep(p: Proto, s: States, label, outcome: string): States =
  ## The states `label` leads to from `s` on that result (or on either).
  for t in p.dev.protocol:
    if t.label == label and t.frm in s and t.outcome in ["", outcome]: result.incl t.to

proc hasOutcomes(p: Proto, label: string): bool =
  p.dev.protocol.anyIt(it.label == label and it.outcome != "")

proc flow(f: var Flow, e: Expr, s: States): States

var currentFile {.threadvar.}: string   # the file of the body being walked

proc callIn(f: var Flow, n: Expr, s: States, file: string): States =
  ## A call node: the protocol's operation, a helper to follow, or neither.
  if file notin f.modByPath: return s
  let m = f.modByPath[file]
  let callee = f.res.resolvedCallee(m, n)
  if callee == nil: return s
  let owner = f.md.owner.getOrDefault(key(callee))
  let label = writtenName(callee)
  if owner == f.p.inst and label in f.p.labels:
    let nxt = f.p.step(s, label)
    if nxt.len == 0:
      let k = file & ":" & $n.span.line & label
      if k notin f.reported:
        f.reported.incl k
        f.md[].atCode(dcSyProtocol, Site(file: file, line: n.span.line),
          f.p.inst & "." & label & " is out of order: " & f.p.dev.name &
          "'s protocol allows it from " & f.p.sourcesOf(label).join(", ") &
          ", and here " & f.p.inst & " can only be " & toSeq(s).sorted.join(", "))
      return s + f.p.targetsOf(label)   # recover without a cascade
    return nxt
  if owner != f.p.inst and callee.fnBody != nil and f.depth < 24 and
     key(callee) in f.md.modOf:
    inc f.depth
    let saved = currentFile
    currentFile = f.md.modOf[key(callee)][0]
    result = s
    for body in callee.ownExprs:
      if body != nil: result = f.flow(body, result)
    currentFile = saved
    dec f.depth
    return
  s


proc flowChildren(f: var Flow, e: Expr, s: States): States =
  result = s
  for ch in e.children:
    result = f.flow(ch, result)

proc flowLoop(f: var Flow, entry: States, cond, body: Expr): States =
  ## Zero or more iterations: run the body until no new state appears.
  result = if cond != nil: f.flow(cond, entry) else: entry
  for _ in 0 ..< 16:
    let again = f.flow(body, result)
    let joined = result + (if cond != nil: f.flow(cond, again) else: again)
    if joined == result: break
    result = joined

proc protoLabel(f: var Flow, n: Expr): string =
  ## The protocol operation of this instance that `n` calls, or "".
  if n == nil or n.kind notin {exkCall, exkVar} or currentFile notin f.modByPath: return ""
  let callee = f.res.resolvedCallee(f.modByPath[currentFile], n)
  if callee == nil or f.md.owner.getOrDefault(key(callee)) != f.p.inst: return ""
  let label = writtenName(callee)
  if label in f.p.labels: label else: ""

proc assignFlow(f: var Flow, e: Expr, s: States): States =
  ## `let r = dev.op`: as any call, and for an op whose edges depend on its
  ## result, what each result leads to, for a later guard on `r`.
  result = f.flowChildren(e, s)
  if not e.isDecl or e.target == nil or e.target.kind != exkVar: return
  let label = f.protoLabel(e.assignVal)
  if label == "" or not f.p.hasOutcomes(label): return
  let ok = f.p.outcomeStep(s, label, "ok")
  let err = f.p.outcomeStep(s, label, "err")
  f.results[e.target.name] = (ok - err, err - ok)

proc guardSplit(f: Flow, cond: Expr, c: States): (States, States) =
  ## `if r.ok:` / `if not r.ok:` on a recorded result: the branch where it
  ## succeeded drops the states only failure leads to, and the other way.
  var g = cond
  var negated = false
  if g != nil and g.kind == exkUnary and g.unaryOp == uoNot:
    g = g.operand
    negated = true
  if g == nil or g.kind != exkField or g.fieldName != "ok" or g.receiver == nil or
     g.receiver.kind != exkVar or g.receiver.name notin f.results:
    return (c, c)
  let (okOnly, errOnly) = f.results[g.receiver.name]
  let whenOk = c - errOnly
  let whenErr = c - okOnly
  if negated: (whenErr, whenOk) else: (whenOk, whenErr)

proc flow(f: var Flow, e: Expr, s: States): States =
  if e == nil or s.len == 0: return s
  case e.kind
  of exkBlock:
    result = s
    for st in e.stmts: result = f.flow(st, result)
  of exkIf:
    let c = f.flow(e.cond, s)
    let (onThen, onElse) = f.guardSplit(e.cond, c)
    result = f.flow(e.thenBranch, onThen) +
             (if e.elseBranch != nil: f.flow(e.elseBranch, onElse) else: onElse)
  of exkMatch:
    let c = f.flow(e.subject, s)
    for arm in e.arms: result = result + f.flow(arm.body, c)
  of exkFor:
    result = f.flowLoop(f.flow(e.iterable, s), nil, e.body)
  of exkWhile:
    result = f.flowLoop(s, e.whileCond, e.whileBody)
  of exkReturn:
    let at = f.flow(e.returnVal, s)
    if f.depth == 0: f.exits = f.exits + at
    result = initHashSet[string]()     # this path ends here
  of exkCall, exkVar:
    result = f.flowChildren(e, s)
    result = f.callIn(e, result, currentFile)
  of exkAssign:
    result = f.assignFlow(e, s)
  else:
    result = f.flowChildren(e, s)

proc bodyFlow(f: var Flow, d: Decl, start: States): States =
  ## The states the instance can be in when `d` ends, on any path.
  if key(d) notin f.md.modOf: return start
  let (path, _) = f.md.modOf[key(d)]
  let saved = currentFile
  currentFile = path
  f.exits = initHashSet[string]()
  f.results.clear
  var s = start
  for body in d.ownExprs:
    if body != nil: s = f.flow(body, s)
  currentFile = saved
  s + f.exits

proc checkHandlerEnd(f: var Flow, d: Decl, ev: string, ends: States) =
  ## A handler of the device's own event must leave the device where that
  ## event can come again, or it is the last one.
  let again = f.p.sourcesOf(ev).toHashSet
  let stuck = ends - again
  if stuck.len == 0 or key(d) notin f.md.declSite: return
  let site = f.md.declSite[key(d)]
  f.md[].atCode(dcSyProtocol, site, "the " & ev & " handler can leave " & f.p.inst &
    " in " & toSeq(stuck).sorted.join(", ") & ", from which " & ev &
    " never comes again (" & f.p.dev.name & "'s protocol raises it from " &
    toSeq(again).sorted.join(", ") & ")")

proc eventOf(d: Decl): string =
  ## The `Registry.Event` an actor's handler handles: written `Reg.Ev`, or
  ## lowered to `event_Reg_Ev`.
  let n = writtenName(d)
  if '.' in n: return n
  if n.startsWith("event_"):
    let rest = n["event_".len .. ^1]
    let i = rest.find('_')
    if i > 0: return rest[0 ..< i] & "." & rest[i + 1 .. ^1]
  ""

proc startFor(md: SysModel, p: Proto, d: Decl): States =
  ## Boot's `main` starts at `start`; a handler of the device's own event
  ## where that event leads; anything else anywhere.
  let owner = md.owner.getOrDefault(key(d))
  if writtenName(d) == "main" and md.phaseOf(owner) == "boot" and p.dev.protoStart != "":
    return [p.dev.protoStart].toHashSet
  let ev = eventOf(d)
  if ev != "" and ev in p.labels and ev in p.dev.raises:
    return p.targetsOf(ev)
  p.states

proc checkProtocolNames(md: var SysModel) =
  ## Every label on a protocol edge is one of the device's own operations or
  ## events, and `start` names a state an edge uses: a typo would make an
  ## edge that never matches.
  for name, dev in md.devices:
    let file = md.deviceFile.getOrDefault(name)
    let known = (dev.serves & dev.setup & dev.raises).toHashSet
    var states: HashSet[string]
    for t in dev.protocol:
      states.incl t.frm
      states.incl t.to
      if t.label notin known:
        md.atCode(dcSyUnknownName, Site(file: file, line: t.line), name &
          "'s protocol names '" & t.label & "', which is not one of its operations " &
          "(serves, setup) or events (raises)")
    if dev.protoStart != "" and dev.protoStart notin states:
      md.atCode(dcSyUnknownName, Site(file: file, line: dev.line), name &
        "'s protocol starts at '" & dev.protoStart & "', which no edge names")

proc checkProtocols*(res: Resolution, md: var SysModel) =
  ## Every body owned by another instance, against each instance's protocol.
  md.checkProtocolNames
  for inst in md.sys.instances:
    let p = md.protoOf(inst)
    if p.dev.protocol.len == 0: continue
    var f = Flow(res: res, md: addr md, p: p)
    for id, (path, m) in md.modOf: f.modByPath[path] = m
    for id, owner in md.owner:
      if owner == "" or owner == inst.name or id notin md.declOf: continue
      let d = md.declOf[id]
      if d.kind != dkFn or d.fnBody == nil: continue
      if id in md.actorOfHandler: continue   # a lifted forwarder: one send, no client code
      let ends = f.bodyFlow(d, md.startFor(p, d))
      let ev = eventOf(d)
      if ev != "" and ev in p.labels and ev in p.dev.raises:
        f.checkHandlerEnd(d, ev, ends)
