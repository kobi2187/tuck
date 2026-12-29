# compiler/codegen/d/d_resources.nim
#
# Resources: the bounded-resource tables (spec §7.4).

import std/[strutils]
import ../../[ast, resolution, codegen_common]

proc dPolicyName(p: ResourcePolicy): string =
  ## D spells the runtime enum's members qualified. Exhaustive, so a new
  ## policy states its spelling here or this stops compiling.
  case p
  of rpStrict: "rt.RtResourcePolicy.Strict"
  of rpLazy: "rt.RtResourcePolicy.Lazy"
  of rpExit: "rt.RtResourcePolicy.Exit"

proc dOnFullName(f: ResourceOnFull): string =
  ## How D spells a resource's on-full behaviour: the runtime enum member,
  ## qualified. Exhaustive, so a new behaviour must state its spelling here.
  case f
  of rofAbsent: "rt.RtOnFull.Absent"
  of rofError: "rt.RtOnFull.Error"

proc genDResourceHandles*(d: Decl): string =
  ## Each kind's handle type (nim_resources.genResourceHandles).
  for k in d.resKinds:
    result.add("alias " & resourceHandleName(k.name) & " = rt.SlabRef;\n")

proc genDResourceTable*(d: Decl, elem: string): string =
  ## A kind's table (spec §7.4), which holds its objects of type `elem`: the D
  ## twin of nim_resources.genResourceTable. `__gshared` rather than plain module
  ## scope, exactly as a pool is: D module-level mutable state is thread-local by
  ## default, and a registry is the process's, not one thread's.
  let k = d.slabTable
  "__gshared rt.ResourceTable!(" & elem & ", " & $k.cap & ") " & resourceTableName(k.name) &
    " = {kind: " & escape(k.name) & ", cap: " & $k.cap & ", policy: " &
    dPolicyName(k.policy) & ", onFull: " & dOnFullName(k.onFull) & ", sweepBatch: " &
    $k.sweepBatch & "};\n"
