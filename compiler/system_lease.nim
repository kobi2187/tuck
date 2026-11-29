# compiler/system_lease.nim — leases (TK-SY16): a DMA buffer lent to hardware
# as an AFFINE value (docs/design/SYSTEM-DECLARATIONS.md).
#
#   let lease = Burst.lend          # Burst is the hardware's now
#   DMA1_S2M0AR = lease.address     # the number the DMA register takes
#   ...                             # wait for the transfer
#   lease.release                   # the CPU's again (a barrier)
#
# A lease is used at most once, and must be used: released, or handed on (an
# argument, a message, a field, a return) to code that releases it. While a
# lease on a buffer is live or handed on, the code that lent it does not touch
# the buffer: the CPU and the DMA engine never race on the same bytes.
#
# Flow analysis over the SET of states each lease can be in, as the protocol
# check does (system_protocol.nim): branches join by union, a loop runs to a
# fixpoint, `break` and `continue` go to their loop, `return` ends its path,
# and every `defer:` runs at every exit. A use is an error when the lease is
# not live on EVERY path that reaches it (affine: "maybe released" is not
# good enough), and an exit is an error when the lease is live on ANY path.
import std/[tables, sets, sequtils, algorithm]
import ast, ast_ops, ast_query, resolution, diagnostics

type
  LState = enum lsLive, lsGone, lsMoved
  States = set[LState]

  Env = object
    dead: bool                    ## no path reaches here
    ls: Table[string, States]     ## each lease in scope

  LeaseFinding* = object
    file*: string
    line*: int
    msg*: string

  Loop = object
    breaks, continues: Env

  Walk = object
    res: Resolution
    file, fnName: string
    bufOf: Table[string, string]  ## lease -> the buffer it lent ("" for a parameter)
    lineOf: Table[string, int]    ## lease -> where it was lent
    defers: seq[Expr]
    loops: seq[Loop]
    found: seq[LeaseFinding]
    seen: HashSet[string]

proc deadEnv(): Env = Env(dead: true)

proc join(a, b: Env): Env =
  ## Union: a lease missing on one side did not exist there (declared in the
  ## other branch), which is as good as gone.
  if a.dead: return b
  if b.dead: return a
  result = Env()
  for k in toSeq(a.ls.keys) & toSeq(b.ls.keys):
    let x = a.ls.getOrDefault(k, {lsGone})
    let y = b.ls.getOrDefault(k, {lsGone})
    result.ls[k] = x + y

proc `==`(a, b: Env): bool =
  if a.dead or b.dead: return a.dead == b.dead
  if a.ls.len != b.ls.len: return false
  for k, v in a.ls:
    if k notin b.ls or b.ls[k] != v: return false
  true

proc report(w: var Walk, line: int, msg: string) =
  let k = $line & msg
  if k in w.seen: return
  w.seen.incl k
  w.found.add LeaseFinding(file: w.file, line: line, msg: msg)

proc isLease(w: Walk, e: Expr, s: Env): bool =
  ## A read of a lease variable: in scope as one, and typed Lease where the
  ## checker recorded a type.
  if e == nil or e.kind != exkVar or e.name notin s.ls: return false
  let t = w.res.typeFor(e)
  t == nil or (t.kind == tkNamed and t.name == "Lease")

proc lentBy(w: Walk, s: Env, buf: string): string =
  ## The lease that holds `buf` here, or "".
  if s.dead: return ""
  for l, st in s.ls:
    if w.bufOf.getOrDefault(l) == buf and (lsLive in st or lsMoved in st): return l

proc what(st: States): string =
  if st == {lsGone}: "already released"
  elif st == {lsMoved}: "already handed on"
  elif lsMoved in st: "maybe handed on"
  else: "maybe released"

proc needLive(w: var Walk, s: Env, name: string, line: int, use: string) =
  let st = s.ls[name]
  if st != {lsLive}:
    w.report(line, "`" & name & "` is " & what(st) & " here, so it cannot be " & use &
      ": a lease is used once (release it, or hand it on), on every path")

