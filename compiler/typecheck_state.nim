# compiler/typecheck_state.nim
#
# The type checker's shared state: the TypeChecker object plus the scope stack
# and the small operations that read/resolve it (bind/lookup, alias resolution,
# field lists). The synthesis, flow, and validation modules all operate on a
# `var TypeChecker` threaded through their signatures, so this type and its core
# operations live here for them to import.
import resolution, state_trace
import ast, lowering, tables, sets, strutils, sequtils
import ast_query
import typecheck_util

type
  LoopLeaves* = object
    ## The variant sets a loop body is left with early (spec 4.4b): a `break`
    ## joins what follows the loop, a `continue` the top of the next pass.
    breaks*, continues*: seq[Table[string, seq[string]]]

  Binding* = tuple[typ: Type, isVar: bool, isParam: bool, narrowed: bool,
                   used: bool, errSeen: bool, span: Span, site: Expr]
    ## One name in scope: its type, what may be done with it, whether it has
    ## been read, and where it was introduced.
    ##
    ## `isVar` is write permission; `isParam` says the name is a FUNCTION
    ## PARAMETER, which is a third thing rather than a flavour of the first.
    ##
    ## `narrowed` is "this result has been guarded, so `.value` is readable"
    ## (spec §4.8). It lives on the BINDING, not in a name-keyed set beside
    ## the scope stack, because an inner `let r` is a different result that
    ## nothing has guarded — keyed by name alone it inherited the outer `r`'s
    ## narrowing and read `.value` off an unhandled wrapper.
    ##
    ## A parameter is an immutable binding of a VALUE (spec §7.1): the callee
    ## may read it and may copy it, but may never write through it to the
    ## caller's record. That is not the same rejection as `..` on a `let`, and
    ## it does not have the same fix, so failIfMutatingLet needs to tell them
    ## apart to say anything useful.
    ##
    ## `self` in an object member and an actor's own fields stay `isVar: true`
    ## and `isParam: false` — they mutate state the callee OWNS, which is the
    ## stated exception (§5.1), not a caller's value.
  FnSig* = tuple[params: seq[Param], ret: Type, generics: seq[string],
                 effects: seq[EffectMarker], resources: seq[string],
                 errTypes: seq[string]]
    ## The in-memory twin of ast.nim's SigInfo: what the checker needs to know
    ## about a fn it is calling, whether that fn was read from source or restored
    ## from the cached index. Keep the two in step — a field here that SigInfo
    ## lacks cannot survive to disk, and the check quietly weakens for imports.
    ##
    ## `resources` rides beside `effects` for the reason SigInfo's own comment
    ## gives: anything a CALLER must know to check a call correctly belongs in
    ## the signature, and a resource kind is exactly that (§7.4 — a fn calling
    ## an acquirer declares the kind itself). Left out, an imported acquirer
    ## would look non-acquiring across a module boundary, which is the bug
    ## effects themselves had before they were carried here.
    ##
    ## `errTypes` (`[error: FsError]`) likewise: `match r.err` on an imported
    ## fallible fn names its arms from them, so without them every arm read as
    ## a binding and printed as a default (R11, A30).
  StateMoves* = seq[tuple[place: string, states: seq[string]]]
    ## The states that places are left in by an assignment (spec 4.4b).
  TypeChecker* = object
    ## The checker's state for one module: the signature and type tables it
    ## checks against, the scope stack, and the per-fn context (generics, return
    ## type, narrowing) of the body being checked.
    narrowedPaths*: HashSet[string]  # guarded field paths (`r.fault`); a name's own flag is on its Binding
    module*: Module
    fnSigs*: Table[string, seq[FnSig]]
      ## Name -> every signature declared under it, not one. Two objects may
      ## each declare a `hash` member, and a flat name->sig table let the
      ## second overwrite the first, so `b.hash` on a Blob was checked
      ## against Commit's signature and rejected — the receiver's own type
      ## never got a say. The list keeps them all; `sigOf` picks when the
      ## receiver is known and otherwise answers exactly as the flat table
      ## did (the last one registered), which is what keeps every call site
      ## that cannot know a receiver behaving as before.
    typeDecls*: Table[string, Type]
    typeGenerics*: Table[string, seq[string]]  # generic type decls: Box -> @["T"]
    fnSigGenerics*: Table[string, seq[string]] # generic fnsig decls: Mapper -> @["T", "U"]
      ## Kept SEPARATE from `fnSigs[name].generics` (always left empty for a
      ## fnsig entry) rather than reusing it: that field feeds the ordinary
      ## payload-inference machinery (checkPayloadCall/substituteParams) any
      ## direct call by name would go through, and a fnsig's generics are
      ## resolved a different way — directly from a SLOT's own declared type
      ## args (`Mapper[int, str]`), never inferred from a call's arguments.
    currentGenerics*: HashSet[string]          # type params of the fn body being checked
    currentBounds*: Table[string, seq[Type]]
                           ## while checking a generic body: type param -> the
                           ## groups bounding it. A call to a requirement's
                           ## name on a value of that param is typed from the
                           ## GROUP, so the body is checked once against the
                           ## contract instead of resolving to whichever
                           ## concrete fn happens to share the name.
    scopes*: seq[Table[string, Binding]]
    currentRet*: Type
    currentFn*: string
    currentActor*: string
      ## The actor whose handlers and member fns are being checked, or "".
    armVariants*: Table[string, seq[string]]
      ## Inside a match arm, the variant its subject var holds, for reading a
      ## payload field — for every sum, tracked (`transitions:`) or not. A
      ## reassignment in the arm changes it (audit O7).
    ownFields*: seq[string]
      ## The fields of the actor or object whose code is being checked, bound
      ## bare in its scope. A write through `self` or a call of its own member
      ## may change any of them, so a guard on one ends there (audit T3).
    actorMemberOwner*: Table[string, seq[string]]
      ## A `fn` declared in an actor -> the actors declaring one of that name
      ## (A24). Callable only from the actor's own code: anywhere else it
      ## would run on the caller's thread, against the actor's state. EVERY
      ## owner, not one: it held the last actor to declare the name, so two
      ## actors each with a `bump` left the first unable to call its own, and
      ## an imported actor's `size` refused a call of the importer's own
      ## top-level `size` (audit M16, C12).
    actorHandlerOwner*: Table[string, seq[string]]
      ## An `on` handler -> its actors. A message: sent, never called.
    pendingFns*: Table[string, Span]
    implementedFns*: HashSet[string]
    errPolicy*: string            # strict (default) | continue | exit
    policyFrom*: string
      ## Who set errPolicy when it is not this module's own: the application
      ## a partial library follows ("" when the module's own block applies).
      ## Named in the strict refusal, so the reader sees the level came from
      ## the importing program, not from the library.
    wrapperFieldRead*: bool
    ownerFieldScope*: int
      ## 1 + the index in `scopes` where the enclosing owner bound its fields
      ## bare (an object's members, an actor's handlers, a type's invariants);
      ## 0 outside one. A name found THERE, and not in a scope inside it, is
      ## the owner's field (`resolvesToOwnerField`).
      ## Set while synthesizing the RECEIVER of `.ok`/`.value`, so a bare read
      ## of a binding can be told from one — see markErrSeen.
    unhandledSites*: seq[string]  # strict: error list; continue/exit: SHORTCUTS
    bodyBlock*: Expr              # current fn's outermost block: its last stmt
                                  # is the implicit return, not a discard
    transitionCtx*: bool          # constructing THROUGH transitionTo: sealed
                                  # non-initial variants are legal there
    transitionSite*: NodeId       # the ONE construction a tracked assignment's
                                  # transition produces (`s = Sess.Busy {..}`).
                                  # Was a flag over the whole right-hand side,
                                  # so `s = {o: Other.End {..}} f` built any
                                  # sealed variant inside it (audit T8b/c).
    negatedLit*: bool         # the literal being typed is the operand of a unary minus
    expectedType*: Type       # the type context expects the expression
    composing*: bool          # synthesizing the operand of a `+ Type` composition
                                  # currently being synthesized to have (nil
                                  # otherwise) — the checker's one expected-
                                  # type channel, fed from a match arm's
                                  # subject, an assignment's target, a `check`
                                  # call's own `expected`, or (via
                                  # fieldTypeHints below) a construction/call
                                  # payload's declared field type. Consulted
                                  # only by synthBareVariant: a bare variant
                                  # used as a VALUE (not a pattern), when two
                                  # sums have one of its name, has nowhere
                                  # else to learn its type from.
    fieldTypeHints*: Table[string, Type]  # field name -> declared type, for
                                  # the struct literal synthStruct is
                                  # CURRENTLY walking, set by asNamedCallee
                                  # from the constructed type's own fields
                                  # before descending (empty otherwise).
                                  # `{state: Green} Light` needs this the
                                  # same way `state = Green` needs
                                  # expectedType — Green has no name
                                  # to look up unless something ambient
                                  # says which field it is filling.
    distinctNames*: HashSet[string]   # distinct types: nominal, never widened
    fnSigNames*: HashSet[string]      # `fnsig NAME` — named function-signature types
    fnDecls*: Table[string, seq[Decl]]
      ## The DECLARATIONS behind each fnSigs entry, so a resolved call can be
      ## recorded as an edge to one (resolution.resolveTo). A LIST for the
      ## same reason fnSigs is: an object member and a top-level fn may share
      ## a name, and keeping one evicted the other — the uninit-field analysis
      ## then scanned the WRONG body and rejected correct code ("'peek' reads
      ## field 'b'" when the top-level `peek` reads only `a`).
    recvImported*: bool   # the field access being typed reads an imported type (#197)
    typeDeclsByName*: Table[string, Decl]  # same, for type declarations: lets a
                                      # tkNamed reference be resolved to the
                                      # decl it names instead of carrying only
                                      # the name into later passes
    ifaceDecls*: Table[string, Decl]  # `interface NAME` (spec §5.2). Kept apart
                                      # from typeDeclsByName because an
                                      # interface is NOT a type: it has no size
                                      # and nothing is ever an instance of one.
    bareOwnerOf*: Table[string, string]
                                      ## imported name -> the module it came
                                      ## from, so a bound can be resolved in
                                      ## the namespace of the module that
                                      ## declares the bounded fn
    ambiguousImports*: Table[string, seq[string]]
                                      ## A name exported by more than one
                                      ## import. It is reachable only as
                                      ## `mod::name`; writing it bare is the
                                      ## error, and it is reported where it is
                                      ## written rather than at the import.
    groupBoundsOf*: Table[string, seq[seq[Type]]]
                                      ## fn name -> its generic params' group
                                      ## bounds, parallel to the signature's
                                      ## `generics`. Kept beside fnSigs rather
                                      ## than read off the declaration because
                                      ## a call to a generic fn in ANOTHER
                                      ## module has no declaration here — and
                                      ## that is the call a stdlib is made of.
    groupDecls*: Table[string, Decl]  # `group NAME` (spec §5.5). Separate
                                      # from ifaceDecls even though both hold
                                      # a body-less requirement list: a group
                                      # is looked up when a generic type
                                      # parameter is bound (`[T: Sortable]`),
                                      # never when an object declares
                                      # `satisfies` — different callers, at a
                                      # different pipeline stage, and mixing
                                      # the two tables would let a `satisfies
                                      # SomeGroup` or a `[T: SomeInterface]`
                                      # silently resolve instead of failing
                                      # with a message naming the mistake.
    objDecls*: Table[string, Decl]    # `object NAME` — to answer "does this
                                      # object declare `satisfies I`" at a call
                                      # site without rescanning the decl list
    taskNames*: HashSet[string]       # `task` decls. A bare task call is a
                                      # fire-and-forget SPAWN (spec §9.2) —
                                      # binding it is what awaits a result —
                                      # so dropping its value is the point,
                                      # not an oversight to report.
    topLevelFns*: HashSet[string]     # plain top-level `fn` decls: the only
                                      # callees lowering explodes payloads for
                                      # (tasks and member fns are the backends')
    importedSigs*: Table[string, seq[FnSig]]
      ## What this module's imports export, as seeded into `fnSigs`, kept
      ## apart: a call NAMING a fn reaches the module's own, then an import's,
      ## and only then anything else filed under the name (audit M6).
    objectMemberFns*: HashSet[string]
      ## Fn names declared INSIDE a `type` or `object` body. Distinct from
      ## "not top-level": a mixin/extern/pending member is collected with
      ## top = false too, but it becomes a free fn in every backend, so it is
      ## not one of these. Used to tell a group's legal provider (a free fn)
      ## from an object's own member, which belongs to the interface/satisfies
      ## mechanism instead.
    topLevelFnDecl*: Table[string, Decl]
      ## The top-level decl ITSELF for each name in topLevelFns. Needed
      ## because that set holds NAMES: when an object member and a top-level
      ## fn share one, `d.name in topLevelFns` is true of both decls and
      ## cannot tell them apart. Same shape of mistake as the name-keyed
      ## narrowing noted below.
    knownModules*: HashSet[string]    # imported modules + qualified-pending prefixes
    currentErrTypes*: seq[string]     # [error: A | B] of the fn being checked
    # Narrowing (`if r.ok:`) used to live here as a HashSet[string] keyed by
    # bare name. It moved ONTO Binding, because two bindings can share a name:
    # an inner `let r` inherited the outer's narrowing and read `.value` off an
    # unhandled wrapper. See Binding.narrowed and setNarrowed/isNarrowed.
    varErrTypes*: Table[string, seq[string]]  # result vars -> the declared
                                      # [error: ...] enums of the fn that
                                      # produced them (match r.err typing)
    loopDepth*: int               # break/continue legality (innermost loop only)
    deferFrames*: seq[seq[Expr]]  # each open block's `defer:` bodies (A204):
                                  # their transitions happen when it ends
    loopDeferBase*: seq[int]      # deferFrames.len where each open loop began
    loopScopeBase*: seq[int]      # shadowedVariants.len there
    loopLeaves*: seq[LoopLeaves]  # the variant sets at its breaks/continues
    quietTransitions*: int        # > 0: a defer body checked where it is
                                  # written, for types only
    bodyGenerics*: Table[string, Type]  # the enclosing generic fn's `T` ->
                                      # `<typeparam:T>`: a stated local type
                                      # `let xs: Seq[T]` is read through it, as a
                                      # param's type is
    varVariants*: Table[string, seq[string]]  # spec 4.4b: per-var possible-
                                      # variant SET for transitions-declared
                                      # types (Type@Variant). Forked/unioned
                                      # at branches; reassignments checked
                                      # against the transition table.
    pinned*: tuple[place, state: string, ids: Identity]
                                      # while a move is checked, the ONE state
                                      # `place` is taken to be in: each state
                                      # it can hold is followed separately.
                                      # `ids`: its type's identity fields, to
                                      # tell a value that is another thing
    currentDecl*: Decl
      ## The fn whose body is being checked, for the edges that name one; nil in
      ## a task, an initialiser or a select arm.
    returnFlow*: Table[NodeId, seq[string]]
      ## The states each returned value was seen to have where it is returned,
      ## for `typecheck_stated`.
    returnBuilds*: HashSet[NodeId]
      ## The states a body builds to return them under a signature that states
      ## its result: moves, so a sealed one may be built (ruling S4).
    stateLinks*: Table[string, Table[string, seq[string]]]
      ## `let want = {c: c} step`: for each state of `c`, what `want` is, so
      ## `c = want` is checked as `c = {c: c} step` is. Filed under
      ## `linkKey(place, let)`, and good only while `varVariants` holds that
      ## key: it is a path below the place, so a write to the place drops it
      ## and a branch that wrote it drops it at the join.
    shadowedVariants*: seq[seq[tuple[name: string, prev: seq[string],
                                     had: bool]]]
      ## Undo log for varVariants, one frame per open scope. Because
      ## varVariants is name-keyed, an inner binding overwrites an outer one's
      ## entry; this remembers what was there so popScope can put it back.
      ## `had` distinguishes "the outer had no entry" from "the outer had an
      ## empty one" — deleting and restoring-empty are different states.
      ##
      ## WHY NOT ON `Binding`, where narrowing lives. Considered and rejected
      ## 2026-08-14. Narrowing is a bool with no join, so it moved cleanly.
      ## Variant state has a real one: the three join sites snapshot and
      ## restore the WHOLE table (`tc.varVariants = entryVariants`) and merge
      ## with mergeVariants, which is three readable lines. Per-binding state
      ## would turn each of those into a scope-stack walk — a bigger, subtler
      ## diff at exactly the places merge bugs live, to delete this log. The
      ## log is the cheaper correct answer; leave it.

