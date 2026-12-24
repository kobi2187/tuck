# compiler/typecheck_collect.nim
#
# The pre-pass that fills fnSigs / typeDecls / objDecls before any body is
# checked, so a call can resolve a fn declared later in the file — plus the
# per-declaration validators (pool, arena, actor queue, invariants, registry).
import ast, tables, sets, strutils, options
import resolution
import typecheck_state
import typecheck_util
import ast_query
import name_prefix

proc namedType*(tc: TypeChecker, name: string, span: Span): Type
proc collectSigs*(tc: var TypeChecker, decls: seq[Decl], top = true)
  ## Forward-declared: collectTypeDecl/collectObjectDecl below recurse into
  ## it (nested type/object members) before its own definition.

proc failIfPendingClash*(tc: TypeChecker, d: Decl) =
  ## Stale-pending check, order-independent: implemented + still pending is an
  ## error whichever declaration the checker reaches first.
  fail("Pending Error: '" & d.name &
       "' is implemented — remove it from the pending block", d.span)

proc recordFnBody(tc: TypeChecker, d: Decl) =
  ## A top-level fn with a body joins the program-wide table every pass reads
  ## a callee from (`Resolution.programFn`). Under both spellings of its own
  ## name — the checker sees `split`, later passes the mangled `tuckˑfnˑsplit`
  ## — and each of those bare and qualified (`text::split`), since a call may
  ## be written either way. The qualified key is never ambiguous, which is
  ## exactly when a call is qualified (A100). Filed as each module is
  ## collected, dependencies first, so an importer's calls find it.
  if d.fnBody == nil or d.isExtern: return
  let home = nameOf(tc.module.id)
  for key in [d.name, prefixed(d.name, nkFn)]:
    if key notin semLayer.fnBodies: semLayer.fnBodies[key] = d
    elif semLayer.fnBodies[key] != d: semLayer.ambiguousFns.incl key
    if home.len > 0: semLayer.fnBodies[home & "::" & key] = d

proc collectFnSig*(tc: var TypeChecker, d: Decl, top: bool) =
  ## A fn joins the signature catalog, and is indexed so a resolved call can
  ## point at this declaration rather than describe it by name.
  # ADD, not set: two objects may each declare a member of the same name, and
  # evicting the first is what made `b.hash` on a Blob check against Commit's
  # signature.
  tc.addFnSig(d.name, (d.fnParams, d.fnReturnType, d.fnGenerics, d.fnEffects,
                       d.fnResourceKinds, d.fnErrorTypes))
  for b in d.fnGenericBounds:
    if b.len > 0:
      tc.groupBoundsOf[d.name] = d.fnGenericBounds
      break
  indexDecl(semLayer, d)
  if d.isExtern:
    if d.name notin semLayer.externs: semLayer.externs[d.name] = d
    # Also under its module's own name: two modules may each extern a `readLine`
    # and the bare table keeps only the first (A112).
    let home = nameOf(tc.module.id)
    if home.len > 0: semLayer.externs[home & "::" & d.name] = d
  if top: tc.recordFnBody(d)
  tc.addFnDecl(d.name, d)
  # NOT pending: a top-level pending fn is one written `...` (markUnimplemented),
  # recorded through recordCallParams's member path like a `pending:` block's.
  if top and not d.isPending:
    tc.topLevelFns.incl(d.name)
    tc.topLevelFnDecl[d.name] = d
  if "::" in d.name:
    # qualified sketch stub legalizes its module prefix
    tc.knownModules.incl(d.name.split("::")[0])
  if d.isPending:
    if d.name in tc.implementedFns: tc.failIfPendingClash(d)
    tc.pendingFns[d.name] = d.span
  elif d.fnBody != nil:
    if tc.pendingFns.hasKey(d.name): tc.failIfPendingClash(d)
    tc.implementedFns.incl(d.name)

