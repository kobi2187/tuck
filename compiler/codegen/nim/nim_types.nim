# compiler/codegen/nim/nim_types.nim
#
# Types: sum types (payload unions, equality, drop, protocol transitions),
# records, aliases, objects, interfaces and their impl tables.

import std/[strutils, sets, sequtils]
import ../../[ast, ast_query, codegen_common]
import ./nim_type, ./nim_ctx, ./nim_expr
import ./nim_fns

proc sharedTags*(m: Module): HashSet[string] =
  ## Variant names declared by more than one sum type in the module. Nim lets
  ## an enum field be used bare only while it is unambiguous (issue #102).
  var seen: HashSet[string]
  for d in m.decls:
    if d != nil and d.kind == dkType and d.typeBody != nil and
       d.typeBody.kind == tkSum:
      for v in d.typeBody.variants:
        if v.name in seen: result.incl v.name
        seen.incl v.name

proc genTransitionProcs*(d: Decl, kindName: string, hasPayload: bool,
                         shared: HashSet[string] = initHashSet[string]()): string =
  ## The two procs a sum with a `transitions` block gets: `canTransition`, a
  ## pure case over the allowed edges, and `transitionTo`, which raises on a
  ## disallowed edge before assigning.
  var canLines: seq[string]
  canLines.add("proc canTransition*(frm, to: " & kindName & "): bool =")
  canLines.add("  case frm")
  proc tag(n: string): string =
    if n in shared: kindName & "." & n else: n
  for v in d.typeBody.variants:
    let allowed = allowedTransitions(d.typeBody, v.name)
    if allowed.len > 0:
      canLines.add("  of " & tag(v.name) & ": to in {" &
                   allowed.mapIt(tag(it)).join(", ") & "}")
    else:
      canLines.add("  of " & tag(v.name) & ": false")
  var res = canLines.join("\n") & "\n"
  let kindOf = if hasPayload: ".kind" else: ""
  res.add("proc transitionTo*(self: var " & d.name & ", target: " & d.name & ") =\n" &
          "  if not canTransition(self" & kindOf & ", target" & kindOf & "):\n" &
          "    raise newException(ValueError, \"Invalid transition \" & $self" & kindOf &
          " & \" -> \" & $target" & kindOf & ")\n" &
          "  self = target\n")
  return res

proc genericsOf(d: Decl): string =
  ## `[H]` for a generic sum (#407), "" for any other: its payload objects,
  ## the sum and the procs over it all take its parameters.
  if d.generics.len > 0: "[" & d.generics.join(", ") & "]" else: ""

proc sumOf(d: Decl): string = d.name & genericsOf(d)
  ## The sum as a type: `Resource[H]`.

proc genSumEquality(d: Decl): string =
  ## `==` for a payload sum.
  ##
  ## Nim's structural `==` for objects walks `fields`, and that iterator does
  ## not work over a CASE object: comparing two of them reported "parallel
  ## 'fields' iterator does not work for 'case' objects", pointing into
  ## Nim's system.nim. So `a == b` on any payload sum failed to build — with
  ## or without recursion, and on this backend alone. Odin compares its
  ## tagged union natively and D its tagged struct, so this compiled on two
  ## backends out of three.
  ##
  ## Same tag, then the ACTIVE payload only. Comparing the inactive branches
  ## is what Nim refuses and would be meaningless anyway — a union's other
  ## arms hold whatever was last written there.
  ## `{.noSideEffect.}` is explicit because Nim cannot INFER it through
  ## recursion, and a recursive sum's `==` is recursive by construction:
  ## comparing two `Add`s compares their `seq[Expr]` edges, which compares
  ## two more Exprs. Without the pragma that reported "'==' can have side
  ## effects" from inside Nim's own comparisons.nim.
  result = "\nproc `==`*" & genericsOf(d) & "(a, b: " & sumOf(d) & "): bool {.noSideEffect.} =\n" &
           "  if a.kind != b.kind: return false\n" &
           "  case a.kind\n"
  for v in d.typeBody.variants:
    if v.fields.len == 0:
      result.add("  of " & v.name & ": true\n")
    else:
      let f = sumPayloadField(v.name)
      result.add("  of " & v.name & ": a." & f & " == b." & f & "\n")

