# compiler/system_protocol.nim — protocol order (TK-SY15), the system layer's
# typestate (docs/design/SYSTEM-DECLARATIONS.md).
#
# A device's `protocol:` is a state machine over its operations and its own
# events:
#
#   protocol:
#     start: Unarmed
#     Unarmed -> Armed: armMinuteAlarm
#     Armed -> Armed: readClock          # staying needs nothing
#     Armed -> Alarmed: Minute           # the device's event: the hardware moves it
#     Alarmed -> Armed: acknowledgeAlarm
#
# Every MOVE the code makes is written (owner, 2026-11-29): a call does not
# change the state, it makes its edges possible, and the code enters the new
# state explicitly once it knows the operation did its work:
#
#   let r = armMinuteAlarm
#   if not r.ok:
#     return 1
#   enter rtc: Armed
#
# The check is flow analysis over SETS of states the instance can be in
# (typestate, Strom & Yemini), carrying beside them the states a call on this
# path has made enterable:
#   * a call is allowed when some state the instance can be in has an edge
#     labelled with it; it makes that edge's target enterable;
#   * `enter x: S` is allowed when S is enterable on EVERY path that reaches
#     it; the instance is then in S, and nothing is enterable;
#   * branches join by union of states and intersection of what is
#     enterable; a loop runs to a fixpoint; a `return` ends its path. Calls
#     into helpers outside the device are followed, enters in them too.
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
import ast, ast_ops, resolution, diagnostics, system_check, parser_stringify

type
  States = HashSet[string]

  St = object
    ## Where the instance can be, and what a call on every path here has
    ## made enterable. No states: no path reaches here. `guarded`: inside
    ## `if x is S:`, where the code has tested the run-time state.
    s, e: States
    guarded: bool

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
    exits: St                ## the states at every `return` of the root body
    calleeExits: seq[St]     ## the returns of each helper being followed

proc dead(x: St): bool = x.s.len == 0

proc join(a, b: St): St =
  if a.dead: return b
  if b.dead: return a
  St(s: a.s + b.s, e: a.e * b.e, guarded: a.guarded and b.guarded)

proc protoOf(md: SysModel, inst: SysInstance): Proto =
  result = Proto(inst: inst.name, dev: md.deviceOf(inst.device))
  for t in result.dev.protocol:
    result.labels.incl t.label
    result.states.incl t.frm
    result.states.incl t.to
  if result.dev.protoStart != "": result.states.incl result.dev.protoStart

proc targetsFrom(p: Proto, s: States, label: string): States =
  ## Where `label` leads from `s`, staying put excluded.
  for t in p.dev.protocol:
    if t.label == label and t.frm in s and t.to != t.frm: result.incl t.to

proc asyncReach(p: Proto, s: States): States =
  ## Where the part's own events can move it from `s` with no code running:
  ## the hardware raises them at any time (stress finding 8).
  result = s
  var grew = true
  while grew:
    grew = false
    for t in p.dev.protocol:
      if t.label in p.dev.raises and t.frm in result and t.to notin result:
        result.incl t.to
        grew = true

proc eventTargets(p: Proto): States =
  ## The states the part's own events lead to.
  for t in p.dev.protocol:
    if t.label in p.dev.raises: result.incl t.to

proc allows(p: Proto, s: States, label: string): bool =
  p.dev.protocol.anyIt(it.label == label and it.frm in s)

proc sourcesOf(p: Proto, label: string): seq[string] =
  for t in p.dev.protocol:
    if t.label == label and t.frm notin result: result.add t.frm
  result.sort

proc targetsOf(p: Proto, label: string): States =
  for t in p.dev.protocol:
    if t.label == label: result.incl t.to

proc entersInto(p: Proto, state: string): seq[string] =
  ## `Unarmed by armMinuteAlarm`: how the protocol reaches `state`.
  for t in p.dev.protocol:
    if t.to == state and t.frm != state: result.add t.frm & " by " & t.label
  result.sort

proc flow(f: var Flow, e: Expr, x: St): St

var currentFile {.threadvar.}: string   # the file of the body being walked

