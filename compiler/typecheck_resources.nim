# compiler/typecheck_resources.nim
#
# Whole-program resource-kind validation (spec §7.4). Kinds are an OPEN SET —
# "a UDP library declares its own kind the same way a module declares its
# error enums" — so the table they live in is the program's, not a module's,
# and every rule about them is whole-program by construction.
#
# Runs as a pre-pass beside checkErrCodeCollisions and checkRegistry, for the
# same reason those do: it reads declared shapes only, never a synthesized
# type, so it has no dependency on the expression checker and nothing it finds
# depends on the order modules are checked in.
import ast, tables, sets, strutils, options
import ast_query
import typecheck_util
import diagnostics

type ResourceKinds* = Table[string, ResourceKindDef]
  ## Every kind the program declares, by name. The DEFINITION, not just the
  ## name: Phase 3's tables are emitted from exactly this, and a caller asking
  ## "what is this kind's cap" should not have to re-walk the declarations.

iterator markerSites*(m: Module): tuple[owner: string, kinds: seq[string],
                                        span: Span] =
  ## Every place a `[resource: k]` marker can be written: a top-level fn or
  ## task, and the fn members of anything that holds them — an `extern:` block
  ## above all, since §7.4's own example is an extern signature.
  ##
  ## Its own walk rather than `ast_query.allFns`, which yields dkFn only. That
  ## gap is recorded on `raisedEventsIn` as a KNOWN GAP and it is a real one:
  ## a marker on a task would go unchecked, which for a marker whose whole job
  ## is to be checked means the declaration silently stops meaning anything.
  ## Closing it here costs four lines; widening allFns would touch lowering.
  for d in m.decls:
    if d == nil: continue
    if d.kind == dkFn:
      if d.fnResourceKinds.len > 0: yield (d.name, d.fnResourceKinds, d.span)
    elif d.kind == dkTask:
      if d.fnResourceKinds.len > 0: yield (d.name, d.fnResourceKinds, d.span)
    else:
      for mem in d.members():
        if mem.kind == dkFn and mem.fnResourceKinds.len > 0:
          yield (mem.name, mem.fnResourceKinds, mem.span)

proc reachableFrom(start: string, edges: seq[Transition]): HashSet[string] =
  ## Transitive closure over the edge set. The same fixpoint
  ## typecheck_transitions.checkSealedReachability runs, kept here rather than
  ## shared because that one takes a Decl and reads a Type body — this has
  ## neither, only the kind's own states and edges.
  result = [start].toHashSet
  var grew = true
  while grew:
    grew = false
    for tr in edges:
      if tr.`from` in result and tr.to notin result:
        result.incl(tr.to)
        grew = true

proc terminalOf(states: seq[VariantDef], edges: seq[Transition]): seq[string] =
  ## The states with NO outgoing edge. Exactly one is the closing state.
  ##
  ## DERIVED, never declared — which is the point. A library supplies the
  ## states and the edges; anything it does not write it cannot write wrong,
  ## and "which state is final" follows from the edges with no room for the
  ## two to disagree.
  for v in states:
    var hasOut = false
    for tr in edges:
      if tr.`from` == v.name: hasOut = true; break
    if not hasOut: result.add(v.name)

proc protocolTypes*(mods: seq[tuple[name, path: string, m: Module]]):
                    Table[string, Decl] =
  ## Every sum type in the program, by name. Program-wide because a kind and
  ## the type it names live in DIFFERENT modules by design — that separation
  ## is the whole point of `states:` — so a per-module view could never
  ## resolve the reference.
  for (_, _, m) in mods:
    for d in m.decls:
      if d == nil or d.kind != dkType or d.typeBody == nil: continue
      if d.typeBody.kind == tkSum: result[d.name] = d

