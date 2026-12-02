# compiler/system_session.nim — per-value protocols (TK-SY15): many
# connections, each in its own state (docs/design/SYSTEM-DECLARATIONS.md).
#
#   type Session:                    # the handle IS a sum type: its variant
#     | Closed({id: int})            # is the session's state
#     | Open({id: int})
#     transitions:
#       Closed -> Open
#       Open -> Closed
#
#   device Broker:
#     serves connect, publish, close
#     handle Session                 # every Session value is a session
#     protocol per Session:          # which operation needs which state
#       start: Closed
#       end: Closed                  # where a Session may be dropped
#       Closed -> Open: connect
#       Open -> Open: publish
#       Open -> Closed: close
#
#   var s = {id: 1} connect          # returns Session.Open: s is Session@Open
#   {s: s, v: 5} publish             # Open allows publish
#   s = {s: s} close                 # the move is the reassignment
#
# Owner, 2026-11-30: a value's state lives in the value. A part is hardware
# whose state can change behind the code, so its moves are written (`enter`)
# and tested at run time (`is`); a value changes only when the code assigns
# it, so the type checker follows it (spec 4.4b: branches, loops to a
# fixpoint, `defer:` where it runs, `match` narrowing) and this check reads
# what it recorded (resolution.variantsAt / bindVariants / exitVariants):
#   * an operation of the device given a session needs EVERY variant the
#     session can hold there to allow it (one taken out of a collection can
#     hold any: `match` it first);
#   * a session a fn binds is in an `end:` state at every exit of the fn;
#   * `handle T [exclusive]`: no other T may be open where one is bound.
# A parameter is the caller's: it is not held to the end states.
import std/[strutils, tables, sets, sequtils, algorithm]
import ast, ast_ops, resolution, diagnostics, system_check, typecheck_util

type
  Walk = object
    res: Resolution
    md: ptr SysModel
    dev: DeviceDef
    m: Module
    file, fnName: string
    reported: HashSet[string]

proc report(w: var Walk, line: int, msg: string, code = dcSyProtocol) =
  let k = w.file & $line & msg
  if k in w.reported: return
  w.reported.incl k
  w.md[].atCode(code, Site(file: w.file, line: line), msg)

proc isHandleType(w: Walk, t: Type): bool =
  t != nil and typeName(t) == w.dev.handle

proc deviceOp(w: Walk, n: Expr): Decl =
  ## The device's operation `n` calls, or nil.
  if n == nil or n.kind notin {exkCall, exkVar}: return nil
  let callee = w.res.resolvedCallee(w.m, n)
  if callee == nil: return nil
  let inst = w.md.owner.getOrDefault(key(callee))
  if inst == "" or w.md[].devOf(inst).name != w.dev.name: return nil
  if writtenName(callee) notin w.dev.serves & w.dev.setup: return nil
  callee

proc sourcesOf(w: Walk, label: string): seq[string] =
  for t in w.dev.perProtocol:
    if t.label == label and t.frm notin result: result.add t.frm
  result.sort

proc checkCall(w: var Walk, call: Expr, op: Decl) =
  ## Each session given to the operation, in every variant it can hold.
  let label = writtenName(op)
  let allowed = w.sourcesOf(label)
  if allowed.len == 0: return                  # the protocol does not constrain it
  for n in call.nodes:
    if n.kind != exkVar or not n.id.isSet or n.id notin w.res.variantsAt: continue
    if not w.isHandleType(w.res.typeFor(n)): continue
    let can = w.res.variantsAt[n.id].sorted
    let bad = can.filterIt(it notin allowed)
    if bad.len == 0: continue
    w.report(call.span.line, n.name & "." & label & " is out of order: " & w.dev.name &
      "'s " & w.dev.handle & " protocol allows it from " & allowed.join(", ") &
      ", and here " & n.name & (if bad.len == can.len: " can only be " else: " can be ") &
      bad.join(", ") & (if bad.len < can.len: ": `match` it first" else: ""))

proc isBinding(w: Walk, n: Expr): bool =
  ## A `let`/`var` of the handle type the checker tracked.
  n.kind == exkAssign and n.isDecl and n.target != nil and n.target.kind == exkVar and
    n.id.isSet and n.id in w.res.bindVariants and w.isHandleType(w.res.typeFor(n.assignVal))

