# compiler/resolution.nim
# The semantic layer: what the checker concluded, keyed by node identity.
#
# The AST stays a faithful record of syntax. Everything the checker DERIVES
# lives here instead of in the tree, so a later pass may rewrite or clone the
# tree for its target without carrying (or losing) semantic residue: ids
# survive the copy, so these lookups still resolve.

import tables, sets, strutils, options, algorithm, sequtils
import ast
import ssa_ir
import name_prefix
import scope

type
  ArithAs* = enum
    ## How a `+ - *` behaves when its result does not fit.
    aaPolicy      ## as its type says: trap, wrap or saturate
    aaFits        ## it always fits, known where it was built or proved
    aaSaturates   ## it answers a question about a range (bounds_guard) and
                  ## must neither stop the program nor wrap into a yes

  CellKey* = tuple[slab: int, field: string]
    ## One field in every cell of a slab (the slab's declaration, by address);
    ## "" is the whole cell.

  CellFacts* = object
    ## What the fns of a program change in its slabs (cell_changes): by a call
    ## of their own, or by letting another task run.
    known*: HashSet[NodeId]            ## every fn the scan saw
    byFn*: Table[NodeId, HashSet[CellKey]]   ## what running it may change
    whileWaiting*: HashSet[CellKey]    ## what other tasks change meanwhile
    bySlot*: HashSet[CellKey]          ## a call through a fn value
    byRaise*: Table[string, HashSet[CellKey]]  ## a raise, by its raise proc's name

  Resolution* = ref object
    ## A REF, so it can be handed from stage to stage rather than reached for.
    ## As a plain object every `proc(res: Resolution)` would have copied a
    ## dozen tables; as a ref the pipeline can pass the one layer along and
    ## the pass-ordering constraint stops being a comment.
    ##
    ## Sugar that turned out to be a call. One table, because callNode,
    ## varCallNode, brCallNode and brAssignNode were always the same idea:
    ## `x.f`, a bare nullary `f`, `xs[i]` and `xs[i] = v` all resolve to an
    ## ordinary call once the checker knows the types.
    calls*: Table[NodeId, Expr]
    types*: Table[NodeId, Type]        # what the checker inferred
    unlinked: seq[Type]
      # ...and those of them no module has linked to their declarations yet
    shortcuts*: Table[NodeId, string]  # errors-policy drop sites
    asyncCalls*: HashSet[NodeId]       # call sites whose callee is [io] —
                                       # codegen awaits/yields them (async)
    slotCalls*: Table[NodeId, seq[EffectMarker]]
      # a call THROUGH a fn-valued slot (a `fnsig` field, param or local): no
      # single callee, so what it may do is the slot type's effect contract,
      # recorded by the checker. The effect pass charges it to the caller; a
      # call through a slot with no record fails `assertCallEdges` (audit E1).
    # Name resolution, recorded once by the checker and read by every later
    # pass. `decls` is the index — "give me that declaration" — and `declOf`
    # is the edge a reference has to its target: "what does this name mean".
    # Together they replace asking the module "which decl is named X", which
    # is a scan of the declaration list per question.
    decls*: Table[NodeId, Decl]        # id -> the declaration itself
    externs*: Table[string, Decl]
      ## Every body-less `extern:` fn the program declares, by name, first
      ## wins. A call into another module resolves to a signature, not a
      ## declaration, and the ownership rules read what an extern declares
      ## it keeps (`[keeps: x]`, `[view: x]`) off the declaration itself.
    fnBodies*: Table[string, Decl]
      ## Every top-level Tuck fn WITH a body the program declares, by name. A
      ## call into another module resolves to a signature, so the ownership
      ## rules would read an imported fn as body-less and never learn that it
      ## consumes an argument (a literal passed to it was freed by the callee).
      ## First wins; a name two modules declare is in `ambiguousFns` and is
      ## left unresolved rather than guessed.
    ambiguousFns*: HashSet[string]
    memberBodies*: Table[string, Decl]
      ## Every object member with a body the program declares, by module,
      ## object and name (`memberKey`). An importer sees another module's
      ## object with its members as signatures only (A222).
    declOf*: Table[NodeId, NodeId]     # referring node -> declaration id
    # Whole-program name -> Decl, for the five kinds a bare Capitalized name
    # can reference OUTRIGHT (not through `decls`/`declOf`, which are
    # per-NODE edges recorded once a reference is already known — these are
    # the NAME->Decl step that answers "is this string a declared actor/
    # register/registry/pool/mixin" at all). Built once, whole-program, by
    # resolveDeclRefs (compiler/resolve_refs.nim) between load and
    # typecheck; consulted only there, to rewrite a matching exkVar into
    # the matching exkActorRef/exkRegisterRef/exkRegistryRef/exkPoolRef/
    # exkMixinRef. Not a general-purpose lookup for other passes to grow
    # dependent on — those should use declFor on the rewritten reference.
    programErrPolicy*: string
      ## The entry module's `errors` policy ("strict" when it declares none).
      ## Every shortcut site in the program follows it: a finished module
      ## has none, and a partial one takes the application's (ruling
      ## 2026-11-22). The emitters read it instead of each module's own block.
    entryModule*: ModuleId
    policyNotes*: seq[string]
    eventQueues*: Table[string, int]
    criticalCeilings*: Table[NodeId, int]
      ## A `critical:` block's priority ceiling (bare-metal roadmap 2.4): the
      ## most urgent bound priority among the handlers that touch the state
      ## it does. Absent: mask everything (PRIMASK), the safe default.
      ## `Registry.Event` -> the `[stream]` queue size: the largest `queue:`
      ## of the binds whose fn raises it (checkBinds). Absent: not raised by
      ## a bound fn, and the backend uses its default.
      ## The POLICY report: a partial library whose own `continue`/`exit`
      ## block is inert because another module is the program.
      ## The application. Only it emits the `on unhandled` handler the
      ## runtime calls; a partial library's sites reach it through the
      ## runtime's hook, since a library cannot import the application.
    actorNames*: Table[string, Decl]
    # `Registry.Event` -> every handler for it, across the whole program. A
    # registry's raise proc is emitted in the registry's module, which does not
    # see the handlers declared in a module that imports it; this is how the
    # registry knows an event has such handlers (codegen_common.
    # hasForeignHandlers) and so keeps a list of function references for them.
    handlerSites*: Table[string, seq[NodeId]]
    # ...and the handler declarations themselves: a raise calls every one of
    # them synchronously (spec Part 10), so what it may do is theirs (audit E5).
    handlerDecls*: Table[string, seq[Decl]]
    handlerModule*: Table[NodeId, ModuleId]
      ## The module that declares each `on Registry.Event` handler, by its id.
    registerNames*: Table[string, Decl]
    bufferNames*: Table[string, Decl]   ## `buffer NAME: Array[N, T]`
    registryNames*: Table[string, Decl]
    poolNames*: Table[string, Decl]
    slabNames*: Table[string, Decl]
    arenaNames*: Table[string, Decl]
    mixinNames*: Table[string, Decl]
    handleTypes*: HashSet[string]       ## what each resource kind hands out
    typeDecls*: Table[string, Decl]
      ## Every type, object, interface and fn type of the program being
      ## emitted, by its (unique) name: `indexTypes`.
    typeHomes*: Table[string, ModuleId]
    externTypes*: HashSet[string]       ## the C types an `extern` block declares
    # Consts are whole-program too, but NOT on the same terms as the five
    # above. Those name singletons, so a repeat is a real error; two modules
    # each declaring a private `const Cap` is ordinary. So this is first-wins
    # with the collisions recorded, and a name in `ambiguousConsts` resolves to
    # nothing rather than to an arbitrary winner.
    #
    # The local module is always consulted FIRST (ast_query.constIntOf), so a
    # module's own const shadows any other module's.
    constNames*: Table[string, Decl]
    ambiguousConsts*: HashSet[string]
    groupRequirements*: HashSet[string]
      ## Every fn name a `group` requires, as written. A fn of that name is
      ## a PROVIDER: a generic body reaches it through the group, by name,
      ## with no call edge, so its callers cannot know whether it keeps an
      ## argument — it borrows them (ownership_elab.consumesWhy).
    # Each module's OWN consts. A name is only meaningful to a module that
    # declares it or imports its declarer directly; constNames alone answered
    # for every module in the program, so a const two imports away was
    # reachable by bare name (audit M3).
    constsByModule*: Table[ModuleId, Table[string, Decl]]
    # How a call's payload maps onto its callee's parameters, decided once by
    # checkCallArgs. `argFields[i]` names the payload FIELD that satisfies
    # param i — matched by name, or by type when the names differ — and
    # `callParams[i]` is that param's own name. Codegen and lowering read
    # these instead of re-deriving the mapping, which misses by-type matches.
    argFields*: Table[NodeId, seq[string]]
    callParams*: Table[NodeId, seq[string]]
    slabDerefs*: Table[NodeId, Decl]
      ## A field read or written THROUGH a slab reference (`r.data`), keyed by
      ## the field access, holding the slab. lowering_slab routes each one
      ## through the checked cell.
    cellChanges*: CellFacts
      ## Which slab cells each fn may change (cell_changes).
    variantsAt*: Table[NodeId, seq[string]]
      ## spec 4.4b: the variants a tracked var can hold at each READ of it,
      ## as the checker's flow knew them. The session check (system layer)
      ## reads a handle's state here at each device operation.
    payloadOwners*: Table[NodeId, seq[string]]
      ## The variants a payload-sum field access (keyed by the access) can find
      ## the field in, as the checker's flow knew them. More than one when
      ## several states share the field: each backend then asks the live one.
    bindVariants*: Table[NodeId, Table[string, seq[string]]]
      ## ...and just before each binding of a tracked var (keyed by the
      ## binding): what every other tracked var can hold there.
    exitVariants*: Table[NodeId, seq[(int, Table[string, seq[string]])]]
      ## ...and at each exit of a body (keyed by the body), its `defer:`
      ## blocks run: the line, and every tracked var's set.
    optWraps*: Table[NodeId, Type]
      ## A plain `T` the checker accepted into a `T?` place it has no other
      ## way to reach — a payload field, a construction field, a positional
      ## argument — keyed by the value, holding the `?T` it goes into.
      ## lowering_optional wraps each one; assignments and returns it wraps
      ## on its own.
    arithAs*: Table[NodeId, ArithAs]
      ## `+ - *` that is NOT to follow its type's overflow policy, and what it
      ## does instead (ArithAs).
    satStores*: Table[NodeId, string]
      ## A `+ - *` chain whose value is STORED into a `[saturating]` type
      ## (spec 4.1: construction, `let`/`var` init, assignment, field set),
      ## keyed by the chain's outermost node, holding the type's base integer
      ## (`u16`). lowering_saturating marks them; each emitter computes the
      ## chain on a saturating 64-bit intermediate and clamps it once.
    actorMemberCalls*: Table[NodeId, (string, string)]
                    ## A call to an actor's member `fn`, by the call's id, to
                    ## (the actor, the member), both as written (A24). The
                    ## emitters print it as the actor's member proc with
                    ## `self` passed on.
    selfWriters*: HashSet[NodeId]
                    ## The object members that change `self` — directly, or
                    ## by calling such a member on `self` or on one of its
                    ## fields — by the member Decl's id (typecheck.
                    ## checkSelfWrites, ruled 2026-09-28). A member NOT here
                    ## only reads, so every backend takes its `self` by value
                    ## and it may be called on a parameter or a `let`.
    ifaceInstances*: Table[NodeId, seq[Type]]
                    ## A call to a fn with a type param bounded by an
                    ## INTERFACE (`fn join[T: AudioSource]`): what each of the
                    ## callee's type params is at this call, in declaration
                    ## order, nil where unbound. iface_generics clones the
                    ## callee once per object type from it.
    callTypeArgs*: Table[NodeId, seq[Type]]
                    ## The concrete types a generic call resolved its callee's
                    ## type params to, in the callee's declaration order. Only
                    ## recorded where a backend cannot recover them: a type
                    ## param that appears in no parameter (`[C: Indexable[E], E]`
                    ## returning E) is solved from the group conformance, and
                    ## no host language can infer it from the arguments.
    # Interface wraps (spec §5.3). `wraps` marks the expression where a concrete
    # object enters an interface slot, so codegen emits the tagged variant there
    # instead of the bare value. `ifacePairs` is the DEMAND SET: exactly the
    # (object, interface) combinations some wrap actually asked for.
    #
    # Demand-driven on purpose. Emitting a variant branch for every declared
    # `satisfies` would generate code for pairs no program uses — an object may
    # satisfy an interface it is never passed as. Collecting from call sites
    # instead means an unused `satisfies` costs the conformance check and
    # nothing else. Safe because the checker completes before codegen begins
    # (tuck.nim: checkOrDie, then mangleProgram, then emitNim), so the set is
    # closed by the time anything reads it.
    wraps*: Table[NodeId, tuple[objName, iface: string]]
    ifacePairs*: HashSet[tuple[objName, iface: string]]
    ifaceCalls*: Table[NodeId, tuple[iface, member: string]]
    lastUses*: HashSet[NodeId]
    ssaGraphs*: Table[(NodeId, SsaStage), CachedSsa]
      ## Every body's SSA graph, per stage — see ssa_cache.ssaOf. Here rather
      ## than in a global so it is reset exactly when the rest of the
      ## semantic layer is: a graph describes nodes this layer describes.
      ## Nodes analysis_liveness proved are a local's FINAL read, so the copy
      ## made for them is unobservable and may be a move. A set rather than a
      ## table: the only question asked is yes/no.
    ownerFields*: HashSet[NodeId]
      ## Bare names that are the OWNER's field — an object member's, an actor
      ## handler's, an invariant's — and not a param or local shadowing one.
      ## Only the checker's scopes can tell those apart, so it records the
      ## answer and every backend prints `self.<name>` for exactly these.
      ## Deciding it in each backend by "is the name one of the fields" read
      ## a handler's param `total` as the field `total`.