proc checkKindProtocol(k: ResourceKindDef, sums: Table[string, Decl]) =
  ## A kind's optional protocol: the sealed sum type named by `states:`, whose
  ## `transitions:` are the edges this resource moves along.
  ##
  ## The kind names the type rather than restating it, because the two halves
  ## have different OWNERS. A `resources:` block is the app's — it decides
  ## which tables exist and how large they are, which is a deployment question
  ## a library cannot answer. The protocol of an OS service is the library's —
  ## it knows a connection goes Open -> InTransaction -> Closed, which no app
  ## should have to restate and none should be able to restate differently.
  ##
  ## The type is an ORDINARY sum type (§4.4), not a shape a library has to get
  ## right: the compiler still generates `<Kind>Handle`, so there is no
  ## envelope here either — only the states, which are the one thing a library
  ## genuinely knows.
  if k.statesType == "": return
  if not sums.hasKey(k.statesType):
    fail(dcRsBadStatesType,
         "resource kind '" & k.name & "': `states: " & k.statesType &
         "` names no sum type in the program — a kind's protocol is a sealed " &
         "sum type with a `transitions:` block, declared by the library that " &
         "owns the resource", k.statesSpan)
  let body = sums[k.statesType].typeBody
  if body.transitions.len == 0:
    fail(dcRsBadStatesType,
         "resource kind '" & k.name & "': '" & k.statesType & "' has no " &
         "`transitions:` block, so it says nothing about how this resource " &
         "moves — a protocol without edges is the same as no protocol",
         k.statesSpan)

  let states = body.variants
  let edges = body.transitions
  var names = initHashSet[string]()
  for v in states: names.incl(v.name)
  for tr in edges:
    for endpoint in [tr.`from`, tr.to]:
      if endpoint notin names:
        fail(dcRsBadEdge,
             "resource kind '" & k.name & "': '" & endpoint &
             "' is not one of '" & k.statesType & "'s states", tr.span)

  let terminal = terminalOf(states, edges)
  if terminal.len != 1:
    let what = if terminal.len == 0:
                 "every state can still move, so the protocol never ends"
               else:
                 "these look final: " & terminal.join(", ")
    fail(dcRsNoTerminal,
         "resource kind '" & k.name & "' needs exactly one closing state — " &
         "the one with no outgoing edge, where `finish` leaves the handle — " &
         "but in '" & k.statesType & "' " & what, k.statesSpan)

  # `acquire` starts at the FIRST state, the same convention §4.4 uses for a
  # sum type's initial variant.
  let fromInitial = reachableFrom(states[0].name, edges)
  for v in states:
    if v.name notin fromInitial:
      fail(dcRsUnreachable,
           "resource kind '" & k.name & "': state '" & v.name &
           "' cannot be reached from '" & states[0].name &
           "', where `acquire` starts", v.span)

  # ...and the one that matters for a RESOURCE: you can always close.
  for v in states:
    if terminal[0] notin reachableFrom(v.name, edges):
      fail(dcRsCannotClose,
           "resource kind '" & k.name & "': '" & terminal[0] &
           "' cannot be reached from state '" & v.name &
           "' — a resource that cannot be closed from where it is, is a leak",
           v.span)

proc mergeKnobs(into: var ResourceKindDef, site: ResourceKindDef) =
  ## Fold one site's knobs into the kind. A later site OVERRIDES an earlier
  ## one: a library ships a working default and the app deploying it knows its
  ## own box, so `cap: 32` in a library is a starting point rather than a
  ## verdict.
  ##
  ## `mods` is dep-first (modules.loadProgram), so "later" means "further from
  ## the leaves" — the importer overrides the imported, which is the direction
  ## that makes the app the last word. It is a real relationship rather than
  ## file order, so the answer does not move when an unrelated import is added.
  ## Two modules that neither import the other are the one ambiguous case, and
  ## it resolves by load order.
  ##
  ## `states` is the exception, and refuses rather than overrides. A protocol
  ## is not a default an app could know better: it is what the wrapped service
  ## DOES, and letting a second site restate it differently is precisely what
  ## naming the type instead of inlining it was meant to prevent.
  if site.elem != nil:
    if into.elem != nil:
      fail(dcRsDuplicateKind,
           "resource kind '" & into.name & "': what it holds is said twice. " &
           "One module writes `" & into.name & " = <Type>`; another may set " &
           "its knobs (`" & into.name & " [cap: 8]`)", site.span)
    into.elem = site.elem
  for knob in site.given:
    if knob == rkStates and rkStates in into.given:
      fail(dcRsDuplicateKind,
           "resource kind '" & into.name & "': `states` is set twice. Every " &
           "other knob is a default a later site may override, but a protocol " &
           "is what the service DOES, not a deployment choice — two sites " &
           "naming different state types would mean two answers to the same " &
           "question", site.knobSpan[knob])
    into.given.incl(knob)
    case knob
    of rkCap:        into.cap = site.cap
    of rkPolicy:     into.policy = site.policy
    of rkOnFull:     into.onFull = site.onFull
    of rkSweepBatch: into.sweepBatch = site.sweepBatch
    of rkStates:
      into.statesType = site.statesType
      into.statesSpan = site.statesSpan
    into.knobSpan[knob] = site.knobSpan[knob]