proc flow(w: var Walk, e: Expr, s: Env): Env

proc flowChildren(w: var Walk, e: Expr, s: Env): Env =
  result = s
  for ch in e.children: result = w.flow(ch, result)

proc lend(w: var Walk, buf: string, line: int, name: string, s: Env): Env =
  result = s
  let holder = w.lentBy(s, buf)
  if holder != "":
    w.report(line, buf & " is lent already (`" & holder & "`, line " &
      $w.lineOf.getOrDefault(holder) & "): release that lease before lending it again")
  if name == "":
    w.report(line, buf & ".lend makes a lease, which must be named (`let lease = " &
      buf & ".lend`) so it can be released")
    return
  result.ls[name] = {lsLive}
  w.bufOf[name] = buf
  w.lineOf[name] = line

proc touch(w: var Walk, e: Expr, s: Env) =
  ## A read or write of a buffer, by name.
  let holder = w.lentBy(s, e.refName)
  if holder == "": return
  let lent = e.refName & " is lent to hardware (`" & holder & "`, line " &
    $w.lineOf.getOrDefault(holder) & ")"
  if s.ls[holder] == {lsMoved}:
    w.report(e.span.line, lent & " and the lease was handed on: whoever holds it " &
      "releases it, and this code may not touch the buffer again")
  else:
    w.report(e.span.line, lent & " until `" & holder & ".release`; " &
      "the CPU may not touch it meanwhile")

proc exitCheck(w: var Walk, s: Env, line: int) =
  ## The end of a path: every `defer:` runs, then no lease may be live.
  if s.dead: return
  var t = s
  for i in countdown(w.defers.high, 0): t = w.flow(w.defers[i], t)
  if t.dead: return
  for l in toSeq(t.ls.keys).sorted:
    if lsLive in t.ls[l]:
      let at = w.lineOf.getOrDefault(l, line)
      let src = w.bufOf.getOrDefault(l)
      w.report(at, "`" & l & "`" & (if src != "": " (" & src & ".lend)" else: "") &
        " can reach the end of " & w.fnName & " (line " & $line & ") unreleased: " &
        "release it, or hand it on, on every path")

proc fieldFlow(w: var Walk, e: Expr, s: Env): Env =
  ## `B.lend`, `B.len`, `B.address`, `lease.release`, `lease.address`.
  let r = e.receiver
  if r != nil and r.kind == exkBufferRef:
    if e.fieldName == "lend": return w.lend(r.refName, e.span.line, "", s)
    if e.fieldName != "len": w.touch(r, s)
    return s
  if w.isLease(r, s):
    case e.fieldName
    of "release":
      w.needLive(s, r.name, e.span.line, "released")
      result = s
      result.ls[r.name] = {lsGone}
    else:
      w.needLive(s, r.name, e.span.line, "read (`." & e.fieldName & "`)")
      result = s
    return
  w.flowChildren(e, s)

proc loopFlow(w: var Walk, s: Env, cond, body: Expr, exitsAtCond: bool): Env =
  ## Zero or more iterations; `break` leaves, `continue` goes round again.
  w.loops.add Loop(breaks: deadEnv(), continues: deadEnv())
  var head = s
  var atCond = s
  for _ in 0 ..< 16:
    atCond = if cond != nil: w.flow(cond, head) else: head
    let after = w.flow(body, atCond)
    let next = head.join(after).join(w.loops[^1].continues)
    if next == head: break
    head = next
  let lp = w.loops.pop
  result = lp.breaks
  if exitsAtCond: result = result.join(atCond)

proc assignFlow(w: var Walk, e: Expr, s: Env): Env =
  let v = e.assignVal
  if e.isDecl and e.target != nil and e.target.kind == exkVar and v != nil and
     v.kind == exkField and v.fieldName == "lend" and v.receiver != nil and
     v.receiver.kind == exkBufferRef:
    return w.lend(v.receiver.refName, e.span.line, e.target.name, s)
  result = w.flow(v, s)
  if e.target != nil and e.target.kind != exkVar: result = w.flow(e.target, result)

