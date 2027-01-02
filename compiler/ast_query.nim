# compiler/ast_query.nim
#
# The vocabulary for asking questions about a parsed program. Pure functions
# over the AST — nothing here holds state, touches a codegen context, or emits
# target syntax. Every helper answers one question about a Module/Decl/Expr.
#
# It exists because the same questions ("which decl is named X", "walk every
# extern member", "what are this fn's params") were open-coded as nested loops
# at ~60 sites across the two backends, lowering and the type checker. Written
# out by hand they bury the intent in traversal, and copies drift: two
# `lookupFnParams` disagreed about tasks for months because nothing put them
# side by side.
#
# Add a helper here rather than open-coding the loop again.
#
# PERFORMANCE — READ THIS BEFORE ADDING A CALL IN A HOT LOOP.
#
# The lookups here (findDecl, findFn, allFns) are LINEAR SCANS over a module's
# declaration list. One call is O(N) in the number of declarations; calling one
# per declaration is O(N²).
#
# That is measurable today. Between a 4,000-line and a 32,000-line module (8x
# the input), lex and parse both grow 8.9x — linear, as expected — while
# lowering grows 18.3x and typechecking 14.4x. The gap is these scans. Overall
# throughput falls from ~140K to ~100K lines/sec across that range
# (measured 2026-09; the per-phase bench that reproduced it was deleted, R12).
#
# Callers that need many lookups should build a table ONCE instead. The type
# checker already does: typecheck_state.nim fills `fnSigs` and `typeDecls`
# up front, so its hottest lookups are O(1) hash hits rather than scans, which
# is why it degrades noticeably less than lowering despite doing far more work.
#
# These scans are fine for a handful of lookups and fine at current program
# sizes — 32,000 lines still checks in about a third of a second. The fix, when
# a real program makes it hurt, is a name -> decl table built once per module
# and shared by every pass, not micro-optimizing the scan.
import ast, ast_ops, strutils, tables, sets, options, algorithm, sequtils
import resolution
import name_prefix
import scope
export scope
export strutils.repeat, strutils.capitalizeAscii

# `repeat` and `capitalize` used to be hand-written here and were byte-for-byte
# strutils. Re-exported instead so the backends that relied on getting them
# from this module still do, and so the codebase has one implementation rather
# than a stdlib one nobody reached for.
template capitalize*(s: string): string =
  ## Upper-cases the first character (ASCII only). An alias for
  ## `capitalizeAscii`, kept so existing backend call sites read unchanged.
  capitalizeAscii(s)

# --- Declaration lookup ----------------------------------------------------
#
# Every backend needs the same handful of questions answered about a Module:
# "which decl is named X", "walk every extern member", "is this type a C
# struct". Written by hand at each site these are 4-6 line nested loops that
# bury the intent; named here, the call site reads as the question it asks.
# Add a helper rather than open-coding the loop again.


proc isFixedArray*(t: Type): bool =
  ## `Array[N, T]` — a fixed-size array, whose length is part of its type.
  t != nil and t.kind == tkApp and t.base != nil and
    t.base.kind == tkNamed and t.base.name == "Array"

const EdgeName* = "tuckEdge"
  ## The container `lowering_recursive` gives a recursive sum's edge: a Seq of
  ## exactly one to every rule about values (`seqElem`), and to the emitters a
  ## type of its own, which C, Odin and D print as a pointer (#205). Nim still
  ## prints a seq: under `--mm:none` its `=` copies a seq of trees through type
  ## information, which no pointer's copy hook would see. No type of a program
  ## has the name: theirs are mangled.

proc isEdge*(t: Type): bool =
  t != nil and t.kind == tkApp and t.base != nil and
    t.base.kind == tkNamed and t.base.name == EdgeName

proc seqElem*(t: Type): Type =
  ## The element type of a `Seq[T]`, or nil for anything else. One predicate
  ## for the several places that used to re-test `tkApp and base.name ==
  ## "Seq"` by hand — the D backend's own type mapping, declaration types,
  ## `.len`/`.dup` decisions, and lowering_d's Seq-copy marking pass.
  if t != nil and t.kind == tkApp and t.base != nil and
     t.base.kind == tkNamed and t.base.name in ["Seq", EdgeName] and
     t.args.len == 1:
    t.args[0]
  else: nil

proc sourceKind*(arm: SelectArm): SelectSourceKind =
  ## What a task select arm's source string means.
  ##
  ## The parser concatenates a dotted source into one opaque string
  ## (`timeout.5s`), so a bare `arm.source == "timeout"` compare misses it —
  ## which is precisely how an arm the emitter could not lower reached a
  ## `discard` and had its body dropped in silence. Classify once, here, and
  ## let every backend match on the result exhaustively.
  if arm.source == "read": sskRead
  elif arm.source == "timeout": sskTimeout
  elif arm.source.startsWith("timeout."): sskTimeoutTyped
  else: sskOther

iterator decls*(m: Module, kind: DeclKind): Decl =
  ## Every non-nil top-level declaration of one kind.
  for d in m.decls:
    if d != nil and d.kind == kind: yield d

proc ownErrorPolicy*(m: Module): string =
  ## The policy `m`'s own `errors` block names, or "" when it has none.
  for d in m.decls:
    if d != nil and d.kind == dkErrors: return d.policyName
  ""

proc isFinishedModule*(m: Module): bool =
  ## A FINISHED module declares `errors [policy: strict]` (owner ruling
  ## 2026-11-22): it handles every error it raises, holds no stubs, and the
  ## importing application's policy does not reach it. Everything else is
  ## PARTIAL and follows the entry module's policy.
  ownErrorPolicy(m) == "strict"

proc findDecl*(m: Module, kind: DeclKind, name: string): Decl
  ## The named top-level declaration, or nil. Its body is beside `findFn`.

iterator externBlocks*(m: Module): Decl =
  ## `extern:` / `extern [c, ...]:` blocks, whose members are the signatures.
  for d in m.decls(dkExtern): yield d

iterator externMembers*(m: Module): Decl =
  ## Every member of every extern block, flattened. The common case: callers
  ## almost always want the members, not the block that holds them.
  for blk in m.externBlocks():
    for mem in blk.mixinMembers:
      if mem != nil: yield mem

iterator externFns*(m: Module): Decl =
  ## Extern FUNCTIONS only — skips the types and callback signatures that may
  ## share the block.
  for mem in m.externMembers():
    if mem.kind == dkFn and mem.isExtern: yield mem

proc renamedImport*(m: Module, name: string): Expr =
  ## `mod::old` for the `name` an import of `m` gave it, or nil.
  for imp in m.decls:
    if imp == nil or imp.kind != dkImport: continue
    for (old, renamed) in imp.importRenames:
      if renamed == name:
        return Expr(id: newNodeId(), kind: exkQualified, modulePath: @[imp.name],
                    qualName: old, qualModule: imp.importTarget)

proc exportedNames*(m: Module): (bool, HashSet[string]) =
  ## `public:` — the names this module lets an importer see, and whether it
  ## said anything at all.
  ##
  ## A module with NO public block exports everything, which is what every
  ## module written before the block existed relies on. A module WITH one
  ## exports exactly the listed names: the list is the contract surface, and
  ## a name absent from it is the module's own business.
  ##
  ## One list for every kind of name — fn, type, object, group, fnsig —
  ## because an importer resolves all of them the same way, by name. Tuck has
  ## no overloading, so the name alone is unambiguous.
  var names = initHashSet[string]()
  var declared = false
  for d in m.decls:
    if d != nil and d.kind == dkPublic:
      declared = true
      for n in d.publicNames: names.incl(n)
  (declared, names)

proc memberSeq*(d: Decl): seq[Decl] =
  ## WHICH field holds a decl's nested declarations. Pure dispatch — one field
  ## read per arm and no test, which is the whole reason it is split from
  ## `members` below: the nil filter repeated inside six arms made this a
  ## 20-branch proc rather than the lookup table it actually is.
  ##
  ## Every remaining kind is named rather than caught by `else: discard`, so a
  ## new DeclKind fails to compile here and gets decided instead of skipped.
  ##
  ## dkTask is the one worth pausing on: a task is NOT memberless, but what it
  ## holds is an Expr (fnBody), not a nested Decl, and this yields
  ## declarations. Callers that want bodies to walk must reach fnBody
  ## themselves — rewriteModule and lowerModule both do. lowerModule did not
  ## until 2026-08-15, and emitted an unlowered registry raise from every task
  ## body as a result.
  if d == nil: return @[]
  case d.kind
  of dkMixin, dkExtern, dkPending: d.mixinMembers
  of dkType: d.typeMembers
  of dkObject: d.objMembers
  of dkActor: d.handlers
  of dkInterface: d.ifaceMembers
  of dkGroup: d.groupMembers
  of dkTask, dkFn, dkRegistry, dkPool, dkSlab, dkArena, dkExpr, dkConst, dkRegister, dkBuffer, dkBind, dkDevice, dkSystem, dkFulfils,
     dkStaticAssert, dkErrors, dkImport, dkSelect, dkFnSig, dkSatisfies,
     dkWhen, dkPublic, dkResources: @[]

iterator members*(d: Decl): Decl =
  ## The declarations nested inside another, whichever field holds them.
  ## Callers that just want "everything inside this decl" should not have to
  ## know that a mixin uses mixinMembers and an object uses objMembers.
  for mem in d.memberSeq():
    if mem != nil: yield mem

proc declaredFields*(d: Decl): seq[FieldDef] =
  ## The fields a declaration introduces, whichever field holds them. A record
  ## type keeps them in its body; objects and actors have their own seq.
  if d == nil: return @[]
  case d.kind
  of dkType:
    if d.typeBody != nil and d.typeBody.kind == tkRecord: d.typeBody.fields
    else: @[]
  of dkObject: d.objFields
  of dkActor: d.actorFields
  else: @[]

proc composedName*(mem: Decl): string =
  ## The record a `+ Record` member composes in, or "" for any other member.
  if mem == nil or mem.kind != dkExpr or mem.expr == nil: return ""
  if mem.expr.kind != exkUnary or mem.expr.unaryOp != uoComposition: return ""
  let comp = mem.expr.operand
  if comp == nil or comp.kind != exkVar: "" else: comp.name

proc recordFieldsNamed(m: Module, name: string): seq[FieldDef] =
  ## The fields of every record type this module declares under `name`.
  for cd in m.decls:
    if cd == nil or cd.kind != dkType or cd.name != name: continue
    if cd.typeBody == nil or cd.typeBody.kind != tkRecord: continue
    for f in cd.typeBody.fields: result.add(f)

proc renamedFields*(fields: seq[FieldDef],
                    renames: seq[(string, string)]): seq[FieldDef] =
  ## `fields` as `+ Name {old -> new}` brings them in: a renamed field under
  ## its new name, the rest unchanged.
  for f in fields:
    var g = f
    for (old, renamed) in renames:
      if f.name == old: g.name = renamed
    result.add g

proc composedFields*(m: Module, d: Decl): seq[FieldDef] =
  ## An object's fields INCLUDING everything `+ Record` merges in — composition
  ## is set union (spec §4.5), so a composed field is the object's own as far
  ## as every later pass is concerned. Needs the module, which is why this is
  ## separate from declaredFields above.
  ##
  ## A composed MIXIN contributes member fns, not fields, and adds nothing here.
  if d == nil: return @[]
  result = declaredFields(d)
  if d.kind != dkObject: return
  for mem in d.objMembers:
    let name = composedName(mem)
    if name.len > 0:
      result.add renamedFields(recordFieldsNamed(m, name), mem.renames)

iterator allFns*(m: Module): Decl =
  ## Every fn in the module with a body to walk: top-level, plus the members
  ## of objects, manager types, mixins and actors. Passes that rewrite bodies
  ## (lowering) want exactly this set, and expressing it as a case statement
  ## per site is how dkActor came to be silently skipped.
  for d in m.decls:
    if d == nil: continue
    if d.kind == dkFn: yield d
    else:
      for mem in d.members():
        if mem.kind == dkFn: yield mem

iterator allFnsAndTasks*(m: Module): Decl =
  ## `allFns` and the tasks: every declaration with a body that owns its
  ## parameters. The ownership rules see all of them; the lowerings that
  ## handle tasks on their own keep to `allFns`.
  for d in m.decls:
    if d == nil: continue
    if d.kind in {dkFn, dkTask}: yield d
    else:
      for mem in d.members():
        if mem.kind == dkFn: yield mem

