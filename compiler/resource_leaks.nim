# compiler/resource_leaks.nim
#
# A RESOURCE HANDLE FOLLOWED ON EVERY PATH (spec §7.4's acquire-must-finish),
# on the one flow walk (flow_walk.nim) the system layer's checks use.
#
# Each local holding a handle — from `acquire`, from a call that returns one,
# or a parameter its fn takes over — is in one of four states on each path:
# open, absent (a `?Handle` whose `.ok` is false), finished, handed on, or
# closed (the path where `h is Open` is false).
#
#   * `if h.ok:` narrows: the then-branch holds an open handle, the else-branch
#     none (and `if not h.ok:` the other way round);
#   * `finish h.value, kind` finishes it; a second finish on a path where it
#     can already be finished is TK-RS13 (an error: the run stops there);
#   * a use of a handle that can be finished — read, passed, stored — is
#     TK-RS14 (an error: a finished slot may already belong to someone else);
#   * returning it, storing it, or passing it to a fn that takes it over (one
#     that finishes, stores, returns or passes it on itself; a body-less one
#     that declares `[keeps: p]`; any task, which is connected to it on
#     receipt) hands it on; passing it to any other fn lends it for the call;
#   * a task's end ends its connections (lowering_connections), so no path
#     of a task's body leaves one open;
#   * where `h is Open` (or a `match h:`) says `Closed`, the table closed the
#     object under it: reading it is TK-RS14, but the handle is still the
#     holder's to finish, hand on or `discard @h`. A handle in hand is open
#     (it is `[handover]`: no copy of it was finished), so that path is the
#     runtime's backstop for one from C or a `--lib` caller;
#   * `discard @h` lets it go on purpose: the end of the program closes it;
#   * a handle that can reach an exit open, its `defer:` blocks run, is
#     TK-RS12 (a warning: a program may hold one until exit on purpose, where
#     OPEN RESOURCES lists it).
#
# Path-sensitive since 2026-11-30 (A199, A200): the old rule fired only on a
# handle whose ONLY use was `.ok`, so one finished on one branch, or left
# open by an early return, passed. Only the module being built is checked,
# like the size report: a dependency's handles are its author's.
import std/[tables, sets, algorithm]
import ast, ast_ops, ast_query, resolution, diagnostics, flow_walk, typecheck_util
from ownership_rules import payloadOf

type
  HState = enum hOpen, hAbsent, hDone, hMoved, hClosed
  HStates = set[HState]

  Env = object
    dead: bool
    hs: Table[string, HStates]      ## each handle in scope
    aka: Table[string, string]      ## an old name -> the handle it was renamed to

  Walk = object
    fs: FlowState[Env]
    res: Resolution
    m: Module
    kinds: seq[string]
    fnName: string
    kindOf: Table[string, string]   ## handle -> its kind
    lineOf: Table[string, int]      ## handle -> where it was bound
    finishedSomewhere: HashSet[string]
    plain: HashSet[string]       ## names of a handle itself, not a `?H`
    warned: HashSet[string]
    takes: Table[string, bool]      ## memo: "fn\0param" takes the handle over
    sends: Table[string, string]    ## memo: "fn\0param" -> the actor it sends it to
    inTask: bool                    ## a task's end ends its connections: none is left open

proc deadOf(t: typedesc[Env]): Env = Env(dead: true)
proc isDead(s: Env): bool = s.dead

proc join(a, b: Env): Env =
  ## Union; a handle missing on one side was not bound there: as good as absent.
  if a.dead: return b
  if b.dead: return a
  result = Env(aka: b.aka)
  for k, v in a.aka: result.aka[k] = v
  for k, v in a.hs: result.hs[k] = v + b.hs.getOrDefault(k, {hAbsent})
  for k, v in b.hs:
    if k notin result.hs: result.hs[k] = v + {hAbsent}

proc sameAs(a, b: Env): bool =
  if a.dead or b.dead: return a.dead == b.dead
  if a.hs.len != b.hs.len or a.aka.len != b.aka.len: return false
  for k, v in a.hs:
    if b.hs.getOrDefault(k) != v: return false
  true

