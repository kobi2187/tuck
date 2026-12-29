# compiler/handle_match.nim
#
# `match h:` ON A RESOURCE HANDLE: is the object it names still open?
#
#   match h:                    if <h's row is open>: A
#     Open: A            ->     else: B
#     Closed: B
#
# A handle is a plain value, copied and kept anywhere, so whoever holds one may
# have to ask. The kind's table answers (`exkHandleOpen`), and nothing else about
# the object does: a kind's own states are its type's, matched on a field.
#
# Replaced before the arms are typed, as a match on a `T?` is (wrapper_match), so
# the walk that follows handles sees one test and narrows by it (resource_leaks).
# `h is Open` is such a match already (variant_is).
import std/[sets, tables]
import ast, ast_query, diagnostics, resolution
from typecheck_util import fail, typeName

type HandleCase = enum hcOpen = "Open", hcClosed = "Closed"

proc handleKindOf*(t: Type): string =
  ## The resource kind whose handle `t` is, or "".
  if t == nil or t.kind != tkNamed or t.name notin semLayer.handleTypes: return ""
  for d in semLayer.slabNames.values:
    if d.slabKind != "" and resourceHandleName(d.slabKind) == t.name:
      return d.slabKind

proc caseNamed(p: Pattern, t: Type): HandleCase =
  if p.kind == pkVar:
    for c in HandleCase:
      if p.name == $c: return c
  fail(dcRsHandleArm, "an arm of a match on a " & typeName(t) & " is `Open`, " &
       "`Closed` or `_`: whether what it names is still open. A state of the " &
       "object itself is matched on its field, `match h.<field>:`", p.span)

proc armsOf(e: Expr, t: Type): array[HandleCase, int] =
  ## Which arm takes each case, both of them covered.
  for c in HandleCase: result[c] = -1
  var caught = false
  for i, arm in e.arms:
    if caught or result[hcOpen] >= 0 and result[hcClosed] >= 0:
      fail(dcRsHandleArm, "this arm can never run: the arms before it take both " &
           "`Open` and `Closed`", arm.pattern.span)
    caught = arm.pattern.kind == pkWild
    if caught:
      for c in HandleCase:
        if result[c] < 0: result[c] = i
      continue
    for p in arm.pattern.alternatives:
      let c = caseNamed(p, t)
      if result[c] >= 0:
        fail(dcRsHandleArm, "`" & $c & "` is matched twice", p.span)
      result[c] = i
  for c in HandleCase:
    if result[c] < 0:
      fail(dcRsHandleArm, "this match does not say what to do when the handle is `" &
           $c & "`. Fix: add a `" & $c & ":` arm, or `_:`", e.span)
  if result[hcOpen] == result[hcClosed]:
    fail(dcRsHandleArm, "one arm takes both cases, so this match tests nothing. " &
         "Fix: write an `Open:` and a `Closed:` arm", e.span)

proc handleTest*(e: Expr, t: Type, kind: string): Expr =
  ## The match `e` on a handle of `kind`, as the `if` it stands for.
  let arms = armsOf(e, t)
  Expr(span: e.span, id: e.id, kind: exkIf, isMatch: true,
       cond: Expr(span: e.subject.span, kind: exkHandleOpen,
                  openHandle: e.subject, openKind: kind),
       thenBranch: e.arms[arms[hcOpen]].body,
       elseBranch: e.arms[arms[hcClosed]].body)
