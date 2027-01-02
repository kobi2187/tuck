# compiler/ast_ops.nim
#
# Operations over the AST types (ast.nim's type block itself cannot split
# further — Expr/Decl/Type/Pattern are mutually recursive `ref object`s,
# and Nim requires mutually-recursive types to live in one `type` section).
# Everything here — the children/childDecls/ownTypes/ownExprs iterators,
# assignIds/clearIds, effectName, enumDomain, writtenName — operates ON
# those types from outside, so it moves freely. Re-exported by ast.nim so
# existing `import ast` call sites see no difference.
import options, strutils, tables
import ast

func effectName*(e: EffectMarker): string =
  ## How a marker is SPELLED IN SOURCE — what the author writes in the
  ## bracket, and therefore the only spelling a diagnostic may print.
  ##
  ## Two call sites used to derive this mechanically from the enum name
  ## (`($e)[2..^1].toLowerAscii`, `($e).replace("em","").toLowerAscii`), which
  ## silently drops the underscore: `[may_block]` was reported as
  ## `[mayblock]`, a word that appears nowhere in the language, so a reader
  ## could not search for it. `no_alloc` and `irq_safe` had it too.
  ##
  ## Spelled out rather than derived: the case is exhaustive, so a new marker
  ## fails to compile here until someone states its source spelling — which is
  ## the whole reason a mechanical derivation was the wrong tool.
  case e
  of emIo: "io"
  of emNoAlloc: "no_alloc"
  of emIrqSafe: "irq_safe"
  of emUnsafe: "unsafe"
  of emMayBlock: "may_block"
  of emNoRecursion: "no_recursion"
  of emPriority: "priority"
  of emPure: "pure"
  of emIoNet: "io: net"
  of emIoFs: "io: fs"
  of emIoClock: "io: clock"
  of emIoConsole: "io: console"
  of emIoSys: "io: sys"
  of emIrq: "irq"

type MarkerFamily* = enum
  ## How a marker PROPAGATES. The effect pass used to treat every marker as an
  ## obligation passed UP (a callee's markers must be in its caller's), which is
  ## right for `io` and backwards for `irq_safe`: a plain fn may call a
  ## restricted one, and a restricted fn may call only restricted ones.
  mfCapability   ## doing it is something a caller must admit to: callee's ⊆ caller's
  mfRestriction  ## a promise about everything below: if the caller has it, so must every callee
  mfAttribute    ## configuration (`stack`, `priority`, ...): no propagation either way

func familyOf*(e: EffectMarker): MarkerFamily =
  ## The family of a marker. Exhaustive on purpose: a new marker cannot compile
  ## until it is filed, so it can never be silently inert (issue #64).
  case e
  of emIo, emMayBlock, emIoNet, emIoFs, emIoClock, emIoConsole, emIoSys:
    mfCapability
  of emNoAlloc, emIrqSafe, emPure: mfRestriction
  of emUnsafe, emNoRecursion, emPriority, emIrq: mfAttribute

const IoKinds* = {emIoNet, emIoFs, emIoClock, emIoConsole, emIoSys}
  ## The kinds `[io: kind]` can name. Closed on purpose (ruled 2026-10-15): a
  ## typo is a parse error, not a new kind. Adding one is one enum entry here
  ## and one spelling in `ioKindMarker`.

func ioKindMarker*(kind: string, marker: var EffectMarker): bool =
  ## `[io: net]` -> emIoNet; false for a name that is not a kind.
  case kind
  of "net": marker = emIoNet
  of "fs": marker = emIoFs
  of "clock": marker = emIoClock
  of "console": marker = emIoConsole
  of "sys": marker = emIoSys
  else: return false
  true

func hasIo*(effects: openArray[EffectMarker]): bool =
  ## Does the set perform I/O of any kind: bare `io` or a named one.
  for e in effects:
    if e == emIo or e in IoKinds: return true

func admits*(budget: openArray[EffectMarker], e: EffectMarker): bool =
  ## May a fn whose bracket is `budget` perform `e`? A bare `[io]` admits every
  ## kind; a named kind admits only itself, and does NOT admit bare `[io]`
  ## (the callee may do any kind).
  for b in budget:
    if b == e or (b == emIo and e in IoKinds): return true

func effectFitProblem*(have, allowed: openArray[EffectMarker]): string =
  ## Can something doing `have` stand where `allowed` is the contract? A
  ## CAPABILITY is a permission, used at most as granted; a RESTRICTION is a
  ## promise, which must be made. "" when it fits, else what breaks it. The
  ## one rule for an interface member against its contract and a fn against
  ## the `fnsig` slot it is stored in (audit E1, E3a).
  for e in have:
    if familyOf(e) == mfCapability and not admits(allowed, e):
      return "does [" & effectName(e) & "], which the contract does not permit"
  for e in allowed:
    if familyOf(e) == mfRestriction and e notin have:
      return "is not [" & effectName(e) & "], which the contract promises"
  ""