proc addFnDecl*(tc: var TypeChecker, name: string, d: Decl) =
  ## Record one declaration under `name`, keeping any already there.
  if tc.fnDecls.hasKey(name): tc.fnDecls[name].add(d)
  else: tc.fnDecls[name] = @[d]

proc externFnNames*(tc: TypeChecker): HashSet[string] =
  ## Every extern fn the program declares, by the name the source uses.
  for name, ds in tc.fnDecls:
    for d in ds:
      if d != nil and d.kind == dkFn and d.isExtern: result.incl name

proc declOfFn*(tc: TypeChecker, name: string): Decl =
  ## The declaration for `name` when the caller has no way to choose — the
  ## last registered, matching what the flat table held. nil when unknown.
  if not tc.fnDecls.hasKey(name) or tc.fnDecls[name].len == 0: return nil
  tc.fnDecls[name][^1]

proc topLevelDeclOfFn*(tc: TypeChecker, name: string): Decl =
  ## The TOP-LEVEL fn named `name`, preferred over an object member of the
  ## same name. A call written `{r: x} peek` names the free fn; a member is
  ## reached through a receiver and is not what this call resolves to.
  ## Falls back to whatever is registered when there is no top-level one.
  if tc.topLevelFnDecl.hasKey(name): return tc.topLevelFnDecl[name]
  if not tc.fnDecls.hasKey(name): return nil
  tc.declOfFn(name)

