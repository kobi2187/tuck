# compiler/codegen/odin/odin_actors.nim
#
# Actors: the mailbox and its envelope, state, handler dispatch, the drain,
# send helpers, member fns, inert actors, the actor itself and the boot that
# starts them.

import std/[strutils, sets, tables, options]
import ../../[ast, resolution, ast_query, codegen_common, concurrency]
import ./odin_ctx, ./odin_expr

const DefaultMailboxSize = "8"
  ## Messages an actor's ring holds unless `[queue: N]` says otherwise.

proc genOdinActorMemberFn*(ctx: var OdinCodegenCtx, m: Decl,
                           actorName: string): string =
  ## An actor's member `fn` (A24): `self: ^T`, as the dispatch takes it, so a
  ## field write reaches the singleton. `ptrSelf` stays off: a bare `self` is
  ## only ever handed on to another member, which wants the pointer itself.
  let copy = Decl(span: m.span, kind: dkFn, id: m.id,
                  name: memberProcName(actorName, m.name),
                  fnParams: @[actorSelfParam("^" & actorName, m)] & m.fnParams,
                  fnReturnType: m.fnReturnType, fnBody: m.fnBody,
                  fnEffects: m.fnEffects, fnDepth: m.fnDepth,
                  ownedParams: m.ownedParams)
  ctx.genOdinDecl(copy)

proc mailboxSize*(m: Module, d: Decl): string =
  ## The resolved NUMBER — see codegen_common.actorQueueSize.
  for attr in d.attrs:
    if attr.name != "queue": continue
    let n = constIntOf(m, attr.value)
    return if n.isSome: $n.get else: attr.value
  DefaultMailboxSize

proc actorFieldLines*(ctx: var OdinCodegenCtx, d: Decl): seq[string] =
  ## The actor state struct's field lines, one per declared field, each typed
  ## through `fieldType` so inline sums hoist under the actor's name.
  let ind = "  ".repeat(ctx.indent)
  for f in d.actorFields:
    result.add(ind & "\t" & f.name & ": " & ctx.fieldType(d.name, f) & ",")

proc collectActorInits(ctx: var OdinCodegenCtx, d: Decl) =
  ## The singleton's starting field values (#87), for the entry point.
  for f in d.actorFields:
    if f.default != nil:
      ctx.actorInits.add(actorSingletonName(d.name) & "." & f.name & " = " &
                         ctx.genOdinExpr(f.default))

proc genInertActor*(ctx: var OdinCodegenCtx, d: Decl, ind: string): string =
  ## No message handlers: an empty enum is invalid. Emit the state, its
  ## singleton, and a drain that just parks — the entry point starts every
  ## declared actor, so the drain has to exist even with nothing to receive.
  let fields = ctx.actorFieldLines(d)
  let body = if fields.len > 0: fields.join("\n") & "\n" else: ""
  ind & d.name & " :: struct {\n" & body & ind & "}\n\n" &
    ind & actorSingletonName(d.name) & ": " & d.name & "\n\n" &
    ind & "drain_" & d.name & " :: proc() -> bool { return false }\n"

proc genMsgEnvelope*(ctx: var OdinCodegenCtx, d: Decl, handlers: seq[ActorMsgHandler],
                    variants: seq[string], ind: string): string =
  ## The message enum and the envelope struct. Handler params ride in the
  ## envelope, deduped by name.
  var msgFields: seq[string]
  var seen = initHashSet[string]()
  for h in handlers:
    for p in h.params:
      if p.name in seen: continue
      seen.incl(p.name)
      msgFields.add(ind & "\t" & p.name & ": " & ctx.odinType(p.typ) & ",")
  ind & d.name & "MsgKind :: enum { " & variants.join(", ") & " }\n" &
    ind & d.name & "Msg :: struct {\n" &
    ind & "\t" & TagField & ": " & d.name & "MsgKind,\n" &
    (if msgFields.len > 0: msgFields.join("\n") & "\n" else: "") &
    ind & "}\n"

proc genActorState*(ctx: var OdinCodegenCtx, d: Decl, ind: string): string =
  ## The actor's state struct: its own fields and its mailbox.
  var fields = ctx.actorFieldLines(d)
  fields.add(ind & "\tmailbox: rt.Mailbox(" & d.name & "Msg, " &
             mailboxSize(ctx.module, d) & "),")
  if actorHasUrgent(d):
    fields.add(ind & "\t" & UrgentMailbox & ": rt.Mailbox(" & d.name & "Msg, " &
               mailboxSize(ctx.module, d) & "),")
  ind & d.name & " :: struct {\n" & fields.join("\n") & "\n" & ind & "}\n\n"

proc newHandlerCtx*(ctx: OdinCodegenCtx, d: Decl): OdinCodegenCtx =
  ## Odin has no methods, so the actor rides as a `self` pointer and field
  ## access inside a handler goes through it: a bare name the checker
  ## resolved to one of the actor's fields prints as `self.<name>`.
  result = OdinCodegenCtx(definedVars: initHashSet[string](),
                          indent: ctx.indent + 1,
                          module: ctx.module, realModules: ctx.realModules,
                          errPolicy: ctx.errPolicy, res: ctx.res, used: ctx.used,
                          shapes: ctx.shapes)