proc poolHandleName*(pool: string): string =
  ## The handle type a `pool` declaration introduces: `<Pool>Handle`. Named in
  ## one place so the checker and every backend spell it alike.
  pool & "Handle"

proc slabRefName*(slab: string): string =
  ## The reference type a `slab` declaration introduces: `<Slab>Ref`. Named in
  ## one place so the checker and every backend spell it alike.
  slab & "Ref"

proc isPoolHandleType*(m: Module, name: string): bool =
  ## Is this the handle type of some pool declared in this module?
  ##
  ## The checker gives every pool its OWN handle type so releasing into the
  ## wrong pool is a type error; the backends need only the runtime's single
  ## `PoolHandle`, so each type mapper answers every one of these with that.
  ## The separation is resolved and discarded before codegen, exactly as a
  ## group bound is.
  if not name.endsWith("Handle"): return false
  let pool = name[0 ..< name.len - "Handle".len]
  for d in m.decls:
    if d == nil or d.kind != dkPool: continue
    # The pool's name is MANGLED by the time codegen asks (`tuck_Cells`); the
    # handle type is not, because the checker synthesised it and mangling
    # walks the AST, which never held it. Compare both spellings rather than
    # teaching mangle about a type that does not exist in the tree.
    if spells(d.name, pool, nkPool): return true
  return false

