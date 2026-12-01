# compiler/codegen/odin/odin_resources.nim
#
# Resources: the bounded-resource tables (spec §7.4), pools, slabs (their
# drops and release) and arenas.

import std/[strutils]
import ../../[ast, resolution, ast_query, codegen_common]
import ./odin_ctx, ./odin_expr

proc odinPolicyName(p: ResourcePolicy): string =
  ## Odin spells the runtime enum's members bare after a `.`. Exhaustive, so a
  ## new policy states its spelling here or this stops compiling.
  case p
  of rpStrict: ".Strict"
  of rpLazy: ".Lazy"
  of rpExit: ".Exit"

proc odinOnFullName(f: ResourceOnFull): string =
  ## How Odin spells a resource's on-full behaviour: an implicit-selector enum
  ## member. Exhaustive, so a new behaviour must state its spelling here.
  case f
  of rofAbsent: ".Absent"
  of rofError: ".Error"

proc genOdinResourceTables*(d: Decl, ind: string): string =
  ## spec §7.4, the Odin twin of nim_resources.genResourceTables. A static
  ## package-level initializer, for the same reason: the knobs ARE the
  ## declaration, and the runtime sizes a capped table on first acquire.
  for k in d.resKinds:
    result.add(ind & resourceHandleName(k.name) & " :: rt.ResourceHandle\n")
    let onFin = rtOnFinishProc(k.onFinish)
    result.add(ind & resourceTableName(k.name) & ": rt.ResourceTable = {kind = " &
               escape(k.name) & ", cap = " & $k.cap & ", policy = " &
               odinPolicyName(k.policy) & ", onFull = " &
               odinOnFullName(k.onFull) & ", sweepBatch = " & $k.sweepBatch &
               (if onFin == "": "" else: ", onFinish = rt." & onFin) & "}\n")
  if d.resKinds.len == 0: return
  # §7.4's close-all, reached from the entry point. Reverse DECLARATION order
  # across kinds — the same LIFO reading the within-table order follows.
  result.add(ind & ResourceShutdownProc & " :: proc() {\n")
  for i in countdown(d.resKinds.len - 1, 0):
    result.add(ind & "\trt.shutdownResources(&" &
               resourceTableName(d.resKinds[i].name) & ")\n")
  result.add(ind & "}\n")

proc genOdinPool*(ctx: var OdinCodegenCtx, d: Decl, ind: string): string =
  ## spec 7.2: one package-level instance; acquire/release are the runtime's
  ## generic procs, reached as `Pool.acquire` -> `rt.acquire(&Pool)`.
  ind & d.name & ": rt.ObjectPool(" & ctx.odinType(d.poolElem) & ", " &
    $d.poolCount & ")\n"

proc genOdinSlabDrops(d: Decl, elem: string, owns: seq[string],
                      ind: string): string =
  ## The slab's `free`, `set` and `reset` for an element that owns heap:
  ## Odin has no destructors, so each deletes what a value it ends owns
  ## before the runtime's own step. Nim and D drop it with their generic
  ## `tuckDrop`; here it is spelt per slab, by its Seq fields.
  let s = d.name
  proc drops(c, ind: string): string =
    for _ in owns:
      result.add ind & "rt.tuckDrop(" & c & ".value)\n"
  result = ind & s & "_free :: proc(r: rt.SlabRef) {\n" &
    ind & "\tc := rt.tuckSlabCell(&" & s & ", r)\n" & drops("c", ind & "\t") &
    ind & "\trt.tuckSlabFree(&" & s & ", r)\n" & ind & "}\n"
  result.add ind & s & "_set :: proc(r: rt.SlabRef, v: " & elem & ") {\n" &
    ind & "\tc := rt.tuckSlabCell(&" & s & ", r)\n" & drops("c", ind & "\t") &
    ind & "\tc.value = v\n" & ind & "}\n"
  # A reset ends every live cell's value at once: each one's heap goes here.
  result.add ind & s & "_reset :: proc() {\n" &
    ind & "\tfor i in 0 ..< " & s & ".len {\n" &
    ind & "\t\tc := rt.tuckSlabCellAt(&" & s & ", i)\n" &
    ind & "\t\tif c.link == rt.SLAB_LIVE {\n" & drops("c", ind & "\t\t\t") &
    ind & "\t\t}\n" & ind & "\t}\n" &
    ind & "\trt.tuckSlabReset(&" & s & ")\n" & ind & "}\n"

proc genOdinArena*(ctx: var OdinCodegenCtx, d: Decl, ind: string): string =
  ## An arena (slab proposal §9): its budget, and its reset — every slab the
  ## checker made for it, through the slab's own reset when its values own
  ## heap (genOdinSlabDrops), then the budget, emptied.
  result = ind & d.name & " := rt.ArenaBudget{size = " & $d.arenaSize & "}\n" &
           ind & arenaResetProc(d.name) & " :: proc() {\n"
  for s in slabsOfArena(ctx.module, d):
    if ctx.odinSlabOwns(s).len > 0:
      result.add ind & "\t" & s.name & "_reset()\n"
    else:
      result.add ind & "\trt.tuckSlabReset(&" & s.name & ")\n"
  result.add ind & "\t" & d.name & ".used = 0\n" & ind & "}\n"

proc genOdinSlabsRelease*(ctx: var OdinCodegenCtx, m: Module): string =
  ## Every slab this module declares, handed back at exit under TUCK_TRACK
  ## (live values first, through the slab's own `reset` when they own heap),
  ## so the tracker names what the program leaked. Public and called by the
  ## entry point unconditionally, which keeps this package's import used.
  result = SlabsReleaseProc & " :: proc() {\n\twhen rt.TUCK_TRACK {\n"
  for d in m.decls(dkSlab):
    if ctx.odinSlabOwns(d).len > 0: result.add "\t\t" & d.name & "_reset()\n"
    result.add "\t\trt.tuckSlabRelease(&" & d.name & ")\n"
  result.add "\t}\n}\n"

proc genOdinSlab*(ctx: var OdinCodegenCtx, d: Decl, ind: string): string =
  ## A slab: one package-level instance of the storage its attributes chose,
  ## zero but for its written name (the stale-reference messages carry it).
  let elem = ctx.odinType(d.slabElem)
  let store = case d.slabStorage
              of ssChunked: "rt.SlabChunked(" & elem & ")"
              of ssFixed: "rt.SlabFixed(" & elem & ", " & $d.slabCount & ")"
              of ssContiguous: "rt.SlabSeq(" & elem & ")"
  result = ind & d.name & " := " & store & "{name = " &
           escape(slabLabel(d)) & "}\n"
  let owns = ctx.odinSlabOwns(d)
  if owns.len > 0: result.add genOdinSlabDrops(d, elem, owns, ind)
