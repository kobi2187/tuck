# compiler/codegen/odin/odin_literals.nim
#
# Leaves and plain values: literals (OdinWidthNames), variables, foreign fn
# and enum-tag qualification, `fill`, list literals, `copy`, `discard`, and an
# enum or bool's ordinal.

import std/[strutils, sets, sequtils]
import ../../[ast, resolution, ast_query, codegen_common]
import ./odin_ctx

const OdinWidthNames* = ["u8", "u16", "u32", "u64",
                        "i8", "i16", "i32", "i64", "f32"]
  ## The Tuck numeric types whose Odin spelling is a fixed width, into which
  ## an untyped `int`/`f64` value does not convert implicitly.

proc qualifiedTagEnum*(ctx: OdinCodegenCtx, tag: string): string =
  ## The enum owning `tag`, reached through its module when the sum declaring
  ## it was imported; "" for a tag no declared sum has. Read off the
  ## DECLARATION: recovering the sum's name by stripping a `Kind` suffix from
  ## the enum's misread every sum whose own name ends in `Kind` (A84).
  let d = enumTagDecl(ctx.module, tag)
  if d == nil: return ""
  ctx.pkgQualifier(moduleDeclaringType(ctx.module, d.name)) & enumTagOwner(ctx.module, tag)

proc genLit*(ctx: var OdinCodegenCtx, e: Expr): string =
  ## A literal in Odin syntax. A number in an inferred position spells the
  ## width the checker settled on (`i64(0)`), since Odin will not convert an
  ## untyped `int` literal's result type implicitly.
  case e.litKind
  of lkStr: "\"" & escapeStringLit(e.litValue) & "\""
  of lkInt, lkFloat:
    # A bare Odin literal is `int` (or `f64`), and Odin does not convert
    # between it and a fixed-width type implicitly: `return rt.tok(0)` in an
    # `-> i64?` fn is "Cannot assign 'TuckResult($T=int)' to
    # 'TuckResult($T=i64)'". So a literal in an INFERRED position spells its
    # own width, the same reason Nim gets a `'u64` suffix and D an `L` — and
    # from the same source, the width the checker settled on in synthLit.
    let t = ctx.res.typeFor(e)
    if t != nil and t.kind == tkNamed and t.name in OdinWidthNames:
      return t.name & "(" & e.litValue & ")"
    e.litValue
  else: e.litValue

proc genInputPayload(ctx: var OdinCodegenCtx): string =
  ## `input` — the whole incoming payload, rebuilt as its TRec shape.
  var vals: seq[string]
  for p in ctx.currentParams: vals.add(p.name & " = " & p.name)
  ctx.recStructName(ctx.currentParams) & "{" & vals.join(", ") & "}"

proc qualifiedForeignFn*(ctx: OdinCodegenCtx, name: string): string =
  ## An unqualified cross-module call (`0 exit` for `sys::exit`). Nim resolves
  ## this itself through the emitted `import`; Odin never merges package
  ## scopes, so the owning package has to be found and spelled out here.
  if name in ctx.providerParams: return ""
  let id = callableOrigin(ctx.module, ctx.realModules, name)
  if id == NoModule: "" else: ctx.pkgQualifier(id) & name

proc namesInlineVariant(ctx: OdinCodegenCtx, e: Expr): bool =
  let t = ctx.res.typeFor(e)
  t != nil and t.kind == tkSum and t.variants.anyIt(it.name == e.name)

proc genVar*(ctx: var OdinCodegenCtx, e: Expr): string =
  ## A bare name: a checker-stamped call, a payload, a field, an enum tag, or
  ## a plain variable.
  if ctx.res.hasCall(e): return ctx.genOdinExpr(ctx.res.call(e))
  if isInputRef(e, ctx.currentParams): return ctx.genInputPayload()
  if e.name == "self" and ctx.ptrSelf: return "self^"  # member fn: deref
  if e.name in ctx.refParams: return e.name & "^"      # by_ref: a pointer
  if ctx.res.isOwnerField(e): return "self." & e.name
  if e.name in ctx.definedVars: return e.name
  # bare enum tag: qualify with its declared owner (Odin has no module-global
  # enum members the way Nim does)
  var owner = ""
  withTagHint(ctx.res.typeFor(e)): owner = ctx.qualifiedTagEnum(e.name)
  if owner != "": return owner & "." & e.name
  # A variant of an INLINE sum (`state: {Red, Green} = Red`) has no owner to
  # qualify with; Odin's implicit selector names it, the target being typed.
  if ctx.namesInlineVariant(e): return "." & e.name
  let foreign = ctx.qualifiedForeignFn(e.name)
  if foreign != "": return foreign
  let co = constOrigin(ctx.module, ctx.realModules, e.name)
  if co != NoModule: return ctx.pkgQualifier(co) & e.name   # R11, A33
  # A type named as a value — the callee of `{value: 250} Small`, a conversion
  # to an imported alias or distinct type — is its module's (M10).
  ctx.importedTypeQualifier(e.name)