# FINDING A DECLARATION BY NAME. Every pass asks, for nearly every node, so a
# walk over the module's declarations made each pass cost its size squared.
# The answer comes from an index, made at the first question and made again
# when the list is seen to differ or something was renamed (`declsChanged`).

type NameIndex = ref object
  first, last: Decl              ## the list indexed: its ends and its length
  count: int
  byKind: Table[(DeclKind, string), Decl]
  fns: Table[string, Decl]       ## what `findFn` answers

const FewDecls = 12
  ## Up to here the walk is quicker than keeping an index.

var
  indexes: Table[pointer, NameIndex]   ## by the list's first declaration
  indexedAt = -1                       ## the `declsVersion` they hold for

proc scanDecl(m: Module, kind: DeclKind, name: string): Decl =
  for d in m.decls(kind):
    if d.name == name: return d
  nil

iterator callable(m: Module): Decl =
  ## The fns a call by name can reach: see `findFn`.
  for d in m.decls:
    if d == nil: continue
    if d.kind == dkTask or d.kind == dkFn and not d.isPending: yield d
    if d.kind in {dkMixin, dkExtern, dkPending, dkType}:
      for mem in d.members():
        if mem.kind == dkFn and not mem.isPending: yield mem

proc scanFn(m: Module, name: string): Decl =
  for d in m.callable:
    if d.name == name: return d
  nil

proc newIndex(m: Module): NameIndex =
  result = NameIndex(first: m.decls[0], last: m.decls[^1], count: m.decls.len)
  for d in m.decls:
    if d != nil: discard result.byKind.hasKeyOrPut((d.kind, d.name), d)
  for d in m.callable: discard result.fns.hasKeyOrPut(d.name, d)

proc indexOf(m: Module): NameIndex =
  if indexedAt != declsVersion:
    indexes.clear
    indexedAt = declsVersion
  let key = cast[pointer](m.decls[0])
  result = indexes.getOrDefault(key)
  if result == nil or result.count != m.decls.len or result.last != m.decls[^1]:
    result = m.newIndex
    indexes[key] = result

proc findDecl*(m: Module, kind: DeclKind, name: string): Decl =
  if m.decls.len <= FewDecls: return m.scanDecl(kind, name)
  result = m.indexOf.byKind.getOrDefault((kind, name))
  when defined(checkIndex):
    doAssert result == m.scanDecl(kind, name), "findDecl: a stale index at '" & name & "'"

proc findFn*(m: Module, name: string): Decl =
  ## The fn declaration named `name`, wherever it sits: top level, or a member
  ## of a mixin/extern block or a manager type. Pending stubs do not count,
  ## wherever they sit — they have no body to call, and their emitted stub
  ## takes ONE generic payload rather than the params they declare, so a
  ## caller that found them here would explode the record into three args
  ## against a one-arg stub. (The top-level half of that test was missing
  ## until `...` started producing top-level pending fns; only a `pending:`
  ## block, whose members the loop below covers, could make one before.)
  ## One lookup behind every "what are this fn's params" question; callers that
  ## only need a bool or the param list read it off the returned Decl.
  if m.decls.len <= FewDecls: return m.scanFn(name)
  result = m.indexOf.fns.getOrDefault(name)
  when defined(checkIndex):
    doAssert result == m.scanFn(name), "findFn: a stale index at '" & name & "'"

proc isImportedCopy*(d: Decl): bool =
  ## Is `d` an importer's copy of another module's type or object
  ## (modules.injectImportedTypes)? Its origin checks and emits it.
  d != nil and d.origin != NoModule

proc declaresFn*(m: Module, name: string): bool {.inline.} =
  ## Does this module declare a fn by this name (wherever it sits)?
  m.findFn(name) != nil

proc raiseProcName*(registry, event: string): string =
  ## What `Registry.raise Event {...}` becomes: a call to this proc, which each
  ## backend generates beside the registry. ONE spelling for the lowering that
  ## makes the call and the emitters that define it.
  "raise_" & registry & "_" & event

proc findObjectMember*(obj: Decl, name: string): Decl
proc implementingName*(obj: Decl, iface, member: string): string

proc implVarName*(iface, member, satisfier: string): string =
  ## The function reference an interface's module keeps for one contract member
  ## of one satisfier whose data moved to a generated module (iface_hoist): the
  ## satisfier's module assigns its member there at start-up, and the interface
  ## module's own dispatch calls through it.
  "tuckImpl_" & iface & "_" & member & "_" & satisfier

proc isMovedSatisfier*(m: Module, iface: Decl, s: Decl): bool =
  ## Is `s` a satisfier of `iface` whose members this module cannot call
  ## directly: its data moved to a generated module and it is not declared
  ## here? Calls to its members go through `implVarName`.
  if s == nil or s.hoistedTo == "": return false
  for d in m.decls:
    if d != nil and d.kind == dkObject and d.name == s.name and
       not isImportedCopy(d): return false
  true

proc implVarMember*(m: Module, name: string): Decl =
  ## The satisfier's member (this module holds its signature only) that the
  ## function reference `name` stands for, or nil when `name` is not one.
  for i in m.decls(dkInterface):
    if isImportedCopy(i): continue
    for c in m.decls(dkObject):
      if not isImportedCopy(c) or c.hoistedTo == "" or i.name notin c.satisfies:
        continue
      for mem in i.ifaceMembers:
        if mem != nil and implVarName(i.name, mem.name, c.name) == name:
          return findObjectMember(c, implementingName(c, i.name, mem.name))

proc declaresImplVar(m: Module, name: string): bool =
  m.implVarMember(name) != nil

proc declaresRaiseProc(m: Module, name: string): bool =
  for d in m.decls(dkRegistry):
    for v in d.variants:
      if raiseProcName(d.name, v.name) == name: return true

proc declaresCallable*(m: Module, name: string): bool =
  ## A fn, or the raise proc a registry generates for one of its events: what
  ## a call by this name can reach in `m`. Odin and D qualify a call with the
  ## module that declares it (R11, A37).
  m.declaresFn(name) or m.declaresRaiseProc(name) or m.declaresImplVar(name)

proc callableOrigin*(m: Module, real: ModuleMap, name: string): ModuleId =
  ## The module a bare call `name` in `m` reaches, or NoModule when `m`
  ## declares it or nobody does. (The first declaration met in the whole
  ## program was taken once: A92, console's `readLine` called as sys.io's
  ## generic one.)
  if name == "": return NoModule
  homeWhere(m, real, name, asked, asked.declaresCallable(name))

iterator cCallbackSigs*(m: Module, real: ModuleMap): tuple[sig: Decl, origin: ModuleId] =
  ## Every C-callback fnsig `m` can hand a fn to: its own extern blocks' first,
  ## then those of each module it IMPORTS, in import order. `origin` is
  ## NoModule for `m`'s own. Looking in `m` alone missed a binding module
  ## generated apart from its user (h2tuck's output): `:fn` passed to an
  ## imported extern took no C convention, on all three backends.
  for mem in m.externMembers():
    if mem.kind == dkFnSig and mem.sigIsCCallback: yield (mem, NoModule)
  for d in m.decls(dkImport):
    if d.importTarget notin real or d.importTarget == m.id: continue
    for mem in real[d.importTarget].externMembers():
      if mem.kind == dkFnSig and mem.sigIsCCallback: yield (mem, d.importTarget)
proc params*(d: Decl): seq[Param] =
  ## A callable's parameters, in order. Tasks keep theirs in a separate field
  ## from fns; callers asking "what does this take" should not have to care.
  if d == nil: return @[]
  if d.kind == dkTask: d.fnParams else: d.fnParams

proc paramNames*(d: Decl): seq[string] =
  ## A callable's parameter names, in order; empty for nil.
  for p in d.params(): result.add(p.name)

proc paramTypes*(d: Decl): seq[Type] =
  ## A callable's parameter types, in order; empty for nil.
  for p in d.params(): result.add(p.typ)

proc declHasInvariants*(d: Decl): bool =
  ## A type declaration carrying an `invariant:` block (stored as dkExpr members).
  if d == nil: return false
  for member in d.typeMembers:
    if member.kind == dkExpr: return true
  false

proc hasInvariants*(m: Module, name: string): bool =
  ## A declared type carrying an `invariant:` block.
  declHasInvariants(m.findDecl(dkType, name))

proc validatesItself*(m: Module, e: Expr): bool =
  ## Does emitting this expression ALREADY validate its own invariants?
  ##
  ## A construction of an invariant-carrying type does: every backend wraps it
  ## at the construction site. A `return` of that same expression then wrapped
  ## it a SECOND time, on a value nothing touched in between —
  ## `__validated_T(__validated_T(T{...}))` on Odin and D, and the same shape
  ## with two nested `let`s on Nim. Correct, but twice the work, and an
  ## invariant is arbitrary user code on a target where that is not free.
  ##
  ## Deliberately narrow: ONLY the expression node that IS the construction.
  ## A variable, a field read, a call result — anything that could have been
  ## produced elsewhere — must still be checked on the way out, because
  ## nothing here proves where it came from.
  if e == nil or e.kind != exkCall or e.callee == nil: return false
  if e.callee.kind != exkVar: return false
  hasInvariants(m, e.callee.name)

proc foreignInvariant*(m: Module, callee: Decl): string =
  ## The invariant-carrying type an extern hands back, or "": a value from
  ## outside the checked world is validated at the CALL, since no Tuck body
  ## made it. Asked of the declaration the call reaches. By name, in a table of
  ## the module's own externs, an imported one's value went unchecked (#355).
  if callee != nil and callee.isExtern and callee.fnReturnType != nil and
     callee.fnReturnType.kind == tkNamed and
     hasInvariants(m, callee.fnReturnType.name): callee.fnReturnType.name
  else: ""

proc isForeign*(callee: Decl): bool =
  ## Is it an extern that names its own code: a C function, an `[emit:]`, an
  ## `impl:`? A `push` of theirs is not the runtime's (#355).
  callee != nil and callee.isExtern and
    (callee.externHeader != "" or callee.externEmit != "" or callee.externImpl.len > 0)

proc runtimeName*(d: Decl): string =
  ## The runtime fn an extern stands for; "" when the program brings the code.
  if d == nil or d.kind != dkFn or not d.isExtern or d.externHeader != "" or
     d.externLib != "" or d.externImpl.len > 0: ""
  elif d.externEmit != "": d.externEmit
  else: d.name

proc typeBodyKind*(m: Module, name: string): TypeKind =
  ## The shape of a declared type's body, or tkNamed when there is no such
  ## declaration. Distinguishes a record from a sum without re-walking decls.
  let d = m.findDecl(dkType, name)
  if d == nil or d.typeBody == nil: return tkNamed
  d.typeBody.kind

iterator sumTypes*(m: Module): Decl =
  ## Declared sum types (`type X = {A, B}` and payload-carrying variants).
  for d in m.decls(dkType):
    if d.typeBody != nil and d.typeBody.kind == tkSum: yield d

const WideInts* = ["int", "i64", "u64", "usize"]
  ## The integers no wider one holds the exact `+ - *` of.

proc isRecordType*(m: Module, name: string): bool =
  ## `{fields} TypeName` — construction of a declared record type. An OBJECT
  ## constructs the same way (named fields, not positional), so it answers true
  ## here too; without it a backend emitted `tuck_Dog("rex")`, which neither
  ## Nim nor Odin accepts.
  if m.typeBodyKind(name) == tkRecord: return true
  for d in m.decls:
    if d != nil and d.kind == dkObject and d.name == name: return true
  false

proc isErrEnumRef*(m: Module, e: Expr): bool =
  ## `err Enum.Variant` — a reference to a declared error enum's variant?
  if e == nil or e.kind != exkField or e.receiver == nil or
     e.receiver.kind != exkVar: return false
  m.typeBodyKind(e.receiver.name) == tkSum

