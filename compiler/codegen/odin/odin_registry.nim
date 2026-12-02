# compiler/codegen/odin/odin_registry.nim
#
# Event registries: the event struct, handler calls (local and foreign),
# raising, the metal queue and its drain, and the registry itself.

import std/[strutils, sets, tables]
import ../../[ast, resolution, ast_query, codegen_common]
import ./odin_ctx, ./odin_expr

proc registryEventStruct*(ctx: var OdinCodegenCtx, d: Decl, ind: string): string =
  ## The event enum and the flat struct carrying every variant's fields,
  ## deduped by name.
  var variants: seq[string]
  var fields: seq[string]
  var seen = initHashSet[string]()
  for v in d.variants:
    variants.add(v.name)
    for f in v.fields:
      if f.name in seen: continue
      seen.incl(f.name)
      fields.add(ind & "\t" & f.name & ": " & ctx.odinType(f.typ) & ",")
  let fieldsBody = if fields.len > 0: fields.join("\n") & "\n" else: ""
  ind & d.name & "Kind :: enum { " & variants.join(", ") & " }\n" &
    ind & d.name & " :: struct {\n" &
    ind & "\t" & TagField & ": " & d.name & "Kind,\n" & fieldsBody & ind & "}\n"

proc registryHandlerCalls*(ctx: OdinCodegenCtx, d: Decl, v: VariantDef,
                          ind: string): string =
  ## Every declared handler for this event, called with the event's fields.
  var calls: seq[string]
  for decl in registryHandlers(ctx.module, d, v):
    var argNames: seq[string]
    for f in v.fields: argNames.add(f.name)
    calls.add(ind & "\t" & handlerProcName(decl) & "(" & argNames.join(", ") & ")")
  if hasForeignHandlers(ctx.res, ctx.module, d, v):
    var argNames: seq[string]
    for f in v.fields: argNames.add(f.name)
    calls.add(ind & "\tfor h in " & handlerListName(d.name, v.name) & " { h(" &
              argNames.join(", ") & ") }")
  if calls.len > 0: calls.join("\n") & "\n" else: ""

proc foreignHandlerLists(ctx: var OdinCodegenCtx, d: Decl, ind: string): string =
  ## One list of function references per event that other modules handle; the
  ## raise proc walks it after calling its own module's handlers.
  for v in d.variants:
    if not hasForeignHandlers(ctx.res, ctx.module, d, v): continue
    var params: seq[string]
    for f in v.fields: params.add(f.name & ": " & ctx.odinType(f.typ))
    result.add(ind & handlerListName(d.name, v.name) & ": [dynamic]proc(" &
               params.join(", ") & ")\n")
  if result != "": result.add("\n")

proc eventStoreOdin(d: Decl, v: VariantDef, what: string): string =
  "tuck" & what & "ˑ" & d.name & "ˑ" & v.name

proc metalEventItem(v: VariantDef): string =
  ## The posted occurrence's value: the event's fields as a record.
  var parts: seq[string]
  for f in v.fields: parts.add f.name & " = " & f.name
  "TuckEvˑ" & v.name & "{" & parts.join(", ") & "}"