proc addFnSig*(tc: var TypeChecker, name: string, sig: FnSig) =
  ## Register one signature under `name`, keeping any already there. A second
  ## `hash` does not evict the first — that eviction WAS the bug.
  if tc.fnSigs.hasKey(name): tc.fnSigs[name].add(sig)
  else: tc.fnSigs[name] = @[sig]

proc setFnSig*(tc: var TypeChecker, name: string, sig: FnSig) =
  ## Register `name` as having exactly this signature, discarding any others.
  ## For entries that genuinely have one meaning — a pool's generated
  ## `.acquire`/`.release`, a `fnsig` type — where a second registration is a
  ## re-registration rather than an overload.
  tc.fnSigs[name] = @[sig]

proc sigOf*(tc: TypeChecker, name: string): FnSig =
  ## The signature for `name` when the caller has no receiver to choose by.
  ## Answers with the LAST registered, which is exactly what the old flat
  ## table held after the same sequence of writes — so every site that cannot
  ## know a receiver keeps its current behaviour.
  tc.fnSigs[name][^1]

proc importedFnNamed*(tc: TypeChecker, name: string): bool =
  ## Does a call NAMING `name` reach an import's fn: an import exports one and
  ## this module declares no fn of the name itself (an object's member is not
  ## one: it is reached through a receiver)?
  tc.importedSigs.hasKey(name) and not tc.module.declaresFn(name)

