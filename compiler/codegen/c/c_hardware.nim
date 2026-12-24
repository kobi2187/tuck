# compiler/codegen/c/c_hardware.nim
#
# Hardware: a register's bit fields, DMA buffers and their leases, the system
# layer's shares. C has `volatile`, so a register is read and written in place.
import std/[strutils]
import ../../[ast, ast_query, resolution]
import ./c_ctx, ./c_types, ./c_literals, ./c_store

proc fieldAt(ctx: CCodegenCtx, place: Expr): (string, BitFieldInfo) =
  ## `REG.FIELD`: the register, and which bits.
  let reg = place.receiver.refName
  for d in ctx.module.decls(dkRegister):
    if d.name != reg: continue
    for f in d.regFields:
      if f.name == place.fieldName:
        return ("(*(volatile uint32_t *)" & d.regAddress.replace("_", "") & ")",
                decodeBitField(reg, f))
  cUnsupported("the register field '" & place.fieldName & "'", place)

proc maskOf(b: BitFieldInfo): string =
  if b.isRange: "(0xffffffffu >> (31 - (" & b.hiBit & " - " & b.loBit & ")))" else: "1u"

proc genCRegisterRead*(ctx: var CCodegenCtx, e: Expr): string =
  let (reg, b) = ctx.fieldAt(e)
  let bits = "((" & reg & " >> " & b.loBit & ") & " & b.maskOf & ")"
  if b.isRange: bits else: "(" & bits & " != 0)"

proc genCRegisterWrite*(ctx: var CCodegenCtx, e: Expr) =
  ## The field's bits cleared, then the value's put in: one read, one write.
  let (reg, b) = ctx.fieldAt(e.target)
  let v = ctx.genCExpr(e.assignVal)
  ctx.line(reg & " = (" & reg & " & ~(" & b.maskOf & " << " & b.loBit & ")) | (((uint32_t)(" & v &
           ") & " & b.maskOf & ") << " & b.loBit & ");")

proc genCBuffer*(ctx: var CCodegenCtx, e: Expr): string =
  ## A `buffer`: its array, declared the first time it is named.
  let origin = declOrigin(ctx.module, ctx.realModules, e.refName, {dkBuffer})
  let home = if origin == NoModule: ctx.module.id else: origin
  result = ctx.globalName(home, e.refName)
  let name = result
  ctx.once(name):
    ctx.prog.globals.add "static " & ctx.shapeFor(e).c & " " & name & ";\n"

proc asBufferField*(ctx: var CCodegenCtx, e: Expr): string =
  ## A buffer's address, lease or length, or a lease's use; "" for any other
  ## field. A Lease IS its buffer's address, and releasing it is a fence.
  if e.receiver == nil: return ""
  if e.receiver.kind == exkBufferRef:
    if e.fieldName in ["address", "lend"]:
      return "(uint32_t)(uintptr_t)&" & ctx.genCBuffer(e.receiver)
    return $ctx.shapeFor(e.receiver).count
  let t = ctx.res.typeFor(e.receiver)
  if t == nil or t.kind != tkNamed or t.name != "Lease": return ""
  if e.fieldName != "release": return ctx.genCExpr(e.receiver)
  ctx.prog.usesStore = true
  ctx.line("(void)" & ctx.genCExpr(e.receiver) & ";")
  "tk_fence()"

proc genCShare*(ctx: var CCodegenCtx, e: Expr): string =
  ctx.prog.usesStore = true
  "(*(" & ctx.cType(Type(kind: tkNamed, name: e.shareType)) & " *)&tk_shares[" & $e.shareSlot & "])"

proc genCEnter*(ctx: var CCodegenCtx, e: Expr): string =
  ## A protocol state move: the run-time shadow follows it.
  if e.partSlot == 0: return ""
  ctx.prog.usesStore = true
  "tk_parts[" & $(e.partSlot - 1) & "] = " & $e.stateCode

proc genCStateIs*(ctx: var CCodegenCtx, e: Expr): string =
  ctx.prog.usesStore = true
  "(tk_parts[" & $max(e.partSlot - 1, 0) & "] == " & $e.stateCode & ")"

proc genCHandover*(ctx: var CCodegenCtx): string =
  ## A barrier: the other side sees every write.
  ctx.prog.usesStore = true
  "tk_fence()"
