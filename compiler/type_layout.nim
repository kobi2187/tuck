# compiler/type_layout.nim
#
# WHAT A TYPE IS MADE OF, one level down, answered in one place.
#
# `layoutOf` sees through aliases, `distinct`, effects and a generic's
# parameters, and says which of a few kinds of value a type is and what is in
# it. Whether a value owns storage, how it is copied and dropped, whether it is
# a float, and the C struct it becomes are all read off that.
#
# Each of those walked the declarations itself, and each walk knew a different
# part: the ownership rules did not know that `+ Items` brings an object
# fields, so an object that got its list that way was copied as plain bits, and
# two objects freed one list (#357).
import std/[tables, sets]
import ast, ast_ops, ast_query, resolution

type
  LayoutKind* = enum
    lyOpen       ## a type parameter, or a type nothing here can see through
    lyVoid, lyInt, lyFloat, lyBool, lyStr
    lyRaw        ## an address of the host's: `Buf`, `cstring`, an extern's handle
    lyRef        ## a slab's, arena's, pool's or resource's reference: an index
    lyFn
    lySeq, lyEdge, lyArray, lyCarrier      ## each of `elem`
    lyRecord     ## of `fields`: a record, an object, a tuple
    lyEnum, lySum                          ## of `variants`
    lyIface      ## one of the program's satisfiers of `decl`

  Layout* = object
    kind*: LayoutKind
    name*: string                ## a builtin's: `i64`
    elem*: Type
    count*: Type                 ## an Array's size: a number, a const, a parameter
    fields*: seq[FieldDef]
    variants*: seq[VariantDef]
    decl*: Decl                  ## the declaration it came from, if any

const Builtins = {
  "void": lyVoid, "unit": lyVoid, "bool": lyBool, "str": lyStr,
  "f32": lyFloat, "f64": lyFloat, "int": lyInt, "usize": lyInt, "char": lyInt,
  "i8": lyInt, "i16": lyInt, "i32": lyInt, "i64": lyInt,
  "u8": lyInt, "u16": lyInt, "u32": lyInt, "u64": lyInt,
  "Lease": lyInt,      # its buffer's address; system_lease.nim owns its lifetime
  "Buf": lyRaw, "cstring": lyRaw}.toTable

const MaxAliases = 32    ## how far a chain of names is followed

proc typeDeclOf*(res: Resolution, m: Module, t: Type): Decl =
  ## The type, object, interface or registry a named type refers to, or nil.
  ## A program being emitted has one table of them (`indexTypes`).
  result = res.typeDecls.getOrDefault(t.name)
  if result == nil: result = res.declForType(t)
  for k in [dkType, dkObject, dkInterface, dkFnSig]:
    if result == nil: result = m.findDecl(k, t.name)
  if result == nil: result = res.registryNames.getOrDefault(t.name)

proc indexTypes*(res: Resolution, mods: seq[Module]) =
  ## Every type of a program about to be emitted. One two modules hold is one:
  ## the declaration wins over an import's copy.
  proc add(home: ModuleId, d: Decl) =
    if d.name in res.typeDecls and isImportedCopy(d): return
    res.typeDecls[d.name] = d
    res.typeHomes[d.name] = if isImportedCopy(d): d.origin else: home
  for m in mods:
    for d in m.decls:
      if d == nil: continue
      if d.kind in {dkType, dkObject, dkInterface, dkFnSig}: add(m.id, d)
      elif d.kind == dkExtern:
        for mem in d.mixinMembers:
          if mem != nil and mem.kind in {dkType, dkFnSig}:
            add(m.id, mem)
            res.externTypes.incl mem.name

proc isRefType*(res: Resolution, name: string): bool =
  ## A reference a slab, a pool or a resource kind hands out: an index into
  ## storage someone else owns.
  slabOfRefType(name) != nil or poolOfHandleType(name) != nil or name in res.handleTypes

proc objectFields(res: Resolution, m: Module, d: Decl): seq[FieldDef] =
  ## An object's fields, those each `+ Record` brings included.
  result = d.objFields
  for mem in d.objMembers:
    let name = composedName(mem)
    if name == "": continue
    let part = res.typeDeclOf(m, Type(kind: tkNamed, name: name))
    result.add renamedFields(declaredFields(part), mem.renames)

proc bodyLayout(body: Type): Layout =
  ## A record or a sum, spelled out.
  if body.kind == tkRecord: Layout(kind: lyRecord, fields: body.fields)
  else: Layout(kind: if sumHasPayload(body): lySum else: lyEnum, variants: body.variants)

proc layoutOf*(res: Resolution, m: Module, t: Type, depth = 0): Layout