proc adoptHandlerCtx*(ctx: var OdinCodegenCtx, hctx: OdinCodegenCtx) =
  ## Anything the handler bodies hoisted belongs to the enclosing file.
  for h in hctx.hoisted:
    if h notin ctx.hoisted: ctx.hoisted.add(h)
  for sig, name in hctx.recShapes:
    if sig notin ctx.recShapes: ctx.recShapes[sig] = name

proc genHandlerCase*(hctx: var OdinCodegenCtx, h: ActorMsgHandler, ind: string): string =
  ## One dispatch arm: unpack the envelope's fields, then run the body.
  var unpack = ""
  for p in h.params:
    hctx.definedVars.incl(p.name)
    unpack.add(ind & "\t\t" & p.name & " := msg." & p.name & "\n")
  ind & "\tcase ." & msgVariantName(h.name) & ":\n" & unpack &
    hctx.genOdinExpr(h.body)

proc genDispatch*(ctx: var OdinCodegenCtx, d: Decl, handlers: seq[ActorMsgHandler],
                 ind: string): string =
  ## The switch that routes an envelope to its handler.
  var hctx = ctx.newHandlerCtx(d)
  var cases: seq[string]
  # EACH ARM IS ITS OWN SCOPE: a name one handler declares is not declared in
  # the next, or its `let r` prints as an assignment to an undeclared name
  # (#79). genHandlerCase also adds the arm's payload names to the set.
  let outer = hctx.definedVars
  for h in handlers:
    cases.add(hctx.genHandlerCase(h, ind))
    hctx.definedVars = outer
  ctx.adoptHandlerCtx(hctx)
  ind & "handleMsg_" & d.name & " :: proc(self: ^" & d.name & ", msg: " &
    d.name & "Msg) {\n" & ind & "\tswitch msg." & TagField & " {\n" & cases.join("\n") &
    "\n" & ind & "\t}\n" & ind & "}\n"

proc genDrain*(d: Decl, ind: string): string =
  ## The actor's coroutine body. Parks when the mailbox empties;
  ## tuckNotifySend wakes it after a send.
  ##
  ## The idle branch is tuckParkActor, NOT coroYield: coroYield re-queues the
  ## coroutine before suspending, so an idle drain stayed permanently runnable
  ## and tuckRun never reached "nothing ready and nothing waiting". This proc's
  ## comment said "parks" from the start; the code yielded (issue #28). Nim and
  ## D do not have the bug because there the RUNTIME owns the actor loop and
  ## makes this decision — the drain merely reports whether it did work.
  let singleton = actorSingletonName(d.name)
  # `[urgent]` (spec §9.1): the urgent mailbox first, and again after EACH
  # ordinary message — the Nim backend's genActorDrain, as a slice loop.
  proc takeUrgent(at: string): string =
    if not actorHasUrgent(d): return ""
    at & "ub, un := rt.takeBatch(&" & singleton & "." & UrgentMailbox & ")\n" &
      at & "for j in 0 ..< un {\n" &
      at & "\thandleMsg_" & d.name & "(&" & singleton & ", ub[j])\n" &
      at & "\trt.tuckCheckWaiters()\n" &
      at & "\tdidWork = true\n" &
      at & "}\n"
  "\n" & ind & actorSlotName(d.name) & ": rawptr\n" &
    "\n" & ind & "drain_" & d.name & " :: proc() -> bool {\n" &
    ind & "\tdidWork := false\n" & takeUrgent(ind & "\t") &
    # takeBatch swaps the mailbox's two buffers once and returns what was
    # waiting, so this loop holds no lock and copies nothing — the same shape
    # genActorDrain emits for Nim, spelled as a slice because Odin has no
    # iterator to hide it behind.
    ind & "\tbatch, n := rt.takeBatch(&" & singleton & ".mailbox)\n" &
    ind & "\tfor i in 0 ..< n {\n" &
    ind & "\t\thandleMsg_" & d.name & "(&" & singleton & ", batch[i])\n" &
    # After EACH message: a registered predicate is about the exact moment a
    # condition becomes true, and one that went true and false again inside a
    # batch would be missed by a once-per-pass check.
    ind & "\t\trt.tuckCheckWaiters()\n" &
    ind & "\t\tdidWork = true\n" & takeUrgent(ind & "\t\t") &
    ind & "\t}\n" &
    ind & "\treturn didWork\n" & ind & "}\n"

proc odinEnqueue(d: Decl, msg: string, box = "mailbox"): string =
  ## A send helper's enqueue of `msg` under the actor's `on_full` (R6): wait
  ## for room (the default), stop the program, or drop — the bare enqueue
  ## every send used to be.
  let actor = "\"" & actorLabel(d, d.name) & "\""
  case actorOnFull(d)
  of ofDrop: "_ = rt.enqueue(&self." & box & ", " & msg & ")"
  of ofWait: "rt.sendWaiting(&self." & box & ", " & msg & ", " &
             actorSlotName(d.name) & ", " & actor & ")"
  of ofAssert: "rt.sendAsserting(&self." & box & ", " & msg & ", " & actor & ")"