proc isImportedPoolHandle*(m: Module, real: ModuleMap,
                           name: string): bool =
  ## The handle type of a pool some OTHER module declares (R11, A36).
  for other in real.values:
    if other.id != m.id and isPoolHandleType(other, name): return true

proc resourceHandleName*(kind: string): string =
  ## The per-kind handle type's name (spec §7.4). Capitalized, because it IS a
  ## type and Tuck's type names are: a kind spelled `udp` hands out a
  ## `UdpHandle`. One place, for the reason poolHandleName is one place — the
  ## checker names it, every backend maps it, and the two have to agree.
  if kind.len == 0: "Handle"
  else: kind[0].toUpperAscii & kind[1 .. ^1] & "Handle"

proc resourceTableName*(kind: string): string =
  ## The emitted name of a kind's registry table. Prefixed rather than bare:
  ## kind names are lowercase and user-chosen (`file`, `net`), so an unadorned
  ## `file` would collide with an ordinary fn of that name in every backend.
  ## The prefix is not a mangling — the table is a symbol the checker
  ## synthesised, and mangling walks the AST, which never held it.
  "tuckRes_" & kind

proc resourceOrigin*(m: Module, real: ModuleMap, kind: string): ModuleId =
  ## The OTHER module declaring the resource kind `kind`, NoModule when `m` does:
  ## a kind is declared once in a program, by the module whose protocol it is.
  homeWhere(m, real, "", asked,
            asked.decls.anyIt(it != nil and it.kind == dkResources and
                              it.resKinds.anyIt(it.name == kind)))

proc isImportedResourceHandle*(m: Module, real: ModuleMap, name: string): bool =
  ## The handle type of a kind some OTHER module declares.
  for id, other in real:
    if other.id == m.id: continue
    for d in other.decls:
      if d != nil and d.kind == dkResources and
         d.resKinds.anyIt(resourceHandleName(it.name) == name): return true

proc resourcesToClose*(m: Module, real: ModuleMap):
    seq[tuple[origin: ModuleId, kind: string]] =
  ## Every resource kind of the program, in the order the end of it closes
  ## them (spec 7.4): the last declared first, as within a table, and the entry
  ## module's before those of the libraries under it. NoModule: the entry's own.
  template addKinds(x: Module, id: ModuleId) =
    for i in countdown(x.decls.high, 0):
      let d = x.decls[i]
      if d != nil and d.kind == dkResources:
        for k in countdown(d.resKinds.high, 0): result.add (id, d.resKinds[k].name)
  m.addKinds(NoModule)
  var others: seq[ModuleId]
  for id, other in real:
    if other.id != m.id: others.add id
  others.sort(cmpByName)
  for id in others: real[id].addKinds(id)

proc slabsOf(m: Module, real: ModuleMap, reportedOnly: bool):
    seq[tuple[origin: ModuleId, name: string]] =
  ## Every slab the program declares, with the module declaring it, NoModule
  ## for the entry module's own, which Odin and D qualify by (R11).
  for d in m.decls:
    if d != nil and d.kind == dkSlab and not (reportedOnly and d.slabLeaksOk):
      result.add (NoModule, d.name)
  var imported: seq[tuple[origin: ModuleId, name: string]]
  for id, other in real:
    if other.id == m.id: continue
    for d in other.decls:
      if d != nil and d.kind == dkSlab and not (reportedOnly and d.slabLeaksOk):
        imported.add (id, d.name)
  # by module name, as the strings sorted before: the table's order is its hashing's
  imported.sort(proc (a, b: tuple[origin: ModuleId, name: string]): int =
    result = cmpByName(a.origin, b.origin)
    if result == 0: result = cmp(a.name, b.name))
  result.add imported

proc reportedSlabs*(m: Module, real: ModuleMap):
    seq[tuple[origin: ModuleId, name: string]] =
  ## The slabs whose unfreed cells the exit reports (slab proposal Q3): every
  ## one the program declares, as emitted, but those marked `[leaks: ok]`.
  ## The entry points call `tuckSlabReport` on each, after main and whatever
  ## runs after it, before the process exits.
  slabsOf(m, real, reportedOnly = true)

proc allSlabs*(m: Module, real: ModuleMap):
    seq[tuple[origin: ModuleId, name: string]] =
  ## Every slab, `[leaks: ok]` ones included: what the exit hands back under
  ## the tracker, since a slab lives until exit by design either way.
  slabsOf(m, real, reportedOnly = false)

proc acquireSite*(e: Expr, moduleName: string): string =
  ## Where an acquire happened, as the OPEN RESOURCES report prints it —
  ## `module:line`. Built by the compiler rather than written by the author: a
  ## site the author had to supply is a site that goes stale the first time a
  ## line moves.
  ##
  ## The MODULE comes from the codegen context, not from `span.file`: the
  ## parser sets `file: ""` on every span it makes (parser_base.getSpan), so
  ## the span alone can only answer "which line". All three backends carry a
  ## moduleName for error-code hashing, so all three can answer the other
  ## half the same way.
  (if moduleName.len > 0: moduleName else: "?") & ":" & $e.span.line