proc checkKindCoherence(k: ResourceKindDef) =
  ## A kind's knobs CONSTRAIN EACH OTHER: the combination is the declaration,
  ## not the individual words, so a pair that can never mean anything together
  ## is named rather than left to quietly do nothing.
  ##
  ## Here rather than in the parser, which is where it used to live: once a
  ## kind can be declared in two places, no single site has the whole
  ## combination to judge. An app adding `[cap: 10_000]` is exactly what makes
  ## a library's `on_full` start to mean something.
  if k.cap == 0 and k.onFull != rofAbsent:
    fail(dcRsIncoherent,
         "resource kind '" & k.name & "': on_full needs a cap — " &
         "an unbounded table never fills, so this would never apply",
         k.knobSpan[rkOnFull])
  if k.sweepBatch > 0 and k.policy != rpLazy:
    fail(dcRsIncoherent,
         "resource kind '" & k.name & "': sweep_batch needs " &
         "`policy: lazy` — it sizes the watermark sweep, and lazy is " &
         "the only policy that runs one",
         k.knobSpan[rkSweepBatch])

type KindOwner = Table[string, tuple[d: Decl, i: int]]
  ## Which declaration site EMITS each kind's table. `mods` is dep-first
  ## (modules.loadProgram), so the first site is a dependency of every later
  ## one — exactly the reachability the emitted table needs, since a module
  ## that acquires into a kind has to be able to see its table.

proc mergeSites(mods: seq[tuple[name, path: string, m: Module]],
                kinds: var ResourceKinds, owner: var KindOwner) =
  ## Fold every site of every kind into one definition, remembering which site
  ## owns each. Per KNOB rather than per kind: a library declares the protocol
  ## of the service it wraps, an app declares how many and under which policy,
  ## and neither has to know the other wrote a block.
  for (_, _, m) in mods:
    for d in m.decls:
      if d == nil or d.kind != dkResources: continue
      for i in 0 ..< d.resKinds.len:
        let k = d.resKinds[i]
        if kinds.hasKey(k.name):
          var merged = kinds[k.name]
          mergeKnobs(merged, k)
          kinds[k.name] = merged
        else:
          kinds[k.name] = k
          owner[k.name] = (d, i)

proc ownsSite(owner: KindOwner, name: string, d: Decl, i: int): bool =
  ## Is `(d, i)` the site that first declared kind `name` — the one whose
  ## knobs every later declaration of the same kind is merged into?
  owner.hasKey(name) and owner[name].d == d and owner[name].i == i

proc writeBackMerged(mods: seq[tuple[name, path: string, m: Module]],
                     kinds: ResourceKinds, owner: KindOwner) =
  ## Give the owning site the merged definition and drop the re-opens, so
  ## every later stage sees ONE declaration carrying the whole answer.
  ##
  ## Doing it here, rather than teaching codegen about re-opening, is what
  ## keeps the feature out of the backends: they still emit exactly what they
  ## find, and what they find is now complete.
  for (_, _, m) in mods:
    for d in m.decls:
      if d == nil or d.kind != dkResources: continue
      var kept: seq[ResourceKindDef]
      for i in 0 ..< d.resKinds.len:
        let name = d.resKinds[i].name
        if owner.ownsSite(name, d, i): kept.add(kinds[name])
      d.resKinds = kept

proc collectResourceKinds*(mods: seq[tuple[name, path: string, m: Module]]):
                           ResourceKinds =
  ## The program-wide kind table, merged across every site that declares each
  ## kind. A kind names ONE registry table, so each of its knobs has one
  ## answer — but the two answers have different owners, which is why the rule
  ## is per knob and not per declaration.
  result = initTable[string, ResourceKindDef]()
  var owner = initTable[string, tuple[d: Decl, i: int]]()
  mergeSites(mods, result, owner)
  writeBackMerged(mods, result, owner)
  let sums = protocolTypes(mods)
  for _, k in result:
    checkKindProtocol(k, sums)
    checkKindCoherence(k)

proc checkMarkedKinds*(mods: seq[tuple[name, path: string, m: Module]],
                       kinds: ResourceKinds) =
  ## §7.4: "An unknown kind in `[resource: k]` is a compile error, same as an
  ## undeclared error enum."
  for (_, _, m) in mods:
    for site in m.markerSites():
      for k in site.kinds:
        if kinds.hasKey(k): continue
        fail(dcRsUnknownKind,
             "'" & site.owner & "' is marked `[resource: " & k & "]`, but no " &
             "`resources:` block declares the kind '" & k & "'",
             site.span)