func jointContract*(each: openArray[seq[EffectMarker]]): seq[EffectMarker] =
  ## What one call that runs SEVERAL bodies may do: every capability any of
  ## them uses, and only the restrictions all of them make. A registry raise
  ## runs each handler of its event (audit E5).
  for i, effs in each:
    for e in effs:
      if familyOf(e) == mfCapability and e notin result: result.add e
  if each.len > 0:
    for e in each[0]:
      if familyOf(e) != mfRestriction: continue
      var everyOne = true
      for effs in each:
        if e notin effs: everyOne = false
      if everyOne: result.add e

func excludes*(e: EffectMarker): set[EffectMarker] =
  ## Markers that cannot be declared TOGETHER with `e`: an interrupt context
  ## cannot do I/O or block, and a pure fn does neither.
  case e
  of emIrqSafe: {emIo, emMayBlock} + IoKinds
  of emPure: {emIo, emMayBlock} + IoKinds
  of emIrq: {emIo, emMayBlock} + IoKinds
  of emIo, emNoAlloc, emUnsafe, emMayBlock, emNoRecursion, emPriority,
     emIoNet, emIoFs, emIoClock, emIoConsole, emIoSys: {}

func requires*(e: EffectMarker): set[EffectMarker] =
  ## Markers `e` implies and so must also be WRITTEN (declared, not inferred): an
  ## interrupt cannot take the allocator's lock, so `irq_safe` needs `no_alloc`.
  case e
  of emIrqSafe: {emNoAlloc}
  of emIrq: {emIrqSafe, emNoAlloc}
  of emIo, emNoAlloc, emUnsafe, emMayBlock, emNoRecursion, emPriority, emPure,
     emIoNet, emIoFs, emIoClock, emIoConsole, emIoSys: {}

proc enumDomain*(m: Module, t: Type): seq[string] =
  ## Values of an enumerable decision-table column: bool, or the variants of a
  ## sum type declared in the module, whether or not they carry data: a column
  ## tests WHICH variant a value is, never what it carries. Empty result = not
  ## enumerable (open domain).
  if t == nil: return @[]
  if t.kind == tkNamed:
    if t.name == "bool": return @["false", "true"]
    for d in m.decls:
      if d.kind == dkType and d.name == t.name and d.typeBody != nil and
         d.typeBody.kind == tkSum:
        var vals: seq[string]
        for v in d.typeBody.variants: vals.add(v.name)
        return vals
  return @[]

# --- SourceName: the name the user wrote -----------------------------------

proc callKey*(callee: Expr): string =
  ## The ONE spelling every pass uses to name what a call reaches: `name` for
  ## a bare callee, `mod::name` for a qualified one, "" for anything else (a
  ## fn value, a field). Each pass used to read `callee.name` off an `exkVar`
  ## and skip the rest, so a qualified call (`lib::f`) was invisible to the
  ## ownership rules (A100) and to the effect check (A101) alike.
  if callee == nil: return ""
  case callee.kind
  of exkVar: callee.name
  of exkQualified:
    if callee.modulePath.len > 0: callee.modulePath[^1] & "::" & callee.qualName
    else: callee.qualName
  else: ""

proc writtenName*(e: Expr): string =
  ## What the user wrote for this expression's name. Use it for anything the
  ## user sees or that must be stable across backends — never for an emitted
  ## identifier, which has to stay mangled. Only exkVar carries a name.
  if e == nil or e.kind != exkVar: return ""
  if e.sourceName.isSome: e.sourceName.get else: e.name

proc writtenName*(d: Decl): string =
  ## What the user wrote for this declaration's name. See the Expr overload.
  if d == nil: return ""
  if d.sourceName.isSome: d.sourceName.get else: d.name

# --- NodeId: identity for the semantic layer -------------------------------
# `==`/hash/`$` stay in ast.nim, next to NodeId's own declaration.

proc isSet*(a: NodeId): bool =
  ## Has this node been given an id? Zero is the "never assigned" sentinel,
  ## so a freshly built or `clearIds`-ed node reads false.
  uint32(a) != 0'u32

