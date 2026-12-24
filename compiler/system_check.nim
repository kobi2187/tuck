# compiler/system_check.nim — the system layer, checked
# (docs/design/SYSTEM-DECLARATIONS.md).
#
# A program may declare `device`s (a part's contract) and one `system` (the
# parts wired together); its code says which instance it implements with
# `fulfils` (a module), `[fulfils: x]` (a fn) or an actor's `fulfils: x`
# attribute. This pass compares the code to the declaration the way effects
# are compared to signatures — by the tags the checker already recorded at
# call edges, raises, handlers, register accesses and binds, never by reading
# code to guess — and reports each disagreement on its side:
#
#   * the code does MORE than declared: at the code site (TK-SY01..07, 11, 12,
#     14, 15..17);
#   * the declaration claims MORE than the code does: at the declaration line
#     (TK-SY08, 10).
#
# Warnings by default; `system NAME [strict]:` makes them errors (ruled
# 2026-11-29). Protocol order (TK-SY15), leases (TK-SY16) and pins (TK-SY17)
# are system_protocol.nim, system_lease.nim and system_pins.nim.
#
# Pure code needs no place (finding F1): a fn in no instance acts for whoever
# calls it.
import std/[strutils, tables, sets, sequtils, algorithm, os]
import ast, ast_ops, ast_query, resolution, typecheck_registry, diagnostics

type
  ModuleRow* = tuple[name, path: string, m: Module]

  SysFinding* = object
    code*: DiagCode
    file*: string         ## the full path
    line*: int
    side*: string         ## "code", "declaration" or "budget"
    msg*: string

  Site* = object
    file*: string         ## the full path
    line*: int

  FactKind* = enum fkCall, fkRaise, fkHw
  Fact* = object
    kind*: FactKind
    frm*, to*, item*: string
    site*: Site
    inSetup*: bool        ## reached from one of the device's `setup` operations
    callee*: Decl         ## fkCall: the fn called
    via*: int             ## the owned fn (an entry point) whose body this came from

  SysModel* = object
    ## The program, seen from the system layer.
    sys*: SystemDef
    sysFile*: string
    devices*: Table[string, DeviceDef]
    deviceFile*: Table[string, string]   ## device name -> the file declaring it
    owner*: Table[int, string]          ## decl id -> instance
    declSite*: Table[int, Site]
    declName*: Table[int, string]
    declOf*: Table[int, Decl]
    modOf*: Table[int, (string, Module)]
    handlersOf*: Table[string, seq[int]]    ## "Reg.Ev" -> handler decl ids
    actorOfHandler*: Table[int, string]   ## a lifted registry forwarder -> its actor
    setupOps*: Table[string, HashSet[string]]
    instOf*: Table[string, SysInstance]
    facts*: seq[Fact]
    found*: seq[SysFinding]
    pinUses*: HashSet[string]         ## `imu drives PA4`: what the code does, for the manifest
    inferred*: Table[string, seq[string]]  ## "garden -> rtc" -> what the code carries along it

proc key*(d: Decl): int = int(uint32(d.id))

const HardwareRules* = {dcSyForeignRegister, dcSyUnclaimedRegister, dcSyBindMismatch,
                        dcSyUnboundLine, dcSyPin}
  ## Always errors, `[strict]` or not (owner, 2026-11-29: "hw should be
  ## strict"): registers, pins and interrupt lines are the board itself.

const IsUses* = ", nor a variable. `x is S` tests a part's protocol state, or which " &
  "variant a variable's sum holds; a registry's most recent event is " &
  "`Registry.latest is Event`"

const AlwaysErrors* = HardwareRules + {dcSyBareEdge, dcSyShare, dcSySupervise, dcSySystemForm}
  ## Errors whatever `[strict]` says: the hardware, and an edge that names
  ## nothing (owner, 2026-11-30: no bare edges).

proc siteOf*(path: string, sp: Span): Site = Site(file: path, line: sp.line)

proc `$`*(s: Site): string = extractFilename(s.file) & ":" & $s.line

proc deviceOf*(md: SysModel, name: string): DeviceDef =
  ## A device with everything its `+` parts contribute (set union).
  result = md.devices.getOrDefault(name, DeviceDef(name: name))
  for inc in result.includes:
    let part = md.deviceOf(inc)
    result.raises.add part.raises
    result.serves.add part.serves
    result.setup.add part.setup
    result.bounds.add part.bounds
    result.protocol.add part.protocol
    if result.protoStart == "": result.protoStart = part.protoStart