proc boundSessions(w: Walk, body: Expr): Table[string, int] =
  ## The sessions this body binds: a local of the handle type -> its line.
  for n in body.nodes:
    if w.isBinding(n): result[n.target.name] = n.span.line

proc checkExits(w: var Walk, body: Expr, bound: Table[string, int]) =
  ## A session the fn bound is in an end state at every exit.
  if w.dev.perEnds.len == 0 or not body.id.isSet: return
  for (line, sets) in w.res.exitVariants.getOrDefault(body.id):
    for v in toSeq(bound.keys).sorted:
      if v notin sets: continue
      let open = sets[v].filterIt(it notin w.dev.perEnds).sorted
      if open.len > 0:
        w.report(bound[v], "`" & v & "` can reach the end of " & w.fnName & " (line " &
          $line & ") as " & open.join(", ") & ": a " & w.dev.handle &
          " may only be dropped as " & w.dev.perEnds.join(", ") & " (" & w.dev.name &
          "'s protocol per " & w.dev.handle & ")")

proc checkExclusive(w: var Walk, body: Expr, bound: Table[string, int]) =
  ## `handle T [exclusive]`: no other T open where one is bound.
  for n in body.nodes:
    if not w.isBinding(n): continue
    let before = w.res.bindVariants[n.id]
    for v in toSeq(before.keys).sorted:
      if v == n.target.name or v notin bound: continue
      let open = before[v].filterIt(it notin w.dev.perEnds)
      if open.len > 0:
        w.report(n.span.line, "a second " & w.dev.handle & " opened while `" & v &
          "` can still be " & open.sorted.join(", ") & ": " & w.dev.name & "'s " &
          w.dev.handle & " is exclusive (one open at a time)")
        break

proc handleSum(md: SysModel, name: string): Type =
  ## The handle type's sum body, or nil.
  for id, (path, m) in md.modOf:
    for d in m.allDecls:
      if d != nil and d.kind == dkType and d.name == name and d.typeBody != nil and
         d.typeBody.kind == tkSum: return d.typeBody

proc protocolNames(dev: DeviceDef): seq[string] =
  ## Every state the protocol per handle names.
  for tr in dev.perProtocol:
    for s in [tr.frm, tr.to]:
      if s notin result: result.add s
  for s in dev.perEnds & @[dev.perStart]:
    if s != "" and s notin result: result.add s

proc checkHandleType(md: var SysModel, dev: DeviceDef): bool =
  ## The handle type is a sum type with transitions whose variants are the
  ## protocol's states.
  let t = md.handleSum(dev.handle)
  let site = Site(file: md.deviceFile.getOrDefault(dev.name), line: dev.line)
  if t == nil or t.transitions.len == 0:
    md.atCode(dcSyUnknownName, site, dev.name & "'s handle " & dev.handle &
      " must be a sum type with `transitions:`: a session's state is its variant " &
      "(`| Closed({...})`, `| Open({...})`), moved by reassignment and narrowed by `match`")
    return false
  let variants = t.variants.mapIt(it.name)
  let missing = dev.protocolNames.filterIt(it notin variants).sorted
  for s in missing:
    md.atCode(dcSyUnknownName, site, dev.name & "'s protocol per " & dev.handle &
      " names " & s & ", which is no variant of " & dev.handle & " (it has " &
      variants.sorted.join(", ") & ")")
  missing.len == 0

proc checkFn(w: var Walk, d: Decl) =
  let bound = w.boundSessions(d.fnBody)
  for n in d.fnBody.nodes:
    let op = w.deviceOp(n)
    if op != nil and n.kind == exkCall: w.checkCall(n, op)
  w.checkExits(d.fnBody, bound)
  if w.dev.exclusive: w.checkExclusive(d.fnBody, bound)

proc checkSessions*(res: Resolution, md: var SysModel) =
  ## Every fn, against every device that declares a protocol per handle.
  for name, dev in md.devices:
    if dev.handle == "" or dev.perProtocol.len == 0: continue
    if not md.checkHandleType(dev): continue
    var w = Walk(res: res, md: addr md, dev: dev)
    for id, d in md.declOf:
      if d.kind != dkFn or d.fnBody == nil or id notin md.modOf: continue
      if md.owner.getOrDefault(id) != "" and md.devOf(md.owner[id]).name == name:
        continue                         # the device's own code implements it
      (w.file, w.m) = md.modOf[id]
      w.fnName = writtenName(d)
      w.checkFn(d)
