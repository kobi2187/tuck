# compiler/codegen/c/c_store.nim
#
# Storage a program declares: slabs, arenas, pools, resource tables. Each is
# one static of tuck_store.h's type, written the first time something uses it;
# an operation is that runtime's fn, given the size of a cell.
import std/[sets, tables]
import ../../[ast, ast_query, codegen_common, name_prefix, resolution]
import ./c_ctx, ./c_types, ./c_helpers, ./c_instances, ./c_literals

proc declared(ctx: CCodegenCtx, name: string, kind: DeclKind): (Decl, ModuleId) =
  ## The declaration `name` reaches from this module, and where it stands.
  let home = declOrigin(ctx.module, ctx.realModules, name, {kind})
  if home == NoModule: (ctx.module.findDecl(kind, name), ctx.module.id)
  else: (ctx.moduleAt(home).findDecl(kind, name), home)

proc globalName*(ctx: CCodegenCtx, home: ModuleId, name: string): string =
  ## A module-level name; another module's carries the module's.
  if home == ctx.prog.entry: cName(name)
  else: moduleSlug(home) & "ˑ" & cName(name)

# --- slabs and arenas --------------------------------------------------------------

type SlabUse = object
  d: Decl
  name: string      ## the static
  cell: string      ## the C type of a cell
  elem: Shape

proc flat(u: SlabUse): string = $(u.d.slabStorage != ssChunked)

proc cellArgs(u: SlabUse): string = "sizeof(" & u.cell & "), " & u.flat

proc useOf(ctx: var CCodegenCtx, d: Decl, home: ModuleId): SlabUse =
  let name = ctx.globalName(home, d.name)
  result = SlabUse(d: d, name: name, cell: "cellˑ" & name)
  ctx.inModule(home, initTable[string, Type]()): result.elem = ctx.shapeOf(d.slabElem)
  let u = result
  ctx.once(name):
    ctx.prog.usesStore = true
    ctx.prog.globals.add "typedef struct { tk_cell h; " & u.elem.c & " v; } " & u.cell & ";\n"
    var room = ""
    if d.slabStorage == ssFixed:
      ctx.prog.globals.add "static " & u.cell & " cellsˑ" & name & "[" & $max(d.slabCount, 1) & "];\n"
      room = ", .base = (char *)cellsˑ" & name & ", .cap = " & $d.slabCount & ", .fixed = true"
    ctx.prog.globals.add "static tk_slab " & name & " = {.name = " & cString(slabLabel(d)) & room & "};\n"

proc slabUse(ctx: var CCodegenCtx, name: string): SlabUse =
  let (d, home) = ctx.declared(name, dkSlab)
  ctx.useOf(d, home)

proc cellText(u: SlabUse, r: string): string =
  ## The value in the cell `r` names, checked: a place.
  "((" & u.cell & " *)tk_slab_cell(&" & u.name & ", " & r & ", " & u.cellArgs & "))->v"

proc refText(ctx: var CCodegenCtx, r: Expr): string =
  ## A reference, as something that can be read twice.
  let text = ctx.genCExpr(r)
  if ctx.isPlace(r): text else: ctx.temp(ctx.shapeOf(Type(kind: tkNamed, name: "tk_ref")), text)

proc genCSlabCell*(ctx: var CCodegenCtx, e: Expr): string =
  let u = ctx.slabUse(e.cellSlab.refName)
  u.cellText(ctx.refText(e.cellRef))

proc budgetOf(ctx: var CCodegenCtx, d: Decl): string =
  ## The static holding the budget of the arena whose slab `d` is, or "".
  let arena = arenaOfSlab(ctx.module, ctx.realModules, d)
  if arena == nil or arena.arenaSize <= 0: return ""
  let (_, home) = ctx.declared(arena.name, dkArena)
  result = ctx.globalName(home, arena.name)
  let name = result
  ctx.once(name):
    ctx.prog.globals.add "static tk_budget " & name & " = {" & $arena.arenaSize & ", 0};\n"

