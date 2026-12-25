# compiler/codegen/odin/odin_types.nim
#
# Types: sum types (variant structs, tag projections, payload unions,
# equality, `is` procs, drops, protocol transitions), records, aliases,
# objects, consts and static asserts, interfaces and their impl tables.

import std/[strutils, sets]
import ../../[ast, ast_query, codegen_common]
from ../../ownership_elab import owning, dropsDeep, comparedDeep
import ./odin_ctx, ./odin_expr
import ./odin_fns

proc genTransitionProcs*(ctx: var OdinCodegenCtx, d: Decl, kindName: string,
                        hasPayload: bool): string =
  ## A sum's `transitions` as two type-qualified Odin procs:
  ## `canTransition_<T>`, a switch over the allowed edges, and
  ## `transitionTo_<T>`, which asserts the edge before assigning through `self`.
  let ind = "  ".repeat(ctx.indent)
  # Names are type-qualified: Odin has no overloading or class scoping, so
  # two sum types in one package would otherwise collide.
  let canName = "canTransition_" & d.name
  var canLines: seq[string]
  canLines.add(ind & canName & " :: proc(frm: " & kindName & ", to: " &
               kindName & ") -> bool {")
  canLines.add(ind & "\tswitch frm {")
  for v in d.typeBody.variants:
    let allowed = allowedTransitions(d.typeBody, v.name)
    if allowed.len > 0:
      var conds: seq[string]
      for a in allowed: conds.add("to == ." & a)
      canLines.add(ind & "\tcase ." & v.name & ": return " & conds.join(" || "))
    else:
      canLines.add(ind & "\tcase ." & v.name & ": return false")
  canLines.add(ind & "\t}")
  canLines.add(ind & "\treturn false")
  canLines.add(ind & "}")
  var res = canLines.join("\n") & "\n"
  # A union-typed value carries its own tag, so the payload case assigns the
  # whole value rather than copying slot by slot.
  let subject = if hasPayload: "tag_" & d.name & "(self^)" else: "self^"
  let target = if hasPayload: "tag_" & d.name & "(target)" else: "target"
  res.add(ind & "transitionTo_" & d.name & " :: proc(self: ^" & d.name &
          ", target: " & d.name & ") {\n" &
          ind & "\tassert(" & canName & "(" & subject & ", " & target &
          "), \"Invalid transition\")\n" &
          ind & "\tself^ = target\n" & ind & "}\n")
  return res

proc variantTagList*(d: Decl, withValues = false): string =
  ## The variant names, optionally with the explicit ordinals a C enum needs.
  var tags: seq[string]
  for v in d.typeBody.variants:
    tags.add(if withValues and v.value != "": v.name & " = " & v.value
             else: v.name)
  tags.join(", ")

proc genVariantStruct*(ctx: var OdinCodegenCtx, d: Decl, v: VariantDef,
                      ind: string): string =
  ## One variant of a payload union, as its own struct.
  ##
  ## In a RECURSIVE sum no variant is empty (#329). Odin gives a union with one
  ## sized variant that variant's own LLVM type, padded to the union's size;
  ## reaching the union through the variant, which is then still being made, it
  ## takes it for 0 bytes and pads too much, and every store of the union runs
  ## past its block. With two sized variants it uses the size it knows.
  let vName = d.name & "_" & v.name
  if v.fields.len == 0:
    let body = if d.typeBody.recursive: "_: u8" else: ""
    return ind & vName & " :: struct {" & body & "}\n"
  var fieldLines: seq[string]
  for f in v.fields:
    fieldLines.add(ind & "\t" & f.name & ": " & ctx.odinType(f.typ) & ",")
  ind & vName & " :: struct {\n" & fieldLines.join("\n") & "\n" & ind & "}\n"

