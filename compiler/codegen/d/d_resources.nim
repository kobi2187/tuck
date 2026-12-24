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

proc genDResourceTables*(d: Decl): string =
  ## spec §7.4, the D twin of nim_resources.genResourceTables. `__gshared`
  ## rather than plain module scope, exactly as a pool is: D module-level
  ## mutable state is thread-local by default, and a registry is the process's
  ## handle table, not one thread's.
  for k in d.resKinds:
    result.add("alias " & resourceHandleName(k.name) & " = rt.ResourceHandle;\n")
    let onFin = onFinishProc(k.onFinish)
    result.add("__gshared rt.ResourceTable " & resourceTableName(k.name) &
               " = {kind: " & escape(k.name) & ", cap: " & $k.cap &
               ", policy: " & dPolicyName(k.policy) & ", onFull: " &
               dOnFullName(k.onFull) & ", sweepBatch: " & $k.sweepBatch &
               (if onFin == "": "" else: ", onFinish: &rt." & onFin) & "};\n")
  if d.resKinds.len == 0: return
  # §7.4's close-all, reached from the entry point. Reverse DECLARATION order
  # across kinds — the same LIFO reading the within-table order follows.
  result.add("void " & ResourceShutdownProc & "() {\n")
  for i in countdown(d.resKinds.len - 1, 0):
    result.add("    rt.shutdownResources(" &
               resourceTableName(d.resKinds[i].name) & ");\n")
  result.add("}\n")
