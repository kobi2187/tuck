# compiler/system_share.nim — shares and locks (TK-SY23, TK-SY24): the one
# way two parts hold the same value, made hard to misuse (owner, 2026-11-30:
# "share should not be an easy way to bypass the safety").
#
#   system Drive:
#     share target: int = 0 between speed, current [writer: speed]
#
#   lock target:                  # a critical section at the sharers' ceiling
#     let t = target              # the only place `target` may be touched
#
# A share is a plain value (an integer type or bool) the system declares,
# with the parts that share it; it is not global state:
#   * only code of a listed part may touch it (boot is no exception);
#   * only inside `lock name:`, unless one entry point is its only user (then
#     it is private memory: nothing can race it);
#   * inside a lock: no send, no raise, no I/O (TK-EF11, as any critical:),
#     no other part's operation: a lock is short and never waits;
#   * `[writer: p]`: only p writes it;
#   * sharing is a connection: a share between two parts a `never` forbids
#     breaks that `never`;
#   * a declared sharer that never touches it is reported, as an unused edge.
# The lock masks interrupts up to the most urgent sharer's priority (BASEPRI),
# so a more urgent part sharing nothing still runs; it never blocks, so it
# cannot deadlock (priority-ceiling locking, as RTIC's resources).
import std/[strutils, tables, sets, sequtils, algorithm]
import ast, ast_ops, resolution, diagnostics, system_types, system_check

type ShareTable* = Table[string, (SysShare, int)]   ## name -> (declaration, slot)

proc sharesOf*(mods: seq[Module]): ShareTable =
  var slot = 0
  for m in mods:
    for d in m.allDecls:
      if d != nil and d.kind == dkSystem:
        for s in d.system.shares:
          if s.name notin result:
            result[s.name] = (s, slot)
            inc slot

proc bindsName(e: Expr, names: ShareTable): string =
  ## A local binding that would shadow a share: refused, so a share's name
  ## means the share wherever it appears.
  if e.kind == exkAssign and e.isDecl and e.target != nil and e.target.kind == exkVar and
     e.target.name in names: return e.target.name
  if e.kind == exkFor and e.iter != nil and e.iter.kind in {pkVar, pkBind} and
     e.iter.name in names: return e.iter.name
  ""

proc rewrite(e: var Expr, names: ShareTable) =
  if e == nil: return
  if e.kind == exkVar and e.name in names:
    let (s, slot) = names[e.name]
    e = Expr(span: e.span, id: e.id, kind: exkShareRef, shareName: s.name,
             shareType: s.typ, shareSlot: slot)
    return
  for c in e.childSlots: rewrite(c, names)

proc initOf(s: SysShare, slot: int): Expr =
  ## `target = 5` at the top of main: the declared value (0 needs nothing).
  let lit = if s.typ == "bool": Expr(kind: exkLit, litKind: lkBool, litValue: s.init)
            else: Expr(kind: exkLit, litKind: lkInt, litValue: s.init)
  Expr(kind: exkAssign, target: Expr(kind: exkShareRef, shareName: s.name,
       shareType: s.typ, shareSlot: slot), assignVal: lit)

proc shadowing(m: Module, names: ShareTable): string =
  ## A parameter or local that would hide a share, as an error, or "".
  for d in m.allDecls:
    if d == nil: continue
    if d.kind in {dkFn, dkTask}:
      for p in d.fnParams:
        if p.name in names:
          return $p.span.line & ": parameter '" & p.name & "' would hide the share " &
            p.name & " (a share's name means the share everywhere): rename it"
    for body in d.ownExprs:
      if body == nil: continue
      for n in body.nodes:
        let b = bindsName(n, names)
        if b != "":
          return $n.span.line & ": '" & b & "' would hide the share " & b &
            " (a share's name means the share everywhere): rename it"

proc initInMain(m: Module, names: ShareTable) =
  ## The declared values, first thing in main (0 and false need nothing).
  for d in m.decls:
    if d == nil or d.kind != dkFn or d.name != "main" or d.fnBody == nil or
       d.fnBody.kind != exkBlock: continue
    for name in toSeq(names.keys).sorted.reversed:
      let (s, slot) = names[name]
      if s.init notin ["0", "false"]:
        let init = initOf(s, slot)
        fillIdsIn(init)
        d.fnBody.stmts.insert(init, 0)

