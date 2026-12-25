# compiler/codegen/c/c_types.nim
#
# Types. `canon` closes a Tuck type: this instance's type parameters are
# substituted, aliases and effects are gone, the three carriers are one.
# `shapeOf` gives a closed type its C layout, writing the typedef the first
# time; everything a value can have done to it (c_helpers) walks that layout.
import std/[tables, sets, strutils, hashes]
import ../../[ast, ast_query, ast_ops, resolution, codegen_common, lowering, record_shape]
import ./c_ctx

type
  ShapeKind* = enum
    skVoid, skInt, skFloat, skBool, skStr, skSeq, skEdge, skArray, skRecord, skEnum,
    skSum, skCarrier, skIface, skFn, skRaw

  ShapeField* = object
    name*: string      ## as Tuck names it
    c*: string         ## as the struct does
    typ*: Type         ## closed

  ShapeVariant* = object
    ## A sum's variant, an enum's tag, or an interface's satisfier.
    name*: string
    tag*: string       ## the C constant
    member*: string    ## the union member; "" when it carries nothing
    payload*: Shape

  Shape* = ref object
    kind*: ShapeKind
    key*: string       ## unique per closed type; helpers are named by it
    c*: string         ## the C type
    elem*: Type        ## Seq, edge, Array, carrier (nil: it carries nothing)
    count*: int        ## Array
    signed*: bool
    fields*: seq[ShapeField]
    variants*: seq[ShapeVariant]
    decl*: Decl
    typ*: Type         ## the closed type itself

var shapes: Table[string, Shape]
  ## Every layout of the program being emitted, by key. One program is emitted
  ## per run; `resetShapes` starts it.

proc resetShapes*() = shapes.clear()

const cInts = {
  "i8": ("int8_t", true), "i16": ("int16_t", true), "i32": ("int32_t", true),
  "i64": ("int64_t", true), "u8": ("uint8_t", false),
  "u16": ("uint16_t", false), "u32": ("uint32_t", false),
  "u64": ("uint64_t", false)}.toTable

const PrimAlias = {"float": "f64",
                   "string": "str", "unit": "void", "Lease": "u32"}.toTable
  ## Two Tuck names for one C type.

const RefType = "tk_ref"
  ## What every reference into declared storage is (tuck_store.h): a slab's, an
  ## arena's, a pool's handle, a resource's.

const PrimNames = toHashSet(["i8", "i16", "i32", "i64", "u8", "u16", "u32",
  "u64", "f32", "f64", "bool", "str", "void", "Buf", "cstring", RefType])

proc primOf*(name: string): string =
  ## The builtin type `name` means, or "".
  let n = case name                   # these two are as wide as the machine's word
          of "int": (if metalBuild: "i32" else: "i64")
          of "usize": (if metalBuild: "u32" else: "u64")
          else: PrimAlias.getOrDefault(name, name)
  if n in PrimNames: n else: ""

proc named(name: string): Type = Type(kind: tkNamed, name: name)

proc app(base: string, args: varargs[Type]): Type =
  Type(kind: tkApp, base: named(base), args: @args)

proc isApp*(t: Type, base: string): bool =
  t != nil and t.kind == tkApp and t.base.name == base

proc isVoid*(t: Type): bool =
  t == nil or (t.kind == tkNamed and t.name == "void")

proc canon*(ctx: var CCodegenCtx, t: Type): Type

proc constDecl*(ctx: CCodegenCtx, name: string): (Decl, ModuleId) =
  ## The const `name` means in this module.
  let own = ctx.module.findDecl(dkConst, name)
  if own != nil: return (own, ctx.module.id)
  let home = constOrigin(ctx.module, ctx.realModules, name)
  if home != NoModule: return (ctx.moduleAt(home).findDecl(dkConst, name), home)

