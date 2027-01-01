# compiler/codegen_common.nim
#
# Small helpers that were copy-pasted byte-for-byte into the backends
# (compiler/codegen/nim, odin, d) because each backend's context type is
# different (CodegenCtx, OdinCodegenCtx, DCodegenCtx) but the logic only ever
# touched fields every context carries (`module`, `res`). Written out here
# once — taking those fields directly, or the ctx generically together with
# the backend's own genExpr (explodeRecordArg) — so the backends can't drift
# apart on questions that have nothing to do with which language is emitted.
#
# THE TEST FOR BELONGING HERE: is it a QUERY or an EMITTER? A query asks the
# tree a question and returns data — satisfiersOf ("which objects satisfy this
# contract"), recordFieldNames, isCompositionEntry. The answer is the same
# whichever language is being printed, so it belongs here.
#
# An emitter interleaves that traversal with syntax — composeInto and
# genObjectDecl walk the same decls in the same order in both backends, but
# each line they build is target-specific and each calls back into its own
# backend's emitters. Those stay duplicated on purpose; see nim_expr.nim's
# header: share the logic, never share the syntax.
#
# Sits below both backends in the dependency DAG, alongside ast_query and
# lowering — it imports those and nothing that imports either codegen module.
import resolution
from actor_mode import actorPolicy, amPool
from handover_types import recordFields
from concurrency import concurrencyMode, cmStackless
import ast, lowering, ast_query, ast_ops, strutils, sets, tables, options, algorithm
import ./ast_query
import twin_shape
import parser_stringify   # an invariant message prints the predicate as written
import call_args
export call_args
import name_prefix
import run_target
export run_target.metalBuild, run_target.kernelBuild, run_target.bareBuild
export twin_shape

const TagField* = "tuckTag"
  ## The discriminator an actor's message envelope and a registry's event type
  ## carry. NOT `kind`: those two are the only generated types that flatten
  ## user payload fields in beside a field of codegen's own, so a handler
  ## taking `{kind: NalKind}` — the ordinary name for tagged data — emitted
  ## `kind` twice and every backend refused it while `tuck ch` said OK.
  ##
  ## Moving Tuck's own name is the fix rather than reserving the user's:
  ## nothing in Tuck source ever reads this field, so it is internal, and the
  ## author keeps the name they wrote. A sum type is unaffected and keeps
  ## `kind` — its payloads are namespaced per variant, so they never sit
  ## beside the tag.
  ##
  ## `tuckTag` is not collision-PROOF (an author may still write a field of
  ## that name), so `failIfHostKeyword` refuses it at the declaration, the
  ## same way it refuses a host keyword.

const DefaultEventQueue* = 8
  ## The `[stream]` queue of an event no `bind` sizes (raised from normal
  ## code, or by a bound fn whose bind gives no `queue:`).

var debugLineTags* = false
  ## `--debug-lines` on an Odin or D build: each statement's first generated
  ## line ends `// @tuck N`, its Tuck line, and the file ends naming its Tuck
  ## source. A check's PANIC names the generated file and line it failed at,
  ## and `tuck sim` reads the Tuck line there (Nim says it in DWARF instead).

proc tagTuckLine*(code: string, line: int): string =
  ## `code` with its first line tagged with Tuck line `line`.
  if not debugLineTags or line <= 0 or code == "": return code
  let nl = code.find('\n')
  if nl < 0: code & "  // @tuck " & $line
  else: code[0 ..< nl] & "  // @tuck " & $line & code[nl .. ^1]

proc tuckSourceTrailer*(path: string): string =
  ## The last line of a generated file under --debug-lines: its Tuck source.
  if not debugLineTags or path == "": "" else: "\n// @tuck-source " & path & "\n"

proc assignInvariantOwner*(res: Resolution, e: Expr): string =
  ## The TYPE NAME whose invariants an assignment must re-check, or "" when
  ## there are none to check. Shared by the three backends so a mutation site
  ## cannot validate on one and stay silent on another — which is exactly how
  ## the assignment form came to differ from the `..` chain form.
  ##
  ## Only a FIELD assignment mutates a value someone else can still see;
  ## rebinding a whole var (`t = ...`) is a construction and validates where
  ## it is built.
  if e == nil or e.target == nil or e.target.kind != exkField: return ""
  if e.target.receiver == nil: return ""
  # A `..` chain's step: the chain validates once, when it ends (exkValidate).
  if e.inChain: return ""
  let t = res.typeFor(e.target.receiver)
  if t == nil or t.kind != tkNamed: return ""
  t.name

proc sumPayloadType*(sumName, variantName: string): string =
  ## The object type a payload-carrying variant's fields live in (Nim).
  sumName & "_" & variantName

proc sumPayloadField*(variantName: string): string =
  ## The struct/object field a payload variant's data sits in.
  ##
  ## It was the variant name lowercased, which is an identifier the AUTHOR did
  ## not write and cannot see — so when it collided with a host keyword the
  ## report named generated code. `| Block({...})` emitted `of Block: block*:`
  ## and Nim answered "identifier expected, but got 'keyword block'". Every
  ## realistic AST or IR type has a variant called Block, If, Case, Var or
  ## Return, so this was waiting for the first tree anyone wrote.
  ##
  ## Spelled as a `variant` name (name_prefix.nim), for the reason every other
  ## generated name is: it must not be able to collide with anything in the
  ## target language. Shared by the declaration site and every read site in
  ## both backends that carry one — Odin has no such field, it binds the
  ## union member directly.
  prefixed(variantName.toLowerAscii(), nkVariant)

type
  SumFieldRead* = object
    ## Where a payload-sum field access finds its field.
    sum*: string       ## the sum type; "" when the access is not one
    owner*: string     ## the one variant that has it, or
    accessor*: string  ## the generated accessor that asks the live variant

proc sumFieldRead*(res: Resolution, m: Module, e: Expr,
                   narrowed = ""): SumFieldRead =
  ## `c.link` on a payload sum: the checker recorded which variants `c` can be
  ## in here (resolution.payloadOwnersOf). One is read directly, several through
  ## the accessor. A node a pass built has no record: the arm's variant
  ## (`narrowed`) decides, else the first to declare the name.
  let sum = payloadSumTypeName(m, res.typeFor(e.receiver))
  if sum == "": return
  let owners = res.payloadOwnersOf(e)
  if owners.len > 1:
    for f in sharedFields(m.findDecl(dkType, sum).typeBody):
      if f.name == e.fieldName and owners[0] in f.owners:
        return SumFieldRead(sum: sum, accessor: sharedAccessor(sum, f))
  let owner = if owners.len > 0: owners[0]
              elif narrowed != "": narrowed
              else: variantOwningField(m, sum, e.fieldName)
  if owner != "": result = SumFieldRead(sum: sum, owner: owner)

proc invariantCondLit*(cond: Expr): string =
  ## A violated invariant's condition, as the string literal every backend's
  ## `tuckInvariantFailed` reports it by: the predicate as WRITTEN, so the
  ## message is one text on every backend (it was each host's emitted code:
  ## `-f32(273.15)` on Odin, `-273.15'f32` on Nim). `"` shown as `'` (the
  ## message quotes nothing), anything else escaped for the host.
  let text = writtenSpelling(cond.toString)
  "\"" & escapeStringLit(text.replace("\"", "'")) & "\""

proc invariantTypeLit*(name: string): string =
  ## The type a violated invariant belongs to, by its Tuck name.
  "\"" & writtenSpelling(name) & "\""

proc poolOpProc*(op: PoolOpKind): string =
  ## The runtime proc a pool operation calls — one name in all three
  ## runtimes, taking the pool first and then the op's args in order. Each
  ## backend prints the call in its own syntax (Odin passes the pool by
  ## pointer, D by `ref`); which proc is not theirs to decide.
  case op
  of poAcquire: "tuckPoolAcquire"
  of poRelease: "tuckPoolRelease"
  of poRead: "tuckPoolRead"
  of poWrite: "tuckPoolWrite"
  of poAddr: "tuckPoolAddr"
  of poAddress: "tuckPoolAddress"

proc slabCellValue*(slab, r: string, rt = ""): string =
  ## The value in the cell `r` names, through the runtime's checked
  ## `tuckSlabCell` — a read and a write alike (lowering_slab, `get`, `set`).
  rt & "tuckSlabCell(" & slab & ", " & r & ").value"

proc heldValue*(table, h: string, rt = ""): string =
  ## The object a resource handle names, in its kind's table: checked, a read and
  ## a write alike.
  rt & "resourceRow(" & table & ", " & h & ").value"

