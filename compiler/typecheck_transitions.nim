# compiler/typecheck_transitions.nim
#
# Transition-table validation (spec 4.4), split out of typecheck.nim.
#
# Two rules, both about a sum type's declared `from -> to` edges:
#   1. every endpoint names a real variant of the type
#   2. a [sealed] type's variants are ALL reachable from the initial (first)
#      variant — a state nothing can reach is a state you wrote by mistake
#
# Why this one lifts out cleanly when most of the checker does not: it is a
# question about ONE declaration's own type body. It never synthesizes an
# expression type, so it never needs the TypeChecker — it took a `tc`
# parameter in typecheck.nim purely to match its sibling checkers' shape and
# never read it. The parameter is dropped here rather than carried along dead.
#
# checkDecisionTable, its neighbour in typecheck.nim, does NOT move: it calls
# tc.synthesize on every row body and reads tc.module for enum domains. That
# call is the seam.
import ast, sets, sequtils
import ast_query   # isImportedCopy
import diagnostics
import typecheck_util  # fail

proc checkSealedReachability(d: Decl, t: Type) =
  ## Verifies all variants in a sealed type are reachable from the initial variant.
  ## A variant nothing transitions into is dead code in the state machine,
  ## and a sealed type declares its table complete.
  # Every variant must be reachable from the initial (first) variant
  var reachable = [t.variants[0].name].toHashSet
  var grew = true
  while grew:
    grew = false
    for tr in t.transitions:
      if tr.`from` in reachable and tr.to notin reachable:
        reachable.incl(tr.to)
        grew = true
  for v in t.variants:
    if v.name notin reachable:
      fail("Transition Error: sealed type " & d.name & " variant '" & v.name &
           "' is unreachable from initial variant '" & t.variants[0].name & "'", v.span)

proc moduleFn(m: Module, name: string): Decl =
  ## The module's own fn of that name, written, `pending` or `extern`; no member
  ## of an object or mixin, and no task.
  for d in m.decls:
    if d == nil: continue
    if d.kind == dkFn and d.name == name: return d
    if d.kind in {dkExtern, dkPending}:
      for f in d.mixinMembers:
        if f.kind == dkFn and f.name == name: return f

proc checkNamedEdge(m: Module, d: Decl, tr: Transition) =
  ## `A -> B: f, g`: each a fn of this module, once, and the edge written once.
  let edge = tr.`from` & " -> " & tr.to
  for i, name in tr.by:
    if name in tr.by[0 ..< i]:
      fail(dcTrNotNamed, "`" & name & "` is named twice on " & edge, tr.span)
    if m.moduleFn(name) == nil:
      fail(dcTrNotNamed, "the edge " & edge & " of " & d.name & " names `" &
           name & "`, which is no fn of this module. Fix: declare it here, " &
           "beside " & d.name & " (a `pending:` stub will do)", tr.span)
  if d.typeBody.transitions.countIt(it.`from` == tr.`from` and it.to == tr.to) > 1:
    fail(dcTrNotNamed, "the edge " & edge & " of " & d.name & " is written " &
         "twice, and names fns. Fix: write it once: `" & edge & ": f, g`", tr.span)

proc checkTransitions*(m: Module, d: Decl) =
  ## A sum's `transitions` table may only name its own variants, and a
  ## `[sealed]` sum must reach every variant from its first.
  let t = d.typeBody
  if t == nil or t.kind != tkSum or t.transitions.len == 0: return
  var variantNames = initHashSet[string]()
  for v in t.variants: variantNames.incl(v.name)
  for tr in t.transitions:
    if tr.`from` notin variantNames:
      fail("Transition Error: '" & tr.`from` & "' is not a variant of " & d.name, tr.span)
    if tr.to notin variantNames:
      fail("Transition Error: '" & tr.to & "' is not a variant of " & d.name, tr.span)
    # An importer's copy was checked where it is declared.
    if tr.by.len > 0 and not isImportedCopy(d): checkNamedEdge(m, d, tr)
  var isSealed = false
  for a in t.attrs:
    if a.name == "sealed": isSealed = true
  if isSealed and t.variants.len > 0:
    checkSealedReachability(d, t)
