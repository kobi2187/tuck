# compiler/codegen/nim/nim_memory.nim
#
# Memory: pool and slab operations (after lowering_pool / lowering_slab).

import std/[strutils]
import ../../[resolution, ast, ast_query, codegen_common]
import ./nim_ctx

proc genPoolOp*(ctx: var CodegenCtx, e: Expr): string =
  ## A pool operation: `codegen_common.poolOpProc`, the pool, its args.
  var args = @[e.poolRef.refName]
  for a in e.poolOperands: args.add ctx.genExpr(a)
  poolOpProc(e.poolOp) & "(" & args.join(", ") & ")"

proc cellValue*(ctx: CodegenCtx, slab, r: string): string =
  ## The value `r` names: in a slab's cell, or in a row of a resource kind's table.
  let d = declAnywhere(ctx.module, ctx.realModules, slab, dkSlab)
  if d != nil and d.slabKind != "": heldValue(resourceTableName(d.slabKind), r)
  else: slabCellValue(slab, r)

proc genSlabOp*(ctx: var CodegenCtx, e: Expr): string =
  ## A slab operation (slab proposal, section 3) on the runtime's slab procs.
  ## `get` and `set` reach the value through the checked cell, as a field
  ## access through a reference does (exkSlabCell).
  let arg = if e.slabArg != nil: ctx.genExpr(e.slabArg) else: ""
  let value = if e.slabValue != nil: ctx.genExpr(e.slabValue) else: ""
  let slab = declAnywhere(ctx.module, ctx.realModules, e.slabRef.refName, dkSlab)
  let arena = arenaOfSlab(ctx.module, ctx.realModules, slab)
  if e.slabOp == soNew and arena != nil and arena.arenaSize > 0:
    # An arena's budget pays for the cell first (tuckArenaNew).
    return "tuckArenaNew(" & e.slabRef.refName & ", " & arena.name & ", " &
           $slab.slabCost & ", " & value & ")"
  if e.slabOp == soSet:     # the old value is the cell's: dropped, then replaced
    return "tuckReplace(" & slabCellValue(e.slabRef.refName, arg) & ", " & value & ")"
  if e.slabOp == soGet: return ctx.cellValue(e.slabRef.refName, arg)
  slabOpCall(e.slabOp, e.slabRef.refName, arg, value)