proc slabOpCall*(op: SlabOpKind, slab, arg, value: string, rt = "",
                 newProc = "tuckSlabNew"): string =
  ## A slab operation on the runtime's `tuckSlab*` procs, one family in all
  ## three runtimes. `slab` is the storage as the backend passes it (`Nodes`,
  ## `&Nodes`), `rt` the runtime's qualifier, `newProc` the proc that fills
  ## a cell (Odin's fixed slab has its own: its `new` may find no room).
  case op
  of soNew: rt & newProc & "(" & slab & ", " & value & ")"
  of soFree: rt & "tuckSlabFree(" & slab & ", " & arg & ")"
  of soLive: rt & "tuckSlabLive(" & slab & ", " & arg & ")"
  of soReset: rt & "tuckSlabReset(" & slab & ")"
  of soCount: rt & "tuckSlabCount(" & slab & ")"
  of soGet: slabCellValue(slab, arg, rt)
  of soSet: slabCellValue(slab, arg, rt) & " = " & value

const SlabsReleaseProc* = "tuckSlabsRelease"
  ## Odin: each module's proc that hands its slabs back at exit under
  ## TUCK_TRACK (odin_resources.genOdinSlabsRelease).

const UnhandledHandlerName* = "tuck_unhandled"

proc isPolicyEntry*(res: Resolution, m: Module): bool =
  ## Is `m` the application, whose `on unhandled` handler the program uses?
  ## True when no whole-program check recorded an entry, so a module emitted
  ## on its own keeps its own handler, as before the 2026-11-22 ruling.
  res.programErrPolicy == "" or m.id == res.entryModule

proc stubCallArgs*(name: string, plan: PendingPlan): string =
  ## The runtime's `tuckPending(NAME, ROUTE, STOP)`: print the stub's name,
  ## hand it to the `on unhandled` handler, stop the program. The same
  ## arguments on every backend.
  "\"" & name & "\", " & $(plan in {ppRoute, ppRouteStop}) & ", " &
    $(plan in {ppStop, ppRouteStop})

proc pendingStmt*(e: Expr, rtPrefix, noop: string): string =
  ## A `...`: the runtime's stub call inside a fn body, `noop` outside one.
  if e.stubFn == "": noop
  else: rtPrefix & "tuckPending(" & stubCallArgs(e.stubFn, e.stubPlan) & ")"

type StubGives* = enum
  ## What a stub that goes on hands its caller.
  sgNothing, sgMadeUp, sgError, sgAbsent

proc stubGives*(d: Decl): StubGives =
  ## `!T` gives `Error.NotImplemented`, `?T` is absent, and any other value is
  ## the type's zero (warned about at the check, TK-PO05). A `--mock` stub
  ## stands in for a call that worked: its value is always the zero.
  let t = d.fnReturnType
  if t == nil or (t.kind == tkNamed and t.name in ["void", "unit"]): return sgNothing
  if d.isMocked or t.kind != tkApp or t.base == nil or t.base.kind != tkNamed: return sgMadeUp
  case t.base.name
  of "!", "!?": sgError
  of "?": sgAbsent
  else: sgMadeUp

proc unhandledCallee*(res: Resolution, m: Module, rtPrefix: string): string =
  ## What a shortcut site calls. The application's own sites call its
  ## handler directly; a partial library's go through the runtime's hook,
  ## because a library cannot import the application that registered it.
  result = if isPolicyEntry(res, m): UnhandledHandlerName
           else: rtPrefix & "tuckRouteUnhandled"
  ## The generated proc every dropped fallible result reports through (spec
  ## 4.9), and the one each backend declares. A compiler-made name, so it
  ## lives outside the `tuckˑ` space user names are mangled into and cannot
  ## meet one. Nim and Odin spelled it as a literal while D mangled
  ## "unhandled" to reach the same text; one constant now.

proc absentCapable*(t: Type): bool =
  ## Does this fn's declared return type admit `tsAbsent` — `?T` or `!?T`? A
  ## plain `!T` has no absence, only Ok/Err, so a bare `return` there means
  ## success with a zero value, not "nothing to report".
  t != nil and t.kind == tkApp and t.base != nil and t.base.kind == tkNamed and
    t.base.name in ["?", "!?"] and t.args.len == 1

proc collectHandlers*(d: Decl): seq[ActorMsgHandler] =
  ## An actor's message handlers, from both spellings.
  ##
  ## The two forms are the same thing to a backend: `on add({n: int}): ...` and
  ## an `| add -> {n: int}: ...` arm both declare a message named add with that
  ## binding. Walking only dkFn — which the Odin backend did at five separate
  ## sites — made every `on select` actor look like an actor with NO handlers.
  for h in d.handlers:
    if h.kind == dkFn and h.isOnHandler:
      result.add(ActorMsgHandler(name: h.name, params: h.fnParams,
                                 body: h.fnBody))
    elif h.kind == dkSelect:
      for arm in h.selectArms:
        result.add(ActorMsgHandler(name: arm.source, params: arm.binding,
                                   body: arm.body))

proc isActorTemplate*(d: Decl): bool =
  ## An exported generic actor — `public: Box[T]`. It survives generic_actors
  ## (an importer must be able to instantiate it) and the checker exempts it
  ## from TK-TY28 for the same reason, so it is the ONE actor that reaches
  ## codegen still carrying a type parameter.
  ##
  ## It must not be emitted. A template is not a declaration: its fields name a
  ## parameter, so emitting one produces `last*: T` with T declared nowhere —
  ## the exact bug #18 was about, arriving by the export path instead. The
  ## importer's own expansion emits the concrete actors.
  d != nil and d.kind == dkActor and d.actorGenerics.len > 0

proc actorHasMessages*(d: Decl): bool =
  ## Whether this actor has anything to receive. A specimen actor
  ## (`actor X: ...`) has no handlers, so it gets no envelope
  ## type, no mailbox and no drain — and the entry point must not try to start
  ## one.
  ##
  ## Here rather than in one backend because ALL FOUR sites must ask the same
  ## question: the three entry-point builders (tuck.nim's Nim prologue,
  ## runtimeUsers for Odin, genDDaemons for D) and the three genActor bodies.
  ## Only D asked it; Nim and Odin re-derived "every dkActor" and so emitted a
  ## call to a registerActor/drain proc their own genActor had declined to
  ## define (issue #61).
  if isActorTemplate(d): return false   # nothing to start: it is not emitted
  collectHandlers(d).len > 0

proc actorQueueSize*(m: Module, d: Decl): string =
  ## The `[queue: N]` attribute, or the default mailbox size.
  ##
  ## Emits the NUMBER, not the source text. `[queue: Fan]` used to emit the
  ## bare name `Fan` while the const itself emitted as `tuck_Fan`, so every
  ## backend failed with "undeclared identifier" — and a name here would raise
  ## a mangling question that a resolved integer simply does not have. The
  ## checker has already refused anything constIntOf cannot answer
  ## (typecheck.checkActorQueue), so the fallback is unreachable for a checked
  ## program.
  result = "8"
  for attr in d.attrs:
    if attr.name != "queue": continue
    let n = constIntOf(m, attr.value)
    return if n.isSome: $n.get else: attr.value

type
  OnFull* = enum
    ## What the send that finds an actor's mailbox full does (R6, ruled
    ## 2026-09-28): the program picks, per actor, `[on_full: ...]`.
    ofWait = "wait"       ## wait for room — the default
    ofDrop = "drop"       ## lose the message, as every send once did
    ofAssert = "assert"   ## stop the program, naming the actor

proc actorOnFull*(d: Decl): OnFull =
  ## The actor's `[on_full: ...]`, or `wait` when it names none. The checker
  ## has refused any other word (TK-AC06), so the fallback is reached only
  ## for an unchecked tree.
  result = ofWait
  if d == nil: return
  for attr in d.attrs:
    if attr.name != "on_full": continue
    for p in OnFull:
      if $p == attr.value: return p

const UrgentMailbox* = "urgent"
  ## The second mailbox of an actor with an `[urgent]` handler. A field of the
  ## emitted state, named by a reserved word so no actor field can collide.

proc actorHasUrgent*(d: Decl): bool =
  ## Does the actor take any message `[urgent]`? Only then does it carry the
  ## second mailbox, so an actor without one costs exactly what it did.
  if d == nil or d.kind != dkActor: return false
  for h in d.handlers:
    if h != nil and h.kind == dkFn and h.isOnHandler and h.isUrgent: return true

proc urgentSend*(d: Decl, handler: string): bool =
  ## Is a send of `handler` to actor `d` an urgent one?
  if d == nil or d.kind != dkActor: return false
  for h in d.handlers:
    if h != nil and h.kind == dkFn and h.isOnHandler and h.name == handler:
      return h.isUrgent

