# compiler/codegen/nim/nim_registry.nim
#
# Event registries: raising an event (queued or direct), the drain that
# delivers queued events to their handlers, and the registry itself.

import std/[strutils, sets, tables]
import ../../[ast, resolution, ast_query, codegen_common]
import ./nim_type, ./nim_ctx, ./nim_expr

proc handlerInvokes(ctx: var CodegenCtx, d: Decl, v: VariantDef,
                     paramStr: string, decls: var string): string =
  ## The calls that deliver one event: this module's handlers directly, then
  ## (declaring its list into `decls`) the ones other modules registered.
  var argNames: seq[string]
  for f in v.fields: argNames.add(f.name)
  var calls: seq[string]
  for decl in registryHandlers(ctx.module, d, v):
    calls.add("  " & handlerProcName(decl) & "(" & argNames.join(", ") & ")")
  # Handlers in other modules are handed to this registry as references:
  # the event keeps a list and the raise proc walks it after its own.
  if hasForeignHandlers(ctx.res, ctx.module, d, v):
    let list = handlerListName(d.name, v.name)
    decls.add("var " & list & "*: seq[proc (" & paramStr & ") {.nimcall.}]\n")
    calls.add("  for h in " & list & ": h(" & argNames.join(", ") & ")")
  if calls.len > 0: calls.join("\n") else: "  discard"

proc eventTuple(v: VariantDef): string =
  ## The stored form of one event: its payload fields as a named tuple, or a
  ## placeholder bool for an event with none.
  if v.fields.len == 0: return "bool"
  var parts: seq[string]
  for f in v.fields: parts.add f.name & ": " & genType(f.typ)
  "tuple[" & parts.join(", ") & "]"

proc eventStore(d: Decl, v: VariantDef, what: string): string =
  "tuck" & what & "ˑ" & d.name & "ˑ" & v.name

proc genQueuedRaise(d: Decl, v: VariantDef, q: int, paramStr, latestSet,
                    handlerInvokes: string, stores: var string): string =
  ## A `[stream]`/`[signal]`/`[latest]` event (DESIGN-interrupt-events §5).
  ## On metal the raise only POSTS (safe inside an interrupt) and readies the
  ## registry's delivery frame; the handlers run there, after the interrupt
  ## returns. A hosted build has no interrupts, so it delivers at once.
  var store = ""
  var post = "    let tuckCs = tuckCriticalEnter()\n"
  var fieldsTuple: seq[string]
  for f in v.fields: fieldsTuple.add f.name & ": " & f.name
  let item = if v.fields.len == 0: "true" else: "(" & fieldsTuple.join(", ") & ")"
  case v.delivery
  of edStream:
    let buf = eventStore(d, v, "Q")
    let head = eventStore(d, v, "QHead")
    let count = eventStore(d, v, "QCount")
    let dropped = eventStore(d, v, "Dropped")
    store = "  var " & buf & "*: array[" & $q & ", " & eventTuple(v) & "]\n" &
            "  var " & head & "*, " & count & "*: int\n" &
            "  var " & dropped & "*: uint32   ## overflowed posts, counted\n"
    post.add "    if " & count & " < " & $q & ":\n" &
             "      " & buf & "[(" & head & " + " & count & ") mod " & $q & "] = " & item & "\n" &
             "      inc " & count & "\n"
    if v.overflow == "drop_oldest":
      post.add "    else:\n" &
               "      " & buf & "[" & head & "] = " & item & "\n" &
               "      " & head & " = (" & head & " + 1) mod " & $q & "\n" &
               "      inc " & dropped & "\n"
    else:
      post.add "    else:\n      inc " & dropped & "   # drop_newest\n"
  of edSignal:
    store = "  var " & eventStore(d, v, "Sig") & "*: uint32\n"
    post.add "    inc " & eventStore(d, v, "Sig") & "\n"
  of edLatest:
    store = "  var " & eventStore(d, v, "Slot") & "*: " & eventTuple(v) & "\n" &
            "  var " & eventStore(d, v, "Has") & "*: bool\n"
    post.add "    " & eventStore(d, v, "Slot") & " = " & item & "\n" &
             "    " & eventStore(d, v, "Has") & " = true\n"
  of edNone: discard
  post.add "    tuckCriticalExit(tuckCs)\n" &
           "    tuckDeliveryPost(tuckDeliverˑ" & d.name & ", tuckDrainˑ" & d.name & ")\n"
  # The stores go first in the file: Nim's codeReordering does not reach
  # into a `when` block, so the drain and the raise must come after them.
  stores.add "when defined(freestanding):\n" & store & "\n"
  "proc " & raiseProcName(d.name, v.name) & "*(" & paramStr & ") =\n" &
    "  when defined(freestanding):\n" & post &
    "  else:\n    " & latestSet & "\n" & handlerInvokes.indent(2) & "\n\n"

