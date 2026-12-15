# compiler/iface_types.nim — what a type is at the C boundary, for `tuck
# iface` (compiler/iface_report.nim).
#
# docs/android/DESIGN.md §4a, §4b. A type crosses as a boundary node:
#
#   int, float, bool, str, bytes, void    the scalars of schema 0
#   record    a non-generic record whose fields all cross (D9)
#   enum      a sum whose variants carry no payload (D10)
#   sum       a sum with payloads, not recursive (D10)
#   list      `Seq[T]` of a crossing `T` other than `u8` (D9)
#
# A compound node is a reference: `{"kind": "record", "name": "Point",
# "cName": "tuck_app_Point"}`. Its definition is entered once in the
# report's `types`, after every type it uses, so a C header can print the
# list in order. Every node keeps Tuck's spelling (`spelled`), and every
# compound one its C name (`cName`): the C ABI is the report's to decide,
# so a binding written in C (the header, the JNI glue) and the libraries
# that implement it never derive a name of their own.
import std/[json, options, sets, strutils, tables]
import ast, ast_ops, ast_query, modules, typecheck_util

type
  Boundary* = tuple[node: JsonNode, why: string]
    ## A type as the boundary carries it, or (node = nil) why it does not.

  BoundaryTypes* = object
    ## The compound types the boundary has met, for one report.
    module: string
    decls: Table[string, Decl]   ## every crossing candidate, by written name
    entered: HashSet[string]     ## the names already in `types`
    visiting: HashSet[string]    ## the records being resolved (recursion)
    types*: JsonNode             ## the report's `types`, in dependency order

const CReserved = ["auto", "bool", "break", "case", "char", "const", "continue",
  "default", "do", "double", "else", "enum", "extern", "false", "float", "for",
  "goto", "if", "inline", "int", "long", "register", "restrict", "return",
  "short", "signed", "sizeof", "static", "struct", "switch", "true", "typedef",
  "union", "unsigned", "void", "volatile", "while", "tag", "as"]
  ## C's keywords, plus the two member names a sum's struct uses itself.

proc cField*(name: string): string =
  ## A field's or variant's name as a C struct member: itself, or `name_`
  ## when C reserves it.
  if name in CReserved: name & "_" else: name

proc newBoundaryTypes*(prog: seq[LoadedModule], module: string): BoundaryTypes =
  ## The type declarations of the program, the entry module's first: a name
  ## the entry module declares means its own.
  result = BoundaryTypes(module: module, types: newJArray())
  for i in countdown(prog.high, 0):
    for d in prog[i].m.decls:
      if d != nil and d.kind == dkType and writtenName(d) notin result.decls:
        result.decls[writtenName(d)] = d

proc scalar(name: string): JsonNode =
  ## The boundary kind of a primitive type name; nil when it is not one.
  case name
  of "int": %*{"kind": "int", "bits": 64, "signed": true}
  of "i8", "i16", "i32", "i64":
    %*{"kind": "int", "bits": parseInt(name[1 .. ^1]), "signed": true}
  of "u8", "u16", "u32", "u64":
    %*{"kind": "int", "bits": parseInt(name[1 .. ^1]), "signed": false}
  of "f32": %*{"kind": "float", "bits": 32}
  of "f64": %*{"kind": "float", "bits": 64}
  of "bool": %*{"kind": "bool"}
  of "str": %*{"kind": "str"}
  of "void": %*{"kind": "void"}
  else: nil

proc isCompound*(kind: string): bool =
  ## A kind that names a `types` entry (and has a release function).
  kind in ["record", "enum", "sum", "list"]

proc boundary*(b: var BoundaryTypes, t: Type): Boundary

proc refNode(b: BoundaryTypes, kind, name: string): JsonNode =
  %*{"kind": kind, "name": name, "cName": "tuck_" & b.module & "_" & name}

proc entryNode(b: BoundaryTypes, kind, name: string): JsonNode =
  ## A `types` entry's head: the reference, plus its release function.
  result = b.refNode(kind, name)
  result["release"] = %("tuck_" & b.module & "_release_" & name)

proc fieldsOf(b: var BoundaryTypes, fields: seq[FieldDef],
              why: var string): JsonNode =
  ## The fields as boundary entries; nil (and `why`) when one cannot cross.
  result = newJArray()
  for f in fields:
    let fb = b.boundary(f.typ)
    if fb.node == nil:
      why = "field `" & f.name & "`: " & fb.why
      return nil
    if fb.node["kind"].getStr == "void":
      why = "field `" & f.name & "` has no value"
      return nil
    result.add %*{"name": f.name, "cName": cField(f.name), "type": fb.node}