proc rewriteShares*(mods: seq[Module]): string =
  ## Before type checking: every name of a share in a body becomes the share
  ## (exkShareRef). Returns an error when a binding shadows a share.
  let names = sharesOf(mods)
  if names.len == 0: return ""
  for m in mods:
    let err = shadowing(m, names)
    if err != "": return err
  for m in mods:
    for d in m.allDecls:
      if d != nil:
        for c in d.ownExprSlots: rewrite(c, names)
  for m in mods: initInMain(m, names)
  ""

# --- the check (after the system model is built) ---------------------------

type
  ShareWalk = object
    res: Resolution
    md: ptr SysModel
    shares: Table[string, SysShare]
    roots: Table[string, HashSet[int]]   ## share -> entry points that touch it
    touches: Table[string, HashSet[string]]   ## share -> parts that touch it
    depth: int
    reported: HashSet[string]

proc report(w: var ShareWalk, site: Site, msg: string) =
  let k = $site & msg
  if k in w.reported: return
  w.reported.incl k
  w.md[].atCode(dcSyShare, site, msg)

proc moduleOf(w: ShareWalk, file: string): (bool, Module) =
  for id, (path, m) in w.md.modOf:
    if path == file: return (true, m)

proc visit(w: var ShareWalk, e: Expr, part, file: string, root: int,
           locked: HashSet[string], writing: bool)

proc visitCall(w: var ShareWalk, e: Expr, part, file: string, root: int,
               locked: HashSet[string]) =
  ## A call: inside a lock, no other part's operation; a helper acts for its
  ## caller, another part's fn is judged as that part.
  for ch in e.children: w.visit(ch, part, file, root, locked, false)
  let (ok, m) = w.moduleOf(file)
  if not ok or w.depth > 24: return
  let callee = w.res.resolvedCallee(m, e)
  if callee == nil or callee.fnBody == nil or key(callee) notin w.md.modOf: return
  let callPart = w.md.owner.getOrDefault(key(callee))
  if locked.len > 0 and callPart != "" and callPart != part:
    w.report(Site(file: file, line: e.span.line), "inside `lock " & toSeq(locked).sorted.join(", ") &
      ":` " & part & " calls " & callPart & "." & writtenName(callee) &
      ": a lock holds no other part's operation (it would run masked, and may wait)")
  inc w.depth
  w.visit(callee.fnBody, (if callPart == "": part else: callPart),
          w.md.modOf[key(callee)][0], root, locked, false)
  dec w.depth

proc touchShare(w: var ShareWalk, e: Expr, part, file: string, root: int,
                locked: HashSet[string], writing: bool) =
  let s = w.shares[e.shareName]
  let site = Site(file: file, line: e.span.line)
  w.roots.mgetOrPut(s.name, initHashSet[int]()).incl root
  w.touches.mgetOrPut(s.name, initHashSet[string]()).incl part
  if e.span.line == 0: return                        # the declared value, in main
  if part notin s.sharers:
    w.report(site, part & " touches the share " & s.name & ", which only " &
      s.sharers.join(", ") & " share (`share " & s.name & " ... between`)")
  if writing and s.writer != "" and part != s.writer:
    w.report(site, part & " writes the share " & s.name & ", which only " & s.writer &
      " writes ([writer: " & s.writer & "])")
  if s.name notin locked:
    w.report(site, part & " touches the share " & s.name & " outside `lock " & s.name &
      ":`: a share is only read or written inside its lock")