proc genTagProjection*(d: Decl, kindName, ind: string): string =
  ## Transitions compare states, so a payload union also needs a tag enum and
  ## a projection from value to tag.
  result = ind & kindName & " :: enum { " & variantTagList(d) & " }\n"
  result.add(ind & "tag_" & d.name & " :: proc(v: " & d.name & ") -> " &
             kindName & " {\n" & ind & "\tswitch _ in v {\n")
  for v in d.typeBody.variants:
    result.add(ind & "\tcase " & d.name & "_" & v.name & ": return ." &
               v.name & "\n")
  result.add(ind & "\t}\n" & ind & "\treturn ." &
             d.typeBody.variants[0].name & "\n" & ind & "}\n")

proc genPayloadUnion*(ctx: var OdinCodegenCtx, d: Decl, kindName: string,
                     hasTransitions: bool, ind: string): string =
  ## Odin has a real tagged union: each variant becomes its own struct and the
  ## union carries them directly — no hand-rolled kind enum, and
  ## `switch v in value` gets exhaustiveness from the compiler.
  var members: seq[string]
  for v in d.typeBody.variants:
    result.add(ctx.genVariantStruct(d, v, ind))
    members.add(d.name & "_" & v.name)
  result.add(ind & d.name & " :: union {" & members.join(", ") & "}\n")
  if hasTransitions:
    result.add(genTagProjection(d, kindName, ind))

proc sumNamesIn(m: Module): HashSet[string] =
  ## The names of every payload-carrying sum declared in `m`. A field of one
  ## of these types needs its own equality proc, not `==`, when a containing
  ## sum's equality is generated.
  for d in m.decls(dkType):
    if d != nil and d.typeBody != nil and d.typeBody.kind == tkSum and
       sumHasPayload(d.typeBody):
      result.incl(d.name)

proc odinFieldNeq(ctx: OdinCodegenCtx, f: FieldDef, ind: string,
                  sums: HashSet[string]): string =
  ## The lines that return false when this field differs.
  ##
  ## Odin will not compare anything holding a dynamic array — not the union,
  ## not the variant struct, not the array — so a Seq field is compared
  ## element by element, and an element that is itself a payload sum goes
  ## through that sum's own generated `_eq`. Any other field that owns storage
  ## (a sum, a record holding one, a Seq of either) is walked by the runtime
  ## (`tuckEqual`): `!=` on it did not build (A225).
  let elem = seqElem(f.typ)
  if elem == nil and ctx.res.comparedDeep(ctx.module, f.typ):
    return ind & "if !rt.tuckEqual(av." & f.name & ", bv." & f.name &
           ") { return false }\n"
  if f.typ.isEdge:
    let (a, b) = ("av." & f.name & ".at^", "bv." & f.name & ".at^")
    let same = if elem.name in sums: elem.name & "_eq(" & a & ", " & b & ")"
               else: "rt.tuckEqual(" & a & ", " & b & ")"
    return ind & "if !" & same & " { return false }\n"
  if elem == nil:
    return ind & "if av." & f.name & " != bv." & f.name & " { return false }\n"
  result = ind & "if len(av." & f.name & ") != len(bv." & f.name &
           ") { return false }\n"
  result.add(ind & "for i := 0; i < len(av." & f.name & "); i += 1 {\n")
  let a = "av." & f.name & "[i]"
  let b = "bv." & f.name & "[i]"
  if elem.kind == tkNamed and elem.name in sums:
    result.add(ind & "  if !" & elem.name & "_eq(" & a & ", " & b &
               ") { return false }\n")
  elif ctx.res.comparedDeep(ctx.module, elem):
    result.add(ind & "  if !rt.tuckEqual(" & a & ", " & b &
               ") { return false }\n")
  else:
    result.add(ind & "  if " & a & " != " & b & " { return false }\n")
  result.add(ind & "}\n")

