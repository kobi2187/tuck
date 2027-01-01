# compiler/codegen/d/d_literals.nim
#
# Leaves and plain values: literals (narrow ones typed), qualified names and
# the import that declares them, enum tags, fn references, variables,
# `copy`, `fill`, list literals; and the indent and error-code helpers every
# other concern prints with.

import std/[strutils, sets, tables]
import ../../[ast, resolution, ast_query, codegen_common, name_prefix]
import ./d_ctx

proc importDeclaring*(ctx: DCodegenCtx, name: string): ModuleId =
  ## The imported module that declares `name` as a callable, or NoModule when this
  ## module declares it (local wins) or nobody does. D has no cross-module
  ## scope merge, so every foreign call has to be qualified — three separate
  ## copies of this search had grown before it was named once.
  if name in ctx.providerParams: return NoModule
  callableOrigin(ctx.module, ctx.realModules, name)

const NumberNames = ["int", "i8", "i16", "i32", "i64",
                     "u8", "u16", "u32", "u64", "usize", "f32", "f64"]

proc readD(ctx: var DCodegenCtx, e: Expr, name, text: string): string =
  ## `text`, the module-level value `name`. A const that is no single literal
  ## is `immutable` through and through, lists inside it included, and no
  ## place of its type takes it so. It is read as the type it has in Tuck;
  ## that nothing writes to it is the checker's rule (#369).
  let t = ctx.res.typeFor(e)
  if not name.startsWith(prefixed("", nkConst)) or t == nil or
     t.kind == tkNamed and (t.name in NumberNames or t.name in ["str", "bool", "char"]): return text
  let stated = ctx.dDeclType(t)
  if stated == "": text else: "(cast(" & stated & ") " & text & ")"

proc genDQualified*(ctx: var DCodegenCtx, e: Expr): string =
  ## An imported module's fn is always `alias.name`. Local declarations win;
  ## only a name this module does not declare is searched for.
  let modName = if e.modulePath.len > 0: e.modulePath[0] else: ""
  if modName == "":
    return ctx.readD(e, e.qualName, ctx.pkgQualifierD(ctx.importDeclaring(e.qualName)) & e.qualName)
  if e.qualModule in ctx.realModules:
    return ctx.readD(e, e.qualName, ctx.pkgQualifierD(e.qualModule) & e.qualName)
  # not an imported Tuck module: a foreign namespace, flattened by the
  # mangler into one name
  modName & "_" & e.qualName