iterator children*(t: Type): Type =
  ## Every type one level down. The Type half of `children(Expr)`, and it
  ## exists for the same reason: this walk was hand-rolled in eight files, and
  ## the copies had already diverged — mangleType ended in `else: discard`
  ## while resolveTypeRefs listed tkEffect explicitly. Latent rather than live,
  ## since nothing constructs a tkEffect today, but that is exactly the kind of
  ## drift a shared iterator makes impossible.
  ##
  ## Exhaustive on purpose: a new TypeKind must be listed here or this stops
  ## compiling.
  ##
  ## Field and variant NAMES are not yielded — they are not types. A caller
  ## that needs them (codegen emitting a record) walks `fields` itself; this
  ## iterator answers "what types does this type refer to".
  if t != nil:
    case t.kind
    of tkNamed: discard
    of tkApp:
      yield t.base
      for a in t.args: yield a
    of tkTuple:
      for e in t.elems: yield e
    of tkFunc:
      for p in t.params: yield p
      yield t.result
    of tkRecord:
      for f in t.fields: yield f.typ
    of tkSum:
      for v in t.variants:
        for f in v.fields: yield f.typ
    of tkUnion:
      for mem in t.members: yield mem
    of tkEffect: yield t.inner
    of tkRename: yield t.underlying

proc typeOfTypeExpr*(e: Expr): Type =
  ## A type written in EXPRESSION position, as a type. `Box[int]` parses as an
  ## exkBracket over names — ast.nim says the RECEIVER decides whether that is
  ## an index or a type application — so the argument side arrives as Exprs and
  ## an instantiation has to be read back out of them.
  ##
  ## Shared rather than private to the parser: the parser reads it off a send's
  ## receiver, and generic_actors reads it off a field access, and the two must
  ## produce the same type for the same source or one instantiation would
  ## expand into two actors.
  if e == nil: return nil
  case e.kind
  of exkVar: Type(span: e.span, kind: tkNamed, name: e.name)
  of exkLit: Type(span: e.span, kind: tkNamed, name: e.litValue)
  of exkBracket:
    var args: seq[Type]
    for a in e.brArgs: args.add(typeOfTypeExpr(a))
    Type(span: e.span, kind: tkApp, base: typeOfTypeExpr(e.brReceiver),
         args: args)
  else: nil

proc exportedAsTemplate*(m: Module, name: string): bool =
  ## Does this module export `name` as a GENERIC template — `public: Box[T]`?
  ##
  ## Such a declaration outlives generic_actors on purpose: the exporting
  ## module need not instantiate its own actor, and an importer instantiates at
  ## its own call site. Both the pass (deciding what to keep) and the checker
  ## (deciding whether a surviving type parameter is an error) ask this, so it
  ## is one query rather than two that could disagree.
  for d in m.decls:
    if d == nil or d.kind != dkPublic: continue
    for br in d.publicInsts:
      if br != nil and br.kind == exkBracket and br.brReceiver != nil and
         br.brReceiver.kind == exkVar and br.brReceiver.name == name:
        return true
  false

proc typeSuffix*(t: Type): string =
  ## The name part one instantiation argument contributes: `int` -> "int",
  ## `Seq[int]` -> "Seq_int". Flat and deterministic, so the same instantiation
  ## written in two places reaches the same expanded name.
  if t == nil: return "unknown"
  case t.kind
  of tkNamed: t.name
  of tkApp:
    var parts = @[typeSuffix(t.base)]
    for a in t.args: parts.add(typeSuffix(a))
    parts.join("_")
  else: "t"

proc instName*(base: string, args: seq[Type]): string =
  ## An instantiated actor's expanded name: `Box` + `[int]` is `Box_int`, a
  ## plain identifier from here on — mangling, codegen and the three backends
  ## never learn it came from a generic.
  ##
  ## Shared, and it has to be: the PARSER writes this name into a `public:`
  ## export list while generic_actors writes it onto the expanded declaration,
  ## and two copies that drifted would export a name nothing declares.
  result = base
  for a in args: result.add("_" & typeSuffix(a))