proc genSumEqProc(ctx: OdinCodegenCtx, d: Decl, ind: string, sums: HashSet[string]): string =
  ## Structural `==` for a payload sum, as a PROC: Odin has no operator
  ## overloading, so odin_ops.genBinary routes `==`/`!=` here.
  ##
  ## Odin refuses to compare a union that is not "simply comparable", and a
  ## recursive sum never is — its edges are dynamic arrays, and neither the
  ## union nor the variant struct nor the array itself can be compared with
  ## `==`. So every field is compared explicitly. A type assertion on each
  ## side picks the ACTIVE variant; the union carries its own tag, so there is
  ## no kind field to check first.
  result = "\n" & ind & d.name & "_eq :: proc(a, b: " & d.name &
           ") -> bool {\n"
  for v in d.typeBody.variants:
    let vName = d.name & "_" & v.name
    result.add(ind & "  if av, aok := a.(" & vName & "); aok {\n")
    result.add(ind & "    _ = av\n")
    result.add(ind & "    bv, bok := b.(" & vName & ")\n")
    result.add(ind & "    _ = bv\n")
    result.add(ind & "    if !bok { return false }\n")
    for f in v.fields:
      result.add(ctx.odinFieldNeq(f, ind & "    ", sums))
    result.add(ind & "    return true\n")
    result.add(ind & "  }\n")
  result.add(ind & "  return false\n" & ind & "}\n")

proc genSumIsProcs(d: Decl, ind: string): string =
  ## `S_is_V`: does a value of payload sum S hold variant V? Odin tests a
  ## union's variant only in a statement (`_, ok := x.(S_V)`), so a `match`
  ## used as a VALUE — a ternary chain — calls these (audit T15: it compared
  ## the union against an `SKind` enum no payload sum declares).
  for v in d.typeBody.variants:
    result.add("\n" & ind & d.name & "_is_" & v.name & " :: proc(x: " & d.name &
               ") -> bool {\n" & ind & "  _, ok := x.(" & d.name & "_" & v.name &
               ")\n" & ind & "  return ok\n" & ind & "}\n")

proc genSharedFields(ctx: var OdinCodegenCtx, d: Decl, ind: string): string =
  ## Two accessors per field several variants share: the value, found in the
  ## live variant, and its address (`_at`) for a write.
  for f in sharedFields(d.typeBody):
    let (name, typ) = (sharedAccessor(d.name, f), ctx.odinType(f.typ))
    for (suffix, param, ret, sw, get) in [("", d.name, typ, "v in x", "v."),
        ("_at", "^" & d.name, "^" & typ, "&v in x^", "&v.")]:
      result.add("\n" & ind & name & suffix & " :: proc(x: " & param & ") -> " &
                 ret & " {\n" & ind & "  #partial switch " & sw & " {\n")
      for o in f.owners:
        result.add(ind & "  case " & d.name & "_" & o & ": return " & get & f.name & "\n")
      result.add(ind & "  }\n" & ind & "  unreachable()\n" & ind & "}\n")

proc fieldDropLine(ctx: var OdinCodegenCtx, t: Type, path, ind: string): string =
  ## The line that releases one owned field of a variant, or "".
  if not ctx.res.owning(ctx.module, t): return ""
  ind & ctx.odinDrop(t, path, ctx.res.dropsDeep(ctx.module, t)) & "\n"

proc genSumDropProc(ctx: var OdinCodegenCtx, d: Decl, ind: string): string =
  ## `S_drop`: frees what a value of the payload sum owns, depth first, by the
  ## type's own shape (rule G). It takes the value, as `rt.tuckDrop` does, so
  ## a parameter can be dropped; a copy of the header shares every buffer it
  ## frees. A recursive sum's edge is a Seq of the sum, which calls back here.
  result = "\n" & ind & d.name & "_drop :: proc(x: " & d.name & ") {\n"
  result.add(ind & "  #partial switch v in x {\n")
  for v in d.typeBody.variants:
    var lines = ""
    for f in v.fields:
      lines.add(ctx.fieldDropLine(f.typ, "v." & f.name, ind & "    "))
    if lines == "": continue
    result.add(ind & "  case " & d.name & "_" & v.name & ":\n")
    result.add(lines)
  result.add(ind & "  }\n" & ind & "}\n")

