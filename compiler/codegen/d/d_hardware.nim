# compiler/codegen/d/d_hardware.nim
#
# Hardware: registers and their bit fields, DMA buffers, `bind` of an
# interrupt line to a fn.

import std/[strutils]
import ../../[ast, resolution, ast_query, codegen_common, name_prefix]
from ../../mangle import mangleName, nkFn
from ../../board_build import bufferSymbol
import ./d_ctx, ./d_expr

proc dBitConsts*(bf: BitFieldInfo): string =
  ## The shift, and for a range the width and mask. D's `enum` is a real
  ## compile-time constant, so these fold away entirely.
  result = "enum " & bf.prefix & "_SHIFT = " & bf.loBit & ";\n"
  if bf.isRange:
    result.add("enum " & bf.prefix & "_WIDTH = " & bf.hiBit & " - " &
               bf.loBit & " + 1;\n")
    # Full word shifted right, so a 32-bit field does not shift by 32.
    result.add("enum uint " & bf.prefix & "_MASK = 0xffffffffu >> (32 - " &
               bf.prefix & "_WIDTH);\n")

proc dBitGetter*(bf: BitFieldInfo, regName: string): string =
  ## A range reads as a masked uint; a single bit reads as a bool. Every access
  ## to the register is volatile (core.volatile).
  let load = "volatileLoad(" & regName & ")"
  let body = if bf.isRange:
               "return (" & load & " >> " & bf.prefix & "_SHIFT) & " &
                 bf.prefix & "_MASK;"
             else:
               "return (" & load & " & (1u << " & bf.prefix &
                 "_SHIFT)) != 0;"
  let retT = if bf.isRange: "uint" else: "bool"
  retT & " " & bf.prefix & "_get() {\n    " & body & "\n}\n"

proc dBitSetter*(bf: BitFieldInfo, regName: string): string =
  ## A range clears its mask before OR-ing the shifted value in; a single bit
  ## sets or clears one mask.
  let load = "volatileLoad(" & regName & ")"
  let store = "volatileStore(" & regName & ", "
  if bf.isRange:
    return "void " & bf.prefix & "_set(uint value) {\n" &
           "    uint shifted = (value & " & bf.prefix & "_MASK) << " &
             bf.prefix & "_SHIFT;\n" &
           "    " & store & "(" & load & " & ~(" & bf.prefix &
             "_MASK << " & bf.prefix & "_SHIFT)) | shifted);\n}\n"
  "void " & bf.prefix & "_set(bool value) {\n" &
    "    if (value) " & store & load & " | (1u << " & bf.prefix & "_SHIFT));\n" &
    "    else " & store & load & " & ~(1u << " & bf.prefix & "_SHIFT));\n}\n"

proc genDRegister*(ctx: var DCodegenCtx, d: Decl): string =
  ## A memory-mapped register (spec 8): named masks plus accessors reading
  ## and writing through a typed pointer at the MMIO address.
  ##
  ## Same lowering as the Odin backend, for the same reason — neither has
  ## a macro to hand the layout to; Nim's dropped its own in 2026-09. The DECODING is
  ## shared (ast_query.decodeBitField); only the spelling is here.
  ##
  ## Every access is volatile: the pointer is shared with hardware, and D has
  ## no volatile qualifier — core.volatile's volatileLoad/Store are the
  ## supported spelling (imported by dImports when the accessors use them).
  var consts: seq[string]
  var accessors: seq[string]
  for f in d.regFields:
    let bf = decodeBitField(d.name, f)
    consts.add(dBitConsts(bf))
    if bf.canRead: accessors.add(dBitGetter(bf, d.name))
    if bf.canWrite: accessors.add(dBitSetter(bf, d.name))
  "__gshared uint* " & d.name & " = cast(uint*)(" & d.regAddress & ");\n" &
    consts.join("") & accessors.join("")

proc genDBuffer*(ctx: var DCodegenCtx, d: Decl): string =
  ## `buffer NAME: Array[N, T] [at ADDR]`. On a board an `at` buffer is the
  ## memory AT that address: declared external, and the link defines its
  ## symbol there (board_build.atBufferLinkArgs), as Nim's cast makes it.
  let ty = ctx.dType(d.bufElem) & "[" & $d.bufCount & "]"
  if metalBuild and d.bufAt != "":
    let sym = bufferSymbol(d.name)
    return "extern (C) extern __gshared " & ty & " " & sym & ";\nalias " & d.name &
           " = " & sym & ";\n"
  "__gshared " & ty & " " & d.name & ";\n"

proc genDBind*(d: Decl): string =
  ## `bind LINE -> fn`: on a board the line's vector entry (a weak
  ## `tuck_irq_<LINE>` the board build generates) calls the bound `[irq]` fn
  ## through this strong one. A hosted build has no interrupts.
  if not metalBuild: return ""
  "extern (C) void tuck_irq_" & d.bindLine & "() {\n    " &
    mangleName(d.bindFn, nkFn) & "();\n}\n\n"

proc genDRegister*(ctx: DCodegenCtx, m: Module): string =
  ## What the entry point calls once, before main, to hand this module's
  ## handlers for other modules' registries to those registries, and its
  ## members of an interface another module declares to that module's
  ## function references (implVarName).
  if not registersAnything(m): return ""
  result = "void " & RegisterProc & "() {\n"
  for h in foreignHandlers(m):
    let reg = ctx.res.registryOfHandler(h)
    let pre = if reg == nil: "" else:
      ctx.pkgQualifierD(declOrigin(m, ctx.realModules, reg.name, {dkRegistry}))
    result.add("    " & pre & ctx.res.handlerListOf(h) & " ~= &" &
               dHandlerFnName(h.name) & ";\n")
  for (iface, o) in movedSatisfiers(m):
    let pre = ctx.pkgQualifierD(moduleDeclaringType(m, iface.name))
    for mem in iface.ifaceMembers:
      if mem == nil or mem.kind != dkFn: continue
      result.add("    " & pre & implVarName(iface.name, mem.name, o.name) & " = &" &
                 memberProcName(o.name, implementingName(o, iface.name, mem.name)) & ";\n")
  result.add("}\n")