proc devOf*(md: SysModel, inst: string): DeviceDef =
  md.deviceOf(md.instOf.getOrDefault(inst).device)

proc phaseOf*(md: SysModel, inst: string): string = md.instOf.getOrDefault(inst).phase

proc atCode*(md: var SysModel, code: DiagCode, site: Site, msg: string) =
  md.found.add SysFinding(code: code, file: site.file, line: site.line, side: "code", msg: msg)

proc atDecl*(md: var SysModel, code: DiagCode, line: int, msg: string) =
  md.found.add SysFinding(code: code, file: md.sysFile, line: line, side: "declaration", msg: msg)

# --- indexing the program and its declarations ------------------------------------

proc forwardedActor(d: Decl): string =
  ## A registry handler lifted beside an actor: a body that is one send.
  let b = d.fnBody
  if d.kind == dkFn and d.isOnHandler and b != nil and b.kind == exkBlock and
     b.stmts.len == 1 and b.stmts[0] != nil and b.stmts[0].kind == exkSend:
    return b.stmts[0].sendActor
  ""

proc indexDecl(md: var SysModel, d: Decl, path: string, m: Module) =
  md.declSite[key(d)] = siteOf(path, d.span)
  md.declName[key(d)] = writtenName(d)
  md.declOf[key(d)] = d
  md.modOf[key(d)] = (path, m)
  if d.kind == dkFn and d.isOnHandler and not isImportedCopy(d):
    md.handlersOf.mgetOrPut(writtenName(d), @[]).add key(d)
    let a = forwardedActor(d)
    if a != "": md.actorOfHandler[key(d)] = a

proc indexProgram(md: var SysModel, mods: seq[ModuleRow]) =
  ## Every declaration, an actor's handlers included (allDecls stops at the
  ## actor), and the system layer's own declarations.
  for (modName, path, m) in mods:
    for d in m.allDecls:
      if d == nil or isImportedCopy(d): continue
      md.indexDecl(d, path, m)
      case d.kind
      of dkActor:
        for h in d.handlers:
          if h != nil: md.indexDecl(h, path, m)
      of dkDevice:
        md.devices[d.device.name] = d.device
        md.deviceFile[d.device.name] = path
      of dkSystem:
        md.sys = d.system
        md.sysFile = path
      else: discard

proc instanceName(md: var SysModel, target: string, site: Site): string =
  ## What a `fulfils` names: an instance (`radio`, `Quad.radio`), or a DEVICE
  ## (`Icm42688`), as an object names the interface it satisfies. A device
  ## names its one instance; with several, the code must name which.
  var t = target
  if '.' in t:
    let parts = t.split('.', 1)
    if parts[0] != md.sys.name:
      md.atCode(dcSyUnknownName, site, "fulfils names system '" & parts[0] &
                "', but the program's system is '" & md.sys.name & "'")
      return ""
    t = parts[1]
  if t in md.instOf: return t
  if t in md.devices:
    let insts = md.sys.instances.filterIt(it.device == t).mapIt(it.name)
    if insts.len == 1: return insts[0]
    md.atCode(dcSyUnknownName, site, "fulfils " & t & ": the system has " &
              (if insts.len == 0: "no instance of it" else: $insts.len &
               " instances of it (" & insts.join(", ") & "); name one: fulfils " &
               md.sys.name & "." & insts[0]))
    return ""
  md.atCode(dcSyUnknownName, site, "fulfils names '" & t & "', which is neither an " &
            "instance of " & md.sys.name & " nor a device")
  ""

proc actorFulfils*(d: Decl): string =
  for a in d.attrs:
    if a.name == "fulfils": return a.value.strip
  ""

proc claim(md: var SysModel, d: Decl, inst: string) =
  if inst == "": return
  md.owner[key(d)] = inst
  if d.kind == dkActor:
    for h in d.handlers:
      if h != nil: md.owner[key(h)] = inst

proc moduleFulfils(md: var SysModel, path: string, m: Module): string =
  ## The instance a module's `fulfils` line names, or "".
  for d in m.decls:
    if d != nil and d.kind == dkFulfils and not isImportedCopy(d):
      result = md.instanceName(d.fulfilsTarget, siteOf(path, d.span))