proc rtOnFinishProc*(f: ResourceOnFinish): string =
  ## The runtime proc a declared `on_finish` binds to, or "" for none.
  ##
  ## ONE mechanism: the declaration PICKS a callback rather than setting a flag
  ## the runtime then switches on, so `setResourceHooks` overriding it writes
  ## the same field and the two cannot disagree. Here rather than in a backend
  ## because the answer is backend-neutral — all three runtimes name these
  ## procs identically, which is what keeps them one vocabulary.
  case f
  of rfNone: ""
  of rfFlush: "tuckResFlush"
  of rfShutdown: "tuckResShutdown"

proc ensureId*(e: Expr) =
  ## Nodes minted after the parse boundary (checker-synthesized calls) have
  ## no id yet. Give them one on first use so nothing silently drops out of
  ## the semantic layer.
  if e != nil and not e.id.isSet: e.id = newNodeId()

proc grafted*(e: Expr): Expr =
  ## `e`, with an id on every node under it. For a subtree a pass builds and
  ## puts INTO the tree: `ensureId` numbers only the node it is given, so a
  ## built `E.Empty` got an id on the field and none on its receiver
  ## (pipeline.assertTreeIds("typecheck") found it).
  var stack = @[e]
  while stack.len > 0:
    let n = stack.pop()
    if n == nil: continue
    ensureId(n)
    for ch in n.children: stack.add ch
  e

proc carry[V](t: var Table[NodeId, V], src, dst: NodeId) {.inline.} =
  ## `dst` gets what `src` has in `t`, when it has anything.
  if src in t: t[dst] = t[src]

proc copyMeaning(r: Resolution, src, dst: NodeId) =
  ## Carry what a node MEANS to its copy: its type, what it resolved to, its
  ## call's argument mapping. Not `lastUses` — whether a read
  ## is the last one depends on the body it sits in, and a copy sits in a
  ## different one; left unstamped it is merely not moved, which is safe.
  r.calls.carry(src, dst)
  r.types.carry(src, dst)
  r.shortcuts.carry(src, dst)
  if src in r.asyncCalls: r.asyncCalls.incl dst
  r.slotCalls.carry(src, dst)
  r.declOf.carry(src, dst)
  r.argFields.carry(src, dst)
  r.callParams.carry(src, dst)
  r.optWraps.carry(src, dst)
  r.satStores.carry(src, dst)
  r.arithAs.carry(src, dst)
  r.slabDerefs.carry(src, dst)
  r.callTypeArgs.carry(src, dst)
  r.wraps.carry(src, dst)
  r.ifaceCalls.carry(src, dst)
  # Which variants a payload field is read in: a copy that lost it named the
  # field in the sum's FIRST variant that has one, so emptying a name moved
  # out of `Ready` wrote through `Hello` (A223).
  r.payloadOwners.carry(src, dst)
  r.variantsAt.carry(src, dst)
  # An actor field read stays one through a copy: `v with {a: 0}` in a
  # member fn copies `v` into every field it keeps, and the copies printed
  # as a bare `v` (A123).
  if src in r.ownerFields: r.ownerFields.incl dst

proc renumber(r: Resolution, orig, copy: Expr) =
  ## Walk an original and its deepCopy in step, giving each copied node a
  ## fresh id and the original's meaning.
  if orig == nil or copy == nil: return
  copy.id = newNodeId()
  if orig.id.isSet: r.copyMeaning(orig.id, copy.id)
  if orig.kind == exkChain:
    for i in 0 ..< orig.steps.len:
      copy.steps[i].id = newNodeId()
      if orig.steps[i].id.isSet:
        r.copyMeaning(orig.steps[i].id, copy.steps[i].id)
  var a, b: seq[Expr]
  for ch in orig.children: a.add ch
  for ch in copy.children: b.add ch
  doAssert a.len == b.len, "resolution: a deepCopy changed shape"
  for i in 0 ..< a.len: r.renumber(a[i], b[i])

proc freshCopy*(r: Resolution, e: Expr): Expr =
  ## A copy of `e` to put somewhere ELSE in the program: new ids, same
  ## meaning. A bare deepCopy keeps the ids, and one id on two nodes in two
  ## places lets a fact about one — a last use, a moved argument — land on
  ## the other (pipeline.assertTreeIds found the optimizer doing this).
  if e == nil: return nil
  result = deepCopy(e)
  r.renumber(e, result)

proc freshStep*(r: Resolution, s: ChainStep): ChainStep =
  ## The same, for a chain step, which carries an id of its own.
  result = ChainStep(span: s.span, id: newNodeId(),
                     target: r.freshCopy(s.target), arg: r.freshCopy(s.arg))
  if s.id.isSet: r.copyMeaning(s.id, result.id)

proc setCall*(r: Resolution, e: Expr, call: Expr) =
  ## Records `call` as what node `e` resolved to (a field read that is really
  ## a member call, a payload call's resolved form). Gives `e` an id if needed.
  if e == nil: return
  ensureId(e)
  r.calls[e.id] = call
  if call != nil: e.endsProgram = call.endsProgram

proc call*(r: Resolution, e: Expr): Expr =
  ## The resolved call for this node, or nil if it did not resolve to one.
  if e == nil or not e.id.isSet: return nil
  if r.calls.hasKey(e.id): r.calls[e.id] else: nil

proc hasCall*(r: Resolution, e: Expr): bool =
  ## Did the checker resolve `e` to a call? Cheaper than `call(e) != nil`.
  e != nil and e.id.isSet and r.calls.hasKey(e.id)

proc operandSlots(call: Expr): seq[ptr Expr] =
  ## The operands of a stamped element call, in order: the payload's fields as
  ## the checker built it, or its arguments once lowering spread them.
  if not call.argsExploded and call.args.len == 1 and call.args[0] != nil and
     call.args[0].kind == exkStruct:
    for f in call.args[0].fields.mitems: result.add addr f.value
  else:
    for a in call.args.mitems: result.add addr a

proc shareElementCall*(r: Resolution, e: Expr) =
  ## The call an `xs[i]` or `xs[i] = v` resolved to reads the NODES of `e`.
  ## It is the call every emitter prints and the tree every pass rewrites, so
  ## two sets of nodes meant that a copy written into the tree was never
  ## printed: `xs[i] = s` put `s`'s own storage in the Seq while `s` was still
  ## in use, and both freed it (A221).
  let call = r.call(e)
  if call == nil or call.kind != exkCall: return
  let target = if e.kind == exkBracketAssign: e.brTarget else: e
  var operands = @[target.brReceiver]
  operands.add target.brArgs
  if e.kind == exkBracketAssign: operands.add e.brValue
  let slots = operandSlots(call)
  doAssert slots.len == operands.len,
    "shareElementCall: an element call with " & $slots.len & " operands for " &
    $operands.len
  for i, s in slots: s[] = operands[i]