proc report(f: var Flow, line: int, key, msg: string) =
  let k = currentFile & ":" & $line & key
  if k in f.reported: return
  f.reported.incl k
  f.md[].atCode(dcSyProtocol, Site(file: currentFile, line: line), msg)

proc followHelper(f: var Flow, callee: Decl, x: St): St =
  inc f.depth
  let saved = currentFile
  currentFile = f.md.modOf[key(callee)][0]
  result = x
  f.calleeExits.add St()
  for body in callee.ownExprs:
    if body != nil: result = f.flow(body, result)
  result = result.join(f.calleeExits.pop)      # a helper's returns come back here
  currentFile = saved
  dec f.depth

proc callIn(f: var Flow, n: Expr, x: St): St =
  ## A call node: the protocol's operation, a helper to follow, or neither.
  if currentFile notin f.modByPath: return x
  let callee = f.res.resolvedCallee(f.modByPath[currentFile], n)
  if callee == nil: return x
  let owner = f.md.owner.getOrDefault(key(callee))
  let label = writtenName(callee)
  if owner == f.p.inst and label in f.p.labels:
    result = x
    if not f.p.allows(x.s, label):
      f.report(n.span.line, label, f.p.inst & "." & label & " is out of order: " &
        f.p.dev.name & "'s protocol allows it from " & f.p.sourcesOf(label).join(", ") &
        ", and here " & f.p.inst & " can only be " & toSeq(x.s).sorted.join(", "))
      result.e = result.e + (f.p.targetsOf(label) - x.s)   # recover without a cascade
    else:
      result.e = result.e + f.p.targetsFrom(x.s, label)
      if not x.guarded:
        # A state the part's own events lead to can be there at any time,
        # whatever the code knows: such a state that does not allow the call
        # needs a run-time test first.
        let moved = f.p.asyncReach(x.s) * f.p.eventTargets
        let bad = toSeq(moved).filterIt(not f.p.allows([it].toHashSet, label)).sorted
        if bad.len > 0:
          let evs = f.p.dev.protocol.filterIt(it.label in f.p.dev.raises and it.to in bad).mapIt(it.label)
          f.report(n.span.line, label & "async", f.p.inst & "." & label & " can find " &
            f.p.inst & " already " & bad.join(", ") & ": " & evs.deduplicate.join(", ") &
            " can move it there at any time, and " & f.p.dev.name & "'s protocol allows " &
            label & " only from " & f.p.sourcesOf(label).join(", ") & ". Test it first: `if " &
            f.p.inst & " is " & f.p.sourcesOf(label)[0] & ":`")
    return
  if owner != f.p.inst and callee.fnBody != nil and f.depth < 24 and
     key(callee) in f.md.modOf:
    return f.followHelper(callee, x)
  x

proc enterFlow(f: var Flow, e: Expr, x: St): St =
  ## `enter rtc: Armed`: allowed when a call on every path made it enterable.
  if e.enterTarget != f.p.inst: return x
  let want = e.enterState
  if want notin x.s or x.s.len > 1:
    if want notin x.e:
      let how = f.p.entersInto(want)
      f.report(e.span.line, "enter" & want, "enter " & f.p.inst & ": " & want &
        ", but nothing on every path here makes that move: " & f.p.dev.name &
        "'s protocol enters " & want & (if how.len > 0: " from " & how.join(", ")
        else: " from no other state") & ", and here " & f.p.inst & " can be " &
        toSeq(x.s).sorted.join(", "))
  St(s: [want].toHashSet, e: initHashSet[string]())

proc stateTest(f: Flow, cond: Expr, c: St): (St, St) =
  ## `if x is S:` (or `if not x is S:`): the branch where the run-time test
  ## held knows the part is in S, checked against the async moves too.
  var g = cond
  var negated = false
  if g != nil and g.kind == exkUnary and g.unaryOp == uoNot:
    g = g.operand
    negated = true
  if g == nil or g.kind != exkStateIs or g.enterTarget != f.p.inst: return (c, c)
  let wide = f.p.asyncReach(c.s)
  var yes = St(s: wide * [g.enterState].toHashSet, e: c.e, guarded: true)
  var no = St(s: c.s - [g.enterState].toHashSet, e: c.e, guarded: c.guarded)
  if yes.s.len == 0: yes = St()          # the test cannot hold here
  if negated: (no, yes) else: (yes, no)

