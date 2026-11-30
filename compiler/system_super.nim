# compiler/system_super.nim — supervisors (TK-SY25): recover by restarting,
# not by repairing (owner, 2026-11-30: "an actor singleton getting ownership
# of all the parts in order to reset them").
#
#   system Player:
#     sup: Supervisor
#       owns: stream, synth           # parts: only sup resets them
#       restarts: one_for_all         # or one_for_one (the default)
#   device DmaStream:
#     fails on AudioEvents.DmaError   # what counts as this part failing
#     reset stopStream                # back to `start` from any state
#
#   actor Supervisor [fulfils: sup]:
#     on AudioEvents.DmaError():
#       stopStream                    # only the owner resets a part
#       enter stream: Idle
#       restart synth                 # an actor part: its fields back to their initial values
#       lend Ping to stream           # the owner acts for its parts, as boot does
#
# Checked, not generated (as `bind` and `enter`): the supervisor's handlers
# are ordinary code, held to the declaration:
#   * a part has at most one supervisor; a part that `fails on` an event has one;
#   * the supervisor handles every failure event of every part it owns;
#   * that handler resets what its strategy restarts (the failed part, or all
#     of them), and enters each reset part's `start`;
#   * parts that lend each other buffers or hold a share are coupled: they
#     restart together (`one_for_all`);
#   * only the owner resets a part, restarts it, or (after boot) sets it up;
#   * a device's reset leads every state of its protocol back to `start`.
import std/[strutils, tables, sets, sequtils, algorithm]
import ast, ast_ops, resolution, diagnostics, system_types, system_check

var restartSites*: Table[NodeId, string]   ## a lowered `restart x` block -> x

# --- lowering `restart x`, before checking ---------------------------------

proc actorOfPart(mods: seq[Module], part, device: string): Decl =
  for m in mods:
    for d in m.allDecls:
      if d != nil and d.kind == dkActor and actorFulfils(d) in [part, device]: return d

proc partDevice(mods: seq[Module], part: string): string =
  for m in mods:
    for d in m.allDecls:
      if d != nil and d.kind == dkSystem:
        for i in d.system.instances:
          if i.name == part: return i.device

proc resetBlock(e: Expr, actor: Decl): Expr =
  ## `restart x` as what it does: each field of x's actor back to its
  ## initialiser (`Synth.phase = 0`).
  result = Expr(span: e.span, kind: exkBlock)
  for f in actor.actorFields:
    if f.default == nil: continue
    var init = deepCopy(f.default)
    clearIds(init)
    result.stmts.add Expr(span: e.span, kind: exkAssign,
      target: Expr(span: e.span, kind: exkField, fieldName: f.name,
                   receiver: Expr(span: e.span, kind: exkActorRef, refName: actor.name)),
      assignVal: init)
  fillIdsIn(result)

proc lowerIn(e: var Expr, mods: seq[Module], err: var string) =
  if e == nil or err != "": return
  if e.kind == exkRestart:
    let part = e.restartPart
    let actor = actorOfPart(mods, part, partDevice(mods, part))
    if actor == nil:
      err = $e.span.line & ": restart " & part & ", but no actor fulfils " & part &
        " (restart resets an actor part's fields)"
      return
    e = resetBlock(e, actor)
    restartSites[e.id] = part
    return
  for c in e.childSlots: lowerIn(c, mods, err)

proc lowerRestarts*(mods: seq[Module]): string =
  ## Every `restart x` becomes the block of x's field resets; the block is
  ## remembered as a restart of x for the supervision check.
  restartSites.clear
  for m in mods:
    for d in m.allDecls:
      if d == nil: continue
      for c in d.ownExprSlots:
        lowerIn(c, mods, result)
        if result != "": return

# --- the check (after the system model is built) ---------------------------

proc report(md: var SysModel, site: Site, msg: string) =
  md.atCode(dcSySupervise, site, msg)

proc coupled(md: SysModel, a, b: string): string =
  ## Why two parts must restart together: a lend between them, or a share.
  for e in md.sys.edges:
    if e.lends.len > 0 and ((e.frm == a and e.to == b) or (e.frm == b and e.to == a)):
      return "lends " & e.lends.join(", ")
  for s in md.sys.shares:
    if a in s.sharers and b in s.sharers: return "share " & s.name

type Resets = object
  reset, entered: HashSet[string]

proc moduleAt(md: SysModel, file: string): (bool, Module) =
  for id, (path, mm) in md.modOf:
    if path == file: return (true, mm)

proc resetsIn(res: Resolution, md: SysModel, body: Expr, file: string, r: var Resets,
              depth = 0)

proc noteCallReset(res: Resolution, md: SysModel, m: Module, n: Expr, r: var Resets,
                   depth: int) =
  ## A call of a part's `reset` operation; a helper is followed.
  let callee = res.resolvedCallee(m, n)
  if callee == nil: return
  let owner = md.owner.getOrDefault(key(callee))
  if owner != "" and owner in md.instOf and writtenName(callee) == md.devOf(owner).resetOp:
    r.reset.incl owner
  elif owner == "" and callee.fnBody != nil and key(callee) in md.modOf:
    resetsIn(res, md, callee.fnBody, md.modOf[key(callee)][0], r, depth + 1)