proc genSumDrop(d: Decl): string =
  ## `tuckDrop` for a payload sum: the live variant's payload, dropped
  ## deeply. Nim's `fields` does not work over a CASE object, so the runtime's
  ## generic drop cannot reach the variants; this overload is the one a drop
  ## of the sum (or of anything holding it) finds.
  result = "\nproc tuckDrop*" & genericsOf(d) & "(x: var " & sumOf(d) & ") =\n  case x.kind\n"
  for v in d.typeBody.variants:
    if v.fields.len == 0:
      result.add("  of " & v.name & ": discard\n")
    else:
      result.add("  of " & v.name & ": tuckDrop(x." & sumPayloadField(v.name) & ")\n")

proc genPayloadUnion(d: Decl, kindName: string): string =
  ## The tagged union: a kind enum, an object type of its own for each
  ## variant's payload, and the case object holding one field per variant
  ## (named after it: no cross-branch name clashes). One `type` section, so
  ## the payload types and the sum may refer to each other.
  var tags: seq[string]
  for v in d.typeBody.variants: tags.add(v.name)
  result.add("type\n  " & kindName & "* = enum " & tags.join(", ") & "\n")
  for v in d.typeBody.variants:
    if v.fields.len == 0: continue
    result.add("  " & sumPayloadType(d.name, v.name) & "*" & genericsOf(d) & " = object\n")
    for f in v.fields:
      result.add("    " & f.name & "*: " & genType(f.typ) & "\n")
  result.add("  " & d.name & "*" & genericsOf(d) & " = object\n    case kind*: " & kindName & "\n")
  for v in d.typeBody.variants:
    if v.fields.len == 0:
      result.add("    of " & v.name & ": discard\n")
    else:
      result.add("    of " & v.name & ": " & sumPayloadField(v.name) & "*: " &
                 sumPayloadType(d.name, v.name) & genericsOf(d) & "\n")

proc genEdgeNames(d: Decl): string =
  ## Tells the runtime's `toStr` which payload fields are a recursive child.
  for v in d.typeBody.variants:
    let edges = edgeNames(v.fields)
    if edges != "":
      result.add("template tuckEdges*(T: typedesc[" & sumPayloadType(d.name, v.name) &
                 "]): string = \"" & edges & "\"\n")

proc genSharedFields(d: Decl): string =
  ## One accessor pair per field several variants share: `c.link` where `c` can
  ## be in more than one of them finds it in the live one. The `var` form is
  ## the place a write goes to.
  for f in sharedFields(d.typeBody):
    for (param, ret) in {sumOf(d): "lent ", "var " & sumOf(d): "var "}:
      result.add("\nproc " & sharedAccessor(d.name, f) & "*" & genericsOf(d) & "(x: " & param & "): " &
                 ret & genType(f.typ) & " {.inline.} =\n  case x.kind\n")
      for o in f.owners:
        result.add("  of " & o & ": result = x." & sumPayloadField(o) & "." & f.name & "\n")
      if f.owners.len < d.typeBody.variants.len:   # the checker let none here
        result.add("  else: result = x." & sumPayloadField(f.owners[0]) & "." & f.name & "\n")