proc own(d: Decl): bool = d != nil and not isImportedCopy(d)

proc claimFulfilled(md: var SysModel, path: string, m: Module) =
  ## An actor's `fulfils:` attribute, then a fn's `[fulfils: x]`.
  for d in m.allDecls:
    if own(d) and d.kind == dkActor and d.actorFulfils != "":
      md.claim(d, md.instanceName(d.actorFulfils, siteOf(path, d.span)))
  for d in m.allDecls:
    if own(d) and d.kind == dkFn and d.fnFulfils != "":
      md.claim(d, md.instanceName(d.fnFulfils, siteOf(path, d.span)))

proc claimModule(md: var SysModel, path: string, m: Module) =
  ## Membership from the code, most specific last: the module's `fulfils`,
  ## then an actor's attribute, then a fn's marker.
  let moduleInst = md.moduleFulfils(path, m)
  for d in m.allDecls:
    if own(d) and d.kind in {dkFn, dkTask, dkActor}: md.claim(d, moduleInst)
  md.claimFulfilled(path, m)

proc followActors(md: var SysModel, mods: seq[ModuleRow]) =
  ## A registry handler lifted beside an actor belongs where the actor does.
  var actorInst: Table[string, string]
  for (modName, path, m) in mods:
    for d in m.decls:
      if d != nil and d.kind == dkActor and key(d) in md.owner:
        actorInst[writtenName(d)] = md.owner[key(d)]
  for id, actor in md.actorOfHandler:
    if actor in actorInst: md.owner[id] = actorInst[actor]

proc assignOwners(md: var SysModel, mods: seq[ModuleRow]) =
  for (modName, path, m) in mods: md.claimModule(path, m)
  md.followActors(mods)

# --- the facts ------------------------------------------------------------------------

proc resolvedCallee*(res: Resolution, m: Module, n: Expr): Decl =
  ## The fn a call reaches. A call with no arguments is written as its bare
  ## name; the checker keeps the call it resolved in the side table.
  let asCall = if n.kind == exkCall: n else: res.call(n)
  result = if asCall != nil: res.calleeDecl(m, asCall) else: res.declFor(n)
  if result != nil and result.kind != dkFn: result = nil

var walkRoot {.threadvar.}: int   ## the owned fn whose body `walk` is in (Fact.via)

proc walk(res: Resolution, md: var SysModel, d: Decl, comp: string, setup: bool,
          seen: var HashSet[int])

proc noteCall(res: Resolution, md: var SysModel, comp: string, setup: bool,
              callee: Decl, site: Site, seen: var HashSet[int]) =
  ## A helper in no instance acts for its caller; a call into another
  ## instance is a fact; a call to the component's own setup op is setup code.
  let o = md.owner.getOrDefault(key(callee))
  if o == "": res.walk(md, callee, comp, setup, seen)
  elif o != comp:
    md.facts.add Fact(kind: fkCall, via: walkRoot, frm: comp, to: o, item: writtenName(callee),
                      site: site, inSetup: setup, callee: callee)
  elif writtenName(callee) in md.setupOps.getOrDefault(comp):
    res.walk(md, callee, comp, true, seen)

proc walk(res: Resolution, md: var SysModel, d: Decl, comp: string, setup: bool,
          seen: var HashSet[int]) =
  if key(d) in seen or key(d) notin md.modOf: return
  seen.incl key(d)
  let (path, m) = md.modOf[key(d)]
  var raises: seq[tuple[reg, ev: string, sp: Span, payload: Expr]]
  for body in d.ownExprs:
    if body == nil: continue
    raisedEventsIn(body, raises)
    for n in body.nodes:
      if n.kind in {exkCall, exkVar}:
        let callee = res.resolvedCallee(m, n)
        if callee != nil:
          res.noteCall(md, comp, setup, callee, siteOf(path, n.span), seen)
      elif n.kind == exkRegisterRef:
        md.facts.add Fact(kind: fkHw, via: walkRoot, frm: comp, item: n.refName,
                          site: siteOf(path, n.span), inSetup: setup)
  for r in raises:
    md.facts.add Fact(kind: fkRaise, via: walkRoot, frm: comp, item: r.reg & "." & r.ev,
                      site: siteOf(path, r.sp), inSetup: setup)