proc opKind(e: Expr): tuple[word, kind: string] =
  ## The keyword and kind name of a registry operation, or empty for anything
  ## else. One lookup so the walk below asks about the PAIR rather than
  ## special-casing each — they are one shape and share one rule.
  case e.kind
  of exkAcquire: ("acquire", e.acquireKind)
  of exkFinish: ("finish", e.finishKind)
  else: ("", "")

proc checkOpKinds(e: Expr, kinds: ResourceKinds) =
  ## Every `acquire`/`finish` in a body names a declared kind — the same rule
  ## the MARKER follows, asked separately because the marker walk reads
  ## signatures and these live in statements.
  ##
  ## Here rather than in the per-module checker because the kind SET is
  ## program-wide: a module may acquire into a kind an import declared, so no
  ## single module's view can answer it. The per-module checker asks the other
  ## halves — that `finish`'s kind matches the handle's type (TK-RS04), and
  ## that `acquire`'s operand is a raw number (TK-RS05) — both of which need a
  ## synthesized type this pass does not have.
  if e == nil: return
  let op = opKind(e)
  if op.word != "" and not kinds.hasKey(op.kind):
    fail(dcRsUnknownKind,
         "`" & op.word & "` names the kind '" & op.kind & "', but no " &
         "`resources:` block declares it",
         e.span)
  if op.word != "" and kinds[op.kind].elem == nil:
    fail(dcRsHoldsNothing,
         "resource kind '" & op.kind & "' does not say what it holds, so " &
         "there is nothing to " & op.word & ". Fix: write `" & op.kind &
         " = <Type>` in its `resources:` block", e.span)
  for c in e.children: checkOpKinds(c, kinds)

proc checkOpSites*(mods: seq[tuple[name, path: string, m: Module]],
                   kinds: ResourceKinds) =
  ## Checks that every `acquire`/`finish` in every body of the program names a
  ## declared kind. Program-wide, because a module may use a kind its import
  ## declares.
  for (_, _, m) in mods:
    for d in m.decls:
      if d == nil: continue
      for ex in d.ownExprs(): checkOpKinds(ex, kinds)
      for mem in d.childDecls():
        if mem == nil: continue
        for ex in mem.ownExprs(): checkOpKinds(ex, kinds)

proc resolveKindCounts(mods: seq[tuple[name, path: string, m: Module]]) =
  ## `cap: N` / `sweep_batch: N` may NAME a const. The parser cannot evaluate
  ## one — it has a declaration, not a module — so it hands the spelling on
  ## and this settles it before anything reads the numbers.
  for entry in mods:
    for d in entry.m.decls(dkResources):
      for i in 0 ..< d.resKinds.len:
        let k = d.resKinds[i]
        if k.capText != "":
          let n = constIntOf(entry.m, k.capText)
          if n.isNone:
            fail("Resource Error: kind '" & k.name & "': cap must be a whole " &
                 "number the compiler knows — a literal, or a `const` naming " &
                 "one. Got '" & k.capText & "'", k.span)
          d.resKinds[i].cap = n.get
          d.resKinds[i].capText = ""
        if k.sweepText != "":
          let n = constIntOf(entry.m, k.sweepText)
          if n.isNone:
            fail("Resource Error: kind '" & k.name & "': sweep_batch must be " &
                 "a whole number the compiler knows — a literal, or a " &
                 "`const` naming one. Got '" & k.sweepText & "'", k.span)
          d.resKinds[i].sweepBatch = n.get
          d.resKinds[i].sweepText = ""

proc checkResources*(mods: seq[tuple[name, path: string, m: Module]]):
                     ResourceKinds {.discardable.} =
  ## spec §7.4, the declaration side. Returns the kind table so the stages
  ## that emit from it do not collect it a second time.
  resolveKindCounts(mods)
  result = collectResourceKinds(mods)
  for (_, _, m) in mods:                # a cap is the objects' room too
    for d in m.decls(dkSlab):
      let cap = if d.slabKind in result: result[d.slabKind].cap else: 0
      if cap > 0:
        d.slabStorage = ssFixed
        d.slabCount = cap
  checkMarkedKinds(mods, result)
  checkOpSites(mods, result)
