# compiler/lowering_conversions.nim
#
# ONE NODE FOR EVERY NUMERIC CONVERSION, AND ONE PLACE THAT SAYS WHAT IT DOES.
#
#     x ~u16      n ^i64      {value: n} Duty      5 u8
#
# all become an `exkCast` that says how (`ConvHow`), and an emitter prints it.
# The spellings used to be two nodes, each converted by its own code in each
# backend, and they disagreed: `-7` into a `[saturating]` u8 was 255 on three
# backends and 0 on the fourth, `300` into a named u8 did not build on D, and a
# float past the integer's range was whatever the host made of it.
#
#   a value that always fits                  kept
#   integer to integer, `~` or `[wrapping]`   the low bits
#   into `[saturating]`                       the nearest value the type has
#   anything else that does not fit           the program stops, as it does for
#                                             an overflow (#246): a float into
#                                             an integer, a named type's value
#
# After `lowerSaturatingStores`, which still reads a construction as a call.
import std/[options, sets, strutils, tables]
import ast, ast_ops, ast_query, resolution
from typecheck_util import isNumeric, NumericNames, numericRange, lowBits, unsigned64, holds,
                           losslessConversion, fitsIn

type Target = object
  ## What a type name converts to: the number under it and its overflow rule.
  base, rule: string

proc numberUnder(m: Module, real: ModuleMap, t: Type): Target =
  ## The builtin number `t` is, or is declared over; no `base` when it is none.
  var t = t
  for _ in 0 .. 16:                 # an alias of an alias; a cycle is refused
    if t == nil or t.kind != tkNamed: return Target()
    if t.isNumeric:
      result.base = t.name
      return
    let d = declAnywhere(m, real, t.name.split("::")[^1], dkType)
    if d == nil or d.generics.len > 0 or d.typeBody == nil: return Target()
    for a in d.typeBody.attrs:
      if result.rule == "" and a.name in OverflowRules: result.rule = a.name
    t = d.typeBody
  Target()

proc isFloatName(name: string): bool = name in ["f32", "f64"]

proc isTypeParam(t: Type): bool =
  t != nil and t.kind == tkNamed and t.name.startsWith(NamedTypeParamPrefix)

proc conversionHow*(src, dst, rule: string, named: bool): ConvHow =
  ## How a `src` becomes a `dst`, both builtin numbers, `dst` perhaps under a
  ## declared name with an overflow rule. `src` is "" for what is no number: a
  ## bool, a char, an enum.
  if src == "": return chKeep
  if src == dst or losslessConversion(src, dst) or dst.isFloatName: chKeep
  elif rule == "saturating": chClamp
  elif src.isFloatName: chTrap
  elif rule == "wrapping" or not named: chLowBits
  else: chTrap

proc literal(res: Resolution, e: Expr, value, typ: string): Expr =
  result = Expr(span: e.span, kind: exkLit, litKind: lkInt, litValue: value)
  if value.startsWith("-"):
    result = Expr(span: e.span, kind: exkUnary, unaryOp: uoNeg,
                  operand: Expr(span: e.span, kind: exkLit, litKind: lkInt,
                                litValue: value[1 .. ^1]))
    res.setType(result.operand, Type(span: e.span, kind: tkNamed, name: typ))
  res.setType(result, Type(span: e.span, kind: tkNamed, name: typ))

proc foldKnown(res: Resolution, m: Module, c: Expr) =
  ## A value the compiler can work out is converted here, so no host is asked
  ## to fold it: Odin refuses `u8(300)`, and a `const` can call no helper.
  let known = evalConstExpr(m, c.castOperand)
  if known.isSome:
    let v = known.get
    if fitsIn(c.castTo, v): c.castHow = chKeep
    elif c.castHow in {chClamp, chLowBits}:
      let r = numericRange(c.castTo)
      let fit = if c.castHow == chClamp: $(if v < r.lo: r.lo else: r.hi)
                elif r.unsigned64: $cast[uint64](v)
                else: $r.lowBits(v)
      c.castOperand = res.literal(c, fit, c.castTo)
      c.castHow = chKeep
  elif c.castHow == chTrap and c.castFrom.isFloatName:
    let f = floatLiteral(c.castOperand)
    if f.isSome and numericRange(c.castTo).holds(f.get):
      c.castOperand = res.literal(c, $int(f.get), c.castTo)
      c.castHow = chKeep

proc decide(res: Resolution, m: Module, real: ModuleMap, c: Expr) =
  let dst = numberUnder(m, real, c.castType)
  if dst.base == "": return
  let given = res.typeFor(c.castOperand)
  let src = numberUnder(m, real, given)
  c.castFrom = src.base
  c.castTo = dst.base
  c.castHow = if given.isTypeParam: chByType
              else: conversionHow(src.base, dst.base, dst.rule, not c.castType.isNumeric)
  res.foldKnown(m, c)

proc asBitCast(res: Resolution, call: Expr, v: Expr): Expr =
  ## `{value: x} f64ToBits` and its twins, or nil: a conversion each backend
  ## prints inline, so no runtime carries them.
  let d = res.declFor(call)
  if not d.isBitCast: return nil
  let (src, dst) = BitCasts[d.name]
  Expr(id: call.id, span: call.span, kind: exkCast, castOperand: v,
       castType: Type(span: call.span, kind: tkNamed, name: dst),
       castHow: chBits, castFrom: src, castTo: dst)

proc asCast(res: Resolution, m: Module, real: ModuleMap, call: Expr): Expr =
  ## The conversion a call of a type's name is, or nil.
  if call == nil or call.kind != exkCall or call.callee == nil or
     call.callee.kind != exkVar: return nil
  let v = convertedValue(call)
  if v == nil: return nil
  let bits = res.asBitCast(call, v)
  if bits != nil: return bits
  let name = call.callee.name
  if name in NumericNames and res.declFor(call) != nil: return nil   # a fn so named
  let t = Type(span: call.span, kind: tkNamed, name: name)
  if numberUnder(m, real, t).base == "": return nil
  Expr(id: call.id, span: call.span, kind: exkCast, castOperand: v, castType: t)

proc lowerConversions*(res: Resolution, m: Module, real: ModuleMap) =
  ## Every conversion in this module, however it is written.
  for body in m.bodies:
    var found: seq[Expr]
    for n in body.nodes: found.add n
    for n in found:
      let c = res.asCast(m, real, if res.hasCall(n): res.call(n) else: n)
      if c != nil:
        c.id = n.id
        n[] = c[]
      if n.kind == exkCast and n.castHow != chBits: res.decide(m, real, n)