proc collect(res: Resolution, md: var SysModel) =
  let owners = toSeq(md.owner.pairs)
  for (id, comp) in owners:
    if id notin md.declOf: continue
    walkRoot = id
    var seen: HashSet[int]
    let isSetup = md.declName.getOrDefault(id) in md.setupOps.getOrDefault(comp)
    res.walk(md, md.declOf[id], comp, isSetup, seen)

# --- the comparison -------------------------------------------------------------------

type Backed = HashSet[(string, string, string)]   ## (frm, to, item) the code makes

proc edgeDeclared(sys: SystemDef, frm, to, item: string): (bool, bool) =
  ## (an edge frm -> to exists, and it lists item)
  for e in sys.edges:
    if e.frm == frm and e.to == to:
      if item in e.items or (e.items.len == 0 and e.lends.len == 0): return (true, true)
      result[0] = true

proc claimant*(sys: SystemDef, reg: string): string =
  var best = 0
  for inst in sys.instances:
    for p in inst.hw:
      if reg.startsWith(p) and p.len > best:
        best = p.len
        result = inst.name

proc inferEdges(md: var SysModel) =
  ## What the code carries between two parts, from its calls and from the
  ## events it raises to another part's handlers: the edge list the compiler
  ## suggests (it never writes the declaration itself).
  var acc: Table[string, HashSet[string]]
  for f in md.facts:
    case f.kind
    of fkCall:
      if f.item notin md.setupOps.getOrDefault(f.to):   # boot's setup calls need no edge
        acc.mgetOrPut(f.frm & " -> " & f.to, initHashSet[string]()).incl f.item
    of fkRaise:
      for h in md.handlersOf.getOrDefault(f.item):
        let to = md.owner.getOrDefault(h)
        if to != "" and to != f.frm:
          acc.mgetOrPut(f.frm & " -> " & to, initHashSet[string]()).incl f.item
    of fkHw: discard
  for k, v in acc:
    var items = toSeq(v)
    items.sort
    md.inferred[k] = items

proc needs(md: SysModel, frm, to: string): string =
  let k = frm & " -> " & to
  if k notin md.inferred: return ""
  "; the code needs `" & k & ": " & md.inferred[k].join(", ") & "`"

proc supervisorOf*(md: SysModel): Table[string, string] =
  ## part -> the supervisor that owns it (`owns:` naming instances).
  for inst in md.sys.instances:
    for o in inst.owns:
      if o in md.instOf: result[o] = inst.name

proc checkCall(md: var SysModel, f: Fact, used: var Backed) =
  # A part's reset is its supervisor's alone (boot may reset at power-up).
  if f.to in md.instOf and f.item == md.devOf(f.to).resetOp:
    if md.phaseOf(f.frm) != "boot" and md.supervisorOf.getOrDefault(f.to) != f.frm:
      md.atCode(dcSySupervise, f.site, f.frm & " calls " & f.to & "." & f.item &
                ", its reset, but only " & f.to & "'s supervisor may")
    used.incl (f.frm, f.to, f.item)
    return
  # Boot may call any instance's setup operations, and a supervisor its parts'
  # when it restarts them; the rest of the running system may not.
  if f.item in md.setupOps.getOrDefault(f.to):
    if md.phaseOf(f.frm) != "boot" and not f.inSetup and
       md.supervisorOf.getOrDefault(f.to) != f.frm:
      md.atCode(dcSySetupOutsideBoot, f.site, f.frm & " calls " & f.to & "." & f.item &
                ", a setup operation, outside boot")
    used.incl (f.frm, f.to, f.item)
    return
  let (edge, item) = md.sys.edgeDeclared(f.frm, f.to, f.item)
  if not edge:
    md.atCode(dcSyUndeclaredCall, f.site, f.frm & " calls " & f.to & "." & f.item &
              ", but the system declares no edge " & f.frm & " -> " & f.to &
              md.needs(f.frm, f.to))
  elif not item:
    md.atCode(dcSyUnlistedOp, f.site, f.frm & " calls " & f.to & "." & f.item &
              ", which the edge " & f.frm & " -> " & f.to & " does not list" &
              md.needs(f.frm, f.to))
  let dev = md.devOf(f.to)
  if f.item notin dev.serves:
    md.atCode(dcSyNotServed, f.site, f.to & " (" & dev.name & ") does not serve '" &
              f.item & "'")
  used.incl (f.frm, f.to, f.item)