proc actorLabel*(d: Decl, fallback: string): string =
  ## The actor's name as its author wrote it, for a runtime message.
  if d == nil: fallback else: writtenName(d)

proc slabLabel*(d: Decl): string =
  ## A slab's name in the runtime's messages: as written, or for an arena's
  ## slab, the arena's (`TUCK SLAB [Frame]: stale reference ...`).
  if d.slabArena != "": d.slabArena
  else: actorLabel(d, d.name)

proc arenaOfSlab*(m: Module, real: ModuleMap, slab: Decl): Decl =
  ## The arena `slab` is the slab of for one element type, or nil.
  if slab == nil or slab.slabArena == "": return nil
  for _, asked in inScope(m, real):
    for d in asked.decls(dkArena):
      if writtenName(d) == slab.slabArena: return d

proc slabsOfArena*(m: Module, arena: Decl): seq[Decl] =
  ## An arena's slabs, one per element type its `new`s name — the checker
  ## made them and the driver put them in the arena's module.
  for d in m.decls(dkSlab):
    if d.slabArena == writtenName(arena): result.add d

proc arenaResetProc*(arena: string): string =
  ## Each arena's generated reset: every slab of it, and its budget.
  arena & "_reset"

proc actorDeclNamed*(m: Module, real: ModuleMap, name: string): Decl =
  ## The actor a send names, declared in this module or one it imports.
  for d in m.decls:
    if d != nil and d.kind == dkActor and (d.name == name or writtenName(d) == name):
      return d
  for other in real.values:
    if other == m: continue
    for d in other.decls:
      if d != nil and d.kind == dkActor and (d.name == name or writtenName(d) == name):
        return d

proc payloadSumVariant*(m: Module, typeName, variantName: string): Option[VariantDef] =
  ## The named variant of a PAYLOAD-carrying sum type. None when there is no
  ## such type, it carries no payload anywhere, or it has no such variant —
  ## all three mean "not a variant construction", and the caller falls through
  ## to plain emission.
  ##
  ## Both backends' sumVariantCtor opened with this same scan-and-precondition
  ## before diverging on how a variant is spelled. VariantDef is a value
  ## object, so this is an Option rather than a nillable ref.
  for d in m.decls:
    if d != nil and d.kind == dkType and d.name == typeName and
       d.typeBody != nil and d.typeBody.kind == tkSum:
      if not sumHasPayload(d.typeBody): return none(VariantDef)
      for v in d.typeBody.variants:
        if v.name == variantName: return some(v)
  none(VariantDef)

proc allowedTransitions*(body: Type, fromVariant: string): seq[string] =
  ## Which variants `fromVariant` may transition to, per the declared table.
  ## Data only — Nim spells the result `to in {a, b}` and Odin
  ## `to == .a || to == .b`.
  if body == nil: return @[]
  for tr in body.transitions:
    if tr.`from` == fromVariant: result.add(tr.to)

proc resolveWrapNames*(m: Module, iface, objName: string): tuple[iface, obj: string] =
  ## Map an (interface, object) pair from the names the CHECKER recorded to the
  ## names being EMITTED. Mangling renames decls but the wrap was recorded
  ## before that, so both backends re-resolved through sourceName here — the
  ## only two places either backend reads sourceName, which is exactly how they
  ## would drift apart if mangling changed.
  result = (iface: iface, obj: objName)
  for d in m.decls:
    if d == nil: continue
    let src = if d.sourceName.isSome: d.sourceName.get else: d.name
    if d.kind == dkInterface and src == iface: result.iface = d.name
    if d.kind == dkObject and src == objName: result.obj = d.name


proc runsActor*(d: Decl): bool =
  ## Is `d` an actor DECLARED here that has a drain to start? An importer's
  ## copy of an imported actor (A32) is not: its origin starts it.
  d != nil and d.kind == dkActor and not isImportedCopy(d) and actorHasMessages(d)

proc hasRunningActors*(m: Module): bool =
  ## Does this module declare an actor that actually runs? The same question
  ## the three entry builders ask before emitting the boot and the exit drain,
  ## asked once — a hand-rolled loop in each is how #61 happened.
  for d in m.decls:
    if runsActor(d): return true
  false

const ActorsBootProc* = "tuckActorsBoot"
  ## What an imported module's package exports for the entry point to call: it
  ## sets the module's actors' starting fields and starts their drains, which
  ## the entry cannot do itself — the drain and the slot live in that package
  ## (A18, A32). The slab release (`SlabsReleaseProc`) is the same shape.

proc actorBootModules*(m: Module, real: ModuleMap): seq[ModuleId] =
  ## The other modules of the program that declare a running actor, by name.
  for id, other in real:
    if other.id != m.id and hasRunningActors(other): result.add id
  result.sort(cmpByName)

proc programRunsActors*(m: Module, real: ModuleMap): bool =
  ## Does any module of the program, this one included, run an actor?
  hasRunningActors(m) or actorBootModules(m, real).len > 0

iterator programActors*(m: Module, real: ModuleMap): (Module, Decl) =
  ## Every actor of the program, with the module that declares it: `m`'s
  ## first, then the other modules' (#298).
  for d in m.decls(dkActor):
    if not isImportedCopy(d): yield (m, d)
  for id in actorBootModules(m, real):
    for d in real[id].decls(dkActor):
      if not isImportedCopy(d): yield (real[id], d)

proc callsExtern(res: Resolution, m: Module, name: string): bool =
  for body in m.bodies:
    for e in body.nodes:
      let d = res.calleeDecl(m, e)
      if d != nil and d.isExtern and name in [d.name, d.externEmit]: return true

proc awaitsSignals*(res: Resolution, m: Module, real: ModuleMap): bool =
  ## Does the program take signals as values (`sys::watchSignal`)? The kernel
  ## gives a signal to any thread that does not block it, and there it ends the
  ## process: so in such a program every thread the runtime starts blocks them
  ## all (A352). In another they do not, because a child process inherits it.
  result = res.callsExtern(m, "watchSignal")
  for id, other in real:
    if result: return
    result = other.id != m.id and res.callsExtern(other, "watchSignal")

const AwaitSignalsProc* = "tuckAwaitSignals"

proc actorSlotName*(actorType: string): string =
  ## The runtime handle for an actor's thread, named <type>Slot. `Actor.waitUntil`
  ## names the actor at the call site and the emitted call hands the predicate
  ## to THIS, so the handle has to be reachable by name from anywhere the actor
  ## is visible — same reason, and same shape, as the singleton below.
  if actorType.len == 0: return "actorSlot"
  actorType[0].toLowerAscii() & actorType[1..^1] & "Slot"

proc actorSingletonName*(actorType: string): string =
  ## An actor is a global singleton (spec §9): one instance per declared
  ## type, named <type>Singleton. genActor emits it; sends target it.
  if actorType.len == 0: return "actorSingleton"
  actorType[0].toLowerAscii() & actorType[1..^1] & "Singleton"

proc namesType(d: Decl, typeName: string): bool =
  ## Does this decl name that type? Matches either spelling: callers may hold
  ## the emitted name or the one the user wrote, and after mangling those
  ## differ.
  d != nil and d.kind == dkType and
    (d.name == typeName or d.writtenName == typeName)

proc declOf(module: Module, typeName: string): Decl =
  ## The type decl named `typeName` in this module, or nil if there isn't one.
  for d in module.decls:
    if namesType(d, typeName): return d
  nil

proc originModuleOf(module: Module, moduleName, enumName: string): string =
  ## Which module "owns" this enum, for namespacing its error ids —
  ## the enum's origin module if imported, else the current module. The name,
  ## because it is hashed into the error id.
  let d = declOf(module, enumName)
  if d != nil and d.origin != NoModule: nameOf(d.origin) else: moduleName

proc formatErrId(origin, enumName, variant: string): string =
  ## Error ids hash over "module/Enum.Variant" (spec: namespaced so two
  ## modules' same-named enum variants don't collide).
  origin & "/" & enumName & "." & variant

proc errNameFor*(module: Module, moduleName, enumName, variant: string): string =
  ## The namespaced error id for one variant of a (possibly imported) enum.
  formatErrId(originModuleOf(module, moduleName, enumName), enumName, variant)

# The built-in members every actor answers, as the checker registered them
# (`collectSigs` / `collectHeartbeatSigs`) -> the runtime proc each backend
# prints. One table, so the three backends cannot disagree about which member
# calls reach the actor's slot.
const ActorMembers* = {
  actorBuiltin("waitUntil"): "tuckWaitOn",
  actorBuiltin("pingUs"): "tuckPingUs",
  actorBuiltin("alive"): "tuckAlive",
  AskField: "tuckAsk"}.toTable

