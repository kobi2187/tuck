# compiler/typecheck_module.nim
#
# Module-level shape validation (duplicate decls/fields/members, shadowed
# top-level fns, stray top-level statements) and const-purity checking. Runs
# from typecheckModule's setup and cleanup, never from synthesizeKind's
# recursive dispatch — bindConsts/constCheck kick off tc.synthesize on a
# const's value, but that is a one-way call OUT to the exported proc, never
# a call back INTO this file from the dispatch itself.
#
# CONST PURITY: a `const` initialiser must be computable without running the
# program — no io, no calls that could. Small recursive walk, no coupling to
# synthesis.
import resolution
import ast, tables, sets, strutils, options
import ast_query, lowering
import typecheck_state
import typecheck_util

proc constCheck*(tc: TypeChecker, m: Module, cname: string, e: Expr, sp: Span)
  ## Forward-declared: constCheckField/constCheckCall below recurse into it
  ## before its own definition.

proc declaredEffects*(tc: TypeChecker, fnName: string): seq[EffectMarker]
  ## Forward-declared: isIoFn below uses it ahead of its own definition
  ## (moved here from typecheck.nim's core, which still calls it — one-way,
  ## via this file's own re-export back through typecheck.nim's import).

proc isIoFn*(tc: TypeChecker, name: string): bool =
  ## Reads the signature table, so an imported [io] fn counts too.
  hasIo(tc.declaredEffects(name))

proc constCheckField*(tc: TypeChecker, m: Module, cname: string, e: Expr,
                     sp: Span) =
  ## Unit sugar (5.ms) and field reads over const sub-expressions.
  if e.receiver == nil: return
  constCheck(tc, m, cname, e.receiver, sp)
  if e.receiver.kind == exkLit and tc.isIoFn(e.fieldName):
    fail("Const Error: 'const " & cname & "' must be pure — '" &
         e.fieldName & "' is [io]", sp)

proc constCheckCallee*(tc: TypeChecker, m: Module, cname, callee: string,
                      sp: Span) =
  ## What a const's call may name: a distinct base conversion or a declared
  ## pure fn. The record combinators are not here any more — they are
  ## exkCombinator nodes, allowed by their own arm in constCheck.
  if tc.distinctNames.contains(callee): return  # base conversion
  if tc.isIoFn(callee):
    fail("Const Error: 'const " & cname & "' must be pure — '" & callee &
         "' is [io]", sp)
  if m.findDecl(dkFn, callee) == nil and not tc.typeDecls.hasKey(callee):
    fail("Const Error: 'const " & cname & "' needs declared pure fns — '" &
         callee & "' is unknown", sp)

proc constCheckCall*(tc: TypeChecker, m: Module, cname: string, e: Expr,
                    sp: Span) =
  ## A call in a const: its arguments and, for a named callee, the callee
  ## itself. `{payload} Type.Variant` names a field — sum variants are value
  ## objects, which are fine.
  for a in e.args: constCheck(tc, m, cname, a, sp)
  if e.callee != nil and e.callee.kind == exkVar:
    constCheckCallee(tc, m, cname, e.callee.name, sp)

proc failIfConstDividesByZero(m: Module, cname: string, e: Expr, sp: Span) =
  ## `const Z = 5 /i 0` has no value under any overflow policy: it is a trap
  ## at compile time. Nim and D failed to build it (their const evaluators
  ## hit the runtime trap) while Odin built a program that stopped at start
  ## (audit Y5), so it is refused here, on every backend.
  if e.binOp notin {boDivInt, boMod}: return
  let divisor = evalConstExpr(m, e.right)
  if divisor.isSome and divisor.get == 0:
    fail("Const Error: 'const " & cname & "' divides by zero (`" &
         (if e.binOp == boMod: "%" else: "/i") & "` by 0 has no value)", sp)

