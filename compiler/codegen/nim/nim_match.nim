# compiler/codegen/nim/nim_match.nim
#
# `match`: arm heads, arm analysis, one arm, the whole statement.

import std/[strutils, tables]
import ../../[ast, resolution, ast_query, codegen_common]
from ../../eval_order import isVoid
import ./nim_ctx

proc matchArmHead(pat: Pattern, patStr: string): string =
  ## The branch label for one match arm. A WILDCARD is the catch-all, which
  ## Nim spells `else`, not `of _` — `_` is Nim's ignore-identifier and
  ## illegal as a branch label, so a `_` arm emitted code that would not
  ## compile ("the special identifier '_' is ignored in declarations") after
  ## the checker had passed it. Odin and D already emit `default:` here.
  if pat != nil and pat.kind == pkWild: "else" else: "of " & patStr

proc analyzeMatchArms(e: Expr): tuple[errMatch: bool, hasWild: bool] =
  ## Detect error matches and wildcard patterns in arms.
  var errMatch = false
  var hasWild = false
  for arm in e.arms:
    if arm.pattern != nil and arm.pattern.kind == pkWild:
      hasWild = true
    if arm.testsError: errMatch = true
  (errMatch, hasWild)

proc armLabels(ctx: CodegenCtx, p: Pattern): string =
  ## An arm's labels, comma-separated; an error's name is its code.
  var labels: seq[string]
  for a in p.alternatives:
    labels.add(if not a.isErrTag: genPatternStr(a)
               else: "errCode(\"" & errNameFor(ctx.module, ctx.moduleName,
                 a.name.split('.')[0], a.name.split('.', 1)[1]) & "\")")
  labels.join(", ")

proc processMatchArm(ctx: var CodegenCtx, arm: MatchArm, subjectRecvStr: string, ind: string): string =
  ## Process one match arm, emitting its case branch with narrowing support.
  var narrowedKey = ""
  if arm.pattern.namesTag:
    narrowedKey = subjectRecvStr
    ctx.matchNarrowed[narrowedKey] = arm.pattern.name
  let armHead = matchArmHead(arm.pattern, ctx.armLabels(arm.pattern))
  let armVars = ctx.definedVars       # each arm is its own scope (#143)
  defer: ctx.definedVars = armVars
  var result: string
  if arm.body != nil and arm.body.kind == exkBlock:
    let oldIndent = ctx.indent
    ctx.indent += 1
    let bodyStr = ctx.genExpr(arm.body)
    ctx.indent = oldIndent
    result = ind & armHead & ":\n" & bodyStr
  else:
    # The indent is bumped for a BARE body too, and not only for a block.
    # An arm body is one *expression* here, but several of them emit more
    # than one LINE — a `send` is `enqueue` plus `tuckNotifySend`, and the
    # second line indents itself from `ctx.indent`. Left unbumped it landed
    # at the `of` level:
    #
    #     of 0:
    #       discard enqueue(Shard0Singleton.mailbox, ...)
    #     tuckNotifySend(Shard0Slot)      # <- falls out of the arm
    #
    # which nim answers with "expression expected, but found 'keyword of'".
    # Only the FIRST line is prefixed here; the rest carry their own indent,
    # which is why the bump is what fixes them.
    let oldIndent = ctx.indent
    ctx.indent += 1
    let bodyStr = ctx.genExpr(arm.body)
    ctx.indent = oldIndent
    result = ind & armHead & ":\n" & ind & "  " & bodyStr
  if narrowedKey != "": ctx.matchNarrowed.del(narrowedKey)
  result

proc genExprMatch*(ctx: var CodegenCtx, e: Expr): string =
  ## A `match` as a Nim case expression; a payload sum switches on `.kind`.
  ## An error match with no `_` gets an `else`, since error codes are an open
  ## set to Nim: nothing to do there, or no value to give (#398).
  if e.subject == nil: return "discard"
  let ind = "  ".repeat(ctx.indent)
  var subjectStr = ctx.genExpr(e.subject)
  let subjectRecvStr = subjectStr
  if payloadSumTypeName(ctx.module, ctx.res.typeFor(e.subject)) != "":
    subjectStr = subjectStr & ".kind"
  let (errMatch, hasWild) = analyzeMatchArms(e)
  var cases: seq[string]
  for arm in e.arms:
    cases.add(ctx.processMatchArm(arm, subjectRecvStr, ind))
  if errMatch and not hasWild:
    cases.add(ind & (if ctx.res.isVoid(e): "else: discard"
                     else: "else: tuckStop(\"TUCK MATCH: an error that no arm names\")"))
  # The `)` closes on the last arm's last line: `--debug-lines` ends a statement
  # with a line of its own, and a `)` alone on the next is no Nim.
  "(case " & subjectStr & "\n" & cases.join("\n").strip(leading = false, chars = {'\n'}) & ")"
