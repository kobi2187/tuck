# compiler/system_owner.nim — who holds a buffer (TK-SY16, TK-SY22): explicit
# ownership passing between the parts of a system (owner, 2026-11-30).
#
#   system Player:
#     synth: Synth
#       owns: Ping, Pong                # at rest, the synth's
#     synth -> stream: lends Ping, Pong # who may lend what to whom
#   device DmaStream:
#     borrows Ping until AudioEvents.PingDone   # and when it comes back
#
#   lend Ping to stream                 # in code: the CURRENT part (whose code
#   take Ping from stream               # this is) passes it, or takes it back
#
# The subject is implicit: the part the code belongs to (fulfils, its actor,
# its module; a helper acts for its caller), and the check proves it is the
# owner (boot may act for any owner, as it configures every pin). Followed
# across the whole program, not one fn: boot starts with every buffer at its
# owner; a handler of the event a device returns a buffer with starts with it
# still lent, ready to take; any other code sees a buffer lent wherever the
# program lends it. Calls are followed, and each touch is judged by the part
# whose code it is: the borrower may use the buffer (its address for a DMA
# register), nobody else may while it is lent, and an address is only of a
# lent buffer (stress findings 1 and 2).
import std/[strutils, tables, sets, sequtils, algorithm]
import ast, ast_ops, resolution, diagnostics, system_check, system_super, flow_walk

type
  States = HashSet[string]              ## "cpu" or "lent:PART"
  Env = object
    dead: bool
    buf: Table[string, States]

  Walk = object
    res: Resolution
    md: ptr SysModel
    ownerOf: Table[string, string]      ## buffer -> owning part
    lentTo: Table[string, HashSet[string]]   ## buffer -> parts any code lends it to
    lendsSeen: HashSet[(string, string)]     ## (buffer, part) some lend reaches
    rootPart: string
    rootEvent: string
    lentHere: HashSet[string]           ## buffers this root lent itself (sync take)
    fs: FlowState[Env]
    part, file: string                  ## whose code is walked, and where
    depth: int
    reported: HashSet[string]

proc deadEnv(): Env = Env(dead: true)
proc deadOf(t: typedesc[Env]): Env = deadEnv()
proc isDead(env: Env): bool = env.dead

proc join(a, b: Env): Env =
  if a.dead: return b
  if b.dead: return a
  result = a
  for k, v in b.buf: result.buf[k] = result.buf.getOrDefault(k) + v

proc sameAs(a, b: Env): bool =
  if a.dead or b.dead: return a.dead == b.dead
  for k, v in a.buf:
    if b.buf.getOrDefault(k) != v: return false
  a.buf.len == b.buf.len

proc report(w: var Walk, code: DiagCode, site: Site, msg: string) =
  let k = $site & msg
  if k in w.reported: return
  w.reported.incl k
  w.md[].atCode(code, site, msg)

proc isBoot(w: Walk, part: string): bool = w.md[].phaseOf(part) == "boot"

proc actsFor(w: Walk, part, owner: string): bool =
  ## The owner itself, boot, or the owner's supervisor (it re-initialises
  ## the parts it restarts) may lend, take and touch the owner's buffers.
  part == owner or w.isBoot(part) or w.md[].supervisorOf.getOrDefault(owner) == part

proc rewind(w: Walk, env: var Env, part: string) =
  ## A part reset or restarted: every buffer it borrowed or owns is back
  ## with its owner.
  for b, owner in w.ownerOf:
    if b notin env.buf: continue
    if owner == part or ("lent:" & part) in env.buf[b]: env.buf[b] = ["cpu"].toHashSet

proc borrowOf(w: Walk, part, buf: string): (bool, SysBorrow) =
  if part notin w.md.instOf: return
  for b in w.md[].devOf(part).borrows:
    if b.buffer == buf: return (true, b)

proc describe(s: States): string =
  toSeq(s).sorted.mapIt(if it == "cpu": "its owner's" else: "lent to " & it[5 .. ^1]).join(" or ")

# the walk's hooks (flow_walk.nim), declared before any `w.flow` instantiates it
proc step(w: var Walk, e: Expr, env: Env, handled: var bool): Env
proc afterBlock(w: var Walk, e: Expr, env: Env): Env

proc touch(w: var Walk, e: Expr, env: Env, part, file: string, field: string) =
  ## A read or write of a buffer by `part`'s code.
  let b = e.refName
  if b notin w.ownerOf or b notin env.buf: return
  let owner = w.ownerOf[b]
  let site = Site(file: file, line: e.span.line)
  for s in env.buf[b]:
    if s == "cpu":
      if field == "address":
        w.report(dcSyLease, site, b & ".address in " & part & "'s code while " & b &
          " is " & owner & "'s: an address is for the part it is lent to (`lend " & b &
          " to ...` first)")
      elif not w.actsFor(part, owner):
        w.report(dcSyLease, site, part & " touches " & b & ", which is " & owner &
          "'s (owns:): ask " & owner & " for it, or let " & owner & " lend it")
    else:
      let holder = s[5 .. ^1]
      if part != holder:
        w.report(dcSyLease, site, part & " touches " & b & " while it is lent to " &
          holder & (if w.actsFor(part, owner): ": `take " & b & " from " & holder &
          "` first" else: ""))

