# compiler/codegen/nim/nim_actors.nim
#
# Actors: message types, state and storage, the dispatch over messages, the
# mailbox drain, member fns, and the actor itself.

import std/[strutils, sets]
import ../../[ast, resolution, ast_query, codegen_common, concurrency]
from ../../ownership_elab import owning
import ./nim_type, ./nim_ctx, ./nim_expr
import ./nim_fns

proc genActorMemberFn*(ctx: var CodegenCtx, m: Decl, actorName: string): string =
  ## An actor's member `fn` (A24). Its state rides as `self`, the ref object
  ## `handleMsg` holds, so a field write reaches the singleton; a bare field
  ## name prints as `self.<name>` (isOwnerField) as it does in a handler.
  let copy = Decl(span: m.span, kind: dkFn, id: m.id,
                  name: memberProcName(actorName, m.name),
                  fnParams: @[actorSelfParam(actorName, m)] & m.fnParams,
                  fnReturnType: m.fnReturnType, fnBody: m.fnBody,
                  fnEffects: m.fnEffects, fnDepth: m.fnDepth,
                  ownedParams: m.ownedParams)
  ctx.genFnDecl(copy)

proc genMsgTypes*(handlers: seq[ActorMsgHandler],
                 msgEnumName, msgTypeName: string): string =
  ## The message-kind enum + the message envelope object. Handler params ride
  ## in the envelope, deduped by name across handlers.
  var enumVariants: seq[string]
  for h in handlers:
    enumVariants.add(msgVariantName(h.name))
  var msgFields: seq[string]
  var seen = initHashSet[string]()
  for h in handlers:
    for p in h.params:
      if p.name notin seen:
        seen.incl(p.name)
        msgFields.add("  " & p.name & "*: " & genType(p.typ))
  let enumStr = "type " & msgEnumName & "* = enum " & enumVariants.join(", ") & "\n"
  let envelopeStr = "type " & msgTypeName & "* = object\n  " & TagField &
                    "*: " & msgEnumName & "\n" &
                    (if msgFields.len > 0: msgFields.join("\n") & "\n" else: "")
  enumStr & envelopeStr

proc actorStateName*(actorType: string): string =
  ## The object an actor's state lives in; the actor type itself is a
  ## pointer to its one static instance.
  actorType & "State"

proc actorStorageName*(actorType: string): string =
  actorType & "Storage"

proc genActorState*(ctx: var CodegenCtx, d: Decl, msgTypeName,
                   queueSize: string): string =
  ## The actor's state: declared fields + mailbox, in a plain object. The
  ## actor type is a POINTER to the one static instance (spec §9: an actor is
  ## a singleton), not a `ref`: a ref needs Nim's heap to allocate, which a
  ## freestanding build does not have (`system module needs: newObj`), and
  ## a singleton never needed a heap in the first place.
  var fieldsStr: seq[string]
  for f in d.actorFields:
    fieldsStr.add("  " & f.name & "*: " & genType(f.typ))
  fieldsStr.add("  mailbox*: Mailbox[" & msgTypeName & ", " & queueSize & "]")
  if actorHasUrgent(d):
    fieldsStr.add("  " & UrgentMailbox & "*: Mailbox[" & msgTypeName & ", " &
                  queueSize & "]")
  "type " & d.name & "* = ptr " & actorStateName(d.name) & "\n" &
    "type " & actorStateName(d.name) & "* = object\n" & fieldsStr.join("\n") & "\n"

proc genActorDispatch*(ctx: CodegenCtx, d: Decl, msgTypeName: string,
                      handlers: seq[ActorMsgHandler]): string =
  ## The `handleMsg` proc: a case over the message kind. Runs in its own ctx
  ## (its own locals); realModules/module are inherited so qualified calls
  ## (e.g. sys::exit) resolve as `module.fn`. A bare name the checker resolved
  ## to one of the actor's fields prints as `self.<name>`.
  var hctx = CodegenCtx(definedVars: initHashSet[string](), indent: 2,
                        realModules: ctx.realModules, module: ctx.module,
                        moduleName: ctx.moduleName, res: ctx.res,
                        lineInfo: ctx.lineInfo, srcPath: ctx.srcPath)
  # a block body self-indents; a single-expression arm body needs the arm indent
  proc armBody(e: Expr): string =
    ## One handler arm's body, indented to sit under its `of` branch.
    let raw = hctx.genExpr(e)
    if e != nil and e.kind == exkBlock: raw else: "    " & raw
  var handlerCases: seq[string]
  # EACH ARM IS ITS OWN SCOPE. `definedVars` decides declaration against
  # assignment, and one set for the whole actor made a second handler's
  # `let r` an assignment to the `r` a sibling arm declared — undeclared
  # identifier, on correct Tuck (#79).
  let outer = hctx.definedVars
  for h in handlers:
    var caseBody = ""
    for p in h.params:
      # The handler owns its payload, and frees it (rule T): `var` for that.
      # By its bits: Nim's `=` copies it, and nobody frees the message's.
      caseBody.add("    " &
        (if ctx.res.owning(ctx.module, p.typ): "var " & nimParamName(p.name) & " = tuckBits(msg." & p.name & ")"
         else: "let " & nimParamName(p.name) & " = msg." & p.name) & "\n")
    handlerCases.add("  of " & msgVariantName(h.name) & ":\n" & caseBody & armBody(h.body))
    hctx.definedVars = outer
  "proc handleMsg*(self: " & d.name & ", msg: " & msgTypeName & ") =\n  case msg." & TagField & "\n" &
    handlerCases.join("\n") & "\n"

