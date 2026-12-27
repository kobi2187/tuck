# compiler/probes.nim
#
# WATCH A VALUE INSTEAD OF BISECTING FOR IT. A debug build can be told
#
#     --track:FN.NAME          record every change of the variable
#     --pause-on:FN.NAME       ...and stop at each one
#     --assert:FN:CONDITION    stop where the condition stops being true
#
# and this pass writes a probe (`exkProbe`) after every statement that writes
# one of the names. FN is a fn, a task or an actor; NAME a local, a parameter,
# a loop's name or an actor's field; CONDITION any Tuck expression over them.
#
# WHY ONLY AT WRITES. A value changes nowhere else, so nothing is missed, and
# just after a write the name holds a live value. A probe anywhere else could
# read one that has been handed over (`{b: b} send`), which is freed storage.
#
# WHY BEFORE CHECKING. The probe is then ordinary code to every later stage:
# the checker types the condition, and the ownership rules see the read. What
# a condition may not do (read a name already taken, call an [io] fn from a
# pure one) is refused by the rule that refuses it anywhere else.
#
# Runs in checkProgram once the `when` blocks are resolved and before names
# are. No probe is written unless one is asked for.
import std/[sets, strutils, tables]
import ast, ast_ops, modules
from ../lexer import SyntaxError

type
  ProbeSpec* = object
    ## One flag, taken apart.
    kind*: ProbeKind
    owner*: string        ## the fn, task or actor
    name*: string         ## the variable; "" for a condition
    cond*: string         ## the condition as written; "" for a variable
    needs: HashSet[string]  ## the names that must be in scope to ask
    placed: int           ## how many probes it became

  ProbeError* = object of ValueError
    ## A flag that names nothing: reported as it stands.

  Owner = array[2, string]   ## how a flag may spell the code: `fn`, `mod::fn`

  Walk = object
    specs: seq[ProbeSpec]
    writers: Table[string, HashSet[string]]  ## fn -> the params it may change

const ProbeFlags = {"--track:": prTrack, "--pause-on:": prPause, "--assert:": prAssert}

proc bad(msg: string) = raise newException(ProbeError, msg)

# --- the flags ----------------------------------------------------------------

proc specOf(flag, prefix: string, kind: ProbeKind): ProbeSpec =
  let text = flag[prefix.len .. ^1]
  let at = if kind == prAssert: text.replace("::", "  ").find(':')   # `mod::fn`
           else: text.find('.')
  if at < 1 or text[at + 1 .. ^1].strip == "":
    bad(flag & ": write it as " & prefix &
        (if kind == prAssert: "FN:CONDITION" else: "FN.VARIABLE"))
  result = ProbeSpec(kind: kind, owner: text[0 ..< at].strip)
  if kind == prAssert: result.cond = text[at + 1 .. ^1].strip
  else: result.name = text[at + 1 .. ^1].strip

proc probeSpecs*(opts: seq[string]): seq[ProbeSpec] =
  ## The probes the command line asks for.
  for o in opts:
    for (prefix, kind) in ProbeFlags:
      if o.startsWith(prefix): result.add specOf(o, prefix, kind)

proc text(s: ProbeSpec): string =
  ## What the flag asks about, as written.
  if s.kind == prAssert: s.cond else: s.name

proc asked(s: ProbeSpec): Expr =
  ## The same as a fresh tree, through the one front end: each place it is
  ## asked at needs nodes of its own.
  try:
    parseSource("fn asked() -> bool:\n  return " & s.text & "\n").decls[0].fnBody.stmts[0].returnVal
  except SyntaxError as err:
    bad("tuck: `" & s.text & "` is not a Tuck expression: " & err.msg)
    nil

# --- names ----------------------------------------------------------------------

proc addNames(p: Pattern, into: var HashSet[string]) =
  ## The names a pattern may bind. A variant's name reads as one here, before
  ## checking; it is no variable, so nobody asks for it.
  if p == nil: return
  case p.kind
  of pkVar, pkBind: into.incl p.name
  of pkRecord:
    for (_, q) in p.fields: q.addNames into
  of pkTuple:
    for q in p.elems: q.addNames into
  of pkOr:
    p.left.addNames into
    p.right.addNames into
  of pkTypeTest: into.incl p.bindAs
  of pkWild, pkLit: discard

