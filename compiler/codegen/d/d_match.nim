# compiler/codegen/d/d_match.nim
#
# `match`: patterns, the subject, arms (and whether one ends in an exit),
# the statement form (`final switch`) and the expression form.

import std/[strutils, tables]
import ../../[ast, resolution, ast_query, codegen_common]
import ./d_ctx
import ./d_literals, ./d_stmts

proc dPatternStr(ctx: var DCodegenCtx, pat: Pattern): string =
  ## One arm's pattern as a D case label. A bare tag qualifies to its enum;
  ## a literal stands as written.
  let raw = genPatternStr(pat)
  # `match r.err:` dispatches on the u32 CODE the carrier holds, so an arm
  # naming a variant of an error enum is the folded code, not the enum tag —
  # `case E.Empty:` reached dmd as "undefined identifier `E`" (the type is
  # emitted as `tuck_E`, and the subject is not of it anyway). Same treatment
  # the Odin backend already gives it; nothing caught it because the only
  # error match in the corpus was built on Nim alone.
  if pat != nil and pat.kind == pkVar and "." in pat.name:
    let dot = pat.name.find(".")
    return ctx.errCodeArg(errNameFor(ctx.module, ctx.moduleName,
                                     pat.name[0 ..< dot],
                                     pat.name[dot + 1 .. ^1]))
  let tag = ctx.qualifyEnumTag(raw)
  if tag != "": tag else: raw

proc isFloatMatch(ctx: DCodegenCtx, e: Expr): bool =
  ## Is the subject a float? D's `switch` takes integers, strings and enums
  ## only, so such a match switches on the matching arm's NUMBER (#264).
  isFloatType(ctx.module, ctx.res.typeFor(e.subject))

proc dArmLabel(ctx: var DCodegenCtx, e: Expr, i: int): string =
  ## Arm `i`'s case label: its pattern, or its number in a float match.
  if ctx.isFloatMatch(e): $i else: ctx.dPatternStr(e.arms[i].pattern)

proc dFloatArmNumber(ctx: var DCodegenCtx, e: Expr): string =
  ## The number of the first arm whose pattern equals the subject, -1 for
  ## none. A lambda, so the subject is evaluated once.
  var tests = ""
  for i, arm in e.arms:
    if arm.pattern != nil and arm.pattern.kind != pkWild:
      tests.add "v == " & ctx.dPatternStr(arm.pattern) & " ? " & $i & " : "
  "(v => " & tests & "-1)(" & ctx.genDExpr(e.subject) & ")"

proc dMatchSubject(ctx: var DCodegenCtx, e: Expr): string =
  ## A PAYLOAD sum emits as a tagged struct, so a match dispatches on the
  ## discriminant. A payload-free sum is a plain enum and matches directly.
  if ctx.isFloatMatch(e): return ctx.dFloatArmNumber(e)
  let base = ctx.genDExpr(e.subject)
  if payloadSumTypeName(ctx.module, ctx.res.typeFor(e.subject)) != "":
    base & ".kind"
  else: base

proc endsInExit(body: Expr): bool =
  ## Does an arm body's last statement leave the fn — a `return`, or an error
  ## raise (which D emits as a `return`)? A `break;` after one would be
  ## unreachable. Read off the AST: this used to be decided by scanning the
  ## emitted TEXT for a trailing `return`.
  var last = body
  while last != nil and last.kind == exkBlock and last.stmts.len > 0:
    last = last.stmts[^1]
  last != nil and last.kind in {exkReturn, exkRaise}

proc genDMatchArm(ctx: var DCodegenCtx, e: Expr, i: int, narrowKey = ""): string =
  ## `case LABEL:` plus its body, indented one level in. Every arm breaks:
  ## D switch cases fall through by default where Tuck's arms never do, so
  ## the break is the semantics, not decoration. (A body ending in `return`
  ## makes it unreachable, so it is omitted there.)
  let arm = e.arms[i]
  let label = ctx.dArmLabel(e, i)
  let isWild = arm.pattern != nil and arm.pattern.kind == pkWild
  let head = if isWild: ctx.indD & "default:\n"
             else: ctx.indD & "case " & label & ":\n"
  # A variant pattern narrows the subject's storage for the arm body:
  # `v.field` must read the MATCHED variant's union member, not whichever
  # variant happens to declare `field` first (see the Nim backend's twin fix).
  var narrowed = false
  if narrowKey != "" and not isWild and arm.pattern.kind == pkVar and
     "." notin arm.pattern.name:
    ctx.matchNarrowed[narrowKey] = arm.pattern.name
    narrowed = true
  let body = ctx.genDNested(arm.body)
  if narrowed: ctx.matchNarrowed.del(narrowKey)
  let needsBreak = not endsInExit(arm.body)
  ctx.indent += 1
  let brk = if needsBreak: ctx.indD & "break;\n" else: ""
  ctx.indent -= 1
  head & body & brk

