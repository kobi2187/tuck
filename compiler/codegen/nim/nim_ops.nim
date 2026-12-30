# compiler/codegen/nim/nim_ops.nim
#
# Operators: binary and unary, checked and saturating arithmetic, ranges,
# a left operand pinned before a call reorders it, casts.

import ../../[bounds_guard, ast, resolution, ast_query, codegen_common]
from ../../ownership_views import callWrites
from ../../ownership_elab import comparedDeep
import ./nim_type, ./nim_ctx

proc genBinary*(ctx: var CodegenCtx, e: Expr): string

proc nimBinOp(op: BinOp): string =
  ## Nim's `/` is ALWAYS float, even for int operands — that was bug B3.
  ## Integer divide is the `div` keyword.
  case op
  of boAdd: "+"
  of boSub: "-"
  of boMul: "*"
  of boDivInt: "div"
  of boDivFloat: "/"
  of boMod: "mod"
  of boEq: "=="
  of boNeq: "!="
  of boLt: "<"
  of boGt: ">"
  of boLe: "<="
  of boGe: ">="
  of boAnd: "and"
  of boOr: "or"
  of boXor: "xor"
  of boRangeIncl: ".."
  of boRangeExcl: "..<"

proc genCheckedArith(ctx: var CodegenCtx, e: Expr, plan: OverflowPlan): string =
  ## `a + b` on a narrow integer, through the runtime's checked helper so the
  ## author's overflow policy (trap by default) is what runs — not whatever
  ## Nim does with a bare `+` (it wraps here, silently).
  let op = case e.binOp
           of boAdd: "ovAdd"
           of boSub: "ovSub"
           else: "ovMul"
  let base = genType(Type(kind: tkNamed, name: plan.base))
  var l = ctx.genExpr(e.left)
  var r = ctx.genExpr(e.right)
  if plan.named != "":
    # a distinct integer: through its base and back
    l = base & "(" & l & ")"
    r = base & "(" & r & ")"
  let call = "tuckArith(" & l & ", " & r & ", " & op & ", ov" &
             plan.policy & ", " & quoteTypeName(plan.base) & ")"
  if plan.named != "": genType(Type(kind: tkNamed, name: plan.named)) & "(" & call & ")"
  else: call

proc genRange(ctx: var CodegenCtx, e: Expr): string =
  ## `lo .. hi` with both ends in the range's own integer type. Nim's `..`
  ## takes one type for both ends, and `0 .. top` with `top: u8` was
  ## ambiguous between its uint32 and uint64 overloads (audit Y16); Odin and
  ## D read the literal as the other end's type, so Nim spells it out.
  var t = ctx.res.typeFor(e.left)
  if e.left.kind == exkLit or t == nil: t = ctx.res.typeFor(e.right)
  var lo = ctx.genExpr(e.left)
  var hi = ctx.genExpr(e.right)
  if t != nil and t.kind == tkNamed and t.name in IntegerNames and t.name != "int":
    let tn = genType(t)
    lo = tn & "(" & lo & ")"
    hi = tn & "(" & hi & ")"
  "(" & lo & " " & nimBinOp(e.binOp) & " " & hi & ")"

proc genSatWide(ctx: var CodegenCtx, e: Expr): string =
  ## A stored `[saturating]` chain on its 64-bit intermediate, which itself
  ## saturates, so no step of it can wrap (lowering_saturating).
  if e.kind == exkBinary and e.binOp in {boAdd, boSub, boMul}:
    let op = case e.binOp
             of boAdd: "ovAdd"
             of boSub: "ovSub"
             else: "ovMul"
    return "tuckArith(" & ctx.genSatWide(e.left) & ", " &
           ctx.genSatWide(e.right) & ", " & op & ", ovSat, \"i64\")"
  "int64(" & ctx.genExpr(e) & ")"

proc genSatStore(ctx: var CodegenCtx, e: Expr, base: string): string =
  ## spec 4.1: a chain stored into a `[saturating]` type, clamped once.
  let named = genType(ctx.res.typeFor(e))
  named & "(tuckClamp(" & genType(Type(kind: tkNamed, name: base)) & ", " &
    ctx.genSatWide(e) & ", " & quoteTypeName(base) & "))"

const SharedReads = {exkActorRef, exkRegisterRef, exkRegistryRef, exkPoolRef,
                     exkPoolOp, exkSlabRef, exkSlabOp}
  ## Reads of state any call can change. A local is only changed by a member
  ## called on it, or an extern that writes it.

proc hasCallIn(ctx: CodegenCtx, e: Expr): bool =
  for n in e.printed(ctx.res):
    if n.kind == exkCall: return true

