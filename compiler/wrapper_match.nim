# compiler/wrapper_match.nim
#
# `match r:` ON A `T?`, `T!` OR `T?!` (ruled 2026-12-24).
#
# The three are one sum with up to three cases, `ok | none | err`: a `T?` has no
# `err` and a `T!` no `none`. So a match on one names its cases, like a match on
# any sum:
#
#   match r:                     if r.ok: r.value
#     ok: r.value         ->     elif r.<none>: 0
#     none: 0                    else: 1
#     err: 1
#
# The checker replaces the match by those tests before it types the arms, so
# `.value` in `ok:`, the walks that follow a test (leases, taken elements,
# frames) and the three backends each have one spelling to know, not two.
import std/[sets, strutils]
import ast, ast_query, diagnostics
from typecheck_util import fail, isWrapper, typeName
from typecheck_flow import guardKey

type
  WrapperCases* = object
    ## The arms of one such match.
    armOf: array[StatusCase, int]   ## which arm takes a case; -1: none does
    named*: set[StatusCase]         ## those an arm names, not taken by `_`

proc casesOf*(t: Type): set[StatusCase] =
  ## What a value of the wrapper `t` can be.
  case t.base.name
  of "?": {scOk, scNone}
  of "!": {scOk, scErr}
  else: {scOk, scNone, scErr}

proc first(cases: set[StatusCase]): StatusCase =
  for c in cases: return c

proc namesOf(cases: set[StatusCase]): string =
  var names: seq[string]
  for c in cases: names.add "`" & $c & "`"
  names.join(", ")

proc isNoneArm*(p: Pattern): bool =
  ## Does the arm name `none`, which only an optional can be?
  for alt in p.alternatives:
    if alt.kind == pkVar and alt.name == "none": return true

proc caseNamed(p: Pattern, t: Type): StatusCase =
  if p.kind == pkVar:
    for c in casesOf(t):
      if p.name == $c: return c
  let hint = if scErr in casesOf(t): " Which error it is, `match r.err:` asks." else: ""
  fail(dcTyWrapperArm, "an arm of a match on " & typeName(t) & " names one of its " &
       "cases, " & namesOf(casesOf(t)) & ", or is `_`; the value is read as " &
       "`.value` inside `ok:`." & hint, p.span)

proc failIfUncovered(e: Expr, t: Type, cases: WrapperCases) =
  var missing: set[StatusCase]
  for c in casesOf(t):
    if cases.armOf[c] < 0: missing.incl c
  if missing != {}:
    fail("Type Error: match is not exhaustive — missing " & namesOf(missing) &
         " (cover all cases or add a catch-all `_`)", e.span)

proc takeRest(cases: var WrapperCases, t: Type, i: int) =
  ## Arm `i` is `_`: it takes every case no arm before it names.
  for c in casesOf(t):
    if cases.armOf[c] < 0: cases.armOf[c] = i

proc takeNamed(cases: var WrapperCases, t: Type, p: Pattern, i: int) =
  ## Arm `i` takes the cases its pattern names.
  for alt in p.alternatives:
    let c = caseNamed(alt, t)
    if c in cases.named:
      fail("Type Error: `" & $c & "` is matched twice — the second arm can " &
           "never run", alt.span)
    cases.named.incl c
    cases.armOf[c] = i

proc wrapperCases*(e: Expr, t: Type): WrapperCases =
  ## Which arm of the match `e` takes each case of `t`, all of them covered.
  for c in StatusCase: result.armOf[c] = -1
  var caught = false
  for i, arm in e.arms:
    if caught:
      fail("Type Error: this arm can never run — an arm before it catches " &
           "every value", arm.pattern.span)
    caught = arm.pattern.kind == pkWild
    if caught: result.takeRest(t, i) else: result.takeNamed(t, arm.pattern, i)
  failIfUncovered(e, t, result)

proc placeAgain(e: Expr, sp: Span): Expr =
  ## The place `e`, a path of names, written once more.
  if e.kind == exkVar: Expr(span: sp, kind: exkVar, name: e.name)
  else: Expr(span: sp, kind: exkField, receiver: placeAgain(e.receiver, sp),
             fieldName: e.fieldName)

proc aloneIn(cases: WrapperCases, left: set[StatusCase]): set[StatusCase] =
  ## The cases of `left` whose arm takes no other case of it.
  for c in left:
    var sharers = 0
    for other in left:
      if cases.armOf[other] == cases.armOf[c]: inc sharers
    if sharers == 1: result.incl c

proc testsOf*(e: Expr, t: Type, cases: WrapperCases): Expr =
  ## The match `e` as `if`s: one test for each arm but the last.
  if guardKey(e.subject) == "":
    fail(dcTyWrapperArm, "a match on " & typeName(t) & " reads a name or a field " &
         "of one, so its `ok:` arm can read `.value`. Fix: `let r = ...` first, " &
         "then `match r:`", e.subject.span)
  let all = casesOf(t)
  let alone = cases.aloneIn(all)
  if alone == {}:                            # three cases in two arms leave one alone
    fail(dcTyWrapperArm, "one arm takes every case of " & typeName(t) &
         ", so this match tests nothing. Fix: name the cases, " & namesOf(all), e.span)
  # The arm that shares, or else the last case's, needs no test of its own.
  var tested: seq[StatusCase]
  for c in alone: tested.add c
  let rest = if all - alone != {}: cases.armOf[(all - alone).first]
             else: cases.armOf[tested.pop]
  result = e.arms[rest].body
  for i in countdown(tested.high, 0):
    let arm = e.arms[cases.armOf[tested[i]]]
    let sp = arm.pattern.span
    result = Expr(span: if i == 0: e.span else: sp, kind: exkIf, isMatch: true,
                  cond: Expr(span: sp, kind: exkField, fieldName: fieldOf(tested[i]),
                             receiver: placeAgain(e.subject, sp)),
                  thenBranch: arm.body, elseBranch: result)