proc markAsync*(r: Resolution, e: Expr) =
  ## Flag a call site as async — its callee carries [io], so codegen emits the
  ## suspend/await transform (the effect marker IS the async annotation).
  if e == nil: return
  ensureId(e)
  r.asyncCalls.incl(e.id)

proc raisesDeferred*(r: Resolution, raised: string): bool =
  ## Does raising `Registry.Event` only QUEUE it? An event with a delivery
  ## kind (`[stream]`, `[signal]`, `[latest]`, ruled 2026-11-22) runs its
  ## handlers later on their own task, never at the raise, so the raise
  ## carries none of their effects: interrupt code raises exactly these.
  let dot = raised.rfind('.')
  if dot < 0: return false
  let reg = r.registryNames.getOrDefault(raised[0 ..< dot])
  if reg == nil: return false
  for v in reg.variants:
    if v.name == raised[dot + 1 .. ^1]: return v.delivery != edNone
  false

proc markSlotCall*(r: Resolution, e: Expr, effects: seq[EffectMarker]) =
  ## `e` calls through a slot whose type promises `effects`.
  if e == nil: return
  ensureId(e)
  r.slotCalls[e.id] = effects

proc isSlotCall*(r: Resolution, e: Expr): bool =
  e != nil and e.id.isSet and r.slotCalls.hasKey(e.id)

proc slotEffects*(r: Resolution, e: Expr): seq[EffectMarker] =
  ## What a call through a slot may do (empty unless `isSlotCall`).
  if e != nil and e.id.isSet: r.slotCalls.getOrDefault(e.id) else: @[]

proc isAsync*(r: Resolution, e: Expr): bool =
  ## Is `e` a call site of an `[io]` callee — one the task transform must
  ## suspend at?
  e != nil and e.id.isSet and e.id in r.asyncCalls

proc ifaceSpelling*(iface: string): string =
  ## An interface as the passes after the checker name it. One that
  ## type_identity qualified (`a::Shape`: two modules declare one) is renamed
  ## by the mangler, which runs before lowering and codegen read these marks;
  ## any other keeps the name it was written with. Recorded in that spelling,
  ## or lowering found no satisfier of `a::Shape` and dispatched to nothing.
  if iface.contains("::"): prefixed(iface, nkInterface) else: iface

proc markWrap*(r: Resolution, e: Expr, objName, iface: string) =
  ## Flag an expression as an interface wrap: a concrete object entering an
  ## interface slot. Codegen emits the tagged variant here rather than the bare
  ## value, copying the object in, and records the pair as demanded so the
  ## variant gets a branch for it.
  if e == nil: return
  ensureId(e)
  let spelled = ifaceSpelling(iface)
  r.wraps[e.id] = (objName: objName, iface: spelled)
  r.ifacePairs.incl((objName: objName, iface: spelled))

proc wrapOf*(r: Resolution, e: Expr): tuple[objName, iface: string] =
  ## The interface wrap recorded on `e` — which object enters which interface
  ## slot here — or two empty strings when `e` is not wrapped.
  if e == nil or not e.id.isSet: return (objName: "", iface: "")
  r.wraps.getOrDefault(e.id, (objName: "", iface: ""))

proc markIfaceCall*(r: Resolution, e: Expr, iface, member: string) =
  ## Flag `a.noise` as a call THROUGH an interface value: codegen switches on
  ## the value's tag rather than emitting a direct call, because which
  ## implementation runs is carried by the value, not known here.
  if e == nil: return
  ensureId(e)
  r.ifaceCalls[e.id] = (iface: ifaceSpelling(iface), member: member)

proc ifaceCallOf*(r: Resolution, e: Expr): tuple[iface, member: string] =
  ## The interface call recorded on `e` — the interface and the member called
  ## through it — or two empty strings when `e` is an ordinary access.
  if e == nil or not e.id.isSet: return (iface: "", member: "")
  r.ifaceCalls.getOrDefault(e.id, (iface: "", member: ""))

proc newResolution*(): Resolution =
  ## An empty semantic layer with every table initialised. Use
  ## `resetResolution` to clear the program-wide `semLayer`; this is for
  ## a layer of one's own.
  Resolution(calls: initTable[NodeId, Expr](),
             types: initTable[NodeId, Type](),
             shortcuts: initTable[NodeId, string](),
             asyncCalls: initHashSet[NodeId](),
             slotCalls: initTable[NodeId, seq[EffectMarker]](),
             decls: initTable[NodeId, Decl](),
             declOf: initTable[NodeId, NodeId](),
             argFields: initTable[NodeId, seq[string]](),
             callParams: initTable[NodeId, seq[string]](),
             optWraps: initTable[NodeId, Type](),
             variantsAt: initTable[NodeId, seq[string]](),
             payloadOwners: initTable[NodeId, seq[string]](),
             bindVariants: initTable[NodeId, Table[string, seq[string]]](),
             exitVariants: initTable[NodeId, seq[(int, Table[string, seq[string]])]](),
             satStores: initTable[NodeId, string](),
             arithAs: initTable[NodeId, ArithAs](),
             slabDerefs: initTable[NodeId, Decl](),
             callTypeArgs: initTable[NodeId, seq[Type]](),
             wraps: initTable[NodeId, tuple[objName, iface: string]](),
             ifacePairs: initHashSet[tuple[objName, iface: string]](),
             ifaceCalls: initTable[NodeId, tuple[iface, member: string]](),
             lastUses: initHashSet[NodeId](),
             ssaGraphs: initTable[(NodeId, SsaStage), CachedSsa](),
             ownerFields: initHashSet[NodeId]())

# The program-wide semantic layer. The compiler processes one program per
# run, so a single instance is the honest model; passing it through every
# signature in checker, lowering and both backends would be pure ceremony
# (~105 call sites across 6 files).
#
# OWNERSHIP. typecheckProgram owns the lifecycle: it calls resetResolution()
# first thing, so every entry here belongs to the program currently being
# checked. Nothing else may reset it — tuck.nim's checkOrDie carries a comment
# about this because the effect pass must run AFTER typecheckProgram or its
# async call-site marks are wiped before codegen reads them.
#
# SINGLE-WRITER, in two senses:
#
#   1. In PHASE. The checker writes; lowering and both backends only read.
#      mangleProgram is the one exception, and it runs whole-program BEFORE the
#      per-backend deepCopies precisely because this is shared — renaming per
#      copy would leave the other backend looking up names that no longer
#      exist (tuck.nim).
#   2. In THREAD. One thread, which holds because tuck is built --threads:off
#      (tuck.nim pickFastCC). Parallel module checking would need this sharded
#      per module and merged at the join, or guarded. The tables are keyed by
#      NodeId, which is minted from another single-writer global — see
#      ast.globalNodeCounter, which breaks first and breaks silently.
#
# Cleared at the start of each check so repeated in-process runs (the test
# suites) never see a previous program's entries.
var semLayer* = newResolution()

