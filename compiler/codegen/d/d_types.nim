# compiler/codegen/d/d_types.nim
#
# Types: interfaces and their impl tables, payload sums, record
# validation, objects, generic records, type declarations and consts.

import std/[strutils]
import ../../[ast, resolution, ast_query, codegen_common]
import ../../drop_plan
import ./d_ctx, ./d_expr
import ./d_fns

proc implVarDecls(ctx: var DCodegenCtx, d: Decl, sats: seq[Decl]): string =
  ## Satisfiers whose members live in a module this one cannot import: one
  ## function reference per contract member, filled in at start-up (tuckRegister)
  ## and called through by this module's dispatch.
  for v in implVars(ctx.res, ctx.module, d, sats):
    let selfT = ctx.importedTypeQualifierD(v.sat.name)
    var params: seq[string]
    for i, p in v.mem.fnParams:
      let ty = if isSelfType(p.typ): (if i == 0 and v.selfByRef: "ref " else: "") & selfT
               else: ctx.dType(p.typ)
      params.add(ty & " " & p.name)
    let ret = if v.mem.fnReturnType == nil: "void"
              elif isSelfType(v.mem.fnReturnType): selfT
              else: ctx.dType(v.mem.fnReturnType)
    result.add("__gshared " & ret & " function(" & params.join(", ") & ") " &
               v.name & ";\n")

proc genDInterface*(ctx: var DCodegenCtx, d: Decl): string =
  ## An interface is a COPYING TAGGED VARIANT over every type that satisfies
  ## it (spec 5.3) — not a vtable, not a pointer to a base. This is not OOP:
  ## the concrete value is copied in, tag and all, so it owns its data and
  ## there is no lifetime question.
  ##
  ## The satisfier set is closed and resolved WHOLE-PROGRAM, which is why
  ## satisfiersOf takes realModules: a type in another module can satisfy an
  ## interface it never heard of (retroactive `satisfies`).
  ##
  ## Shape follows the ODIN backend's — a struct with the tag and one field
  ## per satisfier — because D, like Odin, has no case-object. Verified
  ## against both reference backends before writing this: a wrap copies, a
  ## later wrap sees the newer value, and dispatch picks the arm for the
  ## stored tag (scratchpad/iface-playground/FINDINGS.md).
  let sats = ctx.satisfiersOfD(d.name)
  if sats.len == 0:
    return "// interface " & d.name & ": no satisfying types\n"
  var tags: seq[string]
  for st in sats: tags.add(d.name & "_is_" & st.name)
  result = "enum " & d.name & "Tag { " & tags.join(", ") & " }\n\n"
  result.add("struct " & d.name & " {\n")
  result.add("    " & d.name & "Tag tag;\n")
  for st in sats:
    result.add("    " & ctx.importedTypeQualifierD(st.name) & " " & st.name &
               "Val;\n")
  result.add("}\n")
  result.add(ctx.implVarDecls(d, sats))

proc genDSharedFields(ctx: var DCodegenCtx, sum: string, body: Type): string =
  ## A field several variants share, found in the live one, as a place (Nim's
  ## and Odin's genSharedFields are its twins).
  for f in sharedFields(body):
    result.add("    ref inout(" & ctx.dType(f.typ) & ") " & sharedAccessor(sum, f) &
               "() inout return {\n        switch (kind) {\n")
    for o in f.owners:
      result.add("        case " & sum & "Kind." & o & ": return " &
                 sumPayloadField(o) & "." & f.name & ";\n")
    result.add("        default: assert(0, \"unreachable variant\");\n        }\n    }\n")

proc sumFreeMember(ctx: DCodegenCtx, d: Decl, body: Type): string =
  ## A payload sum's `tuckFree`: the live variant's fields that own, each by
  ## its own drop. Which fields of which variant own is the plan's
  ## (drop_plan, #427); a variant that owns nothing falls to `default`.
  result = "    void tuckFree() {\n"
  let plan = ctx.res.dropPlan(ctx.module, body)
  if plan.variants.len > 0:
    result.add "        switch (kind) {\n"
    for v in plan.variants:
      var line = "        case " & d.name & "Kind." & v.variant.name & ":"
      for f in v.fields:
        line.add " rt.tuckDrop(" & sumPayloadField(v.variant.name) & "." & f.name & ");"
      result.add line & " break;\n"
    result.add "        default: break;\n        }\n"
  result.add "    }\n"