proc actorMemberRt*(e: Expr): string =
  ## `Actor.waitUntil {pred: :p}`, `Actor.pingUs {withinMs: n}`, as the
  ## checker rewrote them: `member(<actorRef>, arg)`. The runtime proc that
  ## takes the actor's slot, or "" when `e` is not such a call. Every backend
  ## prints it as `rt(<Actor>Slot, arg)`.
  if e == nil or e.kind != exkCall or e.callee == nil or
     e.callee.kind != exkVar or e.args.len < 2 or e.args[0] == nil or
     e.args[0].kind != exkActorRef: return ""
  ActorMembers.getOrDefault(e.callee.name)

proc actorMemberReads*(e: Expr): string =
  ## The last arguments of a `waitUntil`: `, "Log"` for each other actor its
  ## predicate reads (actor_watch). String literals are one spelling on all
  ## three backends, and each runtime takes any number of them.
  for name in e.args[0].refReads: result.add ", \"" & name & "\""

proc actorStartName*(d: Decl): string =
  ## The last argument an actor is started with: `, "Log"`, only when some
  ## other actor's `waitUntil` predicate reads it.
  if d != nil and d.actorWatched: ", \"" & d.writtenName & "\"" else: ""

proc msgVariantName*(handlerName: string): string =
  ## The message-enum tag a handler receives on — `msgAdd` for `on add`. The
  ## envelope and the send helpers must agree on it, on every backend.
  "msg" & handlerName.capitalize()

proc mainDecl*(m: Module): Decl =
  ## The module's `fn main`, mangled (`tuck_fn_main`), or nil. A pending one
  ## does not count: there is no body to run.
  let tuckMain = prefixed("main", nkFn)
  for d in m.decls:
    if d != nil and d.kind == dkFn and d.name == tuckMain and not d.isPending:
      return d
  nil

template freshName*(ctx: untyped, tag: string): string =
  ## A fresh emitted name: `tag` and the ctx's next temp number. Every
  ## backend's ctx has a `tmpCounter`; the bump-then-glue pair was written out
  ## at each site that needed a temp.
  (inc ctx.tmpCounter; tag & $ctx.tmpCounter)

proc isInputRef*(e: Expr, params: seq[FieldDef]): bool =
  ## A bare `input` inside a body that has params: the whole incoming
  ## payload, which each backend rebuilds from the params.
  e != nil and e.kind == exkVar and e.name == "input" and params.len > 0

proc isInputField*(e: Expr, params: seq[FieldDef]): bool =
  ## `input.x` — which IS the param `x`.
  e.kind == exkField and isInputRef(e.receiver, params)

proc hasBracketBase*(e: Expr): bool =
  ## Is this a place rooted at an index (`xs[i]`, `xs[i].f.g`)?
  if e == nil: return false
  case e.kind
  of exkBracket: true
  of exkField: hasBracketBase(e.receiver)
  else: false

proc storesInNested*(res: Resolution, e: Expr): bool =
  ## Is `e` a store `xs[i].ys[j] = v`, whose container is itself reached through
  ## an index? The runtime's setter changes the container, so it is handed the
  ## place, not the copy that reading `xs[i]` makes.
  e.kind == exkBracketAssign and hasBracketBase(e.brTarget.brReceiver) and
    res.hasCall(e) and res.call(e).callee.kind == exkVar and
    res.call(e).callee.name in ["tuckSetAt", "tuckArraySetAt"]

proc paramFields*(d: Decl): seq[FieldDef] =
  ## A fn's parameters as the field list `input` rebuilds them from.
  for p in d.fnParams:
    result.add FieldDef(name: p.name, typ: p.typ, span: p.span)

proc isLenOnSized*(res: Resolution, e: Expr): bool =
  ## `.len` on a value whose length is the target's own (a string, a Seq, a
  ## fixed array) — every backend prints it as its length builtin, not a
  ## field read.
  if e.fieldName != "len" or e.receiver == nil: return false
  let rt = res.typeFor(e.receiver)
  if rt == nil: return false
  if rt.kind == tkNamed and rt.name in ["str", "string"]: return true
  seqElem(rt) != nil or isFixedArray(rt)

proc hasKnownFields(t: Type): bool =
  ## Is `t` a type whose fields we could possibly look up? False for nil
  ## and for the sketch-mode "unknown" placeholder type.
  t != nil

proc fieldNames(fields: seq[FieldDef]): seq[string] =
  ## Just the names, in order, off a field list.
  for f in fields: result.add(f.name)

proc recordFieldNames*(res: Resolution, module: Module,
                       t: Type): seq[string] =
  ## Field names of a record type, in declaration order — the shared
  ## question behind bake's slot rebuild and postfix field explosion in
  ## both backends.
  if not hasKnownFields(t): return @[]
  fieldNames(getFieldsForType(res, module, t))

const NimShadowingEntryStems* = [
  "seq", "string", "int", "float", "bool", "byte", "char", "set", "array",
  "range", "ref", "ptr", "cstring", "openArray", "varargs", "pointer",
]
  ## File stems the ENTRY module cannot keep. Nim binds a module's own name in
  ## its scope, so an entry file `seq.nim` cannot write `seq[T]`. This is about
  ## the entry's file name only: an imported module is reached through its
  ## `moduleAlias`, which cannot shadow anything.

proc nimEntryStem*(base: string): string =
  ## The emitted file stem for the entry module.
  if base in NimShadowingEntryStems: "tuck_mod_" & base else: base

proc recordArgFields*(res: Resolution, m: Module, e: Expr): Option[seq[string]] =
  ## A call whose one argument is a VARIABLE standing for its payload (`p fn`
  ## with `p: {a, b}`): the field of it that feeds each param, in param order
  ## (`call_args.fieldFor`). Printed `f(p.a, p.b)`.
  ##
  ## NONE when the call is not that shape, and it is then printed as it
  ## stands: a member call (its one argument is the RECEIVER), a callee
  ## nothing resolved, or a param the record has no field for — the variable
  ## IS that argument.
  ##
  ## `some(@[])` is a callee that takes nothing: `g()`, whatever the variable
  ## holds. All three backends printed `g(p)` while "takes none" and "not
  ## resolved" were one empty list.
  if e.args.len != 1 or e.args[0].kind != exkVar or
     memberCallee(res, m, e) != "":
    return none(seq[string])
  let known = knownParams(res, m, e)
  if known.isNone: return none(seq[string])
  if known.get.len == 0: return some(newSeq[string]())
  let fields = recordFieldNames(res, m, res.typeFor(e.args[0]))
  if fields.len == 0: return none(seq[string])
  var picked: seq[string]
  for i, param in known.get:
    let f = fieldFor(res, e, i, param)
    if f notin fields: return none(seq[string])
    picked.add f
  some(picked)

const RtIntrinsicNames* = [
  "tuckAt", "tuckSetAt", "tuckArrayAt", "tuckArraySetAt", "tuckConcat",
  "tuckFit", "tuckClamp", "tuckLow", "tuckArith", "tuckOverflowTrap",
  "tuckSeqBounds", "tuckSeqCopy", "tuckSpawn", "tuckSetArgs",
]
  ## Runtime helpers the compiler INTRODUCES — a `xs[i]` lowers to `tuckAt`,
  ## a `[saturating]` construction to `tuckClamp`. They carry the reserved
  ## `tuck` prefix so a user fn cannot collide with them... which is true of
  ## every backend except the one that matters most.
  ##
  ## Nim identifiers ignore underscores and case after the first character,
  ## so the user fn `at` — emitted `tuck_at` — IS `tuckAt` to Nim. A stdlib
  ## module defining `fn at` silently rebound every `xs[i]` in the program to
  ## itself, and the failure surfaced as a type error about double-wrapping
  ## somewhere else entirely. Qualifying the runtime side closes the whole
  ## class rather than renaming one helper out of the way.

proc nimParamName*(name: string): string =
  ## A parameter's name as Nim is given it. Nim declares `result` in every
  ## proc that returns a value, so a parameter called that is a second
  ## declaration there (#429); on Nim alone it takes another name. Only a
  ## parameter can reach Nim spelled `result`: every local is mangled.
  if name == "result": "tuckˑresult" else: name

proc nimRtCallee*(name: string): string =
  ## A runtime intrinsic, spelled so Nim cannot fold a user fn into it.
  if name in RtIntrinsicNames: "tuck_rt." & name else: name

const RtSelfByRef* = ["alloc", "reset", "enqueue", "dequeue", "hasRoom",
                      "initMailbox", "tuckArraySetAt"]
  ## Runtime fns that change their first argument. `tuckArraySetAt` is one
  ## where `[N]T` is a value (Odin): a store in a copy would be lost.

