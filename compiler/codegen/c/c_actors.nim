# compiler/codegen/c/c_actors.nim
#
# Actors (spec Part 9). Each is one static of its own struct, a mailbox, a slot
# the scheduler knows it by, a C fn per handler, one that empties the mailbox,
# and one per message that puts it there. Every actor runs on main's thread
# (`--actors:single`, what C does unless told otherwise), so a read of a field
# from outside is a plain read; or on its own (`--actors:thread`, and `batch`,
# where the runtime sends in runs: the text is the same), and then a
# word is read as it is and anything larger is asked for (tuck_task.h).
import std/[sets, strutils, tables]
import ../../[ast, ast_query, actor_mode, codegen_common, concurrency, resolution]
import ./c_ctx, ./c_types, ./c_helpers, ./c_instances, ./c_literals, ./c_ops, ./c_registry, ./c_store

proc actorThreads*(): bool = actorPolicy.mode != amSingle and not bareBuild()

type Actor = object
  d: Decl
  home: ModuleId
  name: string          ## what its C names start with; the program's own fns
                        ## follow it with one `ˑ`, what is made here with two
  handlers: seq[ActorMsgHandler]

proc state(a: Actor): string = a.name & "ˑˑstate"
proc slot(a: Actor): string = a.name & "ˑˑslot"
proc box(a: Actor, urgent: bool): string = a.name & (if urgent: "ˑˑurgent" else: "ˑˑbox")
proc message(a: Actor): string = a.name & "ˑˑmsg"
proc isUrgent(a: Actor, h: ActorMsgHandler): bool = urgentSend(a.d, h.name)

proc actorOf(ctx: CCodegenCtx, d: Decl, home: ModuleId): Actor =
  Actor(d: d, home: home, name: ctx.globalName(home, d.name), handlers: collectHandlers(d))

proc noArgs(): Table[string, Type] = initTable[string, Type]()

proc addActorMembers*(ctx: var CCodegenCtx) =
  ## Every actor's own fns, under the names calls reach them by.
  for i in 0 ..< ctx.prog.mods.len:
    let home = ctx.prog.mods[i].id
    for d in ctx.prog.mods[i].decls(dkActor):
      if d.origin != NoModule or isActorTemplate(d): continue
      for m in actorMemberFns(d):
        let name = memberProcName(d.name, m.name)
        ctx.prog.fns[(home, name)] = FnEntry(d: m, home: home, name: name,
                                             owner: ctx.actorOf(d, home).state)

# --- what the program declares for one -----------------------------------------------

proc genState(ctx: var CCodegenCtx, a: Actor) =
  var fields = ""
  for f in a.d.actorFields: fields.add "  " & ctx.cType(f.typ) & " " & cName(f.name) & ";\n"
  if fields == "": fields = "  char none;\n"
  ctx.prog.globals.add "static struct {\n" & fields & "} " & a.state & ";\n"

proc genMessage(ctx: var CCodegenCtx, a: Actor) =
  ## The envelope: which message, and what it carries.
  var carried = ""
  for i, h in a.handlers:
    if h.params.len == 0: continue
    carried.add "    struct {"
    for p in h.params: carried.add " " & ctx.cType(p.typ) & " " & cName(p.name) & ";"
    carried.add " } m" & $i & ";\n"
  if carried != "": carried = "  union {\n" & carried & "  } u;\n"
  ctx.prog.types.add "typedef struct {\n  int kind;\n" & carried & "} " & a.message & ";\n"

proc genBox(ctx: var CCodegenCtx, a: Actor, urgent: bool) =
  ## Two buffers of the declared size: senders fill one while the other empties.
  let box = a.box(urgent)
  let size = actorQueueSize(ctx.module, a.d)
  if bareBuild():      # a ring, and the one message being handled (tuck_metal.c)
    ctx.prog.globals.add "static " & a.message & " " & box & "ˑroom[" & size & "], " & box & "ˑone;\n" &
      "static tk_box " & box & " = {{" & box & "ˑroom, &" & box & "ˑone}, {0, 0}, " & size & ", 0};\n"
    return
  ctx.prog.globals.add "static " & a.message & " " & box & "ˑroom[2][" & size & "];\n" &
    "static tk_box " & box & " = {{" & box & "ˑroom[0], " & box & "ˑroom[1]}, {0, 0}, " & size & ", 0};\n"

