# compiler/system_decl.nim — PROTOTYPE of the system layer
# (docs/design/SYSTEM-DECLARATIONS.md): `tuck system FILE --decl:X.system`.
#
# A `.system` file declares devices (a part's contract: what it raises, what
# it serves, what runs only at setup, its bounds) and one system (instances,
# their members, the hardware they claim, their lines, the edges between
# them, prohibitions, budgets). The program is checked as usual; this compares
# it to the declaration the way effects are compared to signatures — by tags
# at call edges, raises, handlers, register accesses and binds — and reports
# which side disagrees: a code site that does more than declared, or a
# declaration line nothing in the code backs.
#
# Prototype shortcuts, each a decision still open in the design note:
#   * membership is listed in the system file (`members:`), not `fulfils`;
#   * a register belongs to an instance by NAME PREFIX (`hw: TIM2_`), until
#     D12 gives registers instances, and set/reset or write-1-to-clear
#     registers are listed as `shared:` (ownership is really per pin, F8);
#   * a helper fn in no component counts as part of whichever component
#     calls it (pure code needs no place, finding F1);
#   * protocols are not parsed; a chain's budget is the plain sum of the
#     bounds declared by the devices on it.
import std/[strutils, tables, sets, sequtils, algorithm, os]
import ast, ast_ops, ast_query, resolution, typecheck_registry

type
  Bound* = object
    op*: string
    us*: int
    measured*: bool

  Device* = object
    name*: string
    raises*, serves*, includes*: seq[string]
    setup*: seq[string]   ## run at boot only; may configure shared registers
    bounds*: seq[Bound]
    line*: int

  Instance* = object
    name*, device*, phase*: string
    members*, hw*: seq[string]
    bindLines*: seq[string]   ## one or more lines (a button pad has three)
    bindPriority*, bindQueue*: int
    line*: int

  Edge* = object
    frm*, to*: string
    items*: seq[string]       ## a `never` keeps "reach" here for `~>`
    line*: int

  Chain* = object
    path*: seq[string]
    budgetUs*: int
    line*: int

  SystemDecl* = object
    file*, name*: string
    devices*: Table[string, Device]
    instances*: seq[Instance]
    edges*: seq[Edge]
    nevers*: seq[Edge]
    chains*: seq[Chain]
    shared*: seq[string]

  SysFinding* = object
    where*: string        ## file:line
    side*: string         ## "code", "declaration" or "budget"
    msg*: string

# --- the .system parser ---------------------------------------------------------

proc indentOf(s: string): int =
  while result < s.len and s[result] == ' ': inc result

proc splitList(s: string): seq[string] =
  for p in s.split(','):
    let t = p.strip
    if t != "": result.add t

proc after(t, prefix: string): string = t[prefix.len .. ^1]

proc attrInt(attrs, key: string): int =
  ## `priority: 2` in `[priority: 2, queue: 64]`; -1 when absent.
  result = -1
  for part in attrs.strip(chars = {'[', ']', ' '}).split(','):
    let kv = part.split(':')
    if kv.len == 2 and kv[0].strip == key: result = parseInt(kv[1].strip)

proc stripComment(s: string): string =
  let i = s.find('#')
  (if i >= 0: s[0 ..< i] else: s).strip(leading = false)

proc parseError(path: string, ln: int, what: string) {.noreturn.} =
  raise newException(ValueError, path & ":" & $ln & ": " & what)

proc parseBounds(text: string): seq[Bound] =
  ## `readGyro <= 40 us [measured], start <= 9 us`
  for b in splitList(text):
    let sides = b.split("<=")
    if sides.len != 2: continue
    result.add Bound(op: sides[0].strip, us: parseInt(sides[1].strip.split(' ')[0]),
                     measured: "measured" in b)

proc addIncludes(dev: var Device, text: string) =
  for x in text.split('+'):
    if x.strip != "": dev.includes.add x.strip

proc deviceLine(dev: var Device, t, path: string, ln: int) =
  if t.startsWith("raises "): dev.raises.add splitList(t.after("raises "))
  elif t.startsWith("serves "): dev.serves.add splitList(t.after("serves "))
  elif t.startsWith("setup "): dev.setup.add splitList(t.after("setup "))
  elif t.startsWith("+"): dev.addIncludes(t)
  elif t.startsWith("bounds:"): dev.bounds.add parseBounds(t.after("bounds:"))
  elif t.startsWith("needs ") or t.startsWith("facts"): discard
  else: parseError(path, ln, "unknown device line: " & t)

