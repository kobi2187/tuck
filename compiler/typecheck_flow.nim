# compiler/typecheck_flow.nim
#
# Analyses that answer a question ABOUT a program without synthesizing types.
# Pure with respect to synthesis — nothing here calls back into the synth core,
# so it sits below it in the checker DAG. Operates on a TypeChecker from
# typecheck_state.
#
# THREE UNRELATED GROUPS live here, and the file name only names the third.
# They share a home because they share the "pure pre-pass" property, not a
# subject:
#
#   1. TRANSITIONS (spec 4.4b) — which variants a tracked var can hold, and
#      the merge that unions those sets at a branch.
#   2. CALLEE SCANNING — which fields a fn reads off a param, and which a
#      mutator provably assigns. Feeds the <uninit> rule.
#   3. CONTROL FLOW — does this statement always exit, and does it narrow the
#      rest of its block.
#
# Grep `GROUP` to jump between them.
#
# Splitting them into three files was considered and rejected: two of the
# three would be under 40 lines, and the cluster's own history shows that
# extracting by helper-kind rather than by feature is what produced its
# shallowest modules. Marked instead.
import ast, ast_ops, tables, sets, strutils
import resolution
import typecheck_util
import typecheck_state
from ast_query import implicitTailValue



# --- GROUP 1: spec 4.4b static transition checking -------------------------
# A sum type with a `transitions:` block is TRACKED: every var of it carries
# the set of variants it could statically be in (Type@Variant in
# diagnostics). A reassignment that changes variant is checked against the
# table at compile time; branch/loop merges union the sets; anything
# unprovable is an error — never a silent runtime fallback.

proc transType*(tc: TypeChecker, t: Type): string =
  ## the declared name of a transitions-carrying sum type, or ""
  if t == nil or t.kind != tkNamed or not tc.typeDecls.hasKey(t.name): return ""
  let body = tc.typeDecls[t.name]
  if body.kind == tkSum and body.transitions.len > 0: return t.name
  ""

## PRECONDITION for allVariants and hasEdge: `typeName` names a declared type.
## Both index tc.typeDecls directly and raise KeyError if it does not.
##
## Every caller establishes this first, in one of two ways. Most pass a
## transType result, which returns "" for anything undeclared and is checked
## against "" before use. The exception is checkDecisionTable
## (typecheck.nim:708), which computes a match's coverage domain over ANY sum
## type, not just a transitions-carrying one — so it does its own hasKey ahead
## of the call. Guarding in here instead would be dead code today; keep the
## precondition, and if a third kind of caller appears, give it a total
## variant rather than making these two lie about their domain.

proc allVariants*(tc: TypeChecker, typeName: string): seq[string] =
  ## Every variant of the sum `typeName`, in declaration order — the answer
  ## when nothing narrows a value. Requires `typeName` to be declared (see the
  ## PRECONDITION note above).
  for v in tc.typeDecls[typeName].variants: result.add(v.name)

proc hasEdge(tc: TypeChecker, typeName, frm, to: string): bool =
  ## Does the transitions table of `typeName` allow `frm -> to`? Same
  ## precondition as `allVariants`.
  for tr in tc.typeDecls[typeName].transitions:
    if tr.`from` == frm and tr.to == to: return true
  false

proc checkTransSet*(tc: var TypeChecker, typeName: string,
                   cur, next: seq[string], sp: Span) =
  ## Checks an assignment moving a value from the variant set `cur` to `next`:
  ## every target must be reachable from EVERY current variant, since the
  ## checker cannot tell which one the value holds. Re-assigning the same
  ## variant (a payload refresh) is always legal.
  # legal iff every target is reachable from EVERY member of the current set
  if tc.quietTransitions > 0: return   # a defer body where written (A204)
  for to in next:
    for frm in cur:
      if frm == to: continue  # same-variant reassignment: payload refresh
      if not tc.hasEdge(typeName, frm, to):
        fail("Transition Error: " & typeName & " cannot go " & frm & " -> " &
             to & " (value is " & typeName & "@{" & cur.join("|") &
             "}; that edge is not in the transitions table)", sp)

