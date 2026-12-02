# compiler/codegen/d/d_registry.nim
#
# Event registries: the event struct, handler calls, raising, the metal
# queue and its drain, and the registry itself.

import std/[strutils, sets, tables]
import ../../[ast, resolution, ast_query, codegen_common]
import ./d_ctx, ./d_expr

proc dRegistryEventStruct*(ctx: var DCodegenCtx, d: Decl): string =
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
      fields.add("    " & ctx.dType(f.typ) & " " & f.name & ";")
  let fieldsBody = if fields.len > 0: fields.join("\n") & "\n" else: ""
  "enum " & d.name & "Kind { " & variants.join(", ") & " }\n\n" &
    "struct " & d.name & " {\n    " & d.name & "Kind " & TagField & ";\n" &
    fieldsBody & "}\n"

proc dRegistryHandlerCalls*(ctx: DCodegenCtx, d: Decl,
                           v: VariantDef): string =
  ## Every declared handler for this event, called with the event's fields.
  ## The checker requires at least one — an event nothing listens to is a
  ## signal that silently goes nowhere (spec Part 10).
  var calls: seq[string]
  for decl in registryHandlers(ctx.module, d, v):
    var argNames: seq[string]
    for f in v.fields: argNames.add(f.name)
    calls.add("    " & handlerProcName(decl) & "(" &
              argNames.join(", ") & ");")
  if hasForeignHandlers(ctx.res, ctx.module, d, v):
    var argNames: seq[string]
    for f in v.fields: argNames.add(f.name)
    calls.add("    foreach (h; " & handlerListName(d.name, v.name) & ") h(" &
              argNames.join(", ") & ");")
  if calls.len > 0: calls.join("\n") & "\n" else: ""

proc eventStoreD(d: Decl, v: VariantDef, what: string): string =
  "tuck" & what & "ˑ" & d.name & "ˑ" & v.name

proc metalQueuedRaiseD(ctx: var DCodegenCtx, d: Decl, v: VariantDef, q: int,
                       stores: var string): string =
  ## A `[stream]`/`[signal]`/`[latest]` event on a board (twin of Nim's
  ## genQueuedRaise): the raise only POSTS, under `critical:`, and readies the
  ## registry's delivery frame; the handlers run there.
  var fields, params, inits: seq[string]
  for f in v.fields:
    fields.add "    " & ctx.dType(f.typ) & " " & f.name & ";"
    params.add ctx.dType(f.typ) & " " & f.name
    inits.add f.name & ": " & f.name
  let evT = "TuckEvˑ" & d.name & "ˑ" & v.name
  stores.add "struct " & evT & " {\n" & fields.join("\n") & (if fields.len > 0: "\n" else: "") & "}\n"
  let elem = if v.fields.len == 0: "bool" else: evT
  let item = if v.fields.len == 0: "true" else: evT & "(" & inits.join(", ") & ")"
  var post = "    auto tuckCs = rt.tuckCriticalEnter();\n"
  case v.delivery
  of edStream:
    let buf = eventStoreD(d, v, "Q")
    let head = eventStoreD(d, v, "QHead")
    let count = eventStoreD(d, v, "QCount")
    let dropped = eventStoreD(d, v, "Dropped")
    stores.add "__gshared " & elem & "[" & $q & "] " & buf & ";\n__gshared size_t " & head &
               ", " & count & ";\n__gshared uint " & dropped & ";\n"
    post.add "    if (" & count & " < " & $q & ") {\n" &
             "        " & buf & "[(" & head & " + " & count & ") % " & $q & "] = " & item & ";\n" &
             "        " & count & " += 1;\n    } else {\n"
    if v.overflow == "drop_oldest":
      post.add "        " & buf & "[" & head & "] = " & item & ";\n" &
               "        " & head & " = (" & head & " + 1) % " & $q & ";\n"
    post.add "        " & dropped & " += 1;\n    }\n"
  of edSignal:
    stores.add "__gshared uint " & eventStoreD(d, v, "Sig") & ";\n"
    post.add "    " & eventStoreD(d, v, "Sig") & " += 1;\n"
  of edLatest:
    stores.add "__gshared " & elem & " " & eventStoreD(d, v, "Slot") & ";\n__gshared bool " &
               eventStoreD(d, v, "Has") & ";\n"
    post.add "    " & eventStoreD(d, v, "Slot") & " = " & item & ";\n" &
             "    " & eventStoreD(d, v, "Has") & " = true;\n"
  of edNone: discard
  post.add "    rt.tuckCriticalExit(tuckCs);\n" &
           "    rt.tuckDeliveryPost(tuckDeliverˑ" & d.name & ", &tuckDrainˑ" & d.name & ");\n"
  "void " & raiseProcName(d.name, v.name) & "(" & params.join(", ") & ") {\n" & post & "}\n\n"