proc genRecordDropProc(ctx: var OdinCodegenCtx, d: Decl, ind: string): string =
  ## `R_drop`: frees what a record owns, field by field, by the type's own
  ## shape (rule G) rather than by Odin's type information at every drop.
  if not ctx.recordOwns(d): return ""
  var lines = ""
  for f in d.typeBody.fields:
    lines.add(ctx.fieldDropLine(f.typ, "x." & f.name, ind & "  "))
  "\n" & ind & d.name & "_drop :: proc(x: " & d.name & ") {\n" & lines &
    ind & "}\n"

proc genSumType*(ctx: var OdinCodegenCtx, d: Decl): string =
  ## A sum type is a plain enum unless it carries payloads or declares
  ## transitions.
  let ind = "  ".repeat(ctx.indent)
  let hasPayload = sumHasPayload(d.typeBody)
  let hasTransitions = d.typeBody.transitions.len > 0
  if not hasPayload and not hasTransitions:
    # plain enum (also what decision tables key over)
    return ind & d.name & " :: enum { " & variantTagList(d, withValues = true) &
           " }\n"
  let kindName = if hasPayload: d.name & "Kind" else: d.name
  result = if hasPayload:
             ctx.genPayloadUnion(d, kindName, hasTransitions, ind)
           else:
             ind & d.name & " :: enum { " & variantTagList(d) & " }\n"
  if hasPayload: result.add(ctx.genSumEqProc(d, ind, sumNamesIn(ctx.module)))
  if hasPayload: result.add(genSumIsProcs(d, ind))
  if hasPayload: result.add(ctx.genSharedFields(d, ind))
  if hasPayload and d.generics.len == 0: result.add(ctx.genSumDropProc(d, ind))
  if hasTransitions:
    # transition matrix: pure predicate + checked assignment
    result.add(ctx.genTransitionProcs(d, kindName, hasPayload))