# Which variant set an RHS provides. Traceability is syntactic:
# constructions give a singleton, var copies give the var's set, a fn whose
# every return is a traceable construction gives their union — anything
# else is the full set (all variants possible).
proc fnReturnVariants*(tc: TypeChecker, fnName, typeName: string): seq[string]

proc variantsFromField(tc: TypeChecker, typeName: string, e: Expr): seq[string] =
  ## Extracts variants from a bare Type.Variant field access.
  ## A bare `Type.Variant` (a payload-free construction) is exactly that one
  ## variant; empty for anything else.
  # bare Type.Variant (incl. [unsafe])
  if e.receiver != nil and e.receiver.kind == exkVar and
     e.receiver.name == typeName:
    return @[e.fieldName]
  @[]

proc variantsFromCall(tc: TypeChecker, typeName: string, e: Expr): seq[string] =
  ## Extracts variants from a call expression.
  ## `{payload} Type.Variant` is that variant; a call to a fn of this module
  ## is the union of its traceable returns. Empty when neither applies.
  # {payload} Type.Variant
  if e.callee != nil and e.callee.kind == exkField and
     e.callee.receiver != nil and e.callee.receiver.kind == exkVar and
     e.callee.receiver.name == typeName:
    return @[e.callee.fieldName]
  # {args} someFn — trace the callee's return sites
  if e.callee != nil and e.callee.kind == exkVar:
    return tc.fnReturnVariants(e.callee.name, typeName)
  @[]

proc placePath*(e: Expr): string =
  ## A name, or a field path of names (`w.c`, `r.value.c`), as text; "" for
  ## anything read afresh each time: a call, an index, or a field reached
  ## through a slab reference, whose cell others can write.
  if e == nil: return ""
  if e.kind == exkVar: return e.name
  if e.kind != exkField or semLayer.slabDerefOf(e) != nil: return ""
  let root = placePath(e.receiver)
  if root == "": "" else: root & "." & e.fieldName

proc stateKey*(tc: TypeChecker, e: Expr): string =
  ## What `varVariants` files the place `e` under: its path, an owner's field
  ## always as `self.f`, so that the bare `f` is the same place. "" for a value
  ## that is not a place: a bare name nothing binds is a CALL, new each time.
  result = placePath(e)
  let root = result.split('.', 1)[0]
  if root == "" or not tc.lookup(root).found: return ""
  if tc.resolvesToOwnerField(root): result = "self." & result

proc exprVariants*(tc: TypeChecker, typeName: string, e: Expr): seq[string] =
  ## The variants a value of sum `typeName` can hold after evaluating `e`:
  ## narrowed for constructions, traced fn calls and tracked vars, else every
  ## variant (the conservative answer).
  if e == nil: return tc.allVariants(typeName)
  case e.kind
  of exkField:
    let vs = tc.variantsFromField(typeName, e)
    if vs.len > 0: return vs
  of exkCall:
    let vs = tc.variantsFromCall(typeName, e)
    if vs.len > 0: return vs
  else: discard
  let key = tc.stateKey(e)
  if key != "" and tc.varVariants.hasKey(key): return tc.varVariants[key]
  # NOT a gap: this is a classifier, not a walk. Every kind it does not name —
  # and every shape within the three it does — falls here to "could be any
  # variant", which is the conservative answer. Narrowing it would need
  # evidence; widening the case would not change what this returns.
  tc.allVariants(typeName)

proc scanReturns(tc: TypeChecker, typeName: string, e: Expr,
                 acc: var seq[string], exact: var bool) =
  ## Every `return` reachable from `e`, and which variant it yields.
  ##
  ## Walks EVERY child via ast.children. It used to list six kinds and
  ## `else: discard`, so a return nested anywhere else went uncounted — and an
  ## uncounted return makes the variant set look narrower than it is, which is
  ## the unsafe direction for a transition check.
  ##
  ## Recursing into more places than the old list only ever finds MORE
  ## returns; a `return` is a statement and cannot appear where the old walk
  ## deliberately did not look (an `if` condition, say), so the extra reach
  ## costs nothing and closes the gap.
  if e == nil or not exact: return
  if e.kind == exkReturn:
    if e.returnVal == nil:
      exact = false
      return
    let vs = tc.exprVariants(typeName, e.returnVal)
    # only constructions count as traceable inside a body scan (var sets
    # are flow-dependent and this is a syntactic pre-pass)
    if vs.len == 1:
      for v in vs:
        if v notin acc: acc.add(v)
    else:
      exact = false
    return
  for c in e.children: tc.scanReturns(typeName, c, acc, exact)


