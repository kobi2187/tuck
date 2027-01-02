# compiler/typecheck.nim
#
# STAGE 4 OF THE PIPELINE — does this program actually make sense?
#
# The parser will happily build a tree for `"hello" + 5`. That is perfectly
# good SYNTAX. It is nonsense SEMANTICS, and this file is what says so — before
# the program runs, rather than after it crashes. This is where a compiler
# earns its keep.
#
# BIDIRECTIONAL CHECKING. Two cooperating questions, used in alternation:
#
#   synthesize  "I have no expectations. What type IS this?"   (`5` -> int)
#   check       "I expect a str here. Does this fit?"
#
# Most real typecheckers work this way. Pure inference gets expensive and
# fragile; pure annotation gets tedious to write. Alternating between pulling
# types up and pushing them down gets most of the convenience for far less
# machinery.
#
# FAIL-FAST. The first type error raises SemanticError and stops. No error
# recovery, no cascade of confused follow-up messages caused by the first
# mistake. One real error at a time, with a source position.
#
# GRADUAL BY DESIGN. An undeclared symbol synthesizes Unknown, and Unknown is
# compatible with everything. So half-written sketch code still compiles while
# the parts you HAVE declared are checked strictly. This is what makes Tuck's
# `pending:` blocks work — declare the signature, leave the body for later, and
# keep running the program in the meantime.
#
# WHY THIS FILE IS STILL LARGE. Four satellites already split out
# (typecheck_compat/collect/registry/module.nim) — everything that never
# calls `tc.synthesize`. What's left cannot split further under plain
# `import`: `synthesizeKind`'s dispatch, the per-declaration orchestration
# (`checkDecl`/`checkFnBody`/`checkObjectDecl`/`checkActorDecl`/...), and
# the program-level entry points (`typecheckModule`/`typecheckProgram`) are
# ALL in one mutually-recursive closure — not just synthesizeKind's direct
# dispatch, but everything that calls `tc.synthesize` OR is called by
# something that does. Two more splits were attempted and abandoned for
# exactly this reason (see the file-splitting plan's history) — a satellite
# that calls `tc.synthesize` can never be imported once this file already
# imports it for something else. Nim's `include` would sidestep this (one
# compilation unit, no module boundary) but was explicitly declined to
# keep the existing `import`-only style. Don't re-attempt splitting this
# closure without either accepting `include` or a callback/hook table.
#
# ---------------------------------------------------------------------------
# THE PART WORTH READING: synthFieldAccess, further down.
#
# `a.b` means several different things in Tuck, and the checker decides which
# by trying them in a fixed order:
#
#   1. .ok / .err / .value on a fallible value   result introspection
#   2. slot.invoke {args}                        call through a baked slot
#   3. 5.ms, n.toStr                             postfix application, EARLY
#                                                (literal/var receiver, in a body)
#   4. Color.Red                                 sum-type variant construction
#   5. point.x                                   an ordinary field read
#   6. Pool.acquire, Pool.release {v}            pool member call
#   7. x.describe                                postfix application, FALLTHROUGH
#                                                plus `.fn {args}`, the method form
#
# THAT ORDER IS THE LANGUAGE RULE. It is not an implementation detail — change
# the order and you change what programs mean. Each case is a small proc
# returning nil for "not mine", so the parent reads as exactly the list above.
#
# 3 AND 7 ARE THE SAME OPERATION, reached from two points. Both stamp a call
# with the receiver as its argument. They are separate only because the
# ordering demands it: 3 must precede variant construction and field reads so
# `5.ms` is not read as a field, and 7 must follow them so a real field wins
# over a same-named fn. asPlainField sits between and fails on a field/fn name
# clash, which is what makes the split safe. Only 7's `.fn {args}` branch is a
# distinct meaning — that one routes to synthMethodCall.
#
# 6 IS NOT `module::function`. That is exkQualified, resolved in synthCall via
# calleeNameOf, and it never reaches this proc. What arrives here is the dot
# form for pool members, registered in fnSigs under a dot-joined key
# ("Pool.acquire", built by the dkPool arm of collectSigs). Both namespaces
# live in fnSigs: `.` for pool members, `::` for module calls.
#
# There is a general lesson in that: a surprising amount of what feels like
# "language design" turns out to be the order in which you try interpretations.
# ---------------------------------------------------------------------------
#
# Split so this one stays about RULES rather than plumbing:
#   typecheck_state.nim        the TypeChecker object, scopes, lookups
#   typecheck_util.nim         small shared predicates (isWrapper, isUninit, fail)
#   typecheck_flow.nim         pure pre-passes: transitions, callee scans, exits
#   typecheck_conformance.nim  `satisfies` — does this object meet the contract
#   typecheck_pointers.nim     where a raw pointer may and may not appear
#   typecheck_decisions.nim    decision-table coverage and overlap
#   typecheck_transitions.nim  validating a `transitions:` block's own shape
#   typecheck.nim              the rules themselves
#
# ---------------------------------------------------------------------------
# THE MAP. This file is long; these are its parts, in order. Grep `# === ` to
# move between them.
#
#   THE COMPATIBILITY RELATION   may this type flow where that one is wanted
#   FIELD ACCESS                 the seven meanings of `a.b`, in priority order
#   REGISTERS / MMIO             bit ranges and [read]/[write] permissions
#   OPERATORS                    arithmetic, division, comparison, boolean
#   BRANCHES, MATCH, THE MERGE   where per-variable knowledge forks and rejoins
#   CHAINS AND MUTATION          `..field {v}` / `..fn`, and what a write means
#   CALL SYNTHESIS               construction vs builtin vs plain call
#   THE SPINE                    one synth* per ExprKind — the walk itself
#   SIGNATURE COLLECTION         the pre-pass, and per-declaration validators
#   CONST PURITY                 a const may not call into the world
#   PROGRAM DRIVER               run the passes over every module, in order
#
# ---------------------------------------------------------------------------
# HOW IT RUNS, AND WHAT IT COSTS
#
# The shape is a single recursive walk. synthesize() descends an expression,
# each node combining its children's types into its own, so one pass over the
# tree types the whole tree — no fixpoint iteration, no constraint solver, no
# unification queue. Errors raise immediately (fail-fast), so there is no error
# recovery machinery either. That is the main reason a checker doing this much
# work still lands at roughly a quarter of total compile time.
#
# THE INDEXES THAT MAKE IT FAST. Before walking anything, typecheck_state.nim
# fills two tables:
#
#   fnSigs      name -> (params, return type, generics)
#   typeDecls   name -> declared type body
#
# Both are hash tables built once per module, so name resolution during the
# walk is O(1). The alternative — asking ast_query's findDecl/findFn each
# time — is a linear scan of the declaration list, and doing that per node
# turns the pass O(N²). The tables are the single most important performance
# decision in this file.
#
# It is not fully O(1) yet: some paths still reach for the linear helpers, and
# it shows. Between a 4,000- and a 32,000-line module (8x input) this pass
# grows 14.4x while lexing and parsing grow 8.9x. Lowering, which leans on the
# scans harder, grows 18.3x. Not urgent — 32,000 lines still checks in about a
# third of a second — but that is where the time goes if it ever matters.
#
# TWO MORE THINGS THAT KEEP THE COST DOWN:
#
#   Unknown short-circuits. An undeclared symbol synthesizes Unknown, which is
#   compatible with everything, so sketch code stops the checker early instead
#   of dragging it through cascading failures.
#
#   Signature-only imports. modules.nim hands the checker its imports'
#   SIGNATURES rather than their bodies, so `tuck check` never walks the
#   interior of an imported module at all. The cheapest pass is the one that
#   does not run.
#
# MEASURE, DO NOT GUESS: time each phase in isolation against a generated
# program, re-parsing between mutating phases so the work is real.
# ---------------------------------------------------------------------------
import name_prefix
import ast, semantics, lowering, tables, strutils, sets, options, algorithm, sequtils
import resolution
import ast_query
import call_args  # writtenArg: which argument an extern writes
import tree_invariants  # report: a stage invariant that does not hold
import rewrite   # isLiteralPayload — recognize the wrap the pass introduced
import typecheck_util
export typecheck_util
import typecheck_state
export typecheck_state
import typecheck_flow
import typecheck_identity       # spec 4.4c `identity:` lines
import wrapper_match            # `match r:` on a `T?`/`T!`: `ok`, `none`, `err`
import handle_match             # `match h:` on a resource handle: `Open`, `Closed`
import variant_is               # `s is Circle`, as the match it stands for
from parser_stringify import toString
import typecheck_edges          # spec 4.4b edges that name their fns
import typecheck_stated         # spec 4.4b states in signatures
export typecheck_flow
import typecheck_transitions  # spec 4.4 sum-type transition graph
import typecheck_decisions    # spec 6.1 decision-table analysis
import typecheck_pointers     # pointers stay at the extern boundary
import typecheck_recursion    # a type may not contain itself by value
import typecheck_conformance  # spec 5.2 `satisfies` verification
import iface_generics         # `fn f[T: Interface]`, one clone per object type
import ./typecheck_compat
import ./type_merge
import ./typecheck_collect
import ./typecheck_registry
import ./typecheck_resources  # spec §7.4 resource kinds, program-wide
import ./typecheck_module
export typecheck_transitions

proc checkFnValueCall(tc: var TypeChecker, fnT: Type, e: Expr): Type

# Type sentinels live in ast.nim; missing types never reach codegen
# Stateless helpers now live in typecheck_util; the TypeChecker state object +
# scope/resolve/fieldsOf now live in typecheck_state (both imported above).
# The compatibility relation (`compatible` and its helpers) now lives in
# typecheck_compat.nim, imported above.






proc hasNoStandIn(tc: TypeChecker, t: Type, seen: var HashSet[string]): bool =
  ## Is there no value a stub could make up for `t`? A function has none: the
  ## nil each backend made crashed at the call through it (#237), alone or as a
  ## field of the record it came in.
  if t == nil: return false
  case t.kind
  of tkFunc: return true
  of tkNamed:
    if t.name in tc.fnSigNames: return true
    if seen.containsOrIncl(t.name): return false
  of tkApp:
    if t.base != nil and t.base.kind == tkNamed:
      if t.base.name in tc.fnSigNames: return true
      # An empty list and an absent value hold no function; an Array holds N.
      return t.base.name == "Array" and t.args.len > 0 and
        tc.hasNoStandIn(t.args[^1], seen)
  else: discard
  for f in tc.fieldsOf(t):
    if tc.hasNoStandIn(f.typ, seen): return true
  false

proc planFor(tc: TypeChecker, ret: Type): PendingPlan =
  ## What a stub that owes a `ret` (nil: nothing) does when it is reached.
  var seen: HashSet[string]
  case tc.errPolicy
  of "exit": ppRouteStop
  of "continue":
    if tc.hasNoStandIn(ret, seen): ppRouteStop else: ppRoute
  else: ppStop

proc planForMock(tc: TypeChecker, ret: Type): bool =
  ## May a `--mock` stub go on with the zero value of `ret`, as it is asked to?
  var seen: HashSet[string]
  not tc.hasNoStandIn(ret, seen)

proc synthesize(tc: var TypeChecker, e: Expr): Type
proc replayDefers(tc: var TypeChecker, downTo: int)
proc synthBracket(tc: var TypeChecker, e: Expr): Type
proc synthBracketAssign(tc: var TypeChecker, e: Expr): Type
proc checkCallArgs(tc: var TypeChecker, fnName: string, sig: FnSig, e: Expr,
                   bindings: var Table[string, Type])  # asSlotInvoke calls it

# === THE EXPECTED-TYPE CHANNEL =============================================
#
# `expectedType` is what the context wants the expression being synthesized to
# be, and `fieldTypeHints` is the same thing per field name for a payload or
# record literal. Both are AMBIENT: set before a recursive synthesize, read an
# arbitrary depth down, restored after.
#
# They were set and restored by hand at six sites, three of which were the
# same four lines character for character. That is the shape where forgetting
# a restore is silent — the channel is not wrong, it is STALE, so a later
# sibling synthesizes against a type meant for an earlier one and the result
# is a type, not a crash.
#
# So the save/restore is a template that cannot be half-written, and the
# per-field idiom is one named proc. Not a parameter on `synthesize`: that
# would put an argument on ~200 recursive call sites, almost all of them
# passing nil, for the same guarantee these thirty lines give.

template withExpected(tc: var TypeChecker, want: Type, body: untyped) =
  ## Run `body` with the expected-type channel set to `want`, restoring it
  ## afterwards whatever `body` does — including raising, which is how every
  ## diagnostic leaves.
  let savedExpected = tc.expectedType
  tc.expectedType = want
  try: body
  finally: tc.expectedType = savedExpected

template withFieldHints(tc: var TypeChecker, hints: Table[string, Type],
                        body: untyped) =
  ## The same, for the per-field-name channel.
  let savedHints = tc.fieldTypeHints
  tc.fieldTypeHints = hints
  try: body
  finally: tc.fieldTypeHints = savedHints

proc markIfPlainIntoOptional(tc: TypeChecker, v: Expr, got, place: Type) =
  ## A plain `T` accepted into a `?T` place is WRAPPED there — noted for
  ## lowering_optional, which prints the wrap. Only a place that names its own
  ## type counts (a field or parameter), never a context merely passed down.
  if place == nil or got == nil or isWrappedType(got): return
  if not absenceIsDeclared(place): return
  # Inside a generic fn a value of type `V` going into a `V?` field is plain too
  # (A117): a named type parameter reads as "flexible", so it is matched by name.
  let sameParam = got.kind == tkNamed and got.name.startsWith(NamedTypeParamPrefix) and
                  place.args[0] != nil and place.args[0].kind == tkNamed and
                  (place.args[0].name == got.name or
                   NamedTypeParamPrefix & place.args[0].name & ">" == got.name)
  if isFlexible(got) and not sameParam: return
  if sameParam or tc.compatible(got, place.args[0]): semLayer.markOptWrap(v, place)

proc synthFieldValue(tc: var TypeChecker, f: FieldInit): Type =
  ## One field of a payload or record literal, synthesized under the DECLARED
  ## type of the field it is going into when there is one — which is what lets
  ## a bare sum-variant name, or an empty list, resolve against the shape it is
  ## heading for rather than on its own.
  ##
  ## Fields are synthesized TWICE for a construction (asNamedCallee walks them,
  ## then synthStruct walks them again), so both walks have to apply the hint
  ## or the second one undoes the first. Having one proc is what keeps them
  ## agreeing.
  let hinted = tc.fieldTypeHints.hasKey(f.name)
  let want = if hinted: tc.fieldTypeHints[f.name] else: tc.expectedType
  tc.withExpected(want):
    result = tc.synthesize(f.value)
  if hinted: tc.markIfPlainIntoOptional(f.value, result, want)

# === FIELD ACCESS: WHAT `a.b` MEANS ========================================
# The ordered dispatch documented at the top of this file — seven different
# things share one spelling, and the ORDER is the language rule. Each `as*`
# arm returns nil for "not mine"; the first non-nil wins.

# Method form: `x .fn {args}` / `x ..fn {args}` — the receiver rides as the
# fn's FIRST parameter (checked structurally when the receiver type has no
# name), the braced struct fills the remaining parameters by name. Builds and
# returns the positional exkCall node (receiver, then declared-order args),
# ty-stamped with the fn's return type — codegen emits it as-is.
proc inferBindings(tc: TypeChecker, declared, actual: Type,
                   generics: seq[string], bindings: var Table[string, Type],
                   fnName: string, sp: Span)
  ## Forward-declared: a method call solves its generics from the receiver.

proc isImportedSig(tc: TypeChecker, fnName: string, sig: FnSig): bool =
  ## Is `sig` one an import exports under `fnName` (the very signature: the
  ## checker's table was seeded from the import's, so its types are the same
  ## nodes)?
  for theirs in tc.importedSigs.getOrDefault(fnName):
    if theirs.params.len != sig.params.len or theirs.ret != sig.ret: continue
    var same = true
    for i in 0 ..< sig.params.len:
      if theirs.params[i].typ != sig.params[i].typ: same = false
    if same: return true

proc failIfReceiverSlotMismatched(tc: var TypeChecker, fnName: string,
                                  sig: FnSig, recvT: Type, sp: Span): bool =
  ## Which slot the receiver of `d.crank {step: 1}` fills depends on whether
  ## `fnName` is a TOP-LEVEL fn or an OBJECT MEMBER — two genuinely
  ## different conventions synthMethodCall serves, told apart by
  ## `tc.topLevelFns` (populated only for top=true declarations;
  ## collectFnSig's own comment names object/type members as excluded).
  ##
  ## - A TOP-LEVEL fn used as a mutator (spec 5.1: "mutators take the
  ##   receiver as their first param") — `fn withPort({count: int, value:
  ##   int}) -> Server` called `server ..withPort {80}`. The receiver ALWAYS
  ##   fills params[0], whatever it happens to be named (a top-level fn may
  ##   spell it "self" explicitly — `fn loadEpisode({self: App, ...})` — or
  ##   not, as here; either way it is the receiver's slot and gets checked
  ##   against it), and the payload fills params[1..] by name.
  ## - An OBJECT MEMBER fn, whose self is either an EXPLICIT first param
  ##   (interface implementations declare `{self: Self}`, so the contract
  ##   has something to check) or IMPLICIT — added later, during lowering
  ##   (normalizeSelf), not something this signature carries at all. Only
  ##   when the member itself names its first param "self" does the
  ##   receiver get checked here and that param excluded from the by-name
  ##   match below; otherwise self is fully absent from sig.params and
  ##   EVERY declared param is matched by name, from index 0.
  ##
  ## Returns whether the receiver fills params[0] (so the caller knows
  ## where the by-name match should start). Collapsing member fns into the
  ## top-level rule (an earlier version of this fix did, checking only the
  ## first param's NAME) broke exactly the mutator convention above:
  ## `withPort`'s first param is "count", not "self", so it read as a
  ## member with implicit self and skipped the type check spec 5.1
  ## requires ("first parameter expects Server but the receiver is ..."
  ## never fired, when it should have).
  # A fn an IMPORT brought in is as top-level as one declared here (`xs.push
  # {7}`, `xs.at {index: 0}`): its first parameter is the receiver's slot.
  # Asked of the SIGNATURE the receiver picked, not of the name: an imported
  # object's member `push` made every `xs.push {..}` on a Seq read as a
  # member with an implicit self (audit M6).
  let isTopLevel = fnName in tc.topLevelFns or tc.isImportedSig(fnName, sig)
  if isTopLevel and sig.params.len == 0:
    fail("Type Error: '" & fnName & "' takes no parameters — it cannot be " &
         "called as a method on " & typeName(recvT), sp)
  let selfIsExplicit = sig.params.len > 0 and sig.params[0].name == "self"
  result = isTopLevel or selfIsExplicit
  if not result: return
  # `Seq[T]` takes a `Seq[int]`: solve the fn's type parameters from the
  # receiver before comparing, or no generic fn could be called as a method.
  var wanted = sig.params[0].typ
  if sig.generics.len > 0:
    var solved = initTable[string, Type]()
    tc.inferBindings(wanted, recvT, sig.generics, solved, fnName, sp)
    wanted = substType(wanted, solved)
  if not tc.compatible(recvT, wanted):
    fail("Type Error: '" & fnName & "' first parameter expects " &
         typeName(sig.params[0].typ) & " but the receiver is " &
         typeName(recvT), sp)

proc takesReceiver(tc: TypeChecker, sig: FnSig, recvT: Type): bool =
  ## Does `sig`'s FIRST param accept this receiver? Its type variables accept
  ## anything, wherever they sit: only a bare `T` did, so `Seq[T]` refused a
  ## `Seq[int]` and the receiver fell to whichever overload was filed last,
  ## an unrelated object's member of the name (audit M6).
  if sig.params.len == 0 or sig.params[0].typ == nil: return false
  var anyType = initTable[string, Type]()
  for g in sig.generics:
    anyType[g] = Type(kind: tkNamed, name: TypeParamName)
  tc.compatible(recvT, substType(sig.params[0].typ, anyType))

proc sigForReceiver(tc: TypeChecker, name: string, recvT: Type): FnSig =
  ## The overload of `name` whose FIRST param accepts this receiver.
  ##
  ## Two objects may each declare a member of the same name — `Blob.hash` and
  ## `Commit.hash` — and the name alone cannot tell them apart. Selecting by
  ## the receiver is what makes `b.hash` on a Blob reach Blob's, rather than
  ## whichever was registered last (which rejected the caller's correct code
  ## with "expects Commit but got Blob").
  ##
  ## Falls back to the last registered when nothing matches, so a genuine
  ## mismatch still reports against a real signature and reads as it always
  ## did. One candidate is the overwhelming common case and takes the same
  ## path either way.
  let all = tc.sigsOf(name)
  if all.len <= 1 or recvT == nil: return tc.sigOf(name)
  for sig in all:
    if tc.takesReceiver(sig, recvT): return sig
  tc.sigOf(name)

proc sigsAcceptReceiver(tc: TypeChecker, name: string, recvT: Type): bool =
  ## Does some overload of `name` take `recvT` as its first parameter?
  for sig in tc.sigsOf(name):
    if tc.takesReceiver(sig, recvT): return true

proc bindPayloadFields(tc: var TypeChecker, fnName: string,
                       params: seq[Param], argStruct: Expr, sp: Span,
                       generics: seq[string],
                       solved: var Table[string, Type]): seq[Expr]
proc bindPayloadFields(tc: var TypeChecker, fnName: string,
                       params: seq[Param], argStruct: Expr, sp: Span): seq[Expr]
proc checkGroupBoundsSatisfied(tc: TypeChecker, fnName: string, sig: FnSig,
                               bindings: var Table[string, Type], sp: Span)
proc recordCallTypeArgs(tc: TypeChecker, sig: FnSig,
                        bindings: Table[string, Type], e: Expr)
  ## Forward-declared: the claim passes they run are defined further down.

proc isSysExit(d: Decl): bool =
  ## Is `d` std/sys's `exit`, the one fn that never returns (#255)? A fn of
  ## the program's own that only calls it does return, as far as its type says.
  d != nil and d.isExtern and d.externHeader == "" and
    d == semLayer.externs.getOrDefault("sys::exit")

proc namedFnDecl(tc: TypeChecker, name: string, callee: Expr): Decl
proc failIfWritesImmutable(tc: var TypeChecker, call: Expr, callee: Decl)

proc isPostfixExit(tc: TypeChecker, recvT: Type, callee: Expr): bool =
  ## `4.exit`: std/sys's, unless the receiver's object has an `exit` member.
  memberDeclOf(tc.module, memberOwner(tc.module, recvT), callee.name) == nil and
    isSysExit(tc.namedFnDecl(callee.name, callee))

proc linkMethodCall(tc: TypeChecker, call: Expr, fnName: string, recvT: Type) =
  ## The edge for a call built in the METHOD form (`x.f {..}`, `x ..f {..}`).
  ## A member of the receiver's object is reached by the receiver
  ## (`memberCallDecl`) and needs none; anything else is a free fn taking the
  ## receiver first, and had no edge at all, so a `..` step through one was
  ## invisible to the passes that follow edges (audit E13).
  if memberDeclOf(tc.module, memberOwner(tc.module, recvT), fnName) != nil: return
  let d = tc.namedFnDecl(fnName, call.callee)
  if d != nil:
    resolveTo(semLayer, call, d)
    call.endsProgram = isSysExit(d)

proc synthMethodCall(tc: var TypeChecker, fnName: string, receiver: Expr,
                     recvT: Type, argStruct: Expr, sp: Span): Expr =
  ## `d.crank {step: 1}` — the receiver fills a slot, the payload fills the
  ## rest by the three passes every call uses (bindPayloadFields). See
  ## failIfReceiverSlotMismatched for which slot and why. The receiver also
  ## PICKS the overload, so two objects may each declare a member of this
  ## name.
  let sig = tc.sigForReceiver(fnName, recvT)
  let receiverFillsFirstParam =
    tc.failIfReceiverSlotMismatched(fnName, sig, recvT, sp)
  if argStruct != nil and argStruct.kind != exkStruct:
    fail("Type Error: arguments to '" & fnName &
         "' must be a struct literal: {name: value, ...}", argStruct.span)
  let startAt = if receiverFillsFirstParam: 1 else: 0
  # The receiver names the generics it can (`xs.push {7}` on a Seq[int] makes T
  # int), and the payload is bound against the parameters AS THAT TYPE SEES
  # THEM, naming the rest (`xs.map {f: :size}` makes U what `size` returns).
  var rest = sig.params[startAt .. ^1]
  var solved = initTable[string, Type]()
  if sig.generics.len > 0 and receiverFillsFirstParam:
    tc.inferBindings(sig.params[0].typ, recvT, sig.generics, solved, fnName, sp)
    for p in rest.mitems: p.typ = substType(p.typ, solved)
  let args = @[receiver] & tc.bindPayloadFields(fnName, rest, argStruct, sp,
                                                sig.generics, solved)
  tc.checkGroupBoundsSatisfied(fnName, sig, solved, sp)
  result = Expr(span: sp, kind: exkCall,
                callee: Expr(span: sp, kind: exkVar, name: fnName), args: args)
  tc.recordCallTypeArgs(sig, solved, result)
  tc.linkMethodCall(result, fnName, recvT)
  if receiverFillsFirstParam and (let d = semLayer.declFor(result); d == nil or d.kind != dkTask):
    # Its arguments stand in the parameters' order already, as those of a call
    # with a payload do once lowered: said the same way, so that what is known of
    # one is known of the other (`xs ..push {value: v}` appends in place, #411).
    result.argsExploded = true
    setCallParams(semLayer, result, sig.params.mapIt(it.name))
  tc.failIfWritesImmutable(result, semLayer.declFor(result))
  # No `->` is `-> void` (R5). A nil type here read as "unresolved", and
  # `d.turn {step: 2}` on a member with no `->` was "called with arguments
  # here but is not declared" (found 2026-09-28).
  setType(semLayer, result,
          if sig.ret == nil: Type(span: sp, kind: tkNamed, name: "void")
          else: substType(sig.ret, solved))

# `a.b` is one spelling for seven different things. Each of the procs below
# recognises exactly one of them and returns nil for "not mine", so
# synthFieldAccess reads as the ordered list of what `a.b` can mean — the
# order matters and is the real content of this part of the checker.

proc pathNarrowable(tc: TypeChecker, key: string): bool =
  ## A field path narrows off a name in scope. What a call may do to the place
  ## behind it, `arm_subject` asks once every body is checked (TK-SC05).
  let dot = key.find('.')
  dot < 0 or tc.lookup(key[0 ..< dot]).found

proc unwrapGuarded(tc: var TypeChecker, e: Expr, recvT: Type): Type =
  ## `.value` is legal only under this result's own `if x.ok` guard — on a
  ## name or a field path of names (`r.fault`).
  let key = guardKey(e.receiver)
  if key == "" or not tc.pathNarrowable(key):
    fail("Type Error: unhandled " & typeName(recvT) & " — a test of it here " &
         "proves nothing about the next read, which may find another value. " &
         "Fix: `let r = ...` first, then `if r.ok:` and read r.value inside", e.span)
  if not tc.isNarrowed(key):
    let n = key
    fail("Type Error: unhandled " & typeName(recvT) & " — guard it " &
         "first: `if " & n & ".ok:` and read .value inside, or " &
         "`if not " & n & ".ok:` with a return, which narrows " &
         "everything after it", e.span)
  unwrapEffect(recvT)

proc asResultIntrospection(tc: var TypeChecker, e: Expr): Type =
  ## `.ok` / `.err` / `.value` on a !T/?T — introspection IS the handling,
  ## unwrapping is a plain if rather than special syntax.
  if e.fieldName notin ["ok", "err", "value", "none?", "err?"] or e.receiver == nil or
     e.receiver.kind notin {exkVar, exkField}: return nil
  # Set BEFORE the receiver is synthesized: synthVar reads this flag to tell a
  # bare read (the whole value travels) from a presence read (`.ok`/`.value`,
  # which answers only half of a `!?T`). Setting it afterwards marked the
  # error answered by the very read that ignores it.
  if e.receiver.kind == exkVar and e.fieldName != "err":
    tc.wrapperFieldRead = true
  let recvT = tc.synthesize(e.receiver)
  tc.wrapperFieldRead = false
  if not isWrapper(recvT): return nil
  if e.receiver.kind == exkVar and e.fieldName == "err":
    tc.markErrSeen(e.receiver.name)
  case e.fieldName
  of "ok", "none?", "err?": Type(span: e.span, kind: tkNamed, name: "bool")
  of "value": tc.unwrapGuarded(e, recvT)
  else: Type(span: e.span, kind: tkNamed, name: "u32")
    # .err — the runtime's real carrier type (TuckResult.err: uint32,
    # tuck_rt.nim). `match r.err:` validates its arms against the fn's
    # declared [error: E] enum separately (matchErrEnums, keyed off the
    # RECEIVER's name, not this synthesized type), so giving `.err` its
    # real numeric type here does not touch that path — it only means a
    # dynamic re-raise (`err resp.err`) carries a real type instead of
    # riding the checker's own "could not work it out" sentinel through
    # to codegen.

proc hasVariant(t: Type, name: string): bool =
  ## Does this sum type declare a variant by this name?
  for v in t.variants:
    if v.name == name: return true
  false

proc sumTypesOwning(tc: TypeChecker, variant: string): seq[string] =
  ## EVERY declared sum type that has this variant name, in a stable order.
  for name, body in tc.typeDecls:
    if body != nil and body.kind == tkSum and body.hasVariant(variant):
      result.add name
  result.sort()

proc sumTypeOwning(tc: TypeChecker, variant: string): string =
  ## The declared sum type that owns this variant name, or "".
  ##
  ## A bare `Red` is a value of its sum type — it used to synthesize as Unknown
  ## (exkVar knows only locals and fnSigs), so `return Red` was accepted
  ## wherever any type was expected. Ambiguity is not resolved here: if two sum
  ## types declare the same variant the first wins, exactly as the qualified
  ## form `Light.Red` exists to disambiguate.
  for name, body in tc.typeDecls:
    if body != nil and body.kind == tkSum and body.hasVariant(variant):
      return name
  ""

proc isSealed(t: Type): bool =
  ## Sealed types are entered only at their first variant; the rest are
  ## reached through transitions.
  for a in t.attrs:
    if a.name == "sealed": return true
  false

proc isMove(tc: TypeChecker, e: Expr): bool =
  ## Is the state `e` names built as a checked move: assigned to a place that
  ## has one, or returned under a signature that states its result?
  e.id.isSet and (e.id == tc.transitionSite or e.id in tc.returnBuilds)

proc sealedEntryOnly(tc: TypeChecker, t: Type, e: Expr): bool =
  ## Is this a sealed type being constructed at a variant that is not its
  ## entry point, outside a transition and without the [unsafe] escape?
  isSealed(t) and t.variants.len > 0 and e.fieldName != t.variants[0].name and
    not e.ctorUnsafe and not tc.transitionCtx and
    not tc.isMove(e)

proc entersIfaceSlot(tc: var TypeChecker, slot, t: Type, value: Expr,
                     what: string): bool
  ## Forward-declared: it sits with the other interface checks, below.

proc checkVariantField(tc: var TypeChecker, what: string, declared, given: Type,
                       value: Expr) =
  ## One field of a variant's payload against the type it is declared at.
  if tc.entersIfaceSlot(declared, given, value, what): return
  if not isFlexible(given) and not tc.compatible(given, declared):
    fail(dcTyVariantPayload, what & " expects " & typeName(declared) &
         " but got " & typeName(given), value.span)

proc checkVariantPayload(tc: var TypeChecker, declared: Type, variant: string,
                         payload: Expr, sp: Span) =
  ## The `{payload}` of a `Type.Variant {payload}` construction, checked
  ## against what that variant declares.
  ##
  ## Nothing checked it, because nothing SYNTHESIZED it: a variant
  ## construction parses as an exkField carrying a dotArg, and
  ## asVariantConstruction answered with the owner's type and returned. So
  ## `N.Num {value: "a string"}` and `N.Num {nosuchfield: 1}` both passed
  ## `tuck ch` — and, downstream, the payload's own expressions had no
  ## stamped type either, which is why a field access inside one lost its
  ## variant projection and emitted `n.left` where `n.tuck_add.left` was
  ## meant (found by hand-writing the lowered form of a recursive type).
  if payload == nil or payload.kind != exkStruct: return
  var fields: seq[FieldDef]
  for v in declared.variants:
    if v.name == variant: fields = v.fields
  var names: seq[string]
  for f in fields: names.add(f.name)
  let declaredNames = names.join(", ")
  var hints = initTable[string, Type]()
  for f in fields: hints[f.name] = f.typ
  tc.withFieldHints(hints):
    for pf in payload.fields:
      var declaredT: Type = nil
      for f in fields:
        if f.name == pf.name: declaredT = f.typ
      let vt = tc.synthFieldValue(pf)
      if declaredT == nil:
        fail(dcTyVariantPayload,
             "variant '" & variant & "' has no field '" & pf.name &
             "' — it declares " & (if fields.len == 0: "no payload at all"
                                   else: declaredNames),
             pf.value.span)
      tc.checkVariantField("variant '" & variant & "' field '" & pf.name & "'",
                           declaredT, vt, pf.value)

proc seedFromExpected(tc: var TypeChecker, calleeName: string,
                      gs: seq[string], bindings: var Table[string, Type])
  ## Forward-declared: with generic record construction, below.

proc genericVariant(tc: var TypeChecker, name, variant: string, payload: Expr,
                    declared: Type, gs: seq[string], sp: Span): Type =
  ## `Resource.Open {handle: 7}` of a generic sum (#407): its parameters are
  ## bound as a generic record construction's are, from the type the context
  ## expects and then from the payload's fields. The payload is checked
  ## against the variant with them substituted, and the value is
  ## `Resource[int]`. A parameter nothing binds (`Resource.Closed` where no
  ## type is expected) cannot be inferred.
  var bindings = initTable[string, Type]()
  tc.seedFromExpected(name, gs, bindings)
  var fields: seq[FieldDef]
  for v in declared.variants:
    if v.name == variant: fields = v.fields
  var given: seq[(FieldDef, Expr, Type)]
  if payload != nil and payload.kind == exkStruct:
    for pf in payload.fields:
      var df: FieldDef
      var found = false
      for f in fields:
        if f.name == pf.name: (df, found) = (f, true)
      if not found:
        fail(dcTyVariantPayload, "variant '" & variant & "' has no field '" &
             pf.name & "' — it declares " &
             (if fields.len == 0: "no payload at all" else: fields.mapIt(it.name).join(", ")),
             pf.value.span)
      var got: Type
      tc.withExpected(substType(df.typ, bindings)):
        got = tc.synthesize(pf.value)
      tc.inferBindings(df.typ, got, gs, bindings, name, pf.value.span)
      given.add((df, pf.value, got))
  var args: seq[Type]
  for g in gs:
    if not bindings.hasKey(g):
      fail("Type Error: cannot infer generic parameter '" & g & "' of '" & name &
           "' from `" & name & "." & variant & "` — give the value a type: `let r: " &
           name & "[...] = ...`", sp)
    args.add bindings[g]
  for (df, value, got) in given:
    tc.checkVariantField("variant '" & variant & "' field '" & df.name & "'",
                         substType(df.typ, bindings), got, value)
  Type(span: sp, kind: tkApp, args: args, base: tc.namedType(name, sp))

proc variantHasFields(sum: Type, variant: string): bool =
  for v in sum.variants:
    if v.name == variant: return v.fields.len > 0

proc asVariantConstruction(tc: var TypeChecker, e: Expr): Type =
  ## `Type.Variant` — constructing a sum type's variant by name.
  if e.receiver == nil or e.receiver.kind != exkVar or
     not tc.typeDecls.hasKey(e.receiver.name): return nil
  let declared = tc.typeDecls[e.receiver.name]
  if declared.kind != tkSum or not declared.hasVariant(e.fieldName): return nil
  if tc.sealedEntryOnly(declared, e):
    fail("Sealed Error: " & e.receiver.name & "." & e.fieldName &
         " cannot be constructed directly — sealed types start at '" &
         declared.variants[0].name & "'; reach '" & e.fieldName &
         "' via transitions, or mark [unsafe] for deserialization", e.span)
  tc.checkBuild(e.receiver.name, e.fieldName, e, tc.isMove(e))
  let gs = tc.typeGenerics.getOrDefault(e.receiver.name)
  # Without its payload, a variant that carries one is the callee of
  # `{payload} Type.Variant`, which asVariantPayloadCall finishes.
  if gs.len > 0 and (e.dotArg != nil or not declared.variantHasFields(e.fieldName)):
    return tc.genericVariant(e.receiver.name, e.fieldName, e.dotArg, declared, gs, e.span)
  tc.checkVariantPayload(declared, e.fieldName, e.dotArg, e.span)
  tc.namedType(e.receiver.name, e.span)

proc unwrapSingleField(arg: Expr): Expr =
  ## `Pool.release {v}` hands a one-field payload to a one-param fn, where the
  ## VALUE is the argument — passing the wrapper tuple would not match the rt
  ## signature. Anything else passes through untouched.
  soleFieldValue(arg)

proc fieldsCover(fields: seq[FieldDef], params: seq[Param]): bool =
  ## Do these fields supply every param by name? That is the "explode" shape —
  ## `server.describe` feeding a payload's fields to the params it declares.
  if fields.len == 0 or params.len == 0: return false
  for p in params:
    var found = false
    for f in fields:
      if f.name == p.name: found = true
    if not found: return false
  true

proc isImportedType(tc: TypeChecker, t: Type): bool =
  ## Is `t` a type another module declared (the importer holds a stamped copy)?
  ## Its fields were checked against ITS module's fns, and the importer cannot
  ## know them all, so a field of an imported type never clashes with a fn the
  ## importer or its other imports declare (#197).
  if t == nil or t.kind != tkNamed: return false
  let d = tc.typeDeclsByName.getOrDefault(t.name)
  d != nil and d.origin != NoModule and d.hoistedTo == ""

proc typeHasField(tc: TypeChecker, t: Type, fields: seq[FieldDef],
                          name: string): bool =
  ## A type that really has this field: `x.name` reads the field even when a fn
  ## of that name is in scope (#197, #370). Only a plain fn of this module can
  ## clash with it, and only with a type declared here.
  if tc.fieldNamesOwnFn(name) and not tc.isImportedType(t): return false
  for f in fields:
    if f.name == name: return true

proc payloadHere(tc: var TypeChecker, recvT: Type, e: Expr): bool

proc failIfFieldShadowsFn(fields: seq[FieldDef], recvT: Type, e: Expr) =
  ## A DECLARED type's field clashing with a fn name is already caught at
  ## declaration. An ANONYMOUS record has no declaration for that check to
  ## see, so `{port: 80}.port` stays genuinely ambiguous until used.
  if recvT.kind != tkRecord: return
  for f in fields:
    if f.name == e.fieldName:
      fail("Type Error: '" & e.fieldName & "' is both a field here and " &
           "a declared fn — rename one; fields and fns share the call " &
           "namespace", e.span)

proc failIfArgMismatched(tc: var TypeChecker, sig: FnSig, recvT: Type, e: Expr) =
  ## The receiver must fit the single param it is about to fill. A generic
  ## param accepts anything — checking against an unbound type VARIABLE would
  ## reject every receiver.
  ##
  ## A type variable INSIDE the param too (`Seq[T]`): the receiver solves it,
  ## and the param as that receiver sees it is what it must fit. Only a bare
  ## `T` was excused, so `xs.count` on a `Seq[int]` was refused as "expects
  ## Seq[T] but got Seq[int]" while `{items: xs} count` passed (audit M6).
  var pt = sig.params[0].typ
  let isTypeVar = pt != nil and pt.kind == tkNamed and pt.name in sig.generics
  if isTypeVar: return
  if sig.generics.len > 0:
    var solved = initTable[string, Type]()
    tc.inferBindings(pt, recvT, sig.generics, solved, e.fieldName, e.span)
    pt = substType(pt, solved)
  if not tc.compatible(recvT, pt):
    fail("Type Error: argument to '" & e.fieldName & "' expects " &
         typeName(pt) & " but got " & typeName(recvT) &
         tc.howTheyDiffer(recvT, pt), e.span)

proc recordMemberCall(tc: var TypeChecker, e: Expr, recvT: Type)

proc failIfNoLength(tc: TypeChecker, callee: Decl, given: Type, span: Span) =
  ## std/seq's `len` takes any `T`, since it answers for a `str` as well as a
  ## `Seq`; what has no length is refused here, as `x.len` is without the
  ## import (#312).
  if callee == nil or callee.externEmit != "getLength": return
  let t = tc.resolve(given)
  if not (isFlexible(t) or seqElem(t) != nil or isFixedArray(t) or
          (t.kind == tkNamed and t.name in ["str", "string"])):
    fail(dcTyNoField, "no field 'len' on type " & typeName(given), span)

proc readsField(tc: var TypeChecker, recvT: Type, fields: seq[FieldDef], e: Expr): bool =
  tc.typeHasField(recvT, fields, e.fieldName) or tc.payloadHere(recvT, e)

proc genericResult(tc: TypeChecker, e: Expr, sig: FnSig, recvT: Type): Type =
  ## What `names.sort` gives: `sort` says `Seq[T]`, and the receiver says what
  ## `T` is.
  if sig.generics.len == 0: return sig.ret
  var solved = initTable[string, Type]()
  tc.inferBindings(sig.params[0].typ, recvT, sig.generics, solved, e.fieldName, e.span)
  tc.checkGroupBoundsSatisfied(e.fieldName, sig, solved, e.span)
  tc.recordCallTypeArgs(sig, solved, semLayer.call(e))
  substType(sig.ret, solved)

proc warnIfMemberShadowsFn(tc: TypeChecker, e: Expr, recvT: Type) =
  ## Nothing to disambiguate downstream: a member emits QUALIFIED on all three
  ## backends (resolution.memberProcName), so it cannot collide with a
  ## top-level fn of the same name. What is left is telling the AUTHOR, for
  ## whom the two spellings still read alike.
  if e.fieldName notin tc.objectMemberFns or not tc.topLevelFnDecl.hasKey(e.fieldName): return
  warn(dcTyMemberShadowsFn,
       "'" & e.fieldName & "' names both " & typeName(recvT) &
       "'s own member and a top-level fn. The receiver is " &
       typeName(recvT) & ", so the MEMBER is used here. Write " &
       "`{...} " & e.fieldName & "` to reach the top-level one.",
       e.span.line, e.span.col)

proc asPostfixApplication(tc: var TypeChecker, e: Expr): Type =
  ## Postfix application in a fn BODY: `5.ms`, `n.toStr`. `x doSth` and
  ## `{value: x} doSth` are the same call — a bare receiver wraps into the
  ## one-field payload the signature declares. tc.currentFn gates this to
  ## bodies: the same `a.b` spelling in a SIGNATURE is a type or field path.
  ## Returns nil for the explode shape (`server.describe`), which synthCall
  ## handles further down — this must fall through rather than claim it.
  ## Also nil whenever an explicit payload is attached (`.fn {args}` —
  ## `d.crank {step: 1}`): that is the METHOD form, always handled by
  ## asFnByName's synthMethodCall (receiver fills self, the payload fills
  ## the rest), never "the bare receiver IS the one declared param" this
  ## proc exists for. Without this guard, a member fn with exactly one
  ## SOURCE-visible param (self is added later, by lowering, not something
  ## the checker's signature carries here) read as sig.params.len == 1 and
  ## got claimed here first — checking the receiver's type against the
  ## payload's own param instead of against self, and failing with a
  ## confusing "expects int but got Deck".
  if tc.currentFn == "" or e.receiver == nil or e.dotArg != nil or
     e.receiver.kind notin {exkLit, exkVar} or
     not tc.fnSigs.hasKey(e.fieldName): return nil
  let recvT = tc.synthesize(e.receiver)
  # The RECEIVER picks the overload — synthesized first for that reason.
  let sig = tc.sigForReceiver(e.fieldName, recvT)
  # An interface receiver belongs to asInterfaceCall: `noise` is in fnSigs
  # because some OBJECT declares a member by that name, and matching against
  # that object's signature here would reject the interface ("expects Dog but
  # got Animal") before the contract is ever consulted.
  if recvT != nil and recvT.kind == tkNamed and tc.ifaceDecls.hasKey(recvT.name):
    return nil
  let recvFields = tc.fieldsOf(tc.resolve(recvT))
  # A type that really has this field: the receiver's type decides, so the
  # field is read (#197, #370). What is left is an anonymous record's field
  # that names a plain fn of this module.
  # So is a field of the variant it holds here: asVariantPayloadField says (#304).
  if tc.readsField(recvT, recvFields, e): return nil
  failIfFieldShadowsFn(recvFields, recvT, e)
  if fieldsCover(recvFields, sig.params) or sig.params.len != 1: return nil
  tc.failIfArgMismatched(sig, recvT, e)
  # Stamp a real call node so codegen emits `toStr(n)`, not `n.toStr`.
  let callee = Expr(span: e.span, kind: exkVar, name: e.fieldName)
  tc.failIfNoLength(tc.namedFnDecl(e.fieldName, callee), recvT, e.span)
  tc.warnIfMemberShadowsFn(e, recvT)
  # Registered as every member call is: a member that changes its object may
  # not run on a `let` or a parameter, and `let r = c.bump` reached it only
  # through here, unregistered (audit O5).
  tc.recordMemberCall(e, recvT)
  setCall(semLayer, e, Expr(span: e.span, kind: exkCall, args: @[e.receiver],
                            callee: callee))
  e.endsProgram = tc.isPostfixExit(recvT, callee)
  tc.genericResult(e, sig, recvT)

proc failUninitRead(name: string, t: Type, sp: Span) =
  ## Reading a field the construction never supplied.
  ##
  ## The READ is the error, not the omission: an untouched hole is legal, so
  ## the message names what to do about it rather than scolding the
  ## construction.
  ## A field that is ALREADY `T?` is told to say `none`; suggesting it be
  ## declared optional once printed `'?int?'` for one that already was.
  let declared = unwrapUninit(t)
  let absent = if absenceIsDeclared(declared):
                 ", or construct it with `" & name & ": none` if it is " &
                 "genuinely absent"
               else:
                 ", or declare it '" & typeName(declared) & "?' if it is " &
                 "genuinely optional"
  fail(dcTyUninitRead,
       "'" & name & "' is " & UninitName & " here — it was not " &
       "supplied at construction and nothing has assigned it since. Set it " &
       "first (`" & name & " = ...` or `.." & name & " {...}`)" & absent,
       sp)

proc asPlainField(tc: var TypeChecker, e: Expr, fields: seq[FieldDef],
                  recvT: Type): Type =
  ## `x.field` — an ordinary field read off the receiver's type.
  for f in fields:
    if f.name != e.fieldName: continue
    if tc.fieldNamesOwnFn(e.fieldName) and not tc.recvImported:
      fail("Type Error: '" & e.fieldName & "' is both a field here and a " &
           "declared fn — rename one; fields and fns share the call " &
           "namespace", e.span)
    if e.dotArg != nil:
      fail("Type Error: '" & e.fieldName & "' is a field of " &
           typeName(recvT) & " — fields take no arguments; to set it, " &
           "use '.." & e.fieldName & " {value}' on a var", e.span)
    if isUninit(f.typ): failUninitRead(e.fieldName, f.typ, e.span)
    return f.typ
  nil

proc receiverVariants(tc: TypeChecker, recv: Expr): (bool, seq[string]) =
  ## The variants a payload read's receiver may hold, for a sum without
  ## `transitions:`: an arm subject's, or empty (any). `false` when a
  ## reassignment in the arm left no variant known at all (O7).
  if recv != nil and recv.kind == exkVar and tc.armVariants.hasKey(recv.name):
    let vs = tc.armVariants[recv.name]
    return (vs.len > 0, vs)
  (true, @[])

proc failNoStateData(tn: string, e: Expr, place: string, has, can: seq[string]) =
  ## No state, no data (TK-SC01): `c.user` where `c` can be in a state that
  ## has no `user`. Says who has it, what the value can be here, and the way in.
  let field = "`" & e.fieldName & "`"
  let what = if place != "": "`" & place & "." & e.fieldName & "`" else: field
  let who = if place != "": "`" & place & "`" else: "this value"
  let lacking = can.filterIt(it notin has)
  let here = if lacking.len < can.len: " can also be " & lacking.orList
             elif can.len == 1: " is " & tn & "." & can[0]
             else: " can only be " & can.orList
  let owners = has.mapIt(tn & "." & it).orList
  let fix = if place == "": "bind the value to a name first, `match` that, and use " &
                            field & " in the " & has.orList & " arm"
            elif lacking.len < can.len: "`match " & place & "` and use " & field &
                                        " in the " & has.orList & " arm"
            else: "use " & field & " only while " & who & " is " & owners
  fail(dcScNoStateData, what & " exists only in " & owners & ", and here " & who &
       here & ". Fix: " & fix, e.span)

proc failStateTypesDiffer(tn: string, e: Expr, place: string,
                          a, b: tuple[state: string, typ: Type]) =
  ## Two states the value can be in both have the field, at two types.
  fail(dcScNoStateData, "`" & (if place != "": place & "." else: "") & e.fieldName &
       "` is " & typeName(a.typ) & " in " & tn & "." & a.state & " and " &
       typeName(b.typ) & " in " & tn & "." & b.state & ", and the value can be " &
       "either here. Fix: `match` it and use the field in each arm", e.span)

proc payloadFields(body: Type, name: string): seq[tuple[state: string, typ: Type]] =
  ## Every variant of the sum that declares a field `name`, with its type.
  for v in body.variants:
    for f in v.fields:
      if f.name == name: result.add((v.name, f.typ))

proc sameTypeOwners(has: seq[tuple[state: string, typ: Type]]): seq[string] =
  ## The variants whose field has the first one's type: where one read of it
  ## can find it.
  for f in has:
    if result.len == 0 or typesAlike(f.typ, has[0].typ): result.add f.state

proc asStateField(tc: var TypeChecker, e: Expr, tn: string, body: Type): Type =
  ## `c.user` on a sum with `transitions:` (spec 4.4b): the field must be in
  ## every state `c` can hold here. Nil when no state has such a field, or
  ## when only a fn of that name can be meant.
  let has = payloadFields(body, e.fieldName)
  if has.len == 0: return nil
  let can = tc.exprVariants(tn, e.receiver)
  let live = has.filterIt(it.state in can)
  if live.len == 0 and tc.fnSigs.hasKey(e.fieldName): return nil
  if tc.quietTransitions == 0:       # a defer body is checked where it runs
    let place = if tc.stateKey(e.receiver) != "": placePath(e.receiver) else: ""
    if live.len < can.len:
      failNoStateData(tn, e, place, has.mapIt(it.state), can)
    for f in live[1 .. ^1]:
      if not typesAlike(f.typ, live[0].typ):
        failStateTypesDiffer(tn, e, place, live[0], f)
  let found = if live.len > 0: live else: has
  notePayloadOwners(semLayer, e, sameTypeOwners(found))
  found[0].typ

proc payloadHere(tc: var TypeChecker, recvT: Type, e: Expr): bool =
  ## Has a variant the receiver of `e` can hold here a field of that name?
  let body = tc.appliedBody(recvT)
  if body == nil or body.kind != tkSum: return false
  let tn = tc.transType(recvT)
  let (known, narrowed) = if tn != "": (true, tc.exprVariants(tn, e.receiver))
                          else: tc.receiverVariants(e.receiver)
  known and payloadFields(body, e.fieldName).anyIt(narrowed.len == 0 or it.state in narrowed)

proc asVariantPayloadField(tc: var TypeChecker, e: Expr, recvT: Type): Type =
  ## `v.field` where `v` is a payload SUM. The field belongs to a VARIANT, not
  ## to the sum, and getFieldsForType answers `@[]` for a sum on purpose — so
  ## nothing claimed the access and it fell through to Unknown.
  ##
  ## Which means the CHECKER never knew a payload field's type. Gradual typing
  ## carried the Unknown all the way to codegen, where variantOwningField did
  ## the projection independently and correctly, so this was invisible until
  ## something needed the type: `b.xs[0]` on a `Seq[int]` payload reported
  ## "type 'missing type' is not indexable". A wrong-typed use was never caught.
  ##
  ## Inside a match arm the subject is narrowed and that variant decides;
  ## outside, the variant DECLARING the name does — the same rule codegen
  ## follows, and the same first-wins ambiguity, which is why narrowing is
  ## consulted first.
  let body = tc.appliedBody(recvT)
  if body == nil or body.kind != tkSum: return nil
  # By the receiver's type as written: `recvT` is resolved, its name gone.
  let tn = tc.transType(semLayer.typeFor(e.receiver))
  if tn != "":
    result = tc.asStateField(e, tn, body)
  else:
    let (known, narrowed) = tc.receiverVariants(e.receiver)
    if not known: return nil
    let has = payloadFields(body, e.fieldName).filterIt(
      narrowed.len == 0 or it.state in narrowed)
    if has.len == 0: return nil
    result = has[0].typ
    notePayloadOwners(semLayer, e, sameTypeOwners(has))
  if result != nil and tc.fieldNamesOwnFn(e.fieldName) and not tc.recvImported:
    fail("Type Error: '" & e.fieldName & "' is both a field here and a " &
         "declared fn — rename one; fields and fns share the call " &
         "namespace", e.span)
  if result != nil and isUninit(result): failUninitRead(e.fieldName, result, e.span)

var ifaceMatchModule*: string
  ## The path of the module being checked, for an interface match's report.

proc mutationRoot*(e: Expr): Expr =
  ## The binding a write CHANGES: `xs` for `xs[0].v = 7` and for
  ## `xs[0] ..v {7}`. assignRoot stops at an index, which is right for "which
  ## variable is written" but not for "may it be changed": an element's field
  ## is part of the collection, so a parameter's or a `let`'s element is no
  ## more writable than the whole (audit O1a — Odin and D changed the
  ## caller's Seq through a parameter).
  result = e
  while result != nil:
    if result.kind == exkField and result.receiver != nil: result = result.receiver
    elif result.kind == exkBracket and result.brReceiver != nil: result = result.brReceiver
    else: break

proc assignRoot*(e: Expr): Expr =
  ## The variable a write ultimately lands on: `c` for `c`, `c.n`, or
  ## `c.inner.n`. Indexing is deliberately NOT followed — `xs[i]` writes
  ## through a collection, which is its own question.
  result = e
  while result != nil and result.kind == exkField and result.receiver != nil:
    result = result.receiver


type
  RecvKind* = enum
    ## What a member call's receiver is bound as — whether a member that
    ## changes `self` may be called on it.
    rkVar      # a `var`, `self`, or an owner field: may change
    rkLet      # a `let`, a loop variable, a pattern binding
    rkParam    # a parameter (immutable, ruled 2026-09-28)
    rkTemp     # not a place at all: a call's result, a literal

  MemberCall* = object
    ## One call of a member on a receiver, kept for checkSelfWrites: which
    ## members change `self` is known only once every body is checked.
    member*: Decl                 # the object's member; nil for an interface
    iface*, ifaceMember*: string  # a call through an interface value
    recvKind*: RecvKind
    recvName*: string
    span*: Span
    modulePath*: string

var memberCalls*: seq[MemberCall]
  ## This check round's member calls; reset by checkProgramOnce.

proc receiverKind(tc: TypeChecker, recv: Expr): (RecvKind, string) =
  ## How the receiver's root is bound. A name the checker cannot find is
  ## gradual code and reads as a `var`: nothing is refused on a guess.
  let root = assignRoot(recv)
  if root == nil or root.kind != exkVar: return (rkTemp, "")
  let (found, b) = tc.lookup(root.name)
  # A bare fn name is a nullary CALL (`make.bump`): its result is a
  # temporary, not a place.
  if not found and tc.fnSigs.hasKey(root.name): return (rkTemp, "")
  if not found: return (rkVar, root.name)
  if b.isParam: (rkParam, root.name)
  elif not b.isVar: (rkLet, root.name)
  else: (rkVar, root.name)

proc recordMemberCall(tc: var TypeChecker, e: Expr, recvT: Type) =
  ## `x.m` on an object `x` whose type declares member `m`.
  if recvT == nil or recvT.kind != tkNamed or
     not tc.objDecls.hasKey(recvT.name): return
  let mem = findObjectMember(tc.objDecls[recvT.name], e.fieldName)
  if mem == nil: return
  let (kind, name) = tc.receiverKind(e.receiver)
  # The member may write any field of its object.
  let key = tc.stateKey(e.receiver)
  if key != "": tc.forgetStates(key)
  memberCalls.add MemberCall(member: mem, recvKind: kind, recvName: name,
                             span: e.span, modulePath: ifaceMatchModule)

proc ifaceBoundOf(tc: TypeChecker, typeParam: string): string =
  ## The interface bounding type param `typeParam` of the fn being checked
  ## (`fn join[T: AudioSource]`), or "". Takes the bare name `T` or the
  ## `<typeparam:T>` a value of it is typed as inside the body.
  let t = Type(kind: tkNamed, name: typeParam)
  let name = if typeParamName(t) != "": typeParamName(t) else: typeParam
  if not tc.currentBounds.hasKey(name): return ""
  for b in tc.currentBounds[name]:
    let n = groupNameOf(b)
    if tc.ifaceDecls.hasKey(n): return n
  ""

proc substituteSelf(pt: Type, selfT: Type, letters: seq[string] = @[]): Type =
  ## `Self` in a contract member's signature means the interface (R13, ruled
  ## 2026-09-27) — at any depth, so `Seq[Self]` is a `Seq` of the interface.
  ## So does each of `letters`, the member's type params bounded by `Self`:
  ## through an interface value, each is some satisfier.
  ## One walker for every type shape: a record, tuple or fn type holding
  ## `Self` reads the same as a bare one.
  var subs = {"Self": selfT}.toTable
  for l in letters: subs[l] = selfT
  substType(pt, subs)

proc failIfSameTypeThroughIface(mem: Decl, iname: string, sp: Span) =
  ## `fn splice[A: Self, B: Self]({self: A, other: A, ...})` needs `other` to
  ## be the receiver's own object type. Through an interface value that type
  ## is known only at run time, and there is no run-time check (ruled
  ## 2026-09-27): the call is compile-time only.
  let recv = receiverTypeParam(mem)
  if recv == "": return
  for p in mem.fnParams:
    if p.name != "self" and typeMentionsName(p.typ, recv):
      fail(dcTySameTypeThroughIface,
           "'" & mem.name & "' needs '" & p.name & "' to be the " &
           "same object type as `self` (both `" & recv & "`); through an " &
           "interface value that type is known only at run time. Call it on " &
           "a concrete object, or inside a generic fn bounded by " & iname &
           " (`fn f[T: " & iname & "]`)", sp)

proc bindIfaceCall(tc: var TypeChecker, e: Expr, recvT: Type, mem: Decl): Type =
  ## One contract member matched `e.fieldName`: read `Self` as the interface,
  ## bind the payload to the params past the receiver by the passes every
  ## call uses — so a wrong type or a missing field is refused, and a
  ## concrete object reaching a `Self` slot is wrapped — then record the
  ## call for lowering (receiver, then one arg per such param, in order)
  ## and answer with the substituted return type.
  let selfT = tc.namedType(recvT.name, e.span)
  failIfSameTypeThroughIface(mem, recvT.name, e.span)
  var params: seq[Param]
  for p in mem.fnParams:
    if p.name == "self": continue
    params.add(Param(name: p.name,
                     typ: substituteSelf(p.typ, selfT, selfBoundParams(mem)),
                     span: p.span))
  if e.dotArg != nil and e.dotArg.kind != exkStruct:
    fail("Type Error: arguments to '" & e.fieldName &
         "' must be a struct literal: {name: value, ...}", e.dotArg.span)
  let bound = tc.bindPayloadFields(mem.name, params, e.dotArg, e.span)
  setCall(semLayer, e, Expr(span: e.span, kind: exkCall,
                            args: @[e.receiver] & bound,
                            callee: Expr(span: e.span, kind: exkVar,
                                         name: e.fieldName)))
  semLayer.markIfaceCall(e, recvT.name, mem.name)
  let (kind, name) = tc.receiverKind(e.receiver)
  memberCalls.add MemberCall(iface: recvT.name, ifaceMember: mem.name,
                             recvKind: kind, recvName: name, span: e.span,
                             modulePath: ifaceMatchModule)
  # No `->` is `-> void` (R5). Answering nil here meant "not mine", and the
  # field access fell through to asFnByName — which found the OBJECT's own
  # member and refused the interface receiver ("expects Counter but got
  # Tally"). Found 2026-09-28.
  let ret = substituteSelf(mem.fnReturnType, selfT, selfBoundParams(mem))
  if ret == nil: Type(span: e.span, kind: tkNamed, name: "void") else: ret

proc contractMember(tc: TypeChecker, iname, name: string): Decl =
  ## Interface `iname`'s required fn `name`, or nil.
  for m in tc.ifaceDecls[iname].ifaceMembers:
    if m != nil and m.kind == dkFn and m.name == name: return m

proc boundSubst(mem: Decl, recvT, ifaceT: Type): Table[string, Type] =
  ## A contract member's placeholders as a body bounded by the interface
  ## reads them: the receiver's letter is the receiver's own T; `Self` and
  ## every other `Self`-bound letter are the interface.
  result["Self"] = ifaceT
  let recvLetter = receiverTypeParam(mem)
  for g in selfBoundParams(mem):
    result[g] = if g == recvLetter: recvT else: ifaceT

proc payloadParams(mem: Decl, subs: Table[string, Type]): seq[Param] =
  ## The contract member's params past the receiver, substituted.
  for p in mem.fnParams:
    if p.name != "self":
      result.add(Param(name: p.name, typ: substType(p.typ, subs), span: p.span))

proc failIfNotReceiverType(params: seq[Param], bound: seq[Expr], recvT: Type,
                           shown, member: string) =
  ## A type param is lenient in `compatible` (it stands for any type), so a
  ## param with the receiver's letter is held to exactly the receiver's T.
  for i, p in params:
    if p.typ == nil or p.typ.kind != tkNamed or p.typ.name != recvT.name:
      continue
    let at = semLayer.typeFor(bound[i])
    if at != nil and not isFlexible(at) and
       not (at.kind == tkNamed and at.name == recvT.name):
      fail("Type Error: '" & p.name & "' of '" & member & "' must be the " &
           "receiver's own type " & shown & ", but got " & typeName(at),
           bound[i].span)

proc asBoundIfaceCall(tc: var TypeChecker, e: Expr, recvT: Type): Type =
  ## `a.splice {...}` where `a: T` and `fn join[T: AudioSource]`: the
  ## contract's member, with the receiver's letter (and the receiver's
  ## `Self`) read as T — one object type, fixed per call of `join` — and
  ## every other `Self` as the interface. Only the body is checked here; the
  ## generic fn itself is never emitted. Each instantiation is cloned with T
  ## replaced and checked again as ordinary code (iface_generics).
  if recvT == nil or recvT.kind != tkNamed: return nil
  let iname = tc.ifaceBoundOf(recvT.name)
  if iname == "": return nil
  let shown = if typeParamName(recvT) != "": typeParamName(recvT)
              else: recvT.name
  let mem = tc.contractMember(iname, e.fieldName)
  if mem == nil:
    fail("Type Error: '" & shown & "' is bounded by interface " & iname &
         ", which declares no '" & e.fieldName & "'", e.span)
  let subs = boundSubst(mem, recvT, tc.namedType(iname, e.span))
  let params = payloadParams(mem, subs)
  if e.dotArg != nil and e.dotArg.kind != exkStruct:
    fail("Type Error: arguments to '" & e.fieldName &
         "' must be a struct literal: {name: value, ...}", e.dotArg.span)
  let bound = tc.bindPayloadFields(mem.name, params, e.dotArg, e.span)
  failIfNotReceiverType(params, bound, recvT, shown, mem.name)
  setCall(semLayer, e, Expr(span: e.span, kind: exkCall,
                            args: @[e.receiver] & bound,
                            callee: Expr(span: e.span, kind: exkVar,
                                         name: e.fieldName)))
  let ret = substType(mem.fnReturnType, subs)   # no `->` is `-> void` (R5)
  if ret == nil: Type(span: e.span, kind: tkNamed, name: "void") else: ret

proc asInterfaceCall(tc: var TypeChecker, e: Expr, recvT: Type): Type =
  ## `a.noise` where `a` is an interface value — resolved against the CONTRACT,
  ## which is all the callee knows about its argument.
  ##
  ## The contract is also the whole of what is reachable: a member the concrete
  ## object happens to have but the interface does not declare is not callable
  ## here, because nothing at this site knows which object it was handed.
  if recvT == nil or recvT.kind != tkNamed: return nil
  if not tc.ifaceDecls.hasKey(recvT.name): return nil
  let iface = tc.ifaceDecls[recvT.name]
  for mem in iface.ifaceMembers:
    if mem == nil or mem.kind != dkFn or mem.name != e.fieldName: continue
    return tc.bindIfaceCall(e, recvT, mem)
  # The receiver IS an interface, so a name the contract lacks is an error
  # here rather than something for a later arm to try.
  var names: seq[string]
  for mem in iface.ifaceMembers:
    if mem != nil and mem.kind == dkFn: names.add(mem.name)
  fail("Type Error: interface " & recvT.name & " declares no '" & e.fieldName &
       "' — it requires: " & names.join(", ") &
       " (a member the concrete object has but the contract does not is not " &
       "reachable through the interface)", e.span)

proc namesActorOnly(tc: TypeChecker, name: string): bool =
  ## Does `name` mean ONLY something declared in an actor here: no top-level
  ## fn of this module carries it? A name is the actor's inside that actor and
  ## the module's own fn everywhere else; the actor tables alone decided, so a
  ## local `size` was refused because an imported actor had a member `size`
  ## (audit M16).
  # `declaresFn` reads the module's own top-level decls: an actor's handlers
  # and members are filed in `topLevelFnDecl` too, so that table cannot say.
  (tc.actorHandlerOwner.hasKey(name) or tc.actorMemberOwner.hasKey(name)) and
    not tc.module.declaresFn(name)

proc checkActorCall(tc: var TypeChecker, e: Expr, name: string) =
  ## A call naming something declared in an actor (A24). An `on` handler is
  ## a message and is sent, never called (TK-AC03); a member `fn` runs on the
  ## actor's thread, so only that actor's own code calls it (TK-AC04). A
  ## call that may stand is recorded, so each backend prints the member's
  ## proc with `self` passed on.
  if name == "": return
  # An object's own member, called bare from another: it may write any field.
  if name in tc.objectMemberFns: tc.forgetStates("self")
  let members = tc.actorMemberOwner.getOrDefault(name)
  let handlers = tc.actorHandlerOwner.getOrDefault(name)
  # Inside an actor, its OWN member: whichever other actor also has one.
  if tc.currentActor != "" and tc.currentActor in members:
    semLayer.markActorMember(e, tc.currentActor, name)
    # The member may write any field: what was known of its state ends here.
    # Whether a guard on one does (audit T3), `arm_subject` asks of the member.
    tc.forgetStates("self")
    return
  let ownHandler = tc.currentActor != "" and tc.currentActor in handlers
  if not ownHandler and not tc.namesActorOnly(name): return
  if handlers.len > 0 and (ownHandler or members.len == 0):
    let owner = if ownHandler: tc.currentActor else: handlers[0]
    fail(dcAcHandlerCalled, "'" & name & "' is a message handler of actor '" &
         owner & "' — send it: `" & owner & " send " & name & " {...}`", e.span)
  let owner = members[0]
  fail(dcAcMemberOutside, "'" & name & "' is a member fn of actor '" &
       owner & "', so only " & owner & "'s own handlers and fns may call " &
       "it. Fix: send " & owner & " a message whose handler calls it", e.span)

proc failIfNoSuchMember(tc: TypeChecker, e: Expr, recvT: Type) =
  ## `y.bump` on an object that declares no `bump`, where no fn of the module
  ## or of an import takes it either. The name was found because ANOTHER
  ## object declares a member of it (two modules' `Counter`s: a's has `bump`,
  ## b's has not), and the call went to the backends, which had nothing to
  ## call (audit, class B). The receiver's own type decides.
  if recvT == nil or recvT.kind != tkNamed: return
  let obj = tc.objDecls.getOrDefault(recvT.name)
  if obj == nil or findObjectMember(obj, e.fieldName) != nil: return
  if tc.module.declaresFn(e.fieldName) or tc.importedSigs.hasKey(e.fieldName): return
  fail("Type Error: " & typeName(recvT) & " has no field or member '" &
       e.fieldName & "' (another object declares one; this one does not)",
       e.span)

proc asRenamedFn(tc: var TypeChecker, e: Expr, recvT: Type): Type =
  ## `x.hxSet` for an `import hx {set -> hxSet}`: the call of `hx::set`.
  let callee = renamedImport(tc.module, e.fieldName)
  if callee == nil: return nil
  callee.span = e.span
  if e.dotArg == nil:
    let bc = Expr(span: e.span, kind: exkCall, args: @[e.receiver], callee: callee)
    setCall(semLayer, e, bc)
    return tc.synthesize(bc)
  let mc = tc.synthMethodCall(callKey(callee), e.receiver, recvT, e.dotArg, e.span)
  mc.callee = callee
  setCall(semLayer, e, mc)
  semLayer.typeFor(mc)

proc receiverSideHint(tc: TypeChecker, fnName: string, p: Param): string

proc takesReceiverAsSelf(tc: TypeChecker, e: Expr, recvT: Type): bool =
  ## Is `b.name` a member of the object `b` is? Then the receiver is its
  ## `self` and nothing else was given. A member that takes more is refused
  ## here, short of THAT argument, not of `self` (#265), and shown the form
  ## that works: `{count: 7} b.grow` put its payload on the wrong side.
  if recvT == nil or recvT.kind != tkNamed or not tc.objDecls.hasKey(recvT.name):
    return false
  let m = findObjectMember(tc.objDecls[recvT.name], e.fieldName)
  if m == nil: return false
  for p in m.fnParams:
    if p.name != "self":
      fail("Type Error: call to '" & e.fieldName & "' is missing required field '" &
           p.name & ": " & typeName(p.typ) & "'" &
           tc.receiverSideHint(e.fieldName, Param(name: "self", typ: recvT)), e.span)
  true

proc asFnByName(tc: var TypeChecker, e: Expr, recvT: Type): Type =
  ## Not a field: `x.name` resolves to a fn by LOOKUP rather than syntax.
  ## `.fn {args}` is the method form (receiver first, args fill the rest);
  ## bare `.fn` is a whitespace call with the receiver as the payload.
  if not tc.fnSigs.hasKey(e.fieldName): return tc.asRenamedFn(e, recvT)
  if tc.namesActorOnly(e.fieldName) and e.fieldName notin tc.objectMemberFns:
    # Neither has a receiver: a handler is sent, a member is `{...} name`.
    let owners = tc.actorMemberOwner.getOrDefault(e.fieldName) &
                 tc.actorHandlerOwner.getOrDefault(e.fieldName)
    fail(dcAcMemberOutside, "'" & e.fieldName & "' is declared in actor '" &
         owners[0] & "' and takes no receiver. Fix: " &
         (if tc.actorMemberOwner.hasKey(e.fieldName):
            "call it as `{...} " & e.fieldName & "` from the actor's own code"
          else: "send it: `" & owners[0] & " send " & e.fieldName & " {...}`"),
         e.span)
  tc.failIfNoSuchMember(e, recvT)
  tc.recordMemberCall(e, recvT)
  # `o.a.stop`: the receiver's own member, though it is given nothing. Called as
  # a bare name it was whichever `stop` the module saw last (A220).
  let given = if e.dotArg == nil and tc.takesReceiverAsSelf(e, recvT):
                Expr(span: e.span, kind: exkStruct)
              else: e.dotArg
  if given != nil:
    let mc = tc.synthMethodCall(e.fieldName, e.receiver, recvT, given, e.span)
    setCall(semLayer, e, mc)
    return semLayer.typeFor(mc)
  let bc = Expr(span: e.span, kind: exkCall, args: @[e.receiver],
                callee: Expr(span: e.span, kind: exkVar, name: e.fieldName))
  setCall(semLayer, e, bc)
  tc.synthesize(bc)

proc poolOpNamed(member: string): Option[PoolOpKind] =
  ## The pool operation a member name spells (`acquire`, `release`, `read`,
  ## `write`, `addr`, `address`), or none for any other member.
  case member
  of "acquire": some(poAcquire)
  of "release": some(poRelease)
  of "read": some(poRead)
  of "write": some(poWrite)
  of "addr": some(poAddr)
  of "address": some(poAddress)
  else: none(PoolOpKind)

proc poolOpArg(tc: var TypeChecker, e: Expr, qualified: string,
               p: Param): Expr =
  ## The payload value that feeds param `p`, checked against its type. By
  ## NAME — `{h: …, value: …}` — and a lone unnamed `{b.value}` still feeds
  ## a one-param op, as it always has for `release`.
  let pay = e.dotArg
  var v: Expr = nil
  if pay != nil and pay.kind == exkStruct:
    for f in pay.fields:
      if f.name == p.name: v = f.value
    if v == nil and pay.fields.len == 1 and
       tc.sigOf(qualified).params.len == 1:
      v = pay.fields[0].value
  if v == nil:
    fail("Type Error: '" & qualified & "' needs `" & p.name & "`: `" &
         qualified & " {" & p.name & ": …}`", e.span)
  var got: Type
  tc.withExpected(p.typ):       # a generic element's arguments come from it
    got = tc.synthesize(v)
  if got != nil and not tc.compatible(got, p.typ):
    let why = if p.name == "h": " — a pool's handle belongs to that pool"
              else: ""
    fail("Type Error: '" & qualified & "' expects " & p.name & ": " &
         typeName(p.typ) & " but got " & typeName(got) & why, v.span)
  v

proc failIfAddrOfCheckedCell(tc: TypeChecker, e: Expr, elem: Type,
                             op: string) =
  ## Hardware or an extern fills the bytes `addr` or `address` hands out, and
  ## nothing checks them against an invariant (TK-TY31).
  if elem == nil or elem.kind != tkNamed or
     elem.name notin tc.typeDeclsByName: return
  for member in tc.typeDeclsByName[elem.name].typeMembers:
    if member.kind == dkExpr:
      fail(dcTyPoolAddrInvariant, "'" & elem.name & "' carries an " &
           "invariant, so a pool of it has no `" & op & "`: memory an extern " &
           "or a DMA transfer fills is never checked against it", e.span)

proc takesParam(sig: FnSig, name: string): bool =
  ## Does the signature declare a parameter called `name`?
  for p in sig.params:
    if p.name == name: return true

proc failIfPoolPayloadStray(e: Expr, qualified: string, sig: FnSig) =
  ## A payload field no param of the op takes: anything handed to `acquire`,
  ## or a name `write` / `read` / … does not have.
  let pay = e.dotArg
  if sig.params.len == 0 and pay != nil and
     (pay.kind != exkStruct or pay.fields.len > 0):
    fail("Type Error: '" & qualified & "' takes nothing", e.span)
  if pay == nil or pay.kind != exkStruct or sig.params.len < 2: return
  for f in pay.fields:
    if not sig.takesParam(f.name):
      fail("Type Error: '" & qualified & "' has no `" & f.name & "`",
           f.value.span)

proc operand(args: seq[Expr], i: int): Expr =
  ## The `i`th argument, or nil when the call has fewer.
  if i < args.len: args[i] else: nil

proc asPoolOp(tc: var TypeChecker, e: Expr, op: PoolOpKind,
              qualified: string): Type =
  ## `Pool.op {...}` becomes an `exkPoolOp` in the semantic layer — its own
  ## node, so no pass mistakes it for a call to a fn of the member's name and
  ## no backend looks it up in a list. Its operands are the payload's own
  ## nodes, so every walk of the tree still reaches them.
  let sig = tc.sigOf(qualified)
  failIfPoolPayloadStray(e, qualified, sig)
  var args: seq[Expr]
  for p in sig.params: args.add tc.poolOpArg(e, qualified, p)
  if op in {poAddr, poAddress}:
    # the element type is the one `write` takes
    let elem = tc.sigOf(e.receiver.refName & ".write").params[1].typ
    tc.failIfAddrOfCheckedCell(e, elem, if op == poAddr: "addr" else: "address")
  let node = Expr(span: e.span, kind: exkPoolOp, poolOp: op,
                  poolRef: e.receiver, poolHandle: args.operand(0),
                  poolValue: args.operand(1))
  setCall(semLayer, e, node)
  semLayer.setType(node, sig.ret)
  sig.ret

proc slabOpNamed(name: string): Option[SlabOpKind] =
  ## The operation a `Slab.name` spells, if it is one.
  case name
  of "new": some(soNew)
  of "free": some(soFree)
  of "live": some(soLive)
  of "reset": some(soReset)
  of "count": some(soCount)
  of "get": some(soGet)
  of "set": some(soSet)
  else: none(SlabOpKind)

proc slabHoldsRecord(tc: TypeChecker, d: Decl): bool =
  ## Is the element a record with fields — one `{...}` constructs? A generic
  ## record's application is one too: `slab Ints = Link[int, IntsRef]`.
  let elem = d.slabElem
  if elem.kind == tkApp:
    return elem.base != nil and elem.base.kind == tkNamed and
           tc.typeGenerics.hasKey(elem.base.name) and tc.fieldsOf(elem).len > 0
  let rec = tc.resolve(elem)
  elem.kind == tkNamed and
    (tc.objDecls.hasKey(elem.name) or
     (rec != nil and rec.kind == tkRecord and rec.fields.len > 0))

proc constructElement(pay: Expr, elem: Type): Expr =
  ## `{...}` as a construction of the slab's element, `{...} Node`, so it is
  ## checked, mangled and emitted as one (a bare record literal would be
  ## emitted as an anonymous record, which no backend converts). A generic
  ## element is constructed by its base name, `{...} Link`; the caller
  ## checks it under the element's type, which supplies the type arguments.
  let name = if elem.kind == tkApp: elem.base.name else: elem.name
  result = Expr(span: pay.span, kind: exkCall, args: @[pay],
                callee: Expr(span: pay.span, kind: exkVar, name: name))
  ensureId(result)
  ensureId(result.callee)

proc slabSetRecord(tc: TypeChecker, e: Expr, d: Decl) =
  ## `Nodes.set {r, value: {data: 2, ...}}`: a bare record literal for a
  ## record element is that element's construction, as `new`'s payload is.
  if e.dotArg == nil or e.dotArg.kind != exkStruct or not tc.slabHoldsRecord(d):
    return
  for i in 0 ..< e.dotArg.fields.len:
    let v = e.dotArg.fields[i].value
    if e.dotArg.fields[i].name == "value" and v != nil and v.kind == exkStruct:
      e.dotArg.fields[i].value = constructElement(v, d.slabElem)

proc slabNewValue(tc: var TypeChecker, e: Expr, d: Decl): Expr =
  ## `Nodes.new {data: 1, next: none}`: the payload IS the new cell's
  ## construction, so it becomes one in the tree — `{...} Node` — checked as
  ## any construction is (a field left out is TK-TY16; `none` fills a `T?`),
  ## and mangled and emitted as one. An element without fields of its own
  ## (`slab Ints = int`, a sum) takes its value as `{value: v}`.
  let pay = e.dotArg
  let q = e.receiver.refName & ".new"
  if pay == nil or pay.kind != exkStruct:
    fail("Type Error: '" & q & "' takes the new cell's value: `" & q &
         " {field: ...}`", e.span)
  let elem = d.slabElem
  if tc.slabHoldsRecord(d):
    let ctor = constructElement(pay, elem)
    e.dotArg = ctor
    tc.withExpected(elem):
      discard tc.synthesize(ctor)
    return ctor
  if pay.fields.len != 1 or pay.fields[0].name != "value":
    fail("Type Error: '" & q & "' takes the new cell's value as `" & q &
         " {value: ...}` — a " & typeName(elem) & " has no fields to name",
         e.span)
  let v = pay.fields[0].value
  var got: Type
  tc.withExpected(elem):
    got = tc.synthesize(v)
  if not tc.compatible(got, elem):
    fail("Type Error: '" & q & "' holds " & typeName(elem) & " but got " &
         typeName(got), v.span)
  v

proc asSlabOp(tc: var TypeChecker, e: Expr): Type =
  ## `Slab.op {...}` becomes an `exkSlabOp` in the semantic layer, as a pool
  ## operation becomes an `exkPoolOp` — its own node, its operands the
  ## payload's own nodes, so every walk of the tree still reaches them.
  let d = semLayer.slabNames.getOrDefault(e.receiver.refName, nil)
  let op = slabOpNamed(e.fieldName)
  if d == nil or op.isNone:
    fail("Type Error: a slab has no '" & e.fieldName & "' — it takes new, " &
         "free, live, get, set, reset and count", e.span)
  var arg, value: Expr = nil
  var ret: Type
  if op.get == soNew:
    value = tc.slabNewValue(e, d)
    let rref = tc.namedType(refTypeName(d), e.span)
    ret = if d.slabStorage == ssFixed:
            Type(span: e.span, kind: tkApp, args: @[rref],
                 base: Type(span: e.span, kind: tkNamed, name: "?"))
          else: rref
  else:
    let qualified = d.name & "." & e.fieldName
    let sig = tc.sigOf(qualified)
    failIfPoolPayloadStray(e, qualified, sig)
    if op.get == soSet: tc.slabSetRecord(e, d)
    var args: seq[Expr]
    for p in sig.params: args.add tc.poolOpArg(e, qualified, p)
    arg = args.operand(0)
    value = args.operand(1)
    ret = sig.ret
  let node = Expr(span: e.span, kind: exkSlabOp, slabOp: op.get,
                  slabRef: e.receiver, slabArg: arg, slabValue: value)
  setCall(semLayer, e, node)
  semLayer.setType(node, ret)
  ret

proc asSlabDeref(tc: var TypeChecker, e: Expr, slab: Decl): Type =
  ## `r.data`: a field of the cell `r` names, typed from the slab's element.
  ## lowering_slab routes the access through the checked cell, for a read
  ## and a write alike.
  let fields = tc.fieldsOf(tc.resolve(slab.slabElem))
  for f in fields:
    if f.name == e.fieldName:
      semLayer.markSlabDeref(e, slab)
      return f.typ
  let refWord = if slab.slabArena != "":
                  arenaRefName(slab.slabArena) & "[" & typeName(slab.slabElem) & "]"
                else: refTypeName(slab)
  fail("Type Error: a " & refWord & " names a " &
       typeName(slab.slabElem) & ", which has no field '" & e.fieldName & "'",
       e.span)

# --- arenas (slab proposal §9) ------------------------------------------------
#
# An arena is one lifetime over a slab per element type: `Frame.new {value: v}`
# puts `v` in the arena's slab for v's type — made here the first time a `new`
# or a reference names that type, and registered as a slab, so lowering,
# ownership and every backend treat it as one (tuck.nim appends it to the
# arena's module once the program is checked). `live`, `get` and `set` take
# a reference and reach the slab its type names; `reset` resets them all.

proc primitiveBytes(name: string): int =
  case name
  of "u8", "i8", "bool": 1
  of "u16", "i16": 2
  of "u32", "i32", "f32": 4
  of "str", "Seq": 16
  else: 8

proc byteSize(tc: var TypeChecker, t: Type, depth = 0): int

proc fieldBytes(tc: var TypeChecker, fields: seq[FieldDef], depth: int): int =
  ## A record's fields, each rounded up to 8.
  for f in fields: result += (tc.byteSize(f.typ, depth + 1) + 7) div 8 * 8

proc appBytes(tc: var TypeChecker, r: Type, depth: int): int =
  ## `?T` / `!T`, `Array[N, T]`, `Seq[T]`, a reference.
  if isWrapper(r): return 8 + tc.byteSize(r.args[0], depth + 1)
  if r.base.kind == tkNamed and r.base.name == "Array" and r.args.len == 2 and
     r.args[0].kind == tkNamed and r.args[0].name.allCharsInSet(Digits):
    return parseInt(r.args[0].name) * tc.byteSize(r.args[1], depth + 1)
  if r.base.kind == tkNamed and r.base.name == "Seq": return 16
  8

proc byteSize(tc: var TypeChecker, t: Type, depth = 0): int =
  ## What a value of `t` charges an arena's `[size: N]` budget: the same on
  ## every backend, by fixed rules rather than any host's layout (an Odin
  ## `[dynamic]` header is 40 bytes, a Nim or D one 16, and a budget must run
  ## out at the same `new` everywhere). Primitives their width; a `str`, a
  ## `Seq` or a reference its header (16, 16, 8); `?T` and `!T` the value and
  ## a word; `Array[N, T]` N of them; a record its fields, each rounded up to
  ## 8; a sum a word and its largest payload.
  if t == nil or depth > 16: return 8
  let r = tc.resolve(t)
  if r == nil: return 8
  case r.kind
  of tkNamed: return primitiveBytes(r.name)
  of tkApp: return tc.appBytes(r, depth)
  of tkRecord: return tc.fieldBytes(r.fields, depth)
  of tkSum:
    for v in r.variants: result = max(result, tc.fieldBytes(v.fields, depth))
    return 8 + result
  of tkTuple, tkFunc, tkUnion, tkEffect, tkRename: return 8

proc arenaSlabFor(tc: var TypeChecker, arena: Decl, elem: Type, span: Span): Decl =
  ## The arena's slab for values of `elem`, made the first time it is named.
  if elem == nil or isFlexible(elem) or elem.kind notin {tkNamed, tkApp} or
     (elem.kind == tkNamed and elem.name.startsWith(NamedTypeParamPrefix)):
    fail("Type Error: arena '" & arena.name & "' holds values of a type it " &
         "can name — bind the value with one first (`let h = {...} Header`)" &
         (if elem != nil: ", not " & typeName(elem) else: ""), span)
  let name = arenaSlabName(arena.name, elem)
  result = semLayer.slabNames.getOrDefault(name, nil)
  if result != nil and result.slabArena == "":
    fail("Type Error: arena '" & arena.name & "' keeps its " & typeName(elem) &
         " cells in a slab named '" & name & "', and the program declares a " &
         "slab of that name — rename the slab", result.span)
  if result != nil: return
  result = Decl(span: arena.span, kind: dkSlab, name: name,
                slabElem: deepCopy(elem), slabStorage: ssChunked,
                slabLeaksOk: true, slabOwner: arena.arenaOwner,
                slabArena: arena.name, slabCost: 8 + tc.byteSize(elem))
  result.id = newNodeId()     # a declaration like any other (assertTreeIds)
  semLayer.slabNames[name] = result

proc arenaRefType(tc: var TypeChecker, arena: Decl, elem: Type, span: Span): Type =
  ## `FrameRef[T]`.
  Type(span: span, kind: tkApp, args: @[elem],
       base: tc.namedType(arenaRefName(arena.name), span))

proc arenaOperand(e: Expr, field, op: string): Expr =
  ## The payload field an arena operation reads, by name.
  if e.dotArg != nil and e.dotArg.kind == exkStruct:
    for f in e.dotArg.fields:
      if f.name == field: return f.value
  fail("Type Error: '" & e.receiver.refName & "." & op & "' needs `" & field &
       "`: `" & e.receiver.refName & "." & op & " {" & field & ": …}`", e.span)

proc arenaRefOperand(tc: var TypeChecker, e: Expr, arena: Decl): (Expr, Decl) =
  ## `{r: …}`: the reference, and the slab its element type names.
  let r = arenaOperand(e, "r", e.fieldName)
  let t = tc.synthesize(r)
  if arenaOfRefType(t) != arena:
    fail("Type Error: '" & arena.name & "." & e.fieldName & "' expects r: " &
         arenaRefName(arena.name) & "[T] but got " & typeName(t), r.span)
  (r, tc.arenaSlabFor(arena, t.args[0], r.span))

proc arenaNew(tc: var TypeChecker, e: Expr, arena: Decl): (Expr, Type) =
  ## `Frame.new {value: v}`: a cell of the arena's slab for v's type.
  let v = arenaOperand(e, "value", "new")
  let t = tc.synthesize(v)
  let slab = tc.arenaSlabFor(arena, t, v.span)
  let node = Expr(span: e.span, kind: exkSlabOp, slabOp: soNew, slabValue: v,
                  slabRef: Expr(span: e.span, kind: exkSlabRef, refName: slab.name))
  let rref = tc.arenaRefType(arena, t, e.span)
  let ret = if arena.arenaSize > 0 or arena.arenaSizeText != "":
              Type(span: e.span, kind: tkApp, args: @[rref],
                   base: Type(span: e.span, kind: tkNamed, name: "?"))
            else: rref
  (node, ret)

proc arenaCellOp(tc: var TypeChecker, e: Expr, arena: Decl,
                 op: SlabOpKind): (Expr, Type) =
  ## `live`, `get` and `set` on the cell a reference names.
  let (r, slab) = tc.arenaRefOperand(e, arena)
  var value: Expr = nil
  var ret = slab.slabElem
  if op == soLive: ret = Type(span: e.span, kind: tkNamed, name: "bool")
  if op == soSet:
    value = arenaOperand(e, "value", "set")
    var got: Type
    tc.withExpected(slab.slabElem):
      got = tc.synthesize(value)
    if not tc.compatible(got, slab.slabElem):
      fail("Type Error: '" & arena.name & ".set' expects value: " &
           typeName(slab.slabElem) & " but got " & typeName(got), value.span)
    ret = Type(span: e.span, kind: tkNamed, name: "void")
  (Expr(span: e.span, kind: exkSlabOp, slabOp: op, slabArg: r, slabValue: value,
        slabRef: Expr(span: e.span, kind: exkSlabRef, refName: slab.name)), ret)

proc asArenaOp(tc: var TypeChecker, e: Expr): Type =
  ## `Frame.new {value: v}`, `Frame.live/get/set {r, …}`, `Frame.reset`.
  let arena = semLayer.arenaNames.getOrDefault(e.receiver.refName, nil)
  var node: Expr
  case e.fieldName
  of "new": (node, result) = tc.arenaNew(e, arena)
  of "live": (node, result) = tc.arenaCellOp(e, arena, soLive)
  of "get": (node, result) = tc.arenaCellOp(e, arena, soGet)
  of "set": (node, result) = tc.arenaCellOp(e, arena, soSet)
  of "reset":
    node = Expr(span: e.span, kind: exkArenaReset, arenaRef: e.receiver)
    result = Type(span: e.span, kind: tkNamed, name: "void")
  else:
    fail("Type Error: an arena has no '" & e.fieldName & "' — it takes new, " &
         "live, get, set and reset (no per-cell free: `reset` frees it all)",
         e.span)
  setCall(semLayer, e, node)
  semLayer.setType(node, result)

proc asStorageOp(tc: var TypeChecker, e: Expr): Type =
  ## `Slab.op {...}` or `Arena.op {...}`; nil for any other receiver.
  if e.receiver == nil: nil
  elif e.receiver.kind == exkSlabRef: tc.asSlabOp(e)
  elif e.receiver.kind == exkArenaRef: tc.asArenaOp(e)
  else: nil

proc staticCallee(e: Expr): string =
  ## What `Owner.member` is lowered to a call of: an actor's built-in member
  ## has a name no fn of the program's can have (#315).
  if e.receiver.kind == exkActorRef and e.fieldName in ActorWaits:
    actorBuiltin(e.fieldName)
  else: e.fieldName

proc asStaticMemberCall(tc: var TypeChecker, e: Expr): Type =
  ## `Pool.acquire` / `Pool.release {v}` (spec 7.2) — a STATIC member call on a
  ## singleton type, the way `StaticClass.method` reads elsewhere. The receiver
  ## is the pool ITSELF, not a value whose type carries the fn, so the signature
  ## is registered under `Owner.member` (collectPoolSigs).
  ##
  ## NOT qualification. Module qualification is `::` — a separate token
  ## (tkColonColon) producing exkQualified with a modulePath. This `.` is
  ## ordinary field-access syntax whose receiver happens to name a type. The
  ## proc was called asQualifiedMemberCall, which read as though the two were
  ## the same mechanism; they are not, and never were.
  # Pools and ACTORS both. An actor contributes `<Actor>.waitUntil` the same
  # way a pool contributes `<Pool>.acquire` (typecheck_collect), so one path
  # serves both and neither is special-cased by name.
  let storage = tc.asStorageOp(e)
  if storage != nil: return storage
  if e.receiver == nil or e.receiver.kind notin {exkPoolRef, exkActorRef}:
    return nil
  let qualified = e.receiver.refName & "." & e.fieldName
  if not tc.fnSigs.hasKey(qualified): return nil
  if e.receiver.kind == exkPoolRef:
    let op = poolOpNamed(e.fieldName)
    if op.isSome: return tc.asPoolOp(e, op.get, qualified)
  let extra = unwrapSingleField(e.dotArg)
  # The argument was never checked against the declared param: `Cells.release
  # {42}` passed, and so did releasing one pool's handle into another. The
  # signature has always said what it wants — nothing asked it.
  let sig = tc.sigOf(qualified)
  if extra != nil and sig.params.len == 1:
    let got = tc.synthesize(extra)
    if got != nil and not tc.compatible(got, sig.params[0].typ):
      let why =
        if e.receiver.kind == exkPoolRef:
          " — a pool's handle belongs to that pool"
        else: ""
      fail("Type Error: '" & qualified & "' expects " &
           typeName(sig.params[0].typ) & " but got " & typeName(got) & why,
           e.span)
  let args = if extra != nil: @[e.receiver, extra] else: @[e.receiver]
  setCall(semLayer, e, Expr(span: e.span, kind: exkCall, args: args,
                            callee: Expr(span: e.span, kind: exkVar,
                                         name: staticCallee(e))))
  sig.ret

proc genericFnSigSig(tc: TypeChecker, name: string, args: seq[Type],
                     sp: Span): FnSig =
  ## `Mapper[int, str]`'s concrete signature: substitute the fnsig's own
  ## declared generics (`fnSigGenerics[name]`) with the SLOT's own type args
  ## directly — known outright from where the slot is declared, unlike an
  ## ordinary generic call's params, which infer bindings from arguments.
  let gs = tc.fnSigGenerics[name]
  if gs.len != args.len:
    fail("Type Error: '" & name & "' takes " & $gs.len &
         " type argument(s), got " & $args.len, sp)
  var b = initTable[string, Type]()
  for i in 0 ..< gs.len: b[gs[i]] = args[i]
  let base = tc.sigOf(name)
  var params: seq[Param]
  for p in base.params:
    params.add(Param(name: p.name, typ: substType(p.typ, b), span: p.span))
  (params, substType(base.ret, b), newSeq[string](), base.effects,
   base.resources, base.errTypes)

proc namesAFnSig*(tc: TypeChecker, slotT: Type): bool =
  ## Does this type represent a callable slot, either a named `fnsig` or a
  ## first-class function value?
  if slotT == nil: return false
  if slotT.kind == tkFunc: return true
  if slotT.kind == tkNamed: return slotT.name in tc.fnSigNames
  if slotT.kind == tkApp and slotT.base != nil and slotT.base.kind == tkNamed:
    return slotT.base.name in tc.fnSigNames
  false

proc checkThroughFnSig(tc: var TypeChecker, slotT: Type, call: Expr): Type =
  ## A call THROUGH a slot whose type is a `fnsig` NAME — bare (`Adder`) or
  ## generic-instantiated (`Mapper[int, str]`): validate the arguments
  ## against the named signature and yield its return type. nil when the slot
  ## names no signature, so the caller can decide what an untyped slot means.
  ## Shared by both spellings of the same operation — `{args} c.op`
  ## (asIndirectCall) and `c.op.invoke {args}` (asSlotInvoke).
  var name = ""
  var sig: FnSig
  if slotT != nil and slotT.kind == tkNamed and slotT.name in tc.fnSigNames:
    name = slotT.name
    # Two imports can each export a `fnsig` of this name: the bare name is then
    # given up (addBare), so the slot's type names no single signature and the
    # table lookup raised KeyError (audit M9). A type carries its NAME, not its
    # module, so which `Op` this slot holds cannot be told; say so, once.
    if not tc.fnSigs.hasKey(name):
      fail("Type Error: a call through a slot of type '" & name & "' cannot " &
           "pick a signature — two imports each declare `fnsig " & name & "`. " &
           "A type is known here by its name alone, so the slot cannot say which. " &
           "Fix: call it from a module that imports only one of them", call.span)
    sig = tc.sigOf(name)
  elif slotT != nil and slotT.kind == tkApp and slotT.base != nil and
       slotT.base.kind == tkNamed and slotT.base.name in tc.fnSigNames and
       tc.fnSigGenerics.hasKey(slotT.base.name):
    name = slotT.base.name
    sig = tc.genericFnSigSig(name, slotT.args, slotT.span)
  else:
    return nil
  var bindings = initTable[string, Type]()
  tc.checkCallArgs(name, sig, call, bindings)
  semLayer.markSlotCall(call, sig.effects)
  sig.ret

proc invokeArgs(tc: var TypeChecker, e: Expr): seq[Expr] =
  ## The braced payload of `slot.invoke {a, b}`, synthesized. Empty for a
  ## nullary invoke.
  if e.dotArg == nil: return @[]
  if e.dotArg.kind != exkStruct:
    fail("Type Error: invoke arguments must be a struct literal: " &
         "slot.invoke {a, b}", e.dotArg.span)
  discard tc.synthesize(e.dotArg)
  @[e.dotArg]

proc asSlotInvoke(tc: var TypeChecker, e: Expr): Type =
  ## `slot.invoke {args}` — a call through a baked fn slot. A slot typed by a
  ## `fnsig` is checked against that signature; an untyped one is rejected.
  if e.fieldName != "invoke": return nil
  let slotT = tc.resolve(tc.synthesize(e.receiver))
  let call = Expr(span: e.span, kind: exkCall, callee: e.receiver,
                  args: tc.invokeArgs(e))
  setCall(semLayer, e, call)
  result = tc.checkThroughFnSig(slotT, call)
  # A BARE FN REFERENCE — `:twice .invoke {n: 21}` — is not a fnsig NAME. The
  # checker resolves `:twice` straight to a tkFunc carrying the signature, so
  # checkThroughFnSig (which looks a name up in fnSigNames) answers nil for
  # it and the invoke typed as Unknown. Nim and Odin infer the local from its
  # initialiser and never noticed; D declares one and refused. The signature
  # is right there on the type, so read it.
  if result == nil and slotT != nil and slotT.kind == tkFunc:
    result = tc.checkFnValueCall(slotT, call)
  if result == nil:
    fail("Type Error: value before '.invoke' is not a callable function slot",
         e.span)

type Diag = tuple[code: DiagCode, msg: string]
  ## A diagnostic under construction: the code to look up, and what to say.
  ## An empty msg means "nothing definite enough to report".

proc isOpenReceiver(t: Type): bool =
  ## A receiver with no closed field surface: `Self` (the composer's type,
  ## not yet known inside a mixin body) or one of the checker's own
  ## intentionally-abstract sentinels. A missing field cannot be refused
  ## against these — there is nothing definite enough to report — so the
  ## access stays gradual instead of failing.
  if t == nil: return true
  if t.kind == tkNamed and t.name == "Self": return true
  isFlexible(t)

var typeHomes*: Table[string, string]
  ## Every type and object of the program, and the module that declares it. A
  ## name two modules declare is `mod::Name` in the tree already.

proc noteTypeHomes(mods: seq[tuple[name, path: string, m: Module]]) =
  typeHomes.clear()
  for (name, _, m) in mods:
    for d in m.decls:
      if d != nil and d.kind in {dkType, dkObject} and not isImportedCopy(d):
        typeHomes[d.name] = name

proc knowsType(tc: TypeChecker, name: string): bool =
  tc.typeDecls.hasKey(name) or tc.typeDeclsByName.hasKey(name) or
    tc.objDecls.hasKey(name)

proc notImportedMessage(tc: TypeChecker, e: Expr, recvT: Type): Diag =
  ## `s.p.x` where the type of `s.p` is declared in a module this one does not
  ## import (ruled 2026-12-26, #372: the import is a line the author writes).
  ## The program holds that module, or the value could not have come here.
  if recvT == nil or recvT.kind != tkNamed or tc.knowsType(recvT.name): return
  let home = typeHomes.getOrDefault(recvT.name)
  if home == "": return
  (dcTyNotImported, "`" & e.fieldName & "` is asked of a " & typeName(recvT) &
   ", a type of module `" & home & "`, which is not imported here. Fix: " &
   "`import " & home & "`")

proc typeParamsOf(d: Decl): seq[string] =
  ## The names `d` binds to types of its caller's, whatever a module calls its own.
  case d.kind
  of dkFn, dkTask: d.fnGenerics
  of dkType: d.generics
  of dkGroup: d.groupGenerics
  of dkActor: d.actorGenerics
  of dkFnSig: d.sigGenerics
  else: @[]

proc failIfSpellsForeign(tc: TypeChecker, written: Type, params: seq[string]) =
  ## `Seq[Room]` where another module of the program declares `Room` and this
  ## one does not import it.
  if written == nil: return
  if written.kind == tkNamed and written.name notin params and
     not tc.knowsType(written.name):
    let home = typeHomes.getOrDefault(written.name)
    if home != "":
      fail(dcTyNotImported, "`" & written.name & "` is a type of module `" &
           home & "`, which is not imported here. Fix: `import " & home & "`",
           written.span)
  for inner in written.children: tc.failIfSpellsForeign(inner, params)

proc failIfTypesNotImported(tc: TypeChecker, top: Decl, outer: seq[string] = @[]) =
  ## The types a declaration spells, in its signature and its bodies (A419).
  if top == nil: return
  let params = outer & typeParamsOf(top)
  for t in top.ownTypes: tc.failIfSpellsForeign(t, params)
  for body in top.ownExprs:
    for n in body.nodes:
      for t in n.writtenTypes: tc.failIfSpellsForeign(t, params)
  for d in top.childDecls: tc.failIfTypesNotImported(d, params)

proc missingFieldMessage(e: Expr, recvT: Type, fields: seq[FieldDef]): Diag =
  ## A resolved receiver has a closed field surface. Variant payload fields
  ## are checked before this helper; everything else missing is a real error.
  if isOpenReceiver(recvT): return (dcNone, "")
  (dcTyNoField, "no field '" & e.fieldName & "' on type " & typeName(recvT))

proc unresolvedFieldMessage(e: Expr, recvT: Type, fields: seq[FieldDef]): Diag =
  ## Why `x.name` resolved to nothing, most specific reason first.
  if e.dotArg != nil:
    # `.fn {args}` — the brace proves call intent (ruling 2026-07-23), so this
    # is an undeclared CALL, not a field read to fall through on.
    return (dcTyUndeclared,
            "'" & e.fieldName & "' is called with arguments here but is not " &
            "declared — a `.fn {args}` call needs a declared fn (add one, or " &
            "a `pending:` stub)" & spellingHint(e.fieldName))
  if isLiteralPayload(e.receiver):
    # The rewrite pass turned a bare literal receiver into the payload
    # `{value: n}` (`5.ms` is `{value: 5} .ms`), so by here BOTH lookups have
    # failed: no field of that record, and no fn in scope. Say both, and name
    # the likeliest cause — an unimported helper is how this reads in
    # practice. missingFieldMessage would instead describe a wrap the user
    # never wrote.
    return (dcTyUndeclared,
            "'" & e.fieldName & "' is neither a field of " & typeName(recvT) &
            " nor a fn in scope — a literal applied to a name wraps as that " &
            "payload, so `" & e.fieldName & "` must be a declared fn. Is an " &
            "`import` missing?" & spellingHint(e.fieldName))
  missingFieldMessage(e, recvT, fields)

proc failUnresolvedFieldAccess(tc: TypeChecker, e: Expr, recvT: Type,
                               fields: seq[FieldDef]) =
  ## `x.name` matched no field and no fn. Report the most specific reason —
  ## every arm of synthFieldAccess has already declined, so this is the end of
  ## the line and a vague message here is what the user is left with.
  ##
  ## Pick the diagnostic, then fail once.
  var d = tc.notImportedMessage(e, recvT)
  if d.msg == "": d = unresolvedFieldMessage(e, recvT, fields)
  if d.msg.len > 0: fail(d.code, d.msg, e.span)

proc syntacticFieldForm(tc: var TypeChecker, e: Expr): Type =
  ## The arms that read `x.name` from its SHAPE alone, before the receiver's
  ## type is known. First non-nil wins; nil means none of them claimed it.
  result = tc.asResultIntrospection(e)
  if result == nil: result = tc.asSlotInvoke(e)
  if result == nil: result = tc.asPostfixApplication(e)
  if result == nil: result = tc.asVariantConstruction(e)

proc asLengthOf(tc: var TypeChecker, e: Expr, recvT: Type): Type =
  ## `xs.len` / `s.len` — an `int`, by definition of the language.
  ##
  ## It was declared NOWHERE and typed `missing type`. It reached the right code
  ## anyway because each backend resolves a length independently (Nim's `.len`
  ## by UFCS, and isLenOnSized in the Odin and D emitters), so the gap only
  ## showed with --verify-stages — the same shape as a variant payload field
  ## having no type: gradual typing carrying an Unknown past a checker that
  ## should have known.
  ##
  ## Untyped is not harmless here. `let n = xs.len` made `n` Unknown, so every
  ## comparison, every piece of arithmetic and every argument built from a
  ## length went unchecked — and a length is the first thing any data
  ## structure is written on.
  ##
  ## An intrinsic rather than a `std/seq` declaration, for the same reason
  ## `xs[i]` is one: it is grammar, it must work without an import, and
  ## std/seq.tuck records why a `len` cannot live there at all (it collides
  ## with Nim's own seq internals inside tuck_rt.nim).
  if e.fieldName != "len" or e.dotArg != nil: return nil
  let t = tc.resolve(recvT)
  if t == nil: return nil
  if seqElem(t) == nil and not (t.kind == tkNamed and t.name in ["str", "string"]):
    return nil
  Type(span: e.span, kind: tkNamed, name: "int")

proc typedFieldForm(tc: var TypeChecker, e: Expr, recvT: Type,
                    fields: seq[FieldDef]): Type =
  ## The arms that need the receiver's TYPE. Order matters once: an interface
  ## receiver must resolve against its CONTRACT before asFnByName, which looks
  ## the bare name up in the flat signature table and would find whichever
  ## object declared one — rejecting the receiver ("expects Dog but got
  ## Animal"), or worse, silently picking the wrong object's member.
  result = tc.asPlainField(e, fields, recvT)
  if result == nil: result = tc.asLengthOf(e, recvT)
  if result == nil: result = tc.asVariantPayloadField(e, recvT)
  if result == nil: result = tc.asStaticMemberCall(e)
  if result == nil: result = tc.asInterfaceCall(e, recvT)
  if result == nil: result = tc.asBoundIfaceCall(e, recvT)
  if result == nil: result = tc.asFnByName(e, recvT)

const RegisterWidth = 32
  ## Bits in a memory-mapped register. Not declared per register today — the
  ## targets §8.1 names (STM32, RP2040, Cortex-M generally) are 32-bit MMIO,
  ## and the Nim backend's registerMMIO macro assumes it. If a register ever
  ## needs another width, this becomes an attribute rather than a constant.

# === REGISTERS / MMIO (spec 8.1) ===========================================
# A `register` type maps named bit ranges onto a hardware word. Self-contained
# bit arithmetic plus the [read]/[write] permission check — the only
# per-field permission rule in the checker that comes from a DECLARATION
# rather than from flow.

proc regBits(f: FieldDef): tuple[lo, hi: int, ok: bool] =
  ## The bit range a register field occupies. The parser keeps it in the
  ## field's type NAME — "bit 0" or "bits 3..7" — so this is where that
  ## spelling gets turned back into numbers.
  if f.typ == nil or f.typ.kind != tkNamed: return (0, 0, false)
  let spec = f.typ.name.replace("bits ", "").replace("bit ", "").strip()
  try:
    if ".." in spec:
      let parts = spec.split("..")
      if parts.len != 2: return (0, 0, false)
      return (parseInt(parts[0].strip()), parseInt(parts[1].strip()), true)
    let one = parseInt(spec)
    return (one, one, true)
  except ValueError:
    return (0, 0, false)

proc parseBufferAddr(text: string): uint64 =
  ## `0x2000_F000` or a decimal address, as written.
  let t = text.replace("_", "")
  if t.len > 2 and t[0] == '0' and t[1] in {'x', 'X'}:
    uint64(parseHexInt(t))
  else:
    parseBiggestUInt(t)

proc bufferElemSize(d: Decl): int =
  ## Bytes per element of a buffer: 1, 2 or 4; 0 for anything else.
  if d.bufElem == nil or d.bufElem.kind != tkNamed: return 0
  case d.bufElem.name
  of "u8": 1
  of "u16": 2
  of "u32": 4
  else: 0

proc checkBufferDecl(d: Decl) =
  ## `buffer NAME: Array[N, T] [at ADDR]` (owner ruling 2026-11-23): what a
  ## DMA stream moves, at least one of it, and an address it can use.
  let size = bufferElemSize(d)
  if size == 0:
    fail(dcBfElem, "buffer '" & d.name & "': its elements must be u8, u16 or u32 " &
         "(what a DMA transfer moves)", d.span)
  if d.bufCount < 1:
    fail(dcBfCount, "buffer '" & d.name & "' holds no elements", d.span)
  if d.bufAt != "":
    let at = parseBufferAddr(d.bufAt)
    if at mod uint64(max(size, 4)) != 0:
      fail(dcBfAlign, "buffer '" & d.name & "' at " & d.bufAt & " is not " &
           $max(size, 4) & "-byte aligned", d.span)

proc checkRegisterDecl(d: Decl) =
  ## spec 8.1: a register's fields describe real hardware, so the layout has
  ## to be one the hardware could have — bits inside the register, and no two
  ## fields claiming the same bit.
  ##
  ## Neither was checked. `bit 99` emitted a mask no hardware has, and two
  ## fields overlapping meant writing one silently corrupted the other, which
  ## is exactly the datasheet-transcription slip a compiler should catch.
  ##
  ## An imported copy is checked in its origin module, so there are no bits
  ## left to validate here. Keeping the guard in this proc (rather than in
  ## checkDecl's flat dispatch) leaves that dispatch name every DeclKind.
  if isImportedCopy(d): return
  var owner: array[RegisterWidth, string]
  for f in d.regFields:
    let (lo, hi, ok) = regBits(f)
    if not ok: continue        # malformed spec — the parser reports its own
    if lo < 0 or hi >= RegisterWidth or lo > hi:
      fail(dcReBitRange,
           "register '" & d.name & "', field '" & f.name & "': bits " &
           $lo & ".." & $hi & " do not fit a " & $RegisterWidth &
           "-bit register (valid bits are 0.." & $(RegisterWidth - 1) & ")",
           f.span)
    for b in lo .. hi:
      if owner[b] != "":
        fail(dcReOverlap,
             "register '" & d.name & "': fields '" & owner[b] & "' and '" &
             f.name & "' both claim bit " & $b & " — writing one would " &
             "corrupt the other", f.span)
      owner[b] = f.name

proc registerFieldAccess(m: Module, regName, fieldName: string):
    tuple[found, canRead, canWrite: bool] =
  ## What a register field permits. No `[read]`/`[write]` attribute at all
  ## means both, which is how the corpus writes a plain field.
  for d in m.decls:
    if d == nil or d.kind != dkRegister or d.name != regName: continue
    for f in d.regFields:
      if f.name != fieldName: continue
      var sawRead, sawWrite = false
      for a in f.attrs:
        if a.name == "read": sawRead = true
        elif a.name == "write": sawWrite = true
      if not sawRead and not sawWrite: return (true, true, true)
      return (true, sawRead, sawWrite)
  (false, false, false)

proc actorFieldType(m: Module, actorName, fieldName: string): Type =
  ## An actor singleton's own declared field type (`Counter.total`) — nil
  ## if `actorName` names no actor, or that actor has no such field.
  for d in m.decls(dkActor):
    if d.name != actorName: continue
    for f in d.actorFields:
      if f.name == fieldName: return f.typ
  nil

proc registerFieldType(m: Module, regName, fieldName: string, span: Span): Type =
  ## A register field's type — matching what the generated accessor
  ## actually returns (genRegister/genDRegister's bitGetter/dBitGetter): a
  ## single `bit N` reads as `bool`, a `bits LO..HI` range reads as `u32`.
  ##
  ## Without this, `DAC_CR.EN` fell through synthVar's ordinary bare-name
  ## resolution — a register is a DECLARATION, not a local, fn or sum
  ## variant, so it silently became `unknownType`, the exact fallback
  ## `discard` was riding (see synthBareVariant). Harmless for Nim (no
  ## explicit type needed) and Odin (`:=` infers from the accessor call's
  ## own native return type), but D's "never `auto`, state the checker's
  ## type explicitly" policy turns it into a real failure: `let en =
  ## DAC_CR.EN` had no type to declare `en` with.
  for d in m.decls:
    if d == nil or d.kind != dkRegister or d.name != regName: continue
    for f in d.regFields:
      if f.name != fieldName: continue
      let (lo, hi, ok) = regBits(f)
      if not ok:
        fail("Type Error: malformed register field '" & regName & "." &
             fieldName & "", span)
        return nil
      return Type(span: span, kind: tkNamed,
                  name: (if lo == hi: "bool" else: "u32"))
  nil

proc failIfReadOnlyRegister(tc: TypeChecker, regName, fieldName: string,
                            sp: Span) =
  ## A WRITE to `regName.fieldName` — by a `..` step or by `=` — refused when
  ## the field is declared `[read]` (TK-RE01).
  let acc = registerFieldAccess(tc.module, regName, fieldName)
  if acc.found and not acc.canWrite:
    fail(dcReReadOnly,
         "register field '" & regName & "." & fieldName &
         "' is declared [read] — writing it is a compile error (spec " &
         "§8.1). On hardware the write is ignored or has an undocumented " &
         "side effect", sp)

proc checkRegisterChainWrite(tc: var TypeChecker, e: Expr) =
  ## Check if a chain step tries to write a read-only register field.
  if e == nil or e.kind != exkChain or e.base == nil or e.base.kind != exkRegisterRef:
    return
  for step in e.steps:
    if step.target == nil: continue
    tc.failIfReadOnlyRegister(e.base.refName, step.target.name, step.span)

proc checkRegisterFieldRead(tc: var TypeChecker, e: Expr) =
  ## Check if a field access tries to read a write-only register field.
  if e == nil or e.kind != exkField or e.receiver == nil or
     e.receiver.kind != exkRegisterRef: return
  let acc = registerFieldAccess(tc.module, e.receiver.refName, e.fieldName)
  if acc.found and not acc.canRead:
    fail(dcReWriteOnly,
         "register field '" & e.receiver.refName & "." & e.fieldName &
         "' is declared [write] — reading it is a compile error (spec " &
         "§8.1); a write-only field reads back undefined", e.span)

proc bufferFieldType(tc: var TypeChecker, e: Expr): Type =
  ## `.address` is a NUMBER for a register to take, never a pointer (owner
  ## ruling 2026-11-23); `.len` is N.
  if e.fieldName == "address": return tc.namedType("u32", e.span)
  if e.fieldName == "len": return tc.namedType("int", e.span)
  # `.lend` hands the buffer to hardware: an affine Lease (the system layer,
  # system_lease.nim), whose `.address` the DMA register takes.
  if e.fieldName == "lend": return Type(span: e.span, kind: tkNamed, name: "Lease")
  fail("Type Error: a buffer has `.address`, `.lend` and `.len`, and its " &
       "elements by index; no field '" & e.fieldName & "'", e.span)

proc leaseFieldType(tc: var TypeChecker, e: Expr): Type =
  ## A Lease has its buffer's address, and `release`, which ends it.
  if e.fieldName == "address": return tc.namedType("u32", e.span)
  if e.fieldName == "release": return Type(span: e.span, kind: tkNamed, name: "unit")
  fail("Type Error: a Lease has `.address` (for the DMA register) and " &
       "`.release` (the transfer is done); no field '" & e.fieldName & "'", e.span)

proc asSpecialFieldAccess(tc: var TypeChecker, e: Expr): Type =
  ## Check for special field access cases: register, actor, registry.raise, Error namespace.
  if e.receiver == nil: return nil
  if e.receiver.kind == exkRegisterRef:
    let regT = registerFieldType(tc.module, e.receiver.refName, e.fieldName, e.span)
    if regT != nil: return regT
  if e.receiver.kind == exkActorRef:
    let actT = actorFieldType(tc.module, e.receiver.refName, e.fieldName)
    if actT != nil: return actT
  if e.receiver.kind == exkBufferRef:
    return tc.bufferFieldType(e)
  if e.receiver.kind == exkRegistryRef and
     e.fieldName == "raise":
    return Type(span: e.span, kind: tkNamed, name: "unit")
  if isErrorDotRef(e):
    return Type(span: e.span, kind: tkNamed, name: "u32")
  nil

proc failIfRegisterAccess(tc: var TypeChecker, e: Expr) =
  ## spec 8.1: "Writing to a read-only field is a compile error. Reading a
  ## write-only field is a compile error." Neither was one — a `[read]` field
  ## took a write and emitted it, so the promise in the spec was prose.
  ##
  ## A register write is a chain step (`DAC_CR ..EN {false}`); a read is an
  ## ordinary field access (`DAC_CR.EN`). Both are recognised by the RECEIVER
  ## naming a `register` declaration, which is unambiguous: a register is a
  ## declaration, not a value, so nothing else can be named there.
  tc.checkRegisterChainWrite(e)
  tc.checkRegisterFieldRead(e)

proc registryEventOwner(variant: string): string =
  ## Mirrors sumTypeOwning, for the ONE OTHER place a bare Capitalized name
  ## is a value: a registry's own declared event (spec Part 10). Reuses
  ## resolve_refs.nim's whole-program registryNames table (already resolves
  ## a registry declared in an imported module, which a tc.module.decls
  ## scan would miss). "A program declares ONE registry" (checkRegistry's
  ## own RULE 1) means there is at most one to check here, unlike sum
  ## types' first-wins scan across possibly many.
  for name, d in semLayer.registryNames:
    for v in d.variants:
      if v.name == variant: return name
  ""

proc synthFieldAccess(tc: var TypeChecker, e: Expr): Type =
  ## `x.name` is many things — a field read, a call, a variant construction, an
  ## interface dispatch. Try them in two groups: what the syntax alone can
  ## settle, then what needs the receiver's type.
  tc.failIfRegisterAccess(e)   # spec 8.1: no reading a [write] field
  result = tc.asSpecialFieldAccess(e)
  if result != nil: return
  result = tc.syntacticFieldForm(e)
  if result != nil: return
  let rawT = tc.synthesize(e.receiver)
  if rawT != nil and rawT.kind == tkNamed and rawT.name == "Lease":
    return tc.leaseFieldType(e)
  if e.dotArg == nil and rawT != nil and rawT.kind == tkNamed:
    let slab = slabOfRefType(rawT.name)     # a field THROUGH a reference
    if slab != nil: return tc.asSlabDeref(e, slab)
  let arena = arenaOfRefType(rawT)         # ...or an arena's
  if e.dotArg == nil and arena != nil:
    return tc.asSlabDeref(e, tc.arenaSlabFor(arena, rawT.args[0], e.span))
  if isWrapper(rawT):
    fail("Type Error: unhandled " & typeName(rawT) &
         " — check `.ok` and read `.value`, or pass it to a handling function, " &
         "before accessing fields", e.span)
  let recvT = tc.resolve(rawT)
  let fields = tc.fieldsOf(recvT)
  # resolve() drops the name, so whether the receiver is an imported type is
  # decided here, from the type as written (#197).
  tc.recvImported = tc.isImportedType(rawT)
  result = tc.typedFieldForm(e, recvT, fields)
  tc.recvImported = false
  if result != nil: return
  tc.failUnresolvedFieldAccess(e, recvT, fields)
  return afterErrorType(e.span)

# === OPERATORS =============================================================
# Arithmetic, division (`/i` vs `/f` — Tuck has no bare `/`), comparison,
# ranges, boolean ops. Mostly small: both operands must agree, and an
# unhandled !T/?T may not reach an operator at all.

const IntegerTypeNames = ["int", "i8", "i16", "i32", "i64",
                          "u8", "u16", "u32", "u64"]
const FloatTypeNames = ["f32", "f64"]

type
  Operand = tuple[typ: Type, expr: Expr]
    ## One side of a binary operator, with the expression it came from so a
    ## diagnostic can point at the offending side rather than the whole
    ## expression.

proc operands(lt, rt: Type, e: Expr): array[2, Operand] =
  ## Both sides of binary `e` with their types, so a check can loop over them
  ## and report against the offending side.
  [(lt, e.left), (rt, e.right)]

proc failIfUnhandled(lt, rt: Type, e: Expr) =
  ## An operator never unwraps a result, and `and`/`or`/`xor` are strictly
  ## boolean: a `T?` operand is refused like a `T!` one. Presence is tested
  ## with `.ok` — `if a.ok and b.ok:` (ruled 2026-09-27; a `T?` operand used
  ## to read as "is present").
  for (t, side) in operands(lt, rt, e):
    if isWrapper(t):
      fail("Type Error: unhandled " & typeName(t) &
           " — check `.ok` first, or pass it to a handling function", side.span)

proc failIfMismatched(tc: TypeChecker, lt, rt: Type, what: string, sp: Span) =
  ## Both sides of an arithmetic or comparison operator must agree.
  if not isFlexible(lt) and not isFlexible(rt) and not tc.compatible(lt, rt):
    fail("Type Error: " & what & " between " & typeName(lt) & " and " &
         typeName(rt) & tc.howTheyDiffer(rt, lt), sp)

proc widerOperand(lt, rt: Type): Type =
  ## The type an arithmetic result carries.
  if isFlexible(lt): rt else: lt

proc failIfRecordOperand(tc: TypeChecker, lt, rt: Type, e: Expr) =
  ## TK-TY43: a record is not a number, even a one-field one (`{ms: u64}` from
  ## `nowMs`). No backend unwraps it, so the checker must not let it through.
  for (t, side) in operands(lt, rt, e):
    if isFlexible(t): continue
    let r = tc.resolve(t)
    if r != nil and r.kind == tkRecord:
      var hint = ""
      if r.fields.len == 1:
        hint = " — did you mean the field, `x." & r.fields[0].name & "`?"
      fail(dcTyArithOnRecord, "arithmetic needs numbers, but this operand is " &
           "a record " & typeName(t) & hint, side.span)

proc failIfSeqOperand(tc: TypeChecker, lt, rt: Type, e: Expr) =
  ## A108: a Seq is not a number and Seq concatenation does not exist, so
  ## `a + b` on two Seqs has no backend spelling. Refused here rather than
  ## emitted as code none of the three can print.
  for (t, side) in operands(lt, rt, e):
    if isFlexible(t): continue
    let r = tc.resolve(t)
    if r != nil and r.kind == tkApp and r.base != nil and
       r.base.kind == tkNamed and r.base.name in ["Seq", "Array"]:
      fail(dcTyArithOnSeq, "arithmetic needs numbers, but this operand is a " &
           typeName(t) & " — sequences are not added; build the result with " &
           "`push` in a loop", side.span)

proc isScalarOf(tc: TypeChecker, t: Type, text, chars: bool): bool =
  ## Is `t` (through aliases) a number, or, when asked, text or a char?
  let r = tc.resolve(t)
  for x in [t, r]:
    if x == nil: continue
    if isNumeric(x): return true
    if x.kind == tkNamed and ((text and x.name in ["str", "string"]) or
                              (chars and x.name == "char")): return true

proc failIfOperandKind(tc: TypeChecker, lt, rt: Type, e: Expr, what: string,
                       text, chars: bool) =
  ## Every operator names the kinds it takes (audit Y9/Y10). `compatible` only
  ## asks that the two sides AGREE, so `true < false`, `s - t` on text and
  ## `5.5 % 2.0` were accepted and each backend printed its own answer.
  for (t, side) in operands(lt, rt, e):
    if isFlexible(t): continue
    if not tc.isScalarOf(t, text, chars):
      fail("Type Error: " & what & " takes " &
           (if text: "numbers or text" else: "numbers") & ", got " &
           typeName(t), side.span)

proc failIfFloatModulo(lt, rt: Type, e: Expr) =
  ## `%` is the integer remainder: Nim, Odin and D disagree on a float's.
  for (t, side) in operands(lt, rt, e):
    if not isFlexible(t) and typeName(t) in FloatTypeNames:
      fail("Type Error: `%` takes integers, got " & typeName(t) &
           " — a float has no remainder operator here", side.span)

proc synthArithmetic(tc: TypeChecker, lt, rt: Type, e: Expr): Type =
  ## `+ - * %`: both operands must agree; the result has their type.
  tc.failIfRecordOperand(lt, rt, e)
  tc.failIfSeqOperand(lt, rt, e)
  # `+` is also text concatenation; `- * %` are numbers only.
  tc.failIfOperandKind(lt, rt, e, (case e.binOp
                         of boAdd: "`+`"
                         of boSub: "`-`"
                         of boMul: "`*`"
                         else: "`%`"),
                       text = e.binOp == boAdd, chars = false)
  if e.binOp == boMod: failIfFloatModulo(lt, rt, e)
  tc.failIfMismatched(lt, rt, "arithmetic", e.span)
  widerOperand(lt, rt)

proc failIfWrongDivKind(lt, rt: Type, e: Expr) =
  ## R1: the operator names the arithmetic, so the operands must actually BE
  ## that kind. `compatible` alone would let `2 /f 3` through on loose numeric
  ## widening — precisely the silent conversion this ruling removes.
  let wantFloat = e.binOp == boDivFloat
  let opName = if wantFloat: "/f" else: "/i"
  let alternative = if wantFloat: "/i" else: "/f"
  for (t, side) in operands(lt, rt, e):
    if isFlexible(t): continue
    if wantFloat != (typeName(t) in FloatTypeNames):
      fail("Type Error: `" & opName & "` takes " &
           (if wantFloat: "float" else: "integer") & " operands, got " &
           typeName(t) & " — use `" & alternative & "`, or convert explicitly",
           side.span)

proc synthDivision(tc: TypeChecker, lt, rt: Type, e: Expr): Type =
  ## `/i` and `/f`: the operator must match the operand kind (integer or
  ## float), the operands must agree, and the result has their type.
  tc.failIfRecordOperand(lt, rt, e)
  tc.failIfOperandKind(lt, rt, e, "division", text = false, chars = false)
  failIfWrongDivKind(lt, rt, e)
  tc.failIfMismatched(lt, rt, "division", e.span)
  widerOperand(lt, rt)

proc synthComparison(tc: TypeChecker, lt, rt: Type, e: Expr): Type =
  ## `== != < > <= >=`: both operands must agree; the result is `bool`. An
  ## ORDER needs numbers, text or chars: a bool, record or Seq has none.
  if e.binOp in {boLt, boGt, boLe, boGe}:
    tc.failIfOperandKind(lt, rt, e, "an ordering comparison", text = true,
                         chars = true)
  tc.failIfMismatched(lt, rt, "comparison", e.span)
  Type(span: e.span, kind: tkNamed, name: "bool")

proc synthRange(lt, rt: Type, e: Expr): Type =
  ## Range bounds must be integers, and none wider than the `int` a loop counts
  ## in: on a board an i64 is, so its conversion is written (#322).
  for (t, side) in operands(lt, rt, e):
    if not isFlexible(t) and typeName(t) notin IntegerTypeNames:
      fail("Type Error: range bounds must be integers, got " & typeName(t),
           side.span)
    if typeName(t) in ["i64", "u64"] and wordIs32:
      fail("Type Error: a range counts in int, which has 32 bits on this " &
           "board, and this bound is " & typeName(t) &
           ". Fix: convert it, `~int`", side.span)
  Type(span: e.span, kind: tkNamed, name: "range")

proc boolOpName(op: BinOp): string =
  ## How a boolean operator is spelled in a diagnostic.
  case op
  of boAnd: "and"
  of boOr: "or"
  else: "xor"

proc synthBoolOp(lt, rt: Type, e: Expr): Type =
  ## Strictly boolean. `or` is NOT an unwrap operator: a failed result is
  ## handled with .ok / match r.err, never by falling through to a default.
  for (t, side) in operands(lt, rt, e):
    if isFlexible(t): continue
    if not (t != nil and t.kind == tkNamed and t.name == "bool"):
      fail("Type Error: '" & boolOpName(e.binOp) & "' expects bool, got " &
           typeName(t), side.span)
  Type(span: e.span, kind: tkNamed, name: "bool")

proc isNumericLiteral(e: Expr): bool =
  ## `5`, `2.5`, `-5` or `0.5 + 0.25`: a value with no width of its own.
  e != nil and
    ((e.kind == exkLit and e.litKind in {lkInt, lkFloat}) or
     (e.kind == exkUnary and e.unaryOp == uoNeg and isNumericLiteral(e.operand)) or
     (e.kind == exkBinary and e.binOp in {boAdd, boSub, boMul, boDivInt, boDivFloat} and
      isNumericLiteral(e.left) and isNumericLiteral(e.right)))

proc synthOperands(tc: var TypeChecker, e: Expr): (Type, Type) =
  ## Both operands of a binary expression. A numeric literal takes the type of
  ## the OTHER operand (`x == 0` on a `u8`, `n + 1` on an `i16`): it has no
  ## width of its own, and writing `0 ~u8` there would be noise. So the typed
  ## side goes first and the literal is synthesized under its type; if the
  ## value does not fit, synthLit says so (TK-TY41).
  if e.binOp in {boRangeIncl, boRangeExcl, boAnd, boOr, boXor} or
     isNumericLiteral(e.left) == isNumericLiteral(e.right):
    return (tc.synthesize(e.left), tc.synthesize(e.right))
  if isNumericLiteral(e.right):
    let lt = tc.synthesize(e.left)
    var rt: Type
    tc.withExpected(lt): rt = tc.synthesize(e.right)
    return (lt, rt)
  let rt = tc.synthesize(e.right)
  var lt: Type
  tc.withExpected(rt): lt = tc.synthesize(e.left)
  (lt, rt)

proc synthBinary(tc: var TypeChecker, e: Expr): Type =
  ## Types a binary expression: both operands first, an unhandled `!T`/`?T`
  ## refused, then the operator family decides the result type.
  let (lt, rt) = tc.synthOperands(e)
  failIfUnhandled(lt, rt, e)
  case e.binOp
  of boAdd, boSub, boMul, boMod: tc.synthArithmetic(lt, rt, e)
  of boDivInt, boDivFloat: tc.synthDivision(lt, rt, e)
  of boEq, boNeq, boLt, boGt, boLe, boGe: tc.synthComparison(lt, rt, e)
  of boRangeIncl, boRangeExcl: synthRange(lt, rt, e)
  of boAnd, boOr, boXor: synthBoolOp(lt, rt, e)

# spec 4.4b: union two branch states — narrowing is never discarded,
# only widened to the union of what the branches could produce

proc wrapperOkRead(cond: Expr): Expr =
  ## The first `.ok` of a `T?`/`!T` read anywhere in `cond`, or nil.
  if cond == nil: return nil
  for n in cond.nodes:
    if n.kind == exkField and n.fieldName == "ok" and n.receiver != nil and
       isWrapper(semLayer.typeFor(n.receiver)):
      return n

proc failIfGuardNotAlone(cond: Expr) =
  ## A condition testing `.ok` is that test alone, `x.ok` or `not x.ok`
  ## (TK-TY46, ruled 2026-10-22): a guard inside `and`/`or` narrows nothing.
  ## Call after the condition is synthesized: the receiver's type decides.
  let guard = wrapperOkRead(cond)
  if guard == nil: return
  let inner = if cond.kind == exkUnary and cond.unaryOp == uoNot: cond.operand
              else: cond
  if inner == guard: return
  let name = guardKey(guard.receiver)
  let shown = if name != "": name else: "the value"
  fail(dcTyGuardNotAlone, "the `" & shown & ".ok` test shares its condition " &
       "with more, so it guards nothing: only a lone `" & shown & ".ok` (or `not " &
       shown & ".ok`) lets the branch read `" & shown & ".value`. Fix: nest — " &
       "`if " & shown & ".ok:` with the rest of the condition inside it; for " &
       "`or`, one early return per guard", cond.span)

proc checkCondition(tc: var TypeChecker, cond: Expr, sp: Span) =
  ## A condition must be a plain bool — an unhandled fallible result is the
  ## common mistake and gets its own message.
  let condT = tc.synthesize(cond)
  failIfGuardNotAlone(cond)
  if isWrapper(condT):
    fail("Type Error: unhandled " & typeName(condT) & " in condition — test " &
         "`.ok`, or pass it to a handling function", cond.span)
  if not isFlexible(condT) and
     not tc.compatible(condT, Type(span: sp, kind: tkNamed, name: "bool")):
    fail("Type Error: if condition must be bool, got " & typeName(condT),
         cond.span)

proc okGuardName(tc: TypeChecker, cond: Expr): string =
  ## `if r.ok:` narrows r inside the then-branch ONLY — outside the guard the
  ## value is still the wrapped type (strict, scope-limited). `r` may be a
  ## field path of a record (`if w.fault.ok:`).
  if cond == nil or cond.kind != exkField or cond.fieldName != "ok": return ""
  let key = guardKey(cond.receiver)
  if key == "" or tc.isNarrowed(key) or not tc.pathNarrowable(key): return ""
  key

# === BRANCHES, MATCH, AND THE MERGE ========================================
# Where the checker's per-variable knowledge FORKS and rejoins. Each branch
# runs from the same entry state and the exits are merged; getting the merge
# wrong is how narrowing or variant state leaks across a branch it should not.
# The three join sites (if/else, match arms, loop body) are all here.

proc negatedGuardName(tc: TypeChecker, cond: Expr): string =
  ## `if not r.ok: ... else:` — the ELSE branch is the one that knows r.
  if cond == nil or cond.kind != exkUnary or cond.unaryOp != uoNot: return ""
  tc.okGuardName(cond.operand)

proc branchGives(branch: Expr, t: Type): Type =
  ## What a branch of type `t` gives its `if`. A block that ends in a step,
  ## `xs ..push {value: x}`, gives nothing, as `xs = ...` there would: the
  ## step's own value is the receiver, which beside an assignment read as an
  ## `if` with one side missing (#402).
  if branch != nil and branch.kind == exkBlock and branch.stmts.len > 0 and
     branch.stmts[^1].kind == exkChain:
    Type(span: branch.span, kind: tkNamed, name: "void")
  else: t

proc synthBranches(tc: var TypeChecker, e: Expr, guard: string,
                   elseGuard = ""): (Type, Type) =
  ## Both branches from the same entry state; the after-if state is their union.
  if guard != "": tc.setNarrowed(guard, true)
  let entryVariants = tc.varVariants
  let entryHoles = tc.holeState()
  let thenT = tc.synthesize(e.thenBranch)
  let thenVariants = tc.varVariants
  # A branch that always leaves contributes no state to what follows.
  let thenHoles = if alwaysExits(e.thenBranch): entryHoles else: tc.holeState()
  if guard != "": tc.setNarrowed(guard, false)
  tc.varVariants = entryVariants
  tc.joinHoles([entryHoles])   # the else path starts from the entry holes
  if elseGuard != "": tc.setNarrowed(elseGuard, true)
  let elseT = tc.synthesize(e.elseBranch)
  if elseGuard != "": tc.setNarrowed(elseGuard, false)
  # A branch that always leaves gives no variants to what follows either: a
  # session closed before an early `return` is not Closed after the `if`.
  let thenLeaves = alwaysExits(e.thenBranch)
  let elseLeaves = e.elseBranch != nil and alwaysExits(e.elseBranch)
  if thenLeaves and not elseLeaves: discard            # the else path's sets
  elif elseLeaves and not thenLeaves: tc.varVariants = thenVariants
  else: tc.varVariants = mergeVariants(thenVariants, tc.varVariants)
  if not elseLeaves:
    tc.joinHoles([thenHoles])
  (branchGives(e.thenBranch, thenT), branchGives(e.elseBranch, elseT))

proc isNoValue(t: Type): bool =
  ## `void` or `unit`: a statement's type. A call to a `-> void` fn and an
  ## assignment are both statements, so an `if` may have one of each (#148).
  t != nil and t.kind == tkNamed and t.name in ["void", "unit"]

proc raisesOut(s: Expr): bool =
  ## Does this branch end in `err X`? It leaves the fn, so beside a branch that
  ## gives no value it asks for none: `if n < 0: err Neg` / `else: log`.
  if s == nil: return false
  case s.kind
  of exkRaise: true
  of exkBlock: s.stmts.len > 0 and raisesOut(s.stmts[^1])
  of exkIf: raisesOut(s.thenBranch) and raisesOut(s.elseBranch)
  else: false

proc noValueSide(what, side: string, valueT: Type): string =
  ## A value `if`/`match` where one side yields no value — it returns, or it
  ## is a statement — and another yields `valueT`. It was reported as
  ## "int vs unit", which names no mistake (audit Y19).
  "Type Error: this " & what & " is used as a value, but " & side &
    " produces no value (it returns, or is a statement) where the others " &
    "produce " & typeName(valueT) & ". Fix: give it a value, or use the " &
    "statement " & what & " and assign in each branch"

proc matchErrEnums(tc: TypeChecker, subject: Expr): seq[string] =
  ## `match r.err` — the producer's declared error enums, if the subject is
  ## the `err` field of a binding that remembered them.
  if subject == nil or subject.kind != exkField or subject.fieldName != "err" or
     subject.receiver == nil or subject.receiver.kind != exkVar or
     not tc.varErrTypes.hasKey(subject.receiver.name): return
  tc.varErrTypes[subject.receiver.name]

proc failNotOneOf(test: Expr, t: Type, cases: seq[string]) =
  fail(dcTyIsTest, "`" & test.toString() & "`, but " & typeName(t) & " has no `" &
       test.isName & "`. It is one of " & cases.join(", "), test.span)

proc isWrapperTest(tc: var TypeChecker, test: Expr, t: Type) =
  ## `r is ok`, on a `T?`, `T!` or `T?!`, becomes the field it reads.
  let cases = casesOf(t)
  for c in cases:
    if test.isName != $c: continue
    if c == scErr and test.isOf.kind == exkVar: tc.markErrSeen(test.isOf.name)
    isAsField(test, c, cases)
    fillIdsIn(test)
    return
  failNotOneOf(test, t, cases.mapIt($it))

proc settleIs(tc: var TypeChecker, test: Expr) =
  ## Check that `x is Name` can hold; on a wrapper, `test` is then a field read.
  tc.wrapperFieldRead = test.isOf.kind == exkVar
  let t = tc.synthesize(test.isOf)
  tc.wrapperFieldRead = false
  if isWrapper(t): tc.isWrapperTest(test, t); return
  if isFlexible(t) or tc.matchErrEnums(test.isOf).len > 0: return   # the match says
  if handleKindOf(t) != "": return                 # and `Open` or `Closed`, of a handle
  let body = tc.resolve(t)
  if body == nil or body.kind != tkSum:
    fail(dcTyIsTest, "`" & test.toString() & "` asks which variant a sum holds, but `" &
         test.isOf.toString() & "` is " & typeName(t) & ". Fix: compare it with `==`" &
         (if t.kind == tkNamed and tc.ifaceDecls.hasKey(t.name):
            ", or, for the object an interface value holds, `match` it" else: ""), test.span)
  let short = test.isName.rsplit('.', 1)[^1]
  if not hasVariant(body, short) or
     "." in test.isName and t.kind == tkNamed and test.isName != t.name & "." & short:
    failNotOneOf(test, t, body.variants.mapIt(it.name))
  test.isName = short

proc asVariantTest(tc: TypeChecker, cond: Expr) =
  ## Which question an `is` asks, now that names are known. `d is Open` asks a
  ## variable for its variant; a part of the system, which is no variable, for
  ## its protocol state. `x.latest is E` asks a registry, or a field `latest`.
  if cond == nil: return
  var of0: Expr
  var name = ""
  case cond.kind
  of exkUnary:
    tc.asVariantTest(cond.operand)
    return
  of exkStateIs:
    if not tc.lookup(cond.enterTarget).found: return
    of0 = Expr(span: cond.span, kind: exkVar, name: cond.enterTarget)
    name = cond.enterState
  of exkLatestIs:
    if cond.latestReg.kind == exkRegistryRef: return
    of0 = Expr(span: cond.span, kind: exkField, receiver: cond.latestReg, fieldName: "latest")
    name = cond.latestEvent
  else: return
  let whole = Expr(span: cond.span, kind: exkIs, isOf: of0, isName: name, id: cond.id)
  cond[] = whole[]
  fillIdsIn(cond)

proc isMatched(tc: var TypeChecker, e: Expr): bool =
  ## Is the `if` a lone `is` on a sum? Then `e` is now the match it stands for.
  tc.asVariantTest(e.cond)
  let (test, holds) = isTestIn(e.cond)
  if test == nil: return false
  tc.settleIs(test)
  if test.kind != exkIs: return false
  ifAsMatch(e, test, holds)
  fillIdsIn(e)
  true

proc synthIs(tc: var TypeChecker, e: Expr): Type =
  ## `x is Name` as a bool.
  tc.settleIs(e)
  if e.kind == exkIs:
    isAsMatch(e)
    fillIdsIn(e)
  tc.synthesize(e)

proc synthStateIs(tc: var TypeChecker, e: Expr): Type =
  tc.asVariantTest(e)
  if e.kind == exkIs: tc.synthIs(e)
  else: Type(span: e.span, kind: tkNamed, name: "bool")

proc typesMeet(tc: TypeChecker, a, b: Type): bool =
  ## May two branches, or two arms, stand side by side? When both give no
  ## value, or either's type fits the other's.
  isFlexible(a) or isFlexible(b) or isNoValue(a) and isNoValue(b) or
    tc.compatible(a, b) or tc.compatible(b, a)

proc failIfOneIsWrapped(tc: TypeChecker, what: string, a, b: Type, sp: Span) =
  ## A `T?` beside a `T` (#380): two types, and neither becomes the other
  ## unless the author wrote the type of the place the value goes to.
  if isFlexible(a) or isFlexible(b) or isNoValue(a) or isNoValue(b): return
  if isWrappedType(a) == isWrappedType(b) or isWrappedType(tc.expectedType):
    return
  let wrapped = if isWrappedType(a): a else: b
  let fix = if absenceIsDeclared(wrapped):
              "write the type, `let x: " & typeName(wrapped) & " = ...`, or make both the same"
            else: "check the " & typeName(wrapped) & " first, and use its `.value`"
  fail(dcTyMixedWrapped, what & " give " & typeName(a) & " and " & typeName(b) &
       ", which are different types, and nothing here says which one is " &
       "meant. Fix: " & fix, sp)

proc failBranchesDiffer(e: Expr, thenT, elseT: Type) =
  if isNoValue(thenT) == isNoValue(elseT):
    fail("Type Error: if branches produce different types: " &
         typeName(thenT) & " vs " & typeName(elseT), e.span)
  let (side, valueT) = if isNoValue(thenT): ("then", elseT) else: ("else", thenT)
  fail(noValueSide("if", "the " & side & " branch", valueT), e.span)

proc branchType(tc: TypeChecker, e: Expr, thenT, elseT: Type): Type =
  ## What an `if` with an `else` gives: the one type both branches agree on.
  ## A branch that is `err X` leaves the fn, so the other one says it alone.
  if raisesOut(e.thenBranch): return elseT
  if raisesOut(e.elseBranch): return thenT
  if not tc.typesMeet(thenT, elseT): failBranchesDiffer(e, thenT, elseT)
  tc.failIfOneIsWrapped("the branches of this `if`", thenT, elseT, e.span)
  if isFlexible(thenT): elseT else: thenT

proc synthIf(tc: var TypeChecker, e: Expr): Type =
  ## Branches that produce values must agree on the type.
  if tc.isMatched(e): return tc.synthesize(e)
  tc.checkCondition(e.cond, e.span)
  let (thenT, elseT) = tc.synthBranches(e, tc.okGuardName(e.cond),
                                        tc.negatedGuardName(e.cond))
  if e.elseBranch != nil: tc.branchType(e, thenT, elseT)
  elif isFlexible(thenT): elseT
  else: thenT

proc enumsOwningVariant(tc: TypeChecker, enums: seq[string],
                        variant: string): seq[string] =
  ## Which of these sum types declare a variant by this name.
  for en in enums:
    if tc.typeDecls.hasKey(en) and tc.typeDecls[en].kind == tkSum:
      for v in tc.typeDecls[en].variants:
        if v.name == variant: result.add(en)

proc failIfMatchedTwice(p: Pattern, name: string, seen: var HashSet[string]) =
  if seen.containsOrIncl(name):
    fail("Type Error: '" & name & "' is matched twice — the second arm " &
         "can never run", p.span)

proc qualifyErrName(tc: TypeChecker, p: Pattern, errEnums: seq[string]) =
  ## Rewrite a bare error name to Enum.Variant so codegen emits the hashed
  ## code constants, failing on a typo or an ambiguous name.
  if p.kind != pkVar:
    fail("Type Error: match over an error code takes variant names of " &
         errEnums.join(" | ") & " (or _)", p.span)
  let aname = p.name
  if "." in aname: return  # already qualified
  let owners = tc.enumsOwningVariant(errEnums, aname)
  if owners.len == 0:
    fail("Type Error: '" & aname & "' is not a variant of " &
         errEnums.join(" | "), p.span)
  if owners.len > 1:
    fail("Type Error: '" & aname & "' is ambiguous (" & owners.join(", ") &
         ") — qualify it: " & owners[0] & "." & aname, p.span)
  p.name = owners[0] & "." & aname

proc qualifyErrArms(tc: TypeChecker, e: Expr, errEnums: seq[string]) =
  ## Every error an arm names, qualified; none may be named twice.
  var seen: HashSet[string]
  for arm in e.arms:
    for p in arm.pattern.alternatives:
      if p.kind == pkWild: continue
      tc.qualifyErrName(p, errEnums)
      failIfMatchedTwice(p, p.name, seen)

proc canBe(tc: var TypeChecker, place: string, variants: seq[string]) =
  ## What is known of `place` from here on; nothing to say when it is no place
  ## a state is kept for, or no state is known.
  if place != "" and variants.len > 0: tc.varVariants[place] = variants

proc variantsNamed(p: Pattern, subjBody: Type): seq[string] =
  ## The variants of the subject's sum an arm names, one or several.
  if subjBody == nil or subjBody.kind != tkSum: return
  for a in p.alternatives:
    if a.kind == pkVar and hasVariant(subjBody, a.name): result.add a.name

proc isTag(tc: TypeChecker, p: Pattern): bool =
  ## A TAG that is not a variant: a literal, a qualified error name
  ## (qualifyErrName wrote `ParseError.Empty`), or a declared const. Compared
  ## against, as every backend prints it, never bound.
  p.kind == pkLit or p.kind == pkVar and
    ("." in p.name or constDeclFor(tc.module, p.name) != nil)

proc failIfAlternativeBinds(tc: TypeChecker, p: Pattern, variants: seq[string]) =
  ## `[Red, other]:` — a name in brackets is a value to test for. A name to
  ## bind would take every value, whatever stands beside it.
  for a in p.alternatives:
    if tc.isTag(a) or a.kind == pkVar and a.name in variants: continue
    fail("Type Error: '" & genPatternStr(a) & "' is not a value this match " &
         "can test for: between `[` and `]` stand variants, constants and " &
         "literals. To take every other value, write it as its own arm", a.span)

proc bindArmPattern(tc: var TypeChecker, arm: var MatchArm, subjT: Type,
                    trackedVar: string, left: seq[string]) =
  ## A variant pattern narrows the subject and does NOT bind the name;
  ## an ordinary pattern binds the subject's actual type.
  ##
  ## "Is this pattern a real variant" and "should reassignment through it
  ## be TRACKED" are two different questions — trackedVar/trackedType only
  ## answer the second one (spec 4.4b's reassignment bookkeeping, which
  ## needs a NAMED sum type with a `transitions:` block). The first
  ## question is answered directly from subjT, which works for an INLINE
  ## sum type too (`state: {Red, Yellow, Green}` has no name to look up in
  ## tc.typeDecls at all) — a real variant with nothing to track just skips
  ## the tracking half, same as a named-but-transitionless sum type already
  ## does today.
  # What a catch-all sees; a variant pattern below narrows it further.
  tc.canBe(trackedVar, left)
  if arm.pattern != nil and arm.pattern.kind == pkTypeTest:
    # `| Flac f ->`: `f` is the Flac the interface value holds (checked by
    # checkIfaceArms). A `let`, like any pattern binding.
    tc.bindName(arm.pattern.bindAs,
                tc.namedType(arm.pattern.testType, arm.pattern.span), false)
    return
  if arm.pattern == nil or arm.pattern.kind notin {pkVar, pkBind, pkOr}: return
  # The subject synthesizes as `tkNamed "Door"`, not the tkSum body, so the
  # name is resolved first.
  let subjBody = tc.appliedBody(subjT)
  let variants = variantsNamed(arm.pattern, subjBody)
  if arm.pattern.kind == pkOr: tc.failIfAlternativeBinds(arm.pattern, variants)
  if variants.len > 0: tc.canBe(trackedVar, variants)
  elif arm.pattern.kind != pkOr and not tc.isTag(arm.pattern):
    let name = arm.pattern.name
    # A BINDING, and marked as one: every later stage needs to know, and
    # none of them can re-derive it (it takes the subject's type). Emitted as
    # a tag it built nowhere — Nim printed a `case` label, Odin and D an
    # undeclared name (ROADMAP S2.9).
    arm.pattern = Pattern(span: arm.pattern.span, kind: pkBind, name: name)
    tc.bindName(name, subjT, false)
    tc.canBe(name, left)

proc statesLeft(tc: TypeChecker, e: Expr, trackedVar, trackedType: string): seq[string] =
  ## The variants a `_` arm (or one binding the whole value) can still see:
  ## what the subject can hold, less what the arms before it matched. Empty
  ## for a type without `transitions:`.
  if trackedType == "": return
  result = tc.exprVariants(trackedType, e.subject)
  let covered = e.arms.mapIt(it.pattern.alternatives).concat
                      .filterIt(it.kind == pkVar).mapIt(it.name)
  let left = result.filterIt(it notin covered)
  if left.len > 0: result = left

proc variantHint(tc: TypeChecker, subjT: Type): Type =
  ## What an arm BODY should be synthesized against. The channel exists here
  ## for one reason — it was called `expectedVariantType` before it was
  ## generalised — so that a BARE VARIANT in an arm body (`Red`, not
  ## `Light.Red`) resolves against the sum the subject came from.
  ##
  ## So only a sum type is offered. Anything else is a hint the body never
  ## asked for and can only be wrong: `match r.err: Empty: 42 sys::exit`
  ## has a u16 subject, and offering that width to the arm made the literal
  ## `42'u16`, which Nim's `exit(int)` then refused.
  let r = tc.appliedBody(subjT)
  if r == nil: return nil
  if r.kind == tkSum: return subjT
  if r.kind == tkNamed and tc.typeDecls.hasKey(r.name) and
     tc.typeDecls[r.name].kind == tkSum: return subjT
  nil

proc givesNone(v: Expr): bool =
  ## Is the value `v`, or an arm of it at any depth, a `none`?
  if v == nil: return false
  case v.kind
  of exkAbsent: true
  of exkIf: givesNone(v.thenBranch) or givesNone(v.elseBranch)
  of exkMatch: v.arms.anyIt(givesNone(it.body))
  else: false

proc synthArm(tc: var TypeChecker, arm: var MatchArm, subjT: Type,
              trackedVar: string, left: seq[string]): Type =
  ## One arm, typed in its own scope with the subject narrowed.
  tc.pushScope()
  tc.bindArmPattern(arm, subjT, trackedVar, left)
  # A `none` arm is the `T?` the whole match goes to, whatever the subject is.
  let want = if givesNone(arm.body): tc.expectedType else: tc.variantHint(subjT)
  tc.withExpected(want):
    result = tc.synthesize(arm.body)
  tc.popScope()

proc unifyArmType(tc: var TypeChecker, armT: var Type, t: Type, sp: Span) =
  ## Every arm must produce the same type. A void call and a `return` or
  ## assignment are both statements (isNoValue), as they already were for
  ## `if` (#148): `| A -> f` beside `| B -> return` used to be refused as
  ## "void vs unit" (found by tests/metal/devices/recorder, 2026-11-22).
  if isNoValue(t) and isNoValue(armT): return
  if not tc.typesMeet(t, armT):
    if isNoValue(t) != isNoValue(armT):
      fail(noValueSide("match", "an arm", if isNoValue(t): armT else: t), sp)
    fail("Type Error: match arms produce different types: " &
         typeName(armT) & " vs " & typeName(t), sp)
  if isFlexible(armT): armT = t

proc synthArms(tc: var TypeChecker, e: Expr, subjT: Type, trackedVar,
               trackedType: string): Type =
  ## Type every arm from the same entry state; the after-match state is the
  ## union of the arm exits (spec 4.4b).
  let entryVariants = tc.varVariants
  var mergedExit: Table[string, seq[string]]
  var firstArm = true
  var armHoles: seq[HoleState]
  var raised: Type       # an `err X` arm's: it leaves the fn, so the others decide
  result = nil
  let entryHoles = tc.holeState()
  let subjName = if e.subject != nil and e.subject.kind == exkVar: e.subject.name
                 else: ""
  let subjBody = tc.appliedBody(subjT)
  let outerArm = tc.armVariants
  let left = tc.statesLeft(e, trackedVar, trackedType)
  for arm in e.arms.mitems:
    tc.varVariants = entryVariants
    tc.joinHoles([entryHoles])   # each arm starts from the entry holes
    tc.armVariants = outerArm
    let named = variantsNamed(arm.pattern, subjBody)
    if subjName != "" and named.len > 0: tc.armVariants[subjName] = named
    let t = tc.synthArm(arm, subjT, trackedVar, left)
    if not alwaysExits(arm.body):            # an arm that leaves gives nothing on
      mergedExit = if firstArm: tc.varVariants
                   else: mergeVariants(mergedExit, tc.varVariants)
      firstArm = false
      armHoles.add tc.holeState()
    if raisesOut(arm.body): raised = t
    else:
      tc.unifyArmType(result, t, arm.span)
      tc.failIfOneIsWrapped("the arms of this `match`", result, t, arm.span)
  if result == nil: result = raised     # every arm leaves the fn
  if not firstArm: tc.varVariants = mergedExit
  tc.armVariants = outerArm
  tc.joinHoles(armHoles)

proc errDomain(tc: TypeChecker, errEnums: seq[string]): seq[string] =
  for en in errEnums:
    if tc.typeDecls.hasKey(en) and tc.typeDecls[en].kind == tkSum:
      for v in tc.typeDecls[en].variants: result.add(en & "." & v.name)

proc matchDomain(tc: TypeChecker, subjT: Type, trackedType: string,
                 errEnums: seq[string]): seq[string] =
  ## Every case a closed subject can take. Open domains (int/str/unknown)
  ## cannot be enumerated, so they return empty and go unchecked — same as Nim.
  if errEnums.len > 0: return tc.errDomain(errEnums)
  let sumName = if trackedType != "": trackedType
                elif subjT != nil and subjT.kind == tkNamed and
                     tc.typeDecls.hasKey(subjT.name) and
                     tc.typeDecls[subjT.name].kind == tkSum: subjT.name
                else: ""
  if sumName != "": tc.allVariants(sumName)
  elif subjT != nil and subjT.kind == tkSum:
    # A sum met as its body, not its name: closed all the same (audit T6).
    for v in subjT.variants: result.add(v.name)
    result
  elif subjT != nil and subjT.kind == tkNamed and subjT.name == "bool":
    @["true", "false"]
  else: @[]

proc isOpenDomain(subjT: Type): bool =
  ## A subject whose cases cannot be listed: numbers and text. A match over one
  ## ends in a catch-all, or a value outside the arms has no arm (Nim refuses
  ## the build, Odin returns the last arm, D throws: audit T6).
  subjT != nil and subjT.kind == tkNamed and
    (isNumeric(subjT) or subjT.name in ["str", "string", "char"])

proc failIfOpenMatchHasNoCatchAll(e: Expr, subjT: Type) =
  if not isOpenDomain(subjT): return
  for arm in e.arms:
    if arm.pattern == nil or arm.pattern.kind in {pkWild, pkBind}: return
  fail("Type Error: match over " & typeName(subjT) & " is not exhaustive — it " &
       "cannot list every value; end it with a catch-all `_`", e.span)

proc checkExhaustive(tc: TypeChecker, e: Expr, domain: seq[string]) =
  ## spec #10b: a match over a closed domain must cover every case OR end
  ## with a catch-all `_`.
  if domain.len == 0: return
  var hasWild = false
  var covered: HashSet[string]
  for arm in e.arms:
    # A binding catches everything, as `_` does. It used to be counted as
    # one more tag name, so a sum matched with a binding arm read as
    # missing every variant it did not name.
    if arm.pattern == nil or arm.pattern.kind in {pkWild, pkBind}: hasWild = true
    else:
      for p in arm.pattern.alternatives:
        if p.kind == pkVar: covered.incl(p.name)
        elif p.kind == pkLit: covered.incl(p.litValue)   # `true:`, `false:`
  if hasWild: return
  var missing: seq[string]
  for v in domain:
    if v notin covered: missing.add(v)
  if missing.len > 0:
    fail("Type Error: match is not exhaustive — missing " & missing.join(", ") &
         " (cover all cases or add a catch-all `_`)", e.span)

type
  IfaceMatch* = object
    ## A `match` on an interface value, kept for the whole-program check that
    ## it covers every satisfier (checkIfaceMatchesComplete): which satisfier
    ## is in which module is known only once every module is checked.
    iface*: string
    covered*: seq[string]
    catchAll*: bool
    span*: Span
    modulePath*: string

var ifaceMatches*: seq[IfaceMatch]
  ## This check round's interface matches; reset by checkProgramOnce.

proc ifaceArmType(tc: TypeChecker, arm: MatchArm, iname: string): string =
  ## The object a `| Flac f ->` arm tests for, checked against the interface.
  ## "" for a catch-all (`_`, or a name binding the whole value).
  let p = arm.pattern
  if p == nil or p.kind == pkWild: return ""
  case p.kind
  of pkTypeTest:
    let n = p.testType
    if not tc.objDecls.hasKey(n):
      fail(dcTyIfaceArm, "'" & n & "' in `| " & n & " " & p.bindAs &
           " ->` is not an object; an arm of a match on " & iname &
           " names an object that satisfies it", p.span)
    if iname notin tc.objDecls[n].satisfies:
      fail(dcTyIfaceArm, "object '" & n & "' does not declare `satisfies " &
           iname & "`, so a value of " & iname & " never holds one", p.span)
    n
  of pkVar:
    if tc.objDecls.hasKey(p.name):
      fail(dcTyIfaceArm, "`| " & p.name & " ->` needs a name for the " &
           p.name & ": write `| " & p.name & " " &
           p.name[0].toLowerAscii & " ->` and read it by that name", p.span)
    ""   # a catch-all name, bound to the interface value (bindArmPattern)
  of pkWild, pkBind: ""
  of pkLit, pkRecord, pkTuple, pkOr:
    fail(dcTyIfaceArm, "a match on " & iname & " tests which object it " &
         "holds: write `| Obj name ->` or `| _ ->`", p.span)
    ""

proc checkIfaceArms(tc: TypeChecker, e: Expr, iname: string) =
  ## Every arm of a match on an interface value (ruled 2026-09-28), recorded
  ## for the whole-program completeness check.
  var rec = IfaceMatch(iface: iname, span: e.span,
                       modulePath: ifaceMatchModule)
  for arm in e.arms:
    let n = tc.ifaceArmType(arm, iname)
    let at = if arm.pattern != nil: arm.pattern.span else: arm.span
    if rec.catchAll:
      fail(dcTyIfaceArm, "this arm is unreachable: an earlier arm already " &
           "matches every " & iname, at)
    if n == "":
      rec.catchAll = true
    elif n in rec.covered:
      fail(dcTyIfaceArm, "'" & n & "' is already matched by an earlier arm",
           at)
    else:
      rec.covered.add(n)
  ifaceMatches.add(rec)

proc failIfNoneArm(e: Expr, subjT: Type) =
  ## `none:` in a match on what is never absent.
  if isFlexible(subjT): return
  for arm in e.arms:
    if arm.pattern != nil and isNoneArm(arm.pattern):
      fail(dcTyWrapperArm, "`none` is a case of a `T?`, and this matches on " &
           typeName(subjT) & ", which is never absent", arm.pattern.span)

proc failIfUnknownErrArm(e: Expr) =
  ## `match r.err` where nothing says which enums r's errors come from — a
  ## `!T` parameter, a field, a slot's result. A bare `Nope:` there is read
  ## as a BINDING, which matches every error (audit T5: the arm meant for
  ## Nope took Never too). A capitalized name is never a binding in Tuck.
  let s = e.subject
  if s == nil or s.kind != exkField or s.fieldName != "err": return
  for arm in e.arms:
    for p in arm.pattern.alternatives:
      if p.kind notin {pkVar, pkBind} or p.name.len == 0 or
         '.' in p.name or p.name[0] notin {'A'..'Z'}: continue
      fail(dcTyErrNeedsList,
           "'" & p.name & "' names an error, but which enum this result's " &
           "errors come from is not known here (a parameter, a field or a " &
           "slot's result carries no error list). Fix: qualify the arm, " &
           "`<Enum>." & p.name & ":`", p.span)

proc armCatchesAll(tc: TypeChecker, p: Pattern, body: Type): bool =
  ## `_`, or a bare lowercase name that is no variant and no const: a binding.
  if p == nil or p.kind in {pkWild, pkBind}: return true
  p.kind == pkVar and '.' notin p.name and p.name.len > 0 and
    p.name[0] notin {'A'..'Z'} and
    not (body != nil and body.kind == tkSum and hasVariant(body, p.name)) and
    constDeclFor(tc.module, p.name) == nil

proc unqualifyOwnVariant(p: Pattern, subjT, body: Type) =
  ## `Door.Open:` is the subject's own variant, written qualified: counted,
  ## and emitted, as `Open`.
  let dot = p.name.rfind('.')
  if dot > 0 and hasVariant(body, p.name[dot + 1 .. ^1]) and
     p.name[0 ..< dot] == typeName(subjT):
    p.name = p.name[dot + 1 .. ^1]

proc isMisspeltVariant(tc: TypeChecker, name: string, body: Type): bool =
  ## A capitalized bare name that is neither a variant of the sum nor a const.
  '.' notin name and name.len > 0 and name[0] in {'A'..'Z'} and
    not hasVariant(body, name) and constDeclFor(tc.module, name) == nil

proc checkArmShape(tc: TypeChecker, p: Pattern, subjT, body: Type,
                   seen: var HashSet[string]) =
  ## One arm of a match over a sum (audit T16).
  if p == nil: return
  let isSum = body != nil and body.kind == tkSum
  if isSum and p.kind == pkLit:
    fail("Type Error: a literal cannot match a value of " & typeName(subjT) &
         " — its arms are its variants", p.span)
  if p.kind == pkLit: failIfMatchedTwice(p, genPatternStr(p), seen)
  if p.kind != pkVar: return
  if isSum: unqualifyOwnVariant(p, subjT, body)
  failIfMatchedTwice(p, p.name, seen)
  if isSum and isMisspeltVariant(tc, p.name, body):
    fail("Type Error: '" & p.name & "' is not a variant of " & typeName(subjT) &
         " — a capitalized name in an arm is a variant, never a binding" &
         spellingHint(p.name), p.span)

proc checkArmShapes(tc: TypeChecker, e: Expr, subjT: Type) =
  ## Arms a match could never reach, or that do not mean what they say: one
  ## after a catch-all, one matched twice, a misspelled variant read as a
  ## binding that caught every value, and a literal against a sum. A
  ## qualified arm of the subject's own sum is counted as its variant.
  let body = tc.appliedBody(subjT)
  var seen: HashSet[string]
  var caught = false
  for arm in e.arms.mitems:
    if caught:
      fail("Type Error: this arm can never run — an arm before it catches " &
           "every value", (if arm.pattern != nil: arm.pattern.span else: arm.span))
    for p in arm.pattern.alternatives: tc.checkArmShape(p, subjT, body, seen)
    if tc.armCatchesAll(arm.pattern, body): caught = true

proc failIfRecordArm(e: Expr) =
  ## `{a: 1}:` checked, and built on no backend (#302).
  for arm in e.arms:
    for p in arm.pattern.alternatives:
      if p.kind == pkRecord:
        fail(dcTyRecordArm, "an arm of a match cannot test the fields of a " &
             "record. Fix: test them with `if`, match on one of them, or " &
             "write a `decision` table", p.span)

proc synthWrapperMatch(tc: var TypeChecker, e: Expr, subjT: Type): Type =
  ## A match on a `T?`, `T!` or `T?!`, typed as the tests it stands for.
  let cases = wrapperCases(e, subjT)
  # Only an arm that names `err` answers the error of a `T?!` (spec 4.9).
  if scErr in cases.named and e.subject.kind == exkVar:
    tc.markErrSeen(e.subject.name)
  let tests = testsOf(e, subjT, cases)
  tests.id = e.id
  e[] = tests[]
  fillIdsIn(e)
  tc.synthIf(e)

proc asTestMatch(tc: var TypeChecker, e: Expr, subjT: Type): Type =
  ## A match that stands for a test: on a `T?`/`T!`, or on a resource handle.
  if isWrapper(subjT): return tc.synthWrapperMatch(e, subjT)
  let kind = handleKindOf(subjT)
  if kind == "": return nil
  e[] = handleTest(e, subjT, kind)[]
  fillIdsIn(e)
  tc.synthIf(e)

proc synthMatch(tc: var TypeChecker, e: Expr): Type =
  ## A match types every arm to one type, then checks it covers its subject.
  # Matching on a name asks what it is; it does not pass the value on.
  tc.wrapperFieldRead = e.subject != nil and e.subject.kind == exkVar
  let subjT = tc.synthesize(e.subject)
  tc.wrapperFieldRead = false
  let tested = tc.asTestMatch(e, subjT)
  if e.kind != exkMatch: return tested          # it is that test now
  failIfRecordArm(e)
  failIfNoneArm(e, subjT)
  if subjT != nil and subjT.kind == tkNamed and
     tc.ifaceDecls.hasKey(subjT.name):
    tc.checkIfaceArms(e, subjT.name)
  elif not isFlexible(subjT):
    for arm in e.arms:
      if arm.pattern != nil and arm.pattern.kind == pkTypeTest:
        fail(dcTyIfaceArm, "`| " & arm.pattern.testType & " " &
             arm.pattern.bindAs & " ->` asks which object an INTERFACE " &
             "value holds, but the subject is " & typeName(subjT),
             arm.pattern.span)
  # spec 4.4b: matching a tracked place narrows it to the arm's variant
  var trackedType = ""
  var trackedVar = ""
  if e.subject != nil:
    trackedType = tc.transType(subjT)
    if trackedType != "": trackedVar = tc.stateKey(e.subject)
  let errEnums = tc.matchErrEnums(e.subject)
  if errEnums.len > 0:
    tc.qualifyErrArms(e, errEnums)
  else:
    failIfUnknownErrArm(e)
    tc.checkArmShapes(e, subjT)
  result = tc.synthArms(e, subjT, trackedVar, trackedType)
  tc.checkExhaustive(e, tc.matchDomain(subjT, trackedType, errEnums))
  # `match r.err` is closed by the error enum its arms name, not by the u32 tag.
  if errEnums.len == 0: failIfOpenMatchHasNoCatchAll(e, subjT)

# === CHAINS AND MUTATION ===================================================
# `x ..field {v}` / `x ..fn`. Who may be written (mutability), what a step
# means (field set vs mutator call), and what a write does to the checker's
# knowledge — transitions taken, <uninit> holes filled.

proc failIfMutatingLet(tc: var TypeChecker, e: Expr) =
  ## Spec 2.3: `..` mutation only on var bindings — and NEVER on a parameter,
  ## which is a value the caller owns (spec §7.1).
  ##
  ## The two rejections are separate because their fixes are: a `let` becomes
  ## a `var`, whereas a parameter can never become one — you copy it. Telling
  ## a user to "use 'var'" on a parameter sends them somewhere that does not
  ## exist.
  ##
  ## The base may be a FIELD PATH, not just a name: `o.i ..n {9}` mutates
  ## through `o` just as surely as `o ..n {9}` does, so this follows the chain
  ## to its root binding rather than bailing on anything that is not a bare
  ## name.
  if e.base == nil: return
  let base = mutationRoot(e.base)
  if base == nil or base.kind != exkVar: return
  if e.steps.len == 0: return   # every step is a `..` mutation
  let (found, b) = tc.lookup(base.name)
  if not found: return
  let whole = base.id == e.base.id     # `c ..n` vs `c.inner ..n`
  if b.isParam:
    # One line, like every other diagnostic: a multi-line fix sketch reads
    # badly under the driver's `file:line:col:` prefix.
    fail(dcTyParamMutation,
         "cannot mutate " &
         (if whole: "parameter '" & base.name & "'"
          else: "a field of parameter '" & base.name & "'") &
         " with '..' — a parameter is a value the caller owns, not a var. " &
         "Fix: copy it first (`var s = " & base.name & "`), chain on the " &
         "copy, and return it", e.span)
  if not b.isVar:
    fail(dcTyImmutable,
         "cannot mutate " &
         (if whole: "'" & base.name & "'"
          else: "a field of '" & base.name & "'") &
         " with '..' — it was declared with 'let'; use 'var'", e.span)

proc checkFieldSet(tc: var TypeChecker, step: ChainStep, f: FieldDef,
                   recvT: Type) =
  ## `..name {value}` — set a field to one bare value.
  if tc.fieldNamesOwnFn(f.name) and not tc.isImportedType(recvT):
    fail("Type Error: '" & f.name & "' is both a field here and a declared " &
         "fn — rename one; fields and fns share the call namespace", step.span)
  if not isBareValuePayload(step.arg):
    fail("Type Error: setting field '" & f.name & "' with '..' takes one " &
         "bare value: ..." & f.name & " {" & typeName(f.typ) &
         "} — to set several fields, use a mutator fn", step.span)
  let valExpr = soleFieldValue(step.arg)
  # Against the field's DECLARED type: setting an unsupplied field is how the
  # hole gets filled, so the value is matched against what the field will
  # hold, not against the marker saying it holds nothing yet. The same type
  # rides down to the value, so `..timeout {60}` is a u32 and not an int.
  let want = unwrapUninit(f.typ)
  semLayer.setType(step.target, want)   # the place lowering stores into (A417)
  var vt: Type
  tc.withExpected(want): vt = tc.synthesize(valExpr)
  if not tc.compatible(vt, want):
    fail("Type Error: field '" & f.name & "' of " & typeName(recvT) & " is " &
         typeName(want) & " but got " & typeName(vt), valExpr.span)

proc stepMember(step: ChainStep): string =
  ## The member a `..` step names. A field set and a local mutator both write
  ## a bare name; `..mod::fn` writes a qualified one, and the target is an
  ## exkQualified node — Expr is a variant object, so reading `.name` on it is
  ## a runtime FieldDefect rather than a compile error.
  if step.target == nil: ""
  elif step.target.kind == exkQualified: step.target.qualName
  else: step.target.name

proc stepCallee(step: ChainStep): Expr =
  ## The callee a mutator step calls — the qualified node itself when the step
  ## was written qualified, so the call resolves through the module it names
  ## rather than through whatever happens to share the bare name.
  if step.target != nil and step.target.kind == exkQualified: step.target
  else: Expr(span: step.span, kind: exkVar, name: stepMember(step))

proc mutatorReturnType(tc: var TypeChecker, step: var ChainStep, base: Expr,
                       recvT: Type): Type =
  ## Call the mutator, recording the call for codegen. Braced args pin the
  ## method form (receiver = first param); a bare `..fn` gets the same
  ## type-directed resolution as any other call.
  let sc = if step.arg != nil:
             tc.synthMethodCall(stepMember(step), base, recvT, step.arg,
                                step.span)
           else:
             Expr(span: step.span, kind: exkCall, args: @[base],
                  callee: stepCallee(step))
  setStepCall(semLayer, step, sc)
  if step.arg == nil: return tc.synthesize(sc)
  tc.checkStatedArgs(sc)
  semLayer.typeFor(sc)

proc stepMoves(tc: var TypeChecker, target: Expr, targetT, valT: Type,
               value: Expr, sp: Span, filled: var HashSet[string]) =
  ## One `..` step gives `target` a new value: the transitions of every state
  ## in it (spec 4.4b), filed at once, for the next step starts from them. A
  ## field the record was built without is given its first value by one step
  ## only, though the chain's type still marks it: `filled` are those done.
  let place = tc.stateKey(target)
  if place == "": return
  let moves = tc.checkMoves(target, targetT, valT, value, sp, filled = filled)
  tc.checkNamedMoves(target, targetT, valT, value, sp, filled = filled)
  tc.forgetPaths(place)
  for (at, states) in moves:
    tc.varVariants[at] = states
    filled.incl at

proc checkMutatorCall(tc: var TypeChecker, step: var ChainStep, e: Expr,
                      baseT, recvT: Type, filled: var HashSet[string]) =
  ## `..fn {args}` — the receiver rides as the first parameter and the result
  ## is reassigned into the base var, so the fn must return the receiver's type.
  let retT = tc.mutatorReturnType(step, e.base, recvT)
  # Compare shapes, not hole state: the receiver may be partly built, and a
  # mutator returning a complete value is exactly what fills it. Marking the
  # target would make `c ..fn` unusable on the records that most need it.
  if not tc.compatible(retT, stripUninit(baseT)):
    fail("Type Error: cannot assign " & typeName(retT) & " to " &
         typeName(baseT) & " — a '..' mutator must return the receiver's type",
         step.span)
  tc.stepMoves(e.base, baseT, retT, semLayer.stepCall(step), step.span, filled)

proc tryFieldSet(tc: var TypeChecker, member: string, fields: seq[FieldDef],
                 step: var ChainStep, recvT: Type, base: Expr,
                 filled: var HashSet[string]): bool =
  ## Try to find and set a field. Returns true if found and handled.
  for f in fields:
    if f.name == member:
      tc.checkFieldSet(step, f, recvT)
      # `b ..c {v}` moves `b.c` exactly as `b.c = v` does.
      let value = soleFieldValue(step.arg)
      tc.stepMoves(Expr(span: step.span, kind: exkField, receiver: base,
                        fieldName: f.name),
                   f.typ, semLayer.typeFor(value), value, step.span, filled)
      if base != nil and base.kind == exkVar: tc.clearUninit(base.name, member)
      return true
  false

proc checkStepWrites(tc: var TypeChecker, step: ChainStep, base: Expr,
                     recvT: Type, fields: seq[FieldDef]) =
  ## A `..` step writes its base, and the field of a state it may name: neither
  ## in a state only others make (TK-TR02), nor what says which one it is
  ## (TK-TR04), unless it was built without.
  tc.checkGuardedWrite(base)
  tc.checkIdentityWrite(base)
  let member = stepMember(step)
  if not fields.anyIt(it.name == member and isUninit(it.typ)):
    tc.failIfIdentity(recvT, member, step.span)
  if recvT.kind == tkSum and payloadFields(recvT, member).len > 0:
    tc.checkGuardedWrite(Expr(span: step.span, kind: exkField, receiver: base,
                              fieldName: member))

proc checkChainStep(tc: var TypeChecker, step: var ChainStep, e: Expr,
                    baseT, recvT: Type, fields: seq[FieldDef],
                    filled: var HashSet[string]) =
  ## One `..name {args}` step: either it SETS a field or it calls a mutator.
  ## Both fill holes — a field set fills its own, and a mutator fills the ones
  ## its body provably assigns, which is why `c ..configure` works without
  ## pretending a mutator touched fields it never mentions.
  let base = if e.base != nil and e.base.kind == exkVar: e.base.name else: ""
  let member = stepMember(step)
  tc.checkStepWrites(step, e.base, recvT, fields)
  let qualified = step.target != nil and step.target.kind == exkQualified
  let key = if qualified and step.target.modulePath.len > 0:
              step.target.modulePath[0] & "::" & member
            else: member
  if not qualified and tc.tryFieldSet(member, fields, step, recvT, e.base, filled):
    return
  if tc.fnSigs.hasKey(key) or tc.fnSigs.hasKey(member):
    tc.checkMutatorCall(step, e, baseT, recvT, filled)
    if base != "":
      for f in tc.mutatorFillsFields(member):
        tc.clearUninit(base, f)
  elif recvT.kind == tkRecord:
    fail("Type Error: no field or fn '" & key & "' on type " &
         typeName(recvT), step.span)

proc synthChain(tc: var TypeChecker, e: Expr): Type =
  ## A `..` chain stays on its base var: every step either sets a field or
  ## calls a mutator that returns the receiver's type.
  ##
  ## A register/actor/registry/pool/mixin base (spec 8.1's `CTRL ..EN
  ## {true}` register write is the only real case) has no such "own type"
  ## to stay on — it is a pure side effect, not a builder chain. Synthesize
  ## it as `unit` directly rather than the base's OWN synthesizeKind arm,
  ## which exists only so a stray direct-synthesize elsewhere stays
  ## exhaustive and would otherwise leak a fake "type named after the
  ## register" out of the enclosing fn body.
  case e.base.kind
  of exkActorRef, exkRegisterRef, exkRegistryRef, exkPoolRef, exkMixinRef:
    discard tc.synthesize(e.base)
    result = Type(span: e.span, kind: tkNamed, name: "unit")
  else:
    result = tc.synthesize(e.base)
  tc.failIfMutatingLet(e)
  tc.failIfRegisterAccess(e)   # spec 8.1: no writing a [read] field
  let recvT = tc.resolve(result)
  let fields = tc.fieldsOf(recvT)
  var filled: HashSet[string]
  for step in e.steps.mitems:
    tc.checkChainStep(step, e, result, recvT, fields, filled)
  # `x ..fault {none}` rewrites x's fields: nothing proved under x still holds.
  let key = guardKey(e.base)
  # Its states are what the steps left (`stepMoves`), and stay.
  let states = tc.varVariants
  if key != "": tc.forgetPaths(key)
  tc.varVariants = states
  # `self ..slot {none}` writes the field a bare `slot` names (audit T3).
  if key == "self":
    for step in e.steps:
      if stepMember(step) in tc.ownFields: tc.setNarrowed(stepMember(step), false)

proc failIfAnonymousForNamed(tc: TypeChecker, e: Expr, actual, expected: Type,
                             what: string) =
  ## A variable or field holding an ANONYMOUS record is not a value of a named
  ## record with the same fields on the Nim backend (#127): "check OK" must mean
  ## every backend builds. A literal at the place is fine, since the place
  ## names the type and the backend builds it as that type.
  if e.kind notin {exkVar, exkField} or actual == nil or expected == nil: return
  if actual.kind != tkRecord or expected.kind != tkNamed: return
  let d = tc.typeDecls.getOrDefault(expected.name, nil)
  if d == nil or d.kind != tkRecord or not actual.anonLiteral: return
  fail(dcTyAnonToNamed, what & " expects " & expected.name & " but got a " &
       "record with no type name. Fix: build it with the type, `{...} " &
       expected.name & "`, or state the type where it is bound", e.span)

proc check(tc: var TypeChecker, e: Expr, expected: Type, what: string) =
  ## Checking mode: synthesize `e` with `expected` pushed as context, then
  ## require the result to be compatible with it. `what` names the position
  ## in the error message.
  if e == nil or expected == nil: return
  var actual: Type
  tc.withExpected(expected):
    actual = tc.synthesize(e)
  if not tc.compatible(actual, expected):
    fail("Type Error: " & what & " expects " & typeName(expected) &
         " but got " & typeName(actual) &
         tc.howTheyDiffer(actual, expected), e.span)
  tc.failIfAnonymousForNamed(e, actual, expected, what)

# --- Generics: simple substitution, Nim/C# style. No variance, no HKTs. ---
# Type params are inferred at the call site by unifying declared param types
# against the payload's field types, then substituted into params and return.

proc inferThroughFnSigSlot(tc: TypeChecker, declared, actual: Type,
                           generics: seq[string],
                           bindings: var Table[string, Type],
                           fnName: string, sp: Span) =
  ## `f: Mapper[T, U]` given `:double`. A type param that appears ONLY in the
  ## fnsig's RETURN has no other slot to be inferred from, so it stays unbound
  ## and the argument is rejected against `Mapper[int, U]`. Expand the slot
  ## into the signature it stands for and unify that structurally against the
  ## fn-ref's own shape, which is what supplies `U`.
  if actual.kind != tkFunc: return
  if declared.base == nil or declared.base.kind != tkNamed: return
  if declared.base.name notin tc.fnSigNames: return
  let sig = tc.genericFnSigSig(declared.base.name, declared.args, sp)
  if sig.params.len != actual.params.len: return
  for i in 0 ..< sig.params.len:
    tc.inferBindings(sig.params[i].typ, actual.params[i], generics,
                     bindings, fnName, sp)
  tc.inferBindings(sig.ret, actual.result, generics, bindings, fnName, sp)

proc bindNamedParam(tc: TypeChecker, paramName: string, actual: Type,
                    generics: seq[string], bindings: var Table[string, Type],
                    fnName: string, sp: Span) =
  ## Bind a generic type parameter by name if it matches a generic parameter.
  if paramName notin generics: return
  if bindings.hasKey(paramName):
    # `{items: xs, value: a} push` on a `Seq[S?]`: `T` is `S?`, and the plain `S`
    # goes in as it does into any `S?` place (markIfPlainIntoOptional).
    let bound = bindings[paramName]
    if absenceIsDeclared(bound) and not isWrappedType(actual) and
       tc.compatible(actual, bound.args[0]): return
    if not tc.compatible(actual, bindings[paramName]) or
       not tc.compatible(bindings[paramName], actual):
      fail("Type Error: generic parameter '" & paramName & "' of '" &
           fnName & "' bound to both " & typeName(bindings[paramName]) &
           " and " & typeName(actual), sp)
  else:
    bindings[paramName] = actual

proc echoesOwnParam(declared, actual: Type, generics: seq[string],
                    bindings: Table[string, Type],
                    enclosing: Table[string, Type]): bool =
  ## A value typed by the callee's OWN unbound param — `none` checked against
  ## a field `next: R?` while R is still unknown — echoes the question back.
  ## Binding R to R built `Link[int, R]` instead of "cannot infer 'R'".
  declared.kind == tkNamed and actual.kind == tkNamed and
    actual.name == declared.name and actual.name in generics and
    not bindings.hasKey(actual.name) and
    # a letter the ENCLOSING generic fn also uses is that fn's own parameter,
    # not the callee's question echoed back (`twice[K]` calling `emit[K]`)
    actual.name notin enclosing

proc bindableActual(tc: TypeChecker, declared, actual: Type,
                    generics: seq[string],
                    bindings: Table[string, Type]): Type =
  ## `actual` as inferBindings unifies it, or nil when it says nothing.
  ## A value whose type is the ENCLOSING fn's type param binds the parameter
  ## to that param by NAME: `fn mk[K, V]({k: K, v: V}) -> Pair[K, V]` builds
  ## `Pair[K, V]`, not a pair of indistinguishable abstractions. Without this
  ## every `T` in a body collapsed to one nameless sentinel that isFlexible
  ## then discarded, and constructing a generic type inside a generic fn was
  ## "cannot infer generic parameter 'K'".
  let gname = typeParamName(actual)
  if gname != "": return tc.namedType(gname, actual.span)
  if isFlexible(actual) or
     echoesOwnParam(declared, actual, generics, bindings, tc.bodyGenerics):
    return nil
  actual

proc inferBindings(tc: TypeChecker, declared, actual: Type,
                   generics: seq[string], bindings: var Table[string, Type],
                   fnName: string, sp: Span) =
  ## Unifies a declared parameter type against the argument's actual type,
  ## recording what each of `generics` must be in `bindings`. A param bound
  ## twice to incompatible types is an error.
  if declared == nil or actual == nil: return
  let actual = tc.bindableActual(declared, actual, generics, bindings)
  if actual == nil: return
  case declared.kind
  of tkNamed:
    tc.bindNamedParam(declared.name, actual, generics, bindings, fnName, sp)
  of tkApp:
    if actual.kind == tkApp and declared.args.len == actual.args.len:
      tc.inferBindings(declared.base, actual.base, generics, bindings, fnName, sp)
      for i in 0 ..< declared.args.len:
        tc.inferBindings(declared.args[i], actual.args[i], generics, bindings, fnName, sp)
    else:
      tc.inferThroughFnSigSlot(declared, actual, generics, bindings, fnName, sp)
  of tkRecord:
    let aFields = if actual.kind == tkRecord: actual.fields else: tc.fieldsOf(actual)
    for df in declared.fields:
      for af in aFields:
        if af.name == df.name:
          tc.inferBindings(df.typ, af.typ, generics, bindings, fnName, sp)
          break
  else: discard

# Match a single call argument against declared params.
# Tuck convention: one struct-shaped payload whose fields map to params by name.
proc ifaceSlot(tc: TypeChecker, t: Type): string =
  ## The interface an argument position demands, or "" when it demands an
  ## ordinary type. An interface name in type position is the variant over its
  ## satisfying types, never a value — nothing is ever an instance of one.
  if t == nil or t.kind != tkNamed: return ""
  if tc.ifaceDecls.hasKey(t.name): return t.name
  ""

proc ifaceElemSlot(tc: TypeChecker, t: Type): string =
  ## The interface a COLLECTION position demands: `Seq[Animal]` -> "Animal".
  ## A list literal takes its element type from the first item, so `[d, c]`
  ## synthesizes as Seq[Dog] and would be rejected — the expected type has to
  ## come from the parameter instead, and each element wrapped in its own pair.
  if t == nil or t.kind != tkApp or t.base == nil: return ""
  if t.base.kind != tkNamed or t.base.name notin ["Seq", "Array"]: return ""
  if t.args.len == 0: return ""
  let elem = t.args[^1]
  if elem != nil and elem.kind == tkNamed and tc.ifaceDecls.hasKey(elem.name):
    return elem.name
  ""

proc checkIfaceArg(tc: var TypeChecker, iname: string, argT: Type,
                   argExpr: Expr, what: string) =
  ## An object reaches an interface slot only by DECLARING `satisfies I`.
  ## Having the right members by coincidence is not enough: conformance is
  ## explicit (spec §5.2), so that adding a member can never silently enrol a
  ## type in a contract its author never agreed to.
  ##
  ## The wrap is recorded here because this is the last point where the
  ## concrete type is known — the callee sees only the interface. Recording it
  ## also demands the (object, interface) pair, which is what makes variant
  ## emission demand-driven rather than one-per-`satisfies`.
  if argT == nil or isFlexible(argT): return   # gradual: let it flow
  let objName = if argT.kind == tkNamed: argT.name else: ""
  # Already an interface value of the SAME interface — passing one onward is
  # just handing over the pair, so there is nothing to wrap. Without this,
  # `fn outer({a: Animal}) = {a: a} inner` was rejected with "Animal is not an
  # object, so it cannot satisfy Animal", which is both wrong and confusing.
  if objName == iname: return
  # A value of `T` in `fn join[T: iname]`: some satisfier, fixed per call.
  # Each instantiation is checked again as a clone, and wraps there.
  if objName != "" and tc.ifaceBoundOf(objName) == iname: return
  if objName != "" and tc.objDecls.hasKey(objName) and
     iname in tc.objDecls[objName].satisfies:
    semLayer.markWrap(argExpr, objName, iname)
    return
  let why =
    if objName != "" and tc.objDecls.hasKey(objName):
      "object '" & objName & "' does not declare `satisfies " & iname & "`"
    elif objName != "" and tc.typeDeclsByName.hasKey(objName):
      "'" & objName & "' is a type, not an object — only objects may satisfy " &
        "an interface"
    else:
      typeName(argT) & " is not an object, so it cannot satisfy " & iname
  fail("Type Error: " & what & " expects " & iname & ", but " & why,
       argExpr.span)

proc checkIfaceElems(tc: var TypeChecker, iname: string, argExpr: Expr,
                     what: string) =
  ## Every element of a list literal reaching a `Seq[Interface]` slot gets its
  ## own wrap — the variant is per element, each tagged with ITS concrete type.
  ## That is what makes the elements uniform in size while dispatching
  ## differently.
  ##
  ## A non-literal argument (a variable already holding a Seq) is left alone:
  ## its elements were wrapped wherever the list was built.
  if argExpr == nil or argExpr.kind != exkList: return
  for item in argExpr.items:
    let t = tc.synthesize(item)
    tc.checkIfaceArg(iname, t, item, what)
  # The list IS a Seq of the interface once its elements are wrapped, so say
  # so. Left as `Seq[Dog]` — the first element's concrete type — Odin emitted
  # `[dynamic]tuck_Dog{Animal{...}, Animal{...}}`: an element type naming one
  # implementation, holding values of the variant. Odin spells a dynamic
  # array literal's element type out, so it was the one backend that could
  # not paper over the mismatch.
  setType(semLayer, argExpr,
          Type(span: argExpr.span, kind: tkApp,
               base: Type(span: argExpr.span, kind: tkNamed, name: "Seq"),
               args: @[tc.namedType(iname, argExpr.span)]))

proc entersIfaceSlot(tc: var TypeChecker, slot, t: Type, value: Expr,
                     what: string): bool =
  ## Is `slot` an interface, or a list of them? Then `value` (of type `t`) is
  ## held to `satisfies` and wrapped, and the caller has nothing left to check:
  ## `compatible` would compare unrelated names, and cannot see `satisfies`.
  ## The one question for every place a value goes: an argument, a payload
  ## field, a field of a construction (#262).
  let elemIface = tc.ifaceElemSlot(slot)
  if elemIface != "":
    tc.checkIfaceElems(elemIface, value, what)
    return true
  let iname = tc.ifaceSlot(slot)
  if iname != "": tc.checkIfaceArg(iname, t, value, what)
  iname != ""

type
  ArgField = tuple[name: string, typ: Type, span: Span]
    ## One field of a call's payload, once its type is known.

proc isSelfParam(p: Param): bool =
  ## A `Self` param is the receiver, supplied by the call site, not the payload.
  p.typ != nil and p.typ.kind == tkNamed and p.typ.name == "Self"

proc recordCallParams(tc: var TypeChecker, fnName: string, params: seq[Param],
                      e: Expr) =
  ## Record the callee's params for lowering, which explodes a struct payload
  ## into positional args. Set before any early return, since lowering needs it
  ## whenever the callee resolved rather than only when the payload shape was
  ## known.
  ##
  ## Recorded for top-level fns and for OBJECT MEMBERS. The restriction to
  ## top-level was justified by "the only callees lowering touches" — no
  ## longer true since lowering learned to flatten a member call with an
  ## explicit payload (flattenMemberCallPayload), which had to look the params
  ## up from the declaration for want of this. A recorded fact beats a lookup:
  ## the lookup cannot see a by-type match.
  ##
  ## TASKS stay excluded, deliberately: a task call is SCHEDULED rather than
  ## called (spec §9.2), so the backends emit a spawn and must not have its
  ## payload exploded underneath them. Recording params for tasks broke
  ## examples 28/29/30 — verified, not assumed.
  if e.kind != exkCall: return
  if fnName notin tc.topLevelFns:
    # A member fn: known to fnDecls (which indexes members too) but not to
    # topLevelFns — an extern's and a `pending:` block's included. A pending
    # stub takes one generic parameter per DECLARED one (genPendingStub, each
    # backend), so its payload explodes like anyone's. It used to take one
    # `payload: T`, and a two-field call did not compile (issue #70). A
    # member taking `self` keeps no stub of that shape, so stays out.
    # An IMPORTED fn (an extern of another module, `printLine`) is not in
    # this module's tables; its declaration is the call's resolved edge.
    # Without its params, the payload was printed as written and an extra
    # field became an extra argument (audit Y14; spec §2.5 says extras are
    # ignored).
    var d = tc.declOfFn(fnName)
    if d == nil: d = semLayer.declFor(e)
    if d == nil or d.kind != dkFn or d.isPending and d.takesSelf(): return
  var names: seq[string]
  for p in params: names.add(p.name)
  setCallParams(semLayer, e, names)

proc groupBindings(g: Decl, bound: Type): Table[string, Type] =
  ## A generic group's own parameters bound to what the use site supplied:
  ## `group Indexable[E]` under `[C: Indexable[int]]` binds E to int. Empty
  ## for a non-generic group, and empty when the arity does not match — the
  ## caller reports that as its own error rather than substituting halfway.
  if g.groupGenerics.len == 0: return
  let args = if bound != nil and bound.kind == tkApp: bound.args else: @[]
  if args.len != g.groupGenerics.len: return
  for i, name in g.groupGenerics: result[name] = args[i]

proc substituteGroup(t: Type, selfT: Type, binds: Table[string, Type]): Type =
  ## A requirement's type read at one instantiation: `Self` becomes the bound
  ## type, and the group's own parameters become the use site's arguments.
  ## Both in one place, because every reader of a requirement needs both and
  ## a half-substituted type is a silently wrong one.
  result = substituteSelf(t, selfT)
  if binds.len > 0 and result != nil: result = substType(result, binds)

proc groupMemberSigText(want: Decl, selfT: Type,
                        binds: Table[string, Type]): string =
  ## One required signature, `Self` read as the concrete type it is being
  ## checked against — the group-bound sibling of typecheck_conformance's
  ## own sigText, which reads `Self` as an object's name instead.
  var ps: seq[string]
  for p in want.fnParams:
    ps.add(p.name & ": " & typeName(substituteGroup(p.typ, selfT, binds)))
  result = "fn " & want.name & "({" & ps.join(", ") & "})"
  let ret = substituteGroup(want.fnReturnType, selfT, binds)
  if ret != nil: result.add(" -> " & typeName(ret))

proc providerBindings(tc: TypeChecker, want: Decl, got: FnSig, concreteT: Type,
                      binds: Table[string, Type], fnName: string,
                      sp: Span): Table[string, Type] =
  ## The fn satisfying a group is usually generic itself — `Seq` satisfies
  ## `Indexable[E]` through `fn at[T]({self: Seq[T], index: int}) -> T`,
  ## written once for every element type. Solve ITS type params against the
  ## requirement read at this instantiation, so everything downstream compares
  ## `Seq[int]` with `Seq[int]` rather than with the letter T.
  if got.generics.len == 0: return
  for i, w in want.fnParams:
    if i < got.params.len:
      tc.inferBindings(got.params[i].typ, substituteGroup(w.typ, concreteT, binds),
                       got.generics, result, fnName, sp)

proc providerAmongImports(tc: TypeChecker, member: string,
                          concreteT: Type): string =
  ## Of the imports that all offer `member`, the qualified name of the one
  ## whose fn takes `concreteT` as its receiver; "" when none does.
  for imp in tc.ambiguousImports.getOrDefault(member):
    let qualified = imp & "::" & member
    if tc.fnSigs.hasKey(qualified) and
       tc.sigsAcceptReceiver(qualified, concreteT):
      return qualified

proc importedProviderFor(tc: TypeChecker, member: string, concreteT: Type): string =
  ## The import whose `member` takes `concreteT` as its receiver, or "" (M7).
  let found = tc.providerAmongImports(member, concreteT)
  if found != "": return found
  for imp in tc.module.decls(dkImport):
    if imp.typeOnly: continue
    let q = imp.name & "::" & member
    if tc.fnSigs.hasKey(q) and tc.sigsAcceptReceiver(q, concreteT): return q
  ""

proc ownerProviderFor(tc: TypeChecker, qualified, member: string,
                      concreteT: Type): string =
  ## The bounded fn's owner declares `member`: its provider is the default,
  ## but only when it takes this type.
  if concreteT == nil or tc.sigsAcceptReceiver(qualified, concreteT):
    return qualified
  # A provider the IMPORTING module declares bare is the one for its own type.
  if tc.fnSigs.hasKey(member) and tc.sigsAcceptReceiver(member, concreteT):
    return member
  # ...or the one of several imports that provides it for this type: the
  # owner's own `put` is for the owner's type (A105).
  let other = tc.providerAmongImports(member, concreteT)
  if other != "": other else: qualified

proc requirementKey(tc: TypeChecker, member, fnName: string,
                    concreteT: Type = nil): string =
  ## Which `hashOf` satisfies a bound — the one visible to the module that
  ## DECLARES the bounded fn, not the one visible to the caller. A program may
  ## import two implementations of the same contract; the verb was written
  ## against exactly one of them, and re-resolving at the call site would make
  ## a correct verb unsatisfiable the moment a second implementation is in
  ## scope.
  ##
  ## When the declaring module sees the name through TWO imports, neither owns
  ## it bare and there is no one the verb "was written against": the provider
  ## is the import whose fn accepts `concreteT` as its receiver (A14).
  let owner =
    if "::" in fnName: fnName.split("::")[0]
    else: tc.bareOwnerOf.getOrDefault(fnName)
  if owner != "" and tc.fnSigs.hasKey(owner & "::" & member):
    return tc.ownerProviderFor(owner & "::" & member, member, concreteT)
  # The bare name serves when one of ITS fns takes this type. A module's own
  # `keyOf` for its own `C` hid the imports' `keyOf`s for `A` and `B`: the
  # bound on an `A` was checked against `C`'s (audit M7).
  if concreteT != nil and
     (not tc.fnSigs.hasKey(member) or not tc.sigsAcceptReceiver(member, concreteT)):
    let found = tc.importedProviderFor(member, concreteT)
    if found != "": return found
  member

proc checkGroupMember(tc: TypeChecker, want: Decl, concreteT: Type,
                      binds: Table[string, Type], groupName, paramName,
                      fnName: string, sp: Span) =
  ## One requirement against what `concreteT` actually declares.
  let key = tc.requirementKey(want.name, fnName, concreteT)
  # Tuck has TWO contract mechanisms, split by what they abstract over:
  # `interface` for role objects, which opt in with `satisfies` and compose
  # with `+`; `group` for plain types, which is the generics-facing one a
  # bound like `[T: Sensing]` uses. A fn declared inside an object belongs to
  # the object, so offering it to a group mixes the two — the author wants
  # either a free fn or an interface.
  #
  # Rejected rather than left to codegen: an object member DID satisfy this
  # check, and then no backend could build the result (issue #49). Saying it
  # here says the same thing in the language the author wrote.
  #
  # Only when the name is an object/type member HERE and no free fn of that
  # name exists. A provider from an IMPORTED module lands in neither table
  # and must keep working — that is the shape every v2 stdlib contract has,
  # pinned by "a group provider may live in another module".
  if key in tc.objectMemberFns and not tc.topLevelFnDecl.hasKey(key):
    fail("Conformance Error: '" & typeName(concreteT) & "' declares '" &
         want.name & "' as an object member, and a group takes a free fn.\n" &
         "  Either move it out of the object as\n    " &
         groupMemberSigText(want, concreteT, binds) &
         "\n  or declare an `interface` and have " & typeName(concreteT) &
         " `satisfies` it — an interface is the mechanism for an object's " &
         "own members, as a group is for plain types.", sp)
    return
  if not tc.fnSigs.hasKey(key):
    fail("Conformance Error: '" & typeName(concreteT) & "', bound to '" &
         paramName & ": " & groupName & "' in '" & fnName &
         "', does not provide\n    " &
         groupMemberSigText(want, concreteT, binds) &
         "\n  (declare a free fn matching that shape for " &
         typeName(concreteT) & ")", sp)
    return
  # By the RECEIVER, not by the name alone. Two objects each providing the
  # group's member is not an edge case — it is the only reason to declare a
  # group at all, and `sigOf` answers with whichever was registered LAST, so
  # the first-declared provider was checked against the other one's `self`
  # and reported as non-conforming. Acceptance depended on the order two
  # unrelated objects appeared in the file.
  #
  # Same selection the two member-call paths got on 2026-09-05 (synthMethodCall
  # via sigForReceiver); the conformance path was not part of that fix and
  # kept taking whatever the name lookup handed back.
  let got = tc.sigForReceiver(key, concreteT)
  failIfAsksForState(want.name, got.params, "group '" & groupName & "'", sp)
  let prov = tc.providerBindings(want, got, concreteT, binds, fnName, sp)
  let wantParams = want.fnParams
  if wantParams.len != got.params.len:
    fail("Conformance Error: '" & typeName(concreteT) & "'s '" & want.name &
         "' takes " & $got.params.len & " parameter(s), group '" &
         groupName & "' requires " & $wantParams.len, sp)
    return
  for i in 0 ..< wantParams.len:
    let w = wantParams[i]
    let gp = got.params[i]
    let gpTyp = substType(gp.typ, prov)
    if w.name != gp.name:
      fail("Conformance Error: '" & typeName(concreteT) & "'s '" &
           want.name & "' names parameter " & $(i + 1) & " '" & gp.name &
           "', group '" & groupName & "' calls it '" & w.name &
           "' (payload fields bind by name)", sp)
    elif not tc.compatible(gpTyp, substituteGroup(w.typ, concreteT, binds)):
      fail("Conformance Error: '" & typeName(concreteT) & "'s '" &
           want.name & "' parameter '" & w.name & "' is " &
           typeName(gpTyp) & ", group '" & groupName & "' requires " &
           typeName(substituteGroup(w.typ, concreteT, binds)), sp)
  let wantRet = substituteGroup(want.fnReturnType, concreteT, binds)
  let gotRet = substType(got.ret, prov)
  if wantRet != nil and not tc.compatible(gotRet, wantRet):
    fail("Conformance Error: '" & typeName(concreteT) & "'s '" & want.name &
         "' returns " & typeName(gotRet) & ", group '" & groupName &
         "' requires " & typeName(wantRet), sp)

proc groupArgHoles(binds: Table[string, Type],
                   fnGenerics: seq[string]): Table[string, string] =
  ## Which of a group's own parameters the use site left open, and which of
  ## the enclosing fn's type params each one stands for. A hole is written
  ## plainly (`Indexable[E]`, a tkNamed naming one of the fn's generics) or
  ## already carries the type-param sentinel, depending on whether the call
  ## site managed to bind it.
  for gp, arg in binds:
    var n = typeParamName(arg)
    if n == "" and arg != nil and arg.kind == tkNamed and arg.name in fnGenerics:
      n = arg.name
    if n != "": result[gp] = n

proc unifyRequirements(tc: TypeChecker, g: Decl, concreteT: Type,
                       solved: var Table[string, Type],
                       fnName: string, sp: Span) =
  ## Unify every requirement, `Self` read as the concrete type, against the fn
  ## that type actually declares. Whatever the group's parameters have to be
  ## for that to hold is what they are.
  ##
  ## TWO levels, because the fn satisfying a group is usually generic itself:
  ## `Seq` satisfies `Indexable[E]` through `fn at[T]({self: Seq[T], index:
  ## int}) -> T`, written once for every element type. Unifying the
  ## requirement straight against that signature binds E to the letter T
  ## rather than to int. So the PROVIDER is instantiated first — its own type
  ## params solved from the concrete type — and only then is the requirement
  ## read off the instantiated signature.
  for want in g.groupMembers:
    let key = tc.requirementKey(want.name, fnName, concreteT)
    if want == nil or want.kind != dkFn or not tc.fnSigs.hasKey(key):
      continue
    let got = tc.sigOf(key)
    let prov = tc.providerBindings(want, got, concreteT,
                                   initTable[string, Type](), fnName, sp)
    for i, w in want.fnParams:
      if i < got.params.len:
        tc.inferBindings(substituteSelf(w.typ, concreteT),
                         substType(got.params[i].typ, prov),
                         g.groupGenerics, solved, fnName, sp)
    tc.inferBindings(substituteSelf(want.fnReturnType, concreteT),
                     substType(got.ret, prov),
                     g.groupGenerics, solved, fnName, sp)

proc solveGroupArgs(tc: TypeChecker, g: Decl, concreteT: Type,
                    binds: var Table[string, Type],
                    outer: var Table[string, Type],
                    fnGenerics: seq[string], fnName: string, sp: Span) =
  ## `fn firstOf[C: Indexable[E], E]({c: C}) -> E` — E appears nowhere in the
  ## arguments, so the call site cannot infer it the ordinary way. Solve it
  ## from the CONFORMANCE instead: unify each requirement (with `Self` read as
  ## the concrete type) against the fn that concrete type actually declares,
  ## and whatever `E` has to be for that to hold is what E is. This is what an
  ## associated type does in Rust and Swift, arrived at through the group's
  ## own parameters rather than a second declaration form.
  ##
  ## Only ever fills parameters the use site left as a type param. An explicit
  ## `Indexable[int]` is a stated requirement, not a hole, and stays stated —
  ## a mismatch against it has to be reported, not quietly re-solved.
  if g.groupGenerics.len == 0: return
  let holes = groupArgHoles(binds, fnGenerics)
  if holes.len == 0: return
  var solved: Table[string, Type]
  tc.unifyRequirements(g, concreteT, solved, fnName, sp)
  for gp, outerName in holes:
    if solved.hasKey(gp) and solved[gp] != nil:
      binds[gp] = solved[gp]
      outer[outerName] = solved[gp]

proc checkIfaceBound(tc: TypeChecker, iname: string, concreteT: Type,
                     paramName, fnName: string, sp: Span) =
  ## `[T: AudioSource]` at a call: T must be one OBJECT that satisfies the
  ## interface — fixed at compile time, which is what makes a same-type
  ## member (`splice[A: Self]`) callable in the body. Inside another fn
  ## bounded by the same interface, T may be that fn's own type param.
  let n = if concreteT != nil and concreteT.kind == tkNamed: concreteT.name
          else: ""
  if tc.objDecls.hasKey(n) and iname in tc.objDecls[n].satisfies: return
  if tc.ifaceBoundOf(n) == iname: return
  let why =
    if n == iname:
      "an interface value's object type is known only at run time; pass a " &
      "concrete object, or take the parameter as `" & iname & "` instead of `" &
      paramName & "`"
    elif tc.objDecls.hasKey(n):
      "object '" & n & "' does not declare `satisfies " & iname & "`"
    else:
      typeName(concreteT) & " is not an object"
  fail("Type Error: '" & fnName & "' needs its type parameter '" & paramName &
       "' to be an object satisfying " & iname & ", but " & why, sp)

proc checkOneGroupBound(tc: TypeChecker, bound: Type, concreteT: Type,
                        paramName, fnName: string,
                        bindings: var Table[string, Type],
                        fnGenerics: seq[string], sp: Span) =
  ## Spec §5.5: does `concreteT` provide a free fn matching every signature
  ## the bound's group requires, `Self` read as `concreteT` and the group's
  ## own parameters read as the bound's arguments? No attach statement to
  ## consult — the check is fresh, structural-but-named, at this one
  ## instantiation. `tc.groupDecls`, never `tc.ifaceDecls`: a `[T: Speaker]`
  ## naming an INTERFACE is a different mistake with its own message (see
  ## whyNotAnObject's dkGroup arm for the inverse case).
  let groupName = groupNameOf(bound)
  # A type parameter of the ENCLOSING fn, already bounded by this group, meets
  # it by that bound: `outer[S: Source]` handing `S` on to `inner[S: Source]`.
  if concreteT != nil and concreteT.kind == tkNamed and
     tc.currentBounds.hasKey(concreteT.name):
    for have in tc.currentBounds[concreteT.name]:
      if groupNameOf(have) == groupName: return
  if not tc.groupDecls.hasKey(groupName):
    if tc.ifaceDecls.hasKey(groupName):
      tc.checkIfaceBound(groupName, concreteT, paramName, fnName, sp)
      return
    fail("Type Error: '" & groupName & "' used as a bound on '" & paramName &
         "' is not a declared group", sp)
    return
  let g = tc.groupDecls[groupName]
  let supplied = if bound != nil and bound.kind == tkApp: bound.args.len else: 0
  if supplied != g.groupGenerics.len:
    fail("Type Error: group '" & groupName & "' takes " &
         $g.groupGenerics.len & " type parameter(s), bound on '" & paramName &
         "' in '" & fnName & "' supplies " & $supplied, sp)
    return
  var binds = groupBindings(g, bound)
  tc.solveGroupArgs(g, concreteT, binds, bindings, fnGenerics, fnName, sp)
  for want in g.groupMembers:
    if want == nil or want.kind != dkFn: continue
    tc.checkGroupMember(want, concreteT, binds, groupName, paramName, fnName, sp)

proc reportedParamName(paramName: string, d: Decl): string =
  ## Get the reported parameter name, accounting for desugared group param names.
  result = paramName
  if paramName.startsWith("TuckGroupParam") and d != nil:
    for p in d.fnParams:
      if p.typ != nil and p.typ.kind == tkNamed and p.typ.name == paramName:
        return p.name

proc checkGroupBoundsSatisfied(tc: TypeChecker, fnName: string, sig: FnSig,
                               bindings: var Table[string, Type], sp: Span) =
  ## After a generic fn's type params are bound to concrete types, verify
  ## every `[T: Group]` bound actually holds (spec §5.5).
  ##
  ## Read from groupBoundsOf, which travels with the signatures, rather than
  ## from the declaration: a call to a generic fn in ANOTHER module has no
  ## declaration here, so the decl-keyed lookup silently skipped every
  ## cross-module call — no bound enforced, and no group parameter solved
  ## either, which left the call with a type param nothing could instantiate.
  ## That is the call a stdlib is made of: the verbs live in their own module.
  if not tc.groupBoundsOf.hasKey(fnName): return
  let allBounds = tc.groupBoundsOf[fnName]
  let d = tc.module.findDecl(dkFn, fnName)
  for i, paramName in sig.generics:
    if i >= allBounds.len: continue
    let bounds = allBounds[i]
    if bounds.len == 0 or not bindings.hasKey(paramName): continue
    let concreteT = bindings[paramName]
    if concreteT == nil or isFlexible(concreteT): continue
    let reportedName = reportedParamName(paramName, d)
    for bound in bounds:
      # A generic group's arguments are usually written in terms of the fn's
      # OTHER type params — `[C: Indexable[E], E]`. Bind them the same way the
      # bounded param itself was bound, so the requirement is checked against
      # the element type the call actually supplied rather than the letter E.
      tc.checkOneGroupBound(substType(bound, bindings), concreteT,
                            reportedName, fnName, bindings, sig.generics, sp)

proc recordCallTypeArgs(tc: TypeChecker, sig: FnSig,
                        bindings: Table[string, Type], e: Expr) =
  ## Hand codegen the type arguments it cannot work out for itself.
  ##
  ## A type param mentioned by some parameter is inferred by every backend's
  ## own host language, and passing it explicitly would only add noise. One
  ## mentioned by NONE of them cannot be — `fn firstOf[C: Indexable[E], E]({c: C}) -> E`
  ## has E solved from the group conformance, which is knowledge no host
  ## language has. Nim answers "cannot instantiate: 'E'", Odin declares the
  ## param as `$E: typeid` and then finds it missing at the call, and D cannot
  ## match the template. So the whole argument list is recorded, in
  ## declaration order, and each backend spells it its own way.
  ##
  ## Read off the SIGNATURE, not the declaration: a call to a generic fn in
  ## ANOTHER module has no decl in this one, and that is exactly the call a
  ## stdlib makes — the verbs live in their module and are called from every
  ## other. Keyed on the decl, every cross-module call silently recorded
  ## nothing and emitted an un-instantiable call.
  if sig.generics.len == 0: return
  var needsExplicit = false
  for g in sig.generics:
    var mentioned = false
    for p in sig.params:
      if typeMentionsName(p.typ, g):
        mentioned = true
        break
    if not mentioned:
      needsExplicit = true
      break
  if not needsExplicit: return
  var args: seq[Type]
  for g in sig.generics:
    if not bindings.hasKey(g): return
    let t = bindings[g]
    if t == nil or isFlexible(t): return
    args.add(t)
  setCallTypeArgs(semLayer, e, args)

proc recordIfaceInstance(tc: TypeChecker, fnName: string, sig: FnSig,
                         bindings: Table[string, Type], e: Expr) =
  ## A call to `fn join[T: AudioSource]` records what T is here, so
  ## iface_generics can clone `join` once per object type. Every type param,
  ## in declaration order; nil where one is unbound.
  if not tc.groupBoundsOf.hasKey(fnName): return
  var bounded = false
  for bs in tc.groupBoundsOf[fnName]:
    for b in bs:
      if tc.ifaceDecls.hasKey(groupNameOf(b)): bounded = true
  if not bounded: return
  var args: seq[Type]
  for g in sig.generics: args.add(bindings.getOrDefault(g))
  semLayer.setIfaceInstance(e, args)

proc checkWholeBind(tc: var TypeChecker, fnName: string, sig: FnSig, arg: Expr,
                    t: Type, bindings: var Table[string, Type]): bool =
  ## A single-param fn whose param accepts the value WHOLE takes it as-is
  ## (`9 addOne`, `server describe` where describe's param is the Server
  ## itself). Returns true when the value bound whole; only otherwise does
  ## the value's SHAPE matter — its fields map onto the params by name.
  ##
  ## An interface slot is checked BEFORE `compatible`: an interface name has
  ## no type declaration, so it resolves to Unknown, and Unknown is compatible
  ## with everything — the early return would otherwise accept any argument.
  let param = sig.params[0]
  let what = "argument to '" & fnName & "'"
  if tc.entersIfaceSlot(param.typ, t, arg, what): return true
  if sig.generics.len > 0:
    tc.inferBindings(param.typ, t, sig.generics, bindings, fnName, arg.span)
    tc.checkGroupBoundsSatisfied(fnName, sig, bindings, arg.span)
  let expected = substType(param.typ, bindings)
  if tc.compatible(t, expected): return true
  if tc.fieldsOf(t).len == 0:
    fail("Type Error: argument to '" & fnName & "' expects " &
         typeName(expected) & " but got " & typeName(t) &
         tc.howTheyDiffer(t, expected), arg.span)

proc paramNamed(sig: FnSig, name: string): Type =
  for p in sig.params:
    if p.name == name: return p.typ

proc boundNumeric(sig: FnSig, pt: Type, local: Table[string, Type]): Type =
  ## The numeric type a bare type-parameter `pt` is already bound to, or nil.
  if pt == nil or pt.kind != tkNamed or pt.name notin sig.generics: return nil
  let bound = local.getOrDefault(pt.name)
  if bound != nil and bound.kind == tkNamed and bound.name in NumericNames: bound
  else: nil

proc adoptBoundLiterals(tc: var TypeChecker, fnName: string, sig: FnSig,
                        arg: Expr, fields: var seq[ArgField]) =
  ## A generic fn's literal payload field takes the type its parameter was
  ## already bound to by ANOTHER field: `{items: bytes, value: 27} push` with
  ## `bytes: Seq[u8]` makes the 27 a `u8`, instead of binding `T` to `u8` and to
  ## `int` (#136). The non-literal fields bind first; then each bare numeric
  ## literal whose parameter is exactly a bound type parameter is retyped.
  if sig.generics.len == 0: return
  var local = initTable[string, Type]()
  for i, f in arg.fields:
    if isNumericLiteral(f.value): continue
    let pt = sig.paramNamed(f.name)
    if pt != nil:
      tc.inferBindings(pt, fields[i].typ, sig.generics, local, fnName, fields[i].span)
  for i, f in arg.fields:
    if not isNumericLiteral(f.value): continue
    let bound = boundNumeric(sig, sig.paramNamed(f.name), local)
    if bound != nil:
      tc.withExpected(bound): fields[i].typ = tc.synthesize(f.value)

proc payloadFields(tc: var TypeChecker, fnName: string, sig: FnSig, arg: Expr,
                   bindings: var Table[string, Type],
                   shapeKnown: var bool): seq[ArgField] =
  ## The payload's fields with their types, from a struct literal directly or
  ## from the shape of any other value. shapeKnown stays false for an Unknown
  ## payload, which is let through unchecked.
  if arg.kind == exkStruct:
    shapeKnown = true
    var hints = initTable[string, Type]()
    for p in sig.params: hints[p.name] = p.typ
    tc.withFieldHints(hints):
      for f in arg.fields:
        result.add((f.name, tc.synthFieldValue(f), f.value.span))
    tc.adoptBoundLiterals(fnName, sig, arg, result)
    return
  let t = tc.synthesize(arg)
  if isFlexible(t): return
  if sig.params.len == 1 and tc.checkWholeBind(fnName, sig, arg, t, bindings):
    return
  let fs = tc.fieldsOf(t)
  if fs.len > 0:
    shapeKnown = true
    for f in fs: result.add((f.name, f.typ, arg.span))

proc substituteParams(tc: var TypeChecker, fnName: string, sig: FnSig,
                      argFields: seq[ArgField],
                      bindings: var Table[string, Type]): seq[Param] =
  ## Infer type-param bindings from the payload, then check against the
  ## substituted signature (conflicts reported inside inferBindings).
  for p in sig.params:
    for af in argFields:
      if af.name == p.name:
        tc.inferBindings(p.typ, af.typ, sig.generics, bindings, fnName, af.span)
        break
  if argFields.len > 0:
    tc.checkGroupBoundsSatisfied(fnName, sig, bindings, argFields[0].span)
  for p in sig.params:
    result.add(Param(name: p.name, typ: substType(p.typ, bindings),
                     span: p.span))

proc payloadFieldExpr(e: Expr, name: string): Expr =
  ## The expression that supplied a payload field. The interface wrap is marked
  ## on the FIELD's expression, which is the value that becomes the pair —
  ## argFields carries only types, so the expression is fetched by name.
  result = e
  if e.args.len == 1 and e.args[0].kind == exkStruct:
    for f in e.args[0].fields:
      if f.name == name: result = f.value

proc holesOf(t: Type): HashSet[string] =
  ## The unsupplied fields of a record, empty for anything else.
  if t != nil and t.kind == tkRecord:
    for f in t.fields:
      if isUninit(f.typ): result.incl(f.name)

proc failIfCalleeReadsHole(tc: var TypeChecker, fnName, paramName: string,
                           af: ArgField) =
  ## Passing a partly-built record is fine unless the callee READS one of the
  ## holes.
  ##
  ## Checked here rather than in `compatible`, which sees only the declared
  ## types and would have to refuse every partial record — including the many
  ## a callee never looks at. Reported at the CALL site, because that is where
  ## the missing field can actually be supplied.
  let holes = holesOf(af.typ)
  if holes.len == 0: return
  let hit = tc.uninitFieldsRead(fnName, paramName, holes)
  if hit.len == 0: return
  fail(dcTyUninitRead,
       "'" & fnName & "' reads " &
       (if hit.len == 1: "field '" & hit[0] & "'" else: "fields " & $hit) &
       " of '" & paramName & "', which this call leaves " & UninitName &
       " — set " & (if hit.len == 1: "it" else: "them") & " before the call",
       af.span)

proc groupNamesOfUnion(tc: TypeChecker, t: Type): seq[Type] =
  ## `{x: Sortable + Hashable}` — a bound written directly on a PARAMETER's
  ## type, spec §5.5's other spelling of a group bound (alongside
  ## `fn f[T: Sortable + Hashable]`). Parses as an ordinary type composition
  ## (`+` already means "union these types' fields" — `type X = A + B`,
  ## §4.5) because the syntax genuinely is shared; nothing about the grammar
  ## marks a difference. What decides it is what the names on either side
  ## OF `+` actually declare: a `type` composes (real fields, real
  ## union); a `group` cannot — it has none — so `+` between group names can
  ## only mean the OTHER thing `+` does. Returns the group names when every
  ## member resolves to a `group`, empty when even one does not (a real
  ## composition, or a mix — treated as composition and left to fail there
  ## on its own terms rather than guessed at here).
  if t == nil: return
  # A SINGLE bound — `{item: Sortable}`, `{c: Indexable[E]}` — is not a union
  # at all; it is just the type. Only the `+`-joined form arrives as one.
  if t.kind != tkUnion:
    if tc.groupDecls.hasKey(groupNameOf(t)): return @[t]
    return @[]
  for m in t.members:
    if m == nil or not tc.groupDecls.hasKey(groupNameOf(m)):
      return @[]
  for m in t.members: result.add(m)

proc desugarGroupBoundParams(tc: var TypeChecker, m: Module) =
  ## Rewrites `{x: Sortable + Hashable}` into an ordinary bound generic —
  ## `fn f[TuckGroupParam0: Sortable + Hashable]({x: TuckGroupParam0})` — ONCE, here, right
  ## after group declarations are known and before anything else looks at a
  ## param's type. Every downstream consumer (body checking via
  ## substituteParams/checkWholeBind, call-site binding, codegen) already
  ## handles a named bound generic correctly and needs no separate case for
  ## the inline spelling — the alternative, teaching each of those the union
  ## shape directly, was tried first and meant re-deriving "is this really a
  ## bound" at every one of them instead of once, here.
  for d in m.decls:
    if d == nil or d.kind != dkFn: continue
    var nextIdx = 0
    for p in d.fnParams.mitems:
      let names = tc.groupNamesOfUnion(p.typ)
      if names.len == 0: continue
      let freshName = "TuckGroupParam" & $nextIdx
      inc nextIdx
      d.fnGenerics.add(freshName)
      d.fnGenericBounds.add(names)
      p.typ = tc.namedType(freshName, p.typ.span)

proc constructedAs(tc: TypeChecker, v: Expr, t: Type): Expr

proc constructInPlace(tc: var TypeChecker, v: Expr, t: Type) =
  ## `hs ..push {value: {name: "a"}}` on a `Seq[Header]`: the literal is a
  ## `Header`'s construction. `push` says `T`, so only this call knows which
  ## type that is; each backend printed an anonymous record (#397).
  if v.kind != exkStruct: return
  let literal = Expr()
  literal[] = v[]
  let built = tc.constructedAs(literal, t)
  if built == literal: return
  v[] = built[]
  discard tc.synthesize(v)

proc checkNamedField(tc: var TypeChecker, fnName: string, p: Param,
                     af: ArgField, e: Expr) =
  ## One payload field against the param that claimed it.
  let what = "field '" & p.name & "' of call to '" & fnName & "'"
  if tc.entersIfaceSlot(p.typ, af.typ, payloadFieldExpr(e, af.name), what):
    return
  if not tc.compatible(af.typ, p.typ):
    # The one param of std/seq written `Seq[T?]`: say why it is.
    let elem = seqElem(af.typ)
    let why = if fnName == "takeOut" and elem != nil:
                ": `takeOut` leaves `none` in the place, so the list must be able " &
                "to hold it. Fix: declare it `Seq[" & typeName(elem) & "?]`"
              else: ""
    fail("Type Error: field '" & p.name & "' of call to '" & fnName &
         "' expects " & typeName(p.typ) & " but got " & typeName(af.typ) & why &
         tc.howTheyDiffer(af.typ, p.typ), af.span)
  # `T` may have turned out to be a `S?` (`push` on a `Seq[S?]`).
  let v = payloadFieldExpr(e, af.name)
  if v != nil:
    tc.markIfPlainIntoOptional(v, af.typ, p.typ)
    tc.constructInPlace(v, p.typ)
  tc.failIfAnonymousForNamed(payloadFieldExpr(e, af.name), af.typ, p.typ, what)
  tc.failIfCalleeReadsHole(fnName, p.name, af)

proc claimByName(tc: var TypeChecker, fnName: string, params: seq[Param],
                 argFields: seq[ArgField], e: Expr, claimed: var seq[bool],
                 resolved: var seq[string]): seq[int] =
  ## Pass 1: every param takes the field of its own name. Returns the params
  ## left unmatched.
  for pi, p in params:
    if isSelfParam(p): continue
    var found = false
    for ai, af in argFields:
      if claimed[ai] or af.name != p.name: continue
      tc.checkNamedField(fnName, p, af, e)
      claimed[ai] = true
      resolved[pi] = af.name
      found = true
      break
    if not found: result.add(pi)

proc soleFieldOfType(tc: TypeChecker, params: seq[Param],
                     argFields: seq[ArgField],
                     claimed: seq[bool], pi: int): int =
  ## The one unclaimed field whose type matches this param exactly, or -1 when
  ## there is no such field or more than one.
  ##
  ## STRICT type equality rather than the looser `compatible` rule: widening
  ## int -> float is a coercion the user never wrote, and distinct types stay
  ## nominal (Milliseconds is not u32).
  ##
  ## Both sides are read as the ENCLOSING generic body spells its own type
  ## params: a solved param says `T` where a value in scope is typed
  ## `<typeparam:T>`, and `out.push {v}` on a `Seq[T]` found no field (#245).
  result = -1
  let wanted = typeName(substType(params[pi].typ, tc.bodyGenerics))
  for ai, af in argFields:
    if claimed[ai] or typeName(substType(af.typ, tc.bodyGenerics)) != wanted: continue
    if result >= 0: return -1   # ambiguous
    result = ai

proc receiverSideHint(tc: TypeChecker, fnName: string, p: Param): string =
  ## The unfilled param is a RECEIVER — `self: Bx`, where Bx declares
  ## `fnName` — so the payload was almost certainly written on the wrong side
  ## of the name. `{count: 7} b.grow` is not a member call; the receiver goes
  ## before the name and the payload after it.
  ##
  ## Worth its own sentence because the generic advice is UNFOLLOWABLE here:
  ## "add it, or alias a field to that name" tells the author to pass a `self`
  ## field, which is not a thing you pass — and never mentions the form that
  ## works. Empty string when this is an ordinary missing field.
  if fnName notin tc.objectMemberFns: return ""
  if p.typ == nil or p.typ.kind != tkNamed: return ""
  let owner = tc.typeDeclsByName.getOrDefault(p.typ.name)
  if owner == nil: return ""
  var declares = false
  for m in owner.members:
    if m != nil and m.kind == dkFn and m.name == fnName: declares = true
  if not declares: return ""
  # The fields are NOT echoed back. By the time this fires the payload has
  # been reassociated by the mis-parse, so the names here are not the ones the
  # author typed — printing them sent the reader after a field they never
  # wrote.
  "\n  '" & fnName & "' is declared inside " & p.typ.name &
    ", so it is reached through a receiver:\n" &
    "    <a " & p.typ.name & ">." & fnName & " {...}\n" &
    "  The receiver goes before the name and the payload after it. A payload " &
    "written\n  BEFORE a dotted name is a different form and supplies no " &
    "receiver."

proc claimByType(tc: var TypeChecker, fnName: string, params: seq[Param],
                 argFields: seq[ArgField], e: Expr, pending: seq[int],
                 claimed: var seq[bool], resolved: var seq[string]) =
  ## Pass 2: a param still unmatched takes the sole unclaimed field of its
  ## type. That lets a producer's output record feed a consumer whose param
  ## names differ, without an explicit alias() for every handoff.
  for pi in pending:
    let candidate = tc.soleFieldOfType(params, argFields, claimed, pi)
    if candidate < 0:
      let hint = tc.receiverSideHint(fnName, params[pi])
      let advice = if hint != "": hint
                   else: " (add it, or alias a field to that name)"
      fail("Type Error: call to '" & fnName & "' is missing required field '" &
           params[pi].name & ": " & typeName(params[pi].typ) & "'" & advice,
           e.span)
    claimed[candidate] = true
    resolved[pi] = argFields[candidate].name

proc bindPayloadFields(tc: var TypeChecker, fnName: string,
                       params: seq[Param], argStruct: Expr, sp: Span,
                       generics: seq[string],
                       solved: var Table[string, Type]): seq[Expr] =
  ## The method form's payload (`b.grow {...}`, `s ..withPort {...}`), bound
  ## to `params` by the same passes as any call — subset, then by name, then
  ## by type — and answered as one value per param, in param order.
  ##
  ## The method form kept its own by-name loop, so a field meant to claim a
  ## param BY TYPE was reported missing there while the same payload bound
  ## against a top-level fn (#20). It skipped what checkNamedField does per
  ## field, too: the interface wrap and the uninitialised-field read.
  ##
  ## `solved` holds what the receiver made of the fn's `generics`; the payload's
  ## fields add what they name.
  var argFields: seq[ArgField]
  if argStruct != nil:
    var hints = initTable[string, Type]()
    for p in params: hints[p.name] = p.typ
    tc.withFieldHints(hints):
      for f in argStruct.fields:
        argFields.add((f.name, tc.synthFieldValue(f), f.value.span))
  var params = params
  if generics.len > 0:
    for p in params.mitems:
      for af in argFields:
        if af.name == p.name:
          tc.inferBindings(p.typ, af.typ, generics, solved, fnName, af.span)
    for p in params.mitems: p.typ = substType(p.typ, solved)
  # The claim passes read the payload off a call's single argument.
  let call = Expr(span: sp, kind: exkCall,
                  args: (if argStruct != nil: @[argStruct] else: @[]))
  var claimed = newSeq[bool](argFields.len)
  var resolved = newSeq[string](params.len)
  let pending = tc.claimByName(fnName, params, argFields, call, claimed, resolved)
  tc.claimByType(fnName, params, argFields, call, pending, claimed, resolved)
  for pi, p in params:
    if resolved[pi] == "":
      # A `Self` param past the receiver's slot: no pass claims one.
      fail("Type Error: call to '" & fnName & "' is missing required field '" &
           p.name & ": " & typeName(p.typ) & "'", sp)
    result.add payloadFieldExpr(call, resolved[pi])

proc bindPayloadFields(tc: var TypeChecker, fnName: string,
                       params: seq[Param], argStruct: Expr, sp: Span): seq[Expr] =
  ## ...for a member with no generics of its own.
  var solved = initTable[string, Type]()
  tc.bindPayloadFields(fnName, params, argStruct, sp, @[], solved)

proc checkPayloadCall(tc: var TypeChecker, fnName: string, sig: FnSig, e: Expr,
                      bindings: var Table[string, Type]) =
  ## A call whose single argument is a payload: its fields satisfy the params.
  var shapeKnown = false
  let argFields = tc.payloadFields(fnName, sig, e.args[0], bindings, shapeKnown)
  if not shapeKnown: return  # Unknown payload — let it flow
  let params = if sig.generics.len > 0:
                 tc.substituteParams(fnName, sig, argFields, bindings)
               else: sig.params
  var claimed = newSeq[bool](argFields.len)
  var resolved = newSeq[string](params.len)  # param index -> field name
  let pending = tc.claimByName(fnName, params, argFields, e, claimed, resolved)
  tc.claimByType(fnName, params, argFields, e, pending, claimed, resolved)
  # Hand the decision to codegen, which would otherwise re-derive the mapping
  # by name and miss anything matched by type.
  if e.kind == exkCall:
    setArgFields(semLayer, e, resolved)

proc checkPositionalArgs(tc: var TypeChecker, fnName: string,
                         params: seq[Param], e: Expr) =
  ## One argument per param, checked in order.
  for i in 0 ..< params.len:
    if isSelfParam(params[i]): continue
    let t = tc.synthesize(e.args[i])
    if not tc.compatible(t, params[i].typ):
      fail("Type Error: argument " & $(i+1) & " to '" & fnName & "' expects " &
           typeName(params[i].typ) & " but got " & typeName(t) &
         tc.howTheyDiffer(t, params[i].typ), e.args[i].span)
    tc.failIfAnonymousForNamed(e.args[i], t, params[i].typ,
                               "argument " & $(i+1) & " to '" & fnName & "'")
    tc.markIfPlainIntoOptional(e.args[i], t, params[i].typ)

proc checkCallArgs(tc: var TypeChecker, fnName: string, sig: FnSig, e: Expr,
                   bindings: var Table[string, Type]) =
  ## Arguments reach a fn in one of two shapes: a single payload whose fields
  ## map onto the params, or one argument per param.
  tc.recordCallParams(fnName, sig.params, e)
  if e.args.len == 1 and sig.params.len > 0:
    tc.checkPayloadCall(fnName, sig, e, bindings)
  elif e.args.len == sig.params.len:
    tc.checkPositionalArgs(fnName, sig.params, e)
  else:
    for a in e.args: discard tc.synthesize(a)

# === CALL SYNTHESIS ========================================================
proc checkFnValueCall(tc: var TypeChecker, fnT: Type, e: Expr): Type =
  ## A call through a fn-typed VALUE: its parameter list is rebuilt from the
  ## tkFunc (names where it has them, `argN` otherwise) and checked like any
  ## call. The result is the fn type's return.
  if fnT == nil or fnT.kind != tkFunc:
    fail("Type Error: expression is not callable", e.span)
  var params: seq[Param]
  for i, typ in fnT.params:
    let name = if i < fnT.paramNames.len: fnT.paramNames[i] else: "arg" & $i
    params.add(Param(name: name, typ: typ, span: e.span))
  let sig: FnSig = (params: params, ret: fnT.result, generics: @[],
                 effects: fnT.funcEffects, resources: @[], errTypes: @[])
  var bindings = initTable[string, Type]()
  tc.checkCallArgs("<function>", sig, e, bindings)
  semLayer.markSlotCall(e, fnT.funcEffects)
  sig.ret

# What `{payload} name` MEANS: a construction, a restructuring builtin
# (alias/merge/bake), a distinct conversion, or a plain call. synthCall is the
# ordered chain that decides which — the same "first arm that claims it wins"
# shape as the field-access dispatch above.

proc calleeNameOf(tc: var TypeChecker, e: Expr): string =
  ## The name being called. `module::fn` against a KNOWN module (imported or
  ## pending-stubbed) is strict — the fn must exist; an unknown prefix stays
  ## gradual like any undeclared identifier, so sketch code keeps compiling.
  if e.callee == nil: return ""
  if e.callee.kind == exkVar: return e.callee.name
  if e.callee.kind != exkQualified: return ""
  let modName = if e.callee.modulePath.len > 0: e.callee.modulePath[0] else: ""
  result = modName & "::" & e.callee.qualName
  if modName in tc.knownModules and not tc.fnSigs.hasKey(result):
    fail("Type Error: module '" & modName & "' has no function '" &
         e.callee.qualName & "'", e.span)

proc aliasedFieldType(fields: seq[FieldDef], name: string): Type =
  ## The type of the field an alias renames, nil if there is no such field.
  for f in fields:
    if f.name == name: return f.typ
  nil

proc failIfDuplicateField(fields: seq[FieldDef], f: FieldDef, sp: Span,
                          op, source: string) =
  ## Every path that BUILDS a field set routes its additions through here, so
  ## a name landing twice is an error rather than a silent shadowing. `op` and
  ## `source` name the operation and where the collision came from, because
  ## the same collision means something different per caller — merge unions
  ## two members, alias renames two sources onto one target.
  ##
  ## Tuck has three field-combining paths: `+` composition (guarded
  ## separately by duplicates.nim's failIfComposedCollision), `merge`, and
  ## `alias`. alias went unguarded and emitted a Nim tuple with the same field
  ## written twice, which `nim check` rejects — a diagnostic about generated
  ## code the user never wrote. A fourth combiner must call this too.
  for existing in fields:
    if existing.name == f.name:
      fail("Type Error: duplicate " & op & " field '" & f.name & "' — " &
           source, sp)

proc asAliasCall(tc: var TypeChecker, e: Expr): Type =
  ## `expr alias(old: new, ...)` — restructure: the same values under renamed
  ## fields. The result is a REAL record type; consumers check against it.
  let recvT = tc.resolve(tc.synthesize(e.combRecv))
  let recvFields = tc.fieldsOf(recvT)
  var fields: seq[FieldDef]
  for (oldName, newExpr) in e.combArg.fields.items:
    let ft = aliasedFieldType(recvFields, oldName)
    if ft == nil:
      fail("Type Error: alias source field '" & oldName &
           "' does not exist on " & typeName(recvT), e.span)
    if newExpr == nil or newExpr.kind != exkVar:
      fail("Type Error: alias target must be a plain field name: " &
           oldName & ": newName", e.span)
    let renamed = FieldDef(name: newExpr.name, span: e.span,
                           typ: ft)
    failIfDuplicateField(fields, renamed, e.span, "alias",
                         "two sources renamed onto the same target")
    fields.add(renamed)
  Type(span: e.span, kind: tkRecord, fields: fields)

proc asMergeCall(tc: var TypeChecker, e: Expr): Type =
  ## `{a, b} merge` — flatten the UNION of the member structs' fields into
  ## one flat struct.
  var fields: seq[FieldDef]
  for (mname, mexpr) in e.combRecv.fields.items:
    let mt = tc.resolve(tc.synthesize(mexpr))
    if mt == nil:
      fail("Type Error: merge member '" & mname & " has no known type",
           mexpr.span)
    let mfs = tc.fieldsOf(mt)
    if mfs.len == 0:
      fail("Type Error: merge member '" & mname & "' must be a struct, " &
           "got " & typeName(mt), mexpr.span)
    for f in mfs:
      failIfDuplicateField(fields, f, e.span, "merge",
                           "the same name is contributed by two members")
      fields.add(f)
  if fields.len == 0:
    fail("Type Error: merge needs at least one typed record member", e.span)
  Type(span: e.span, kind: tkRecord, fields: fields)

proc applyBakeOverride(tc: var TypeChecker, recvT: Type,
                       fields: var seq[FieldDef],
                       name: string, valExpr: Expr) =
  ## One `slot: value` from a bake payload. The slot must already be DECLARED
  ## on the receiver: bake fixes a field in place, it never widens the record
  ## (2026-09-06 ruling — adding is `merge`'s job). It used to add instead,
  ## which let `examples/03-functions-bake.tuck` bake an `op` its context
  ## struct never declared, and silently turned a named record into an
  ## anonymous one. A value keeps the field's declared type; fn refs come
  ## through as Unknown and pass gradually.
  let vt = tc.synthesize(valExpr)
  for f in fields.mitems:
    if f.name != name: continue
    # A field the construction skipped is `<uninit>[T]`. Supplying it is a
    # WRITE, and unwrapUninit is the helper for "what shape is this?" as
    # opposed to "may I read it?" — comparing against the marked type made
    # `{a: 5} P` then `bake {b: 2}` report `expects int <uninit> but got int`.
    # The write also fills the hole, so the marker comes off.
    let declared = unwrapUninit(f.typ)
    if not isFlexible(vt) and not tc.compatible(vt, declared):
      fail("Type Error: bake override '" & name & "' expects " &
           typeName(declared) & " but got " & typeName(vt) &
         tc.howTheyDiffer(vt, declared), valExpr.span)
    f.typ = declared
    return
  fail(dcTyNoSuchField,
       "'" & typeName(recvT) & "' has no field '" & name &
       "' — `bake` FIXES a declared slot to a value, it cannot add one. " &
       "Fix: declare the slot on the record (a fn slot is a `fnsig` field, " &
       "left unset at construction until a bake fills it), or use `merge`, " &
       "which is the combinator that widens a record",
       valExpr.span)

proc asBakeCall(tc: var TypeChecker, e: Expr): Type =
  ## `expr bake {slot: :fn, arg: value, ...}` — partial application: fix a
  ## DECLARED slot of the context struct to a value, so callers downstream no
  ## longer supply it. Fixing a `fnsig` slot is what narrows the call.
  let recvT = tc.resolve(tc.synthesize(e.combRecv))
  var fields = tc.fieldsOf(recvT)
  if fields.len == 0:
    fail("Type Error: bake receiver has no declared fields", e.span)
  for (name, valExpr) in e.combArg.fields.items:
    tc.applyBakeOverride(recvT, fields, name, valExpr)
  Type(span: e.span, kind: tkRecord, fields: fields)

proc asWithCall(tc: var TypeChecker, e: Expr): Type =
  ## `expr with {field: value, ...}` — the copy-modify-return shortcut, as
  ## one expression: a copy of the receiver with the named fields replaced,
  ## and nothing else changed.
  ##
  ## Type preservation is the point. It is what lets a fn write
  ## `return self with {done: true}` and satisfy `-> Task`, instead of the
  ## dance TK-TY15 otherwise dictates (`var s = self` / chain / `return s`).
  ## The NAMED type is what the result is, and what a message should say —
  ## resolving is only for reading the fields out.
  ##
  ## `with` therefore cannot introduce a field: a grown shape is no longer
  ## the type the receiver was. That rule is `with`'s alone — `bake` builds
  ## up a context struct and is free to widen it.
  let recvT = tc.synthesize(e.combRecv)
  # A sum has variants, not fields: `s with {n: 3}` on a `Sess` was accepted
  # and no backend built it (audit T14). Spec: `with` replaces a field of a
  # DECLARED record.
  let body = tc.resolve(recvT)
  if body != nil and body.kind == tkSum:
    fail(dcTyNoSuchField,
         "`with` replaces fields of a record, and " & typeName(recvT) &
         " is a sum type, which has variants. Fix: build the variant you " &
         "mean, `{...} " & typeName(recvT) & ".<Variant>`", e.span)
  let fields = tc.fieldsOf(body)
  if fields.len == 0:
    for (_, valExpr) in e.combArg.fields.items: discard tc.synthesize(valExpr)
    return recvT                      # sketch receiver — stays gradual
  var supplied: seq[string]
  for (name, valExpr) in e.combArg.fields.items:
    var declared: Type = nil
    for f in fields:
      if f.name == name: declared = unwrapUninit(f.typ)
    if declared == nil:
      fail(dcTyNoSuchField,
           "'" & typeName(recvT) & "' has no field '" & name &
           "' — `with` replaces a record's existing fields, it cannot add " &
           "one. Fix: check the spelling against the type's declaration",
           valExpr.span)
    let vt = tc.synthesize(valExpr)
    if not isFlexible(vt) and not tc.compatible(vt, declared):
      fail("Type Error: `with` field '" & name & "' expects " &
           typeName(declared) & " but got " & typeName(vt) &
         tc.howTheyDiffer(vt, declared), valExpr.span)
    supplied.add(name)
  # Writing a field the construction skipped FILLS it, so the result must no
  # longer carry `<uninit>` there — otherwise reading it back is TK-TY16 over
  # a hole that was just plugged. Only an anonymous record can carry markers;
  # a named receiver resolves to its declaration, which has none.
  result = recvT
  for name in supplied: result = filled(result, name)

proc inferConstructionArgs(tc: var TypeChecker, e: Expr, calleeName: string,
                           gs: seq[string],
                           bindings: var Table[string, Type]) =
  ## Bind a generic type's params from the payload's field types.
  if e.args.len != 1 or e.args[0].kind != exkStruct:
    for a in e.args: discard tc.synthesize(a)
    return
  let declFields = getFieldsForType(semLayer, tc.module, tc.typeDecls[calleeName])
  var given: seq[(Expr, Type, Type)]   # a field's value, its type, its place
  for f in e.args[0].fields:
    # Each field is synthesized UNDER its declared type, with whatever the
    # bindings already know substituted in — the same treatment
    # synthFieldValue gives a non-generic construction. It is what lets the
    # `[]` in `fn newTable[K, V]() -> Table[K, V]: return {entries: []} Table`
    # find its element type instead of dying as TK-TY20: seedFromExpected has
    # already bound K and V from the return type by the time this runs.
    var want: Type = nil
    for df in declFields:
      if df.name == f.name:
        want = substType(df.typ, bindings)
        break
    var ft: Type
    tc.withExpected(want):
      ft = tc.synthesize(f.value)
    for df in declFields:
      if df.name == f.name:
        tc.inferBindings(df.typ, ft, gs, bindings, calleeName, f.value.span)
        given.add((f.value, ft, df.typ))
        break
  # A plain `T` into a `T?` field is wrapped, as in a plain construction —
  # judged once every binding is known, so `next: R?` reads `?IntsRef`.
  for (v, got, place) in given:
    tc.markIfPlainIntoOptional(v, got, substType(place, bindings))

proc seedFromExpected(tc: var TypeChecker, calleeName: string,
                      gs: seq[string], bindings: var Table[string, Type]) =
  ## Take the type params from the context when it names this very type —
  ## `-> Table[K, V]` around a `{...} Table`. Only an application of the same
  ## base with the right arity says anything; anything else is left to the
  ## payload.
  let want = tc.resolve(unwrapEffect(tc.expectedType))
  if want == nil or want.kind != tkApp or want.base == nil: return
  if want.base.kind != tkNamed or want.base.name != calleeName: return
  if want.args.len != gs.len: return
  for i, g in gs:
    if want.args[i] != nil and not isFlexible(want.args[i]):
      bindings[g] = want.args[i]

proc asGenericConstruction(tc: var TypeChecker, e: Expr,
                           calleeName: string): Type =
  ## `{value: 5} Box` — infer the type params from the payload fields; the ty
  ## stamp lets codegen emit the explicit Box[int](...) Nim needs.
  let gs = tc.typeGenerics[calleeName]
  var bindings = initTable[string, Type]()
  # The EXPECTED type seeds the bindings before the payload refines them:
  # `fn newTable[K, V]() -> Table[K, V]: return {entries: []} Table` has
  # nothing in the payload to infer K and V from — the answer is in the
  # return type the context already knows. Seeding first also makes the
  # per-field hints computable, which is what lets the `[]` in that payload
  # find its element type instead of dying as TK-TY20.
  tc.seedFromExpected(calleeName, gs, bindings)
  tc.inferConstructionArgs(e, calleeName, gs, bindings)
  var gargs: seq[Type]
  for g in gs:
    if not bindings.hasKey(g):
      fail("Type Error: cannot infer generic parameter '" & g & "' of '" &
           calleeName & "' from the construction payload", e.span)
    gargs.add(bindings[g])
  Type(span: e.span, kind: tkApp, args: gargs,
       base: tc.namedType(calleeName, e.span))

proc namedFnDecl(tc: TypeChecker, name: string, callee: Expr): Decl =
  ## The fn a call NAMING `name` reaches in this module's scope: its own
  ## top-level fn, else the import that owns the bare name here (not
  ## whichever same-named fn the program-wide table holds, A112), else the
  ## program's fn by the callee's key (`mod::fn`).
  # An import's fn before "whatever is filed under the name": that fallback
  # answered with a local object's member of the name, and the call's edge
  # pointed at it (audit M6).
  if not tc.importedFnNamed(name): result = tc.topLevelDeclOfFn(name)
  if result == nil:
    let owner = tc.bareOwnerOf.getOrDefault(name)
    if owner != "": result = semLayer.programFn(owner & "::" & name)
  if result == nil and callee != nil: result = semLayer.programFn(callKey(callee))

proc payloadSelfMember(tc: TypeChecker, e: Expr, name: string): Decl =
  ## `{self: p} count`: the member `name` of the object `p` is, or nil. The
  ## payload says which fn it is meant for; read off a named `self` bound in
  ## scope, so nothing is synthesized twice. It was decided by the NAME alone,
  ## and an import's `count` took the call (audit M6).
  if e.args.len != 1 or e.args[0] == nil or e.args[0].kind != exkStruct: return nil
  for f in e.args[0].fields:
    if f.name != "self" or f.value == nil or f.value.kind != exkVar: continue
    let (found, b) = tc.lookup(f.value.name)
    if not found or b.typ == nil or b.typ.kind != tkNamed: return nil
    let obj = tc.objDecls.getOrDefault(b.typ.name)
    if obj != nil: return findObjectMember(obj, name)
  nil

proc withResultHoles(tc: var TypeChecker, fnName: string, e: Expr,
                     ret: Type): Type =
  ## `ret`, as the record it is with the fields the call leaves unsupplied
  ## marked (typecheck_flow.returnHoles); `ret` itself when there are none.
  let rt = tc.resolve(ret)
  if rt == nil or rt.kind != tkRecord: return ret
  var argHoles: Table[string, HashSet[string]]
  if e.args.len == 1 and e.args[0] != nil and e.args[0].kind == exkStruct:
    for f in e.args[0].fields:
      argHoles[f.name] = holesOf(tc.resolve(semLayer.typeFor(f.value)))
  var declared: seq[string]
  for f in rt.fields: declared.add f.name
  let holes = tc.returnHoles(fnName, argHoles, declared)
  if holes.len == 0: return ret
  result = rt
  for h in holes: result = unfilled(result, h)

proc asDeclaredCall(tc: var TypeChecker, e: Expr, calleeName: string): Type =
  ## A call to a fn with a known signature. NAMES the callee, so a top-level
  ## fn wins over an object member of the same name.
  # Arguments in front of a name make it a CALL (a field is a value, a fn
  # reference is invoked another way), so the name means a fn: the member of
  # the object the payload's `self` names, else this module's own fn, else an
  # import's (sigOfCallByName).
  let selfMember = tc.payloadSelfMember(e, calleeName)
  let sig: FnSig = if selfMember != nil:
              (selfMember.fnParams, selfMember.fnReturnType,
               selfMember.fnGenerics, selfMember.fnEffects,
               selfMember.fnResourceKinds, selfMember.fnErrorTypes)
            else: tc.sigOfCallByName(calleeName)
  # The name resolved here; record the edge so later passes read the answer
  # instead of scanning the decl list to re-derive it.
  # A payload call names a fn directly, so prefer the top-level one over an
  # object member that shares the name.
  # EVERY spelling resolves here, once: a local fn, an imported one written
  # bare, `mod::fn`, an extern. Later passes read this edge (ast_query.
  # calleeDecl) instead of each re-deriving it from the name it happens to
  # know how to read; the stage check `assertCallEdges` holds every call to
  # a fn with a body to having one.
  # A member is reached by its receiver (`memberCallDecl` reads the payload's
  # `self`), so it gets no name edge.
  let calleeDecl = if selfMember != nil: nil
                   else: tc.namedFnDecl(calleeName, e.callee)
  if calleeDecl != nil:
    resolveTo(semLayer, e, calleeDecl)
    e.endsProgram = isSysExit(calleeDecl)
  # The other half of TK-TY27: this call NAMED the fn, so it reaches the
  # top-level one while an object's member of the same name sits beside it.
  # Said here as well as at the receiver form, because the confusion runs
  # both ways — the two spellings read alike and each silently reaches the
  # other's function if written the other way round.
  if calleeName in tc.objectMemberFns and
     tc.topLevelFnDecl.hasKey(calleeName):
    warn(dcTyMemberShadowsFn,
         "'" & calleeName & "' names both a top-level fn and an object's own " &
         "member. This call names the fn, so the TOP-LEVEL one is used here. " &
         "Write `<receiver>." & calleeName & "` to reach the member.",
         e.span.line, e.span.col)
  var bindings = initTable[string, Type]()
  tc.checkCallArgs(calleeName, sig, e, bindings)
  tc.failIfWritesImmutable(e, calleeDecl)
  # A fn with no `->` returns `void` — exactly as if it said `-> void` (ruled
  # 2026-09-27, #5). Without this the resolved call answers nil and falls
  # into synthCall's undeclared-callee error — the callee IS declared, only
  # its result type is omitted.
  let ret = if sig.ret == nil: Type(span: e.span, kind: tkNamed, name: "void")
            else: sig.ret
  if sig.generics.len == 0: return tc.withResultHoles(calleeName, e, ret)
  tc.recordCallTypeArgs(sig, bindings, e)
  tc.recordIfaceInstance(calleeName, sig, bindings, e)
  for g in sig.generics:
    if not bindings.hasKey(g):
      fail("Type Error: cannot infer generic parameter '" & g & "' of call to '" &
           calleeName & "'", e.span)
  for given in bindings.values: tc.failIfNoLength(calleeDecl, given, e.span)
  substType(ret, bindings)

proc viaTransitionChain(e: Expr): bool =
  ## Is this construction fed by a transitionTo chain? That is a transition,
  ## not a direct construction — sealed rules allow it (the runtime matrix
  ## checks it).
  for a in e.args:
    if a == nil or a.kind != exkCall or a.callee == nil: continue
    if (a.callee.kind == exkVar and a.callee.name == "transitionTo") or
       (a.callee.kind == exkField and a.callee.fieldName == "transitionTo"):
      return true
  false

proc synthCalleeType(tc: var TypeChecker, e: Expr): Type =
  ## The callee's own type, synthesized in a transition context when the
  ## construction is fed by a transitionTo chain.
  let prevCtx = tc.transitionCtx
  if viaTransitionChain(e): tc.transitionCtx = true
  result = tc.synthesize(e.callee)  # variant constructions carry their type
  tc.transitionCtx = prevCtx

proc failIfChainAfterPayloadCall(tc: TypeChecker, e: Expr) =
  ## `{x: v} takesInt.len` — the callee LOOKS like `{args} c.op` (calling
  ## through a slot, examples/31-fnsig-callback.tuck's `{a, b} c.add`), and
  ## the parser cannot tell them apart: both are `name.field` as a payload
  ## callee. What decides it is whether the base name is a real value that
  ## could HOLD a field — `c` is (a `let`-bound variable), a plain top-level
  ## `fn` is not. `takesInt.len` can only be the OTHER thing: a chain landed
  ## on `.len` meaning to read the CALL's result, `{x: v} takesInt` — TK-PA14,
  ## the sibling of TK-PA13's "a call inside a payload" for the direction a
  ## payload call chains OUT rather than nests IN.
  ##
  ## Not just a style rule: this shape used to reach codegen as one
  ## expression and skip verifying the call's own arguments against its
  ## declared params entirely (found spiking the `group` feature; reproduced
  ## with an ordinary non-generic call — `{x: "not an int"} takesInt.len`
  ## passed where `takesInt` declares `x: int`).
  ##
  ## Walks to the BASE of the dotted chain, not just one hop — a plain fn
  ## invalidates the whole chain regardless of depth. `{x: 1}
  ## takesInt.invoke.len` (found the same way, chaining `.invoke` — the
  ## fn-ref invocation operator — onto a plain call before reading `.len`)
  ## is the identical mistake one field deeper; checking only `e.callee`'s
  ## immediate receiver missed it.
  if e.callee == nil or e.callee.kind != exkField: return
  var base = e.callee.receiver
  while base != nil and base.kind == exkField: base = base.receiver
  if base == nil or base.kind != exkVar: return
  if base.name notin tc.topLevelFns: return
  fail(dcTyChainAfterPayloadCall,
       "'" & base.name & "' is a fn, not a value with fields — " &
       "`{payload} " & base.name & "` is a complete call; whatever " &
       "follows it reads as chained onto its RESULT, which needs a `let` " &
       "first, not more dots on the same line.", e.span)

proc isRegistryRaiseCall(e: Expr): bool =
  ## Is `e` `{payload} Registry.raise Event` — a call whose callee is the
  ## raise of a declared registry event?
  e != nil and e.callee != nil and e.callee.kind == exkCall and
    e.callee.callee != nil and e.callee.callee.kind == exkVar and
    registryEventOwner(e.callee.callee.name) != ""

proc raisedEventFields(e: Expr): seq[FieldDef] =
  ## The payload fields the event a raise names declares.
  let ev = e.callee.callee.name
  let reg = registryEventOwner(ev)
  if reg notin semLayer.registryNames: return
  for v in semLayer.registryNames[reg].variants:
    if v.name == ev: return v.fields

proc asVariantPayloadCall(tc: var TypeChecker, e: Expr): Type =
  ## `{payload} Type.Variant` — the payload-first spelling of the same
  ## construction `Type.Variant {payload}` is. The callee already answered
  ## with the owner type (asVariantConstruction, including the sealed rule),
  ## but it never saw the payload — that rides on this outer call, so the
  ## payload is validated here against the variant's declared fields and the
  ## call answers the owner type. Anything that is not literally
  ## `TypeName.Variant` declines, so calling a sum-valued FIELD still fails
  ## below as calling a non-callable.
  if e.callee == nil or e.callee.kind != exkField: return nil
  let recv = e.callee.receiver
  if recv == nil or recv.kind != exkVar: return nil
  if not tc.typeDecls.hasKey(recv.name): return nil
  let declared = tc.typeDecls[recv.name]
  if declared.kind != tkSum or not declared.hasVariant(e.callee.fieldName):
    return nil
  if e.args.len != 1 or e.args[0] == nil or e.args[0].kind != exkStruct:
    return nil
  let gs = tc.typeGenerics.getOrDefault(recv.name)
  if gs.len > 0:
    return tc.genericVariant(recv.name, e.callee.fieldName, e.args[0], declared, gs, e.span)
  tc.checkVariantPayload(declared, e.callee.fieldName, e.args[0], e.span)
  tc.namedType(recv.name, e.span)

proc asIndirectCall(tc: var TypeChecker, e: Expr): Type =
  ## A callee that is not a bare name. Calling THROUGH a fnsig-typed slot
  ## (`{args} c.op` where op: Adder) validates the args against the named
  ## signature and yields its return type; anything else keeps the callee's
  ## own type.
  tc.failIfChainAfterPayloadCall(e)
  result = tc.synthCalleeType(e)
  let calleeT = tc.resolve(result)
  let viaSig = tc.checkThroughFnSig(calleeT, e)
  if viaSig != nil: return viaSig
  if calleeT != nil and calleeT.kind == tkFunc:
    return tc.checkFnValueCall(calleeT, e)
  let viaVariant = tc.asVariantPayloadCall(e)
  if viaVariant != nil: return viaVariant
  if calleeT == nil or isFlexible(calleeT):
    # The callee side never resolved to a type with a known shape — an
    # abstract receiver (`who.speak` with `who: T`), an open `Self`, or an
    # already-reported error flowing through. There is nothing callable OR
    # uncallable here, so judging the call is impossible; check the args
    # for their side effects and keep the callee's own type, exactly as
    # the old gradual tail did. A CONCRETE non-callable still falls
    # through to the error below.
    for a in e.args: discard tc.synthesize(a)
    if result != nil: return result
    return afterErrorType(e.span)
  if isRegistryRaiseCall(e):
    # The event's declared fields are the payload's expected types, as a
    # construction's are: `{fault: Hungup}` picks Fault's Hungup (A93).
    var hints = initTable[string, Type]()
    for fd in raisedEventFields(e): hints[fd.name] = fd.typ
    tc.withFieldHints(hints):
      for a in e.args: discard tc.synthesize(a)
    return result
  for a in e.args: discard tc.synthesize(a)
  fail("Type Error: expression is not callable", e.span)

proc declaredFieldsOf(tc: TypeChecker, e: Expr, calleeName: string): seq[FieldDef] =
  ## The fields a construction is measured against.
  ##
  ## Objects keep theirs in objFields, not typeBody, and getFieldsForType only
  ## reaches those through a recorded decl edge — which a bare construction has
  ## not got. objDecls is the checker's own table and answers directly.
  if tc.objDecls.hasKey(calleeName):
    composedFields(tc.module, tc.objDecls[calleeName])
  else:
    getFieldsForType(semLayer, tc.module, tc.namedType(calleeName, e.span))

proc suppliedFieldTypes(tc: var TypeChecker, e: Expr): Table[string, Type] =
  ## The payload's fields by name, typed.
  ##
  ## Synthesized here rather than read back from semLayer: the stamp is
  ## deliberately stripped of `<uninit>` markers (codegen must never see one),
  ## and the marker is exactly what this needs. Mirrors synthStruct's own
  ## per-field expectedType hint: this walks the same fields a SECOND
  ## time (asNamedCallee's own synthesize pass is the first), bypassing
  ## synthStruct entirely, so a bare variant field value needs
  ## the same hint set here too or it resolves once and fails the next.
  if e.args.len == 1 and e.args[0] != nil and e.args[0].kind == exkStruct:
    for f in e.args[0].fields:
      result[f.name] = tc.synthFieldValue(f)

proc constructedField(d: FieldDef, supplied: Table[string, Type],
                      sp: Span, holes: var bool): FieldDef =
  ## One field of a construction: supplied, supplied-but-itself-holed, or
  ## missing.
  ##
  ## A supplied field keeps the type of the VALUE given for it whenever that
  ## value carries holes of its own — that is what stops nesting from
  ## laundering. Storing a partly-built Inner into an Outer makes the Outer
  ## carry Inner's hole, so `o.inner.b` is refused just as `i.b` would be.
  ## Everywhere else the DECLARED type is kept, so nothing else shifts.
  if not supplied.hasKey(d.name):
    holes = true
    return FieldDef(name: d.name, typ: markUninit(d.typ, sp), span: d.span)
  let vt = supplied[d.name]
  if vt != nil and vt.kind == tkRecord and anyUninit(vt):
    holes = true
    return FieldDef(name: d.name, typ: vt, span: d.span)
  d

proc failIfCtorFieldMistyped(tc: var TypeChecker, e: Expr, calleeName: string,
                             declared: seq[FieldDef],
                             supplied: Table[string, Type]) =
  ## Every field a construction SUPPLIES must fit the type the declaration
  ## gives it.
  ##
  ## Nothing checked this. `{n: "oops"} Holder` against `n: int` typed clean,
  ## emitted `tuck_Holder(n: "oops")`, and the BACKEND's compiler reported it
  ## — against generated code the author never wrote. The same hole is why a
  ## `{a: str} -> str` fn could be stored in a `{x: int} -> bool` fnsig slot
  ## (issue #13): the store was a construction field, and the `fnRefVerdict`
  ## machinery that would have refused it was simply never reached. Calls
  ## have had this check all along (checkArgField); constructions had not.
  ##
  ## Only SUPPLIED fields: a missing one is a hole, which constructedField
  ## marks and TK-TY16 reports separately.
  for d in declared:
    if not supplied.hasKey(d.name): continue
    let vt = supplied[d.name]
    if vt == nil or d.typ == nil: continue
    if tc.entersIfaceSlot(d.typ, vt, payloadFieldExpr(e, d.name),
                          "field '" & d.name & "' of '" & calleeName & "'"):
      continue
    if tc.compatible(vt, d.typ): continue
    fail(dcTyCtorFieldType,
         "field '" & d.name & "' of '" & calleeName & "' expects " &
         typeName(d.typ) & " but got " & typeName(vt) &
         tc.howTheyDiffer(vt, d.typ), e.span)

proc constructedType(tc: var TypeChecker, e: Expr, calleeName: string): Type =
  ## `{fields} TypeName` — the declared type, EXCEPT that any declared field
  ## the payload did not supply comes back marked `<uninit>`.
  ##
  ## No holes ⇒ the plain nominal type, byte-identical to before this feature,
  ## so the common path is untouched. Only a partial construction yields a
  ## structural record — normal here: asAliasCall and asMergeCall already
  ## return synthesized tkRecords that match no declaration.
  ##
  ## The marker rides on the FIELD's type, never on the record's: a marked
  ## record would hit synthFieldAccess's isWrapper gate and make even reading
  ## a SUPPLIED field an error.
  let declared = tc.declaredFieldsOf(e, calleeName)
  let nominal = tc.namedType(calleeName, e.span)
  if declared.len == 0: return nominal
  let supplied = tc.suppliedFieldTypes(e)
  tc.failIfCtorFieldMistyped(e, calleeName, declared, supplied)
  var holes = false
  var fs: seq[FieldDef]
  for d in declared: fs.add(constructedField(d, supplied, e.span, holes))
  if not holes: return nominal
  let body = tc.typeDecls.getOrDefault(calleeName)
  Type(span: e.span, kind: tkRecord, fields: fs,
       identity: if body == nil: @[] else: body.identity)

const ParenBuiltinNames = ["sizeof", "alignof", "offsetof"]
  ## Mirrors parser_expr.ParenBuiltins (not imported here — the checker
  ## deliberately does not depend on the parser stage). `sizeof(int)` reads
  ## like a call, but `int` names a TYPE, not a value in scope — codegen
  ## already reads it as bare text (asParenBuiltinOdin/D), never as a typed
  ## expression. Synthesizing the arg as an ordinary value used to be
  ## tolerated only because a bare unresolved name silently degraded to
  ## Unknown; now that synthBareVariant's fallback is a real error, a
  ## primitive type name (int, str, ...) has nowhere to resolve FROM as a
  ## value — it was never one.

proc failIfPlainConversionCall(tc: TypeChecker, e: Expr, name: string) =
  ## TK-TY57: a number becomes another by `~` or `^`, which say whether it can
  ## lose (owner, 2026-12-25). `{value: 5} u8` stays: the compiler knows the
  ## value, and it has to fit, as in a cast. A named type's own rule says what
  ## it does with a value that does not.
  let v = convertedValue(e)
  if v == nil: return
  let src = tc.resolve(semLayer.typeFor(v))
  if src == nil or not isNumeric(src): return
  let known = evalConstExpr(tc.module, v)
  let to = tc.aliasRoot(Type(kind: tkNamed, name: name))
  let root = if to.isNumeric: to else: tc.resolve(to)
  if not root.isNumeric: return
  let rule = overflowRule(tc.typeDecls.getOrDefault(to.name, nil))
  if known.isSome and rule in ["", "trapping"] and not fitsIn(root.name, known.get):
    fail(dcTyCastOutOfRange, $known.get & " does not fit " & name, e.span)
  if to.isNumeric and known.isNone and not isConstOperand(tc.module, v):
    fail(dcTyConversionCall, "converting " & src.name & " to " & name &
         " is written `" & castSpelling(src.name, to.name) & "` after the value, " &
         "not as a call of the type", e.span)

proc synthArgsAs(tc: var TypeChecker, e: Expr, name: string): Type =
  ## Type the arguments, then answer with a named type regardless — a
  ## conversion, where the args are checked but the result is the target type.
  ##
  ## The argument is typed with NO expectation, which is the whole point of a
  ## conversion: the source is whatever it already is, and the target is what
  ## comes out. Letting the target reach the argument made
  ## `{value: v + 32} u8` stamp the LITERAL as u8 while `v` stayed an int,
  ## and Nim answered "type mismatch: tuck_v + 32'u8". Found writing
  ## core.str's ASCII case fold.
  tc.withExpected(nil):
    for a in e.args: discard tc.synthesize(a)
  tc.failIfPlainConversionCall(e, name)
  tc.namedType(name, e.span)

proc synthCombinator(tc: var TypeChecker, e: Expr): Type =
  ## The record combinators each require a struct payload.
  let needsPayload = e.comb != ckMerge
  let haveStruct = if needsPayload: e.combArg != nil and
                                    e.combArg.kind == exkStruct
                   else: e.combRecv != nil and e.combRecv.kind == exkStruct
  if not haveStruct:
    fail("Type Error: record combinator requires a struct payload", e.span)
  case e.comb
  of ckAlias: tc.asAliasCall(e)
  of ckMerge: tc.asMergeCall(e)
  of ckBake: tc.asBakeCall(e)
  of ckWith: tc.asWithCall(e)

proc builtThroughAlias(tc: TypeChecker, name: string): string =
  ## The record or object `name` is a plain alias of (`type Q = P`), else ""
  ## (#263). `{...} Q` builds a `P`: an alias IS the type it names, and only
  ## that type has a constructor on every backend.
  if name in tc.distinctNames or tc.fnSigs.hasKey(name): return ""
  result = tc.aliasRoot(Type(kind: tkNamed, name: name)).name
  let body = tc.typeDecls.getOrDefault(result, nil)
  if body != nil and body.kind == tkNamed and body.attrs.len == 0 and
     tc.objDecls.hasKey(body.name): return body.name
  if result == name or not tc.isRecordDecl(result): result = ""

proc asNamedCallee(tc: var TypeChecker, e: Expr, calleeName: string): Type

proc asAliasConstruction(tc: var TypeChecker, e: Expr, name: string): Type =
  ## `{...} Q` where `type Q = P`, or `type Q = Box[int]`: the construction of
  ## the type `Q` names, which the call is rewritten to name. nil when `name`
  ## is no such alias.
  if e.callee.kind != exkVar or name in tc.distinctNames: return nil
  let target = tc.builtThroughAlias(name)
  if target != "":
    e.callee.name = target
    return tc.asNamedCallee(e, target)
  let applied = tc.typeDecls.getOrDefault(name, nil)
  if applied == nil or applied.kind != tkApp or applied.base == nil or
     applied.base.kind != tkNamed or
     not tc.typeGenerics.hasKey(applied.base.name): return nil
  e.callee.name = applied.base.name
  tc.withExpected(applied):                # its arguments, given by the alias
    result = tc.asGenericConstruction(e, applied.base.name)

proc isConversion(tc: TypeChecker, name: string): bool =
  ## Does calling `name` convert to it? A distinct type converts from its base
  ## (Nim-native). `{value: n} u64` is a primitive CONVERSION, which read as an
  ## unclaimed call and typed Unknown. Nim and Odin infer a local's type from
  ## its initializer so it went unseen there; D declares one and refused, "a
  ## declaration whose type the checker did not settle". A conversion is the
  ## only way to cross widths in a language with no implicit ones, so every
  ## `u64`-typed stdlib fn taking an `int` needs it.
  name in tc.distinctNames or (name in NumericNames and not tc.fnSigs.hasKey(name))

proc asNamedCallee(tc: var TypeChecker, e: Expr, calleeName: string): Type =
  ## A callee that resolved to a NAME: a distinct conversion, a generic or
  ## plain construction, or a declared fn. Ordered — the first that claims the
  ## name wins, and nil means none did.
  if calleeName == "": return nil
  let viaAlias = tc.asAliasConstruction(e, calleeName)
  if viaAlias != nil: return viaAlias
  if tc.isConversion(calleeName): return tc.synthArgsAs(e, calleeName)
  if tc.typeGenerics.hasKey(calleeName):
    return tc.asGenericConstruction(e, calleeName)
  if not tc.fnSigs.hasKey(calleeName) and
     (tc.typeDecls.hasKey(calleeName) or tc.objDecls.hasKey(calleeName)):
    # {fields} TypeName — construction produces the declared type. Objects are
    # constructible by name like records, but are deliberately absent from
    # typeDecls: `resolve` unwraps anything found there to its body, and an
    # object is NOMINAL. So the gate asks both tables while the result stays
    # the name either way.
    var hints = initTable[string, Type]()
    for fd in tc.declaredFieldsOf(e, calleeName): hints[fd.name] = fd.typ
    # constructedType -> suppliedFieldTypes re-synthesizes the same field
    # values a SECOND time (to read back each field's type without the
    # <uninit> stamp), so BOTH passes sit inside the hints — a bare
    # bare variant field value resolves once and fails the next
    # otherwise.
    tc.withFieldHints(hints):
      for a in e.args: discard tc.synthesize(a)
      result = tc.constructedType(e, calleeName)
    return result
  if tc.fnSigs.hasKey(calleeName):
    return tc.asDeclaredCall(e, calleeName)
  if registryEventOwner(calleeName) != "":
    # `Registry.raise Event` / `Registry.raise Event {payload}` — Event as
    # a CALLEE (its `.raise` argument is the other half of the same shape,
    # typed separately by synthFieldAccess's own exkRegistryRef case).
    # lowering.flattenRegistryRaise reads this call's AST shape directly,
    # never this type. `unit`, not the registry's name: this call sits in
    # TAIL position in a `fn ... -> void:` whose only statement is the
    # raise (spec's fire-and-forget shape) — a real named type here fails
    # the "flows X out of body" check the same way a register chain-write
    # used to fail it before that one was given `unit` too (synthChain).
    for a in e.args: discard tc.synthesize(a)
    return Type(span: e.span, kind: tkNamed, name: "unit")
  nil

proc payloadCarriesTypeParam(tc: var TypeChecker, e: Expr, tp: string): bool =
  ## Does this call's payload actually hold a value of the type param `tp`?
  ## The gate on group-requirement typing: `{self: c, index: 0} at` inside
  ## `[C: Indexable[E]]` is the group's `at` only because `c` is the C, and
  ## an unrelated call to a same-named concrete fn must not be hijacked.
  proc isParam(t: Type, tp: string): bool =
    ## Is `t` the type param `tp`, spelled either way?
    # A type param reaches here spelled `<typeparam:C>`, not `C` — the same
    # sentinel inferBindings reads through typeParamName.
    t != nil and (typeParamName(t) == tp or
                  (t.kind == tkNamed and t.name == tp))
  for a in e.args:
    let t = tc.resolve(tc.synthesize(a))
    if t == nil: continue
    if isParam(t, tp): return true
    if t.kind == tkRecord:
      for f in t.fields:
        if isParam(f.typ, tp): return true
  false

proc asGroupRequirement(tc: var TypeChecker, e: Expr, calleeName: string): Type =
  ## Inside `fn firstOf[C: Indexable[E], E]`, a call to `at` on the C IS the
  ## group's `at` — typed from the requirement with `Self` read as C and the
  ## group's own parameters read as the bound's arguments. Without this the
  ## call resolves to whichever concrete `at` the flat table holds and the
  ## body is checked against that one type, which is both wrong and defeats
  ## the point of the bound.
  ##
  ## Runs BEFORE asNamedCallee, unlike every other resolution here, and is
  ## safe to: payloadCarriesTypeParam means it only ever claims a call whose
  ## receiver is the bounded parameter itself.
  if calleeName == "" or tc.currentBounds.len == 0: return nil
  for tp, bounds in tc.currentBounds:
    for bound in bounds:
      let gname = groupNameOf(bound)
      if not tc.groupDecls.hasKey(gname): continue
      let g = tc.groupDecls[gname]
      for want in g.groupMembers:
        if want == nil or want.kind != dkFn or want.name != calleeName:
          continue
        if not tc.payloadCarriesTypeParam(e, tp): continue
        let selfT = tc.namedType(tp, e.span)
        return substituteGroup(want.fnReturnType, selfT, groupBindings(g, bound))
  nil

proc asBoundIfaceRequirement(tc: var TypeChecker, e: Expr, calleeName: string): Type =
  ## `{self: x} v` inside `fn run[T: Src]`, with `x: T`: the CONTRACT's `v`,
  ## as `x.v` already was (asBoundIfaceCall) and as a group's requirement is
  ## (asGroupRequirement). It fell to the flat signature table, which held a
  ## `v` only while some object satisfying Src happened to exist — so the
  ## body was checked against that one object, and a library whose interface
  ## nobody satisfied yet did not check at all ("'v' is not a declared
  ## callable", found with audit M14).
  if calleeName == "" or tc.currentBounds.len == 0: return nil
  for tp, _ in tc.currentBounds:
    let iname = tc.ifaceBoundOf(tp)
    if iname == "": continue
    let mem = tc.contractMember(iname, calleeName)
    if mem == nil or not tc.payloadCarriesTypeParam(e, tp): continue
    for a in e.args: discard tc.synthesize(a)
    let subs = boundSubst(mem, tc.namedType(tp, e.span), tc.namedType(iname, e.span))
    let ret = substType(mem.fnReturnType, subs)   # no `->` is `-> void` (R5)
    return (if ret == nil: Type(span: e.span, kind: tkNamed, name: "void") else: ret)
  nil

proc checkAmbiguousImports(tc: var TypeChecker, e: Expr, calleeName: string) =
  ## Check if the callee name is ambiguously imported.
  if calleeName == "" or not tc.ambiguousImports.hasKey(calleeName) or
     tc.topLevelDeclOfFn(calleeName) != nil: return
  let owners = tc.ambiguousImports[calleeName]
  fail("Type Error: '" & calleeName & "' is exported by " &
       $owners.len & " imports (" & owners.join(", ") &
       ") — call it as '" & owners[0] & "::" & calleeName &
       "' to say which", e.span)

proc asBuiltinOrEchoCall(tc: var TypeChecker, e: Expr, calleeName: string): Type =
  ## Check if the call is to a builtin (sizeof, alignof, etc.) or echo.
  if calleeName in ParenBuiltinNames:
    return Type(span: e.span, kind: tkNamed, name: "int")
  if calleeName == "echo":
    for a in e.args: discard tc.synthesize(a)
    return Type(span: e.span, kind: tkNamed, name: "unit")
  nil

proc seesHandler(tc: TypeChecker, h: Decl): bool =
  ## Is handler `h` declared in this module or one it imports? A raise is
  ## charged only those (audit E5 meets the 2026-11-22 ruling): a driver
  ## declares and raises its events, its IMPORTERS handle them, and a module
  ## cannot answer for code that imports it.
  let hm = semLayer.handlerModule.getOrDefault(h.id, NoModule)
  if hm == NoModule or hm == tc.module.id: return true
  for d in tc.module.decls:
    if d != nil and d.kind == dkImport and d.importTarget == hm: return true
  false

proc noteRaiseContract(tc: TypeChecker, e: Expr) =
  # `Ev.raise Ping` runs every `on Ev.Ping` handler, here and now: it has no
  # single callee, so it carries their joint contract like a call through a
  # slot (audit E5). It had none, and an [io] handler laundered its I/O. An
  # event with a delivery kind only queues, so it carries nothing.
  let raised = raisedEvent(e)
  if raised != "" and not semLayer.raisesDeferred(raised):
    var each: seq[seq[EffectMarker]]
    for h in semLayer.handlerDecls.getOrDefault(raised):
      if tc.seesHandler(h): each.add h.fnEffects
    semLayer.markSlotCall(e, jointContract(each))

proc isCallableBinding(tc: TypeChecker, name: string): bool =
  ## Is `name` a fnsig-typed BINDING here: `{} make` where `make: Thunk` is a
  ## parameter? It shadows a declared fn of that name, as it does in the
  ## emitted code: asked after the fn, the call was checked against one and
  ## reached the other (A418).
  if name == "": return false
  let (found, b) = tc.lookup(name)
  found and namesAFnSig(tc, tc.resolve(b.typ))

proc synthCall(tc: var TypeChecker, e: Expr): Type =
  ## What `{payload} name` means, in priority order: a slot in scope, a group
  ## requirement on a bounded type param, then a name (distinct / construction / declared fn),
  ## then a callee that is not a bare name at all. Nothing claims it is an
  ## error. The record combinators are NOT here — they are exkCombinator
  ## nodes the parser already decided on.
  tc.noteRaiseContract(e)
  let calleeName = tc.calleeNameOf(e)
  if tc.isCallableBinding(calleeName): return tc.asIndirectCall(e)
  tc.checkActorCall(e, calleeName)
  # Group dispatch BEFORE the ambiguity check: a requirement on a bounded type
  # param is meant to reach whichever provider matches the receiver, so two
  # imports exporting its name is the situation a group exists for (A14).
  let viaGroup = tc.asGroupRequirement(e, calleeName)
  if viaGroup != nil: return viaGroup
  let viaIface = tc.asBoundIfaceRequirement(e, calleeName)
  if viaIface != nil: return viaIface
  tc.checkAmbiguousImports(e, calleeName)
  result = tc.asBuiltinOrEchoCall(e, calleeName)
  if result != nil: return
  result = tc.asNamedCallee(e, calleeName)
  if result != nil: return
  if e.callee != nil and e.callee.kind != exkVar:
    return tc.asIndirectCall(e)
  for a in e.args: discard tc.synthesize(a)
  let shown = if calleeName != "": calleeName else: "<expression>"
  fail(dcTyUndeclared, "'" & shown & "' is not a declared callable" &
       (if calleeName != "": spellingHint(calleeName) else: ""), e.span)

# === THE SPINE: ONE synth* PER EXPRESSION KIND =============================
# Everything above is reached FROM here. synthesizeKind is the case over
# ExprKind; each arm is a synthX that returns the expression's type. This is
# the walk — the rest of the file is what the individual kinds need.

# Kind dispatch lives in synthesizeKind; synthesize stamps the result onto the
# node (typed AST — codegen reads semLayer.typeFor(e) for type-directed lowering)


# A record field holds a VALUE, so a call that builds one has to produce one
# and nothing else. Without these two checks a void call reaches Nim as
# `(a: tuck_shout(5))` and fails there — a message about generated code the
# user never wrote — and an effectful call is smuggled into what reads as
# plain data construction, silently.

proc returnsNothing(sig: FnSig): bool =
  ## Does this signature return no usable value?
  sig.ret == nil or
    (sig.ret.kind == tkNamed and sig.ret.name in ["void", "unit"])


proc appliedFnName(e: Expr): string =
  ## For `5.ms` in a field value, the name being applied — "" if this value
  ## is not a postfix application.
  if e != nil and e.kind == exkField: e.fieldName else: ""

proc checkFieldValue(tc: var TypeChecker, fieldName: string, val: Expr) =
  ## A record field's value must be a value: reject applying a fn that
  ## returns nothing or declares effects.
  let fn = appliedFnName(val)
  if fn == "" or not tc.fnSigs.hasKey(fn) or callIn(val) == nil: return
  if returnsNothing(tc.sigOf(fn)):
    fail("Type Error: '" & fn & "' returns nothing, so it cannot fill field '" &
         fieldName & "' — a record field needs a value", val.span)
  let effects = tc.declaredEffects(fn)
  if effects.len > 0:
    fail("Type Error: '" & fn & "' declares effects, so it cannot fill field '" &
         fieldName & "' — build the record from pure values and do the " &
         "effectful call on its own line", val.span)

proc litTypeName(k: LitKind, value = ""): string =
  ## The primitive type a literal denotes.
  ##
  ## An integer literal PAST the signed 64-bit range denotes a `u64`, not an
  ## `int` — it does not fit in one. Typing it `int` produced a D declaration
  ## `long x = 14695981039346656037L;` and "signed integer overflow"; FNV-1a's
  ## offset basis is exactly that constant, so every hash in the stdlib meets
  ## it. Compared by LENGTH first, since lexicographic order only agrees with
  ## numeric order for equal-length digit strings.
  const i64Max = "9223372036854775807"
  case k
  of lkInt:
    if value.len > i64Max.len or
       (value.len == i64Max.len and value > i64Max): "u64"
    else: "int"
  of lkFloat: "f64"
  of lkStr: "str"
  of lkBool: "bool"

proc synthNone(tc: var TypeChecker, e: Expr): Type =
  ## `none` — the absent `?T` (ruled 2026-09-29). It names no T of its own, so
  ## the place it is written supplies one: a `T?` field in a construction, a
  ## `-> T?` return, an assignment into a `T?` place, a `T?` parameter. The
  ## node records that T (`optInner`), which is everything every backend
  ## needs to print an absent value of it.
  let want = tc.expectedType
  if want == nil or want.kind != tkApp or want.base == nil or
     want.base.kind != tkNamed or want.base.name notin ["?", "!?"] or want.args.len != 1:
    fail(dcTyNoneNoPlace,
         "`none` is an absent `T?`, and nothing here says which T — " &
         (if want == nil or isFlexible(want): "this place expects no type"
          else: "this place expects " & typeName(want)) &
         ". Fix: write it where a `T?` is expected (a `T?` field, a " &
         "`-> T?` return, a `T?` parameter), or give the binding a type " &
         "(`var x: int? = none`)", e.span)
  e.optInner = want.args[0]
  semLayer.setType(e, want)
  want

proc failIfPastWord(tc: TypeChecker, e: Expr, base: string) =
  ## A literal no place gives a type is an `int`, which a board has 32 bits for.
  if base != "int" or not wordIs32: return
  let known = evalConstExpr(tc.module, e)
  if known.isSome and not fitsIn("int", if tc.negatedLit: -known.get else: known.get):
    fail(dcTyCastOutOfRange, (if tc.negatedLit: "-" else: "") & e.litValue &
         " does not fit int, which has 32 bits on this board; give its place " &
         "the type i64 (`let x: i64 = " & e.litValue & "`)", e.span)

proc synthLit(tc: var TypeChecker, e: Expr): Type =
  ## A literal's type, taking the context's when there is one.
  ##
  ## An integer literal is an `int` on its own, and that is wrong wherever the
  ## context wants another width: `fn fnvPrime() -> u64: return 1099511628211`
  ## emitted an int64 into a uint64 return and Nim refused it. A literal has no
  ## width of its own — the place it is going does — which is the same
  ## expected-type channel a bare sum variant and an empty list already read.
  ##
  ## NUMERIC ONLY, and only when the literal is already numeric: a str literal
  ## in an int position is a real type error and must stay one.
  let base = litTypeName(e.litKind, e.litValue)
  if e.litKind notin {lkInt, lkFloat}: return Type(span: e.span, kind: tkNamed,
                                                   name: base)
  ## The expected type is UNWRAPPED first: `fn f() -> i64?: return 0` puts an
  ## `?i64` in the channel, and codegen wraps the literal itself (`tok(0)`), so
  ## the width the literal must carry is the payload's. Without this the
  ## literal stays `int` and Nim refuses `TuckResult[int] -> TuckResult[int64]`.
  let want = unwrapEffect(tc.resolve(tc.expectedType))
  if want != nil and want.kind == tkNamed and want.name in NumericNames and
     base in NumericNames and
     (e.litKind == lkInt or want.name in FloatTypeNames):
    # The literal adopts the place's type, and a value that does not fit it
    # is an error here, not a silent wrap (issue #16, step 5).
    let known = evalConstExpr(tc.module, e)
    let value = if known.isSome and tc.negatedLit: -known.get else: known.get(0)
    if e.litKind == lkInt and known.isSome and not fitsIn(want.name, value):
      fail(dcTyCastOutOfRange, (if tc.negatedLit: "-" else: "") & e.litValue & " does not fit " & want.name &
           "; write a type it fits, or a smaller value", e.span)
    return tc.namedType(want.name, e.span)
  failIfPastWord(tc, e, base)
  tc.namedType(base, e.span)

proc synthNullaryCall(tc: var TypeChecker, e: Expr): Type =
  ## spec 2.3: a bare name IS a call — `f`, `.f` and `.f {}` are one form.
  ## Only nullary fns: a fn with params referenced bare is a fn-ref (bake).
  let vc = Expr(span: e.span, kind: exkCall,
                callee: Expr(span: e.span, kind: exkVar, name: e.name),
                args: @[])
  setCall(semLayer, e, vc)
  tc.synthesize(vc)

proc sharedVariantType(tc: var TypeChecker, e: Expr, owners: seq[string]): Type =
  ## A variant name two sum types declare: the expected type decides, else it is
  ## ambiguous (issue #102). The emitters qualify by the type recorded here.
  let want = if tc.expectedType != nil: tc.resolve(tc.expectedType) else: nil
  let wantName = if tc.expectedType != nil and tc.expectedType.kind == tkNamed:
                   tc.expectedType.name else: ""
  if want != nil and want.kind == tkSum and wantName in owners:
    return tc.namedType(wantName, e.span)
  # A declared type arrives RESOLVED to its body, name lost: match it by identity.
  if want != nil and want.kind == tkSum:
    for o in owners:
      if tc.typeDecls[o] == want: return tc.namedType(o, e.span)
  fail(dcTyAmbiguousVariant, "'" & e.name & "' is a variant of " &
       owners.join(" and ") & ", and nothing here says which. Fix: qualify " &
       "it (`" & owners[0] & "." & e.name & "`) or give the place a type",
       e.span)
  afterErrorType(e.span)

proc stampVariantValue(tc: TypeChecker, e: Expr, owner: Type) =
  ## A bare variant of a sum that carries a payload anywhere is a VALUE of
  ## that sum, not the tag its Kind enum holds: it is stamped as the qualified
  ## construction (`Open.Nothing`), which every backend already builds (A89).
  ## A plain enum keeps the bare tag.
  if owner == nil or owner.kind != tkNamed: return
  let body = tc.typeDecls.getOrDefault(owner.name)
  if body == nil or body.kind != tkSum: return
  tc.checkBuild(owner.name, e.name, e, tc.isMove(e))
  if not sumHasPayload(body): return
  setCall(semLayer, e, Expr(span: e.span, kind: exkField, fieldName: e.name,
          receiver: Expr(span: e.span, kind: exkVar, name: owner.name)))

proc failIfSealedBareVariant(tc: TypeChecker, owner: string, e: Expr) =
  ## The qualified form `Door.Locked` is refused for a sealed type's non-entry
  ## variant; the BARE spelling reached the same value unchecked (audit T8a).
  let body = tc.typeDecls.getOrDefault(owner)
  if body == nil or not isSealed(body) or body.variants.len == 0 or
     tc.transitionCtx or tc.isMove(e) or
     e.name == body.variants[0].name: return
  fail("Sealed Error: " & e.name & " cannot be constructed directly — sealed " &
       "types start at '" & body.variants[0].name & "'; reach '" &
       e.name & "' via transitions, or mark [unsafe] for deserialization",
       e.span)

proc failIfConstCollides(tc: TypeChecker, e: Expr, fnOwner: string) =
  ## A bare name that two imports give two meanings: a const in each, or a
  ## const in one and a fn (`fnOwner`'s) in the other. Two consts read as
  ## "not declared", and const-against-fn silently took the fn (audit M5). A
  ## collision is said, with both owners named.
  var owners = importedConstOwners(tc.module, e.name)
  if fnOwner != "" and fnOwner notin owners and owners.len > 0:
    owners.add fnOwner
  if owners.len < 2: return
  var shown: seq[string]
  for o in owners: shown.add "`" & o & "::" & e.name & "`"
  fail("Type Error: '" & e.name & "' is exported by " & $owners.len &
       " imports (" & owners.join(", ") & "), and nothing here says which. " &
       "Fix: qualify it, " & shown.join(" or "), e.span)

proc typeOfConst(tc: var TypeChecker, d: Decl): Type =
  ## The type a const states, by its name and not its fields, as for a `let`;
  ## without one, what its literal reads as.
  if d.constType != nil: d.constType else: tc.synthesize(d.constVal)

proc synthBareVariant(tc: var TypeChecker, e: Expr): Type =
  ## A bare sum-type variant is a value of its sum type. `Light.Red` is the
  ## qualified form of the same thing, handled by the field-access path.
  let owners = tc.sumTypesOwning(e.name)
  if owners.len > 1:
    result = tc.sharedVariantType(e, owners)
    tc.stampVariantValue(e, result)
    return
  let owner = if owners.len == 1: owners[0] else: ""
  if owner != "":
    tc.failIfSealedBareVariant(owner, e)
    result = tc.namedType(owner, e.span)
    tc.stampVariantValue(e, result)
    return
  let regOwner = registryEventOwner(e.name)
  if regOwner != "": return tc.namedType(regOwner, e.span)
  if tc.expectedType != nil:
    # The enclosing match's subject, or the assignment target's own type, IS
    # the type, if this name is one of its variants.
    let subjBody = tc.resolve(tc.expectedType)
    if subjBody != nil and subjBody.kind == tkSum and
       hasVariant(subjBody, e.name):
      return tc.expectedType
  if tc.typeDecls.hasKey(e.name) or tc.objDecls.hasKey(e.name):
    # A declared type/object name used bare, as a VALUE — `+ AudioPlayer`
    # composition is the shape found here, but this is the same "type name
    # in value position" case asNamedCallee already trusts at the CALL
    # position (`{fields} TypeName` construction); this is its bare-name
    # sibling, not a new exemption invented for this one call site.
    if not tc.composing:
      fail(dcTyTypeAsValue, "'" & e.name & "' is a type, not a value, so " &
         "`" & e.name & "` alone has nothing to bind. Fix: build a value with " &
           "a construction, `" & e.name & " {}` (naming each field if it has any)",
           e.span)
    return tc.namedType(e.name, e.span)
  # A const another module declared (#125): its value is plain data, so its
  # type is what that literal synthesizes to here. Codegen already qualifies
  # the reference (`constOrigin`).
  let imported = constDeclFor(tc.module, e.name)
  if imported != nil: return tc.typeOfConst(imported)
  tc.failIfConstCollides(e, "")
  # Every legitimate shape a bare Capitalized-or-lowercase name can be —
  # local, nullary call, sum variant, registry event, pending marker,
  # declared type/object name, a variant of the expected type — is
  # handled above. Nothing genuine reaches here any more (confirmed by
  # assertNoMissingTypes across all 44 examples, TODO.md); a name that does
  # is undefined, and gradual typing's missing type sentinel is for a
  # constrained TYPE the checker cannot pin down yet, not a NAME the
  # program never declared at all.
  # A name Tuck spells differently gets the spelling, not just "not declared"
  # — the whole point of the shared table (diagnostics.ForeignSpellings) is
  # that a wrong guess is answered the same way wherever it lands.
  fail(dcTyUndeclared, "'" & e.name & "' is not declared — no local, fn, " &
       "sum-type variant, registry event or type by that name is in scope" &
       spellingHint(e.name),
       e.span)
  afterErrorType(e.span)

proc asRenamedNullary(tc: var TypeChecker, e: Expr): Type =
  ## A bare `ready` for an `import hx {isReady -> ready}`, `isReady` taking
  ## nothing: a call, as any nullary fn's bare name is. nil otherwise.
  let callee = renamedImport(tc.module, e.name)
  if callee == nil or not tc.fnSigs.hasKey(callKey(callee)) or
     tc.sigOf(callKey(callee)).params.len > 0: return nil
  callee.span = e.span
  let vc = Expr(span: e.span, kind: exkCall, callee: callee, args: @[])
  setCall(semLayer, e, vc)
  tc.synthesize(vc)

proc synthVar(tc: var TypeChecker, e: Expr): Type =
  ## A bare name: a binding in scope, else a nullary call, a fn REFERENCE,
  ## else a variant.
  let (found, b) = tc.lookup(e.name)
  if found:
    tc.markUsed(e.name)
    let key = tc.stateKey(e)
    if tc.varVariants.hasKey(key):               # spec 4.4b, read by the session check
      semLayer.noteVariants(e, tc.varVariants[key])
    if tc.resolvesToOwnerField(e.name): semLayer.markOwnerField(e)
    # A BARE read hands the whole value somewhere — returned, passed on,
    # discarded — so both questions travel with it. Reading it as the
    # receiver of `.ok`/`.value` is not that, and asResultIntrospection says
    # so by setting the flag before this runs.
    if tc.wrapperFieldRead: tc.wrapperFieldRead = false
    else: tc.markErrSeen(e.name)
    b.typ
  elif tc.fnSigs.hasKey(e.name) and tc.sigOf(e.name).params.len == 0:
    if not tc.topLevelFnDecl.hasKey(e.name):
      tc.failIfConstCollides(e, tc.bareOwnerOf.getOrDefault(e.name))
    tc.synthNullaryCall(e)
  elif tc.fnSigs.hasKey(e.name):
    let sig = tc.sigOf(e.name)
    failIfAsksForState(e.name, sig.params, "a fn value", e.span)
    var ps: seq[Type]
    var names: seq[string]
    for p in sig.params:
      ps.add(p.typ)
      names.add(p.name)
    Type(span: e.span, kind: tkFunc, params: ps, paramNames: names, result: sig.ret,
         funcEffects: sig.effects)
  else:
    let renamed = tc.asRenamedNullary(e)
    if renamed != nil: renamed else: tc.synthBareVariant(e)

proc recordFieldHints(tc: var TypeChecker): Table[string, Type] =
  ## The field types of the record the context expects (`-> !{value: u16}`,
  ## a `{...}` argument), so a bare literal in a field takes that field's
  ## width instead of defaulting to `int`.
  let want = tc.resolve(unwrapEffect(tc.expectedType))
  if want == nil: return
  let fields = if want.kind == tkRecord: want.fields else: tc.fieldsOf(want)
  for f in fields:
    if f.typ != nil: result[f.name] = f.typ

proc synthStructFields(tc: var TypeChecker, e: Expr): seq[FieldDef] =
  for f in e.fields:
    let typ = tc.synthFieldValue(f)
    tc.checkFieldValue(f.name, f.value)     # once typed: is it a call at all?
    result.add(FieldDef(name: f.name, typ: typ, span: f.value.span))

proc synthStruct(tc: var TypeChecker, e: Expr): Type =
  ## A record literal types field by field.
  let hints = tc.recordFieldHints()
  var fs: seq[FieldDef]
  if hints.len > 0:
    tc.withFieldHints(hints): fs = tc.synthStructFields(e)
  else:
    fs = tc.synthStructFields(e)
  Type(span: e.span, kind: tkRecord, fields: fs, anonLiteral: true)

proc asContainerWanted(tc: var TypeChecker): Type =
  ## The expected type, when it is the `Seq[T]` / `Array[N, T]` a list literal
  ## can take its shape from. nil for "nothing here says", which is the
  ## ordered-interpretation pattern the rest of this file uses.
  if tc.expectedType == nil: return nil
  let want = tc.resolve(tc.expectedType)
  if want == nil or want.kind != tkApp or want.args.len == 0: return nil
  if want.base == nil or want.base.kind != tkNamed: return nil
  if want.base.name notin ["Seq", "Array"]: return nil
  want

proc failIfArrayLengthMismatched(m: Module, size: Type, e: Expr) =
  ## `Array[N, T]` is exactly N wide, so a literal of another length is an
  ## error rather than something to pad or truncate.
  ##
  ## N may be WRITTEN as a literal or as a const naming one; constIntOf
  ## answers both. It used to test `allCharsInSet(digits)` and give up
  ## otherwise, so naming the size turned this check off entirely — the guard
  ## existed, was tested, and was bypassed by the ordinary way of writing the
  ## same program (#59).
  ##
  ## Still silent for a size it cannot evaluate: inside a generic, N is a type
  ## PARAMETER and there is no number to compare against. That case is
  ## reported where the size is declared, not here.
  if size == nil or size.kind != tkNamed: return
  let want = constIntOf(m, size.name)
  if want.isNone: return
  if want.get == e.items.len: return
  fail("Type Error: this list has " & $e.items.len &
       " element(s) but Array[" & size.name &
       ", _] needs exactly " & $want.get, e.span)

proc determineListBase(tc: var TypeChecker, e: Expr, elemT: var Type):
    tuple[baseName: string, sizeArg: Type] =
  ## Seq or Array, decided by where the list is GOING. Widens a still-flexible
  ## element type to the one the destination declares on the way past.
  let want = tc.asContainerWanted()
  if want == nil: return ("Seq", nil)
  if isFlexible(elemT): elemT = want.args[^1]
  if want.base.name != "Array" or want.args.len != 2: return ("Seq", nil)
  failIfArrayLengthMismatched(tc.module, want.args[0], e)
  ("Array", want.args[0])

proc constructionName(tc: TypeChecker, t: Type): string

proc namedConstruction(tc: TypeChecker, root: string): string =
  ## What a bare literal at a place of the type called `root` is built as.
  if tc.objDecls.hasKey(root): return root
  let d = tc.typeDecls.getOrDefault(root, nil)
  if d == nil: ""
  elif d.kind == tkRecord: root
  elif d.kind == tkApp and d.attrs.len == 0: tc.constructionName(d)   # `type IB = Box[int]`
  else: ""

proc constructionName(tc: TypeChecker, t: Type): string =
  ## The record or object a bare literal at a place of type `t` is built as, or ""
  ## when the place names none.
  if t == nil: return ""
  if t.kind == tkApp and t.base != nil and t.base.kind == tkNamed:
    # `-> P?`, `-> !P`, `-> !?P`: the value held is the P (wrapped after).
    if t.base.name in ["?", "!", "!?"] and t.args.len == 1:
      return tc.constructionName(t.args[0])
    # `Map[str, int]`: the construction names the generic, and the place it
    # goes (the expected type) gives the arguments (#241).
    if tc.typeGenerics.hasKey(t.base.name): return tc.constructionName(t.base)
  if t.kind != tkNamed or t.qualifier.len > 0: return ""
  tc.namedConstruction(tc.aliasRoot(t).name)     # `type Q = P`: a `P` (#263)

proc constructedAs(tc: TypeChecker, v: Expr, t: Type): Expr =
  ## `v`, a bare record literal where named record type `t` is stated, as
  ## that type's construction, `{x: 1} P`; any other `v` unchanged. The
  ## literal at a place that names its type is legal
  ## (failIfAnonymousForNamed), but no backend built it: each printed an
  ## anonymous record where a `P` was declared (audit Y12).
  if v == nil or v.kind != exkStruct: return v
  let name = tc.constructionName(t)
  if name == "": return v
  Expr(id: newNodeId(), span: v.span, kind: exkCall,
       callee: Expr(id: newNodeId(), span: t.span, kind: exkVar, name: name),
       args: @[v])

proc isSettled(tc: TypeChecker, t: Type): bool =
  ## Does `t` say which type it is? Not while it mentions a callee's own type
  ## parameter: `Seq[T]` is what `{items: [1, 2]} f` hands its list before
  ## the list itself has bound `T`.
  if isFlexible(t): return false
  case t.kind
  of tkNamed:
    isNumeric(t) or t.name in ["str", "bool", "char"] or
      tc.typeDecls.hasKey(t.name) or tc.objDecls.hasKey(t.name) or
      tc.ifaceDecls.hasKey(t.name) or t.name in tc.fnSigNames
  of tkApp: t.args.allIt(tc.isSettled(it))
  of tkTuple, tkFunc, tkRecord, tkSum, tkUnion, tkEffect, tkRename: true

proc sameElement(tc: TypeChecker, t, held: Type): bool =
  ## May an item of type `t` sit in a list of `held`? `compatible`, which
  ## makes two record types that match entirely one (type_merge), less what is
  ## left of the structural match: an object is not a record of its fields.
  if not tc.compatible(t, held): return false
  if t.kind != tkNamed or held.kind != tkNamed or t.name == held.name: return true
  let (a, b) = (tc.resolve(t), tc.resolve(held))
  a == nil or b == nil or a.kind != tkRecord or b.kind != tkRecord or a == b

proc failIfItemMismatched(tc: TypeChecker, item: Expr, t, held: Type,
                          stated: bool) =
  ## A list holds one type: the element type of the place it goes to
  ## (`stated`), else its first item's. An item of another type checked and
  ## built on no backend (#240). Items going into an interface's list are
  ## wrapped where they land (checkIfaceElems), not held to each other.
  if isFlexible(t) or isFlexible(held) or tc.ifaceSlot(held) != "": return
  if tc.sameElement(t, held) and (stated or tc.sameElement(held, t)): return
  let why = tc.howTheyDiffer(t, held)
  if why != "":
    fail("Type Error: this list holds " & typeName(held) & " but got " &
         typeName(t) & why, item.span)
  fail("Type Error: this list holds " & typeName(held) & ", and this item is " &
       typeName(t) & " — a list holds one type. Fix: for objects sharing an " &
       "interface, state it where the list is bound (`let xs: Seq[Shape] = " &
       "[...]`)", item.span)

proc asPresentItem(tc: var TypeChecker, item: Expr, t, elemWant: Type): Type =
  ## The type of a list's item: in a list of `S?`, a plain one is present in it.
  if elemWant == nil or not absenceIsDeclared(elemWant): return t
  if not tc.compatible(t, if isWrappedType(t): elemWant else: elemWant.args[0]): return t
  tc.markIfPlainIntoOptional(item, t, elemWant)
  elemWant

proc synthList(tc: var TypeChecker, e: Expr): Type =
  ## A list literal takes its element type from its first item — or, when it
  ## has no items, from the place it is GOING: the expected-type channel
  ## carries a declared `Seq[T]` or `Array[N, T]` in a parameter, field or
  ## return position.
  ##
  ## With neither, the element type is genuinely unknown and the emitted
  ## code is an untyped empty sequence the backend cannot name ("cannot infer
  ## the type of the sequence"). That used to pass the checker and fail at
  ## the Nim compile; it is TK-TY20 now.
  var elemT: Type = nil
  # A list going into a `Seq[u8]` / `Array[N, f32]` place hands each item the
  # ELEMENT type, so a bare literal takes the width the place wants (#135).
  let wanted = tc.asContainerWanted()
  let elemWant = if wanted != nil: wanted.args[^1] else: nil
  for item in e.items.mitems:
    # With no such place, the first item is what the others are held to: a
    # literal takes its width, a bare `{x: 2}` is built as its record.
    let stated = tc.isSettled(elemWant)
    let expected = if stated or isFlexible(elemT) and elemWant != nil: elemWant
                   else: elemT
    item = tc.constructedAs(item, expected)
    var t: Type
    tc.withExpected(expected): t = tc.synthesize(item)
    t = tc.asPresentItem(item, t, elemWant)
    tc.failIfItemMismatched(item, t, if stated: elemWant else: elemT, stated)
    if isFlexible(elemT): elemT = t
  let (baseName, sizeArg) = tc.determineListBase(e, elemT)
  if isFlexible(elemT) and e.items.len == 0:
    fail(dcTyUntypedEmptyList,
         "this empty list has no element type — nothing here says what it " &
         "holds. Fix: seed it with its first element (`[firstItem]`), or " &
         "pass it directly into a `Seq[T]` position that gives it a type",
         e.span)
  let args = if baseName == "Array": @[sizeArg, elemT] else: @[elemT]
  Type(span: e.span, kind: tkApp,
       base: tc.namedType(baseName, e.span), args: args)

proc fillCountOf(tc: TypeChecker, e: Expr): tuple[text: string, n: int] =
  ## `[v; N]`'s N, as the size text an Array type carries and its value. A
  ## literal or a const, as `Array[N, T]` itself takes (TK-TY36).
  let c = e.fillCount
  let text = if c != nil and c.kind == exkLit: c.litValue
             elif c != nil and c.kind == exkVar: c.name
             else: ""
  let n = if text == "": none(int) else: constIntOf(tc.module, text)
  if n.isNone or n.get < 1:
    fail(dcTyFillCount, "the count of `[v; N]` must be a whole number the " &
         "compiler knows, at least 1: a literal or a `const` naming one",
         (if c != nil: c.span else: e.span))
  (text, n.get)

proc isFillScalar(tc: TypeChecker, t: Type): bool =
  ## A number, a bool, a char or a fieldless enum: copied N times, it shares
  ## nothing.
  let r = tc.resolve(t)
  if r == nil: return false
  if r.kind == tkSum: return not sumHasPayload(r)    # an enum
  r.kind == tkNamed and (isNumeric(r) or r.name in ["bool", "char"])

proc failIfFillValueNotSimple(e: Expr) =
  ## TK-TY37: `[v; N]`'s v is read once for N slots on every backend, so it
  ## is a literal (a negative one included) or a name.
  let v = e.fillValue
  let simple = v != nil and (v.kind in {exkLit, exkVar, exkField} or
               (v.kind == exkUnary and v.unaryOp == uoNeg and
                v.operand != nil and v.operand.kind == exkLit))
  if not simple:
    fail(dcTyFillValue, "the value of `[v; N]` fills N slots and is read " &
         "once, so it is a literal or a name. Fix: bind it with `let` first",
         (if v != nil: v.span else: e.span))

proc fillIntoWanted(tc: var TypeChecker, e: Expr, text: string, n: int,
                    elemT: Type): Type =
  ## Into a declared `Array[M, T]`: N must be M (TK-TY36), and the element
  ## takes T. Anywhere else the element stays as the value synthesized.
  result = elemT
  let want = tc.asContainerWanted()
  if want == nil or want.base.name != "Array" or want.args.len != 2: return
  let size = want.args[0]
  let m = if size != nil and size.kind == tkNamed: constIntOf(tc.module, size.name)
          else: none(int)
  if m.isSome and m.get != n:
    fail(dcTyFillCount, "`[v; " & text & "]` has " & $n & " element(s) " &
         "but Array[" & size.name & ", _] needs exactly " & $m.get, e.span)
  if isFlexible(elemT) or tc.compatible(elemT, want.args[1]):
    result = want.args[1]

proc synthFill(tc: var TypeChecker, e: Expr): Type =
  ## `[v; N]` — an Array of N copies of v (R8, ruled 2026-09-28). The value is
  ## a literal or a name, read once on every backend; the element a scalar,
  ## so the N copies share nothing (TK-TY37). Into a declared `Array[M, T]`
  ## it takes T and must have N = M (TK-TY36).
  let (text, n) = tc.fillCountOf(e)
  failIfFillValueNotSimple(e)
  let v = e.fillValue
  # The element type the destination wants rides down to the value, so a
  # literal fill (`[0; 128]` into `Array[128, u8]`) is a u8 and not an int.
  let place = tc.asContainerWanted()
  var valueT: Type
  if place != nil and place.base.name == "Array" and place.args.len == 2:
    tc.withExpected(place.args[1]): valueT = tc.synthesize(v)
  else:
    valueT = tc.synthesize(v)
  let elemT = tc.fillIntoWanted(e, text, n, valueT)
  if not tc.isFillScalar(elemT):
    fail(dcTyFillValue, "`[v; N]` copies one value into every slot, so its " &
         "element is a number, a bool, a char or an enum — not " &
         typeName(elemT), v.span)
  # The size as the destination spells it, when the two agree in value: a
  # type compares sizes by their text, so `[0; 32]` into `Array[Big, int]`
  # with `const Big = 32` was "expects Array[Big, int] but got Array[32, int]"
  # (A95). A list literal already takes the destination's size this way.
  var sizeT = Type(span: e.span, kind: tkNamed, name: text)
  if place != nil and place.base.name == "Array" and place.args.len == 2 and
     place.args[0] != nil and place.args[0].kind == tkNamed:
    let want = constIntOf(tc.module, place.args[0].name)
    if want.isSome and want.get == n: sizeT = place.args[0]
  Type(span: e.span, kind: tkApp, base: tc.namedType("Array", e.span),
       args: @[sizeT, elemT])

proc failIfUnaryOperandKind(tc: TypeChecker, e: Expr, t: Type) =
  ## `not` takes a bool and `-` a number (audit Y9): `not 5` and `-"x"` had no
  ## meaning, and each backend gave one anyway.
  if isFlexible(t): return
  case e.unaryOp
  of uoNot:
    if not (t.kind == tkNamed and t.name == "bool"):
      fail("Type Error: `not` takes a bool, got " & typeName(t), e.operand.span)
  of uoNeg:
    if not tc.isScalarOf(t, false, false):
      fail("Type Error: `-` takes a number, got " & typeName(t), e.operand.span)
  of uoComposition: discard

proc synthUnary(tc: var TypeChecker, e: Expr): Type =
  ## `not` yields bool; every other unary keeps its operand's type.
  # `+ Type` in a type body names the type to compose: a bare type name is
  # right THERE and nowhere else (TK-TY42 refuses it as a value).
  let savedComposing = tc.composing
  tc.composing = e.unaryOp == uoComposition
  # `-128` is one number: the minimum of an i8 is writable (#132).
  let savedNeg = tc.negatedLit
  tc.negatedLit = e.unaryOp == uoNeg and e.operand != nil and e.operand.kind == exkLit
  let t = tc.synthesize(e.operand)
  tc.negatedLit = savedNeg
  tc.composing = savedComposing
  if e.unaryOp == uoNot and isWrapper(t):
    # A107: `not <optional>` reads as "is absent" but is a type error on every
    # backend. Presence is tested with `.ok`, as for a bare `let`.
    fail(dcTyNotOnOptional, "`not` needs a bool, but this is an unhandled " &
         typeName(t) & " — test presence with `.ok` (`not x.ok`), or pass " &
         "it to a handling function", e.operand.span)
  tc.failIfUnaryOperandKind(e, t)
  if e.unaryOp == uoNot: Type(span: e.span, kind: tkNamed, name: "bool") else: t

proc failIfCastNotNumeric(e: Expr, target, src: Type) =
  ## TK-TY39: only a number casts, and only to a numeric type.
  if not isNumeric(target):
    fail(dcTyCastNotNumeric, "'" & typeName(target) & "' is not a numeric " &
         "type, so nothing can be cast to it", e.span)
  if src != nil and not isFlexible(src) and not isNumeric(src):
    fail(dcTyCastNotNumeric, "a " & typeName(src) & " is not a number, so " &
         "it cannot be cast with `" & (if e.castWiden: "^" else: "~") & "`",
         e.span)

proc failIfCastDirectionWrong(e: Expr, target, src: Type) =
  ## TK-TY40: `^` marks a conversion that cannot lose, `~` one that can, here
  ## or where `int` has another width.
  if not isNumeric(src): return
  if e.castWiden and not losslessConversion(src.name, target.name):
    fail(dcTyCastDirection, "converting " & src.name & " to " & target.name &
         " can lose a value, so it is written `~" & target.name & "`", e.span)
  if not e.castWiden and not canLose(src.name, target.name):
    fail(dcTyCastDirection, "converting " & src.name & " to " & target.name &
         " cannot lose anything, so it is written `^" & target.name & "`",
         e.span)

proc recordNarrowSite(e: Expr, target, src: Type, known: Option[int]) =
  ## For `--report-narrowing`: every `~` the author wrote.
  if e.castWiden: return
  narrowSites.add((ifaceMatchModule, e.span.line, e.span.col,
                   (if src != nil and isNumeric(src): src.name else: "?"),
                   target.name, known.isSome,
                   (if known.isSome: $known.get else: "")))

proc synthCast(tc: var TypeChecker, e: Expr): Type =
  ## `x ~u16` / `x ^u32` (issue #16): a numeric conversion written in the
  ## source. The sigil names the direction and is checked; a cast of a value
  ## the compiler can fold is checked for range too, so `~` means "I checked
  ## this" wherever it can be confirmed.
  let target = e.castType
  let src = tc.resolve(tc.synthesize(e.castOperand))
  failIfCastNotNumeric(e, target, src)
  let known = evalConstExpr(tc.module, e.castOperand)
  recordNarrowSite(e, target, src, known)
  if known.isSome:
    if not fitsIn(target.name, known.get):
      fail(dcTyCastOutOfRange, $known.get & " does not fit " & target.name &
           "; the cast would change the value", e.span)
  else:
    failIfCastDirectionWrong(e, target, src)
  Type(span: e.span, kind: tkNamed, name: target.name)

proc isImplicitReturn(tc: TypeChecker, blk, s: Expr): bool =
  ## The last statement of a fn's body block stands in for its return.
  blk == tc.bodyBlock and s == blk.stmts[^1] and tc.currentRet != nil

proc isControlFlowExit(s: Expr): bool =
  ## Does this statement LEAVE the fn rather than produce a value to drop?
  ##
  ## `err X` is the base case. It also rides inside a branch — `if raw == "":
  ## err Empty` — and there the enclosing `if` carries the raise's type (the
  ## fn's !T) without being a value anyone dropped. Missing that read the
  ## guard clause as an unhandled result and, under a continue/exit policy,
  ## wrapped a branch that only ever `return`s in `(let tmp = ...)`, which is
  ## not an expression: `Error: invalid indentation`.
  if s == nil: return false
  case s.kind
  of exkRaise, exkReturn: true
  of exkIf:
    # A guard clause — `if cond: err X` with no else — exits on the taken
    # path and falls through on the other, so nothing is dropped either way.
    # With an else, both paths have to exit for the same to hold.
    if s.elseBranch == nil: isControlFlowExit(s.thenBranch)
    else: isControlFlowExit(s.thenBranch) and isControlFlowExit(s.elseBranch)
  of exkBlock:
    s.stmts.len > 0 and isControlFlowExit(s.stmts[^1])
  else: false

proc noteDroppedResult(tc: var TypeChecker, s: Expr, last: Type) =
  ## A dropped fallible result in statement position: the policy decides.
  ## strict collects it as an error (ALL sites reported at the end);
  ## continue/exit mark the site so codegen routes it to the handler.
  if tc.currentDecl != nil and tc.currentDecl.kind == dkFn and
     tc.currentDecl.closes != "":
    # A closing fn's error: nobody is left to answer it but `on unhandled`.
    setShortcut(semLayer, s, callKey(s.callee) & " closing a " & tc.currentDecl.closes)
    return
  let site = tc.currentFn & " line " & $s.span.line
  if tc.errPolicy in ["continue", "exit"]:
    setShortcut(semLayer, s, site)
    tc.unhandledSites.add(typeName(last) & " at " & site)
  else:
    tc.unhandledSites.add(typeName(last) & " discarded at " & site)

proc isSpawnCall(tc: TypeChecker, s: Expr): bool =
  ## A bare task call is a fire-and-forget SPAWN, not a dropped value:
  ## binding it is what schedules AND awaits (spec §9.2). Reporting it would
  ## demand a `discard` on the documented way to start background work.
  s.kind == exkCall and s.callee != nil and s.callee.kind == exkVar and
    s.callee.name in tc.taskNames

proc receivesNothing(tc: TypeChecker, blk, s: Expr, t: Type): bool =
  ## Is this statement a call whose value genuinely goes nowhere?
  ##
  ## `void`/`unit` is the normal statement case. A fallible `!T` has its own
  ## stricter rule (noteDroppedResult), so wrappers are left to it rather
  ## than reported twice. Unknown is gradual typing and never accused.
  if s == nil or t == nil: return false
  if not (s.kind == exkCall or semLayer.hasCall(s)): return false
  if isFlexible(t) or isWrapper(t): return false
  if t.kind == tkNamed and t.name in ["void", "unit"]: return false
  if tc.isImplicitReturn(blk, s) or isControlFlowExit(s): return false
  not tc.isSpawnCall(s)

proc failIfValueDropped(tc: var TypeChecker, blk, s: Expr, t: Type) =
  ## A CALL in statement position whose value nothing receives.
  ##
  ## `5 double` on a line of its own computes a value and throws it away.
  ## Binding it, returning it, or an explicit `discard` all say what was
  ## meant; silence does not.
  ##
  ## Restricted to CALLS on purpose. A `..` chain is a mutation written as a
  ## statement and carries the receiver's type; an assignment is not a call.
  ## Neither is dropping anything.
  if not tc.receivesNothing(blk, s, t): return
  fail(dcTyDroppedValue,
       "this call produces " & typeName(t) & ", which nothing receives — " &
       "bind it (`let x = ...`), return it, or write `discard` after it if " &
       "dropping the value is deliberate", s.span)

proc synthStmt(tc: var TypeChecker, blk, s: Expr, narrowed: var seq[string]): Type =
  ## One statement of a block: type it, apply any early-return narrowing,
  ## and report it if it drops a fallible result.
  result = tc.synthesize(s)
  let g = earlyReturnGuard(s)
  if g != "" and not tc.isNarrowed(g) and tc.pathNarrowable(g):
    tc.setNarrowed(g, true)
    narrowed.add(g)
  # a control-flow exit (`err X`, or a branch that only exits) is never a drop
  if isWrapper(result) and not tc.isImplicitReturn(blk, s) and
     not isControlFlowExit(s):
    tc.noteDroppedResult(s, result)
  tc.failIfValueDropped(blk, s, result)

proc noteUnansweredErrors(tc: var TypeChecker) =
  ## A `!?T` whose ERROR was never answered. Reported through the SAME
  ## machinery a dropped `!T` uses, not a diagnostic of its own, because it is
  ## the same fact: an error nobody received. The policy therefore governs it
  ## exactly as §4.9 says — `strict` lists it with every other unhandled site,
  ## `continue`/`exit` hand it to the global handler.
  ##
  ## Only `!?T`. On a `!T`, `not r.ok` can only mean "it errored", so guarding
  ## IS seeing the error path — which is the ruling §4.9 already made and this
  ## does not disturb.
  for (bname, bspan, bsite) in tc.unansweredErrors():
    let site = tc.currentFn & " line " & $bspan.line & " (" & bname &
               ": `if " & bname & ".ok:` answered absence, not the error)"
    if tc.errPolicy in ["continue", "exit"]:
      # The binding STATEMENT carries the shortcut, so codegen routes the
      # error to the global handler right where the value is produced —
      # which is what `continue` promises: hand it over, then carry on past
      # that statement.
      if bsite != nil: setShortcut(semLayer, bsite, site)
      tc.unhandledSites.add("!? at " & site)
    else:
      tc.unhandledSites.add("!? discarded at " & site)

proc failIfUninspected(tc: TypeChecker) =
  ## A wrapper bound and never read is unhandled, the same way one dropped in
  ## statement position is (TK-TY04). Checked at every scope exit, because
  ## that is where a binding's life ends and every chance to read it has
  ## passed.
  for (bname, bspan) in tc.unhandledBindings():
    fail(dcTyUninspectedWrapper,
         "'" & bname & "' is a result that is never read — " &
         "guard it (`if " & bname & ".ok:`), pass it on, or return it",
         bspan)

proc failIfNeverRuns(blk: Expr, i: int) =
  ## A statement after `return`, `break` or `continue` in its block (#238,
  ## ruled 2026-12-22: the author's mistake). Odin refuses it, Nim and D built
  ## it, and one that read a parameter broke the SSA mirror's invariant. One
  ## after an `if` whose branches all return is legal: every backend builds it.
  if i == 0: return
  if blk.stmts[i - 1].endsProgram:
    fail(dcStAfterLeave, "this statement never runs: the `exit` above it ends " &
         "the program. Fix: delete it, or move it above the `exit`",
         blk.stmts[i].span)
  let word = case blk.stmts[i - 1].kind
             of exkReturn: "return"
             of exkBreak: "break"
             of exkContinue: "continue"
             else: return
  fail(dcStAfterLeave, "this statement never runs: the `" & word &
       "` above it leaves the block. Fix: delete it, or move it above the `" &
       word & "`", blk.stmts[i].span)

proc synthBlock(tc: var TypeChecker, e: Expr): Type =
  ## A block's type is its last statement's.
  ##
  ## `if not r.ok: return` proves r is present for the REST of this block.
  ## Unlike `if r.ok:`, which narrows its own then-branch, an early-return
  ## guard narrows everything after it — so the narrowing is applied here,
  ## where statements are sequenced, and undone when the block ends.
  tc.pushScope()
  tc.deferFrames.add @[]
  var narrowed: seq[string]
  result = Type(span: e.span, kind: tkNamed, name: "unit")
  for i, s in e.stmts:
    failIfNeverRuns(e, i)
    result = tc.synthStmt(e, s, narrowed)
  if not alwaysExits(e): tc.replayDefers(tc.deferFrames.high)   # the block ends
  tc.deferFrames.setLen tc.deferFrames.len - 1
  # Unwind BEFORE popScope: the narrowing lives on the binding, and a guard
  # set here may have marked a binding from an ENCLOSING scope (the block
  # pushes its own scope, but `let r` sits outside it). Popping first would
  # leave that outer binding narrowed for the rest of the fn.
  for g in narrowed: tc.setNarrowed(g, false)
  tc.failIfUninspected()
  tc.noteUnansweredErrors()
  tc.popScope()

proc unitType(sp: Span): Type =
  ## The type of a statement.
  Type(span: sp, kind: tkNamed, name: "unit")

proc elementType(tc: var TypeChecker, iterT: Type, sp: Span): Type =
  ## The element type an iterable yields.
  ##
  ## Iteration requires a known element type; otherwise loop-body checking
  ## would silently lose the type of every bound variable.
  if iterT != nil and iterT.kind == tkApp and iterT.base != nil and
     iterT.base.kind == tkNamed and iterT.base.name in ["Seq", "Array"] and
     iterT.args.len >= 1:
    return iterT.args[^1]   # Array[N, T] carries its length first
  elif iterT != nil and iterT.kind == tkNamed and iterT.name == "range":
    return Type(span: sp, kind: tkNamed, name: "int")
  else:
    fail("Type Error: value is not an iterable with a known element type",
         sp)

proc bindLoopVars(tc: var TypeChecker, iter: Pattern, elemT: Type) =
  ## Bind the loop variable(s). `for idx, item in xs:` binds idx as int.
  if iter == nil: return
  # spec 4.4b: an item taken out of a collection can hold any variant (the
  # collection mixes them), so it starts at the full set, as a param does,
  # and `match` narrows it (A198).
  let tn = tc.transType(elemT)
  if iter.kind == pkVar:
    tc.bindName(iter.name, elemT, false)
    if tn != "": tc.varVariants[iter.name] = tc.allVariants(tn)
  elif iter.kind == pkTuple:
    if iter.elems.len >= 1 and iter.elems[0].kind == pkVar:
      tc.bindName(iter.elems[0].name,
                  Type(span: iter.span, kind: tkNamed, name: "int"), false)
    if iter.elems.len >= 2 and iter.elems[1].kind == pkVar:
      tc.bindName(iter.elems[1].name, elemT, false)
      if tn != "": tc.varVariants[iter.elems[1].name] = tc.allVariants(tn)

proc joinAll(a: Table[string, seq[string]],
             more: seq[Table[string, seq[string]]]): Table[string, seq[string]] =
  ## `mergeVariants` over every path that arrives here.
  result = a
  for m in more: result = mergeVariants(result, m)

proc narrowedNames(tc: TypeChecker): HashSet[string] =
  ## Every binding in scope that a guard has narrowed.
  for sc in tc.scopes:
    for name, b in sc:
      if b.narrowed: result.incl name

proc synthLoopBody(tc: var TypeChecker, body: Expr, guard = "", cond: Expr = nil) =
  ## spec 4.4b: the body runs zero or more times, so it is checked against
  ## the entry set and again against entry ∪ its own exit until that stops
  ## growing (A203: a body ending Locked that starts `d = Door.Open` goes
  ## Locked -> Open the second time round); after the loop the state is that
  ## union, and what each `break` left with. A `continue` goes to the top
  ## of the next pass.
  ##
  ## Optional narrowing (audit T1): a name narrowed on entry that the body
  ## un-narrows (`r = {n: -1} mi`) is not narrowed at the top of the next
  ## iteration, so `r.value` there read a `none`. The body is checked again
  ## with those names un-narrowed — once, only when that happened. A
  ## `for x.ok:` guard is re-established at the top of every iteration, so
  ## it stays.
  let entryVariants = tc.varVariants
  let entryNarrowed = tc.narrowedNames()
  let entryHoles = tc.holeState()   # the body may not run (T10)
  inc tc.loopDepth
  tc.loopDeferBase.add tc.deferFrames.len
  tc.loopScopeBase.add tc.shadowedVariants.len
  tc.loopLeaves.add LoopLeaves()
  discard tc.synthesize(body)
  var lost = entryNarrowed - tc.narrowedNames()
  lost.excl guard
  if lost.len > 0:
    let firstExit = tc.varVariants
    tc.varVariants = entryVariants
    for n in lost: tc.setNarrowed(n, false)
    discard tc.synthesize(body)
    tc.varVariants = firstExit
  var head = entryVariants
  for _ in 0 ..< 8:                 # round again while the sets grow
    let next = joinAll(mergeVariants(head, tc.varVariants), tc.loopLeaves[^1].continues)
    if sameVariants(next, head): break
    head = next
    tc.varVariants = head
    if cond != nil: discard tc.synthesize(cond)   # read again before each pass
    discard tc.synthesize(body)
  tc.loopDeferBase.setLen tc.loopDeferBase.len - 1
  dec tc.loopDepth
  tc.loopScopeBase.setLen tc.loopScopeBase.len - 1
  let leaves = tc.loopLeaves.pop()
  tc.varVariants = joinAll(mergeVariants(head, tc.varVariants),
                           leaves.continues & leaves.breaks)
  tc.joinHoles([entryHoles])

proc synthFor(tc: var TypeChecker, e: Expr): Type =
  ## The loop variable carries the ELEMENT type. Binding it Unknown silently
  ## disabled checking inside every loop body, because Unknown is compatible
  ## with everything — `for p in people: p.nosuchfield` typechecked clean.
  let iterT = tc.resolve(tc.synthesize(e.iterable))
  let iterSpan = if e.iter != nil: e.iter.span else: e.span
  tc.pushScope()
  tc.bindLoopVars(e.iter, tc.elementType(iterT, iterSpan))
  tc.synthLoopBody(e.body)
  tc.popScope()
  unitType(e.span)

proc narrowLoop(tc: var TypeChecker, e: Expr) =
  ## `for d is Open: body` knows in `body` what `if d is Open:` does: the body
  ## goes in that `if`.
  tc.asVariantTest(e.whileCond)
  if e.whileCond == nil or e.whileCond.kind != exkIs: return
  tc.settleIs(e.whileCond)
  if e.whileCond.kind != exkIs: return
  let again = deepCopy(e.whileCond)
  clearIds(again)
  let inside = Expr(span: e.whileBody.span, kind: exkIf, thenBranch: e.whileBody, cond: again)
  e.whileBody = Expr(span: e.whileBody.span, kind: exkBlock, stmts: @[inside])
  fillIdsIn(e.whileBody)

proc synthWhile(tc: var TypeChecker, e: Expr): Type =
  ## A while condition must be bool. `for x.ok:` narrows x in the body, as
  ## `if x.ok:` does its branch (#98): the condition holds at the top of
  ## every iteration, and a `?T` assigned to x in the body ends it there
  ## (synthReassign) — so `up = up.value.parent` walks a chain of links.
  tc.narrowLoop(e)
  let guard = tc.okGuardName(e.whileCond)
  if e.whileCond != nil:
    let ct = tc.synthesize(e.whileCond)
    failIfGuardNotAlone(e.whileCond)
    if not isFlexible(ct) and typeName(ct) != "bool":
      fail("Type Error: loop condition must be bool, got " & typeName(ct),
           e.whileCond.span)
  if guard != "": tc.setNarrowed(guard, true)
  tc.synthLoopBody(e.whileBody, guard, e.whileCond)
  if guard != "": tc.setNarrowed(guard, false)
  unitType(e.span)

proc noteExit(tc: var TypeChecker, line: int) =
  ## The variant sets at an exit of the body being checked.
  let body = tc.bodyBlock
  if body == nil or tc.varVariants.len == 0: return
  semLayer.noteExit(body, line, tc.varVariants)

proc noteFallOff(tc: var TypeChecker, body: Expr) =
  ## A body that can run off its end: that end is an exit too (its defers ran).
  if body == nil or alwaysExits(body): return
  let last = if body.kind == exkBlock and body.stmts.len > 0: body.stmts[^1] else: nil
  tc.noteExit(if last != nil: last.span.line else: body.span.line)

proc replayAtExit(tc: var TypeChecker, downTo: int) =
  ## A path leaves blocks here: their `defer:` bodies run against the sets
  ## here; the path ends, so the sets after it are unchanged.
  let here = tc.varVariants
  tc.replayDefers(downTo)
  tc.varVariants = here

proc synthLoopExit(tc: var TypeChecker, e: Expr, what: string): Type =
  ## `break` / `continue` are legal only inside a loop.
  if tc.loopDepth == 0:
    fail("Control Flow Error: " & what & " outside of a loop", e.span)
  if tc.loopDeferBase.len > 0:
    let here = tc.varVariants
    tc.replayDefers(tc.loopDeferBase[^1])
    let left = tc.variantsOutside(tc.loopScopeBase[^1])
    if e.kind == exkBreak: tc.loopLeaves[^1].breaks.add left
    else: tc.loopLeaves[^1].continues.add left
    tc.varVariants = here
  unitType(e.span)

proc ownErrTypes(m: Module, fnName: string): seq[string] =
  ## The error list of a fn this module declares, or empty.
  for fd in m.decls:
    if fd != nil and fd.kind == dkFn and fd.name == fnName and
       fd.fnErrorTypes.len > 0:
      return fd.fnErrorTypes

proc errTypesOf(tc: TypeChecker, val: Expr): seq[string] =
  ## The declared error enums of the result `val` produces, or empty when
  ## nothing says: a call of a fn (local, imported bare or `mod::fn`), or a
  ## copy of a binding that already knows them (audit T5 — `let r2 = r` and
  ## `lib::mf` forgot them, and `match r2.err` arms went unchecked).
  if val == nil: return
  if val.kind == exkVar: return tc.varErrTypes.getOrDefault(val.name)
  if val.kind != exkCall or val.callee == nil: return
  let key = callKey(val.callee)
  if val.callee.kind == exkVar:
    let own = tc.module.ownErrTypes(key)
    if own.len > 0: return own
  # An imported fn is not among this module's decls; its signature, seeded
  # from the import scope, carries the same list (R11, A30).
  for sig in tc.fnSigs.getOrDefault(key):
    if sig.errTypes.len > 0: return sig.errTypes

proc rememberErrTypes(tc: var TypeChecker, name: string, val: Expr) =
  ## A result binding remembers its producer's declared error enums, so
  ## `match r.err` can be typed.
  let ets = tc.errTypesOf(val)
  if ets.len > 0: tc.varErrTypes[name] = ets

proc failIfErrorsUndeclared(tc: TypeChecker, ets: seq[string], sp: Span) =
  ## A result handed on — `return r`, `err r.err` — carries its producer's
  ## errors out of this fn, so each must be one this fn declares (audit T4:
  ## `wrap` declared E and returned `mg`'s F; Nim failed to build, Odin
  ## returned, D threw).
  for en in ets:
    if en notin tc.currentErrTypes:
      fail(dcTyErrNeedsList,
           "'" & tc.currentFn & "' passes on errors of " & en & ", but declares " &
           (if tc.currentErrTypes.len == 0: "no error list"
            else: "[error: " & tc.currentErrTypes.join(" | ") & "]") &
           ". Fix: add " & en & " to its [error: ...], or handle the error here",
           sp)

proc constructAsStated(tc: TypeChecker, e: Expr) =
  ## `let a: P = {x: 1}` — rewritten here, once, so every backend sees an
  ## ordinary construction.
  e.assignVal = tc.constructedAs(e.assignVal, e.declType)

proc failIfCannotFail(tc: TypeChecker, v: Expr, place: Type) =
  ## A `T!` says that a fn may fail, so a plain value, which did not come from
  ## a fn that can, is not stored as one (ruled 2026-12-27). Asked of each
  ## branch. (A `T?` is refused by `compatible`, here and everywhere.)
  if v == nil or not isWrapper(place) or place.base.name != "!": return
  case v.kind
  of exkIf:
    tc.failIfCannotFail(v.thenBranch, place)
    tc.failIfCannotFail(v.elseBranch, place)
    return
  of exkMatch:
    for arm in v.arms: tc.failIfCannotFail(arm.body, place)
    return
  of exkRaise: return
  else: discard
  let t = semLayer.typeFor(v)
  if isFlexible(t) or isWrapper(t): return
  fail(dcTyCannotFail, "a " & typeName(place) & " is what a fn that can fail " &
       "gives, and a plain " & typeName(t) & " cannot have failed. Fix: say " &
       typeName(place.args[0]), v.span)

proc synthDeclAssign(tc: var TypeChecker, e: Expr) =
  ## A fresh binding. spec 4.4b: a tracked type starts at the RHS's set.
  ##
  ## A STATED type is both the expected type for the value and what the name
  ## is bound at — `var acc: Seq[int] = []` is the whole reason the form
  ## exists, and an empty list only resolves if the expectation reaches it
  ## before it synthesizes.
  var valT: Type
  let what = "'" & e.target.name & "'"
  if e.declType != nil and tc.ifaceSlot(e.declType) != "":
    # `var t: Tally = Counter{...}`: an interface slot, filled as any other
    # is — the object is wrapped (checkIfaceArg). `check` compared the two
    # names and refused ("expects Tally but got Counter"). Found 2026-09-28.
    tc.checkIfaceArg(tc.ifaceSlot(e.declType), tc.synthesize(e.assignVal),
                     e.assignVal, what)
    valT = e.declType
  elif e.declType != nil and tc.ifaceElemSlot(e.declType) != "":
    tc.checkIfaceElems(tc.ifaceElemSlot(e.declType), e.assignVal, what)
    valT = e.declType
  elif e.declType != nil:
    tc.constructAsStated(e)
    # A NOMINAL name is kept as written: resolving `Seq16` to its `u16` body
    # would throw away the very name that says how its arithmetic behaves.
    # So is a record's: at its bare body, the name fitted any type with those
    # fields, and `let p: P = q` checked and built on no backend.
    let stateful = tc.transType(e.declType)          # its states go by the name
    let nominal = e.declType.kind == tkNamed and
                  (e.declType.name in tc.distinctNames or
                   tc.isRecordDecl(tc.aliasRoot(e.declType).name))
    let want = if nominal: e.declType
               elif stateful != "": tc.namedType(stateful, e.declType.span)
               else: tc.resolve(e.declType)
    tc.check(e.assignVal, want, what)
    tc.failIfCannotFail(e.assignVal, want)
    # The NAME is bound at the type with the enclosing fn's `T` made the
    # named type parameter a param's type would be, so building a generic
    # value from it binds `T` rather than reading a stranger called `T`.
    valT = if tc.bodyGenerics.len > 0: substType(want, tc.bodyGenerics) else: want
  else:
    valT = tc.synthesize(e.assignVal)
  let given = tc.statesGiven(valT, e.assignVal)
  tc.bindName(e.target.name, valT, e.isMutable, span = e.span, site = e)
  if tc.transType(valT) != "":
    semLayer.noteBinding(e, tc.varVariants)     # the others, read by `[exclusive]`
  tc.noteDeclared(e, valT, given)
  if isWrapper(valT):
    tc.rememberErrTypes(e.target.name, e.assignVal)

proc failIfTargetUnbound(tc: var TypeChecker, e: Expr) =
  ## An assignment TARGET must name something. A bare name resolving to
  ## nothing is a typo, and letting it through was silent: the target
  ## synthesized as Unknown, and Unknown is compatible with everything, so
  ## `nosuchfield += n` typechecked in a fn and in an actor handler alike.
  ##
  ## Only the target position, and only a BARE name. Unknown stays load-
  ## bearing everywhere else — it is what keeps sketch code compiling (an
  ## unknown module prefix, a pending fn's callers), so making exkVar
  ## synthesis itself strict would break gradual typing.
  if e.target == nil or e.target.kind != exkVar: return
  let (found, _) = tc.lookup(e.target.name)
  if not found and not tc.fnSigs.hasKey(e.target.name) and
     tc.sumTypeOwning(e.target.name) == "":
    fail("Type Error: cannot assign to '" & e.target.name &
         "' — no variable, parameter or field by that name is in scope", e.span)

proc writesIntoSlabCell(target: Expr): bool =
  ## Does this target land in a slab cell — a field read through a reference
  ## somewhere along it? Such a write changes the cell, which belongs to the
  ## slab, not to the `let` or parameter the path starts from: holding a
  ## reference is holding the right to write through it (slab proposal §4).
  var t = target
  while t != nil and t.kind == exkField:
    if semLayer.slabDerefOf(t) != nil: return true
    t = t.receiver
  false

proc failIfPlaceImmutable(tc: var TypeChecker, place: Expr, verb: string,
                          sp: Span)

proc failIfTargetIsCall(target: Expr, sp: Span) =
  ## A call gives a value, not a place: `{} next += 1`, `next = 5` (a bare
  ## nullary name is a call, spec 2.3) and `{} mk .n = 5` write to a result
  ## nobody holds. No backend builds one (#239). Read after the target is
  ## typed: that is what stamps a bare name as the call it is.
  if writesIntoSlabCell(target): return
  let root = mutationRoot(target)
  var place = target
  while place != nil:
    let stamped = if place.kind in {exkVar, exkField}: call(semLayer, place) else: nil
    if place.kind == exkCall or (stamped != nil and stamped.kind == exkCall):
      fail("Type Error: cannot assign to the result of a call — a call gives " &
           "a value, not a place. Fix: bind it first (`var x = ...`) and " &
           "assign to that", sp)
    if place == root: return
    place = if place.kind == exkField: place.receiver else: place.brReceiver

proc failIfTargetImmutable(tc: var TypeChecker, e: Expr) =
  ## An assignment may not write through a parameter or a `let`, whether it
  ## names the binding itself (`c = ...`), one of its fields (`c.n = ...`), or
  ## a nested field (`c.inner.n = ...`). `+=` and friends desugar to `x = x +
  ## v` in the parser, so they arrive here too.
  ##
  ## WHY THIS IS SEPARATE FROM failIfMutatingLet: that one guards `..`, which
  ## is only one of the doors. This is the other, and it was unguarded — both
  ## `c.n = 9` on a parameter and `c = ...` on a `let` reached the backend,
  ## where NIM rejected them with a message naming generated code the user
  ## never wrote ("'c.n' cannot be assigned to"). A rejection Nim makes is a
  ## rejection Tuck should make first, with a code the user can look up.
  if e.target == nil: return
  tc.failIfPlaceImmutable(e.target, "assign to", e.span)

proc failIfPlaceImmutable(tc: var TypeChecker, place: Expr, verb: string,
                          sp: Span) =
  ## A write into `place` — a name, or fields and elements down from one —
  ## needs a `var` at its root: never a parameter, never a `let`. Shared by
  ## assignment and by an extern that `[writes:]` its argument in place.
  if place == nil or writesIntoSlabCell(place): return
  let root = mutationRoot(place)
  if root == nil or root.kind != exkVar: return
  let (found, b) = tc.lookup(root.name)
  if not found: return
  let whole = root.id == place.id   # `c = v` vs `c.n = v`
  if b.isParam:
    fail(dcTyParamMutation,
         "cannot " & verb & " " &
         (if whole: "parameter '" & root.name & "'"
          else: "a field of parameter '" & root.name & "'") &
         " — a parameter is a value the caller owns, not a var. Fix: copy " &
         "it first (`var s = " & root.name & "`), change the copy, and " &
         "return it", sp)
  if not b.isVar:
    fail(dcTyImmutable,
         "cannot " & verb & " " &
         (if whole: "'" & root.name & "'"
          else: "a field of '" & root.name & "'") &
         " — it was declared with 'let'; use 'var'", sp)

proc failIfWritesImmutable(tc: var TypeChecker, call: Expr, callee: Decl) =
  ## An extern that changes an argument in place (`[writes: items]`) is a
  ## write into that place, held to the rule an assignment is (audit O1b): it
  ## was not, and `setAt` on a `let` or a parameter changed the caller's
  ## value, or a view of it, unseen.
  if callee == nil: return
  for param in callee.externWrites:
    let place = writtenArg(semLayer, call, callee, param)
    if place != nil:
      tc.failIfPlaceImmutable(place, "let '" & callee.name & "' change",
                              place.span)

proc constructionSite(v: Expr): NodeId =
  ## The node naming the variant a right-hand side builds DIRECTLY: `Sess.Busy`
  ## in `Sess.Busy`, `{..} Sess.Busy` or a bare `Busy`. Nothing nested in a
  ## call's arguments is the assignment's transition.
  if v == nil: return NodeId(0)
  if v.kind in {exkField, exkVar}: return v.id
  if v.kind == exkCall and v.callee != nil and v.callee.kind in {exkField, exkVar}:
    return v.callee.id
  NodeId(0)

proc fillsHole(tc: TypeChecker, target: Expr): bool =
  ## Is `target` a field its record was built without? Its first value is
  ## where the field starts, not a move.
  if target == nil or target.kind != exkField or target.receiver == nil or
     target.receiver.kind != exkVar: return false
  let (found, b) = tc.lookup(target.receiver.name)
  found and target.fieldName in holesOf(b.typ)

proc synthAssignVal(tc: var TypeChecker, e: Expr, targetT: Type): Type =
  ## spec 4.4b: the RHS of a checked transition assignment may construct a
  ## non-initial sealed variant — the transition IS the legal path (static
  ## analogue of the old transitionTo-chain exemption).
  let tracked = tc.stateKey(e.target) != "" and tc.transType(targetT) != ""
  let prevSite = tc.transitionSite
  if tracked: tc.transitionSite = constructionSite(e.assignVal)
  tc.withExpected(targetT):
    result = tc.synthesize(e.assignVal)
  tc.transitionSite = prevSite

proc isRegisterField(e: Expr): bool =
  ## `REG.FIELD` — a field of a `register` declaration.
  e != nil and e.kind == exkField and e.receiver != nil and
    e.receiver.kind == exkRegisterRef

proc synthAssignTarget(tc: var TypeChecker, target: Expr): Type =
  ## The type an assignment writes into. A register field is WRITTEN here,
  ## so it is held to `[read]` (TK-RE01) — not synthesized as a field access,
  ## which checks it as a READ and refused `CTRL.GO = true` on a `[write]`
  ## field while letting `[read]` ones be assigned.
  if not isRegisterField(target): return tc.synthesize(target)
  tc.failIfReadOnlyRegister(target.receiver.refName, target.fieldName,
                            target.span)
  result = registerFieldType(tc.module, target.receiver.refName,
                             target.fieldName, target.span)
  if result == nil: return tc.synthesize(target)   # no such field: its error
  setType(semLayer, target, result)

proc noteVarGiven(tc: var TypeChecker, e: Expr, targetT, valT: Type) =
  ## A bare var given a new value: what is known about it now is the new
  ## value's — its variant in a match arm (O7), its holes (T10), and whether
  ## it is still narrowed.
  let name = e.target.name
  # The arm's subject given a new value holds that value's variant, not the
  # arm's: `m = {n: 1} Msg.Gone` inside `Pile:` and `m.xs` is no field (O7).
  if tc.armVariants.hasKey(name):
    let tn = typeName(targetT)
    tc.armVariants[name] =
      if tc.typeDecls.hasKey(tn): tc.exprVariants(tn, e.assignVal) else: @[]
  # `y = x` gives y x's value, holes and all (audit T10): a record var keeps
  # exactly the holes of what it was last given.
  let holes = holesOf(tc.resolve(valT))
  let tt = tc.lookup(name)
  if holes.len > 0: tc.setBindingType(name, tc.resolve(valT))
  elif tt.found and tt.b.typ != nil and tt.b.typ.kind == tkRecord:
    tc.setHoles(name, holes)
  # A narrowed `x` given a `?T` again is no longer known present: the guard
  # held for the OLD value. Without this, `if x.ok: x = none; x.value`
  # checked clean — and a loop narrowing on `x.ok` (#98) rebinds x every
  # iteration. A plain T assigned in is present, and keeps it narrowed.
  if isWrapper(valT) and tc.isNarrowed(name): tc.setNarrowed(name, false)

proc forgetGuardsUnder(tc: var TypeChecker, e: Expr, valT: Type) =
  ## Whatever was proved UNDER the place written (`r = ...` forgets
  ## `r.fault`; `r.cfg = ...` forgets `r.cfg.port`), and a field path's own
  ## guard when it is given a `?T` again.
  let key = guardKey(e.target)
  if key != "":
    tc.forgetPaths(key)
    if '.' in key and isWrapper(valT): tc.setNarrowed(key, false)
  let place = tc.stateKey(e.target)
  if place != "": tc.forgetPaths(place)      # its fields' states, spec 4.4b
  # A write into a slab cell reaches every reference to that cell: `b = a;
  # b.next = none` changed `a.next` too, and a guard on `a.next` said nothing
  # about it any more (audit T2). Which references alias is not known here,
  # so every guarded path to a field of that name is forgotten.
  if e.target != nil and e.target.kind == exkField and writesIntoSlabCell(e.target):
    tc.forgetFieldPaths(e.target.fieldName)

proc statedTypeOf(tc: TypeChecker, target: Expr, typed: Type): Type =
  ## The type a place was declared at, as written: a variable is bound at
  ## its resolved type (a record's shape), and its declaration keeps the
  ## name (`var s: Stats`). Anything else, the type it was synthesized at.
  if target == nil or target.kind != exkVar: return typed
  let (found, b) = tc.lookup(target.name)
  if found and b.site != nil and b.site.kind == exkAssign and
     b.site.declType != nil:
    return b.site.declType
  typed

proc synthReassign(tc: var TypeChecker, e: Expr) =
  ## Assignment to an existing binding.
  tc.failIfTargetUnbound(e)
  # `c.f = v` fills the hole. Clear it BEFORE synthesizing the target: the
  # target is synthesized for its TYPE, which routes through asPlainField, so
  # clearing afterwards would make the statement that fixes the hole the one
  # that reports it. (The RHS is synthesized separately below, so reading the
  # hole on the right of its own assignment is still caught.)
  let filling = tc.fillsHole(e.target)
  if e.target != nil and e.target.kind == exkField and
     e.target.receiver != nil and e.target.receiver.kind == exkVar:
    tc.clearUninit(e.target.receiver.name, e.target.fieldName)
  let targetT = tc.synthAssignTarget(e.target)
  failIfTargetIsCall(e.target, e.span)
  # After the target is typed: a write through a slab reference is known by
  # the deref stamp synthesizing it leaves (writesIntoSlabCell).
  tc.failIfTargetImmutable(e)
  # `s = {x: 1}` into a `P` place: P's construction (Y12).
  e.assignVal = tc.constructedAs(e.assignVal, tc.statedTypeOf(e.target, targetT))
  let valT = tc.synthAssignVal(e, targetT)
  if not tc.compatible(valT, targetT):
    fail("Type Error: cannot assign " & typeName(valT) & " to " &
         typeName(targetT) & tc.howTheyDiffer(valT, targetT), e.span)
  # spec 4.4b: a new value is a transition of every state the target holds.
  let moves = tc.checkMoves(e.target, targetT, valT, e.assignVal, e.span, filling)
  tc.checkNamedMoves(e.target, targetT, valT, e.assignVal, e.span, filling)
  tc.checkGuardedWrite(e.target)
  tc.checkIdentityWrite(e.target, filling)
  tc.checkIdentityWith(e.target, targetT, e.assignVal)
  if e.target != nil and e.target.kind == exkVar:
    tc.failIfCannotFail(e.assignVal, targetT)
    tc.noteVarGiven(e, targetT, valT)
  tc.forgetGuardsUnder(e, valT)
  for (place, states) in moves: tc.varVariants[place] = states

proc blockValueSpan(v: Expr): Span =
  ## Where a value `if` or `match` holds an indented block as a branch or
  ## arm value, at any depth of branch values; a zero span when none does.
  if v == nil: return
  case v.kind
  of exkIf:
    if v.elseBranch == nil: return
    for b in [v.thenBranch, v.elseBranch]:
      if b.kind == exkBlock: return v.span
      let inner = blockValueSpan(b)
      if inner.line > 0: return inner
  of exkMatch:
    if v.subject == nil: return    # a decision table keeps its per-row returns
    for arm in v.arms:
      if arm.body == nil: continue
      # The pattern's span: the arm's own ends where the block does.
      if arm.body.kind == exkBlock:
        return if arm.pattern != nil: arm.pattern.span else: arm.span
      let inner = blockValueSpan(arm.body)
      if inner.line > 0: return inner
  else: discard

proc failIfBlockAsValue(v: Expr) =
  ## A value `if` or `match` is written inline: `if c: a else: b`, `Pat: v`.
  ## An indented block is the statement form, which has no value (R2/R3,
  ## examples/39: the shape alone says which, so the source never reads two
  ## ways; kept by the owner 2026-11-24, "less forms"). Taken as a value, a
  ## block `if` built to a wrong value on Odin and D (audit Y19) and a block
  ## match arm built on no backend.
  let at = blockValueSpan(v)
  if at.line == 0: return
  let what = if v.kind == exkMatch: "a `match` arm" else: "an `if` branch"
  fail("Type Error: " & what & " that is an indented block is the statement " &
       "form and has no value. Fix: write the value inline (`if c: a else: b`, " &
       "`Pat: value`), move the work into a fn, or declare the binding first " &
       "and assign it in each branch", at)

proc failIfValueIfLacksElse(v: Expr) =
  ## A value `if` gives a value on every path (examples/39; ruled again
  ## 2026-11-24); with no `else` there is none when the condition is false.
  ## It checked clean and no backend built it.
  if v == nil or v.kind != exkIf or v.elseBranch != nil: return
  fail("Type Error: this `if` is used as a value but has no `else`, so " &
       "there is no value when its condition is false. Fix: add an `else` " &
       "branch with a value", v.span)

proc failIfNotAValue(v: Expr) =
  ## The shapes of `if`/`match` that are written where a value goes but give
  ## none.
  failIfValueIfLacksElse(v)
  failIfBlockAsValue(v)

proc synthAssign(tc: var TypeChecker, e: Expr): Type =
  ## An assignment is a statement: it yields unit.
  failIfNotAValue(e.assignVal)
  if e.isDecl and e.target != nil and e.target.kind == exkVar:
    tc.synthDeclAssign(e)
  else:
    tc.synthReassign(e)
  unitType(e.span)

proc failIfBareForInvariantType(tc: TypeChecker, value: Expr, ret: Type,
                                what: string) =
  ## A type with an `invariant:` block is built through its constructor, which
  ## runs the validator; a bare `{...}` returned where one is wanted skips it
  ## and the Nim build is handed an unnamed tuple (#130). The constructor is
  ## written out: `return {n: n} Pos`.
  if value.kind != exkStruct or ret == nil or ret.kind != tkNamed: return
  let d = tc.typeDeclsByName.getOrDefault(ret.name, nil)
  if d == nil: return
  for m in d.members:
    if m.kind == dkExpr:
      fail(dcTyAnonToNamed, what & " is a " & ret.name & ", which has an " &
           "invariant, so it must be built with its constructor. Fix: write " &
           "`{...} " & ret.name & "`", value.span)

proc checkReturnValue(tc: var TypeChecker, e: Expr) =
  ## `return [d, c]` where the fn returns Seq[Animal]: the list literal takes
  ## its element type from the first item, so it must be wrapped element by
  ## element against the RETURN type — the same treatment a call argument
  ## gets, at the other position where an expected type is known.
  if isErrorDotRef(e.returnVal):
    # codegen*.nim rewrites this into `terr(errCode(...))` wholesale — the
    # SAME implicit wrap `err X` (synthRaise) gets, just spelled as a plain
    # `return` instead of the `err` keyword. Synthesize for its side
    # effects (checkFieldValue-style validation, if any) but skip the
    # ordinary compat() check: comparing its raw u16 against a declared
    # !T is exactly the mismatch this construct exists to bypass.
    discard tc.synthesize(e.returnVal)
    return
  defer: tc.noteReturned(e.returnVal)
  let what = "return value of '" & tc.currentFn & "'"
  tc.failIfBareForInvariantType(e.returnVal, tc.currentRet, what)
  # `return {x: 1}` from a fn declaring `-> P`: P's construction (Y12).
  e.returnVal = tc.constructedAs(e.returnVal, tc.currentRet)
  let retIface = tc.ifaceElemSlot(tc.currentRet)
  if retIface != "" and e.returnVal.kind == exkList:
    tc.checkIfaceElems(retIface, e.returnVal, what)
    return
  let retScalar = tc.ifaceSlot(tc.currentRet)
  if retScalar != "":
    tc.checkIfaceArg(retScalar, tc.synthesize(e.returnVal), e.returnVal, what)
  else:
    tc.check(e.returnVal, tc.currentRet, what)

proc carriesNothing(t: Type): bool =
  ## May a `return` with NO value satisfy this declared return type?
  ##
  ## Only where the type itself says nothing is a legitimate outcome: `void`
  ## and `unit` carry nothing at all, `!void` is success carrying nothing, and
  ## `?T`/`!?T` make absence a declared state (a bare return lowers to
  ## `tnone`). Everywhere else a bare return would hand back whatever the
  ## backend zero-inits — the same thing TK-TY16 refuses for a field nobody
  ## set.
  if t == nil: return true
  if t.kind == tkNamed and t.name in ["void", "unit"]: return true
  if t.kind == tkApp and t.base != nil and t.base.kind == tkNamed:
    if t.base.name in ["?", "!?"]: return true
    if t.base.name == "!" and t.args.len == 1 and t.args[0] != nil and
       t.args[0].kind == tkNamed and t.args[0].name in ["void", "unit"]:
      return true
  false

proc failIfReturnNeedsValue(tc: TypeChecker, e: Expr) =
  ## A bare `return` in a fn declaring a value type.
  if carriesNothing(tc.currentRet): return
  let rt = typeName(tc.currentRet)
  fail(dcTyMissingReturnValue,
       "'" & tc.currentFn & "' returns " & rt & ", so `return` needs a " &
       "value here — a bare return would hand back whatever the backend " &
       "zero-inits. Fix: return a value, or declare `-> ?" & rt &
       "` if \"nothing to return\" is a real state for this fn", e.span)

proc failValueWithoutReturnType(tc: TypeChecker, e: Expr) =
  ## `return x` in a body with no `-> T`. Wrong whatever omitting `->` comes
  ## to mean (void, or a required annotation — a ruling still open on #5):
  ## either way no caller receives the value.
  let who = if tc.currentFn.len > 0: "'" & tc.currentFn & "'" else: "this body"
  fail(dcTyReturnWithoutType,
       who & " declares no return type, so `return` cannot carry a value. " &
       "Fix: declare it (`-> T`), or return nothing", e.span)

proc synthReturn(tc: var TypeChecker, e: Expr): Type =
  ## A return checks its value against the fn's declared return type; a body
  ## that declares none takes no value at all.
  failIfNotAValue(e.returnVal)
  if e.returnVal != nil and tc.currentRet != nil:
    tc.checkReturnValue(e)
    if isWrapper(tc.currentRet):
      tc.failIfErrorsUndeclared(tc.errTypesOf(e.returnVal), e.span)
  elif e.returnVal != nil:
    discard tc.synthesize(e.returnVal)
    tc.failValueWithoutReturnType(e)
  else:
    tc.failIfReturnNeedsValue(e)
  let here = tc.varVariants
  tc.replayDefers(0)
  tc.noteExit(e.span.line)
  tc.varVariants = here
  unitType(e.span)

proc synthDiscard(tc: var TypeChecker, e: Expr): Type =
  ## `discard <expr>` evaluates and silently drops a value — the explicit,
  ## intentional escape from the dropped-fallible-result diagnostic (spec
  ## 4.9): the STATEMENT's own type is unit regardless of what `discardVal`
  ## synthesizes to, so synthStmt's dropped-result check (which reads the
  ## statement's type, not what is nested inside it) never fires. Bare
  ## `discard` is a pure no-op.
  if e.discardVal != nil:
    discard tc.synthesize(e.discardVal)
  unitType(e.span)

proc fitCloser(tc: var TypeChecker, d: Decl) =
  ## The fn made for a closing fn (resource_cells): the object goes where that
  ## fn takes it, and the made fn has its effects.
  let call = d.fnBody.stmts[0]
  let written = callKey(call.callee)
  let slab = semLayer.slabNames.getOrDefault(kindSlabName(d.closes), nil)
  if not tc.fnSigs.hasKey(written):
    fail(dcRsBadCloser, "`" & written & "`, which is to close a " & d.closes &
         ", is not a declared function" & spellingHint(written), d.span)
  let sig = tc.sigOfCallByName(written)
  let elem = typeName(slab.slabElem)
  let wants = "a closing fn takes the object and gives nothing back, or an " &
              "error: `fn " & written & "({it: " & elem & "}) -> void! [io, error: E]`"
  if sig.params.len != 1 or not tc.compatible(slab.slabElem, sig.params[0].typ):
    fail(dcRsBadCloser, "`" & written & "` cannot close a " & d.closes &
         ", which holds a " & elem & ": " & wants, d.span)
  let gives = if isWrapper(sig.ret): sig.ret.args[0] else: sig.ret
  if gives != nil and not (gives.kind == tkNamed and gives.name in ["void", "unit"]):
    fail(dcRsBadCloser, "`" & written & "` gives back " & typeName(sig.ret) &
         ", which nothing would read: " & wants, d.span)
  call.args[0].fields[0].name = sig.params[0].name
  d.fnEffects = sig.effects
  d.fnResourceKinds = sig.resources

proc synthAcquire(tc: var TypeChecker, e: Expr): Type =
  ## `acquire <object>, <kind>, :<closing fn>` (spec §7.4): the kind's table
  ## holds the object, and the handle that comes back reaches it (asSlabDeref).
  ##
  ## Exhaustion is ABSENCE, so the result is `?<Kind>Handle`: the caller
  ## decides what a full table means, exactly as §7.2's pool already does.
  ## (A kind declaring `on_full: error` stops instead, but the TYPE is the
  ## same: the policy does not change the shape.)
  let slab = semLayer.slabNames.getOrDefault(kindSlabName(e.acquireKind), nil)
  let elem = slab.slabElem
  if e.acquireRef.kind == exkStruct and tc.slabHoldsRecord(slab):
    e.acquireRef = constructElement(e.acquireRef, elem)
  var got: Type
  tc.withExpected(elem):
    got = tc.synthesize(e.acquireRef)
  if not tc.compatible(got, elem):
    fail(dcRsNotRaw,
         "'" & e.acquireKind & "' holds a " & typeName(elem) &
         ", but this is a " & typeName(got), e.span)
  discard tc.synthesize(e.acquireCloser)
  let handle = tc.namedType(resourceHandleName(e.acquireKind), e.span)
  Type(span: e.span, kind: tkApp, args: @[handle],
       base: Type(span: e.span, kind: tkNamed, name: "?"))

proc synthFinish(tc: var TypeChecker, e: Expr): Type =
  ## `finish <handle>, <kind>` (spec §7.4). The kind is REDUNDANT — the
  ## handle's type already decides which registry table is touched — so the
  ## whole job here is verifying that the redundancy holds. A second source of
  ## truth that is checked is a reader aid; one that is trusted is a bug
  ## waiting.
  ##
  ## The kind having been DECLARED at all is not asked here: that rule is
  ## whole-program (kinds are an open set, §7.4) and runs in
  ## typecheck_resources before any module body is checked, so by this point
  ## an undeclared kind has already been TK-RS01.
  # The RAW synthesized type, never `resolve`d: resolving follows a named type
  # to its body, and every kind's handle is the same empty record — so a
  # resolved `UdpHandle` and a resolved `FileHandle` are indistinguishable,
  # which is precisely the distinction being checked. The names are the whole
  # answer here (that is what `distinctNames` makes them mean).
  let ht = tc.synthesize(e.finishHandle)
  let want = resourceHandleName(e.finishKind)
  # Unknown is gradual typing's "no claim made", not a mismatch — the same
  # latitude every other check in this file gives it.
  if ht != nil and ht.kind == tkNamed and ht.name notin [want, "Unknown"]:
    fail(dcRsWrongKind,
         "'" & writtenName(e.finishHandle) & "' is a " & ht.name &
         ", but this finishes it into the '" & e.finishKind &
         "' registry, whose handles are " & want,
         e.span)
  unitType(e.span)

proc synthCritical(tc: var TypeChecker, e: Expr): Type =
  ## `critical:` — the body is checked where it is written. It is a statement,
  ## so its value is unit; its EFFECTS still propagate to the enclosing fn.
  ## TK-EF11 (no I/O/block/alloc inside a critical section) is checked in the
  ## semantic pass, where resolved call edges and Demands are available.
  if e.criticalBody != nil:
    discard tc.synthesize(e.criticalBody)
  unitType(e.span)

proc synthDefer(tc: var TypeChecker, e: Expr): Type =
  ## `defer:` (spec §7.4) — the body is checked exactly as if it sat where the
  ## block is written; only WHEN it runs moves, not what it means. The
  ## statement itself is unit: a defer block's value is never observable,
  ## because nothing is left in scope to observe it by the time it runs.
  ##
  ## Its transitions are checked where it RUNS (A204): here it is checked for
  ## types with transitions quiet and the variant sets left as they were,
  ## and `replayDefers` checks it again at the end of its block, a `return`
  ## or a `break`/`continue`, against the sets there.
  if e.deferBody != nil:
    let before = tc.varVariants
    inc tc.quietTransitions
    discard tc.synthesize(e.deferBody)
    dec tc.quietTransitions
    tc.varVariants = before
    if tc.deferFrames.len > 0: tc.deferFrames[^1].add e.deferBody
  unitType(e.span)

proc replayDefers(tc: var TypeChecker, downTo: int) =
  ## The `defer:` bodies of every open block above `downTo`, innermost first,
  ## against the variant sets here; only those the sets matter to.
  var i = tc.deferFrames.high
  while i >= downTo:
    let frame = tc.deferFrames[i]
    for j in countdown(frame.high, 0):
      if tc.usesTracked(frame[j]) or tc.asksForState(frame[j]):
        discard tc.synthesize(frame[j])
    dec i

proc errEnumsOwning(tc: TypeChecker, variant: string): seq[string] =
  ## Which of the current fn's declared error enums have this variant.
  for en in tc.currentErrTypes:
    if tc.typeDecls.hasKey(en) and tc.typeDecls[en].kind == tkSum:
      for v in tc.typeDecls[en].variants:
        if v.name == variant: result.add(en)

proc resolveBareErr(tc: var TypeChecker, e, rv: Expr) =
  ## `err V` — resolve the shorthand for codegen: err V → err Enum.V.
  if tc.currentErrTypes.len == 0:
    fail("Type Error: 'err " & rv.name & "' needs a declared error type" &
         " — add [error: <Enum>] to '" & tc.currentFn & "'", e.span)
  let owners = tc.errEnumsOwning(rv.name)
  if owners.len == 0:
    fail("Type Error: '" & rv.name & "' is not a variant of " &
         tc.currentErrTypes.join(" | "), e.span)
  if owners.len > 1:
    fail("Type Error: '" & rv.name & "' is ambiguous (" & owners.join(", ") &
         ") — qualify it: " & owners[0] & "." & rv.name, e.span)
  e.raiseVal = grafted(Expr(span: rv.span, kind: exkField,
                    receiver: Expr(span: rv.span, kind: exkVar, name: owners[0]),
                    fieldName: rv.name))

proc isQualifiedErr(tc: TypeChecker, rv: Expr): bool =
  ## Is this `err Enum.Variant`?
  rv != nil and rv.kind == exkField and rv.receiver != nil and
    rv.receiver.kind == exkVar and tc.typeDecls.hasKey(rv.receiver.name) and
    tc.typeDecls[rv.receiver.name].kind == tkSum

proc checkQualifiedErr(tc: var TypeChecker, e, rv: Expr) =
  ## `err Enum.V` — the enum must be declared and V must be one of its variants.
  let en = rv.receiver.name
  if tc.currentErrTypes.len > 0 and en notin tc.currentErrTypes:
    fail("Type Error: '" & tc.currentFn & "' raises " & en &
         " but declares [error: " & tc.currentErrTypes.join(" | ") & "]", e.span)
  for v in tc.typeDecls[en].variants:
    if v.name == rv.fieldName: return
  fail("Type Error: '" & rv.fieldName & "' is not a variant of " & en, e.span)

proc synthLatestIs(tc: var TypeChecker, e: Expr): Type =
  ## `Registry.latest is Event` (spec Part 10's query): a bool. The receiver
  ## must name a registry and the event one of its variants, so a typo is a
  ## compile error here rather than a backend's unknown identifier.
  tc.asVariantTest(e)
  if e.kind == exkIs: return tc.synthIs(e)
  let r = e.latestReg
  let reg = semLayer.registryNames.getOrDefault(r.refName)
  var known = false
  if reg != nil:
    for v in reg.variants:
      if v.name == e.latestEvent: known = true
  if not known:
    fail(dcRgUnknownEvent,
         "registry '" & r.refName & "' declares no event '" & e.latestEvent &
         "' — `latest is` may only name variants the registry declares",
         e.span)
  tc.namedType("bool", e.span)

proc synthRaise(tc: var TypeChecker, e: Expr): Type =
  ## `err X` — an error value of the current fn's fallible result type.
  ## X is a variant of a declared [error: E] enum (qualified E.V or bare V),
  ## or a dynamic re-raise of an existing code (err resp.err).
  if tc.currentRet == nil or not isWrapper(tc.currentRet):
    fail("Type Error: 'err' raises into a fallible result, so '" &
         tc.currentFn & "' must declare a !T return type", e.span)
  # A fn that raises must NAME what it can raise. The list is what both sides
  # are validated against: without it a raise site is still checked (the
  # variant must exist on the enum it names), but the CONSUMER's `match r.err`
  # is not checked at all — an arm naming nothing reached the host compiler as
  # `of Wibble:`. Ruled 2026-09-12: require the bracket whenever the body
  # raises, re-raises included, since a caller still needs to know what can
  # come out.
  if tc.currentErrTypes.len == 0:
    fail(dcTyErrNeedsList,
         "'" & tc.currentFn & "' raises but declares no error " &
         "list — add [error: <Enum>] to its effect bracket, naming every " &
         "enum it can return. Without it a caller's `match r.err` cannot be " &
         "checked", e.span)
  let rv = e.raiseVal
  if rv != nil and rv.kind == exkVar: tc.resolveBareErr(e, rv)
  elif tc.isQualifiedErr(rv): tc.checkQualifiedErr(e, rv)
  else:
    discard tc.synthesize(rv)  # dynamic re-raise
    if rv != nil and rv.kind == exkField and rv.fieldName == "err" and
       rv.receiver != nil and rv.receiver.kind == exkVar:
      tc.failIfErrorsUndeclared(tc.varErrTypes.getOrDefault(rv.receiver.name),
                                e.span)
  # `err X` BUILDS the error case of the fn's !T — errors are values in Tuck,
  # not exceptions, so this yields that result type and `return err X` is an
  # ordinary checked return. It used to yield unit, which type-checked only
  # because `unit` matched everything; with that hatch gone, a raise in tail
  # position has to carry the fn's real return type or it cannot satisfy it.
  tc.currentRet

proc failIfBadSelectArm(arm: SelectArm) =
  ## TK-AC10..12: an `on select` arm — an actor's or a task's — is a row in a
  ## table of what is waited on: one line or one call (which may sit on the
  ## next line), void, and nothing that ends or leaves anything. A task that
  ## wants a value out of a race sets a local in the arm and returns it AFTER
  ## the select.
  if arm.source == "shutdown":
    fail(dcAcShutdown, "there is no `shutdown` arm: an actor lives as long " &
         "as the program", arm.span)
  if arm.body != nil and arm.body.kind == exkBlock and arm.body.stmts.len > 1:
    fail(dcAcArmShape, "the arm '" & arm.source & "' has " &
         $arm.body.stmts.len & " statements; an arm is one line or one call. " &
         "Fix: move them into a member fn and call it", arm.span)
  if arm.body != nil:
    for n in arm.body.nodes:
      if n.kind == exkReturn:
        fail(dcAcArmReturn, "the arm '" & arm.source & "' returns; an arm is " &
             "void and ends nothing", n.span)

proc failIfSendToMember(actorDecl: Decl, handler: string) =
  ## TK-AC05: a `send` names a message, and a `fn` in an actor is a member
  ## its own code calls, not a message it receives (A24).
  for h in actorDecl.handlers:
    if h != nil and h.kind == dkFn and h.name == handler and not h.isOnHandler:
      fail(dcAcSendToMember, "'" & handler & "' is a member fn of actor '" &
           actorDecl.name & "', not a message it receives. Fix: send to an " &
           "`on` handler that calls it", h.span)

proc sendHandlerParams(tc: TypeChecker, actorDecl: Decl, handler: string,
                       found: var bool): seq[Param] =
  ## The params a handler expects. It is an `on <name>` block OR an `on select`
  ## message arm (spec §9.3).
  if handler == "shutdown":
    fail(dcAcShutdown, "'" & actorDecl.name & "' cannot be sent `shutdown`: " &
         "an actor has no shutdown, it lives as long as the program",
         actorDecl.span)
  failIfSendToMember(actorDecl, handler)
  found = actorDecl.findHandlerParams(handler, result)

proc sendPayloadFields(tc: var TypeChecker, e: Expr): seq[FieldInit] =
  ## The payload's fields, typed. A send payload must be a struct literal.
  if e.sendPayload == nil: return
  if e.sendPayload.kind != exkStruct:
    fail("Type Error: send payload must be a struct literal {name: value}",
         e.sendPayload.span)
  discard tc.synthesize(e.sendPayload)
  e.sendPayload.fields

proc checkSendField(tc: var TypeChecker, e: Expr, p: Param,
                    given: seq[FieldInit]) =
  ## One handler param must be supplied by the payload, at a matching type.
  for f in given:
    if f.name != p.name: continue
    var ft: Type
    tc.withExpected(p.typ): ft = tc.synthesize(f.value)
    if p.typ != nil and not tc.compatible(ft, p.typ):
      fail("Type Error: send field '" & p.name & "' expects " &
           typeName(p.typ) & " but got " & typeName(ft), f.value.span)
    return
  fail("Type Error: send to '" & e.sendActor & "." & e.sendHandler &
       "' is missing field '" & p.name & "'", e.span)

proc synthSend(tc: var TypeChecker, e: Expr): Type =
  ## `ActorType send handler {payload}` — the actor must be declared, the
  ## handler must be one of its `on` handlers, and the payload must match the
  ## handler's params. A send is a statement: it yields unit.
  let actorDecl = tc.module.findDecl(dkActor, e.sendActor)
  if actorDecl == nil:
    fail("Type Error: 'send' target '" & e.sendActor &
         "' is not a declared actor", e.span)
  var found = false
  let handlerParams = tc.sendHandlerParams(actorDecl, e.sendHandler, found)
  if not found:
    fail("Type Error: actor '" & e.sendActor & "' has no handler '" &
         e.sendHandler & "'", e.span)
  let given = tc.sendPayloadFields(e)
  for p in handlerParams: tc.checkSendField(e, p, given)
  unitType(e.span)

proc failIfUnlowerableArm(arm: SelectArm) =
  ## A task select arm the backends cannot lower must be REFUSED here, not
  ## discovered at emission time.
  ##
  ## codegen lowered exactly one shape — a `read` arm raced against a
  ## `timeout` arm — and sent everything else to a bare `discard`, dropping
  ## the whole handler body with no error, no warning, and no PENDING entry.
  ## A program that looks correct, compiles clean and does nothing at the
  ## deadline is the worst outcome available; refusing to compile it is
  ## strictly better than silently emitting a no-op.
  ##
  ## The case is exhaustive on purpose: a new source kind cannot be added
  ## without deciding, right here, whether it can be lowered yet.
  case arm.sourceKind
  of sskRead, sskTimeout: discard        # the lowered shape
  of sskTimeoutTyped:
    fail("Type Error: a typed timeout source (`" & arm.source & "`) is " &
         "parsed but not yet lowered — use `timeout <ms>` for now. Its body " &
         "would otherwise be silently dropped", arm.span)
  of sskOther:
    fail("Type Error: unsupported `on select` source '" & arm.source &
         "' — a task select takes `read <fd>` and `timeout <ms>` arms. Its " &
         "body would otherwise be silently dropped", arm.span)

proc synthSelect(tc: var TypeChecker, e: Expr): Type =
  ## task `on select` (spec §9.3): each arm waits on a source (read fd /
  ## timeout ms) then runs its body. Type the args (fd/ms are ints) and the
  ## bodies; the select's value is a branch outcome — leave it unknown, the
  ## bodies carry the returns.
  for arm in e.selArms:
    failIfBadSelectArm(arm)
    failIfUnlowerableArm(arm)
    if arm.arg != nil: discard tc.synthesize(arm.arg)
    discard tc.synthesize(arm.body)
  branchOutcomeType(e.span)

proc moduleImportNames(m: Module): seq[string] =
  for d in m.decls:
    if d != nil and d.kind == dkImport and not d.typeOnly: result.add d.name

proc asQualifiedValue(tc: var TypeChecker, e: Expr, key: string): Type =
  ## `mod::Size` or `mod::seven`, written bare: a const of that module, or a
  ## call of its nullary fn (spec 2.3, a bare name IS a call). nil for
  ## anything else, which the reference reading below then judges.
  ##
  ## The call is made REAL here: the node becomes an `exkCall` of the
  ## qualified fn, so every later pass and backend meets an ordinary call
  ## rather than learning that a qualified name may stand for one.
  let target = knownModule(e.modulePath[0])
  let c = semLayer.constsByModule.getOrDefault(target).getOrDefault(e.qualName)
  if c != nil and e.modulePath[0] in moduleImportNames(tc.module):
    resolveTo(semLayer, e, c)
    return tc.typeOfConst(c)
  if tc.fnSigs.hasKey(key) and tc.sigOf(key).params.len == 0:
    let callee = Expr(span: e.span, kind: exkQualified, modulePath: e.modulePath,
                      qualModule: e.qualModule, qualName: e.qualName,
                      id: newNodeId())
    let id = e.id
    e[] = Expr(span: e.span, kind: exkCall, callee: callee, args: @[])[]
    e.id = id
    return tc.synthesize(e)
  nil

proc isActorMemberDecl(tc: TypeChecker, d: Decl, owners: seq[string]): bool =
  ## Is `d` a member fn of one of the actors `owners` names?
  for a in owners:
    let ad = tc.module.findDecl(dkActor, a)
    if ad == nil: continue
    for h in ad.handlers:
      if h == d: return true
  false

proc failIfMemberRef(tc: TypeChecker, e: Expr, key: string) =
  ## `:bump` naming an actor's member fn is refused. A member runs on its
  ## actor's `self`, so a reference to it is a BOUND method, which no backend
  ## builds: outside the actor it checked clean and named nothing (and would
  ## have touched the actor's state from main's thread); inside it, every
  ## backend still emitted a bare `bump` it could not resolve (audit
  ## c_member/b). A program is Tuck on every backend or none.
  if e.modulePath.len != 0 or key notin tc.actorMemberOwner: return
  let owners = tc.actorMemberOwner[key]
  # A free fn of the same name is what a bare reference means. Actor members
  # are collected beside top-level fns, so "top level" is asked of the decl.
  let d = tc.topLevelFnDecl.getOrDefault(key)
  if d != nil and not tc.isActorMemberDecl(d, owners): return
  fail(dcTyUndeclared, "'" & key & "' is a member of actor '" & owners[0] &
       "', and a reference to an actor's member is not supported (it would " &
       "need the actor's state). Fix: call it inside the actor, or declare " &
       "the fn at top level", e.span)

proc synthQualified(tc: var TypeChecker, e: Expr): Type =
  ## `:name` is a FUNCTION REFERENCE (`{add: :plus}`, `waitUntil {pred:
  ## :ready}`). Resolving it to a real tkFunc keeps the signature — params and
  ## result — instead of erasing it to Unknown, so a backend can emit a typed
  ## callable rather than an opaque pointer.
  ##
  ## `:mod::name` resolves the same way, through the `mod::name` key the
  ## imported signatures are already filed under. It used to fall to Unknown,
  ## and gradual typing then hid the miss: Unknown satisfies every parameter,
  ## so the call checked clean and Nim and Odin emitted a bare name that
  ## happened to work. D did not — it decides "reference, not call" from the
  ## checker's type, saw no tkFunc, and emitted `mod.fn` where `&mod.fn` was
  ## meant, which D reads as a no-argument call.
  let key =
    if e.modulePath.len != 0: e.modulePath[0] & "::" & e.qualName
    else: e.qualName
  # A bare `mod::name` (no `:`) is a value like any bare name.
  if not e.isFnRef and e.modulePath.len != 0:
    let asValue = tc.asQualifiedValue(e, key)
    if asValue != nil: return asValue
  if not tc.fnSigs.hasKey(key):
    fail(dcTyUndeclared, "'" & key & "' is not a declared function" &
         spellingHint(e.qualName), e.span)
  tc.failIfMemberRef(e, key)
  let sig = tc.sigOf(key)
  failIfAsksForState(key, sig.params, "a fn value", e.span)
  var ps: seq[Type]
  var names: seq[string]
  for p in sig.params:
    ps.add(p.typ)
    names.add(p.name)
  Type(span: e.span, kind: tkFunc, params: ps, paramNames: names, result: sig.ret,
       funcEffects: sig.effects)

proc synthesizeKind(tc: var TypeChecker, e: Expr): Type =
  ## The checker's expression dispatch: one `synth*` per ExprKind, no `else`,
  ## so a new kind fails to compile here until it is typed. Kinds only
  ## lowering builds are typed defensively rather than crashing.
  case e.kind
  of exkLit: tc.synthLit(e)
  of exkVar: tc.synthVar(e)
  of exkField: tc.synthFieldAccess(e)
  of exkStruct: tc.synthStruct(e)
  of exkList: tc.synthList(e)
  of exkFill: tc.synthFill(e)
  of exkBracket: tc.synthBracket(e)
  of exkBracketAssign: tc.synthBracketAssign(e)
  of exkCall: tc.synthCall(e)
  of exkCombinator: tc.synthCombinator(e)
  of exkBinary: tc.synthBinary(e)
  of exkUnary: tc.synthUnary(e)
  of exkCast: tc.synthCast(e)
  of exkBlock: tc.synthBlock(e)
  of exkIf: tc.synthIf(e)
  of exkMatch: tc.synthMatch(e)
  of exkFor: tc.synthFor(e)
  of exkWhile: tc.synthWhile(e)
  of exkBreak: tc.synthLoopExit(e, "break")
  of exkContinue: tc.synthLoopExit(e, "continue")
  of exkAssign: tc.synthAssign(e)
  of exkReturn: tc.synthReturn(e)
  of exkRaise: tc.synthRaise(e)
  of exkDiscard: tc.synthDiscard(e)
  of exkTripleDot:
    e.stubFn = tc.currentFn
    e.stubPlan = tc.planFor(nil)
    pendingType(e.span)
  of exkEnter: Type(span: e.span, kind: tkNamed, name: "unit")
  of exkStateIs: tc.synthStateIs(e)
  of exkIs: tc.synthIs(e)
  of exkHandover: Type(span: e.span, kind: tkNamed, name: "unit")
  of exkShareRef: Type(span: e.span, kind: tkNamed, name: e.shareType)
  of exkRestart: unitType(e.span)   # lowered before checking; a stray one is a no-op
  of exkChain: tc.synthChain(e)
  of exkSend: tc.synthSend(e)
  of exkSelect: tc.synthSelect(e)
  of exkCritical: tc.synthCritical(e)
  of exkDefer: tc.synthDefer(e)
  of exkAcquire: tc.synthAcquire(e)
  of exkFinish: tc.synthFinish(e)
  of exkHandleOpen:
    discard tc.synthesize(e.openHandle)
    Type(span: e.span, kind: tkNamed, name: "bool")
  of exkQualified, exkImport: tc.synthQualified(e)
  of exkOrdinal:
    # Built by lowering, after checking, so a checked tree never holds one.
    # Typed anyway, so the dispatch stays exhaustive and a stray one is an
    # int rather than a crash.
    discard tc.synthesize(e.ordinalOf)
    tc.namedType("int", e.span)
  of exkValidate:
    # Built by lowering, like exkOrdinal. A statement: it produces nothing.
    discard tc.synthesize(e.validated)
    tc.namedType("void", e.span)
  of exkIfaceCall:
    # Built by lowering, like exkOrdinal, and it keeps the id — so the type
    # of the interface call it replaced.
    discard tc.synthesize(e.dispatchRecv)
    semLayer.typeFor(e)
  of exkIfaceIs, exkIfacePayload:
    # Built by lowering from a `| Flac f ->` arm, typed as it is built.
    discard tc.synthesize(e.tagSubject)
    semLayer.typeFor(e)
  of exkLatestIs: tc.synthLatestIs(e)
  of exkResConn: unitType(e.span)     # made after the check (lowering_connections)
  of exkAbsent:
    if e.optInner == nil: tc.synthNone(e)   # written `none`
    else: semLayer.typeFor(e)                # built by lowering_optional
  of exkWrapOk:
    # Built by lowering_optional, typed `?T` as it is built.
    discard tc.synthesize(e.optValue)
    semLayer.typeFor(e)
  of exkPoolOp:
    # Stamped by the checker (asPoolOp) in place of `Pool.op {...}`; its
    # type was recorded when it was built.
    semLayer.typeFor(e)
  of exkSlabOp, exkArenaReset, exkSlabCell:
    # Stamped by the checker (asSlabOp), or built by lowering_slab from a
    # field read through a reference; typed as it is built.
    semLayer.typeFor(e)
  of exkAppend:
    # Built after the checker (ownership_nodes), from an assignment already
    # checked: a statement, typed as one.
    tc.namedType("void", e.span)
  of exkCopy:
    # Built after the checker (ownership_nodes): a copy is its value's type.
    semLayer.typeFor(e.copied)
  of exkEmpty: e.emptyType    # built by cond_statements
  of exkProbe:
    let t = tc.synthesize(e.probeValue)
    if e.probeKind == prAssert and not (t.kind == tkNamed and t.name == "bool"):
      fail("Type Error: `" & e.probeText & "`, asked for by --assert, is " &
           typeName(t) & ", not a bool", e.span)
    tc.namedType("void", e.span)
  of exkDrop, exkReset:
    # Built after the checker (ownership_nodes, _write): a statement.
    tc.namedType("void", e.span)
  of exkBufferRef:
    # A buffer is its `Array[N, T]`: indexing reads and writes its elements.
    let b = semLayer.bufferNames.getOrDefault(e.refName)
    if b != nil and b.bufType != nil: b.bufType else: tc.namedType(e.refName, e.span)
  of exkActorRef, exkRegisterRef, exkRegistryRef, exkPoolRef, exkSlabRef, exkArenaRef, exkMixinRef:
    # A reference to a declaration, not a value — same shape as a bare sum
    # variant (synthBareVariant), named after the declaration itself. Field
    # access on one of these (synthFieldAccess) special-cases the receiver's
    # KIND directly and never reaches this generically; this arm exists so
    # the dispatch stays exhaustive and a stray direct synthesize (there
    # should be none) gets a real type instead of a crash or Unknown.
    tc.namedType(e.refName, e.span)

# A bracket's meaning comes from its RECEIVER, which only the checker knows:
# a declared type name is a type application (`Array[128, u8]`), anything
# else is indexing (`xs[i]`). The parser deliberately does not guess.

proc typeAppFromBracket(tc: var TypeChecker, e: Expr, name: string): Type =
  ## `Name[a, b]` for a declared type: a type application, with its arity
  ## checked against the declaration's generic params.
  # `Name[a, b]` where Name is declared — the type-application form. Argument
  # arity is checked against the decl's generic params when it has any;
  # value arguments (`Array[128, u8]`) carry sizes and are not resolved here.
  # Arena/alloc semantics stay unimplemented (ROADMAP §7.3) — this only gives
  # the expression a type instead of misreading it as indexing.
  if tc.typeGenerics.hasKey(name):
    let arity = tc.typeGenerics[name].len
    if arity != e.brArgs.len:
      fail("Type Error: '" & name & "' takes " & $arity &
           " type argument(s), got " & $e.brArgs.len, e.span)
  var args: seq[Type]
  for a in e.brArgs:
    args.add(if a.kind == exkVar: tc.namedType(a.name, a.span)
             else: tc.synthesize(a))
  Type(span: e.span, kind: tkApp,
       base: tc.namedType(name, e.span), args: args)

proc seqElem(recvT: Type): Type =
  ## The element type of an INDEXABLE built-in container — `Seq[T]` or
  ## `Array[N, T]` — or nil when the receiver is neither. Bracket indexing
  ## on one is SUGAR, not a std call the user spelled out, so its type comes
  ## straight off the receiver — never from a declared signature that may or
  ## may not be in scope. `Array` carries its length first, so its element
  ## is the SECOND argument; matching only the one-argument `Seq` shape is
  ## what made `a[i]` on an Array "not indexable" (#72).
  if recvT == nil or recvT.kind != tkApp or recvT.base == nil or
     recvT.base.kind != tkNamed: return nil
  if recvT.base.name == "Seq" and recvT.args.len == 1: return recvT.args[0]
  if recvT.base.name == "Array" and recvT.args.len == 2: return recvT.args[1]
  nil

proc indexCallee(tc: var TypeChecker, recvT: Type, fnName: string,
                 sp: Span): Expr =
  ## The runtime intrinsic an index or index-assignment calls: `tuckAt`/
  ## `tuckSetAt` for a Seq, the fixed-array versions for an `Array[N, T]`.
  # A Seq index lowers to a RESERVED RUNTIME INTRINSIC, not to a call into
  # std/seq. `tuckAt`/`tuckSetAt` are always linked (tuck_rt is imported by
  # every emitted file, unconditionally), so the sugar works whether or not
  # the source wrote `import seq` — which it never had to, the brackets
  # being grammar rather than a library call. The `tuck` prefix is the same
  # reserved-name convention tuckConcat/tuckSat/tuckSeqBounds already use,
  # so a user's own `fn at` can never collide with it; that collision is
  # the reason this used to be spelled as a qualified `seq::at` instead,
  # and qualifying is what made the sugar depend on an import it never
  # declared — typechecking clean, then emitting a `seq_at` that exists
  # nowhere.
  # A fixed `Array[N, T]` has intrinsics of its own: its length is part of
  # its type, and a write must reach the caller's array, not a copy of it
  # (Odin passes `[N]T` by value, so its setter takes a pointer). All three
  # runtimes carried them; nothing selected them until #72.
  if isFixedArray(recvT):
    return Expr(span: sp, kind: exkVar,
                name: if fnName == "at": "tuckArrayAt" else: "tuckArraySetAt")
  if seqElem(recvT) != nil:
    return Expr(span: sp, kind: exkVar,
                name: if fnName == "at": "tuckAt" else: "tuckSetAt")
  if fnName notin tc.fnSigs:
    let tn = if recvT == nil: "unknown" else: typeName(recvT)
    fail("Type Error: type '" & tn & "' is not indexable — define '" &
         fnName & "' for it", sp)
  Expr(span: sp, kind: exkVar, name: fnName)

proc resolveIndex(tc: var TypeChecker, br: Expr, value: Expr,
                  recvT: Type, sp: Span): Expr =
  ## Indexing a VALUE: `at` when value is nil, `setAt` when it is not. The
  ## resolved call is stamped as a side node (the house idiom — see exkField's
  ## callNode) so the source node survives; codegen emits the stamped call.
  if br.brArgs.len != 1:
    fail("Type Error: indexing takes exactly one index, got " &
         $br.brArgs.len, sp)
  let idx = br.brArgs[0]
  # The index is an int whatever the element or the place around it wants: the
  # expected type of `{a: m[0]} near` is f32, and the 0 must not adopt it.
  var idxT: Type
  tc.withExpected(tc.namedType("int", sp)): idxT = tc.synthesize(idx)
  if not isFlexible(idxT) and not (idxT.kind == tkNamed and idxT.name == "int"):
    fail("Type Error: index must be int, got " & typeName(idxT), idx.span)
  var fields = @[("items", br.brReceiver), ("index", idx)]
  if value != nil:
    fields.add(("value", value))
  let callee = tc.indexCallee(recvT, if value == nil: "at" else: "setAt", sp)
  Expr(span: sp, kind: exkCall, callee: callee,
       args: @[Expr(span: sp, kind: exkStruct, fields: fields)])

proc synthBracket(tc: var TypeChecker, e: Expr): Type =
  ## `x[...]`: a type application when `x` names a declared type, else an
  ## index — stamped with its resolved intrinsic call and typed off the
  ## receiver's element type.
  if e.brReceiver != nil and e.brReceiver.kind == exkVar and
     tc.typeDecls.hasKey(e.brReceiver.name):
    return tc.typeAppFromBracket(e, e.brReceiver.name)
  let recvT = tc.synthesize(e.brReceiver)
  let ic = tc.resolveIndex(e, nil, recvT, e.span)
  setCall(semLayer, e, ic)
  # A Seq index is typed off the RECEIVER, not by synthesizing the stamped
  # call: `tuckAt` is an intrinsic with no declared signature to look up, and
  # routing it through fnSigs is what used to leave `xs[i]` as `missing type`
  # whenever std/seq wasn't imported.
  let elem = seqElem(recvT)
  if elem != nil: return elem
  tc.synthesize(ic)

proc failIfMutatingIndexTarget(tc: var TypeChecker, e: Expr) =
  ## `xs[i] = v` writes THROUGH `xs`, so it is bound by the same rules as
  ## `..` (spec §7.1, §2.3): never through a parameter, which is a value the
  ## caller owns, and not through a `let`.
  ##
  ## failIfMutatingLet guards only the chain form, so this path used to slip
  ## past both: `items[0] = 0` on a param typechecked clean and then failed
  ## in the Nim backend with an error about generated code the author never
  ## wrote. Found while auditing stage boundaries for the D backend.
  let br = e.brTarget
  if br == nil or br.brReceiver == nil: return
  let base = mutationRoot(br.brReceiver)
  if base == nil or base.kind != exkVar: return
  let (found, b) = tc.lookup(base.name)
  if not found: return
  let whole = base.id == br.brReceiver.id
  if b.isParam:
    fail(dcTyParamMutation,
         "cannot assign into " &
         (if whole: "parameter '" & base.name & "'"
          else: "a field of parameter '" & base.name & "'") &
         " — a parameter is a value the caller owns, not a var. " &
         "Fix: copy it first (`var s = " & base.name & "`), assign into the " &
         "copy, and return it", e.span)
  if not b.isVar:
    fail(dcTyImmutable,
         "cannot assign into " &
         (if whole: "'" & base.name & "'"
          else: "a field of '" & base.name & "'") &
         " — it was declared with 'let'; use 'var'", e.span)

proc synthBracketAssign(tc: var TypeChecker, e: Expr): Type =
  ## `x[i] = v`: refuses a type application or an immutable target, stamps the
  ## resolved setter call, checks `v` against the element type, and is `void`.
  let br = e.brTarget
  if br.brReceiver != nil and br.brReceiver.kind == exkVar and
     tc.typeDecls.hasKey(br.brReceiver.name):
    fail("Type Error: cannot assign into the type application '" &
         br.brReceiver.name & "[...]'", e.span)
  tc.failIfMutatingIndexTarget(e)
  let recvT = tc.synthesize(br.brReceiver)
  tc.checkGuardedWrite(br.brReceiver)
  tc.checkIdentityWrite(br.brReceiver)
  failIfTargetIsCall(br, e.span)
  let ac = tc.resolveIndex(br, e.brValue, recvT, e.span)
  setCall(semLayer, e, ac)
  # Same as synthBracket: a Seq write is checked against the element type
  # off the receiver and yields void, with no signature lookup.
  let elem = seqElem(recvT)
  if elem != nil:
    tc.check(e.brValue, elem, "assigning into " & typeName(recvT))
    return Type(span: e.span, kind: tkNamed, name: "void")
  tc.synthesize(ac)

proc synthesize(tc: var TypeChecker, e: Expr): Type =
  ## Synthesis mode: the type of `e`, recorded in the semantic layer (with any
  ## `<uninit>` marker stripped from the stored copy) and returned.
  if e == nil: return afterErrorType(Span())
  result = tc.synthesizeKind(e)
  # Two different consumers, two different answers. The RETURNED type keeps
  # the `<uninit>` marker, because that is how it rides with the value —
  # synthStruct types a literal from its fields' synthesized types, so a
  # partial record stored inside another carries its holes along and cannot
  # be laundered. What is STORED for codegen has the marker stripped: the
  # backends must see the field's real type, and the emitted record is
  # unchanged by this feature.
  setType(semLayer, e, unwrapUninit(result))
  tc.checkStatedArgs(e)

# Signature collection (the pre-pass that fills fnSigs/typeDecls/objDecls
# before any body is checked) now lives in typecheck_collect.nim, imported
# above.











# Pure functions are total: only [io]-marked functions (I/O, unknown input)
# may declare fallible !T returns. The pure core provably cannot fail.

proc bindParam(tc: var TypeChecker, p: Param, gsub: Table[string, Type]) =
  ## Bind one parameter, and note its variant set if its type is tracked.
  ##
  ## THE `self` EXCEPTION (spec §5.1). An object member declares its receiver
  ## explicitly (`fn louder({self: Self})`), so by the time we get here it
  ## looks like any other parameter — but checkObjectDecl has already bound a
  ## mutable `self` in the enclosing scope, and re-binding it immutable here
  ## would shadow that and break `self ..volume {11}`, which the spec shows
  ## as valid.
  ##
  ## So: a param that shadows an already-mutable binding of the same name
  ## inherits its mutability. Outside an object member nothing has bound
  ## `self`, so the lookup misses and the ordinary rule applies — a plain fn
  ## whose first param merely happens to be NAMED `self` gets no exemption,
  ## which is right, because it is still someone else's value.
  ##
  ## Otherwise a parameter is an IMMUTABLE binding of a value (spec §7.1).
  ## Bound `isVar: false, isParam: true` — the second flag is what lets
  ## failIfMutatingLet reject `..` here with the right message instead of the
  ## one about `let`.
  ##
  ## This used to bind them mutable, justified by "`set` functions
  ## legitimately use `..` on them". That justification outlived the feature:
  ## `set`/`pred` prefixes were dropped (spec §3.6, never implemented), while
  ## the mutable binding stayed and made codegen emit `var T` for every record
  ## param — which in Nim is a BY-REFERENCE pass, so a callee could silently
  ## write through to the caller's record. The Odin backend never did this and
  ## rejected the same program outright, which is how the divergence surfaced.
  let (shadowsMutable, outer) = tc.lookup(p.name)
  let inheritsMutable = shadowsMutable and outer.isVar and not outer.isParam
  if inheritsMutable:
    tc.bindName(p.name, substType(p.typ, gsub), true)
  else:
    tc.bindName(p.name, substType(p.typ, gsub), false, isParam = true)
  # spec 4.4b: a param of a tracked type enters at the FULL variant set —
  # transitions on it need `match` narrowing first — or in the states its
  # signature names (ruling S3).
  let tn = tc.transType(p.typ)
  if tn != "": tc.varVariants[p.name] = tc.startingStates(p)

proc bindInput(tc: var TypeChecker, params: seq[Param],
               gsub: Table[string, Type]) =
  ## `input` — the whole incoming payload as one struct (reserved keyword).
  if params.len == 0: return
  var inputFields: seq[FieldDef]
  for p in params:
    inputFields.add(FieldDef(name: p.name, typ: substType(p.typ, gsub),
                             span: p.span))
  tc.bindName("input", Type(span: params[0].span, kind: tkRecord,
                            fields: inputFields), false)

proc tailIsImplicitReturn(tc: TypeChecker, body: Expr, bodyT, ret: Type): bool =
  ## Does the value flowing off the end of `body` have to match `ret`?
  ##
  ## Only for a block whose last statement is an expression: an explicit
  ## return or raise has already been checked, a unit/void tail means the
  ## fn ends without producing anything, and an Unknown tail is sketch code
  ## the checker cannot judge. Branch agreement (if/match) has already
  ## unified branch types into bodyT by this point.
  if ret == nil or body == nil: return false
  if body.kind != exkBlock or body.stmts.len == 0: return false
  if body.stmts[^1].kind in {exkReturn, exkRaise}: return false
  if isFlexible(bodyT): return false
  bodyT.kind != tkNamed or bodyT.name notin ["unit", "void"]

proc owesValue(ret: Type): bool =
  ## Must a fn declared `-> ret` give a value? Not `void`, nor `!void`.
  if ret == nil or isNoValue(ret): return false
  not (isWrapper(ret) and isNoValue(ret.args[0]))

proc stubTails(body: Expr, tails: var seq[Expr]): bool =
  ## Does every path through `body` leave it, or end in a `...`? Collects the
  ## blocks that end in one: that path is not written yet, not left out.
  if body == nil: return false
  if body.kind == exkBlock:
    if body.stmts.len == 0: return false
    if body.stmts[^1].kind == exkTripleDot:
      tails.add body
      return true
    return stubTails(body.stmts[^1], tails)
  case body.kind
  of exkIf:
    result = stubTails(body.thenBranch, tails)
    result = stubTails(body.elseBranch, tails) and result
  of exkMatch:
    result = body.arms.len > 0
    for arm in body.arms: result = stubTails(arm.body, tails) and result
  else: result = alwaysExits(body)

proc warnMadeUp(tc: TypeChecker, name: string, ret: Type, sp: Span) =
  ## Under `continue` the program runs on past a stub, and the value it runs
  ## on with is one nobody computed. Allowed, and said (ruled 2026-12-23).
  if tc.errPolicy != "continue" or not owesValue(ret) or isWrapper(ret): return
  if tc.planFor(ret) == ppRouteStop:
    warn(dcPoStubValue, "'" & name & "' is not written yet, and no " &
         "value can stand in for its " & typeName(ret) & ": the program stops " &
         "when it is reached, under `continue` too", sp.line, sp.col)
  else:
    warn(dcPoStubValue, "'" & name & "' is not written yet: under " &
         "`errors [policy: continue]` its caller gets a made-up " &
         typeName(ret) & " (zero or empty) and runs on with it", sp.line, sp.col)

proc closeStubTails(tc: var TypeChecker, name: string, body: Expr, ret: Type) =
  ## A `...` that ends a value fn. A `!T` gives `Error.NotImplemented` and a
  ## `?T` is absent, so what runs on is an answer the caller must look at; for
  ## any other type the value is made up, and the author is warned.
  var tails: seq[Expr]
  discard stubTails(body, tails)
  for b in tails:
    let sp = b.stmts[^1].span
    if isWrapper(ret):
      let v = if ret.args.len > 0 and ret.base.name == "?": nil
              else: Expr(id: newNodeId(), span: sp, kind: exkField, fieldName: PendingErrName,
                         receiver: Expr(id: newNodeId(), span: sp, kind: exkVar, name: "Error"))
      b.stmts.add Expr(id: newNodeId(), span: sp, kind: exkReturn, returnVal: v)
    else: tc.warnMadeUp(name, ret, sp)

proc valueStubTails(tc: TypeChecker, body: Expr, ret: Type): seq[Expr] =
  ## The blocks whose `...` stands where a plain value is owed.
  if owesValue(ret) and not isWrapper(ret): discard stubTails(body, result)

proc failIfEndGivesNothing(name: string, body: Expr, bodyT, ret: Type) =
  ## A fn that owes a value and can reach its end without one (#255, ruled
  ## 2026-12-23: Tuck has no default values, and the compiler sees which path
  ## was left out). It checked: a tail call that gives nothing was handed to
  ## the backends as `return printLine(x)`, and a path with no `return` gave a
  ## 0 nobody wrote. Every path returns, fails, ends in a value or in `exit`.
  if body == nil or not owesValue(ret) or alwaysExits(body): return
  let last = if body.kind == exkBlock and body.stmts.len > 0: body.stmts[^1] else: body
  var tails: seq[Expr]
  if stubTails(body, tails): return               # `...`: not written yet
  let tail = implicitTailValue(body)
  if tail != nil and not isNoValue(bodyT): return
  let why = if tail != nil and tail.kind in {exkCall, exkVar, exkField, exkQualified, exkIfaceCall}:
              "but its last statement gives no value. Fix: add a `return` after it"
            elif last.kind == exkIf and last.elseBranch == nil:
              "but gives nothing when this `if` is not taken. Fix: add an `else`, " &
              "or a `return` after it"
            elif last.kind == exkIf:
              "but this `if` gives none: an indented block has no value. Fix: write " &
              "the values inline (`if c: a else: b`), or `return` one on every path"
            else:
              "but can reach its end without a value. Fix: `return` one on every path"
  fail(dcTyTailNoValue, "'" & name & "' must give " & typeName(ret) & ", " & why, last.span)

proc checkFnBody(tc: var TypeChecker, name: string, params: seq[Param],
                 ret: Type, body: Expr, generics: seq[string] = @[]) =
  ## Check one callable body: bind its params, bind `input`, synthesize, and
  ## verify the value that flows off the end against the declared return.
  ##
  ## Everything mutated here is saved and restored around the body, so a
  ## nested check (an object member, an actor handler) cannot leak state into
  ## its enclosing one.
  tc.pushScope()
  # `T` inside a generic body is not unknown — it is ANY type, fixed per call
  # site. The body is checked once against that abstraction; each instantiation
  # is rechecked by the backend.
  var gsub = initTable[string, Type]()
  for g in generics: gsub[g] = typeParamNamed(Span(), g)
  let savedGenerics = tc.bodyGenerics
  tc.bodyGenerics = gsub

  let savedVariants = tc.varVariants
  let prevBody = tc.bodyBlock
  tc.varVariants = initTable[string, seq[string]]()

  for p in params: tc.bindParam(p, gsub)
  tc.bindInput(params, gsub)

  tc.currentRet = ret
  tc.currentFn = name
  tc.bodyBlock = body
  # A value body's tail `{x: 1}` under `-> P` is P's construction, as a
  # `return {x: 1}` is (Y12).
  let tailV = implicitTailValue(body)
  if tailV != nil and tailV.kind == exkStruct:
    body.stmts[^1] = tc.constructedAs(tailV, ret)
  # A tail `none`, by itself or in an arm, says no more than `return none` (#305).
  if tailV != nil and isWrapper(ret) and givesNone(tailV): injectTailReturn(body)
  tc.closeStubTails(name, body, ret)
  let bodyT = tc.synthesize(body)
  for b in tc.valueStubTails(body, ret): b.stmts[^1].stubPlan = tc.planFor(ret)
  tc.noteFallOff(body)
  # A value body's tail `match` is its return value (implicitTailValue).
  if ret != nil and not (ret.kind == tkNamed and ret.name == "void"):
    failIfBlockAsValue(implicitTailValue(body))

    failIfEndGivesNothing(name, body, bodyT, ret)

  if tc.tailIsImplicitReturn(body, bodyT, ret) and
     not tc.compatible(bodyT, ret):
    fail("Type Error: '" & name & "' flows " & typeName(bodyT) &
         " out of its body but declares " & typeName(ret), body.stmts[^1].span)

  tc.bodyBlock = prevBody
  tc.currentRet = nil
  tc.currentFn = ""
  tc.varVariants = savedVariants
  tc.bodyGenerics = savedGenerics
  tc.failIfUninspected()
  tc.popScope()

# --- Decision tables (spec 6.1) ---------------------------------------------
# The analysis lives in typecheck_decisions; only collecting the rows needs
# the checker, because each row's body has to be typed.

proc collectRows(tc: var TypeChecker, d: Decl): seq[DecisionRow] =
  ## Every row of the table, checked for width and typed.
  for s in d.fnBody.stmts:
    if s.kind != exkMatch or s.arms.len == 0: continue
    let pats = rowPatterns(s.arms[0].pattern)
    checkRowWidth(d, pats, s.span)
    # A literal in a column is a value of that column's input (audit T11:
    # `"a"` against an int input was accepted).
    for c, p in pats:
      if p == nil or p.kind != pkLit or c >= d.fnParams.len: continue
      let lt = tc.synthesize(patternLit(p))
      if not tc.compatible(lt, d.fnParams[c].typ):
        fail("Decision Error: '" & p.litValue & "' is not a value of " &
             typeName(d.fnParams[c].typ) & " (input '" & d.fnParams[c].name &
             "' of table '" & d.name & "')", p.span)
    result.add((pats, s.span))
    # Every row's result is the table's declared result (audit T11: a row
    # returning 5 from a table declared `-> Act` was accepted).
    let rt = tc.synthesize(s.arms[0].body)
    if d.fnReturnType != nil and not isFlexible(rt) and
       not tc.compatible(rt, d.fnReturnType):
      fail("Decision Error: a row of '" & d.name & "' yields " & typeName(rt) &
           " but the table declares " & typeName(d.fnReturnType),
           s.arms[0].body.span)

proc checkDecisionTable(tc: var TypeChecker, d: Decl) =
  ## spec 6.1: row width, unreachable rows, completeness.
  if d.fnBody == nil or d.fnBody.kind != exkBlock or d.fnBody.stmts.len == 0:
    fail("Decision Error: decision table '" & d.name & "' has no rows", d.span)
  checkDecisionRows(tc.module, d, tc.collectRows(d))

proc checkDecl(tc: var TypeChecker, d: Decl)

proc checkBoundNames(tc: TypeChecker, d: Decl) =
  ## A bound naming an interface is wrong at the declaration itself — no
  ## instantiation can redeem it, and the body (checked next, against the
  ## bound's contract) would otherwise fail first with a downstream artifact
  ## like "expression is not callable", masking the real mistake. Only the
  ## interface-vs-group confusion is judged here: whether a bound names a
  ## real group, and whether a concrete type satisfies it, both need the
  ## instantiation and stay where they are. Same message as the
  ## instantiation-time check; whichever fires first, the author reads one.
  for i, g in d.fnGenerics:
    if i >= d.fnGenericBounds.len: continue
    for bound in d.fnGenericBounds[i]:
      let n = groupNameOf(bound)
      if tc.groupDecls.hasKey(n): continue
      if tc.ifaceDecls.hasKey(n) and d.fnGenericBounds[i].len > 1:
        fail("Type Error: '" & g & "' is bounded by interface '" & n &
             "' and by something else; an interface bound stands alone " &
             "(`[" & g & ": " & n & "]`)", d.span)

proc checkFnDecl(tc: var TypeChecker, d: Decl) =
  ## A decision table is checked as a table; anything else as a fn body.
  let outer = tc.currentDecl
  tc.currentDecl = d
  defer: tc.currentDecl = outer
  if d.isDecision:
    tc.noteReturnBuilds(d)
    tc.checkDecisionTable(d)
    tc.checkStatedReturns(d)
    return
  if d.isPending:
    d.pendingPlan = if d.isMocked and tc.planForMock(d.fnReturnType): ppLog
                    elif d.isMocked: ppStop
                    else: tc.planFor(d.fnReturnType)
    if not d.isMocked: tc.warnMadeUp(d.name, d.fnReturnType, d.span)
  if d.closes != "": tc.fitCloser(d)
  checkFallibleNeedsIo(d.name, d.fnReturnType, d.fnEffects, d.span)
  tc.currentErrTypes = d.fnErrorTypes
  tc.currentBounds = initTable[string, seq[Type]]()
  for i, g in d.fnGenerics:
    if i < d.fnGenericBounds.len and d.fnGenericBounds[i].len > 0:
      tc.currentBounds[g] = d.fnGenericBounds[i]
  tc.checkBoundNames(d)
  tc.noteReturnBuilds(d)
  tc.checkFnBody(d.name, d.fnParams, d.fnReturnType, d.fnBody, d.fnGenerics)
  tc.checkStatedReturns(d)
  tc.currentBounds = initTable[string, seq[Type]]()
  tc.currentErrTypes = @[]

proc checkObjectDecl(tc: var TypeChecker, d: Decl) =
  ## Member fns see the object's fields, and the object itself as a mutable
  ## `self`.
  tc.pushScope()
  for f in d.objFields: tc.bindName(f.name, f.typ, true)
  tc.bindName("self", tc.namedType(d.name, d.span), true)
  let outerFields = tc.ownFields
  tc.ownFields = @[]
  for f in d.objFields: tc.ownFields.add f.name
  tc.withOwnerFields:
    for m in d.objMembers: tc.checkDecl(m)
  tc.ownFields = outerFields
  tc.popScope()

proc checkHandler(tc: var TypeChecker, h: Decl) =
  ## A handler may not declare a return type: an actor message is
  ## fire-and-forget (spec 9.1) and there is no reply channel — correlation
  ## tokens are designed, not implemented (TODO.md section 1). The type
  ## promised something nothing could deliver, and the value went into a local
  ## the emitter discarded.
  ##
  ## This is also why `result` is gone. It was bound here to the declared
  ## return type, with no definite-assignment check, so a path that never
  ## assigned it yielded a zero — the thing TK-TY16 refuses for a field nobody
  ## set. With no return type to bind it to, `result` is now an ordinary
  ## undeclared name, which is what it always should have been.
  # `-> void` is not a reply claim — it carries nothing and means exactly
  # what omitting the type means, so it stays legal. Only a type that would
  # carry a VALUE back promises something there is no channel for.
  if h != nil and h.kind == dkFn and h.isOnHandler and h.fnReturnType != nil and
     not (h.fnReturnType.kind == tkNamed and
          h.fnReturnType.name in ["void", "unit"]):
    fail(dcAcHandlerReturn,
         "handler '" & h.name & "' declares a return type, but an actor " &
         "cannot reply yet — a message is fire-and-forget. Fix: drop the " &
         "return type and expose the value as a public field the caller " &
         "reads (`Counter.total`), or send a message back", h.span)
  tc.pushScope()
  tc.checkDecl(h)
  tc.popScope()

proc checkInvariants(tc: var TypeChecker, d: Decl) =
  ## spec 4.7: an `invariant:` predicate is a yes/no about a value of this
  ## type, checked wherever one is produced. So it may name the type's OWN
  ## fields and nothing else, and it must be a bool.
  ##
  ## Nothing checked either. codegen emits the predicate into a `validate`
  ## proc with only the fields in scope, so a typo became a Nim error about
  ## generated code ("candidates (edit distance...): 'tuckYield'"), and a
  ## non-boolean predicate became `assert(value + 1, ...)` — a type error in
  ## the emitted file, naming a line the user never wrote.
  if d.typeBody == nil or d.typeBody.kind != tkRecord: return
  var hasInvariant = false
  for member in d.typeMembers:
    if member != nil and member.kind == dkExpr: hasInvariant = true
  if not hasInvariant: return

  var known: HashSet[string]
  for f in d.typeBody.fields: known.incl(f.name)

  proc failIfUndeclaredName(tc: var TypeChecker, e: Expr, owner: string) =
    ## Every bare name in the predicate must be one of this type's fields.
    ##
    ## Checked on the NAMES rather than on the predicate's synthesized type,
    ## because `nosuchfield <= 100` still synthesizes `bool` — a comparison
    ## with an unknown operand is not itself unknown, so looking only at the
    ## result would let exactly the typo case through.
    if e == nil: return
    case e.kind
    of exkVar:
      if e.name notin known and not tc.fnSigs.hasKey(e.name):
        fail(dcIvUnknownField,
             "invariant on '" & owner & "' names '" & e.name & "', which is " &
             "not a field of it — an invariant may only mention this type's " &
             "own fields, since that is all that is in scope where it runs",
             e.span)
    of exkBinary:
      tc.failIfUndeclaredName(e.left, owner); tc.failIfUndeclaredName(e.right, owner)
    of exkUnary: tc.failIfUndeclaredName(e.operand, owner)
    of exkField: tc.failIfUndeclaredName(e.receiver, owner)
    of exkCall:
      for a in e.args: tc.failIfUndeclaredName(a, owner)
    else: discard

  tc.pushScope()
  for f in d.typeBody.fields: tc.bindName(f.name, f.typ, false)
  for member in d.typeMembers:
    if member == nil or member.kind != dkExpr or member.expr == nil: continue
    tc.failIfUndeclaredName(member.expr, d.name)
    var t: Type
    tc.withOwnerFields: t = tc.synthesize(member.expr)
    if not (t.kind == tkNamed and t.name == "bool"):
      fail(dcIvNotBool,
           "invariant on '" & d.name & "' must be a bool, got " &
           typeName(t) & " — an invariant is a yes/no about the value " &
           "(`value <= 100`), not a computation", member.expr.span)
  tc.popScope()

proc checkSlabDecl(tc: TypeChecker, d: Decl) =
  ## A slab (slab proposal section 3): cells of a real type. `[count: N]` may
  ## name a const, deferred here as a pool's is, and must be at least one; a
  ## growable slab has no count.
  if d.slabCountText != "":
    let n = constIntOf(tc.module, d.slabCountText)
    if n.isNone:
      fail(dcMeSizeCount, "slab '" & d.name & "': count must be a whole " &
           "number the compiler knows — a literal, or a `const` naming one. " &
           "Got '" & d.slabCountText & "'", d.span)
    d.slabCount = n.get
    d.slabCountText = ""
  if d.slabStorage == ssFixed and d.slabCount <= 0:
    fail(dcMeSizeCount, "slab '" & d.name & "' needs a count of at least 1, " &
         "got " & $d.slabCount, d.span)
  if d.slabElem == nil or d.slabElem.kind != tkNamed: return
  let n = d.slabElem.name
  if n.len == 0 or not n[0].isUpperAscii: return    # primitive: u8, int, ...
  if tc.typeDecls.hasKey(n) or tc.objDecls.hasKey(n): return
  if n in ["Seq", "Array"]: return                  # builtin containers
  fail(dcTyUndeclared, "slab '" & d.name & "': no type named '" & n &
       "' — declare it, or check the spelling", d.slabElem.span)

proc checkPoolDecl(tc: TypeChecker, d: Decl) =
  ## spec 7.2: a pool is N slots of a real type, and `count` is required
  ## precisely so the footprint is static. The parser already rejects a
  ## missing or non-numeric count; what nothing checked was whether the
  ## ELEMENT TYPE exists, so `pool P = NoSuchType [count: 4]` emitted an
  ## ObjectPool over an undeclared name and failed in Nim with a spell
  ## suggestion about generated code.
  ##
  ## Primitives and the builtin containers are not in typeDecls (they are a
  ## closed set the backends know), so only a Capitalized name that resolves
  ## nowhere is an error — the same rule declarations use everywhere else.
  # `[count: N]` may NAME a const, which the parser could not evaluate — it
  # has one declaration, not a module — so it deferred the spelling here.
  if d.poolCountText != "":
    let n = constIntOf(tc.module, d.poolCountText)
    if n.isNone:
      fail("Type Error: pool '" & d.name & "': count must be a whole number " &
           "the compiler knows — a literal, or a `const` naming one. Got '" &
           d.poolCountText & "'", d.span)
    d.poolCount = n.get
    d.poolCountText = ""
  if d.poolCount <= 0:
    fail("Type Error: pool '" & d.name & "' needs a slot count of at least " &
         "1, got " & $d.poolCount, d.span)
  if d.poolElem == nil or d.poolElem.kind != tkNamed: return
  let n = d.poolElem.name
  if n.len == 0 or not n[0].isUpperAscii: return    # primitive: u8, int, ...
  if tc.typeDecls.hasKey(n) or tc.objDecls.hasKey(n): return
  if n in ["Seq", "Array", "Buf"]: return           # builtin containers
  fail(dcTyUndeclared,
       "pool '" & d.name & "': no type named '" & n &
       "' — a pool holds slots of a declared type", d.span)

proc checkArenaDecl(m: Module, d: Decl) =
  ## slab proposal §9: `[size: N]` is a byte budget over all the arena's
  ## slabs, so N has to be a positive count the compiler knows — a literal,
  ## or a `const` naming one, deferred here as a pool's count is. An arena
  ## without one (-1, the parser's mark) has no budget.
  if d.arenaSizeText != "":
    let got = constIntOf(m, d.arenaSizeText)
    if got.isNone:
      fail(dcMeSizeCount,
           "arena '" & d.name & "': size must be a whole number of bytes " &
           "the compiler knows — a literal, or a `const` naming one. Got '" &
           d.arenaSizeText & "'", d.span)
    d.arenaSize = got.get
    d.arenaSizeText = ""
  if d.arenaSize != -1:
    if d.arenaSize <= 0:
      fail(dcMeSizeCount,
           "arena '" & d.name & "': size must be at least 1 byte, got " &
           $d.arenaSize & " — the size IS the budget, so a zero or " &
           "negative one cannot hold anything", d.span)

proc checkActorQueue(m: Module, d: Decl) =
  ## `[queue: N]` is the mailbox ring's exact capacity, so N must be a
  ## positive whole number.
  ##
  ## Nothing validated it, and the value rides to codegen as a STRING, so
  ## `queue: 0` emitted `Mailbox[Msg, 0]` and the program built cleanly and
  ## then died on the first send with a division by zero (the ring wraps with
  ## `mod Cap`). `queue: -5` built too, and died with an index-out-of-bounds.
  ## A declaration that cannot work should not reach a backend.
  ##
  ## An ABSENT attribute is fine — codegen_common.actorQueueSize defaults to
  ## 8. This checks the value only when one was written.
  for attr in d.attrs:
    if attr.name != "queue": continue
    # A literal, or the name of a const that evaluates to one. Anything
    # derived gets a name of its own rather than an expression here.
    let got = constIntOf(m, attr.value)
    if got.isNone:
      fail(dcAcQueueSize,
           "actor '" & d.name & "': queue size must be a whole number the " &
           "compiler knows — a literal, or a `const` naming one. Got '" &
           attr.value & "'", attr.span)
    var n = got.get
    if n <= 0:
      fail(dcAcQueueSize,
           "actor '" & d.name & "': queue size must be at least 1, got " &
           $n & " — the mailbox is a ring of exactly this many slots, so a " &
           "zero or negative one cannot hold a message (it builds, then " &
           "fails on the first send)", attr.span)

proc checkActorAttrs(d: Decl) =
  ## An actor takes `queue` and `on_full`, and `on_full` one of three words
  ## (R6, ruled 2026-09-28: the program picks what the send that finds the
  ## mailbox full does). Any other name was read by nothing, so a misspelled
  ## `on_full` silently meant the default (TK-AC07, ruled 2026-09-28).
  for attr in d.attrs:
    case attr.name
    of "queue": discard    # checkActorQueue
    of "fulfils": discard  # the system instance it implements (system_check)
    of "on_full":
      if attr.value notin ["drop", "wait", "assert"]:
        fail(dcAcOnFull, "actor '" & d.name & "': on_full must be drop, " &
             "wait or assert, got '" & attr.value & "'", attr.span)
    else:
      fail(dcAcUnknownAttr, "actor '" & d.name & "' has no attribute '" &
           attr.name & "' — an actor takes queue, on_full and fulfils", attr.span)

proc failIfGenericActor(m: Module, d: Decl) =
  ## A generic actor that reaches the checker is one NOBODY INSTANTIATED.
  ##
  ## An actor is a compile-time singleton, so `actor Box[T]` has to say which
  ## instantiation the singleton is of, and the answer (#18) is one singleton
  ## per instantiation: generic_actors.nim expands `Box[int]` and `Box[str]`
  ## into two actors before this stage runs. So by the time a declaration is
  ## checked, a surviving type parameter means the template was never used —
  ## there is no instantiation to expand it against, and its fields name a type
  ## that does not exist.
  ##
  ## Refused rather than dropped, because dropping is what it used to do: the
  ## parameter was recorded by the parser, read by nothing but the Array-size
  ## check, and never reached codegen — so `last: T` typechecked clean and
  ## emitted a field of undeclared type `T`, and the author's mistake arrived
  ## as "undeclared identifier: 'T'" from the HOST compiler, in generated code
  ## they never wrote.
  if d.actorGenerics.len == 0: return
  # `public: Box[T]` keeps the template alive for importers to instantiate, so
  # a surviving type parameter is expected there rather than an error.
  if exportedAsTemplate(m, d.name): return
  fail(dcTyGenericActor,
       "`" & d.name & "` is generic and never instantiated, so its type " &
       "parameter `" & d.actorGenerics[0] & "` has nothing to bind it. An " &
       "actor is one singleton PER INSTANTIATION — write `" & d.name &
       "[int] send <handler> {...}` (or read `" & d.name & "[int].<field>`) " &
       "and that instantiation is what gets built", d.span)

proc checkFieldInits(tc: var TypeChecker, d: Decl) =
  ## An actor field's initialiser is what its singleton starts with, so it
  ## must be a value of the field's type (TK-TY29). Checked BEFORE the fields
  ## are bound: the singleton is built before any field has a value, so an
  ## initialiser cannot read one.
  ##
  ## And it must HAVE one, or be `T?` (TK-TY35, R8 ruled 2026-09-28): a
  ## field with neither started at the host's zero value — a record holding
  ## a Seq, a handle, an enum's first variant — and a handler reading it
  ## before anything wrote it read that zero as data (#85).
  for f in d.actorFields.mitems:
    if f.default == nil:
      if not absenceIsDeclared(f.typ):
        fail(dcTyActorFieldNoInit,
             "field '" & f.name & "' of actor '" & d.name & "' has no " &
             "initialiser. Fix: give it one (`" & f.name & ": " &
             typeName(f.typ) & " = ...`), or declare it `" &
             typeName(f.typ) & "?` if it starts absent", f.span)
      continue
    # The field's type is the expected one, so a bare variant of an inline
    # enum (`state: {Red, Green} = Red`) resolves as it does in an assignment.
    let saved = tc.expectedType
    tc.expectedType = f.typ
    f.default = tc.constructedAs(f.default, f.typ)   # `r: R = {x: 1}`, as in a `let`
    let vt = tc.synthesize(f.default)
    tc.expectedType = saved
    if vt == nil or f.typ == nil or tc.compatible(vt, f.typ): continue
    fail(dcTyFieldInitType,
         "field '" & f.name & "' of actor '" & d.name & "' is " &
         typeName(f.typ) & " but its initialiser is " & typeName(vt),
         f.default.span)

proc failIfFieldInit*(fields: seq[FieldDef], owner: string) =
  ## TK-TY30: an initialiser on a field of a `type` or `object`. Nothing
  ## would read it — a value of either is built by a construction that names
  ## its fields — and it used to be thrown away without a word.
  for f in fields:
    if f.default != nil:
      fail(dcTyFieldInitNotActor,
           "field '" & f.name & "' of '" & owner & "' has an initialiser, " &
           "which only an actor field may have: a value of '" & owner &
           "' is built by a construction that names each field",
           f.default.span)

proc checkActorDecl(tc: var TypeChecker, d: Decl) =
  ## Handlers see the actor's fields, bare AND through `self` — mirrors
  ## checkObjectDecl. Nothing bound `self` here before; a handler spelling
  ## `self.field` synthesized `self` as a silently-unknown name and rode
  ## through on gradual typing, same shape as `result` in checkHandler below.
  failIfGenericActor(tc.module, d)
  checkActorQueue(tc.module, d)
  checkActorAttrs(d)
  tc.checkFieldInits(d)
  tc.pushScope()
  for f in d.actorFields: tc.bindName(f.name, f.typ, true)
  tc.bindName("self", tc.namedType(d.name, d.span), true)
  let outerActor = tc.currentActor
  let outerFields = tc.ownFields
  tc.currentActor = d.name
  tc.ownFields = @[]
  for f in d.actorFields: tc.ownFields.add f.name
  tc.withOwnerFields:
    for h in d.handlers: tc.checkHandler(h)
  tc.currentActor = outerActor
  tc.ownFields = outerFields
  tc.popScope()

proc checkErrHandler(tc: var TypeChecker, h: Decl) =
  ## The `on unhandled` handler, a fn like any other, but a `...` in it says
  ## the application adds nothing of its own: it is no stub.
  tc.checkFnDecl(h)
  for n in h.fnBody.nodes:
    if n.kind == exkTripleDot: n.stubFn = ""

proc failIfNoOverflowRule(tc: TypeChecker, d: Decl) =
  ## TK-TY56: a `distinct` integer says what happens to a value that does not
  ## fit it (owner, 2026-12-25). Without the rule each backend had its own.
  let t = d.typeBody
  if t == nil or t.kind != tkNamed or isImportedCopy(d) or overflowRule(t) != "" or
     not t.attrs.anyIt(it.name == "distinct"): return
  let base = tc.resolve(Type(kind: tkNamed, name: t.name))
  if not base.isNumeric or base.name in ["f32", "f64"]: return
  fail(dcTyDistinctRule, "'" & d.name & "' is a distinct " & t.name & ", so it " &
       "says what a value that does not fit does: `distinct " & d.name & " = " &
       t.name & " [trapping]` stops the program, `[wrapping]` keeps the low " &
       "bits, `[saturating]` takes the nearest value", d.span)

proc checkDecl(tc: var TypeChecker, d: Decl) =
  ## The checker's declaration dispatch. Every DeclKind is named, so a new one
  ## fails to compile here until it is decided; kinds whose content the
  ## collect phase already checked are no-ops.
  if d == nil: return
  case d.kind
  of dkFn: tc.checkFnDecl(d)
  of dkTask:
    checkFallibleNeedsIo(d.name, d.fnReturnType, d.fnEffects, d.span)
    tc.currentErrTypes = d.fnErrorTypes
    tc.checkFnBody(d.name, d.fnParams, d.fnReturnType, d.fnBody)
    tc.currentErrTypes = @[]
  of dkExpr: discard tc.synthesize(d.expr)
  of dkObject:
    failIfFieldInit(d.objFields, d.name)
    tc.checkObjectDecl(d)
  of dkMixin, dkExtern, dkPending:
    for m in d.mixinMembers: tc.checkDecl(m)
  of dkActor:
    if not isImportedCopy(d): tc.checkActorDecl(d)   # its origin checks the bodies
  of dkStaticAssert: discard tc.synthesize(d.assertExpr)
  of dkType:
    if d.typeBody != nil and d.typeBody.kind == tkRecord:
      failIfFieldInit(d.typeBody.fields, d.name)
    tc.failIfNoOverflowRule(d)
    checkTransitions(tc.module, d)
    checkIdentityLine(d)
    tc.checkInvariants(d)
  of dkRegister: checkRegisterDecl(d)
  of dkBuffer: checkBufferDecl(d)
  of dkBind: discard    # whole-program: checkBinds, once every module is checked
  of dkDevice, dkSystem, dkFulfils: discard   # whole-program: system_check, after typecheck
  of dkPool: tc.checkPoolDecl(d)
  of dkSlab: tc.checkSlabDecl(d)
  of dkArena: checkArenaDecl(tc.module, d)
  of dkErrors:
    if d.errHandler != nil: tc.checkErrHandler(d.errHandler)
  of dkSelect:
    # An actor's `on select` arm IS a handler (spec 9.3): its payload
    # binding is its params and it replies nothing. It fell into the
    # `else: discard` this dispatch used to end with, so no arm body was
    # checked — a `..` step in one never resolved, a construction was never
    # typed, and each backend printed its own garbled guess.
    for arm in d.selectArms:
      failIfBadSelectArm(arm)
      tc.checkFnBody(arm.source, arm.binding, nil, arm.body)
  # Exhaustive, so a new DeclKind has to be decided here (CLAUDE.md).
  of dkConst: discard       # bound and checked by bindConsts, before any body
  of dkWhen: discard        # resolved away at load (modules.resolveWhenBlocks)
  of dkRegistry, dkFnSig, dkInterface, dkGroup, dkSatisfies, dkImport,
     dkPublic, dkResources:
    discard                 # recorded by the collect phase; no body to check

proc sigStr(d: Decl): string =
  ## One fn's signature as the pending report prints it:
  ## `name({a: T, ...}) -> R`.
  var parts: seq[string]
  for p in d.fnParams:
    parts.add(p.name & ": " & typeName(p.typ))
  result = d.name & "({" & parts.join(", ") & "})"
  if d.fnReturnType != nil:
    result.add(" -> " & typeName(d.fnReturnType))

proc collectStubs(decls: seq[Decl], acc: var seq[Decl]) =
  ## Every fn or task in `decls` that is not written yet, whole or in part:
  ## members of objects, types, blocks and actors included.
  for d in decls:
    if d == nil: continue
    case d.kind
    of dkFn, dkTask:
      if holdsStub(d) or (d.kind == dkFn and d.isPending): acc.add d
    of dkObject: collectStubs(d.objMembers, acc)
    of dkType: collectStubs(d.typeMembers, acc)
    of dkMixin, dkExtern, dkPending: collectStubs(d.mixinMembers, acc)
    of dkActor:
      if not isImportedCopy(d): collectStubs(d.handlers, acc)
    else: discard

proc pendingStubs*(m: Module): seq[tuple[signature: string, line: int]] =
  ## The compile-time TODO list: every debug build prints what is still unimplemented.
  ## One entry per stub in `m`, members of objects, blocks and actors included.
  var stubs: seq[Decl]
  collectStubs(m.decls, stubs)
  for d in stubs: result.add (sigStr(d), d.span.line)

proc pendingReport*(m: Module): seq[string] =
  ## `pendingStubs` as the lines a build prints.
  for (signature, line) in pendingStubs(m): result.add(signature & "   line " & $line)

proc unwrittenFns(m: Module): seq[Decl] =
  ## `m`'s stubs, less those `--mock` made of its externs.
  var stubs: seq[Decl]
  collectStubs(m.decls, stubs)
  for d in stubs:
    if holdsStub(d): result.add d

proc sigLine*(si: SigInfo): string =
  ## Same line format as pendingReport, from an index SigInfo (no AST needed),
  ## so a cached import's pending fns are listed without re-parsing it.
  var parts: seq[string]
  for p in si.params:
    parts.add(p.name & ": " & signatureType(p.typ))
  result = si.name & "({" & parts.join(", ") & "})"
  if si.ret != nil:
    result.add(" -> " & signatureType(si.ret))
  result.add("   line " & $si.line)

# Module-level validation, const-purity checking, and unhandled-result
# reporting now live in typecheck_module.nim, imported above.



# === PROGRAM DRIVER ========================================================
# Whole-program orchestration: build a checker per module, run the passes in
# order, collect diagnostics. `typecheckProgram` at the bottom is the only
# entry the pipeline calls.















const TrappingIntNames = ["i8", "i16", "i32", "u8", "u16", "u32"]
  ## The narrow integers whose `+ - *` trap by default (issue #16, step 3),
  ## and whose values a compile-time evaluation holds exactly.

proc failIfConstOverflows(m: Module, d: Decl, t: Type) =
  ## A const of a narrow integer whose `+ - *` does not fit: the operation
  ## traps, at compile time. Nim and D failed to build it (their evaluators
  ## hit the trap) and Odin built a program that stopped at start (audit Y5).
  ## `int`/`i64` overflow is the open ruling Y1 and is left alone.
  if t == nil or t.kind != tkNamed or t.name notin TrappingIntNames: return
  for n in nodes(d.constVal):
    if n.kind != exkBinary or n.binOp notin {boAdd, boSub, boMul}: continue
    let v = evalConstExpr(m, n)
    if v.isSome and not fitsIn(t.name, v.get):
      fail("Const Error: 'const " & d.name & "' overflows " & t.name &
           ": an operation in it makes " & $v.get & ", and " & t.name &
           " arithmetic traps", d.span)

proc bindConsts*(tc: var TypeChecker, m: Module) =
  ## const declarations are bound BEFORE body checks so any fn can reference
  ## them; constCheck says what a const is allowed to be.
  for d in m.decls:
    if d != nil and d.kind == dkConst:
      constCheck(tc, m, d.name, d.constVal, d.span)
      let t = tc.typeOfConst(d)
      let root = tc.resolve(t)
      if d.constType != nil: tc.check(d.constVal, root, "'" & d.name & "'")
      tc.bindName(d.name, t, false)
      failIfConstOverflows(m, d, root)

proc failIfBadQualifiedType(m: Module, t: Type) =
  ## `mod::Name` must name a type that module declares and this one imports.
  ## Imported types are visible by their bare name, so a qualifier adds
  ## nothing past this check — but without it `nope::Point` would quietly
  ## mean whichever `Point` is in scope.
  if t == nil: return
  for c in t.children: failIfBadQualifiedType(m, c)
  if t.kind != tkNamed or t.qualifier.len == 0: return
  let written = t.qualifier.join("::") & "::" & t.name
  let origin = nameOf(moduleDeclaringType(m, t.name))
  let named = t.qualifier[^1]
  if origin == named or origin == t.qualifier.join("/"): return
  let why =
    if origin != "": "'" & t.name & "' comes from '" & origin & "', not '" &
                     named & "'"
    elif m.findDecl(dkType, t.name) != nil or m.findDecl(dkObject, t.name) != nil:
      "'" & t.name & "' is declared in this module, not in '" & named & "'"
    else:
      "no imported module '" & named & "' declares a public type '" &
        t.name & "' (is it imported, and listed in its `public:` block?)"
  fail(dcTyUndeclared, "'" & written & "' — " & why, t.span)

proc storesValue(e: Expr): seq[Expr] =
  ## What `e` stores or hands on: values, never statements.
  case e.kind
  of exkAssign: @[e.assignVal]
  of exkBracketAssign: @[e.brValue]
  of exkList: e.items
  of exkCall: e.args
  of exkStruct: e.fields.mapIt(it.value)
  else: @[]

proc failIfErrStored(m: Module) =
  ## `let r = err X`, `{r: err X} f`: `err` leaves the fn, so there is nothing
  ## to store (ruled 2026-12-27). A branch that is one leaves, and may stand.
  for body in m.bodies:
    for n in body.nodes:
      for v in n.storesValue:
        if v != nil and v.kind == exkRaise:
          fail(dcTyErrStored, "`err` leaves the fn with an error; it is not a " &
               "value to store or pass on. Fix: `return err ...`", v.span)

proc failIfBadQualifiedTypes(m: Module) =
  ## Every written type: the declarations' own, and a binding's stated one.
  for d in m.allDecls:
    for t in d.ownTypes: failIfBadQualifiedType(m, t)
  for body in m.bodies:
    for n in body.nodes:
      if n.kind == exkAssign: failIfBadQualifiedType(m, n.declType)

proc typecheckModule*(m: Module,
                      externSigs = initTable[string, seq[FnSig]](),
                      externPending = initTable[string, Span](),
                      externFnSigTypes = initTable[string, seq[string]](),
                      externGroups = initTable[string, Decl](),
                      externBounds = initTable[string, seq[seq[Type]]](),
                      externAmbiguous = initTable[string, seq[string]](),
                      externBareOwner = initTable[string, string](),
                      policy = "", policyFrom = ""): seq[string] {.discardable.} =
  ## Checks one module against what its imports export (the `extern*`
  ## tables): collect signatures, bind consts, check every declaration, then
  ## the module-level passes. Returns the dropped-result sites the `errors`
  ## policy routes to its handler (always empty under `strict`, which fails).
  var tc = newModuleChecker(m, externSigs, externPending)
  # An imported `fnsig` is a signature TYPE, not just another callable. Seed
  # that before collectSigs so a slot typed `Mapper[int, str]` from another
  # module is recognised as a signature slot; locals added afterwards win, as
  # they do for every other imported name.
  for n, generics in externFnSigTypes:
    tc.fnSigNames.incl(n)
    if generics.len > 0: tc.fnSigGenerics[n] = generics
  # Imported groups seed before the local ones are collected, so a local
  # declaration of the same name still wins.
  for gname, gd in externGroups: tc.groupDecls[gname] = gd
  for fname, bs in externBounds: tc.groupBoundsOf[fname] = bs
  tc.ambiguousImports = externAmbiguous
  tc.bareOwnerOf = externBareOwner
  tc.pushScope()  # module-level scope: consts visible across decls
  # Group declarations, collected on their own, BEFORE the real collectSigs
  # below: desugaring an inline `{x: Sortable + Hashable}` bound has to run
  # before collectSigs caches this fn's `generics` list, or the freshly
  # added `TuckGroupParamN` type param never makes it into the cache and a fn whose
  # ONLY generic is this inline spelling is wrongly treated as non-generic
  # downstream. collectSigs also populates groupDecls (among everything
  # else) — this just does that one piece early, groupDecls being the only
  # part desugaring needs.
  for d in m.decls:
    if d != nil and d.kind == dkGroup: tc.groupDecls[d.name] = d
  tc.desugarGroupBoundParams(m)
  tc.collectSigs(m.decls)
  # The policy this module's sites follow, decided for the whole program
  # (checkProgramOnce): "" keeps the module's own block (the entry module),
  # otherwise the module is a library and takes "strict" (finished) or the
  # application's policy (partial). collectSigs has already validated the
  # module's own block, so an inert one is still well-formed.
  if policy != "": tc.errPolicy = policy
  tc.policyFrom = policyFrom
  tc.resolveTypeNames(m)
  checkPointers(tc.typeDeclsByName, m)  # pointers stay at the extern boundary
  # Before checkDecl: a type with no finite size cannot be reasoned about, so
  # the author should see THAT rather than a cascade about a type that cannot
  # exist. Was caught only by the backend, in the backend's words.
  # Mark before checking: the mark is about SHAPE (is this a tree?) and the
  # check about SIZE (is it finite?), and a sum can be both recursive and
  # legal — `| Add {kids: Seq[Expr]}` is marked here and passes below.
  markRecursiveSums(tc.typeDeclsByName, m)
  checkRecursiveTypes(tc.typeDeclsByName, m)
  for top in m.decls:
    if isImportedCopy(top): continue     # judged at home, where its types are known (#373)
    tc.failIfTypesNotImported(top)
    for d in top.allUnder: tc.checkStatedSignature(d)
  checkConformance(m)      # `satisfies I` means every I member is implemented
  tc.bindConsts(m)
  failIfErrStored(m)
  failIfBadQualifiedTypes(m)
  failIfDuplicateDecl(m)
  failIfDuplicateMembers(m)
  tc.failIfFieldShadowsDeclaredFn(m)
  for d in m.decls:
    failIfTopLevelStatement(d)
    tc.checkDecl(d)
  # After checkDecl: it reads the pool ops the checker has now stamped.
  checkCellAddresses(semLayer, m, tc.externFnNames())
  # INFERRED types get their declaration edge too, now that every expression
  # has been typed. resolveTypeNames above only walks types MENTIONED IN
  # DECLARATIONS; the types the checker synthesizes for expressions never
  # passed through it, so `declForType` missed on every one of them and every
  # later consumer fell back to scanning the decl list by name — which is
  # what made emit quadratic (measured: 200 misses for 200 types).
  #
  # Cheap: one walk of the types already recorded, resolving only tkNamed.
  tc.resolveInferredTypes()
  tc.reportUnhandled(m)

proc moduleSigs*(m: Module): seq[SigInfo] =
  ## Signature export for the .tuck-cache index: same collection walk the
  ## checker uses (nested fns in objects/mixins/actors included).
  var tc = TypeChecker(module: m,
                       fnSigs: initTable[string, seq[FnSig]](),
                       typeDecls: initTable[string, Type](),
                       distinctNames: initHashSet[string](),
                       errPolicy: "strict")
  tc.collectSigs(m.decls)
  tc.resolveTypeNames(m)
  # One SigInfo PER OVERLOAD: the index is a flat seq keyed by nothing, so
  # repeated names are already how it carries several, and dropping all but
  # one here would re-create the eviction bug across a module boundary.
  for name, sigs in tc.fnSigs:
    for sig in sigs:
      result.add(SigInfo(name: name, params: sig.params, ret: sig.ret,
                         generics: sig.generics, effects: sig.effects,
                         resources: sig.resources, errTypes: sig.errTypes,
                         isPending: tc.pendingFns.hasKey(name),
                         line: tc.pendingFns.getOrDefault(name).line))

# Whole-program checking, order-independent: pass 1 collects EVERY module's
# signatures; pass 2 checks bodies against the full picture. `mods` is
# dep-first with the entry module last (compiler/modules.nim order); the
# entry module's SHORTCUTS list is returned.
# `preSigs`: modules resolved from the signature index — typechecked in an
# earlier run and unchanged since, so only their signatures participate.
# Mirror of tuck_rt's errCode: FNV-1a over "module/Enum.Variant", in
# 32 bits. Used only for the program-wide collision check — a hash collision
# between two error names would silently alias two errors at runtime.


# The registry rules (spec Part 10) are four independent passes over the same
# program. One proc each, in the order checkRegistry runs them.

  ## The declared surface: registries by name, and every "Reg.Event" variant.








type
  ProgramSigs = object
    ## What every module exports, gathered before any module is checked, so an
    ## import can be resolved regardless of declaration order.
    byMod: Table[string, Table[string, seq[FnSig]]]
    allByMod: Table[string, Table[string, seq[FnSig]]]
                              ## the same, `public:` or not: what a clone of a
                              ## module's generic may call (iface_generics.cloneReach)
    pendByMod: Table[string, Table[string, Span]]
    importsByMod: Table[string, seq[string]]
    renamedByMod: Table[string, HashSet[string]]
                              ## `mod::old` for each fn a module renames at its
                              ## import: `old` is not in its bare scope
    boundsByMod: Table[string, Table[string, seq[seq[Type]]]]
                              ## each module's generic fns' group bounds
    groupsByMod: Table[string, Table[string, Decl]]
                              ## `group` declarations, by module. A bound names
                              ## a group, and a stdlib states its contracts in
                              ## one module for every other to be written
                              ## against — so a group that stopped at its own
                              ## module made the whole arrangement impossible
                              ## ("'Comparable' used as a bound on 'T' is not a
                              ## declared group").
    fnSigTypesByMod: Table[string, Table[string, seq[string]]]
                              ## `fnsig NAME` declarations, name -> its generic
                              ## params (empty seq for a non-generic one). A
                              ## fnsig's call SHAPE already travelled with the
                              ## signatures above; what did not was the fact
                              ## that the name IS a fnsig, which lives in a
                              ## separate set and stayed module-local — so an
                              ## imported `Mapper[T, U]` slot was not
                              ## recognised as a signature slot at all.

  ImportScope = object
    ## The names an importing module can see. `extern` holds both spellings;
    ## `bareOwner` remembers which import claimed each unqualified name, so a
    ## genuine collision between two imports is reported rather than silently
    ## resolved.
    extern: Table[string, seq[FnSig]]
    pending: Table[string, Span]
    bareOwner: Table[string, string]
    renamed: HashSet[string]                ## `mod::old` this module renamed away
    fnSigTypes: Table[string, seq[string]]  ## imported `fnsig` names -> generics
    groups: Table[string, Decl]             ## imported `group` declarations
    bounds: Table[string, seq[seq[Type]]]   ## imported fns' group bounds
    ambiguous: Table[string, seq[string]]   ## name -> every import exporting it

proc withModulePrefix(err: ref SemanticError, path: string): ref SemanticError =
  ## Prefix a module-local error with the file it came from.
  err.msg = path & ":" & $err.line & ":" & $err.col & ": " & err.msg
  err

proc moduleImports(m: Module): seq[string] =
  ## The modules this one imports, in declaration order.
  for d in m.decls:
    if d != nil and d.kind == dkImport and not d.typeOnly: result.add(d.name)

proc onlyMembersNamed(tc: TypeChecker, m: Module, name: string): bool =
  ## Is every fn filed under `name` an object's or a type's MEMBER? A member
  ## is reached through a receiver, whose type the importer holds a copy of
  ## (members and all); it is not one of the module's fns. Exported as one it
  ## claimed the bare name in every importer: an imported `Bag.count` made a
  ## second import's `count` "exported by 2 imports" (audit M6).
  if name notin tc.objectMemberFns or tc.topLevelFnDecl.hasKey(name): return false
  var members = 0
  for d in m.decls:
    if d == nil or d.kind notin {dkObject, dkType}: continue
    for mem in (if d.kind == dkObject: d.objMembers else: d.typeMembers):
      if mem != nil and mem.kind == dkFn and mem.name == name: inc members
  members >= tc.sigsOf(name).len

proc collectProgramSigs(mods: seq[tuple[name, path: string, m: Module]]): ProgramSigs =
  ## Every module's signatures and pending fns, before any body is checked.
  for (name, path, m) in mods:
    var tc = TypeChecker(module: m,
                         fnSigs: initTable[string, seq[FnSig]](),
                         typeDecls: initTable[string, Type](),
                         distinctNames: initHashSet[string](),
                         errPolicy: "strict")
    try:
      tc.collectSigs(m.decls)
      tc.resolveTypeNames(m)
    except SemanticError as err:
      raise withModulePrefix(err, path)
    # `public:` decides what leaves this module. Filtered HERE, at the one
    # place a module's names are gathered for its importers, rather than at
    # each of the four consumers — the module's own checking reads its decls
    # directly and still sees everything it declared.
    let (restricted, allowed) = exportedNames(m)
    proc visible(n: string): bool =
      ## Does `n` leave this module: everything when there is no `public:` list,
      ## else only the listed names (and anything already qualified).
      not restricted or n in allowed or "::" in n
    var sigs, all: Table[string, seq[FnSig]]
    for n, sg in tc.fnSigs:
      if tc.onlyMembersNamed(m, n): continue
      all[n] = sg
      if visible(n): sigs[n] = sg
    result.byMod[name] = sigs
    result.allByMod[name] = all
    result.pendByMod[name] = tc.pendingFns
    result.importsByMod[name] = moduleImports(m)
    for imp in m.decls(dkImport):
      for old in renamedFrom(imp):
        result.renamedByMod.mgetOrPut(name, initHashSet[string]()).incl(
          imp.name & "::" & old)
    var groups: Table[string, Decl]
    for n, gd in tc.groupDecls:
      if visible(n): groups[n] = gd
    result.groupsByMod[name] = groups
    var bounds: Table[string, seq[seq[Type]]]
    for n, bs in tc.groupBoundsOf:
      if visible(n): bounds[n] = bs
    result.boundsByMod[name] = bounds
    var sigTypes: Table[string, seq[string]]
    for n in tc.fnSigNames:
      if visible(n): sigTypes[n] = tc.fnSigGenerics.getOrDefault(n)
    result.fnSigTypesByMod[name] = sigTypes

proc addBare(scope: var ImportScope, fname, imp: string, sig: seq[FnSig]) =
  ## Claim an unqualified name for an import, or — when a second import
  ## exports the same name — give the bare form up entirely.
  ##
  ## The name stays reachable as `mod::name` from every module that exports
  ## it; what it loses is the right to be written bare. The error moves from
  ## IMPORT time to USE: importing two modules that happen to share a helper
  ## name is legal, and only actually writing the ambiguous bare name is not.
  ##
  ## That is what makes an implementation swappable. Two modules implementing
  ## one algorithm family share their internal helper names by nature
  ## (`fnvStep` in both hash_fnv1a_num and hash_fnv1a_str), and Tuck has no
  ## way to mark a name private — every top-level name is exported. Failing at
  ## import time meant a program could not hold a str-keyed map and an
  ## int-keyed one at once, which is an ordinary thing to want.
  if imp & "::" & fname in scope.renamed: return   # its old name (import_renames)
  if scope.bareOwner.hasKey(fname) and scope.bareOwner[fname] != imp:
    if not scope.ambiguous.hasKey(fname):
      scope.ambiguous[fname] = @[scope.bareOwner[fname]]
    scope.ambiguous[fname].add(imp)
    scope.extern.del(fname)
  elif not scope.bareOwner.hasKey(fname):
    scope.bareOwner[fname] = imp
    scope.extern[fname] = sig

proc importChecked(scope: var ImportScope, sigs: ProgramSigs, imp: string) =
  ## Bring in a module that is part of this program.
  for fname, sig in sigs.byMod[imp]:
    if "::" notin fname:
      scope.extern[imp & "::" & fname] = sig
      scope.addBare(fname, imp, sig)
    elif fname.startsWith(imp & "::"):
      # A name type_identity already made this module's own (`f1::Op`, a
      # `fnsig` two modules declare): it IS its qualified spelling, and comes
      # in as written. It was skipped as "already qualified", so the importer
      # knew the name as a fnsig but held no signature for it (audit M9).
      scope.extern[fname] = sig
  for fname, sp in sigs.pendByMod.getOrDefault(imp):
    if "::" notin fname:
      scope.pending[imp & "::" & fname] = sp
  for fname, generics in sigs.fnSigTypesByMod.getOrDefault(imp):
    scope.fnSigTypes[fname] = generics
  for gname, d in sigs.groupsByMod.getOrDefault(imp):
    scope.groups[gname] = d
  for fname, bs in sigs.boundsByMod.getOrDefault(imp):
    if "::" notin fname:
      scope.bounds[fname] = bs
      scope.bounds[imp & "::" & fname] = bs

proc importPrebuilt(scope: var ImportScope, preSigs: Table[string, seq[SigInfo]],
                    imp: string) =
  ## Bring in a module whose signatures came from an index rather than source.
  for si in preSigs.getOrDefault(imp):
    if "::" in si.name: continue
    let sig: seq[FnSig] = @[(si.params, si.ret, si.generics, si.effects,
                             si.resources, si.errTypes)]
    scope.extern[imp & "::" & si.name] = sig
    scope.addBare(si.name, imp, sig)
    if si.isPending:
      scope.pending[imp & "::" & si.name] = Span(line: si.line, col: 1)

proc importScopeFor(sigs: ProgramSigs, preSigs: Table[string, seq[SigInfo]],
                    name: string): ImportScope =
  ## `import fs` brings fs's public fns into scope UNQUALIFIED — the idiomatic
  ## form (`readFile`, not `fs::readFile`), same as most languages. The
  ## qualified key is always added too, since `::` is still how a caller
  ## disambiguates a genuine collision between two imports.
  ##
  ## A LOCAL declaration of the same name wins: collectSigs runs after this
  ## table seeds tc.fnSigs, so a same-named local overwrites the bare key.
  result.renamed = sigs.renamedByMod.getOrDefault(name)
  for imp in sigs.importsByMod[name]:
    if sigs.byMod.hasKey(imp): result.importChecked(sigs, imp)
    else: result.importPrebuilt(preSigs, imp)
  # What this module's clones of another module's generics call, though this
  # module cannot name it itself: qualified only, for the clone (audit M14).
  for key in cloneReach.getOrDefault(name):
    let sep = key.find("::")
    let owner = key[0 ..< sep]
    let fname = key[sep + 2 .. ^1]
    if sigs.allByMod.hasKey(owner) and sigs.allByMod[owner].hasKey(fname):
      result.extern[key] = sigs.allByMod[owner][fname]

type ModuleScope* = object
  ## What one module's imports put in its scope, as the checker decided it:
  ## the modules it imports directly, and which of them owns each name it may
  ## write bare. Kept for the passes after the checker, so they scope a name
  ## the way the checker did instead of each asking a program-wide table
  ## (audit E2/M4: the effect pass did, and the last module to declare a name
  ## answered for every caller).
  imports*: seq[string]
  bareOwner*: Table[string, string]

var moduleScopes*: Table[string, ModuleScope]
  ## This check round's scopes, by module name; reset by checkProgramOnce.

proc checkFinishedLibraries(mods: seq[tuple[name, path: string, m: Module]]) =
  ## Owner ruling 2026-11-22: a library that declares `errors [policy:
  ## strict]` is FINISHED. Finished forbids stubs (TK-PO02) and may import
  ## only finished modules (TK-PO03). The entry module is the application,
  ## not a library, and may do both while it is being written. An import
  ## absent from `mods` was served from the signature index, which serves
  ## finished modules only (modules.updateIndex), so it is finished.
  var byName = initTable[string, Module]()
  for (name, _, m) in mods: byName[name] = m
  # The compiler's own module holds data and nothing that can raise, stub or
  # follow a policy, and every module is made to import it (iface_hoist): a
  # finished library's `import iface_variants` is not its author's (#247).
  byName.del VariantsModule
  for i in 0 ..< mods.high:
    let (name, path, m) = mods[i]
    if not isFinishedModule(m): continue
    let stubs = unwrittenFns(m).mapIt(sigStr(it) & "   line " & $it.span.line)
    if stubs.len > 0:
      var err = newException(SemanticError, withCode(dcPoFinishedStub,
        "library '" & name & "' is finished (`errors [policy: strict]`) but " &
        "holds " & $stubs.len & " stub(s): " & stubs.join("; ") &
        ". Fix: implement them, or remove the `strict` block while the " &
        "library is in development"))
      err.line = m.span.line
      err.col = m.span.col
      raise withModulePrefix(err, path)
    for d in m.decls:
      if d == nil or d.kind != dkImport or d.typeOnly: continue
      if d.name in byName and not isFinishedModule(byName[d.name]):
        var err = newException(SemanticError, withCode(dcPoFinishedImportsPartial,
          "finished library '" & name & "' imports '" & d.name &
          "', which is partial (no `errors [policy: strict]`), so its " &
          "behaviour would depend on the application's error policy. Fix: " &
          "finish '" & d.name & "', or remove this library's `strict` block"))
        err.line = d.span.line
        err.col = d.span.col
        raise withModulePrefix(err, path)

proc failIfStrictHoldsStubs(mods: seq[tuple[name, path: string, m: Module]]) =
  ## An application that writes `errors [policy: strict]` says it is finished,
  ## as a library does, and a partial library follows its level: no stub in
  ## either (ruled 2026-12-23). With no `errors` block a sketch still builds.
  if ownErrorPolicy(mods[^1].m) != "strict": return
  for (name, path, m) in mods:
    for d in unwrittenFns(m):
      var err = newException(SemanticError, withCode(dcPoFinishedStub,
        "'" & d.name & "' is not written yet, and the application declares " &
        "`errors [policy: strict]`, which allows no stub. Fix: implement it, " &
        "or drop the `strict` block (or relax it to `continue`) while the " &
        "program is in development"))
      err.line = d.span.line
      err.col = d.span.col
      raise withModulePrefix(err, path)

proc noteInertPolicies(mods: seq[tuple[name, path: string, m: Module]],
                       entryPolicy: string) =
  ## A partial library's own `continue` / `exit` block applies only when that
  ## module is the program; imported, it is inert (ruling 2026-11-22). Said
  ## in the POLICY report rather than as a warning, so a library keeping a
  ## block for its own self-check `main` does not nag every application.
  for i in 0 ..< mods.high:
    let own = ownErrorPolicy(mods[i].m)
    if own in ["continue", "exit"]:
      semLayer.policyNotes.add(mods[i].name & ": its own `errors [policy: " &
        own & "]` is inert here; the application's `" & entryPolicy &
        "` governs it")

proc firstShortcut(body: Expr): Expr =
  ## The first site in `body` the checker handed to the error policy, or nil.
  for n in body.nodes:
    if semLayer.shortcut(n) != "": return n
  nil

proc fnCallees(m: Module, body: Expr): seq[Decl] =
  ## The fns `body` calls, by their recorded call edges.
  for n in body.nodes:
    if n.kind != exkCall: continue
    let c = semLayer.calleeDecl(m, n)
    if c != nil and c.kind == dkFn: result.add c

proc rejectInterrupt(path: string, span: Span, root: Decl, what: string) =
  ## TK-PO04, at `span` in the module at `path`.
  var err = newException(SemanticError, withCode(dcPoInterruptShortcut,
    what & ", reachable from interrupt handler '" & root.name & "'. " &
    "Interrupt code is always strict and complete, whatever the error " &
    "policy. Fix: handle the error at its site, and implement any stub"))
  err.line = span.line
  err.col = span.col
  raise withModulePrefix(err, path)

proc failIfUndeliveredRaise(path: string, d: Decl, root: Decl) =
  ## TK-RG10: a raise in interrupt code names an event with a delivery kind,
  ## so its handlers run after the interrupt returns, never inside it.
  var raises: seq[tuple[reg, ev: string, sp: Span, payload: Expr]]
  raisedEventsIn(d.fnBody, raises)
  for r in raises:
    let reg = semLayer.registryNames.getOrDefault(r.reg)
    if reg == nil: continue
    for v in reg.variants:
      if v.name != r.ev or v.delivery != edNone: continue
      var err = newException(SemanticError, withCode(dcRgIrqDelivery,
        "event '" & r.reg & "." & r.ev & "' is raised in '" & d.name &
        "', reachable from interrupt handler '" & root.name & "', but has " &
        "no delivery kind: its handlers would run inside the interrupt. " &
        "Fix: mark it `[stream]`, `[signal]` or `[latest]` in registry '" &
        r.reg & "'"))
      err.line = r.sp.line
      err.col = r.sp.col
      raise withModulePrefix(err, path)

proc walkFromInterrupt(mods: seq[tuple[name, path: string, m: Module]],
                       owner: Table[NodeId, int], root: Decl) =
  ## Every fn reachable from `root` over the recorded call edges: none may
  ## be a stub or hold a site the error policy was handed.
  var seen: HashSet[NodeId]
  var work = @[root]
  while work.len > 0:
    let d = work.pop()
    if d.id in seen: continue
    seen.incl d.id
    let i = owner.getOrDefault(d.id, -1)
    let path = mods[max(i, 0)].path
    if holdsStub(d): rejectInterrupt(path, d.span, root, "'" & d.name & "' is a stub")
    if d.fnBody == nil or i < 0: continue
    let bad = firstShortcut(d.fnBody)
    if bad != nil:
      rejectInterrupt(path, bad.span, root,
                      "an error is left to the error policy in '" & d.name & "'")
    failIfUndeliveredRaise(path, d, root)
    for c in fnCallees(mods[i].m, d.fnBody):
      if c.id notin seen: work.add c

proc checkInterruptCodeStrict(mods: seq[tuple[name, path: string, m: Module]]) =
  ## Owner ruling 2026-11-22: interrupt code is always strict and complete,
  ## whatever the application's policy. A fn reachable from an `[irq]`
  ## handler may hold no shortcut site (its error would reach `on unhandled`
  ## inside the interrupt) and may not be, or call, a stub. Walked after
  ## every module is checked, over the recorded call edges, by declaration
  ## id: the reachable set crosses modules.
  var owner = initTable[NodeId, int]()   # decl id -> index into mods
  var roots: seq[Decl]
  for i in 0 ..< mods.len:
    for d in mods[i].m.allDecls:
      if d == nil or d.kind != dkFn: continue
      owner[d.id] = i
      if emIrq in d.fnEffects: roots.add d
  for root in roots: walkFromInterrupt(mods, owner, root)

proc bindTarget(mods: seq[tuple[name, path: string, m: Module]], here: int,
                b: Decl): Decl =
  ## The fn a bind names: in the named module, or in the bind's own.
  let want = if b.bindModule == "": mods[here].name else: b.bindModule
  for (name, _, m) in mods:
    if name != want: continue
    for d in m.decls:
      if d != nil and d.kind == dkFn and d.name == b.bindFn: return d
  nil

proc failBind(path: string, b: Decl, dc: DiagCode, msg: string) =
  var err = newException(SemanticError, withCode(dc, msg))
  err.line = b.span.line
  err.col = b.span.col
  raise withModulePrefix(err, path)

proc recordBindQueue(target: Decl, b: Decl) =
  ## The `[stream]` events `target` raises take the bind's `queue:` (the
  ## largest, when several binds raise one event).
  if b.bindQueue <= 0: return
  var raises: seq[tuple[reg, ev: string, sp: Span, payload: Expr]]
  raisedEventsIn(target.fnBody, raises)
  for r in raises:
    let k = r.reg & "." & r.ev
    semLayer.eventQueues[k] = max(semLayer.eventQueues.getOrDefault(k, 0), b.bindQueue)

proc checkOneBind(mods: seq[tuple[name, path: string, m: Module]], i: int,
                  b: Decl, lines: var Table[string, Span],
                  fns: var Table[string, string]) =
  let path = mods[i].path
  let shown = (if b.bindModule == "": "" else: b.bindModule & ".") & b.bindFn
  let target = bindTarget(mods, i, b)
  if target == nil or emIrq notin target.fnEffects:
    failBind(path, b, dcBdNotIrq, "bind " & b.bindLine & ": '" & shown &
             (if target == nil: "' names no fn" else: "' is not declared `[irq]`") &
             " — a line runs an interrupt handler")
  if b.bindAs != "":
    failBind(path, b, dcBdChannelUnbuilt, "bind " & b.bindLine & " ... as " &
             b.bindAs & ": a channel per binding is ruled but not built yet")
  if b.bindLine in lines:
    failBind(path, b, dcBdLineTwice, "line " & b.bindLine &
             " is already bound at line " & $lines[b.bindLine].line)
  let key = b.bindModule & "." & b.bindFn
  if key in fns:
    failBind(path, b, dcBdFnTwice, "'" & shown & "' is already bound to " &
             fns[key] & "; one fn on two lines needs `as` channels (not built)")
  if b.bindPriority > 255 or (b.bindQueue != -1 and b.bindQueue < 1):
    failBind(path, b, dcBdSetting, "bind " & b.bindLine &
             ": priority is 0..255 and queue at least 1")
  lines[b.bindLine] = b.span
  fns[key] = b.bindLine
  recordBindQueue(target, b)

proc checkBinds(mods: seq[tuple[name, path: string, m: Module]]) =
  ## `bind LINE -> module.fn [priority: N, queue: N]` (owner ruling
  ## 2026-11-22): the fn is an `[irq]` fn, each line is bound once, each fn
  ## once (a channel per binding, `as Name`, is ruled but not built), and the
  ## settings are in range. Whether the board HAS the line is checked when
  ## building for it (TK-BD06): `tuck ch` knows no board.
  var lines = initTable[string, Span]()
  var fns = initTable[string, string]()
  for i in 0 ..< mods.len:
    for b in mods[i].m.decls:
      if b != nil and b.kind == dkBind: checkOneBind(mods, i, b, lines, fns)

proc checkBufferOverlap(mods: seq[tuple[name, path: string, m: Module]]) =
  ## TK-BF03: no two `at` buffers share a byte, program-wide.
  var placed: seq[tuple[lo, hi: uint64, name: string]]
  for (_, path, m) in mods:
    for d in m.decls:
      if d == nil or d.kind != dkBuffer or d.bufAt == "": continue
      let lo = parseBufferAddr(d.bufAt)
      let hi = lo + uint64(d.bufCount * max(bufferElemSize(d), 1))
      for p in placed:
        if lo < p.hi and p.lo < hi:
          var err = newException(SemanticError, withCode(dcBfOverlap,
            "buffer '" & d.name & "' at " & d.bufAt & " overlaps buffer '" &
            p.name & "'"))
          err.line = d.span.line
          err.col = d.span.col
          raise withModulePrefix(err, path)
      placed.add (lo, hi, d.name)

proc checkProgramOnce(mods: seq[tuple[name, path: string, m: Module]],
                      preSigs: Table[string, seq[SigInfo]]): seq[string] =
  ## Signatures are gathered across the whole program first, then each module
  ## is checked against what its imports export.
  resetResolution()  # one semantic layer per program
  checkErrCodeCollisions(mods)
  checkRegistry(mods)
  checkResources(mods)   # spec §7.4: kinds are program-wide, so this is too
  # The error policy (owner ruling 2026-11-22): one per APPLICATION. A site
  # in a finished module is strict; every other site follows the entry
  # module's policy, and its shortcuts are listed in the entry's SHORTCUTS
  # report under the module's name. Only the entry's list used to survive
  # this loop, so a library's shortcuts appeared in no report at all.
  let own = ownErrorPolicy(mods[^1].m)
  let entryPolicy = if own == "": "strict" else: own
  semLayer.programErrPolicy = entryPolicy
  semLayer.entryModule = mods[^1].m.id
  checkFinishedLibraries(mods)
  failIfStrictHoldsStubs(mods)
  noteInertPolicies(mods, entryPolicy)
  memberCalls = @[]
  ifaceMatches = @[]
  let sigs = collectProgramSigs(mods)
  moduleScopes.clear()
  noteTypeHomes(mods)
  for i in 0 ..< mods.len:
    let (name, path, m) = mods[i]
    let scope = importScopeFor(sigs, preSigs, name)
    moduleScopes[name] = ModuleScope(imports: sigs.importsByMod[name],
                                     bareOwner: scope.bareOwner)
    ifaceMatchModule = path
    warningPath = if i == mods.high: "" else: path
    let policy = if i == mods.high: ""
                 elif isFinishedModule(m): "strict"
                 else: entryPolicy
    let policyFrom = if i == mods.high or isFinishedModule(m): ""
                     else: mods[^1].name
    try:
      let sites = typecheckModule(m, scope.extern, scope.pending,
                                  scope.fnSigTypes, scope.groups, scope.bounds,
                                  scope.ambiguous, scope.bareOwner, policy,
                                  policyFrom)
      for s in sites:
        result.add(if i == mods.high: s else: name & "::" & s)
    except SemanticError as err:
      raise withModulePrefix(err, path)
  warningPath = ""
  checkInterruptCodeStrict(mods)
  checkBinds(mods)
  checkBufferOverlap(mods)

proc checkIfaceMatchesComplete(mods: seq[tuple[name, path: string, m: Module]]) =
  ## A match on an interface value covers every object that satisfies it,
  ## or ends in `| _ ->` (ruled 2026-09-28). Whole-program, after every
  ## module is checked: an object in any module may satisfy the interface
  ## (`satisfies` may be attached from outside), and each one is a value the
  ## match can be handed.
  if ifaceMatches.len == 0: return
  var real = initOrderedTable[ModuleId, Module]()
  for (_, _, m) in mods: real[m.id] = m
  for rec in ifaceMatches:
    if rec.catchAll: continue
    var missing: seq[string]
    for d in satisfiersOf(mods[^1].m, real, rec.iface):
      if d.name notin rec.covered: missing.add(d.name)
    if missing.len > 0:
      var err = newException(SemanticError,
        "Type Error: match on " & rec.iface & " is not exhaustive — missing " &
        missing.join(", ") & " (an arm for each object that satisfies " &
        rec.iface & ", or a catch-all `| _ ->`)")
      err.line = rec.span.line
      err.col = rec.span.col
      raise withModulePrefix(err, rec.modulePath)

proc selfRooted(res: Resolution, e: Expr): bool =
  ## Does `e` name `self` or a place inside it — `self.n`, `self.inner`, or
  ## a field written bare (an owner field, resolution.isOwnerField)?
  var r = assignRoot(e)
  # An element write goes THROUGH the place: `self.cells[i] = v` changes self
  # as surely as `self.cells = ...` does (issue #100). assignRoot stops at an
  # index on purpose, so peel the indexing here, where the question is "does
  # this change the object", not "which variable is written".
  while r != nil and r.kind == exkBracket:
    r = assignRoot(r.brReceiver)
  r != nil and r.kind == exkVar and (r.name == "self" or res.isOwnerField(r))

proc externWritesSelf(res: Resolution, n: Expr): bool =
  ## An extern that changes an argument in place (`[writes: items]`), given
  ## `self` or a field of it: `self.recs.setAt {..}` changes the object, and
  ## was not counted, so such a member took `self` by value and the write
  ## was lost (audit O1c).
  let c = if n.kind == exkCall: n else: res.call(n)
  if c == nil or c.kind != exkCall: return false
  let callee = res.declFor(c)
  if callee == nil: return false
  for param in callee.externWrites:
    if selfRooted(res, writtenArg(res, c, callee, param)): return true
  false

proc takesSelfField(n: Expr): bool =
  ## `@self.conn` hands over what the `?T` field holds, and leaves `none`
  ## there (lowering_handover): a write.
  n.kind == exkField and n.receiver != nil and n.receiver.kind == exkVar and
    n.receiver.name == "self" and n.receiver.handsOver

proc writesSelfDirectly(res: Resolution, fn: Decl): bool =
  ## Does member `fn`'s own body write its object: an assignment, an
  ## element write or a `..` chain on `self` or a field of it?
  for n in nodes(fn.fnBody):
    if n.kind == exkAssign and not n.isDecl and selfRooted(res, n.target):
      return true
    if n.kind == exkBracketAssign and selfRooted(res, n.brTarget): return true
    if n.kind == exkChain and selfRooted(res, n.base): return true
    if externWritesSelf(res, n) or n.takesSelfField: return true
  false

proc selfCallees(res: Resolution, objs: Table[string, Decl], fn: Decl): seq[Decl] =
  ## The members `fn` calls on `self` or on a field of it — each one that
  ## changes its object changes `fn`'s too.
  for n in nodes(fn.fnBody):
    let c = if n.kind == exkCall: n else: res.call(n)
    if c == nil or c.kind != exkCall or c.callee == nil or
       c.callee.kind != exkVar or c.args.len == 0: continue
    if not selfRooted(res, c.args[0]): continue
    let t = res.typeFor(c.args[0])
    if t == nil or t.kind != tkNamed or t.name notin objs: continue
    let mem = findObjectMember(objs[t.name], c.callee.name)
    if mem != nil: result.add mem

proc objectMembers(mods: seq[tuple[name, path: string, m: Module]]):
    (Table[string, Decl], seq[Decl]) =
  ## Every object by name (the first declaration of a name wins: an imported
  ## type's copy carries the original's ids), and every member with a body.
  for (name, path, m) in mods:
    for d in m.decls:
      if d == nil or d.kind != dkObject: continue
      if d.name notin result[0]: result[0][d.name] = d
      for mem in d.members():
        if mem != nil and mem.kind == dkFn and mem.fnBody != nil:
          result[1].add mem

proc closeOverCalls(writers: var HashSet[NodeId], members: seq[Decl],
                    callees: Table[NodeId, seq[Decl]]) =
  ## A member calling a writer on `self` is a writer — repeated until nothing
  ## is added, so a chain of members through any number of objects is
  ## followed.
  var changed = true
  while changed:
    changed = false
    for mem in members:
      if mem.id in writers: continue
      for c in callees[mem.id]:
        if c.id in writers:
          writers.incl mem.id
          changed = true
          break

proc copyWriters(writers: var HashSet[NodeId],
                 mods: seq[tuple[name, path: string, m: Module]],
                 objs: Table[string, Decl]) =
  ## An importer's copy of an object (modules.importedCopy) holds each member
  ## as a body-less signature under a fresh id; it changes `self` exactly
  ## when the original member does (R11, A25).
  for (name, path, m) in mods:
    for d in m.decls:
      if d == nil or d.kind != dkObject or not isImportedCopy(d) or
         d.name notin objs: continue
      for sig in d.objMembers:
        let orig = findObjectMember(objs[d.name], sig.name)
        if orig != nil and orig.id in writers: writers.incl sig.id

proc computeSelfWriters(mods: seq[tuple[name, path: string, m: Module]]): HashSet[NodeId] =
  ## Every object member that changes `self`: a direct write, or a call of
  ## such a member on `self` or on a field of it.
  let (objs, members) = objectMembers(mods)
  var callees = initTable[NodeId, seq[Decl]]()
  for mem in members:
    if writesSelfDirectly(semLayer, mem): result.incl mem.id
    callees[mem.id] = selfCallees(semLayer, objs, mem)
  closeOverCalls(result, members, callees)
  copyWriters(result, mods, objs)

proc callWritesSelf(call: MemberCall, writers: HashSet[NodeId],
                    mods: seq[tuple[name, path: string, m: Module]],
                    real: ModuleMap): bool =
  ## Does this call run a member that changes `self`? Through an interface
  ## value: when ANY satisfier's implementation of it does.
  if call.member != nil: return call.member.id in writers
  for d in satisfiersOf(mods[^1].m, real, call.iface):
    let mem = findObjectMember(d, implementingName(d, call.iface,
                                                   call.ifaceMember))
    if mem != nil and mem.id in writers: return true
  false

proc failSelfWrite(call: MemberCall, member: string) =
  ## The refusal, worded as the `..` and assignment refusals are.
  let (dc, msg) = case call.recvKind
    of rkParam:
      (dcTyParamMutation, "cannot call '" & member & "' on parameter '" &
       call.recvName & "' — '" & member & "' changes its object, and a " &
       "parameter is a value the caller owns, not a var. Fix: copy it " &
       "first (`var s = " & call.recvName & "`) and call it on the copy")
    of rkLet:
      (dcTyImmutable, "cannot call '" & member & "' on '" & call.recvName &
       "' — '" & member & "' changes its object, and '" & call.recvName &
       "' was declared with 'let'; use 'var'")
    of rkTemp:
      (dcTyImmutable, "cannot call '" & member & "' on a temporary value — '" &
       member & "' changes its object, and the change would be lost. Fix: " &
       "bind the value with `var` first")
    of rkVar: (dcNone, "")
  var err = newException(SemanticError, withCode(dc, msg))
  err.line = call.span.line
  err.col = call.span.col
  raise withModulePrefix(err, call.modulePath)

proc addHoistedWriters(mods: seq[tuple[name, path: string, m: Module]],
                       writers: var HashSet[NodeId]) =
  ## A satisfier whose data moved to a generated module (iface_hoist) is held
  ## by the interface's module as a shape-only copy with no bodies: it changes
  ## `self` exactly when its original does.
  for (_, _, m) in mods:
    for c in m.decls(dkObject):
      if not isImportedCopy(c) or c.hoistedTo == "": continue
      for (_, _, other) in mods:
        for o in other.decls(dkObject):
          if o.name != c.name or isImportedCopy(o) or o.hoistedTo == "": continue
          for mc in c.objMembers:
            let mo = findObjectMember(o, mc.name)
            if mo != nil and mo.id in writers and mc.id.isSet:
              writers.incl mc.id

proc checkUrgentPlacement(mods: seq[tuple[name, path: string, m: Module]]) =
  ## `[urgent]` (TK-AC13) only on an actor's `on` handler: the one thing that
  ## receives a message, so the one thing a message priority can mean.
  for (_, _, m) in mods:
    var handlers: seq[Decl]
    for a in m.decls(dkActor):
      for h in a.handlers:
        if h != nil and h.kind == dkFn and h.isOnHandler: handlers.add h
    for d in m.allDecls:
      if d != nil and d.kind == dkFn and d.isUrgent and d notin handlers and
         d.origin == NoModule:
        fail(dcAcUrgentPlace, "'" & d.name & "' is marked [urgent], which " &
             "only an actor's `on` handler may be: it is a message that " &
             "jumps the actor's queue. Fix: remove [urgent]", d.span)

proc unregisteredIn(m: Module, d: Decl, seen: HashSet[(int, int)]): seq[string] =
  ## The member calls of one body that `memberCalls` does not hold.
  for n in d.fnBody.nodes:
    let c = if n.kind == exkCall: n else: semLayer.call(n)
    if c == nil or c.kind != exkCall or memberCallDecl(semLayer, m, c) == nil:
      continue
    if c.args.len == 0 or c.args[0] == nil or c.args[0].kind == exkStruct: continue
    if (c.span.line, c.span.col) notin seen and (n.span.line, n.span.col) notin seen:
      result.add nameOf(m.id) & ":" & $c.span.line & ":" & $c.span.col &
                 " calls member '" & c.callee.name & "' unregistered"

proc unregisteredMemberCalls(mods: seq[tuple[name, path: string, m: Module]]): seq[string] =
  ## Every call that reaches an object member through a receiver VALUE is one
  ## checkSelfWrites must judge, so it must be in `memberCalls`. A spelling
  ## that built the call without registering it (`c.bump` in value position,
  ## audit O5) let a self-writing member run on a `let`. Chain steps are
  ## judged by `..`'s own rule (failIfMutatingLet) and are not asked here.
  var seen: HashSet[(int, int)]
  for mc in memberCalls: seen.incl (mc.span.line, mc.span.col)
  for (_, _, m) in mods:
    for d in m.allDecls:
      if d != nil and d.kind in {dkFn, dkTask} and d.fnBody != nil and
         not isImportedCopy(d):
        result.add unregisteredIn(m, d, seen)

proc checkSelfWrites(mods: seq[tuple[name, path: string, m: Module]]) =
  ## A member that changes its object may be called on a `var` only — never
  ## on a parameter or a `let` (ruled 2026-09-28: a parameter is immutable
  ## like a `let`; values, not references) nor on a temporary. The same
  ## rule `..` and assignment already keep (TK-TY15, TK-TY13); a member call
  ## was the one door left open. Whole-program, after every body is checked:
  ## whether a member writes `self` can depend on members in other modules.
  ## The answer is kept on the semantic layer for the backends: a member
  ## that only reads takes `self` by value.
  # Invariant: the list judged below is complete (see unregisteredMemberCalls).
  report("member calls", unregisteredMemberCalls(mods))
  var writers = computeSelfWriters(mods)
  addHoistedWriters(mods, writers)
  semLayer.selfWriters = writers
  var real = initOrderedTable[ModuleId, Module]()
  for (_, _, m) in mods: real[m.id] = m
  for call in memberCalls:
    if call.recvKind == rkVar: continue
    if not callWritesSelf(call, writers, mods, real): continue
    failSelfWrite(call, if call.member != nil: call.member.name
                        else: call.ifaceMember)

const MaxExpansionRounds = 16
  ## Rounds of interface-bounded generic expansion (iface_generics) before
  ## the checker gives up: each round expands the calls one more level of
  ## generic-calls-generic deep, so only a type that grows without end — a
  ## fn calling itself on a bigger type — needs more.

proc checkMerging(mods: var seq[tuple[name, path: string, m: Module]],
                  preSigs: Table[string, seq[SigInfo]]): seq[string] =
  ## One check round, begun again each time two types turn out to be one
  ## (type_merge): the merge renames through the whole program, and nothing
  ## the interrupted round decided is kept (`resetResolution`).
  while true:
    try:
      return checkProgramOnce(mods, preSigs)
    except TypesMatch as pair:
      if not mergeTypes(mods, preSigs, pair):
        fail("Type Error: " & pair.a & " and " & pair.b & " match, but one is " &
             "declared in a module this check reads by its signatures only. " &
             "Fix: use one of them", Span(line: 1, col: 1))
      for (name, path, m) in mods: fillIds(m)

proc typecheckExpanding*(mods: var seq[tuple[name, path: string, m: Module]],
                         preSigs = initTable[string, seq[SigInfo]]()): seq[string] {.discardable.} =
  ## Check the whole program. When it calls a fn bounded by an interface
  ## (`fn join[T: AudioSource]`), each call is pointed at a clone of the fn
  ## for its object type and the program is checked AGAIN, until a round
  ## expands nothing; then the generic originals are dropped
  ## (iface_generics). A program with no such fn is checked exactly once.
  ##
  ## `var`: expansion adds and drops declarations, and `Module` is a value —
  ## the caller must see the module lists this leaves.
  cloneReach.clear()
  result = checkMerging(mods, preSigs)
  var rounds = 0
  while true:
    var expanded = false
    var scopes: Scopes
    for name, sc in moduleScopes: scopes[name] = sc.bareOwner
    for i in 0 ..< mods.len:
      try:
        if expandIfaceGenerics(semLayer, mods, i, scopes): expanded = true
      except SemanticError as err:
        raise withModulePrefix(err, mods[i].path)
    if not expanded: break
    inc rounds
    if rounds > MaxExpansionRounds:
      fail("Type Error: expanding interface-bounded generic fns did not " &
           "settle after " & $MaxExpansionRounds & " rounds — a fn calls " &
           "itself (or another) on a type that keeps growing",
           Span(line: 1, col: 1))
    for (name, path, m) in mods: fillIds(m)
    result = checkMerging(mods, preSigs)
  for i in 0 ..< mods.len: dropIfaceGenerics(mods[i].m)
  checkIfaceMatchesComplete(mods)
  checkSelfWrites(mods)
  checkUrgentPlacement(mods)

proc typecheckProgram*(mods: seq[tuple[name, path: string, m: Module]],
                       preSigs = initTable[string, seq[SigInfo]]()): seq[string] {.discardable.} =
  ## `typecheckExpanding` on a copy of the module list, for a caller that
  ## emits nothing afterwards (the benches). The driver uses
  ## `typecheckExpanding`, since it must emit the expanded declarations.
  var copy = mods
  typecheckExpanding(copy, preSigs)