proc genRecordType*(ctx: var OdinCodegenCtx, d: Decl): string =
  ## A record as an Odin `struct` (parametric when generic), then its
  ## `validate_<T>` proc when it declares invariants. A fieldless extern type
  ## is an opaque C handle and becomes `rawptr`.
  let ind = "  ".repeat(ctx.indent)
  var fieldsStr: seq[string]
  for f in d.typeBody.fields:
    fieldsStr.add(ind & "\t" & f.name & ": " & ctx.fieldType(d.name, f) & ",")
  let fieldsBody = if fieldsStr.len > 0: fieldsStr.join("\n") else: ""
  # Odin's parametric structs take `$T: typeid` params
  var tGenParts: seq[string]
  for g in d.generics: tGenParts.add("$" & g & ": typeid")
  let tGen = if tGenParts.len > 0: "(" & tGenParts.join(", ") & ")" else: ""
  # A fieldless extern type is an opaque C handle (`typedef struct Foo Foo;`
  # with no definition): unknown size, only ever held as a pointer.
  if d.typeExternHeader != "" and d.typeBody.fields.len == 0:
    return ind & d.name & " :: rawptr\n"
  # Tier 1 records are value types (spec §7.1) — struct, not a pointer type
  var res = ind & d.name & " :: struct" & tGen & " {\n" &
            (if fieldsBody != "": fieldsBody & "\n" else: "") & ind & "}\n"
  var invariantChecks: seq[string]
  # The predicate's bare names are the type's fields; the checker recorded
  # them (Resolution.ownerFields), so they print as `self.<name>`.
  # Built only for a type that has an invariant: the context holds the module
  # by value, so making one copies every declaration (once per type, that made
  # the emit quadratic in the number of types, #23).
  var checkCtx: OdinCodegenCtx
  var checkCtxMade = false
  for member in d.typeMembers:
    if member.kind == dkExpr:
      if not checkCtxMade:
        checkCtx = OdinCodegenCtx(definedVars: initHashSet[string](), indent: 0,
                                  module: ctx.module, realModules: ctx.realModules,
                                  res: ctx.res, used: ctx.used, shapes: ctx.shapes)
        checkCtxMade = true
      # A test and a runtime call, NOT `assert`: `-disable-assert` strips
      # those, which would undo the ruling that invariants survive a release
      # build (2026-08-25, ruling 5). `tuckNoInvariants` is the one opt-out,
      # as on Nim and D; the runtime call reports and exits 1, as theirs do.
      let condStr = checkCtx.genOdinExpr(member.expr)
      invariantChecks.add(ind & "\t\tif !(" & condStr & ") {\n" & ind &
                          "\t\t\trt.tuckInvariantFailed(" &
                          invariantCondLit(member.expr) & ", " &
                          invariantTypeLit(d.name) & ")\n" & ind & "\t\t}")
  if invariantChecks.len > 0:
    # Odin has no overloading, so these are type-qualified rather than
    # relying on the parameter type to disambiguate.
    res.add(ind & "validate_" & d.name & " :: proc(self: " & d.name & ") {\n" &
            ind & "\twhen !#config(tuckNoInvariants, false) {\n" &
            invariantChecks.join("\n") & "\n" & ind & "\t}\n" & ind & "}\n")
    # production sites wrap construction/returns in __validated_T(...)
    res.add(ind & "__validated_" & d.name & " :: proc(v: " & d.name & ") -> " &
            d.name & " {\n" & ind & "\tvalidate_" & d.name & "(v)\n" &
            ind & "\treturn v\n" & ind & "}\n")
  res.add(ctx.genRecordDropProc(d, ind))
  # manager types carry functionality: member fns join the catalog
  for member in d.typeMembers:
    if member.kind == dkFn:
      res.add("\n" & ctx.genOdinDecl(member) & "\n")
  return res

proc genAliasType*(ctx: var OdinCodegenCtx, d: Decl): string =
  ## A type alias: Odin's native `distinct` when the declaration makes a new
  ## type, a `using` wrapper struct when generic, else a plain alias.
  let ind = "  ".repeat(ctx.indent)
  let typeBodyStr = ctx.odinType(d.typeBody)
  if isDistinctAlias(d.typeBody):
    # Odin has `distinct` natively: same bits, incompatible type, and
    # arithmetic/comparison already work on the distinct type. No wrapper
    # struct or operator overloads needed.
    return ind & d.name & " :: distinct " & typeBodyStr & "\n"
  var aGenParts: seq[string]
  for g in d.generics: aGenParts.add("$" & g & ": typeid")
  let aGen = if aGenParts.len > 0: "(" & aGenParts.join(", ") & ")" else: ""
  return ind & d.name & " :: " & (if aGen != "": "struct" & aGen & " { " &
         "using _: " & typeBodyStr & " }" else: typeBodyStr) & "\n"

proc genObjectDecl*(ctx: var OdinCodegenCtx, d: Decl, ind: string): string =
  ## A manager object: fields become an Odin struct, members and anything
  ## composed into it come back as package-level procs.
  var fields: seq[string]
  for f in d.objFields:
    fields.add(ind & "\t" & f.name & ": " & ctx.fieldType(d.name, f) & ",")
  var members = ""
  for member in d.objMembers:
    # lowering.composeObject has already merged every RESOLVED `+ X`. What
    # can still reach here is one that named nothing declared — a sketch.
    if isCompositionEntry(member):
      members.add(ind & "// + " & compositionTargetName(member) &
                  " (undeclared — sketch)\n")
    elif member.kind == dkFn:
      members.add(ctx.genOdinMemberFn(member, d.name) & "\n")
    else:
      members.add(ctx.genOdinDecl(member) & "\n")
  let body = if fields.len > 0: fields.join("\n") & "\n" else: ""
  # manager objects hold var state but are Tier 1 value types too
  # A moved object's struct is the generated module's (iface_hoist); only its
  # members are emitted here.
  if d.hoistedTo != "": return members
  ind & d.name & " :: struct {\n" & body & ind & "}\n\n" & members