proc genNew(ctx: var CCodegenCtx, e: Expr, u: SlabUse): string =
  ## A cell holding the value. Where there may be none, the answer is a `?Ref`
  ## and a value that found no room is dropped.
  let v = ctx.temp(u.elem, ctx.genAs(e.slabValue, u.elem))
  let budget = ctx.budgetOf(u.d)
  let r = ctx.temp(ctx.shapeOf(Type(kind: tkNamed, name: "tk_ref")), "{0}")
  let made = "tk_slab_new(&" & u.name & ", " & u.cellArgs & ", &" & r & ")"
  let c = ctx.fresh()
  ctx.line(u.cell & " *" & c & " = " & (if budget == "": made
    else: "tk_charge(&" & budget & ", " & $u.d.slabCost & ") ? " & made & " : 0") & ";")
  if budget == "" and u.d.slabStorage != ssFixed:
    ctx.line(c & "->v = " & v & ";")
    return r
  let lost = ctx.dropStmt(u.elem, v)
  ctx.line("if (" & c & ") " & c & "->v = " & v & ";" & (if lost == "": "" else: " else " & lost))
  "(" & ctx.shapeFor(e).c & "){.status = " & c & " ? TK_OK : TK_ABSENT, .value = " & r & "}"

proc resetText(ctx: var CCodegenCtx, u: SlabUse): string =
  ## Every cell free, what each held dropped.
  let drop = ctx.dropStmt(u.elem, "c->v")
  if drop != "":
    result = "for (uint32_t i = 0; i < " & u.name & ".len; i++) { " & u.cell & " *c = (" & u.cell &
      " *)tk_slab_at(&" & u.name & ", i, " & u.cellArgs & "); if (c->h.link == TK_CELL_LIVE) " &
      drop & " } "
  result.add "tk_slab_reset(&" & u.name & ");"

proc genFree(ctx: var CCodegenCtx, u: SlabUse, r: string) =
  let c = ctx.fresh()
  ctx.line(u.cell & " *" & c & " = tk_slab_cell(&" & u.name & ", " & r & ", " & u.cellArgs & ");")
  let drop = ctx.dropStmt(u.elem, c & "->v")
  if drop != "": ctx.line(drop)
  ctx.line("tk_slab_free(&" & u.name & ", " & r & ", &" & c & "->h);")

proc genSet(ctx: var CCodegenCtx, e: Expr, u: SlabUse, r: string) =
  ## The old value is the cell's: dropped once the new one exists.
  ctx.line("(void)" & u.cellText(r) & ";")
  let v = ctx.temp(u.elem, ctx.genAs(e.slabValue, u.elem))
  let drop = ctx.dropStmt(u.elem, u.cellText(r))
  if drop != "": ctx.line(drop)
  ctx.line(u.cellText(r) & " = " & v & ";")

proc genCSlabOp*(ctx: var CCodegenCtx, e: Expr): string =
  let u = ctx.slabUse(e.slabRef.refName)
  let r = if e.slabArg == nil: "" else: ctx.refText(e.slabArg)
  case e.slabOp
  of soNew: return ctx.genNew(e, u)
  of soLive: return "tk_slab_live(&" & u.name & ", " & r & ", " & u.cellArgs & ")"
  of soCount: return u.name & ".live"
  of soGet: return u.cellText(r)
  of soFree: ctx.genFree(u, r)
  of soSet: ctx.genSet(e, u, r)
  of soReset: ctx.line("{ " & ctx.resetText(u) & " }")

proc genCArenaReset*(ctx: var CCodegenCtx, e: Expr) =
  let (d, home) = ctx.declared(e.arenaRef.refName, dkArena)
  for s in slabsOfArena(ctx.moduleAt(home), d):
    ctx.line("{ " & ctx.resetText(ctx.useOf(s, home)) & " }")
    let budget = ctx.budgetOf(s)
    if budget != "": ctx.line(budget & ".used = 0;")