proc handlerEntry(a: Actor, h: ActorMsgHandler): FnEntry =
  let d = Decl(span: a.d.span, kind: dkFn, id: a.d.id, name: h.name, fnParams: h.params, fnBody: h.body)
  FnEntry(d: d, home: a.home, name: a.d.name & "ˑˑon" & h.name, owner: a.state)

proc genHandle(ctx: var CCodegenCtx, a: Actor) =
  ## One message to its handler.
  var arms = ""
  for i, h in a.handlers:
    var args: seq[string]
    for p in h.params: args.add "m->u.m" & $i & "." & cName(p.name)
    arms.add "  case " & $i & ": " & ctx.handlerCall(a.handlerEntry(h), args) & "; break;\n"
  ctx.prog.bodies.add "static void " & a.name & "ˑˑhandle(" & a.message & " *m) {\n" &
    "  switch (m->kind) {\n" & arms & "  }\n  tk_handled(&" & a.slot & ");\n}\n\n"

proc genDrain(ctx: var CCodegenCtx, a: Actor) =
  ## Everything waiting, in order; an actor with an `[urgent]` message looks
  ## for one before each ordinary one (spec 9.1).
  let head = "static bool " & a.name
  let each = "  for (int64_t i = 0; i < n; i++) "
  let one = a.name & "ˑˑhandle((" & a.message & " *)batch + i);"
  template taken(urgent: bool): string =
    "  void *batch;\n  int64_t n = tk_box_take(&" & a.box(urgent) & ", &batch, sizeof(" & a.message & "));\n"
  let urgent = actorHasUrgent(a.d)
  let first = a.name & "ˑˑfirst()"
  if urgent:
    ctx.prog.bodies.add head & "ˑˑfirst(void) {\n" & taken(true) & each & one & "\n  return n > 0;\n}\n\n"
  ctx.prog.bodies.add head & "ˑˑdrain(void) {\n" &
    (if urgent: "  bool did = " & first & ";\n" else: "") & taken(false) &
    each & (if urgent: "{\n    " & one & "\n    " & first & ";\n  }\n" else: one & "\n") &
    "  return n > 0" & (if urgent: " || did" else: "") & ";\n}\n\n"

proc sendName(a: Actor, h: ActorMsgHandler): string = a.name & "ˑˑsend" & h.name

proc genSender(ctx: var CCodegenCtx, a: Actor, i: int, h: ActorMsgHandler) =
  ## The message is moved into the mailbox: the ownership rules made it the
  ## actor's own (rule T). One that is not taken is dropped here.
  var params, given: seq[string]
  var drops = ""
  for p in h.params:
    let s = ctx.shapeOf(p.typ)
    params.add s.c & " " & cName(p.name)
    given.add "." & cName(p.name) & " = " & cName(p.name)
    if ctx.owns(s): drops.add " " & ctx.dropStmt(s, cName(p.name))
  let sig = "static void " & a.sendName(h) & "(" & (if params.len == 0: "void" else: params.join(", ")) & ")"
  let full = [ofWait: "TK_WAIT", ofDrop: "TK_DROP", ofAssert: "TK_ASSERT"][actorOnFull(a.d)]
  let now = if a.isUrgent(h): " | TK_NOW" else: ""
  let put = "tk_send(&" & a.slot & ", &" & a.box(a.isUrgent(h)) & ", &m, sizeof m, " & full & now & ", " &
            cString(actorLabel(a.d, a.d.name)) & ")"
  ctx.prog.protos.add sig & ";\n"
  ctx.prog.bodies.add sig & " {\n  " & a.message & " m = {.kind = " & $i &
    (if given.len == 0: "" else: ", .u.m" & $i & " = {" & given.join(", ") & "}") & "};\n" &
    (if drops == "": "  " & put & ";\n" else: "  if (!" & put & ") {" & drops & " }\n") & "}\n\n"