iterator childSlots*(e: Expr): var Expr =
  ## Every sub-expression, one level down, as a SLOT a pass may replace
  ## (`resolve_refs` swaps a bare name for a reference). `children` is the
  ## read-only view of this same list, so the two cannot drift: resolve_refs
  ## once kept a hand-written copy of it, one arm per kind.
  ##
  ## The case is exhaustive on purpose: a new ExprKind must be listed here or
  ## the compiler refuses, which is what stops a walk from silently missing a
  ## node and reporting a clean result over a subtree it never looked at.
  ##
  ## No `skip: set[ExprKind]` parameter, deliberately. It would be two lines,
  ## but every caller today wants the whole tree, and every bug this iterator
  ## replaced came from a walk that CHOSE which kinds to visit
  ## (raisedEventsIn, scanReturns, mentionsName, synthesizeExpr — four silent
  ## gaps, all the same shape). A skip set hands that choice back.
  ##
  ## The two callers that really do treat a kind differently — mangleExpr's
  ## scoping arms, lowerExpr's bracket nodes — do not merely skip it, they do
  ## something ELSE with it, which is an explicit `case` arm before the walk
  ## and not something a skip set could express. Add the parameter when a
  ## caller wants plain omission and can be named in this comment.
  if e != nil:
    case e.kind
    of exkLit, exkVar, exkQualified, exkImport, exkBreak, exkContinue,
       exkActorRef, exkRegisterRef, exkBufferRef, exkRegistryRef, exkPoolRef, exkMixinRef,
       exkSlabRef, exkArenaRef:
      discard
    of exkField:
      yield e.receiver
      yield e.dotArg
    of exkStruct:
      for f in e.fields.mitems: yield f.value
    of exkList:
      for it in e.items.mitems: yield it
    of exkFill:
      yield e.fillValue
      yield e.fillCount
    of exkBracket:
      yield e.brReceiver
      for a in e.brArgs.mitems: yield a
    of exkBracketAssign:
      yield e.brTarget
      yield e.brValue
    of exkCall:
      yield e.callee
      for a in e.args.mitems: yield a
    of exkCombinator:
      yield e.combRecv
      yield e.combArg
    of exkChain:
      yield e.base
      for s in e.steps.mitems:
        yield s.target
        yield s.arg
    of exkBinary:
      yield e.left
      yield e.right
    of exkUnary: yield e.operand
    of exkCast: yield e.castOperand
    of exkBlock:
      for s in e.stmts.mitems: yield s
    of exkIf:
      yield e.cond
      yield e.thenBranch
      yield e.elseBranch
    of exkMatch:
      yield e.subject
      for arm in e.arms.mitems:
        yield arm.body
    of exkFor:
      yield e.iterable
      yield e.body
    of exkWhile:
      yield e.whileCond
      yield e.whileBody
    of exkAssign:
      yield e.target
      yield e.assignVal
    of exkReturn: yield e.returnVal
    of exkRaise: yield e.raiseVal
    of exkDiscard: yield e.discardVal
    of exkTripleDot, exkEnter, exkStateIs, exkHandover, exkShareRef, exkRestart: discard
    of exkSend: yield e.sendPayload
    of exkSelect:
      for arm in e.selArms.mitems:
        yield arm.arg
        yield arm.body
    of exkCritical: yield e.criticalBody
    of exkDefer: yield e.deferBody
    of exkAcquire:
      yield e.acquireRef
      yield e.acquireCloser
    of exkFinish:
      yield e.finishHandle
    of exkHandleOpen: yield e.openHandle
    of exkOrdinal: yield e.ordinalOf
    of exkValidate: yield e.validated
    of exkIfaceCall:
      yield e.dispatchRecv
      for arm in e.dispatchArms.mitems: yield arm.call
    of exkIfaceIs, exkIfacePayload: yield e.tagSubject
    of exkLatestIs: yield e.latestReg
    of exkResConn: yield e.connHandle
    of exkIs: yield e.isOf
    of exkWrapOk, exkAbsent: yield e.optValue
    of exkPoolOp:
      yield e.poolRef
      yield e.poolHandle
      yield e.poolValue
    of exkSlabOp:
      yield e.slabRef
      yield e.slabArg
      yield e.slabValue
    of exkSlabCell:
      yield e.cellSlab
      yield e.cellRef
    of exkArenaReset: yield e.arenaRef
    of exkAppend:
      # The value is built first, THEN the target grows: a read of the target
      # inside the value (`xs += Many {items: xs}`) is not its last read.
      yield e.appendValue
      yield e.appendTarget
    of exkCopy: yield e.copied
    of exkDrop: yield e.dropped
    of exkReset: yield e.resetPlace
    of exkProbe: yield e.probeValue
    of exkEmpty: discard

proc poolOperands*(e: Expr): seq[Expr] =
  ## A pool op's operands in call order — the handle, then the value — for
  ## whatever prints one. The pool itself comes first in every call and is
  ## not among them.
  for o in [e.poolHandle, e.poolValue]:
    if o != nil: result.add o

iterator children*(e: Expr): Expr =
  ## Every sub-expression, one level down — the read-only view of
  ## `childSlots`, for the walks that only VISIT. May yield nil.
  for c in e.childSlots: yield c