proc checkRaise(md: var SysModel, f: Fact, used: var Backed) =
  let dev = md.devOf(f.frm)
  if f.item notin dev.raises:
    md.atCode(dcSyUndeclaredRaise, f.site, f.frm & " raises " & f.item &
              ", which its device " & dev.name & " does not declare")
  for h in md.handlersOf.getOrDefault(f.item):
    let to = md.owner.getOrDefault(h)
    if to == "" or to == f.frm: continue
    let (edge, item) = md.sys.edgeDeclared(f.frm, to, f.item)
    if not (edge and item):
      md.atCode(dcSyEventEdge, f.site, f.frm & " raises " & f.item & ", handled in " &
                to & " (" & $md.declSite[h] & "), but no edge " & f.frm & " -> " &
                to & ": " & f.item & md.needs(f.frm, to))
    used.incl (f.frm, to, f.item)

proc checkHw(md: var SysModel, f: Fact) =
  if md.phaseOf(f.frm) == "boot" or f.inSetup: return
  if md.sys.shared.anyIt(f.item.startsWith(it)): return
  let owner = md.sys.claimant(f.item)
  if owner == "":
    # A GPIO port register is judged per pin (system_pins), not here.
    if f.item.startsWith("GPIO"): return
    md.atCode(dcSyUnclaimedRegister, f.site, f.frm & " touches register " & f.item &
              ", which no instance claims (hw:)")
  elif owner != f.frm:
    md.atCode(dcSyForeignRegister, f.site, f.frm & " touches register " & f.item &
              ", which belongs to " & owner & ": an undeclared edge " & f.frm &
              " -> " & owner)

proc checkFacts(md: var SysModel, used: var Backed) =
  var seen: HashSet[string]
  for f in md.facts:
    let k = $f.kind & f.frm & f.to & f.item & $f.site
    if k in seen: continue
    seen.incl k
    case f.kind
    of fkCall: md.checkCall(f, used)
    of fkRaise: md.checkRaise(f, used)
    of fkHw: md.checkHw(f)

proc checkBareEdges(md: var SysModel) =
  ## Every edge names what it carries (owner, 2026-11-30): no bare edges.
  for e in md.sys.edges:
    if e.items.len > 0 or e.lends.len > 0: continue
    let k = e.frm & " -> " & e.to
    md.atDecl(dcSyBareEdge, e.line, "the edge " & k & " names nothing it carries" &
      (if k in md.inferred: "; the code needs `" & k & ": " & md.inferred[k].join(", ") & "`"
       else: "; the code makes no call or event along it"))

proc checkImplemented(md: var SysModel) =
  ## Each operation a device serves or sets up has a fn in some instance of it.
  var have: HashSet[(string, string)]           # (instance, fn name)
  for id, inst in md.owner:
    if inst != "" and id in md.declOf and md.declOf[id].kind == dkFn:
      have.incl (inst, md.declName.getOrDefault(id))
  var done: HashSet[string]
  for inst in md.sys.instances:
    if inst.device in done: continue
    done.incl inst.device
    let dev = md.deviceOf(inst.device)
    let insts = md.sys.instances.filterIt(it.device == inst.device).mapIt(it.name)
    for op in dev.serves & dev.setup & (if dev.resetOp != "": @[dev.resetOp] else: @[]):
      if not insts.anyIt((it, op) in have):
        md.found.add SysFinding(code: dcSyUnimplemented, side: "declaration",
          file: md.deviceFile.getOrDefault(inst.device), line: dev.line,
          msg: dev.name & " serves '" & op & "', but no fn of " & insts.join(", ") &
               " implements it")

proc checkUnbacked(md: var SysModel, used: Backed) =
  ## A declared edge the code does not make is stale; a `[pending]` one is
  ## planned, until the code makes it, when it is built and says so.
  for e in md.sys.edges:
    if e.lends.len > 0: continue                # the ownership check's (system_owner)
    for it in (if e.items.len == 0: @[""] else: e.items):
      let what = e.frm & " -> " & e.to & (if it == "": "" else: ": " & it)
      let made = (e.frm, e.to, it) in used
      if e.pending and made:
        md.atDecl(dcSyPendingBuilt, e.line, what & " is marked [pending], but the code " &
                  "makes it: it is built, drop [pending]")
      elif not e.pending and not made:
        md.atDecl(dcSyUnbackedEdge, e.line, "declared " & what & ", but no code does it")