# --- GROUP 2: callee scanning, for the <uninit> rule -----------------------
# A partly-built record may cross a call boundary, but only if the callee does
# not READ one of its holes — and a `..fn` mutator fills exactly the fields it
# provably assigns. Both questions are answered by a syntactic pre-pass over
# the callee's body, so both live here.
#
# The two scans have OPPOSITE soundness directions. Missing a read fails open
# (a bad call slips through); missing a write fails closed (a filled hole is
# still reported). Each proc says which way it errs.

proc collectFieldReads(param: string, e: Expr, acc: var HashSet[string]) =
  ## Every `param.field` read in this subtree.
  ##
  ## A syntactic pre-pass over a callee's body, same shape as fnReturnVariants
  ## below. Writes are not distinguished because a parameter cannot be written
  ## through at all (TK-TY15), so every occurrence is a read.
  ##
  ## Walks EVERY child via ast.children rather than the handful of kinds
  ## scanReturns visits: a read can appear anywhere an expression can, and a
  ## missed one fails OPEN — the caller would be told its hole is unused when
  ## the callee does read it.
  if e == nil: return
  if e.kind == exkField and e.receiver != nil and
     e.receiver.kind == exkVar and e.receiver.name == param:
    acc.incl(e.fieldName)
  for c in e.children: collectFieldReads(param, c, acc)

proc namesVar(e: Expr, name: string): bool =
  ## Is `e` a bare read of the variable `name`?
  e != nil and e.kind == exkVar and e.name == name

proc assignedField(target: Expr, name: string, acc: var HashSet[string]) =
  ## `name.f = v` — f is given a value.
  if target != nil and target.kind == exkField and
     namesVar(target.receiver, name):
    acc.incl(target.fieldName)

proc constructedFields(e: Expr, name: string, acc: var HashSet[string]) =
  ## `var name = {a: 1, b: 2} T` — a construction supplies exactly what it
  ## lists, so binding one to the returned local fills those fields.
  if not (e.isDecl and namesVar(e.target, name)): return
  let v = e.assignVal
  if v == nil or v.kind != exkCall or v.args.len != 1: return
  if v.args[0] == nil or v.args[0].kind != exkStruct: return
  for f in v.args[0].fields: acc.incl(f.name)

proc chainSetFields(e: Expr, name: string, acc: var HashSet[string]) =
  ## `name ..f {v}` — every step that names a field sets it. A step naming a
  ## FN is a nested mutator; not followed, so it credits nothing (the safe
  ## direction, see collectFieldWrites).
  if not namesVar(e.base, name): return
  for s in e.steps:
    if s.target != nil and s.target.kind == exkVar: acc.incl(s.target.name)

proc collectFieldWrites(target: string, e: Expr, acc: var HashSet[string]) =
  ## Every field `target` is given a value in this subtree — `t.f = v`,
  ## `t ..f {v}`, and the fields of a construction bound to it.
  ##
  ## The mirror of collectFieldReads, and its soundness runs the OTHER WAY.
  ## A missed read fails open (a bad call slips through); a missed write fails
  ## CLOSED — a hole the mutator did fill is still reported, which is a false
  ## error on working code. So this only ever credits what it can prove, and
  ## anything it cannot see leaves the hole marked. Visible and fixable
  ## (set the field at the call site) rather than silently wrong.
  if e == nil: return
  case e.kind
  of exkAssign:
    assignedField(e.target, target, acc)       # t.f = v
    constructedFields(e, target, acc)          # var t = {a: 1} T
  of exkChain:
    chainSetFields(e, target, acc)             # t ..f {v}
  else: discard
  for c in e.children: collectFieldWrites(target, c, acc)