iterator childDecls*(d: Decl): Decl =
  ## Every declaration nested one level inside `d`, whichever field holds it.
  ##
  ## The Decl half of `children(Expr)`, and it exists for the same reason: the
  ## traversal is boilerplate, and assignIds/clearIds hand-rolled it twice —
  ## identical arms differing only in the action. A walk that lists kinds by
  ## hand is a walk that can silently miss one.
  ##
  ## Exhaustive on purpose. A new DeclKind must be listed here or this stops
  ## compiling, which is the whole guarantee.
  ##
  ## NOT the same as ast_query.members: that one is the API for "what is
  ## declared inside this thing" and deliberately excludes a `when` block's
  ## body (resolved away before checking) and a select arm's. This one is the
  ## TRAVERSAL — everything an id-assigning or id-clearing walk must reach.
  if d != nil:
    case d.kind
    of dkType:
      for m in d.typeMembers: yield m
    of dkObject:
      for m in d.objMembers: yield m
    of dkMixin, dkExtern, dkPending:
      for m in d.mixinMembers: yield m
    of dkWhen:
      for m in d.whenDecls: yield m
    of dkInterface:
      for m in d.ifaceMembers: yield m
    of dkGroup:
      for m in d.groupMembers: yield m
    of dkPublic: discard   # a list of NAMES, not declarations
    of dkActor:
      for h in d.handlers: yield h
    of dkErrors:
      # The `on unhandled` handler is a real dkFn with params and a body, and
      # it is the ONLY nested Decl that is not in a `seq`. It sat in the
      # discard arm below, so nothing built on this iterator reached it:
      # mangle left every call in the handler body naming the unmangled
      # symbol, and assignIds gave its nodes no ids at all. The exhaustive
      # `case` did not catch that — the kind WAS listed, it just yielded
      # nothing.
      yield d.errHandler
    of dkFn, dkTask, dkConst, dkExpr, dkStaticAssert, dkSelect, dkRegistry,
       dkPool, dkSlab, dkArena, dkRegister, dkBuffer, dkBind, dkDevice, dkSystem, dkFulfils, dkImport, dkFnSig, dkSatisfies, dkResources:
      discard

iterator writtenTypes*(e: Expr): Type =
  ## The types an expression node SPELLS: a `let x: T` annotation, a `~T`/`^T`
  ## cast target, the instantiation of an actor `send`. `ownTypes` covers a
  ## declaration's signature; these live in bodies, and a body type nobody
  ## resolved reaches the checker without its declaration edge (audit Y17:
  ## `let xs: Seq[P] = [{x: 1}]` crashed lowering).
  if e != nil:
    case e.kind
    of exkCast: yield e.castType
    of exkAssign:
      if e.isDecl: yield e.declType
    of exkSend:
      for t in e.sendActorArgs: yield t
    else: discard

iterator ownTypes*(d: Decl): Type =
  ## Every type this declaration mentions DIRECTLY — its fields' types, its
  ## params and return, a pool's element type. Not its members' (walk
  ## childDecls for those) and not the types nested inside these (walk
  ## children(Type)).
  ##
  ## The third of the four iterators that together cover a Decl:
  ## childDecls / ownExprs / ownTypes, plus children(Type) beneath. Written
  ## once because resolveDeclTypeRefs and mangleDeclTypes were the same list
  ## of field accesses with a different action.
  if d != nil:
    case d.kind
    of dkFn:
      for p in d.fnParams: yield p.typ
      yield d.fnReturnType
    of dkTask:
      for p in d.fnParams: yield p.typ
      yield d.fnReturnType
    of dkFnSig:
      for p in d.sigParams: yield p.typ
      yield d.sigReturn
    of dkType: yield d.typeBody
    of dkObject:
      for f in d.objFields: yield f.typ
    of dkActor:
      for f in d.actorFields: yield f.typ
    of dkPool: yield d.poolElem
    of dkSlab: yield d.slabElem
    of dkRegistry:
      for v in d.variants:
        for f in v.fields: yield f.typ
    # A stated type (`const p: P = ...`). Missing it here left the type
    # unmangled, and D, which prints it, named an undeclared `P` (#126).
    of dkConst:
      if d.constType != nil: yield d.constType
    # Nothing to yield. dkRegister's fields are `bit N` ranges, never a
    # user-named type; dkExpr/dkStaticAssert carry expressions whose
    # types the expression walk reaches; dkErrors a policy name; dkImport a
    # module path; dkSelect arm bodies; dkSatisfies interface NAMES, resolved
    # by conformance. dkMixin/dkExtern/dkPending/dkInterface/dkWhen hold only
    # members — childDecls reaches those. dkArena names no type: its slabs,
    # one per element type, are dkSlabs of their own.
    of dkArena, dkRegister, dkBuffer, dkBind, dkDevice, dkSystem, dkFulfils, dkExpr, dkStaticAssert, dkErrors, dkImport,
       dkSelect, dkSatisfies, dkMixin, dkExtern, dkPending, dkInterface,
       dkGroup, dkWhen, dkPublic:
      discard
    of dkResources:
      for k in d.resKinds:
        if k.elem != nil: yield k.elem

