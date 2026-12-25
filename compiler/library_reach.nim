# compiler/library_reach.nim
#
# LEAVE OUT WHAT THE PROGRAM DOES NOT USE. An imported library module brings
# every fn it declares; a build that hands them all to Nim, Odin or D pays to
# check and compile them, most of a small program's build time (#303). `dropUnreached`
# takes the library fns nothing can reach out of a backend's own copy of the
# program, before lowering spends anything on them.
#
# BY NAME, ON PURPOSE. A fn stays when its name, written or emitted, occurs
# anywhere in what stays: a call, a fn value, a field, a string. That keeps a
# few too many (a local called `count` keeps every library `count`) and never
# one too few, where following call edges would have to know each way a fn is
# reached: a group requirement, a fn stored in a slot, a call lowering builds.
#
# A library's own `public:` list names every fn it offers, which is not a use.
#
# Only plain library fns go. Types, consts, actors, tasks, externs and `[irq]`
# fns stay, and so does everything in the program's own modules.

import std/[sets, sequtils, strutils]
import ast, ast_ops, ast_query, modules, run_target

type Names = HashSet[string]

proc gather[T](v: T, into: var Names) =
  ## Every string held in `v` itself. A reference is not followed: the
  ## expressions and declarations under it are visited in their own right.
  when T is string:
    into.incl v
    if not v.validIdentifier: # `mod::name`, `uart.onUart`
      for part in v.split({':', '.', ' '}): into.incl part
  elif T is seq:
    for x in v: gather(x, into)
  elif T is tuple:
    for x in fields(v): gather(x, into)

proc namesIn(d: Decl, into: var Names) =
  ## Every name that occurs in a declaration, at any depth. Not the name it
  ## declares: the program's `main` is no use of a library file's own `main`,
  ## which runs that file's tests.
  for under in allUnder(d):
    for field, v in fieldPairs(under[]):
      when field != "name": gather(v, into)
    for top in under.ownExprs:
      for n in top.nodes:
        into.incl n.writtenName
        for _, v in fieldPairs(n[]): gather(v, into)

proc droppable(d: Decl): bool =
  ## A plain fn with a body: nothing but a mention of its name can run it.
  d != nil and d.kind == dkFn and d.fnBody != nil and not d.isExtern and d.id.isSet and
    emIrq notin d.fnEffects

proc named(names: Names, d: Decl): bool =
  d.name in names or d.writtenName in names

proc isUse(d: Decl, library: bool): bool =
  ## Does this declaration's text count from the start? All of the program's
  ## does; a library's `public:` list only offers its fns.
  d != nil and not (library and (d.droppable or d.kind == dkPublic))

proc unreached(waiting: seq[Decl], names: var Names): HashSet[NodeId] =
  ## The fns of `waiting` no kept text names. One that is kept adds the names
  ## in its own body, so the list is gone over until a pass keeps none.
  var left = waiting
  while true:
    var still: seq[Decl]
    for d in left:
      if names.named(d): namesIn(d, names)
      else: still.add d
    if still.len == left.len: break
    left = still
  for d in left: result.incl d.id

proc without(m: var Module, gone: HashSet[NodeId]) =
  var kept: seq[Decl]
  for d in m.decls:
    if d == nil or d.id notin gone: kept.add d
  m.decls = kept

proc dropLacking*(mods: var seq[LoadedModule]) =
  ## Take out the externs that stand for a runtime fn the target has not got.
  ## Nothing calls one (TK-TG01), and Odin and D wrap every extern of a module.
  if target.kind == tgComputer: return
  for lm in mods:
    for d in lm.m.decls:
      if d != nil and d.kind == dkExtern:
        d.mixinMembers.keepItIf(it == nil or not it.runtimeName.isMissing)
  declsChanged()

proc dropUnreached*(mods: var seq[LoadedModule]) =
  ## Take out of the library modules in `mods` each fn that nothing kept
  ## mentions. The last module is the entry, whole even when it is a library
  ## file.
  var names: Names
  var waiting: seq[Decl]
  for i, lm in mods:
    let library = i < mods.high and lm.path.inLibrary
    for d in lm.m.decls:
      if d.isUse(library): namesIn(d, names)
      elif library and d.droppable: waiting.add d
  let gone = unreached(waiting, names)
  for lm in mods.mitems: lm.m.without(gone)
  declsChanged()