proc fieldNamesOwnFn*(tc: TypeChecker, name: string): bool =
  ## Would a field of this name also name a plain fn of this module? That is
  ## the one clash its author can only mean by mistake. An import's fn is not
  ## theirs to rename, and an object's member needs its object: `x.name` reads
  ## the field where the type of `x` has one, else it calls (#370).
  tc.fnSigs.hasKey(name) and tc.module.declaresFn(name)

proc sigOfCallByName*(tc: TypeChecker, name: string): FnSig =
  ## The signature for a call that NAMES a fn (`{r: x} peek`) rather than
  ## reaching one through a receiver. Prefers the top-level fn, since that is
  ## what such a call resolves to — an object member sharing the name is
  ## reached only via a receiver, and picking it demanded a `self` the caller
  ## had no reason to pass. Derived from the decl itself rather than by index,
  ## so it cannot drift out of step with fnSigs' own ordering.
  # An import's fn, when this module declares none of the name itself. Every
  # other answer below is "whatever is filed under the name", and a local
  # object's member is filed after the imports: `{items: xs} count` then
  # demanded the `self: Pile` of an unrelated object (audit M6).
  if tc.importedFnNamed(name): return tc.importedSigs[name][^1]
  let d = tc.topLevelDeclOfFn(name)
  if d != nil and d.kind == dkFn:
    return (d.fnParams, d.fnReturnType, d.fnGenerics, d.fnEffects,
            d.fnResourceKinds, d.fnErrorTypes)
  tc.sigOf(name)