proc instanceLine(inst: var Instance, t, path: string, ln: int) =
  if t.startsWith("members:"): inst.members.add splitList(t.after("members:"))
  elif t.startsWith("hw:"): inst.hw.add splitList(t.after("hw:"))
  elif t.startsWith("phase:"): inst.phase = t.after("phase:").strip
  elif t.startsWith("line:"):
    let rest = t.after("line:").strip
    let b = rest.find('[')
    inst.bindLines = splitList(if b >= 0: rest[0 ..< b] else: rest)
    let attrs = if b >= 0: rest[b .. ^1] else: ""
    inst.bindPriority = attrInt(attrs, "priority")
    inst.bindQueue = attrInt(attrs, "queue")
  else: parseError(path, ln, "unknown instance line: " & t)

proc neverLine(t: string, ln: int): Edge =
  ## `never a -> b`: no direct edge. `never a ~> b`: not reachable at all.
  let body = t.after("never ")
  let reach = "~>" in body
  let p = body.split(if reach: "~>" else: "->")
  Edge(frm: p[0].strip, to: p[1].strip, line: ln,
       items: (if reach: @["reach"] else: @[]))

proc chainLine(t: string, ln: int): Chain =
  ## `chain a -> b -> c within 1000 us`
  let w = t.after("chain ").split(" within ")
  Chain(path: w[0].split("->").mapIt(it.strip),
        budgetUs: parseInt(w[1].strip.split(' ')[0]), line: ln)

proc edgeLine(t: string, ln: int): Edge =
  ## `a -> b: x, y`
  let colon = t.find(':')
  let ends = (if colon >= 0: t[0 ..< colon] else: t).split("->")
  Edge(frm: ends[0].strip, to: ends[1].strip, line: ln,
       items: (if colon >= 0: splitList(t[colon + 1 .. ^1]) else: @[]))

proc systemLine(r: var SystemDecl, t, path: string, ln: int): bool =
  ## One line of the system body. True when it opened an instance.
  if t.startsWith("never "): r.nevers.add neverLine(t, ln)
  elif t.startsWith("chain "): r.chains.add chainLine(t, ln)
  elif t.startsWith("shared:"): r.shared.add splitList(t.after("shared:"))
  elif "->" in t: r.edges.add edgeLine(t, ln)
  elif ':' in t:
    let kv = t.split(':', 1)
    r.instances.add Instance(name: kv[0].strip, device: kv[1].strip, line: ln,
                             bindPriority: -1, bindQueue: -1)
    return true
  else: parseError(path, ln, "unknown system line: " & t)

type ParseAt = enum paNone, paDevice, paSystem

proc topLine(r: var SystemDecl, dev: var Device, t, path: string, ln: int): ParseAt =
  ## `device NAME:` (optionally `: + A + B`) or `system NAME:`.
  if t.startsWith("device "):
    let parts = t.after("device ").strip(chars = {':', ' '}).split(':')
    dev = Device(name: parts[0].strip, line: ln)
    if parts.len > 1: dev.addIncludes(parts[1])
    return paDevice
  if t.startsWith("system "):
    r.name = t.after("system ").strip(chars = {':', ' '})
    return paSystem
  parseError(path, ln, "expected `device` or `system`")

proc parseSystem*(path: string): SystemDecl =
  result.file = path
  var dev: Device
  var at = paNone
  var inst = -1
  let lines = readFile(path).splitLines
  for i, raw in lines:
    let ln = i + 1
    let line = stripComment(raw)
    if line.strip == "": continue
    let t = line.strip
    if indentOf(line) == 0:
      if at == paDevice: result.devices[dev.name] = dev
      at = result.topLine(dev, t, path, ln)
      inst = -1
    elif at == paDevice: dev.deviceLine(t, path, ln)
    elif at == paSystem and indentOf(line) >= 4 and inst >= 0:
      result.instances[inst].instanceLine(t, path, ln)
    elif at == paSystem:
      inst = if result.systemLine(t, path, ln): result.instances.high else: -1
  if at == paDevice: result.devices[dev.name] = dev