proc arrayCount(ctx: var CCodegenCtx, t: Type): string =
  ## An Array's size: a number, a const's, or a type parameter's.
  if t == nil or t.kind != tkNamed: cUnsupported("this Array size")
  if t.name.len > 0 and t.name[0] in Digits: return t.name
  for key in [t.name, NamedTypeParamPrefix & t.name & ">"]:
    if key in ctx.subst: return ctx.subst[key].name
  let (d, _) = ctx.constDecl(t.name)
  if d == nil or d.constVal == nil or d.constVal.kind != exkLit:
    cUnsupported("an Array sized by '" & t.name & "'")
  d.constVal.litValue

proc isRefType(ctx: CCodegenCtx, name: string): bool =
  ## A reference type the checker made for a slab, a pool or a resource kind.
  slabOfRefType(name) != nil or poolOfHandleType(name) != nil or name in ctx.prog.refTypes

proc canonNamed(ctx: var CCodegenCtx, t: Type): Type =
  if t.name in ctx.subst: return ctx.subst[t.name]
  if t.name.startsWith(NamedTypeParamPrefix):
    let bare = t.name[NamedTypeParamPrefix.len .. ^2]
    if bare in ctx.subst: return ctx.subst[bare]
  let prim = primOf(t.name)
  if prim != "": return named(prim)
  if t.name == PendingName: return named("void")
  let d = ctx.prog.typeDecls.getOrDefault(t.name)
  if d == nil: return if ctx.isRefType(t.name): named(RefType) else: t
  if d.kind == dkFnSig:
    var ps: seq[Type]
    for p in d.sigParams: ps.add p.typ
    return ctx.canon(Type(kind: tkFunc, params: ps, result: d.sigReturn))
  if d.kind == dkType and d.typeBody != nil and
     d.typeBody.kind in {tkNamed, tkApp, tkRename, tkEffect, tkFunc}:
    return ctx.canon(d.typeBody)
  t

proc canonApp(ctx: var CCodegenCtx, t: Type): Type =
  let base = if t.base != nil and t.base.kind == tkNamed: t.base.name else: "?"
  case base
  of UninitName: return ctx.canon(t.args[0])
  of "!", "?", "!?": return app("!?", ctx.canon(t.args[0]))
  of "Array": return app("Array", named(ctx.arrayCount(t.args[0])), ctx.canon(t.args[1]))
  of "*": return app("Array", named(ctx.arrayCount(t.args[1])), ctx.canon(t.args[0]))
  else: discard
  let sig = fnSigInstance(ctx.module, t)
  if sig != nil: return ctx.canon(sig)
  if arenaOfRefType(t) != nil: return named(RefType)
  result = Type(kind: tkApp, base: named(base))
  for a in t.args: result.args.add ctx.canon(a)

proc canon*(ctx: var CCodegenCtx, t: Type): Type =
  ## `t` closed over this instance's type parameters. Idempotent.
  if t == nil: return nil
  case t.kind
  of tkNamed: ctx.canonNamed(t)
  of tkApp: ctx.canonApp(t)
  of tkFunc:
    var ps: seq[Type]
    for p in t.params: ps.add ctx.canon(p)
    Type(kind: tkFunc, params: ps, result: ctx.canon(t.result))
  of tkRecord:
    var fs: seq[FieldDef]
    for f in t.fields: fs.add FieldDef(name: f.name, typ: ctx.canon(f.typ))
    Type(kind: tkRecord, fields: fs)
  of tkEffect: ctx.canon(t.inner)
  of tkRename: ctx.canon(t.underlying)
  of tkSum: t           # an inline sum: its tags are its identity
  of tkTuple, tkUnion: t

proc isClosed*(t: Type): bool =
  ## Did the checker settle all of `t`? A sentinel (`<unknown>`) says no.
  if t == nil: return false
  case t.kind
  of tkNamed: not t.name.startsWith("<")
  of tkApp:
    for a in t.args:
      if not a.isClosed: return false
    t.base.isClosed
  of tkFunc:
    for p in t.params:
      if not p.isClosed: return false
    t.result == nil or t.result.isClosed
  of tkRecord:
    for f in t.fields:
      if not f.typ.isClosed: return false
    true
  of tkSum: true
  of tkTuple, tkUnion, tkEffect, tkRename: false