proc lendFlow(w: var Walk, e: Expr, env: Env, part, file: string): Env =
  result = env
  let b = e.hoBuffer
  let site = Site(file: file, line: e.span.line)
  if b notin w.ownerOf:
    w.report(dcSyOwnership, site, "lend " & b & " to " & e.hoPart & ", but no part owns " &
      b & " (owns:)")
    return
  let owner = w.ownerOf[b]
  if not w.actsFor(part, owner):
    w.report(dcSyOwnership, site, part & " lends " & b & ", but " & b & " is " & owner &
      "'s (owns:): only its owner lends it")
  if not w.md.sys.edges.anyIt(it.frm == owner and it.to == e.hoPart and b in it.lends):
    w.report(dcSyOwnership, site, "lend " & b & " to " & e.hoPart & ", but the system " &
      "declares no such lend; the code needs `" & owner & " -> " & e.hoPart & ": lends " & b & "`")
  if not w.borrowOf(e.hoPart, b)[0]:
    w.report(dcSyOwnership, site, "lend " & b & " to " & e.hoPart & ", but " & e.hoPart &
      "'s device does not borrow it (`borrows " & b & " until ...`)")
  if env.buf.getOrDefault(b) != ["cpu"].toHashSet:
    w.report(dcSyLease, site, "lend " & b & " to " & e.hoPart & " while " & b & " can be " &
      describe(env.buf.getOrDefault(b) - ["cpu"].toHashSet) & ": take it back first")
  w.lendsSeen.incl (b, e.hoPart)
  w.lentHere.incl b
  result.buf[b] = ["lent:" & e.hoPart].toHashSet

proc takeFlow(w: var Walk, e: Expr, env: Env, part, file: string): Env =
  result = env
  let b = e.hoBuffer
  let site = Site(file: file, line: e.span.line)
  if b notin w.ownerOf: return
  let owner = w.ownerOf[b]
  if not w.actsFor(part, owner):
    w.report(dcSyOwnership, site, part & " takes " & b & ", but " & b & " is " & owner &
      "'s (owns:): only its owner takes it back")
  let held = env.buf.getOrDefault(b)
  if held != ["lent:" & e.hoPart].toHashSet:
    w.report(dcSyLease, site, "take " & b & " from " & e.hoPart & " while " & b &
      " can be " & describe(held))
  let (borrows, br) = w.borrowOf(e.hoPart, b)
  let inWindow = borrows and br.until != "" and br.until == w.rootEvent
  if not inWindow and b notin w.lentHere:
    w.report(dcSyLease, site, "take " & b & " from " & e.hoPart & " here, but " & e.hoPart &
      " holds it " & (if borrows and br.until != "": "until " & br.until &
      ": take it in that event's handler" else: "until the code that lent it takes it back"))
  result.buf[b] = ["cpu"].toHashSet

proc callFlow(w: var Walk, e: Expr, env: Env): Env =
  ## A helper acts for its caller; another part's fn is judged as that part.
  let (part, file) = (w.part, w.file)
  result = w.flowChildren(e, env)
  if file notin w.md.modOf.values.toSeq.mapIt(it[0]) or w.depth > 24: return
  var m: Module
  for id, (path, mm) in w.md.modOf:
    if path == file:
      m = mm
      break
  let callee = w.res.resolvedCallee(m, e)
  if callee == nil or callee.fnBody == nil or key(callee) notin w.md.modOf: return
  let callPart = w.md.owner.getOrDefault(key(callee))
  if callPart != "" and callPart in w.md.instOf and
     writtenName(callee) == w.md[].devOf(callPart).resetOp:
    w.rewind(result, callPart)                 # the reset: its buffers come back
    return
  inc w.depth
  w.part = if callPart == "": part else: callPart
  w.file = w.md.modOf[key(callee)][0]
  result = w.walkBody(callee.fnBody, result)  # a helper's returns come back here
  (w.part, w.file) = (part, file)
  dec w.depth

proc afterBlock(w: var Walk, e: Expr, env: Env): Env =
  ## A lowered `restart x` block: x's buffers are back with their owners.
  result = env
  if e.id in restartSites: w.rewind(result, restartSites[e.id])