proc genEventDrainPart(d: Decl, v: VariantDef, q: int, latestSet,
                       handlerInvokes: string): string =
  ## One event's share of the registry's drain: take ONE posted occurrence
  ## (a stream item, a signal's merged count, the latest slot) and run the
  ## handlers on it. The drain is called until it finds nothing.
  var take = "  block:\n    var tuckGot = false\n"
  var bindFields = ""
  for f in v.fields: bindFields.add "      let " & f.name & " = tuckItem." & f.name & "\n"
  case v.delivery
  of edStream:
    let buf = eventStore(d, v, "Q")
    let head = eventStore(d, v, "QHead")
    let count = eventStore(d, v, "QCount")
    take.add "    var tuckItem: " & eventTuple(v) & "\n" &
             "    let tuckCs = tuckCriticalEnter()\n" &
             "    if " & count & " > 0:\n" &
             "      tuckItem = " & buf & "[" & head & "]\n" &
             "      " & head & " = (" & head & " + 1) mod " & $q & "\n" &
             "      dec " & count & "\n" &
             "      tuckGot = true\n" &
             "    tuckCriticalExit(tuckCs)\n"
  of edSignal:
    let sig = eventStore(d, v, "Sig")
    take.add "    let tuckCs = tuckCriticalEnter()\n" &
             "    tuckGot = " & sig & " > 0\n" &
             "    " & sig & " = 0\n" &
             "    tuckCriticalExit(tuckCs)\n"
  of edLatest:
    take.add "    var tuckItem: " & eventTuple(v) & "\n" &
             "    let tuckCs = tuckCriticalEnter()\n" &
             "    if " & eventStore(d, v, "Has") & ":\n" &
             "      tuckItem = " & eventStore(d, v, "Slot") & "\n" &
             "      " & eventStore(d, v, "Has") & " = false\n" &
             "      tuckGot = true\n" &
             "    tuckCriticalExit(tuckCs)\n"
  of edNone: discard
  take & "    if tuckGot:\n      result = true\n" & bindFields &
    "      " & latestSet & "\n" & handlerInvokes.indent(4) & "\n"

proc genRegistryDrain(d: Decl, parts: seq[string]): string =
  ## The registry's delivery frame body (tuck_actors_metal.TuckDelivery).
  "when defined(freestanding):\n" &
    ("var tuckDeliverˑ" & d.name & ": TuckDelivery\n" &
     "proc tuckDrainˑ" & d.name & "(): bool {.nimcall, gcsafe.} =\n" &
     "  {.cast(gcsafe).}:\n" & parts.join("").indent(2)).indent(2) & "\n\n"

proc genRegistry*(ctx: var CodegenCtx, d: Decl): string =
  ## An event registry as Nim: a kind enum, a ref-object event holding every
  ## variant's fields, the `latest<Name>` global, and one raise proc per event
  ## that fills it and calls every handler registered for that event.
  let msgEnumName = d.name & "Kind"
  var enumVariants: seq[string]
  var fieldsStr: seq[string]
  var seenFields = initHashSet[string]()
  for v in d.variants:
    enumVariants.add(v.name)
    for f in v.fields:
      if f.name notin seenFields:
        seenFields.incl(f.name)
        fieldsStr.add("  " & f.name & "*: " & genType(f.typ))

  let enumStr = "type " & msgEnumName & "* = enum " & enumVariants.join(", ") & "\n"
  let fieldsBody = if fieldsStr.len > 0: fieldsStr.join("\n") else: ""
  # TWO spaces, matching the payload fields built above. This line used to
  # indent `kind*` by four while every payload field used two, which nim
  # rejects outright ("invalid indentation") — so ANY registry whose event
  # carries a payload emitted Nim that could not compile. Invisible because
  # no registry example has an `fn main`, making `tuck build` a library
  # build that never hands the output to nim.
  let typeStr = "type " & d.name & "* = ref object\n  " & TagField &
                "*: " & msgEnumName & "\n" & fieldsBody & "\n"
  let globalVarStr = "var latest" & d.name & "*: " & d.name & "\n\n"

  # NO forward declarations for the handlers HERE. A handler is an ordinary
  # top-level fn and the file's own forward-declaration block already
  # declares it; emitting a second one made the proc declared TWICE, which
  # the emitted file's `{.experimental: "codeReordering".}` rejects —
  # "implementation of 'tuck_SystemEvents_PlaybackStarted' expected", with
  # the implementation sitting further down the same file.
  var raiseProcsStr = ""
  var drainParts: seq[string]
  var stores, queuedRaises: string   # metal delivery: stores, then drain, then raises
  for v in d.variants:
    var params: seq[string]
    var assignParts: seq[string]
    for f in v.fields:
      params.add(f.name & ": " & genType(f.typ))
      assignParts.add(f.name & ": " & f.name)
    let paramStr = params.join(", ")
    let assignStr = if assignParts.len > 0: ", " & assignParts.join(", ") else: ""

    let handlerInvokes = ctx.handlerInvokes(d, v, paramStr, raiseProcsStr)
    let latestSet = "latest" & d.name & " = " & d.name & "(" & TagField & ": " &
                    v.name & assignStr & ")"
    if v.delivery == edNone:
      raiseProcsStr.add("proc " & raiseProcName(d.name, v.name) & "*(" & paramStr &
                        ") =\n  " & latestSet & "\n" & handlerInvokes & "\n\n")
    else:
      let q = ctx.res.eventQueues.getOrDefault(writtenName(d) & "." & v.name,
                                               DefaultEventQueue)
      queuedRaises.add genQueuedRaise(d, v, q, paramStr, latestSet,
                                      handlerInvokes, stores)
      drainParts.add genEventDrainPart(d, v, q, latestSet, handlerInvokes)

  if drainParts.len > 0:
    raiseProcsStr.add stores & genRegistryDrain(d, drainParts) & queuedRaises
  return enumStr & typeStr & "\n" & globalVarStr & raiseProcsStr
