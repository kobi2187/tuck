# compiler/lowering_decisions.nim
#
# DECISION TABLES, LOWERED (ROADMAP M4.2) — a table becomes an ordinary body
# before any backend sees it.
#
#     decision route({priority: Priority, encrypted: bool}) -> int:
#       | High  true  -> 1
#       | High  false -> 2
#       | Low   _     -> 3
#
# Every column enumerable, and few enough combinations: PACKED. Each
# combination is resolved to its first matching row at compile time, the
# combinations are grouped by outcome, and the body becomes one `match` over
# the combination's index:
#
#     match ord(priority) * 2 + ord(encrypted):
#       0: return 2          # High false
#       1: return 1          # High true
#       _: return 3          # every Low
#
# Otherwise CHAINED: the rows in order, each a guard, ending in the catch-all
# row the checker insists an open-domain table has.
#
#     if n == 0: return A
#     return B
#
# WHY HERE. Each of the three emitters built the table itself — its own row
# collection, its own grouping, its own key spelling — and they had drifted:
# D packed a table of any size, where Nim and Odin fell back to a chain above
# 4096 combinations. A table built as a tree is one decision, made once; the
# emitters print a `match` and an `if`, which they already knew how to do.
# And a table the SSA builder cannot see into is a body whose reads it cannot
# record — lowered, it is a body like any other.
#
# The one thing that is genuinely per-target is the ORDINAL of an enum or bool
# (`ord`, `int()` or a ternary, a cast), which is why `exkOrdinal` exists.
import ast, ast_ops, ast_query
import resolution
import decision_table
from strutils import join

type Row = object
  ## One table row: a pattern per column and the body it answers with.
  cols: seq[Pattern]      ## one pattern per parameter
  body: Expr              ## what the row answers

proc isTable(d: Decl): bool =
  ## A `decision` declaration. Its rows are subject-less `match`es, a shape
  ## only the `decision` parser builds.
  d != nil and d.kind == dkFn and d.fnBody != nil and d.isDecision

proc rowsOf(d: Decl): seq[Row] =
  ## Each row is a subject-less `match` with one arm; its pattern is a tuple
  ## (one element per column) or, for a one-column table, a single pattern.
  for s in d.fnBody.stmts:
    if s.kind != exkMatch or s.arms.len == 0: continue
    let pat = s.arms[0].pattern
    let cols = if pat != nil and pat.kind == pkTuple: pat.elems else: @[pat]
    doAssert cols.len == d.fnParams.len,
      "lowering_decisions: a row of " & d.name & " has " & $cols.len &
      " columns for " & $d.fnParams.len & " parameters — the checker rejects that"
    result.add Row(cols: cols, body: s.arms[0].body)

# --- building nodes, typed ---------------------------------------------------
#
# Every node built here is given its type: the emitters ask the checker's
# table what a node is (an Odin ordinal of a bool is a ternary, an enum tag
# qualifies by its type), and a node built after checking has nothing there
# unless it is put there.

proc intType(sp: Span): Type =
  ## A fresh `int` type node at `sp`, for the typed nodes this pass builds.
  Type(span: sp, kind: tkNamed, name: "int")
proc boolType(sp: Span): Type =
  ## A fresh `bool` type node at `sp`.
  Type(span: sp, kind: tkNamed, name: "bool")

proc paramRef(res: Resolution, d: Decl, i: int): Expr =
  ## A typed read of the fn's `i`th parameter — the value column `i` tests.
  let p = d.fnParams[i]
  res.typed(Expr(span: d.span, kind: exkVar, name: p.name), p.typ)

proc intLit(res: Resolution, sp: Span, n: int): Expr =
  ## A typed `int` literal.
  res.typed(Expr(span: sp, kind: exkLit, litKind: lkInt, litValue: $n),
            intType(sp))

proc binary(res: Resolution, op: BinOp, l, r: Expr, t: Type): Expr =
  ## A typed binary node `l op r` of type `t`, spanned at its left operand.
  ## Its arithmetic packs the ordinals of a table's columns, whose product the
  ## packed form is limited by, so it always fits.
  result = res.typed(Expr(span: l.span, kind: exkBinary, binOp: op, left: l,
                          right: r), t)
  res.markArith(result, aaFits)

proc returnOf(body: Expr): Expr =
  ## `return body` — each row's answer is the fn's result.
  Expr(span: body.span, kind: exkReturn, returnVal: body)