proc genOdinTypeDecl*(ctx: var OdinCodegenCtx, d: Decl): string =
  ## A `type`: a sum, a record, or an alias of another type.
  if d.typeBody == nil: return ""
  if d.typeBody.kind == tkSum: ctx.genSumType(d)
  elif d.typeBody.kind == tkRecord: ctx.genRecordType(d)
  else: ctx.genAliasType(d)

proc genOdinConst*(ctx: var OdinCodegenCtx, d: Decl, ind: string): string =
  ## A literal is a true compile-time constant (`::`); structured data
  ## becomes a package-level var, still one-time and immutable in intent.
  ctx.atGlobalScope = true
  defer: ctx.atGlobalScope = false
  if d.constVal != nil and d.constVal.kind == exkLit:
    ind & d.name & " :: " & ctx.genOdinExpr(d.constVal)
  else:
    ind & d.name & " := " & ctx.genOdinExpr(d.constVal)

proc collectStaticAssert*(ctx: var OdinCodegenCtx, d: Decl): string =
  ## Odin's `#assert` does not reach a runtime value, so the entry point
  ## asserts these; nothing is emitted in place.
  ctx.staticAsserts.add(ctx.genOdinExpr(d.assertExpr))
  ""

proc implVarDecls(ctx: var OdinCodegenCtx, d: Decl, sats: seq[Decl], ind: string): string =
  ## Satisfiers whose members live in a module this one cannot import: one
  ## function reference per contract member, filled in at start-up (tuckRegister)
  ## and called through by this module's dispatch.
  for v in implVars(ctx.res, ctx.module, d, sats):
    let selfT = ctx.importedTypeQualifier(v.sat.name)
    var params: seq[string]
    for i, p in v.mem.fnParams:
      let ty = if isSelfType(p.typ): (if i == 0 and v.selfByRef: "^" else: "") & selfT
               else: ctx.odinType(p.typ)
      params.add(p.name & ": " & ty)
    let rt = v.mem.fnReturnType
    let ret = if rt == nil or (rt.kind == tkNamed and rt.name in ["void", "unit"]): ""
              elif isSelfType(rt): " -> " & selfT
              else: " -> " & ctx.odinType(rt)
    result.add("\n" & ind & v.name & ": proc(" & params.join(", ") & ")" & ret & "\n")

proc genOdinInterface*(ctx: var OdinCodegenCtx, d: Decl, ind: string): string =
  ## A VARIANT over the satisfying types, copied in — mirrors the Nim backend
  ## (spec §5.3). Odin's tagged union does what Nim's case-object does: the
  ## payload is the object itself, so the value owns its data and there is no
  ## lifetime question.
  let sats = ctx.satisfiersOf(d.name)
  if sats.len == 0:
    return ind & "// interface " & d.name & ": no satisfying types\n"
  var tags: seq[string]
  var fields: seq[string]
  for st in sats:
    tags.add(d.name & "_is_" & st.name)
    fields.add(ind & "\t" & st.name & "Val: " &
               ctx.importedTypeQualifier(st.name) & ",")
  result = ind & d.name & "Tag :: enum { " & tags.join(", ") & " }\n\n"
  result.add(ind & d.name & " :: struct {\n" &
             ind & "\ttag: " & d.name & "Tag,\n" &
             fields.join("\n") & "\n" & ind & "}\n")
  result.add(ctx.implVarDecls(d, sats, ind))
