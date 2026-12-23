# compiler/codegen/odin/odin_match.nim
#
# `match`: arm patterns and values, payload-union matches, the statement
# form (a `switch`) and the expression form.

import std/[strutils, sequtils, sets]
import ../../[ast, resolution, ast_query, codegen_common]
from ../../ast_ops import pathOf, nodes, rootName
from ../../ownership_views import callWrites
import ./odin_util, ./odin_ctx
import ./odin_literals

proc patternValue*(ctx: OdinCodegenCtx, patStr: string): string =
  ## Comparison operand for a pattern value: enum tags need qualification (or
  ## Odin's implicit-selector `.Tag` for hoisted inline enums); literals pass.
  if patStr.len == 0: return patStr
  let owner = ctx.qualifiedTagEnum(patStr)
  if owner != "": return owner & "." & patStr
  if patStr[0] in {'A'..'Z'}: return "." & patStr
  patStr

proc armTests(ctx: OdinCodegenCtx, p: Pattern): seq[string] =
  ## What each of an arm's alternatives is compared with: an error's code, an
  ## enum's tag, or the literal.
  for a in p.alternatives:
    result.add(if not a.isErrTag: ctx.patternValue(genPatternStr(a))
               else: errCodeLit(errNameFor(ctx.module, ctx.moduleName,
                 a.name.split('.')[0], a.name.split('.', 1)[1])))

proc armValue*(ctx: var OdinCodegenCtx, e: Expr): string =
  ## A match-arm result that is a bare enum tag needs the same treatment; the
  ## assignment/return target supplies the type for `.Tag` inference.
  if e != nil and e.kind == exkVar and e.name notin ctx.definedVars and
     not ctx.res.isOwnerField(e) and e.name.len > 0 and e.name[0] in {'A'..'Z'}:
    return ctx.patternValue(e.name)
  return ctx.genOdinExpr(e)

proc armsHaveWild(e: Expr): bool =
  ## A `_` arm leaves variants unnamed, which a full switch rejects (#134).
  for arm in e.arms:
    if arm.pattern != nil and arm.pattern.kind == pkWild: return true

proc writesCapture(n: Expr, subject: string): bool =
  ## Does `n` write the subject, or one of its fields? Emptying a field of
  ## ANOTHER place (`c.name` in a match on `l`) does not, and a parameter has no
  ## address to take (A224). A place without a path may be the subject.
  if n.kind == exkAssign and not n.isDecl:
    let t = pathOf(n.target)
    return subject != "" and t != "" and
      (t == subject or t.startsWith(subject & ".") or subject.startsWith(t & "."))
  if n.kind == exkReset and n.resetPlace != nil and n.resetPlace.kind != exkVar:
    let t = pathOf(n.resetPlace)
    return subject == "" or t == "" or t.startsWith(subject & ".")

proc callsChangeIt(ctx: OdinCodegenCtx, body, subject: Expr): bool =
  ## Does a call in `body` change the subject in place (`k.turn` in a match on
  ## `k.shape`)? Not a parameter: nothing changes one, and it has no address.
  let root = rootName(subject)
  root != "" and (root == "self" or not ctx.currentParams.anyIt(it.name == root)) and
    ctx.res.callWrites(ctx.module, body, root)

proc armsResetCapture(ctx: OdinCodegenCtx, e: Expr): bool =
  ## An arm that writes its subject, or one of its fields, needs the capture to
  ## be the subject itself: by value it is a copy that Odin will not assign to
  ## and that goes stale. So does one that moves a field out, which resets it
  ## through the capture (#138). A moved-out LOCAL (`return xs`
  ## of a `var`) is reset too, but it is not the capture and needs no address;
  ## only a field of the subject does.
  let subject = pathOf(e.subject)
  for arm in e.arms:
    if arm.body == nil: continue
    for n in arm.body.nodes:
      if n.writesCapture(subject): return true
    if ctx.callsChangeIt(arm.body, e.subject): return true

# exkMatch in statement position: a real switch statement.
proc genPayloadUnionMatch(ctx: var OdinCodegenCtx, e: Expr,
                          sumName: string): string =
  ## A match over a PAYLOAD union. Odin's tagged union carries its own tag
  ## and has NO kind field, so the dispatch is `switch v in value` with the
  ## variant STRUCT types as case labels, and the payload is reached through
  ## the bound `v` (verified against the real Odin compiler before writing
  ## this — `Shape_Line` as a case, `v.length` inside it).
  ##
  ## This is why the Nim and D backends' `.kind` dispatch is not portable
  ## here: their case-object and tagged-struct both HAVE a discriminant
  ## field, and Odin's union does not.
  let ind = "  ".repeat(ctx.indent)
  let subjectStr = ctx.genOdinExpr(e.subject)
  var cases: seq[string]
  let oldIndent = ctx.indent
  # One binding name per nesting depth, and each remembers which variable it is
  # the payload of: a `match` inside an arm no longer shadows the outer `v`, and
  # a field of some OTHER sum-typed variable is not read through it.
  # In the reserved `tuckˑ` space: a parameter is printed under its own name, so
  # a binding called `v` would silently shadow a parameter called `v` (A111).
  let bindName = "tuckˑm" & $ctx.unionBinds.len
  # A field subject (`match s.value:`) is remembered by its printed text, so a
  # payload field read or MOVED inside an arm goes through the binding: Odin
  # cannot assign through `s.value.(T).items` (A110).
  let subjectName = if e.subject == nil: ""
                    elif e.subject.kind == exkVar: e.subject.name
                    elif e.subject.kind == exkField: subjectStr
                    else: ""
  ctx.unionBinds.add((subject: subjectName, bound: bindName, variant: ""))
  ctx.indent += 1
  for arm in e.arms:
    let patStr = genPatternStr(arm.pattern)
    let sumPrefix = ctx.importPrefix(sumName) & sumName & "_"
    let labels = arm.pattern.alternatives.mapIt(sumPrefix & genPatternStr(it))
    ctx.unionBinds[^1].variant = if arm.pattern.namesTag: patStr else: ""
    let armVars = ctx.definedVars     # each arm is its own scope (#143)
    let bodyStr = ctx.genOdinExpr(arm.body)
    ctx.definedVars = armVars
    let caseLabel = if patStr == "_": "case:"
                    else: "case " & labels.join(", ") & ":"
    if arm.body != nil and arm.body.kind == exkBlock:
      cases.add(ind & caseLabel & "\n" & bodyStr)
    else:
      cases.add(ind & caseLabel & " " & bodyStr & ";")
  ctx.indent = oldIndent
  discard ctx.unionBinds.pop()
  let wild = e.armsHaveWild
  let resets = ctx.armsResetCapture(e)
  ind & (if wild: "#partial switch" else: "switch") & (if resets: " &" & bindName & " in " else: " " & bindName & " in ") & subjectStr & "\n" &
    ind & "{\n" & cases.join("\n") & "\n" & ind & "}"