proc mutatorFillsFields*(tc: TypeChecker, fnName: string): HashSet[string] =
  ## The fields a `..fn` mutator provably gives a value to.
  ##
  ## A mutator is `fn f({self: T}) -> T`: it copies self, sets fields, returns
  ## the copy. Scanning what it writes to the RETURNED name is what lets
  ## `c ..configure` fill holes without clearing ones it never touched.
  ##
  ## Empty for anything unscannable — an imported or pending fn, or a body
  ## whose returned value is not a plain local. See collectFieldWrites for why
  ## erring empty is the safe direction here.
  # The TOP-LEVEL fn of this name: the call being analysed named it directly,
  # so an object member that happens to share the name is a different fn and
  # scanning ITS body answered about code this call never reaches.
  let d = tc.topLevelDeclOfFn(fnName)
  if d == nil or d.kind != dkFn or d.fnBody == nil: return
  # Which local is returned? Only a bare `return name` is traceable.
  var returned = ""
  for s in d.fnBody.children:
    if s != nil and s.kind == exkReturn and s.returnVal != nil and
       s.returnVal.kind == exkVar:
      returned = s.returnVal.name
  if returned == "": return
  collectFieldWrites(returned, d.fnBody, result)

proc collectCopyReads(name: string, e: Expr, acc: var HashSet[string]) =
  ## Every `name.field` read in this subtree, except as the place an
  ## assignment writes (`name.f = v` gives f a value; it reads nothing). For a
  ## local COPY of a parameter, which, unlike the parameter, may be written.
  if e == nil: return
  if e.kind == exkAssign and e.target != nil and e.target.kind == exkField and
     namesVar(e.target.receiver, name):
    collectCopyReads(name, e.assignVal, acc)
    return
  if e.kind == exkField and namesVar(e.receiver, name):
    acc.incl(e.fieldName)
  for c in e.children: collectCopyReads(name, c, acc)

proc copiesOf(param: string, body: Expr): seq[string] =
  ## The locals bound to a bare copy of `param` (`var q = p`), and of those.
  result = @[param]
  var grew = true
  while grew:
    grew = false
    for n in body.nodes:
      if n.kind == exkAssign and n.isDecl and n.target != nil and
         n.target.kind == exkVar and n.assignVal != nil and
         n.assignVal.kind == exkVar and n.assignVal.name in result and
         n.target.name notin result:
        result.add n.target.name
        grew = true

iterator handedOn(body: Expr, names: seq[string]): (string, string) =
  ## Each `(callee, field)` where one of `names` is passed whole as a payload
  ## field of a direct call: `{p: p} readB` gives `("readB", "p")`.
  for c in body.nodes:
    if c.kind != exkCall or c.callee == nil or c.callee.kind != exkVar or
       c.args.len != 1 or c.args[0] == nil or c.args[0].kind != exkStruct:
      continue
    for f in c.args[0].fields:
      if f.value != nil and f.value.kind == exkVar and f.value.name in names:
        yield (c.callee.name, f.name)

proc paramReads(tc: TypeChecker, fnName, param: string,
                seen: var HashSet[string], acc: var HashSet[string]) =
  ## The fields `fnName` reads off `param`: directly, through a local copy of
  ## it, or by handing it whole to another fn that reads them (audit T10 —
  ## `readViaTwo` passing `p` to `readB` read `p.b`, and was answered empty).
  let key = fnName & "/" & param
  if key in seen: return
  seen.incl key
  let d = tc.topLevelDeclOfFn(fnName)
  if d == nil or d.kind != dkFn or d.fnBody == nil: return
  let names = copiesOf(param, d.fnBody)
  for n in names:
    if n == param: collectFieldReads(n, d.fnBody, acc)
    else: collectCopyReads(n, d.fnBody, acc)
  for (callee, field) in handedOn(d.fnBody, names):
    tc.paramReads(callee, field, seen, acc)

proc uninitFieldsRead*(tc: TypeChecker, fnName, param: string,
                       holes: HashSet[string]): seq[string] =
  ## Which of `holes` the named fn actually reads off `param`.
  ##
  ## Empty means the callee never touches them, so passing a partly-built
  ## record is fine. An unknown callee (imported, pending, a fn slot) has no
  ## body to scan and answers empty too — permissive, matching how the rest of
  ## the checker degrades when it cannot see something.
  var reads, seen: HashSet[string]
  tc.paramReads(fnName, param, seen, reads)
  for h in holes:
    if h in reads: result.add(h)