# the walk's hooks (flow_walk.nim), declared before any `w.flow` instantiates it
proc step(w: var Walk, e: Expr, s: Env, handled: var bool): Env
proc narrowIf(w: var Walk, cond: Expr, s: Env): (Env, Env)
proc atExit(w: var Walk, s: Env, line: int)
proc loopEntry(w: var Walk, loop: Expr, s: Env): Env
proc onReturn(w: var Walk, val: Expr, s: Env): Env

# --- which values are handles ------------------------------------------------

proc handleKind(t: Type, kinds: seq[string]): string =
  ## The kind whose handle `t` is — bare or `?`-wrapped — or "".
  var t = t
  if t != nil and t.kind == tkApp and t.base != nil and t.base.kind == tkNamed and
     t.base.name in ["?", "!?"] and t.args.len == 1:
    t = t.args[0]
  if t == nil or t.kind != tkNamed: return ""
  for k in kinds:
    if resourceHandleName(k) == t.name: return k

proc optional(t: Type): bool =
  t != nil and t.kind == tkApp and t.base != nil and t.base.kind == tkNamed and
    t.base.name in ["?", "!?"]

proc tracked(name: string, s: Env): string =
  ## The handle `name` is, under the name it was renamed to, or "".
  if name in s.hs: return name
  let now = s.aka.getOrDefault(name)
  if now in s.hs: now else: ""

proc named(e: Expr, s: Env): string =
  ## The handle `e` is (`h` or `h.value`), or "".
  if e == nil or s.dead: return ""
  if e.kind == exkVar: return tracked(e.name, s)
  if e.kind == exkField and e.fieldName == "value" and e.receiver != nil and
     e.receiver.kind == exkVar: return tracked(e.receiver.name, s)

# --- does a fn take a handle parameter over? -------------------------------

proc takesParam(w: var Walk, d: Decl, p: string): bool

proc isParam(e: Expr, p: string): bool =
  ## `p` or `p.value`.
  e != nil and ((e.kind == exkVar and e.name == p) or (e.kind == exkField and
    e.fieldName == "value" and e.receiver != nil and e.receiver.kind == exkVar and
    e.receiver.name == p))

proc storesParam(n: Expr, p: string): bool =
  ## A record or list literal holding `p`.
  if n.kind == exkStruct:
    for f in n.fields:
      if f.value.isParam(p): return true
  elif n.kind == exkList:
    for x in n.items:
      if x.isParam(p): return true

proc passesOn(w: var Walk, n: Expr, p: string): bool =
  ## A call handing `p` to a fn that takes it over.
  let payload = payloadOf(n)
  if payload == nil: return false
  let callee = w.res.calleeDecl(w.m, n)
  if callee == nil: return false
  for f in payload.fields:
    if f.value.isParam(p) and w.takesParam(callee, f.name): return true

proc sendsParam(w: var Walk, d: Decl, p: string): string

proc sentIn(w: var Walk, n: Expr, p: string): string =
  ## The actor node `n` sends the handle `p` to: in its message, or by a fn
  ## that sends it. "" when it does not.
  if n.kind == exkSend and n.sendPayload != nil:
    for x in n.sendPayload.nodes:
      if x.isParam(p): return n.sendActor
  if n.kind != exkCall: return ""
  let payload = payloadOf(n)
  let callee = w.res.calleeDecl(w.m, n)
  if payload == nil or callee == nil: return ""
  for f in payload.fields:
    if f.value.isParam(p):
      let to = w.sendsParam(callee, f.name)
      if to != "": return to

proc sendsParam(w: var Walk, d: Decl, p: string): string =
  ## The actor a fn sends its handle parameter `p` to, on some path, or "".
  if d == nil or d.fnBody == nil: return ""
  let key = $d.id.uint32 & "\0" & d.name & "\0" & p
  if key in w.sends: return w.sends[key]
  w.sends[key] = ""                            # asked again while answering: not sent
  var to = ""
  for n in d.fnBody.nodes:
    to = w.sentIn(n, p)
    if to != "": break
  w.sends[key] = to
  to