proc shorten(key: string): string =
  ## A key names things in the C file, so a long one keeps its head and a hash.
  if key.len <= 90: key
  else: key[0 ..< 60].strip(leading = false, chars = {'\x80' .. '\xff'}) & "_" &
        toHex(hash(key) and 0xffffffff, 8)

proc rawKey(t: Type): string =
  if t == nil: return "void"
  case t.kind
  of tkNamed: result = t.name.replace("-", "_").replace("::", "ˑ")
  of tkApp:
    result = case t.base.name
             of "!?": "Res"
             of "Array": "Arr"
             else: t.base.name
    for a in t.args: result.add "ˑ" & a.rawKey
  of tkFunc:
    result = "Fn" & $t.params.len
    for p in t.params: result.add "ˑ" & p.rawKey
    result.add "ˑ" & t.result.rawKey
  of tkRecord:
    result = "Rec" & $t.fields.len
    for f in t.fields: result.add "ˑ" & f.name & "ˑ" & f.typ.rawKey
  of tkSum:
    result = "Sum" & $t.variants.len
    for v in t.variants: result.add "ˑ" & v.name
  of tkTuple: cUnsupported("a tuple type")
  of tkUnion: cUnsupported("a union type")
  of tkEffect: result = t.inner.rawKey
  of tkRename: result = t.underlying.rawKey

proc keyOf*(t: Type): string = shorten(t.rawKey)

proc shapeOf*(ctx: var CCodegenCtx, t: Type): Shape

proc writeStruct(ctx: var CCodegenCtx, s: Shape) =
  ## A record's typedef. Its fields' types are written first, by asking.
  var body = ""
  for f in s.fields: body.add " " & ctx.shapeOf(f.typ).c & " " & f.c & ";"
  if body == "": body = " char tk_empty;"
  ctx.prog.types.add "typedef struct {" & body & " } " & s.c & ";\n"

proc withFields(ctx: var CCodegenCtx, s: Shape, fields: seq[FieldDef]) =
  for f in fields:
    s.fields.add ShapeField(name: f.name, c: cName(f.name), typ: ctx.canon(f.typ))
  ctx.writeStruct(s)

proc writeTags(ctx: var CCodegenCtx, s: Shape, name: string, values: seq[string] = @[]) =
  ## The enum of a sum's tags. A plain enum IS this type.
  var tags: seq[string]
  for i, v in s.variants:
    tags.add v.tag & (if i < values.len and values[i] != "": " = " & values[i] else: "")
  ctx.prog.types.add "typedef enum { " & tags.join(", ") & " } " & name & ";\n"

proc enumShape(ctx: var CCodegenCtx, s: Shape, variants: seq[VariantDef]) =
  s.kind = skEnum
  var values: seq[string]
  for v in variants:
    s.variants.add ShapeVariant(name: v.name, tag: s.c & "ˑ" & v.name)
    values.add v.value
  ctx.writeTags(s, s.c, values)

proc writeTagged(ctx: var CCodegenCtx, s: Shape) =
  ## The live variant's payload, overlapped with the others', and a tag.
  ##
  ## The tag comes last. Building a value stores its tag and each field, and
  ## passing it on loads 16 bytes at a time: with the tag first, the first load
  ## spans two stores the CPU cannot forward together, and waits for both. The
  ## scheduler benchmark spent three quarters of its time there.
  ctx.writeTags(s, s.c & "ˑKind")
  var members = ""
  for v in s.variants:
    if v.payload != nil: members.add " " & v.payload.c & " " & v.member & ";"
  ctx.prog.types.add "typedef struct {" &
    (if members == "": "" else: " union {" & members & " } u;") & " " & s.c &
    "ˑKind kind; } " & s.c & ";\n"

