# compiler/codegen/odin/odin_ops.nim
#
# Operators: binary and unary, Seq equality, saturating arithmetic, casts.

import std/[strutils]
import ../../[bounds_guard, ast, resolution, ast_query, codegen_common]
import ./odin_ctx, ./odin_memory

proc odinBinOp(op: BinOp): string =
  ## Odin's `/` follows the operand type (integer operands give integer
  ## division), so both divisions map to `/` here — the DIFFERENCE from Nim,
  ## which needs `div`, is exactly why the Tuck source has to say which one it
  ## means.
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
  of boXor: "!="          # Odin's `~` is integer-only; on two bools, xor IS !=
  of boRangeIncl: "..="   # Odin spells inclusive ranges ..=
  of boRangeExcl: "..<"
proc genSatWide(ctx: var OdinCodegenCtx, e: Expr): string =
  ## A stored `[saturating]` chain on its 64-bit intermediate, which itself
  ## saturates, so no step of it can wrap (lowering_saturating).
  if e.kind == exkBinary and e.binOp in {boAdd, boSub, boMul}:
    return "rt.tuckArith(" & ctx.genSatWide(e.left) & ", " &
           ctx.genSatWide(e.right) & ", ." & ovOpName(e.binOp) & ", .Sat, \"i64\")"
  "i64(" & ctx.genOdinExpr(e) & ")"

proc genDeepEquality(ctx: var OdinCodegenCtx, e: Expr): string =
  ## `==` / `!=` on what Odin's own operator does not compare, or "" for any
  ## other expression.
  if e.binOp notin {boEq, boNeq}: return ""
  # Odin refuses to compare a union that is not "simply comparable" (any
  # recursive sum) or anything that holds a dynamic array, and it has no
  # operator overloading, so the comparison is a call (`odinEq`).
  let t = ctx.res.typeFor(e.left)
  let same = ctx.odinEq(if t == nil: ctx.res.typeFor(e.right) else: t,
                        ctx.genOdinExpr(e.left), ctx.genOdinExpr(e.right))
  if same.startsWith("("): "" elif e.binOp == boEq: same else: "(!" & same & ")"

proc genBinary*(ctx: var OdinCodegenCtx, e: Expr): string =
  ## rt.tuckConcat — `concat` was the Beef runtime's name and never existed in
  ## the Odin one (tuckrt/tuck_rt.odin:87), so any string `+` emitted an
  ## undeclared call.
  if isStringConcat(e):
    return "rt.tuckConcat(" & ctx.genOdinExpr(e.left) & ", " &
           ctx.genOdinExpr(e.right) & ")"
  let equality = ctx.genDeepEquality(e)
  if equality != "": return equality
  let satBase = ctx.res.satStoreBase(e)
  if satBase != "":
    # spec 4.1: a chain stored into a `[saturating]` type, clamped once.
    return ctx.odinType(ctx.res.typeFor(e)) & "(rt.tuckClamp(" &
           ctx.odinType(Type(kind: tkNamed, name: satBase)) & ", " &
           ctx.genSatWide(e) & ", " & quoteTypeName(satBase) & "))"
  if e.binOp in {boAdd, boSub, boMul}:
    let plan = ctx.res.arithPlan(ctx.module, ctx.realModules, e,
                                 e.provedSum(ctx.fastLoops))
    if plan.active:
      return "rt.tuckArith(" & ctx.genOdinExpr(e.left) & ", " &
             ctx.genOdinExpr(e.right) & ", ." & ovOpName(e.binOp) & ", ." &
             plan.policy & ", " & quoteTypeName(plan.base) & ")"
  let rt = ctx.res.typeFor(e)
  if checkedDivision(e, rt):
    let tn = ctx.odinType(rt)
    return "rt." & divHelper(e.binOp) & "(" & tn & "(" & ctx.genOdinExpr(e.left) &
           "), " & tn & "(" & ctx.genOdinExpr(e.right) & "), " &
           quoteTypeName(rt.name) & ")"
  if e.binOp == boDivFloat and ctx.module.maybeConstZero(e.right):
    # Odin folds a constant division and refuses a zero divisor, where IEEE
    # (and Nim and D) give Inf or NaN; through a proc it stays a division (#250).
    let tn = ctx.odinType(ctx.res.typeFor(e))
    return "rt.tuckDivF(" & tn & "(" & ctx.genOdinExpr(e.left) & "), " &
           tn & "(" & ctx.genOdinExpr(e.right) & "))"
  "(" & ctx.genOdinExpr(e.left) & " " & odinBinOp(e.binOp) & " " &
    ctx.genOdinExpr(e.right) & ")"

proc genUnary*(ctx: var OdinCodegenCtx, e: Expr): string =
  ## A unary expression: `-` and `!`. A composition entry is a declaration
  ## member, sifted out before emission, so reaching here is a compiler bug.
  let negated = ctx.res.checkedNegation(ctx.module, ctx.realModules, e)
  if negated != nil: return ctx.genBinary(negated)
  let opStr = case e.unaryOp
              of uoNeg: "-"
              of uoNot: "!"
              of uoComposition: raiseAssert "codegen_odin: a `+ Type` " &
                "composition member reached the expression emitter"
  let operand = ctx.genOdinExpr(e.operand)
  # `-i8(128)` overflows the constant before the minus applies; the minimum
  # of a signed type is written `i8(-128)` (#132).
  if e.unaryOp == uoNeg and e.operand.kind == exkLit and e.operand.litKind == lkInt:
    let open = operand.find('(')
    if open > 0 and operand.endsWith(")"):
      return operand[0 .. open] & "-" & operand[open + 1 .. ^1]
  opStr & operand

proc genOdinCast*(ctx: var OdinCodegenCtx, e: Expr): string =
  ## A numeric conversion, as `lowering_conversions` decided it: Odin's own
  ## `u16(x)`, which keeps the low bits, or a helper that looks first.
  let to = ctx.odinType(e.castType)
  let v = ctx.genOdinExpr(e.castOperand)
  let helper = case e.castHow
               of chKeep, chLowBits: return to & "(" & v & ")"
               of chBits:   # typed first: Odin transmutes no untyped constant
                 let src = ctx.odinType(Type(kind: tkNamed, name: e.castFrom))
                 return "transmute(" & to & ")(" & src & "(" & v & "))"
               of chTrap: "rt.tuckFit("
               of chClamp: "rt.tuckClamp("
               of chByType: "rt.tuckLow("
  let base = ctx.odinType(Type(kind: tkNamed, name: e.castTo))
  let fit = helper & base & ", " & v & ", " & quoteTypeName(e.castTo) & ")"
  if to == base: fit else: to & "(" & fit & ")"