iterator ownExprSlots*(d: Decl): var Expr =
  ## Every expression this declaration owns directly — its body, initializer or
  ## arm bodies — as a SLOT, so a pass may replace what is there (a bare name
  ## resolved to a reference, a body wrapped in a block). `ownExprs` is the
  ## read-only view of the same list, so the two cannot disagree. Paired with
  ## `childDecls`, these reach everything under a Decl.
  ##
  ## dkSelect is here rather than in childDecls because a select arm holds an
  ## Expr body, not a nested declaration.
  if d != nil:
    case d.kind
    of dkFn: yield d.fnBody
    of dkTask: yield d.fnBody
    of dkConst: yield d.constVal
    of dkExpr: yield d.expr
    of dkStaticAssert: yield d.assertExpr
    of dkSelect:
      # Both halves — `children(Expr)` yields arm.arg for the exkSelect twin
      # and this must not diverge from it. Today the Decl-form parser
      # (parser_decl_kinds.parseSelectArm) never fills `arg`, so this is
      # latent rather than live; it costs one line to keep the two walks
      # saying the same thing.
      for arm in d.selectArms.mitems:
        yield arm.arg
        yield arm.body
    of dkActor:
      # A field's initialiser: what the singleton starts with (#87).
      for f in d.actorFields.mitems:
        if f.default != nil: yield f.default
    of dkType, dkObject, dkMixin, dkExtern, dkPending, dkWhen, dkInterface,
       dkGroup, dkRegistry, dkPool, dkSlab, dkArena, dkRegister, dkBuffer, dkBind, dkDevice, dkSystem, dkFulfils, dkErrors, dkImport,
       dkFnSig, dkSatisfies, dkPublic, dkResources:
      discard

iterator ownExprs*(d: Decl): Expr =
  ## The read-only view of `ownExprSlots`. May yield nil (an interface
  ## member has no body).
  for e in d.ownExprSlots: yield e

# --- walking a whole module ------------------------------------------------
#
# ONE WALK. Passes used to spell "every body" as `allFns` + `decls(dkTask)` +
# `decls(dkExpr)`, ten times over, and that set reaches neither a const's
# value, a static assert, an `on select` arm, an actor field's initialiser,
# nor a member nested two deep — each a place where a construct a pass lowers
# could sit unlowered. #87 had to add its initialisers to three passes by
# hand. These reach everything `childDecls` and `ownExprSlots` do, which is
# what the id walk (`fillIds`) has always used.

iterator allUnder*(top: Decl): Decl =
  ## `top`, then every declaration in it, at any depth, in source order.
  var stack = @[top]
  while stack.len > 0:
    let d = stack.pop()
    if d == nil: continue
    yield d
    var kids: seq[Decl]
    for c in d.childDecls: kids.add c
    for i in countdown(kids.high, 0): stack.add kids[i]

iterator allDecls*(m: Module): Decl =
  ## Every declaration in the module, at any depth, in SOURCE order: a
  ## declaration, then what it contains. Order matters — passes that number
  ## what they mint (a chain's temp, a hoisted `str`) must number the same
  ## way every run.
  for top in m.decls:
    for d in top.allUnder: yield d

iterator bodySlots*(m: Module): var Expr =
  ## Every expression any declaration owns, as a replaceable slot.
  for d in m.allDecls:
    for e in d.ownExprSlots: yield e

iterator bodies*(m: Module): Expr =
  ## Every expression any declaration owns. Skips the nil ones.
  for d in m.allDecls:
    for e in d.ownExprs:
      if e != nil: yield e

iterator nodes*(e: Expr): Expr =
  ## `e` and every expression under it, in source order: a node, then its
  ## children left to right.
  var stack = @[e]
  while stack.len > 0:
    let n = stack.pop()
    if n == nil: continue
    yield n
    var kids: seq[Expr]
    for c in n.children: kids.add c
    for i in countdown(kids.high, 0): stack.add kids[i]

proc mentionsName*(e: Expr, name: string): bool =
  ## Does `name` appear as a bare name anywhere under `e`?
  for n in e.nodes:
    if n.kind == exkVar and n.name == name: return true
  false

proc pathOf*(e: Expr): string =
  ## `b.ask` for a field chain rooted at a name, `b` for a bare name, "" for
  ## anything else — an index, a call result, a literal. "" means the place
  ## cannot be named, and a caller treats the whole root as touched.
  if e == nil: return ""
  case e.kind
  of exkVar: e.name
  of exkField:
    let base = pathOf(e.receiver)
    if base.len == 0: "" else: base & "." & e.fieldName
  else: ""

proc rootName*(e: Expr): string =
  ## The local a chain of fields and index reads starts at, or "" when it
  ## starts anywhere else (a call's result, a literal, a slab cell).
  var x = e
  while x != nil:
    case x.kind
    of exkVar: return x.name
    of exkField: x = x.receiver
    of exkBracket: x = x.brReceiver
    else: return ""
  ""

proc assignIds*(e: Expr, next: var uint32) =
  ## Give every node in this tree an id. Idempotent: a node that already has
  ## one keeps it, so re-running over a partly-built tree is safe.
  ##
  ## The traversal is `children`; only exkChain needs an arm of its own,
  ## because a ChainStep carries its OWN id and is not an Expr, so the
  ## iterator cannot yield it. This used to list all 21 kinds, which is the
  ## same walk `children` exists to stop people writing.
  if e == nil: return
  if not e.id.isSet:
    next.inc
    e.id = NodeId(next)
  if e.kind == exkChain:
    for s in e.steps.mitems:
      if not s.id.isSet:
        next.inc
        s.id = NodeId(next)
  for c in e.children: assignIds(c, next)

