# compiler/codegen/d/d_actors.nim
#
# Actors: fields, the message envelope, the drain, handler cases and the
# dispatch over them, send helpers, state, initialisers, the boot that starts
# them, and the actor itself.

import std/[strutils, sets]
import ../../[ast, concurrency, resolution, ast_query, codegen_common]
from ../../ownership_elab import owning
import ./d_ctx, ./d_expr
import ./d_fns

proc dActorFieldLines*(ctx: var DCodegenCtx, d: Decl): seq[string] =
  ## The actor state struct's field declarations, one D line each, in source
  ## order. Field types go through `dFieldType` so inline records and sums hoist
  ## under a name derived from the actor.
  for f in d.actorFields:
    result.add("    " & ctx.dFieldType(d.name, f) & " " & f.name & ";")

proc genDMsgEnvelope*(ctx: var DCodegenCtx, d: Decl,
                     handlers: seq[ActorMsgHandler],
                     variants: seq[string]): string =
  ## The message enum and the envelope struct. Handler params ride in the
  ## envelope, deduped by name.
  var msgFields: seq[string]
  var seen = initHashSet[string]()
  for h in handlers:
    for p in h.params:
      if p.name in seen: continue
      seen.incl(p.name)
      msgFields.add("    " & ctx.dType(p.typ) & " " & p.name & ";")
  "enum " & d.name & "MsgKind { " & variants.join(", ") & " }\n\n" &
    "struct " & d.name & "Msg {\n" &
    "    " & d.name & "MsgKind " & TagField & ";\n" &
    (if msgFields.len > 0: msgFields.join("\n") & "\n" else: "") & "}\n\n"

proc genDDrain*(d: Decl): string =
  ## The actor's coroutine body, as a DrainProc: drain what is waiting and
  ## report whether any work happened. The runtime parks the coroutine when
  ## it returns false and tuckNotifySend wakes it after a send.
  ##
  ## Shape differs from the Odin backend deliberately: there the drain loops
  ## forever and yields itself, here the runtime owns the loop, so this
  ## returns a bool. Same behaviour, one less place to get the yield wrong.
  let singleton = actorSingletonName(d.name)
  # `[urgent]` (spec §9.1): the urgent mailbox first, and again after EACH
  # ordinary message — the Nim backend's genActorDrain.
  proc takeUrgent(at: string): string =
    if not actorHasUrgent(d): return ""
    at & "foreach (ref u; " & singleton & "." & UrgentMailbox & ") {\n" &
      at & "    handleMsg_" & d.name & "(" & singleton & ", u);\n" &
      at & "    rt.tuckCheckWaiters();\n" &
      at & "    did = true;\n" & at & "}\n"
  "__gshared void* " & actorSlotName(d.name) & ";\n\n" &
    "bool drain_" & d.name & "() {\n" &
    "    bool did = false;\n" & takeUrgent("    ") &
    # The mailbox swaps its two buffers once and then hands each message over
    # in place, so this loop holds no lock and copies nothing — the same
    # shape genActorDrain emits for Nim.
    "    foreach (ref msg; " & singleton & ".mailbox) {\n" &
    "        handleMsg_" & d.name & "(" & singleton & ", msg);\n" &
    # After EACH message: a registered predicate is about the exact moment a
    # condition becomes true, and one that went true and false again inside a
    # batch would be missed by a once-per-pass check.
    "        rt.tuckCheckWaiters();\n" &
    "        did = true;\n" & takeUrgent("        ") &
    "    }\n    return did;\n}\n\n"