proc isDistinctAlias*(body: Type): bool =
  ## Does this alias declare a type the compiler must keep SEPARATE from its
  ## base? `distinct` says so outright; an overflow mode implies it, because
  ## the ATTRIBUTE is what changes behaviour (user ruling) and it is
  ## meaningless on a bare alias — an alias IS its base type and cannot carry
  ## different arithmetic.
  ##
  ## Shared by the CHECKER and every backend: the backends had already
  ## drifted from each other (and the checker kept only `distinct` nominal, so
  ## a `[wrapping]` type lost its name at the first annotation): the Nim backend matched
  ## all four names, the Odin backend only "distinct", so `u16 [saturating]`
  ## emitted `distinct uint16` on Nim and a plain `:: u16` alias on Odin —
  ## freely mixable with any other u16. Same question, one answer.
  if body == nil: return false
  for a in body.attrs:
    if a.name in ["distinct", "saturating", "wrapping", "trapping"]:
      return true
  false


const OverflowRules* = ["trapping", "wrapping", "saturating"]

proc overflowRule*(body: Type): string =
  ## What a type declared over an integer does when a value does not fit, as
  ## its attribute says it, or "".
  if body != nil:
    for a in body.attrs:
      if a.name in OverflowRules: return a.name

const BitCasts* = {"f64ToBits": ("f64", "u64"), "f64FromBits": ("u64", "f64"),
                   "f32ToBits": ("f32", "u32"), "f32FromBits": ("u32", "f32")}.toTable
  ## std/bits' four bit casts (ruled 2026-12-30): a float and the unsigned
  ## integer of its size, each read as the other. Safe because they are only
  ## these four: every bit pattern is a value of both types. No general cast.
  ## A call becomes a `chBits` conversion (lowering_conversions); Odin's and
  ## D's forwarders, which a fn reference reaches, are the cast too.

proc isBitCast*(d: Decl): bool =
  ## std/bits' `f64ToBits` or a twin: a runtime extern no runtime carries.
  d != nil and d.kind == dkFn and d.isExtern and d.name in BitCasts and
    d.externHeader == "" and d.externImpl.len == 0

proc convertedValue*(e: Expr): Expr =
  ## The one value the call `{value: n} T` or `n T` hands over, or nil.
  if e.args.len != 1: return nil
  let a = e.args[0]
  if a.kind != exkStruct: a
  elif a.fields.len == 1: a.fields[0].value
  else: nil

proc floatLiteral*(e: Expr): Option[float] =
  ## The number a float literal writes, negated or not.
  if e == nil: return
  if e.kind == exkUnary and e.unaryOp == uoNeg:
    let v = floatLiteral(e.operand)
    if v.isSome: return some(-v.get)
  if e.kind == exkLit and e.litKind == lkFloat:
    try: return some(parseFloat(e.litValue.replace("_", "")))
    except ValueError: discard

proc declSaturatingType*(d: Decl): Type =
  ## The underlying Type of a `[saturating]` type declaration, or nil.
  if d == nil or d.typeBody == nil or d.typeBody.kind != tkNamed: return nil
  for a in d.typeBody.attrs:
    if a.name == "saturating": return d.typeBody
  nil

proc isValueIf*(e: Expr): bool

proc hasProbes*(m: Module): bool =
  ## Does a debug build track a value in this module (probes)?
  for b in m.bodies:
    for n in b.nodes:
      if n.kind == exkProbe: return true
  false

proc isStatementBranch*(b: Expr): bool =
  ## A one-line branch that is a STATEMENT, not a value: an assignment, a
  ## `return`, `raise`, `break`, `continue`, `discard` or `send` — or an `if`
  ## that is itself the statement form (an `elif` chain lands here).
  b != nil and (b.kind in {exkAssign, exkAppend, exkDrop, exkReset, exkProbe, exkBracketAssign, exkReturn,
                           exkRaise, exkBreak, exkContinue, exkDiscard,
                           exkSend} or
                (b.kind == exkIf and not isValueIf(b)))

proc isValueIf*(e: Expr): bool =
  ## An `if` used as a VALUE rather than a statement (ruling R2):
  ## `let x = if c: a else: b`. Both branches must be present, neither may
  ## be a block — a block body is the statement form, written across lines —
  ## and neither may be a statement (R3, ruled 2026-09-28): `if n > 9: n = 0
  ## else: n = n + 1` is the statement `if` on one line. It checked and then
  ## built on no backend (a bare expression on Nim, a ternary of assignments
  ## on Odin and D). The distinction is syntactic on purpose: it is visible
  ## at the call site, so no type inference decides how the same source emits.
  e != nil and e.kind == exkIf and
  e.thenBranch != nil and e.thenBranch.kind != exkBlock and
  e.elseBranch != nil and e.elseBranch.kind != exkBlock and
  not isStatementBranch(e.thenBranch) and not isStatementBranch(e.elseBranch)

proc isElif*(e: Expr): bool =
  ## Is `e`, an `if`'s else branch, a statement `if` of its own (an `elif`)?
  e != nil and e.kind == exkIf and not isValueIf(e)

proc isSingleFieldPayload*(e: Expr): bool =
  ## A payload carrying exactly one field: `{n}`, `{value: 5}`, `{host: h}`.
  e != nil and e.kind == exkStruct and e.fields.len == 1

proc soleFieldValue*(e: Expr): Expr =
  ## The value inside a single-field payload, else the expression itself.
  ## `{value: 5}` unwraps to `5`; anything else passes through untouched.
  if isSingleFieldPayload(e): e.fields[0].value else: e

proc isBareValuePayload*(e: Expr): bool =
  ## A payload holding one BARE value rather than a named pair: `{n}` or the
  ## `{value: x}` spelling of the same thing. `{host: 80}` is NOT bare — it
  ## names a specific field, which is a mutator fn's job, not a `..` set.
  ##
  ## The parser spells a bare `{n}` as the pair `(n, <var n>)`, so a field
  ## whose name equals its own variable's name is the bare form.
  if not isSingleFieldPayload(e): return false
  let f = e.fields[0]
  f.name == "value" or
    (f.value != nil and f.value.kind == exkVar and f.value.name == f.name)

proc patternLit*(p: Pattern): Expr =
  ## The expression a literal pattern compares with. A negative number is the
  ## negation of its magnitude, the shape an expression gives it.
  let negative = p.litKind in {lkInt, lkFloat} and p.litValue.startsWith("-")
  result = Expr(span: p.span, kind: exkLit, litKind: p.litKind,
                litValue: if negative: p.litValue[1 .. ^1] else: p.litValue)
  if negative:
    result = Expr(span: p.span, kind: exkUnary, unaryOp: uoNeg, operand: result)

proc alternatives*(p: Pattern): seq[Pattern] =
  ## The patterns an arm tests, any of which picks it: the parts of
  ## `["GET", "DEL"]:` (#196), or `p` alone. Every stage that asks what an arm
  ## names asks this, so one name and several are read by the same code.
  if p == nil: @[]
  elif p.kind == pkOr: p.left.alternatives & p.right.alternatives
  else: @[p]

proc namesTag*(p: Pattern): bool =
  ## Is `p` one bare variant name, so its arm knows the subject's payload? An
  ## arm of several alternatives knows only that it is one of them.
  p != nil and p.kind == pkVar and '.' notin p.name

proc isErrTag*(p: Pattern): bool =
  ## An error's qualified name (`ParseError.Empty`, written by the checker).
  p.kind == pkVar and '.' in p.name

proc testsError*(arm: MatchArm): bool =
  ## Does this arm of a `match r.err` name an error?
  for p in arm.pattern.alternatives:
    if p.isErrTag: return true

proc genPatternStr*(p: Pattern): string =
  ## A pattern's spelling as a case label. An or-pattern is its alternatives,
  ## comma-separated — `of 0, 4, 5` in Nim, `case 0, 4, 5` in Odin and D; a
  ## lowered decision table groups its keys this way.
  ##
  ## Exhaustive, with no `else`: this ended in `else: "_"`, so a pattern kind
  ## it did not know printed as the CATCH-ALL — an or-pattern would have
  ## become `case:` in every backend, silently matching everything.
  if p == nil: return "_"
  case p.kind
  of pkWild: "_"
  of pkVar: p.name
  of pkBind: raiseAssert "genPatternStr: a binding arm reached an emitter " &
                        "unlowered (lowering_match_binds)"
  of pkTypeTest: raiseAssert "genPatternStr: a type-test arm reached an " &
                            "emitter unlowered (lowering_iface)"
  of pkLit:
    # A string pattern is a string literal in every backend's `case`. It was
    # printed bare, so `"GET":` became `of GET:` and no `match` on a str ever
    # compiled (A99).
    if p.litKind == lkStr: "\"" & escapeStringLit(p.litValue) & "\""
    else: p.litValue
  of pkOr: genPatternStr(p.left) & ", " & genPatternStr(p.right)
  of pkRecord, pkTuple: "_"   # destructuring binds; as a label it tests nothing

proc armReturns(b: Expr): bool =
  ## An arm body that leaves the fn on its own: a `return`, a block ending in
  ## one, or a `match` all of whose arms do (a tail `match` of `match`es, each
  ## answering with `return`, is control flow all the way down).
  if b == nil: return false
  if b.endsProgram: return true
  case b.kind
  of exkReturn: true
  of exkBlock:
    b.stmts.len > 0 and b.stmts[^1] != nil and armReturns(b.stmts[^1])
  of exkMatch:
    if b.subject == nil or b.arms.len == 0: return false
    for arm in b.arms:
      if not armReturns(arm.body): return false
    true
  of exkIf: armReturns(b.thenBranch) and armReturns(b.elseBranch)
  else: false

proc matchArmsReturn*(m: Expr): bool =
  ## True when the arms produce control flow rather than values — a block arm
  ## ending in `return`, a bare `return`, or a nested `match` that returns in
  ## every arm. Such a match is already the function's result and must not be
  ## wrapped in another return.
  ## An `if` is judged as a `match` is: its branches are the arms, and an
  ## `elif` chain is one list of them.
  if m.kind == exkIf:
    let rest = m.elseBranch
    if rest == nil: return true    # a path that gives no value
    return armReturns(m.thenBranch) or
      (if rest.kind == exkIf: matchArmsReturn(rest) else: armReturns(rest))
  for arm in m.arms:
    if armReturns(arm.body): return true
  false

proc hasBlockBranch*(i: Expr): bool =
  ## Is any branch of this `if` / `elif` chain an indented block?
  for b in [i.thenBranch, i.elseBranch]:
    if b == nil: continue
    if b.kind == exkBlock or (b.kind == exkIf and hasBlockBranch(b)): return true

proc implicitTailValue*(body: Expr): Expr =
  ## The expression a fn body's value falls off the end as — its last
  ## statement, when that is a value rather than control flow — or nil.
  ##
  ## One definition for the two readers that must agree: lowering, which
  ## makes it an explicit `return` (injectTailReturn, from lowerTailReturns),
  ## and the checker's
  ## variant tracing (typecheck_flow), which must count what it yields.
  ## They used to keep two exclusion lists; the checker's lacked a tail
  ## `match`, so a fn returning `Closed` early and `Open` from a tail match
  ## was traced as returning only `Closed`, and an illegal transition out of
  ## `Open` checked clean.
  if body == nil or body.kind != exkBlock or body.stmts.len == 0: return nil
  let lastS = body.stmts[^1]
  if lastS == nil or lastS.endsProgram: return nil
  # (A tail `..` chain is the base as its steps leave it: lowering_chains
  # writes that `return`, so no chain reaches here.)
  case lastS.kind
  of exkMatch:
    # `match subject:` whose arms are VALUES is an expression, so the tail
    # match is the fn's result. Arms that return on their own already are
    # the result — wrapping those in `return (case ...)` asks Nim to type a
    # case expression whose branches never produce a value. (A decision
    # table — subject == nil — keeps its per-row returns.)
    if lastS.subject != nil and not matchArmsReturn(lastS): lastS else: nil
  of exkIf:
    # `if c: a else: b` in tail position is the fn's result, as a `match` is.
    # One written in blocks is the statement form and has no value (R2/R3).
    if lastS.isMatch or not hasBlockBranch(lastS):
      if matchArmsReturn(lastS): nil else: lastS
    else: nil
  of exkReturn, exkRaise, exkFor, exkWhile, exkBreak, exkContinue,
     exkAssign, exkAppend, exkDrop, exkReset, exkProbe, exkBlock, exkSelect, exkSend, exkDiscard,
     exkTripleDot, exkEnter, exkHandover, exkRestart, exkResConn:
    nil
  of exkLit, exkVar, exkField, exkQualified, exkStruct, exkList, exkFill, exkCall,
     exkChain, exkBinary, exkUnary, exkCast, exkBracket, exkBracketAssign, exkImport,
     exkCombinator, exkActorRef, exkRegisterRef, exkBufferRef, exkRegistryRef, exkPoolRef, exkSlabRef, exkArenaRef,
     exkMixinRef, exkCritical, exkDefer, exkFinish, exkHandleOpen, exkAcquire, exkOrdinal, exkValidate,
     exkIfaceCall, exkIfaceIs, exkLatestIs, exkStateIs, exkIs, exkShareRef, exkIfacePayload, exkPoolOp, exkSlabCell, exkSlabOp, exkArenaReset, exkWrapOk,
     exkAbsent, exkCopy, exkEmpty:
    lastS