proc checkOneBind(md: var SysModel, d: Decl, site: Site) =
  var inst = ""
  for id, comp in md.owner:
    if md.declName.getOrDefault(id) == d.bindFn: inst = comp
  if inst == "":
    md.atCode(dcSyUnassigned, site, "bind " & d.bindLine & " -> " & d.bindFn &
              ": the fn belongs to no instance")
    return
  let i = md.instOf[inst]
  if d.bindLine notin i.bindLines or
     (i.bindPriority >= 0 and i.bindPriority != d.bindPriority) or
     (i.bindQueue >= 0 and i.bindQueue != d.bindQueue):
    md.atCode(dcSyBindMismatch, site, "bind " & d.bindLine & " [priority: " &
              $d.bindPriority & ", queue: " & $d.bindQueue & "] disagrees with " & inst &
              "'s lines " & i.bindLines.join(", ") & " [priority: " & $i.bindPriority &
              ", queue: " & $i.bindQueue & "] (" & extractFilename(md.sysFile) & ":" &
              $i.line & ")")

proc checkBinds(md: var SysModel, mods: seq[ModuleRow]) =
  ## Every `bind` against its instance's lines (checked, never generated:
  ## ruled 2026-11-29), and every declared line against a `bind`.
  var boundLines: HashSet[string]
  for (modName, path, m) in mods:
    for d in m.decls:
      if d == nil or d.kind != dkBind or isImportedCopy(d): continue
      boundLines.incl d.bindLine
      md.checkOneBind(d, siteOf(path, d.span))
  for inst in md.sys.instances:
    for l in inst.bindLines:
      if l notin boundLines:
        md.atDecl(dcSyUnboundLine, inst.line, inst.name & " declares line " & l &
                  ", but nothing binds it")

proc checkClosedWorld(md: var SysModel, mods: seq[ModuleRow]) =
  ## Every actor and [irq] fn belongs to some instance.
  for (modName, path, m) in mods:
    for d in m.decls:
      if d == nil or isImportedCopy(d) or key(d) in md.owner: continue
      if d.kind == dkActor or (d.kind == dkFn and emIrq in d.fnEffects):
        md.atCode(dcSyUnassigned, siteOf(path, d.span),
                  (if d.kind == dkActor: "actor " else: "[irq] fn ") & writtenName(d) &
                  " belongs to no instance: add `fulfils` to it or to its module")

proc pathBetween(adj: Table[string, HashSet[string]], frm, to: string): seq[string] =
  ## A path frm -> ... -> to over the edges the code has, or empty.
  var prev: Table[string, string]
  var queue = @[frm]
  var seen = [frm].toHashSet
  while queue.len > 0:
    let at = queue[0]
    queue.delete(0)
    for nx in adj.getOrDefault(at):
      if nx in seen: continue
      seen.incl nx
      prev[nx] = at
      if nx == to:
        result = @[to]
        var cur = to
        while cur != frm:
          cur = prev[cur]
          result.insert(cur, 0)
        return
      queue.add nx

proc codeEdges(md: SysModel, used: Backed): Table[string, HashSet[string]] =
  ## The instance graph the code has: backed edges and register reach-ins.
  for (frm, to, _) in used: result.mgetOrPut(frm, initHashSet[string]()).incl to
  for f in md.facts:
    if f.kind != fkHw or f.inSetup or md.phaseOf(f.frm) == "boot": continue
    let owner = md.sys.claimant(f.item)
    if owner != "" and owner != f.frm:
      result.mgetOrPut(f.frm, initHashSet[string]()).incl owner

proc checkNevers(md: var SysModel, used: Backed) =
  let adj = md.codeEdges(used)
  for n in md.sys.nevers:
    let reach = "reach" in n.items
    let path = if reach: pathBetween(adj, n.frm, n.to)
               elif n.to in adj.getOrDefault(n.frm): @[n.frm, n.to]
               else: @[]
    if path.len > 0:
      md.found.add SysFinding(code: dcSyNever, file: md.sysFile, line: n.line, side: "code",
        msg: "never " & n.frm & (if reach: " ~> " else: " -> ") & n.to &
             ", but the code has " & path.join(" -> "))