proc sumShape(ctx: var CCodegenCtx, s: Shape, variants: seq[VariantDef]) =
  s.kind = skSum
  for v in variants:
    var sv = ShapeVariant(name: v.name, tag: s.c & "ˑ" & v.name)
    if v.fields.len > 0:
      sv.member = sumPayloadField(v.name)
      sv.payload = Shape(kind: skRecord, key: s.key & "ˑˑ" & v.name,
                         c: s.c & "ˑˑ" & v.name)
      ctx.withFields(sv.payload, v.fields)
    s.variants.add sv
  ctx.writeTagged(s)

proc ifaceShape(ctx: var CCodegenCtx, s: Shape, d: Decl) =
  ## An interface value is a tagged copy of one of the program's satisfiers.
  s.kind = skIface
  for sat in satisfiersOf(ctx.module, ctx.realModules, d.name):
    s.variants.add ShapeVariant(name: sat.name, tag: s.c & "ˑis" & sat.name,
      member: cName(sat.name), payload: ctx.shapeOf(named(sat.name)))
  ctx.writeTagged(s)

proc declShape(ctx: var CCodegenCtx, s: Shape, d: Decl, args: seq[Type]) =
  ## A declared type's layout, its fields closed over ITS parameters.
  let outer = ctx.subst
  ctx.subst.clear()
  if d.kind == dkType:
    for i, g in d.generics: ctx.subst[g] = args[i]
  defer: ctx.subst = outer
  s.decl = d
  case d.kind
  of dkObject:
    s.kind = skRecord
    ctx.withFields(s, composedFields(ctx.module, d))
  of dkInterface: ctx.ifaceShape(s, d)
  else:
    if d.typeBody == nil: cUnsupported("the type '" & d.name & "'")
    case d.typeBody.kind
    of tkRecord:
      s.kind = skRecord
      ctx.withFields(s, d.typeBody.fields)
    of tkSum:
      if sumHasPayload(d.typeBody): ctx.sumShape(s, d.typeBody.variants)
      else: ctx.enumShape(s, d.typeBody.variants)
    of tkNamed, tkApp, tkTuple, tkFunc, tkUnion, tkEffect, tkRename:
      cUnsupported("the type '" & d.name & "'")

proc isOpaque(ctx: CCodegenCtx, d: Decl): bool =
  ## A C handle: a type an `extern` block names and gives no fields.
  d.name in ctx.prog.externTypes and d.typeBody != nil and
    d.typeBody.kind == tkRecord and d.typeBody.fields.len == 0

proc namedShape(ctx: var CCodegenCtx, s: Shape, t: Type) =
  let known = cInts.getOrDefault(t.name, ("", false))
  if known[0] != "":
    s.kind = skInt; s.c = known[0]; s.signed = known[1]
    return
  case t.name
  of "f32": s.kind = skFloat; s.c = "float"
  of "f64": s.kind = skFloat; s.c = "double"
  of "bool": s.kind = skBool; s.c = "bool"
  of "str": s.kind = skStr; s.c = "tk_str"
  of "void": s.kind = skVoid; s.c = "void"
  of "Buf": s.kind = skRaw; s.c = "uint8_t *"
  of "cstring": s.kind = skRaw; s.c = "const char *"
  of RefType:
    ctx.prog.usesStore = true
    s.kind = skRecord; s.c = RefType
    for name in ["slot", "gen"]:
      s.fields.add ShapeField(name: name, c: name, typ: named("u32"))
  else:
    let d = ctx.prog.typeDecls.getOrDefault(t.name)
    if d == nil: cUnsupported("the type '" & t.name & "'")
    if ctx.isOpaque(d):
      s.kind = skRaw
      ctx.prog.types.add "typedef struct " & s.c & "Obj *" & s.c & ";\n"
    else: ctx.declShape(s, d, @[])