const RtByValue = ["at", "setAt", "takeOut", "swap", "tuckAt", "tuckSetAt", "tuckPutAt",
                   "tuckArrayAt", "toStr", "tuckConcat", "errCode", "push", "joinStr",
                   "fromBytes", "bitAnd", "bitOr", "bitXor", "bitNot",
                   "shiftLeft", "shiftRight", "tuckReportUnhandled", "tuckTurn",
                   "tuckTurnEnds"]
  ## ...and those that take every argument as it is.

type CallForm* = enum
  ## What a call IS, where it is not simply a call of the program's own fn.
  cfFn        ## a fn, a member, a task, a value holding a fn, an extern
  cfEcho      ## the debug print
  cfSizeOf    ## `sizeof(T)`
  cfAlignOf   ## `alignof(T)`
  cfOffsetOf  ## `offsetof(T, f)`, for which only Nim has code
  cfRuntime   ## a fn of the runtime's: `rt.` on Odin and D, whichever of
              ## std's modules declares it

proc callForm*(res: Resolution, m: Module, e: Expr): CallForm =
  ## Decided once, from the callee and its declaration. Each backend compared
  ## the text it had printed with a list of its own, so a C function of the
  ## user's called `push` was the runtime's on two of them (#355).
  let name = case e.callee.kind
             of exkVar: e.callee.name
             of exkQualified: e.callee.qualName
             else: return cfFn
  if memberCallee(res, m, e) != "" or isForeign(calleeDecl(res, m, e)): return cfFn
  case name
  of "echo": cfEcho
  of "sizeof": cfSizeOf
  of "alignof": cfAlignOf
  of "offsetof": cfOffsetOf
  else:
    if name in RtSelfByRef or name in RtByValue: cfRuntime else: cfFn

proc isResultCarrierType*(t: Type): bool =
  ## Is this type ALREADY a `!T`/`?T`/`!?T` — the carrier itself, rather than
  ## a payload that needs wrapping into one?
  ##
  ## Every backend's wrapped-return emitter needs it: `return {..} at` inside
  ## a fn that itself returns `?T` is a PASS-THROUGH, not a value to wrap.
  ## Wrapping built TuckResult[TuckResult[T]], which typechecks clean here and
  ## fails in the host compile. The Nim backend learned this when `!void`
  ## pass-through bit it; Odin and D never got the twin, and alloc.vec's
  ## `first`/`last` — one-liners delegating to `at` — found both.
  t != nil and t.kind == tkApp and t.base != nil and
    t.base.kind == tkNamed and t.base.name in ["!", "?", "!?"]

proc hasLastUse(res: Resolution, e: Expr, name: string): bool =
  ## Does the liveness pass mark some read of `name` inside `e` as its final
  ## use? That stamp is what licenses moving from a parameter.
  if e == nil: return false
  if e.kind == exkVar and e.name == name and res.isLastUse(e): return true
  for c in e.children:
    if hasLastUse(res, c, name): return true
  false

# --- the MOVED twin ---------------------------------------------------------
#
# A fn that threads a container through — `f(c, ...) -> c`, which is the shape
# value semantics forces on every container verb — is emitted twice on the
# backends that have no move analysis of their own: the real body as `f_moved`,
# free to read its container param without a defensive copy, and a one-line `f`
# that copies and delegates.
#
# Soundness is SYNTACTIC, not analytical. `x = f(x, ...)` overwrites its own
# argument, so the old value is dead the instant the new one lands and value
# semantics guarantees nothing else was looking at it. No liveness to get
# wrong, and an unrecognised call site merely misses the speedup.
#
# Both copies have to go together or neither pays: measured on a 50k loop in D,
# dropping the caller's alone gave 1.26s -> 0.69s and dropping the callee's
# alone 0.76s — both still quadratic. Dropping both gave 0.00s.


proc memberOwner(emitted: string): string =
  ## The object, as written, whose member is emitted by this name, or "": a
  ## member goes where its object goes, and no `public:` list can name it (#371).
  if not emitted.startsWith(prefixed("", nkObject)): return ""
  writtenSpelling(emitted).rsplit("::", 1)[0]

proc isExportedDecl*(m: Module, d: Decl, emitted: string): bool =
  ## Does this declaration leave its module (spec 2.3c)?
  ##
  ## A module with NO `public:` block exports everything, which is what every
  ## module written before the block existed relies on — and what keeps every
  ## emitted golden unchanged. A module WITH one exports the listed names and
  ## nothing else.
  ##
  ## The list holds what the AUTHOR WROTE, so the comparison is against
  ## writtenName, never the mangled identifier the backends emit.
  if d == nil: return true
  let (restricted, allowed) = exportedNames(m)
  (not restricted) or writtenName(d) in allowed or memberOwner(emitted) in allowed or
    cloneReached(nameOf(m.id) & "::" & writtenName(d))

proc isExportedDecl*(m: Module, d: Decl): bool =
  d == nil or isExportedDecl(m, d, d.name)

proc registryHandlers*(m: Module, d: Decl, v: VariantDef): seq[Decl] =
  ## Every `on Registry.Event` handler for this event, matched on the names
  ## the user WROTE. Matching the mangled ones (`d.name & "." & v.name`) only
  ## worked while a registry and a fn took the same prefix; since #78 the
  ## handler is `tuck_fn_AppEvents.X` beside the registry's `tuck_AppEvents`,
  ## and every raise silently stopped calling its handler.
  let want = writtenName(d) & "." & v.name
  for decl in m.decls:
    if decl != nil and decl.kind == dkFn and writtenName(decl) == want:
      result.add decl

proc variantsHeader*(m: Module, comment: string): string =
  ## The note at the top of the generated data module (iface_hoist): what it
  ## is, and where each type in it was written. `comment` is the target's line
  ## comment marker.
  result = comment & " " & VariantsModule & " — generated by tuck. The data of types that satisfy an\n" &
           comment & " interface declared in a module that their own module imports, moved here\n" &
           comment & " so both can name them. Their member fns stay where they are written.\n"
  for d in m.decls:
    if d != nil and d.kind in {dkType, dkObject}:
      var file = d.span.file
      let slash = file.rfind('/')
      if slash >= 0: file = file[slash + 1 .. ^1]
      result.add(comment & "   " & writtenName(d) & "  (from " & file & ")\n")
  result.add("\n")

const RegisterProc* = "tuckRegister"
  ## What a module defines, and the entry point calls once before main, when it
  ## hands something to a module that cannot import it: its handlers for
  ## another module's registry (added to the event's list), and its members of
  ## an interface another module declares (assigned to the function references
  ## that module dispatches through). Plain code in the emitted output.

proc latestRaisedName*(registry: string): string =
  ## The flag a registry sets on its first raise, so `latest is` is false
  ## before anything was raised: the zeroed `latest` slot of a value-type
  ## event (Odin, D) would otherwise read as the first event. Nim's slot is
  ## a ref, nil until raised, so it needs none.
  "latestRaised" & registry

proc handlerListName*(registry, event: string): string =
  ## The list of function references a registry keeps, per event, for the
  ## handlers declared in OTHER modules. The raise proc calls its own module's
  ## handlers directly and then walks this list.
  "tuckHandlers_" & registry & "_" & event

proc isForeignHandler*(m: Module, d: Decl): bool =
  ## Is `d` an `on Registry.Event` handler whose registry another module
  ## declares? The registry's raise proc cannot call into a module that
  ## imports it, so such a handler is handed to the registry as a reference.
  if d == nil or d.kind != dkFn: return false
  let key = writtenName(d)
  let dot = key.find('.')
  if dot < 0: return false
  for r in m.decls(dkRegistry):
    if writtenName(r) == key[0 ..< dot]: return false
  true

proc registryOfHandler*(res: Resolution, d: Decl): Decl =
  ## The registry an `on Registry.Event` handler is for, nil when unknown.
  let key = writtenName(d)
  let dot = key.find('.')
  if dot < 0: return nil
  res.registryNames.getOrDefault(key[0 ..< dot])

proc handlerListOf*(res: Resolution, d: Decl): string =
  ## The list a foreign handler is added to (handlerListName), "" if its
  ## registry is unknown.
  let reg = res.registryOfHandler(d)
  if reg == nil: return ""
  let key = writtenName(d)
  handlerListName(reg.name, key[key.find('.') + 1 .. ^1])

proc foreignHandlers*(m: Module): seq[Decl] =
  ## Every handler this module declares for another module's registry.
  for d in m.decls(dkFn):
    if isForeignHandler(m, d): result.add d