proc genDHandlerCase*(ctx: var DCodegenCtx, d: Decl,
                     h: ActorMsgHandler): string =
  ## One dispatch arm: the envelope's fields are already named as the
  ## handler's params, so the body reads them directly. A bare name the
  ## checker resolved to one of the actor's fields prints as `self.<name>`.
  ctx.definedVars.clear()
  for p in h.params: ctx.definedVars.incl(p.name)
  ctx.indent = 3
  var body = ctx.genDStmtOrBlock(h.body)
  ctx.indent = 0
  var unpack = ""
  for p in h.params:
    unpack.add("            auto " & p.name & " = msg." & p.name & ";\n")
  "        case " & d.name & "MsgKind." & msgVariantName(h.name) & ":\n" &
    unpack & body & "            break;\n"

proc genDSendHelper*(ctx: var DCodegenCtx, d: Decl,
                    h: ActorMsgHandler): string =
  ## Enqueue an envelope. A FULL ring drops (spec 9.1) — matching the other
  ## backends, and see the actor playground for what that costs today.
  # NAMED arguments, not positional. The envelope holds the discriminator plus
  # the union of EVERY handler's payload fields, so the fields of any handler
  # but the first do not start at position 1 — positional construction put a
  # second handler's payload into the first handler's slot, and dmd answered
  # "cannot implicitly convert expression `n` of type `long` to `tuck_Level`".
  # Nim has always emitted this by name; now D does too.
  #
  # A CONTAINER PAYLOAD IS COPIED IN. `T[]` assignment copies the slice
  # header, so `Msg(xs: xs)` handed the actor the sender's own buffer: the
  # sender's next write landed in the actor's mailbox, breaking value
  # semantics and actor isolation at once, and under `--actors:thread` that
  # is two OS threads on one buffer with no synchronisation. EV-13.
  #
  # Copied here rather than at each send site because this function is the
  # one place every send goes through — and where a future move, which is
  # what a send really is, would replace the copy.
  var params: seq[string]
  var ctorArgs = TagField & ": " & d.name & "MsgKind." & msgVariantName(h.name)
  var copies = ""
  for p in h.params:
    params.add(ctx.dType(p.typ) & " " & p.name)
    ctorArgs.add(", " & p.name & ": " & p.name)
    if ctx.res.owning(ctx.module, p.typ):
      copies.add("    " & p.name & " = rt.tuckCopy(" & p.name & ");\n")
  let sep = if params.len > 0: ", " else: ""
  # The enqueue is the actor's `on_full` (R6): wait for room (the default),
  # stop the program, or drop — the bare enqueue every send used to be.
  let msg = d.name & "Msg(" & ctorArgs & ")"
  let actor = "\"" & actorLabel(d, d.name) & "\""
  let box = "self." & (if urgentSend(d, h.name): UrgentMailbox else: "mailbox")
  let enqueue =
    case actorOnFull(d)
    of ofDrop: "cast(void) rt.enqueue(" & box & ", " & msg & ")"
    of ofWait: "rt.sendWaiting(" & box & ", " & msg & ", " &
               actorSlotName(d.name) & ", " & actor & ")"
    of ofAssert: "rt.sendAsserting(" & box & ", " & msg & ", " & actor & ")"
  "void send" & h.name.capitalize() & "_" & d.name & "(ref " & d.name &
    " self" & sep & params.join(", ") & ") {\n" & copies &
    "    " & enqueue & ";\n" &
    # An urgent send is handed over at once, batch or not (`flushNow`).
    (if urgentSend(d, h.name): "    rt.flushNow(" & box & ");\n" else: "") &
    "    rt.tuckNotifySend(" & actorSlotName(d.name) &
    ");\n}\n\n"

proc genDActorState*(ctx: var DCodegenCtx, d: Decl,
                    hasMessages: bool): string =
  ## The actor's own fields and its mailbox.
  var fields = ctx.dActorFieldLines(d)
  # No handlers means no envelope type exists, so there is nothing to hold a
  # mailbox OF. Such an actor is a specimen (`actor X: ...`) and emits only
  # its state, matching what the Nim backend emits for the same source.
  if hasMessages:
    fields.add("    rt.Mailbox!(" & d.name & "Msg, " & actorQueueSize(ctx.module, d) &
               ") mailbox;")
    if actorHasUrgent(d):
      fields.add("    rt.Mailbox!(" & d.name & "Msg, " &
                 actorQueueSize(ctx.module, d) & ") " & UrgentMailbox & ";")
  if fields.len == 0: fields.add("    // no state")
  "struct " & d.name & " {\n" & fields.join("\n") & "\n}\n\n"