proc deviceOf(sys: SystemDecl, name: string): Device =
  ## A device with everything its `+` parts contribute (set union).
  result = sys.devices.getOrDefault(name, Device(name: name))
  for inc in result.includes:
    let part = sys.deviceOf(inc)
    result.raises.add part.raises
    result.serves.add part.serves
    result.setup.add part.setup
    result.bounds.add part.bounds

# --- the program side -------------------------------------------------------------

type
  ModuleRow* = tuple[name, path: string, m: Module]
  Site = object
    file: string
    line: int
  FactKind = enum fkCall, fkRaise, fkHw
  Fact = object
    kind: FactKind
    frm, to, item: string
    site: Site
    inSetup: bool         ## reached from one of the device's `setup` operations

  Model = object
    owner: Table[int, string]          ## decl id -> instance
    declSite: Table[int, Site]
    declName: Table[int, string]       ## decl id -> written name
    declOf: Table[int, Decl]
    modOf: Table[int, (string, Module)]
    handlersOf: Table[string, seq[int]]    ## "Reg.Ev" -> handler decl ids
    actorOfHandler: Table[int, string]     ## handler decl id -> actor name
    setupOps: Table[string, HashSet[string]]
    facts: seq[Fact]

proc key(d: Decl): int = int(uint32(d.id))

proc siteOf(path: string, sp: Span): Site = Site(file: extractFilename(path), line: sp.line)

proc `$`(s: Site): string = s.file & ":" & $s.line

proc forwardedActor(d: Decl): string =
  ## A registry handler lifted beside an actor: a body that is one send.
  let b = d.fnBody
  if d.kind == dkFn and d.isOnHandler and b != nil and b.kind == exkBlock and
     b.stmts.len == 1 and b.stmts[0] != nil and b.stmts[0].kind == exkSend:
    return b.stmts[0].sendActor
  ""

proc indexDecl(md: var Model, d: Decl, path: string, m: Module) =
  md.declSite[key(d)] = siteOf(path, d.span)
  md.declName[key(d)] = writtenName(d)
  md.declOf[key(d)] = d
  md.modOf[key(d)] = (path, m)
  if d.kind == dkFn and d.isOnHandler and not isImportedCopy(d):
    md.handlersOf.mgetOrPut(writtenName(d), @[]).add key(d)
    let a = forwardedActor(d)
    if a != "": md.actorOfHandler[key(d)] = a

proc indexProgram(mods: seq[ModuleRow], md: var Model) =
  ## Every declaration, an actor's handlers included (allDecls stops at the
  ## actor).
  for (modName, path, m) in mods:
    for d in m.allDecls:
      if d == nil: continue
      md.indexDecl(d, path, m)
      if d.kind == dkActor:
        for h in d.handlers:
          if h != nil: md.indexDecl(h, path, m)

proc memberOf(md: var Model, spec, modName, inst: string, d: Decl): bool =
  ## Does `spec` (`module`, `module.fn` or `actor X`) name `d`? An actor's
  ## handlers join it.
  if spec.startsWith("actor "):
    let a = spec.after("actor ").strip
    let isActor = d.kind == dkActor and writtenName(d) == a
    if isActor:
      for h in d.handlers:
        if h != nil: md.owner[key(h)] = inst
    return isActor or md.actorOfHandler.getOrDefault(key(d)) == a
  if '.' in spec:
    let parts = spec.split('.', 1)
    return modName == parts[0] and writtenName(d) == parts[1]
  modName == spec and d.kind in {dkFn, dkTask, dkActor}

proc assignMembers(sys: SystemDecl, mods: seq[ModuleRow], md: var Model) =
  for inst in sys.instances:
    for spec in inst.members:
      for (modName, path, m) in mods:
        for d in m.allDecls:
          if d == nil or isImportedCopy(d): continue
          if md.memberOf(spec, modName, inst.name, d) and key(d) notin md.owner:
            md.owner[key(d)] = inst.name

proc resolvedCallee(res: Resolution, m: Module, n: Expr): Decl =
  ## The fn a call reaches. A call with no arguments is written as its bare
  ## name; the checker keeps the call it resolved in the side table.
  let asCall = if n.kind == exkCall: n else: res.call(n)
  result = if asCall != nil: res.calleeDecl(m, asCall) else: res.declFor(n)
  if result != nil and result.kind != dkFn: result = nil