proc jumpFlow(w: var Walk, e: Expr, s: Env): Env =
  ## `break` and `continue` go to their loop, `return` ends its path, a
  ## `defer:` runs at every exit.
  result = deadEnv()
  case e.kind
  of exkBreak:
    if w.loops.len > 0: w.loops[^1].breaks = w.loops[^1].breaks.join(s)
  of exkContinue:
    if w.loops.len > 0: w.loops[^1].continues = w.loops[^1].continues.join(s)
  of exkReturn:
    w.exitCheck(w.flow(e.returnVal, s), e.span.line)
  else:
    w.defers.add e.deferBody
    result = s

proc flow(w: var Walk, e: Expr, s: Env): Env =
  if e == nil or s.dead: return s
  case e.kind
  of exkBlock:
    result = s
    for st in e.stmts: result = w.flow(st, result)
  of exkIf:
    let c = w.flow(e.cond, s)
    result = w.flow(e.thenBranch, c).join(
      if e.elseBranch != nil: w.flow(e.elseBranch, c) else: c)
  of exkMatch:
    let c = w.flow(e.subject, s)
    result = deadEnv()
    for arm in e.arms: result = result.join(w.flow(arm.body, c))
  of exkFor:
    result = w.loopFlow(w.flow(e.iterable, s), nil, e.body, true)
  of exkWhile:
    result = w.loopFlow(s, e.whileCond, e.whileBody, e.whileCond != nil)
  of exkBreak, exkContinue, exkReturn, exkDefer:
    result = w.jumpFlow(e, s)
  of exkAssign:
    result = w.assignFlow(e, s)
  of exkField:
    result = w.fieldFlow(e, s)
  of exkBufferRef:
    w.touch(e, s)
    result = s
  of exkVar:
    result = s
    if w.isLease(e, s):          # any other use hands the lease on
      w.needLive(s, e.name, e.span.line, "handed on")
      result.ls[e.name] = {lsMoved}
  else:
    result = w.flowChildren(e, s)

proc checkBody(w: var Walk, d: Decl) =
  var s = Env()
  w.bufOf.clear
  w.lineOf.clear
  w.defers.setLen 0
  for p in d.fnParams:
    if p.typ != nil and p.typ.kind == tkNamed and p.typ.name == "Lease":
      s.ls[p.name] = {lsLive}
      w.lineOf[p.name] = d.span.line
  let fin = w.flow(d.fnBody, s)
  w.exitCheck(fin, d.span.line)

proc mentionsLease(d: Decl): bool =
  for p in d.fnParams:
    if p.typ != nil and p.typ.kind == tkNamed and p.typ.name == "Lease": return true
  for n in d.fnBody.nodes:
    if n.kind == exkField and n.fieldName == "lend" and n.receiver != nil and
       n.receiver.kind == exkBufferRef: return true

proc checkLeases*(res: Resolution, mods: seq[(string, Module)]): seq[LeaseFinding] =
  ## Every fn, task and actor handler that lends a buffer or takes a Lease.
  var w = Walk(res: res)
  for (path, m) in mods:
    w.file = path
    var todo: seq[Decl]
    for d in m.allDecls:
      if d == nil or isImportedCopy(d): continue
      if d.kind == dkActor:
        for h in d.handlers: todo.add h
      else: todo.add d
    var done: HashSet[pointer]
    for d in todo:
      if d == nil or d.kind notin {dkFn, dkTask} or d.fnBody == nil: continue
      if cast[pointer](d) in done: continue
      done.incl cast[pointer](d)
      if not d.mentionsLease: continue
      w.fnName = d.name
      w.checkBody(d)
  result = w.found
  result.sort(proc (a, b: LeaseFinding): int =
    result = cmp(a.file, b.file)
    if result == 0: result = cmp(a.line, b.line))

proc renderLease*(f: LeaseFinding): string =
  f.file & ":" & $f.line & ":1: " & withSeverity(dcSyLease, "Error", f.msg)