proc collectFnSigType*(tc: var TypeChecker, d: Decl) =
  ## A named function-signature type: register its call shape under NAME and
  ## mark NAME as a fnsig so a call through a NAME-typed slot is validated.
  ## A signature TYPE declares no effects of its own — what gets baked into
  ## the slot carries them.
  tc.setFnSig(d.name, (d.sigParams, d.sigReturn,
                       newSeq[string](), d.sigEffects, newSeq[string](),
                       newSeq[string]()))
  tc.fnSigNames.incl(d.name)
  if d.sigGenerics.len > 0: tc.fnSigGenerics[d.name] = d.sigGenerics

proc collectPoolSigs*(tc: var TypeChecker, d: Decl) =
  ## spec 7.2: a pool exposes five operations — acquire, release, and the
  ## cell's read, write and addr (#45). Registered as signatures so each
  ## `Pool.op {...}` is checked against a declared shape like any other call;
  ## the checker then stamps an `exkPoolOp` (asPoolOp), not a call by name.
  ##
  ## A cell STARTS ABSENT (#42): `read` is a `?T`, so zeroed storage is never
  ## read as a value that breaks the element's invariant.
  ## `acquire` yields a HANDLE, not the cell's contents. A value cannot name
  ## the cell it came from, which is why `release` used to search by equality
  ## and free the wrong slot; the handle carries the index and the tenancy.
  ##
  ## The handle type is PER POOL — `FrameBuffersHandle` is not
  ## `SessionsHandle` — so releasing into the wrong pool is a type error here
  ## rather than a runtime check. The emitted type is shared across pools;
  ## only the checker separates them, the way a group's bound is resolved and
  ## discarded before codegen.
  let handle = tc.namedType(poolHandleName(d.name), d.span)
  let optHandle = Type(span: d.span, kind: tkApp, args: @[handle],
                       base: Type(span: d.span, kind: tkNamed, name: "?"))
  tc.setFnSig(d.name & ".acquire", (newSeq[Param](), optHandle,
                                    newSeq[string](), newSeq[EffectMarker](),
                                    newSeq[string](), newSeq[string]()))
  let void = Type(span: d.span, kind: tkNamed, name: "void")
  let h = Param(name: "h", typ: handle, span: d.span)
  let optElem = Type(span: d.span, kind: tkApp, args: @[d.poolElem],
                     base: Type(span: d.span, kind: tkNamed, name: "?"))
  for (op, params, ret) in [
      ("release", @[h], void),
      ("read", @[h], optElem),
      ("write", @[h, Param(name: "value", typ: d.poolElem, span: d.span)], void),
      # The cell's bytes, for an extern to fill (DMA): a `Buf`, which only an
      # extern may take (typecheck_pointers).
      ("addr", @[h], Type(span: d.span, kind: tkNamed, name: "Buf")),
      # The cell's address as a NUMBER, for a DMA register (owner ruling
      # 2026-11-24, as `buffer.address`): never a pointer.
      ("address", @[h], Type(span: d.span, kind: tkNamed, name: "u32"))]:
    tc.setFnSig(d.name & "." & op, (params, ret, newSeq[string](),
                                    newSeq[EffectMarker](), newSeq[string](),
                                    newSeq[string]()))
  # Opaque: a record with no fields. Nothing to read, nothing to do
  # arithmetic on, and `{} <Pool>Handle` yields a zeroed handle whose tenancy
  # is 0 — which no live slot ever has, so a forged one is refused at release
  # rather than silently accepted.
  tc.typeDecls[poolHandleName(d.name)] =
    Type(span: d.span, kind: tkRecord, fields: @[])
  # Strictly nominal, through the mechanism `distinct` already uses: without
  # it two pools' handles are both empty records and match STRUCTURALLY, so
  # `B.release {aHandle}` type-checked. `distinctNames` is exactly the rule a
  # handle wants — "no widening, no resolving through to the base type".
  tc.distinctNames.incl(poolHandleName(d.name))

