# compiler/codegen/d/d_ops.nim
#
# Operators: binary and unary, indexing, saturating and float arithmetic,
# casts.

import std/[sets]
import ../../[bounds_guard, ast, resolution, ast_query, codegen_common, type_layout]
import ./d_ctx

proc dBinOp(op: BinOp): string =
  ## D's `/` follows the operand type (integer operands truncate) — same
  ## property as Odin, so both Tuck divisions map to `/` and the Tuck source
  ## carries the distinction. `^` works on bools and ints alike.
  case op
  of boAdd: "+"
  of boSub: "-"
  of boMul: "*"
  of boDivInt, boDivFloat: "/"
  of boMod: "%"
  of boEq: "=="
  of boNeq: "!="
  of boLt: "<"
  of boGt: ">"
  of boLe: "<="
  of boGe: ">="
  of boAnd: "&&"
  of boOr: "||"
  of boXor: "^"
  of boRangeIncl, boRangeExcl: ""   # only meaningful inside foreach — genDFor

proc genDBracket*(ctx: var DCodegenCtx, e: Expr): string =
  ## Indexing resolved to an at()/setAt() call by the checker; a type
  ## application never reaches codegen (mirrors both other backends). An
  ## access its loop proved in range (bounds_guard) prints unchecked while that
  ## loop's unchecked copy is the one being printed.
  let loop = vouchingLoop(e)
  if loop != NodeId(0) and loop in ctx.fastLoops:
    # A pointer index is a size_t: on a board (32-bit) a `long` does not
    # convert to one implicitly.
    let ix = proc (i: string): string = (if metalBuild: "cast(size_t)(" & i & ")" else: i)
    if e.kind == exkBracket:
      return ctx.genDOperand(e.brReceiver) & ".ptr[" & ix(ctx.genDExpr(e.brArgs[0])) & "]"
    return ctx.genDOperand(e.brTarget.brReceiver) & ".ptr[" &
           ix(ctx.genDExpr(e.brTarget.brArgs[0])) & "] = " & ctx.genDExpr(e.brValue)
  if ctx.res.hasCall(e): ctx.genDExpr(ctx.res.call(e)) else: ""

proc genDSatWide(ctx: var DCodegenCtx, e: Expr): string =
  ## A stored `[saturating]` chain on its 64-bit intermediate, which itself
  ## saturates, so no step of it can wrap (lowering_saturating).
  if e.kind == exkBinary and e.binOp in {boAdd, boSub, boMul}:
    return "rt.tuckArith!(long, rt.OvOp." & ovOpName(e.binOp) &
           ", rt.OvPolicy.Sat)(" & ctx.genDSatWide(e.left) & ", " &
           ctx.genDSatWide(e.right) & ", \"i64\")"
  "cast(long)(" & ctx.genDExpr(e) & ")"

proc isFloatArith(ctx: var DCodegenCtx, e: Expr): bool =
  ## `+ - * /f` on floats.
  e.binOp in {boAdd, boSub, boMul, boDivFloat} and
    ctx.res.isFloat(ctx.module, ctx.res.typeFor(e))

proc dFloatOperand(ctx: var DCodegenCtx, e: Expr): string =
  ## An operand of float arithmetic; a literal goes through `rt.tuckFlt`, so
  ## D does not fold the operation in `real` precision (see the runtime).
  if e.kind == exkLit and e.litKind in {lkFloat, lkInt}:
    return "rt.tuckFlt!(" & ctx.dType(ctx.res.typeFor(e)) & ")(" &
           ctx.genDExpr(e) & ")"
  ctx.genDExpr(e)

proc genDBinary*(ctx: var DCodegenCtx, e: Expr): string =
  ## A binary expression, parenthesised. `str + str` is D's `~`; a range
  ## outside a `for` header has no D value and is refused.
  if isStringConcat(e):
    return "rt.tuckCat(" & ctx.genDExpr(e.left) & ", " & ctx.genDExpr(e.right) & ")"
  if ctx.isFloatArith(e):
    return "(" & ctx.dFloatOperand(e.left) & " " & dBinOp(e.binOp) & " " &
           ctx.dFloatOperand(e.right) & ")"
  let satBase = ctx.res.satStoreBase(e)
  if satBase != "":
    # spec 4.1: a chain stored into a `[saturating]` type, clamped once.
    return "rt.tuckClamp!(" & ctx.dType(Type(kind: tkNamed, name: satBase)) &
           ")(" & ctx.genDSatWide(e) & ", " & quoteTypeName(satBase) & ")"
  if e.binOp in {boRangeIncl, boRangeExcl}:
    return dUnsupported("a range outside a for loop")
  if e.binOp in {boAdd, boSub, boMul}:
    let plan = ctx.res.arithPlan(ctx.module, ctx.realModules, e,
                                 e.provedSum(ctx.fastLoops))
    if plan.active:
      let tname = ctx.dType(Type(kind: tkNamed,
                                 name: (if plan.named != "": plan.named
                                        else: plan.base)))
      return "rt.tuckArith!(" & tname & ", rt.OvOp." & ovOpName(e.binOp) &
             ", rt.OvPolicy." & plan.policy & ")(" & ctx.genDExpr(e.left) &
             ", " & ctx.genDExpr(e.right) & ", " & quoteTypeName(plan.base) & ")"
  let rt = ctx.res.typeFor(e)
  if checkedDivision(e, rt):
    return "rt." & divHelper(e.binOp) & "!(" & ctx.dType(rt) & ")(" &
           ctx.genDExpr(e.left) & ", " & ctx.genDExpr(e.right) & ", " &
           quoteTypeName(rt.name) & ")"
  "(" & ctx.genDExpr(e.left) & " " & dBinOp(e.binOp) & " " &
    ctx.genDExpr(e.right) & ")"

proc genDUnary*(ctx: var DCodegenCtx, e: Expr): string =
  ## A unary expression: `-` and `!`. A composition entry is a declaration
  ## member, sifted out before emission, so reaching here is a compiler bug.
  let t = ctx.res.typeFor(e)
  if isMinimumLiteral(e, t): return ctx.dType(t) & ".min"
  let negated = ctx.res.checkedNegation(ctx.module, ctx.realModules, e)
  if negated != nil: return ctx.genDBinary(negated)
  case e.unaryOp
  of uoNeg: "-" & ctx.genDExpr(e.operand)
  of uoNot: "!" & ctx.genDExpr(e.operand)
  of uoComposition: raiseAssert "codegen_d: a `+ Type` composition " &
    "member reached the expression emitter"

proc genDCast*(ctx: var DCodegenCtx, e: Expr): string =
  ## A numeric conversion, as `lowering_conversions` decided it: a D `cast`,
  ## which keeps the low bits, or a helper that looks first. A declared type is
  ## an alias in D, so the helpers' answer is one already.
  let v = ctx.genDExpr(e.castOperand)
  let helper = case e.castHow
               of chKeep, chLowBits: return "cast(" & ctx.dType(e.castType) & ")(" & v & ")"
               of chBits: return "rt.tuckBits!(" & ctx.dType(e.castType) & ")(" & v & ")"
               of chTrap: "rt.tuckFit!("
               of chClamp: "rt.tuckClamp!("
               of chByType: "rt.tuckLow!("
  helper & ctx.dType(e.castType) & ")(" & v & ", " & quoteTypeName(e.castTo) & ")"