proc slabsAtExit(ctx: var CCodegenCtx, m: Module): string =
  ## Say what was never freed; under the tracker, hand the storage back.
  var release = ""
  for s in reportedSlabs(m, ctx.realModules):
    let name = ctx.globalName(if s.origin == NoModule: ctx.prog.entry else: s.origin, s.name)
    if name in ctx.prog.done: result.add "  tk_slab_report(&" & name & ");\n"
  for s in allSlabs(m, ctx.realModules):
    let home = if s.origin == NoModule: ctx.prog.entry else: s.origin
    if ctx.globalName(home, s.name) notin ctx.prog.done: continue
    let u = ctx.useOf(ctx.moduleAt(home).findDecl(dkSlab, s.name), home)
    release.add "  { " & ctx.resetText(u) & " }\n  tk_slab_release(&" & u.name & ", sizeof(" &
                u.cell & "));\n"
  if release != "": result.add "#ifdef TUCK_TRACK\n" & release & "#endif\n"

# --- pools ------------------------------------------------------------------------------

proc poolUse(ctx: var CCodegenCtx, name: string): (string, Shape) =
  ## A pool's static, and what its cells hold.
  let (d, home) = ctx.declared(name, dkPool)
  let n = ctx.globalName(home, name)
  var elem: Shape
  ctx.inModule(home, initTable[string, Type]()): elem = ctx.shapeOf(d.poolElem)
  ctx.once(n):
    ctx.prog.usesStore = true
    let count = "[" & $d.poolCount & "];\n"
    ctx.prog.globals.add "static " & elem.c & " cellsˑ" & n & count &
      "static uint32_t genˑ" & n & count & "static uint8_t stateˑ" & n & count &
      "static tk_pool " & n & " = {" & $d.poolCount & ", genˑ" & n & ", stateˑ" & n & "};\n"
  (n, elem)

proc genPoolWrite(ctx: var CCodegenCtx, e: Expr, pool: string, elem: Shape, h: string) =
  let v = ctx.temp(elem, ctx.genAs(e.poolValue, elem))
  let place = "cellsˑ" & pool & "[" & h & ".slot]"
  ctx.line("tk_pool_cell(&" & pool & ", " & h & ", \"write\");")
  let drop = ctx.dropStmt(elem, place)
  if drop != "": ctx.line(drop)
  ctx.line(place & " = " & v & ";")
  ctx.line("stateˑ" & pool & "[" & h & ".slot] = TK_CELL_PRESENT;")

proc genPoolRead(ctx: var CCodegenCtx, e: Expr, pool, h: string): string =
  let i = ctx.fresh()
  ctx.line("uint32_t " & i & " = tk_pool_cell(&" & pool & ", " & h & ", \"read\");")
  let s = ctx.shapeFor(e)
  ctx.temp(s, "stateˑ" & pool & "[" & i & "] == TK_CELL_PRESENT ? (" & s.c &
    "){.status = TK_OK, .value = cellsˑ" & pool & "[" & i & "]} : (" & s.c & "){.status = TK_ABSENT}")

proc genCPoolOp*(ctx: var CCodegenCtx, e: Expr): string =
  let (pool, elem) = ctx.poolUse(e.poolRef.refName)
  if e.poolOp == poAcquire:
    let r = ctx.temp(ctx.shapeOf(Type(kind: tkNamed, name: "tk_ref")), "{0}")
    let ok = ctx.temp(ctx.shapeOf(Type(kind: tkNamed, name: "bool")),
                      "tk_pool_acquire(&" & pool & ", &" & r & ")")
    return "(" & ctx.shapeFor(e).c & "){.status = " & ok & " ? TK_OK : TK_ABSENT, .value = " & r & "}"
  let h = ctx.refText(e.poolHandle)
  template filled(what: string): string =
    "&cellsˑ" & pool & "[tk_pool_fill(&" & pool & ", " & h & ", \"" & what & "\")]"
  case e.poolOp
  of poAcquire: discard
  of poRelease:
    ctx.line("stateˑ" & pool & "[tk_pool_cell(&" & pool & ", " & h & ", \"release\")] = TK_CELL_FREE;")
  of poRead: return ctx.genPoolRead(e, pool, h)
  of poWrite: ctx.genPoolWrite(e, pool, elem, h)
  of poAddr: return "(uint8_t *)" & filled("addr")
  of poAddress: return "(uint32_t)(uintptr_t)" & filled("address")