proc genDPayloadSum*(ctx: var DCodegenCtx, d: Decl, body: Type): string =
  ## A PAYLOAD-carrying sum: a discriminant plus one struct per variant,
  ## overlapped in a union.
  ##
  ## This is D's parallel of NIM's case-object, not of Odin's: Odin has a
  ## native tagged union that carries its own tag and has no `.kind` field
  ## (the Odin backend's `X :: union {...}`), so the three backends do NOT
  ## share a representation here and a fix for one is not a fix for another.
  # A generic sum (#407) is a template struct, and so is each variant's
  # payload: inside the template its own name is the instance, so the members
  # below need no arguments; only the payload types name theirs.
  let (params, args) = if d.generics.len == 0: ("", "")
                       else: ("(" & d.generics.join(", ") & ")",
                              "!(" & d.generics.join(", ") & ")")
  var res = "enum " & d.name & "Kind { "
  var tags: seq[string]
  for v in body.variants: tags.add(v.name)
  res.add(tags.join(", ") & " }\n\n")
  for v in body.variants:
    if v.fields.len == 0: continue
    res.add("struct " & d.name & "_" & v.name & params & " {\n")
    for f in v.fields:
      res.add("    " & ctx.dType(f.typ) & " " & f.name & ";\n")
    let edges = edgeNames(v.fields)
    if edges != "": res.add("    enum tuckEdges = \"" & edges & "\";\n")
    res.add("}\n\n")
  res.add("struct " & d.name & params & " {\n")
  res.add("    " & d.name & "Kind kind;\n")
  res.add("    union {\n")
  for v in body.variants:
    if v.fields.len == 0: continue
    res.add("        " & d.name & "_" & v.name & args & " " &
            sumPayloadField(v.name) & ";\n")
  res.add("    }\n")
  # A struct's DEFAULT opEquals compares a union bitwise, which is right by
  # accident when every variant is plain data and silently WRONG as soon as
  # one is not: two structurally identical trees compared unequal because
  # their `T[]` edges are different pointers. It compiled and gave the wrong
  # answer, which is worse than the Nim backend's refusal to compile the same
  # program at all. Same tag, then the ACTIVE payload only — the inactive
  # union arms hold whatever was last written there.
  # A deep copy or a drop (rule G) walks the LIVE variant only: the inactive
  # arms hold whatever was last written there, which a field walk would
  # follow.
  res.add(ctx.sumFreeMember(d, body))
  res.add("    " & d.name & " tuckDup() {\n")
  res.add("        " & d.name & " r = this;\n")
  res.add("        final switch (kind) {\n")
  for v in body.variants:
    let tag = "case " & d.name & "Kind." & v.name & ": "
    if v.fields.len == 0:
      res.add("        " & tag & "break;\n")
    else:
      let f = sumPayloadField(v.name)
      res.add("        " & tag & "r." & f & " = rt.tuckCopy(" & f & "); break;\n")
  res.add("        }\n        return r;\n    }\n")
  res.add("    bool opEquals(const " & d.name & " o) const {\n")
  res.add("        if (kind != o.kind) return false;\n")
  res.add("        final switch (kind) {\n")
  for v in body.variants:
    let tag = "case " & d.name & "Kind." & v.name & ": "
    if v.fields.len == 0:
      res.add("        " & tag & "return true;\n")
    else:
      let f = sumPayloadField(v.name)
      res.add("        " & tag & "return " & f & " == o." & f & ";\n")
  res.add("        }\n    }\n")
  res.add(ctx.genDSharedFields(d.name, body) & "}\n")
  res

proc genDValidate*(ctx: var DCodegenCtx, d: Decl): string =
  ## spec 4.7: an invariant-carrying type validates at every PRODUCTION
  ## site. Emitted behind `version(tuckNoInvariants)` — opt-OUT, so the
  ## checks stay on in a release build by default.
  ##
  ## The Nim backend hardcodes `when not defined(release)`, which makes the
  ## checks impossible to keep in the build where a violated invariant means
  ## corrupt data. ROADMAP's 2026-08-25 ruling 5 reverses that; this backend
  ## is written to the ruling rather than inheriting the bug.
  ##
  ## The predicate's bare names are the type's fields; the checker recorded
  ## them (resolution.isOwnerField), so they print as `self.<name>`.
  var checks: seq[string]
  for member in d.typeMembers:
    if member != nil and member.kind == dkExpr:
      let cond = ctx.genDExpr(member.expr)
      # An explicit test + abort, NOT `assert`: dmd's -release strips
      # asserts, which would silently undo the ruling this guard exists to
      # implement (verified — an assert-based version passed in release).
      checks.add("        if (!(" & cond & "))\n" &
                 "            rt.tuckInvariantFailed(" &
                 invariantCondLit(member.expr) & ", " &
                 invariantTypeLit(d.name) & ");")
  if checks.len == 0: return ""
  "\nvoid validate_" & d.name & "(" & d.name & " self)\n{\n" &
    "    version (tuckNoInvariants) {} else\n    {\n" &
    checks.join("\n") & "\n    }\n}\n\n" &
    d.name & " __validated_" & d.name & "(" & d.name & " v)\n{\n" &
    "    validate_" & d.name & "(v);\n    return v;\n}\n"

