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

proc genResourceHandles*(d: Decl): string =
  ## Each kind's handle type. EMITTED rather than resolved away (the route a pool
  ## handle takes, via isPoolHandleType): it makes the emitted signature say what
  ## it holds, and it is what an extern binding names in its return type.
  for k in d.resKinds:
    result.add("type " & resourceHandleName(k.name) & "* = SlabRef\n")

proc genResourceTable(d: Decl): string =
  ## A kind's table (spec §7.4), which holds its objects. A STATIC initializer,
  ## not a start-up call: the knobs ARE the declaration.
  let k = d.slabTable
  "var " & resourceTableName(k.name) & "* = ResourceTable[" & genType(d.slabElem) &
    ", " & $k.cap & "](kind: " & escape(k.name) & ", cap: " & $k.cap & ", policy: " &
    rtPolicyName(k.policy) & ", onFull: " & rtOnFullName(k.onFull) &
    ", sweepBatch: " & $k.sweepBatch & ")"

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
  ## every `<Slab>Ref` is the runtime's one `SlabRef` (nim_type), the
  ## checker having kept two slabs' references apart.
  if d.slabKind != "": return genResourceTable(d)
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