proc resetResolution*() =
  ## Called by typecheckProgram, which owns this layer's lifecycle. A field
  ## added to Resolution is initialised in ONE place now — the two copies of
  ## this literal had to be kept in step by hand.
  ##
  ## The five whole-program name tables are the one exception: resolve_refs.
  ## resolveDeclRefs populates them ONCE, before typecheckProgram runs (so
  ## the exkVar-rewriting pass it does has something to rewrite AGAINST),
  ## and typecheck-time consumers (registryEventOwner) need them to survive
  ## THIS reset to still be there. Carried across rather than rebuilt here,
  ## because rebuilding would need the whole loaded program again, which
  ## this proc does not have — resolveDeclRefs already did that scan once.
  let actorNames = semLayer.actorNames
  let registerNames = semLayer.registerNames
  let bufferNames = semLayer.bufferNames
  let registryNames = semLayer.registryNames
  let poolNames = semLayer.poolNames
  let slabNames = semLayer.slabNames
  let arenaNames = semLayer.arenaNames
  let mixinNames = semLayer.mixinNames
  let handleTypes = semLayer.handleTypes
  let constNames = semLayer.constNames
  let ambiguousConsts = semLayer.ambiguousConsts
  let groupRequirements = semLayer.groupRequirements
  let constsByModule = semLayer.constsByModule
  let handlerSites = semLayer.handlerSites
  let handlerDecls = semLayer.handlerDecls
  let handlerModule = semLayer.handlerModule
  semLayer = newResolution()
  semLayer.handlerSites = handlerSites
  semLayer.handlerDecls = handlerDecls
  semLayer.handlerModule = handlerModule
  semLayer.actorNames = actorNames
  semLayer.registerNames = registerNames
  semLayer.bufferNames = bufferNames
  semLayer.registryNames = registryNames
  semLayer.poolNames = poolNames
  semLayer.slabNames = slabNames
  semLayer.arenaNames = arenaNames
  semLayer.mixinNames = mixinNames
  semLayer.handleTypes = handleTypes
  semLayer.constNames = constNames
  semLayer.ambiguousConsts = ambiguousConsts
  semLayer.groupRequirements = groupRequirements
  semLayer.constsByModule = constsByModule

proc placeArenaSlabs*(m: var Module) =
  ## Each slab the checker made for an arena (one per element type its
  ## `new`s and references name), into the arena's module just after the
  ## arena, in name order — so mangling, ownership and every emitter find it
  ## as they find a declared slab. Called once the program is checked; a
  ## slab already placed (the checker may run again) is not placed twice.
  var made: seq[Decl]
  for _, d in semLayer.slabNames:
    if d.slabArena != "": made.add d
  made.sort(proc (a, b: Decl): int = cmp(a.name, b.name))
  var decls: seq[Decl]
  for d in m.decls:
    if d != nil and d.kind == dkSlab and d.slabArena != "": continue
    decls.add d
    if d == nil or d.kind != dkArena: continue
    for s in made:
      if s.slabArena == d.name: decls.add s
  m.decls = decls
  declsChanged()

proc arenaRefName*(arena: string): string =
  ## The reference type an arena's `new` hands out: `<Arena>Ref[T]`, applied
  ## to the element type (`FrameRef[Header]`).
  arena & "Ref"

proc arenaOfRefType*(t: Type): Decl =
  ## The arena whose reference type `t` is (`FrameRef[Header]` -> Frame), or
  ## nil. Named as written, like a slab's: the checker synthesises it.
  if t == nil or t.kind != tkApp or t.base == nil or t.base.kind != tkNamed or
     t.args.len != 1 or not t.base.name.endsWith("Ref"):
    return nil
  semLayer.arenaNames.getOrDefault(t.base.name[0 ..< t.base.name.len - 3], nil)

proc elemName(t: Type): string =
  ## A type's written shape, for naming the slab that holds it.
  if t == nil: return "T"
  case t.kind
  of tkNamed: t.name
  of tkApp:
    var parts = @[elemName(t.base)]
    for a in t.args: parts.add elemName(a)
    parts.join("_")
  of tkTuple, tkFunc, tkRecord, tkSum, tkUnion, tkEffect, tkRename:
    "T" & $t.kind

proc arenaSlabName*(arena: string, elem: Type): string =
  ## The slab an arena keeps for one element type: `Frame_Header`,
  ## `Frame_Array_128_u8`. Each run of characters that cannot be in an
  ## identifier is one `_`, never two and never last — Nim forbids both.
  result = arena
  for c in "_" & elemName(elem):
    if c.isAlphaNumeric: result.add c
    elif result[^1] != '_': result.add '_'
  result.removeSuffix('_')

proc slabOfRefType*(name: string): Decl =
  ## The slab whose reference type is `name` (`NodesRef` -> Nodes), or nil.
  ## Keyed by the name as WRITTEN: the checker synthesises the reference
  ## type, so mangling never renames it. Whole-program, so an imported slab's
  ## references map the same way on every backend.
  if name.len > 3 and name.endsWith("Ref"):
    result = semLayer.slabNames.getOrDefault(name[0 ..< name.len - 3], nil)

var cloneReach*: Table[string, HashSet[string]]
  ## Caller module -> the `owner::name` fns its clones call that the caller
  ## itself cannot name: a library's private helper, or a fn of the library's
  ## own import. A clone's body was written and checked in the LIBRARY'S
  ## scope, so it may call them (audit M14); the caller's own code may not.
  ## The checker adds exactly these to the caller's scope. Program-wide,
  ## kept across expansion rounds; reset by typecheckExpanding.

proc cloneReached*(key: string): bool =
  ## Does some clone call `owner::name` across a module boundary? Such a fn is
  ## EMITTED exported, whatever its module's `public:` says: the clone sits in
  ## the caller's module and calls it there. Its Tuck visibility is unchanged.
  for _, keys in cloneReach:
    if key in keys: return true
  false

proc poolOfHandleType*(name: string): Decl =
  ## The pool whose handle type is `name` (`ReadingsHandle` -> Readings), or
  ## nil. Keyed by the name as WRITTEN, whole-program, like slabOfRefType: a
  ## handle type is the checker's, every backend prints the runtime's one
  ## `PoolHandle` for it. Only D's mapper asked, so a handle type the user
  ## WROTE (a param, a field) reached Nim and Odin undeclared (audit C10).
  if name.len > 6 and name.endsWith("Handle"):
    result = semLayer.poolNames.getOrDefault(name[0 ..< name.len - 6], nil)

proc setStepCall*(r: Resolution, s: ChainStep, call: Expr) =
  ## Records the call a chain step resolved to, keyed by the step's own id.
  ## A step without an id cannot carry one and is skipped.
  if s.id.isSet: r.calls[s.id] = call