proc genSumType*(ctx: var CodegenCtx, d: Decl): string =
  ## A sum type as Nim: a plain `enum` when no variant has a payload, else a
  ## `<Name>Kind` enum plus a case object whose branches each hold one NAMED
  ## object (`<Name>_<Variant>`). Named, not a tuple: Nim's classic runtime
  ## cannot generate C for a recursive type through an anonymous tuple
  ## (`Expr` holding `seq[Expr]` in a variant), which a program built
  ## `--mm:none` needs. Payload sums also get structural `==`; transitions add their
  ## procs.
  let hasPayload = sumHasPayload(d.typeBody)
  let hasTransitions = d.typeBody.transitions.len > 0
  if not hasPayload and not hasTransitions:
    # plain enum (also what decision tables key over)
    var tags: seq[string]
    for v in d.typeBody.variants:
      tags.add(if v.value != "": v.name & " = " & v.value else: v.name)
    return "type " & d.name & "* = enum " & tags.join(", ") & "\n"

  var res = ""
  var kindName = d.name
  if hasPayload:
    kindName = d.name & "Kind"
    res.add(genPayloadUnion(d, kindName))
  else:
    res.add("type " & d.name & "* = enum ")
    var tags: seq[string]
    for v in d.typeBody.variants: tags.add(v.name)
    res.add(tags.join(", ") & "\n")

  if hasPayload:
    res.add(genSumEquality(d))
    res.add(genSumDrop(d))
    res.add(genEdgeNames(d))
    res.add(genSharedFields(d))
  if hasTransitions:
    # transition matrix: pure predicate + checked assignment
    res.add(genTransitionProcs(d, kindName, hasPayload, sharedTags(ctx.module)))
  return res

proc genRecordType*(ctx: var CodegenCtx, d: Decl): string =
  ## A record as a Nim value `object`, followed by its invariant validator and
  ## its member fns. A record declared in a C `extern` block imports the C
  ## struct instead (a pointer alias when it has no fields — an opaque handle).
  var fieldsStr: seq[string]
  for f in d.typeBody.fields:
    fieldsStr.add("  " & f.name & "*: " & genType(f.typ))
  let fieldsBody = if fieldsStr.len > 0: fieldsStr.join("\n") else: "  discard"
  let tGen = if d.generics.len > 0: "[" & d.generics.join(", ") & "]" else: ""
  # A C struct (declared inside `extern [c, header: ...]`) must DECLARE the
  # foreign type, not define a second one: Nim #includes the header, so a
  # plain object would be a distinct C type with identical layout and the
  # C compiler rejects the call ("cannot convert struct <anonymous>").
  # Mirrors how Nim's own posix module binds `struct timespec`. `bycopy`
  # keeps it passed by value, which is the C signature's contract.
  if d.typeExternHeader != "":
    # A FIELDLESS extern type is an opaque handle: `typedef struct Foo Foo;`
    # with no definition in the header. Its size is unknown, so it can only
    # ever be held as a pointer — `bycopy` would ask C for a size it does
    # not have ("unknown type size"). The alias is what callers name.
    if d.typeBody.fields.len == 0:
      return "type " & d.name & "Obj {.importc: \"" & d.name & "\", header: \"" &
             d.typeExternHeader & "\", incompleteStruct.} = object\n" &
             "type " & d.name & "* = ptr " & d.name & "Obj\n"
    return "type " & d.name & "* {.importc: \"" & d.name & "\", header: \"" &
           d.typeExternHeader & "\", bycopy.} = object\n" & fieldsBody & "\n"
  # Tier 1 records are value types (spec §7.1) — plain object, not ref
  var res = "type " & d.name & "*" & tGen & " = object\n" & fieldsBody & "\n"
  var invariantChecks: seq[string]
  # The predicate's bare names are the type's fields; the checker
  # recorded them (resolution.isOwnerField), so they print as `self.<name>`.
  var checkCtx = CodegenCtx(definedVars: initHashSet[string](), indent: 0,
                            res: ctx.res)
  for member in d.typeMembers:
    if member.kind == dkExpr:
      let condStr = checkCtx.genExpr(member.expr)
      # NOT `assert`: `-d:release` strips it outright, which is exactly
      # the build where a violated invariant means corrupt data.
      # ROADMAP's 2026-08-25 ruling 5 says invariants stay on in release,
      # opt-out only — `tuckNoInvariants` is that opt-out, independent of
      # `release`/`danger` (mirrors the D backend's `tuckNoInvariants`).
      invariantChecks.add("  if not (" & condStr & "): tuckInvariantFailed(" &
                          invariantCondLit(member.expr) & ", " &
                          invariantTypeLit(d.name) & ")")
  if invariantChecks.len > 0:
    res.add("\nproc validate*(self: " & d.name & ") =\n  when not defined(tuckNoInvariants):\n" &
            invariantChecks.join("\n").indent(2) & "\n")
  # manager types carry functionality: member fns join the catalog
  for member in d.typeMembers:
    if member.kind == dkFn:
      res.add("\n" & ctx.genDecl(member) & "\n")
  return res

