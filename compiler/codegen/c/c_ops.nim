# compiler/codegen/c/c_ops.nim
#
# Operators: checked and wrapping arithmetic, comparisons, `and`/`or`, negation,
# casts, and indexing.
import std/[sets, strutils, tables]
import ../../[ast, ast_query, resolution, bounds_guard, codegen_common, lowering_conversions]
import ./c_ctx, ./c_types, ./c_helpers, ./c_literals
from ../../typecheck_util import wordIs32

proc cBinOp(op: BinOp): string =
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
  of boRangeIncl, boRangeExcl: ""   # only inside a `for` (c_control)

proc both(ctx: var CCodegenCtx, e: Expr): (string, string) =
  ## The two operands, in order, as the type they share.
  let t = ctx.typeAt(e.left)
  let want = if t == nil or e.left.kind == exkLit: @[] else: @[ctx.shapeOf(t)]
  let texts = ctx.genOperands(@[e.left, e.right], want)
  (texts[0], texts[1])

proc arithSuffix(base: string): string = primOf(base)

proc genSatWide(ctx: var CCodegenCtx, e: Expr): string =
  ## A chain stored into a `[saturating]` type, on its 64-bit intermediate,
  ## which itself saturates (lowering_saturating).
  if e.kind == exkBinary and e.binOp in {boAdd, boSub, boMul}:
    var l = ctx.genSatWide(e.left)
    if @[e.left, e.right].overtaken(0):
      let first = ctx.fresh()
      ctx.line("int64_t " & first & " = " & l & ";")
      l = first
    return "tk_" & ovOpName(e.binOp).toLowerAscii & "S_i64(" & l & ", " &
      ctx.genSatWide(e.right) & ")"
  "(int64_t)(" & ctx.genCExpr(e) & ")"

proc genChecked(ctx: var CCodegenCtx, e: Expr, plan: OverflowPlan): string =
  ## `+ - *` under its type's overflow policy.
  let (l, r) = ctx.both(e)
  result = "tk_" & ovOpName(e.binOp).toLowerAscii & plan.policy[0] & "_" &
    arithSuffix(plan.base) & "(" & l & ", " & r
  if plan.policy == "Trap": result.add ", " & quoteTypeName(plan.base)
  result.add ")"

proc genLazy(ctx: var CCodegenCtx, e: Expr): string =
  ## `and` / `or`: the right side runs only when the left leaves it open, and
  ## so do the lines it needs.
  let l = ctx.genCExpr(e.left)
  var r = ""
  let lines = ctx.capture:
    inc ctx.indent
    r = ctx.genCExpr(e.right)
    dec ctx.indent
  if lines == "": return "(" & l & " " & cBinOp(e.binOp) & " " & r & ")"
  result = ctx.fresh()
  ctx.line("bool " & result & " = " & l & ";")
  ctx.line("if (" & (if e.binOp == boAnd: "" else: "!") & result & ") {")
  ctx.buf.add lines
  ctx.line("  " & result & " = " & r & ";")
  ctx.line("}")

proc genCompare(ctx: var CCodegenCtx, e: Expr): string =
  ## A comparison: by value, all the way down, for `==` and `!=`.
  let (l, r) = ctx.both(e)
  let t = ctx.typeAt(if e.left.kind == exkLit: e.right else: e.left)
  if t != nil:
    let s = ctx.shapeOf(t)
    if s.kind == skStr and e.binOp in {boLt, boGt, boLe, boGe}:
      return "(tk_str_cmp(" & l & ", " & r & ") " & cBinOp(e.binOp) & " 0)"
    if s.kind notin {skInt, skFloat, skBool, skEnum, skFn, skRaw}:
      return (if e.binOp == boNeq: "!" else: "") & ctx.eqText(s, l, r)
  "(" & l & " " & cBinOp(e.binOp) & " " & r & ")"

proc genDivision(ctx: var CCodegenCtx, e: Expr): string =
  ## `/i` and `%` on integers stop on a zero divisor; on floats they are C's.
  let s = ctx.shapeFor(e)
  let (l, r) = ctx.both(e)
  if s.kind != skInt or e.binOp == boDivFloat:
    if e.binOp == boMod: return "((" & s.c & ")tk_fmod(" & l & ", " & r & "))"
    return "(" & l & " / " & r & ")"
  let shown = ctx.res.typeFor(e).name
  let name = if shown in IntegerNames: shown else: s.key
  "tk_" & (if e.binOp == boMod: "mod_" else: "div_") & s.key & "(" & l & ", " & r &
    ", " & quoteTypeName(name) & ")"

proc genArith(ctx: var CCodegenCtx, e: Expr): string =
  if isStringConcat(e):
    let (l, r) = ctx.both(e)
    return "tk_str_cat(" & l & ", " & r & ")"
  let satBase = ctx.res.satStoreBase(e)
  if satBase != "":        # a chain stored into a `[saturating]` type
    let wide = ctx.genSatWide(e)
    return if arithSuffix(satBase) == "i64": wide
           else: "tk_" & arithSuffix(satBase) & "_S(" & wide & ")"
  let plan = ctx.res.arithPlan(ctx.module, ctx.realModules, e, e.provedSum(ctx.fastLoops))
  if plan.active: return ctx.genChecked(e, plan)
  let (l, r) = ctx.both(e)
  "(" & l & " " & cBinOp(e.binOp) & " " & r & ")"