proc raisesInArm(v: Expr): bool =
  ## Is an arm of the value `if` or `match` an `err X`, at any depth of arms?
  case v.kind
  of exkRaise: true
  of exkIf: raisesInArm(v.thenBranch) or v.elseBranch != nil and raisesInArm(v.elseBranch)
  of exkMatch: v.arms.anyIt(it.body != nil and raisesInArm(it.body))
  else: false

proc returning(v: Expr): Expr =
  ## `return v`; where an arm of `v` is an `err X`, which is no value to give
  ## back but a way out, the `return` goes into the arms that have one.
  if v.kind == exkRaise: return v
  if not raisesInArm(v): return Expr(span: v.span, kind: exkReturn, returnVal: v)
  if v.kind == exkIf:
    v.thenBranch = returning(v.thenBranch)
    v.elseBranch = returning(v.elseBranch)
  else:
    for arm in v.arms.mitems: arm.body = returning(arm.body)
  v

proc injectTailReturn*(body: Expr) =
  ## Turn a value-returning fn body's trailing value (implicitTailValue) into
  ## an explicit `return`, leaving control-flow tails and decision tables
  ## alone. Lowering's job (lowering.lowerTailReturns), for every backend.
  let v = implicitTailValue(body)
  if v != nil:
    body.stmts[^1] = returning(v)


# --- sketch-mode type queries --------------------------------------------
#
# Both backends that must NAME a type (Odin and D — Nim infers) need these,
# and both had grown a private byte-identical copy. Shared here rather than
# in one backend's util module, since neither owns the question.

proc typeMentionsName*(t: Type, name: string): bool

proc anyMentionName(ts: seq[Type], name: string): bool =
  ## Does any type in `ts` mention the type name `name`? The seq case of
  ## `typeMentionsName`.
  for t in ts:
    if typeMentionsName(t, name): return true
  false

proc fieldsMentionName(fs: seq[FieldDef], name: string): bool =
  ## Does any field's type mention the type name `name`? The field-list case
  ## of `typeMentionsName`, for records and sum variants.
  for f in fs:
    if typeMentionsName(f.typ, name): return true
  false

proc typeMentionsName*(t: Type, name: string): bool =
  ## Does `name` appear anywhere in this type as written? Answers whether a
  ## type param is reachable from a parameter list at all — the predicate both
  ## the checker (deciding a call needs explicit type arguments) and the Odin
  ## backend (deciding which ones to pass) ask, so it is one proc.
  ##
  ## Every arm named rather than caught by a fallthrough: Type is a variant
  ## object, so reading `members` on a tkApp is a FieldDefect at runtime, not a
  ## compile error — which is exactly how a first cut of this crashed the
  ## checker on `Mapper[int, str]`.
  if t == nil or name == "": return false
  case t.kind
  of tkNamed: t.name == name
  of tkTuple: anyMentionName(t.elems, name)
  of tkApp: typeMentionsName(t.base, name) or anyMentionName(t.args, name)
  of tkFunc: anyMentionName(t.params, name) or typeMentionsName(t.result, name)
  of tkRecord: fieldsMentionName(t.fields, name)
  of tkUnion: anyMentionName(t.members, name)
  of tkEffect: typeMentionsName(t.inner, name)
  else: false

proc hasMissingType*(t: Type): bool =
  ## Does this type have a hole — a nil where a type belongs — anywhere
  ## inside it, or is it nil outright? A backend that must spell a type needs
  ## to know before it tries. (There was once a named `missing type`
  ## sentinel as well; the checker now reports instead of stamping one.)
  if t == nil: return true
  case t.kind
  of tkNamed: false
  of tkApp:
    if hasMissingType(t.base): return true
    for a in t.args:
      if hasMissingType(a): return true
    false
  of tkRecord:
    for f in t.fields:
      if hasMissingType(f.typ): return true
    false
  of tkTuple:
    for el in t.elems:
      if hasMissingType(el): return true
    false
  else: false

proc inferLitType*(e: Expr): Type =
  ## Best-effort type for a literal the checker could not type — sketch mode,
  ## where a shape still has to be emitted. The checker's own stamp wins when
  ## it says anything useful.
  if e != nil and semLayer.typeFor(e) != nil and
     not hasMissingType(semLayer.typeFor(e)): return semLayer.typeFor(e)
  if e != nil and e.kind == exkLit:
    case e.litKind
    of lkStr: return Type(kind: tkNamed, name: "str")
    of lkBool: return Type(kind: tkNamed, name: "bool")
    of lkFloat: return Type(kind: tkNamed, name: "f64")
    else: return Type(kind: tkNamed, name: "int")
  nil

# --- backend-shared call/expression predicates ----------------------------
#
# Questions every backend asks of the same node and gets the same answer to.
# They lived as private copies in each emitter, which is how one gets fixed
# and the others do not — the injectTailReturn drift (an invalid-Odin bug for
# any match-with-returns) was exactly that, so these are shared on purpose.
#
# The test for belonging here: the answer depends only on the AST and the
# checker, never on the target language.

proc isStr*(t: Type): bool =
  ## Is `t` the builtin `str` type? Strings get their own overwrite rule in
  ## ownership (a literal is static storage, not an owned buffer), and they
  ## are the only type whose temporaries lowering_strtemps names and frees.
  t != nil and t.kind == tkNamed and t.name == "str"

proc isStringConcat*(e: Expr): bool =
  ## `+` over strings. Every backend spells the RESULT differently (Nim `&`,
  ## D `~`, a runtime call in Odin) but they all ask this same question.
  if e == nil or e.kind != exkBinary: return false
  if e.binOp != boAdd or e.left == nil: return false
  let lt = semLayer.typeFor(e.left)
  lt != nil and lt.kind == tkNamed and lt.name in ["str", "string"]

proc isRecordConstruction*(m: Module, e: Expr): bool =
  ## `{fields} TypeName` — a construction, not a call.
  e != nil and e.kind == exkCall and e.args.len == 1 and
    e.args[0].kind == exkStruct and
    e.callee != nil and e.callee.kind == exkVar and
    isRecordType(m, e.callee.name)

type StatusCase* = enum
  ## What a `T?`, `T!` or `T?!` can be: the arms of a match on one.
  scOk = "ok", scNone = "none", scErr = "err"

proc fieldOf*(c: StatusCase): string =
  ## The field that asks "is it this case?". `ok` is Tuck's own; the other two
  ## no program can spell (`wrapper_match` builds them).
  if c == scOk: "ok" else: $c & "?"

proc statusAsked*(e: Expr): StatusCase =
  ## Which case the status test `e` asks about.
  for c in StatusCase:
    if e.fieldName == fieldOf(c): return c

proc isResultStatusTest*(e: Expr): bool =
  ## `r.ok` on a !T/?T value is a STATUS test, not a field read.
  if e == nil or e.kind != exkField: return false
  if e.fieldName notin ["ok", "none?", "err?"] or e.receiver == nil: return false
  let rt = semLayer.typeFor(e.receiver)
  rt != nil and rt.kind == tkApp and rt.base != nil and
    rt.base.kind == tkNamed and rt.base.name in ["!", "?", "!?"]

proc returnsValue*(d: Decl): bool =
  ## Does this fn hand back something a caller can use?
  d != nil and d.fnReturnType != nil and
    not (d.fnReturnType.kind == tkNamed and
         d.fnReturnType.name in ["void", "unit"])

proc memberOwner*(m: Module, recvT: Type): string =
  ## The object type a member call dispatches on, or "" when the receiver is
  ## not an object (a record's `.fn` is a free fn and keeps its bare name).
  if recvT == nil or recvT.kind != tkNamed: return ""
  if m.findDecl(dkObject, recvT.name) != nil: recvT.name else: ""

proc memberDeclOf*(m: Module, owner, calleeName: string): Decl =
  ## The member fn of object `owner` a call named `calleeName` reaches, or nil
  ## when `owner` declares no such member.
  if owner == "": return nil
  for d in m.decls:
    if d == nil or d.kind != dkObject or d.name != owner: continue
    for mem in d.objMembers:
      if mem == nil or mem.kind != dkFn: continue
      # The callee may arrive MANGLED and the member never is: mangling
      # renames a module's own decls, not an object's members, so a stamped
      # `noise` becomes `tuck_noise` whenever a top-level fn shares the name.
      # Both spellings mean this member. Same comparison
      # resolution.poolHandleName makes, for the same reason.
      if spells(calleeName, mem.name, nkFn):
        return mem
  nil

proc memberCalleeOf*(m: Module, owner, calleeName: string): string =
  ## The qualified name a member call must emit, or "" when `calleeName` is
  ## not a member of `owner`.
  ##
  ## A member call arrives as a bare-name callee with the receiver as args[0]
  ## (the checker's rewrite), so the name alone cannot say which fn is meant
  ## once a top-level fn shares it. The receiver's TYPE can, and the
  ## declaration emitted under exactly this name — deriving it here is what
  ## keeps the two in step.
  let mem = memberDeclOf(m, owner, calleeName)
  if mem == nil: "" else: memberProcName(owner, mem.name)

proc writesSelf*(res: Resolution, mem: Decl): bool =
  ## Does object member `mem` change its `self` (typecheck.checkSelfWrites)?
  ## Only such a member takes `self` by reference in a backend; one that
  ## reads takes it by value, so it may be called on a parameter or a `let`.
  mem != nil and mem.id.isSet and mem.id in res.selfWriters

proc receiverOf*(res: Resolution, e: Expr): Expr =
  ## The object a member call is made on: its first argument, or the `self` of a
  ## payload literal (`{self: c} bump`).
  if e.args.len == 0: return nil
  result = e.args[0]
  if result != nil and result.kind == exkStruct:
    for f in result.fields:
      if f.name == "self": return f.value

proc memberRecvType*(res: Resolution, e: Expr): Type =
  ## A member call's receiver type: args[0]'s (the checker's rewrite), or the
  ## `self` field's of a payload literal (`{self: c} bump`).
  result = res.typeFor(e.args[0])
  if e.args[0].kind == exkStruct:
    for f in e.args[0].fields:
      if f.name == "self": result = res.typeFor(f.value)

proc memberCallDecl*(res: Resolution, m: Module, e: Expr): Decl =
  ## The member fn a call reaches, by its receiver's type — the declaration
  ## `memberCallee` names — or nil when it is not a member call.
  if e == nil or e.kind != exkCall or e.callee == nil or
     e.callee.kind != exkVar or e.args.len < 1 or e.args[0] == nil:
    return nil
  memberDeclOf(m, memberOwner(m, memberRecvType(res, e)), e.callee.name)

iterator pendingMembers(m: Module, owner: string): Decl =
  ## The members object `owner` declares inside its `pending:` blocks.
  for d in m.decls(dkObject):
    if d.name != owner: continue
    for blk in d.objMembers:
      if blk == nil or blk.kind != dkPending: continue
      for mem in blk.mixinMembers:
        if mem != nil and mem.kind == dkFn: yield mem

proc pendingMemberDecl*(res: Resolution, m: Module, e: Expr): Decl =
  ## The `pending:` member of the receiver's object a call reaches, or nil. A
  ## pending member has no body yet, but its bracket is the contract to come:
  ## an `[io]` one is `[io]` to its callers now (audit E9). Not a member for
  ## codegen (`memberDeclOf`), which emits no body for it.
  if e == nil or e.kind != exkCall or e.callee == nil or
     e.callee.kind != exkVar or e.args.len < 1 or e.args[0] == nil:
    return nil
  let owner = memberOwner(m, memberRecvType(res, e))
  if owner == "": return nil
  for mem in pendingMembers(m, owner):
    if spells(e.callee.name, mem.name, nkFn): return mem

