# compiler/resolve_refs.nim
#
# Between load and typecheck: turn every bare name that outright NAMES an
# actor, register, registry, pool, or mixin into its own dedicated node
# (exkActorRef / exkRegisterRef / exkRegistryRef / exkPoolRef / exkMixinRef —
# compiler/ast.nim), instead of leaving it a generic exkVar for synthVar's
# local/nullary-call/sum-variant chain to guess at later. See
# typecheck.nim's synthBareVariant for what used to happen to a name none of
# those three steps claimed: silently `<unknown>`, one string-keyed re-scan
# of module.decls per construct, at every use site, forever guessing whether
# THIS particular name might be one of five things it has no way to ask about
# directly.
#
# Whole-program, not per-module: a module may reference another module's
# actor/registry/etc. (imports already make cross-module names visible), and
# running this once here — rather than inside the parser, whose output is
# AST-cache-persisted per file — means an unchanged, cache-hit file's names
# still get registered every run.

import tables, sets, strutils
import ast
import ast_query
import resolution
import modules
import typecheck_util  # fail() — an ambiguous declaration is a real, located
                        # compile error, reported the same way every other
                        # checker error is

proc collectNames(prog: seq[LoadedModule]) =
  ## One pass over every declaration in the program, filling the five
  ## whole-program name tables on `semLayer`. A name reused for the SAME
  ## construct kind anywhere in the program is ambiguous — a real error,
  ## not a first-wins situation (unlike sum-type variants, which legitimately
  ## repeat across unrelated types).
  template collect(kind: DeclKind, table: untyped, what: string) =
    ## Fills `semLayer.table` with every decl of `kind` in the program,
    ## failing on a second declaration of the same name.
    for lm in prog:
      for d in lm.m.decls(kind):
        if isImportedCopy(d): continue   # the importer's shape; its origin is the name
        if semLayer.table.hasKey(d.name):
          when kind == dkRegistry:
            # TK-RG07 (ruled 2026-11-22): a registry per module, names unique
            # program-wide, so `on Registry.Event` reaches exactly one.
            fail(dcRgNameClash, "registry '" & d.name & "' is also declared " &
                 "by another module — registry names are unique across the " &
                 "program, so a handler reaches exactly one", d.span)
          else:
            fail("Type Error: '" & d.name & "' is declared as " & what &
                 " more than once in this program", d.span)
        semLayer.table[d.name] = d
  for lm in prog:
    for d in lm.m.decls(dkFn):
      # `on Registry.Event(...)`: the only top-level fn whose name has a dot.
      if '.' in d.name and not isImportedCopy(d):
        semLayer.handlerSites.mgetOrPut(d.name, @[]).add(d.id)
        semLayer.handlerDecls.mgetOrPut(d.name, @[]).add(d)
        semLayer.handlerModule[d.id] = lm.m.id
  for lm in prog:
    for g in lm.m.decls(dkGroup):
      for mem in g.groupMembers:
        if mem != nil and mem.kind == dkFn: semLayer.groupRequirements.incl mem.name
  collect(dkActor, actorNames, "an actor")
  collect(dkRegister, registerNames, "a register")
  collect(dkBuffer, bufferNames, "a buffer")
  collect(dkRegistry, registryNames, "a registry")
  collect(dkPool, poolNames, "a pool")
  collect(dkSlab, slabNames, "a slab")
  collect(dkArena, arenaNames, "an arena")
  collect(dkMixin, mixinNames, "a mixin")
  # Consts, on DIFFERENT terms: `collect` treats a repeat as an error, which is
  # right for the five singleton kinds above and wrong here — two modules each
  # with a private `const Cap` is ordinary code. First wins, collisions are
  # recorded, and an ambiguous name resolves to nothing rather than to whichever
  # module happened to load first. A module's OWN const shadows all of this;
  # ast_query.constIntOf scans the local module before consulting the table.
  for lm in prog:
    for d in lm.m.decls(dkConst):
      semLayer.constsByModule.mgetOrPut(lm.m.id, initTable[string, Decl]())[d.name] = d
      if semLayer.constNames.hasKey(d.name) and
         semLayer.constNames[d.name] != d:
        semLayer.ambiguousConsts.incl(d.name)
      else:
        semLayer.constNames[d.name] = d

proc collectHandles(prog: seq[LoadedModule]) =
  ## The type each resource kind hands out, by name.
  for lm in prog:
    for d in lm.m.decls(dkResources):
      for k in d.resKinds: semLayer.handleTypes.incl resourceHandleName(k.name)

