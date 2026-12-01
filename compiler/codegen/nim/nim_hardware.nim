# compiler/codegen/nim/nim_hardware.nim
#
# Hardware: registers and their bit fields, DMA buffers, `bind` of an
# interrupt line to a fn.

import std/[strutils]
import ../../[ast, mangle, resolution, ast_query, codegen_common]
import ./nim_type, ./nim_expr

proc nimBitConsts*(bf: BitFieldInfo): string =
  ## The shift, and for a range the width and mask. `const` so they fold away.
  result = "const " & bf.prefix & "_SHIFT = " & bf.loBit & "\n"
  if bf.isRange:
    result.add("const " & bf.prefix & "_WIDTH = " & bf.hiBit & " - " &
               bf.loBit & " + 1\n")
    # Shift a full word right, not 1 left: a `bits 0..31` field would shift
    # by 32 and overflow uint32 in three backends at once (SVD imports have
    # real whole-word fields such as DMA address registers).
    result.add("const " & bf.prefix & "_MASK = 0xFFFFFFFF'u32 shr (32 - " &
               bf.prefix & "_WIDTH)\n")

proc nimBitGetter*(bf: BitFieldInfo, regName: string): string =
  ## A range reads as a masked uint32; a single bit reads as a bool. Every
  ## access to the register is volatile (tuck_rt.tuckVolatileLoad/Store).
  let load = "tuck_rt.tuckVolatileLoad(" & regName & ")"
  let body = if bf.isRange:
               "  (" & load & " shr " & bf.prefix & "_SHIFT) and " &
                 bf.prefix & "_MASK\n"
             else:
               "  (" & load & " and (1'u32 shl " & bf.prefix &
                 "_SHIFT)) != 0\n"
  let retT = if bf.isRange: "uint32" else: "bool"
  "proc " & bf.prefix & "_get*(): " & retT & " {.inline.} =\n" & body

proc nimBitSetter*(bf: BitFieldInfo, regName: string): string =
  ## A range clears its mask before OR-ing the shifted value in; a single bit
  ## sets or clears one mask.
  let load = "tuck_rt.tuckVolatileLoad(" & regName & ")"
  let store = "tuck_rt.tuckVolatileStore(" & regName & ", "
  if bf.isRange:
    return "proc " & bf.prefix & "_set*(value: uint32) {.inline.} =\n" &
           "  let shifted = (value and " & bf.prefix & "_MASK) shl " &
             bf.prefix & "_SHIFT\n" &
           "  " & store & "(" & load & " and not (" & bf.prefix &
             "_MASK shl " & bf.prefix & "_SHIFT)) or shifted)\n"
  "proc " & bf.prefix & "_set*(value: bool) {.inline.} =\n" &
    "  let mask = 1'u32 shl " & bf.prefix & "_SHIFT\n" &
    "  if value: " & store & load & " or mask)\n" &
    "  else: " & store & load & " and not mask)\n"

proc genBuffer*(d: Decl): string =
  ## `buffer NAME: Array[N, T] [at ADDR]` (owner ruling 2026-11-23). Without
  ## `at`, an aligned global the linker places. With `at`, on metal, the
  ## memory AT that address (the board build keeps the linker and the heap
  ## out of it); a hosted build has no such address, so it is a global there.
  let ty = "array[" & $d.bufCount & ", " & genType(d.bufElem) & "]"
  let global = "var " & d.name & "* {.align: 4.}: " & ty & "\n"
  if d.bufAt == "": return global
  "when defined(freestanding):\n" &
    "  template " & d.name & "*: untyped = cast[ptr " & ty & "](" &
    d.bufAt.replace("_", "") & "'u)[]\n" &
    "else:\n  " & global

proc bindVectorSymbol*(line: string): string =
  ## The C symbol an interrupt line's vector entry calls. The board build
  ## generates the vector table with one weak `tuck_irq_<LINE>` per line,
  ## each falling back to the fault recorder; a `bind` defines the strong one.
  "tuck_irq_" & line

proc genBind*(d: Decl): string =
  ## `bind LINE -> fn`: the line's vector entry calls the bound `[irq]` fn.
  ## Only on a bare-metal build: a hosted program has no interrupts to take,
  ## so the bind is checked there and compiles to nothing.
  "when defined(freestanding):\n" &
    "  proc tuckIrqˑ" & d.bindLine & "() {.exportc: \"" &
    bindVectorSymbol(d.bindLine) & "\".} =\n" &
    "    " & mangleName(d.bindFn, nkFn) & "()\n"

proc genRegister*(d: Decl): string =
  ## A memory-mapped register (spec 8.1): named shift constants plus
  ## accessors reading and writing through a typed pointer at the MMIO
  ## address — the SAME lowering Odin and D use, sharing
  ## ast_query.decodeBitField; only the spelling is here.
  ##
  ## This used to hand the layout to a `registerMMIO` macro in the runtime,
  ## and the two halves disagreed about what they produced: the macro made
  ## standalone procs and a FIELD-LESS ref object while codegen emitted a
  ## field access, so every read or write of a register field failed to
  ## compile with "undeclared field". Ruling 2026-09-12: drop the macro, emit
  ## ordinary code like the other two backends. One shape to understand, and
  ## the call sites are shared.
  var consts: seq[string]
  var accessors: seq[string]
  for f in d.regFields:
    let bf = decodeBitField(d.name, f)
    consts.add(nimBitConsts(bf))
    if bf.canRead: accessors.add(nimBitGetter(bf, d.name))
    if bf.canWrite: accessors.add(nimBitSetter(bf, d.name))
  # `var`, not `let`: Nim lowers a `let` pointer to a const one in C, and
  # writing through it is "assignment of read-only location". The pointee is
  # hardware — Odin's `:=` and D's `__gshared` are mutable for the same
  # reason.
  "var " & d.name & " = cast[ptr uint32](" & d.regAddress & ")\n" &
    consts.join("") & accessors.join("")

proc genRegister*(m: Module): string =
  ## The proc the entry point calls once, before main, to hand this module's
  ## handlers for other modules' registries to those registries (see
  ## handlerListName), and its members that other modules call through an
  ## interface to the interface's module (see implVarName).
  if not registersAnything(m): return ""
  result = "\nproc " & RegisterProc & "*() =\n"
  for h in foreignHandlers(m):
    result.add("  tuckPush(" & semLayer.handlerListOf(h) & ", " &
               handlerProcName(h) & ")\n")
  for (iface, o) in movedSatisfiers(m):
    for mem in iface.ifaceMembers:
      if mem == nil or mem.kind != dkFn: continue
      result.add("  " & implVarName(iface.name, mem.name, o.name) & " = " &
                 memberProcName(o.name, implementingName(o, iface.name, mem.name)) & "\n")