proc handsOn(w: var Walk, n: Expr, p: string): bool =
  ## Does node `n` finish, return, store, send or pass on the handle `p`?
  case n.kind
  of exkFinish: n.finishHandle.isParam(p)
  of exkReturn: n.returnVal.isParam(p)
  of exkStruct, exkList: storesParam(n, p)
  of exkAssign: not n.isDecl and n.assignVal.isParam(p)
  of exkCall: w.passesOn(n, p)
  of exkSend: w.sentIn(n, p) != ""
  else: false

proc takesParam(w: var Walk, d: Decl, p: string): bool =
  ## A fn takes a handle parameter over when it finishes, returns, stores or
  ## passes it on, on some path (its own walk then holds it to every path);
  ## a body-less one when it declares `[keeps: p]`.
  if d == nil: return false
  if d.fnBody == nil: return p in d.externKeeps
  if d.kind == dkTask: return true             # it is connected on receipt (lowering_connections)
  let key = $d.id.uint32 & "\0" & d.name & "\0" & p
  if key in w.takes: return w.takes[key]
  w.takes[key] = false                         # asked again while answering: borrows
  var found = false
  for n in d.fnBody.nodes:
    if n.kind == exkStruct:                    # a call's payload is judged by the call
      continue
    if w.handsOn(n, p):
      found = true
      break
  w.takes[key] = found
  found

# --- the walk ---------------------------------------------------------------

proc warnOnce(w: var Walk, key: string, msg: string, line, col: int) =
  if key in w.warned: return
  w.warned.incl key
  warn(dcRsUnfinished, msg, line, col)

proc use(w: var Walk, h: string, s: Env, e: Expr, what: string) =
  ## A use of `h` that needs it open: TK-RS14 when it can be finished, or,
  ## for a read of its object, closed under it.
  let st = s.hs[h]
  if hClosed in st and what == "read":
    fail(dcRsUsedAfterFinish, "'" & h & "' " & (if st == {hClosed}: "is" else: "can be") &
      " closed here (a " & w.kindOf[h] & " handle), so it cannot be read: the table " &
      "closed its object. Fix: read it where it is `Open`", e.span)
  if hDone in st:
    fail(dcRsUsedAfterFinish, "'" & h & "' " & (if st == {hDone}: "is" else: "can be") &
      " finished here (a " & w.kindOf[h] & " handle), so it cannot be " & what &
      ": its object is closed. Fix: finish it " &
      "after its last use", e.span)

proc finishFlow(w: var Walk, e: Expr, s: Env): Env =
  result = s
  let h = named(e.finishHandle, s)
  if h == "": return w.flowChildren(e, s)
  let st = s.hs[h]
  if hDone in st:
    fail(dcRsFinishedTwice, "'" & h & "' " & (if st == {hDone}: "is" else: "can be") &
      " finished already, and is finished again here: a " & w.kindOf[h] &
      " is closed once. Fix: finish it once, on every path (a `defer:` right after the " &
      "`if " & h & ".ok:` guard)", e.span)
  result.hs[h] = {hDone}

proc bindHandle(w: var Walk, name: string, kind: string, line: int) =
  w.kindOf[name] = kind
  w.lineOf[name] = line

proc renamed(w: var Walk, src, to: string, s: Env): Env =
  ## `let t = h.value`: the handle is `t` from here on, and `h`, or an older
  ## name of it, still means it.
  result = s
  result.hs[to] = s.hs[src]
  result.hs.del src
  for old, now in s.aka:
    if now == src: result.aka[old] = to
  result.aka[src] = to
  w.bindHandle(to, w.kindOf[src], w.lineOf[src])
  w.plain.incl to

proc assignFlow(w: var Walk, e: Expr, s: Env): Env =
  let v = e.assignVal
  if e.isDecl and e.target != nil and e.target.kind == exkVar:
    let src = named(v, s)
    if src != "":                                # `let t = h.value`: a rename
      w.use(src, s, v, "read")
      return w.renamed(src, e.target.name, s)
    result = w.flow(v, s)
    let t = if v != nil and v.kind == exkAcquire: nil else: w.res.typeFor(v)
    let kind = if v != nil and v.kind == exkAcquire: v.acquireKind
               else: handleKind(t, w.kinds)
    if kind != "" and not result.dead:
      w.bindHandle(e.target.name, kind, e.span.line)
      result.hs[e.target.name] =
        if v.kind == exkAcquire or t.optional: {hOpen, hAbsent} else: {hOpen}
    return
  let h = named(v, s)
  if h != "":                                    # stored somewhere: handed on
    w.use(h, s, v, "stored")
    result = w.flow(e.target, s)
    result.hs[h] = {hMoved}
    return
  result = w.flowChildren(e, s)

