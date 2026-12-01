# compiler/codegen/d/d_memory.nim
#
# Memory: pool, slab and arena operations, and the moved-from assignment
# target.

import std/[strutils]
import ../../[ast, resolution, ast_query, codegen_common]
import ./d_ctx

proc genDPoolOp*(ctx: var DCodegenCtx, e: Expr): string =
  ## A pool operation: `codegen_common.poolOpProc`, the pool by `ref`.
  let origin = declOrigin(ctx.module, ctx.realModules, e.poolRef.refName, {dkPool})
  let pre = ctx.pkgQualifierD(origin)   # R11, A36
  var args = @[pre & e.poolRef.refName]
  for a in e.poolOperands: args.add ctx.genDExpr(a)
  "rt." & poolOpProc(e.poolOp) & "(" & args.join(", ") & ")"

proc dSlab*(ctx: var DCodegenCtx, name: string): string =
  ## A slab, qualified by its module's alias when another module declares it
  ## (R11, A36 — as a pool is). The runtime takes it by `ref`.
  ctx.pkgQualifierD(declOrigin(ctx.module, ctx.realModules, name, {dkSlab})) & name

proc dArena*(ctx: var DCodegenCtx, name: string): string =
  ## An arena, qualified by its module's alias when another module declares
  ## it (R11, as a slab is).
  ctx.pkgQualifierD(declOrigin(ctx.module, ctx.realModules, name, {dkArena})) & name

proc genDSlabOp*(ctx: var DCodegenCtx, e: Expr): string =
  ## A slab operation (slab proposal, section 3); D overloads `tuckSlabNew`
  ## on the storage, a fixed slab's answering `?Ref`.
  let arg = if e.slabArg != nil: ctx.genDExpr(e.slabArg) else: ""
  let value = if e.slabValue != nil: ctx.genDExpr(e.slabValue) else: ""
  let slab = declAnywhere(ctx.module, ctx.realModules, e.slabRef.refName, dkSlab)
  let arena = arenaOfSlab(ctx.module, ctx.realModules, slab)
  if e.slabOp == soNew and arena != nil and arena.arenaSize > 0:
    # An arena's budget pays for the cell first (tuckArenaNew).
    return "rt.tuckArenaNew(" & ctx.dSlab(e.slabRef.refName) & ", " &
           ctx.dArena(arena.name) & ", " & $slab.slabCost & ", " & value & ")"
  if e.slabOp == soSet:     # the old value is the cell's: dropped, then replaced
    return "rt.tuckReplace(" & slabCellValue(ctx.dSlab(e.slabRef.refName), arg, "rt.") &
           ", " & value & ")"
  slabOpCall(e.slabOp, ctx.dSlab(e.slabRef.refName), arg, value, "rt.")

proc movedAssignTarget*(ctx: DCodegenCtx, t: Expr): string =
  ## The emitted spelling of an assignment target, for the two FAST PATHS
  ## below: the in-place append and the MOVED twin. Both bypass the field
  ## handling in the normal assign path, so both must qualify the target
  ## themselves.
  ##
  ## They did not, and the asymmetry is what made it hard to see: the
  ## right-hand side is built by the ordinary expression emitter, which DOES
  ## add the `self.`, so an actor handler emitted `st = f(self.st, ...)` —
  ## qualified on the right, bare on the left. Rejected here and by Odin;
  ## Nim was correct only because its backend never takes this path. EV-9.
  if ctx.res.isOwnerField(t): "self." & t.name
  else: pathOf(t)