proc pinsLeft(ctx: CodegenCtx, e: Expr): bool =
  ## `Counter.n + f()`: Nim prints a location read beside a call as one C
  ## expression, whose operand order C leaves open, and the call ran first
  ## (audit C7: Odin and D read the field first). Such a left operand is
  ## evaluated into a temp before the right one. `and`/`or` already order.
  if e.binOp in {boAnd, boOr} or e.left == nil or e.right == nil: return false
  if not ctx.hasCallIn(e.right): return false
  for n in e.left.nodes:
    if n.kind in SharedReads: return true
    if n.kind == exkVar and ctx.res.callWrites(ctx.module, e.right, n.name):
      return true
  false

proc genPinnedLeft(ctx: var CodegenCtx, e: Expr): string =
  ## `(let tmp = left; <e with tmp as its left>)`, the read made first.
  let tmp = ctx.freshName("tuckLeft")
  let leftCode = ctx.genExpr(e.left)
  let saved = e.left
  let ph = Expr(kind: exkVar, name: tmp, span: saved.span)
  ctx.res.setType(ph, ctx.res.typeFor(saved))
  e.left = ph
  let whole = ctx.genBinary(e)
  e.left = saved
  "(let " & tmp & " = " & leftCode & "; " & whole & ")"

proc genBinary*(ctx: var CodegenCtx, e: Expr): string =
  ## A binary expression, parenthesised; `str + str` goes through `tuckConcat`.
  ##
  ## The pin comes first: every form below prints both operands into one
  ## expression, and the checked `+` was printed before it once (#273).
  if ctx.pinsLeft(e): return ctx.genPinnedLeft(e)
  if isStringConcat(e):
    return "tuckConcat(" & ctx.genExpr(e.left) & ", " & ctx.genExpr(e.right) & ")"
  let satBase = ctx.res.satStoreBase(e)
  if satBase != "": return ctx.genSatStore(e, satBase)
  if e.binOp in {boAdd, boSub, boMul}:
    let plan = ctx.res.arithPlan(ctx.module, ctx.realModules, e,
                                 e.provedSum(ctx.fastLoops))
    if plan.active: return ctx.genCheckedArith(e, plan)
  if e.binOp in {boRangeIncl, boRangeExcl}: return ctx.genRange(e)
  if e.binOp in {boEq, boNeq} and
     ctx.res.comparedDeep(ctx.module, ctx.res.typeFor(e.right)):
    let call = "tuckEqual(" & ctx.genExpr(e.left) & ", " & ctx.genExpr(e.right) & ")"
    return if e.binOp == boEq: call else: "(not " & call & ")"
  let rt = ctx.res.typeFor(e)
  if checkedDivision(e, rt):
    return divHelper(e.binOp) & "[" & genType(rt) & "](" & ctx.genExpr(e.left) &
           ", " & ctx.genExpr(e.right) & ", " & quoteTypeName(rt.name) & ")"
  "(" & ctx.genExpr(e.left) & " " & nimBinOp(e.binOp) & " " &
    ctx.genExpr(e.right) & ")"

proc genUnary*(ctx: var CodegenCtx, e: Expr): string =
  ## A unary expression: `-` and `not`. A composition entry is a declaration
  ## member, sifted out before emission, so reaching here is a compiler bug.
  let t = ctx.res.typeFor(e)
  if isMinimumLiteral(e, t): return "low(" & genType(t) & ")"
  let negated = ctx.res.checkedNegation(ctx.module, ctx.realModules, e)
  if negated != nil: return ctx.genBinary(negated)
  let opStr = case e.unaryOp
              of uoNeg: "-"
              of uoNot: "not "
              of uoComposition: raiseAssert "codegen: a `+ Type` composition " &
                "member reached the expression emitter"
  opStr & ctx.genExpr(e.operand)

proc genCast*(ctx: var CodegenCtx, e: Expr): string =
  ## A numeric conversion, as `lowering_conversions` decided it. Nim's own
  ## `T(x)` checks the range, so what keeps the low bits is a `cast`.
  var v = ctx.genExpr(e.castOperand)
  let to = genType(e.castType)
  if e.castHow == chKeep: return to & "(" & v & ")"
  if e.castHow == chBits: return "cast[" & to & "](" & v & ")"   # a value cast
  let base = genType(Type(kind: tkNamed, name: e.castTo))
  # A declared type is `distinct`: the helpers take the number under it.
  if e.castFrom != "": v = genType(Type(kind: tkNamed, name: e.castFrom)) & "(" & v & ")"
  let name = ", " & quoteTypeName(e.castTo) & ")"
  let fit = case e.castHow
            of chKeep: v
            of chLowBits: "cast[" & base & "](" & v & ")"
            of chTrap: "tuckFit(" & base & ", " & v & name
            of chClamp: "tuckClamp(" & base & ", " & v & name
            of chByType: "tuckLow(" & base & ", " & v & name
            of chBits: v
  if to == base: fit else: to & "(" & fit & ")"