proc fnShape(ctx: var CCodegenCtx, s: Shape, t: Type) =
  s.kind = skFn
  var ps: seq[string]
  for p in t.params: ps.add ctx.shapeOf(p).c
  ctx.prog.types.add "typedef " & ctx.shapeOf(t.result).c & " (*" & s.c & ")(" &
    (if ps.len == 0: "void" else: ps.join(", ")) & ");\n"

proc appShape(ctx: var CCodegenCtx, s: Shape, t: Type) =
  case t.base.name
  of "Seq":
    s.kind = skSeq; s.c = "tk_seq"; s.elem = t.args[0]
  of EdgeName:             # untyped: the element holds one of these itself
    s.kind = skEdge; s.c = "void *"; s.elem = t.args[0]
  of "!?":
    s.kind = skCarrier
    s.elem = if t.args[0].isVoid: nil else: t.args[0]
    let value = if s.elem == nil: "" else: " " & ctx.shapeOf(s.elem).c & " value;"
    ctx.prog.types.add "typedef struct { uint8_t status; uint32_t err;" & value &
      " } " & s.c & ";\n"
  of "Array":
    s.kind = skArray
    s.count = parseInt(t.args[0].name.replace("_", ""))
    s.elem = t.args[1]
    ctx.prog.types.add "typedef struct { " & ctx.shapeOf(s.elem).c & " a[" &
      $max(s.count, 1) & "]; } " & s.c & ";\n"
  else:
    let d = ctx.prog.typeDecls.getOrDefault(t.base.name)
    if d == nil or d.kind != dkType or d.generics.len != t.args.len:
      cUnsupported("the type application " & t.base.name & "[...]")
    ctx.declShape(s, d, t.args)

proc shapeOf*(ctx: var CCodegenCtx, t: Type): Shape =
  ## The C layout of `t` (closed here if it is not yet).
  let t = ctx.canon(t)
  let key = if t == nil: "void" else: t.keyOf
  result = shapes.getOrDefault(key)
  if result != nil: return
  result = Shape(key: key, c: cName(key), typ: t)
  shapes[key] = result      # before its fields: a type may hold a Seq of itself
  if t == nil:
    result.kind = skVoid; result.c = "void"
    return
  case t.kind
  of tkNamed: ctx.namedShape(result, t)
  of tkApp: ctx.appShape(result, t)
  of tkFunc: ctx.fnShape(result, t)
  of tkRecord:
    result.kind = skRecord
    ctx.withFields(result, t.fields)
  of tkSum:
    if sumHasPayload(t): cUnsupported("an inline sum type with a payload")
    ctx.enumShape(result, t.variants)
  of tkTuple, tkUnion, tkEffect, tkRename: cUnsupported("a " & $t.kind)

proc cType*(ctx: var CCodegenCtx, t: Type): string = ctx.shapeOf(t).c

proc elemShape*(ctx: var CCodegenCtx, s: Shape): Shape = ctx.shapeOf(s.elem)

# --- the type of an expression -------------------------------------------------

proc typeAt*(ctx: var CCodegenCtx, e: Expr): Type

proc heldField(ctx: var CCodegenCtx, e: Expr): Type =
  ## The type the receiver's record declares the field with, nil when `e` is no
  ## plain field of a record.
  if e.receiver == nil or ctx.res.hasCall(e) or e.receiver.kind == exkActorRef or
     ctx.isActorSelf(e.receiver): return nil
  let t = ctx.typeAt(e.receiver)
  if t == nil: return nil
  let s = ctx.shapeOf(t)
  if s.kind == skRecord:
    for f in s.fields:
      if f.name == e.fieldName: return f.typ
  elif s.kind == skCarrier and e.fieldName == "value": return s.elem