proc genActor(ctx: var CCodegenCtx, a: Actor) =
  ctx.inModule(a.home, noArgs()):
    ctx.genState(a)
    if a.handlers.len > 0:
      ctx.prog.usesTask = true
      ctx.genMessage(a)
      ctx.prog.globals.add "static tk_actor " & a.slot & ";\n"
      ctx.genBox(a, false)
      if actorHasUrgent(a.d): ctx.genBox(a, true)
      ctx.genHandle(a)
      ctx.genDrain(a)
      for i, h in a.handlers: ctx.genSender(a, i, h)

proc requestActor(ctx: var CCodegenCtx, d: Decl, home: ModuleId): Actor =
  result = ctx.actorOf(d, home)
  let a = result
  ctx.once(a.state): ctx.genActor(a)

proc requestActor*(ctx: var CCodegenCtx, d: Decl) =
  ## One the current module declares, whether anything names it or not.
  if not isActorTemplate(d) and d.origin == NoModule: discard ctx.requestActor(d, ctx.module.id)

proc actorNamed(ctx: var CCodegenCtx, name: string): Actor =
  ## The actor `name` reaches from here, and what the program needs of it.
  let origin = actorOrigin(ctx.module, ctx.realModules, name)
  let home = if origin == NoModule: ctx.module.id else: origin
  let d = ctx.moduleAt(home).findDecl(dkActor, name)
  if d == nil: cUnsupported("the actor '" & name & "'")
  ctx.requestActor(d, home)

# --- using one ---------------------------------------------------------------------------

proc actorField*(ctx: var CCodegenCtx, e: Expr): string =
  ## `Log.count`, from outside or in the actor's own code. Its thread may be
  ## writing the word: the C compiler must read it each time it is asked for.
  let state = ctx.actorNamed(e.receiver.refName).state
  result = state & "." & cName(e.fieldName)
  if not actorThreads() or ctx.owner == state: return
  let s = ctx.shapeFor(e)
  if s.kind in {skInt, skFloat, skBool, skEnum}: result = "(*(volatile " & s.c & " *)&" & result & ")"

proc genCSend*(ctx: var CCodegenCtx, e: Expr) =
  ## `Actor send handler {payload}`.
  let a = ctx.actorNamed(e.sendActor)
  let payload = if e.sendPayload != nil and e.sendPayload.kind == exkStruct: e.sendPayload.fields
                else: @[]
  for h in a.handlers:
    if h.name != e.sendHandler: continue
    var want: seq[Shape]
    var values: seq[Expr]
    ctx.inModule(a.home, noArgs()):
      for p in h.params: want.add ctx.shapeOf(p.typ)
    for p in h.params:
      for f in payload:
        if f.name == p.name: values.add f.value
    if values.len != h.params.len: cUnsupported("this payload of '" & h.name & "'", e)
    ctx.line(a.sendName(h) & "(" & ctx.genOperands(values, want).join(", ") & ");")
    return
  cUnsupported("the message '" & e.sendHandler & "'", e)

proc genAsker(ctx: var CCodegenCtx, e: Expr, read: string): string =
  ## The fn that sends `read(args)` to the actor's thread and waits for what it
  ## answers. The request is a struct on the asker's stack.
  result = read & "ˑˑask"
  let name = result
  if not ctx.firstTime(name): return
  let ret = ctx.shapeFor(e)
  var params = "tk_actor *a"
  var fields, given, passed = ""
  for i, a in e.args[2 .. ^1]:
    let v = ctx.shapeFor(a).c & " v" & $i
    params.add ", " & v
    fields.add " " & v & ";"
    given.add ", .v" & $i & " = v" & $i
    passed.add (if i == 0: "" else: ", ") & "r->v" & $i
  let (keep, give) = if ret.kind == skVoid: ("", "") else: ("r->got = ", "  return r.got;\n")
  if ret.kind != skVoid: fields.add " " & ret.c & " got;"
  let sig = "static " & ret.c & " " & name & "(" & params & ")"
  let struct = "struct " & name
  ctx.prog.protos.add sig & ";\n"
  ctx.prog.bodies.add struct & " { tk_ask ask;" & fields & " };\n" &
    "static void " & name & "ˑrun(tk_ask *q) {\n  " & struct & " *r = (" & struct & " *)q;\n  " &
    keep & read & "(" & passed & ");\n}\n" &
    sig & " {\n  " & struct & " r = {.ask.run = " & name & "ˑrun" & given & "};\n" &
    "  tk_ask_of(a, &r.ask);\n" & give & "}\n\n"