proc genCBinary*(ctx: var CCodegenCtx, e: Expr): string =
  case e.binOp
  of boAdd, boSub, boMul: ctx.genArith(e)
  of boDivInt, boDivFloat, boMod: ctx.genDivision(e)
  of boEq, boNeq, boLt, boGt, boLe, boGe: ctx.genCompare(e)
  of boAnd, boOr: ctx.genLazy(e)
  of boXor:
    let (l, r) = ctx.both(e)
    "(" & l & " ^ " & r & ")"
  of boRangeIncl, boRangeExcl: cUnsupported("a range outside a for loop", e)

proc genCUnary*(ctx: var CCodegenCtx, e: Expr): string =
  if e.unaryOp == uoNeg:
    let t = ctx.typeAt(e)
    if t != nil and t.kind == tkNamed and isMinimumLiteral(e, t):
      return "INT" & t.name[1 .. ^1] & "_MIN"
    let negated = ctx.res.checkedNegation(ctx.module, ctx.realModules, e)
    if negated != nil: return ctx.genCBinary(negated)
  case e.unaryOp
  of uoNeg: "(-" & ctx.genCExpr(e.operand) & ")"
  of uoNot: "(!" & ctx.genCExpr(e.operand) & ")"
  of uoComposition: raiseAssert "codegen_c: a `+ Type` composition member reached the emitter"

const CLimit = {"i8": "INT8", "i16": "INT16", "i32": "INT32", "i64": "INT64", "int": "INT64",
                "u8": "UINT8", "u16": "UINT16", "u32": "UINT32", "u64": "UINT64",
                "usize": "UINT64"}.toTable

proc genFitting(e: Expr, src: string, v: string): string =
  ## `v`, looked at before it is converted: the helper is the source's kind
  ## (`i`, `u`, `f`), its limits the target's.
  let word = if wordIs32: e.castTo.multiReplace(("int", "i32"), ("usize", "u32")) else: e.castTo
  let unsigned = word[0] == 'u'
  let high = CLimit[word] & "_MAX"
  let low = if unsigned: "0" else: CLimit[word] & "_MIN"
  let verb = if e.castHow == chClamp: "tk_clamp_" else: "tk_fit_"
  let name = ", " & quoteTypeName(e.castTo) & ")"
  if src in ["f32", "f64"]:
    if e.castHow == chClamp and unsigned: verb & "fu(" & v & ", " & high & name
    else: verb & "f(" & v & ", " & low & ", " & high & name
  elif src[0] == 'u': verb & "u(" & v & ", " & high & name
  else: verb & "i(" & v & ", " & low & ", " & (if word == "u64": "INT64_MAX" else: high) & name

proc genCCast*(ctx: var CCodegenCtx, e: Expr): string =
  ## A numeric conversion, as `lowering_conversions` decided it: C's own, which
  ## keeps the low bits, or a helper that looks first. A type parameter is
  ## known here, so its conversion is decided here, by the same rule.
  let want = ctx.shapeOf(e.castType)
  let v = ctx.genCExpr(e.castOperand)
  if e.castHow == chBits:
    # through a union: C99 reads a member other than the one last written as
    # the same bytes (6.5.2.3, footnote 82), with no pointer and no memcpy
    let src = ctx.shapeFor(e.castOperand)
    return "((union { " & src.c & " a; " & want.c & " b; }){ .a = (" & v & ") }).b"
  var how = e.castHow
  var src = e.castFrom
  if how == chByType:
    src = ctx.shapeFor(e.castOperand).key
    how = if primOf(src) == "" or src == "bool": chKeep
          else: conversionHow(src, e.castTo, "", false)
  "((" & want.c & ")" & (if how in {chKeep, chLowBits}: v else: genFitting(e, src, v)) & ")"

# --- indexing ----------------------------------------------------------------------

proc indexText*(ctx: var CCodegenCtx, s: Shape, recv, index: string, op = "at"): string =
  ## `recv[index]`, checked, as a place: it can be read, written or addressed.
  let e = ctx.elemShape(s)
  if s.kind == skEdge: return "(*(" & e.c & " *)" & recv & ")"
  if s.kind == skArray:
    return "(" & recv & ").a[tk_index(" & index & ", " & $s.count & ", \"" & op & "\")]"
  "(*(" & e.c & " *)tk_at(" & recv & ", " & index & ", sizeof(" & e.c & "), \"" & op & "\"))"

proc genFastIndex(ctx: var CCodegenCtx, recv, index: Expr): string =
  ## An index its loop proved in range (bounds_guard).
  let s = ctx.shapeFor(recv)
  let r = ctx.genCExpr(recv)
  let i = ctx.genCExpr(index)
  if s.kind == skArray: "(" & r & ").a[" & i & "]"
  else: "((" & ctx.elemShape(s).c & " *)(" & r & ").p)[" & i & "]"

proc genCBracket*(ctx: var CCodegenCtx, e: Expr): string =
  ## Indexing, resolved to a call by the checker.
  let loop = vouchingLoop(e)
  if loop != NodeId(0) and loop in ctx.fastLoops:
    if e.kind == exkBracket: return ctx.genFastIndex(e.brReceiver, e.brArgs[0])
    let v = ctx.genAs(e.brValue, ctx.shapeFor(e.brTarget))
    return ctx.genFastIndex(e.brTarget.brReceiver, e.brTarget.brArgs[0]) & " = " & v
  if ctx.res.hasCall(e): ctx.genCExpr(ctx.res.call(e)) else: ""