proc walk(res: Resolution, md: var Model, d: Decl, comp: string, setup: bool,
          seen: var HashSet[int])

proc noteCall(res: Resolution, md: var Model, comp: string, setup: bool,
              callee: Decl, site: Site, seen: var HashSet[int]) =
  ## A helper in no instance acts for its caller; a call into another
  ## instance is a fact; a call to the component's own setup op is setup code.
  let o = md.owner.getOrDefault(key(callee))
  if o == "": res.walk(md, callee, comp, setup, seen)
  elif o != comp:
    md.facts.add Fact(kind: fkCall, frm: comp, to: o, item: writtenName(callee),
                      site: site, inSetup: setup)
  elif writtenName(callee) in md.setupOps.getOrDefault(comp):
    res.walk(md, callee, comp, true, seen)

proc walk(res: Resolution, md: var Model, d: Decl, comp: string, setup: bool,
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
        md.facts.add Fact(kind: fkHw, frm: comp, item: n.refName,
                          site: siteOf(path, n.span), inSetup: setup)
  for r in raises:
    md.facts.add Fact(kind: fkRaise, frm: comp, item: r.reg & "." & r.ev,
                      site: siteOf(path, r.sp), inSetup: setup)

proc collect(res: Resolution, md: var Model) =
  ## The facts: from each owned declaration, every call into another
  ## instance, every raise, every register touched.
  let owners = toSeq(md.owner.pairs)
  for (id, comp) in owners:
    if id notin md.declOf: continue
    var seen: HashSet[int]
    let isSetup = md.declName.getOrDefault(id) in md.setupOps.getOrDefault(comp)
    res.walk(md, md.declOf[id], comp, isSetup, seen)

# --- the comparison -----------------------------------------------------------------

type Ctx = object
  sys: SystemDecl
  md: Model
  sysFile: string
  instOf: Table[string, Instance]
  used: HashSet[(string, string, string)]   ## (frm, to, item) the code backs
  found: seq[SysFinding]

proc atCode(c: var Ctx, site: string, msg: string) =
  c.found.add SysFinding(where: site, side: "code", msg: msg)

proc atDecl(c: var Ctx, line: int, msg: string) =
  c.found.add SysFinding(where: c.sysFile & ":" & $line, side: "declaration", msg: msg)

proc phaseOf(c: Ctx, inst: string): string = c.instOf.getOrDefault(inst).phase

proc devOf(c: Ctx, inst: string): Device = c.sys.deviceOf(c.instOf.getOrDefault(inst).device)

proc edgeDeclared(sys: SystemDecl, frm, to, item: string): (bool, bool) =
  ## (an edge frm -> to exists, and it lists item)
  for e in sys.edges:
    if e.frm == frm and e.to == to:
      if item in e.items or e.items.len == 0: return (true, true)
      result[0] = true

proc claimant(sys: SystemDecl, reg: string): string =
  var best = 0
  for inst in sys.instances:
    for p in inst.hw:
      if reg.startsWith(p) and p.len > best:
        best = p.len
        result = inst.name

proc checkCall(c: var Ctx, f: Fact) =
  # Boot may call any instance's setup operations; the running system may not.
  if f.item in c.md.setupOps.getOrDefault(f.to):
    if c.phaseOf(f.frm) != "boot" and not f.inSetup:
      c.atCode($f.site, f.frm & " calls " & f.to & "." & f.item &
               ", a setup operation, outside boot")
    c.used.incl (f.frm, f.to, f.item)
    return
  let (edge, item) = c.sys.edgeDeclared(f.frm, f.to, f.item)
  if not edge:
    c.atCode($f.site, f.frm & " calls " & f.to & "." & f.item &
             ", but the system declares no edge " & f.frm & " -> " & f.to)
  elif not item:
    c.atCode($f.site, f.frm & " calls " & f.to & "." & f.item & ", which the edge " &
             f.frm & " -> " & f.to & " does not list")
  if f.item notin c.devOf(f.to).serves:
    c.atCode($f.site, f.to & " (" & c.devOf(f.to).name & ") does not serve '" & f.item & "'")
  c.used.incl (f.frm, f.to, f.item)

proc checkRaise(c: var Ctx, f: Fact) =
  let dev = c.devOf(f.frm)
  if f.item notin dev.raises:
    c.atCode($f.site, f.frm & " raises " & f.item & ", which its device " & dev.name &
             " does not declare")
  for h in c.md.handlersOf.getOrDefault(f.item):
    let to = c.md.owner.getOrDefault(h)
    if to == "" or to == f.frm: continue
    let (edge, item) = c.sys.edgeDeclared(f.frm, to, f.item)
    if not (edge and item):
      c.atCode($f.site, f.frm & " raises " & f.item & ", handled in " & to & " (" &
               $c.md.declSite[h] & "), but no edge " & f.frm & " -> " & to & ": " & f.item)
    c.used.incl (f.frm, to, f.item)

proc checkHw(c: var Ctx, f: Fact) =
  if c.phaseOf(f.frm) == "boot" or f.inSetup: return
  if c.sys.shared.anyIt(f.item.startsWith(it)): return
  let owner = c.sys.claimant(f.item)
  if owner == "":
    c.atCode($f.site, f.frm & " touches register " & f.item &
             ", which no instance claims (hw:)")
  elif owner != f.frm:
    c.atCode($f.site, f.frm & " touches register " & f.item & ", which belongs to " &
             owner & ": an undeclared edge " & f.frm & " -> " & owner)

proc checkFacts(c: var Ctx) =
  var seen: HashSet[string]
  for f in c.md.facts:
    let k = $f.kind & f.frm & f.to & f.item & $f.site
    if k in seen: continue
    seen.incl k
    case f.kind
    of fkCall: c.checkCall(f)
    of fkRaise: c.checkRaise(f)
    of fkHw: c.checkHw(f)

proc checkUnbacked(c: var Ctx) =
  for e in c.sys.edges:
    for it in (if e.items.len == 0: @[""] else: e.items):
      if (e.frm, e.to, it) notin c.used:
        c.atDecl(e.line, "declared " & e.frm & " -> " & e.to &
                 (if it == "": "" else: ": " & it) & ", but no code does it")

proc checkOneBind(c: var Ctx, d: Decl, site: string) =
  var inst = ""
  for id, comp in c.md.owner:
    if c.md.declName.getOrDefault(id) == d.bindFn: inst = comp
  if inst == "":
    c.atCode(site, "bind " & d.bindLine & " -> " & d.bindFn & ": the fn belongs to no instance")
    return
  let i = c.instOf[inst]
  if i.bindLines.len == 0:
    c.atCode(site, "bind " & d.bindLine & ": instance " & inst & " declares no line")
  elif d.bindLine notin i.bindLines or
       (i.bindPriority >= 0 and i.bindPriority != d.bindPriority) or
       (i.bindQueue >= 0 and i.bindQueue != d.bindQueue):
    c.atCode(site, "bind " & d.bindLine & " [priority: " & $d.bindPriority & ", queue: " &
             $d.bindQueue & "] disagrees with " & inst & "'s lines " &
             i.bindLines.join(", ") & " [priority: " & $i.bindPriority & ", queue: " &
             $i.bindQueue & "] (" & c.sysFile & ":" & $i.line & ")")

proc checkBinds(c: var Ctx, mods: seq[ModuleRow]) =
  ## Every `bind` against its instance's lines (checked, never generated:
  ## ruled 2026-11-29), and every declared line against a `bind`.
  var boundLines: HashSet[string]
  for (modName, path, m) in mods:
    for d in m.decls:
      if d == nil or d.kind != dkBind: continue
      boundLines.incl d.bindLine
      c.checkOneBind(d, $siteOf(path, d.span))
  for inst in c.sys.instances:
    for l in inst.bindLines:
      if l notin boundLines:
        c.atDecl(inst.line, inst.name & " declares line " & l & ", but nothing binds it")

proc checkClosedWorld(c: var Ctx, mods: seq[ModuleRow]) =
  ## Every actor and [irq] fn belongs to some instance.
  for (modName, path, m) in mods:
    for d in m.decls:
      if d == nil or isImportedCopy(d) or key(d) in c.md.owner: continue
      if d.kind == dkActor or (d.kind == dkFn and emIrq in d.fnEffects):
        c.atCode($siteOf(path, d.span),
                 (if d.kind == dkActor: "actor " else: "[irq] fn ") & writtenName(d) &
                 " belongs to no instance")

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

proc codeEdges(c: Ctx): Table[string, HashSet[string]] =
  ## The instance graph the code has: backed edges and register reach-ins.
  for (frm, to, _) in c.used: result.mgetOrPut(frm, initHashSet[string]()).incl to
  for f in c.md.facts:
    if f.kind != fkHw or f.inSetup or c.phaseOf(f.frm) == "boot": continue
    let owner = c.sys.claimant(f.item)
    if owner != "" and owner != f.frm:
      result.mgetOrPut(f.frm, initHashSet[string]()).incl owner

proc checkNevers(c: var Ctx) =
  let adj = c.codeEdges
  for n in c.sys.nevers:
    let reach = "reach" in n.items
    let path = if reach: pathBetween(adj, n.frm, n.to)
               elif n.to in adj.getOrDefault(n.frm): @[n.frm, n.to]
               else: @[]
    if path.len > 0:
      c.found.add SysFinding(where: c.sysFile & ":" & $n.line, side: "code",
        msg: "never " & n.frm & (if reach: " ~> " else: " -> ") & n.to &
             ", but the code has " & path.join(" -> "))

proc checkChains(c: var Ctx) =
  ## A chain's budget against the sum of its devices' declared upper bounds.
  for ch in c.sys.chains:
    var total, assumed, measured = 0
    var terms: seq[string]
    for name in ch.path:
      for b in c.devOf(name).bounds:
        total += b.us
        terms.add name & "." & b.op & " " & $b.us
        if b.measured: inc measured else: inc assumed
    let fits = total <= ch.budgetUs
    c.found.add SysFinding(where: c.sysFile & ":" & $ch.line,
      side: (if fits: "budget" else: "declaration"),
      msg: "chain " & ch.path.join(" -> ") & (if fits: " fits " else: " EXCEEDS ") &
           $ch.budgetUs & " us: " & $total & " us (" & terms.join(" + ") & "; " &
           $assumed & " assumed, " & $measured & " measured)")

proc check*(sys: SystemDecl, res: Resolution, mods: seq[ModuleRow]): seq[SysFinding] =
  var c = Ctx(sys: sys, sysFile: extractFilename(sys.file))
  for inst in sys.instances:
    c.instOf[inst.name] = inst
    c.md.setupOps[inst.name] = sys.deviceOf(inst.device).setup.toHashSet
    if inst.device notin sys.devices:
      c.atDecl(inst.line, "instance '" & inst.name & "' names no device '" & inst.device & "'")
  indexProgram(mods, c.md)
  assignMembers(sys, mods, c.md)
  collect(res, c.md)
  c.checkFacts
  c.checkUnbacked
  c.checkBinds(mods)
  c.checkClosedWorld(mods)
  c.checkNevers
  c.checkChains
  c.found

proc render*(sys: SystemDecl, fs: seq[SysFinding]): string =
  result = "SYSTEM " & sys.name & " (" & $sys.instances.len & " instances, " &
           $sys.edges.len & " edges)\n"
  proc section(title: string, xs: seq[SysFinding], into: var string) =
    if xs.len == 0: return
    into.add "\n" & title & "\n"
    for f in xs.sortedByIt(it.where): into.add "  " & f.where & ": " & f.msg & "\n"
  let code = fs.filterIt(it.side == "code")
  let decl = fs.filterIt(it.side == "declaration")
  section("The code does more than declared (fix the code, or declare it):", code, result)
  section("The declaration claims more than the code does (stale, or not built yet):", decl, result)
  section("Budgets:", fs.filterIt(it.side == "budget"), result)
  if code.len == 0 and decl.len == 0: result.add "\nThe code matches the declaration.\n"

proc mermaid*(sys: SystemDecl): string =
  ## The declared system, for a picture (`--mermaid`).
  result = "graph LR\n"
  for inst in sys.instances:
    result.add "  " & inst.name & "[\"" & inst.name & ": " & inst.device &
      (if inst.bindLines.len > 0: "<br/>" & inst.bindLines.join(", ") & " p" &
         $inst.bindPriority else: "") & "\"]\n"
  for e in sys.edges:
    result.add "  " & e.frm & " -->|" & e.items.join(", ") & "| " & e.to & "\n"
  for n in sys.nevers:
    result.add "  " & n.frm & " -. never .-x " & n.to & "\n"