proc genDObjectDecl*(ctx: var DCodegenCtx, d: Decl): string =
  ## `object` — a plain D struct plus its member fns as qualified free
  ## procs. Composition (+Mixin) and satisfies arrive with the interface
  ## work.
  # A moved object's struct is the generated module's (iface_hoist); only its
  # members are emitted here.
  if d.hoistedTo == "":
    result = "struct " & d.name & " {\n"
    for f in d.objFields:
      result.add("    " & ctx.dType(f.typ) & " " & f.name & ";\n")
    result.add("}\n\n")
  for mem in d.objMembers:
    if mem == nil: continue
    if mem.kind == dkFn:
      # `ref` only for a member that changes its object; a reading member
      # takes `self` by value, so an rvalue receiver binds too.
      result.add(ctx.genDFnDecl(mem, memberProcName(d.name, mem.name),
                                refSelf = writesSelf(ctx.res, mem)) & "\n")
    elif isCompositionEntry(mem):
      return dUnsupported("object composition (+Type) in " & d.name)

proc genDGenericRecord(ctx: var DCodegenCtx, d: Decl, body: Type): string =
  ## A generic RECORD is a D template struct — `struct Pair(K, V)`. Same
  ## answer the generic-fn fix reached: D's parameterisation IS templates,
  ## and the type params stay as written inside the body. A payload sum is a
  ## template struct too (genDPayloadSum); a parameterised enum has no
  ## meaning.
  if body != nil and body.kind == tkSum and sumHasPayload(body):
    return ctx.genDPayloadSum(d, body)
  if body == nil or body.kind != tkRecord:
    return dUnsupported("generic type " & d.name)
  var res = "struct " & d.name & "(" & d.generics.join(", ") & ") {\n"
  for f in body.fields:
    res.add("    " & ctx.dType(f.typ) & " " & f.name & ";\n")
  res.add("}\n")
  res

proc genDTypeDecl*(ctx: var DCodegenCtx, d: Decl): string =
  ## A `type` declaration as D: a payload-free sum becomes an `enum`, a record
  ## a `struct` (plus its validator and members), a rename an `alias`, and a
  ## payload sum a tagged struct. Anything else is refused with a diagnostic.
  let body = d.typeBody
  if d.generics.len > 0: return ctx.genDGenericRecord(d, body)
  if body == nil: return ""
  if body.kind == tkSum and not sumHasPayload(body):
    # A payload-free sum is exactly a D enum — same construct, same checks.
    var tags: seq[string]
    for v in body.variants: tags.add(v.name)
    return "enum " & d.name & " { " & tags.join(", ") & " }\n"
  if body.kind == tkRecord:
    # A named record is a plain D struct — the value type Tuck means.
    var res = "struct " & d.name & " {\n"
    for f in body.fields:
      res.add("    " & ctx.dType(f.typ) & " " & f.name & ";\n")
    res.add("}\n")
    res.add(ctx.genDValidate(d))
    for member in d.typeMembers:
      if member != nil and member.kind == dkFn:
        res.add("\n" & ctx.genDFnDecl(member) & "\n")
    return res
  if body.kind in {tkNamed, tkApp, tkRename, tkEffect}:
    # `type Ms = int` and friends. The DISTINCTNESS was enforced by the
    # checker; the emitted carrier is the underlying type, as in the Nim
    # backend where the distinct is likewise erased for arithmetic.
    let under = ctx.dDeclType(body)
    if under != "": return "alias " & d.name & " = " & under & ";\n"
    return dUnsupported("type alias " & d.name & " to an unmapped type")
  if body.kind == tkSum: return ctx.genDPayloadSum(d, body)
  dUnsupported("type " & d.name & " (unmapped type body)")

proc genDConst*(ctx: var DCodegenCtx, d: Decl): string =
  ## A literal is a true compile-time constant (`enum` is D's word for one);
  ## structured data becomes an immutable module-level value. The stated type
  ## (`const t: Seq[u64] = [1, 2]`) is the const's type: the initializer's own
  ## would be `long[]`.
  let stated = if d.constType != nil: ctx.dType(d.constType) & " " else: ""
  let value = ctx.genDExpr(d.constVal)
  if d.constVal != nil and d.constVal.kind == exkLit:
    "enum " & stated & d.name & " = " & value & ";\n"
  else:
    "immutable " & stated & d.name & " = " & value & ";\n"
