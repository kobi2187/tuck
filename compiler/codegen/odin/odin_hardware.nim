# compiler/codegen/odin/odin_hardware.nim
#
# Hardware: registers and their bit fields, DMA buffers, `bind` of an
# interrupt line to a fn.

import std/[strutils]
import ../../[ast, resolution, ast_query, codegen_common]
from ../../mangle import mangleName, nkFn
from ../../board_build import bufferSymbol
import ./odin_ctx, ./odin_expr

proc genOdinRegister*(ctx: OdinCodegenCtx, m: Module): string =
  ## What the entry point calls once, before main, to hand this module's
  ## handlers for other modules' registries to those registries, and its
  ## members of an interface another module declares to that module's
  ## function references (implVarName).
  if not registersAnything(m): return ""
  result = RegisterProc & " :: proc() {\n"
  for h in foreignHandlers(m):
    let reg = ctx.res.registryOfHandler(h)
    let pre = if reg == nil: "" else:
      ctx.pkgQualifier(declOrigin(m, ctx.realModules, reg.name, {dkRegistry}))
    result.add("\tappend(&" & pre & ctx.res.handlerListOf(h) & ", " &
               handlerProcName(h) & ")\n")
  for (iface, o) in movedSatisfiers(m):
    let pre = ctx.pkgQualifier(moduleDeclaringType(m, iface.name))
    for mem in iface.ifaceMembers:
      if mem == nil or mem.kind != dkFn: continue
      result.add("\t" & pre & implVarName(iface.name, mem.name, o.name) & " = " &
                 memberProcName(o.name, implementingName(o, iface.name, mem.name)) & "\n")
  result.add("}\n")

proc genOdinBuffer*(ctx: var OdinCodegenCtx, d: Decl, ind: string): string =
  ## `buffer NAME: Array[N, T] [at ADDR]`. On a board an `at` buffer is the
  ## memory AT that address: declared external here, and the link defines its
  ## symbol there (board_build.atBufferLinkArgs), as Nim's cast makes it.
  let ty = "[" & $d.bufCount & "]" & ctx.odinType(d.bufElem)
  if metalBuild and d.bufAt != "":
    return ind & "foreign {\n" & ind & "\t@(link_name = \"" & bufferSymbol(d.name) &
           "\")\n" & ind & "\t" & d.name & ": " & ty & "\n" & ind & "}\n"
  ind & d.name & ": " & ty & "\n"

proc genOdinBind*(d: Decl): string =
  ## `bind LINE -> fn`: on a board the line's vector entry (a weak
  ## `tuck_irq_<LINE>` the board build generates) calls the bound `[irq]` fn
  ## through this strong one. A C-convention proc has no context, so it makes
  ## the runtime's. A hosted build has no interrupts: nothing to emit.
  if not metalBuild: return ""
  "@(export, link_name = \"tuck_irq_" & d.bindLine & "\")\n" &
    "tuckIrqˑ" & d.bindLine & " :: proc \"c\" () {\n" &
    "\tcontext = rt.tuckMetalContext()\n" &
    "\t" & mangleName(d.bindFn, nkFn) & "()\n}\n\n"

proc bitConsts*(bf: BitFieldInfo, ind: string): seq[string] =
  ## The shift, and for a range the width and mask.
  result.add(ind & bf.prefix & "_SHIFT :: " & bf.loBit)
  if bf.isRange:
    result.add(ind & bf.prefix & "_WIDTH :: " & bf.hiBit & " - " & bf.loBit &
               " + 1")
    # Full word shifted right, so a 32-bit field does not shift by 32.
    result.add(ind & bf.prefix & "_MASK :: u32(0xffffffff) >> u32(32 - " &
               bf.prefix & "_WIDTH)")

proc bitGetter*(bf: BitFieldInfo, regName, ind: string): string =
  ## A range reads as a masked u32; a single bit reads as a bool. Every access
  ## to the register is volatile (base:intrinsics).
  let load = "intrinsics.volatile_load(" & regName & ")"
  let body = if bf.isRange:
               "return (" & load & " >> u32(" & bf.prefix & "_SHIFT)) & " &
                 bf.prefix & "_MASK"
             else:
               "return (" & load & " & (u32(1) << u32(" & bf.prefix &
                 "_SHIFT))) != 0"
  let retT = if bf.isRange: "u32" else: "bool"
  ind & bf.prefix & "_get :: proc() -> " & retT & " {\n" &
    ind & "\t" & body & "\n" & ind & "}\n"

proc bitSetter*(bf: BitFieldInfo, regName, ind: string): string =
  ## A range clears its mask before OR-ing the shifted value in; a single bit
  ## sets or clears one mask.
  let load = "intrinsics.volatile_load(" & regName & ")"
  let store = "intrinsics.volatile_store(" & regName & ", "
  if bf.isRange:
    return ind & bf.prefix & "_set :: proc(value: u32) {\n" &
           ind & "\tshifted := (value & " & bf.prefix & "_MASK) << u32(" &
             bf.prefix & "_SHIFT)\n" &
           ind & "\t" & store & "(" & load & " &~ (" & bf.prefix &
             "_MASK << u32(" & bf.prefix & "_SHIFT))) | shifted)\n" &
           ind & "}\n"
  ind & bf.prefix & "_set :: proc(on: bool) {\n" &
    ind & "\tmask := u32(1) << u32(" & bf.prefix & "_SHIFT)\n" &
    ind & "\tif on { " & store & load & " | mask) } else { " & store &
      load & " &~ mask) }\n" & ind & "}\n"

proc genRegister*(ctx: OdinCodegenCtx, d: Decl, ind: string): string =
  ## Memory-mapped register. Every backend now lowers this the same way —
  ## attribute; Odin has neither, so the bits become named masks plus a typed
  ## pointer at the MMIO address — the accessors read/write through it.
  var consts: seq[string]
  var accessors: seq[string]
  for f in d.regFields:
    let bf = decodeBitField(d.name, f)
    consts.add(bitConsts(bf, ind))
    if bf.canRead: accessors.add(bitGetter(bf, d.name, ind))
    if bf.canWrite: accessors.add(bitSetter(bf, d.name, ind))
  ind & d.name & " := cast(^u32)(uintptr(" & d.regAddress & "))\n" &
    consts.join("\n") & "\n" & accessors.join("")