proc metalDrainPartD(ctx: var DCodegenCtx, d: Decl, v: VariantDef, q: int): string =
  ## One event's share of the registry's drain: take ONE posted occurrence
  ## and run the handlers on it, with `latest` set as a raise sets it.
  let evT = "TuckEvˑ" & d.name & "ˑ" & v.name
  let elem = if v.fields.len == 0: "bool" else: evT
  result = "    {\n        bool tuckGot = false;\n        " & elem & " tuckItem;\n" &
           "        auto tuckCs = rt.tuckCriticalEnter();\n"
  case v.delivery
  of edStream:
    let buf = eventStoreD(d, v, "Q")
    let head = eventStoreD(d, v, "QHead")
    let count = eventStoreD(d, v, "QCount")
    result.add "        if (" & count & " > 0) {\n" &
               "            tuckItem = " & buf & "[" & head & "];\n" &
               "            " & head & " = (" & head & " + 1) % " & $q & ";\n" &
               "            " & count & " -= 1;\n            tuckGot = true;\n        }\n"
  of edSignal:
    let sig = eventStoreD(d, v, "Sig")
    result.add "        tuckGot = " & sig & " > 0;\n        " & sig & " = 0;\n"
  of edLatest:
    result.add "        if (" & eventStoreD(d, v, "Has") & ") {\n" &
               "            tuckItem = " & eventStoreD(d, v, "Slot") & ";\n" &
               "            " & eventStoreD(d, v, "Has") & " = false;\n" &
               "            tuckGot = true;\n        }\n"
  of edNone: discard
  result.add "        rt.tuckCriticalExit(tuckCs);\n        if (tuckGot) {\n            did = true;\n"
  var assigns: seq[string]
  for f in v.fields:
    result.add "            auto " & f.name & " = tuckItem." & f.name & ";\n"
    assigns.add f.name & ": " & f.name
  let assignStr = if assigns.len > 0: ", " & assigns.join(", ") else: ""
  result.add "            latest" & d.name & " = " & d.name & "(" & d.name & "Kind." & v.name &
             assignStr & ");\n            " & latestRaisedName(d.name) & " = true;\n" &
             ctx.dRegistryHandlerCalls(d, v).indent(8) & "        }\n    }\n"

proc dRegistryRaiseProc*(ctx: var DCodegenCtx, d: Decl,
                        v: VariantDef): string =
  ## `raise_<Registry>_<Event>` — record the event as latest, then run its
  ## handlers. Lowering already flattened `Registry.raise Event {...}` into
  ## a call to this, so codegen never learns registries exist at the call
  ## site.
  var params: seq[string]
  var assigns: seq[string]
  for f in v.fields:
    params.add(ctx.dType(f.typ) & " " & f.name)
    assigns.add(f.name & ": " & f.name)
  let assignStr = if assigns.len > 0: ", " & assigns.join(", ") else: ""
  "void " & raiseProcName(d.name, v.name) & "(" & params.join(", ") &
    ") {\n    latest" & d.name & " = " & d.name & "(" & d.name & "Kind." &
    v.name & assignStr & ");\n    " & latestRaisedName(d.name) &
    " = true;\n" & ctx.dRegistryHandlerCalls(d, v) & "}\n\n"

proc genDRegistry*(ctx: var DCodegenCtx, d: Decl): string =
  ## An event registry (spec Part 10): the event type, the latest-event
  ## global, and one raise proc per event.
  ##
  ## D resolves module-level declarations lazily like Odin, so a raise proc
  ## may call a handler declared after it — no forward declarations needed.
  result = ctx.dRegistryEventStruct(d) & "\n"
  result.add("__gshared " & d.name & " latest" & d.name & ";\n")
  result.add("__gshared bool " & latestRaisedName(d.name) & ";\n\n")
  # Handlers in other modules are handed to this registry as references: one
  # list per event, which the raise proc walks after its own module's.
  for v in d.variants:
    if not hasForeignHandlers(ctx.res, ctx.module, d, v): continue
    var params: seq[string]
    for f in v.fields: params.add(ctx.dType(f.typ))
    result.add("__gshared void function(" & params.join(", ") & ")[] " &
               handlerListName(d.name, v.name) & ";\n")
  var stores, drain, raises: string
  for v in d.variants:
    # On a board a `[stream]`/`[signal]`/`[latest]` event is delivered later,
    # from the registry's delivery frame (twin of the Nim emitter's).
    if metalBuild and v.delivery != edNone:
      let q = ctx.res.eventQueues.getOrDefault(writtenName(d) & "." & v.name,
                                               DefaultEventQueue)
      raises.add ctx.metalQueuedRaiseD(d, v, q, stores)
      drain.add ctx.metalDrainPartD(d, v, q)
    else:
      result.add(ctx.dRegistryRaiseProc(d, v))
  if drain != "":
    result.add stores & "\n__gshared rt.TuckDelivery tuckDeliverˑ" & d.name & ";\n" &
               "bool tuckDrainˑ" & d.name & "() {\n    bool did = false;\n" & drain &
               "    return did;\n}\n\n" & raises