proc storeFlow(w: var Walk, e: Expr, s: Env): Env =
  ## A handle put in a record, a list or a message is handed on.
  result = s
  for c in e.children:
    let h = named(c, result)
    if h == "":
      result = w.flow(c, result)
    else:
      w.use(h, result, c, "stored")
      result.hs[h] = {hMoved}

proc callFlow(w: var Walk, e: Expr, s: Env): Env =
  ## A handle passed to a fn that takes it over is handed on; to any other,
  ## lent for the call. One a record is built of is stored in it.
  if isRecordConstruction(w.m, e): return w.storeFlow(e.args[0], s)
  let payload = payloadOf(e)
  if payload == nil: return w.flowChildren(e, s)
  let callee = w.res.calleeDecl(w.m, e)
  result = s
  for f in payload.fields:
    let h = named(f.value, result)
    if h == "":
      result = w.flow(f.value, result)
      continue
    w.use(h, result, f.value, "passed on")
    if callee == nil: continue
    let to = w.sendsParam(callee, f.name)
    if to != "" or w.takesParam(callee, f.name): result.hs[h] = {hMoved}


proc step(w: var Walk, e: Expr, s: Env, handled: var bool): Env =
  handled = true
  case e.kind
  of exkFinish: result = w.finishFlow(e, s)
  of exkAssign: result = w.assignFlow(e, s)
  of exkCall: result = w.callFlow(e, s)
  of exkHandleOpen:                              # a test, not a use
    if named(e.openHandle, s) != "": return s
    result = w.flowChildren(e, s)
  of exkDiscard:                                 # `h discard`: let go on purpose
    let v = e.discardVal
    let h = named(v, s)
    if h == "": return w.flowChildren(e, s)
    result = s
    result.hs[h] = {hMoved}
  of exkStruct, exkList: result = w.storeFlow(e, s)
  of exkSend: result = w.storeFlow(e, s)
  of exkField:
    let h = named(e.receiver, s)
    if h != "" and e.fieldName in ["ok", "none?", "err?"]: return s          # a test, not a use
    if named(e, s) != "":
      w.use(named(e, s), s, e, "read")
      return s
    result = w.flowChildren(e, s)
  of exkVar:
    if e.name in s.hs: w.use(e.name, s, e, "read")
    result = s
  else:
    handled = false
    result = s

proc loopEntry(w: var Walk, loop: Expr, s: Env): Env =
  ## A `for`'s variable is bound anew each time round: what a former round, or an
  ## earlier variable of that name, did to its handle is not about this one.
  result = s
  if loop.iter == nil or loop.iter.kind notin {pkVar, pkBind}: return
  let name = loop.iter.name
  let elem = seqElem(w.res.typeFor(loop.iterable))
  let kind = handleKind(elem, w.kinds)
  result.hs.del name
  if kind != "":
    w.bindHandle(name, kind, 0)                  # the list's: not reported at exit
    result.hs[name] = if elem.optional: {hOpen, hAbsent} else: {hOpen}

proc okTest(cond: Expr, s: Env): (string, bool) =
  ## `h.ok` -> (h, false); `not h.ok` -> (h, true); else ("", _).
  var c = cond
  var negated = false
  if c != nil and c.kind == exkUnary and c.unaryOp == uoNot:
    c = c.operand
    negated = true
  if c != nil and c.kind == exkField and c.fieldName == "ok" and c.receiver != nil and
     c.receiver.kind == exkVar and c.receiver.name in s.hs:
    return (c.receiver.name, negated)
  ("", false)