proc movedSatisfiers*(m: Module): seq[tuple[iface: Decl, obj: Decl]] =
  ## The objects this module declares whose data moved to a generated module
  ## (iface_hoist), each with an interface it satisfies, as that interface's
  ## declaration is visible here.
  for o in m.decls(dkObject):
    if o.hoistedTo == "" or isImportedCopy(o): continue
    for name in o.satisfies:
      let i = m.findDecl(dkInterface, name)
      if i != nil: result.add (i, o)

type ProviderNeed* = object
  ## One group requirement a bounded fn calls but its own module does not
  ## declare: the call site must hand the fn its provider (A34). Odin and D
  ## resolve a name where the generic is WRITTEN, so a provider declared by the
  ## caller's module is invisible there unless it is passed in.
  req*: string       # the requirement as the body calls it (mangled)
  member*: Decl      # the group's signature for it
  param*: string     # the bounded type parameter, `T` in `[T: Sized]`
  paramIdx*: int     # a fn parameter whose type is exactly `param`
  groupArgs*: Table[string, Type]  # a generic group's parameters as the bound
                                   # names them: `Keyed[K]` maps the group's
                                   # own K to the fn's K

proc paramNamed(f: Decl, typeParam: string): int =
  ## The index of a parameter of `f` whose type is exactly `typeParam`, or -1.
  for k, p in f.fnParams:
    if p.typ != nil and p.typ.kind == tkNamed and p.typ.name == typeParam: return k
  -1

proc ownProvidersConcrete(home: Module, req: string): bool =
  ## Does every fn `home` declares under `req` take a plain named type first?
  ## A generic provider (`fn count[T]({self: Seq[T]})`) cannot be matched to an
  ## argument by name, so it keeps being reached by name rather than passed.
  for d in home.decls(dkFn):
    if d.name != req: continue
    if d.fnParams.len == 0 or d.fnParams[0].typ == nil: return false
    let t = d.fnParams[0].typ
    if t.kind != tkNamed or t.name in d.fnGenerics: return false
  true

proc hasGenericProvider(home: Module, real: ModuleMap, grp: Decl): bool =
  ## Is some requirement of `grp` met by a GENERIC fn (`get[V]` for a
  ## `Table[V]`)? A call site hands a provider over by value, and only a
  ## concrete fn has one; such a group keeps being resolved by name.
  for mem in grp.groupMembers:
    if mem == nil or mem.kind != dkFn: continue
    let req = prefixed(mem.name, nkFn)
    var mods = @[home]
    for other in real.values: mods.add other
    for m in mods:
      for d in m.decls(dkFn):
        if d.name == req and d.fnGenerics.len > 0: return true

proc boundGroup(home: Module, real: ModuleMap, bound: Type): Decl =
  ## The group a bound names, plain (`Sized`) or applied (`Keyed[K]`, every
  ## parameter given), or nil.
  if bound == nil: return nil
  if bound.kind == tkNamed:
    result = declAnywhere(home, real, bound.name, dkGroup)
    if result != nil and result.groupGenerics.len != 0: result = nil
  elif bound.kind == tkApp and bound.base != nil and bound.base.kind == tkNamed:
    result = declAnywhere(home, real, bound.base.name, dkGroup)
    if result != nil and (result.groupGenerics.len != bound.args.len or
                          hasGenericProvider(home, real, result)):
      result = nil


proc isPlainBound(home: Module, real: ModuleMap, bound: Type): bool =
  ## A bound whose providers can be handed over: a group, plain or with its
  ## parameters given. A generic group was left out, so its providers were
  ## found by NAME where the generic is written, and of several modules'
  ## `keyOf`s Odin and D called the first (audit M7).
  boundGroup(home, real, bound) != nil

proc needsOfBound(home: Module, real: ModuleMap, bound: Type,
                  param: string, idx: int, always: bool): seq[ProviderNeed] =
  ## What one bound on type parameter `param` asks of the module declaring the
  ## fn: each requirement of a plain group that module does not itself declare
  ## - or, when `always`, every one, since a provider `home` declares serves
  ## only its own type and a caller's type brings its own (A74).
  let grp = boundGroup(home, real, bound)
  if grp == nil: return
  var args = initTable[string, Type]()
  if bound.kind == tkApp:
    for i, g in grp.groupGenerics: args[g] = bound.args[i]
  for mem in grp.groupMembers:
    if mem == nil or mem.kind != dkFn: continue
    let req = prefixed(mem.name, nkFn)
    if (always and ownProvidersConcrete(home, req)) or not home.declaresFn(req):
      result.add ProviderNeed(req: req, member: mem, param: param, paramIdx: idx,
                              groupArgs: args)

proc providerNeeds*(home: Module, real: ModuleMap, f: Decl): seq[ProviderNeed] =
  ## The providers `f` (declared in `home`) is passed. Only a plain bound on a
  ## type parameter that a parameter names outright, by a group without type
  ## parameters of its own; anything else keeps resolving by name. A fn whose
  ## EVERY bound is plain is handed all its providers; one that mixes in a
  ## generic group keeps the narrower rule, since its type arguments are solved
  ## from the group and the extra arguments would disturb that.
  if f == nil or f.kind != dkFn: return
  var always = true
  for bs in f.fnGenericBounds:
    for b in bs:
      if not isPlainBound(home, real, b): always = false
  for i, g in f.fnGenerics:
    let idx = f.paramNamed(g)
    if i >= f.fnGenericBounds.len or idx < 0: continue
    for b in f.fnGenericBounds[i]:
      result.add needsOfBound(home, real, b, g, idx, always)

proc fnHome*(m: Module, real: ModuleMap, name: string): Option[Module] =
  ## The module declaring the fn `name`: this one, else another of the program.
  for _, asked in inScope(m, real, name):
    if asked.declaresFn(name): return some(asked)

proc providerFor*(m: Module, real: ModuleMap, need: ProviderNeed,
                  selfType: string): tuple[module: ModuleId, name: string] =
  ## The fn named by the requirement whose first parameter is `selfType`: this
  ## module's, else another's. `module` is NoModule for this one.
  proc fits(mod2: Module): bool =
    for d in mod2.decls(dkFn):
      if d.name == need.req and d.fnParams.len > 0 and d.fnParams[0].typ != nil and
         d.fnParams[0].typ.kind == tkNamed and d.fnParams[0].typ.name == selfType:
        return true
  for id, asked in inScope(m, real, need.req):
    if fits(asked): return (id, need.req)

type OverflowPlan* = object
  ## How `+ - *` on a value of one type behaves when the result does not fit
  ## (issue #16, step 3; ROADMAP 2026-08-25 ruling 4). `active` is false for
  ## what gets plain arithmetic: floats, and anything that is not an integer.
  ## `int` and `i64` trap like the rest (ruling 2026-12-23, #246).
  active*: bool
  policy*: string     ## "Trap" (the default), "Wrap" or "Sat"
  base*: string       ## the underlying integer: u8, i32, ...
  named*: string      ## the declared type wrapping it, or "" for the integer itself

const IntegerNames* = ["int", "i8", "i16", "i32", "i64",
                       "u8", "u16", "u32", "u64", "usize"]

proc overflowAttr(d: Decl): string =
  ## The policy a type declaration names, or "".
  for a in d.typeBody.attrs:
    case a.name
    of "trapping": return "Trap"
    of "wrapping": return "Wrap"
    of "saturating": return "Sat"
    else: discard

proc overflowPlan*(m: Module, real: ModuleMap, t: Type): OverflowPlan =
  ## The overflow plan for arithmetic whose result has type `t`.
  if t == nil or t.kind != tkNamed: return
  if t.name in IntegerNames:
    return OverflowPlan(active: true, policy: "Trap", base: t.name)
  let d = declAnywhere(m, real, t.name, dkType)
  if d == nil or d.typeBody == nil or d.typeBody.kind != tkNamed: return
  let base = d.typeBody.name
  if base notin IntegerNames: return
  let attr = d.overflowAttr()
  # `[saturating]` keeps its store-guard design (known_bugs 4b): it clamps where
  # a value is STORED, on a wider intermediate, so `a + b - c` of three 60000s
  # is 60000 and not the 5535 per-operator clamping would give. The helpers can
  # saturate per operator, but which semantics is wanted is an open decision.
  # A 64-bit base has no wider intermediate to clamp from, so there every
  # operator saturates: its store-guard wrapped before it could see (#246).
  if attr == "Sat" and base notin WideInts: return
  OverflowPlan(active: true, policy: (if attr == "": "Trap" else: attr),
               base: base, named: t.name)