proc collectSlabSigs*(tc: var TypeChecker, d: Decl) =
  ## A slab (thoughts/shared/plans/2026-09-29-slab-proposal.md, section 3):
  ## its reference type, and the signatures of the operations that take a
  ## reference. `new` has none: its payload is the ELEMENT's construction,
  ## which asSlabOp checks as one.
  ##
  ## The reference type is PER SLAB — a `NodesRef` is not an `EdgesRef` — so
  ## handing one slab's reference to another is a type error, made nominal by
  ## `distinctNames` exactly as a pool handle's is.
  let rref = tc.namedType(slabRefName(d.name), d.span)
  let void = Type(span: d.span, kind: tkNamed, name: "void")
  let r = Param(name: "r", typ: rref, span: d.span)
  for (op, params, ret) in [
      ("free", @[r], void),
      ("live", @[r], Type(span: d.span, kind: tkNamed, name: "bool")),
      ("get", @[r], d.slabElem),
      ("set", @[r, Param(name: "value", typ: d.slabElem, span: d.span)], void),
      ("reset", newSeq[Param](), void),
      ("count", newSeq[Param](), Type(span: d.span, kind: tkNamed, name: "int"))]:
    tc.setFnSig(d.name & "." & op, (params, ret, newSeq[string](),
                                    newSeq[EffectMarker](), newSeq[string](),
                                    newSeq[string]()))
  tc.typeDecls[slabRefName(d.name)] = Type(span: d.span, kind: tkRecord, fields: @[])
  tc.distinctNames.incl(slabRefName(d.name))

proc collectArenaRefType*(tc: var TypeChecker, d: Decl) =
  ## An arena's reference type, `<Arena>Ref[T]` (slab proposal §9): generic
  ## over the element type, so a `FrameRef[Header]` is not a
  ## `FrameRef[Body]`, nor any other arena's or slab's reference. An empty
  ## record with one type parameter; two applications compare by their
  ## argument (typecheck_compat.appCompatible).
  let name = arenaRefName(d.name)
  tc.typeDecls[name] = Type(span: d.span, kind: tkRecord, fields: @[])
  tc.typeGenerics[name] = @["T"]
  tc.distinctNames.incl(name)

proc collectResourceHandles*(tc: var TypeChecker, d: Decl) =
  ## spec §7.4: each declared kind gets its own handle TYPE, registered
  ## exactly as a pool's is — and for the identical reason. A handle is an
  ## opaque record with no fields: nothing to read, nothing to do arithmetic
  ## on, and `{} UdpHandle` yields a zeroed one whose tenancy is 0, which no
  ## live entry ever has, so a forged handle is refused rather than silently
  ## accepted.
  ##
  ## `distinctNames` makes the separation NOMINAL. Without it two kinds'
  ## handles are both empty records, match structurally, and finishing a file
  ## handle into the socket registry type-checks. The emitted type is shared
  ## across kinds; only the checker separates them, the way a group bound is
  ## resolved and discarded before codegen.
  for k in d.resKinds:
    let name = resourceHandleName(k.name)
    tc.typeDecls[name] = Type(span: k.span, kind: tkRecord, fields: @[])
    tc.distinctNames.incl(name)

proc collectTypeDecl*(tc: var TypeChecker, d: Decl) =
  ## A type's body joins the type table; manager types carry functionality, so
  ## their member fns join the catalog too.
  indexDecl(semLayer, d)
  tc.typeDeclsByName[d.name] = d
  if d.typeBody != nil:
    tc.typeDecls[d.name] = d.typeBody
    if d.generics.len > 0:
      tc.typeGenerics[d.name] = d.generics
    # Nominal when written `distinct` OR when an overflow mode is attached:
    # the attribute changes the arithmetic, so it cannot mix with its base.
    if isDistinctAlias(d.typeBody):
      tc.distinctNames.incl(d.name)
  tc.collectSigs(d.typeMembers, top = false)
  for m in d.typeMembers:
    if m != nil and m.kind == dkFn: tc.objectMemberFns.incl(m.name)