proc openTest(w: var Walk, cond: Expr, s: Env): (Env, Env) =
  ## `match h:` — open in the `Open:` arm, whatever was finished before it;
  ## finished in the `Closed:` one. Asked after the holder's own `finish`, it
  ## has one answer, so the question is a mistake (TK-RS14).
  let h = named(cond.openHandle, s)
  if h == "": return (s, s)
  w.use(h, s, cond, "asked whether it is Open")
  var yes = s
  var no = s
  let st = s.hs[h]
  let open = st - {hDone, hClosed}                 # open here, whatever an earlier test said
  yes.hs[h] = if open == {}: {hAbsent} else: open  # an arm never taken owes nothing
  no.hs[h] = if st == {hDone}: {hDone} else: {hClosed}
  (yes, no)

proc narrowIf(w: var Walk, cond: Expr, s: Env): (Env, Env) =
  ## `if h.ok:` — the then-branch holds it, the else-branch does not.
  if cond != nil and cond.kind == exkHandleOpen: return w.openTest(cond, s)
  let (h, negated) = okTest(cond, s)
  if h == "": return (s, s)
  var yes = s
  var no = s
  let st = s.hs[h]
  yes.hs[h] = if st - {hAbsent} == {}: {hAbsent} else: st - {hAbsent}
  no.hs[h] = if hAbsent in st: {hAbsent} else: st
  if negated: (no, yes) else: (yes, no)

proc onReturn(w: var Walk, val: Expr, s: Env): Env =
  ## A returned handle is the caller's now.
  result = s
  let h = named(val, s)
  if h != "": result.hs[h] = {hMoved}

proc atExit(w: var Walk, s: Env, line: int) =
  ## The end of a path, its `defer:` blocks run: no handle may be open.
  if w.inTask: return
  var names: seq[string]
  for h in s.hs.keys: names.add h
  for h in names.sorted:
    if hOpen notin s.hs[h] or w.lineOf.getOrDefault(h) == 0: continue
    let at = w.lineOf[h]
    let kind = w.kindOf[h]
    let how = if h in w.finishedSomewhere:
                "does not finish on every path: it can reach line " & $line & " still open"
              else: "never finishes and never hands on"
    let fix = if h in w.plain: "`finish " & h & ", " & kind & "` once it is done with, " &
                                 "or `" & h & " discard` to let it go on purpose"
              else: "`finish " & h & ".value, " & kind & "` once it is done with — in a " &
                    "`defer:` right after the `if " & h & ".ok:` guard, so every path releases it"
    w.warnOnce(h & $at, "'" & h & "' holds a " & kind & " handle that '" & w.fnName &
      "' " & how & ", so it stays open until exit, where OPEN RESOURCES reports it. " &
      "Fix: " & fix, at, 1)

proc checkFn(w: var Walk, d: Decl) =
  var s = Env()
  w.kindOf.clear
  w.lineOf.clear
  w.finishedSomewhere.clear
  w.plain.clear
  w.fnName = d.name
  w.inTask = d.kind == dkTask
  for n in d.fnBody.nodes:                       # what some path finishes
    if n.kind == exkFinish and n.finishHandle != nil:
      let f = n.finishHandle
      if f.kind == exkVar: w.finishedSomewhere.incl f.name
      elif f.kind == exkField and f.receiver != nil and f.receiver.kind == exkVar:
        w.finishedSomewhere.incl f.receiver.name
  for p in d.fnParams:
    let kind = handleKind(p.typ, w.kinds)
    if kind == "": continue
    w.kindOf[p.name] = kind
    w.plain.incl p.name
    # a parameter the fn takes over is held to every path; one it only reads
    # is the caller's (line 0: never reported at exit)
    w.lineOf[p.name] = if w.takesParam(d, p.name): d.span.line else: 0
    s.hs[p.name] = if p.typ.optional: {hOpen, hAbsent} else: {hOpen}
  discard w.walkBody(d.fnBody, s, d.span.line)

proc warnUnfinishedHandles*(m: Module, kinds: seq[string]) =
  ## Every fn and task body of `m`, members included.
  if kinds.len == 0: return
  var w = Walk(res: semLayer, m: m, kinds: kinds)
  for d in m.allDecls:
    if d != nil and d.kind in {dkFn, dkTask} and d.fnBody != nil and
       d.origin == NoModule:
      w.checkFn(d)