proc checkedDivision*(e: Expr, t: Type): bool =
  ## Is `e` an integer `/i` or `%` on a primitive integer type `t`? Those go
  ## through the runtime's `tuckDivI`/`tuckModI`, which stop with exit 1 on a
  ## zero divisor where each host faulted its own way (audit Y2: Nim 1, Odin
  ## 132, D 136), and answer the minimum mod -1 the host's divide faults on.
  ## A named type over an integer keeps the plain operator: its helpers would
  ## need the host's distinct-type arithmetic, which each backend spells
  ## differently.
  e.binOp in {boDivInt, boMod} and t != nil and t.kind == tkNamed and
    t.name in IntegerNames

const SignedMinMagnitude = {
  "i8": "128", "i16": "32768", "i32": "2147483648",
  "i64": "9223372036854775808", "int": "9223372036854775808",
}.toTable

proc isMinimumLiteral*(e: Expr, t: Type): bool =
  ## Is `e` a negated literal that is exactly the minimum of `t` (`-128` on an
  ## `i8`)? Its magnitude does not fit the type it negates in, so Nim refused
  ## `-9223372036854775808` and D `-cast(byte)128` (audit Y4); the emitters
  ## print the type's own minimum instead.
  e != nil and e.kind == exkUnary and e.unaryOp == uoNeg and
    e.operand.kind == exkLit and e.operand.litKind == lkInt and
    t != nil and t.kind == tkNamed and
    SignedMinMagnitude.getOrDefault(t.name, "") == e.operand.litValue

proc arithPlan*(r: Resolution, m: Module, real: ModuleMap, e: Expr,
                proved = false): OverflowPlan =
  ## The overflow plan of the operator `e`: its type's, unless a pass said
  ## otherwise. `proved`: it is an index sum of a loop whose guard holds
  ## (bounds_guard.provedSum), which wraps: the exact result is in range, so
  ## that is the answer, and no jump stands in the loop.
  let how = r.arithMark(e)
  if how == aaFits: return
  result = overflowPlan(m, real, r.typeFor(e))
  if not result.active: return
  if how == aaSaturates: result.policy = "Sat"
  elif proved: result.policy = "Wrap"

proc checkedNegation*(r: Resolution, m: Module, real: ModuleMap, e: Expr): Expr =
  ## `-n` on an integer, as the `0 - n` whose overflow policy it shares: the
  ## minimum has no positive twin, so negating it traps, wraps or saturates as
  ## any other operator does (#246). nil for a float and for a literal, which
  ## is one number (`-128`).
  if e.unaryOp != uoNeg or e.operand.kind == exkLit: return nil
  let t = r.typeFor(e)
  let plan = overflowPlan(m, real, t)
  if not plan.active: return nil
  let zero = Expr(span: e.span, kind: exkLit, litKind: lkInt, litValue: "0")
  r.setType(zero, Type(span: e.span, kind: tkNamed, name: plan.base))
  let typedZero = if plan.named == "": zero
                  else: Expr(span: e.span, kind: exkCast, castOperand: zero,
                             castType: t)
  r.setType(typedZero, t)
  result = Expr(span: e.span, kind: exkBinary, binOp: boSub, left: typedZero,
                right: e.operand)
  r.setType(result, t)

proc quoteTypeName*(name: string): string =
  ## A Tuck type's name as a string literal for the runtime's traps, which
  ## report the TUCK type: each host names it its own way (`int8`, `i8`,
  ## `byte`), and D cannot tell `int` from `i64` (both `long`).
  "\"" & name & "\""

proc divHelper*(op: BinOp): string =
  ## The runtime helper for a checked integer division.
  if op == boMod: "tuckModI" else: "tuckDivI"

proc ovOpName*(op: BinOp): string =
  ## The checked-arithmetic helper's operator enum member (OvOp.Add ...).
  case op
  of boAdd: "Add"
  of boSub: "Sub"
  else: "Mul"

type ImplVar* = object
  ## One function reference an interface's module keeps (implVarName): the
  ## contract member `mem` of the moved satisfier `sat`.
  name*: string
  mem*, sat*: Decl
  selfByRef*: bool   # the satisfier's member changes its object

iterator implVars*(res: Resolution, m: Module, iface: Decl,
                   sats: seq[Decl]): ImplVar =
  ## Every function reference `iface` needs in module `m`, in a fixed order.
  for s in sats:
    if not isMovedSatisfier(m, iface, s): continue
    for mem in iface.ifaceMembers:
      if mem == nil or mem.kind != dkFn: continue
      let own = findObjectMember(s, implementingName(s, iface.name, mem.name))
      yield ImplVar(name: implVarName(iface.name, mem.name, s.name), mem: mem,
                    sat: s, selfByRef: writesSelf(res, own))

proc isSelfType*(t: Type): bool =
  t != nil and t.kind == tkNamed and t.name == "Self"

proc registersAnything*(m: Module): bool =
  foreignHandlers(m).len > 0 or movedSatisfiers(m).len > 0

proc registerModules*(m: Module, real: ModuleMap): seq[ModuleId] =
  ## The other modules of the program that have something to register, by name.
  for id, other in real:
    if other.id != m.id and registersAnything(other): result.add id
  result.sort(cmpByName)

proc hasForeignHandlers*(res: Resolution, m: Module, d: Decl,
                         v: VariantDef): bool =
  ## Does some module other than `m` handle this event of `m`'s registry `d`?
  let key = writtenName(d) & "." & v.name
  var local = initHashSet[NodeId]()
  for h in registryHandlers(m, d, v): local.incl(h.id)
  for id in res.handlerSites.getOrDefault(key):
    if id notin local: return true

proc handlerProcName*(handler: Decl): string =
  ## A handler is declared as `Registry.Event`, which is no backend's
  ## identifier — the dot becomes an underscore, as its declaration does.
  handler.name.replace(".", "_")

iterator actorMemberFns*(d: Decl): Decl =
  ## An actor's member `fn`s — the ones spelled `fn`, not `on` (A24). Each is
  ## printed as a proc taking the actor's state as `self`, the way its message
  ## dispatch takes it, and a call to one passes that `self` on.
  for h in d.handlers:
    if h != nil and h.kind == dkFn and not h.isOnHandler: yield h

proc actorMemberCallee*(res: Resolution, e: Expr): string =
  ## The proc a call to an actor's member `fn` prints as (A24) — the name the
  ## member is declared under, `memberProcName` over the mangled actor — or
  ## "" for any other call. The checker only records a call made from the
  ## actor's own code, where `self` is its state.
  let (owner, member) = res.actorMemberOf(e)
  if member == "": "" else: memberProcName(prefixed(owner, nkActor), member)

proc actorSelfParam*(actorType: string, m: Decl): Param =
  ## `self`, the state an actor member `fn` works on, typed as `actorType`
  ## — each backend's spelling of what its message dispatch takes.
  Param(name: "self", typ: Type(span: m.span, kind: tkNamed, name: actorType),
        span: m.span)

proc isZeroFill*(e: Expr): bool =
  ## `[0; N]`, `[0.0; N]`, `[false; N]` — a fill each host can give as its
  ## zero-initialised storage rather than a loop (R8, the owner's note).
  let v = e.fillValue
  v != nil and v.kind == exkLit and v.litValue.len > 0 and
    (v.litValue == "false" or v.litValue.allCharsInSet({'0', '.', '_'}))

proc fillElemType*(res: Resolution, e: Expr): Type =
  ## `[v; N]`'s element type, as the checker settled it (synthFill).
  let t = res.typeFor(e)
  if t != nil and t.kind == tkApp and t.args.len == 2: t.args[1] else: nil


var libHostImports*: seq[string]
  ## `tuck b --lib`: the entry module's externs the app supplies through the
  ## TuckHost table (iface_report's provider "host"). The library entry
  ## defines each under its bare name (lib_target*.nim), so the Odin and D
  ## emitters give them no runtime forwarder, which would name a runtime
  ## proc that does not exist. Empty in every other build.

var hostChecks*: bool
  ## Let the host compiler verify what the effect pass was told. ON by default
  ## (`--no-host-checks` opts out): a disagreement is a bug in our analysis or
  ## runtime, and exposing it is the point (proposal §7.3: defence in depth
  ## before reliance).

proc nimFnPragmas*(d: Decl): string =
  ## ` {.inline, noSideEffect.}` for a fn, or "". `noSideEffect` is the host's
  ## own check of `[pure]`.
  var ps: seq[string]
  if d.isInline: ps.add "inline"
  if hostChecks and emPure in d.fnEffects: ps.add "noSideEffect"
  if ps.len > 0: " {." & ps.join(", ") & ".}" else: ""


const MemoRawSuffix* = "ˑmemoraw"

proc memoRawDecl*(d: Decl): Decl =
  ## The body of a `fn memo`, as an ordinary fn under another name. Recursion
  ## inside it still names the original, so it goes through the cache.
  new(result)
  result[] = d[]
  result.name = d.name & MemoRawSuffix
  result.isMemo = false