proc programHasTasks*(m: Module, real: ModuleMap): bool =
  ## Does the PROGRAM declare a task, in `m` or any module it is built with?
  ## The entry point boots the scheduler and drains its frames when it does.
  ## Odin and D asked the entry module alone, so a program whose tasks all
  ## came from imports spawned frames nothing ever ran (audit M21; Nim's
  ## entry already asked every module).
  for d in m.decls:
    if d != nil and d.kind == dkTask: return true
  for _, other in real:
    for d in other.decls:
      if d != nil and d.kind == dkTask: return true

proc findHandlerParams*(actorDecl: Decl, handler: string, params: var seq[Param]): bool =
  ## The params of the message `handler`: an `on <name>` block's, OR an
  ## `on select` message arm's (spec §9.3). False when there is none.
  for h in actorDecl.handlers:
    if h != nil and h.kind == dkFn and h.name == handler:
      params = h.fnParams
      return true
    elif h != nil and h.kind == dkSelect:
      for arm in h.selectArms:
        if arm.source == handler:
          params = arm.binding
          return true

proc sendOrTaskPayload*(e: Expr): Expr =
  ## The payload of a send, or the one argument of a call.
  if e.kind == exkSend: e.sendPayload
  elif e.kind == exkCall and e.args.len == 1: e.args[0]
  else: nil

proc taskCallee*(res: Resolution, m: Module, call: Expr): Decl =
  ## The TASK a call spawns, or nil. By the call's edge first: a task an
  ## import declares is no name of this module, and every backend asked
  ## "is this a task" of the calling module's own names, so an imported task
  ## went out as a plain call and built nowhere (audit M21). Then by this
  ## module's own name, for a call lowering built after the check.
  if call == nil or call.kind != exkCall: return nil
  let edge = res.declFor(call)
  if edge != nil: return (if edge.kind == dkTask: edge else: nil)
  if call.callee == nil or call.callee.kind != exkVar: return nil
  m.findDecl(dkTask, call.callee.name)

proc withBody(res: Resolution, m: Module, recvT: Type, member: Decl): Decl =
  ## The declaration of `member` that has its body. An importer's copy of an
  ## object holds its members as signatures (`modules.importedCopy`), and the
  ## ownership rules read a body-less callee as one that borrows: a member that
  ## keeps an argument freed what its caller in another module still held (A222).
  if member.fnBody != nil: return member
  let owner = m.findDecl(dkObject, memberOwner(m, recvT))
  if owner == nil or not isImportedCopy(owner): return member
  let whole = res.memberBody(nameOf(owner.origin), writtenName(owner),
                              writtenName(member))
  if whole != nil: whole else: member

proc calleeDecl*(res: Resolution, m: Module, call: Expr): Decl =
  ## THE answer to "which declaration does this call reach", for every pass
  ## that needs one: the ownership rules, slab ownership, the mock surface.
  ## Each of them used to derive it for itself from the callee's NAME, and
  ## each knew a different subset of the spellings — the ownership rules and
  ## the effect check never knew `mod::fn` (A100, A101).
  ##
  ##  1. the edge the checker recorded, for every spelling it resolved —
  ##     local, imported, qualified, extern (`assertCallEdges` holds it to
  ##     that);
  ##  2. a member call, by its receiver's type — never by the bare name,
  ##     which a top-level fn may share (#50), and with its body when the
  ##     object is another module's (`withBody`);
  ##  3. a call lowering built after the check, which carries no edge: the
  ##     module's own fn by name, then the program's by its call key.
  if call == nil or call.kind != exkCall: return nil
  result = res.declFor(call)
  if result != nil: return
  result = memberCallDecl(res, m, call)
  if result != nil: return res.withBody(m, memberRecvType(res, call), result)
  let key = callKey(call.callee)
  if key.len == 0: return nil
  if call.callee.kind == exkVar: result = m.findFn(key)
  if result == nil: result = res.programFn(key)

proc isTakeOut*(d: Decl): bool =
  ## std/seq's `takeOut`: its result has left the list (`[writes: items]`).
  d != nil and d.name == "takeOut" and d.fnBody == nil and d.externWrites.len > 0

proc memberCallShape(e: Expr): bool =
  ## Is `e` NOT a call with a named callee and a receiver in args[0]?
  e == nil or e.kind != exkCall or e.callee == nil or
    e.callee.kind != exkVar or e.args.len < 1 or e.args[0] == nil

proc ifaceMemberNamed(d: Decl, callee: string): Decl =
  for mem in d.ifaceMembers:
    if mem != nil and mem.kind == dkFn and
       spells(callee, mem.name, nkFn):
      return mem

proc ifaceMemberDecl*(res: Resolution, m: Module, e: Expr): Decl =
  ## The requirement a call through an INTERFACE value reaches (`s.emit` with
  ## `s: Sink`): the body-less sig the contract declares, whose effects every
  ## satisfier must keep. nil when the receiver is not an interface.
  if memberCallShape(e): return nil
  let recvT = memberRecvType(res, e)
  if recvT == nil or recvT.kind != tkNamed: return nil
  for d in m.decls:
    if d != nil and d.kind == dkInterface and d.name == recvT.name:
      return ifaceMemberNamed(d, e.callee.name)

proc memberCallee*(res: Resolution, m: Module, e: Expr): string =
  ## The qualified name of the member fn a call reaches — `tuckˑobjectˑDogˑnoise`
  ## for `noise(d)` with `d: Dog` — or "" when it is not a member call. Every
  ## emitter, and the pass that decides twin calls, asks this; each derived
  ## it for itself once, and two of the four ignored the payload-literal form.
  if e == nil or e.kind != exkCall or e.callee == nil or
     e.callee.kind != exkVar or e.args.len < 1 or e.args[0] == nil:
    return ""
  memberCalleeOf(m, memberOwner(m, memberRecvType(res, e)), e.callee.name)

proc moduleDeclaringType*(module: Module, name: string): ModuleId

proc memberCalleeModule*(res: Resolution, m: Module, e: Expr): ModuleId =
  ## The module declaring the object a member call's receiver is, when that
  ## is another module (an imported object, R11), else "" — what Odin and D
  ## qualify the member proc with.
  if memberCallee(res, m, e) == "": return NoModule
  let owner = memberOwner(m, memberRecvType(res, e))
  # An object whose DATA moved to a generated module (iface_hoist) still has
  # its members here: they are this module's, not the generated one's.
  # An importer's copy of such an object: its members are in its home module,
  # which is the copy's origin, not where its data went (A98).
  for d in m.decls:
    if d != nil and d.kind == dkObject and d.name == owner:
      if not isImportedCopy(d): return NoModule
      if d.hoistedTo != "": return d.origin
  moduleDeclaringType(m, owner)

proc callWritesSelf*(res: Resolution, m: Module, e: Expr): bool =
  ## Is `e` a call of an object member that changes its `self`? Its receiver
  ## is then passed by reference (Odin `&x`); a reading member's by value.
  if e == nil or e.kind != exkCall or e.callee == nil or
     e.callee.kind != exkVar or e.args.len < 1 or e.args[0] == nil:
    return false
  # A call through a satisfier's function reference (iface_hoist): whether it
  # changes `self` is the member's, which this module holds as a signature.
  let viaRef = m.implVarMember(e.callee.name)
  if viaRef != nil: return writesSelf(res, viaRef)
  writesSelf(res, memberDeclOf(m, memberOwner(m, memberRecvType(res, e)),
                               e.callee.name))

# --- compile-time whole numbers -----------------------------------------
#
# A mailbox depth, a pool's slot count, an arena's size, a resource cap, an
# array's width: five positions that all mean "a whole number the COMPILER
# must know". Each used to demand digits and say so — except `Array[N, T]`,
# which accepted any text and handed it to the backend, so a typo'd size
# reached the host and the array's own length check silently stopped running
# (#59).
#
# The grammar is deliberately narrow, and the narrowness is the feature:
#
#     attribute value ::= integer literal | const NAME
#
# so a wild expression cannot appear at a size — a const name is one token and
# there is nowhere for one to go. Anything derived gets a NAME, on its own
# line, in one place:
#
#     const MaxConns = 8
#     const FanQueue = MaxConns * 4
#     actor Fan [queue: FanQueue]
#
# Tuck had no evaluator at all because constant evaluation was DELEGATED: a
# `const` emits `const tuck_N = static:` and Nim works it out. That cannot
# help a checker which needs the number to size something before any backend
# runs, which is why this exists and why it only covers the subset a size
# needs.

const ConstDepthLimit = 64
  ## Const references and calls deep: what ends `const A = B` / `const B = A`
  ## and a recursion that never bottoms out.

proc evalConstExpr*(m: Module, e: Expr, depth = 0): Option[int]

iterator callSites*(res: Resolution, body: Expr): Expr =
  ## Every CALL a body makes, whatever its spelling: a literal `exkCall`, a
  ## node the checker stamped as one (a bare nullary name, `x.f`, `xs[i]`),
  ## and the mutator call each `..` step resolved to. The step calls are not
  ## in the tree (`nodes` never reaches them), so a pass walking nodes alone
  ## let an `[io]` mutator run from a `[pure]` fn (audit E13). Passes that ask
  ## "what does this body call" walk this, not `nodes`.
  for n in body.nodes:
    if n.kind == exkCall: yield n
    elif res.hasCall(n): yield res.call(n)
    if n.kind == exkChain:
      for s in n.steps:
        let sc = res.stepCall(s)
        if sc != nil: yield sc

proc raisedEvent*(e: Expr): string =
  ## `Registry.Event` when `e` is the raise itself — `Ev.raise Ping`, the call
  ## whose callee names the event and whose one argument is `Ev.raise` — and
  ## "" otherwise. With a payload the raise is the CALLEE of the payload call;
  ## without one it stands alone, so this answers on the inner node in both.
  if e == nil or e.kind != exkCall or e.callee == nil or
     e.callee.kind != exkVar or e.args.len != 1 or e.args[0] == nil:
    return ""
  let f = e.args[0]
  if f.kind != exkField or f.fieldName != "raise" or f.receiver == nil or
     f.receiver.kind != exkRegistryRef:
    return ""
  f.receiver.refName & "." & e.callee.name

proc constDeclFor*(m: Module, raw: string): Decl =
  ## The const declaration named `raw`, wherever it is declared.
  # THIS module first, then the program. A const declared in an IMPORTED module
  # used to resolve to nothing, and the three callers disagreed about what that
  # meant: the pool-count and actor-queue checks reported "must be a whole
  # number the compiler knows" — a false error about a const that plainly is
  # one — while failIfArrayLengthMismatched DECLINED TO CHECK, so
  # `Array[Cap, int] = [1, 2, 3]` with an imported `Cap = 4` was accepted and
  # the wrong length rode to the backend. Same code, one line moved across a
  # module boundary (#73).
  #
  # Local first means a module's own const shadows another's; an AMBIGUOUS name
  # (declared differently in two modules) stays unresolved rather than
  # resolving to whichever loaded first.
  for d in m.decls:
    if d != nil and d.kind == dkConst and spells(d.name, raw, nkConst): return d
  # Then only what a DIRECT import declares: a name two imports away is not in
  # this module's scope (audit M3). Two imports exporting different consts of
  # the name stay unresolved rather than picking the first.
  for imp in m.decls:
    if imp == nil or imp.kind != dkImport: continue
    let theirs = semLayer.constsByModule.getOrDefault(imp.importTarget)
    for key in [raw, prefixed(raw, nkConst)]:
      let found = theirs.getOrDefault(key, nil)
      if found == nil: continue
      if result != nil and result != found: return nil
      result = found

proc importedConstOwners*(m: Module, raw: string): seq[string] =
  ## The modules `m` imports directly that each declare a const `raw`, by
  ## name. More than one, or one beside an imported fn of the name, is a
  ## collision the checker reports where the bare name is written.
  for imp in m.decls:
    if imp == nil or imp.kind != dkImport: continue
    let theirs = semLayer.constsByModule.getOrDefault(imp.importTarget)
    if theirs.hasKey(raw) or theirs.hasKey(prefixed(raw, nkConst)):
      if imp.name notin result: result.add imp.name