proc metalQueuedRaiseOdin(ctx: var OdinCodegenCtx, d: Decl, v: VariantDef,
                          q: int, ind: string, stores: var string): string =
  ## A `[stream]`/`[signal]`/`[latest]` event on a board (twin of Nim's
  ## genQueuedRaise): the raise only POSTS, under `critical:`, and readies
  ## the registry's delivery frame; the handlers run there, after the
  ## interrupt returns.
  var fields, params: seq[string]
  for f in v.fields:
    fields.add f.name & ": " & ctx.odinType(f.typ)
    params.add f.name & ": " & ctx.odinType(f.typ)
  let evT = "TuckEvˑ" & d.name & "ˑ" & v.name
  stores.add ind & evT & " :: struct { " & fields.join(", ") & " }\n"
  let item = if v.fields.len == 0: "true" else: metalEventItem(v).replace("TuckEvˑ" & v.name, evT)
  var post = ind & "\ttuckCs := rt.tuckCriticalEnter()\n"
  case v.delivery
  of edStream:
    let buf = eventStoreOdin(d, v, "Q")
    let head = eventStoreOdin(d, v, "QHead")
    let count = eventStoreOdin(d, v, "QCount")
    let dropped = eventStoreOdin(d, v, "Dropped")
    let elem = if v.fields.len == 0: "bool" else: evT
    stores.add ind & buf & ": [" & $q & "]" & elem & "\n" & ind & head & ", " & count &
               ": int\n" & ind & dropped & ": u32\n"
    post.add ind & "\tif " & count & " < " & $q & " {\n" &
             ind & "\t\t" & buf & "[(" & head & " + " & count & ") % " & $q & "] = " & item & "\n" &
             ind & "\t\t" & count & " += 1\n" & ind & "\t} else {\n"
    if v.overflow == "drop_oldest":
      post.add ind & "\t\t" & buf & "[" & head & "] = " & item & "\n" &
               ind & "\t\t" & head & " = (" & head & " + 1) % " & $q & "\n"
    post.add ind & "\t\t" & dropped & " += 1\n" & ind & "\t}\n"
  of edSignal:
    stores.add ind & eventStoreOdin(d, v, "Sig") & ": u32\n"
    post.add ind & "\t" & eventStoreOdin(d, v, "Sig") & " += 1\n"
  of edLatest:
    let elem = if v.fields.len == 0: "bool" else: evT
    stores.add ind & eventStoreOdin(d, v, "Slot") & ": " & elem & "\n" &
               ind & eventStoreOdin(d, v, "Has") & ": bool\n"
    post.add ind & "\t" & eventStoreOdin(d, v, "Slot") & " = " & item & "\n" &
             ind & "\t" & eventStoreOdin(d, v, "Has") & " = true\n"
  of edNone: discard
  post.add ind & "\trt.tuckCriticalExit(tuckCs)\n" &
           ind & "\trt.tuckDeliveryPost(&tuckDeliverˑ" & d.name & ", tuckDrainˑ" & d.name & ")\n"
  ind & raiseProcName(d.name, v.name) & " :: proc(" & params.join(", ") & ") {\n" &
    post & ind & "}\n\n"

proc metalDrainPartOdin(ctx: var OdinCodegenCtx, d: Decl, v: VariantDef, q: int,
                        ind: string): string =
  ## One event's share of the registry's drain: take ONE posted occurrence
  ## and run the handlers on it, with `latest` set as a raise sets it.
  let evT = "TuckEvˑ" & d.name & "ˑ" & v.name
  let elem = if v.fields.len == 0: "bool" else: evT
  result = ind & "\t{\n" & ind & "\t\ttuckGot := false\n" &
           ind & "\t\ttuckItem: " & elem & "\n" &
           ind & "\t\ttuckCs := rt.tuckCriticalEnter()\n"
  case v.delivery
  of edStream:
    let buf = eventStoreOdin(d, v, "Q")
    let head = eventStoreOdin(d, v, "QHead")
    let count = eventStoreOdin(d, v, "QCount")
    result.add ind & "\t\tif " & count & " > 0 {\n" &
               ind & "\t\t\ttuckItem = " & buf & "[" & head & "]\n" &
               ind & "\t\t\t" & head & " = (" & head & " + 1) % " & $q & "\n" &
               ind & "\t\t\t" & count & " -= 1\n" &
               ind & "\t\t\ttuckGot = true\n" & ind & "\t\t}\n"
  of edSignal:
    let sig = eventStoreOdin(d, v, "Sig")
    result.add ind & "\t\ttuckGot = " & sig & " > 0\n" & ind & "\t\t" & sig & " = 0\n"
  of edLatest:
    result.add ind & "\t\tif " & eventStoreOdin(d, v, "Has") & " {\n" &
               ind & "\t\t\ttuckItem = " & eventStoreOdin(d, v, "Slot") & "\n" &
               ind & "\t\t\t" & eventStoreOdin(d, v, "Has") & " = false\n" &
               ind & "\t\t\ttuckGot = true\n" & ind & "\t\t}\n"
  of edNone: discard
  result.add ind & "\t\trt.tuckCriticalExit(tuckCs)\n" &
             ind & "\t\t_ = tuckItem\n" &
             ind & "\t\tif tuckGot {\n" & ind & "\t\t\tresult = true\n"
  var assigns: seq[string]
  for f in v.fields:
    result.add ind & "\t\t\t" & f.name & " := tuckItem." & f.name & "\n"
    assigns.add f.name & " = " & f.name
  let assignStr = if assigns.len > 0: ", " & assigns.join(", ") else: ""
  result.add ind & "\t\t\tlatest" & d.name & " = " & d.name & "{" & TagField & " = ." &
             v.name & assignStr & "}\n" &
             ind & "\t\t\t" & latestRaisedName(d.name) & " = true\n" &
             ctx.registryHandlerCalls(d, v, ind & "\t\t") & ind & "\t\t}\n" & ind & "\t}\n"