proc step(w: var Walk, e: Expr, env: Env, handled: var bool): Env =
  handled = true
  case e.kind
  of exkHandover:
    result = if e.hoTake: w.takeFlow(e, env, w.part, w.file)
             else: w.lendFlow(e, env, w.part, w.file)
  of exkField:
    if e.receiver != nil and e.receiver.kind == exkBufferRef:
      if e.fieldName != "len": w.touch(e.receiver, env, w.part, w.file, e.fieldName)
      return env
    result = w.flow(e.receiver, env)
  of exkBufferRef:
    w.touch(e, env, w.part, w.file, "")
    result = env
  of exkCall, exkVar:
    result = w.callFlow(e, env)
  else:
    handled = false
    result = env

proc eventOf(n: string): string =
  ## `Reg.Ev`, written or lowered (`event_Reg_Ev`).
  if '.' in n: return n
  if n.startsWith("event_"):
    let rest = n["event_".len .. ^1]
    let i = rest.find('_')
    if i > 0: return rest[0 ..< i] & "." & rest[i + 1 .. ^1]
  ""

proc entryEnv(w: Walk, part, name: string): Env =
  ## Boot starts with every buffer at its owner; the handler of the event that
  ## returns a buffer starts with it still lent; anything else sees a buffer
  ## lent wherever the program lends it.
  for b in w.ownerOf.keys:
    if w.isBoot(part) and name == "main" or b notin w.lentTo:
      result.buf[b] = ["cpu"].toHashSet
    else:
      var s: States
      for p in w.lentTo[b]: s.incl "lent:" & p
      result.buf[b] = s

proc collectLends(w: var Walk) =
  for id, d in w.md.declOf:
    if d.kind != dkFn or d.fnBody == nil: continue
    for n in d.fnBody.nodes:
      if n.kind == exkHandover and not n.hoTake:
        w.lentTo.mgetOrPut(n.hoBuffer, initHashSet[string]()).incl n.hoPart

proc checkHandlerEnd(w: var Walk, d: Decl, entry: Env, fin: Env) =
  ## The handler of the event that gives a buffer back must lend it again on
  ## every path, or the part that returns it never gets it back to return.
  if w.rootEvent == "" or fin.dead or key(d) notin w.md.declSite: return
  for b, s in entry.buf:
    if s.len == 1 and toSeq(s)[0] != "cpu" and fin.buf.getOrDefault(b) != s:
      let holder = toSeq(s)[0][5 .. ^1]
      let (borrows, br) = w.borrowOf(holder, b)
      if borrows and br.until == w.rootEvent:
        w.report(dcSyLease, w.md.declSite[key(d)], "the " & w.rootEvent & " handler can end with " &
          b & " still " & w.ownerOf[b] & "'s: lend it back to " & holder & " on every path, " &
          "or " & holder & " has nothing to give back with the next " & w.rootEvent)

proc collectOwners(w: var Walk, md: var SysModel) =
  for inst in md.sys.instances:
    for b in inst.owns:
      if b in md.instOf: continue                # a part: a supervisor's (system_super)
      if b in w.ownerOf:
        md.atDecl(dcSyOwnership, inst.line, b & " is owned by both " & w.ownerOf[b] &
          " and " & inst.name)
      else: w.ownerOf[b] = inst.name

proc walkRoot(w: var Walk, id: int, part: string) =
  ## One entry point, from the state its kind starts in.
  let d = w.md.declOf[id]
  let name = w.md.declName.getOrDefault(id)
  w.rootPart = part
  w.rootEvent = eventOf(name)
  w.lentHere.clear
  var entry = w.entryEnv(part, name)
  if w.rootEvent != "":              # the handler of a returning event: still lent
    for b in w.ownerOf.keys:
      for p in w.lentTo.getOrDefault(b):
        let (borrows, br) = w.borrowOf(p, b)
        if borrows and br.until == w.rootEvent: entry.buf[b] = ["lent:" & p].toHashSet
  (w.part, w.file) = (part, w.md.modOf[id][0])
  let fin = w.walkBody(d.fnBody, entry)
  w.checkHandlerEnd(d, entry, fin)

proc checkOwnership*(res: Resolution, md: var SysModel) =
  ## Every entry point of every part, against who holds each owned buffer.
  var w = Walk(res: res, md: addr md)
  w.collectOwners(md)
  if w.ownerOf.len == 0: return
  w.collectLends
  for id, part in md.owner:
    if part == "" or id notin md.declOf or id in md.actorOfHandler: continue
    let d = md.declOf[id]
    if d.kind == dkFn and d.fnBody != nil: w.walkRoot(id, part)
  for e in md.sys.edges:
    for b in e.lends:
      if (b, e.to) notin w.lendsSeen:
        md.atDecl(dcSyOwnership, e.line, "declared " & e.frm & " -> " & e.to & ": lends " &
          b & ", but no code lends it")