proc sigsOf*(tc: TypeChecker, name: string): seq[FnSig] =
  ## Every signature declared under `name`.
  if tc.fnSigs.hasKey(name): tc.fnSigs[name] else: @[]

proc pushScope*(tc: var TypeChecker) =
  ## Opens a scope for a block: a fresh binding table plus its own list of
  ## variants shadowed inside it.
  tc.scopes.add(initTable[string, Binding]())
  tc.shadowedVariants.add(@[])

proc dropPaths(tc: var TypeChecker, gone: proc (p: string): bool) =
  ## Forget what is known of every field path `gone` answers for: that it was
  ## guarded (`.ok`), and the variants it can hold (spec 4.4b).
  for p in toSeq(tc.narrowedPaths):
    if gone(p): tc.narrowedPaths.excl(p)
  for p in toSeq(tc.varVariants.keys):
    if '.' in p and gone(p): tc.varVariants.del(p)

proc forgetPaths*(tc: var TypeChecker, prefix: string) =
  ## Every path under `prefix` (`r` forgets `r.fault`, `r.a.b`): the value they
  ## were proved on is gone.
  tc.dropPaths(proc (p: string): bool = p.startsWith(prefix & "."))

proc forgetStates*(tc: var TypeChecker, prefix: string) =
  ## The states known of the paths under `prefix`, but not their `.ok` guards:
  ## a member ran, and `arm_subject` asks which fields it stores into.
  for p in toSeq(tc.varVariants.keys):
    if p.startsWith(prefix & "."): tc.varVariants.del(p)