proc registryRaiseProc*(ctx: var OdinCodegenCtx, d: Decl, v: VariantDef,
                       ind: string): string =
  ## `raise_<Registry>_<Event>` — record the event as latest, then run its
  ## handlers.
  var params: seq[string]
  var assigns: seq[string]
  for f in v.fields:
    params.add(f.name & ": " & ctx.odinType(f.typ))
    assigns.add(f.name & " = " & f.name)
  let assignStr = if assigns.len > 0: ", " & assigns.join(", ") else: ""
  ind & raiseProcName(d.name, v.name) & " :: proc(" & params.join(", ") &
    ") {\n" & ind & "\tlatest" & d.name & " = " & d.name & "{" & TagField & " = ." &
    v.name & assignStr & "}\n" & ind & "\t" & latestRaisedName(d.name) &
    " = true\n" & ctx.registryHandlerCalls(d, v, ind) &
    ind & "}\n\n"

proc genRegistry*(ctx: var OdinCodegenCtx, d: Decl): string =
  ## An event registry: the event type, the latest-event global, and one
  ## raise proc per event.
  ##
  ## Odin resolves package-level declaration order lazily, so the raise procs
  ## may call handlers declared after them — no forward decls needed.
  let ind = "  ".repeat(ctx.indent)
  result = ctx.registryEventStruct(d, ind) & "\n"
  result.add(ind & "latest" & d.name & ": " & d.name & "\n")
  result.add(ind & latestRaisedName(d.name) & ": bool\n\n")
  result.add(ctx.foreignHandlerLists(d, ind))
  var stores, drain, raises: string
  for v in d.variants:
    # On a board a `[stream]`/`[signal]`/`[latest]` event is delivered later,
    # from the registry's delivery frame (twin of the Nim emitter's).
    if metalBuild and v.delivery != edNone:
      let q = ctx.res.eventQueues.getOrDefault(writtenName(d) & "." & v.name,
                                               DefaultEventQueue)
      raises.add ctx.metalQueuedRaiseOdin(d, v, q, ind, stores)
      drain.add ctx.metalDrainPartOdin(d, v, q, ind)
    else:
      result.add(ctx.registryRaiseProc(d, v, ind))
  if drain != "":
    result.add stores & "\n" & ind & "tuckDeliverˑ" & d.name & ": rt.TuckDelivery\n" &
               ind & "tuckDrainˑ" & d.name & " :: proc() -> (result: bool) {\n" & drain &
               ind & "\treturn\n" & ind & "}\n\n" & raises
