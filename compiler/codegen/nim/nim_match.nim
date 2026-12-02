# compiler/codegen/nim/nim_match.nim
#
# `match`: arm heads, arm analysis, one arm, the whole statement.

import std/[strutils, tables]
import ../../[ast, resolution, ast_query, codegen_common]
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
    if arm.pattern != nil and arm.pattern.kind == pkVar and "." in arm.pattern.name:
      errMatch = true
  (errMatch, hasWild)

proc processMatchArm(ctx: var CodegenCtx, arm: MatchArm, patStr: var string,
                     subjectRecvStr: string, ind: string): string =
  ## Process one match arm, emitting its case branch with narrowing support.
  if arm.pattern != nil and arm.pattern.kind == pkVar and "." in arm.pattern.name:
    let dot = arm.pattern.name.find(".")
    patStr = "errCode(\"" & errNameFor(ctx.module, ctx.moduleName,
      arm.pattern.name[0 ..< dot], arm.pattern.name[dot+1 .. ^1]) & "\")"
  var narrowedKey = ""
  if arm.pattern != nil and arm.pattern.kind == pkVar and "." notin arm.pattern.name:
    narrowedKey = subjectRecvStr
    ctx.matchNarrowed[narrowedKey] = arm.pattern.name
  let armHead = matchArmHead(arm.pattern, patStr)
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
  ## An error match with no `_` gets an `else: discard`, since error codes
  ## are an open set.
  if e.subject == nil: return "discard"
  let ind = "  ".repeat(ctx.indent)
  var subjectStr = ctx.genExpr(e.subject)
  let subjectRecvStr = subjectStr
  if payloadSumTypeName(ctx.module, ctx.res.typeFor(e.subject)) != "":
    subjectStr = subjectStr & ".kind"
  let (errMatch, hasWild) = analyzeMatchArms(e)
  var cases: seq[string]
  for arm in e.arms:
    var patStr = genPatternStr(arm.pattern)
    cases.add(ctx.processMatchArm(arm, patStr, subjectRecvStr, ind))
  if errMatch and not hasWild:
    cases.add(ind & "else: discard")
  "(case " & subjectStr & "\n" & cases.join("\n") & ")"