proc recordNode(b: var BoundaryTypes, name: string, d: Decl): Boundary =
  for mem in d.typeMembers:
    if mem.kind == dkExpr:
      return (nil, "record `" & name & "` has an invariant, which the " &
        "boundary does not check yet")
  if name in b.visiting:
    return (nil, "record `" & name & "` contains itself")
  if name notin b.entered:
    b.visiting.incl name
    var why = ""
    let fields = b.fieldsOf(d.typeBody.fields, why)
    b.visiting.excl name
    if fields == nil: return (nil, why)
    var entry = b.entryNode("record", name)
    entry["fields"] = fields
    b.entered.incl name
    b.types.add entry
  (b.refNode("record", name), "")

proc sumNode(b: var BoundaryTypes, name: string, d: Decl): Boundary =
  let body = d.typeBody
  if body.recursive:
    return (nil, "`" & name & "` is recursive (a tree), which does not cross")
  let kind = if sumHasPayload(body): "sum" else: "enum"
  if name notin b.entered:
    var variants = newJArray()
    for i, v in body.variants:
      var why = ""
      let fields = b.fieldsOf(v.fields, why)
      if fields == nil: return (nil, "variant `" & v.name & "`: " & why)
      let c = "tuck_" & b.module & "_" & name
      var variant = %*{"name": v.name, "cName": cField(v.name), "value": i,
                       "fields": fields, "hasFields": fields.len > 0,
                       "tagC": (if kind == "enum": c & "_" & v.name
                                else: c & "_tag_" & v.name)}
      if fields.len > 0: variant["payloadC"] = %(c & "_" & v.name)
      variants.add variant
    var entry = b.entryNode(kind, name)
    entry["variants"] = variants
    b.entered.incl name
    b.types.add entry
  (b.refNode(kind, name), "")

proc namedNode(b: var BoundaryTypes, t: Type): Boundary =
  ## A named type: a scalar, or a record or sum the program declares.
  let s = scalar(t.name)
  if s != nil: return (s, "")
  let name = t.sourceName.get(t.name)
  if name notin b.decls: return (nil, "")
  let d = b.decls[name]
  if d.generics.len > 0: return (nil, "`" & name & "` is generic: C has no type parameters")
  if d.typeExternHeader != "": return (nil, "`" & name & "` is a C library's struct")
  if d.typeBody == nil: return (nil, "")
  case d.typeBody.kind
  of tkRecord: b.recordNode(name, d)
  of tkSum: b.sumNode(name, d)
  of tkNamed, tkTuple, tkApp, tkFunc, tkUnion, tkEffect, tkRename: (nil, "")

proc listNode(b: var BoundaryTypes, t: Type): Boundary =
  ## `Seq[T]`: bytes for `u8`, else a list of the crossing `T`.
  let elem = t.args[0]
  if elem.kind == tkNamed and elem.name == "u8": return (%*{"kind": "bytes"}, "")
  let e = b.boundary(elem)
  if e.node == nil: return (nil, "its elements: " & e.why)
  let name = "Seq_" & e.node["spelled"].getStr.multiReplace(
    ("[", "_"), ("]", ""), (", ", "_"), ("::", "_"))
  if name notin b.entered:
    var entry = b.entryNode("list", name)
    entry["of"] = e.node
    b.entered.incl name
    b.types.add entry
  var node = b.refNode("list", name)
  node["of"] = e.node
  (node, "")

proc boundary*(b: var BoundaryTypes, t: Type): Boundary =
  ## `t` as the boundary carries it. Every node keeps Tuck's own spelling,
  ## so a generator that must convert (`int` vs `i64` are one C kind, two
  ## Tuck types) needs nothing else.
  if t == nil: return (%*{"kind": "void", "spelled": "void"}, "")
  var r: Boundary = (nil, "")
  case t.kind
  of tkNamed: r = b.namedNode(t)
  of tkApp:
    if t.base != nil and t.base.kind == tkNamed and t.base.name == "Seq" and
       t.args.len == 1:
      r = b.listNode(t)
  of tkTuple, tkFunc, tkRecord, tkSum, tkUnion, tkEffect, tkRename: discard
  if r.node == nil:
    if r.why == "":
      return (nil, "type `" & typeName(t) & "` does not cross the C boundary yet")
    return (nil, "type `" & typeName(t) & "`: " & r.why)
  r.node["spelled"] = %typeName(t)
  r

type TypesMark* = tuple[len: int, entered: HashSet[string]]
  ## How far `types` had got, to undo the entries of an export that then
  ## turned out not to cross.

proc mark*(b: BoundaryTypes): TypesMark = (b.types.len, b.entered)

proc rollback*(b: var BoundaryTypes, m: TypesMark) =
  while b.types.len > m.len: b.types.elems.setLen(m.len)
  b.entered = m.entered