proc namesOf(p: Pattern): HashSet[string] = p.addNames result

proc given(d: Decl): HashSet[string] =
  ## The names a fn's body starts with.
  for p in d.fnParams: result.incl p.name

proc boundIn(body: Expr): HashSet[string] =
  ## Every name bound anywhere in a body.
  for n in body.nodes:
    if n.kind == exkAssign and n.isDecl: result.incl n.target.rootName
    elif n.kind == exkFor: n.iter.addNames result
    elif n.kind == exkMatch:
      for arm in n.arms: arm.pattern.addNames result

proc writesParams(m: Module, into: var Table[string, HashSet[string]]) =
  ## A member may change its `self`: asked after each call of one, and nothing
  ## is recorded when it did not.
  for d in m.allDecls:
    if d.kind notin {dkFn, dkTask}: continue
    for p in d.externWrites: into.mgetOrPut(d.name).incl p
    if "self" in d.given: into.mgetOrPut(d.name).incl "self"

proc memberWrites(w: Walk, e: Expr): string =
  ## `b.grow {by: 4}`: the object, whose member may change it.
  if "self" in w.writers.getOrDefault(e.fieldName): e.receiver.rootName else: ""

proc payloadWrites(w: Walk, call: Expr): HashSet[string] =
  ## The names a call changes in place: what it hands a `[writes: p]`.
  let callee = call.callee
  if callee == nil: return
  let changed = w.writers.getOrDefault(case callee.kind
    of exkVar: callee.name
    of exkQualified: callee.qualName
    else: "")
  for a in call.args:
    if a != nil and a.kind == exkStruct:
      for f in a.fields:
        if f.name in changed: result.incl f.value.rootName

proc writtenUnder(w: Walk, s: Expr): HashSet[string]

proc written(w: Walk, s: Expr): HashSet[string] =
  ## The names a statement writes itself; a block under it speaks for itself.
  case s.kind
  of exkAssign: result.incl s.target.rootName
  of exkBracketAssign: result.incl s.brTarget.rootName
  of exkChain: result.incl s.base.rootName
  # An arm of a select is one line: there is no place in it for a probe.
  of exkSelect: result = w.writtenUnder(s)
  else: discard
  if s.kind in {exkAssign, exkCall, exkField, exkDiscard}:
    for n in s.nodes:
      if n.kind == exkCall: result = result + w.payloadWrites(n)
      elif n.kind == exkField: result.incl w.memberWrites(n)

proc writtenUnder(w: Walk, s: Expr): HashSet[string] =
  for n in s.nodes:
    if n != s: result = result + w.written(n)

# --- the probes -----------------------------------------------------------------

proc respan(e: Expr, at: Span) =
  for n in e.nodes: n.span = at

proc probe(s: ProbeSpec, at: Span, isNew: bool): Expr =
  let value = s.asked
  value.respan at
  result = Expr(span: at, kind: exkProbe, probeKind: s.kind, probeValue: value, probeIsNew: isNew,
                probeText: if s.kind == prAssert: s.cond else: s.owner & "." & s.name)
  fillIdsIn(result)

proc probesFor(w: var Walk, owner: Owner, names, scope: HashSet[string],
               at: Span, isNew: bool): seq[Expr] =
  ## What to ask once `names` were written and `scope` is what can be read.
  for s in w.specs.mitems:
    if s.owner in owner and s.needs <= scope and not disjoint(s.needs, names):
      result.add s.probe(at, isNew)
      inc s.placed

proc placeIn(w: var Walk, owner: Owner, body: var Expr,
             entering, outer: HashSet[string], at: Span)

proc placeUnder(w: var Walk, owner: Owner, s: Expr, scope: HashSet[string]) =
  ## The bodies under one statement, each with the names it is entered with.
  if s.kind == exkFor:
    w.placeIn(owner, s.body, namesOf(s.iter), scope, s.span)
  elif s.kind == exkMatch:
    for arm in s.arms.mitems:
      w.placeIn(owner, arm.body, namesOf(arm.pattern), scope, arm.span)
  elif s.kind != exkSelect:
    for c in s.childSlots: w.placeIn(owner, c, initHashSet[string](), scope, s.span)

