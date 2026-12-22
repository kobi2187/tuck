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
import ast, ast_ops, tables, sets, strutils, sequtils
import resolution, diagnostics, state_trace
import typecheck_util
import typecheck_state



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

proc linkKey(place: string, site: Expr): string =
  ## Where `varVariants` says that a `let` still answers for `place`.
  place & ".<-" & $site.id

proc letSite(tc: TypeChecker, e: Expr): Expr =
  ## The declaration of the `let` that `e` names, or nil.
  if e == nil or e.kind != exkVar: return nil
  let (found, b) = tc.lookup(e.name)
  if found and not b.isVar and b.site != nil and b.site.id.isSet: b.site else: nil

proc placeStates*(tc: TypeChecker, e: Expr): seq[string] =
  ## What is known of the place `e` here, for `state_trace`; empty when it is
  ## no place or can be anything. While a place is pinned, a `let` computed
  ## from it is what it was for that state.
  let key = tc.stateKey(e)
  if key == "": return
  if tc.pinned.place != "":
    if key == tc.pinned.place: return @[tc.pinned.state]
    let site = tc.letSite(e)
    if site != nil:
      let link = linkKey(tc.pinned.place, site)
      if tc.varVariants.hasKey(link):
        let known = tc.stateLinks[link].getOrDefault(tc.pinned.state)
        if known.len > 0: return known
  tc.varVariants.getOrDefault(key)

proc binds*(tc: TypeChecker, name: string): bool = tc.lookup(name).found
  ## Is `name` a variable here? For `state_trace`.

proc exprVariants*(tc: TypeChecker, typeName: string, e: Expr): seq[string] =
  ## The variants a value of sum `typeName` can hold after evaluating `e`
  ## (state_trace says how), every variant when that is not known.
  statesOf(newTracer(tc.module, typeName, tc.allVariants(typeName)), tc, e)

proc exprVariantsIf(tc: var TypeChecker, typeName: string, e: Expr,
                    place, state: string): seq[string] =
  ## The same, were `place` in `state`.
  let outer = tc.pinned
  tc.pinned = (place, state)
  result = tc.exprVariants(typeName, e)
  tc.pinned = outer

proc placesIn(tc: TypeChecker, typeName: string, e: Expr): seq[string] =
  ## The places of the type that `e` reads, and those a `let` it reads was
  ## computed from.
  for n in e.nodes:
    if n.kind notin {exkVar, exkField}: continue
    let key = tc.stateKey(n)
    if key != "" and key notin result and
       tc.transType(semLayer.typeFor(n)) == typeName: result.add key
    let site = tc.letSite(n)
    if site == nil: continue
    let mark = linkKey("", site)
    for k in tc.varVariants.keys:
      if k.endsWith(mark) and k[0 ..< ^mark.len] notin result:
        result.add k[0 ..< ^mark.len]

proc linkStates*(tc: var TypeChecker, typeName: string, e: Expr) =
  ## `let want = <value>` (the declaration `e`): for each place the value
  ## reads, what it is in each of that place's states.
  for place in tc.placesIn(typeName, e.assignVal):
    var each: Table[string, seq[string]]
    let can = if tc.varVariants.hasKey(place): tc.varVariants[place]
              else: tc.allVariants(typeName)
    for s in can: each[s] = tc.exprVariantsIf(typeName, e.assignVal, place, s)
    tc.stateLinks[linkKey(place, e)] = each
    tc.varVariants[linkKey(place, e)] = @[]

proc failMove(tc: TypeChecker, typeName, written, frm, to: string,
              cur, next: seq[string], sp: Span) =
  ## TK-TR01: the move, what the value can be here, and where it is allowed.
  let from1 = tc.typeDecls[typeName].transitions.filterIt(it.to == to).mapIt(it.`from`)
  let here = cur.filterIt(it == to or it in from1)     # or stay as it is
  let fix =
    if next.len > 1 and next.len == tc.allVariants(typeName).len:
      "What is assigned can be in any state here. Fix: `match` it first, or " &
        "build it in this module, where its states are followed"
    elif here.len > 0 and from1.len > 0: "Fix: `match " & written & "` and make this move in the " &
                       here.orList & " arm"
    elif from1.len > 0: "Only " & from1.orList & " can go to " & to
    else: "Nothing goes to " & to
  fail(dcTrIllegal, typeName & " cannot go " & frm & " -> " & to &
       " (value is " & typeName & "@{" & cur.join("|") &
       "}; that edge is not in the transitions table). " & fix, sp)

proc checkMove*(tc: var TypeChecker, typeName, place, written: string,
                value: Expr, sp: Span): seq[string] =
  ## `place = value` moves what `place` holds: from each state it can be in,
  ## followed separately, the value must be in the same state (a payload
  ## refresh) or one the transitions table leads to. Gives the states the
  ## place can be in afterwards; the caller files them, once what was known of
  ## the place is dropped.
  let cur = if tc.varVariants.hasKey(place): tc.varVariants[place]
            else: tc.allVariants(typeName)
  for s in cur:
    let next = tc.exprVariantsIf(typeName, value, place, s)
    for to in next:
      # A defer body is checked where it runs, not where it is written (A204).
      if to != s and tc.quietTransitions == 0 and not tc.hasEdge(typeName, s, to):
        tc.failMove(typeName, written, s, to, cur, next, sp)
      if to notin result: result.add to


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
