# compiler/import_renames.nim
#
# RENAMING AT THE IMPORT: `import iter {find -> iterFind}`.
#
# Tuck has no overloading (ruled 2026-08-24), so two imports that both export
# `find` collide, and a call must say which. The ruling of 2026-10-27: write
# it qualified (`iter::find`), or rename it where it comes in. This pass is
# the rename: in the importing module every use of `iterFind` — a call
# (`{...} iterFind`, `{} iterFind`) or a `:iterFind` fn reference — becomes
# `iter::find`, the qualified spelling every later stage already resolves
# (`ast_ops.callKey`, `ast_query.calleeDecl`). Nothing downstream learns that
# renames exist. A bare `iterFind` or `xs.iterFind` is not rewritten here: a
# local or a field may share the name, so the checker reads those
# (`ast_query.renamedImport`).
#
# The old name leaves the importer's scope (ruled 2026-12-22): `find` is then
# another import's, or not declared, and `iter::find` still names this one.
#
# The spelling is Tuck's one rename form, `{old -> new}`, as composition and
# `satisfies` write it. A type is renamed the same way (`{Box -> B}`, #203), by
# type_identity, which reads every place a type is named: `B` is `mod::Box`.
import tables, sets
import ast, ast_ops, ast_query, modules, name_prefix

type RenameError* = object of ValueError
  ## A rename that cannot mean anything, with its source position.
  line*, col*: int

type Renames* = Table[string, tuple[module, name: string]]
  ## new -> (module, old)

proc refuseRename*(path, msg: string, sp: Span) =
  var e = newException(RenameError, path & ":" & $sp.line & ":" & $sp.col &
                       ": Import Error: " & msg)
  e.line = sp.line
  e.col = sp.col
  raise e

proc exportedFn(m: Module, name: string): bool =
  let (restricted, allowed) = exportedNames(m)
  if restricted and name notin allowed: return false
  for d in m.decls:
    if d != nil and d.kind == dkFn and d.name == name and d.origin == NoModule:
      return true
  for d in m.decls(dkExtern):
    for mem in d.mixinMembers:
      if mem != nil and mem.kind == dkFn and mem.name == name: return true

proc exportedType(m: Module, name: string): bool =
  let (restricted, allowed) = exportedNames(m)
  if restricted and name notin allowed: return false
  for d in m.decls:
    if d != nil and d.kind in {dkType, dkObject, dkInterface, dkActor, dkFnSig} and
       d.name == name and d.origin == NoModule:
      return true

proc declares(m: Module, name: string): bool =
  for d in m.decls:
    if d != nil and d.origin == NoModule and d.kind != dkImport and d.name == name:
      return true

proc checkNewName(lm: LoadedModule, byName: Table[string, LoadedModule],
                  imp: Decl, renamed: string, taken: Renames) =
  ## `renamed` must be free in the importer.
  if lm.m.declares(renamed) or renamed in taken:
    refuseRename(lm.path, "'" & renamed & "' is already a name in this module; the " &
                 "rename would hide it. Fix: choose another name", imp.span)
  # ...and no name ANOTHER import brings in: the rename took it over, and a
  # call of `putEntry` meant for `kb::putEntry` ran `ka::put` (audit M19).
  for other in lm.m.decls(dkImport):
    if other.name == imp.name or other.name notin byName: continue
    let m = byName[other.name].m
    let kind = if m.exportedFn(renamed): "fn" elif m.exportedType(renamed): "type" else: ""
    if kind != "":
      refuseRename(lm.path, "'" & renamed & "' is already a " & kind & " of " & other.name &
                   ", imported here; the rename would hide it. Fix: choose " &
                   "another name", imp.span)

proc startsUpper(name: string): bool = name.len > 0 and name[0] in {'A'..'Z'}

proc renamesOf(lm: LoadedModule, byName: Table[string, LoadedModule],
               types: bool): Renames =
  ## The renames of `lm`'s imports, checked: the types', or the fns'.
  var all: Renames
  for imp in lm.m.decls(dkImport):
    let known = imp.name in byName
    for (old, renamed) in imp.importRenames:
      let target = byName.getOrDefault(imp.name)
      let isFn = known and target.m.exportedFn(old)
      if not isFn and not (known and target.m.exportedType(old)):
        refuseRename(lm.path, "module '" & imp.name & "' exports no fn or type '" & old &
                     "' to rename", imp.span)
      if not isFn and not renamed.startsUpper:
        refuseRename(lm.path, "'" & old & "' is a type of " & imp.name & ", and '" & renamed &
                     "' is no name for one. Fix: start it with a capital", imp.span)
      lm.checkNewName(byName, imp, renamed, all)
      all[renamed] = (imp.name, old)
      if isFn != types: result[renamed] = (imp.name, old)

proc typeRenames*(lm: LoadedModule, byName: Table[string, LoadedModule]): Renames =
  ## The types renamed at `lm`'s imports; type_identity reads them, where it
  ## reads every type name.
  lm.renamesOf(byName, types = true)

proc qualified*(n: Expr, to: tuple[module, name: string]): Expr =
  Expr(id: n.id, span: n.span, kind: exkQualified, modulePath: @[to.module],
       qualName: to.name)

proc rewriteBody(body: Expr, renames: Renames) =
  ## A call or a fn reference naming a renamed fn names the original instead.
  for n in body.nodes:
    if n.kind == exkCall and n.callee != nil and n.callee.kind == exkVar and
       n.callee.name in renames:
      n.callee = qualified(n.callee, renames[n.callee.name])
    elif n.kind == exkQualified and n.modulePath.len == 0 and
         n.qualName in renames:
      # `:iterFind` — a fn named as a value
      let to = renames[n.qualName]
      n.modulePath = @[to.module]
      n.qualName = to.name

proc applyImportRenames*(prog: var seq[LoadedModule]) =
  ## Run on the loaded program, before anything resolves a name.
  var byName = initTable[string, LoadedModule]()
  for lm in prog: byName[lm.name] = lm
  for lm in prog.mitems:
    for imp in lm.m.decls(dkImport):
      if imp.name notin byName: continue
      for d in byName[imp.name].m.decls(dkFn):
        if d.name in renamedFrom(imp) and d.origin == NoModule:
          imp.importHidden.add prefixed(d.name, declKind(d))
    let renames = lm.renamesOf(byName, types = false)
    if renames.len == 0: continue
    for body in lm.m.bodies: rewriteBody(body, renames)