proc returnedName(body: Expr): string =
  ## The local a body returns, when EVERY `return`, at any depth, names the
  ## same bare local; "" otherwise.
  for s in body.nodes:
    if s != nil and s.kind == exkReturn and s.returnVal != nil:
      if s.returnVal.kind != exkVar: return ""
      if result != "" and result != s.returnVal.name: return ""
      result = s.returnVal.name

proc builtByConstruction(body: Expr, name, typeName: string): bool =
  ## Is `name` bound to a `{...} T` construction of the type `typeName`
  ## somewhere in `body`? A call of a FN with a payload (`{n: 6} graph`) is
  ## not one: its result is whatever that fn returns, complete.
  if typeName == "": return false
  for n in body.nodes:
    if n.kind == exkAssign and n.isDecl and namesVar(n.target, name) and
       n.assignVal != nil and n.assignVal.kind == exkCall and
       n.assignVal.callee != nil and n.assignVal.callee.kind == exkVar and
       n.assignVal.callee.name == typeName and
       n.assignVal.args.len == 1 and n.assignVal.args[0] != nil and
       n.assignVal.args[0].kind == exkStruct:
      return true

proc paramReturned(d: Decl, r: string): string =
  ## The parameter whose copy the returned local `r` is, or "".
  for p in d.fnParams:
    if r in copiesOf(p.name, d.fnBody): return p.name
  ""

proc returnTypeName(d: Decl): string =
  ## The named type a fn declares it returns, or "".
  if d.fnReturnType != nil and d.fnReturnType.kind == tkNamed: d.fnReturnType.name
  else: ""

proc returnHoles*(tc: TypeChecker, fnName: string,
                  argHoles: Table[string, HashSet[string]],
                  declared: seq[string]): HashSet[string] =
  ## The fields a call's RESULT still lacks (audit T10). A fn returning its
  ## parameter, or a copy of it, hands back the caller's holes less what it
  ## set (`ident` returned `p` with `b` missing and the caller read `y.b`); a
  ## fn returning a local it built partly hands back the fields it never
  ## supplied (`ret`). Anything not traceable answers empty, as before.
  let d = tc.topLevelDeclOfFn(fnName)
  if d == nil or d.kind != dkFn or d.fnBody == nil: return
  let r = returnedName(d.fnBody)
  if r == "": return
  var written: HashSet[string]
  collectFieldWrites(r, d.fnBody, written)
  let source = paramReturned(d, r)
  if source != "":
    for h in argHoles.getOrDefault(source):
      if h notin written: result.incl h
  elif builtByConstruction(d.fnBody, r, returnTypeName(d)):
    # A local built by a construction: what it listed, and what was set since.
    for f in declared:
      if f notin written: result.incl f

proc addTailValue(tc: TypeChecker, typeName: string, v: Expr,
                  acc: var seq[string], exact: var bool) =
  ## One value the body can fall off the end with. Exactly one variant is
  ## counted; anything else makes the fn's answer inexact.
  let vs = tc.exprVariants(typeName, v)
  if vs.len == 1:
    for x in vs:
      if x notin acc: acc.add(x)
  else:
    exact = false

proc checkImplicitTailReturn(tc: TypeChecker, typeName: string, fnBody: Expr,
                             acc: var seq[string], exact: var bool) =
  ## The variants a body's implicit tail value adds — the same tail lowering
  ## turns into a `return` (ast_query.implicitTailValue). A tail `match`
  ## yields each arm's value; an arm whose body is a block is not traced and
  ## makes the answer inexact. Ignoring the tail match altogether, as this
  ## once did, made the traced set too NARROW — the unsafe direction for a
  ## transition check.
  let tail = implicitTailValue(fnBody)
  if tail == nil: return
  if tail.kind != exkMatch:
    tc.addTailValue(typeName, tail, acc, exact)
    return
  for arm in tail.arms:
    if arm.body == nil or arm.body.kind == exkBlock:
      exact = false
      return
    tc.addTailValue(typeName, arm.body, acc, exact)

