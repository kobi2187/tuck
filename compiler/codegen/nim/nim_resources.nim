# compiler/codegen/nim/nim_resources.nim
#
# Resources: the bounded-resource tables (spec §7.4), pools, slabs and arenas.

import std/[strutils]
import ../../[ast, resolution, codegen_common]
import ./nim_type, ./nim_ctx, ./nim_expr

proc rtPolicyName*(p: ResourcePolicy): string =
  ## The runtime enum's spelling. Exhaustive rather than derived, for the same
  ## reason ast_ops.effectName is: a new policy must state its target spelling
  ## here or this stops compiling.
  case p
  of rpStrict: "rtStrict"
  of rpLazy: "rtLazy"
  of rpExit: "rtExit"

proc rtOnFullName(f: ResourceOnFull): string =
  ## The Nim runtime's spelling of a resource's on-full behaviour. Exhaustive,
  ## like `rtPolicyName`, so a new behaviour must state its spelling here.
  case f
  of rofAbsent: "rtoAbsent"
  of rofError: "rtoError"

proc genResourceTables*(d: Decl): string =
  ## spec §7.4: one registry table per declared kind, plus the kind's handle
  ## type.
  ##
  ## A STATIC initializer, not a start-up call: the knobs ARE the declaration,
  ## and the runtime sizes a capped table on its first acquire — so a program
  ## that never touches a kind pays nothing for declaring it, which is what a
  ## standalone target needs.
  ##
  ## The handle alias is EMITTED rather than resolved away (the route a pool
  ## handle takes, via isPoolHandleType). It costs one line, it makes the
  ## emitted signature say what it holds, and it is what an extern binding
  ## names in its return type.
  for k in d.resKinds:
    result.add("type " & resourceHandleName(k.name) & "* = ResourceHandle\n")
    let onFin = rtOnFinishProc(k.onFinish)
    result.add("var " & resourceTableName(k.name) & "* = ResourceTable(kind: " &
               escape(k.name) & ", cap: " & $k.cap & ", policy: " &
               rtPolicyName(k.policy) & ", onFull: " & rtOnFullName(k.onFull) &
               ", sweepBatch: " & $k.sweepBatch &
               (if onFin == "": "" else: ", onFinish: " & onFin) & ")\n")
  if d.resKinds.len == 0: return
  # §7.4's close-all, reached from the entry point. Across kinds it runs in
  # REVERSE DECLARATION order, which is the same LIFO reading the within-table
  # order already follows — a kind declared later is likelier to sit on top of
  # an earlier one (a TLS session over its socket), and there is no other
  # ordering the declarations can be read to state.
  result.add("proc " & ResourceShutdownProc & "*() =\n")
  for i in countdown(d.resKinds.len - 1, 0):
    result.add("  shutdownResources(" & resourceTableName(d.resKinds[i].name) & ")\n")

proc genPoolDecl*(d: Decl): string =
  ## spec 7.2: one static instance; acquire/release are the rt's generic
  ## procs, reached as `Pool.acquire` -> `acquire(Pool)`.
  ## No per-pool handle type is emitted: the CHECKER keeps two pools' handles
  ## apart, so the target needs only the runtime's one `PoolHandle`, which
  ## each backend's type mapper answers with. Same shape as a group bound —
  ## resolved and discarded before codegen.
  "var " & d.name & "* = ObjectPool[" & genType(d.poolElem) & ", " &
    $d.poolCount & "]()"

proc genSlabDecl*(d: Decl): string =
  ## A slab (slab proposal, section 5): one global of the runtime storage its
  ## attributes chose, starting empty and carrying only its written name, for
  ## the messages a stale reference stops with. No reference type is emitted:
  ## every `<Slab>Ref` is the runtime's one `SlabRef` (codegen_type), the
  ## checker having kept two slabs' references apart.
  let elem = genType(d.slabElem)
  let store = case d.slabStorage
              of ssChunked: "SlabChunked[" & elem & "]"
              of ssFixed: "SlabFixed[" & elem & ", " & $d.slabCount & "]"
              of ssContiguous: "SlabSeq[" & elem & "]"
  "var " & d.name & "* = " & store & "(name: " & escape(slabLabel(d)) & ")"

proc genArenaDecl*(ctx: CodegenCtx, d: Decl): string =
  ## An arena (slab proposal §9): its budget, and its reset — every slab the
  ## checker made for it (one per element type), then the budget, emptied.
  result = "var " & d.name & "* = ArenaBudget(size: " & $d.arenaSize & ")\n" &
           "proc " & arenaResetProc(d.name) & "*() =\n"
  for s in slabsOfArena(ctx.module, d):
    result.add "  tuckSlabReset(" & s.name & ")\n"
  result.add "  " & d.name & ".used = 0"
