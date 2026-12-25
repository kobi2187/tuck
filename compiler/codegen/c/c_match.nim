# compiler/codegen/c/c_match.nim
#
# `match`: a C `switch` over an integer, an enum, a sum's tag or an error's
# code; a chain of tests over a str or a float, which C cannot switch on. In
# value position the arms fill a temporary.
import std/[sets, strutils, tables]
import ../../[ast, ast_query, codegen_common, resolution]
import ./c_ctx, ./c_types, ./c_helpers, ./c_literals, ./c_stmts

type Subject = object
  ## What the arms are tested against.
  shape: Shape
  value: string      ## as C text, evaluated once
  narrow: string     ## what an arm's variant is recorded under
  hint: Type

proc isWild(arm: MatchArm): bool = arm.pattern == nil or arm.pattern.kind == pkWild

proc isErrMatch(e: Expr): bool =
  for arm in e.arms:
    if arm.testsError: return true
  false

proc subjectOf(ctx: var CCodegenCtx, e: Expr): Subject =
  if e.subject == nil: cUnsupported("a decision table", e)
  result.shape = ctx.shapeFor(e.subject)
  result.hint = ctx.typeAt(e.subject)
  var text = ctx.genCExpr(e.subject)
  # Read by every test of a chain, and by an arm that opens its variant.
  if not ctx.isPlace(e.subject) and result.shape.kind in {skStr, skFloat, skSum}:
    text = ctx.temp(result.shape, text)
  result.value = text
  result.narrow = text

proc patternText(ctx: var CCodegenCtx, s: Subject, p: Pattern): string =
  ## One alternative, as the constant a case label or a test names.
  if p.isErrTag:
    let dot = p.name.find('.')
    return errCodeText(errNameFor(ctx.module, ctx.moduleName, p.name[0 ..< dot],
                                  p.name[dot + 1 .. ^1]))
  if p.kind == pkLit: return ctx.genCExpr(patternLit(p))
  let raw = genPatternStr(p)
  let tag = ctx.bareTag(raw, s.hint)
  if tag != "": return tag
  let (d, home) = ctx.constDecl(raw)
  if d != nil: ctx.constText(d, home) else: raw

proc armTest(ctx: var CCodegenCtx, s: Subject, arm: MatchArm): string =
  var tests: seq[string]
  for p in arm.pattern.alternatives:
    tests.add ctx.eqText(s.shape, s.value, ctx.patternText(s, p))
  tests.join(" || ")

template withArm(ctx: var CCodegenCtx, s: Subject, arm: MatchArm, body: untyped) =
  ## `body` with the subject known to hold this arm's variant.
  if arm.pattern.namesTag: ctx.matchNarrowed[s.narrow] = arm.pattern.name
  body
  if arm.pattern.namesTag: ctx.matchNarrowed.del s.narrow

proc genChain(ctx: var CCodegenCtx, s: Subject, e: Expr, code: proc (body: Expr)) =
  ## The tests in order; a `_` arm is the last `else`.
  var opened = false
  for arm in e.arms:
    let head = if arm.isWild: "{" else: "if (" & ctx.armTest(s, arm) & ") {"
    ctx.line((if opened: "} else " else: "") & head)
    opened = true
    code(arm.body)
    if arm.isWild: break
  if opened: ctx.line("}")

proc genSwitch(ctx: var CCodegenCtx, s: Subject, e: Expr, code: proc (body: Expr)) =
  let subject = if s.shape.kind == skSum: s.value & ".kind" else: s.value
  ctx.line("switch (" & subject & ") {")
  var wild = false
  for arm in e.arms:
    if arm.isWild:
      ctx.line("default: {")
      wild = true
    else:
      var labels: seq[string]
      for p in arm.pattern.alternatives: labels.add "case " & ctx.patternText(s, p) & ":"
      ctx.line(labels.join(" ") & " {")
    ctx.withArm(s, arm): code(arm.body)
    ctx.line("}")
    if not endsLeaving(arm.body): ctx.line("break;")
  if not wild:
    # The checker proved the arms cover an enum; an error's code may be another.
    ctx.line(if isErrMatch(e) or s.shape.kind notin {skEnum, skSum}: "default: break;"
             else: "default: tk_unreachable();")
  ctx.line("}")

proc genArms(ctx: var CCodegenCtx, e: Expr, code: proc (body: Expr, kind: ScopeKind)) =
  let s = ctx.subjectOf(e)
  if s.shape.kind in {skStr, skFloat}:
    ctx.genChain(s, e, proc (body: Expr) = code(body, scBlock))
  else:
    ctx.genSwitch(s, e, proc (body: Expr) = code(body, scSwitch))

proc genCMatch*(ctx: var CCodegenCtx, e: Expr) =
  ## A `match` that is a statement.
  let c = addr ctx
  ctx.genArms(e, proc (body: Expr, kind: ScopeKind) = c[].genCScope(body, kind))

proc genCMatchValue*(ctx: var CCodegenCtx, e: Expr): string =
  ## A `match` that is a value: every arm stores into one temporary.
  let shape = ctx.shapeFor(e)
  let into = ctx.fresh()
  ctx.line(shape.c & " " & into & " = " & shape.zero & ";")
  let c = addr ctx
  ctx.genArms(e, proc (body: Expr, kind: ScopeKind) =
    c[].nested:
      let v = c[].genAs(body, shape)
      c[].line(into & " = " & v & ";"))
  into
