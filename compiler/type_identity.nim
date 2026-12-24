# compiler/type_identity.nim
#
# TWO MODULES MAY DECLARE A TYPE OF ONE NAME (A88, ruled 2026-10-22).
#
# Every later stage knows a type by its NAME: the checker's tables, the
# mangler's, `moduleDeclaringType`, every backend's emitted identifier. So two
# `type Entry` declarations in one program used to be one type to all of them:
# an importer of both got whichever copy was injected first, and read the other
# module's values against the wrong fields.
#
# This pass gives each such type a name of its own before anything else looks:
# `Entry` declared by module `cli` becomes `cli::Entry`, everywhere it is meant —
# its declaration, the references inside `cli`, and the references in every
# module that sees it, written bare (one import provides it) or qualified
# (`cli::Entry`). A bare name that two imports both provide is ambiguous, and
# is refused where it is written (TK-TY47): the user qualifies it. The mangler
# spells `cli::Entry` as an identifier of its own (`tuckˑtypeˑcliˑEntry`), so
# nothing downstream has to learn a second way of naming a type.
#
# Only names that DO collide are touched: a program in which every type name is
# declared once is left exactly as it was written.
import tables, sets, strutils
import ast, ast_ops, ast_query, modules, typecheck_util, diagnostics, semantics, import_renames

const Nominal = {dkType, dkObject, dkFnSig, dkGroup, dkInterface, dkActor,
                 dkMixin, dkPool, dkSlab, dkArena, dkRegister}
  ## The declarations that NAME A TYPE and are told apart by this pass: a
  ## record or sum (`type`), an object, a named signature (`fnsig`) and a
  ## `group` (named where a type parameter is bounded). It knew `type` only,
  ## so two modules' `object Thing`, or a `type Thing` and an `object Thing`,
  ## were one type to every later stage (first copy wins); two `fnsig Op` left
  ## a slot unable to say which it held; of two `group Keyed` an importer of
  ## both held the last one imported; and two `interface Shape` were one
  ## contract, so a value of b's was checked against a's (audit M2, M9, M8).
  ## Two `actor Logger` were refused outright, with nothing to write instead,
  ## and so were two modules' private `mixin Tag` or `pool Nodes` — each a
  ## singleton of its own module (M20). A `registry` is NOT here: its name is
  ## unique across the program (ruled 2026-11-22, TK-RG07), so two of one
  ## name are refused rather than told apart.

type Names = object
  ## How `lm` reads a type name.
  colliding: HashSet[string]   ## declared by more than one module
  renames: Renames             ## `import m {Box -> B}`: `B` -> (m, Box) (#203)

proc `in`(name: string, names: Names): bool = name in names.colliding
proc `notin`(name: string, names: Names): bool = name notin names.colliding

type View = object
  ## What a bare type name means in one module.
  owner: string          ## the module it resolves to; "" when none or ambiguous
  owners: seq[string]    ## every import providing it, when ambiguous

proc collidingTypeNames(prog: seq[LoadedModule]): HashSet[string] =
  ## The type names more than one module declares.
  var seen = initTable[string, string]()
  for lm in prog:
    for d in lm.m.decls:
      if d == nil or d.kind notin Nominal or d.origin != NoModule: continue
      if d.name in seen and seen[d.name] != lm.name: result.incl d.name
      else: seen[d.name] = lm.name

proc declaresType(lm: LoadedModule, name: string): bool =
  for d in lm.m.decls:
    if d != nil and d.kind in Nominal and d.origin == NoModule and d.name == name:
      return true

proc providesType(lm: LoadedModule, name: string): bool =
  ## Does `lm` declare `name` and let an importer see it?
  if not lm.declaresType(name): return false
  let (restricted, allowed) = exportedNames(lm.m)
  not restricted or name in allowed

proc viewOf(lm: LoadedModule, byName: Table[string, LoadedModule],
            name: string): View =
  if lm.declaresType(name): return View(owner: lm.name)
  for imp in lm.m.decls(dkImport):
    # Renamed at the import: the old name is not this module's (#203).
    if imp.name in byName and name notin renamedFrom(imp) and
       byName[imp.name].providesType(name) and imp.name notin result.owners:
      result.owners.add imp.name
  if result.owners.len == 1: result.owner = result.owners[0]