proc builtType(ctx: var CCodegenCtx, e: Expr): Type =
  ## What an expression the checker left open is made of, nil when that is open
  ## too: a resolved call's own type, a literal's fields, a combinator's shape.
  case e.kind
  of exkField, exkVar, exkQualified, exkBracket:
    if ctx.res.hasCall(e): result = ctx.typeAt(ctx.res.call(e))
    elif e.kind == exkBracket:          # an index its loop vouches for
      let t = ctx.typeAt(e.brReceiver)
      if t != nil: result = ctx.shapeOf(t).elem
  of exkStruct:
    result = Type(kind: tkRecord)
    for f in e.fields:
      let t = ctx.typeAt(f.value)
      if t == nil: return nil
      result.fields.add FieldDef(name: f.name, typ: t)
  of exkCombinator:
    let shape = shapeOf(ctx.module, ctx.res, e)
    result = case shape.ctor
             of ckPassThrough: ctx.typeAt(shape.receivers[0])
             of ckStructural: ctx.canon(Type(kind: tkRecord, fields: shape.declFields))
             of ckNamedType: ctx.canon(named(shape.typeName))
  else: discard
  if not result.isClosed: result = nil

proc constructed(ctx: var CCodegenCtx, e: Expr): Type =
  ## A construction is of the type it NAMES: a field left unset makes the
  ## checker stamp the record's shape instead. nil for any other call.
  if e.callee == nil or e.callee.kind != exkVar or e.args.len != 1 or
     e.args[0].kind != exkStruct: return nil
  let d = ctx.prog.typeDecls.getOrDefault(e.callee.name)
  if d != nil and (d.kind == dkObject or d.kind == dkType and d.generics.len == 0):
    result = ctx.canon(named(d.name))

proc localType(ctx: CCodegenCtx, e: Expr): Type =
  ## A local is what it was declared as. nil for a name that is none.
  if not ctx.res.isOwnerField(e) and not ctx.res.hasCall(e):
    result = ctx.locals.getOrDefault(e.name)

proc fieldType(ctx: var CCodegenCtx, e: Expr): Type =
  if isLenOnSized(ctx.res, e): ctx.canon(named("int"))
  elif isResultStatusTest(e): named("bool")
  else: ctx.heldField(e)

proc bufferType(ctx: var CCodegenCtx, e: Expr): Type =
  ## The array a `buffer` was declared as.
  let home = declOrigin(ctx.module, ctx.realModules, e.refName, {dkBuffer})
  let d = (if home == NoModule: ctx.module else: ctx.moduleAt(home)).findDecl(dkBuffer, e.refName)
  if d == nil: nil else: ctx.canon(d.bufType)

proc ownType(ctx: var CCodegenCtx, e: Expr): Type =
  ## What the emitter knows better than the checker's note, or nil.
  case e.kind
  of exkWrapOk, exkAbsent: app("!?", ctx.canon(e.optInner))
  of exkCopy: ctx.typeAt(e.copied)
  of exkEmpty: ctx.canon(e.emptyType)
  of exkBufferRef: ctx.bufferType(e)
  of exkField: ctx.fieldType(e)
  of exkVar: ctx.localType(e)
  of exkOrdinal: ctx.canon(named("int"))
  of exkIfaceIs: named("bool")
  of exkCall: ctx.constructed(e)
  else: nil

proc typeAt*(ctx: var CCodegenCtx, e: Expr): Type =
  ## The closed type of `e`, nil when the checker did not settle it.
  if e == nil: return nil
  result = ctx.ownType(e)
  if result != nil: return
  result = ctx.canon(ctx.res.typeFor(e))
  if not result.isClosed: result = ctx.builtType(e)

proc shapeFor*(ctx: var CCodegenCtx, e: Expr): Shape =
  ## The layout of `e`'s value, or a refusal naming the place.
  let t = ctx.typeAt(e)
  if t == nil:
    cUnsupported("a " & $e.kind & " whose type the checker did not settle", e)
  ctx.shapeOf(t)

proc temp*(ctx: var CCodegenCtx, s: Shape, value: string): string =
  ## `value`, named: evaluated here, before what comes next.
  result = ctx.fresh()
  ctx.line(s.c & " " & result & " = " & value & ";")

proc zero*(s: Shape): string = "(" & s.c & "){0}"