proc genFill*(ctx: var OdinCodegenCtx, e: Expr): string =
  ## `[v; N]` (R8): `[N]T{}` is the zeroed storage; any other value is a
  ## range literal, `[N]T{0..<N = v}`.
  let n = ctx.genOdinExpr(e.fillCount)
  let arr = "[" & n & "]" & ctx.odinType(fillElemType(ctx.res, e))
  if isZeroFill(e): arr & "{}"
  else: arr & "{0..<" & n & " = " & ctx.genOdinExpr(e.fillValue) & "}"

proc genList*(ctx: var OdinCodegenCtx, e: Expr): string =
  ## `[dynamic]T{a, b}` — the element type SPELLED OUT, not inferred.
  ##
  ## A bare `{a, b}` works where context supplies the type (a struct literal's
  ## field), and nowhere else: `var xs = [1, 2]` emitted `tuck_a := {1, 2}`
  ## and Odin reported "Missing type in compound literal". The checker has
  ## already stamped this node's type, so naming it costs nothing and is
  ## correct in both positions.
  var parts: seq[string]
  for item in e.items: parts.add(ctx.genOdinExpr(item))
  let t = ctx.res.typeFor(e)
  if t.isEdge:
    return "rt.tuckEdge(" & ctx.odinType(seqElem(t)) & ", " & parts[0] & ")"
  let prefix = if t == nil or (seqElem(t) == nil and not isFixedArray(t)): ""
               else: ctx.odinType(t)
  # A non-empty Seq is built by one allocation of exactly its elements: the
  # compound literal `[dynamic]T{a}` is a make and an append each, and a
  # recursive sum's edge is a one-element Seq built on every node.
  if parts.len > 0 and not ctx.atGlobalScope and t != nil and
     seqElem(t) != nil and not isFixedArray(t):
    return "rt.tuckSeqFrom([" & $parts.len & "]" & ctx.odinType(seqElem(t)) &
           "{" & parts.join(", ") & "})"
  prefix & "{" & parts.join(", ") & "}"

proc genOdinDiscard*(ctx: var OdinCodegenCtx, e: Expr): string =
  ## `discard x`: Odin's own value-drop is `_ = x`. A spawned stackless task
  ## (#216) is no value: the spawn already drops what nobody awaits.
  let v = e.discardVal
  if v == nil: return ""
  let code = ctx.genOdinExpr(v)
  if code.startsWith("rt.tuckSlReady("): code else: "_ = " & code

proc genOdinCopy*(ctx: var OdinCodegenCtx, e: Expr): string =
  ## A whole value copied (ownership_write decided where, rule G what).
  ##
  ##   cpSeq     `[dynamic]T` assignment copies the HEADER, so both names
  ##             would view one buffer, where a Tuck `Seq` assignment copies.
  ##   cpStatic  a `str` on the heap, which its new owner frees.
  ##   cpDeep    anything else that owns storage, walked by the runtime.
  ##
  ## No exception for a read through a MOVED twin's parameter — see the D
  ## emitter's note on `genDCopy`.
  let inner = ctx.genOdinExpr(e.copied)
  case e.copyKind
  of cpSeq: "rt.tuckSeqCopy(" & inner & ")"
  of cpStatic: "rt.tuckStrOwned(" & inner & ")"
  of cpDeep: "rt.tuckCopy(" & inner & ")"

proc genOrdinal*(ctx: var OdinCodegenCtx, e: Expr): string =
  ## An enum converts to its ordinal with `int(x)`; a bool does not convert
  ## at all in Odin, so it is a ternary. A sum that carries data is an Odin
  ## union, which has no tag field: the runtime reads the tag Odin keeps.
  let t = ctx.res.typeFor(e.ordinalOf)
  let v = ctx.genOdinExpr(e.ordinalOf)
  if t != nil and t.kind == tkNamed and t.name == "bool": "(" & v & " ? 1 : 0)"
  elif payloadSumTypeName(ctx.module, t) != "": "rt.union_ordinal(" & v & ")"
  else: "int(" & v & ")"
