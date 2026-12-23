# compiler/type_merge.nim
#
# TWO RECORD TYPES THAT MATCH ENTIRELY ARE ONE TYPE (owner ruling 2026-12-23).
#
# `type P = {a: int, b: int}` and `type Q = {a: int, b: int}`: Tuck passes
# values, and a value of one is a value of the other. No backend agrees — each
# emits two nominal structs — so `let p: P = q` checked and built nowhere.
#
# Rather than convert at each place a Q meets a P (which would not reach a
# `Seq[Q]`, a field, or a type parameter), the program is made to hold ONE of
# them. The checker decides that two types match (`typecheck_compat.
# typeDifference`) and raises `TypesMatch` the first time one goes where the
# other is wanted; the driver merges the two here and checks again. Every later
# stage then sees a single name.
#
# Only types that do MEET are touched: a program with a `Point` and a `Size`
# that are never mixed keeps both names, in its messages and its output.
#
# WHICH NAME STAYS: the one declared in the earlier module, dependencies first,
# since a module can be made to import only what comes before it. A module that
# now names a type it did not import gets a copy of it and a `typeOnly` import,
# which brings in the type and no other name.
import tables, sequtils
import ast, ast_ops, ast_query, modules

type TypesMatch* = ref object of CatchableError
  ## Two declared types, equal in everything, one used as the other.
  a*, b*: string

var typesMerged* = 0
  ## How many pairs this program had merged. The signature index is not
  ## written then: a library's signatures would name another program's choice.

type CheckedModules = seq[tuple[name, path: string, m: Module]]

proc homeOf(mods: CheckedModules, name: string): tuple[at: int, d: Decl] =
  ## Where the type `name` is declared, not copied; `at` is -1 when no module
  ## of the program does.
  for i in 0 ..< mods.len:
    for d in mods[i].m.decls:
      if d != nil and d.kind == dkType and d.name == name and d.origin == NoModule:
        return (i, d)
  (-1, nil)

proc declaredBefore(a, b: tuple[at: int, d: Decl]): bool =
  if a.at != b.at: return a.at < b.at
  (a.d.span.line, a.d.span.col) <= (b.d.span.line, b.d.span.col)

proc renameIn(t: Type, old, name: string): bool =
  ## Every `old` under `t` becomes `name`. Returns whether there was one.
  if t == nil: return false
  for c in t.children:
    if renameIn(c, old, name): result = true
  if t.kind == tkNamed and t.name == old:
    t.name = name
    result = true

proc renameRef(e: Expr, old, name: string): bool =
  ## A type named by an expression: a construction's callee, a receiver.
  if e == nil or e.kind != exkVar or e.name != old: return false
  e.name = name
  true

proc renameInDecl(d: Decl, old, name: string): bool =
  ## The types a declaration states, a fn's bounds included.
  var types = toSeq(d.ownTypes)
  if d.kind == dkFn:
    for bs in d.fnGenericBounds: types.add bs
  for t in types:
    if renameIn(t, old, name): result = true

proc renameInExpr(n: Expr, old, name: string): bool =
  ## The types one expression node names or states.
  let named = if n.kind == exkCall: n.callee elif n.kind == exkField: n.receiver else: nil
  result = renameRef(named, old, name)
  for t in n.writtenTypes:
    if renameIn(t, old, name): result = true

proc renameInModule(m: Module, old, name: string): bool =
  ## Every reference to the type `old` in `m`; its declaration stays, unused.
  for d in m.allDecls:
    if renameInDecl(d, old, name): result = true
  for body in m.bodies:
    for n in body.nodes:
      if renameInExpr(n, old, name): result = true

proc bringType(m: var Module, d: Decl, home: string) =
  ## `m` now names `d`, a type of module `home`: a copy of it, and the import
  ## the emitted code needs, unless `m` has them.
  for x in m.decls:
    if x != nil and x.kind == dkType and x.name == d.name: return
  m.decls.insert(importedCopy(d, home), 0)
  for x in m.decls(dkImport):
    if x.name == home: return
  let imp = Decl(kind: dkImport, name: home, span: d.span,
                 importTarget: moduleId(home), typeOnly: true)
  freshIds(imp)
  m.decls.insert(imp, 0)

proc mergeTypes*(mods: var CheckedModules, preSigs: Table[string, seq[SigInfo]],
                 pair: TypesMatch): bool =
  ## One of the pair's two names replaces the other through the program. False
  ## when either is declared outside it (a module known by its index only).
  let a = mods.homeOf(pair.a)
  let b = mods.homeOf(pair.b)
  if a.d == nil or b.d == nil: return false
  let (keep, drop) = if declaredBefore(a, b): (a, b) else: (b, a)
  for sigs in preSigs.values:
    for s in sigs:
      for p in s.params: discard renameIn(p.typ, drop.d.name, keep.d.name)
      discard renameIn(s.ret, drop.d.name, keep.d.name)
  for i in 0 ..< mods.len:
    if renameInModule(mods[i].m, drop.d.name, keep.d.name) and i != keep.at:
      mods[i].m.bringType(keep.d, mods[keep.at].name)
  inc typesMerged
  true