proc flowChildren(f: var Flow, e: Expr, x: St): St =
  result = x
  for ch in e.children:
    result = f.flow(ch, result)

proc flowLoop(f: var Flow, entry: St, cond, body: Expr): St =
  ## Zero or more iterations: run the body until nothing changes.
  result = if cond != nil: f.flow(cond, entry) else: entry
  for _ in 0 ..< 16:
    let again = f.flow(body, result)
    let joined = result.join(if cond != nil: f.flow(cond, again) else: again)
    if joined.s == result.s and joined.e == result.e: break
    result = joined

proc flow(f: var Flow, e: Expr, x: St): St =
  if e == nil or x.dead: return x
  case e.kind
  of exkBlock:
    result = x
    for st in e.stmts: result = f.flow(st, result)
  of exkIf:
    let c = f.flow(e.cond, x)
    let (onThen, onElse) = f.stateTest(e.cond, c)
    result = f.flow(e.thenBranch, onThen).join(
      if e.elseBranch != nil: f.flow(e.elseBranch, onElse) else: onElse)
  of exkMatch:
    let c = f.flow(e.subject, x)
    result = St()
    for arm in e.arms: result = result.join(f.flow(arm.body, c))
  of exkFor:
    result = f.flowLoop(f.flow(e.iterable, x), nil, e.body)
  of exkWhile:
    result = f.flowLoop(x, e.whileCond, e.whileBody)
  of exkReturn:
    let at = f.flow(e.returnVal, x)
    if f.depth == 0: f.exits = f.exits.join(at)
    else: f.calleeExits[^1] = f.calleeExits[^1].join(at)
    result = St()                      # this path ends here
  of exkEnter:
    result = f.enterFlow(e, x)
  of exkCall, exkVar:
    result = f.flowChildren(e, x)
    result = f.callIn(e, result)
  else:
    result = f.flowChildren(e, x)

proc bodyFlow(f: var Flow, d: Decl, start: States): States =
  ## The states the instance can be in when `d` ends, on any path.
  if key(d) notin f.md.modOf: return start
  let (path, _) = f.md.modOf[key(d)]
  let saved = currentFile
  currentFile = path
  f.exits = St()
  var x = St(s: start)
  for body in d.ownExprs:
    if body != nil: x = f.flow(body, x)
  currentFile = saved
  x.join(f.exits).s

proc checkHandlerEnd(f: var Flow, d: Decl, ev: string, ends: States) =
  ## A handler of the device's own event must leave the device where that
  ## event can come again, or in one of the protocol's `end:` states (where
  ## stopping is meant: a fault disarms the drive until it is reset).
  let again = f.p.sourcesOf(ev).toHashSet
  let stuck = ends - again - f.p.dev.protoEnds.toHashSet
  if stuck.len == 0 or key(d) notin f.md.declSite: return
  let site = f.md.declSite[key(d)]
  f.md[].atCode(dcSyProtocol, site, "the " & ev & " handler can leave " & f.p.inst &
    " in " & toSeq(stuck).sorted.join(", ") & ", from which " & ev &
    " never comes again (" & f.p.dev.name & "'s protocol raises it from " &
    f.p.sourcesOf(ev).join(", ") & "; if stopping there is meant, declare it `end: " &
    toSeq(stuck).sorted.join(", ") & "`)")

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
    let known = (dev.serves & dev.setup & dev.raises &
                 (if dev.resetOp != "": @[dev.resetOp] else: @[])).toHashSet
    var states: HashSet[string]
    for t in dev.protocol & dev.perProtocol:
      states.incl t.frm
      states.incl t.to
      if t.label notin known:
        md.atCode(dcSyUnknownName, Site(file: file, line: t.line), name &
          "'s protocol names '" & t.label & "', which is not one of its operations " &
          "(serves, setup) or events (raises)")
    for start in [dev.protoStart, dev.perStart]:
      if start != "" and start notin states:
        md.atCode(dcSyUnknownName, Site(file: file, line: dev.line), name &
          "'s protocol starts at '" & start & "', which no edge names")
    for e in dev.protoEnds & dev.perEnds:
      if e notin states:
        md.atCode(dcSyUnknownName, Site(file: file, line: dev.line), name &
          "'s protocol ends at '" & e & "', which no edge names")