proc constIntOf*(m: Module, text: string, depth = 0): Option[int] =
  ## A size written as TEXT — an attribute's value, or an `Array[N, T]` size,
  ## both of which the parser keeps as source text rather than as an
  ## expression. Digits, or the name of a const that evaluates to a number.
  let t = text.strip().replace("_", "")
  if t.len == 0: return none(int)
  if allCharsInSet(t, {'0'..'9'}):
    try: return some(parseInt(t))
    except ValueError: return none(int)
  if t[0] == '-' and t.len > 1 and allCharsInSet(t[1 .. ^1], {'0'..'9'}):
    try: return some(parseInt(t))
    except ValueError: return none(int)
  # A NAME: one const, evaluated. Depth-bounded rather than cycle-tracked —
  # `const A = B` / `const B = A` is a declaration cycle the checker has its
  # own opinion about, and this only needs to not hang.
  if depth > ConstDepthLimit: return none(int)
  # Either spelling: an attribute's text is never mangled, and by codegen the
  # const decl has been renamed, so `[queue: Fan]` must still find
  # `const tuck_Fan`. Same comparison resolution.poolHandleName and
  # ast_query.memberCalleeOf make, for the same reason.
  let d = constDeclFor(m, text.strip())
  if d == nil or d.constVal == nil: return none(int)
  evalConstExpr(m, d.constVal, depth + 1)


# --- the constant evaluator ----------------------------------------------------
# What a size, a queue length or a const may be worked out from at compile
# time: integer literals, consts, arithmetic, comparisons, and CALLS to fns that
# declare no effects (#62). A fn that cannot touch the world is total ("pure
# functions are total"), so running it during the build is safe; the gate is a
# property the checker already enforces, not a promise the author makes. The
# interpreter knows `let`/`var`, assignment, `if`/`elif`/`else` and `return`
# over integers, and nothing else: no loops, no fields, no other types. Outside
# that the answer is "unknown", reported where the value was needed, exactly as
# an unknown name is.
type ConstEnv = Table[string, int]
  ## A callee's parameters and locals while its body is evaluated.

const ConstStepLimit = 100_000
  ## Evaluation steps per answer, so a deep tree recursion cannot stall the build.

var constSteps: int

proc evalIn(m: Module, e: Expr, env: ConstEnv, depth: int): Option[int]

proc fnNamed(m: Module, name: string): Decl =
  ## The fn `name` calls: this module's first, else the program's.
  for x in m.decls:
    if x != nil and x.kind == dkFn and spells(x.name, name, nkFn): return x
  if name in semLayer.ambiguousFns: return nil
  result = semLayer.fnBodies.getOrDefault(name, nil)
  if result == nil: result = semLayer.fnBodies.getOrDefault(prefixed(name, nkFn), nil)

proc constCallable(d: Decl): bool =
  ## A plain fn with a body that declares no capability — only restrictions
  ## (`[pure]`, `[no_alloc]`, ...) — and no type parameters.
  if d == nil or d.kind != dkFn or d.fnBody == nil or d.isExtern or
     d.fnGenerics.len > 0: return false
  for mk in d.fnEffects:
    if mk notin {emPure, emNoAlloc, emIrqSafe, emNoRecursion}: return false
  true

proc constFnFor(m: Module, name: string): Decl =
  ## The fn a constant may call, or nil, which is then "unknown".
  let d = fnNamed(m, name)
  if constCallable(d): d else: nil

type ConstStep = enum csNext, csReturn, csFail

proc runConstBody(m: Module, e: Expr, env: var ConstEnv, depth: int,
                  ret: var int): ConstStep

proc returnConst(v: Option[int], ret: var int): ConstStep =
  ## A value that ends the body, or a failure when there is none.
  if v.isNone: return csFail
  ret = v.get
  csReturn

proc runConstBlock(m: Module, e: Expr, env: var ConstEnv, depth: int,
                   ret: var int): ConstStep =
  for i, st in e.stmts:
    if i == e.stmts.high and st.kind in {exkLit, exkVar, exkBinary, exkUnary, exkCall}:
      # The last statement's value is the body's (the implicit return).
      return returnConst(evalIn(m, st, env, depth), ret)
    let r = runConstBody(m, st, env, depth, ret)
    if r != csNext: return r
  csNext

proc runConstAssign(m: Module, e: Expr, env: var ConstEnv, depth: int): ConstStep =
  ## `let x = ...`, `var x = ...` or `x = ...` of a local already bound.
  if e.target == nil or e.target.kind != exkVar: return csFail
  if not e.isDecl and e.target.name notin env: return csFail
  let v = evalIn(m, e.assignVal, env, depth)
  if v.isNone: return csFail
  env[e.target.name] = v.get
  csNext

proc runConstBody(m: Module, e: Expr, env: var ConstEnv, depth: int,
                  ret: var int): ConstStep =
  ## One statement of a callee's body: carry on, return `ret`, or give up.
  if e == nil: return csNext
  inc constSteps
  if constSteps > ConstStepLimit: return csFail
  case e.kind
  of exkBlock: runConstBlock(m, e, env, depth, ret)
  of exkAssign: runConstAssign(m, e, env, depth)
  of exkReturn: returnConst(evalIn(m, e.returnVal, env, depth), ret)
  of exkIf:
    let c = evalIn(m, e.cond, env, depth)
    if c.isNone: return csFail
    runConstBody(m, if c.get != 0: e.thenBranch else: e.elseBranch, env, depth, ret)
  else: csFail

proc callConst(m: Module, d: Decl, payload: Expr, env: ConstEnv,
               depth: int): Option[int] =
  ## `{args} f` with `f` a constant-callable fn: its body, run on the args.
  if depth > ConstDepthLimit: return none(int)
  var inner: ConstEnv
  for p in d.fnParams:
    var found = false
    if payload != nil and payload.kind == exkStruct:
      for (name, val) in payload.fields:
        if name == p.name:
          let v = evalIn(m, val, env, depth)
          if v.isNone: return none(int)
          inner[p.name] = v.get
          found = true
    if not found: return none(int)
  var ret = 0
  if runConstBody(m, d.fnBody, inner, depth + 1, ret) == csReturn: some(ret)
  else: none(int)

proc checkedAdd(l, r: int): Option[int] =
  ## Tuck's arithmetic is checked: an overflow traps at run time, so at build
  ## time it is "not a number the compiler knows", never a wrapped value and
  ## never a crash of the compiler itself.
  if (r > 0 and l > high(int) - r) or (r < 0 and l < low(int) - r): none(int)
  else: some(l + r)

proc checkedMul(l, r: int): Option[int] =
  if l == 0 or r == 0: return some(0)
  if abs(float(l) * float(r)) >= 9.2e18: return none(int)
  some(l * r)

proc checkedDiv(op: BinOp, l, r: int): Option[int] =
  ## `div` and `mod`, with the two operands that trap at run time unknown.
  if r == 0 or (l == low(int) and r == -1): none(int)
  elif op == boDivInt: some(l div r)
  else: some(l mod r)

proc constBinary(op: BinOp, l, r: int): Option[int] =
  case op
  of boAdd: checkedAdd(l, r)
  of boSub: (if r == low(int): none(int) else: checkedAdd(l, -r))
  of boMul: checkedMul(l, r)
  of boDivInt, boMod: checkedDiv(op, l, r)
  of boEq: some(ord(l == r))
  of boNeq: some(ord(l != r))
  of boLt: some(ord(l < r))
  of boGt: some(ord(l > r))
  of boLe: some(ord(l <= r))
  of boGe: some(ord(l >= r))
  of boAnd: some(ord(l != 0 and r != 0))
  of boOr: some(ord(l != 0 or r != 0))
  of boXor, boDivFloat, boRangeIncl, boRangeExcl: none(int)

proc constLit(e: Expr): Option[int] =
  ## An integer or a bool literal (a bool as 0 or 1).
  if e.litKind == lkBool: return some(ord(e.litValue == "true"))
  if e.litKind != lkInt: return none(int)
  try: some(parseInt(e.litValue.replace("_", "")))
  except ValueError: none(int)

proc constName(m: Module, e: Expr, env: ConstEnv, depth: int): Option[int] =
  ## A local, a const, or a bare nullary call (`twelve`). A const's
  ## initialiser is walked AFTER mangling too, so its references carry the
  ## renamed spelling; constIntOf accepts both.
  if e.name in env: return some(env[e.name])
  let c = constIntOf(m, e.name, depth + 1)
  if c.isSome: return c
  let f = constFnFor(m, e.name)
  if f != nil and f.fnParams.len == 0: return callConst(m, f, nil, env, depth + 1)
  none(int)

proc constCall(m: Module, e: Expr, env: ConstEnv, depth: int): Option[int] =
  if e.callee == nil or e.callee.kind != exkVar: return none(int)
  let f = constFnFor(m, e.callee.name)
  if f == nil: return none(int)
  callConst(m, f, (if e.args.len == 1: e.args[0] else: nil), env, depth + 1)

proc constUnary(m: Module, e: Expr, env: ConstEnv, depth: int): Option[int] =
  let v = evalIn(m, e.operand, env, depth)
  if v.isNone: return none(int)
  case e.unaryOp
  of uoNeg: (if v.get == low(int): none(int) else: some(-v.get))
  of uoNot: some(ord(v.get == 0))
  of uoComposition: none(int)

proc evalIn(m: Module, e: Expr, env: ConstEnv, depth: int): Option[int] =
  if e == nil or depth > ConstDepthLimit: return none(int)
  case e.kind
  of exkLit: constLit(e)
  of exkVar: constName(m, e, env, depth)
  of exkCall: constCall(m, e, env, depth)
  of exkUnary: constUnary(m, e, env, depth)
  of exkBinary:
    let l = evalIn(m, e.left, env, depth)
    if l.isNone: return none(int)
    let r = evalIn(m, e.right, env, depth)
    if r.isNone: return none(int)
    constBinary(e.binOp, l.get, r.get)
  else:
    none(int)

proc evalConstExpr*(m: Module, e: Expr, depth = 0): Option[int] =
  ## The constant subset described above. A size that cannot be worked out
  ## here is refused with a diagnostic rather than passed to the backend to
  ## discover.
  if depth == 0: constSteps = 0
  evalIn(m, e, initTable[string, int](), depth)

proc litIsZero(e: Expr): bool =
  try: parseFloat(e.litValue.replace("_", "")) == 0.0
  except ValueError: false

proc isConstOperand*(m: Module, e: Expr): bool =
  ## Is `e` made of literals and consts alone?
  if e == nil: return false
  case e.kind
  of exkLit: true
  of exkVar: constDeclFor(m, e.name) != nil
  of exkUnary: m.isConstOperand(e.operand)
  of exkCast: m.isConstOperand(e.castOperand)
  of exkBinary: m.isConstOperand(e.left) and m.isConstOperand(e.right)
  else: false

proc maybeConstZero*(m: Module, e: Expr): bool =
  ## Could a target compiler fold the float expression `e` to a constant
  ## zero? A literal is read; an operation on constants alone is not worked
  ## out, and answers yes.
  if e == nil: return false
  case e.kind
  of exkLit: e.litKind in {lkInt, lkFloat} and litIsZero(e)
  of exkVar:
    let c = constDeclFor(m, e.name)
    c != nil and m.maybeConstZero(c.constVal)
  of exkUnary: m.maybeConstZero(e.operand)
  of exkCast: m.maybeConstZero(e.castOperand)
  of exkBinary: m.isConstOperand(e.left) and m.isConstOperand(e.right)
  else: false

proc sumHasPayload*(body: Type): bool =
  ## Does any variant of this sum carry fields? The branch key for four
  ## emitters: a fieldless sum is a plain enum in both targets, a
  ## payload-carrying one needs a tagged representation.
  if body == nil: return false
  for v in body.variants:
    if v.fields.len > 0: return true
  false