proc boundOf(md: SysModel, part, op: string): (bool, SysBound) =
  for b in md.devOf(part).bounds:
    if b.op == op: return (true, b)

proc shortEvent(item: string): string =
  ## `ClockEvents.Minute` -> `Minute`: a handler's bound is named by its event.
  let i = item.rfind('.')
  if i >= 0: item[i + 1 .. ^1] else: item

proc forwardedTo*(md: SysModel, h: int): seq[int] =
  ## A lifted registry handler is one `send` to its actor: the actor's
  ## handler it sends to, where the work (and its calls) is.
  if h notin md.actorOfHandler or h notin md.declOf: return
  let b = md.declOf[h].fnBody
  let target = b.stmts[0].sendHandler
  let inst = md.owner.getOrDefault(h)
  for id, name in md.declName:
    if id != h and name == target and md.owner.getOrDefault(id) == inst: result.add id

proc hopEntries(md: SysModel, frm, to: string): seq[int] =
  ## The fns of `to` a hop from `frm` enters: the handlers of the events it
  ## raises to `to`, and the operations of `to` it calls.
  for f in md.facts:
    if f.frm != frm: continue
    case f.kind
    of fkRaise:
      for h in md.handlersOf.getOrDefault(f.item):
        if md.owner.getOrDefault(h) == to and h notin result:
          result.add h
          for real in md.forwardedTo(h):          # the actor's own handler
            if real notin result: result.add real
    of fkCall:
      if f.to == to and f.callee != nil and key(f.callee) notin result:
        result.add key(f.callee)
    of fkHw: discard

proc chainTerms(md: SysModel, ch: SysChain): seq[(string, SysBound)] =
  ## What a chain runs (stress finding 7): the fn of the first part that
  ## starts it, then for each later part what the hop into it enters, and
  ## what those entry points call on other parts. Not every bound a part
  ## declares: a fault interrupt is no part of the current loop.
  var seen: HashSet[string]
  proc add(r: var seq[(string, SysBound)], part, op: string) =
    let (ok, b) = md.boundOf(part, op)
    if ok and (part & "." & op) notin seen:
      seen.incl part & "." & op
      r.add (part, b)
  if ch.path.len < 2: return
  # the first part: its fns that raise or call along the first hop
  for f in md.facts:
    if f.frm == ch.path[0] and f.via in md.declName and
       (f.kind == fkRaise or (f.kind == fkCall and f.to == ch.path[1])):
      result.add(ch.path[0], md.declName[f.via])
  for i in 1 ..< ch.path.len:
    let part = ch.path[i]
    let entries = md.hopEntries(ch.path[i - 1], part)
    for e in entries:
      let name = md.declName.getOrDefault(e)
      result.add(part, shortEvent(name))
      result.add(part, name)
      for f in md.facts:
        if f.via == e and f.kind == fkCall: result.add(f.to, f.item)

proc checkChains(md: var SysModel) =
  ## A chain's budget against the sum of the upper bounds of what it runs.
  for ch in md.sys.chains:
    var total, assumed, measured = 0
    var terms: seq[string]
    for (part, b) in md.chainTerms(ch):
      total += b.us
      terms.add part & "." & b.op & " " & $b.us
      if b.measured: inc measured else: inc assumed
    let fits = total <= ch.budgetUs
    md.found.add SysFinding(code: dcSyBudget, file: md.sysFile, line: ch.line,
      side: (if fits: "budget" else: "declaration"),
      msg: "chain " & ch.path.join(" -> ") & (if fits: " fits " else: " EXCEEDS ") &
           $ch.budgetUs & " us: " & $total & " us (" & terms.join(" + ") & "; " &
           $assumed & " assumed, " & $measured & " measured)")

proc checkNames(md: var SysModel) =
  ## Every instance names a declared device; every edge names instances.
  for inst in md.sys.instances:
    if inst.device notin md.devices:
      md.atDecl(dcSyUnknownName, inst.line, "instance '" & inst.name &
                "' names no device '" & inst.device & "'")
  for e in md.sys.edges & md.sys.nevers:
    for name in [e.frm, e.to]:
      if name notin md.instOf:
        md.atDecl(dcSyUnknownName, e.line, "'" & name & "' is not an instance of " & md.sys.name)