proc genAliasType*(d: Decl): string =
  ## A type alias: a `distinct` with borrowed arithmetic, comparison and `$`
  ## when the declaration makes it a new type, else a plain Nim alias.
  let typeBodyStr = genType(d.typeBody)
  if isDistinctAlias(d.typeBody):
    # Nim distinct + borrowed ops: same bits, incompatible type
    var res = "type " & d.name & "* = distinct " & typeBodyStr & "\n"
    # `div`/`mod` are INTEGER ops in Nim — borrowing them for a float
    # base makes the type fail to compile the moment it is declared,
    # which is what blocked the language's own recommended unit-safety
    # pattern (`distinct Miles = f64`, mirroring std/time's u32 units)
    # for every non-integer unit.
    let isFloat = typeBodyStr in ["float32", "float64", "float"]
    let arith = if isFloat: @["+", "-", "*"]
                else: @["+", "-", "*", "div", "mod"]
    for op in arith:
      res.add("proc `" & op & "`*(a, b: " & d.name & "): " & d.name & " {.borrow.}\n")
    for op in ["==", "<", "<="]:
      res.add("proc `" & op & "`*(a, b: " & d.name & "): bool {.borrow.}\n")
    res.add("proc `$`*(a: " & d.name & "): string {.borrow.}\n")
    return res
  let aGen = if d.generics.len > 0: "[" & d.generics.join(", ") & "]" else: ""
  return "type " & d.name & "*" & aGen & " = " & typeBodyStr & "\n"

proc genObjectDecl*(ctx: var CodegenCtx, d: Decl): string =
  ## A manager object: its fields land in the type section, its members and
  ## anything composed into it come back as top-level procs.
  var fields: seq[string]
  for f in d.objFields:
    fields.add("  " & f.name & "*: " & genType(f.typ))
  var members = ""
  for member in d.objMembers:
    # lowering.composeObject has already merged every RESOLVED `+ X`. What
    # can still reach here is one that named nothing declared — a sketch.
    if isCompositionEntry(member):
      members.add("# + " & compositionTargetName(member) & " (undeclared — sketch)\n")
    elif member.kind == dkFn:
      members.add(ctx.genMemberFn(member, d.name) & "\n")
    else:
      members.add(ctx.genDecl(member) & "\n")
  let body = if fields.len > 0: fields.join("\n") else: "  discard"
  # manager objects hold var state but are Tier 1 value types too. A moved
  # object's struct is the generated module's (iface_hoist); only its members
  # are emitted here.
  if d.hoistedTo == "":
    ctx.typeSection.add("type " & d.name & "* = object\n" & body)
  members

proc genTypeDecl*(ctx: var CodegenCtx, d: Decl): string =
  ## A `type`: a sum, a record, or an alias of another type.
  if d.typeBody == nil: return ""
  if d.typeBody.kind == tkSum: ctx.genSumType(d)
  elif d.typeBody.kind == tkRecord: ctx.genRecordType(d)
  else: genAliasType(d)

proc implVarDecls(ctx: CodegenCtx, d: Decl, sats: seq[Decl]): string =
  ## Satisfiers whose members live in a module this one cannot import: one
  ## function reference per contract member, which that module fills in at
  ## start-up (tuckRegister) and this module's dispatch calls through.
  for v in implVars(ctx.res, ctx.module, d, sats):
    var params: seq[string]
    for i, p in v.mem.fnParams:
      let ty = if isSelfType(p.typ): (if i == 0 and v.selfByRef: "var " else: "") & v.sat.name
               else: genType(p.typ)
      params.add(nimParamName(p.name) & ": " & ty)
    let ret = if v.mem.fnReturnType == nil: "void"
              elif isSelfType(v.mem.fnReturnType): v.sat.name
              else: genType(v.mem.fnReturnType)
    result.add("\nvar " & v.name & "*: proc (" & params.join(", ") & "): " &
               ret & " {.nimcall.}\n")