proc payloadSumTypeName*(m: Module, t: Type): string =
  ## The name of the PAYLOAD-CARRYING sum type this value has, or "".
  ##
  ## Such a sum emits as a tagged union — a `kind` discriminant plus one
  ## payload field per variant — so a match dispatches on `.kind` and a
  ## variant's field is reached through the variant's own field, not off the
  ## value directly. A payload-FREE sum is a plain enum and needs neither.
  ## A generic sum applied to its arguments (`Resource[int]`, #407) is that
  ## sum: its variants are the same, at the argument's types.
  let named = if t != nil and t.kind == tkApp and t.base != nil: t.base else: t
  if named == nil or named.kind != tkNamed: return ""
  let d = m.findDecl(dkType, named.name)
  if d == nil or d.typeBody == nil or d.typeBody.kind != tkSum: return ""
  if not sumHasPayload(d.typeBody): return ""
  named.name

proc variantOwningField*(m: Module, typeName, fieldName: string): string =
  ## Which variant of a payload sum declares `fieldName`, or "". The emitted
  ## payload lives in a field named after that variant, so `s.length` on a
  ## `Line({length: int})` has to become `s.line.length`.
  let d = m.findDecl(dkType, typeName)
  if d == nil or d.typeBody == nil or d.typeBody.kind != tkSum: return ""
  for v in d.typeBody.variants:
    for f in v.fields:
      if f.name == fieldName: return v.name
  ""


proc typesAlike*(a, b: Type): bool =
  ## The same type, written the same way: names, applications, tuples and fn
  ## types part by part. A record written in place is its own type at each place
  ## it is written (each backend declares one there), so never alike.
  if a == nil or b == nil or a.kind != b.kind: return a == nil and b == nil
  proc alike(xs, ys: seq[Type]): bool =
    xs.len == ys.len and zip(xs, ys).allIt(typesAlike(it[0], it[1]))
  case a.kind
  of tkNamed: a.name == b.name
  of tkApp: typesAlike(a.base, b.base) and alike(a.args, b.args)
  of tkTuple: alike(a.elems, b.elems)
  of tkFunc: alike(a.params, b.params) and typesAlike(a.result, b.result)
  of tkRecord, tkSum, tkUnion, tkEffect, tkRename: false

type
  SharedField* = object
    ## A field several variants of a payload sum declare at one type, so one
    ## access may find it in any of them.
    name*: string
    typ*: Type
    owners*: seq[string]

proc sharedFields*(body: Type): seq[SharedField] =
  ## Every such field of the sum, in declaration order. One name at two types
  ## makes two groups.
  for v in body.variants:
    for f in v.fields:
      var known = false
      for g in result.mitems:
        if g.name == f.name and typesAlike(g.typ, f.typ):
          g.owners.add v.name
          known = true
      if not known:
        result.add SharedField(name: f.name, typ: f.typ, owners: @[v.name])
  result.keepItIf(it.owners.len > 1)

proc sharedAccessor*(sumName: string, f: SharedField): string =
  ## The generated accessor that finds `f` in the live variant. Built with the
  ## separator no Tuck name can hold, so it meets no other name.
  sumName & KindSeparator & f.name & KindSeparator & f.owners[0]

type
  BitFieldInfo* = object
    ## One `bit N` / `bits LO..HI` field of a memory-mapped register, decoded
    ## from its declared type and attributes.
    ##
    ## The DECODING is target-independent — which bits, which directions —
    ## so it lives here; only the spelling of the masks and accessors differs
    ## per backend.
    prefix*: string    ## <register>_<field>, shared by every emitted symbol
    loBit*, hiBit*: string
    isRange*: bool     ## a multi-bit field, not a single flag
    canRead*, canWrite*: bool

proc groupNameOf*(t: Type): string =
  ## The group a bound names, written bare (`Sortable`) or applied
  ## (`Indexable[E]`). "" when the type names no group at all.
  if t == nil: return ""
  if t.kind == tkNamed: return t.name
  if t.kind == tkApp and t.base != nil and t.base.kind == tkNamed:
    return t.base.name
  ""

proc decodeBitField*(regName: string, f: FieldDef): BitFieldInfo =
  ## `bits 3..7` is a multi-bit FIELD: shift by the low bit and mask the
  ## width. A single `bit N` is the one-bit case of the same shape.
  let bitVal = f.typ.name.replace("bit ", "").replace("bits ", "")
  let dotPos = bitVal.find("..")
  result.loBit = if dotPos >= 0: bitVal[0 ..< dotPos].strip() else: bitVal
  result.hiBit = if dotPos >= 0: bitVal[dotPos + 2 .. ^1].strip() else: bitVal
  result.isRange = dotPos >= 0 and result.loBit != result.hiBit
  result.prefix = regName & "_" & f.name
  var hasRead, hasWrite = false
  for a in f.attrs:
    if a.name == "read": hasRead = true
    elif a.name == "write": hasWrite = true
  # An unmarked field is readable AND writable; marking one direction opts
  # out of the other.
  result.canRead = hasRead or not hasWrite
  result.canWrite = hasWrite or not hasRead

proc registerAccessorOrigin*(m: Module, regName, fieldName: string): ModuleId =
  ## The module that DECLARES this register field's accessors. An imported
  ## register is copied into the importer for checking only; the volatile
  ## getters/setters are emitted by the origin module, so Odin and D have to
  ## qualify the call with that module (and import it). NoModule when the
  ## register is local or unknown.
  for d in m.decls:
    if d == nil or d.kind != dkRegister or d.name != regName: continue
    for f in d.regFields:
      if f.name == fieldName: return d.origin
  NoModule

proc registerAccessorPrefix*(m: Module, regName, fieldName: string): string =
  ## The `<regName>_<fieldName>` accessor prefix genRegister/genDRegister
  ## already emit for this field (matching `decodeBitField`'s own `prefix`
  ## exactly), or "" if `regName` names no register or the register has no
  ## such field. A `.field` access on a register name must call the
  ## generated `<prefix>_get()`/`<prefix>_set(v)` — the register itself is
  ## a raw pointer with no real field, so ordinary field syntax on it is
  ## always wrong, never merely unimplemented.
  for d in m.decls:
    if d == nil or d.kind != dkRegister or d.name != regName: continue
    for f in d.regFields:
      if f.name == fieldName: return regName & "_" & fieldName
  ""

proc isCompositionEntry*(member: Decl): bool =
  ## `+ Name` inside an object body — the entry that pulls another
  ## declaration's members or data into this one. The operand is `exkVar`
  ## when `Name` is a type/object (resolve_refs.nim's rewrite pass does not
  ## touch those), or `exkMixinRef` when it is a mixin (resolved before
  ## typecheck ever sees it as a bare name).
  member.kind == dkExpr and member.expr != nil and
    member.expr.kind == exkUnary and member.expr.unaryOp == uoComposition and
    member.expr.operand != nil and
    member.expr.operand.kind in {exkVar, exkMixinRef}

proc compositionTargetName*(member: Decl): string =
  ## The name `+ Name` composes in — call only where `isCompositionEntry`
  ## already returned true. Same reason as the proc above: exkVar carries
  ## `.name`, exkMixinRef carries `.refName`.
  let operand = member.expr.operand
  if operand.kind == exkMixinRef: operand.refName else: operand.name

proc takesSelf*(m: Decl): bool =
  ## A fn with a `self` param materializes at `+ mixin` composition sites,
  ## not standalone.
  for p in m.fnParams:
    if p.name == "self": return true
  false

# --- the unwritten body ---------------------------------------------------

proc isUnwrittenBody*(body: Expr): bool =
  ## Is this body nothing but `...`?
  body != nil and body.kind == exkBlock and body.stmts.len == 1 and
    body.stmts[0].kind == exkTripleDot

proc holdsStub*(d: Decl): bool =
  ## Is `d` a stub, or is part of its body still `...`? A `--mock` stub is not:
  ## the program declares that fn, and only this build stands in for it.
  if d == nil or d.kind notin {dkFn, dkTask}: return false
  if d.kind == dkFn and d.isPending: return not d.isMocked
  if d.fnBody == nil: return false
  for n in d.fnBody.nodes:
    if n.kind == exkTripleDot: return true
  false

proc markUnimplemented*(d: Decl) =
  ## Make `d` the same thing a `pending:` signature produces: no body, a stub
  ## that names itself at runtime (genPendingStub, one per backend), and a
  ## line in the build's PENDING report.
  ##
  ## `...` USED to emit a bare `discard`, so a fn declared `-> int` returned a
  ## silent zero — a plausible wrong answer indistinguishable from a computed
  ## one. Two mechanisms said "not implemented" and only one of them said it
  ## out loud. This is the other one, reused rather than reinvented; the
  ## pending machinery already handles every return type.
  ##
  ## NOT for a `self` member: every backend's pending stub is a free generic
  ## `(payload: T)`, which drops both the receiver and the owning type's name
  ## from the emitted symbol. A member keeps its body, and the `...` in it
  ## does what a stub does (`Expr.stubFn`).
  if d.kind != dkFn or d.takesSelf(): return
  d.isPending = true
  d.fnBody = nil
  declsChanged()

# --- a GENERIC fnsig ---------------------------------------------------------
#
# `fnsig Pred[T] = {value: T} -> bool` has no named counterpart to emit. Odin's
# proc TYPES are not parametric (its generics are `$T` parapoly on PROCS, a
# different mechanism), and D's templated alias would need instantiating at
# every use anyway. So the declaration emits NOTHING and each use site spells
# the substituted signature inline — `Pred[int]` becomes the function type
# taking an int.
#
# Nothing is lost by erasing it: a fn type is structural in all three targets,
# so there was no nominal identity to keep.

proc fnSigInstance*(m: Module, t: Type): Type =
  ## `Pred[int]` -> the tkFunc it stands for, with T substituted. nil when `t`
  ## is not a generic fnsig application, so a caller can fall through to its
  ## ordinary handling.
  if t == nil or t.kind != tkApp or t.base == nil or t.base.kind != tkNamed:
    return nil
  for d in m.decls:
    if d == nil or d.kind != dkFnSig or d.name != t.base.name: continue
    if d.sigGenerics.len == 0 or d.sigGenerics.len != t.args.len: return nil
    var binds = initTable[string, Type]()
    for i, g in d.sigGenerics: binds[g] = t.args[i]
    var ps: seq[Type]
    var names: seq[string]
    for prm in d.sigParams:
      ps.add(substType(prm.typ, binds))
      names.add(prm.name)
    return Type(span: t.span, kind: tkFunc, params: ps, paramNames: names,
                result: substType(d.sigReturn, binds), funcEffects: d.sigEffects)
  nil

# --- interfaces: who satisfies what (moved from codegen_common so the
# lowering of an interface call, M4.4, can ask without importing codegen) ---

proc findObjectMember*(obj: Decl, name: string): Decl =
  ## The member fn named `name` declared inside object `obj`, or nil — the
  ## satisfier-specific counterpart to `findFn`, which resolves by name alone
  ## and cannot tell two same-named methods on different objects apart.
  for mem in obj.members():
    if mem != nil and mem.kind == dkFn and mem.name == name: return mem

proc selfBoundParams*(fn: Decl): seq[string] =
  ## A contract member's type params bounded by exactly `Self` — `A` and `B`
  ## in `fn splice[A: Self, B: Self]`. Each names one object type that
  ## satisfies the interface; two params sharing a letter share the type.
  for i, g in fn.fnGenerics:
    if i < fn.fnGenericBounds.len and fn.fnGenericBounds[i].len == 1:
      let b = fn.fnGenericBounds[i][0]
      if b != nil and b.kind == tkNamed and b.name == "Self": result.add(g)

proc receiverTypeParam*(fn: Decl): string =
  ## The `Self`-bound type param the receiver is typed with — `A` in
  ## `{self: A}` — or "" when the receiver is plain `Self` or absent.
  let letters = selfBoundParams(fn)
  for p in fn.fnParams:
    if p.name == "self" and p.typ != nil and p.typ.kind == tkNamed and
       p.typ.name in letters:
      return p.typ.name
  ""

proc implementingName*(obj: Decl, iface, member: string): string =
  ## The name under which object `obj` implements contract member
  ## `iface.member`: the new name from a `satisfies iface {member -> new}`
  ## rename, or `member` itself. The rename is what lets one object satisfy
  ## two interfaces that each require a member of the same name with
  ## different signatures.
  for (i, old, renamed) in obj.satisfiesRenames:
    if i == iface and old == member: return renamed
  member