proc popScope*(tc: var TypeChecker) =
  ## Dropping a scope undoes the variant state of everything it BOUND.
  ##
  ## varVariants is keyed by bare NAME, so an inner `var s` overwrites the
  ## outer `s`'s entry. Without this, the inner one's state outlived its scope
  ## and merged into the outer at the enclosing branch join — widening
  ## `{Running}` to `{Idle|Running}` and REJECTING a declared, legal edge.
  ##
  ## Only names this scope actually REBOUND are touched (bindName records
  ## them), so a scope that merely reads or reassigns an outer var leaves its
  ## state alone — which is what keeps branch merging working.
  if tc.scopes.len == 0: return
  # A path (`w.c`) proved on a binding of this scope says nothing about an
  # outer binding of the same name.
  for name in toSeq(tc.scopes.pop().keys): tc.forgetPaths(name)
  if tc.shadowedVariants.len > 0:
    for (name, prev, had) in tc.shadowedVariants.pop():
      if had: tc.varVariants[name] = prev
      else: tc.varVariants.del(name)


proc variantsOutside*(tc: TypeChecker, base: int): Table[string, seq[string]] =
  ## The variant sets as the scopes opened since `base` leave them: what
  ## `popScope` would restore, without closing any (a `break` jumps out of them
  ## all).
  result = tc.varVariants
  for i in countdown(tc.shadowedVariants.high, base):
    for (name, prev, had) in tc.shadowedVariants[i]:
      if had: result[name] = prev else: result.del(name)
      for p in toSeq(result.keys):
        if p.startsWith(name & "."): result.del(p)

proc forgetFieldPaths*(tc: var TypeChecker, field: string) =
  ## Every path through a field named `field`, on any root: a write through a
  ## shared cell may have reached it by another name.
  tc.dropPaths(proc (p: string): bool =
    p.endsWith("." & field) or ("." & field & ".") in p)

proc bindName*(tc: var TypeChecker, name: string, typ: Type, isVar: bool,
               isParam = false, span = Span(), site: Expr = nil) =
  ## A fresh binding is never narrowed: guarding is something that happens to
  ## a result AFTER it is bound, and a new binding of the same name is a
  ## different result.
  # Record what this name's variant state was before the binding shadowed it,
  # once per scope — the FIRST bind is the one that shadowed an outer entry.
  if tc.shadowedVariants.len > 0 and not tc.scopes[^1].hasKey(name):
    let had = tc.varVariants.hasKey(name)
    tc.shadowedVariants[^1].add((name,
                                 (if had: tc.varVariants[name] else: @[]), had))
  tc.varVariants.del(name)   # the caller says what the NEW binding can hold
  tc.scopes[^1][name] = (typ, isVar, isParam, false, false, false, span, site)
  tc.forgetPaths(name)

proc setNarrowed*(tc: var TypeChecker, name: string, on: bool) =
  ## Mark the INNERMOST binding of `name` as guarded, or unmark it. Walks the
  ## same way `lookup` does, so the binding that gets marked is the one a read
  ## would resolve to. A field path (`r.fault`) is kept in `narrowedPaths`;
  ## binding or assigning its root clears it (forgetPaths).
  if '.' in name:
    if on: tc.narrowedPaths.incl(name) else: tc.narrowedPaths.excl(name)
    return
  for i in countdown(tc.scopes.high, 0):
    if tc.scopes[i].hasKey(name):
      tc.scopes[i][name].narrowed = on
      return

proc markUsed*(tc: var TypeChecker, name: string) =
  ## This binding was READ. A wrapper that is never read is never handled —
  ## see `unhandledBindings`. Reading covers every legitimate answer: guarding
  ## it, passing it on, returning it, storing it. Only ignoring it entirely is
  ## left, which is what the rule is for.
  for i in countdown(tc.scopes.high, 0):
    if tc.scopes[i].hasKey(name):
      tc.scopes[i][name].used = true
      return

proc markErrSeen*(tc: var TypeChecker, name: string) =
  ## The ERROR dimension of this binding was answered — `.err` was read, or
  ## the whole value was passed on, returned or discarded. Distinct from
  ## `used`: on a `!?T`, `if r.ok:` answers PRESENCE and leaves the error
  ## question open, which is the one that must not vanish.
  for i in countdown(tc.scopes.high, 0):
    if tc.scopes[i].hasKey(name):
      tc.scopes[i][name].errSeen = true
      return

proc unansweredErrors*(tc: TypeChecker): seq[(string, Span, Expr)] =
  ## `!?T` bindings whose ERROR was never answered.
  ##
  ## Only `!?`. A plain `!T` is left alone deliberately: there `not r.ok` can
  ## only mean "it errored", so guarding IS seeing the error path, which is
  ## what spec 4.9 rules. A `?T` carries no error at all. `!?T` is the one
  ## type where the two questions come apart, and where `if r.ok:` answers
  ## the benign one while the dangerous one disappears.
  if tc.scopes.len == 0: return
  for name, b in tc.scopes[^1]:
    if b.isParam or b.errSeen or b.typ == nil: continue
    if isBangQuestion(b.typ): result.add((name, b.span, b.site))

