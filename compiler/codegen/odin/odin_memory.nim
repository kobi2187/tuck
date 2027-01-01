# compiler/codegen/odin/odin_memory.nim
#
# Memory: pool, slab and arena operations, drops (what a record or payload
# sum owns), and the moved-from assignment target.

import std/[strutils, tables]
import ../../[ast, ast_query, codegen_common]
from ../../ast_ops import pathOf, nodes
from ../../ownership_elab import owning, dropsDeep, comparedDeep
import ./odin_ctx

proc genOdinPoolOp*(ctx: var OdinCodegenCtx, e: Expr): string =
  ## A pool operation: `codegen_common.poolOpProc`, the pool by pointer.
  let origin = declOrigin(ctx.module, ctx.realModules, e.poolRef.refName, {dkPool})
  let pre = ctx.pkgQualifier(origin)   # R11, A36
  var args = @["&" & pre & e.poolRef.refName]
  for a in e.poolOperands: args.add ctx.genOdinExpr(a)
  "rt." & poolOpProc(e.poolOp) & "(" & args.join(", ") & ")"

proc odinSlabPkg(ctx: OdinCodegenCtx, name: string): string =
  ## The package a slab is reached through when another module declares it,
  ## "" for this module's own (R11, A36 — as a pool is).
  ctx.pkgQualifier(declOrigin(ctx.module, ctx.realModules, name, {dkSlab}))

proc odinArenaPkg*(ctx: OdinCodegenCtx, name: string): string =
  ## The package an arena is reached through, "" for this module's own.
  ctx.pkgQualifier(declOrigin(ctx.module, ctx.realModules, name, {dkArena}))

proc odinSlab*(ctx: var OdinCodegenCtx, name: string): string =
  ## A slab by pointer, as the runtime takes it.
  "&" & ctx.odinSlabPkg(name) & name

proc odinSlabOwns*(ctx: OdinCodegenCtx, d: Decl): seq[string] =
  ## Does a slab's element own storage (rule G)? `@[""]` — the whole value —
  ## when it does, else nothing. Odin has no destructors, so a cell's value
  ## going (`free`, `set`, `reset`) must be dropped, which the slab's own
  ## procs do (genOdinSlab) with the runtime's reflective drop. Asked of the
  ## slab's own module, so its declaration and every use agree.
  let origin = declOrigin(ctx.module, ctx.realModules, d.name, {dkSlab})
  let home = if origin == NoModule: ctx.module else: ctx.realModules[origin]
  if ctx.res.owning(home, d.slabElem): @[""] else: @[]

proc odinCellValue*(ctx: var OdinCodegenCtx, slab, r: string): string =
  ## The value `r` names: in a slab's cell, or in a row of a resource kind's table.
  let d = declAnywhere(ctx.module, ctx.realModules, slab, dkSlab)
  if d != nil and d.slabKind != "": heldValue("&" & ctx.resourceTable(d.slabKind), r, "rt.")
  else: slabCellValue(ctx.odinSlab(slab), r, "rt.")

proc genOdinSlabOp*(ctx: var OdinCodegenCtx, e: Expr): string =
  ## A slab operation (slab proposal, section 3). A fixed slab's `new` is its
  ## own proc: it answers `?Ref`, there being no room once every cell holds.
  let d = declAnywhere(ctx.module, ctx.realModules, e.slabRef.refName, dkSlab)
  let fixed = d != nil and d.slabStorage == ssFixed
  let arg = if e.slabArg != nil: ctx.genOdinExpr(e.slabArg) else: ""
  let value = if e.slabValue != nil: ctx.genOdinExpr(e.slabValue) else: ""
  if d != nil and e.slabOp in {soFree, soSet, soReset} and
     ctx.odinSlabOwns(d).len > 0:
    # A value that owns heap goes through the slab's own procs, which delete
    # what it owns first (genOdinSlab).
    let p = ctx.odinSlabPkg(d.name) & d.name & "_"
    if e.slabOp == soFree: return p & "free(" & arg & ")"
    if e.slabOp == soSet: return p & "set(" & arg & ", " & value & ")"
    return p & "reset()"
  let arena = arenaOfSlab(ctx.module, ctx.realModules, d)
  if e.slabOp == soNew and arena != nil and arena.arenaSize > 0:
    # An arena's budget pays for the cell first (tuckArenaNew).
    return "rt.tuckArenaNew(" & ctx.odinSlab(e.slabRef.refName) & ", &" &
           ctx.odinArenaPkg(arena.name) & arena.name & ", " & $d.slabCost &
           ", " & value & ")"
  if e.slabOp == soGet: return ctx.odinCellValue(e.slabRef.refName, arg)
  slabOpCall(e.slabOp, ctx.odinSlab(e.slabRef.refName), arg, value, "rt.",
             if fixed: "tuckSlabNewFixed" else: "tuckSlabNew")