proc detectMatchPatterns(e: Expr, ctx: var OdinCodegenCtx): tuple[errMatch, hasWild, overEnum: bool] =
  ## Analyze match arms to detect error patterns, wildcards, and enum tags.
  var errMatch = false
  var hasWild = false
  var overEnum = false
  for arm in e.arms:
    if arm.pattern != nil and arm.pattern.kind == pkWild:
      hasWild = true
    if arm.testsError: errMatch = true
    else:
      for p in arm.pattern.alternatives:
        if enumTagOwner(ctx.module, genPatternStr(p)) != "": overEnum = true
  return (errMatch, hasWild, overEnum)

proc odinSwitchPrefix(errMatch, hasWild, overEnum: bool): string =
  ## Determine the switch statement prefix based on match characteristics.
  ## #partial is needed for enum exhaustiveness when a wildcard is present.
  if hasWild and overEnum: "#partial switch (" else: "switch ("

proc genMatchStmt*(ctx: var OdinCodegenCtx, e: Expr): string =
  ## A statement-position `match` as an Odin `switch`. A payload sum switches
  ## on the union's type instead; error-variant patterns compare against
  ## their hashed codes; `_` is Odin's bare `case:`.
  let sumName = payloadSumTypeName(ctx.module, ctx.res.typeFor(e.subject))
  if sumName != "": return ctx.genPayloadUnionMatch(e, sumName)
  let savedHint = tagOwnerHint
  tagOwnerHint = hintOf(ctx.res.typeFor(e.subject))
  defer: tagOwnerHint = savedHint
  let ind = "  ".repeat(ctx.indent)
  let subjectStr = ctx.genOdinExpr(e.subject)
  var cases: seq[string]
  let oldIndent = ctx.indent
  ctx.indent += 1
  let (errMatch, hasWild, overEnum) = detectMatchPatterns(e, ctx)
  for arm in e.arms:
    let patStr = genPatternStr(arm.pattern)
    let armVars = ctx.definedVars     # each arm is its own scope (#143)
    let bodyStr = ctx.genOdinExpr(arm.body)
    ctx.definedVars = armVars
    # Odin's catch-all is a BARE `case:` — `default` is not a keyword there,
    # so `default: break;` parsed as a variable declaration ("Missing variable
    # type or initialization"). Nothing caught it because the only error
    # match in the corpus was built on Nim alone.
    let caseLabel = if patStr == "_": "case:"
                    else: "case " & ctx.armTests(arm.pattern).join(", ") & ":"
    if arm.body != nil and arm.body.kind == exkBlock:
      cases.add(ind & caseLabel & "\n" & bodyStr)
    else:
      cases.add(ind & caseLabel & " " & bodyStr & ";")
  if errMatch and not hasWild:
    cases.add(ind & "case:  // no arm; the fn's own fallthrough answers")
  ctx.indent = oldIndent
  let sw = odinSwitchPrefix(errMatch, hasWild, overEnum)
  return ind & sw & subjectStr & ")\n" & ind & "{\n" &
         cases.join("\n") & "\n" & ind & "}"

proc genMatchExpr*(ctx: var OdinCodegenCtx, e: Expr): string =
  ## exkMatch in value position: a ternary chain, since Odin has no switch
  ## expression. The subject's text is repeated in every comparison.
  let savedHint = tagOwnerHint
  tagOwnerHint = hintOf(ctx.res.typeFor(e.subject))
  defer: tagOwnerHint = savedHint
  let subjectStr = ctx.genOdinExpr(e.subject)
  let sumName = payloadSumTypeName(ctx.module, ctx.res.typeFor(e.subject))
  var res = ""
  var closing = 0
  for i, arm in e.arms:
    let patStr = genPatternStr(arm.pattern)
    let bodyStr = ctx.armValue(arm.body)
    if patStr == "_" or i == e.arms.len - 1:
      res.add(bodyStr)
      break
    if sumName != "":
      # a payload union: its variant is tested by the sum's `_is_` proc
      let isProc = ctx.importPrefix(sumName) & sumName & "_is_"
      let tests = arm.pattern.alternatives.mapIt(
        isProc & genPatternStr(it) & "(" & subjectStr & ")")
      res.add("(" & tests.join(" || ") & " ? " & bodyStr & " : ")
      closing.inc
      continue
    let tests = ctx.armTests(arm.pattern).mapIt("(" & subjectStr & " == " & it & ")")
    res.add("(" & tests.join(" || ") & " ? " & bodyStr & " : ")
    closing.inc
  res.add(")".repeat(closing))
  return res