proc assignIds*(d: Decl, next: var uint32) =
  ## The declaration itself, then every Expr reachable from it.
  ##
  ## The declaration needs its own id so a reference can point AT it: that is
  ## what turns "which decl is named X" from a scan of the decl list into a
  ## table read.
  if d == nil: return
  inc next
  d.id = NodeId(next)
  # The traversal is childDecls + ownExprs. Kinds with neither — dkSatisfies
  # carries only names, dkRegistry only event shapes — fall out of both
  # iterators and need no arm here.
  for e in d.ownExprs: assignIds(e, next)
  for m in d.childDecls: assignIds(m, next)

# The id supply. SINGLE-WRITER: one thread mints ids, which holds today because
# tuck is built --threads:off (tuck.nim pickFastCC — that flag is also what lets
# tcc, the fastest C backend here, build the runtime at all).
#
# If modules are ever parsed/checked in PARALLEL, this is the first thing that
# breaks, and it breaks SILENTLY: two threads racing `inc` hand out the same
# NodeId, and a duplicate id does not crash — it cross-wires the semantic layer,
# so one node reads another's type or resolved call. Two ways out, both cheap:
#
#   - RANGE-PARTITION: give thread N the id space N shl 24. Collision becomes
#     impossible by construction, NodeId stays 4 bytes.
#   - ATOMIC: fetchAdd on the counter. Simplest, but needs --threads:on.
#
# NOT a UUID. NodeId is a Table key on the compiler's hottest path (codegen
# alone does ~68 semLayer lookups), so 16-byte keys would cost 4x the key width
# and slower hashing to solve a problem partitioning solves for free.
var globalNodeCounter: uint32 = 0

proc assignIds*(m: var Module) =
  ## Give the whole module's expressions their ids. Runs once, right after
  ## parsing, so the semantic layer has a stable key for every source node.
  ##
  ## The counter is PROGRAM-wide, not per-module: a build checks and emits
  ## several modules, and the Resolution table spans all of them, so ids
  ## must not collide across modules.
  for d in m.decls: assignIds(d, globalNodeCounter)

proc fillIds*(m: Module) =
  ## Give an id to every node that has none, and change NO existing one.
  ##
  ## For the end of a stage that mints nodes (lowering). `assignIds` is not
  ## this: it renumbers every DECLARATION unconditionally, which would cut
  ## every edge and cache key already keyed by a decl's id.
  for x in m.allDecls:
    if not x.id.isSet:
      globalNodeCounter.inc
      x.id = NodeId(globalNodeCounter)
    for e in x.ownExprs: assignIds(e, globalNodeCounter)   # fills only

proc fillIdsIn*(e: Expr) =
  ## `fillIds` for one expression tree outside any module — a call the
  ## checker stamped into the semantic layer (`res.call`), which it built
  ## without ids. Changes no existing id.
  assignIds(e, globalNodeCounter)

proc clearIds*(e: Expr) =
  ## Drop ids so assignIds hands out fresh ones. Needed when a module comes
  ## back from the AST cache carrying ids from the run that wrote it.
  ## The traversal is `children` — this used to repeat all 21 arms of it.
  if e == nil: return
  e.id = NodeId(0)
  # A chain STEP carries its own id, which is not an Expr and so is not a
  # child. Everything else is reached by the iterator.
  if e.kind == exkChain:
    for s in e.steps.mitems: s.id = NodeId(0)
  for c in e.children: clearIds(c)

proc clearIds*(d: Decl) =
  ## The declaration's own id as well as its expressions' — a copied actor's
  ## handlers are declarations, and they collided too.
  if d == nil: return
  d.id = NodeId(0)
  for e in d.ownExprs: clearIds(e)
  for m in d.childDecls: clearIds(m)

proc clearIds*(m: var Module) =
  ## Clears the ids of every declaration in the module, so a later
  ## `assignIds` numbers the whole tree afresh.
  for d in m.decls: clearIds(d)

proc freshIds*(d: Decl) =
  ## Renumber a COPIED declaration throughout — itself, its members, every
  ## expression — so it can live beside its original in one program. An
  ## importer's copy of an imported declaration (modules.importedCopy) that
  ## shared its original's nodes became two objects under one id once each
  ## backend took its own copy, and cross-wired the semantic layer (A31).
  clearIds(d)
  assignIds(d, globalNodeCounter)

proc newNodeId*(): NodeId =
  ## For nodes minted AFTER parsing (the checker synthesizes calls). Keeps
  ## the invariant that every node can key into the semantic layer.
  globalNodeCounter.inc
  NodeId(globalNodeCounter)