proc ordinalOf(res: Resolution, d: Decl, i: int): Expr =
  ## Where parameter `i`'s value stands in its type's value list.
  res.typed(Expr(span: d.span, kind: exkOrdinal, ordinalOf: res.paramRef(d, i)),
            intType(d.span))

# --- packed ------------------------------------------------------------------

proc packedKey(res: Resolution, d: Decl, domains: seq[seq[string]],
               comboCount: int): Expr =
  ## `ord(p0) * stride0 + ... + ord(pN)`: mixed radix, the LAST column least
  ## significant — the same order `comboValues` decodes in, which is what
  ## makes key `k` mean combination `k`.
  var stride = comboCount
  for c in 0 ..< domains.len:
    stride = stride div domains[c].len
    var term = res.ordinalOf(d, c)
    if stride > 1:
      term = res.binary(boMul, term, res.intLit(d.span, stride), intType(d.span))
    result = if result == nil: term
             else: res.binary(boAdd, result, term, intType(d.span))

proc keyPattern(sp: Span, keys: seq[int]): Pattern =
  ## `0` for one key, `0, 4, 5` for several — an or-pattern of int literals.
  for k in keys:
    let lit = Pattern(span: sp, kind: pkLit, litKind: lkInt, litValue: $k)
    result = if result == nil: lit
             else: Pattern(span: sp, kind: pkOr, left: result, right: lit)

proc rowStrings(r: Row): seq[string] =
  ## A row's patterns as text, the form `rowMatches` compares against a
  ## combination's values.
  for p in r.cols: result.add genPatternStr(p)

type Group = object
  ## The combinations that share one outcome — they become one match arm.
  text: string            ## the outcome's key — what groups combos
  row: int                ## the first row answering it; its body is used
  keys: seq[int]

proc plainOutcome(e: Expr): string =
  ## The text two rows' answers are compared by, or "" when the answer is not
  ## a PLAIN value: a literal, a name, `Type.Variant`, `mod::name`.
  ##
  ## Only those can be compared as text. The table used to compare
  ## `toString`, which is a printer for messages and prints every `match` as
  ## "match" — so two rows answering with DIFFERENT matches merged into one
  ## arm, and the table returned one row's value for both (known_bugs). An
  ## answer that is not plain keys on its own row instead: combinations
  ## reaching the same row still share an arm, only the merging of distinct
  ## rows with equal text is given up, and that was an optimisation.
  if e == nil: return ""
  case e.kind
  of exkLit: "lit:" & $e.litKind & ":" & e.litValue
  of exkVar: "var:" & e.name
  of exkQualified: "mod:" & e.modulePath.join("::") & "::" & e.qualName
  of exkField:
    if e.dotArg != nil: return ""      # `.fn {args}`: a call, not a value
    let recv = plainOutcome(e.receiver)
    if recv.len == 0: "" else: recv & "." & e.fieldName
  else:
    # NOT a gap: a classifier, not a walk. Every other kind is "not plain",
    # which is the safe answer — it costs an arm, never a wrong value.
    ""

proc groupByOutcome(rows: seq[Row], domains: seq[seq[string]],
                    comboCount: int): seq[Group] =
  ## Every combination resolved to its FIRST matching row (the table's own
  ## rule, applied ahead of time), then grouped by what that row answers, so
  ## two rows answering `2` share one arm. In order of first appearance.
  var pats: seq[seq[string]]
  for r in rows: pats.add rowStrings(r)
  for combo in 0 ..< comboCount:
    let vals = comboValues(domains, combo)
    var hit = -1
    for i in 0 ..< rows.len:
      if rowMatches(pats[i], vals):
        hit = i
        break
    doAssert hit >= 0, "lowering_decisions: no row answers combination " &
      $combo & " — the checker proves an enumerable table complete"
    var text = plainOutcome(rows[hit].body)
    if text.len == 0: text = "\0row:" & $hit
    var found = false
    for g in result.mitems:
      if g.text == text:
        g.keys.add combo
        found = true
        break
    if not found: result.add Group(text: text, row: hit, keys: @[combo])