proc stepCall*(r: Resolution, s: ChainStep): Expr =
  ## The call a chain step resolved to, or nil. Shared by every backend, so a
  ## pass must copy it (`freshCopy`) before putting it into a tree.
  if not s.id.isSet: return nil
  if r.calls.hasKey(s.id): r.calls[s.id] else: nil

# --- types and shortcut sites ----------------------------------------------

proc setType*(r: Resolution, e: Expr, t: Type) =
  ## Records `t` as the checked type of `e`, giving `e` an id if it has none.
  if e == nil: return
  ensureId(e)
  r.types[e.id] = t
  if t != nil: r.unlinked.add t

proc typed*(r: Resolution, e: Expr, t: Type): Expr =
  ## `e`, with an id and its type recorded — how a pass that builds nodes
  ## after checking makes them readable to everything after it (an emitter
  ## asks the table what a node is, and a node built late has nothing there
  ## unless it is put there).
  r.setType(e, t)
  e

proc takeUnlinked*(r: Resolution): seq[Type] =
  ## Every type recorded for an expression since the last call: those of the
  ## module just checked, whose names it is the one to know. Asked for all of
  ## them after every module, a program of many modules cost their number
  ## squared.
  result = move r.unlinked

proc typeFor*(r: Resolution, e: Expr): Type =
  ## The checker's type for this node, or nil if it was never typed.
  if e == nil or not e.id.isSet: return nil
  if r.types.hasKey(e.id): r.types[e.id] else: nil

# --- name resolution ---------------------------------------------------------

proc ensureDeclId(d: Decl) =
  ## Every declaration has an id by the time anything resolves to it:
  ## `assignIds` numbers the parsed ones, and `injectImportedTypes` numbers
  ## the copies it makes (pipeline.assertTreeIds checks both, after load).
  ##
  ## An ASSERTION, not a repair. The three calls below used to RETURN
  ## SILENTLY on a declaration without an id, so every reference to an
  ## imported type resolved by name and then recorded nothing (#21) — the
  ## checker "found" `Milliseconds`, and lowering had no edge to follow.
  doAssert d == nil or d.id.isSet,
    "resolution: declaration '" & d.name & "' has no id — a pass minted it " &
    "without one (#21)"

proc indexDecl*(r: Resolution, d: Decl) =
  ## Register a declaration so references can point at it.
  if d == nil: return
  ensureDeclId(d)
  r.decls[d.id] = d

proc resolveTo*(r: Resolution, e: Expr, d: Decl) =
  ## Record that this expression refers to that declaration. Called where the
  ## checker already resolved the name, so the answer costs nothing to keep.
  if e == nil or d == nil: return
  ensureDeclId(d)
  ensureId(e)
  r.decls[d.id] = d
  r.declOf[e.id] = d.id

proc programFn*(r: Resolution, key: string): Decl =
  ## A fn of the whole program by its call key (`ast_ops.callKey`): a Tuck fn
  ## with a body, under `name` unless two modules declare it, or always under
  ## `mod::name`; else an extern, by its bare name. nil when nothing matches.
  if key.len == 0: return nil
  if key notin r.ambiguousFns:
    result = r.fnBodies.getOrDefault(key)
    if result != nil: return
  result = r.externs.getOrDefault(key)
  if result != nil: return
  let bare = if "::" in key: key.rsplit("::", 1)[1] else: key
  result = r.externs.getOrDefault(bare)

proc memberKey(home, owner, member: string): string =
  home & "::" & owner & "." & member

proc recordMemberBody*(r: Resolution, home, owner: string, member: Decl) =
  ## File a member of object `owner` that module `home` declares.
  r.memberBodies[memberKey(home, owner, member.name)] = member

proc memberBody*(r: Resolution, home, owner, member: string): Decl =
  ## The member as its own module declares it, or nil.
  r.memberBodies.getOrDefault(memberKey(home, owner, member))

proc declFor*(r: Resolution, e: Expr): Decl =
  ## The declaration this expression refers to, or nil if the checker never
  ## resolved it (sketch code, a local, a builtin).
  if e == nil or not e.id.isSet: return nil
  if not r.declOf.hasKey(e.id): return nil
  r.decls.getOrDefault(r.declOf[e.id], nil)

proc resolveTypeTo*(r: Resolution, t: Type, d: Decl) =
  ## Record that this type reference names that declaration. A tkNamed carries
  ## a name because that is what the user wrote; this is what it MEANS.
  if t == nil or d == nil: return
  ensureDeclId(d)
  if not t.id.isSet: t.id = newNodeId()
  r.decls[d.id] = d
  r.declOf[t.id] = d.id

proc declForType*(r: Resolution, t: Type): Decl =
  ## The declaration a named type refers to, or nil if never resolved.
  if t == nil or not t.id.isSet: return nil
  if not r.declOf.hasKey(t.id): return nil
  r.decls.getOrDefault(r.declOf[t.id], nil)

proc setArgFields*(r: Resolution, e: Expr, fields: seq[string]) =
  ## Which payload field feeds each param, in param order.
  if e == nil: return
  ensureId(e)
  r.argFields[e.id] = fields

proc markSlabDeref*(r: Resolution, e: Expr, slab: Decl) =
  ## `e` (`r.data`) reads or writes a field of the cell a reference names.
  if e == nil: return
  ensureId(e)
  r.slabDerefs[e.id] = slab

proc slabDerefOf*(r: Resolution, e: Expr): Decl =
  ## The slab whose cell the field access `e` goes through, or nil.
  if e == nil or not e.id.isSet: return nil
  r.slabDerefs.getOrDefault(e.id, nil)

proc notePayloadOwners*(r: Resolution, e: Expr, owners: seq[string]) =
  ## The access `e` finds its field in one of `owners` (see payloadOwners). A
  ## body read more than once (a loop, a `defer:`) keeps every owner seen.
  ensureId(e)
  let known = r.payloadOwners.getOrDefault(e.id)
  r.payloadOwners[e.id] = known & owners.filterIt(it notin known)

proc payloadOwnersOf*(r: Resolution, e: Expr): seq[string] =
  ## The variants `e`'s field can be found in, or empty when none is recorded.
  if e == nil or not e.id.isSet: return
  r.payloadOwners.getOrDefault(e.id)

proc markOptWrap*(r: Resolution, e: Expr, place: Type) =
  ## `e`, a plain `T`, goes into the `?T` place `place` (see optWraps).
  if e == nil: return
  ensureId(e)
  r.optWraps[e.id] = place

proc markArith*(r: Resolution, e: Expr, how: ArithAs) =
  ## `e` is arithmetic a pass built, or proved something about.
  ensureId(e)
  r.arithAs[e.id] = how

proc arithMark*(r: Resolution, e: Expr): ArithAs =
  if e == nil or not e.id.isSet: aaPolicy
  else: r.arithAs.getOrDefault(e.id, aaPolicy)