proc moduleDeclaringType*(module: Module, name: string): ModuleId =
  ## The imported module a TYPE came from, or NoModule when this module
  ## declares it.
  ##
  ## `injectImportedTypes` makes an imported type visible unqualified by
  ## inserting a COPY into the importer's own decl list, stamped with its
  ## `origin`. So the importer holds both kinds and the stamp is the only thing
  ## telling them apart — asking `findDecl` whether the type is local answers
  ## "yes" for both.
  ##
  ## The D backend already qualified foreign CALLABLES (importDeclaring —
  ## "D has no cross-module scope merge, so every foreign call has to be
  ## qualified") and Odin already qualified foreign TYPES in type position
  ## (importedTypeQualifier). Neither qualified a type used as a VALUE
  ## receiver, so `Order.Before` on a sum from another module emitted bare and
  ## both backends reported an undeclared name — beside a correctly qualified
  ## `cmp.tuck_flipped` on the same line.
  ##
  ## Nim never showed it: `import cmp` merges names, so the bare form
  ## resolves. That is why a two-module program compiled on one backend of
  ## three, and why the stdlib design's "modules rely on each other" had never
  ## been exercised.
  for d in module.decls:
    if d == nil or d.kind notin {dkType, dkObject, dkInterface} or d.name != name: continue
    # A type whose data moved to a generated module (iface_hoist) is declared
    # here but lives there — and so does an importer's copy of it, whose
    # origin is the home module that still holds its members (A98).
    if d.hoistedTo != "": return moduleId(d.hoistedTo)
    return d.origin
  NoModule

type ActorMsgHandler* = object
  ## An actor's receive branch, gathered from BOTH `on <name>` blocks AND `on
  ## select` message arms (spec §9.3): a message kind + typed binding + body.
  ## Built by `actorMsgHandlers`, so each backend emits one dispatch arm per
  ## handler without caring which syntax declared it.
  name*: string
  params*: seq[Param]
  body*: Expr


proc satisfiersOf*(module: Module, realModules: ModuleMap,
                   iface: string): seq[Decl] =
  ## Every object declaring `satisfies iface`, across the WHOLE PROGRAM.
  ##
  ## An interface value is a variant over its satisfying types, so the set has
  ## to be complete before the type can be emitted — an object in another
  ## module adds a branch. Ordered by name so the emitted tag enum is stable
  ## between runs rather than depending on table iteration order.
  ##
  ## Takes the two fields directly rather than a ctx: the question is "which
  ## objects satisfy this contract", which has no target syntax in it.
  var seen = initHashSet[string]()
  for d in module.decls:
    if d != nil and d.kind == dkObject and iface in d.satisfies and
       d.name notin seen:
      seen.incl(d.name)
      result.add(d)
  for _, m in realModules:
    for d in m.decls:
      if d != nil and d.kind == dkObject and iface in d.satisfies and
         d.name notin seen:
        seen.incl(d.name)
        result.add(d)
  result.sort(proc (a, b: Decl): int = cmp(a.name, b.name))

proc errIdCode*(name: string): uint32 =
  ## The 32-bit code an error id (`t/ParseError.Empty`) is carried as at run
  ## time (#252, ruled 2026-12-22; 16 bits made two real errors collide by
  ## chance). It is FNV-1a with the top bit clear and never 0, so a C function
  ## returning it as an `int` cannot confuse it with success (0) or with an
  ## absent result (-1). The checker compares these for
  ## collisions and every emitter precomputes them, so the runtime needs no
  ## hashing; tuck_rt.nim's `errCode` is the same fold, compiled into
  ## programs, and must stay in step with this one.
  var h = 2166136261'u32
  for c in name:
    h = (h xor uint32(c)) * 16777619'u32
  max(h and 0x7FFF_FFFF'u32, 1'u32)

proc isErrorDotRef*(v: Expr): bool =
  ## `Error.name` (spec 4.9): the app-wide error namespace. The receiver is the
  ## word `Error`, never a declaration, and the value is the name's code.
  v != nil and v.kind == exkField and v.receiver != nil and
    v.receiver.kind == exkVar and v.receiver.name == "Error"

const PendingErrName* = "NotImplemented"
  ## The error a stub gives under `errors [policy: continue]`, and the code its
  ## handler receives: `Error.NotImplemented`, as a program would write it.

proc absenceIsDeclared*(t: Type): bool =
  ## `T?` / `!?T`: a type whose values include "not there". An actor field of
  ## it may start that way (TK-TY35), and a plain `T` stored into it is
  ## wrapped (lowering_optional).
  t != nil and t.kind == tkApp and t.base != nil and t.base.kind == tkNamed and
    t.base.name in ["?", "!?"]

proc isWrappedType*(t: Type): bool =
  ## `!T`, `?T` or `!?T` — a value already in the result carrier.
  t != nil and t.kind == tkApp and t.base != nil and t.base.kind == tkNamed and
    t.base.name in ["!", "?", "!?"]

type Found* = object
  ## A declaration and where it is. `home` is NoModule for the module asked in,
  ## which is what an emitter's package qualifier takes.
  decl*: Decl
  home*: ModuleId

proc find*(m: Module, real: ModuleMap, name: string, kinds: set[DeclKind]): Found =
  ## What `name` (as emitted) means in `m`, among declarations of `kinds`
  ## (scope.nim). An importer's body-less copy of an actor declares nothing.
  for id, asked in inScope(m, real, name):
    for k in kinds:
      let d = asked.findDecl(k, name)
      if d != nil and not (k == dkActor and isImportedCopy(d)):
        return Found(decl: d, home: id)

proc declOrigin*(m: Module, real: ModuleMap, name: string,
                 kinds: set[DeclKind]): ModuleId =
  ## The OTHER module declaring `name`, which Odin and D qualify every
  ## reference with (R11); NoModule when `m` declares it or no module does.
  m.find(real, name, kinds).home

proc actorOrigin*(m: Module, real: ModuleMap, name: string): ModuleId =
  ## ...of an actor: its singleton, its slot and its send helpers (A32).
  declOrigin(m, real, name, {dkActor})

proc constOrigin*(m: Module, real: ModuleMap, name: string): ModuleId =
  ## ...of a const. Not injected, since the importer's own may shadow it: Nim
  ## exports it, Odin and D qualify each reference (A33).
  declOrigin(m, real, name, {dkConst})

proc declAnywhere*(m: Module, real: ModuleMap, name: string,
                   kind: DeclKind): Decl =
  ## The declaration itself.
  m.find(real, name, {kind}).decl

# --- an append assigned back to its own argument ----------------------------
#
# Asked by ownership_nodes (which rewrites the statement into an `exkAppend`
# node every emitter prints as its host's native append) and by provenance
# (the name keeps the buffer it held), so it lives below both.

proc plainVarAssign*(e: Expr): bool =
  ## `x = <value>` where x is a bare name and this is not its declaration.
  e != nil and e.kind == exkAssign and not e.isDecl and
    e.target != nil and e.target.kind == exkVar

proc placeAssign*(e: Expr): bool =
  ## `x = <value>` or `x.f.g = <value>`: a name, or fields down from one. The
  ## place a build loop appends to may be a field of a local record.
  if e == nil or e.kind != exkAssign or e.isDecl or e.target == nil: return false
  var t = e.target
  while t != nil and t.kind == exkField and t.dotArg == nil: t = t.receiver
  # Through a member's `self` too: an argument read from the same object is a
  # copy at the call (ownership_write.separateFromSelf).
  t != nil and t.kind == exkVar

proc isRtPushCall(call: Expr): bool =
  ## A runtime `push`, its payload a struct literal or already exploded into
  ## its two params. Matched on the UNMANGLED name: mangling runs before
  ## codegen, so a user's own `fn push` is `tuck_push` here and only the
  ## runtime's is `push`.
  call != nil and call.kind == exkCall and
    call.callee != nil and call.callee.kind == exkVar and
    call.callee.name == "push" and
    ((call.args.len == 1 and call.args[0] != nil and call.args[0].kind == exkStruct) or
     (call.argsExploded and call.args.len == 2))

proc pushArgs(res: Resolution, call: Expr): tuple[items, value: Expr] =
  ## `push`'s `items` and `value`: by name from a payload literal, or by the
  ## recorded param order once lowering exploded it (`push(xs, v)`). The
  ## order is recorded since an imported extern's params are (audit Y14);
  ## reading only the literal then lost every in-place append.
  if not call.argsExploded:
    for f in call.args[0].fields:
      if f.name == "items": result.items = f.value
      elif f.name == "value": result.value = f.value
    return
  let params = res.knownCallParams(call)
  if params.isNone: return
  for i, name in params.get:
    if i >= call.args.len: break
    if name == "items": result.items = call.args[i]
    elif name == "value": result.value = call.args[i]

proc pushCallOf(res: Resolution, e: Expr): Expr =
  ## The runtime `push` call this plain assignment's value is, or nil.
  if not placeAssign(e): return nil
  var call = e.assignVal
  if call != nil and res.hasCall(call): call = res.call(call)
  if not isRtPushCall(call): return nil
  call

proc selfAppendParts*(res: Resolution, e: Expr): tuple[read, value: Expr] =
  ## `xs = {items: xs, value: v} push` — an append whose result is assigned
  ## back to its own argument. Returns the READ of `xs` (the `items:` value,
  ## which carries the read's stamps — its final use, its owner field) and
  ## `v`; both nil when the statement is not that shape.
  ##
  ## WHY THIS IS A SPECIAL CASE AND NOT AN OPTIMISATION PASS. The runtime's
  ## `push` returns a NEW seq, because value semantics forbid writing through
  ## a parameter — so every append copies the whole sequence and a build loop
  ## is O(n^2). Measured: 50k/100k appends took 1.29s/5.24s in release, a
  ## ratio of 4.06 on a doubled input.
  ##
  ## But `xs = push(xs, v)` is provably a MOVE: the old value of `xs` is dead
  ## the instant the new one is assigned, so nothing can observe the
  ## difference between copying it and appending in place. Every backend's
  ## host already has an amortised append (`add` / `append` / `~=`), so this
  ## needs no new runtime — only for the emitters to recognise the shape.
  ##
  let call = pushCallOf(res, e)
  if call == nil: return
  # Read by the names std/seq declares them with.
  let (items, value) = pushArgs(res, call)
  if items == nil or value == nil: return
  if items.kind notin {exkVar, exkField} or pathOf(items) != pathOf(e.target):
    return
  (items, value)

proc copiedValue*(e: Expr): Expr =
  ## The value under an `exkCopy` (ownership_nodes), or `e` itself. For an
  ## emitter asking what a binding DECLARES — its type, whether it is a
  ## record construction, which module built it: a copy changes none of it.
  if e != nil and e.kind == exkCopy: e.copied else: e

proc selfAppendValue*(res: Resolution, e: Expr): Expr =
  ## The `v` of `xs = {items: xs, value: v} push`, or nil (selfAppendParts).
  selfAppendParts(res, e).value

proc selfConcatParts*(res: Resolution, e: Expr): tuple[read, value: Expr] =
  ## `s = s + <expr>` on a `str` — a concatenation assigned back over its own
  ## LEFT operand. Returns that operand (the read of `s`, with its stamps)
  ## and `<expr>`; both nil when the statement is not that shape.
  ##
  ## The twin of selfAppendValue above, and the same argument: the old `s` is
  ## dead the instant the new one lands, so growing it in place is
  ## unobservable. Syntactic, so there is no liveness to get wrong.
  ##
  ## IT IS WORTH MORE THAN IT LOOKS. `s = s + t` in a loop is O(n^2) on every
  ## backend, because each concatenation copies the whole string — measured at
  ## 100k/200k/400k iterations, Nim took 117/461/1859 ms, a clean 4x per
  ## doubling. Emitting the host's amortised append instead took the 200k case
  ## from 460 ms to 2 ms and turned the loop linear.
  ##
  ## LEFT OPERAND ONLY, and the right must not name the target:
  ##   `s = t + s`  is a PREPEND, and appending would silently reverse it
  ##   `s = s + s`  would grow a string while reading it
  if not plainVarAssign(e): return
  let v = e.assignVal
  if v == nil or v.kind != exkBinary or not isStringConcat(v): return
  if v.left == nil or v.left.kind != exkVar or v.left.name != e.target.name:
    return
  if mentionsName(v.right, e.target.name): return
  (v.left, v.right)