proc unhandledBindings*(tc: TypeChecker): seq[(string, Span)] =
  ## Wrapper-typed bindings in the innermost scope that were never read.
  ##
  ## `let r = {n: 1} find` and then nothing: a `?T` DROPPED in statement
  ## position was already an error, and keeping it and ignoring it was not —
  ## which is the shape that forgets to check whether a pool handed out a
  ## slot, on the exhaustion path nobody tests.
  ##
  ## Params are exempt: a `?T` parameter the callee never reads is a value
  ## the CALLER chose to pass, and refusing it would break passing a payload
  ## straight through.
  if tc.scopes.len == 0: return
  for name, b in tc.scopes[^1]:
    if b.isParam or b.used or b.typ == nil: continue
    if isWrapper(b.typ): result.add((name, b.span))

proc isNarrowed*(tc: TypeChecker, name: string): bool =
  ## Has the innermost binding of `name` been guarded?
  if '.' in name: return name in tc.narrowedPaths
  for i in countdown(tc.scopes.high, 0):
    if tc.scopes[i].hasKey(name):
      return tc.scopes[i][name].narrowed
  false

proc filled*(t: Type, field: string): Type =
  ## `t` with the marker off `field`, or off every field when `field` is "".
  ## Exported for asWithCall, which fills holes the same way a write does.
  if t == nil or t.kind != tkRecord: return t
  var fs: seq[FieldDef]
  for f in t.fields:
    if field == "" or f.name == field:
      fs.add(FieldDef(name: f.name, typ: unwrapUninit(f.typ), span: f.span))
    else: fs.add(f)
  Type(span: t.span, kind: tkRecord, fields: fs, identity: t.identity)

proc clearUninit*(tc: var TypeChecker, name: string, field = "") =
  ## A write filled one of `name`'s holes — rebuild its type without the
  ## marker. An empty `field` clears every one, which no caller does today:
  ## a mutator clears the fields its body provably assigns, one call per
  ## field (see mutatorFillsFields).
  ##
  ## No-op unless the binding's type is a record, so every write path can call
  ## this without first asking whether the feature applies.
  for i in countdown(tc.scopes.high, 0):
    if tc.scopes[i].hasKey(name):
      tc.scopes[i][name].typ = filled(tc.scopes[i][name].typ, field)
      return

type HoleState* = Table[string, HashSet[string]]
  ## For each visible binding with any, the fields of its record that are still
  ## unsupplied.

proc boundInside(tc: TypeChecker, name: string, scope: int): bool =
  ## Does a scope inside `scope` bind `name` too?
  for i in scope + 1 .. tc.scopes.high:
    if tc.scopes[i].hasKey(name): return true

proc holeState*(tc: var TypeChecker): HoleState =
  ## Every visible binding's holes, innermost binding of each name.
  for i in countdown(tc.scopes.high, 0):
    for name, b in tc.scopes[i].mpairs:      # `pairs` copies every binding
      if b.typ == nil or b.typ.kind != tkRecord: continue
      var hs: HashSet[string]
      for f in b.typ.fields:
        if isUninit(f.typ): hs.incl f.name
      if hs.len > 0 and not tc.boundInside(name, i): result[name] = hs

proc unfilled*(t: Type, field: string): Type =
  ## `t` with `field` marked unsupplied again.
  if t == nil or t.kind != tkRecord: return t
  var fs: seq[FieldDef]
  for f in t.fields:
    if f.name == field: fs.add(FieldDef(name: f.name, typ: markUninit(f.typ, f.span), span: f.span))
    else: fs.add(f)
  Type(span: t.span, kind: tkRecord, fields: fs, identity: t.identity)

proc setBindingType*(tc: var TypeChecker, name: string, t: Type) =
  ## The innermost binding of `name` now holds a value of type `t`.
  for i in countdown(tc.scopes.high, 0):
    if tc.scopes[i].hasKey(name):
      tc.scopes[i][name].typ = t
      return

proc setHoles*(tc: var TypeChecker, name: string, holes: HashSet[string]) =
  ## `name` was given a whole new value: its holes are exactly that value's.
  for i in countdown(tc.scopes.high, 0):
    if tc.scopes[i].hasKey(name):
      var t = filled(tc.scopes[i][name].typ, "")
      for h in holes: t = unfilled(t, h)
      tc.scopes[i][name].typ = t
      return

