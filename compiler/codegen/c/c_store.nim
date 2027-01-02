# compiler/codegen/c/c_store.nim
#
# Storage a program declares: slabs, arenas, pools, resource tables. Each is
# one static of tuck_store.h's type, written the first time something uses it;
# an operation is that runtime's fn, given the size of a cell.
import std/[sets, strutils, tables]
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

proc policyTag(p: ResourcePolicy): string =
  case p
  of rpStrict: "TK_STRICT"
  of rpLazy: "TK_LAZY"
  of rpExit: "TK_AT_EXIT"

proc rowDrop(ctx: var CCodegenCtx, u: SlabUse): string =
  ## A fn that drops the object in a row, or "0" when it owns nothing.
  let drop = ctx.dropStmt(u.elem, "((" & u.cell & " *)row)->v")
  if drop == "": return "0"
  result = "dropˑ" & u.cell
  let sig = "void " & result & "(void *row)"
  ctx.prog.globals.add "static " & sig & ";\n"     # the table names it
  ctx.finish(sig, "  " & drop & "\n")

proc tableOf(ctx: var CCodegenCtx, d: Decl, home: ModuleId): SlabUse =
  ## A resource kind's table (spec 7.4), which holds its objects.
  let k = d.slabTable
  let name = resourceTableName(k.name)
  result = SlabUse(d: d, name: name, cell: "rowˑ" & name)
  ctx.inModule(home, initTable[string, Type]()): result.elem = ctx.shapeOf(d.slabElem)
  let u = result
  ctx.once(name):
    ctx.prog.usesStore = true
    ctx.prog.globals.add "typedef struct { tk_row h; " & u.elem.c & " v; } " & u.cell & ";\n"
    let drop = ctx.rowDrop(u)
    var room = ""
    if k.cap > 0:
      ctx.prog.globals.add "static " & u.cell & " rowsˑ" & name & "[" & $k.cap & "];\n"
      room = ", .fixed = (char *)rowsˑ" & name
    ctx.prog.globals.add "static tk_resources " & name & " = {.kind = " & cString(k.name) &
      ", .cap = " & $k.cap & ", .policy = " & policyTag(k.policy) & ", .full_is_error = " &
      $(k.onFull == rofError) & ", .batch = " & $k.sweepBatch & ", .z = sizeof(" & u.cell &
      "), .drop = " & drop & room & "};\n"

proc tableFor(ctx: var CCodegenCtx, kind: string): SlabUse =
  let other = resourceOrigin(ctx.module, ctx.realModules, kind)
  let home = if other == NoModule: ctx.module.id else: other
  for d in ctx.moduleAt(home).decls(dkSlab):
    if d.slabKind == kind: return ctx.tableOf(d, home)
  raiseAssert "no table for the resource kind " & kind

proc slabUse(ctx: var CCodegenCtx, name: string): SlabUse =
  let (d, home) = ctx.declared(name, dkSlab)
  if d.slabKind != "": ctx.tableOf(d, home) else: ctx.useOf(d, home)

proc cellText(u: SlabUse, r: string): string =
  ## The value in the cell `r` names, checked: a place.
  if u.d.slabKind != "":
    return "((" & u.cell & " *)tk_resource_row(&" & u.name & ", " & r & "))->v"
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

proc genCFinish*(ctx: var CCodegenCtx, e: Expr): string =
  ctx.line("tk_finish(&" & ctx.tableFor(e.finishKind).name & ", " &
           ctx.genCExpr(e.finishHandle) & ");")

proc genCResConn*(ctx: var CCodegenCtx, e: Expr): string =
  ## A holder's connection (lowering_connections): one runtime call each. A
  ## `?H` is passed and received only when it holds a handle.
  case e.connOp
  of rcEnter:
    ctx.line("tk_holder_enter();")
    if ctx.frameRet != "": ctx.line("tuckF->tk_hdr.holder = tk_holder_cur;")
  of rcLeave: ctx.line("tk_holder_leave();")
  of rcPass, rcClaim:
    let t = "&" & ctx.tableFor(e.connKind).name
    let h = ctx.genCExpr(e.connHandle)
    let call = if e.connOp == rcPass: "tk_resource_pass(" & t & ", %s, " & $e.connLast & ");"
               else: "tk_resource_claim(" & t & ", %s);"
    if e.connOptional:
      ctx.line("{ Resˑtk_ref tk_c = " & h & "; if (tk_c.status == TK_OK) " &
               call.replace("%s", "tk_c.value") & " }")
    else: ctx.line(call.replace("%s", h))

proc genCHandleOpen*(ctx: var CCodegenCtx, e: Expr): string =
  "tk_resource_open(&" & ctx.tableFor(e.openKind).name & ", " &
    ctx.genCExpr(e.openHandle) & ")"

proc genCAcquire*(ctx: var CCodegenCtx, e: Expr): string =
  ## The object, held until it is finished; dropped when the table is full.
  let u = ctx.tableFor(e.acquireKind)
  let v = ctx.temp(u.elem, ctx.genAs(e.acquireRef, u.elem))
  let closer = ctx.genCExpr(e.acquireCloser)
  let r = ctx.temp(ctx.shapeOf(Type(kind: tkNamed, name: "tk_ref")), "{0}")
  let c = ctx.fresh()
  ctx.line(u.cell & " *" & c & " = tk_acquire(&" & u.name & ", " &
    cString(acquireSite(e, ctx.moduleName)) & ", " & closer & ", &" & r & ");")
  let lost = ctx.dropStmt(u.elem, v)
  ctx.line("if (" & c & ") " & c & "->v = " & v & ";" &
    (if lost == "": "" else: " else " & lost))
  "(" & ctx.shapeFor(e).c & "){.status = " & c & " ? TK_OK : TK_ABSENT, .value = " & r & "}"

proc tablesAtUnload*(ctx: CCodegenCtx): string =
  ## A kernel module closes what is still open, and gives back what grew.
  for m in ctx.prog.mods:
    for d in m.decls(dkSlab):
      let name = resourceTableName(d.slabKind)
      if name in ctx.prog.done: result.add "tk_resources_close(&" & name & "); "

proc storesAtExit*(ctx: var CCodegenCtx, m: Module): string =
  ## What the end of the program does to them: close the resources, then report
  ## the slabs.
  for r in resourcesToClose(m, ctx.realModules):
    let name = resourceTableName(r.kind)
    if name in ctx.prog.done: result.add "  tk_resources_close(&" & name & ");\n"
  result.add ctx.slabsAtExit(m)