proc recordOwns*(ctx: OdinCodegenCtx, d: Decl): bool =
  ## A plain record of this module with a field that owns storage: it gets a
  ## derived `_drop` and `_eq` (odin_types), like a payload sum.
  if d.typeBody == nil or d.typeBody.kind != tkRecord or d.generics.len > 0 or
     d.typeExternHeader != "": return false
  for f in d.typeBody.fields:
    if ctx.res.owning(ctx.module, f.typ): return true

proc payloadSumNamed*(ctx: OdinCodegenCtx, t: Type): bool =
  ## A payload sum, or a record that owns storage, of this module with a
  ## derived `_drop` (odin_types): not generic, so its name alone says
  ## which procedure.
  if t == nil or t.kind != tkNamed: return false
  let d = ctx.module.findDecl(dkType, t.name)
  if d == nil or d.typeBody == nil or d.generics.len > 0: return false
  if d.typeBody.kind == tkSum: return sumHasPayload(d.typeBody)
  ctx.recordOwns(d)

proc derivedDrop(ctx: OdinCodegenCtx, t: Type): bool =
  ## Does `t`, or a Seq of it, drop by procedures derived from its type?
  ctx.payloadSumNamed(t) or (t != nil and ctx.payloadSumNamed(seqElem(t)))

proc odinDrop*(ctx: var OdinCodegenCtx, t: Type, path: string,
               deep: bool): string =
  ## What releases the value at `path`: one buffer (`tuckFree`), a procedure
  ## derived from its type when it is a payload sum or a Seq of them (rule G,
  ## read off the type once instead of off Odin's type information on every
  ## drop), else the runtime's walk.
  if not deep: return "rt.tuckFree(" & path & ")"
  if ctx.payloadSumNamed(t): return ctx.odinType(t) & "_drop(" & path & ")"
  if t.isResultCarrierType and t.args.len == 1 and ctx.derivedDrop(t.args[0]):
    # `none` and an error hold a zero value, which owns nothing.
    return ctx.odinDrop(t.args[0], path & ".value", true)
  let elem = if t == nil: nil else: seqElem(t)
  if t.isEdge and ctx.payloadSumNamed(elem):
    return "if " & path & ".at != nil { " & ctx.odinType(elem) & "_drop(" & path &
           ".at^); rt.tuckEdgeFree(" & path & ".at) }"
  if elem != nil and ctx.payloadSumNamed(elem):
    # One statement (a block), because a scope-end drop is `defer`red and a
    # `defer` covers exactly one.
    return "{ for &tuckEl in " & path & " { " & ctx.odinType(elem) &
           "_drop(tuckEl) }; rt.tuckFree(" & path & ") }"
  "rt.tuckDrop(" & path & ")"

proc derivedEq(ctx: OdinCodegenCtx, t: Type): string =
  ## The `_eq` generated from `t`'s own shape (odin_types), or "".
  let sum = payloadSumTypeName(ctx.module, t)
  if sum != "": ctx.importPrefix(sum) & sum & "_eq"
  elif ctx.payloadSumNamed(t): ctx.importPrefix(t.name) & t.name & "_eq"
  else: ""

proc odinEq*(ctx: OdinCodegenCtx, t: Type, a, b: string): string =
  ## `a == b` for two values of `t`, as an expression: Odin's own operator
  ## where it has one, a procedure derived from the type for a payload sum, a
  ## record that owns storage and a Seq or an edge of either, else the
  ## runtime's walk over type information. `odinDrop`'s twin.
  let own = ctx.derivedEq(t)
  if own != "": return own & "(" & a & ", " & b & ")"
  let elem = if t == nil: nil else: seqElem(t)
  let each = ctx.derivedEq(elem)
  if t.isEdge and each != "": return each & "(" & a & ".at^, " & b & ".at^)"
  if elem != nil and not t.isEdge and each != "":
    return "rt.tuckSeqEqBy(" & a & ", " & b & ", " & each & ")"
  if elem != nil and not t.isEdge and not ctx.res.comparedDeep(ctx.module, elem):
    return "rt.tuckSeqEq(" & a & ", " & b & ")"
  if ctx.res.comparedDeep(ctx.module, t): return "rt.tuckEqual(" & a & ", " & b & ")"
  "(" & a & " == " & b & ")"

proc genDrop*(ctx: var OdinCodegenCtx, e: Expr): string =
  ## Release what a place owns (ownership_nodes decided which, and where).
  ## The place prints as its path: a local or parameter is never an owner
  ## field or a register, so there is nothing for a lookup to add. A Seq of
  ## plain values is one buffer; anything else is walked (rule G).
  ctx.odinDrop(e.dropType, pathOf(e.dropped), e.dropDeep)