proc constCheck*(tc: TypeChecker, m: Module, cname: string, e: Expr, sp: Span) =
  ## Reject what a const cannot be. Nim-static semantics: arbitrary PURE
  ## computation, evaluated at compile time by the backend's const evaluator,
  ## so this forbids only what would break there — [io] calls and unknown
  ## callees. A record construction is data (#126).
  if e == nil: return
  case e.kind
  of exkLit, exkQualified: discard  # literals; :fn refs
  of exkStruct:
    for f in e.fields: constCheck(tc, m, cname, f.value, sp)
  of exkList:
    for it in e.items: constCheck(tc, m, cname, it, sp)
  of exkFill: constCheck(tc, m, cname, e.fillValue, sp)
  of exkUnary: constCheck(tc, m, cname, e.operand, sp)
  of exkBinary:
    constCheck(tc, m, cname, e.left, sp)
    constCheck(tc, m, cname, e.right, sp)
    failIfConstDividesByZero(m, cname, e, sp)
  of exkField: constCheckField(tc, m, cname, e, sp)
  of exkCall: constCheckCall(tc, m, cname, e, sp)
  of exkCombinator:
    # A combinator is a pure compile-time rewrite of its operands — that is
    # why the four names were in constCheckCallee's allow-list while they
    # were still calls. As nodes they need this arm, and the `else` below
    # silently rejected them until it was written: `const W = BASE bake
    # {c: 3}` compiled at HEAD and stopped compiling, with no test covering
    # a const combinator to notice.
    constCheck(tc, m, cname, e.combRecv, sp)
    constCheck(tc, m, cname, e.combArg, sp)
  of exkVar:
    # A const may name ANOTHER const: still pure compile-time data, and the
    # backend's own const evaluator resolves the reference. Every other thing
    # a bare name can be (a param, a local) has no compile-time value at all,
    # so it keeps the rejection — with the name in the message, rather than
    # the old blanket "not a pure expression" that fired even for the legal
    # case and contradicted LANGUAGE-OVERVIEW §1's own definition of pure.
    var isConst = false
    for d in m.decls:
      if d != nil and d.kind == dkConst and d.name == e.name:
        isConst = true
        break
    if not isConst:
      fail("Const Error: 'const " & cname & "' names '" & e.name &
           "', which is not a const — a const's value must be known at " &
           "compile time", sp)
  else:
    fail("Const Error: 'const " & cname & "' must be a pure " &
         "compile-time expression", sp)

proc newModuleChecker*(m: Module, externSigs: Table[string, seq[FnSig]],
                      externPending: Table[string, Span]): TypeChecker =
  ## A checker seeded with what this module's imports export.
  result = TypeChecker(module: m,
                       fnSigs: externSigs,
                       importedSigs: externSigs,
                       pendingFns: externPending,
                       typeDecls: initTable[string, Type](),
                       distinctNames: initHashSet[string](),
                       errPolicy: "strict")
  for qualName in externSigs.keys:
    if "::" in qualName:
      result.knownModules.incl(qualName.split("::")[0])


proc failIfFieldShadowsDeclaredFn*(tc: TypeChecker, m: Module) =
  ## Either/or namespace: a declared field name may not shadow a declared fn —
  ## `.name` resolves by lookup, so a clash would silently change meaning. So
  ## it is with a member of the same object. An import's fn and another
  ## object's member may have the name (#370, owner ruling 2026-12-26).
  for d in m.decls:
    if d == nil: continue
    # An IMPORTED type is a stamped copy in this list; its own module has
    # already checked it, and the importer cannot know every field name its
    # imports declare (#197: `fn size` vs a stdlib `Stats.size`). A bare
    # `x.size` still reads the field, because the receiver's type decides.
    if d.origin != NoModule and d.hoistedTo == "": continue
    for f in d.declaredFields():
      if d.kind == dkObject and findObjectMember(d, f.name) != nil:
        fail("Type Error: field '" & f.name & "' of '" & d.name & "' has the " &
             "same name as its own member — rename one: `x." & f.name &
             "` could mean either", d.span)
      if tc.fieldNamesOwnFn(f.name):
        fail("Type Error: field '" & f.name & "' of '" & d.name & "' has the " &
             "same name as a declared fn — rename one; fields and fns share " &
             "the call namespace", d.span)

proc declaredName*(d: Decl): string =
  ## The name a declaration introduces into the module's namespace, or "" for
  ## one that introduces none (an expression, an import, the errors block).
  case d.kind
  of dkFn, dkType, dkObject, dkActor, dkTask, dkConst, dkRegistry, dkPool,
     dkFnSig, dkInterface, dkGroup, dkRegister: d.name
  else: ""