proc hasWildArm(e: Expr): bool =
  ## Does the match have a `_` arm? That arm becomes `default:`, which D's
  ## `final switch` rejects, so such a match emits a plain `switch`.
  for arm in e.arms:
    if arm.pattern != nil and arm.pattern.kind == pkWild: return true
  false

proc isErrMatch(e: Expr): bool =
  ## `match r.err:` — the arms name variants of an error enum, and the
  ## subject is the u32 code the carrier holds, not an enum value.
  for arm in e.arms:
    if arm.pattern != nil and arm.pattern.kind == pkVar and
       "." in arm.pattern.name: return true
  false

proc genDMatchStmt*(ctx: var DCodegenCtx, e: Expr): string =
  ## `final switch` — D's own exhaustiveness check, which is exactly the
  ## guarantee Tuck's match makes, so the compiler re-verifies the arm set
  ## rather than the emitter trusting it. An arm set WITH a wildcard cannot
  ## be `final` (D rejects a default there), so those emit a plain switch.
  if e.subject == nil: return dUnsupported("decision table (T24)")
  let savedHint = tagOwnerHint
  tagOwnerHint = hintOf(ctx.res.typeFor(e.subject))
  defer: tagOwnerHint = savedHint
  # An error match dispatches on a u32, and `final switch` is enum-only in D
  # — so it is a plain switch, which then REQUIRES a default arm.
  let errM = isErrMatch(e)
  let kw = if hasWildArm(e) or errM: "switch" else: "final switch"
  let narrowKey = ctx.genDExpr(e.subject)
  result = ctx.indD & kw & " (" & ctx.dMatchSubject(e) & ") {\n"
  for i in 0 ..< e.arms.len:
    result.add(ctx.genDMatchArm(e, i, narrowKey))
  if errM and not hasWildArm(e):
    ctx.indent += 1
    result.add(ctx.indD & "default: break;  // no arm; the fn falls through\n")
    ctx.indent -= 1
  result.add(ctx.indD & "}")

proc genDMatchExpr*(ctx: var DCodegenCtx, e: Expr): string =
  ## A match in VALUE position. D has no switch-expression, so the arms go
  ## into an immediately-called lambda — which, unlike Odin's chained
  ## ternary, keeps the exhaustiveness check and reads as the same table the
  ## statement form does.
  if e.subject == nil: return dUnsupported("decision table in value position")
  let savedHint = tagOwnerHint
  tagOwnerHint = hintOf(ctx.res.typeFor(e.subject))
  defer: tagOwnerHint = savedHint
  let kw = if hasWildArm(e): "switch" else: "final switch"
  let subj = ctx.dMatchSubject(e)
  let narrowKey = ctx.genDExpr(e.subject)
  let saved = ctx.indent
  ctx.indent = 1
  var arms = ""
  for i, arm in e.arms:
    let label = ctx.dArmLabel(e, i)
    let isWild = arm.pattern != nil and arm.pattern.kind == pkWild
    let head = if isWild: ctx.indD & "default: "
               else: ctx.indD & "case " & label & ": "
    var narrowed = false
    if not isWild and arm.pattern.kind == pkVar and "." notin arm.pattern.name:
      ctx.matchNarrowed[narrowKey] = arm.pattern.name
      narrowed = true
    let armBody = ctx.genDExpr(arm.body)
    if narrowed: ctx.matchNarrowed.del(narrowKey)
    arms.add(head & "return " & armBody & ";\n")
  ctx.indent = saved
  "(() { " & kw & " (" & subj & ") {\n" & arms &
    ctx.indD & "} })()"