proc fnReturnVariants*(tc: TypeChecker, fnName, typeName: string): seq[string] =
  ## The variants fn `fnName` can return as sum `typeName`: the union of its
  ## return sites when every one is a traceable construction, else all of
  ## them. Only fns declared in this module are traced.
  for d in tc.module.decls:
    if d != nil and d.kind == dkFn and d.name == fnName and
       d.fnReturnType != nil and d.fnReturnType.kind == tkNamed and
       d.fnReturnType.name == typeName and d.fnBody != nil:
      var acc: seq[string]
      var exact = true
      tc.scanReturns(typeName, d.fnBody, acc, exact)
      tc.checkImplicitTailReturn(typeName, d.fnBody, acc, exact)
      if exact and acc.len > 0: return acc
      return tc.allVariants(typeName)
  tc.allVariants(typeName)


proc mergeVariants*(a, b: Table[string, seq[string]]): Table[string, seq[string]] =
  ## Unions two var -> variant-set tables, per var. Used where control flow
  ## joins, so each var may hold anything either path gave it. A field path
  ## (`w.c`) only one side knows about can hold anything after the join; a bare
  ## name only one side has was bound there.
  for k, v in a:
    if '.' notin k or b.hasKey(k): result[k] = v
  for k, v in b:
    if result.hasKey(k):
      var merged = result[k]
      for x in v:
        if x notin merged: merged.add(x)
      result[k] = merged
    elif '.' notin k:
      result[k] = v

proc sameVariants*(a, b: Table[string, seq[string]]): bool =
  ## The same set per var, whatever the order: a loop's fixpoint test.
  if a.len != b.len: return false
  for k, v in a:
    if k notin b or v.toHashSet != b[k].toHashSet: return false
  true

proc usesTracked*(tc: TypeChecker, body: Expr): bool =
  ## Does `body` reassign a var whose variant set is tracked, or read a field
  ## that only some states have? Then what it does depends on the states where
  ## it runs.
  if body == nil: return false
  var stack = @[body]
  while stack.len > 0:
    let n = stack.pop
    if n == nil: continue
    if n.kind == exkAssign and n.target != nil and n.target.kind == exkVar and
       tc.varVariants.hasKey(tc.stateKey(n.target)): return true
    if n.kind == exkField and n.receiver != nil and
       tc.transType(semLayer.typeFor(n.receiver)) != "": return true
    for c in n.children: stack.add c
  false

# --- GROUP 3: control flow -------------------------------------------------

proc alwaysExits*(e: Expr): bool =
  ## True when control cannot fall out the bottom of this branch — the
  ## condition that lets an early-return guard narrow what follows it.
  if e == nil: return false
  case e.kind
  of exkReturn, exkRaise, exkBreak, exkContinue: true
  of exkBlock:
    e.stmts.len > 0 and alwaysExits(e.stmts[^1])
  of exkIf:
    # only if BOTH sides exit; a missing else can fall through
    e.elseBranch != nil and alwaysExits(e.thenBranch) and
      alwaysExits(e.elseBranch)
  of exkMatch:
    if e.arms.len == 0: return false
    for arm in e.arms:
      if not alwaysExits(arm.body): return false
    true
  else: false

proc guardKey*(e: Expr): string =
  ## What a `.ok` guard on `e` narrows: a name, or a FIELD PATH of names
  ## (`r.fault`, `w.cfg.port`) — never a call, an index or a result's own
  ## `.value`, whose answer may differ the next time it is read. "" otherwise.
  if e == nil: return ""
  if e.kind == exkVar: return e.name
  if e.kind != exkField or e.fieldName in ["ok", "value", "err"]: return ""
  let root = guardKey(e.receiver)
  if root == "": "" else: root & "." & e.fieldName

proc earlyReturnGuard*(s: Expr): string =
  ## `if not r.ok: <exits>` — the name of the result it proves present for
  ## everything after this statement, or "" when the shape does not match.
  if s == nil or s.kind != exkIf or s.cond == nil: return ""
  if not alwaysExits(s.thenBranch): return ""
  if s.elseBranch != nil: return ""   # an else means the guard is not a bail
  let c = s.cond
  if c.kind != exkUnary or c.unaryOp != uoNot or c.operand == nil: return ""
  let inner = c.operand
  if inner.kind != exkField or inner.fieldName != "ok": return ""
  guardKey(inner.receiver)