proc isEventHandler*(d: Decl): bool =
  ## A top-level `on Registry.Event(...)`. Spec Part 10 permits several
  ## handlers for one event, so their shared name is not a duplicate: each is
  ## told apart by its node, and the mangler gives each its own identifier.
  d.kind == dkFn and d.isOnHandler and '.' in d.name

proc failIfDuplicateDecl*(m: Module) =
  ## A name may be declared once per module.
  ##
  ## Without this a duplicate reached CODEGEN and emitted invalid target code
  ## — two `proc tuck_f*(): int` in one Nim module — so the user got an error
  ## about generated code they never wrote. Fns and types share one namespace
  ## because they share the call syntax: `{x: 1} F` cannot mean both
  ## "construct F" and "call F".
  var seen = initTable[string, Span]()
  for d in m.decls:
    if d == nil: continue
    let name = declaredName(d)
    if name == "" or isEventHandler(d): continue
    if seen.hasKey(name):
      fail("Structure Error: '" & name & "' is declared twice in this module" &
           " (first at line " & $seen[name].line & ") — every top-level name " &
           "is declared once; fns and types share one namespace because they " &
           "share the call syntax", d.span)
    seen[name] = d.span

proc failIfDuplicateMember*(what, owner: string, names: seq[(string, Span)]) =
  ## A field, variant or parameter name may appear once per declaration.
  var seen = initTable[string, Span]()
  for (name, span) in names:
    if seen.hasKey(name):
      fail("Structure Error: " & what & " '" & name & "' appears twice in '" &
           owner & "' (first at line " & $seen[name].line & ")", span)
    seen[name] = span

proc fieldNames*(fields: seq[FieldDef]): seq[(string, Span)] =
  ## Field names with their spans, the shape `failIfDuplicateMember` takes.
  for f in fields: result.add((f.name, f.span))

proc failIfComposedCollision*(owner: string, fields: seq[FieldDef], sp: Span) =
  ## Composition is SET UNION (spec 4.5), and a name contributed by two members
  ## is a compile error. No automatic resolution: the compiler does not pick a
  ## winner, shadow one, or invent a name. The user renames, or it does not
  ## compile.
  ##
  ## Accepted silently, both fields reached the same target object and the user
  ## got `Error: attempt to redefine: 'x'` naming generated code they never
  ## wrote — the failure class tests/suites/duplicates.nim exists to prevent.
  var seen = initTable[string, Span]()
  for f in fields:
    if seen.hasKey(f.name):
      fail(dcTyComposedCollision,
           "composed field '" & f.name & "' is contributed twice " &
           "to '" & owner & "' (first at line " & $seen[f.name].line &
           "). Rename one at the composition site: " &
           "`type C = A + B {oldName -> newName}` (spec 2.5)", sp)
    seen[f.name] = f.span

proc paramNames*(params: seq[Param]): seq[(string, Span)] =
  ## Parameter names with their spans, the shape `failIfDuplicateMember`
  ## takes.
  for p in params: result.add((p.name, p.span))

proc failIfDuplicateTypeMembers*(m: Module, d: Decl) =
  ## A type's own members, by the shape of its body: a union flattens to a field
  ## set, a record has one directly, a sum has variants.
  if d.typeBody == nil: return
  if d.typeBody.kind in {tkUnion, tkRename}:
    # `type C = A + B`, and the rename form that resolves a collision —
    # getFieldsForType flattens both, applying renames on the way
    failIfComposedCollision(d.name, getFieldsForType(semLayer, m, d.typeBody), d.span)
  elif d.typeBody.kind == tkRecord:
    failIfDuplicateMember("field", d.name, fieldNames(d.typeBody.fields))
  elif d.typeBody.kind == tkSum:
    var vs: seq[(string, Span)]
    for v in d.typeBody.variants: vs.add((v.name, v.span))
    failIfDuplicateMember("variant", d.name, vs)