proc genActorDrain*(drainName, singleton: string, urgent = false): string =
  ## The drain closure: take everything waiting, dispatch it, report progress.
  ## The scheduler registers this; it never sees the concrete Msg type.
  ##
  ## `messages` swaps the mailbox's two buffers once and then yields each
  ## message in place, so this loop holds no lock and copies nothing — which
  ## is why it names no message type any more.
  result =
    "proc " & drainName & "(): bool {.gcsafe.} =\n" &
    "  {.cast(gcsafe).}:\n" &
    "    result = false\n"
  # `[urgent]` (spec §9.1): the urgent mailbox is emptied first, and again
  # after EACH ordinary message, so an urgent one sent while a backlog is
  # being worked through is taken next rather than after it.
  let takeUrgent =
    "for u in messages(" & singleton & "." & UrgentMailbox & "):\n" &
    "  handleMsg(" & singleton & ", u)\n" &
    "  tuckCheckWaiters()\n" &
    "  result = true"
  if urgent: result.add takeUrgent.indent(4) & "\n"
  result.add(
    "    for m in messages(" & singleton & ".mailbox):\n" &
    "      handleMsg(" & singleton & ", m)\n" &
    # After EACH message, not once per drain pass: a registered predicate is
    # about the exact moment a condition becomes true, and a condition that
    # went true and false again inside one batch would otherwise be missed.
    # Costs one length check when nobody is waiting.
    "      tuckCheckWaiters()\n" &
    "      result = true\n")
  if urgent: result.add takeUrgent.indent(6) & "\n"

proc genActor*(ctx: var CodegenCtx, d: Decl): string =
  ## An actor as Nim: message kinds and envelope, the ref-object state, its
  ## one global singleton, the dispatch and drain procs, and the
  ## `registerActor<Name>` hook main's prologue calls. An actor with no
  ## handlers is just its state object.
  if isActorTemplate(d): return ""   # `public: Box[T]`: a template, not code
  let queueSize = actorQueueSize(ctx.module, d)
  let handlers = collectHandlers(d)
  let msgEnumName = d.name & "MsgKind"
  let msgTypeName = d.name & "Msg"

  let singleton = actorSingletonName(d.name)   # spec §9: one global per actor
  if handlers.len == 0:
    # No handlers: an empty enum is invalid Nim, so no message type and no
    # mailbox. The state and its singleton still exist — its fields are read
    # by name (`Grow.items`) — with their initialisers, and its member fns
    # (audit C17: the singleton was missing, so Nim alone did not build).
    var bareFields: seq[string]
    for f in d.actorFields:
      bareFields.add("  " & f.name & "*: " & genType(f.typ))
    let bareBody = if bareFields.len > 0: bareFields.join("\n") else: "  discard"
    var bareInits: seq[string]
    for f in d.actorFields:
      if f.default != nil: bareInits.add(f.name & ": " & ctx.genExpr(f.default))
    var bareMembers = ""
    for m in actorMemberFns(d): bareMembers.add ctx.genActorMemberFn(m, d.name) & "\n"
    return "type " & d.name & "* = ref object\n" & bareBody & "\n\n" &
           "let " & singleton & "* = " & d.name & "(" & bareInits.join(", ") & ")\n\n" &
           bareMembers

  let drainName = "drain" & d.name
  let msgTypes = genMsgTypes(handlers, msgEnumName, msgTypeName)
  let stateStr = genActorState(ctx, d, msgTypeName, queueSize)
  let dispatchStr = genActorDispatch(ctx, d, msgTypeName, handlers)
  # Field initialisers (#87) are assigned one by one: as one construction, Nim
  # writes out every mailbox slot's zero value, minutes of it for a queue of
  # 100,000 (#297), and all of it goes into the binary.
  let storage = actorStorageName(d.name)
  var singletonStr = "var " & storage & "*: " & actorStateName(d.name) & "\n"
  for f in d.actorFields:
    if f.default != nil:
      let field = storage & "." & f.name
      let value = ctx.genExpr(f.default)
      singletonStr.add(field & " = " & (if ctx.res.owning(ctx.module, f.typ):
        "tuckBits[typeof(" & field & ")](" & value & ")" else: value) & "\n")
  singletonStr.add("let " & singleton & "* = addr " & storage & "\n")
  let drainStr = genActorDrain(drainName, singleton, actorHasUrgent(d))
  var memberStr = ""
  for m in actorMemberFns(d): memberStr.add ctx.genActorMemberFn(m, d.name) & "\n"
  # auto-registration hook: main's prologue calls registerActors()
  # The slot is KEPT, not discarded: `Actor.waitUntil {pred: :p}` names the
  # actor at the call site, so the emitted call needs a handle to hand the
  # predicate to. One global per actor, exactly like the singleton beside it.
  let slotName = actorSlotName(d.name)
  let registerStr = "var " & slotName & "*: pointer\n" &
                    "proc registerActor" & d.name & "*() =\n" &
                    "  " & slotName & " = " & actorStarter(d) & "(" & drainName &
                    actorStartName(d) & ")\n"

  msgTypes & "\n" & stateStr & "\n" & singletonStr & "\n" & memberStr &
    dispatchStr & "\n" & drainStr & "\n" & registerStr