proc failAmbiguous(lm: LoadedModule, name: string, owners: seq[string], sp: Span) =
  ## TK-TY47, reported against the module where the bare name is written.
  var shown: seq[string]
  for o in owners: shown.add "`" & o & "::" & name & "`"
  try:
    fail(dcTyAmbiguousType, "'" & name & "' is a type of " & owners.join(" and ") &
         ", both imported here, and nothing says which. Fix: qualify it, " &
         shown.join(" or "), sp)
  except SemanticError as err:
    err.msg = lm.path & ":" & $err.line & ":" & $err.col & ": " & err.msg
    raise err

proc reaches(lm: LoadedModule, byName: Table[string, LoadedModule],
             q, name: string): bool =
  ## Does `q::name`, written in `lm`, name a type: `lm`'s own, or one an
  ## import of `lm` provides?
  q == lm.name and lm.declaresType(name) or
    q in byName and q in importsOf(lm.m) and byName[q].providesType(name)

proc refuseOldName(lm: LoadedModule, byName: Table[string, LoadedModule],
                   name: string, sp: Span) =
  ## A bare `Box` where `import m {Box -> B}` took it away and nothing else
  ## provides it. Said here: the type is still in the program by that name.
  for imp in lm.m.decls(dkImport):
    if name in renamedFrom(imp) and imp.name in byName and
       byName[imp.name].providesType(name):
      let v = lm.viewOf(byName, name)
      if v.owner == "" and v.owners.len == 0:
        refuseRename(lm.path, "'" & name & "' is renamed where " & imp.name &
                     " is imported. Fix: write the new name, or `" & imp.name &
                     "::" & name & "`", sp)

proc qualifyType(lm: LoadedModule, byName: Table[string, LoadedModule],
                 names: Names, t: Type) =
  ## Every colliding name under `t` becomes the qualified name it means.
  if t == nil: return
  for c in t.children: qualifyType(lm, byName, names, c)
  if t.kind != tkNamed: return
  if t.qualifier.len == 0:
    if t.name in names.renames: (t.qualifier, t.name) = (@[names.renames[t.name].module],
                                                         names.renames[t.name].name)
    else: lm.refuseOldName(byName, t.name, t.span)
  if t.name notin names:
    # `a::Entry` where only `a` declares it: the plain name (M24).
    if t.qualifier.len == 1 and lm.reaches(byName, t.qualifier[0], t.name):
      t.qualifier = @[]
    return
  if t.qualifier.len > 0:
    # Written `mod::Name`: that module's type, if it really provides it;
    # otherwise the checker's own qualified-name check says why not.
    let q = t.qualifier[^1]
    if lm.reaches(byName, q, t.name):
      t.name = q & "::" & t.name
      t.qualifier = @[]
    return
  let v = viewOf(lm, byName, t.name)
  if v.owner != "": t.name = v.owner & "::" & t.name
  elif v.owners.len > 1: failAmbiguous(lm, t.name, v.owners, t.span)

proc qualifyName(lm: LoadedModule, byName: Table[string, LoadedModule],
                 names: Names, name: var string, sp: Span) =
  ## A type named by a bare STRING rather than a Type node: the interfaces an
  ## object `satisfies`, the object a type-test arm names. Same reading as a
  ## Type's (qualifyType); a string is the one other place a name is kept.
  # Written `mod::Name` (`states: a::DbState`): read as a Type would be.
  var parts = name.rsplit("::", 1)
  if parts.len == 1:
    if name in names.renames: parts = @[names.renames[name].module, names.renames[name].name]
    else: lm.refuseOldName(byName, name, sp)
  let bare = parts[^1]
  if bare notin names:
    # Qualified though only one module declares it: the plain name, when
    # that module really provides it (M24).
    if parts.len > 1 and parts[0] in byName and parts[0] in importsOf(lm.m) and
       byName[parts[0]].providesType(bare):
      name = bare
    return
  let t = Type(span: sp, kind: tkNamed, name: bare,
               qualifier: (if parts.len > 1: @[parts[0]] else: @[]))
  qualifyType(lm, byName, names, t)
  name = t.name