proc hasSystem*(mods: seq[ModuleRow]): bool =
  for (_, _, m) in mods:
    for d in m.decls:
      if d != nil and d.kind == dkSystem and not isImportedCopy(d): return true

proc buildModel*(res: Resolution, mods: seq[ModuleRow]): SysModel =
  ## The program indexed against its system: owners, facts. The base the
  ## protocol, lease and pin checks build on.
  result.indexProgram(mods)
  for inst in result.sys.instances:
    result.instOf[inst.name] = inst
    result.setupOps[inst.name] = result.deviceOf(inst.device).setup.toHashSet
  result.assignOwners(mods)
  collect(res, result)

proc checkConnections*(md: var SysModel, mods: seq[ModuleRow]) =
  var used: Backed
  md.checkNames
  md.inferEdges
  md.checkBareEdges
  md.checkImplemented
  md.checkFacts(used)
  md.checkUnbacked(used)
  md.checkBinds(mods)
  md.checkClosedWorld(mods)
  md.checkNevers(used)
  md.checkChains

proc render*(md: SysModel): string =
  result = "SYSTEM " & md.sys.name & " (" & $md.sys.instances.len & " instances, " &
           $md.sys.edges.len & " edges)\n"
  proc section(title: string, xs: seq[SysFinding], into: var string) =
    if xs.len == 0: return
    into.add "\n" & title & "\n"
    for f in xs.sortedByIt((extractFilename(it.file), it.line)):
      into.add "  " & extractFilename(f.file) & ":" & $f.line & ": [" & $f.code & "] " &
               f.msg & "\n"
  let fs = md.found
  let code = fs.filterIt(it.side == "code")
  let decl = fs.filterIt(it.side == "declaration")
  section("The code does more than declared (fix the code, or declare it):", code, result)
  section("The declaration claims more than the code does (stale, or not built yet):", decl, result)
  section("Budgets:", fs.filterIt(it.side == "budget"), result)
  let planned = md.sys.edges.filterIt(it.pending)
  if planned.len > 0:
    result.add "\nPending (planned, not built yet):\n"
    for e in planned:
      result.add "  " & extractFilename(md.sysFile) & ":" & $e.line & ": " & e.frm &
                 " -> " & e.to & (if e.items.len > 0: ": " & e.items.join(", ") else: "") & "\n"
  if code.len == 0 and decl.len == 0: result.add "\nThe code matches the declaration.\n"

proc suggestEdges*(md: SysModel): string =
  ## `tuck system FILE --suggest`: every edge the code needs, as it would be
  ## written, against what the system declares. A suggestion only: the
  ## declaration is a person's edit (no --accept).
  result = "# edges the code needs (system " & md.sys.name & ")\n"
  var keys = toSeq(md.inferred.keys)
  keys.sort
  for k in keys:
    let items = md.inferred[k]
    let parts = k.split(" -> ")
    var declared: seq[string]
    var found = false
    for e in md.sys.edges:
      if e.frm == parts[0] and e.to == parts[1]:
        found = true
        declared.add e.items
    let line = "  " & k & ": " & items.join(", ")
    let lacks = items.filterIt(it notin declared)
    let extra = declared.filterIt(it notin items)
    var note = if not found: "not declared"
               elif lacks.len > 0: "declared without " & lacks.join(", ")
               else: "declared"
    if extra.len > 0: note.add "; declared but unused: " & extra.join(", ")
    result.add alignLeft(line, 56) & "  # " & note & "\n"

proc mermaid*(md: SysModel): string =
  ## The declared system, for a picture (`tuck system FILE --mermaid`).
  result = "graph LR\n"
  for inst in md.sys.instances:
    result.add "  " & inst.name & "[\"" & inst.name & ": " & inst.device &
      (if inst.bindLines.len > 0: "<br/>" & inst.bindLines.join(", ") & " p" &
         $inst.bindPriority else: "") & "\"]\n"
  for e in md.sys.edges:
    let arrow = if e.pending: " -.->|pending: " else: " -->|"
    let what = if e.lends.len > 0: "lends " & e.lends.join(", ") else: e.items.join(", ")
    result.add "  " & e.frm & arrow & what & "| " & e.to & "\n"
  for n in md.sys.nevers:
    result.add "  " & n.frm & " -. never .-x " & n.to & "\n"