proc placeIn(w: var Walk, owner: Owner, body: var Expr,
             entering, outer: HashSet[string], at: Span) =
  ## Probes in one body: for the names it is entered with, then after each
  ## statement. An `if c: x = 1` has its one statement made a block.
  if body == nil: return
  if body.kind in {exkAssign, exkBracketAssign}:
    body = Expr(span: body.span, kind: exkBlock, stmts: @[body])
    fillIdsIn(body)
  if body.kind != exkBlock:
    w.placeUnder(owner, body, outer)
    return
  var scope = outer + entering
  var stmts = w.probesFor(owner, entering, scope, at, isNew = true)
  for s in body.stmts:
    stmts.add s
    if s == nil: continue
    w.placeUnder(owner, s, scope)
    let names = w.written(s)
    let isNew = s.kind == exkAssign and s.isDecl
    if isNew: scope = scope + names
    stmts.add w.probesFor(owner, names, scope, s.span, isNew)
  body.stmts = stmts

# --- whose names ----------------------------------------------------------------

proc fieldsOf(d: Decl): HashSet[string] =
  for f in d.actorFields: result.incl f.name

proc bodiesOf(d: Decl): seq[tuple[code: Decl, fields: HashSet[string]]] =
  ## The code a flag's FN stands for: a fn's or task's own, an actor's
  ## handlers with its fields in scope.
  case d.kind
  of dkFn, dkTask:
    if d.fnBody != nil: result.add (d, initHashSet[string]())
  of dkActor:
    for h in d.handlers:
      if h != nil and h.kind == dkFn and h.fnBody != nil: result.add (h, d.fieldsOf)
  else: discard

proc isCalled(d: Decl, lm: LoadedModule, owner: string): bool =
  ## `fn`, or `mod::fn` where two modules have one.
  d.name != "" and owner in [d.name, lm.name & "::" & d.name]

proc settle(s: var ProbeSpec, known: HashSet[string]) =
  ## Which names it needs, of those its owner has.
  let e = s.asked
  if s.kind != prAssert and e.pathOf == "":
    bad("tuck: `" & s.name & "` is not a variable, nor a field of one")
  for n in e.nodes:
    if n.kind == exkVar and n.name in known: s.needs.incl n.name
  if s.needs.len == 0:
    bad("tuck: " & s.owner & " has no variable " &
        (if s.kind == prAssert: "that `" & s.cond & "` reads" else: "`" & e.rootName & "`"))

proc withTracked(specs: seq[ProbeSpec]): seq[ProbeSpec] =
  ## A condition's names are recorded too: how they came to be is the question.
  var seen: HashSet[string]
  for s in specs:
    if s.kind != prAssert: seen.incl s.owner & "." & s.name
  for s in specs:
    if s.kind == prAssert:
      for n in s.needs:
        if not seen.containsOrIncl(s.owner & "." & n):
          result.add ProbeSpec(kind: prTrack, owner: s.owner, name: n, needs: toHashSet([n]))
  # A write is recorded before it is judged, so a stop shows the value.
  for s in specs:
    if s.kind != prAssert: result.add s
  for s in specs:
    if s.kind == prAssert: result.add s

proc namesIn(prog: seq[LoadedModule], owner: string): HashSet[string] =
  ## Every name of the code called `owner`.
  var found = false
  for lm in prog:
    for d in lm.m.allDecls:
      if not d.isCalled(lm, owner): continue
      for (code, fields) in d.bodiesOf:
        found = true
        result = result + fields + code.given + code.fnBody.boundIn
  if not found: bad("tuck: no fn, task or actor called `" & owner & "` to look into")

proc insertProbes*(prog: var seq[LoadedModule], asked: seq[ProbeSpec]) =
  ## Write the probes into the program. Raises ProbeError for a flag that
  ## names nothing, or whose names are never in scope together.
  if asked.len == 0: return
  var w = Walk(specs: asked)
  for s in w.specs.mitems: s.settle(prog.namesIn(s.owner))
  w.specs = w.specs.withTracked
  for lm in prog: lm.m.writesParams(w.writers)
  for lm in prog:
    for d in lm.m.allDecls:
      for (code, fields) in d.bodiesOf:
        w.placeIn([d.name, lm.name & "::" & d.name], code.fnBody, code.given, fields, code.span)
  for s in w.specs:
    if s.placed == 0:
      bad("tuck: " & s.owner & ": nothing writes the names of `" & s.text &
          "` where all of them can be read")