proc lowerPacked(res: Resolution, d: Decl, rows: seq[Row],
                 domains: seq[seq[string]], comboCount: int): seq[Expr] =
  ## The PACKED form: one `match` over the mixed-radix key, one arm per
  ## outcome group, the last a catch-all so the match is total. A table with a
  ## single outcome is just that `return`.
  let groups = groupByOutcome(rows, domains, comboCount)
  # ONE OUTCOME for every combination: nothing to dispatch on.
  if groups.len == 1: return @[returnOf(rows[groups[0].row].body)]
  var arms: seq[MatchArm]
  for gi, g in groups:
    # The last group is the catch-all, so the match is total over an int.
    let pat = if gi == groups.high: Pattern(span: d.span, kind: pkWild)
              else: keyPattern(d.span, g.keys)
    arms.add MatchArm(pattern: pat, body: returnOf(rows[g.row].body),
                      span: d.span)
  @[Expr(span: d.span, kind: exkMatch,
         subject: res.packedKey(d, domains, comboCount), arms: arms)]

# --- chained -----------------------------------------------------------------

proc columnValue(res: Resolution, d: Decl, i: int, p: Pattern): Expr =
  ## The value a column's pattern names, typed as the column: an enum tag,
  ## an error name, or a literal.
  let t = d.fnParams[i].typ
  case p.kind
  of pkVar: res.typed(Expr(span: p.span, kind: exkVar, name: p.name), t)
  of pkLit:
    let lit = patternLit(p)
    if lit.kind == exkUnary: lit.operand = res.typed(lit.operand, t)
    res.typed(lit, t)
  of pkWild, pkBind, pkRecord, pkTuple, pkOr, pkTypeTest:
    raiseAssert "lowering_decisions: a " & $p.kind & " column in " & d.name &
      " — a row's columns are values or `_`"

proc columnTest(res: Resolution, m: Module, d: Decl, i: int, p: Pattern): Expr =
  ## Column `i` holds what `p` names. A sum that carries data is compared by
  ## its ORDINAL: the row names a variant, which is not a whole value of it.
  if payloadSumTypeName(m, d.fnParams[i].typ) == "":
    return res.binary(boEq, res.paramRef(d, i), res.columnValue(d, i, p),
                      boolType(d.span))
  let at = enumDomain(m, d.fnParams[i].typ).find(genPatternStr(p))
  doAssert at >= 0, "lowering_decisions: a row of " & d.name & " names " &
    genPatternStr(p) & ", not a variant of its column — the checker rejects that"
  res.binary(boEq, res.ordinalOf(d, i), res.intLit(p.span, at), boolType(d.span))

proc rowCondition(res: Resolution, m: Module, d: Decl, r: Row): Expr =
  ## `a == X and b == Y` over the columns that are not `_`; nil when every
  ## column is — the catch-all row.
  for i, p in r.cols:
    if p == nil or p.kind == pkWild: continue
    let test = res.columnTest(m, d, i, p)
    result = if result == nil: test
             else: res.binary(boAnd, result, test, boolType(d.span))

proc lowerChained(res: Resolution, m: Module, d: Decl, rows: seq[Row]): seq[Expr] =
  ## The CHAINED form: each row an `if cond: return body`, in order, ending at
  ## the catch-all row, which becomes the unconditional final `return`.
  for r in rows:
    let cond = res.rowCondition(m, d, r)
    if cond == nil:
      # The catch-all. Rows after it are unreachable, which the checker
      # rejects, so it is also the last.
      result.add returnOf(r.body)
      return
    result.add Expr(span: r.body.span, kind: exkIf, cond: cond,
                    thenBranch: Expr(span: r.body.span, kind: exkBlock,
                                     stmts: @[returnOf(r.body)]))
  # A table that does not pack is one the checker could not enumerate, and
  # for exactly those it demands a catch-all last row (checkPairwise).
  raiseAssert "lowering_decisions: " & d.name & " ends without a catch-all " &
    "row, which the checker requires of a table it cannot enumerate"

# --- the pass ----------------------------------------------------------------

proc lowerTable(res: Resolution, m: Module, d: Decl) =
  ## Replaces a decision table's rows with its ordinary body: packed when
  ## every column is enumerable and the combinations fit `MaxPackedCombos`,
  ## chained otherwise.
  let rows = rowsOf(d)
  doAssert rows.len > 0, "lowering_decisions: " & d.name & " has no rows"
  let (domains, allEnum, comboCount) = columnDomains(m, d)
  let stmts =
    if allEnum and comboCount > 0 and comboCount <= MaxPackedCombos:
      res.lowerPacked(d, rows, domains, comboCount)
    else:
      res.lowerChained(m, d, rows)
  d.fnBody = Expr(span: d.fnBody.span, kind: exkBlock, stmts: stmts)

proc lowerDecisionTables*(res: Resolution, m: Module) =
  ## Every decision table in the module, top level and member alike.
  for d in m.allFns():
    if d.isTable: lowerTable(res, m, d)