proc checkEnterNode(md: var SysModel, n: Expr, path: string) =
  ## One `enter x: S` / `x is S`: x a part with a protocol, S one of its
  ## states (a session variable is the session check's).
  if n.enterTarget notin md.instOf:
    if n.kind == exkStateIs or not toSeq(md.devices.values).anyIt(it.handle != ""):
      md.atCode(dcSySystemForm, Site(file: path, line: n.span.line),
        $n.toString & ", but " & n.enterTarget & " is not an instance of " & md.sys.name &
        (if n.kind == exkStateIs: IsUses else: ""))
    return
  let dev = md.devOf(n.enterTarget)
  var states: HashSet[string]
  for t in dev.protocol:
    states.incl t.frm
    states.incl t.to
  if n.enterState notin states:
    md.atCode(dcSyUnknownName, Site(file: path, line: n.span.line),
      $n.toString & ", but " & dev.name & "'s protocol has no state " & n.enterState &
      (if states.len > 0: " (it has " & toSeq(states).sorted.join(", ") & ")"
       else: " (it declares no protocol)"))

proc checkHandoverNames(md: var SysModel, n: Expr, path: string, buffers: HashSet[string]) =
  ## `lend B to X` / `take B from X`: B a declared buffer, X a part.
  let verb = if n.hoTake: "take " & n.hoBuffer & " from " else: "lend " & n.hoBuffer & " to "
  if n.hoBuffer notin buffers:
    md.atCode(dcSySystemForm, Site(file: path, line: n.span.line), verb & n.hoPart &
      ", but " & n.hoBuffer & " is not a declared buffer")
  if n.hoPart notin md.instOf:
    md.atCode(dcSySystemForm, Site(file: path, line: n.span.line), verb & n.hoPart &
      ", but " & n.hoPart & " is not an instance of " & md.sys.name)

proc declaredBuffers(md: SysModel): HashSet[string] =
  for id, (path, m) in md.modOf:
    for d in m.allDecls:
      if d != nil and d.kind == dkBuffer: result.incl d.name

proc checkEnterNames(md: var SysModel) =
  ## Every `enter` and `is` names a part and one of its protocol's states;
  ## every `lend`/`take` a buffer and a part.
  let buffers = md.declaredBuffers
  for id, d in md.declOf:
    if d.kind != dkFn or key(d) notin md.modOf: continue
    let path = md.modOf[key(d)][0]
    for body in d.ownExprs:
      if body == nil: continue
      for n in body.nodes:
        if n.kind in {exkEnter, exkStateIs}: md.checkEnterNode(n, path)
        elif n.kind == exkHandover: md.checkHandoverNames(n, path, buffers)

proc checkProtocols*(res: Resolution, md: var SysModel) =
  ## Every body owned by another instance, against each instance's protocol.
  md.checkProtocolNames
  md.checkEnterNames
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

proc stateCodes(dev: DeviceDef): seq[string] =
  ## A protocol's states as the run-time shadow numbers them: `start` is 0,
  ## the rest in name order.
  var rest: HashSet[string]
  for t in dev.protocol:
    rest.incl t.frm
    rest.incl t.to
  rest.excl dev.protoStart
  result = @[dev.protoStart] & toSeq(rest).sorted

proc numberParts*(md: SysModel, mods: seq[ModuleRow]) =
  ## Each `enter` / `is` on a part gets the part's slot in the run-time
  ## state table and the state's code, for the backends to print.
  var slot: Table[string, int]
  for inst in md.sys.instances:
    if md.devOf(inst.name).protocol.len > 0: slot[inst.name] = slot.len
  for (_, _, m) in mods:
    for body in m.bodies:
      for n in body.nodes:
        if n.kind notin {exkEnter, exkStateIs} or n.enterTarget notin slot: continue
        let codes = md.devOf(n.enterTarget).stateCodes
        n.partSlot = slot[n.enterTarget] + 1
        n.stateCode = max(codes.find(n.enterState), 0)