proc failIfDuplicateMembers*(m: Module) =
  ## The same rule one level down: inside a type, object, actor or fn.
  for d in m.decls:
    if d == nil: continue
    case d.kind
    of dkFn:
      failIfDuplicateMember("parameter", d.name, paramNames(d.fnParams))
    of dkPublic:
      var exported: seq[(string, Span)]
      for n in d.publicNames: exported.add((n, d.span))
      failIfDuplicateMember("exported name", "public", exported)
      # A name in the list that nothing declares is a typo, and a silent one:
      # the module simply exports less than its author believes. Caught here,
      # where the list is, rather than at whichever importer misses it.
      for n in d.publicNames:
        var found = false
        for other in m.decls:
          if other != nil and other.kind != dkPublic and other.name == n:
            found = true
            break
        if not found:
          fail("Structure Error: '" & n & "' is exported by the `public:` " &
               "block but this module declares no such name", d.span)
    of dkTask:
      failIfDuplicateMember("parameter", d.name, paramNames(d.fnParams))
    of dkObject:
      failIfDuplicateMember("field", d.name, fieldNames(d.objFields))
      # `+ Record` members merge fields in, so the union is what must be unique
      failIfComposedCollision(d.name, composedFields(m, d), d.span)
    of dkActor:
      failIfDuplicateMember("field", d.name, fieldNames(d.actorFields))
    of dkType:
      failIfDuplicateTypeMembers(m, d)
    of dkResources:
      # A resource kind IS a name that must be unique, but not a PER-MODULE
      # one: §7.4's kinds are an open set every module may add to, so the
      # duplicate that matters is two modules claiming the same kind — which
      # this per-module walk cannot see. The check lives with the
      # program-wide table instead (typecheck_collect.collectResourceKinds).
      discard
    of dkRegistry, dkPool, dkSlab, dkArena, dkMixin, dkExtern, dkPending, dkExpr, dkConst,
       dkRegister, dkBuffer, dkBind, dkDevice, dkSystem, dkFulfils, dkStaticAssert, dkErrors, dkImport, dkInterface,
       dkGroup, dkSelect, dkFnSig, dkSatisfies:
      discard  # no field/param set of their own to check
    of dkWhen:
      discard  # never reaches here — resolveWhenBlocks runs before typecheck

proc failIfTopLevelStatement*(d: Decl) =
  ## Module top level is declarations only — the runnable program lives in
  ## `fn main`. (User ruling 2026-07-13: no top-level statements, not even
  ## pure lets; `tuck build` without main = library.)
  if d != nil and d.kind == dkExpr:
    fail("Structure Error: top-level statements are not allowed — move this " &
         "into `fn main` (a module is declarations; main is the program)",
         d.span)

proc reportUnhandled*(tc: TypeChecker, m: Module): seq[string] =
  ## Under `strict` a dropped fallible result is an error; the other policies
  ## hand the sites to codegen, which routes them to the handler.
  if tc.errPolicy == "strict" and tc.unhandledSites.len > 0:
    # A partial library takes the application's level (ruling 2026-11-22):
    # say so, or the reader looks for a `strict` the library never declared.
    let why = if tc.policyFrom == "": "(policy: strict)"
              else: "(policy: strict, set by the application '" & tc.policyFrom &
                    "': this module is a partial library, with no `errors " &
                    "[policy: strict]` of its own, so it follows the application's " &
                    "level. Fix: handle these errors here and declare the library " &
                    "finished with `errors [policy: strict]`, or relax the " &
                    "application's policy while the library is in development)"
    fail("Type Error: " & $tc.unhandledSites.len & " unhandled error result(s)" &
         " — bind and check `.ok`, pass it on, or return it " & why & ":\n  " &
         tc.unhandledSites.join("\n  "), m.span)
  if tc.errPolicy in ["continue", "exit"]: tc.unhandledSites else: @[]

proc declaredEffects*(tc: TypeChecker, fnName: string): seq[EffectMarker] =
  ## The effects declared on `fnName`, empty if it has none or is unknown.
  ## Reads the signature table rather than scanning declarations, so this
  ## answers for imported fns too — their effects ride in through the index.
  if tc.fnSigs.hasKey(fnName): tc.sigOf(fnName).effects else: @[]