proc collectObjectDecl*(tc: var TypeChecker, d: Decl) =
  ## `{fields} Obj` constructs an object, exactly as `{fields} Rec` constructs
  ## a record. Objects were absent from typeDecls, so the construction path in
  ## synthCall fell through and produced Unknown — which made every field
  ## access on the result unchecked (`r.nosuchfield` passed) and let any value
  ## into an interface slot.
  ##
  ## Still NOT registered in typeDecls: `resolve` unwraps any name found there
  ## to its body, and an object is NOMINAL — `loadEpisode({self: PodcastApp})`
  ## must keep seeing PodcastApp, not the record shape behind it. Records are
  ## structural and belong there; objects do not. Field lookup reaches an
  ## object through typeDeclsByName + composedFields instead.
  tc.objDecls[d.name] = d
  tc.typeDeclsByName[d.name] = d
  tc.collectSigs(d.objMembers, top = false)
  for m in d.objMembers:
    if m == nil or m.kind != dkFn: continue
    tc.objectMemberFns.incl(m.name)
    if m.fnBody != nil: semLayer.recordMemberBody(nameOf(tc.module.id), d.name, m)

proc collectErrPolicy*(tc: var TypeChecker, d: Decl) =
  ## The module's error policy, which decides what a dropped fallible result
  ## does.
  tc.errPolicy = d.policyName
  if d.policyName in ["continue", "exit"] and d.errHandler == nil:
    fail("Policy Error: errors [policy: " & d.policyName &
         "] needs an 'on unhandled({code, site})' handler", d.span)
  if d.errHandler == nil: return
  for p in d.errHandler.fnParams:
    if p.name == "code" and p.typ != nil and typeName(p.typ) != "u32":
      fail("Policy Error: an error's code is a `u32`, not `" & typeName(p.typ) &
           "`. Fix: write `on unhandled({code: u32, site: str})`", d.errHandler.span)

proc collectHeartbeatSigs(tc: var TypeChecker, d: Decl) =
  ## The actor's liveness channel (issue #74): `Actor.pingUs {withinMs: n}`
  ## and `Actor.alive {withinMs: n}`, registered like `waitUntil` as plain
  ## `Owner.member` signatures. They are CLIENT-side: the actor declares
  ## nothing, and the probe never enters its mailbox or runs a handler of its
  ## own. A member of the same name written by the author wins, and the
  ## built-in is then not registered.
  ##
  ## Units are in the names (`withinMs`, `pingUs`): `Milliseconds` lives in
  ## std/time, which a caller need not import.
  let intT = Type(span: d.span, kind: tkNamed, name: "int")
  let optInt = Type(span: d.span, kind: tkApp, args: @[intT],
                    base: Type(span: d.span, kind: tkNamed, name: "?"))
  let within = @[Param(name: "withinMs", typ: intT, span: d.span)]
  for (member, ret) in [("pingUs", optInt),
                        ("alive", Type(span: d.span, kind: tkNamed,
                                       name: "bool"))]:
    if d.name in tc.actorMemberOwner.getOrDefault(member) or
       d.name in tc.actorHandlerOwner.getOrDefault(member): continue
    # Blocks the caller until the actor answers or the deadline passes.
    tc.setFnSig(d.name & "." & member,
      (within, ret, newSeq[string](), @[emIo], newSeq[string](),
       newSeq[string]()))