proc genDDispatch*(ctx: var DCodegenCtx, d: Decl,
                  handlers: seq[ActorMsgHandler]): string =
  ## The switch routing an envelope to its handler.
  var cases: seq[string]
  for h in handlers: cases.add(ctx.genDHandlerCase(d, h))
  "void handleMsg_" & d.name & "(ref " & d.name & " self, " & d.name &
    "Msg msg) {\n    final switch (msg." & TagField & ") {\n" & cases.join("") &
    "    }\n}\n\n"

proc genDActorInits(ctx: var DCodegenCtx, d: Decl): string =
  ## The singleton's starting field values (#87): a module constructor, so
  ## they are in place before main — and before any actor is started.
  var sets: seq[string]
  for f in d.actorFields:
    if f.default != nil:
      sets.add("    " & actorSingletonName(d.name) & "." & f.name & " = " &
               ctx.genDExpr(f.default) & ";\n")
  if sets.len == 0: return ""
  "shared static this() {\n" & sets.join("") & "}\n\n"

proc genDActorsBoot*(ctx: DCodegenCtx, m: Module): string =
  ## What an imported module hands the entry point to boot its actors: each
  ## drain started with its slot KEPT in this module. The starting field
  ## values are already in place (a module constructor, genDActorInits); the
  ## entry cannot start a drain that lives here (A18, A32).
  result = "void " & ActorsBootProc & "() {\n"
  for d in m.decls:
    if runsActor(d):
      result.add("    " & actorSlotName(d.name) & " = rt." & actorStarter(d) & "(&drain_" &
                 d.name & actorStartName(d) & ");\n")
  result.add("}\n")

proc genDActor*(ctx: var DCodegenCtx, d: Decl): string =
  ## An actor is a SINGLETON SERVICE (spec 9.1): one instance per declared
  ## type, no construction, alive for the whole program. It emits its message
  ## envelope, state struct, the singleton itself, dispatch, a drain and one
  ## send helper per handler.
  if isActorTemplate(d): return ""   # `public: Box[T]`: a template, not code
  let handlers = collectHandlers(d)
  var variants: seq[string]
  for h in handlers: variants.add(msgVariantName(h.name))
  let hasMessages = variants.len > 0
  if hasMessages:
    result = ctx.genDMsgEnvelope(d, handlers, variants)
  result.add(ctx.genDActorState(d, hasMessages))
  # One instance per declared actor: sends and field reads target it, so
  # `Counter.total` means `counterSingleton.total`.
  result.add("__gshared " & d.name & " " & actorSingletonName(d.name) &
             ";\n\n")
  result.add(ctx.genDActorInits(d))
  if not hasMessages: return
  for m in actorMemberFns(d):
    # An actor's member `fn` (A24): `ref T self`, as the dispatch takes it.
    let copy = Decl(span: m.span, kind: dkFn, id: m.id, name: m.name,
                    fnParams: @[actorSelfParam(d.name, m)] & m.fnParams,
                    fnReturnType: m.fnReturnType, fnBody: m.fnBody,
                    fnEffects: m.fnEffects, fnDepth: m.fnDepth,
                    ownedParams: m.ownedParams)
    result.add(ctx.genDFnDecl(copy, memberProcName(d.name, m.name),
                              refSelf = true) & "\n")
  result.add(ctx.genDDispatch(d, handlers))
  result.add(genDDrain(d))
  for h in handlers:
    result.add(ctx.genDSendHelper(d, h))