proc genSendHelper*(ctx: var OdinCodegenCtx, d: Decl, h: ActorMsgHandler,
                   ind: string): string =
  ## Enqueue an envelope under the actor's `on_full` (R6, `odinEnqueue`).
  ##
  ## A CONTAINER PAYLOAD IS COPIED IN. `[dynamic]T` assignment copies the
  ## header, so `Msg{xs = xs}` handed the actor the sender's own buffer: the
  ## sender's next write landed in the actor's mailbox, breaking value
  ## semantics and actor isolation at once, and under `--actors:thread` that
  ## is two OS threads on one buffer with no synchronisation. EV-13.
  ##
  ## Copied HERE rather than at each send site because this proc is the one
  ## place every send goes through, and it is where a future move — the send
  ## is really an ownership transfer — would replace the copy.
  var params: seq[string]
  var ctorArgs = TagField & " = ." & msgVariantName(h.name)
  var copies = ""
  for p in h.params:
    params.add(p.name & ": " & ctx.odinType(p.typ))
    ctorArgs.add(", " & p.name & " = " & p.name)
    if copyableContainer(ctx.res, ctx.module, p.typ):
      # Odin parameters are immutable, so shadow before copying — the same
      # two-step the MOVED wrapper uses a few procs up.
      copies.add(ind & "\t" & p.name & " := " & p.name & "\n")
      let fields = movedCopyFields(ctx.res, ctx.module, p.typ)
      if fields.len == 0:
        copies.add(ind & "\t" & p.name & " = rt.tuckSeqCopy(" & p.name & ")\n")
      else:
        for f in fields:
          copies.add(ind & "\t" & p.name & "." & f & " = rt.tuckSeqCopy(" &
                     p.name & "." & f & ")\n")
  let sep = if params.len > 0: ", " else: ""
  "\n" & ind & "send" & h.name.capitalize() & "_" & d.name & " :: proc(self: ^" &
    d.name & sep & params.join(", ") & ") {\n" & copies &
    ind & "\t" & odinEnqueue(d, d.name & "Msg{" & ctorArgs & "}",
                             if urgentSend(d, h.name): UrgentMailbox
                             else: "mailbox") & "\n" &
    # An urgent send is handed over at once, batch or not (`flushNow`).
    (if urgentSend(d, h.name): ind & "\trt.flushNow(&self." & UrgentMailbox & ")\n"
     else: "") &
    # The send NOTIFIES. It never did: the actor parks on a condvar when its
    # mailbox comes up empty, so a send to a parked Odin actor was a lost
    # wakeup — the message sat in the ring and nothing arrived to drain it
    # (KNOWN-BUGS-EVENTS.md EV-5).
    ind & "\trt.tuckNotifySend(" & actorSlotName(d.name) & ")\n" &
    ind & "}\n"

proc genActor*(ctx: var OdinCodegenCtx, d: Decl): string =
  ## An actor emits its message envelope, state struct, singleton, dispatch,
  ## drain loop and one send helper per handler.
  ##
  ## BOTH forms declare a message: `on add({n: int})` and an
  ## `| add -> {n: int}` select arm. Walking only dkFn made every `on select`
  ## actor take the no-handler path, which emits no enum, no mailbox and no
  ## send procs — while the send SITES still called them, so the package did
  ## not compile.
  if isActorTemplate(d): return ""   # `public: Box[T]`: a template, not code
  let ind = "  ".repeat(ctx.indent)
  let handlers = collectHandlers(d)
  var variants: seq[string]
  for h in handlers: variants.add(msgVariantName(h.name))
  ctx.collectActorInits(d)
  if variants.len == 0:
    return ctx.genInertActor(d, ind)
  result = ctx.genMsgEnvelope(d, handlers, variants, ind)
  result.add(ctx.genActorState(d, ind))
  # One instance per declared actor (spec §9.1); sends and field reads target
  # it, so `Counter.total` means `counterSingleton.total`.
  result.add(ind & actorSingletonName(d.name) & ": " & d.name & "\n\n")
  for m in actorMemberFns(d): result.add(ctx.genOdinActorMemberFn(m, d.name) & "\n")
  result.add(ctx.genDispatch(d, handlers, ind))
  result.add(genDrain(d, ind))
  for h in handlers:
    result.add(ctx.genSendHelper(d, h, ind))

proc genOdinActorsBoot*(ctx: OdinCodegenCtx, m: Module): string =
  ## What an imported module's package hands the entry point to boot its
  ## actors: their starting field values (#87), then each drain started with
  ## its slot KEPT in this package. The entry cannot do either itself — the
  ## singleton, the slot and the drain are this package's (A18, A32).
  result = ActorsBootProc & " :: proc() {\n"
  for s in ctx.actorInits: result.add "\t" & s & "\n"
  for d in m.decls:
    if runsActor(d):
      result.add "\t" & actorSlotName(d.name) & " = rt." & actorStarter(d) & "(drain_" &
                 d.name & actorStartName(d) & ")\n"
  result.add "}\n"