proc declLayout(res: Resolution, m: Module, d: Decl, args: seq[Type], depth: int): Layout =
  ## A declared type's, its parameters standing for `args`.
  case d.kind
  of dkObject: result = Layout(kind: lyRecord, fields: res.objectFields(m, d))
  of dkInterface: result = Layout(kind: lyIface)
  of dkFnSig: result = Layout(kind: lyFn)
  of dkRegistry: result = Layout(kind: lySum, variants: d.variants)
  elif d.typeBody != nil and d.generics.len == args.len:
    var binds: Table[string, Type]
    for i, g in d.generics: binds[g] = args[i]
    result = res.layoutOf(m, substType(d.typeBody, binds), depth + 1)
    if d.name in res.externTypes and result.kind == lyRecord and result.fields.len == 0:
      result = Layout(kind: lyRaw)          # a C handle: its fields are C's
  result.decl = d

proc appLayout(res: Resolution, m: Module, t: Type, depth: int): Layout =
  ## A type applied to arguments.
  let base = if t.base != nil and t.base.kind == tkNamed: t.base.name else: ""
  case base
  of "Seq": Layout(kind: lySeq, elem: t.args[0])
  of EdgeName: Layout(kind: lyEdge, elem: t.args[0])
  of "!", "?", "!?": Layout(kind: lyCarrier, elem: t.args[0])
  of "Array": Layout(kind: lyArray, elem: t.args[1], count: t.args[0])
  of "*": Layout(kind: lyArray, elem: t.args[0], count: t.args[1])
  of UninitName: res.layoutOf(m, t.args[0], depth + 1)
  of "": Layout()
  elif arenaOfRefType(t) != nil: Layout(kind: lyRef)
  else:
    let d = res.typeDeclOf(m, t.base)
    if d == nil: Layout() else: res.declLayout(m, d, t.args, depth)

proc layoutOf*(res: Resolution, m: Module, t: Type, depth = 0): Layout =
  if t == nil or depth > MaxAliases: return
  case t.kind
  of tkNamed:
    result.kind = Builtins.getOrDefault(t.name, lyOpen)
    if result.kind != lyOpen:
      result.name = t.name
      return
    let d = res.typeDeclOf(m, t)
    if d != nil: result = res.declLayout(m, d, @[], depth)
    elif res.isRefType(t.name): result.kind = lyRef
  of tkApp: result = res.appLayout(m, t, depth)
  of tkRecord, tkSum: result = bodyLayout(t)
  of tkFunc: result.kind = lyFn
  of tkEffect: result = res.layoutOf(m, t.inner, depth + 1)
  of tkRename: result = res.layoutOf(m, t.underlying, depth + 1)
  of tkTuple:
    result.kind = lyRecord
    for e in t.elems: result.fields.add FieldDef(typ: e)
  of tkUnion: discard

proc isFloat*(res: Resolution, m: Module, t: Type): bool =
  ## `f64`, `f32`, or a type declared as one (`distinct Metres = f64`).
  res.layoutOf(m, t).kind == lyFloat

proc floatName*(res: Resolution, m: Module, t: Type): string =
  ## "f32" or "f64" for a float, or a type declared as one; "" for any other.
  let l = res.layoutOf(m, t)
  if l.kind != lyFloat: "" elif l.name == "f32": "f32" else: "f64"

# --- does a value own storage? --------------------------------------------------

proc mayOwn(res: Resolution, m: Module, t: Type, depth: int): bool

proc anyOwns(res: Resolution, m: Module, fields: seq[FieldDef], depth: int): bool =
  for f in fields:
    if res.mayOwn(m, f.typ, depth): return true

proc mayOwn(res: Resolution, m: Module, t: Type, depth: int): bool =
  if depth > MaxAliases: return true
  let l = res.layoutOf(m, t)
  case l.kind
  of lyStr, lySeq, lyEdge, lyIface, lyOpen: true
  of lyVoid, lyInt, lyFloat, lyBool, lyRaw, lyRef, lyFn, lyEnum: false
  of lyArray, lyCarrier: res.mayOwn(m, l.elem, depth + 1)
  of lyRecord: res.anyOwns(m, l.fields, depth + 1)
  of lySum:
    for v in l.variants:
      if res.anyOwns(m, v.fields, depth + 1): return true
    false

proc owning*(res: Resolution, m: Module, t: Type): bool =
  ## RULE G: does a value of `t` own storage, or might it? One of a type
  ## nothing can see through (a type parameter) is taken to, so its copies and
  ## drops are written, and the runtime's walk does nothing for one that owns
  ## nothing. No type known (nil) owns nothing the rules can name.
  t != nil and res.mayOwn(m, t, 0)