# --- type substitution -------------------------------------------------------

proc substType*(t: Type, subs: Table[string, Type]): Type

proc substAll(ts: seq[Type], subs: Table[string, Type]): seq[Type] =
  ## `substType` over every type in `ts`.
  for t in ts: result.add(substType(t, subs))

proc substFields(fs: seq[FieldDef], subs: Table[string, Type]): seq[FieldDef] =
  ## Copies each field with `subs` applied to its type; the name, attributes
  ## and span are kept.
  for f in fs:
    result.add(FieldDef(name: f.name, typ: substType(f.typ, subs),
                        attrs: f.attrs, span: f.span))

proc substVariants(vs: seq[VariantDef],
                   subs: Table[string, Type]): seq[VariantDef] =
  ## A sum's payloads are FieldDefs hanging off each variant.
  for v in vs:
    var nv = v
    nv.fields = substFields(v.fields, subs)
    result.add(nv)

proc substType*(t: Type, subs: Table[string, Type]): Type =
  ## `t` with every type parameter in `subs` replaced. Returns a NEW type
  ## rather than mutating: a parameter may stand for a compound
  ## (`Box[Seq[int]]`), and a `tkNamed` node cannot become a `tkApp` in place —
  ## Nim object variants do not change kind.
  ##
  ## The three seq-mapping helpers above exist so each arm below is a single
  ## constructor call: an arm that also loops is not a lookup-table entry, and
  ## nine of them turned this into the tree's worst proc for its size.
  ##
  ## The one substitution walker: the checker's call-site binding, generic
  ## fnsig instances and generic actor expansion all use it. (There were
  ## three, and the checker's walked only names, applications, fn types and
  ## records — a type parameter inside a tuple, sum, union, effect or rename
  ## stayed unsubstituted, and record fields lost their attributes.)
  if t == nil: return nil
  if subs.len == 0: return t
  case t.kind
  of tkNamed:
    if t.name in subs: subs[t.name] else: t
  of tkTuple:
    Type(span: t.span, kind: tkTuple, attrs: t.attrs,
         elems: substAll(t.elems, subs))
  of tkApp:
    Type(span: t.span, kind: tkApp, attrs: t.attrs,
         base: substType(t.base, subs), args: substAll(t.args, subs))
  of tkFunc:
    Type(span: t.span, kind: tkFunc, attrs: t.attrs,
         params: substAll(t.params, subs), result: substType(t.result, subs),
         paramNames: t.paramNames, funcEffects: t.funcEffects)
  of tkRecord:
    Type(span: t.span, kind: tkRecord, attrs: t.attrs, identity: t.identity,
         fields: substFields(t.fields, subs))
  of tkSum:
    Type(span: t.span, kind: tkSum, attrs: t.attrs, identity: t.identity,
         variants: substVariants(t.variants, subs),
         transitions: t.transitions, recursive: t.recursive)
  of tkUnion:
    Type(span: t.span, kind: tkUnion, attrs: t.attrs,
         members: substAll(t.members, subs))
  of tkEffect:
    Type(span: t.span, kind: tkEffect, attrs: t.attrs,
         inner: substType(t.inner, subs), effects: t.effects)
  of tkRename:
    Type(span: t.span, kind: tkRename, attrs: t.attrs,
         underlying: substType(t.underlying, subs), renames: t.renames)


# --- fn memo: how big is the input space ------------------------------------

const MemoDirectLimit* = 65536
  ## An unbounded `fn memo` whose whole input space is at most this big is a
  ## direct table, not a growing one.

proc memoTypeDomain*(typeName: string): tuple[size: int, half: int] =
  ## How many values a `fn memo` parameter type has, and the offset that maps
  ## its smallest value to 0 (half the range for a signed type). size 0 means
  ## "too many to index by value".
  case typeName
  of "bool": (2, 0)
  of "u8": (256, 0)
  of "i8": (256, 128)
  of "u16": (65536, 0)
  of "i16": (65536, 32768)
  else: (0, 0)

proc memoDirectSize*(d: Decl): int =
  ## The size of the table indexed directly by the arguments, or 0 when the
  ## space is too large (or the signature is not a memo one). With `memo(N)`
  ## it must fit in N, otherwise the hashed N-slot cache stays; with no size
  ## it must fit in MemoDirectLimit.
  if not d.isMemo or d.fnParams.len == 0: return 0
  var total = 1
  for p in d.fnParams:
    if p.typ == nil or p.typ.kind != tkNamed: return 0
    let dom = memoTypeDomain(p.typ.name)
    if dom.size == 0: return 0
    total *= dom.size
    if total > MemoDirectLimit: return 0
  let cap = if d.memoSize > 0: d.memoSize else: MemoDirectLimit
  if total <= cap: total else: 0