proc collectSigs*(tc: var TypeChecker, decls: seq[Decl], top = true) =
  ## `top` distinguishes a module's own declarations from the members nested
  ## inside a type, object, mixin or actor. Only top-level fns get recorded in
  ## topLevelFns, because they are the only callees lowering explodes payloads
  ## for — a member fn's explosion belongs to the backends, which see the
  ## receiver.
  for d in decls:
    if d == nil: continue
    case d.kind
    of dkImport:
      if not d.typeOnly: tc.knownModules.incl(d.name)
    of dkFn: tc.collectFnSig(d, top)
    of dkTask:
      tc.taskNames.incl(d.name)
      tc.setFnSig(d.name, (d.fnParams, d.fnReturnType,
                           newSeq[string](), d.fnEffects,
                           d.fnResourceKinds, d.fnErrorTypes))
      # A spawn is a call: it gets an edge like one. Without it a task an
      # IMPORT declares was a name the effect pass could not place, so a
      # `[pure]` fn spawned it unseen (audit E14).
      if top: tc.recordFnBody(d)
    of dkFnSig: tc.collectFnSigType(d)
    of dkPool: tc.collectPoolSigs(d)
    of dkSlab: tc.collectSlabSigs(d)
    of dkArena: tc.collectArenaRefType(d)
    of dkType: tc.collectTypeDecl(d)
    of dkObject: tc.collectObjectDecl(d)
    of dkInterface:
      # Indexed, NOT collected into fnSigs: an interface's members are
      # requirements, not callable functions. Registering them would put
      # `noise` in the flat table with no body behind it.
      tc.ifaceDecls[d.name] = d
    of dkGroup:
      # Same reasoning as dkInterface, into its own table — see groupDecls'
      # own comment in typecheck_state.nim for why they aren't shared.
      tc.groupDecls[d.name] = d
    of dkMixin, dkExtern, dkPending: tc.collectSigs(d.mixinMembers, top = false)
    of dkActor:
      tc.collectSigs(d.handlers)
      for h in d.handlers:
        if h == nil or h.kind != dkFn: continue
        if h.isOnHandler: tc.actorHandlerOwner.mgetOrPut(h.name, @[]).add d.name
        else: tc.actorMemberOwner.mgetOrPut(h.name, @[]).add d.name
      # `<Actor>.waitUntil {pred: :p}` — a static member call, registered the
      # same way `Pool.acquire` is. A plain signature in the flat table, so the
      # call resolves through the ordinary path: the compiler does NOT special-
      # case a library name, and the actor is named by the author rather than
      # inferred from which fields the predicate happens to read.
      #
      # Blocks until `p` holds. The actor evaluates it on its own thread after
      # each message, so the answer is neither racy nor stale (spec §9.1).
      tc.setFnSig(d.name & ".waitUntil",
        # The shape STRUCTURALLY (`{} -> bool`), not the name `Predicate`:
        # that name lives in std/scheduler, and `Actor.waitUntil` is a property
        # of the actor, so it must not require an import to use.
        (@[Param(name: "pred",
                 typ: Type(span: d.span, kind: tkFunc, params: @[],
                           result: Type(span: d.span, kind: tkNamed,
                                        name: "bool"),
                           paramNames: @[]),
                 span: d.span)],
         Type(span: d.span, kind: tkNamed, name: "void"),
         newSeq[string](), @[emIo], newSeq[string](), newSeq[string]()))
      tc.collectHeartbeatSigs(d)
    of dkErrors: tc.collectErrPolicy(d)
    of dkResources: tc.collectResourceHandles(d)
    else: discard

proc resolveTypeRefs*(tc: TypeChecker, t: Type) =
  ## Point every named type reference at the declaration it names, so later
  ## passes follow an edge instead of matching a string. Recursive, because a
  ## reference can be buried in a generic argument or a record field.
  if t == nil: return
  if t.kind == tkNamed and tc.typeDeclsByName.hasKey(t.name):
    resolveTypeTo(semLayer, t, tc.typeDeclsByName[t.name])
  for c in t.children: resolveTypeRefs(tc, c)

proc namedType*(tc: TypeChecker, name: string, span: Span): Type =
  ## A reference to the type called `name`, WITH its declaration edge.
  ##
  ## Every named type the checker synthesizes is made here (#21). Built
  ## bare, `Type(kind: tkNamed, name: n)` has no edge until
  ## resolveInferredTypes runs after the whole module is checked — and only
  ## if it was recorded at all — so anything reading it DURING checking
  ## (declaredFieldsOf asking for a construction's fields) fell back to
  ## scanning the decl list by name. Resolved at birth, it cannot.
  result = Type(span: span, kind: tkNamed, name: name)
  resolveTypeRefs(tc, result)