proc memoVar*(d: Decl): string =
  result = "tuckMemo_"
  for ch in d.name:
    if ch in IdentChars and ch != '_': result.add ch

proc depthVar*(d: Decl): string =
  ## The per-fn recursion counter a `[depth: N]` fn keeps (thread-local, so a
  ## recursion on one thread never counts another's frames).
  result = "tuckDepth_"
  for ch in d.name:
    if ch in IdentChars and ch != '_': result.add ch

proc depthDisplayName*(d: Decl): string =
  ## The name a user wrote: the mangler's prefix (`tuckˑfnˑ`) is not theirs.
  let parts = d.name.split("ˑ")
  parts[^1]


proc memoIndexExpr*(d: Decl,
                    offset: proc (name: string, isBool: bool, half: int): string): string =
  ## The direct-table index of a `fn memo`'s arguments, mixed-radix:
  ## `((o0) * size1 + o1) * size2 + o2`. `offset` spells one argument's
  ## 0-based offset in the target language.
  result = "0"
  for i, p in d.fnParams:
    let dom = memoTypeDomain(p.typ.name)
    let term = offset(p.name, p.typ.name == "bool", dom.half)
    result = if i == 0: term else: "(" & result & ") * " & $dom.size & " + " & term

proc payloadInDeclOrder*(v: VariantDef, payload: Expr): seq[(string, Expr)] =
  ## A variant constructor's payload, one entry per DECLARED field in declared
  ## order, with the expression written for it (nil when none was). The three
  ## backends' sum constructors walk this and differ only in how they print.
  for f in v.fields:
    var value: Expr = nil
    for pf in payload.fields:
      if pf[0] == f.name: value = pf[1]
    result.add (f.name, value)

proc genericInstanceArgs*(res: Resolution, e: Expr, base: string): Option[seq[Type]] =
  ## The type arguments of a generic construction `base(...)`, read from the
  ## checker's type stamp; none when `e` is not an instantiation of `base`.
  ## Each backend prints the list in its own brackets (genericCtorName).
  let t = res.typeFor(e)
  if t == nil or t.kind != tkApp or t.base == nil or
     t.base.kind != tkNamed or t.base.name != base: return none(seq[Type])
  some(t.args)

proc explodeRecordArg*[C](ctx: var C, e: Expr, calleeStr: string,
                          emit: proc(ctx: var C, e: Expr): string {.nimcall.}): string =
  ## recordArgFields, printed: `f(p.a, p.b)`, or "" when the call is not a
  ## record variable standing for its payload.
  ##
  ## Type-directed explosion: a record-typed VAR as the whole payload
  ## (`p advance`) explodes to the fn's params by field name, in param order —
  ## the same subset matching the checker verified. The spelling is the same
  ## on every target, so this is shared; `emit` is the backend's genExpr.
  let fields = recordArgFields(ctx.res, ctx.module, e)
  if fields.isNone: return ""
  let recv = emit(ctx, e.args[0])
  var parts: seq[string]
  for f in fields.get: parts.add(recv & "." & f)
  calleeStr & "(" & parts.join(", ") & ")"

# --- which declared sum owns a bare variant tag ---------------------------
# Used by the Odin and D backends, whose enum tags are always qualified.

var tagOwnerHint* = ""
  ## The sum type the surrounding place expects (a `match` subject's type, the
  ## checker's type for a bare variant). When two sum types declare a tag, the
  ## owner is THIS one, not whichever is declared first (issue #102).

proc hintOf*(t: Type): string =
  ## The name to put in `tagOwnerHint` for a place of type `t`.
  if t != nil and t.kind == tkNamed: t.name else: ""

template withTagHint*(t: Type, body: untyped) =
  let savedTagHint = tagOwnerHint
  tagOwnerHint = hintOf(t)
  try: body
  finally: tagOwnerHint = savedTagHint

proc ownsTag(d: Decl, tag: string): bool =
  ## Is `d` a declared sum with a variant called `tag`?
  if d == nil or d.kind != dkType or d.typeBody == nil or
     d.typeBody.kind != tkSum: return false
  for v in d.typeBody.variants:
    if v.name == tag: return true

proc tagEnumName(d: Decl): string =
  ## The enum the tags of sum `d` live on: its `<Name>Kind` when any variant
  ## carries a payload, else the sum itself.
  for v in d.typeBody.variants:
    if v.fields.len > 0: return d.name & "Kind"
  d.name

proc enumTagDecl*(m: Module, tag: string): Decl =
  ## The declared sum that owns a variant tag, or nil. When two
  ## sums share the tag, the hinted one wins (issue #102); otherwise the first
  ## declared.
  if tagOwnerHint != "":
    for d in m.decls:
      if d != nil and d.name == tagOwnerHint and d.ownsTag(tag): return d
  for d in m.decls:
    if d.ownsTag(tag): return d
  nil

proc enumTagOwner*(m: Module, tag: string): string =
  ## The declared enum (or its Kind enum) that owns a variant tag, if any.
  ## A payload sum's tags live on its `<Name>Kind` enum, so that is the owner.
  ## Empty when no declared sum has the tag.
  let d = enumTagDecl(m, tag)
  if d == nil: "" else: d.tagEnumName

proc declaredCalleeName*(e: Expr, emitted: string): string =
  ## A call's callee as declared — the bare name of an exkVar callee — when
  ## the emitted spelling may carry an imported type's package (M10); else
  ## the emitted one.
  if e.callee != nil and e.callee.kind == exkVar: e.callee.name else: emitted

proc sumTagSuffix*(m: Module, t: Type): string =
  ## What reads the TAG of a value of type `t` where it is a struct: `.kind`
  ## for a sum that carries data on Nim and D, nothing for an enum or a bool.
  if payloadSumTypeName(m, t) != "": ".kind" else: ""

# --- leaving a loop from inside a match ----------------------------------------------

proc collectSwitchBreaks(e: Expr, inMatch: bool, found: var seq[Expr]) =
  if e == nil or e.kind in {exkFor, exkWhile}: return   # an inner loop has its own
  if e.kind == exkBreak:
    if inMatch: found.add e
    return
  for c in e.children: collectSwitchBreaks(c, inMatch or e.kind == exkMatch, found)

proc switchBreaks*(body: Expr): seq[Expr] =
  ## The `break`s of the loop around `body` that sit inside a `match`. Where a
  ## match prints as a `switch` (Odin, D) a bare `break` there leaves only the
  ## switch, so the loop takes a label and these name it (#309).
  collectSwitchBreaks(body, false, result)

proc labelledLoop*(jumps: var Table[pointer, string], labels: var int, body: Expr): string =
  ## `LABEL: ` for the head of the loop around `body`, or "". Its breaks go
  ## into `jumps`, which the emitter prints in place of a bare `break`. Asked
  ## once per printed copy of the loop: a label is used once in a fn.
  for b in switchBreaks(body):
    let key = cast[pointer](b)
    # A stackless stage's own jump out of the loop stays (#216).
    if key in jumps and not jumps[key].startsWith("break "): continue
    if result == "":
      inc labels
      result = "tuckLoop" & $labels & ": "
    jumps[key] = "break " & result[0 .. ^3]

proc edgeNames*(fields: seq[FieldDef]): string =
  ## The fields that hold the one child of a recursive type, `" l r "`; "" when
  ## none does. Nim and D keep such a child in a list of one, and the text of a
  ## value (`toStr`) has to tell it from a list.
  for f in fields:
    if isEdge(f.typ): result.add (if result == "": " " else: "") & f.name & " "

proc peekHasPlace*(res: Resolution, m: Module, e: Expr): bool =
  ## Is a word of another actor's read directly (`othersWord`) a place of its
  ## own, read with an atomic load (#424)? A field the actor declares is, and
  ## a field of a record in one. A length, or an option's `.ok`, is worked
  ## out from the value on every backend but C, and has no address.
  if e == nil or e.kind != exkField: return false
  if e.receiver != nil and e.receiver.kind == exkActorRef: return true
  for f in recordFields(res, m, res.typeFor(e.receiver)):
    if f.name == e.fieldName: return true

proc mainSpreads*(res: Resolution, hasTasks: bool): bool =
  ## Do the tasks main starts spread over the pool's workers, as a handler's
  ## do? Under pool and stackless, unless one of them reaches memory of
  ## main's thread (slab_owner.markMainSharing). Every backend's entry point
  ## asks this one question, and starts the spreading before main runs.
  hasTasks and actorPolicy.mode == amPool and concurrencyMode == cmStackless and
    not res.mainTasksShare