proc qualifiedRef(lm: LoadedModule, byName: Table[string, LoadedModule],
                  names: Names, e: Expr): Expr =
  ## A type name in an expression — a construction's callee or the receiver of
  ## `Type.Variant` — made the qualified name it means: a bare name is renamed
  ## in place; a written `mod::Name` comes back as the node to put in its
  ## place (nil otherwise).
  if e == nil: return nil
  if e.kind == exkVar and e.name in names.renames:
    let to = names.renames[e.name]
    return lm.qualifiedRef(byName, names, qualified(e, to))
  if e.kind == exkQualified and e.modulePath.len == 1:
    let q = e.modulePath[0]
    if lm.reaches(byName, q, e.qualName):
      # It takes the qualified node's place, and its id with it. A type only
      # one module declares is visible by its plain name, which is what the
      # qualified spelling means too (M24): `{key: 4} a::Entry`.
      let name = if e.qualName in names: q & "::" & e.qualName else: e.qualName
      return Expr(id: e.id, span: e.span, kind: exkVar, name: name)
    return nil
  if e.kind != exkVar: return nil
  lm.refuseOldName(byName, e.name, e.span)
  if e.name notin names: return nil
  let v = viewOf(lm, byName, e.name)
  if v.owner != "": e.name = v.owner & "::" & e.name
  elif v.owners.len > 1: failAmbiguous(lm, e.name, v.owners, e.span)
  nil

proc qualifyExprs(lm: LoadedModule, byName: Table[string, LoadedModule],
                  names: Names, body: Expr) =
  ## The places an expression names a type: a callee, a receiver, and the
  ## types a binding, a cast and a send state.
  for n in body.nodes:
    if n.kind == exkMatch:
      for arm in n.arms.mitems:
        if arm.pattern != nil and arm.pattern.kind == pkTypeTest:
          lm.qualifyName(byName, names, arm.pattern.testType, arm.pattern.span)
    if n.kind == exkSend:
      lm.qualifyName(byName, names, n.sendActor, n.span)
    if n.kind == exkCall:
      let q = qualifiedRef(lm, byName, names, n.callee)
      if q != nil: n.callee = q
    elif n.kind == exkField:
      let q = qualifiedRef(lm, byName, names, n.receiver)
      if q != nil: n.receiver = q
    for t in n.writtenTypes: qualifyType(lm, byName, names, t)

proc qualifyStrings(lm: LoadedModule, byName: Table[string, LoadedModule],
                    names: Names, d: Decl) =
  if d.kind == dkObject:
    for n in d.satisfies.mitems: lm.qualifyName(byName, names, n, d.span)
  elif d.kind == dkSatisfies:
    lm.qualifyName(byName, names, d.name, d.span)
    for n in d.satisfyTargets.mitems: lm.qualifyName(byName, names, n, d.span)
  elif d.kind == dkResources:
    # `states: DbState` names a resource kind's protocol type (M18).
    for k in d.resKinds.mitems:
      lm.qualifyName(byName, names, k.statesType, k.statesSpan)

proc qualifyReferences(lm: LoadedModule, byName: Table[string, LoadedModule],
                       names: Names) =
  ## Every type reference in `lm`, in its declarations and its bodies.
  for d in lm.m.allDecls:
    lm.qualifyStrings(byName, names, d)
    for t in d.ownTypes: qualifyType(lm, byName, names, t)
    # `fn use[T: Keyed]`: the bound names a group, which ownTypes does not list
    if d.kind == dkFn:
      for bs in d.fnGenericBounds:
        for b in bs: qualifyType(lm, byName, names, b)
  for body in lm.m.bodies: qualifyExprs(lm, byName, names, body)

proc qualifyDeclarations(lm: LoadedModule, names: HashSet[string]) =
  ## `lm`'s own declarations of a colliding name, and the `public:` entries
  ## that export them.
  for d in lm.m.decls:
    if d != nil and d.kind in Nominal and d.origin == NoModule and d.name in names:
      d.name = lm.name & "::" & d.name
      declsChanged()
  for d in lm.m.decls(dkPublic):
    for n in d.publicNames.mitems:
      if n in names and lm.declaresType(lm.name & "::" & n):
        n = lm.name & "::" & n

proc qualifyCollidingTypes*(prog: var seq[LoadedModule]) =
  ## Run on the loaded program, before imported types are injected.
  # No early return when nothing collides: a written `mod::Name` still
  # resolves here (M24).
  let names = collidingTypeNames(prog)
  var byName = initTable[string, LoadedModule]()
  for lm in prog: byName[lm.name] = lm
  for lm in prog:
    qualifyReferences(lm, byName, Names(colliding: names, renames: lm.typeRenames(byName)))
  # The declarations last: every reference above was resolved by the names
  # as written.
  for lm in prog: qualifyDeclarations(lm, names)