proc resetsIn(res: Resolution, md: SysModel, body: Expr, file: string, r: var Resets,
              depth = 0) =
  ## What a handler resets: a call of a part's `reset` operation, a `restart`,
  ## and the `enter p: start` after it; followed into helpers.
  if body == nil or depth > 24: return
  let (found, m) = md.moduleAt(file)
  for n in body.nodes:
    if n.kind == exkBlock and n.id in restartSites: r.reset.incl restartSites[n.id]
    elif n.kind == exkEnter: r.entered.incl n.enterTarget & ":" & n.enterState
    elif n.kind in {exkCall, exkVar} and found: res.noteCallReset(md, m, n, r, depth)

proc handlerOf(md: SysModel, sup, event: string): int =
  ## The supervisor's handler of `event` (its actor's own, not the forwarder).
  result = -1
  for h in md.handlersOf.getOrDefault(event):
    if md.owner.getOrDefault(h) == sup:
      result = h
      if h notin md.actorOfHandler: return

proc checkHandler(res: Resolution, md: var SysModel, sup, child, event: string,
                  children: seq[string]) =
  let inst = md.instOf[sup]
  var h = md.handlerOf(sup, event)
  if h < 0:
    md.atDecl(dcSySupervise, inst.line, sup & " owns " & child & ", which fails on " & event &
      ", but " & sup & " has no handler of it")
    return
  # a forwarder sends to the actor's own handler, where the work is
  for real in md.forwardedTo(h): h = real
  var r: Resets
  resetsIn(res, md, md.declOf[h].fnBody, md.modOf[h][0], r)
  let want = if inst.restarts == "one_for_all": children else: @[child]
  let site = md.declSite.getOrDefault(h)
  for p in want:
    if p notin r.reset:
      md.report(site, "the " & event & " handler does not restart " & p &
        (if inst.restarts == "one_for_all": " (" & sup & " restarts one_for_all)" else: "") &
        ": call " & p & "'s reset (" & md.devOf(p).resetOp & ") or `restart " & p & "`")
    elif md.devOf(p).protocol.len > 0 and (p & ":" & md.devOf(p).protoStart) notin r.entered:
      md.report(site, "the " & event & " handler resets " & p & " but does not `enter " &
        p & ": " & md.devOf(p).protoStart & "`: say where the reset leaves it")

proc checkResetEdges(md: var SysModel, name: string, dev: DeviceDef) =
  ## A reset leads every state of the protocol back to `start`.
  if dev.resetOp == "" or dev.protocol.len == 0: return
  var states: HashSet[string]
  for t in dev.protocol:
    states.incl t.frm
    states.incl t.to
  for s in toSeq(states).sorted:
    if not dev.protocol.anyIt(it.frm == s and it.label == dev.resetOp and it.to == dev.protoStart):
      md.atCode(dcSySupervise, Site(file: md.deviceFile.getOrDefault(name), line: dev.line),
        name & "'s reset " & dev.resetOp & " must lead every state back to " & dev.protoStart &
        ", and " & s & " has no `" & s & " -> " & dev.protoStart & ": " & dev.resetOp & "`")

proc checkRestartSites(md: var SysModel)

proc checkOwnedOnce(md: var SysModel) =
  ## A part has at most one supervisor; a part that can fail has one.
  let supOf = md.supervisorOf
  var seen: Table[string, string]
  for inst in md.sys.instances:
    for o in inst.owns:
      if o in md.instOf:
        if o in seen and seen[o] != inst.name:
          md.atDecl(dcSySupervise, inst.line, o & " is owned by both " & seen[o] & " and " & inst.name)
        seen[o] = inst.name
  for inst in md.sys.instances:
    let dev = md.devOf(inst.name)
    if dev.failsOn.len > 0 and inst.name notin supOf:
      md.atDecl(dcSySupervise, inst.line, inst.name & " fails on " & dev.failsOn.join(", ") &
        ", but no supervisor owns it (a supervisor's `owns: " & inst.name & "`)")

proc checkCoupling(md: var SysModel, sup: SysInstance, children: seq[string]) =
  ## Parts that lend each other buffers or hold a share restart together.
  if sup.restarts == "one_for_all": return
  for i in 0 ..< children.len:
    for j in i + 1 ..< children.len:
      let why = md.coupled(children[i], children[j])
      if why != "":
        md.atDecl(dcSySupervise, sup.line, children[i] & " and " & children[j] &
          " are coupled (" & why & "): they restart together: `restarts: one_for_all`")

proc checkSupervisors*(res: Resolution, md: var SysModel) =
  ## Every supervisor against the parts it owns, and who may restart what.
  md.checkOwnedOnce
  for name, dev in md.devices: md.checkResetEdges(name, dev)
  for sup in md.sys.instances:
    let children = sup.owns.filterIt(it in md.instOf)
    if children.len == 0: continue
    md.checkCoupling(sup, children)
    for c in children:
      for ev in md.devOf(c).failsOn:
        res.checkHandler(md, sup.name, c, ev, children)
  md.checkRestartSites

proc checkRestartSites(md: var SysModel) =
  ## Only a part's supervisor restarts it.
  let supOf = md.supervisorOf
  for id, d in md.declOf:
    if d.kind != dkFn or d.fnBody == nil or id notin md.modOf: continue
    let caller = md.owner.getOrDefault(id)
    for n in d.fnBody.nodes:
      if n.kind == exkBlock and n.id in restartSites:
        let part = restartSites[n.id]
        if supOf.getOrDefault(part) != caller:
          md.report(Site(file: md.modOf[id][0], line: n.span.line), caller & " restarts " &
            part & ", but only " & part & "'s supervisor may" &
            (if part in supOf: " (" & supOf[part] & ")" else: " (it has none)"))
