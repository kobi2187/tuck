# compiler/scope.nim
#
# WHICH DECLARATION A NAME MEANS, asked in one order.
#
# A name written in a module means the module's own declaration; else one its
# imports declare, the first import first; else whichever other module of the
# program declares it: a name a pass wrote, for a declaration the module does
# not import itself. The lookups by kind (a const, an actor, a slab, a fn, a
# resource) each had a loop of their own, and all but the fns' took the first
# module the program's hash table came to. `Limit` was then a stranger's const
# on Odin, D and C, and the right one on Nim, which reads its imports (#354).
import std/tables
import ast

proc renamedFrom*(imp: Decl): seq[string] =
  ## The fns `imp` renames, by the name their module gave them. That name is
  ## not in the importer's scope (ruled 2026-12-22); `mod::name` still is.
  for (old, _) in imp.importRenames: result.add old

proc hides(imp: Decl, name: string): bool =
  ## Did `import m {old -> new}` take `name` out of the importer's scope?
  name in imp.importHidden or name in imp.renamedFrom

iterator inScope*(m: Module, real: ModuleMap, name = ""): (ModuleId, Module) =
  ## The modules `name` is looked up in, in order: `m` (as NoModule), its
  ## imports, the rest of the program.
  yield (NoModule, m)
  var asked = @[m.id]
  for d in m.decls:
    if d == nil or d.kind != dkImport or d.importTarget in asked or
       d.importTarget notin real or d.hides(name): continue
    asked.add d.importTarget
    yield (d.importTarget, real[d.importTarget])
  for id, other in real:
    if other.id notin asked: yield (id, other)

template homeWhere*(m: Module, real: ModuleMap, name: string,
                    asked, declares: untyped): ModuleId =
  ## The first module in scope for which `declares` holds, `asked` naming the
  ## module looked at; NoModule for `m` itself, and when none does.
  var home = NoModule
  for id, asked in inScope(m, real, name):
    if declares:
      home = id
      break
  home