proc visit(w: var ShareWalk, e: Expr, part, file: string, root: int,
           locked: HashSet[string], writing: bool) =
  if e == nil: return
  case e.kind
  of exkShareRef:
    if e.shareName in w.shares: w.touchShare(e, part, file, root, locked, writing)
  of exkAssign:
    w.visit(e.assignVal, part, file, root, locked, false)
    w.visit(e.target, part, file, root, locked, true)
  of exkCritical:
    var inner = locked
    if e.criticalLock != "":
      if e.criticalLock notin w.shares:
        w.report(Site(file: file, line: e.span.line), "lock " & e.criticalLock &
          ", but the system declares no share " & e.criticalLock)
      inner.incl e.criticalLock
    w.visit(e.criticalBody, part, file, root, inner, false)
  of exkSend, exkRaise:
    if locked.len > 0:
      w.report(Site(file: file, line: e.span.line), "inside `lock " &
        toSeq(locked).sorted.join(", ") & ":` " & part & " sends or raises: a lock " &
        "holds no message (the receiver would run with the share held, or wait)")
    for ch in e.children: w.visit(ch, part, file, root, locked, false)
  of exkCall, exkVar:
    w.visitCall(e, part, file, root, locked)
  else:
    for ch in e.children: w.visit(ch, part, file, root, locked, false)

proc privateShare(w: ShareWalk, s: SysShare): bool =
  ## One sharer, one entry point touching it: private memory, nothing races it.
  s.sharers.len == 1 and w.roots.getOrDefault(s.name).len <= 1

proc ceilingOf(md: SysModel, s: SysShare): int =
  ## The most urgent declared priority among the sharers' interrupt lines; 0
  ## when none has one or one is priority 0 (BASEPRI cannot mask 0: mask all).
  result = int.high
  for p in s.sharers:
    let i = md.instOf.getOrDefault(p)
    if i.bindPriority == 0: return 0
    if i.bindPriority > 0: result = min(result, i.bindPriority)
  if result == int.high: result = 0

proc isEntry(d: Decl): bool =
  ## Where a context starts: main, an interrupt handler, an event handler, a
  ## task. An operation is reached through whoever calls it.
  d.kind == dkTask or (d.kind == dkFn and (writtenName(d) == "main" or
    emIrq in d.fnEffects or d.isOnHandler))

proc walkEntries(w: var ShareWalk, md: SysModel) =
  for id, part in md.owner:
    if part == "" or id notin md.declOf or id in md.actorOfHandler: continue
    let d = md.declOf[id]
    if d.kind in {dkFn, dkTask} and d.fnBody != nil and d.isEntry:
      w.visit(d.fnBody, part, md.modOf[id][0], id, initHashSet[string](), false)

proc checkDeclaredShares(w: ShareWalk, md: var SysModel) =
  ## The declaration side: a private share needs no lock; every listed part
  ## names an instance and touches it; sharing breaks a `never` between them.
  for s in md.sys.shares:
    if w.privateShare(s):
      md.found = md.found.filterIt(not (it.code == dcSyShare and
        ("outside `lock " & s.name & ":`") in it.msg))
    for p in s.sharers:
      if p notin md.instOf:
        md.atDecl(dcSyUnknownName, s.line, "share " & s.name & " names '" & p &
          "', which is not an instance of " & md.sys.name)
      elif p notin w.touches.getOrDefault(s.name):
        md.atDecl(dcSyShareUnused, s.line, "share " & s.name & " lists " & p &
          ", but no code of " & p & " touches it")
    for n in md.sys.nevers:
      if n.frm in s.sharers and n.to in s.sharers:
        md.atDecl(dcSyNever, n.line, "never " & n.frm & (if n.items.len > 0: " ~> " else: " -> ") &
          n.to & ", but they share " & s.name & " (line " & $s.line & ")")

proc checkShares*(res: Resolution, md: var SysModel, mods: seq[ModuleRow]) =
  ## Every entry point of every part, against each share's rules.
  var w = ShareWalk(res: res, md: addr md)
  for s in md.sys.shares: w.shares[s.name] = s
  if w.shares.len == 0: return
  w.walkEntries(md)
  w.checkDeclaredShares(md)

proc lockCeilings*(md: SysModel, mods: seq[ModuleRow]): Table[NodeId, int] =
  ## Each `lock`'s ceiling, for the backends' BASEPRI (as `critical:`'s).
  var shares: Table[string, SysShare]
  for s in md.sys.shares: shares[s.name] = s
  for (_, _, m) in mods:
    for body in m.bodies:
      for n in body.nodes:
        if n.kind == exkCritical and n.criticalLock in shares:
          let c = md.ceilingOf(shares[n.criticalLock])
          if c >= 1: result[n.id] = c