proc declRefFor(name: string): Expr =
  ## The dedicated reference node for a name found in one of the five
  ## tables, or nil if it names none of them. Checked in this order because
  ## the five sets are disjoint by construction (a name is declared as
  ## exactly one DeclKind) — order has no effect on the outcome.
  if semLayer.actorNames.hasKey(name):
    result = Expr(kind: exkActorRef, refName: name)
  elif semLayer.registerNames.hasKey(name):
    result = Expr(kind: exkRegisterRef, refName: name)
  elif semLayer.bufferNames.hasKey(name):
    result = Expr(kind: exkBufferRef, refName: name)
  elif semLayer.registryNames.hasKey(name):
    result = Expr(kind: exkRegistryRef, refName: name)
  elif semLayer.poolNames.hasKey(name):
    result = Expr(kind: exkPoolRef, refName: name)
  elif semLayer.slabNames.hasKey(name):
    result = Expr(kind: exkSlabRef, refName: name)
  elif semLayer.arenaNames.hasKey(name):
    result = Expr(kind: exkArenaRef, refName: name)
  elif semLayer.mixinNames.hasKey(name):
    result = Expr(kind: exkMixinRef, refName: name)
  else:
    return nil
  let d = case result.kind
    of exkActorRef: semLayer.actorNames[name]
    of exkRegisterRef: semLayer.registerNames[name]
    of exkBufferRef: semLayer.bufferNames[name]
    of exkRegistryRef: semLayer.registryNames[name]
    of exkPoolRef: semLayer.poolNames[name]
    of exkSlabRef: semLayer.slabNames[name]
    of exkArenaRef: semLayer.arenaNames[name]
    of exkMixinRef: semLayer.mixinNames[name]
    else: nil
  resolveTo(semLayer, result, d)

proc resolveRefsIn(e: Expr)  # forward: resolveVarSlot/resolveRefsIn recurse
                              # into each other (a slot may hold a name to
                              # replace; a replaced-or-kept node still needs
                              # its OWN children walked)

proc resolveVarSlot(e: Expr): Expr =
  ## `e`, or its replacement if `e` is a bare exkVar naming one of the five
  ## constructs — Capitalized only, matching the parser's own rule that
  ## these declarations (like fnsig/registry/pool/arena) must be. A local
  ## binding is never Capitalized by that same rule, so there is no
  ## shadowing question to ask here: this pass runs before typecheck even
  ## builds a scope, and does not need one.
  if e == nil: return e
  # The NAME is Capitalized, after any module type_identity put in front of
  # it (`a::Logger`, an actor two modules declare).
  let bare = if e.kind == exkVar: e.name.rsplit("::", 1)[^1] else: ""
  if bare.len > 0 and bare[0] in {'A'..'Z'}:
    let r = declRefFor(e.name)
    if r != nil:
      r.span = e.span
      return r
  resolveRefsIn(e)
  e

proc resolveRefsIn(e: Expr) =
  ## Rewrite every matching bare name reachable from `e`: each child slot
  ## (`ast_ops.childSlots`, the list `children` reads) is replaced when it
  ## holds one, and walked when it does not — resolveVarSlot recurses.
  ##
  ## A chain step is the one exception. Its target names a MEMBER
  ## (`..withDefaults`), never one of the declarations resolved here, so
  ## only the base and each step's argument are candidates.
  if e == nil: return
  if e.kind == exkChain:
    e.base = resolveVarSlot(e.base)
    for s in e.steps.mitems: resolveRefsIn(s.arg)
    return
  for s in e.childSlots: s = resolveVarSlot(s)

proc bindModules*(prog: seq[LoadedModule]) =
  ## Number the program's modules and point every reference to one at its id:
  ## an `import` at the module it loads, a `mod::name` at the module it
  ## reaches. Names stay for diagnostics; everything after this reads the id.
  for lm in prog: discard moduleId(lm.name)
  for lm in prog:
    for d in lm.m.decls(dkImport): d.importTarget = knownModule(d.name)
    for body in lm.m.bodies:
      for n in body.nodes:
        if n.kind == exkQualified and n.modulePath.len > 0:
          n.qualModule = knownModule(n.modulePath[0])

proc resolveDeclRefs*(prog: seq[LoadedModule]) =
  ## Entry point: build the five whole-program name tables, then rewrite
  ## every matching bare reference across every module's fn/task/const
  ## bodies. Run once, after load + injectImportedTypes, before typecheck.
  bindModules(prog)
  collectNames(prog)
  collectHandles(prog)
  for lm in prog:
    # Every body, as a SLOT: a body that is itself a bare name (an actor
    # field's initialiser, #87; a `+ Name` composition member of an object,
    # which parses as a nested dkExpr) is replaced, not just walked. The
    # composition case was missed once: `+ BulkOperations` stayed exkVar all
    # the way to typecheck.
    for s in lm.m.bodySlots: s = resolveVarSlot(s)