proc genInterfaceType*(ctx: var CodegenCtx, d: Decl): string =
  ## An interface value is a VARIANT over the types that satisfy it: a tag
  ## plus the object itself, copied in (spec §5.3). Copy, not a pointer to
  ## the original — that is the same rule as every other value in Tuck, and
  ## it is what makes returning one, storing one in a field, and collecting
  ## them all just work with no lifetime questions.
  ##
  ## A variant rather than `array[max(sizeof), byte]` + copyMem: Tuck objects
  ## hold `str` and `Seq`, which the backend manages, and a byte blit never
  ## adjusts the refcount — the source's destructor would free the payload out
  ## from under the copy. The variant lets Nim generate the right copy and
  ## destroy per branch.
  ##
  ## The tag replaces the function table entirely: dispatch is a `case`
  ## calling the concrete member fn directly, so there are no thunks and the
  ## optimizer can see through it.
  let sats = ctx.satisfiersOf(d.name)
  if sats.len == 0:
    # Declared but nothing satisfies it — still a legal declaration, and
    # there is no value to represent.
    return "# interface " & d.name & ": no satisfying types\n"
  var tags: seq[string]
  var branches: seq[string]
  for s in sats:
    let tag = d.name & "_is_" & s.name
    tags.add(tag)
    branches.add("  of " & tag & ": " & s.name & "Val*: " & s.name)
  result = "type " & d.name & "Tag* = enum " & tags.join(", ") & "\n\n"
  result.add("type " & d.name & "* = object\n" &
             "  case tag*: " & d.name & "Tag\n" &
             branches.join("\n") & "\n")
  # Its drop (rule G): the live satisfier's payload. A case object, so the
  # runtime's generic walk cannot reach the branches (as for a payload sum).
  result.add("\nproc tuckDrop*(x: var " & d.name & ") =\n  case x.tag\n")
  for s in sats:
    result.add("  of " & d.name & "_is_" & s.name & ": tuckDrop(x." & s.name & "Val)\n")
  # And its `==`, for the reason a payload sum has one (above): a sum holding
  # an interface compares it (#262).
  result.add("\nproc `==`*(a, b: " & d.name & "): bool {.noSideEffect.} =\n" &
             "  if a.tag != b.tag: return false\n  case a.tag\n")
  for s in sats:
    result.add("  of " & d.name & "_is_" & s.name & ": a." & s.name & "Val == b." &
               s.name & "Val\n")
  result.add(ctx.implVarDecls(d, sats))

proc sumEqForwardDecls*(ctx: var CodegenCtx, m: Module): string =
  ## The generated `==` operators, forward-declared for the same reason the
  ## fns below are: two sums that hold each other need each other's `==`, and
  ## whichever is emitted second is undeclared at the first one's use. Mutual
  ## recursion between TYPES made this reachable the moment `==` was
  ## generated at all.
  for d in m.decls(dkType):
    if d == nil or d.typeBody == nil or d.typeBody.kind != tkSum: continue
    if not sumHasPayload(d.typeBody): continue
    # An IMPORTED sum is visible here as a copy; its `==` and drop live in the
    # module that declares it. Forward-declaring them here left a declaration
    # with no body, so any module importing one failed to build.
    if d.origin != NoModule: continue
    result.add("proc `==`*" & genericsOf(d) & "(a, b: " & sumOf(d) & "): bool {.noSideEffect.}\n")
    # And its drop: the runtime's generic walk of a Seq[Other] instantiates
    # where it is first used, so a sum's drop has to be visible before any
    # sum that holds it is defined.
    result.add("proc tuckDrop*" & genericsOf(d) & "(x: var " & sumOf(d) & ")\n")
  # An interface's `==` too: a sum that holds one is defined before it (#262).
  for d in m.decls(dkInterface):
    if d.origin == NoModule and ctx.satisfiersOf(d.name).len > 0:
      result.add("proc `==`*(a, b: " & d.name & "): bool {.noSideEffect.}\n")
  if result.len > 0: result.add("\n")