proc genericNamesOf(d: Decl): seq[string] =
  ## The type parameters this declaration itself introduces, which are the
  ## only non-evaluable names legal as an `Array` size inside it.
  if d == nil: return
  case d.kind
  of dkType: d.generics
  of dkFn: d.fnGenerics
  of dkFnSig: d.sigGenerics
  of dkGroup: d.groupGenerics
  of dkActor: d.actorGenerics
  else: @[]

proc failIfBadArraySize(tc: TypeChecker, t: Type, generics: seq[string]) =
  ## `Array[N, T]` is N wide, and N must be a number the compiler knows.
  ##
  ## The size is carried as a tkNamed whose NAME is the source text, and
  ## nothing resolved it: `Array[Nonexistent, int]` checked clean and died in
  ## the backend as "undeclared identifier", which is a Tuck mistake reported
  ## against generated code the author never wrote (#59).
  ##
  ## A type PARAMETER is legal and stays unevaluated — inside `fn f[N]` there
  ## is no number yet, and the instantiation is where one appears.
  if t == nil: return
  if t.kind == tkApp and t.base != nil and t.base.kind == tkNamed and
     t.base.name == "Array" and t.args.len == 2:
    let size = t.args[0]
    if size != nil and size.kind == tkNamed and size.name notin generics and
       constIntOf(tc.module, size.name).isNone:
      fail("Type Error: `Array[" & size.name & ", _]` — a size must be a " &
           "whole number the compiler knows: a literal, a `const` naming " &
           "one, or a type parameter of the enclosing declaration", size.span)
  for c in t.children: tc.failIfBadArraySize(c, generics)

proc resolveDeclTypeRefs*(tc: TypeChecker, d: Decl) =
  ## Every type a declaration mentions, including its members'.
  ##
  ## `ownTypes` says which types a decl names directly and `childDecls` which
  ## declarations nest inside it — so this is the same two lines as every other
  ## whole-tree pass. It used to spell out all 21 kinds, which is where
  ## dkInterface and dkWhen had gone missing until an `else: discard` removal
  ## surfaced them.
  if d == nil: return
  let gs = genericNamesOf(d)
  for t in d.ownTypes:
    resolveTypeRefs(tc, t)
    tc.failIfBadArraySize(t, gs)
  # Types spelled INSIDE bodies (`let xs: Seq[P] = ...`, casts, sends) are
  # not in ownTypes; unresolved they reached the checker without an edge.
  for ex in d.ownExprs:
    for n in ex.nodes:
      for t in n.writtenTypes: resolveTypeRefs(tc, t)
  for m in d.childDecls: resolveDeclTypeRefs(tc, m)

proc resolveTypeNames*(tc: TypeChecker, m: Module) =
  ## Run after collectSigs, when every declaration is known.
  for d in m.decls: resolveDeclTypeRefs(tc, d)

proc resolveInferredTypes*(tc: TypeChecker) =
  ## Point every INFERRED type at its declaration, the way resolveTypeNames
  ## does for declared ones. Run after checking, when the semantic layer holds
  ## a type for every expression.
  ##
  ## Without this the edge exists only for types the user WROTE, so anything
  ## reading a type the checker worked out for itself has to re-derive the
  ## declaration by name — a decl-list scan, once per node. That is a stage
  ## boundary crossing: name resolution happening at emit time.
  for t in semLayer.takeUnlinked():
    resolveTypeRefs(tc, t)

proc checkFallibleNeedsIo*(name: string, ret: Type, effects: seq[EffectMarker], span: Span) =
  ## A fn returning `!T` or `!?T` must be marked `[io]`: failure is an effect,
  ## and pure functions are total. Reported against the fn `name` at `span`.
  if ret != nil and isWrapper(ret) and ret.base.name in ["!", "!?"] and
     not hasIo(effects):
    fail("Effect Error: '" & name & "' returns " & typeName(ret) &
         " — fallible functions must be marked [io]; pure functions are total", span)