proc dFloatLit(text: string): string =
  ## A float literal as D accepts it. D refuses a DECIMAL literal whose value
  ## is subnormal ("`5.0e-324` is not representable as a `double`") where Nim
  ## and Odin take it (audit Y4), so a subnormal goes out as its exact hex
  ## spelling: the integer multiple of 2^-1074 it is.
  var v: float
  try: v = parseFloat(text)
  except ValueError: return text
  if v == 0.0 or abs(v) >= 2.2250738585072014e-308: return text
  const half = 2.0e0 * float(1'i64 shl 62) * float(1'i64 shl 62) *
               float(1'i64 shl 62) * float(1'i64 shl 62) * float(1'i64 shl 62) *
               float(1'i64 shl 62) * float(1'i64 shl 62) * float(1'i64 shl 62) *
               float(1'i64 shl 40)     # 2^537, so half * half is 2^1074
  let m = uint64(abs(v) * half * half)  # exact: scaling by a power of two
  (if v < 0: "-" else: "") & "0x" & m.toHex.strip(trailing = false, chars = {'0'}) & "p-1074"

proc decimalText(text: string): string =
  ## A decimal without its leading zeros: Tuck's `010` is ten, and D reads the
  ## zero as octal (#310). `0x`, `0b` and `0o` stay.
  if text.len < 2 or text[0] != '0' or text[1] notin Digits + {'_'}: return text
  result = text.strip(trailing = false, chars = {'0', '_'})
  if result == "": result = "0"

proc genDLit(e: Expr): string =
  ## A literal in D syntax. Integers get `L` (Tuck's `int` is D's `long`) or
  ## `UL` past the signed range; strings are re-escaped for D; unit prints
  ## nothing.
  case e.litKind
  of lkStr: "\"" & escapeStringLit(e.litValue) & "\""
  of lkInt:
    # `L`, because Tuck's `int` is D's `long` and a bare D integer literal is
    # `int` — 32-bit. Everywhere else there is a declared type to convert to,
    # so this was invisible; the first place D INFERS from a literal is a
    # generic call, where `twice(5)` instantiated `T = int` and then would not
    # assign to the `long[]` the declared return type says it is.
    #
    # A `0x` literal takes `L` whatever its size — D widens a hex literal
    # that does not fit `long` to `ulong` by itself. (This used to test for
    # an `e`, as though for a float exponent; an integer literal has none,
    # so the test only ever caught hex digits, and `0xfe` went out bare —
    # a 32-bit `int` wherever D infers.)
    if e.litValue.startsWith("0x") or e.litValue.startsWith("0X"):
      e.litValue & "L"
    # A DECIMAL literal past the signed range needs `UL`: `L` alone makes it
    # a signed long and dmd reports "signed integer overflow" on FNV-1a's
    # offset basis. Equal-length digit strings compare as numbers.
    else:
      let n = decimalText(e.litValue)
      if n.len > 19 or (n.len == 19 and n > "9223372036854775807"): n & "UL"
      else: n & "L"
  of lkFloat: dFloatLit(e.litValue)
  of lkBool: e.litValue

proc genDLitTyped*(ctx: var DCodegenCtx, e: Expr): string =
  ## A literal, carrying the narrow integer width the checker gave it. A bare
  ## `10L` is a `long`, and `x + 10L` on a `ubyte` is then "cannot implicitly
  ## convert long to ubyte" — the checked-arithmetic helper takes both
  ## operands as the same T, so the literal says which.
  let t = ctx.res.typeFor(e)
  # On a board `int` is one of the narrow ones.
  if e.litKind == lkInt and t != nil and t.kind == tkNamed and
     (t.name in ["i8", "i16", "i32", "u8", "u16", "u32"] or
      t.name == "int" and metalBuild):
    return "cast(" & ctx.dType(t) & ")" & e.litValue
  genDLit(e)

const dNarrowNames* = ["i8", "i16", "i32", "u8", "u16", "u32", "u64", "f32"]
  ## The Tuck numeric types narrower than (or unsigned against) D's `long`
  ## and `double`, into which a record literal's value is cast explicitly.

proc errCodeArg*(ctx: DCodegenCtx, name: string): string =
  ## An error code, folded at COMPILE time by the emitter rather than at
  ## runtime — the same FNV value every backend produces for the same name
  ## (verified: "Math.Odd" is 55587 in Nim, Odin and D alike).
  "0x" & toHex(errIdCode(name)) & " /* " & name & " */"

proc indD*(ctx: DCodegenCtx): string =
  ## The current statement indent: four spaces per level.
  repeat(' ', ctx.indent * 4)

proc genDInputPayload(ctx: var DCodegenCtx): string =
  ## `input` — the whole incoming payload, rebuilt as its record shape.
  var vals: seq[string]
  for p in ctx.currentParams: vals.add(p.name & ": " & p.name)
  ctx.recStructNameD(ctx.currentParams) & "(" & vals.join(", ") & ")"

proc qualifyEnumTag*(ctx: DCodegenCtx, name: string): string =
  ## A bare enum tag is written `Owner.Tag` in D — enum members do not leak
  ## into module scope (same as Odin, unlike Nim). "" when `name` is not a
  ## declared tag.
  ##
  ## NO case filter. Odin's patternValue keys off an uppercase initial, and
  ## copying that here dropped every lowercase tag — which is the common
  ## Tuck spelling (`| low`, `| high` in examples/09). The lookup already
  ## answers "is this a declared tag"; a naming convention must not stand in
  ## for it.
  if name.len == 0: return ""
  let d = enumTagDecl(ctx.module, name)
  if d == nil: return ""
  # The owner may be an IMPORTED type, in which case the enum lives in that
  # module and has to be reached through it — same rule as the construction
  # site above. Its module is read off the DECLARATION: stripping a `Kind`
  # suffix from the enum's name misread a sum named `...Kind` itself (A84).
  ctx.pkgQualifierD(moduleDeclaringType(ctx.module, d.name)) &
    enumTagOwner(ctx.module, name) & "." & name

proc isFnRefD*(ctx: DCodegenCtx, e: Expr): bool =
  ## A `:fnRef` filling a callback slot — a declared fn named as a VALUE
  ## rather than called. In D a bare function name in value position is a
  ## call with no arguments, so the reference needs `&`; Nim and Odin both
  ## take the bare name.
  ##
  ## Decided by the checker's TYPE, not the node kind: a ref arrives as
  ## exkVar or exkQualified depending on how it was written, but its type is
  ## a function type either way (verified — `{add: :plus}` reaches codegen
  ## as exkQualified).
  if e == nil or ctx.res.hasCall(e): return false
  let t = ctx.res.typeFor(e)
  t != nil and t.kind == tkFunc

proc genDVarName*(ctx: var DCodegenCtx, e: Expr): string =
  ## A bare name: a checker-stamped call, a pending hole, the whole incoming
  ## payload, an enum tag, or a variable.
  if ctx.res.hasCall(e): return ctx.genDExpr(ctx.res.call(e))
  if isInputRef(e, ctx.currentParams): return ctx.genDInputPayload()
  if ctx.res.isOwnerField(e): return "self." & e.name
  if e.name notin ctx.definedVars:
    var tag = ""
    withTagHint(ctx.res.typeFor(e)): tag = ctx.qualifyEnumTag(e.name)
    if tag != "": return tag
    let co = constOrigin(ctx.module, ctx.realModules, e.name)
    if co != NoModule: return ctx.readD(e, e.name, ctx.pkgQualifierD(co) & e.name)   # R11, A33
  ctx.readD(e, e.name, e.name)

proc genDCopy*(ctx: var DCodegenCtx, e: Expr): string =
  ## A value copied where a D slice would alias where a Tuck Seq copies
  ## (ownership_write decided where, rule G what): `.dup` for a Seq of plain
  ## values, else the runtime's deep copy. The emitter only prints it.
  let valStr = ctx.genDExpr(e.copied)
  case e.copyKind
  of cpSeq: "rt.tuckDupSeq(" & valStr & ")"
  of cpDeep: "rt.tuckCopy(" & valStr & ")"
  of cpStatic: "rt.tuckStrOwned(" & valStr & ")"   # a str's own bytes, to drop

proc genDFill*(ctx: var DCodegenCtx, e: Expr): string =
  ## `[v; N]` (R8): `rt.tuckFill`, whose `T[N] r = v` is D's block
  ## initialisation — for a zero, the zeroed storage.
  let t = ctx.dType(fillElemType(ctx.res, e))
  "rt.tuckFill!(" & t & ", " & ctx.genDExpr(e.fillCount) & ")(cast(" & t &
    ")(" & ctx.genDExpr(e.fillValue) & "))"

proc genDList*(ctx: var DCodegenCtx, e: Expr): string =
  ## A list literal as a D array literal.
  var parts: seq[string]
  for item in e.items: parts.add(ctx.genDExpr(item))
  # Through the runtime, so the block comes from the arena rather than the
  # collector's allocator (about 340 instructions a literal).
  if parts.len == 0 or ctx.res.typeFor(e).isFixedArray: return "[" & parts.join(", ") & "]"
  # The element type is named: a list of integer literals bound for a ulong[]
  # would otherwise be inferred long[] by the template.
  let elem = seqElem(ctx.res.typeFor(e))
  if ctx.res.typeFor(e).isEdge:             # one block of its element (#205)
    return "rt.tuckEdge!(" & ctx.dType(elem) & ")(" & parts[0] & ")"
  var ty = ""
  if elem != nil:
    let t = ctx.dType(elem)
    ty = "!(" & t & ")"
    # Number literals carry their own D type (`5L` is long); cast each to the
    # element's, as the implicit conversion of a typed array literal did.
    if elem.kind == tkNamed and elem.name in NumberNames:
      for i in 0 ..< parts.len: parts[i] = "cast(" & t & ")(" & parts[i] & ")"
  "rt.tuckSeqOf" & ty & "([" & parts.join(", ") & "])"