# --- resources -----------------------------------------------------------------------------

proc onFinish(f: ResourceOnFinish): string =
  case f
  of rfNone: "0"
  of rfFlush: "tk_res_flush"
  of rfShutdown: "tk_res_shutdown"

proc policyTag(p: ResourcePolicy): string =
  case p
  of rpStrict: "TK_STRICT"
  of rpLazy: "TK_LAZY"
  of rpExit: "TK_AT_EXIT"

proc genCResourceTables*(ctx: var CCodegenCtx, d: Decl) =
  ## Every kind's table (spec 7.4).
  for k in d.resKinds:
    ctx.prog.usesStore = true
    let table = resourceTableName(k.name)
    if bareBuild() and k.onFinish != rfNone:
      cUnsupported("`on_finish: " & (if k.onFinish == rfFlush: "flush" else: "shutdown") &
                   "`, a call of the operating system's, " & bareName())
    # Without an OS a cap is memory the image sets aside, not a first allocation.
    var room = ""
    if bareBuild() and k.cap > 0:
      ctx.prog.globals.add "static tk_held " & table & "ˑheld[" & $k.cap & "];\n" &
        "static int32_t " & table & "ˑorder[" & $k.cap & "];\n"
      room = ", .held = " & table & "ˑheld, .order = " & table & "ˑorder, .room = " & $k.cap
    ctx.prog.globals.add "static tk_resources " & table & " = {.kind = " &
      cString(k.name) & ", .cap = " & $k.cap & ", .policy = " & policyTag(k.policy) &
      ", .full_is_error = " & $(k.onFull == rofError) & ", .batch = " & $k.sweepBatch &
      ", .on_finish = " & onFinish(k.onFinish) & room & "};\n"

proc genCFinish*(ctx: var CCodegenCtx, e: Expr): string =
  "tk_finish(&" & resourceTableName(e.finishKind) & ", " & ctx.genCExpr(e.finishHandle) & ")"

proc genCAcquire*(ctx: var CCodegenCtx, e: Expr): string =
  let handle = ctx.temp(ctx.shapeOf(Type(kind: tkNamed, name: "i64")),
                        "(int64_t)(" & ctx.genCExpr(e.acquireRef) & ")")
  let r = ctx.temp(ctx.shapeOf(Type(kind: tkNamed, name: "tk_ref")), "{0}")
  let ok = ctx.temp(ctx.shapeOf(Type(kind: tkNamed, name: "bool")),
    "tk_acquire(&" & resourceTableName(e.acquireKind) & ", " & handle & ", " &
    cString(acquireSite(e, ctx.moduleName)) & ", &" & r & ")")
  "(" & ctx.shapeFor(e).c & "){.status = " & ok & " ? TK_OK : TK_ABSENT, .value = " & r & "}"

proc grownTablesAtUnload*(m: Module): string =
  ## A kernel module gives back the tables that grew: one with a cap is static.
  for d in m.decls:
    if d != nil and d.kind == dkResources:
      for k in d.resKinds:
        if k.cap == 0: result.add "tk_resources_close(&" & resourceTableName(k.name) & "); "

proc storesAtExit*(ctx: var CCodegenCtx, m: Module): string =
  ## What the end of the program does to them: close the resources, the last
  ## kind declared first, then report the slabs.
  for d in m.decls:
    if d != nil and d.kind == dkResources:
      for i in countdown(d.resKinds.high, 0):
        result.add "  tk_resources_close(&" & resourceTableName(d.resKinds[i].name) & ");\n"
  result.add ctx.slabsAtExit(m)