proc joinHoles*(tc: var TypeChecker, paths: openArray[HoleState]) =
  ## After paths rejoin, a field is a hole if it is one on ANY path: filled in
  ## the then-branch of an `if` with no `else`, in one arm, or in a loop body
  ## that may not run, it may still be missing (audit T10).
  if paths.allIt(it.len == 0): return
  for i in countdown(tc.scopes.high, 0):
    for name, b in tc.scopes[i].mpairs:
      if b.typ == nil or b.typ.kind != tkRecord: continue
      for p in paths:
        for f in p.getOrDefault(name):
          var has = false
          for fd in b.typ.fields:
            if fd.name == f: has = not isUninit(fd.typ)
          if has: b.typ = unfilled(b.typ, f)

proc resolvesToOwnerField*(tc: TypeChecker, name: string): bool =
  ## Does a bare `name` read the enclosing owner's field? Only if the
  ## innermost scope holding it is the one the owner's fields were bound in:
  ## a param or a `let` of the same name, bound inside that, wins.
  if tc.ownerFieldScope == 0 or name == "self": return false
  for i in countdown(tc.scopes.high, 0):
    if tc.scopes[i].hasKey(name): return i == tc.ownerFieldScope - 1
  false

template withOwnerFields*(tc: var TypeChecker, body: untyped) =
  ## Run `body` with the innermost scope as the one holding the owner's
  ## fields, restoring the enclosing owner's (if any) afterwards.
  let savedOwner = tc.ownerFieldScope
  tc.ownerFieldScope = tc.scopes.len
  body
  tc.ownerFieldScope = savedOwner

proc lookup*(tc: TypeChecker, name: string): tuple[found: bool, b: Binding] =
  ## The innermost binding of `name`, searching scopes outward, and whether
  ## one was found.
  for i in countdown(tc.scopes.high, 0):
    if tc.scopes[i].hasKey(name):
      return (true, tc.scopes[i][name])
  return (false, (Type(nil), false, false, false, false, false, Span(), nil))

proc resolve*(tc: TypeChecker, t: Type, depth = 0): Type =
  ## Resolve a named type to its declared body, following alias chains one
  ## declaration per step. Gives up after 10 steps, so an alias cycle returns rather than recursing
  ## forever.
  if t == nil or depth > 10: return t
  if t.kind == tkNamed and tc.typeDecls.hasKey(t.name):
    return tc.resolve(tc.typeDecls[t.name], depth + 1)
  return t

proc appliedBody*(tc: TypeChecker, t: Type): Type =
  ## `t` resolved to its declared body, a generic type's with its arguments
  ## substituted: `Resource[int]` is the sum whose `Open` holds an `int`
  ## (#407). `resolve` leaves an application as it is.
  result = tc.resolve(t)
  if result == nil or result.kind != tkApp or result.base == nil or
     result.base.kind != tkNamed: return
  let gs = tc.typeGenerics.getOrDefault(result.base.name)
  if gs.len == 0 or gs.len != result.args.len or
     not tc.typeDecls.hasKey(result.base.name): return
  var b = initTable[string, Type]()
  for i, g in gs: b[g] = result.args[i]
  result = tc.resolve(substType(tc.typeDecls[result.base.name], b))

# Field list of a type, resolving named/union/rename via lowering's helper.
# `Box[int]` resolves through the generic decl with T substituted.
proc actorDeclOf(tc: TypeChecker, name: string): Decl =
  ## The actor declaration named `name`, if one is in scope. Actors are
  ## nominal like objects but are NOT in objDecls: that table also gates
  ## `{...} Name` construction and `satisfies` lookup, neither of which
  ## applies to a singleton actor — this stays a field-lookup-only path.
  tc.module.findDecl(dkActor, name)

proc fieldsOf*(tc: TypeChecker, t: Type): seq[FieldDef] =
  ## The fields a value of `t` has: an object's or actor's composed fields, a
  ## generic record's with its type arguments substituted, else whatever
  ## `getFieldsForType` resolves (records, unions, renames).
  if t == nil: return @[]
  if t.kind == tkNamed and tc.objDecls.hasKey(t.name):
    return composedFields(tc.module, tc.objDecls[t.name])
  if t.kind == tkNamed:
    let ad = tc.actorDeclOf(t.name)
    if ad != nil: return composedFields(tc.module, ad)
  if t.kind == tkApp and t.base != nil and t.base.kind == tkNamed and
     tc.typeGenerics.hasKey(t.base.name) and
     tc.typeGenerics[t.base.name].len == t.args.len:
    var b = initTable[string, Type]()
    let gs = tc.typeGenerics[t.base.name]
    for i in 0 ..< gs.len: b[gs[i]] = t.args[i]
    let body = tc.typeDecls[t.base.name]
    for f in getFieldsForType(semLayer, tc.module, body):
      result.add(FieldDef(name: f.name, typ: substType(f.typ, b), span: f.span))
    return
  getFieldsForType(semLayer, tc.module, t)