proc askText(ctx: var CCodegenCtx, e: Expr): string =
  ## A read of another actor's text, list or record: a call of the fn that
  ## makes the copy, where nothing runs beside it, or a request to that thread.
  var args: seq[string]
  for a in e.args[2 .. ^1]: args.add ctx.genCExpr(a)
  var read = ctx.genCExpr(e.args[1])
  if actorThreads():
    read = ctx.genAsker(e, read)
    args.insert "&" & ctx.actorNamed(e.args[0].refName).slot
  read & "(" & args.join(", ") & ")"

proc waitText(ctx: var CCodegenCtx, e: Expr, slot: string): string =
  let pred = ctx.genCExpr(e.args[1])
  if actorThreads(): "tk_wait_on(" & slot & ", " & pred & ", " & $(actorMemberReads(e) != "") & ")"
  else: "tk_wait_until(" & pred & ")"

proc asActorCall*(ctx: var CCodegenCtx, e: Expr): string =
  ## A built-in member of an actor, or its own member fn called from its own
  ## code. "" for any other call.
  let member = actorMemberCallee(ctx.res, e)
  if member != "":
    let f = ctx.lookupFn(member)
    var args: seq[string]
    for a in ctx.genOperands(e.args, @[]): args.add a
    return ctx.handlerCall(f, args)
  let rt = actorMemberRt(e)
  if rt == "": return ""
  if bareBuild() and rt notin ["tuckAsk", "tuckWaitOn"]: cUnsupported("a ping " & bareName(), e)
  let slot = "&" & ctx.actorNamed(e.args[0].refName).slot
  case rt
  of "tuckAsk": ctx.askText(e)
  of "tuckWaitOn": ctx.waitText(e, slot)
  of "tuckAlive": "(tk_ping_ns(" & slot & ", " & ctx.genCExpr(e.args[1]) & ") >= 0)"
  else:
    let ns = ctx.fresh()
    ctx.line("int64_t " & ns & " = tk_ping_ns(" & slot & ", " & ctx.genCExpr(e.args[1]) & ");")
    "(" & ctx.shapeFor(e).c & "){.status = " & ns & " < 0 ? TK_ABSENT : TK_OK, .value = " & ns & " / 1000}"

# --- the program's start and end ------------------------------------------------------------

proc runningActors(ctx: var CCodegenCtx): seq[Actor] =
  ## The entry module's, then every other module's.
  let entry = ctx.moduleAt(ctx.prog.entry)
  for id in @[entry.id] & actorBootModules(entry, ctx.realModules):
    for d in ctx.moduleAt(id).decls(dkActor):
      if d.origin == NoModule and not isActorTemplate(d): result.add ctx.requestActor(d, id)

proc genActorsBoot*(ctx: var CCodegenCtx): string =
  ## Their fields' starting values (#87), then each is started.
  for a in ctx.runningActors:
    ctx.inModule(a.home, noArgs()):
      result.add ctx.capture do:
        for f in a.d.actorFields:
          if f.default != nil:
            let v = ctx.genAs(f.default, ctx.shapeOf(f.typ))
            ctx.line(a.state & "." & cName(f.name) & " = " & v & ";")
        if a.handlers.len > 0:
          ctx.line("tk_actor_start(&" & a.slot & ", " & a.name & "ˑˑdrain, " &
                   $(actorStarter(a.d) == "tuckStartActorFrame") & ");")

proc actorsAtExit*(ctx: var CCodegenCtx): string =
  ## Their state lives to the end by design; a tracked build hands it back, so
  ## that the report names what the program leaked.
  for a in ctx.runningActors:
    ctx.inModule(a.home, noArgs()):
      for f in a.d.actorFields:
        let s = ctx.shapeOf(f.typ)
        if ctx.owns(s): result.add "  " & ctx.dropStmt(s, a.state & "." & cName(f.name)) & "\n"
  if result != "": result = "#ifdef TUCK_TRACK\n" & result & "#endif\n"