proc markSatStore*(r: Resolution, e: Expr, base: string) =
  ## `e`, a `+ - *` chain, is stored into a `[saturating]` type over `base`.
  assert e != nil and e.kind == exkBinary, "a saturating store marks a chain"
  ensureId(e)
  r.satStores[e.id] = base

proc satStoreBase*(r: Resolution, e: Expr): string =
  ## The base integer `e` is clamped to as a saturating store, or "".
  if e == nil or not e.id.isSet: return ""
  r.satStores.getOrDefault(e.id, "")

proc optWrapOf*(r: Resolution, e: Expr): Type =
  ## The `?T` place `e` was accepted into as a plain `T`, or nil.
  if e == nil or not e.id.isSet: return nil
  r.optWraps.getOrDefault(e.id, nil)

proc argFieldsFor*(r: Resolution, e: Expr): seq[string] =
  ## Empty when the checker recorded no mapping — callers fall back to
  ## matching by param name.
  if e == nil or not e.id.isSet: return @[]
  r.argFields.getOrDefault(e.id, @[])

proc setCallParams*(r: Resolution, e: Expr, params: seq[string]) =
  ## The callee's parameter names, in declaration order.
  if e == nil: return
  ensureId(e)
  r.callParams[e.id] = params

proc knownCallParams*(r: Resolution, e: Expr): Option[seq[string]] =
  ## The callee's params as the checker recorded them, or none when it
  ## recorded nothing. NOT `callParamsFor`'s empty list, which cannot tell a
  ## callee that takes no params from one the checker never resolved.
  if e == nil or not e.id.isSet or e.id notin r.callParams:
    return none(seq[string])
  some(r.callParams[e.id])

proc callParamsFor*(r: Resolution, e: Expr): seq[string] =
  ## Empty when the callee was never resolved, or is not one whose payload
  ## may be exploded (a member fn, a task) — callers leave the call alone.
  if e == nil or not e.id.isSet: return @[]
  r.callParams.getOrDefault(e.id, @[])

proc setCallTypeArgs*(r: Resolution, e: Expr, args: seq[Type]) =
  ## The callee's type arguments, in its own generic-parameter order.
  if e == nil or args.len == 0: return
  ensureId(e)
  r.callTypeArgs[e.id] = args

proc callTypeArgsFor*(r: Resolution, e: Expr): seq[Type] =
  ## Empty when the call needs no explicit type arguments — which is the
  ## common case, since a type param mentioned by a parameter is inferred by
  ## every backend's own host language.
  if e == nil or not e.id.isSet: return @[]
  r.callTypeArgs.getOrDefault(e.id, @[])

proc setShortcut*(r: Resolution, e: Expr, site: string) =
  ## Marks statement `e` as one whose dropped `!T` the errors policy routes to
  ## the global handler, naming the call `site` for the report.
  if e == nil: return
  ensureId(e)
  r.shortcuts[e.id] = site

proc shortcut*(r: Resolution, e: Expr): string =
  ## Non-empty when the errors policy routes this statement's dropped !T
  ## to the global handler.
  if e == nil or not e.id.isSet: return ""
  r.shortcuts.getOrDefault(e.id, "")

proc markLastUse*(r: Resolution, e: Expr) =
  ## Record that `e` is the final read of its binding.
  if e == nil: return
  ensureId(e)
  r.lastUses.incl(e.id)

proc markOwnerField*(r: Resolution, e: Expr) =
  ## Records that the bare name `e` is the owner's field (read as
  ## `self.<name>`), not a param or local shadowing it.
  ensureId(e)
  r.ownerFields.incl(e.id)

proc isOwnerField*(r: Resolution, e: Expr): bool =
  ## Is this bare name the enclosing owner's field (see `ownerFields`)?
  e != nil and e.kind == exkVar and e.id in r.ownerFields

proc markLastUseId*(r: Resolution, id: NodeId) =
  ## The same, for a caller holding the node's id rather than the node.
  r.lastUses.incl(id)

proc isLastUse*(r: Resolution, e: Expr): bool =
  ## Was `e` proved to be a binding's final read? False for anything the
  ## analysis did not reach, which is the safe answer: an unproved use is
  ## copied exactly as it always was.
  e != nil and e.id in r.lastUses

proc memberProcName*(objName, memberName: string): string =
  ## An object member emits QUALIFIED: `B.noise` -> `tuckˑobjectˑBˑnoise`,
  ## where objName is already mangled; name_prefix.joinedName says why the
  ## join is not `_`. The declaration and every call to it take this name
  ## from here (ast_query.memberCalleeOf), so the two cannot drift.
  ##
  ## One rule for all three backends, which is what keeps the member and the
  ## free fn of the same name from ever competing. Odin and D needed it
  ## because neither overloads — two `noise :: proc` at package level is a
  ## redeclaration. Nim did NOT need it, and so emitted a bare `noise`; that
  ## bare name then collided with a top-level `noise` at MANGLING time and
  ## silently called the wrong one (issue #50). Nim now qualifies too: the
  ## collision cannot arise rather than being resolved by a precedence rule.
  joinedName(objName, memberName)

proc escapeStringLit*(v: string): string =
  ## A Tuck string literal, spelled for a target language.
  ##
  ## The lexer DECODES escapes, so `v` holds real characters — a literal
  ## newline, a literal quote. Emitting it raw produced source the host could
  ## not parse (an embedded `"` closed the literal early) or silently
  ## reinterpreted. Escaping here is what makes the three backends agree.
  ##
  ## Lives in resolution.nim because it is the one module the checker and all
  ## three backends already import; Nim, Odin and D accept this same spelling,
  ## so there is nothing per-backend to say.
  ##
  ## `\x00` rather than `\0` for NUL: Nim reads `\0` in a string as an octal
  ## escape it does not define, and the explicit hex form is accepted by all
  ## three.
  result = newStringOfCap(v.len)
  for c in v:
    case c
    of '\\': result.add("\\\\")
    of '"': result.add("\\\"")
    of '\n': result.add("\\n")
    of '\t': result.add("\\t")
    of '\r': result.add("\\r")
    of '\0': result.add("\\x00")
    else: result.add(c)


proc actorMemberOf*(res: Resolution, e: Expr): (string, string) =
  ## The (actor, member) a call to an actor member `fn` names, as written, or
  ## ("", "") for any other call.
  if e != nil and res.actorMemberCalls.hasKey(e.id): res.actorMemberCalls[e.id]
  else: ("", "")

iterator printed*(e: Expr, res: Resolution): Expr =
  ## Every node under `e`, and under the calls printed in a node's place.
  var stack = @[e]
  while stack.len > 0:
    let n = stack.pop()
    if n == nil: continue
    yield n
    for c in n.children: stack.add c
    if n.kind != exkCall and res.hasCall(n): stack.add res.call(n)
